import AppKit
import CoreGraphics
import Observation
import SwiftUI

/// Pure layout placement helpers for the live scrolling-capture preview strip and control bar.
nonisolated enum ShotScrollHUDLayout {
    /// Visible dark-frost card width (excluding outer transparent shadow margins).
    static let previewCardWidth: CGFloat = 148
    /// Transparent margin around the preview card so drop shadows never clip against panel bounds.
    static let previewShadowInset: CGFloat = 20
    /// Inner card padding around header and preview image.
    static let previewCardPadding: CGFloat = 8
    /// Fixed height of the header row (`icon + title + ratio pill`).
    static let previewHeaderHeight: CGFloat = 18
    /// Vertical spacing between header row and image well.
    static let previewHeaderSpacing: CGFloat = 6
    /// Minimum image well height for extremely wide/short capture regions.
    static let previewMinImageHeight: CGFloat = 32
    /// Non-image vertical chrome inside the visible card (`top + header + spacing + bottom`).
    static var previewCardVerticalChrome: CGFloat {
        previewCardPadding * 2 + previewHeaderHeight + previewHeaderSpacing
    }
    /// Inner image well width (`cardWidth - 2 * cardPadding`).
    static var previewImageWidth: CGFloat {
        previewCardWidth - previewCardPadding * 2
    }

    static func previewCardHeight(
        contentSize: CGSize,
        visibleFrame: CGRect,
        cardWidth: CGFloat = previewCardWidth
    ) -> CGFloat {
        let maxCardHeight = max(180, min(480, visibleFrame.height - 64))
        let maxImageHeight = max(previewMinImageHeight, maxCardHeight - previewCardVerticalChrome)
        let imageWidth = max(1, cardWidth - previewCardPadding * 2)

        let idealImageHeight: CGFloat
        if contentSize.width > 0, contentSize.height > 0 {
            idealImageHeight = ceil(imageWidth * (contentSize.height / contentSize.width))
        } else {
            idealImageHeight = previewMinImageHeight
        }
        let clampedImageHeight = min(maxImageHeight, max(previewMinImageHeight, idealImageHeight))
        return previewCardVerticalChrome + clampedImageHeight
    }

    static func previewPanelFrame(
        targetRect: CGRect,
        visibleFrame: CGRect,
        contentSize: CGSize? = nil,
        cardWidth: CGFloat = previewCardWidth,
        shadowInset: CGFloat = previewShadowInset,
        margin: CGFloat = 14
    ) -> CGRect {
        let cardHeight = previewCardHeight(
            contentSize: contentSize ?? targetRect.size,
            visibleFrame: visibleFrame,
            cardWidth: cardWidth
        )

        let desiredCardMinY = targetRect.maxY - cardHeight
        let minCardY = visibleFrame.minY + 12
        let maxCardY = max(minCardY, visibleFrame.maxY - cardHeight - 12)
        let clampedCardMinY = min(max(minCardY, desiredCardMinY), maxCardY)

        let rightX = targetRect.maxX + margin
        let leftX = targetRect.minX - margin - cardWidth
        let cardX: CGFloat
        if rightX + cardWidth <= visibleFrame.maxX - 8 {
            cardX = rightX
        } else if leftX >= visibleFrame.minX + 8 {
            cardX = leftX
        } else {
            cardX = max(visibleFrame.minX + 8, visibleFrame.maxX - cardWidth - 12)
        }

        return CGRect(
            x: round(cardX - shadowInset),
            y: round(clampedCardMinY - shadowInset),
            width: round(cardWidth + shadowInset * 2),
            height: round(cardHeight + shadowInset * 2)
        )
    }

    /// Resizes a user-repositioned preview panel downward from its current top-left card corner.
    static func resizedPreviewPanelFrame(
        preservingTopLeftOf currentFrame: CGRect,
        contentSize: CGSize,
        visibleFrame: CGRect,
        cardWidth: CGFloat = previewCardWidth,
        shadowInset: CGFloat = previewShadowInset
    ) -> CGRect {
        let cardHeight = previewCardHeight(
            contentSize: contentSize,
            visibleFrame: visibleFrame,
            cardWidth: cardWidth
        )
        let currentCardMinX = currentFrame.minX + shadowInset
        let currentCardMaxY = currentFrame.maxY - shadowInset

        let minCardX = visibleFrame.minX + 8
        let maxCardX = max(minCardX, visibleFrame.maxX - cardWidth - 8)
        let clampedCardMinX = min(max(minCardX, currentCardMinX), maxCardX)

        let desiredCardMinY = currentCardMaxY - cardHeight
        let minCardY = visibleFrame.minY + 12
        let maxCardY = max(minCardY, visibleFrame.maxY - cardHeight - 12)
        let clampedCardMinY = min(max(minCardY, desiredCardMinY), maxCardY)

        return CGRect(
            x: round(clampedCardMinX - shadowInset),
            y: round(clampedCardMinY - shadowInset),
            width: round(cardWidth + shadowInset * 2),
            height: round(cardHeight + shadowInset * 2)
        )
    }

    /// Computes the AppKit bottom-left origin Y for the centered scrolling-capture guidance pill so it
    /// always sits cleanly below both the menu bar and any MacBook Pro camera notch.
    static func guidancePillOriginY(
        boundsHeight: CGFloat,
        topBarInset: CGFloat,
        pillHeight: CGFloat = 30
    ) -> CGFloat {
        let topClearance = max(44, max(0, topBarInset) + 14)
        return max(16, boundsHeight - topClearance - pillHeight)
    }

    static func controlBarOrigin(
        size: CGSize,
        targetRect: CGRect,
        visibleFrame: CGRect,
        shadowInset: CGFloat = 18,
        margin: CGFloat = 12
    ) -> CGPoint {
        ShotFloatingControlBarLayout.origin(
            size: size,
            targetRect: targetRect,
            visibleFrame: visibleFrame,
            shadowInset: shadowInset,
            margin: margin
        )
    }
}

