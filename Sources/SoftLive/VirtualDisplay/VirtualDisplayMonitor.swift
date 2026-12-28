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

/// Event-driven native macOS virtual display detector and live preview stream controller.
/// Uses `CGDisplayRegisterReconfigurationCallback` + `NSApplication.didChangeScreenParametersNotification`
/// with 150 ms debouncing (zero polling, zero CPU when idle) and never auto-opens preview windows or
/// prompts for Screen Recording permission on detection.
@Observable
final class VirtualDisplayMonitor {
    static let reconfigurationDebounce: Duration = .milliseconds(150)
    static let occlusionPauseDelay: Duration = .seconds(2)

    private(set) var virtualDisplays: [VirtualDisplayInfo] = []
    private(set) var selectedDisplayID: CGDirectDisplayID?
    private(set) var isPreviewOpen = false
    private(set) var streamState: VirtualDisplayStreamState = .idle
    private(set) var hasScreenCapturePermission: Bool = ShotCaptureEngine.hasPermission()

    var hasVirtualDisplays: Bool { !virtualDisplays.isEmpty }

    var selectedDisplay: VirtualDisplayInfo? {
        guard let selectedDisplayID else { return virtualDisplays.first }
        return virtualDisplays.first { $0.id == selectedDisplayID } ?? virtualDisplays.first
    }

    /// Direct GPU-frame delivery sink registered by the preview window (never goes through `@Observable`).
    @ObservationIgnored var onFrame: ((VirtualDisplayFrame) -> Void)?
    /// Direct clear-frame callback invoked on close/teardown to release `CALayer.contents = nil`.
    @ObservationIgnored var onClearFrame: (() -> Void)?
    /// Optional provider returning the preview panel's `CGWindowID` to exclude from capture.
    @ObservationIgnored var previewWindowIDProvider: (() -> CGWindowID?)?

    @ObservationIgnored private let preferences: Preferences
    @ObservationIgnored private let engine = VirtualDisplayStreamEngine()
    @ObservationIgnored private let probeDisplays: () -> [VirtualDisplayInfo]
    @ObservationIgnored private let permissionChecker: () -> Bool
    @ObservationIgnored private let permissionRequester: () -> Bool
    @ObservationIgnored private var transition = VirtualDisplayStateTransition()

    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var isMonitoringEvents = false
    @ObservationIgnored private var isIntentionalStop = false
    @ObservationIgnored private var lastStreamedDisplayID: CGDirectDisplayID?
    @ObservationIgnored private var reconfigurationTrampoline: DisplayReconfigurationTrampoline?
    @ObservationIgnored private var screenParamsObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var screenLockObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var screenUnlockObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var preferencesTask: Task<Void, Never>?
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var occlusionTask: Task<Void, Never>?
    @ObservationIgnored private var streamTask: Task<Void, Never>?

