import AppKit
import CoreGraphics
import ImageIO
import Observation
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

private extension NSPanel {
    func configureFloatingHUD(level: NSWindow.Level, ignoresMouseEvents: Bool) {
        self.level = level
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        self.ignoresMouseEvents = ignoresMouseEvents
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
    }
}

/// Owns all active screen-recording chrome (outer area border, floating control bar, and optional
/// click-ripple / keystroke HUD / wallpaper desktop-icons veil). Allocated ONLY during recording and
/// torn down atomically on stop, cancel, or app exit.
final class ShotRecordingHUDSession {
    private var borderPanel: ShotRecordingBorderPanel?
    private var controlBarPanel: ShotRecordingControlBarPanel?
    private var clickRippleOverlay: ShotClickRippleOverlay?
    private var keystrokeOverlay: ShotKeystrokeOverlay?
    private var desktopVeilWindow: ShotDesktopIconsVeilWindow?
    private var isTornDown = false

    init(
        target: ShotRecordingTarget,
        options: ShotRecordingOptions,
        controller: ShotController
    ) {
        let targetScreen = Self.screen(for: target.displayID) ?? NSScreen.main ?? NSScreen.screens.first
        let isSingleWindowTarget: Bool = if case .window = target { true } else { false }
        let isRecording: () -> Bool = { [weak controller] in
            controller?.recordingState.isRecording == true
        }

        // 1. Optional Desktop Icons Veil (below all normal App windows, strictly above desktop icons).
        // Skipped in `.window` mode because `SCContentFilter(desktopIndependentWindow:)` never captures the desktop.
        if options.hideDesktopIcons, !isSingleWindowTarget, let targetScreen {
            let veil = ShotDesktopIconsVeilWindow(screen: targetScreen)
            veil.orderFrontRegardless()
            desktopVeilWindow = veil
        }

        // 2. Recording Area Border (strictly outside captured rect, excluded from capture; tracks `.window` live).
        let border = ShotRecordingBorderPanel(target: target, controller: controller)
        border.orderFrontRegardless()
        borderPanel = border

        // 3. Floating Recording Control Bar (draggable, non-activating, above other HUD panels, excluded from capture).
        let bar = ShotRecordingControlBarPanel(
            target: target,
            screenVisibleFrame: targetScreen?.visibleFrame ?? target.screenRect,
            controller: controller
        )

        // 4. Optional Click Highlight Ripple overlay (included in capture).
        if options.showClickHighlight, let targetScreen {
            let excludeSoftLiveWindows = controller.excludeSoftLiveWindows
            let recordingBounds: () -> CGRect? = isSingleWindowTarget
                ? { [weak border] in border?.trackedTargetRect }
                : { target.screenRect }
            let ripple = ShotClickRippleOverlay(
                screen: targetScreen,
                recordingBounds: recordingBounds,
                isRecording: isRecording,
                shouldIgnoreLocalWindow: { [weak bar] window in
                    window === bar || excludeSoftLiveWindows
                }
            )
            ripple.orderFrontRegardless()
            clickRippleOverlay = ripple
        }

        // 5. Optional Keystroke HUD overlay (included in capture; gracefully skipped without Accessibility).
        if options.showKeystrokes {
            controller.refreshAccessibilityStatus()
            if controller.hasAccessibilityPermission {
                let hud = ShotKeystrokeOverlay(
                    targetRect: target.screenRect,
                    screenVisibleFrame: targetScreen?.visibleFrame ?? target.screenRect,
                    isRecording: isRecording
                )
                hud.orderFrontRegardless()
                keystrokeOverlay = hud
            }
        }

        bar.orderFrontRegardless()
        controlBarPanel = bar
    }

    isolated deinit {
        tearDown()
    }