private extension ShotScrollFeedback {
    var statusNSColor: NSColor {
        switch self {
        case .tooFast, .reachedLimit:
            SoftLiveTheme.warningNSColor
        case .reachedBottom:
            .systemGreen
        case .ready, .stitching, .autoScrolling, .scrolledBackward:
            SoftLiveTheme.accentNSColor
        }
    }

    var statusColor: Color {
        switch self {
        case .tooFast, .reachedLimit:
            SoftLiveTheme.warning
        case .reachedBottom:
            .green
        case .ready, .stitching, .autoScrolling, .scrolledBackward:
            SoftLiveTheme.accent
        }
    }

    var bannerSymbol: String? {
        switch self {
        case .tooFast, .reachedLimit:
            "exclamationmark.triangle.fill"
        case .reachedBottom:
            "checkmark.circle.fill"
        case .ready, .stitching, .autoScrolling, .scrolledBackward:
            nil
        }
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
            screenVisibleFrame: visibleFrame,
            targetRect: target.rect,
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
        enterFinalizingState()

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
            for await feedback in Observations({ controller?.scrollFeedback ?? .ready }) {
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
        ShotOverlayDrawing.drawDashedRectBorder(
            in: bounds,
            inset: 1.5,
            baseColor: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.78),
            baseWidth: 1.5,
            dashColor: feedback.statusNSColor.withAlphaComponent(0.96).cgColor,
            dashWidth: 1.75,
            dashPattern: [7, 5],
            in: ctx
        )
    }
}

// MARK: - 2. Live Stitched Preview Panel

@Observable
private final class ShotScrollPreviewModel {
    var image: CGImage?
    var heightRatioTenths: Int = 10
}

/// Floating dark-frost side preview strip that stays transparent until the first frame arrives,
/// then hugs the actual stitched aspect ratio and grows smoothly downward as scrolling progresses.
private final class ShotScrollPreviewPanel: NSPanel, NSWindowDelegate {
    private let targetRect: CGRect
    private let screenVisibleFrame: NSRect
    private let model = ShotScrollPreviewModel()
    private var host: FirstMouseHostingView<ShotScrollPreviewPanelRootView>?
    private var stateTask: Task<Void, Never>?
    private var hasCustomPosition = false
    private var isUpdatingFrame = false
    private var isTornDown = false

