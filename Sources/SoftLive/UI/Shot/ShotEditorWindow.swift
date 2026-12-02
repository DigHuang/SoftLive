import AppKit
import CoreGraphics
import SwiftUI

@Observable
private final class ShotEditorWindowState {
    var windowSize: NSSize = ShotEditorWindow.defaultSize
    let liveTextOverlay = ShotLiveTextOverlay()
}

/// Secondary post-commit Re-edit & Studio window opened on demand from Quick Access cards or Pinned windows.
/// Preserves all vector annotations and beautify configuration created on the frozen capture stage.
final class ShotEditorWindow: NSWindow, NSWindowDelegate {
    fileprivate static let defaultSize = NSSize(width: 980, height: 680)
    fileprivate static let minWindowSize = NSSize(width: 820, height: 580)

    let document: ShotDocument
    private weak var controller: ShotController?
    private let windowState = ShotEditorWindowState()

    override var minSize: NSSize {
        get { Self.minWindowSize }
        set { super.minSize = Self.minWindowSize }
    }

    override var contentMinSize: NSSize {
        get { Self.minWindowSize }
        set { super.contentMinSize = Self.minWindowSize }
    }

    init(document: ShotDocument, controller: ShotController) {
        self.document = document
        self.controller = controller

        super.init(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        windowState.liveTextOverlay.hitMode = .fullInterior
        windowState.liveTextOverlay.onCopyText = { [weak self] text in
            self?.controller?.copyRecognizedText(text)
        }

        title = L10n.tr("SoftLive Shot 编辑器", "SoftLive Shot Studio")
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenNone]
        delegate = self

        let rootView = ShotEditorView(
            document: document,
            controller: controller,
            windowState: windowState,
            onDone: { [weak self] in self?.close() }
        )
        let host = NSHostingView(rootView: rootView)
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        host.frame = NSRect(origin: .zero, size: Self.defaultSize)
        contentView = host

        minSize = Self.minWindowSize
        contentMinSize = Self.minWindowSize

        if let visible = NSScreen.main?.visibleFrame {
            setFrameOrigin(NSPoint(
                x: round(visible.midX - Self.defaultSize.width / 2),
                y: round(visible.midY - Self.defaultSize.height / 2)
            ))
        }
        windowState.windowSize = frame.size
    }

    func show() {
        windowState.windowSize = frame.size
        contentView?.frame = NSRect(origin: .zero, size: frame.size)
        NSApp.activate()
        makeKeyAndOrderFront(nil)
    }

    func deactivateLiveText() {
        windowState.liveTextOverlay.deactivate()
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        NSSize(
            width: max(frameSize.width, Self.minWindowSize.width),
            height: max(frameSize.height, Self.minWindowSize.height)
        )
    }

    func windowDidResize(_ notification: Notification) {
        windowState.windowSize = frame.size
        contentView?.frame = NSRect(origin: .zero, size: frame.size)
    }