    /// Returns window IDs to exclude from `SCContentFilter` (border + control bar) and own overlay
    /// window IDs to explicitly include (click ripple, keystroke HUD, desktop wallpaper veil).
    func windowNumbers() -> (excluded: Set<CGWindowID>, included: Set<CGWindowID>) {
        var excluded: Set<CGWindowID> = []
        var included: Set<CGWindowID> = []

        if let id = Self.windowID(for: borderPanel) { excluded.insert(id) }
        if let id = Self.windowID(for: controlBarPanel) { excluded.insert(id) }

        if let id = Self.windowID(for: clickRippleOverlay) { included.insert(id) }
        if let id = Self.windowID(for: keystrokeOverlay) { included.insert(id) }
        if let id = Self.windowID(for: desktopVeilWindow) { included.insert(id) }

        return (excluded, included)
    }

    /// Tears down border, click/keystroke monitors, and desktop veil immediately when recording stops
    /// and enters `.finalizing`, leaving only the compact control bar displaying export progress.
    func enterFinalizingState() {
        tearDownCaptureOverlays()
    }

    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        tearDownCaptureOverlays()
        if let bar = controlBarPanel {
            controlBarPanel = nil
            bar.orderOut(nil)
            bar.contentView = nil
        }
    }

    private func tearDownCaptureOverlays() {
        if let border = borderPanel {
            borderPanel = nil
            border.tearDown()
        }
        if let ripple = clickRippleOverlay {
            clickRippleOverlay = nil
            ripple.tearDown()
        }
        if let hud = keystrokeOverlay {
            keystrokeOverlay = nil
            hud.tearDown()
        }
        if let veil = desktopVeilWindow {
            desktopVeilWindow = nil
            veil.tearDown()
        }
    }

    private static func windowID(for window: NSWindow?) -> CGWindowID? {
        guard let num = window?.windowNumber, num > 0 else { return nil }
        return CGWindowID(num)
    }

    private static func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { ShotCoordinateMath.screenDisplayID(for: $0) == displayID }
    }
}

// MARK: - 1. Recording Area Border Panel

/// Crisp outer border panel positioned strictly outside the captured rect and excluded from `SCStream`.
/// Dynamically tracks live window bounds in `.window` mode while actively recording.
private final class ShotRecordingBorderPanel: NSPanel {
    private static let outerPadding: CGFloat = 4
    private static let windowTrackingInterval: TimeInterval = 0.06

    private let trackedWindowID: CGWindowID?
    private(set) var trackedTargetRect: CGRect?
    private var stateTask: Task<Void, Never>?
    private var trackingTimer: Timer?
    private var isHiddenForUnavailableWindow = false
    private var isTornDown = false

    init(target: ShotRecordingTarget, controller: ShotController) {
        let isFullDisplay: Bool
        let cornerRadius: CGFloat
        let panelFrame: NSRect
        switch target {
        case .display(_, let frame):
            isFullDisplay = true
            cornerRadius = 0
            panelFrame = frame
            trackedWindowID = nil
            trackedTargetRect = nil
        case .window(let candidate, _):
            isFullDisplay = false
            cornerRadius = 20
            panelFrame = candidate.frame.insetBy(dx: -Self.outerPadding, dy: -Self.outerPadding)
            trackedWindowID = candidate.windowID
            trackedTargetRect = candidate.frame
        case .region(let rect, _):
            isFullDisplay = false
            cornerRadius = 2
            panelFrame = rect.insetBy(dx: -Self.outerPadding, dy: -Self.outerPadding)
            trackedWindowID = nil
            trackedTargetRect = nil
        }

        super.init(
            contentRect: panelFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        configureFloatingHUD(level: .floating, ignoresMouseEvents: true)

        let borderView = ShotRecordingBorderView(
            frame: NSRect(origin: .zero, size: panelFrame.size),
            isFullDisplay: isFullDisplay,
            cornerRadius: cornerRadius
        )
        borderView.autoresizingMask = [.width, .height]
        contentView = borderView
        setFrame(panelFrame, display: true)

        if trackedWindowID != nil {
            stateTask = Task { [weak self, weak controller] in
                for await state in Observations({ controller?.recordingState }) {
                    guard let self, !self.isTornDown, let state else { break }
                    self.syncWindowTracking(isRecording: state.isRecording)
                }
            }
        }
    }

    isolated deinit {
        tearDown()
    }

    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        stateTask?.cancel()
        stateTask = nil
        stopWindowTrackingTimer()
        trackedTargetRect = nil
        orderOut(nil)
        contentView = nil
    }