    init(
        screenVisibleFrame: NSRect,
        targetRect: CGRect,
        controller: ShotController
    ) {
        self.targetRect = targetRect
        self.screenVisibleFrame = screenVisibleFrame

        let initialFrame = ShotScrollHUDLayout.previewPanelFrame(
            targetRect: targetRect,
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
            ignoresMouseEvents: true
        )
        isMovableByWindowBackground = true
        delegate = self

        let hostingView = FirstMouseHostingView(
            rootView: ShotScrollPreviewPanelRootView(model: model),
            hitTestMargin: ShotScrollHUDLayout.previewShadowInset
        )
        hostingView.frame = NSRect(origin: .zero, size: initialFrame.size)
        hostingView.autoresizingMask = [.width, .height]
        contentView = hostingView
        host = hostingView

        if let initialSnapshot = controller.scrollPreview {
            applyPreview(initialSnapshot)
        }

        stateTask = Task { [weak self, weak controller] in
            for await snapshot in Observations({ controller?.scrollPreview }) {
                guard let self, !self.isTornDown, controller != nil else { break }
                self.applyPreview(snapshot)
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
        delegate = nil
        host = nil
        orderOut(nil)
        contentView = nil
    }

    func windowDidMove(_ notification: Notification) {
        guard !isUpdatingFrame, !isTornDown, model.image != nil else { return }
        hasCustomPosition = true
    }

    private func applyPreview(_ snapshot: ShotScrollPreviewSnapshot?) {
        guard let snapshot, let image = snapshot.image, image.width > 0, image.height > 0 else {
            if model.image != nil {
                model.image = nil
            }
            if !ignoresMouseEvents {
                ignoresMouseEvents = true
            }
            return
        }

        let contentSize = CGSize(width: image.width, height: image.height)
        let targetFrame: CGRect
        if hasCustomPosition {
            let activeVisibleFrame = screen?.visibleFrame ?? screenVisibleFrame
            targetFrame = ShotScrollHUDLayout.resizedPreviewPanelFrame(
                preservingTopLeftOf: frame,
                contentSize: contentSize,
                visibleFrame: activeVisibleFrame
            )
        } else {
            targetFrame = ShotScrollHUDLayout.previewPanelFrame(
                targetRect: targetRect,
                visibleFrame: screenVisibleFrame,
                contentSize: contentSize
            )
        }

        let wasHidden = model.image == nil
        let frameChanged = abs(targetFrame.origin.x - frame.origin.x) > 0.5
            || abs(targetFrame.origin.y - frame.origin.y) > 0.5
            || abs(targetFrame.width - frame.width) > 0.5
            || abs(targetFrame.height - frame.height) > 0.5

        if model.image !== image {
            model.image = image
        }
        if model.heightRatioTenths != snapshot.heightRatioTenths {
            model.heightRatioTenths = snapshot.heightRatioTenths
        }

        if frameChanged {
            isUpdatingFrame = true
            setFrame(targetFrame, display: false, animate: false)
            host?.frame = NSRect(origin: .zero, size: frame.size)
            isUpdatingFrame = false
        }

        if wasHidden {
            ignoresMouseEvents = false
        }

        if wasHidden || frameChanged {
            host?.layoutSubtreeIfNeeded()
            displayIfNeeded()
        }
    }
}

private struct ShotScrollPreviewPanelRootView: View {
    let model: ShotScrollPreviewModel

    var body: some View {
        if let image = model.image {
            ShotScrollPreviewCardView(
                image: image,
                heightRatioTenths: model.heightRatioTenths
            )
        } else {
            Color.clear
        }
    }
}

struct ShotScrollPreviewCardView: View {
    let image: CGImage?
    let heightRatioTenths: Int

    var body: some View {
        let ratio = Double(max(10, heightRatioTenths)) / 10.0

        VStack(spacing: ShotScrollHUDLayout.previewHeaderSpacing) {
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
            .frame(height: ShotScrollHUDLayout.previewHeaderHeight)

            ShotScrollPreviewImageRepresentable(image: image)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                }
        }
        .padding(ShotScrollHUDLayout.previewCardPadding)
        .shotDarkFrostChrome(
            in: RoundedRectangle(cornerRadius: 16, style: .continuous),
            shadowOpacity: 0.34,
            shadowRadius: 10,
            shadowY: 4
        )
        .padding(ShotScrollHUDLayout.previewShadowInset)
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

/// Pure CoreGraphics vertical strip view tightly hugging the stitched preview and pinning the newest
/// bottom scanlines once the card reaches its maximum screen height.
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
        guard let image, image.width > 0, image.height > 0, bounds.width > 1, bounds.height > 1 else {
            return
        }

        let widthFitScale = bounds.width / CGFloat(image.width)
        let scaledHeight = CGFloat(image.height) * widthFitScale

        ctx.saveGState()
        ctx.clip(to: bounds)
        ctx.interpolationQuality = .high

        if abs(scaledHeight - bounds.height) <= 1.5 {
            // Adaptive height match: fill edge-to-edge without any empty black gap.
            ctx.draw(image, in: bounds)
        } else if scaledHeight < bounds.height {
            // Ultra-wide/short target clamped to `previewMinImageHeight`: center on subtle dark-frost well.
            ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 0.72))
            ctx.fill(bounds)
            let drawRect = CGRect(
                x: bounds.minX,
                y: bounds.midY - scaledHeight / 2,
                width: bounds.width,
                height: scaledHeight
            )
            ctx.draw(image, in: drawRect)
        } else {
            // Taller than max card height: pin the newest bottom scanlines to the bottom edge.
            let drawRect = CGRect(
                x: bounds.minX,
                y: bounds.minY,
                width: bounds.width,
                height: scaledHeight
            )
            ctx.draw(image, in: drawRect)

            // Subtle top fade to indicate earlier stitched content above.
            let fadeHeight = min(24, bounds.height * 0.14)
            let colors = [
                CGColor(srgbRed: 0.06, green: 0.07, blue: 0.10, alpha: 0.84),
                CGColor(srgbRed: 0.06, green: 0.07, blue: 0.10, alpha: 0.0),
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: ShotCoordinateMath.sRGB, colors: colors, locations: [0, 1]) {
                ctx.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: bounds.maxY),
                    end: CGPoint(x: 0, y: bounds.maxY - fadeHeight),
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

    private final class SizeRelay {
        var onSizeChanged: ((CGSize) -> Void)?
    }

    private let screenVisibleFrame: NSRect
    private let sizeRelay = SizeRelay()
    private var host: FirstMouseHostingView<ShotScrollControlBarObservedView>?
    private var refitTask: Task<Void, Never>?
    private var isTornDown = false

    init(
        target: ShotScrollTarget,
        screenVisibleFrame: NSRect,
        controller: ShotController
    ) {
        self.screenVisibleFrame = screenVisibleFrame

        let relay = sizeRelay
        let rootView = ShotScrollControlBarObservedView(
            target: target,
            controller: controller,
            onSizeChanged: { size in relay.onSizeChanged?(size) }
        )
        let hostingView = FirstMouseHostingView(rootView: rootView)
        let fitting = hostingView.measureFittingSize()
        let size = Self.panelSize(for: fitting)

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

        sizeRelay.onSizeChanged = { [weak self] newSize in
            guard let self, !self.isTornDown else { return }
            self.scheduleRefit(to: newSize)
        }
    }

    isolated deinit {
        tearDown()
    }

    override var canBecomeKey: Bool { true }

    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        refitTask?.cancel()
        refitTask = nil
        sizeRelay.onSizeChanged = nil
        host = nil
        orderOut(nil)
        contentView = nil
    }

