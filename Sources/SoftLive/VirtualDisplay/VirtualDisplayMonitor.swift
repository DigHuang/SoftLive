import AppKit
import CoreGraphics
import Darwin
import Foundation
import Observation
import os

/// Dynamic lookup wrapper for CoreDisplay's native display info dictionary (zero private-framework link dependency).
private nonisolated enum CoreDisplayInfoBridge {
    private typealias CopyInfoDictionaryFn = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?

    private static let copyInfoDictionary: CopyInfoDictionaryFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY),
              let sym = dlsym(handle, "CoreDisplay_DisplayCreateInfoDictionary")
        else { return nil }
        return unsafeBitCast(sym, to: CopyInfoDictionaryFn.self)
    }()

    static func infoDictionary(for displayID: CGDirectDisplayID) -> [String: Any]? {
        copyInfoDictionary?(displayID)?.takeRetainedValue() as? [String: Any]
    }
}

/// Thread-safe callback trampoline for `CGDisplayRegisterReconfigurationCallback`.
private nonisolated final class DisplayReconfigurationTrampoline: @unchecked Sendable {
    private let handlerLock: OSAllocatedUnfairLock<(@Sendable () -> Void)?>

    init(handler: @escaping @Sendable () -> Void) {
        handlerLock = OSAllocatedUnfairLock(initialState: handler)
    }

    func invalidate() {
        handlerLock.withLock { $0 = nil }
    }

    func notify() {
        let handler = handlerLock.withLock { $0 }
        handler?()
    }
}

private nonisolated func softLiveDisplayReconfigurationCallback(
    display: CGDirectDisplayID,
    flags: CGDisplayChangeSummaryFlags,
    userInfo: UnsafeMutableRawPointer?
) {
    guard !flags.contains(.beginConfigurationFlag) else { return }
    let relevant: CGDisplayChangeSummaryFlags = [
        .addFlag,
        .removeFlag,
        .enabledFlag,
        .disabledFlag,
        .setModeFlag,
        .movedFlag,
        .mirrorFlag,
        .unMirrorFlag,
    ]
    guard !flags.intersection(relevant).isEmpty, let userInfo else { return }
    let trampoline = Unmanaged<DisplayReconfigurationTrampoline>.fromOpaque(userInfo).takeUnretainedValue()
    trampoline.notify()
}

/// Event-driven native macOS virtual display detector, multi-window preview coordinator,
/// shared zero-copy stream manager, and active-window cursor tracker.
@Observable
final class VirtualDisplayMonitor {
    static let reconfigurationDebounce: Duration = .milliseconds(150)
    static let occlusionPauseDelay: Duration = .seconds(2)

    private(set) var virtualDisplays: [VirtualDisplayInfo] = []
    private(set) var openWindows: [CGDirectDisplayID: VirtualDisplayWindowSession] = [:]
    private(set) var popoverStreamStates: [CGDirectDisplayID: VirtualDisplayStreamState] = [:]
    private(set) var isPopoverOpen = false
    private(set) var cursorDisplayID: CGDirectDisplayID?
    private(set) var hasScreenCapturePermission: Bool = ShotCaptureEngine.hasPermission()

    var hasVirtualDisplays: Bool { !virtualDisplays.isEmpty }
    var hasOpenPreviews: Bool { !openWindows.isEmpty }

    func isPreviewOpen(for displayID: CGDirectDisplayID) -> Bool {
        openWindows[displayID] != nil
    }

    func windowSession(for displayID: CGDirectDisplayID) -> VirtualDisplayWindowSession? {
        openWindows[displayID]
    }

    func streamState(for displayID: CGDirectDisplayID) -> VirtualDisplayStreamState {
        if let window = openWindows[displayID] {
            return window.streamState
        }
        return popoverStreamStates[displayID] ?? .idle
    }