    private func syncWindowTracking(isRecording: Bool) {
        if isRecording {
            refreshTrackedWindowFrame()
            guard trackingTimer == nil else { return }
            trackingTimer = Timer.onMain(
                after: Self.windowTrackingInterval,
                repeats: true,
                tolerance: 0.015
            ) { [weak self] in
                self?.refreshTrackedWindowFrame()
            }
        } else {
            stopWindowTrackingTimer()
        }
    }

    private func stopWindowTrackingTimer() {
        trackingTimer?.invalidate()
        trackingTimer = nil
    }

    private func refreshTrackedWindowFrame() {
        guard let trackedWindowID, !isTornDown else { return }
        guard let infoList = CGWindowListCopyWindowInfo(.optionIncludingWindow, trackedWindowID) as? [[String: Any]],
              let info = infoList.first,
              let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
              let quartzRect = CGRect(dictionaryRepresentation: boundsDict),
              quartzRect.width >= 2, quartzRect.height >= 2
        else {
            hideBorderForUnavailableWindow()
            return
        }

        let isOnScreen = (info[kCGWindowIsOnscreen as String] as? Bool)
            ?? ((info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false)
        let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
        guard isOnScreen, alpha > 0.01 else {
            hideBorderForUnavailableWindow()
            return
        }

        let screens = NSScreen.screens
        let primaryHeight = ShotCoordinateMath.primaryScreenHeight(from: screens)
        let appKitRect = ShotCoordinateMath.quartzToAppKit(rect: quartzRect, primaryScreenHeight: primaryHeight)
        guard screens.contains(where: { $0.frame.intersects(appKitRect) }) else {
            hideBorderForUnavailableWindow()
            return
        }

        trackedTargetRect = appKitRect
        let nextPanelFrame = appKitRect.insetBy(dx: -Self.outerPadding, dy: -Self.outerPadding)
        let sizeChanged = frame.size != nextPanelFrame.size
        if frame != nextPanelFrame {
            setFrame(nextPanelFrame, display: true)
            if sizeChanged {
                contentView?.needsDisplay = true
            }
        }
        if isHiddenForUnavailableWindow {
            isHiddenForUnavailableWindow = false
            orderFrontRegardless()
        }
    }

    private func hideBorderForUnavailableWindow() {
        trackedTargetRect = nil
        guard !isHiddenForUnavailableWindow else { return }
        isHiddenForUnavailableWindow = true
        orderOut(nil)
    }
}

private final class ShotRecordingBorderView: NSView {
    private let isFullDisplay: Bool
    private let cornerRadius: CGFloat

    init(frame: NSRect, isFullDisplay: Bool, cornerRadius: CGFloat) {
        self.isFullDisplay = isFullDisplay
        self.cornerRadius = cornerRadius
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        let strokeRect = bounds.insetBy(dx: 1.5, dy: 1.5)
        if isFullDisplay {
            ctx.setStrokeColor(ShotSharedPalette.recordCrimsonNSColor.withAlphaComponent(0.75).cgColor)
            ctx.setLineWidth(3.0)
            ctx.stroke(strokeRect)
        } else if cornerRadius > 4 {
            let r = min(cornerRadius, min(strokeRect.width, strokeRect.height) / 2)
            let path = CGPath(roundedRect: strokeRect, cornerWidth: r, cornerHeight: r, transform: nil)
            ctx.addPath(path)
            ctx.setStrokeColor(ShotSharedPalette.recordCrimsonNSColor.withAlphaComponent(0.92).cgColor)
            ctx.setLineWidth(2.0)
            ctx.strokePath()
        } else {
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.72))
            ctx.setLineWidth(1.5)
            ctx.stroke(strokeRect)

