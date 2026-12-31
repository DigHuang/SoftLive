import AppKit
import CoreGraphics
import Observation
import QuartzCore
import SwiftUI

/// Coordinates parallel per-display floating preview panels (`[CGDirectDisplayID: VirtualDisplayPreviewPanel]`).
/// Zero windows, layers, or observers remain allocated for any closed or removed virtual display.
final class VirtualDisplayPreviewCoordinator {
    private let monitor: VirtualDisplayMonitor
    private let preferences: Preferences

    private var panels: [CGDirectDisplayID: VirtualDisplayPreviewPanel] = [:]
    private var lastAppliedPresets: [CGDirectDisplayID: VirtualDisplayPreviewPreset] = [:]
    private var lastPixelSizes: [CGDirectDisplayID: CGSize] = [:]
    private var observeTask: Task<Void, Never>?
    private var screenObserver: (any NSObjectProtocol)?

    init(monitor: VirtualDisplayMonitor, preferences: Preferences) {
        self.monitor = monitor
        self.preferences = preferences

        monitor.previewWindowIDsProvider = { [weak self] in
            guard let self else { return [] }
            return Set(self.panels.values.compactMap(\.shotWindowID))
        }
        monitor.onBringWindowToFront = { [weak self] displayID in
            self?.panels[displayID]?.orderFrontRegardless()
        }
        monitor.onResetWindowPosition = { [weak self] displayID in
            self?.panels[displayID]?.resetToDefaultPosition()
        }

        observeTask = Task { [weak self] in
            for await _ in Observations({
                (
                    monitor.virtualDisplays,
                    monitor.openWindows,
                    monitor.cursorDisplayID,
                    L10n.resolved
                )
            }) {
                guard let self else { return }
                self.reconcile()
            }
        }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                for panel in self.panels.values {
                    panel.clampToPhysicalDisplays()
                }
            }
        }
    }

    isolated deinit {
        observeTask?.cancel()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        monitor.previewWindowIDsProvider = nil
        monitor.onBringWindowToFront = nil
        monitor.onResetWindowPosition = nil
        tearDownAllPanels()
    }

    private func reconcile() {
        let displaysByID = Dictionary(uniqueKeysWithValues: monitor.virtualDisplays.map { ($0.id, $0) })
        let desiredIDs = Set(monitor.openWindows.keys).intersection(displaysByID.keys)

        // 1. Tear down any panel whose window was closed or whose virtual display went offline.
        for existingID in Array(panels.keys) where !desiredIDs.contains(existingID) {
            tearDownPanel(for: existingID)
        }

        // 2. Create or update each open desktop preview window independently.
        let orderedOpenDisplays = monitor.virtualDisplays.filter { desiredIDs.contains($0.id) }
        for display in orderedOpenDisplays {
            guard let session = monitor.openWindows[display.id] else { continue }

            let panel: VirtualDisplayPreviewPanel
            if let existing = panels[display.id] {
                panel = existing
            } else {
                let cascadeIndex = panels.count
                let created = VirtualDisplayPreviewPanel(
                    monitor: monitor,
                    display: display,
                    session: session,
                    cascadeIndex: cascadeIndex
                )
                panels[display.id] = created
                lastAppliedPresets[display.id] = session.preset
                lastPixelSizes[display.id] = display.pixelSize
                created.orderFrontRegardless()
                panel = created
            }

            panel.applyAlwaysOnTop(session.alwaysOnTop)
            panel.applyOpacity(session.opacity)
            panel.applyCursorInside(monitor.cursorDisplayID == display.id)

            let pixelSizeChanged = lastPixelSizes[display.id] != display.pixelSize
            let presetChanged = lastAppliedPresets[display.id] != session.preset
            if pixelSizeChanged {
                lastPixelSizes[display.id] = display.pixelSize
                lastAppliedPresets[display.id] = session.preset
                panel.updateDisplayGeometry(display, applyPreset: session.preset)
            } else if presetChanged {
                lastAppliedPresets[display.id] = session.preset
                panel.applySizePreset(session.preset, for: display)
            }

            panel.refreshChrome(display: display, session: session, isCursorInside: monitor.cursorDisplayID == display.id)
        }
    }

    private func tearDownPanel(for displayID: CGDirectDisplayID) {
        lastAppliedPresets.removeValue(forKey: displayID)
        lastPixelSizes.removeValue(forKey: displayID)
        guard let panel = panels.removeValue(forKey: displayID) else { return }
        panel.tearDown()
    }

    private func tearDownAllPanels() {
        for id in Array(panels.keys) {
            tearDownPanel(for: id)
        }
    }
}

