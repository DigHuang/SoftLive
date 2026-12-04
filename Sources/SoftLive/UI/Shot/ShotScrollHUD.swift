import AppKit
import CoreGraphics
import Observation
import SwiftUI

/// Pure layout placement helpers for the live scrolling-capture preview strip and control bar.
nonisolated enum ShotScrollHUDLayout {
    static func previewPanelFrame(
        targetRect: CGRect,
        visibleFrame: CGRect,
        panelWidth: CGFloat = 160,
        margin: CGFloat = 14
    ) -> CGRect {
        let maxHeight = max(200, min(520, visibleFrame.height - 48))
        let height = min(maxHeight, max(240, targetRect.height))
        let desiredY = targetRect.maxY - height
        let clampedY = min(max(visibleFrame.minY + 12, desiredY), max(visibleFrame.minY + 12, visibleFrame.maxY - height - 12))

        let rightX = targetRect.maxX + margin
        let leftX = targetRect.minX - margin - panelWidth
        let x: CGFloat
        if rightX + panelWidth <= visibleFrame.maxX - 8 {
            x = rightX
        } else if leftX >= visibleFrame.minX + 8 {
            x = leftX
        } else {
            x = max(visibleFrame.minX + 8, visibleFrame.maxX - panelWidth - 12)
        }

        return CGRect(x: round(x), y: round(clampedY), width: panelWidth, height: round(height))
    }

    static func controlBarOrigin(
        size: CGSize,
        targetRect: CGRect,
        visibleFrame: CGRect,
        shadowInset: CGFloat = 18,
        margin: CGFloat = 12
    ) -> CGPoint {
        let visibleHeight = size.height - shadowInset * 2
        let desiredX = targetRect.midX - size.width / 2
        let clampedX = min(
            max(visibleFrame.minX + 8 - shadowInset, desiredX),
            max(visibleFrame.minX + 8 - shadowInset, visibleFrame.maxX - size.width - 8 + shadowInset)
        )

        let desiredY: CGFloat
        if targetRect.minY - margin - visibleHeight >= visibleFrame.minY + 8 {
            desiredY = targetRect.minY - margin - visibleHeight - shadowInset
        } else if targetRect.maxY + margin + visibleHeight <= visibleFrame.maxY - 8 {
            desiredY = targetRect.maxY + margin - shadowInset
        } else {
            desiredY = visibleFrame.minY + 18 - shadowInset
        }

        let minY = visibleFrame.minY - shadowInset + 4
        let maxY = max(minY, visibleFrame.maxY - size.height + shadowInset - 4)
        let clampedY = min(max(minY, desiredY), maxY)
        return CGPoint(x: round(clampedX), y: round(clampedY))
    }
}

/// Owns all active scrolling-capture HUD windows (outer frame border, live stitched preview strip,
/// and floating dark-frost control bar). Allocated ONLY during scrolling capture and torn down atomically.
final class ShotScrollHUDSession {
    private weak let controller: ShotController?
    private var borderPanel: ShotScrollBorderPanel?
    private var previewPanel: ShotScrollPreviewPanel?
    private var controlBarPanel: ShotScrollControlBarPanel?
    private var localKeyMonitor: Any?
    private var globalEscapeMonitor: Any?
    private var isTornDown = false

    init(target: ShotScrollTarget, controller: ShotController) {
        self.controller = controller
        let targetScreen = NSScreen.shotScreen(for: target.displayID) ?? NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = targetScreen?.visibleFrame ?? NSScreen.shotActiveVisibleFrame

        let border = ShotScrollBorderPanel(target: target, controller: controller)
        border.orderFrontRegardless()
        borderPanel = border

        let preview = ShotScrollPreviewPanel(
            target: target,
            screenVisibleFrame: visibleFrame,
            controller: controller
        )
        preview.orderFrontRegardless()
        previewPanel = preview

        let bar = ShotScrollControlBarPanel(
            target: target,
            screenVisibleFrame: visibleFrame,
            controller: controller
        )
        bar.orderFrontRegardless()
        controlBarPanel = bar

        installKeyMonitors()
    }