    init(
        preferences: Preferences,
        probeDisplays: @escaping () -> [VirtualDisplayInfo] = { VirtualDisplayMonitor.probeOnlineVirtualDisplays() },
        permissionChecker: @escaping () -> Bool = { ShotCaptureEngine.hasPermission() },
        permissionRequester: @escaping () -> Bool = { ShotCaptureEngine.requestPermission() }
    ) {
        self.preferences = preferences
        self.probeDisplays = probeDisplays
        self.permissionChecker = permissionChecker
        self.permissionRequester = permissionRequester
        self.hasScreenCapturePermission = permissionChecker()

        engine.onFrame = { [weak self] frame in
            guard let self else { return }
            if self.transition.streamState != .streaming {
                self.transition.streamState = .streaming
                self.publishState()
            }
            self.onFrame?(frame)
        }
        engine.onStreamStopped = { [weak self] stoppedID, error in
            self?.handleEngineUnexpectedStop(displayID: stoppedID, error: error)
        }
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

    /// Tears down all event observers, pending tasks, and active capture streams.
    func stop() {
        isStarted = false
        preferencesTask?.cancel()
        preferencesTask = nil
        stopEventMonitoring()
        cancelRuntimeTasks()
        isIntentionalStop = true
        engine.stop()
        isIntentionalStop = false
        _ = transition.disableAll()
        onClearFrame?()
        publishState()
    }

    // MARK: - User Actions (Never Auto-Triggered)

    func togglePreview() {
        if isPreviewOpen {
            closePreview()
        } else {
            openPreview()
        }
    }

    func openPreview() {
        guard preferences.enablesVirtualDisplayMonitor else { return }
        refreshDisplaysImmediately()
        guard transition.hasVirtualDisplays else { return }

        var granted = refreshPermissionStatus()
        if !granted {
            _ = permissionRequester()
            granted = refreshPermissionStatus()
        }
        let effect = transition.openPreview(hasPermission: granted)
        publishState()
        execute(effect)
    }

    func closePreview() {
        occlusionTask?.cancel()
        occlusionTask = nil
        let effect = transition.closePreview()
        publishState()
        execute(effect)
    }

    func selectDisplay(_ id: CGDirectDisplayID) {
        let granted = refreshPermissionStatus()
        let effect = transition.selectDisplay(id, hasPermission: granted)
        publishState()
        execute(effect)
    }

    func cycleNextDisplay() {
        guard virtualDisplays.count >= 2 else { return }
        if let current = selectedDisplayID,
           let idx = virtualDisplays.firstIndex(where: { $0.id == current })
        {
            let next = virtualDisplays[(idx + 1) % virtualDisplays.count]
            selectDisplay(next.id)
        } else if let first = virtualDisplays.first {
            selectDisplay(first.id)
        }
    }

    func retryStream() {
        guard isPreviewOpen else { return }
        var granted = refreshPermissionStatus()
        if !granted {
            _ = permissionRequester()
            granted = refreshPermissionStatus()
        }
        let effect = transition.openPreview(hasPermission: granted)
        publishState()
        execute(effect)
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

    /// Updates preview occlusion / miniaturization state for automatic 2-second stream pause.
    func setPreviewOccluded(_ occluded: Bool) {
        guard isPreviewOpen else { return }
        if occluded {
            guard !transition.isOccluded else { return }
            transition.isOccluded = true
            occlusionTask?.cancel()
            occlusionTask = Task { [weak self] in
                try? await Task.sleep(for: Self.occlusionPauseDelay)
                guard let self, !Task.isCancelled else { return }
                let effect = self.transition.handleOcclusionTimeout()
                self.publishState()
                self.execute(effect)
            }
        } else {
            occlusionTask?.cancel()
            occlusionTask = nil
            let granted = refreshPermissionStatus()
            let effect = transition.handleBecameVisible(hasPermission: granted)
            publishState()
            execute(effect)
        }
    }

    /// Immediately re-probes online virtual displays (used on startup, open, and stream stop).
    func refreshDisplaysImmediately() {
        debounceTask?.cancel()
        debounceTask = nil
        let previousInfo = transition.selectedDisplay
        let detected = preferences.enablesVirtualDisplayMonitor ? probeDisplays() : []
        let effect = transition.syncDisplays(detected, isEnabled: preferences.enablesVirtualDisplayMonitor)
        publishState()

        if effect != .none {
            execute(effect)
            return
        }

        // If the streamed virtual display changed resolution in place, restart the stream at the new 1:1 size.
        if transition.isPreviewOpen,
           transition.streamState == .streaming || transition.streamState == .starting,
           let prev = previousInfo,
           let current = transition.selectedDisplay,
           prev.id == current.id,
           (prev.pixelWidth != current.pixelWidth || prev.pixelHeight != current.pixelHeight)
        {
            execute(.startStream(current.id))
        }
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
                    refreshRate: mode?.refreshRate ?? 60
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

    // MARK: - Event Subscriptions & Debouncing

    private func applyEnabledState(_ enabled: Bool) {
        if enabled {
            startEventMonitoring()
            refreshDisplaysImmediately()
        } else {
            stopEventMonitoring()
            cancelRuntimeTasks()
            isIntentionalStop = true
            engine.stop()
            isIntentionalStop = false
            let effect = transition.disableAll()
            publishState()
            execute(effect)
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

    private func scheduleDebouncedRefresh() {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: Self.reconfigurationDebounce)
            guard let self, !Task.isCancelled else { return }
            self.refreshDisplaysImmediately()
        }
    }

    private func handleScreenLocked() {
        occlusionTask?.cancel()
        occlusionTask = nil
        let effect = transition.handleScreenLocked()
        publishState()
        execute(effect)
    }

    private func handleScreenUnlocked() {
        let granted = refreshPermissionStatus()
        let effect = transition.handleScreenUnlocked(hasPermission: granted)
        publishState()
        execute(effect)
    }

    // MARK: - Stream Execution & Dual-Insurance Teardown

    private func execute(_ effect: VirtualDisplayStateTransition.Effect) {
        switch effect {
        case .none:
            break

        case .startStream(let displayID):
            startStream(for: displayID)

        case .pauseStreamKeepFrame:
            streamTask?.cancel()
            streamTask = nil
            isIntentionalStop = true
            engine.stop()
            isIntentionalStop = false

        case .stopStreamAndClearFrame, .closePreviewAndClearAll:
            occlusionTask?.cancel()
            occlusionTask = nil
            streamTask?.cancel()
            streamTask = nil
            lastStreamedDisplayID = nil
            isIntentionalStop = true
            engine.stop()
            isIntentionalStop = false
            onClearFrame?()
        }
    }

    private func startStream(for displayID: CGDirectDisplayID) {
        streamTask?.cancel()
        streamTask = nil

        if let lastStreamedDisplayID, lastStreamedDisplayID != displayID {
            onClearFrame?()
        }
        lastStreamedDisplayID = displayID

        guard let target = virtualDisplays.first(where: { $0.id == displayID }) else {
            refreshDisplaysImmediately()
            return
        }

        streamTask = Task { [weak self] in
            guard let self else { return }
            let excludedIDs: Set<CGWindowID> = self.previewWindowIDProvider?().map { [$0] } ?? []
            do {
                try await self.engine.start(display: target, excludedWindowIDs: excludedIDs)
                guard !Task.isCancelled else { return }
                if self.transition.isPreviewOpen, self.transition.selectedDisplayID == displayID {
                    if self.transition.streamState == .starting {
                        self.transition.streamState = .streaming
                        self.publishState()
                    }
                }
            } catch is CancellationError {
                return
            } catch VirtualDisplayStreamError.permissionDenied {
                guard !Task.isCancelled else { return }
                self.hasScreenCapturePermission = false
                self.transition.streamState = .needsPermission
                self.publishState()
            } catch VirtualDisplayStreamError.displayUnavailable {
                guard !Task.isCancelled else { return }
                self.refreshDisplaysImmediately()
            } catch {
                guard !Task.isCancelled else { return }
                let remaining = Set(self.probeDisplays().map(\.id))
                if VirtualDisplayStateTransition.isExpectedTeardownStop(
                    stoppedDisplayID: displayID,
                    remainingOnlineVirtualIDs: remaining,
                    isPreviewOpen: self.transition.isPreviewOpen,
                    isIntentionalStop: self.isIntentionalStop
                ) {
                    self.refreshDisplaysImmediately()
                    return
                }
                self.transition.streamState = .error(error.localizedDescription)
                self.publishState()
            }
        }
    }

    private func handleEngineUnexpectedStop(displayID: CGDirectDisplayID, error: any Error) {
        let remaining = Set(probeDisplays().map(\.id))
        if VirtualDisplayStateTransition.isExpectedTeardownStop(
            stoppedDisplayID: displayID,
            remainingOnlineVirtualIDs: remaining,
            isPreviewOpen: transition.isPreviewOpen,
            isIntentionalStop: isIntentionalStop
        ) {
            // Dual-insurance idempotent teardown: virtual display was destroyed or preview closed.
            refreshDisplaysImmediately()
            return
        }

        // Unexpected stop while the virtual display is still online: surface non-intrusive inline state.
        onClearFrame?()
        transition.streamState = .error(error.localizedDescription)
        publishState()
    }

    private func cancelRuntimeTasks() {
        debounceTask?.cancel()
        debounceTask = nil
        occlusionTask?.cancel()
        occlusionTask = nil
        streamTask?.cancel()
        streamTask = nil
    }

    private func publishState() {
        if virtualDisplays != transition.displays {
            virtualDisplays = transition.displays
        }
        if selectedDisplayID != transition.selectedDisplayID {
            selectedDisplayID = transition.selectedDisplayID
        }
        if isPreviewOpen != transition.isPreviewOpen {
            isPreviewOpen = transition.isPreviewOpen
        }
        if streamState != transition.streamState {
            streamState = transition.streamState
        }
    }
}