            ctx.setStrokeColor(ShotSharedPalette.recordCrimsonNSColor.withAlphaComponent(0.95).cgColor)
            ctx.setLineWidth(1.5)
            ctx.setLineDash(phase: 0, lengths: [6, 5])
            ctx.stroke(strokeRect)
        }
        ctx.restoreGState()
    }
}

// MARK: - 2. Floating Recording Control Bar

/// Draggable, non-activating floating dark-frost control bar excluded from `SCStream`.
private final class ShotRecordingControlBarPanel: NSPanel {
    private static let shadowInset: CGFloat = 18

    init(
        target: ShotRecordingTarget,
        screenVisibleFrame: NSRect,
        controller: ShotController
    ) {
        let rootView = ShotRecordingControlBarObservedView(controller: controller)
        let host = ShotFirstMouseHostingView(rootView: rootView, sizingOptions: [.intrinsicContentSize])
        host.layoutSubtreeIfNeeded()
        let fitting = host.fittingSize
        host.sizingOptions = []

        let size = NSSize(
            width: max(248, ceil(fitting.width) + 4),
            height: max(76, ceil(fitting.height) + 4)
        )

        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        configureFloatingHUD(
            level: NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1),
            ignoresMouseEvents: false
        )
        isMovableByWindowBackground = true

        host.frame = NSRect(origin: .zero, size: size)
        host.autoresizingMask = [.width, .height]
        contentView = host

        positionBar(size: size, target: target, visibleFrame: screenVisibleFrame)
    }

    private func positionBar(size: NSSize, target: ShotRecordingTarget, visibleFrame: NSRect) {
        let pillHeight = size.height - Self.shadowInset * 2
        let margin: CGFloat = 14
        let rect = target.screenRect

        let desiredX = rect.midX - size.width / 2
        let clampedX = min(max(visibleFrame.minX + 8, desiredX), visibleFrame.maxX - size.width - 8)

        let desiredY: CGFloat
        if case .display = target {
            desiredY = visibleFrame.minY + 18 - Self.shadowInset
        } else if rect.minY - margin - pillHeight >= visibleFrame.minY + 8 {
            desiredY = rect.minY - margin - pillHeight - Self.shadowInset
        } else if rect.maxY + margin + pillHeight <= visibleFrame.maxY - 8 {
            desiredY = rect.maxY + margin - Self.shadowInset
        } else {
            desiredY = visibleFrame.minY + 18 - Self.shadowInset
        }
        let clampedY = min(max(visibleFrame.minY - Self.shadowInset + 4, desiredY), visibleFrame.maxY - size.height + Self.shadowInset - 4)
        setFrameOrigin(NSPoint(x: round(clampedX), y: round(clampedY)))
    }
}

private struct ShotRecordingControlBarObservedView: View {
    let controller: ShotController

    var body: some View {
        ShotRecordingControlBarView(
            state: controller.recordingState,
            elapsed: controller.recordingElapsed,
            onPauseResume: {
                if controller.recordingState.isPaused {
                    controller.resumeRecording()
                } else {
                    controller.pauseRecording()
                }
            },
            onStop: { controller.stopRecording() },
            onRestart: { controller.restartRecording() },
            onCancel: { controller.cancelRecording() }
        )
        .padding(18)
    }
}

/// Dark-frost active recording control capsule with uniform `ShotSymbolIcon` sizing and tabular timer.
private struct ShotRecordingControlBarView: View {
    let state: ShotRecordingState
    let elapsed: TimeInterval
    let onPauseResume: () -> Void
    let onStop: () -> Void
    let onRestart: () -> Void
    let onCancel: () -> Void