    isolated deinit {
        tearDown()
    }

    /// Returns all HUD window IDs so `SCStream` excludes them from the live scrolling capture.
    func windowNumbers() -> Set<CGWindowID> {
        var excluded: Set<CGWindowID> = []
        if let id = borderPanel?.shotWindowID { excluded.insert(id) }
        if let id = previewPanel?.shotWindowID { excluded.insert(id) }
        if let id = controlBarPanel?.shotWindowID { excluded.insert(id) }
        return excluded
    }

    /// Tears down border, preview strip, and key monitors immediately on finish, leaving only the compact finalizing bar.
    func enterFinalizingState() {
        removeKeyMonitors()
        borderPanel?.tearDown()
        borderPanel = nil
        previewPanel?.tearDown()
        previewPanel = nil
    }

    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        removeKeyMonitors()

        borderPanel?.tearDown()
        borderPanel = nil

        previewPanel?.tearDown()
        previewPanel = nil

        controlBarPanel?.tearDown()
        controlBarPanel = nil
    }

    private func installKeyMonitors() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !self.isTornDown else { return event }
            if event.keyCode == 53 {
                self.controller?.cancelScrollCapture()
                return nil
            }
            if event.keyCode == 36 || event.keyCode == 76 {
                self.controller?.finishScrollCapture(immediateAction: .followPreference)
                return nil
            }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if mods == .command, let chars = event.charactersIgnoringModifiers?.lowercased() {
                switch chars {
                case "c":
                    self.controller?.finishScrollCapture(immediateAction: .copy)
                    return nil
                case "s":
                    self.controller?.finishScrollCapture(immediateAction: .save)
                    return nil
                case "p":
                    self.controller?.finishScrollCapture(immediateAction: .pin)
                    return nil
                default:
                    break
                }
            }
            return event
        }
        globalEscapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !self.isTornDown else { return }
            if event.keyCode == 53 {
                self.controller?.cancelScrollCapture()
            }
        }
    }

    private func removeKeyMonitors() {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
        if let monitor = globalEscapeMonitor {
            NSEvent.removeMonitor(monitor)
            globalEscapeMonitor = nil
        }
    }
}

// MARK: - 1. Outer Capture Frame Border

/// Click-through border positioned strictly outside the live scrolling capture region so scroll events
/// pass uninterrupted to the target application beneath.
private final class ShotScrollBorderPanel: NSPanel {
    private static let outerPadding: CGFloat = 4

    private var stateTask: Task<Void, Never>?
    private let borderView: ShotScrollBorderView
    private var isTornDown = false

