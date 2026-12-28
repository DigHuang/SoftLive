import AppKit
import CoreGraphics
import Observation
import QuartzCore
import SwiftUI

/// Coordinates on-demand creation and complete teardown of the floating virtual display preview panel.
/// Zero windows, layers, or observers remain allocated when the preview is closed or no virtual displays exist.
final class VirtualDisplayPreviewCoordinator {
    private let monitor: VirtualDisplayMonitor
    private let preferences: Preferences

    private var panel: VirtualDisplayPreviewPanel?
    private var observeTask: Task<Void, Never>?
    private var screenObserver: (any NSObjectProtocol)?
    private var lastAppliedPreset: VirtualDisplayPreviewPreset?
    private var lastAspectDisplayID: CGDirectDisplayID?
    private var lastAspectPixelSize: CGSize?

    init(monitor: VirtualDisplayMonitor, preferences: Preferences) {
        self.monitor = monitor
        self.preferences = preferences
        self.lastAppliedPreset = preferences.virtualDisplayPreviewPreset

        observeTask = Task { [weak self] in
            for await _ in Observations({
                (
                    monitor.isPreviewOpen,
                    monitor.selectedDisplay,
                    monitor.virtualDisplays,
                    monitor.streamState,
                    preferences.virtualDisplayAlwaysOnTop,
                    preferences.virtualDisplayPreviewPreset,
                    preferences.virtualDisplayPreviewOpacity,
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
                self?.panel?.clampToPhysicalDisplays()
            }
        }
    }

    isolated deinit {
        observeTask?.cancel()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        tearDownPanel()
    }

    private func reconcile() {
        guard monitor.isPreviewOpen, let display = monitor.selectedDisplay else {
            tearDownPanel()
            return
        }

        let currentPanel: VirtualDisplayPreviewPanel
        if let existing = panel {
            currentPanel = existing
        } else {
            let created = VirtualDisplayPreviewPanel(
                monitor: monitor,
                preferences: preferences,
                display: display
            )
            panel = created
            lastAppliedPreset = preferences.virtualDisplayPreviewPreset
            lastAspectDisplayID = display.id
            lastAspectPixelSize = display.pixelSize

            monitor.previewWindowIDProvider = { [weak created] in created?.shotWindowID }
            monitor.onFrame = { [weak created] frame in created?.deliverFrame(frame) }
            monitor.onClearFrame = { [weak created] in created?.clearFrame() }
            created.orderFrontRegardless()
            currentPanel = created
        }

        currentPanel.applyAlwaysOnTop(preferences.virtualDisplayAlwaysOnTop)
        currentPanel.applyOpacity(preferences.virtualDisplayPreviewOpacity)

        let displayChanged = lastAspectDisplayID != display.id || lastAspectPixelSize != display.pixelSize
        let presetChanged = lastAppliedPreset != preferences.virtualDisplayPreviewPreset
        if displayChanged {
            if lastAspectDisplayID != display.id {
                currentPanel.clearFrame()
            }
            lastAspectDisplayID = display.id
            lastAspectPixelSize = display.pixelSize
            currentPanel.updateDisplayGeometry(display, applyPreset: preferences.virtualDisplayPreviewPreset)
        } else if presetChanged {
            lastAppliedPreset = preferences.virtualDisplayPreviewPreset
            currentPanel.applySizePreset(preferences.virtualDisplayPreviewPreset, for: display)
        }

        currentPanel.refreshChrome()
    }

    private func tearDownPanel() {
        monitor.onFrame = nil
        monitor.onClearFrame = nil
        monitor.previewWindowIDProvider = nil
        guard let panel else { return }
        self.panel = nil
        lastAspectDisplayID = nil
        lastAspectPixelSize = nil
        panel.tearDown()
    }
}

/// Read-only borderless non-activating floating panel rendering a live 60 fps zero-copy
/// `IOSurface` preview of a software virtual display. Strictly clamped to physical screens.
final class VirtualDisplayPreviewPanel: NSPanel, NSWindowDelegate {
    private let monitor: VirtualDisplayMonitor
    private let preferences: Preferences
    private var currentDisplay: VirtualDisplayInfo
    private let canvasView: VirtualDisplayCanvasView
    private var enforcedMinSize: NSSize
    private var isAdjustingFrame = false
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
        preferences: Preferences,
        display: VirtualDisplayInfo
    ) {
        self.monitor = monitor
        self.preferences = preferences
        self.currentDisplay = display
        self.enforcedMinSize = VirtualDisplayPreviewLayout.minimumSize(forAspectRatio: display.aspectRatio)
        self.canvasView = VirtualDisplayCanvasView(monitor: monitor, preferences: preferences)

        let targetScreen = Self.preferredPhysicalScreen(virtualIDs: Set(monitor.virtualDisplays.map(\.id)))
        let initialSize = VirtualDisplayPreviewLayout.previewSize(
            for: preferences.virtualDisplayPreviewPreset,
            virtualPixelSize: display.pixelSize,
            hostScaleFactor: targetScreen.backingScaleFactor,
            physicalVisibleFrame: targetScreen.visibleFrame
        )
        let initialFrame = VirtualDisplayPreviewLayout.defaultFrame(
            size: initialSize,
            in: targetScreen.visibleFrame
        )

        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )

        configureShotFloatingPanel(
            level: preferences.virtualDisplayAlwaysOnTop ? .floating : .normal,
            collectionBehavior: [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle],
            hasShadow: true
        )
        isMovableByWindowBackground = false
        alphaValue = CGFloat(min(max(preferences.virtualDisplayPreviewOpacity, 0.4), 1.0))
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
    }