    /// Optional provider returning all open preview panel `CGWindowID`s to exclude from capture.
    @ObservationIgnored var previewWindowIDsProvider: (() -> Set<CGWindowID>)?
    /// Callback invoked when the user clicks an already-open display card to bring its window to the front.
    @ObservationIgnored var onBringWindowToFront: ((CGDirectDisplayID) -> Void)?
    /// Callback invoked when the user requests recentering an open preview window onto the main physical screen.
    @ObservationIgnored var onResetWindowPosition: ((CGDirectDisplayID) -> Void)?

    @ObservationIgnored private let preferences: Preferences
    @ObservationIgnored private let frameStore: VirtualDisplayFrameStore
    @ObservationIgnored private let probeDisplays: () -> [VirtualDisplayInfo]
    @ObservationIgnored private let permissionChecker: () -> Bool
    @ObservationIgnored private let permissionRequester: () -> Bool
    @ObservationIgnored private var machine = VirtualDisplayMultiStateMachine()

    @ObservationIgnored private var engines: [CGDirectDisplayID: VirtualDisplayStreamEngine] = [:]
    @ObservationIgnored private var streamTasks: [CGDirectDisplayID: Task<Void, Never>] = [:]
    @ObservationIgnored private var occlusionTasks: [CGDirectDisplayID: Task<Void, Never>] = [:]
    @ObservationIgnored private var intentionalStops: Set<CGDirectDisplayID> = []

    /// Shared GPU frame cache & multi-sink broadcaster (never touches `@Observable` at 60 fps).
    @ObservationIgnored private var latestFrames: [CGDirectDisplayID: VirtualDisplayFrame] = [:]
    @ObservationIgnored private var frameSinks: [CGDirectDisplayID: [UUID: (VirtualDisplayFrame) -> Void]] = [:]
    @ObservationIgnored private var clearSinks: [CGDirectDisplayID: [UUID: () -> Void]] = [:]

    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var isMonitoringEvents = false
    @ObservationIgnored private var reconfigurationTrampoline: DisplayReconfigurationTrampoline?
    @ObservationIgnored private var screenParamsObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var screenLockObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var screenUnlockObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var cursorGlobalMonitor: Any?
    @ObservationIgnored private var cursorLocalMonitor: Any?
    @ObservationIgnored private var preferencesTask: Task<Void, Never>?
    @ObservationIgnored private var debounceTask: Task<Void, Never>?

    init(
        preferences: Preferences,
        frameStore: VirtualDisplayFrameStore = VirtualDisplayFrameStore(),
        probeDisplays: @escaping () -> [VirtualDisplayInfo] = { VirtualDisplayMonitor.probeOnlineVirtualDisplays() },
        permissionChecker: @escaping () -> Bool = { ShotCaptureEngine.hasPermission() },
        permissionRequester: @escaping () -> Bool = { ShotCaptureEngine.requestPermission() }
    ) {
        self.preferences = preferences
        self.frameStore = frameStore
        self.probeDisplays = probeDisplays
        self.permissionChecker = permissionChecker
        self.permissionRequester = permissionRequester
        self.hasScreenCapturePermission = permissionChecker()
    }

    isolated deinit {
        stop()
    }

    /// Starts observing preferences and (when enabled) display reconfiguration events.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        applyEnabledState(preferences.enablesVirtualDisplayMonitor)