    init(target: ShotScrollTarget, controller: ShotController) {
        let panelFrame = target.rect.insetBy(dx: -Self.outerPadding, dy: -Self.outerPadding)
        self.borderView = ShotScrollBorderView(frame: NSRect(origin: .zero, size: panelFrame.size))

        super.init(
            contentRect: panelFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        configureShotFloatingPanel(level: .floating, ignoresMouseEvents: true)
        borderView.autoresizingMask = [.width, .height]
        contentView = borderView

        stateTask = Task { [weak self, weak controller] in
            for await feedback in Observations({ controller?.scrollProgress?.feedback ?? .ready }) {
                guard let self, !self.isTornDown, controller != nil else { break }
                self.borderView.feedback = feedback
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
        orderOut(nil)
        contentView = nil
    }
}

private final class ShotScrollBorderView: NSView {
    var feedback: ShotScrollFeedback = .ready {
        didSet {
            if feedback != oldValue {
                needsDisplay = true
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let dashColor: NSColor = switch feedback {
        case .tooFast, .reachedLimit:
            NSColor.systemOrange
        case .reachedBottom:
            NSColor.systemGreen
        case .ready, .stitching, .autoScrolling, .scrolledBackward:
            NSColor.controlAccentColor
        }
        ShotOverlayDrawing.drawDashedRectBorder(
            in: bounds,
            inset: 1.5,
            baseColor: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.78),
            baseWidth: 1.5,
            dashColor: dashColor.withAlphaComponent(0.96).cgColor,
            dashWidth: 1.75,
            dashPattern: [7, 5],
            in: ctx
        )
    }
}

// MARK: - 2. Live Stitched Preview Panel

/// Floating dark-frost side preview strip showing the stitched long screenshot growing in real time.
private final class ShotScrollPreviewPanel: NSPanel {
    private var isTornDown = false

    init(
        target: ShotScrollTarget,
        screenVisibleFrame: NSRect,
        controller: ShotController
    ) {
        let initialFrame = ShotScrollHUDLayout.previewPanelFrame(
            targetRect: target.rect,
            visibleFrame: screenVisibleFrame
        )

        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        configureShotFloatingPanel(
            level: NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1),
            ignoresMouseEvents: false
        )
        isMovableByWindowBackground = true

        let host = FirstMouseHostingView(
            rootView: ShotScrollPreviewContentView(target: target, controller: controller)
        )
        host.frame = NSRect(origin: .zero, size: initialFrame.size)
        host.autoresizingMask = [.width, .height]
        contentView = host
    }

    isolated deinit {
        tearDown()
    }

    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        orderOut(nil)
        contentView = nil
    }
}

private struct ShotScrollPreviewContentView: View {
    let target: ShotScrollTarget
    let controller: ShotController

    var body: some View {
        let progress = controller.scrollProgress
        let targetLogicalHeight = max(1, target.rect.height)
        let currentLogicalHeight = progress.map { CGFloat($0.logicalHeight) } ?? targetLogicalHeight
        let ratio = max(1.0, currentLogicalHeight / targetLogicalHeight)

        VStack(spacing: 6) {
            HStack(spacing: 6) {
                ShotSymbolIcon("rectangle.expand.vertical", baseSize: 11, weight: .semibold)
                    .foregroundStyle(SoftLiveTheme.accent)
                Text(L10n.tr("长图预览", "Preview"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.9))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(String(format: "%.1f×", ratio))
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.75))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.white.opacity(0.10), in: Capsule())
            }
            .padding(.horizontal, 8)
            .padding(.top, 8)

            ShotScrollPreviewImageRepresentable(image: progress?.previewImage)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
        }
        .shotDarkFrostChrome(
            in: RoundedRectangle(cornerRadius: 14, style: .continuous),
            shadowOpacity: 0.34,
            shadowRadius: 14,
            shadowY: 5
        )
        .padding(8)
        .environment(\.colorScheme, .dark)
    }
}

private struct ShotScrollPreviewImageRepresentable: NSViewRepresentable {
    let image: CGImage?

    func makeNSView(context: Context) -> ShotScrollPreviewImageView {
        let view = ShotScrollPreviewImageView()
        view.image = image
        return view
    }

    func updateNSView(_ view: ShotScrollPreviewImageView, context: Context) {
        view.image = image
    }
}