    @State private var hoveredID: String?
    @State private var pulseDimmed = false

    var body: some View {
        Group {
            if state == .finalizing {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(L10n.tr("正在处理录屏…", "Finalizing Recording…"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .lineLimit(1)
                }
                .padding(.horizontal, 14)
                .frame(height: 40)
            } else {
                HStack(spacing: 6) {
                    statusCluster

                    ShotDarkFrostDivider(horizontalPadding: 2)

                    controlButton(
                        id: "pause",
                        symbol: state.isPaused ? "play.fill" : "pause.fill",
                        xOffset: state.isPaused ? 1 : 0,
                        help: state.isPaused
                            ? L10n.tr("继续录制", "Resume Recording")
                            : L10n.tr("暂停录制", "Pause Recording"),
                        action: onPauseResume
                    )

                    stopButton

                    controlButton(
                        id: "restart",
                        symbol: "arrow.counterclockwise",
                        help: L10n.tr("重新录制", "Restart Recording"),
                        action: onRestart
                    )

                    controlButton(
                        id: "cancel",
                        symbol: "xmark",
                        help: L10n.tr("取消并丢弃", "Cancel & Discard"),
                        action: onCancel
                    )
                }
                .padding(.leading, 12)
                .padding(.trailing, 6)
                .frame(height: 40)
            }
        }
        .shotDarkFrostChrome(in: Capsule(), shadowOpacity: 0.36, shadowRadius: 14, shadowY: 5)
        .environment(\.colorScheme, .dark)
        .onAppear {
            updatePulseAnimation()
        }
        .onChange(of: state.isRecording) { _, _ in
            updatePulseAnimation()
        }
    }

    private var statusCluster: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(state.isPaused ? SoftLiveTheme.warning : ShotSharedPalette.recordCrimson)
                .frame(width: 8, height: 8)
                .opacity(state.isRecording && pulseDimmed ? 0.35 : 1.0)

            Text(ShotRecordingFormatters.formatDuration(elapsed))
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundStyle(state.isPaused ? Color.white.opacity(0.72) : Color.white)
                .lineLimit(1)
                .frame(minWidth: 42, alignment: .leading)
        }
    }

    private var stopButton: some View {
        let hovered = hoveredID == "stop"
        return ShotSymbolIcon("stop.fill", baseSize: 12.5)
            .foregroundStyle(Color.white)
            .frame(width: 28, height: 28)
            .background(
                ShotSharedPalette.recordCrimson.opacity(hovered ? 0.88 : 1.0),
                in: Circle()
            )
            .contentShape(Circle())
            .shotTrackHover("stop", in: $hoveredID)
            .onTapGesture(perform: onStop)
            .help(L10n.tr("停止录制", "Stop Recording"))
    }

    private func controlButton(
        id: String,
        symbol: String,
        xOffset: CGFloat = 0,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        let hovered = hoveredID == id
        return ShotSymbolIcon(symbol, baseSize: 12.5)
            .offset(x: xOffset)
            .foregroundStyle(Color.white.opacity(hovered ? 1.0 : 0.88))
            .frame(width: 28, height: 28)
            .background {
                if hovered {
                    Circle().fill(Color.white.opacity(0.14))
                }
            }
            .contentShape(Circle())
            .shotTrackHover(id, in: $hoveredID)
            .onTapGesture(perform: action)
            .help(help)
    }

    private func updatePulseAnimation() {
        if state.isRecording {
            withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                pulseDimmed = true
            }
        } else {
            withAnimation(.default) {
                pulseDimmed = false
            }
        }
    }
}

// MARK: - 3. Optional Mouse Click Ripple Overlay (Core Animation)