    private static func panelSize(for contentSize: CGSize) -> NSSize {
        NSSize(
            width: max(220, ceil(contentSize.width) + 4),
            height: max(76, ceil(contentSize.height) + 4)
        )
    }

    private func scheduleRefit(to contentSize: CGSize) {
        guard contentSize.width > 1, contentSize.height > 1 else { return }
        let targetSize = Self.panelSize(for: contentSize)
        guard abs(targetSize.width - frame.width) > 1 || abs(targetSize.height - frame.height) > 1 else { return }

        // Apply on the next MainActor turn rather than synchronously inside `.onGeometryChange`
        // to avoid AppKit `_NSDetectedLayoutRecursion` on macOS 26.
        refitTask?.cancel()
        refitTask = Task { @MainActor [weak self] in
            guard let self, !self.isTornDown, !Task.isCancelled else { return }
            self.refitTask = nil
            self.applySizePreservingBottomCenter(targetSize)
        }
    }

    private func applySizePreservingBottomCenter(_ newSize: NSSize) {
        guard abs(newSize.width - frame.width) > 1 || abs(newSize.height - frame.height) > 1 else { return }
        let origin = ShotFloatingControlBarLayout.clampedOrigin(
            desiredX: frame.midX - newSize.width / 2,
            desiredY: frame.minY,
            size: newSize,
            visibleFrame: screenVisibleFrame,
            shadowInset: Self.shadowInset
        )
        setFrame(NSRect(origin: origin, size: newSize), display: true)
        host?.frame = NSRect(origin: .zero, size: frame.size)
    }
}

private struct ShotScrollControlBarObservedView: View {
    let target: ShotScrollTarget
    let controller: ShotController
    let onSizeChanged: (CGSize) -> Void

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
        .fixedSize()
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { newSize in
            onSizeChanged(newSize)
        }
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
                                .fill(feedback.statusColor)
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

                        ShotDarkFrostDeliveryActions(
                            hoveredID: $hoveredID,
                            diameter: 28,
                            idleOpacity: 0.88,
                            dividerPadding: 3,
                            confirmDimsOnHover: true,
                            onAction: onAction,
                            onCancel: onCancel
                        )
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
            if let symbol = feedback.bannerSymbol {
                ShotSymbolIcon(symbol, baseSize: 10.5)
                    .foregroundStyle(feedback.statusColor)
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
}
