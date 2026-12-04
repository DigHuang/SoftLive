import AppKit
import SwiftUI

/// Floating always-on-top pinned screenshot window with scroll-to-zoom, Option+scroll opacity, and context menu.
final class ShotPinnedWindow: NSPanel {
    private let document: ShotDocument
    private weak let controller: ShotController?
    private var zoomScale: CGFloat = 1.0
    private var pinnedOpacity: CGFloat = 1.0
    private var baseLogicalSize: NSSize
    private var lastDocumentLogicalSize: CGSize
    private var hudDismissTimer: Timer?
    private let canvasView: ShotPinnedCanvasView

    init(document: ShotDocument, controller: ShotController) {
        self.document = document
        self.controller = controller

        let rawSize = document.logicalSize
        self.lastDocumentLogicalSize = rawSize
        let activeScreen = NSScreen.shotActiveVisibleFrame
        self.baseLogicalSize = Self.fittedBaseSize(for: rawSize, in: activeScreen)
        self.canvasView = ShotPinnedCanvasView(document: document)

        super.init(
            contentRect: NSRect(origin: .zero, size: baseLogicalSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        configureShotFloatingPanel(
            level: .floating,
            collectionBehavior: [.canJoinAllSpaces, .fullScreenAuxiliary],
            hasShadow: true
        )
        // Window dragging is triggered explicitly from non-text `mouseDragged` via `performDrag(with:)`
        // so dragging across VisionKit Live Text selects text cleanly instead of moving the window.
        isMovableByWindowBackground = false

        canvasView.owner = self
        canvasView.frame = NSRect(origin: .zero, size: baseLogicalSize)
        canvasView.autoresizingMask = [.width, .height]
        contentView = canvasView

        setFrameOrigin(NSPoint(
            x: round(activeScreen.midX - baseLogicalSize.width / 2),
            y: round(activeScreen.midY - baseLogicalSize.height / 2)
        ))
    }

    isolated deinit {
        tearDown()
    }

    override var canBecomeKey: Bool { true }

    fileprivate var currentOpacityPercent: Int { Int((pinnedOpacity * 100).rounded()) }

    func tearDown() {
        hudDismissTimer?.invalidate()
        hudDismissTimer = nil
        canvasView.liveTextOverlay.deactivate()
    }

    func refreshImage() {
        let rawSize = document.logicalSize
        if abs(rawSize.width - lastDocumentLogicalSize.width) > 0.5
            || abs(rawSize.height - lastDocumentLogicalSize.height) > 0.5
        {
            lastDocumentLogicalSize = rawSize
            let visible = screen?.visibleFrame
                ?? NSScreen.main?.visibleFrame
                ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            baseLogicalSize = Self.fittedBaseSize(for: rawSize, in: visible)
            applyFrameForCurrentZoom()
        }
        canvasView.refreshImage()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if canvasView.liveTextOverlay.handleKeyEquivalent(
            event,
            performDefaultSelectAll: { super.performKeyEquivalent(with: event) }
        ) {
            return true
        }

        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods == .command {
            switch chars {
            case "w":
                closePin()
                return true
            case "c":
                copyImage()
                return true
            case "s":
                saveImage()
                return true
            case "0":
                setZoom(1.0)
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY
        guard abs(delta) > 0.01 else { return }

        if event.modifierFlags.contains(.option) {
            setPinnedOpacity(pinnedOpacity + (event.hasPreciseScrollingDeltas ? delta * 0.004 : delta * 0.05))
        } else {
            setZoom(zoomScale * (event.hasPreciseScrollingDeltas ? (1 + delta * 0.004) : (1 + delta * 0.06)))
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            if !canvasView.liveTextOverlay.clearSelection() {
                closePin()
            }
            return
        }
        super.keyDown(with: event)
    }

    fileprivate func copyImage() { controller?.copyDocument(document) }
    fileprivate func saveImage() { _ = controller?.saveDocument(document) }
    fileprivate func copyRecognizedText(_ text: String) { controller?.copyRecognizedText(text) }
    fileprivate func openEditor() { controller?.openEditor(for: document) }

    fileprivate func setZoom(_ target: CGFloat) {
        let clamped = min(max(target, 0.25), 3.0)
        guard abs(clamped - zoomScale) > 0.001 else { return }
        zoomScale = clamped
        applyFrameForCurrentZoom()
        showTransientBadge("\(Int((zoomScale * 100).rounded()))%")
    }

    fileprivate func setPinnedOpacity(_ target: CGFloat) {
        let clamped = min(max(target, 0.25), 1.0)
        guard abs(clamped - pinnedOpacity) > 0.005 else { return }
        pinnedOpacity = clamped
        alphaValue = clamped
        showTransientBadge("\(L10n.tr("透明度", "Opacity")) \(Int((clamped * 100).rounded()))%")
    }

    fileprivate func closePin() {
        canvasView.liveTextOverlay.deactivate()
        controller?.unpinDocument(id: document.id)
    }

    private func applyFrameForCurrentZoom() {
        let oldFrame = frame
        let newWidth = max(64, round(baseLogicalSize.width * zoomScale))
        let newHeight = max(48, round(baseLogicalSize.height * zoomScale))
        setFrame(
            NSRect(
                x: round(oldFrame.midX - newWidth / 2),
                y: round(oldFrame.midY - newHeight / 2),
                width: newWidth,
                height: newHeight
            ),
            display: true
        )
    }

    private func showTransientBadge(_ text: String) {
        canvasView.badgeText = text
        hudDismissTimer?.invalidate()
        hudDismissTimer = Timer.onMain(after: 1.1) { [weak self] in
            self?.canvasView.badgeText = nil
        }
    }

    private static func fittedBaseSize(for rawSize: CGSize, in visibleFrame: NSRect) -> NSSize {
        let safeW = max(rawSize.width, 1)
        let safeH = max(rawSize.height, 1)
        let fitScale = min(
            1.0,
            min((visibleFrame.width * 0.55) / safeW, (visibleFrame.height * 0.55) / safeH)
        )
        let scaledW = safeW * fitScale
        let scaledH = safeH * fitScale
        if scaledW >= 80 && scaledH >= 60 {
            return NSSize(width: round(scaledW), height: round(scaledH))
        }
        // Preserve aspect ratio when boosting tall or wide long screenshots to remain legible.
        let neededBoost = max(80 / max(scaledW, 1), 60 / max(scaledH, 1))
        let maxBoost = min((visibleFrame.width * 0.85) / max(scaledW, 1), (visibleFrame.height * 0.85) / max(scaledH, 1))
        let boost = max(1.0, min(neededBoost, maxBoost))
        return NSSize(
            width: max(80, round(scaledW * boost)),
            height: max(60, round(scaledH * boost))
        )
    }
}

private final class ShotPinnedCanvasView: NSView {
    private static let badgeTextAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold),
        .foregroundColor: NSColor.white,
    ]

    weak var owner: ShotPinnedWindow?
    let liveTextOverlay = ShotLiveTextOverlay()

    private let document: ShotDocument
    private var renderedImage: NSImage
    private var trackingArea: NSTrackingArea?
    private var pendingWindowDragEvent: NSEvent?
    private var controlsHost: FirstMouseHostingView<ShotPinnedControlsBar>?
    private var isHovered = false {
        didSet {
            if isHovered != oldValue {
                updateControlsVisibility()
                needsDisplay = true
            }
        }
    }

    var badgeText: String? {
        didSet { needsDisplay = true }
    }

    init(document: ShotDocument) {
        self.document = document
        self.renderedImage = document.renderedNSImage()
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true

        let controlsView = ShotPinnedControlsBar(
            liveText: liveTextOverlay.state,
            onCopy: { [weak self] in
                guard let self else { return }
                if !self.liveTextOverlay.copySelected() {
                    self.owner?.copyImage()
                }
            },
            onEdit: { [weak self] in self?.owner?.openEditor() },
            onClose: { [weak self] in self?.owner?.closePin() }
        )
        let host = FirstMouseHostingView(rootView: controlsView, sizingOptions: [.intrinsicContentSize])
        host.isHidden = true
        addSubview(host)
        self.controlsHost = host

        liveTextOverlay.onCopyText = { [weak self] text in self?.owner?.copyRecognizedText(text) }
        liveTextOverlay.onSelectionChanged = { [weak self] _ in
            self?.updateControlsVisibility()
            self?.needsDisplay = true
        }
        liveTextOverlay.onEscape = { [weak self] in self?.owner?.closePin() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func refreshImage() {
        renderedImage = document.renderedNSImage()
        activateLiveTextIfNeeded()
        needsDisplay = true
    }

    private func activateLiveTextIfNeeded() {
        guard bounds.width > 1, bounds.height > 1 else { return }
        liveTextOverlay.activate(in: self, for: document.renderedCGImage(), frame: bounds, below: controlsHost)
    }

    private func updateControlsVisibility() {
        controlsHost?.isHidden = !(isHovered || liveTextOverlay.state.hasSelection)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func layout() {
        super.layout()
        if let controlsHost {
            let size = controlsHost.fittingSize
            controlsHost.frame = NSRect(
                x: max(8, bounds.width - size.width - 8),
                y: max(8, bounds.height - size.height - 8),
                width: size.width,
                height: size.height
            )
        }
        if liveTextOverlay.state.isActive {
            liveTextOverlay.updateFrame(bounds)
        } else {
            activateLiveTextIfNeeded()
        }
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func mouseDown(with event: NSEvent) {
        let clearedSelection = liveTextOverlay.clearSelection()
        if event.clickCount == 2, !clearedSelection {
            pendingWindowDragEvent = nil
            owner?.closePin()
            return
        }
        pendingWindowDragEvent = event
    }

    override func mouseDragged(with event: NSEvent) {
        guard let downEvent = pendingWindowDragEvent else { return }
        let dx = event.locationInWindow.x - downEvent.locationInWindow.x
        let dy = event.locationInWindow.y - downEvent.locationInWindow.y
        guard hypot(dx, dy) >= 3 else { return }
        pendingWindowDragEvent = nil
        window?.performDrag(with: downEvent)
    }

    override func mouseUp(with event: NSEvent) { pendingWindowDragEvent = nil }

    override func rightMouseDown(with event: NSEvent) {
        let currentOpacity = owner?.currentOpacityPercent ?? 100
        var entries: [FrostMenuEntry] = [
            .item(title: L10n.tr("复制图片", "Copy Image")) { [weak self] in self?.owner?.copyImage() },
            .item(title: L10n.tr("保存图片", "Save Image")) { [weak self] in self?.owner?.saveImage() },
        ]
        if liveTextOverlay.hasRecognizedText {
            entries.append(
                .item(title: L10n.tr("复制全部文字", "Copy All Text")) { [weak self] in
                    _ = self?.liveTextOverlay.copyAll()
                }
            )
        }
        entries.append(contentsOf: [
            .item(title: L10n.tr("标注与美化套壳…", "Annotate & Beautify…")) { [weak self] in
                self?.owner?.openEditor()
            },
            .separator,
            .item(title: L10n.tr("还原 100% 大小", "Reset Zoom (100%)")) { [weak self] in
                self?.owner?.setZoom(1.0)
            },
            .submenu(
                title: L10n.tr("透明度", "Opacity"),
                entries: [100, 80, 60, 40].map { value in
                    .item(title: "\(value)%", isSelected: currentOpacity == value) { [weak self] in
                        self?.owner?.setPinnedOpacity(CGFloat(value) / 100.0)
                    }
                }
            ),
            .separator,
            .item(title: L10n.tr("关闭贴图", "Close Pin")) { [weak self] in
                self?.owner?.closePin()
            },
        ])

        let menu = FrostDropdownLayout.buildMenu(entries: entries, font: nil)
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.interpolationQuality = .high
        renderedImage.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1.0)

        let isHighlighted = isHovered || liveTextOverlay.state.hasSelection
        let borderColor = isHighlighted
            ? SoftLiveTheme.accentNSColor.withAlphaComponent(0.75)
            : NSColor.white.withAlphaComponent(0.28)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: 9.5, yRadius: 9.5)
        borderColor.setStroke()
        path.lineWidth = isHighlighted ? 1.5 : 1.0
        path.stroke()

        if let badgeText {
            drawBadge(badgeText, in: ctx)
        }
    }

    private func drawBadge(_ text: String, in ctx: CGContext) {
        ShotOverlayDrawing.drawPill(
            text,
            attributes: Self.badgeTextAttributes,
            origin: { size in CGPoint(x: bounds.midX - size.width / 2, y: 12) },
            horizontalPadding: 9,
            height: 24,
            cornerRadius: 12,
            in: bounds,
            context: ctx
        )
    }
}

private struct ShotPinnedControlsBar: View {
    let liveText: ShotLiveTextState
    let onCopy: () -> Void
    let onEdit: () -> Void
    let onClose: () -> Void

    @State private var hoveredID: String?

    var body: some View {
        HStack(spacing: 4) {
            pillButton(
                id: "copy",
                symbol: "doc.on.doc",
                help: liveText.hasSelection
                    ? L10n.tr("复制选中文字", "Copy Selected Text")
                    : L10n.tr("复制", "Copy"),
                isActive: liveText.hasSelection,
                action: onCopy
            )
            pillButton(
                id: "edit",
                symbol: "square.and.pencil",
                help: L10n.tr("标注与美化套壳", "Annotate & Beautify"),
                action: onEdit
            )
            pillButton(
                id: "close",
                symbol: "xmark",
                help: L10n.tr("关闭", "Close"),
                action: onClose
            )
        }
        .padding(4)
        .background(ShotSharedPalette.darkFrostPillSurface, in: Capsule())
        .overlay {
            Capsule().strokeBorder(ShotSharedPalette.darkFrostBorder, lineWidth: 0.5)
        }
    }

    private func pillButton(
        id: String,
        symbol: String,
        help: String,
        isActive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        ShotDarkFrostIconButton(
            id: id,
            hoveredID: $hoveredID,
            symbol: symbol,
            symbolSize: 12.0,
            diameter: 24,
            idleOpacity: 0.92,
            brightenOnHover: true,
            tone: isActive ? .prominent : .standard(hoverOpacity: 0.14),
            help: help,
            action: action
        )
    }
}