/// Click-through overlay spawning transient 0.35s Core Animation rings centered at cursor clicks.
private final class ShotClickRippleOverlay: NSPanel {
    private let screenFrame: NSRect
    private let scaleFactor: CGFloat
    private let recordingBounds: () -> CGRect?
    private let isRecording: () -> Bool
    private let shouldIgnoreLocalWindow: (NSWindow) -> Bool
    private let canvasLayer: CALayer
    private var globalMonitor: Any?
    private var localMonitor: Any?

    init(
        screen: NSScreen,
        recordingBounds: @escaping () -> CGRect?,
        isRecording: @escaping () -> Bool,
        shouldIgnoreLocalWindow: @escaping (NSWindow) -> Bool
    ) {
        let screenFrame = screen.frame
        let scale = max(screen.backingScaleFactor, 1)
        self.screenFrame = screenFrame
        self.scaleFactor = scale
        self.recordingBounds = recordingBounds
        self.isRecording = isRecording
        self.shouldIgnoreLocalWindow = shouldIgnoreLocalWindow

        let layer = CALayer()
        layer.frame = CGRect(origin: .zero, size: screenFrame.size)
        layer.contentsScale = scale
        self.canvasLayer = layer

        super.init(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        configureFloatingHUD(level: .floating, ignoresMouseEvents: true)
        alphaValue = 1.0

        let host = NSView(frame: NSRect(origin: .zero, size: screenFrame.size))
        host.wantsLayer = true
        host.layer = layer
        contentView = host
        setFrame(screenFrame, display: false)

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            self?.handleClick(isRightClick: event.type == .rightMouseDown)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            if let self, !self.shouldIgnoreLocalEvent(event) {
                self.handleClick(isRightClick: event.type == .rightMouseDown)
            }
            return event
        }
    }

    isolated deinit {
        tearDown()
    }

    func tearDown() {
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        canvasLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        orderOut(nil)
        contentView = nil
    }

    private func shouldIgnoreLocalEvent(_ event: NSEvent) -> Bool {
        guard let window = event.window else { return false }
        return shouldIgnoreLocalWindow(window)
    }

    private func handleClick(isRightClick: Bool) {
        guard isRecording() else { return }
        let global = NSEvent.mouseLocation
        guard screenFrame.contains(global),
              let activeRect = recordingBounds(),
              activeRect.contains(global)
        else { return }
        let local = CGPoint(x: global.x - screenFrame.minX, y: global.y - screenFrame.minY)
        spawnRipple(at: local, isRightClick: isRightClick)
    }

    private func spawnRipple(at point: CGPoint, isRightClick: Bool) {
        let color = isRightClick
            ? NSColor(srgbRed: 0.96, green: 0.72, blue: 0.24, alpha: 1.0).cgColor
            : SoftLiveTheme.accentNSColor.cgColor

        let ringSize: CGFloat = 34
        let ring = CAShapeLayer()
        ring.contentsScale = scaleFactor
        ring.bounds = CGRect(x: 0, y: 0, width: ringSize, height: ringSize)
        ring.position = point
        ring.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        ring.path = CGPath(ellipseIn: ring.bounds, transform: nil)
        ring.fillColor = color.copy(alpha: 0.16)
        ring.strokeColor = color
        ring.lineWidth = 2.5
        ring.opacity = 0
        canvasLayer.addSublayer(ring)

        CATransaction.begin()
        CATransaction.setCompletionBlock {
            ring.removeFromSuperlayer()
        }

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.35
        scale.toValue = 1.85

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.92
        fade.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.35
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards
        ring.add(group, forKey: "ripple")

        CATransaction.commit()
    }
}

// MARK: - 4. Optional Keystroke HUD Overlay

@Observable
private final class ShotKeystrokeHUDState {
    var displayText: String?
}

/// Lightweight click-through keystroke HUD capsule placed near the bottom-center of the recorded region.
private final class ShotKeystrokeOverlay: NSPanel {
    private let state = ShotKeystrokeHUDState()
    private let isRecording: () -> Bool
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var hideTimer: Timer?