        preferencesTask = Task { [weak self] in
            var lastEnabled: Bool?
            for await enabled in Observations({ self?.preferences.enablesVirtualDisplayMonitor ?? false }) {
                guard let self else { return }
                guard enabled != lastEnabled else { continue }
                lastEnabled = enabled
                self.applyEnabledState(enabled)
            }
        }
    }

    /// Tears down all event observers, cursor monitors, pending tasks, and active capture streams.
    func stop() {
        isStarted = false
        preferencesTask?.cancel()
        preferencesTask = nil
        stopEventMonitoring()
        stopCursorMonitoring()
        debounceTask?.cancel()
        debounceTask = nil

        let removed = machine.disableAll()
        stopAllStreamsAndClear(displayIDs: removed)
        publishState()
    }

    // MARK: - Shared Zero-Copy Frame Sinks

    func latestFrame(for displayID: CGDirectDisplayID) -> VirtualDisplayFrame? {
        latestFrames[displayID]
    }

    func registerFrameSink(
        for displayID: CGDirectDisplayID,
        id: UUID,
        onFrame: @escaping (VirtualDisplayFrame) -> Void,
        onClear: (() -> Void)? = nil
    ) {
        frameSinks[displayID, default: [:]][id] = onFrame
        if let onClear {
            clearSinks[displayID, default: [:]][id] = onClear
        }
        if let cached = latestFrames[displayID] {
            onFrame(cached)
        }
    }

    func unregisterFrameSink(for displayID: CGDirectDisplayID, id: UUID) {
        frameSinks[displayID]?[id] = nil
        if frameSinks[displayID]?.isEmpty == true {
            frameSinks.removeValue(forKey: displayID)
        }
        clearSinks[displayID]?[id] = nil
        if clearSinks[displayID]?.isEmpty == true {
            clearSinks.removeValue(forKey: displayID)
        }
    }

    // MARK: - Per-Display Frame Persistence

    func savedFrame(for display: VirtualDisplayInfo) -> VirtualDisplaySavedFrame? {
        frameStore.savedFrame(forKey: display.storageKey)
    }

    func saveFrame(_ rect: CGRect, for display: VirtualDisplayInfo) {
        frameStore.saveFrame(rect, forKey: display.storageKey)
    }

    func recenterPreview(for displayID: CGDirectDisplayID) {
        guard let display = virtualDisplays.first(where: { $0.id == displayID }) else { return }
        frameStore.removeFrame(forKey: display.storageKey)
        onResetWindowPosition?(displayID)
    }

    // MARK: - User Actions (Never Auto-Triggered)

    /// Opens or closes the status bar live-thumbnail Popover without triggering a TCC prompt.
    func setPopoverOpen(_ open: Bool) {
        if open {
            guard preferences.enablesVirtualDisplayMonitor else { return }
            refreshDisplaysImmediately()
            guard machine.hasVirtualDisplays else { return }
        }
        let granted = refreshPermissionStatus()
        machine.setPopoverOpen(open, hasPermission: granted)
        publishState()
        reconcileStreams()
        if !open {
            pruneUnusedFrames()
        }
    }

    /// Opens (or brings to front) the independent 60 fps desktop preview window for `displayID`.
    func openPreview(for displayID: CGDirectDisplayID) {
        guard preferences.enablesVirtualDisplayMonitor else { return }
        refreshDisplaysImmediately()
        guard machine.displays.contains(where: { $0.id == displayID }) else { return }

        var granted = refreshPermissionStatus()
        if !granted {
            _ = permissionRequester()
            granted = refreshPermissionStatus()
        }

        let alreadyOpen = machine.openWindow(
            for: displayID,
            defaultAlwaysOnTop: preferences.virtualDisplayAlwaysOnTop,
            defaultPreset: preferences.virtualDisplayPreviewPreset,
            defaultOpacity: preferences.virtualDisplayPreviewOpacity,
            hasPermission: granted
        )
        publishState()
        syncCursorMonitoring()
        reconcileStreams()

        if alreadyOpen {
            onBringWindowToFront?(displayID)
        }
    }

    func closePreview(for displayID: CGDirectDisplayID) {
        occlusionTasks[displayID]?.cancel()
        occlusionTasks.removeValue(forKey: displayID)
        machine.closeWindow(for: displayID)
        publishState()
        syncCursorMonitoring()
        reconcileStreams()
        if !machine.isPopoverOpen {
            clearCachedFrame(for: displayID)
        }
    }

    func closeAllPreviews() {
        for task in occlusionTasks.values { task.cancel() }
        occlusionTasks.removeAll()
        let closedIDs = Array(machine.openWindows.keys)
        machine.closeAllWindows()
        publishState()
        syncCursorMonitoring()
        reconcileStreams()
        if !machine.isPopoverOpen {
            for id in closedIDs {
                clearCachedFrame(for: id)
            }
        }
    }

    func togglePreview(for displayID: CGDirectDisplayID) {
        if isPreviewOpen(for: displayID) {
            closePreview(for: displayID)
        } else {
            openPreview(for: displayID)
        }
    }

    /// Toggles Freeze Frame pause/resume for a single desktop preview window while retaining its last `IOSurface`.
    func togglePause(for displayID: CGDirectDisplayID) {
        guard machine.openWindows[displayID] != nil else { return }
        occlusionTasks[displayID]?.cancel()
        occlusionTasks.removeValue(forKey: displayID)
        let granted = refreshPermissionStatus()
        machine.toggleUserPause(for: displayID, hasPermission: granted)
        publishState()
        reconcileStreams()
    }

    func setAlwaysOnTop(_ alwaysOnTop: Bool, for displayID: CGDirectDisplayID) {
        machine.setAlwaysOnTop(alwaysOnTop, for: displayID)
        publishState()
    }

    func setPreset(_ preset: VirtualDisplayPreviewPreset, for displayID: CGDirectDisplayID) {
        machine.setPreset(preset, for: displayID)
        publishState()
    }

    func setOpacity(_ opacity: Double, for displayID: CGDirectDisplayID) {
        machine.setOpacity(opacity, for: displayID)
        publishState()
    }

    func retryStream(for displayID: CGDirectDisplayID) {
        var granted = refreshPermissionStatus()
        if !granted {
            _ = permissionRequester()
            granted = refreshPermissionStatus()
        }
        if var session = machine.openWindows[displayID] {
            session.isUserPaused = false
            session.streamState = granted ? .starting : .needsPermission
            machine.openWindows[displayID] = session
        } else if machine.isPopoverOpen {
            machine.popoverStreamStates[displayID] = granted ? .starting : .needsPermission
        }
        publishState()
        reconcileStreams()
    }

    func requestScreenCapturePermissionAndRefresh() {
        var granted = refreshPermissionStatus()
        if !granted {
            _ = permissionRequester()
            granted = refreshPermissionStatus()
        }
        if !granted {
            openScreenRecordingSettings()
        }
        if machine.isPopoverOpen {
            machine.setPopoverOpen(true, hasPermission: granted)
        }
        for id in machine.openWindows.keys {
            if var session = machine.openWindows[id], session.streamState == .needsPermission, granted {
                session.streamState = session.isUserPaused ? .pausedByUser : .starting
                machine.openWindows[id] = session
            }
        }
        publishState()
        reconcileStreams()
    }

    @discardableResult
    func refreshPermissionStatus() -> Bool {
        let granted = permissionChecker()
        if hasScreenCapturePermission != granted {
            hasScreenCapturePermission = granted
        }
        return granted
    }

    func openScreenRecordingSettings() {
        ShotCaptureEngine.openScreenRecordingSettings()
    }

    /// Updates occlusion / miniaturization state for a single desktop preview window (2-second auto-pause).
    func setPreviewOccluded(_ occluded: Bool, for displayID: CGDirectDisplayID) {
        guard var session = machine.openWindows[displayID] else { return }
        if occluded {
            guard !session.isOccluded else { return }
            session.isOccluded = true
            machine.openWindows[displayID] = session
            occlusionTasks[displayID]?.cancel()
            occlusionTasks[displayID] = Task { [weak self] in
                try? await Task.sleep(for: Self.occlusionPauseDelay)
                guard let self, !Task.isCancelled else { return }
                self.machine.handleOcclusionTimeout(for: displayID)
                self.publishState()
                self.reconcileStreams()
            }
        } else {
            occlusionTasks[displayID]?.cancel()
            occlusionTasks.removeValue(forKey: displayID)
            let granted = refreshPermissionStatus()
            machine.handleWindowBecameVisible(for: displayID, hasPermission: granted)
            publishState()
            reconcileStreams()
        }
    }

    /// Immediately re-probes online virtual displays and reconciles open windows and active streams.
    func refreshDisplaysImmediately() {
        debounceTask?.cancel()
        debounceTask = nil

        let detected = preferences.enablesVirtualDisplayMonitor ? probeDisplays() : []
        let removed = machine.syncDisplays(detected, isEnabled: preferences.enablesVirtualDisplayMonitor)
        if !removed.isEmpty {
            stopAllStreamsAndClear(displayIDs: removed)
        }
        if machine.isPopoverOpen {
            machine.setPopoverOpen(true, hasPermission: refreshPermissionStatus())
        }
        publishState()
        syncCursorMonitoring()
        reconcileStreams()
        updateCursorDisplay(at: NSEvent.mouseLocation)
    }

    // MARK: - Native Virtual Display Detection

    /// Probes all online displays via native CoreGraphics + CoreDisplay metadata and returns
    /// only software virtual displays (excluding built-in screens, physical monitors, AirPlay, and DFR).
    static func probeOnlineVirtualDisplays() -> [VirtualDisplayInfo] {
        var displayCount: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            return []
        }
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetOnlineDisplayList(displayCount, &displayIDs, &displayCount) == .success else {
            return []
        }
        let onlineIDs = Array(displayIDs.prefix(Int(displayCount)))
        let screens = NSScreen.screens
        let primaryHeight = ShotCoordinateMath.primaryScreenHeight(from: screens)

        var results: [VirtualDisplayInfo] = []
        for displayID in onlineIDs {
            let infoDict = CoreDisplayInfoBridge.infoDictionary(for: displayID)
            let metadata = probeDisplayMetadata(for: displayID, infoDictionary: infoDict)
            guard VirtualDisplayClassifier.isSoftwareVirtualDisplay(metadata) else { continue }

            let mode = CGDisplayCopyDisplayMode(displayID)
            let screen = screens.first { ShotCoordinateMath.screenDisplayID(for: $0) == displayID }

            let pixelWidth = mode?.pixelWidth ?? CGDisplayPixelsWide(displayID)
            let pixelHeight = mode?.pixelHeight ?? CGDisplayPixelsHigh(displayID)
            let logicalWidth = CGFloat(mode?.width ?? Int(screen?.frame.width ?? CGFloat(pixelWidth)))
            let logicalHeight = CGFloat(mode?.height ?? Int(screen?.frame.height ?? CGFloat(pixelHeight)))
            let scaleFactor: CGFloat
            if let backing = screen?.backingScaleFactor, backing > 0 {
                scaleFactor = backing
            } else if logicalWidth > 0 {
                scaleFactor = max(1, CGFloat(pixelWidth) / logicalWidth)
            } else {
                scaleFactor = 1
            }

            let appKitFrame = screen?.frame ?? ShotCoordinateMath.quartzToAppKit(
                rect: CGDisplayBounds(displayID),
                primaryScreenHeight: primaryHeight
            )

            let localizedProductNames = infoDict?["DisplayProductName"] as? [String: String]
            let resolvedName = screen?.localizedName
                ?? VirtualDisplayClassifier.resolveProductName(from: localizedProductNames)
                ?? L10n.tr("虚拟显示器", "Virtual Display")

            results.append(
                VirtualDisplayInfo(
                    id: displayID,
                    name: resolvedName,
                    pixelWidth: max(1, pixelWidth),
                    pixelHeight: max(1, pixelHeight),
                    logicalWidth: max(1, logicalWidth),
                    logicalHeight: max(1, logicalHeight),
                    scaleFactor: scaleFactor,
                    refreshRate: mode?.refreshRate ?? 60,
                    frame: appKitFrame
                )
            )
        }

        return results.sorted { $0.id < $1.id }
    }

    static func probeDisplayMetadata(
        for displayID: CGDirectDisplayID,
        infoDictionary: [String: Any]? = nil
    ) -> VirtualDisplayProbeMetadata {
        let dict = infoDictionary ?? CoreDisplayInfoBridge.infoDictionary(for: displayID)
        let mode = CGDisplayCopyDisplayMode(displayID)
        return VirtualDisplayProbeMetadata(
            displayID: displayID,
            isBuiltin: CGDisplayIsBuiltin(displayID) != 0,
            isOnline: CGDisplayIsOnline(displayID) != 0,
            isMirrorSlave: CGDisplayMirrorsDisplay(displayID) != kCGNullDirectDisplay,
            isVirtualDeviceFlag: boolValue(dict?["kCGDisplayIsVirtualDevice"]),
            isAirPlayFlag: boolValue(dict?["kCGDisplayIsAirPlay"]),
            isDFRFlag: boolValue(dict?["kCGDisplayIsDFR"]),
            caDeviceName: dict?["CGDisplayCADeviceName"] as? String,
            ioDisplayLocation: dict?["IODisplayLocation"] as? String,
            hasIOGFlags: dict?["IOGFlags"] != nil,
            vendorNumber: CGDisplayVendorNumber(displayID),
            modelNumber: CGDisplayModelNumber(displayID),
            modeIOFlags: mode?.ioFlags ?? 0
        )
    }

    private static func boolValue(_ raw: Any?) -> Bool? {
        if let bool = raw as? Bool { return bool }
        if let number = raw as? NSNumber { return number.boolValue }
        return nil
    }

    // MARK: - Event Subscriptions & Cursor Tracking

    private func applyEnabledState(_ enabled: Bool) {
        if enabled {
            startEventMonitoring()
            refreshDisplaysImmediately()
        } else {
            stopEventMonitoring()
            stopCursorMonitoring()
            debounceTask?.cancel()
            debounceTask = nil
            let removed = machine.disableAll()
            stopAllStreamsAndClear(displayIDs: removed)
            publishState()
        }
    }

    private func startEventMonitoring() {
        guard !isMonitoringEvents else { return }
        isMonitoringEvents = true

        let trampoline = DisplayReconfigurationTrampoline { [weak self] in
            DispatchQueue.main.async { [weak self] in
                self?.scheduleDebouncedRefresh()
            }
        }
        reconfigurationTrampoline = trampoline
        CGDisplayRegisterReconfigurationCallback(
            softLiveDisplayReconfigurationCallback,
            Unmanaged.passUnretained(trampoline).toOpaque()
        )

        screenParamsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleDebouncedRefresh()
            }
        }

        screenLockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleScreenLocked()
            }
        }

        screenUnlockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleScreenUnlocked()
            }
        }
    }

    private func stopEventMonitoring() {
        guard isMonitoringEvents else { return }
        isMonitoringEvents = false

        if let trampoline = reconfigurationTrampoline {
            trampoline.invalidate()
            CGDisplayRemoveReconfigurationCallback(
                softLiveDisplayReconfigurationCallback,
                Unmanaged.passUnretained(trampoline).toOpaque()
            )
            reconfigurationTrampoline = nil
        }

        if let screenParamsObserver {
            NotificationCenter.default.removeObserver(screenParamsObserver)
            self.screenParamsObserver = nil
        }
        if let screenLockObserver {
            DistributedNotificationCenter.default().removeObserver(screenLockObserver)
            self.screenLockObserver = nil
        }
        if let screenUnlockObserver {
            DistributedNotificationCenter.default().removeObserver(screenUnlockObserver)
            self.screenUnlockObserver = nil
        }
    }

    /// Installs lightweight cursor-movement monitors ONLY while at least one desktop preview window is open.
    private func syncCursorMonitoring() {
        if machine.hasOpenWindows {
            startCursorMonitoringIfNeeded()
            updateCursorDisplay(at: NSEvent.mouseLocation)
        } else {
            stopCursorMonitoring()
        }
    }

    private func startCursorMonitoringIfNeeded() {
        guard cursorGlobalMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        cursorGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            self?.updateCursorDisplay(at: NSEvent.mouseLocation)
        }
        cursorLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.updateCursorDisplay(at: NSEvent.mouseLocation)
            return event
        }
    }

    private func stopCursorMonitoring() {
        if let monitor = cursorGlobalMonitor {
            NSEvent.removeMonitor(monitor)
            cursorGlobalMonitor = nil
        }
        if let monitor = cursorLocalMonitor {
            NSEvent.removeMonitor(monitor)
            cursorLocalMonitor = nil
        }
        if cursorDisplayID != nil {
            cursorDisplayID = nil
        }
    }

    private func updateCursorDisplay(at point: CGPoint) {
        guard machine.hasOpenWindows else {
            if cursorDisplayID != nil {
                cursorDisplayID = nil
            }
            return
        }
        let virtualIDs = Set(machine.displays.map(\.id))
        let physicalFrames: [CGRect] = NSScreen.screens.compactMap { screen in
            guard let id = ShotCoordinateMath.screenDisplayID(for: screen),
                  !virtualIDs.contains(id)
            else { return nil }
            return screen.frame
        }
        let hit = VirtualDisplayCursorHitTest.displayID(
            containing: point,
            virtualDisplays: machine.displays,
            physicalFrames: physicalFrames
        )
        if cursorDisplayID != hit {
            cursorDisplayID = hit
        }
    }

    private func scheduleDebouncedRefresh() {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: Self.reconfigurationDebounce)
            guard let self, !Task.isCancelled else { return }
            self.refreshDisplaysImmediately()
        }
    }

    private func handleScreenLocked() {
        for task in occlusionTasks.values { task.cancel() }
        occlusionTasks.removeAll()
        machine.handleScreenLocked()
        publishState()
        reconcileStreams()
    }

    private func handleScreenUnlocked() {
        let granted = refreshPermissionStatus()
        machine.handleScreenUnlocked(hasPermission: granted)
        publishState()
        reconcileStreams()
    }

    // MARK: - Declarative Stream Reconciliation

    private func reconcileStreams() {
        let granted = refreshPermissionStatus()
        let desired = machine.desiredStreams(hasPermission: granted)

        // 1. Stop any running/starting stream no longer desired.
        let runningIDs = Set(engines.keys).union(streamTasks.keys)
        for displayID in runningIDs where desired[displayID] == nil {
            stopStream(for: displayID)
        }

        // 2. Start or upgrade/downgrade streams to match exact desired profile & resolution.
        for (displayID, profile) in desired {
            guard let display = machine.displays.first(where: { $0.id == displayID }) else { continue }
            if let existing = engines[displayID], existing.matches(display: display, profile: profile) {
                continue
            }
            startStream(for: display, profile: profile)
        }
    }

    private func startStream(for display: VirtualDisplayInfo, profile: VirtualDisplayStreamProfile) {
        let displayID = display.id
        streamTasks[displayID]?.cancel()
        streamTasks.removeValue(forKey: displayID)

        let engine: VirtualDisplayStreamEngine
        if let existing = engines[displayID] {
            engine = existing
        } else {
            let created = VirtualDisplayStreamEngine()
            created.onFrame = { [weak self] frame in
                self?.handleIncomingFrame(frame, for: displayID)
            }
            created.onStreamStopped = { [weak self] stoppedID, error in
                self?.handleEngineUnexpectedStop(displayID: stoppedID, error: error)
            }
            engines[displayID] = created
            engine = created
        }

        streamTasks[displayID] = Task { [weak self] in
            guard let self else { return }
            let excludedIDs = self.previewWindowIDsProvider?() ?? []
            do {
                try await engine.start(display: display, profile: profile, excludedWindowIDs: excludedIDs)
                guard !Task.isCancelled else { return }
                let desired = self.machine.desiredStreams(hasPermission: self.hasScreenCapturePermission)
                guard desired[displayID] == profile else {
                    self.stopStream(for: displayID)
                    return
                }
                self.machine.markStreaming(for: displayID)
                self.publishState()
            } catch is CancellationError {
                return
            } catch VirtualDisplayStreamError.permissionDenied {
                guard !Task.isCancelled else { return }
                self.hasScreenCapturePermission = false
                self.machine.markNeedsPermission(for: displayID)
                self.publishState()
            } catch VirtualDisplayStreamError.displayUnavailable {
                guard !Task.isCancelled else { return }
                self.refreshDisplaysImmediately()
            } catch {
                guard !Task.isCancelled else { return }
                let remaining = Set(self.probeDisplays().map(\.id))
                let desiredIDs = Set(self.machine.desiredStreams(hasPermission: self.hasScreenCapturePermission).keys)
                if VirtualDisplayMultiStateMachine.isExpectedTeardownStop(
                    stoppedDisplayID: displayID,
                    remainingOnlineVirtualIDs: remaining,
                    desiredStreamIDs: desiredIDs,
                    isIntentionalStop: self.intentionalStops.contains(displayID)
                ) {
                    self.refreshDisplaysImmediately()
                    return
                }
                self.machine.markStreamError(error.localizedDescription, for: displayID)
                self.publishState()
            }
        }
    }

    private func stopStream(for displayID: CGDirectDisplayID) {
        streamTasks[displayID]?.cancel()
        streamTasks.removeValue(forKey: displayID)
        intentionalStops.insert(displayID)
        engines[displayID]?.stop()
        engines.removeValue(forKey: displayID)
        intentionalStops.remove(displayID)
    }

    private func stopAllStreamsAndClear(displayIDs: Set<CGDirectDisplayID>) {
        for displayID in displayIDs {
            occlusionTasks[displayID]?.cancel()
            occlusionTasks.removeValue(forKey: displayID)
            stopStream(for: displayID)
            clearCachedFrame(for: displayID)
        }
    }

    private func handleIncomingFrame(_ frame: VirtualDisplayFrame, for displayID: CGDirectDisplayID) {
        latestFrames[displayID] = frame
        if let session = machine.openWindows[displayID], session.streamState != .streaming, !session.isUserPaused {
            machine.markStreaming(for: displayID)
            publishState()
        } else if machine.isPopoverOpen, machine.popoverStreamStates[displayID] != .streaming {
            machine.markStreaming(for: displayID)
            publishState()
        }
        if let sinks = frameSinks[displayID] {
            for sink in sinks.values {
                sink(frame)
            }
        }
    }

    private func clearCachedFrame(for displayID: CGDirectDisplayID) {
        latestFrames.removeValue(forKey: displayID)
        if let sinks = clearSinks[displayID] {
            for sink in sinks.values {
                sink()
            }
        }
    }

    private func pruneUnusedFrames() {
        let keepIDs = Set(machine.openWindows.keys)
        for id in Array(latestFrames.keys) where !keepIDs.contains(id) {
            clearCachedFrame(for: id)
        }
    }

    private func handleEngineUnexpectedStop(displayID: CGDirectDisplayID, error: any Error) {
        let remaining = Set(probeDisplays().map(\.id))
        let desiredIDs = Set(machine.desiredStreams(hasPermission: hasScreenCapturePermission).keys)
        if VirtualDisplayMultiStateMachine.isExpectedTeardownStop(
            stoppedDisplayID: displayID,
            remainingOnlineVirtualIDs: remaining,
            desiredStreamIDs: desiredIDs,
            isIntentionalStop: intentionalStops.contains(displayID)
        ) {
            refreshDisplaysImmediately()
            return
        }

        clearCachedFrame(for: displayID)
        machine.markStreamError(error.localizedDescription, for: displayID)
        publishState()
    }

    private func publishState() {
        if virtualDisplays != machine.displays {
            virtualDisplays = machine.displays
        }
        if openWindows != machine.openWindows {
            openWindows = machine.openWindows
        }
        if popoverStreamStates != machine.popoverStreamStates {
            popoverStreamStates = machine.popoverStreamStates
        }
        if isPopoverOpen != machine.isPopoverOpen {
            isPopoverOpen = machine.isPopoverOpen
        }
    }
}