    func windowWillClose(_ notification: Notification) {
        deactivateLiveText()
        contentView = nil
        controller?.closeEditor()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Keep native text editing shortcuts (`⌘C`/`⌘V`/`⌘X`/`⌘A`/`⌘Z`) intact when typing an inline annotation.
        if firstResponder is NSTextView {
            return super.performKeyEquivalent(with: event)
        }

        if windowState.liveTextOverlay.handleKeyEquivalent(
            event,
            performDefaultSelectAll: { super.performKeyEquivalent(with: event) }
        ) {
            return true
        }

        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods == .command {
            switch chars {
            case "c":
                controller?.copyDocument(document)
                return true
            case "s":
                _ = controller?.saveDocument(document)
                return true
            case "p":
                controller?.pinDocument(document)
                close()
                return true
            case "z":
                document.undo()
                return true
            default:
                break
            }
        } else if mods == [.command, .shift], chars == "z" {
            document.redo()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private struct ShotEditorView: View {
    let document: ShotDocument
    let controller: ShotController
    let windowState: ShotEditorWindowState
    let onDone: () -> Void

    @State private var activeTool: ShotAnnotationTool = .select
    @State private var activeColor: ShotColor = .crimson
    @State private var lineWidth: CGFloat = 3.5
    @State private var showBeautifyInspector = true
    @State private var isEditingBeautifySlider = false
    @State private var draftCropRect: CGRect?

    var body: some View {
        let _ = document.revision
        let renderedSize = document.logicalSize
        let winWidth = max(windowState.windowSize.width, ShotEditorWindow.minWindowSize.width)
        let winHeight = max(windowState.windowSize.height, ShotEditorWindow.minWindowSize.height)

        VStack(spacing: 0) {
            topToolbar
                .padding(.leading, 78)
                .padding(.trailing, 16)
                .frame(height: 52)
                .background(SoftLiveTheme.surface)

            Rectangle().fill(SoftLiveTheme.hairline).frame(height: 0.5)

            HStack(spacing: 0) {
                ShotEditorCanvasRepresentable(
                    document: document,
                    documentRevision: document.revision,
                    activeTool: activeTool,
                    activeColor: activeColor,
                    lineWidth: lineWidth,
                    liveTextOverlay: windowState.liveTextOverlay,
                    allowLiveText: activeTool == .select && draftCropRect == nil && !isEditingBeautifySlider,
                    draftCropRect: $draftCropRect
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(SoftLiveTheme.windowBackdrop)

                if showBeautifyInspector {
                    Rectangle().fill(SoftLiveTheme.hairline).frame(width: 0.5)
                    beautifyInspector
                        .frame(width: 248)
                        .background(SoftLiveTheme.surface)
                }
            }

            Rectangle().fill(SoftLiveTheme.hairline).frame(height: 0.5)

            bottomBar(logicalSize: renderedSize)
                .padding(.horizontal, 16)
                .frame(height: 48)
                .background(SoftLiveTheme.surface)
        }
        .frame(width: winWidth, height: winHeight, alignment: .topLeading)
        .ignoresSafeArea()
    }

    private var topToolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 3) {
                ForEach(ShotAnnotationTool.allCases) { tool in
                    ShotStudioIconButton(symbol: tool.symbolName, help: tool.title, isProminent: activeTool == tool) {
                        draftCropRect = tool == .crop
                            ? (document.cropRect ?? CGRect(x: 0, y: 0, width: document.baseImage.width, height: document.baseImage.height))
                            : nil
                        activeTool = tool
                    }
                }
            }
            .padding(3)
            .background(SoftLiveTheme.insetWell, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            Spacer(minLength: 6)

            if activeTool.hasStyleOptions {
                ShotAnnotationStyleControls(tool: activeTool, activeColor: $activeColor, lineWidth: $lineWidth, style: .window)
            }

            HStack(spacing: 2) {
                ShotStudioIconButton(symbol: "arrow.uturn.backward", help: L10n.tr("撤销 (⌘Z)", "Undo (⌘Z)"), isEnabled: document.canUndo) {
                    document.undo()
                }
                ShotStudioIconButton(symbol: "arrow.uturn.forward", help: L10n.tr("重做 (⇧⌘Z)", "Redo (⇧⌘Z)"), isEnabled: document.canRedo) {
                    document.redo()
                }
            }

            ShotStudioIconButton(symbol: "sparkles", help: L10n.tr("美化套壳面板", "Beautify Inspector"), isActive: showBeautifyInspector) {
                withAnimation(.snappy(duration: 0.16)) {
                    showBeautifyInspector.toggle()
                }
            }
        }
    }

    private var beautifyInspector: some View {
        ScrollView(.vertical, showsIndicators: false) {
            ShotBeautifyControls(
                config: Binding(get: { document.beautify }, set: { document.beautify = $0 }),
                layout: .inspector,
                onCommitStyle: { controller.rememberBeautifyStyle(document.beautify) },
                onSliderEditingChanged: { isEditingBeautifySlider = $0 }
            )
            .padding(16)
        }
    }

    private func bottomBar(logicalSize: CGSize) -> some View {
        let liveText = windowState.liveTextOverlay.state

        return HStack(spacing: 10) {
            if activeTool == .crop {
                cropBottomControls
            } else if liveText.hasSelection {
                ShotLiveTextCopyControls(
                    liveText: liveText,
                    style: .window,
                    onCopySelected: { _ = windowState.liveTextOverlay.copySelected() },
                    onCopyAll: { _ = windowState.liveTextOverlay.copyAll() }
                )
            } else {
                Text("\(Int(logicalSize.width.rounded())) × \(Int(logicalSize.height.rounded())) pt")
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if !document.annotations.isEmpty {
                    Button(L10n.tr("清空标注", "Clear Annotations")) { document.clearAnnotations() }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if activeTool == .select, !liveText.fullText.isEmpty {
                    Button(L10n.tr("复制全部文字", "Copy All Text")) { _ = windowState.liveTextOverlay.copyAll() }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(SoftLiveTheme.accent)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            Button {
                controller.pinDocument(document)
                onDone()
            } label: {
                bottomActionLabel(L10n.tr("贴图", "Pin"), symbol: "pin")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                controller.copyDocument(document)
            } label: {
                bottomActionLabel(L10n.tr("复制", "Copy"), symbol: "doc.on.doc")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                _ = controller.saveDocument(document)
            } label: {
                bottomActionLabel(L10n.tr("保存", "Save"), symbol: "square.and.arrow.down")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button(L10n.tr("完成", "Done"), action: onDone)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
    }

    private var cropBottomControls: some View {
        let cropPixels = draftCropRect?.size ?? CGSize(width: document.baseImage.width, height: document.baseImage.height)
        let canApply = (draftCropRect?.width ?? 0) >= 2 && (draftCropRect?.height ?? 0) >= 2

        return HStack(spacing: 8) {
            Text("\(Int((cropPixels.width / document.scaleFactor).rounded())) × \(Int((cropPixels.height / document.scaleFactor).rounded())) pt")
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            Button(L10n.tr("应用裁剪", "Apply Crop")) {
                if let rect = draftCropRect, rect.width >= 2, rect.height >= 2 {
                    document.applyCrop(rect)
                }
                activeTool = .select
                draftCropRect = nil
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(!canApply)
            .fixedSize(horizontal: true, vertical: false)

            Button(L10n.tr("还原全图", "Reset")) {
                document.applyCrop(nil)
                draftCropRect = nil
                activeTool = .select
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)

            Button(L10n.tr("取消", "Cancel")) {
                draftCropRect = nil
                activeTool = .select
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func bottomActionLabel(_ title: String, symbol: String) -> some View {
        HStack(alignment: .center, spacing: 4) {
            ShotSymbolIcon(symbol, baseSize: 11.5)
                .frame(width: 14, height: 14, alignment: .center)
            Text(title).lineLimit(1)
        }
    }
}

private struct ShotStudioIconButton: View {
    let symbol: String
    let help: String
    var isEnabled = true
    var isProminent = false
    var isActive = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        ShotSymbolIcon(symbol, baseSize: 12.5)
            .foregroundStyle(isProminent ? Color.white : (isActive ? SoftLiveTheme.accent : (isEnabled ? .primary : .secondary.opacity(0.45))))
            .frame(width: 28, height: 28)
            .background {
                if isProminent {
                    shape.fill(SoftLiveTheme.accent)
                } else if isActive {
                    shape.fill(SoftLiveTheme.selectionFill)
                } else if isEnabled, isHovered {
                    shape.fill(SoftLiveTheme.controlHover)
                }
            }
            .contentShape(shape)
            .onHover { isHovered = $0 }
            .onTapGesture { if isEnabled { action() } }
            .help(help)
    }
}

private struct ShotEditorCanvasRepresentable: NSViewRepresentable {
    let document: ShotDocument
    let documentRevision: Int
    let activeTool: ShotAnnotationTool
    let activeColor: ShotColor
    let lineWidth: CGFloat
    let liveTextOverlay: ShotLiveTextOverlay
    let allowLiveText: Bool
    @Binding var draftCropRect: CGRect?

    func makeNSView(context: Context) -> ShotEditorCanvasView {
        let view = ShotEditorCanvasView(document: document, liveTextOverlay: liveTextOverlay)
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: ShotEditorCanvasView, context: Context) {
        view.apply(
            documentRevision: documentRevision,
            activeTool: activeTool,
            activeColor: activeColor,
            lineWidth: lineWidth,
            allowLiveText: allowLiveText,
            draftCropRect: draftCropRect,
            onDraftCropChanged: { draftCropRect = $0 }
        )
    }
}

/// Interactive AppKit canvas for post-commit Re-edit Studio supporting smooth vector drawing, inline text, crop dragging, and automatic passthrough Live Text.
private final class ShotEditorCanvasView: NSView {
    private static let fastVectorDragTools: Set<ShotAnnotationTool> = [.rectangle, .ellipse, .line, .arrow, .freehand]

    private struct DisplayLayout {
        let targetRect: CGRect
        let contentRect: CGRect
        let effectiveCrop: CGRect
        let scaleX: CGFloat
        let scaleY: CGFloat
    }

    private let document: ShotDocument
    private let liveTextOverlay: ShotLiveTextOverlay
    private var activeTool: ShotAnnotationTool = .select
    private var activeColor: ShotColor = .crimson
    private var lineWidth: CGFloat = 3.5
    private var allowLiveText = true
    private var draftCropRect: CGRect?
    private var onDraftCropChanged: ((CGRect?) -> Void)?

    private var dragStart: CGPoint?
    private var dragCurrent: CGPoint?
    private var dragBaseImage: CGImage?
    private var freehandPoints: [CGPoint] = []
    private let textSession = ShotInlineTextSession()
    private var lastDisplayedRevision: Int?
    private var lastAnalyzedContentRevision: Int?
    private var cachedUncroppedImage: CGImage?
    private var cachedUncroppedContentRevision: Int?

    init(document: ShotDocument, liveTextOverlay: ShotLiveTextOverlay) {
        self.document = document
        self.liveTextOverlay = liveTextOverlay
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()
        if allowLiveText {
            syncLiveText()
        }
    }

    func apply(
        documentRevision: Int,
        activeTool: ShotAnnotationTool,
        activeColor: ShotColor,
        lineWidth: CGFloat,
        allowLiveText: Bool,
        draftCropRect: CGRect?,
        onDraftCropChanged: @escaping (CGRect?) -> Void
    ) {
        let toolSwitchedCrop = (self.activeTool == .crop) != (activeTool == .crop)
        let revisionChanged = lastDisplayedRevision != documentRevision
        let draftCropChanged = self.draftCropRect != draftCropRect
        let allowLiveTextChanged = self.allowLiveText != allowLiveText

        if self.activeTool != activeTool {
            scheduleCommitTextSessionIfNeeded()
        }

        self.activeTool = activeTool
        self.activeColor = activeColor
        self.lineWidth = lineWidth
        self.allowLiveText = allowLiveText
        self.draftCropRect = draftCropRect
        self.onDraftCropChanged = onDraftCropChanged
        self.lastDisplayedRevision = documentRevision

        if revisionChanged {
            dragBaseImage = nil
        }
        if activeTool != .crop {
            cachedUncroppedImage = nil
            cachedUncroppedContentRevision = nil
        }

        if revisionChanged || allowLiveTextChanged || toolSwitchedCrop {
            syncLiveText()
        }
        if revisionChanged || toolSwitchedCrop || draftCropChanged {
            needsDisplay = true
        }
    }

    private func scheduleCommitTextSessionIfNeeded() {
        guard textSession.isActive else { return }
        DispatchQueue.main.async { [weak self] in
            self?.textSession.commit(save: true)
        }
    }

    private func syncLiveText() {
        guard allowLiveText else {
            liveTextOverlay.isInteractionEnabled = false
            return
        }
        guard bounds.width > 1, bounds.height > 1 else { return }

        let contentRect = displayedLayout(inCropMode: false).contentRect
        liveTextOverlay.isInteractionEnabled = true
        if !liveTextOverlay.state.isActive || lastAnalyzedContentRevision != document.contentRevision {
            lastAnalyzedContentRevision = document.contentRevision
            scheduleCommitTextSessionIfNeeded()
            liveTextOverlay.activate(in: self, for: liveTextSourceImage(), frame: contentRect)
        } else {
            liveTextOverlay.updateFrame(contentRect)
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let local = convert(event.locationInWindow, from: nil)

        if liveTextOverlay.clearSelection(), activeTool == .select { return }
        if textSession.isActive, !textSession.contains(local) {
            textSession.commit(save: true)
        }
        guard activeTool != .select else { return }

        if activeTool == .step {
            guard let imgPt = viewPointToBaseImagePixel(local) else { return }
            document.pushAnnotation(ShotAnnotation(kind: .step(
                center: imgPt,
                number: document.nextStepNumber,
                color: activeColor,
                radius: ShotAnnotationTool.defaultStepRadius
            )))
            needsDisplay = true
            return
        }

        if activeTool == .text {
            guard let imgPt = viewPointToBaseImagePixel(local) else { return }
            let color = activeColor
            let fontSize = ShotAnnotationTool.textFontSize(for: lineWidth)
            textSession.begin(in: self, at: local, payload: imgPt, color: color, fontSize: fontSize) { [weak self] text, origin in
                guard let self else { return }
                self.document.pushAnnotation(ShotAnnotation(kind: .text(origin: origin, text: text, color: color, fontSize: fontSize)))
                self.needsDisplay = true
            }
            return
        }

        dragStart = local
        dragCurrent = local
        freehandPoints = [local]
        if activeTool == .crop {
            _ = uncroppedCanvasImage()
        } else if Self.fastVectorDragTools.contains(activeTool) {
            dragBaseImage = document.renderedCGImage()
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragStart != nil else { return }
        let local = convert(event.locationInWindow, from: nil)
        dragCurrent = local
        if activeTool == .freehand {
            if let last = freehandPoints.last, hypot(local.x - last.x, local.y - last.y) >= 2 {
                freehandPoints.append(local)
            }
        } else if activeTool == .crop, let start = dragStart,
                  let p1 = viewPointToBaseImagePixel(start), let p2 = viewPointToBaseImagePixel(local)
        {
            let boundsRect = CGRect(x: 0, y: 0, width: document.baseImage.width, height: document.baseImage.height)
            let rect = ShotCoordinateMath.clampedRect(ShotCoordinateMath.normalizedRect(from: p1, to: p2), within: boundsRect)
            draftCropRect = rect
            onDraftCropChanged?(rect)
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            dragStart = nil
            dragCurrent = nil
            dragBaseImage = nil
            freehandPoints.removeAll()
            needsDisplay = true
        }
        guard let start = dragStart, let end = dragCurrent, activeTool != .crop else { return }
        if let annotation = buildAnnotation(start: start, end: end, points: freehandPoints) {
            document.pushAnnotation(annotation)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let displayImage: CGImage
        var liveVectorOverlay: ShotAnnotation?

        if activeTool == .crop {
            // Reuse the cached uncropped annotated canvas so crop dragging performs zero offscreen renders.
            displayImage = uncroppedCanvasImage()
        } else if let start = dragStart, let end = dragCurrent,
                  let preview = buildAnnotation(start: start, end: end, points: freehandPoints)
        {
            if Self.fastVectorDragTools.contains(activeTool) {
                displayImage = dragBaseImage ?? document.renderedCGImage()
                liveVectorOverlay = preview
            } else {
                displayImage = ShotRenderer.render(
                    baseImage: document.baseImage,
                    scaleFactor: document.scaleFactor,
                    cropRect: document.cropRect,
                    annotations: document.annotations + [preview],
                    beautify: document.beautify
                )
            }
        } else {
            displayImage = dragBaseImage ?? document.renderedCGImage()
        }

        let layout = displayedLayout(
            inCropMode: activeTool == .crop,
            displaySize: CGSize(width: displayImage.width, height: displayImage.height)
        )
        let targetRect = layout.targetRect

        ctx.saveGState()
        ctx.interpolationQuality = .high
        if document.beautify.isEnabled && activeTool != .crop {
            // Beautified output already carries its own backdrop & 2-layer shadow; skip double presentation shadow.
            ctx.draw(displayImage, in: targetRect)
        } else {
            ctx.setShadow(offset: CGSize(width: 0, height: -4), blur: 16, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.16))
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            ctx.draw(displayImage, in: targetRect)
            ctx.endTransparencyLayer()
        }
        ctx.restoreGState()

        if let liveVectorOverlay {
            drawVectorPreview(liveVectorOverlay, layout: layout, in: ctx)
        }

        if activeTool == .crop, let crop = draftCropRect {
            drawCropOverlay(crop: crop, layout: layout, in: ctx)
        }
    }

    private func uncroppedCanvasImage() -> CGImage {
        if let cachedUncroppedImage, cachedUncroppedContentRevision == document.contentRevision {
            return cachedUncroppedImage
        }
        let rendered = ShotRenderer.render(
            baseImage: document.baseImage,
            scaleFactor: document.scaleFactor,
            cropRect: nil,
            annotations: document.annotations,
            beautify: ShotBeautifyConfig(isEnabled: false)
        )
        cachedUncroppedImage = rendered
        cachedUncroppedContentRevision = document.contentRevision
        return rendered
    }

    /// Returns the un-beautified cropped content image so Live Text normalized coordinates stay stable across Beautify changes.
    private func liveTextSourceImage() -> CGImage {
        if !document.beautify.isEnabled {
            return document.renderedCGImage()
        }
        return ShotRenderer.render(
            baseImage: document.baseImage,
            scaleFactor: document.scaleFactor,
            cropRect: document.cropRect,
            annotations: document.annotations,
            beautify: ShotBeautifyConfig(isEnabled: false)
        )
    }

    private func drawCropOverlay(crop: CGRect, layout: DisplayLayout, in ctx: CGContext) {
        let targetRect = layout.targetRect
        let cropViewRect = CGRect(
            x: targetRect.minX + crop.minX * layout.scaleX,
            y: targetRect.maxY - crop.maxY * layout.scaleY,
            width: crop.width * layout.scaleX,
            height: crop.height * layout.scaleY
        )

        ctx.saveGState()
        let mask = CGMutablePath()
        mask.addRect(targetRect)
        mask.addRect(cropViewRect)
        ctx.addPath(mask)
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45))
        ctx.fillPath(using: .evenOdd)

        ctx.setStrokeColor(SoftLiveTheme.accentNSColor.cgColor)
        ctx.setLineWidth(2)
        ctx.stroke(cropViewRect)

        if cropViewRect.width >= 12, cropViewRect.height >= 12 {
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            ctx.setLineWidth(1.5)
            for corner in [
                CGPoint(x: cropViewRect.minX, y: cropViewRect.minY),
                CGPoint(x: cropViewRect.maxX, y: cropViewRect.minY),
                CGPoint(x: cropViewRect.minX, y: cropViewRect.maxY),
                CGPoint(x: cropViewRect.maxX, y: cropViewRect.maxY),
            ] {
                let dot = CGRect(x: corner.x - 4, y: corner.y - 4, width: 8, height: 8)
                ctx.fillEllipse(in: dot)
                ctx.strokeEllipse(in: dot)
            }
        }
        ctx.restoreGState()
    }

    private func drawVectorPreview(_ annotation: ShotAnnotation, layout: DisplayLayout, in ctx: CGContext) {
        guard layout.contentRect.width > 0, layout.contentRect.height > 0 else { return }
        let baseH = CGFloat(document.baseImage.height)
        let scale = max(document.scaleFactor, 1)

        ctx.saveGState()
        let clampedCorner = document.beautify.isEnabled
            ? min(max(0, document.beautify.cornerRadius * scale), min(layout.effectiveCrop.width, layout.effectiveCrop.height) / 2)
            : 0
        if clampedCorner > 0 {
            let cornerW = min(clampedCorner * layout.scaleX, layout.contentRect.width / 2)
            let cornerH = min(clampedCorner * layout.scaleY, layout.contentRect.height / 2)
            ctx.addPath(CGPath(
                roundedRect: layout.contentRect,
                cornerWidth: cornerW,
                cornerHeight: cornerH,
                transform: nil
            ))
            ctx.clip()
        } else {
            ctx.clip(to: layout.contentRect)
        }

        // Map baseImage Quartz pixel coordinates onto `layout.contentRect` to match `ShotRenderer` 1:1.
        ctx.translateBy(x: layout.contentRect.minX, y: layout.contentRect.minY)
        ctx.scaleBy(x: layout.scaleX, y: layout.scaleY)
        ctx.translateBy(x: -layout.effectiveCrop.minX, y: -(baseH - layout.effectiveCrop.maxY))

        ShotRenderer.drawVectorAnnotation(annotation, imageHeight: baseH, scaleFactor: scale, in: ctx)
        ctx.restoreGState()
    }

    private func buildAnnotation(start: CGPoint, end: CGPoint, points: [CGPoint]) -> ShotAnnotation? {
        guard let pStart = viewPointToBaseImagePixel(start),
              let pEnd = viewPointToBaseImagePixel(end)
        else { return nil }
        let mapped = activeTool == .freehand ? points.compactMap(viewPointToBaseImagePixel) : []
        return ShotAnnotation.make(tool: activeTool, start: pStart, end: pEnd, points: mapped, color: activeColor, lineWidth: lineWidth)
    }

    private var effectiveCropRect: CGRect {
        let baseBounds = CGRect(x: 0, y: 0, width: document.baseImage.width, height: document.baseImage.height)
        guard let cropRect = document.cropRect else { return baseBounds }
        let clamped = ShotCoordinateMath.clampedRect(cropRect.integral, within: baseBounds)
        return (clamped.width >= 1 && clamped.height >= 1) ? clamped : baseBounds
    }

    private func displayedLayout(inCropMode: Bool, displaySize: CGSize? = nil) -> DisplayLayout {
        let baseBounds = CGRect(x: 0, y: 0, width: document.baseImage.width, height: document.baseImage.height)
        let crop = inCropMode ? baseBounds : effectiveCropRect
        let paddingPx: CGFloat = (!inCropMode && document.beautify.isEnabled)
            ? max(0, (document.beautify.padding * max(document.scaleFactor, 1)).rounded())
            : 0
        let outSize = displaySize ?? CGSize(width: crop.width + paddingPx * 2, height: crop.height + paddingPx * 2)
        let insetBounds = (bounds.width > 48 && bounds.height > 48) ? bounds.insetBy(dx: 24, dy: 24) : bounds
        let targetRect = ShotCoordinateMath.aspectFitRect(size: outSize, in: insetBounds, rounded: true)
        let scaleX = targetRect.width / max(1, outSize.width)
        let scaleY = targetRect.height / max(1, outSize.height)
        let contentRect = CGRect(
            x: targetRect.minX + paddingPx * scaleX,
            y: targetRect.minY + paddingPx * scaleY,
            width: crop.width * scaleX,
            height: crop.height * scaleY
        )
        return DisplayLayout(targetRect: targetRect, contentRect: contentRect, effectiveCrop: crop, scaleX: scaleX, scaleY: scaleY)
    }

    /// Maps an AppKit view point inside the displayed canvas back to top-left `baseImage` pixel coordinates.
    private func viewPointToBaseImagePixel(_ point: CGPoint) -> CGPoint? {
        let baseW = CGFloat(document.baseImage.width)
        let baseH = CGFloat(document.baseImage.height)
        guard baseW > 0, baseH > 0 else { return nil }
        let layout = displayedLayout(inCropMode: activeTool == .crop)
        guard layout.contentRect.width > 0, layout.contentRect.height > 0 else { return nil }

        let x = layout.effectiveCrop.minX + (point.x - layout.contentRect.minX) / layout.scaleX
        let y = layout.effectiveCrop.minY + (layout.contentRect.maxY - point.y) / layout.scaleY
        return CGPoint(x: min(max(0, x), baseW), y: min(max(0, y), baseH))
    }
}