/// Read-only borderless non-activating floating panel rendering a live 60 fps zero-copy
/// `IOSurface` preview of one software virtual display. Supports Freeze Frame (`Space`),
/// always-on corner identity badge, debounced hover controls, DeskPad-style cursor highlight,
/// per-display remembered placement, and strict physical-screen clamping.
final class VirtualDisplayPreviewPanel: NSPanel, NSWindowDelegate {
    private let monitor: VirtualDisplayMonitor
    private var currentDisplay: VirtualDisplayInfo
    private var currentSession: VirtualDisplayWindowSession
    private let canvasView: VirtualDisplayCanvasView
    private let sinkID = UUID()
    private var enforcedMinSize: NSSize
    private var isAdjustingFrame = false
    private var isTornDown = false
    private var occlusionObserver: (any NSObjectProtocol)?
    private var miniaturizeObserver: (any NSObjectProtocol)?
    private var deminiaturizeObserver: (any NSObjectProtocol)?

    override var minSize: NSSize {
        get { enforcedMinSize }
        set { super.minSize = enforcedMinSize }
    }

    override var contentMinSize: NSSize {
        get { enforcedMinSize }
        set { super.contentMinSize = enforcedMinSize }
    }

    override var canBecomeKey: Bool { true }

    init(
        monitor: VirtualDisplayMonitor,
        display: VirtualDisplayInfo,
        session: VirtualDisplayWindowSession,
        cascadeIndex: Int
    ) {
        self.monitor = monitor
        self.currentDisplay = display
        self.currentSession = session
        self.enforcedMinSize = VirtualDisplayPreviewLayout.minimumSize(forAspectRatio: display.aspectRatio)
        self.canvasView = VirtualDisplayCanvasView(monitor: monitor, display: display, session: session)

        let virtualIDs = Set(monitor.virtualDisplays.map(\.id))
        let physicalDescriptors = Self.physicalScreenDescriptors(virtualIDs: virtualIDs)
        let preferredPhysical = Self.preferredPhysicalScreen(from: physicalDescriptors)
        let initialFrame = VirtualDisplayPreviewLayout.resolvedInitialFrame(
            for: display,
            savedFrame: monitor.savedFrame(for: display),
            preset: session.preset,
            hostScaleFactor: preferredPhysical.backingScaleFactor,
            physicalVisibleFrames: physicalDescriptors.map(\.visibleFrame),
            preferredPhysicalFrame: preferredPhysical.visibleFrame,
            cascadeIndex: cascadeIndex
        )

        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )

        configureShotFloatingPanel(
            level: session.alwaysOnTop ? .floating : .normal,
            collectionBehavior: [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle],
            hasShadow: true
        )
        isMovableByWindowBackground = false
        alphaValue = CGFloat(min(max(session.opacity, 0.4), 1.0))
        contentAspectRatio = NSSize(width: max(1, display.pixelWidth), height: max(1, display.pixelHeight))
        super.minSize = enforcedMinSize
        super.contentMinSize = enforcedMinSize
        delegate = self

        canvasView.owner = self
        canvasView.frame = NSRect(origin: .zero, size: initialFrame.size)
        canvasView.autoresizingMask = [.width, .height]
        contentView = canvasView
        setFrame(initialFrame, display: true)

        installVisibilityObservers()