    init(targetRect: CGRect, screenVisibleFrame: NSRect, isRecording: @escaping () -> Bool) {
        self.isRecording = isRecording

        let size = NSSize(width: 320, height: 64)
        let originX = min(
            max(screenVisibleFrame.minX + 12, targetRect.midX - size.width / 2),
            screenVisibleFrame.maxX - size.width - 12
        )
        let originY = min(
            max(screenVisibleFrame.minY + 24, targetRect.minY + 34),
            screenVisibleFrame.maxY - size.height - 12
        )

        super.init(
            contentRect: NSRect(x: round(originX), y: round(originY), width: size.width, height: size.height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        configureFloatingHUD(level: .floating, ignoresMouseEvents: true)
        // Keep panel alpha at 1.0 so `SCShareableContent` includes its window ID on start;
        // visibility is driven strictly by the inner pill view.
        alphaValue = 1.0

        let host = NSHostingView(rootView: ShotKeystrokeHUDView(state: state))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        host.autoresizingMask = [.width, .height]
        contentView = host

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleKeyDown(event)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleKeyDown(event)
            return event
        }
    }

    isolated deinit {
        tearDown()
    }

    func tearDown() {
        hideTimer?.invalidate()
        hideTimer = nil
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        state.displayText = nil
        orderOut(nil)
        contentView = nil
    }

    private func handleKeyDown(_ event: NSEvent) {
        guard isRecording(), let formatted = ShotKeystrokeFormatter.format(event) else { return }
        state.displayText = formatted
        hideTimer?.invalidate()
        hideTimer = Timer.onMain(after: 1.2) { [weak self] in
            self?.state.displayText = nil
            self?.hideTimer = nil
        }
    }
}

private struct ShotKeystrokeHUDView: View {
    let state: ShotKeystrokeHUDState

    var body: some View {
        ZStack {
            if let text = state.displayText {
                Text(text)
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .frame(height: 36)
                    .shotDarkFrostChrome(in: Capsule(), shadowOpacity: 0.36, shadowRadius: 12, shadowY: 4)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeOut(duration: 0.14), value: state.displayText)
        .environment(\.colorScheme, .dark)
    }
}

/// Formats keyboard shortcuts and navigation/control keys into compact macOS keycap glyphs (`⌘⇧P`, `↩`).
private enum ShotKeystrokeFormatter {
    static func format(_ event: NSEvent) -> String? {
        let mods = event.modifierFlags.intersection([.control, .option, .shift, .command])
        let hasShortcutMod = !mods.intersection([.command, .control, .option]).isEmpty
        let special = specialKeyLabel(for: event.keyCode, includeSpace: hasShortcutMod)

        guard hasShortcutMod || special != nil else {
            return nil
        }

        var prefix = ""
        if mods.contains(.control) { prefix += "⌃" }
        if mods.contains(.option) { prefix += "⌥" }
        if mods.contains(.shift) { prefix += "⇧" }
        if mods.contains(.command) { prefix += "⌘" }

        if let special {
            return prefix + special
        }

        guard let chars = event.charactersIgnoringModifiers?.uppercased(),
              let scalar = chars.unicodeScalars.first,
              !CharacterSet.controlCharacters.contains(scalar),
              !chars.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }

        return prefix + String(chars.prefix(1))
    }

    private static func specialKeyLabel(for keyCode: UInt16, includeSpace: Bool) -> String? {
        switch keyCode {
        case 36, 76: "↩"
        case 48: "⇥"
        case 49: includeSpace ? "Space" : nil
        case 51: "⌫"
        case 53: "⎋"
        case 117: "⌦"
        case 123: "←"
        case 124: "→"
        case 125: "↓"
        case 126: "↑"
        case 122: "F1"
        case 120: "F2"
        case 99: "F3"
        case 118: "F4"
        case 96: "F5"
        case 97: "F6"
        case 98: "F7"
        case 100: "F8"
        case 101: "F9"
        case 109: "F10"
        case 103: "F11"
        case 111: "F12"
        default: nil
        }
    }
}

// MARK: - 5. Optional Hide Desktop Icons Veil (Zero Finder Mutation)

/// Non-interactive wallpaper window placed right above `desktopIconWindow` (+1) and below all normal
/// application windows — instant 0ms icon hiding with zero Finder mutation and 100% atomic restore.
private final class ShotDesktopIconsVeilWindow: NSWindow {
    private var loadTask: Task<Void, Never>?
    private var isTornDown = false