    isolated deinit {
        tearDown()
    }

    func deliverFrame(_ frame: VirtualDisplayFrame) {
        canvasView.deliverFrame(frame)
    }

    func clearFrame() {
        canvasView.clearFrame()
    }

    func refreshChrome() {
        canvasView.refreshChrome()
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
        let hostScreen = currentPhysicalScreenDescriptor(virtualIDs: virtualIDs)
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
        let physicalFrames = Self.physicalScreenDescriptors(virtualIDs: virtualIDs).map(\.visibleFrame)
        let clamped = VirtualDisplayPreviewLayout.clampToPhysicalScreens(
            centered,
            physicalVisibleFrames: physicalFrames
        )
        setClampedFrame(clamped)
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
        removeVisibilityObservers()
        delegate = nil
        canvasView.clearFrame()
        orderOut(nil)
        contentView = nil
    }

    // MARK: - Keyboard (Local Hide Only, Never Forwarded to Virtual Display)

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            monitor.closePreview()
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods == .command && chars == "w" {
            monitor.closePreview()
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
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        clampToPhysicalDisplays()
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
                self?.monitor.setPreviewOccluded(true)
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
        monitor.setPreviewOccluded(occluded)
    }

    private func setClampedFrame(_ target: CGRect) {
        isAdjustingFrame = true
        setFrame(target, display: true)
        isAdjustingFrame = false
    }

    // MARK: - Physical Screen Resolution (Anti-Hall-of-Mirrors)