        monitor.registerFrameSink(
            for: display.id,
            id: sinkID,
            onFrame: { [weak self] frame in
                self?.canvasView.deliverFrame(frame)
            },
            onClear: { [weak self] in
                self?.canvasView.clearFrame()
            }
        )
    }

    isolated deinit {
        tearDown()
    }

    func refreshChrome(
        display: VirtualDisplayInfo,
        session: VirtualDisplayWindowSession,
        isCursorInside: Bool
    ) {
        currentDisplay = display
        currentSession = session
        canvasView.refreshChrome(display: display, session: session, isCursorInside: isCursorInside)
    }

    func applyAlwaysOnTop(_ alwaysOnTop: Bool) {
        let targetLevel: NSWindow.Level = alwaysOnTop ? .floating : .normal
        if level != targetLevel {
            level = targetLevel
        }
    }

    func applyOpacity(_ opacity: Double) {
        let clamped = CGFloat(min(max(opacity, 0.4), 1.0))
        if abs(alphaValue - clamped) > 0.005 {
            alphaValue = clamped
        }
    }

    func applyCursorInside(_ isInside: Bool) {
        canvasView.setCursorInside(isInside)
    }

    func updateDisplayGeometry(_ display: VirtualDisplayInfo, applyPreset preset: VirtualDisplayPreviewPreset) {
        currentDisplay = display
        enforcedMinSize = VirtualDisplayPreviewLayout.minimumSize(forAspectRatio: display.aspectRatio)
        contentAspectRatio = NSSize(width: max(1, display.pixelWidth), height: max(1, display.pixelHeight))
        super.minSize = enforcedMinSize
        super.contentMinSize = enforcedMinSize
        applySizePreset(preset, for: display)
    }

    func applySizePreset(_ preset: VirtualDisplayPreviewPreset, for display: VirtualDisplayInfo) {
        let virtualIDs = Set(monitor.virtualDisplays.map(\.id))
        let physical = Self.physicalScreenDescriptors(virtualIDs: virtualIDs)
        let hostScreen = currentPhysicalScreenDescriptor(from: physical)
        let newSize = VirtualDisplayPreviewLayout.previewSize(
            for: preset,
            virtualPixelSize: display.pixelSize,
            hostScaleFactor: hostScreen.backingScaleFactor,
            physicalVisibleFrame: hostScreen.visibleFrame
        )
        let centered = NSRect(
            x: round(frame.midX - newSize.width / 2),
            y: round(frame.midY - newSize.height / 2),
            width: newSize.width,
            height: newSize.height
        )
        let clamped = VirtualDisplayPreviewLayout.clampToPhysicalScreens(
            centered,
            physicalVisibleFrames: physical.map(\.visibleFrame)
        )
        setClampedFrame(clamped)
        monitor.saveFrame(clamped, for: display)
    }

    func resetToDefaultPosition() {
        let virtualIDs = Set(monitor.virtualDisplays.map(\.id))
        let physical = Self.physicalScreenDescriptors(virtualIDs: virtualIDs)
        let preferred = Self.preferredPhysicalScreen(from: physical)
        let targetFrame = VirtualDisplayPreviewLayout.resolvedInitialFrame(
            for: currentDisplay,
            savedFrame: nil,
            preset: currentSession.preset,
            hostScaleFactor: preferred.backingScaleFactor,
            physicalVisibleFrames: physical.map(\.visibleFrame),
            preferredPhysicalFrame: preferred.visibleFrame,
            cascadeIndex: 0
        )
        setClampedFrame(targetFrame)
        orderFrontRegardless()
    }

    func clampToPhysicalDisplays() {
        guard !isAdjustingFrame else { return }
        let virtualIDs = Set(monitor.virtualDisplays.map(\.id))
        let physicalFrames = Self.physicalScreenDescriptors(virtualIDs: virtualIDs).map(\.visibleFrame)
        guard !physicalFrames.isEmpty else { return }
        let clamped = VirtualDisplayPreviewLayout.clampToPhysicalScreens(
            frame,
            physicalVisibleFrames: physicalFrames
        )
        if abs(clamped.origin.x - frame.origin.x) > 0.5
            || abs(clamped.origin.y - frame.origin.y) > 0.5
            || abs(clamped.width - frame.width) > 0.5
            || abs(clamped.height - frame.height) > 0.5
        {
            setClampedFrame(clamped)
        }
    }

    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        monitor.unregisterFrameSink(for: currentDisplay.id, id: sinkID)
        removeVisibilityObservers()
        delegate = nil
        canvasView.tearDown()
        orderOut(nil)
        contentView = nil
    }

    // MARK: - Keyboard (Local Panel Controls Only, Never Forwarded to Virtual Display)

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: // Esc
            monitor.closePreview(for: currentDisplay.id)
            return
        case 49: // Space -> Freeze Frame toggle
            monitor.togglePause(for: currentDisplay.id)
            return
        default:
            super.keyDown(with: event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods == .command && chars == "w" {
            monitor.closePreview(for: currentDisplay.id)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - NSWindowDelegate

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let width = max(frameSize.width, enforcedMinSize.width)
        let aspect = max(0.2, currentDisplay.aspectRatio)
        let height = max(enforcedMinSize.height, round(width / aspect))
        return NSSize(width: round(height * aspect), height: height)
    }

    func windowDidMove(_ notification: Notification) {
        clampToPhysicalDisplays()
        if !isAdjustingFrame {
            monitor.saveFrame(frame, for: currentDisplay)
        }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        clampToPhysicalDisplays()
        monitor.saveFrame(frame, for: currentDisplay)
    }

    // MARK: - Visibility & Occlusion Tracking

    private func installVisibilityObservers() {
        removeVisibilityObservers()
        let center = NotificationCenter.default
        occlusionObserver = center.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reportVisibilityState()
            }
        }
        miniaturizeObserver = center.addObserver(
            forName: NSWindow.willMiniaturizeNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.monitor.setPreviewOccluded(true, for: self.currentDisplay.id)
            }
        }
        deminiaturizeObserver = center.addObserver(
            forName: NSWindow.didDeminiaturizeNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reportVisibilityState()
            }
        }
    }

    private func removeVisibilityObservers() {
        let center = NotificationCenter.default
        if let occlusionObserver {
            center.removeObserver(occlusionObserver)
            self.occlusionObserver = nil
        }
        if let miniaturizeObserver {
            center.removeObserver(miniaturizeObserver)
            self.miniaturizeObserver = nil
        }
        if let deminiaturizeObserver {
            center.removeObserver(deminiaturizeObserver)
            self.deminiaturizeObserver = nil
        }
    }

    private func reportVisibilityState() {
        let occluded = isMiniaturized || !occlusionState.contains(.visible)
        monitor.setPreviewOccluded(occluded, for: currentDisplay.id)
    }

    private func setClampedFrame(_ target: CGRect) {
        isAdjustingFrame = true
        setFrame(target, display: true)
        isAdjustingFrame = false
    }

    // MARK: - Physical Screen Resolution (Anti-Hall-of-Mirrors)

    private func currentPhysicalScreenDescriptor(
        from physical: [VirtualDisplayPreviewLayout.ScreenDescriptor]
    ) -> VirtualDisplayPreviewLayout.ScreenDescriptor {
        if let currentID = screen.flatMap(ShotCoordinateMath.screenDisplayID(for:)),
           let matched = physical.first(where: { $0.displayID == currentID })
        {
            return matched
        }
        return Self.preferredPhysicalScreen(from: physical)
    }

    private static func physicalScreenDescriptors(
        virtualIDs: Set<CGDirectDisplayID>
    ) -> [VirtualDisplayPreviewLayout.ScreenDescriptor] {
        let all: [VirtualDisplayPreviewLayout.ScreenDescriptor] = NSScreen.screens.compactMap { screen in
            guard let id = ShotCoordinateMath.screenDisplayID(for: screen) else { return nil }
            return VirtualDisplayPreviewLayout.ScreenDescriptor(
                displayID: id,
                visibleFrame: screen.visibleFrame,
                backingScaleFactor: max(1, screen.backingScaleFactor)
            )
        }
        let filtered = VirtualDisplayPreviewLayout.physicalScreens(from: all, virtualDisplayIDs: virtualIDs)
        if !filtered.isEmpty {
            return filtered
        }
        return [
            VirtualDisplayPreviewLayout.ScreenDescriptor(
                displayID: 0,
                visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 900),
                backingScaleFactor: 2.0
            ),
        ]
    }

    private static func preferredPhysicalScreen(
        from physical: [VirtualDisplayPreviewLayout.ScreenDescriptor]
    ) -> VirtualDisplayPreviewLayout.ScreenDescriptor {
        let mouse = NSEvent.mouseLocation
        if let underCursor = physical.first(where: { $0.visibleFrame.contains(mouse) }) {
            return underCursor
        }
        if let mainID = NSScreen.main.flatMap(ShotCoordinateMath.screenDisplayID(for:)),
           let mainPhysical = physical.first(where: { $0.displayID == mainID })
        {
            return mainPhysical
        }
        return physical[0]
    }
}