/// Pure CoreGraphics vertical strip view anchored to the newest bottom edge as the stitched image grows.
private final class ShotScrollPreviewImageView: NSView {
    var image: CGImage? {
        didSet {
            if image !== oldValue {
                needsDisplay = true
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setFillColor(CGColor(srgbRed: 0.05, green: 0.06, blue: 0.08, alpha: 0.86))
        ctx.fill(bounds)

        guard let image, image.width > 0, image.height > 0, bounds.width > 2, bounds.height > 2 else { return }

        let insetBounds = bounds.insetBy(dx: 3, dy: 3)
        let widthFitScale = insetBounds.width / CGFloat(image.width)
        let scaledHeight = CGFloat(image.height) * widthFitScale

        ctx.saveGState()
        ctx.clip(to: insetBounds)
        ctx.interpolationQuality = .medium

        if scaledHeight <= insetBounds.height {
            // Fits inside the preview box: align from top so growth feels natural.
            let drawRect = CGRect(
                x: insetBounds.minX,
                y: insetBounds.maxY - scaledHeight,
                width: insetBounds.width,
                height: scaledHeight
            )
            ctx.draw(image, in: drawRect)
        } else {
            // Taller than preview box: pin the newest bottom scanlines to the bottom edge.
            let drawRect = CGRect(
                x: insetBounds.minX,
                y: insetBounds.minY,
                width: insetBounds.width,
                height: scaledHeight
            )
            ctx.draw(image, in: drawRect)

            // Subtle top fade to indicate earlier stitched content above.
            let fadeHeight = min(22, insetBounds.height * 0.14)
            let colors = [
                CGColor(srgbRed: 0.05, green: 0.06, blue: 0.08, alpha: 0.85),
                CGColor(srgbRed: 0.05, green: 0.06, blue: 0.08, alpha: 0.0),
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: ShotCoordinateMath.sRGB, colors: colors, locations: [0, 1]) {
                ctx.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: insetBounds.maxY),
                    end: CGPoint(x: 0, y: insetBounds.maxY - fadeHeight),
                    options: []
                )
            }
        }
        ctx.restoreGState()
    }
}

// MARK: - 3. Floating Scrolling Control Bar

/// Draggable, non-activating floating dark-frost control bar excluded from `SCStream`.
private final class ShotScrollControlBarPanel: NSPanel {
    fileprivate static let shadowInset: CGFloat = 18

    private let screenVisibleFrame: NSRect
    private var host: FirstMouseHostingView<ShotScrollControlBarObservedView>?
    private var layoutTask: Task<Void, Never>?
    private var isTornDown = false

    init(
        target: ShotScrollTarget,
        screenVisibleFrame: NSRect,
        controller: ShotController
    ) {
        self.screenVisibleFrame = screenVisibleFrame

        let rootView = ShotScrollControlBarObservedView(target: target, controller: controller)
        let hostingView = FirstMouseHostingView(rootView: rootView, sizingOptions: [.intrinsicContentSize])
        hostingView.layoutSubtreeIfNeeded()
        let fitting = hostingView.fittingSize
        hostingView.sizingOptions = []

        let size = NSSize(
            width: max(220, ceil(fitting.width) + 4),
            height: max(76, ceil(fitting.height) + 4)
        )

        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        configureShotFloatingPanel(
            level: NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1),
            ignoresMouseEvents: false
        )
        isMovableByWindowBackground = true

        hostingView.frame = NSRect(origin: .zero, size: size)
        hostingView.autoresizingMask = [.width, .height]
        contentView = hostingView
        host = hostingView

        let origin = ShotScrollHUDLayout.controlBarOrigin(
            size: size,
            targetRect: target.rect,
            visibleFrame: screenVisibleFrame,
            shadowInset: Self.shadowInset
        )
        setFrameOrigin(origin)

        layoutTask = Task { [weak self, weak controller] in
            for await _ in Observations({
                (controller?.scrollState, controller?.scrollProgress?.feedback, controller?.scrollProgress?.isAutoScrolling)
            }) {
                guard let self, !self.isTornDown, controller != nil else { break }
                // Wait one runloop turn for SwiftUI to reflect the new text width before refitting horizontally.
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled, !self.isTornDown else { break }
                self.refitPreservingBottomCenter()
            }
        }
    }

    isolated deinit {
        tearDown()
    }

    override var canBecomeKey: Bool { true }

    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        layoutTask?.cancel()
        layoutTask = nil
        host = nil
        orderOut(nil)
        contentView = nil
    }

    private func refitPreservingBottomCenter() {
        guard let host else { return }
        host.sizingOptions = [.intrinsicContentSize]
        host.invalidateIntrinsicContentSize()
        host.layoutSubtreeIfNeeded()
        let fitting = host.fittingSize
        host.sizingOptions = []

        guard fitting.width > 1, fitting.height > 1 else { return }
        let newWidth = max(220, ceil(fitting.width) + 4)
        let newHeight = max(76, ceil(fitting.height) + 4)
        guard abs(newWidth - frame.width) > 1 || abs(newHeight - frame.height) > 1 else { return }

        let desiredX = frame.midX - newWidth / 2
        let minX = screenVisibleFrame.minX + 8 - Self.shadowInset
        let maxX = max(minX, screenVisibleFrame.maxX - newWidth - 8 + Self.shadowInset)
        let clampedX = min(max(minX, desiredX), maxX)
        let clampedY = min(
            max(screenVisibleFrame.minY - Self.shadowInset + 4, frame.minY),
            max(screenVisibleFrame.minY - Self.shadowInset + 4, screenVisibleFrame.maxY - newHeight + Self.shadowInset - 4)
        )
        setFrame(NSRect(x: round(clampedX), y: round(clampedY), width: newWidth, height: newHeight), display: true)
        host.frame = NSRect(origin: .zero, size: frame.size)
    }
}