    init(screen: NSScreen) {
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        isOpaque = true
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false

        let workspace = NSWorkspace.shared
        let options = workspace.desktopImageOptions(for: screen)
        let wallpaperURL = workspace.desktopImageURL(for: screen)
        let configuredFill = (options?[.fillColor] as? NSColor).flatMap { $0.alphaComponent > 0.01 ? $0 : nil }
        let fallbackColor = configuredFill ?? NSColor.windowBackgroundColor
        backgroundColor = fallbackColor

        let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        if let layer = view.layer {
            var resolvedCGColor = fallbackColor.cgColor
            effectiveAppearance.performAsCurrentDrawingAppearance {
                resolvedCGColor = fallbackColor.cgColor
            }
            layer.backgroundColor = resolvedCGColor
            layer.contentsGravity = Self.contentsGravity(from: options)
            layer.masksToBounds = true
        }
        contentView = view
        setFrame(screen.frame, display: true)

        if let wallpaperURL {
            let scale = max(screen.backingScaleFactor, 1)
            let maxPixel = max(256, Int((max(screen.frame.width, screen.frame.height) * scale).rounded()))
            loadTask = Task.detached(priority: .userInitiated) { [weak self] in
                guard !Task.isCancelled else { return }
                let image = Self.decodeWallpaperImage(at: wallpaperURL, maxPixel: maxPixel)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, !self.isTornDown, !Task.isCancelled else { return }
                    if let image, let layer = self.contentView?.layer {
                        layer.contentsScale = scale
                        layer.contents = image
                    }
                    self.loadTask = nil
                }
            }
        }
    }

    isolated deinit {
        tearDown()
    }

    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        loadTask?.cancel()
        loadTask = nil
        orderOut(nil)
        contentView = nil
    }

    private static func contentsGravity(
        from options: [NSWorkspace.DesktopImageOptionKey: Any]?
    ) -> CALayerContentsGravity {
        guard let rawScaling = (options?[.imageScaling] as? NSNumber)?.uintValue,
              let scaling = NSImageScaling(rawValue: rawScaling)
        else {
            return .resizeAspectFill
        }
        let allowClipping = (options?[.allowClipping] as? Bool)
            ?? ((options?[.allowClipping] as? NSNumber)?.boolValue ?? true)
        switch scaling {
        case .scaleAxesIndependently:
            return .resize
        case .scaleNone:
            return .center
        case .scaleProportionallyDown, .scaleProportionallyUpOrDown:
            return allowClipping ? .resizeAspectFill : .resizeAspect
        @unknown default:
            return .resizeAspectFill
        }
    }

    private nonisolated static func decodeWallpaperImage(at url: URL, maxPixel: Int) -> CGImage? {
        guard isLikelyWallpaperImageURL(url),
              let source = CGImageSourceCreateWithURL(
                  url as CFURL,
                  [kCGImageSourceShouldCache: false] as CFDictionary
              ),
              CGImageSourceGetCount(source) > 0
        else { return nil }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Rejects wallpaper directories and macOS Aerial video wallpapers (`.mov`/`.mp4`) before calling ImageIO.
    private nonisolated static func isLikelyWallpaperImageURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        if let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentTypeKey]) {
            if values.isDirectory == true { return false }
            if let type = values.contentType {
                return type.conforms(to: .image)
            }
        }
        return false
    }
}