    private func currentPhysicalScreenDescriptor(
        virtualIDs: Set<CGDirectDisplayID>
    ) -> VirtualDisplayPreviewLayout.ScreenDescriptor {
        let physical = Self.physicalScreenDescriptors(virtualIDs: virtualIDs)
        if let currentID = screen.flatMap(ShotCoordinateMath.screenDisplayID(for:)),
           let matched = physical.first(where: { $0.displayID == currentID })
        {
            return matched
        }
        return Self.preferredPhysicalScreen(virtualIDs: virtualIDs)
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
        virtualIDs: Set<CGDirectDisplayID>
    ) -> VirtualDisplayPreviewLayout.ScreenDescriptor {
        let physical = physicalScreenDescriptors(virtualIDs: virtualIDs)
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

// MARK: - Zero-Copy CALayer Video Canvas & Dark Frost Hover Chrome

private final class VirtualDisplayCanvasView: NSView {
    private static let cornerRadius: CGFloat = 10
    private static let topBarInset: CGFloat = 10

    weak var owner: VirtualDisplayPreviewPanel?

    private let monitor: VirtualDisplayMonitor
    private let preferences: Preferences
    private let videoLayer = CALayer()
    private let borderLayer = CALayer()
    private var topBarHost: FirstMouseHostingView<VirtualDisplayTopBarView>?
    private var statusHost: FirstMouseHostingView<VirtualDisplayStatusOverlayView>?
    private var trackingArea: NSTrackingArea?
    private var pendingDragEvent: NSEvent?
    private var hasReceivedFrame = false

    private var isHovered = false {
        didSet {
            guard isHovered != oldValue else { return }
            updateChromeVisibility()
            updateBorderAppearance()
        }
    }

    init(monitor: VirtualDisplayMonitor, preferences: Preferences) {
        self.monitor = monitor
        self.preferences = preferences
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

        let topBar = FirstMouseHostingView(
            rootView: VirtualDisplayTopBarView(
                monitor: monitor,
                preferences: preferences,
                onSelectDisplayMenu: { [weak self] in self?.presentDisplaySwitcherMenu() },
                onClose: { [weak self] in self?.monitor.closePreview() }
            ),
            sizingOptions: []
        )
        topBar.isHidden = true
        addSubview(topBar)
        self.topBarHost = topBar

        let statusOverlay = FirstMouseHostingView(
            rootView: VirtualDisplayStatusOverlayView(monitor: monitor),
            sizingOptions: []
        )
        statusOverlay.isHidden = true
        addSubview(statusOverlay)
        self.statusHost = statusOverlay

        refreshChrome()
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

    func refreshChrome() {
        updateChromeVisibility()
        layoutOverlays()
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
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    override func mouseDown(with event: NSEvent) {
        // Read-only preview: clicks on canvas never forward to the virtual display; only enable window dragging.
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
        let currentPreset = preferences.virtualDisplayPreviewPreset
        let currentOpacity = Int((preferences.virtualDisplayPreviewOpacity * 100).rounded())

        var entries: [FrostMenuEntry] = [
            .submenu(
                title: L10n.tr("窗口尺寸", "Window Size"),
                entries: VirtualDisplayPreviewPreset.allCases.map { preset in
                    .item(title: preset.displayName, isSelected: preset == currentPreset) { [weak self] in
                        self?.preferences.virtualDisplayPreviewPreset = preset
                    }
                }
            ),
            .submenu(
                title: L10n.tr("透明度", "Opacity"),
                entries: VirtualDisplayPreviewLayout.opacityOptions.map { percent in
                    .item(title: "\(percent)%", isSelected: currentOpacity == percent) { [weak self] in
                        self?.preferences.virtualDisplayPreviewOpacity = Double(percent) / 100.0
                    }
                }
            ),
            .separator,
            .item(
                title: L10n.tr("始终置顶", "Always on Top"),
                isSelected: preferences.virtualDisplayAlwaysOnTop
            ) { [weak self] in
                self?.preferences.virtualDisplayAlwaysOnTop.toggle()
            },
        ]

        if monitor.virtualDisplays.count >= 2 {
            let activeID = monitor.selectedDisplayID
            entries.append(
                .submenu(
                    title: L10n.tr("切换虚拟屏", "Switch Display"),
                    entries: monitor.virtualDisplays.map { display in
                        .item(
                            title: "\(display.name) (\(display.resolutionLabel))",
                            isSelected: display.id == activeID
                        ) { [weak self] in
                            self?.monitor.selectDisplay(display.id)
                        }
                    }
                )
            )
        }

        entries.append(contentsOf: [
            .separator,
            .item(title: L10n.tr("隐藏预览窗", "Hide Preview")) { [weak self] in
                self?.monitor.closePreview()
            },
        ])

        let menu = FrostDropdownLayout.buildMenu(entries: entries, font: nil)
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    private func presentDisplaySwitcherMenu() {
        guard monitor.virtualDisplays.count >= 2 else { return }
        let activeID = monitor.selectedDisplayID
        let entries: [FrostMenuEntry] = monitor.virtualDisplays.map { display in
            .item(
                title: "\(display.name) (\(display.resolutionLabel))",
                isSelected: display.id == activeID
            ) { [weak self] in
                self?.monitor.selectDisplay(display.id)
            }
        }
        let menu = FrostDropdownLayout.buildMenu(entries: entries, font: nil)
        if let bar = topBarHost {
            let anchor = NSPoint(x: bar.frame.minX + 12, y: bar.frame.minY - 6)
            menu.popUp(positioning: nil, at: anchor, in: self)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    private func updateChromeVisibility() {
        let shouldShowStatus: Bool
        switch monitor.streamState {
        case .needsPermission, .error:
            shouldShowStatus = true
        case .starting:
            shouldShowStatus = !hasReceivedFrame
        case .idle, .streaming, .pausedForOcclusion:
            shouldShowStatus = false
        }
        statusHost?.isHidden = !shouldShowStatus
        topBarHost?.isHidden = !(isHovered || shouldShowStatus)
    }

    private func updateBorderAppearance() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderLayer.borderWidth = isHovered ? 1.5 : 1.0
        borderLayer.borderColor = isHovered
            ? SoftLiveTheme.accentNSColor.withAlphaComponent(0.75).cgColor
            : NSColor.white.withAlphaComponent(0.24).cgColor
        CATransaction.commit()
    }

    private func layoutOverlays() {
        if let topBarHost {
            let fitted = topBarHost.measureFittingSize()
            let maxWidth = max(120, bounds.width - Self.topBarInset * 2)
            let width = min(ceil(fitted.width), maxWidth)
            let height = max(32, ceil(fitted.height))
            topBarHost.frame = NSRect(
                x: round((bounds.width - width) / 2),
                y: max(Self.topBarInset, bounds.height - height - Self.topBarInset),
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

// MARK: - Dark Frost Hover Bar & Inline Status Card (Never Uses `.glassEffect` Over Video Canvas)

private struct VirtualDisplayTopBarView: View {
    let monitor: VirtualDisplayMonitor
    let preferences: Preferences
    let onSelectDisplayMenu: () -> Void
    let onClose: () -> Void

    @State private var hoveredID: String?

    private var statusDotColor: Color {
        switch monitor.streamState {
        case .streaming: .green
        case .starting, .pausedForOcclusion: SoftLiveTheme.warning
        case .needsPermission, .error: ShotSharedPalette.recordCrimson
        case .idle: Color.white.opacity(0.45)
        }
    }

    var body: some View {
        let display = monitor.selectedDisplay
        let titleText = display?.name ?? L10n.tr("虚拟屏", "Virtual Display")
        let resolutionText = display?.resolutionLabel ?? ""

        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 6.5, height: 6.5)

                Text(titleText)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.94))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if !resolutionText.isEmpty {
                    Text(resolutionText)
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(Color.white.opacity(0.65))
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 2)

            if monitor.virtualDisplays.count >= 2 {
                ShotDarkFrostDivider(height: 14, horizontalPadding: 1)

                ShotDarkFrostIconButton(
                    id: "switch",
                    hoveredID: $hoveredID,
                    symbol: "display.2",
                    symbolSize: 12.0,
                    diameter: 24,
                    idleOpacity: 0.90,
                    brightenOnHover: true,
                    help: L10n.tr("切换虚拟屏", "Switch Virtual Display"),
                    action: onSelectDisplayMenu
                )
            }

            ShotDarkFrostDivider(height: 14, horizontalPadding: 1)

            ShotDarkFrostIconButton(
                id: "pin",
                hoveredID: $hoveredID,
                symbol: preferences.virtualDisplayAlwaysOnTop ? "pin.fill" : "pin",
                symbolSize: 11.5,
                diameter: 24,
                idleOpacity: 0.90,
                brightenOnHover: true,
                tone: preferences.virtualDisplayAlwaysOnTop ? .active : .standard(hoverOpacity: 0.14),
                help: preferences.virtualDisplayAlwaysOnTop
                    ? L10n.tr("取消置顶", "Disable Always on Top")
                    : L10n.tr("始终置顶", "Always on Top")
            ) {
                preferences.virtualDisplayAlwaysOnTop.toggle()
            }

            ShotDarkFrostIconButton(
                id: "close",
                hoveredID: $hoveredID,
                symbol: "xmark",
                symbolSize: 11.5,
                diameter: 24,
                idleOpacity: 0.90,
                brightenOnHover: true,
                tone: .standard(hoverOpacity: 0.14),
                help: L10n.tr("隐藏预览 (Esc)", "Hide Preview (Esc)"),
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
    let monitor: VirtualDisplayMonitor

    @State private var hoveredAction: String?

    var body: some View {
        Group {
            switch monitor.streamState {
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
                            prominent: true
                        ) {
                            monitor.openScreenRecordingSettings()
                        }

                        pillAction(
                            id: "retry",
                            title: L10n.tr("重试", "Retry"),
                            prominent: false
                        ) {
                            monitor.retryStream()
                        }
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
                        prominent: true
                    ) {
                        monitor.retryStream()
                    }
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

            case .idle, .streaming, .pausedForOcclusion:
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