// MARK: - Zero-Copy CALayer Video Canvas, Persistent Corner Badge & Debounced Hover Bar

@Observable
private final class VirtualDisplayCanvasState {
    var display: VirtualDisplayInfo
    var session: VirtualDisplayWindowSession
    var isCursorInside = false

    init(display: VirtualDisplayInfo, session: VirtualDisplayWindowSession) {
        self.display = display
        self.session = session
    }
}

private final class VirtualDisplayCanvasView: NSView {
    private static let cornerRadius: CGFloat = 10
    private static let chromeInset: CGFloat = 10
    private static let hoverExitDebounce: Duration = .milliseconds(200)

    weak var owner: VirtualDisplayPreviewPanel?

    private let monitor: VirtualDisplayMonitor
    private let chromeState: VirtualDisplayCanvasState
    private let videoLayer = CALayer()
    private let borderLayer = CALayer()
    private var cornerBadgeHost: FirstMouseHostingView<VirtualDisplayCornerBadgeView>?
    private var topBarHost: FirstMouseHostingView<VirtualDisplayTopBarView>?
    private var statusHost: FirstMouseHostingView<VirtualDisplayStatusOverlayView>?
    private var trackingArea: NSTrackingArea?
    private var hoverExitTask: Task<Void, Never>?
    private var pendingDragEvent: NSEvent?
    private var hasReceivedFrame = false
    private var isMenuOpen = false

    private var isHovered = false {
        didSet {
            guard isHovered != oldValue else { return }
            updateChromeVisibility()
            updateBorderAppearance()
        }
    }