private struct ShotScrollControlBarObservedView: View {
    let target: ShotScrollTarget
    let controller: ShotController

    var body: some View {
        ShotScrollControlBarView(
            state: controller.scrollState,
            targetSize: target.rect.size,
            progress: controller.scrollProgress,
            onToggleAutoScroll: { controller.toggleScrollAutoScroll() },
            onReset: { controller.resetScrollCapture() },
            onAction: { action in controller.finishScrollCapture(immediateAction: action) },
            onCancel: { controller.cancelScrollCapture() }
        )
        .padding(ShotScrollControlBarPanel.shadowInset)
    }
}

struct ShotScrollControlBarView: View {
    let state: ShotScrollState
    let targetSize: CGSize
    let progress: ShotScrollProgress?
    let onToggleAutoScroll: () -> Void
    let onReset: () -> Void
    let onAction: (ShotImmediateAction) -> Void
    let onCancel: () -> Void

    @State private var hoveredID: String?

    var body: some View {
        let feedback = progress?.feedback ?? .ready
        let isAutoScrolling = progress?.isAutoScrolling ?? false
        let widthText = progress.map(\.logicalWidth) ?? Int(targetSize.width.rounded())
        let heightText = progress.map(\.logicalHeight) ?? Int(targetSize.height.rounded())

        VStack(spacing: 6) {
            if state != .finalizing {
                feedbackBanner(for: feedback)
            }

            Group {
                if state == .finalizing {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(L10n.tr("正在合成长截图…", "Compositing Long Screenshot…"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.92))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 40)
                } else {
                    HStack(spacing: 4) {
                        HStack(spacing: 7) {
                            Circle()
                                .fill(statusDotColor(for: feedback))
                                .frame(width: 8, height: 8)

                            Text(verbatim: "\(widthText) × \(heightText)")
                                .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                                .foregroundStyle(Color.white)
                                .lineLimit(1)
                                .frame(minWidth: 74, alignment: .leading)
                        }
                        .padding(.trailing, 2)

                        ShotDarkFrostDivider(horizontalPadding: 3)

                        HStack(spacing: 3) {
                            autoScrollChip(isActive: isAutoScrolling)

                            ShotDarkFrostIconButton(
                                id: "reset",
                                hoveredID: $hoveredID,
                                symbol: "arrow.counterclockwise",
                                diameter: 28,
                                help: L10n.tr("重新拼接", "Reset Stitch"),
                                action: onReset
                            )
                        }

                        ShotDarkFrostDivider(horizontalPadding: 3)

                        HStack(spacing: 2) {
                            ShotDarkFrostIconButton(
                                id: "pin",
                                hoveredID: $hoveredID,
                                symbol: "pin",
                                diameter: 28,
                                idleOpacity: 0.88,
                                help: L10n.tr("贴图置顶 (⌘P)", "Pin to Desktop (⌘P)")
                            ) {
                                onAction(.pin)
                            }

                            ShotDarkFrostIconButton(
                                id: "save",
                                hoveredID: $hoveredID,
                                symbol: "square.and.arrow.down",
                                diameter: 28,
                                idleOpacity: 0.88,
                                help: L10n.tr("保存 (⌘S)", "Save (⌘S)")
                            ) {
                                onAction(.save)
                            }

                            ShotDarkFrostIconButton(
                                id: "copy",
                                hoveredID: $hoveredID,
                                symbol: "doc.on.doc",
                                diameter: 28,
                                idleOpacity: 0.88,
                                help: L10n.tr("复制 (⌘C)", "Copy (⌘C)")
                            ) {
                                onAction(.copy)
                            }
                        }

                        ShotDarkFrostDivider(horizontalPadding: 3)

                        HStack(spacing: 2) {
                            confirmButton

                            ShotDarkFrostIconButton(
                                id: "cancel",
                                hoveredID: $hoveredID,
                                symbol: "xmark",
                                diameter: 28,
                                idleOpacity: 0.88,
                                help: L10n.tr("取消 (Esc)", "Cancel (Esc)"),
                                action: onCancel
                            )
                        }
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 6)
                    .frame(height: 40)
                }
            }
            .shotDarkFrostChrome(in: Capsule(), shadowOpacity: 0.38, shadowRadius: 14, shadowY: 5)
        }
        .environment(\.colorScheme, .dark)
    }

    private func feedbackBanner(for feedback: ShotScrollFeedback) -> some View {
        HStack(spacing: 5) {
            if feedback == .tooFast || feedback == .reachedLimit {
                ShotSymbolIcon("exclamationmark.triangle.fill", baseSize: 10.5)
                    .foregroundStyle(SoftLiveTheme.warning)
            } else if feedback == .reachedBottom {
                ShotSymbolIcon("checkmark.circle.fill", baseSize: 10.5)
                    .foregroundStyle(Color.green)
            }
            Text(feedback.localizedTitle)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.92))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .shotDarkFrostChrome(in: Capsule(), shadowOpacity: 0.26, shadowRadius: 8, shadowY: 2)
    }

    private func autoScrollChip(isActive: Bool) -> some View {
        let hovered = hoveredID == "auto"
        return HStack(spacing: 4) {
            ShotSymbolIcon(isActive ? "stop.circle.fill" : "arrow.down.circle", baseSize: 12)
            Text(isActive ? L10n.tr("停止自动", "Stop Auto") : L10n.tr("自动滚动", "Auto"))
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(Color.white.opacity(isActive || hovered ? 1.0 : 0.86))
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background {
            if isActive {
                Capsule().fill(SoftLiveTheme.accent.opacity(hovered ? 0.58 : 0.45))
            } else if hovered {
                Capsule().fill(Color.white.opacity(0.14))
            } else {
                Capsule().fill(Color.white.opacity(0.08))
            }
        }
        .contentShape(Capsule())
        .shotTrackHover("auto", in: $hoveredID)
        .onTapGesture(perform: onToggleAutoScroll)
        .help(
            isActive
                ? L10n.tr("停止自动滚动", "Stop Auto-Scroll")
                : L10n.tr("自动向下滚动（需要辅助功能权限）", "Auto-Scroll Down (Requires Accessibility)")
        )
    }

    private var confirmButton: some View {
        let hovered = hoveredID == "confirm"
        return ShotSymbolIcon("checkmark", baseSize: 12.5, weight: .bold)
            .foregroundStyle(Color.white)
            .frame(width: 34, height: 28)
            .background(SoftLiveTheme.accent.opacity(hovered ? 0.86 : 1.0), in: Capsule())
            .contentShape(Capsule())
            .shotTrackHover("confirm", in: $hoveredID)
            .onTapGesture {
                onAction(.followPreference)
            }
            .help(L10n.tr("确认到悬浮卡片 (Return)", "Confirm to Quick Access (Return)"))
    }

    private func statusDotColor(for feedback: ShotScrollFeedback) -> Color {
        switch feedback {
        case .tooFast, .reachedLimit:
            SoftLiveTheme.warning
        case .reachedBottom:
            .green
        case .ready, .stitching, .autoScrolling, .scrolledBackward:
            SoftLiveTheme.accent
        }
    }
}