    init(
        monitor: VirtualDisplayMonitor,
        display: VirtualDisplayInfo,
        session: VirtualDisplayWindowSession
    ) {
        self.monitor = monitor
        self.chromeState = VirtualDisplayCanvasState(display: display, session: session)
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = Self.cornerRadius
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(srgbRed: 0.06, green: 0.07, blue: 0.09, alpha: 1.0).cgColor

        videoLayer.contentsGravity = .resizeAspect
        videoLayer.minificationFilter = .trilinear
        videoLayer.magnificationFilter = .linear
        videoLayer.isOpaque = true
        videoLayer.backgroundColor = NSColor(srgbRed: 0.06, green: 0.07, blue: 0.09, alpha: 1.0).cgColor
        layer?.addSublayer(videoLayer)

        borderLayer.cornerRadius = Self.cornerRadius
        borderLayer.borderWidth = 1.0
        borderLayer.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        borderLayer.backgroundColor = NSColor.clear.cgColor
        layer?.addSublayer(borderLayer)

        let badgeHost = FirstMouseHostingView(
            rootView: VirtualDisplayCornerBadgeView(state: chromeState),
            sizingOptions: []
        )
        addSubview(badgeHost)
        self.cornerBadgeHost = badgeHost

        let topBar = FirstMouseHostingView(
            rootView: VirtualDisplayTopBarView(
                state: chromeState,
                onTogglePause: { [weak self] in
                    guard let self else { return }
                    self.monitor.togglePause(for: self.chromeState.display.id)
                },
                onOpenSizeMenu: { [weak self] in
                    self?.presentDisplaySettingsMenu()
                },
                onTogglePin: { [weak self] in
                    guard let self else { return }
                    self.monitor.setAlwaysOnTop(!self.chromeState.session.alwaysOnTop, for: self.chromeState.display.id)
                },
                onClose: { [weak self] in
                    guard let self else { return }
                    self.monitor.closePreview(for: self.chromeState.display.id)
                }
            ),
            sizingOptions: []
        )
        topBar.isHidden = true
        addSubview(topBar)
        self.topBarHost = topBar

        let statusOverlay = FirstMouseHostingView(
            rootView: VirtualDisplayStatusOverlayView(
                state: chromeState,
                onOpenSettings: { [weak monitor] in monitor?.openScreenRecordingSettings() },
                onRetry: { [weak self] in
                    guard let self else { return }
                    self.monitor.retryStream(for: self.chromeState.display.id)
                }
            ),
            sizingOptions: []
        )
        statusOverlay.isHidden = true
        addSubview(statusOverlay)
        self.statusHost = statusOverlay

        refreshChrome(display: display, session: session, isCursorInside: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func deliverFrame(_ frame: VirtualDisplayFrame) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.contents = frame.contents
        CATransaction.commit()

        if !hasReceivedFrame {
            hasReceivedFrame = true
            updateChromeVisibility()
        }
    }

    func clearFrame() {
        hasReceivedFrame = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.contents = nil
        CATransaction.commit()
        updateChromeVisibility()
    }

    func setCursorInside(_ isInside: Bool) {
        guard chromeState.isCursorInside != isInside else { return }
        chromeState.isCursorInside = isInside
        updateBorderAppearance()
        layoutOverlays()
    }

    func refreshChrome(
        display: VirtualDisplayInfo,
        session: VirtualDisplayWindowSession,
        isCursorInside: Bool
    ) {
        if chromeState.display != display { chromeState.display = display }
        if chromeState.session != session { chromeState.session = session }
        if chromeState.isCursorInside != isCursorInside { chromeState.isCursorInside = isCursorInside }
        updateChromeVisibility()
        updateBorderAppearance()
        layoutOverlays()
    }

    func tearDown() {
        hoverExitTask?.cancel()
        hoverExitTask = nil
        clearFrame()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func layout() {
        super.layout()
        CALayer.shotWithoutAnimation {
            videoLayer.frame = bounds
            borderLayer.frame = bounds
        }
        layoutOverlays()
    }

    override func mouseEntered(with event: NSEvent) {
        hoverExitTask?.cancel()
        hoverExitTask = nil
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        guard !isMenuOpen else { return }
        hoverExitTask?.cancel()
        hoverExitTask = Task { [weak self] in
            try? await Task.sleep(for: Self.hoverExitDebounce)
            guard let self, !Task.isCancelled, !self.isMenuOpen else { return }
            self.isHovered = false
        }
    }

    override func mouseDown(with event: NSEvent) {
        // Read-only preview: clicks on canvas never forward to the virtual display; allow focus (Space/⌘W) and drag.
        window?.makeKey()
        pendingDragEvent = event
    }

    override func mouseDragged(with event: NSEvent) {
        guard let downEvent = pendingDragEvent else { return }
        let dx = event.locationInWindow.x - downEvent.locationInWindow.x
        let dy = event.locationInWindow.y - downEvent.locationInWindow.y
        guard hypot(dx, dy) >= 3 else { return }
        pendingDragEvent = nil
        window?.performDrag(with: downEvent)
    }

    override func mouseUp(with event: NSEvent) {
        pendingDragEvent = nil
    }

    override func rightMouseDown(with event: NSEvent) {
        let menu = buildContextMenu()
        isMenuOpen = true
        NSMenu.popUpContextMenu(menu, with: event, for: self)
        isMenuOpen = false
        syncHoverAfterMenu()
    }

    private func buildContextMenu() -> NSMenu {
        let displayID = chromeState.display.id
        let session = chromeState.session
        let currentOpacity = Int((session.opacity * 100).rounded())

        let entries: [FrostMenuEntry] = [
            .item(
                title: session.isUserPaused
                    ? L10n.tr("继续实时预览 (Space)", "Resume Live Preview (Space)")
                    : L10n.tr("暂停定格 (Space)", "Freeze Frame (Space)")
            ) { [weak self] in
                self?.monitor.togglePause(for: displayID)
            },
            .separator,
            .submenu(
                title: L10n.tr("窗口尺寸", "Window Size"),
                entries: VirtualDisplayPreviewPreset.allCases.map { preset in
                    .item(title: preset.displayName, isSelected: preset == session.preset) { [weak self] in
                        self?.monitor.setPreset(preset, for: displayID)
                    }
                }
            ),
            .submenu(
                title: L10n.tr("透明度", "Opacity"),
                entries: VirtualDisplayPreviewLayout.opacityOptions.map { percent in
                    .item(title: "\(percent)%", isSelected: currentOpacity == percent) { [weak self] in
                        self?.monitor.setOpacity(Double(percent) / 100.0, for: displayID)
                    }
                }
            ),
            .item(
                title: L10n.tr("始终置顶", "Always on Top"),
                isSelected: session.alwaysOnTop
            ) { [weak self] in
                self?.monitor.setAlwaysOnTop(!session.alwaysOnTop, for: displayID)
            },
            .item(title: L10n.tr("归位到主屏", "Reset Position")) { [weak self] in
                self?.monitor.recenterPreview(for: displayID)
            },
            .separator,
            .item(title: L10n.tr("隐藏预览窗 (⌘W)", "Hide Preview (⌘W)")) { [weak self] in
                self?.monitor.closePreview(for: displayID)
            },
        ]
        return FrostDropdownLayout.buildMenu(entries: entries, font: nil)
    }

    private func presentDisplaySettingsMenu() {
        let displayID = chromeState.display.id
        let session = chromeState.session
        let currentOpacity = Int((session.opacity * 100).rounded())

        var entries: [FrostMenuEntry] = VirtualDisplayPreviewPreset.allCases.map { preset in
            .item(title: preset.displayName, isSelected: preset == session.preset) { [weak self] in
                self?.monitor.setPreset(preset, for: displayID)
            }
        }
        entries.append(contentsOf: [
            .separator,
            .submenu(
                title: L10n.tr("透明度", "Opacity"),
                entries: VirtualDisplayPreviewLayout.opacityOptions.map { percent in
                    .item(title: "\(percent)%", isSelected: currentOpacity == percent) { [weak self] in
                        self?.monitor.setOpacity(Double(percent) / 100.0, for: displayID)
                    }
                }
            ),
            .item(title: L10n.tr("归位到主屏", "Reset Position")) { [weak self] in
                self?.monitor.recenterPreview(for: displayID)
            },
        ])

        let menu = FrostDropdownLayout.buildMenu(entries: entries, font: nil)
        isMenuOpen = true
        if let bar = topBarHost {
            let anchor = NSPoint(x: bar.frame.midX - 50, y: bar.frame.minY - 6)
            menu.popUp(positioning: nil, at: anchor, in: self)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
        isMenuOpen = false
        syncHoverAfterMenu()
    }

    private func syncHoverAfterMenu() {
        guard let window else {
            isHovered = false
            return
        }
        let local = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        isHovered = bounds.contains(local)
    }

    private func updateChromeVisibility() {
        let shouldShowStatus: Bool
        switch chromeState.session.streamState {
        case .needsPermission, .error:
            shouldShowStatus = true
        case .starting:
            shouldShowStatus = !hasReceivedFrame
        case .idle, .streaming, .pausedByUser, .pausedForOcclusion:
            shouldShowStatus = false
        }
        let showExpandedBar = isHovered || shouldShowStatus
        statusHost?.isHidden = !shouldShowStatus
        topBarHost?.isHidden = !showExpandedBar
        cornerBadgeHost?.isHidden = showExpandedBar
    }

    private func updateBorderAppearance() {
        let isCursorIn = chromeState.isCursorInside
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.14)
        if isCursorIn {
            // DeskPad-style vivid system accent border when the hardware pointer enters this virtual display.
            borderLayer.borderWidth = 2.75
            borderLayer.borderColor = NSColor.controlAccentColor.cgColor
        } else if isHovered {
            borderLayer.borderWidth = 1.5
            borderLayer.borderColor = SoftLiveTheme.accentNSColor.withAlphaComponent(0.68).cgColor
        } else {
            borderLayer.borderWidth = 1.0
            borderLayer.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        }
        CATransaction.commit()
    }

    private func layoutOverlays() {
        if let cornerBadgeHost {
            let fitted = cornerBadgeHost.measureFittingSize()
            let maxWidth = max(80, bounds.width - Self.chromeInset * 2)
            let width = min(ceil(fitted.width), maxWidth)
            let height = max(22, ceil(fitted.height))
            cornerBadgeHost.frame = NSRect(
                x: Self.chromeInset,
                y: max(Self.chromeInset, bounds.height - height - Self.chromeInset),
                width: width,
                height: height
            )
        }

        if let topBarHost {
            let fitted = topBarHost.measureFittingSize()
            let maxWidth = max(140, bounds.width - Self.chromeInset * 2)
            let width = min(ceil(fitted.width), maxWidth)
            let height = max(32, ceil(fitted.height))
            topBarHost.frame = NSRect(
                x: round((bounds.width - width) / 2),
                y: max(Self.chromeInset, bounds.height - height - Self.chromeInset),
                width: width,
                height: height
            )
        }

        if let statusHost {
            let fitted = statusHost.measureFittingSize()
            let width = min(max(180, ceil(fitted.width)), max(180, bounds.width - 32))
            let height = max(44, ceil(fitted.height))
            statusHost.frame = NSRect(
                x: round((bounds.width - width) / 2),
                y: round((bounds.height - height) / 2),
                width: width,
                height: height
            )
        }
    }
}

// MARK: - Dark Frost Corner Identity Badge, Expanded Hover Bar & Inline Status Card
// Strictly avoids `.glassEffect` inside opaque video canvases (see `LESSONS.md`).

private struct VirtualDisplayCornerBadgeView: View {
    let state: VirtualDisplayCanvasState

    private var isPaused: Bool {
        state.session.isUserPaused || state.session.streamState.isPaused
    }

    var body: some View {
        HStack(spacing: 5) {
            if isPaused {
                Image(systemName: "pause.fill")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(SoftLiveTheme.warning)
            } else {
                Circle()
                    .fill(state.session.streamState == .streaming ? Color.green : SoftLiveTheme.warning)
                    .frame(width: 6, height: 6)
            }

            Text(state.display.name)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.tail)

            if state.isCursorInside {
                Image(systemName: "cursorarrow")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(SoftLiveTheme.accent)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(ShotSharedPalette.darkFrostPillSurface.opacity(0.82), in: Capsule())
        .overlay {
            Capsule().strokeBorder(
                state.isCursorInside ? SoftLiveTheme.accent.opacity(0.75) : ShotSharedPalette.darkFrostBorder,
                lineWidth: state.isCursorInside ? 0.75 : 0.5
            )
        }
        .allowsHitTesting(false)
    }
}

private struct VirtualDisplayTopBarView: View {
    let state: VirtualDisplayCanvasState
    let onTogglePause: () -> Void
    let onOpenSizeMenu: () -> Void
    let onTogglePin: () -> Void
    let onClose: () -> Void

    @State private var hoveredID: String?

    private var isPaused: Bool {
        state.session.isUserPaused
    }

    private var statusDotColor: Color {
        switch state.session.streamState {
        case .streaming: .green
        case .starting, .pausedByUser, .pausedForOcclusion: SoftLiveTheme.warning
        case .needsPermission, .error: ShotSharedPalette.recordCrimson
        case .idle: Color.white.opacity(0.45)
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            HStack(spacing: 6) {
                if isPaused {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(SoftLiveTheme.warning)
                } else {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 6.5, height: 6.5)
                }

                Text(state.display.name)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.94))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(state.display.resolutionLabel)
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.65))
                    .lineLimit(1)
                    .fixedSize()

                if state.isCursorInside {
                    Image(systemName: "cursorarrow")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(SoftLiveTheme.accent)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 2)

            ShotDarkFrostDivider(height: 14, horizontalPadding: 1)

            ShotDarkFrostIconButton(
                id: "pause",
                hoveredID: $hoveredID,
                symbol: isPaused ? "play.fill" : "pause.fill",
                symbolSize: 10.5,
                diameter: 24,
                xOffset: isPaused ? 0.5 : 0,
                idleOpacity: 0.92,
                brightenOnHover: true,
                tone: isPaused ? .active : .standard(hoverOpacity: 0.14),
                help: isPaused
                    ? L10n.tr("继续实时预览 (Space)", "Resume Live Preview (Space)")
                    : L10n.tr("暂停定格 (Space)", "Freeze Frame (Space)"),
                action: onTogglePause
            )

            ShotDarkFrostIconButton(
                id: "size",
                hoveredID: $hoveredID,
                symbol: "aspectratio",
                symbolSize: 11.5,
                diameter: 24,
                idleOpacity: 0.90,
                brightenOnHover: true,
                tone: .standard(hoverOpacity: 0.14),
                help: L10n.tr("尺寸预设与透明度", "Size Preset & Opacity"),
                action: onOpenSizeMenu
            )

            ShotDarkFrostIconButton(
                id: "pin",
                hoveredID: $hoveredID,
                symbol: state.session.alwaysOnTop ? "pin.fill" : "pin",
                symbolSize: 11.5,
                diameter: 24,
                idleOpacity: 0.90,
                brightenOnHover: true,
                tone: state.session.alwaysOnTop ? .active : .standard(hoverOpacity: 0.14),
                help: state.session.alwaysOnTop
                    ? L10n.tr("取消置顶", "Disable Always on Top")
                    : L10n.tr("始终置顶", "Always on Top"),
                action: onTogglePin
            )

            ShotDarkFrostIconButton(
                id: "close",
                hoveredID: $hoveredID,
                symbol: "xmark",
                symbolSize: 11.5,
                diameter: 24,
                idleOpacity: 0.90,
                brightenOnHover: true,
                tone: .standard(hoverOpacity: 0.14),
                help: L10n.tr("隐藏预览 (⌘W / Esc)", "Hide Preview (⌘W / Esc)"),
                action: onClose
            )
        }
        .padding(4)
        .background(ShotSharedPalette.darkFrostPillSurface, in: Capsule())
        .overlay {
            Capsule().strokeBorder(ShotSharedPalette.darkFrostBorder, lineWidth: 0.5)
        }
    }
}

private struct VirtualDisplayStatusOverlayView: View {
    let state: VirtualDisplayCanvasState
    let onOpenSettings: () -> Void
    let onRetry: () -> Void

    @State private var hoveredAction: String?

    var body: some View {
        Group {
            switch state.session.streamState {
            case .needsPermission:
                VStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.shield")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(SoftLiveTheme.warning)
                        Text(L10n.tr("需要「屏幕录制」权限", "Screen Recording Permission Needed"))
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.95))
                            .lineLimit(1)
                    }

                    HStack(spacing: 8) {
                        pillAction(
                            id: "settings",
                            title: L10n.tr("打开系统设置", "Open Settings"),
                            prominent: true,
                            action: onOpenSettings
                        )

                        pillAction(
                            id: "retry",
                            title: L10n.tr("重试", "Retry"),
                            prominent: false,
                            action: onRetry
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(ShotSharedPalette.darkFrostPillSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(ShotSharedPalette.darkFrostBorder, lineWidth: 0.75)
                }

            case .error(let message):
                VStack(spacing: 8) {
                    Text(message)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.88))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)

                    pillAction(
                        id: "retry-error",
                        title: L10n.tr("重新连接", "Reconnect"),
                        prominent: true,
                        action: onRetry
                    )
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(ShotSharedPalette.darkFrostPillSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(ShotSharedPalette.darkFrostBorder, lineWidth: 0.75)
                }

            case .starting:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text(L10n.tr("正在连接虚拟屏…", "Connecting Virtual Display…"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.88))
                        .lineLimit(1)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(ShotSharedPalette.darkFrostPillSurface, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(ShotSharedPalette.darkFrostBorder, lineWidth: 0.75)
                }

            case .idle, .streaming, .pausedByUser, .pausedForOcclusion:
                EmptyView()
            }
        }
    }

    private func pillAction(
        id: String,
        title: String,
        prominent: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let isHovered = hoveredAction == id
        return Text(title)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 11)
            .frame(height: 24)
            .background(
                prominent
                    ? SoftLiveTheme.accent.opacity(isHovered ? 0.85 : 1.0)
                    : Color.white.opacity(isHovered ? 0.20 : 0.12),
                in: Capsule()
            )
            .contentShape(Capsule())
            .shotTrackHover(id, in: $hoveredAction)
            .onTapGesture(perform: action)
    }
}
