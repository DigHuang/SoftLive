import AppKit
@preconcurrency import AVFoundation
import SwiftUI

/// CleanShot X-inspired floating Liquid Glass Quick Access thumbnail stack in the bottom-left corner.
/// Handles both screenshots (`ShotDocument`) and screen recordings (`ShotRecordingDocument`).
/// Created only while `controller.quickAccessItems` is non-empty and released immediately when empty.
final class ShotQuickAccessPanel: NSPanel {
    fileprivate static let cardWidth: CGFloat = 264
    fileprivate static let cardHeight: CGFloat = 196
    fileprivate static let stackSpacing: CGFloat = 10
    fileprivate static let headerHeight: CGFloat = 30
    fileprivate static let horizontalShadowPadding: CGFloat = 16
    fileprivate static let topShadowPadding: CGFloat = 14
    fileprivate static let bottomShadowPadding: CGFloat = 22
    private static let screenMargin: CGFloat = 16

    private let hostView: FirstMouseHostingView<ShotQuickAccessStackView>

    init(controller: ShotController) {
        self.hostView = FirstMouseHostingView(rootView: ShotQuickAccessStackView(controller: controller))
        super.init(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: Self.cardWidth + Self.horizontalShadowPadding * 2,
                height: Self.cardHeight + Self.topShadowPadding + Self.bottomShadowPadding
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        configureShotFloatingPanel(level: .floating)

        hostView.autoresizingMask = [.width, .height]
        contentView = hostView
        updateLayout(itemCount: controller.quickAccessItems.count)
    }

    func updateLayout(itemCount: Int) {
        let visibleCount = min(max(itemCount, 1), ShotController.maxQuickAccessItems)
        let headerBlockHeight: CGFloat = visibleCount > 1 ? (Self.headerHeight + Self.stackSpacing) : 0
        let totalHeight = CGFloat(visibleCount) * Self.cardHeight
            + CGFloat(max(0, visibleCount - 1)) * Self.stackSpacing
            + headerBlockHeight
            + Self.topShadowPadding
            + Self.bottomShadowPadding
        let totalWidth = Self.cardWidth + Self.horizontalShadowPadding * 2

        let screen = NSScreen.shotActiveVisibleFrame
        let clampedHeight = min(totalHeight, screen.height - 40)
        let origin = NSPoint(
            x: round(screen.minX + Self.screenMargin - Self.horizontalShadowPadding),
            y: round(screen.minY + Self.screenMargin - Self.bottomShadowPadding)
        )
        setFrame(NSRect(origin: origin, size: NSSize(width: totalWidth, height: clampedHeight)), display: true)
        hostView.frame = NSRect(origin: .zero, size: frame.size)
    }
}

private struct ShotQuickAccessStackView: View {
    let controller: ShotController

    var body: some View {
        let itemCount = controller.quickAccessItems.count
        let visibleItems = Array(controller.quickAccessItems.prefix(ShotController.maxQuickAccessItems))
        VStack(alignment: .leading, spacing: ShotQuickAccessPanel.stackSpacing) {
            if itemCount > 1 {
                HStack {
                    Text(
                        L10n.tr(
                            "最近捕获 (\(itemCount))",
                            "Recent Captures (\(itemCount))"
                        )
                    )
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)

                    Spacer(minLength: 8)

                    Text(L10n.tr("全部关闭", "Dismiss All"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(SoftLiveTheme.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(SoftLiveTheme.insetWell, in: Capsule())
                        .contentShape(Capsule())
                        .onTapGesture { controller.dismissAllQuickAccess() }
                }
                .padding(.horizontal, 10)
                .frame(height: ShotQuickAccessPanel.headerHeight)
                .glassEffect(.regular, in: Capsule())
            }

            ForEach(visibleItems) { item in
                switch item {
                case .image(let doc):
                    ShotQuickAccessCard(document: doc, controller: controller)
                case .recording(let doc):
                    ShotRecordingQuickAccessCard(document: doc, controller: controller)
                }
            }
        }
        .padding(.top, ShotQuickAccessPanel.topShadowPadding)
        .padding(.bottom, ShotQuickAccessPanel.bottomShadowPadding)
        .padding(.horizontal, ShotQuickAccessPanel.horizontalShadowPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
    }
}

// MARK: - Unified Quick Access Card Shell

private struct ShotQuickAccessAction: Identifiable {
    let id: String
    let symbol: String
    let label: String
    var help: String? = nil
    var isEnabled = true
    let perform: () -> Void

    static func copy(isEnabled: Bool = true, perform: @escaping () -> Void) -> Self {
        Self(id: "copy", symbol: "doc.on.doc", label: L10n.tr("复制", "Copy"), isEnabled: isEnabled, perform: perform)
    }

    static func save(isSaved: Bool, isEnabled: Bool = true, perform: @escaping () -> Void) -> Self {
        Self(
            id: "save",
            symbol: isSaved ? "checkmark.circle" : "square.and.arrow.down",
            label: L10n.tr("保存", "Save"),
            isEnabled: isEnabled,
            perform: perform
        )
    }
}

private struct ShotQuickAccessCardShell<Preview: View, TopTrailing: View, BottomLeading: View>: View {
    let actions: [ShotQuickAccessAction]
    let onDismiss: () -> Void
    @ViewBuilder let preview: () -> Preview
    @ViewBuilder let topTrailing: () -> TopTrailing
    @ViewBuilder let bottomLeading: () -> BottomLeading

    @State private var hoveredAction: String?

    init(
        actions: [ShotQuickAccessAction],
        onDismiss: @escaping () -> Void,
        @ViewBuilder preview: @escaping () -> Preview,
        @ViewBuilder topTrailing: @escaping () -> TopTrailing = { EmptyView() },
        @ViewBuilder bottomLeading: @escaping () -> BottomLeading = { EmptyView() }
    ) {
        self.actions = actions
        self.onDismiss = onDismiss
        self.preview = preview
        self.topTrailing = topTrailing
        self.bottomLeading = bottomLeading
    }

    var body: some View {
        VStack(spacing: 0) {
            preview()
                .frame(width: 244, height: 132)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(SoftLiveTheme.hairline, lineWidth: 0.5)
                }
                .overlay(alignment: .topTrailing) {
                    HStack(alignment: .center, spacing: 4) {
                        topTrailing()
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(Color.white.opacity(0.92))
                            .frame(width: 20, height: 20)
                            .background(Color.black.opacity(0.56), in: Circle())
                            .contentShape(Circle())
                            .onTapGesture(perform: onDismiss)
                            .help(L10n.tr("关闭卡片", "Dismiss"))
                    }
                    .padding(6)
                }
                .overlay(alignment: .bottomLeading) {
                    bottomLeading()
                        .padding(6)
                        .allowsHitTesting(false)
                }
                .padding([.top, .horizontal], 10)

            HStack(alignment: .center, spacing: 4) {
                ForEach(actions) { item in
                    actionButton(for: item)
                }
            }
            .frame(height: 38)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .frame(width: ShotQuickAccessPanel.cardWidth)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(SoftLiveTheme.hairline, lineWidth: 0.5)
        }
        .shadow(color: Color.black.opacity(0.20), radius: 14, y: 6)
    }

    @ViewBuilder
    private func actionButton(for item: ShotQuickAccessAction) -> some View {
        let isHovered = hoveredAction == item.id && item.isEnabled
        let content = VStack(spacing: 3) {
            ShotSymbolIcon(item.symbol, baseSize: 13.5)
                .foregroundStyle(
                    item.isEnabled
                        ? (isHovered ? SoftLiveTheme.accent : Color.primary)
                        : Color.secondary.opacity(0.42)
                )
                .frame(width: 20, height: 16, alignment: .center)

            Text(item.label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(
                    item.isEnabled
                        ? (isHovered ? Color.primary : Color.secondary)
                        : Color.secondary.opacity(0.42)
                )
                .lineLimit(1)
                .frame(height: 13, alignment: .center)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 38, alignment: .center)
        .background {
            if isHovered {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(SoftLiveTheme.controlHover)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .shotTrackHover(item.id, in: $hoveredAction, isEnabled: item.isEnabled)
        .onTapGesture { if item.isEnabled { item.perform() } }

        if let help = item.help {
            content.help(help)
        } else {
            content
        }
    }
}

private struct ShotQuickAccessBadge: View {
    let text: String
    var weight: Font.Weight = .medium
    var monospaced = false
    var foregroundOpacity: Double = 0.92
    var backgroundOpacity: Double = 0.62

    var body: some View {
        let font = Font.system(size: 10, weight: weight)
        Text(text)
            .font(monospaced ? font.monospacedDigit() : font)
            .foregroundStyle(Color.white.opacity(foregroundOpacity))
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(Color.black.opacity(backgroundOpacity), in: Capsule())
    }
}

// MARK: - Screenshot & Recording Quick Access Cards

private struct ShotQuickAccessCard: View {
    let document: ShotDocument
    let controller: ShotController

    var body: some View {
        // Observe `revision` so editing or beautifying in Studio refreshes the card thumbnail live.
        let _ = document.revision
        let image = document.renderedNSImage()
        let logical = document.logicalSize

        ShotQuickAccessCardShell(
            actions: [
                .copy { controller.copyDocument(document) },
                .save(isSaved: document.savedURL != nil) { _ = controller.saveDocument(document) },
                ShotQuickAccessAction(
                    id: "edit",
                    symbol: "square.and.pencil",
                    label: L10n.tr("再编辑", "Re-edit"),
                    help: L10n.tr("再次编辑标注与美化套壳", "Re-edit Annotations & Beautify")
                ) { controller.openEditor(for: document) },
                ShotQuickAccessAction(id: "pin", symbol: "pin", label: L10n.tr("贴图", "Pin")) {
                    controller.pinDocument(document)
                },
            ],
            onDismiss: { controller.dismissQuickAccess(id: document.id) },
            preview: {
                ShotDraggableThumbnail(
                    image: image,
                    provideDragFileURL: { controller.makeDragFileURL(for: document) },
                    onDoubleClick: { controller.openEditor(for: document) }
                )
            },
            topTrailing: {
                ShotQuickAccessBadge(
                    text: "\(Int(logical.width.rounded())) × \(Int(logical.height.rounded()))",
                    monospaced: true,
                    backgroundOpacity: 0.56
                )
            }
        )
    }
}

private struct ShotRecordingQuickAccessCard: View {
    let document: ShotRecordingDocument
    let controller: ShotController

    @State private var isPlayingPreview = false
    @State private var isPreviewHovered = false
    @State private var conversionTask: Task<Void, Never>?

    var body: some View {
        // Observe `revision` so trimming or format conversion refreshes thumbnail and badges live.
        let _ = document.revision
        let isExporting = document.isExporting
        let convertLabel = document.format == .mp4 ? L10n.tr("转 GIF", "To GIF") : L10n.tr("转 MP4", "To MP4")

        ShotQuickAccessCardShell(
            actions: [
                .copy(isEnabled: !isExporting) { controller.copyRecording(document) },
                .save(isSaved: document.savedURL != nil, isEnabled: !isExporting) { _ = controller.saveRecording(document) },
                ShotQuickAccessAction(
                    id: "trim",
                    symbol: "scissors",
                    label: L10n.tr("裁剪", "Trim"),
                    help: L10n.tr("裁剪起止时间并导出 MP4 / GIF", "Trim & Export MP4 / GIF"),
                    isEnabled: !isExporting
                ) {
                    isPlayingPreview = false
                    controller.openTrim(for: document)
                },
                ShotQuickAccessAction(
                    id: "convert",
                    symbol: "arrow.left.arrow.right",
                    label: convertLabel,
                    isEnabled: !isExporting
                ) {
                    isPlayingPreview = false
                    conversionTask?.cancel()
                    conversionTask = Task {
                        _ = await controller.toggleRecordingFormat(document)
                        conversionTask = nil
                    }
                },
            ],
            onDismiss: {
                stopAndCancelConversion()
                controller.dismissQuickAccess(id: document.id)
            },
            preview: {
                ShotDraggableVideoPreview(
                    thumbnail: document.thumbnail,
                    videoURL: document.sourceVideoURL,
                    trimStart: document.trimStart,
                    trimEnd: document.trimEnd,
                    isPlaying: isPlayingPreview,
                    provideDragFileURL: { controller.makeDragFileURL(for: document) },
                    onTogglePlay: { isPlayingPreview.toggle() },
                    onDoubleClick: {
                        guard !isExporting else { return }
                        isPlayingPreview = false
                        controller.openTrim(for: document)
                    },
                    onPlaybackStopped: { isPlayingPreview = false }
                )
                .onHover { isPreviewHovered = $0 }
                .overlay {
                    if !isPlayingPreview || isPreviewHovered {
                        ShotPlayBadgeOverlay(isPlaying: isPlayingPreview, diameter: 34, symbolSize: 13, playOffsetX: 1)
                    }
                }
            },
            bottomLeading: {
                HStack(alignment: .center, spacing: 4) {
                    ShotQuickAccessBadge(text: document.format.displayName, weight: .semibold, foregroundOpacity: 0.95)
                    ShotQuickAccessBadge(text: ShotRecordingFormatters.formatDuration(document.trimmedDuration), monospaced: true)
                    if isExporting {
                        ProgressView()
                            .controlSize(.mini)
                            .padding(.horizontal, 6)
                            .frame(height: 20)
                            .background(Color.black.opacity(0.62), in: Capsule())
                    }
                }
            }
        )
        .onDisappear { stopAndCancelConversion() }
    }

    private func stopAndCancelConversion() {
        isPlayingPreview = false
        conversionTask?.cancel()
        conversionTask = nil
    }
}

// MARK: - Shared AppKit Draggable Preview Base

/// Base `NSDraggingSource` preview view shared by Quick Access screenshot thumbnails and inline video previews.
/// Unifies first-mouse support, 4 pt file drag-out, double-click dispatch, and click-1 disambiguation so
/// double-clicking a video card opens Trim without briefly spinning up `AVPlayer`.
private class ShotDraggablePreviewBaseView: NSView, NSDraggingSource {
    private static let dragThreshold: CGFloat = 4

    var provideDragFileURL: (() -> URL?)?
    var onSingleClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var dragPreviewImage: NSImage? { nil }

    private var mouseDownPoint: NSPoint?
    private var startedDrag = false
    private var pendingSingleClickTask: Task<Void, Never>?

    isolated deinit {
        cancelPendingSingleClick()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { cancelPendingSingleClick() }
    }

    override func mouseDown(with event: NSEvent) {
        cancelPendingSingleClick()
        startedDrag = false
        if event.clickCount == 2 {
            mouseDownPoint = nil
            onDoubleClick?()
            return
        }
        mouseDownPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard !startedDrag, let start = mouseDownPoint else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - start.x, current.y - start.y) >= Self.dragThreshold else { return }
        startedDrag = true
        cancelPendingSingleClick()

        guard let fileURL = provideDragFileURL?(), let previewImage = dragPreviewImage else { return }
        let draggingItem = NSDraggingItem(pasteboardWriter: fileURL as NSURL)
        draggingItem.setDraggingFrame(ShotCoordinateMath.aspectFitRect(size: previewImage.size, in: bounds), contents: previewImage)
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        let isSingleClick = !startedDrag && mouseDownPoint != nil && event.clickCount == 1
        mouseDownPoint = nil
        startedDrag = false
        guard isSingleClick, let onSingleClick else { return }

        if onDoubleClick == nil {
            onSingleClick()
        } else {
            let delay = min(NSEvent.doubleClickInterval, 0.22)
            pendingSingleClickTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                self.pendingSingleClickTask = nil
                self.onSingleClick?()
            }
        }
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }

    func cancelPendingSingleClick() {
        pendingSingleClickTask?.cancel()
        pendingSingleClickTask = nil
    }
}

// MARK: - Draggable Image Thumbnail & Inline Video Preview (AppKit)

private struct ShotDraggableThumbnail: NSViewRepresentable {
    let image: NSImage
    let provideDragFileURL: () -> URL?
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> ShotDraggableThumbnailView {
        let view = ShotDraggableThumbnailView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: ShotDraggableThumbnailView, context: Context) {
        if view.image !== image { view.image = image }
        view.provideDragFileURL = provideDragFileURL
        view.onDoubleClick = onDoubleClick
    }
}

private final class ShotDraggableThumbnailView: ShotDraggablePreviewBaseView {
    var image: NSImage? {
        didSet { needsDisplay = true }
    }

    override var dragPreviewImage: NSImage? { image }

    override func draw(_ dirtyRect: NSRect) {
        if let ctx = NSGraphicsContext.current?.cgContext {
            ShotCheckerboardPattern.drawCheckerboard(
                in: bounds,
                context: ctx,
                appearance: effectiveAppearance,
                tileSize: 8,
                alpha: 0.85
            )
        }
        guard let image, image.size.width > 0, image.size.height > 0 else { return }
        NSGraphicsContext.current?.imageInterpolation = .high
        let aspectRatio = image.size.height / image.size.width
        if aspectRatio > 2.0, bounds.width > 12, bounds.height > 12 {
            // Long scrolling screenshots render as a crisp top-aligned aspect-fill preview rather than a thin vertical line.
            let target = bounds
            let scale = target.width / image.size.width
            let visibleSrcHeight = min(image.size.height, target.height / scale)
            let srcRect = NSRect(
                x: 0,
                y: max(0, image.size.height - visibleSrcHeight),
                width: image.size.width,
                height: visibleSrcHeight
            )
            image.draw(in: target, from: srcRect, operation: .sourceOver, fraction: 1.0)
        } else {
            let target = ShotCoordinateMath.aspectFitRect(size: image.size, in: bounds.insetBy(dx: 6, dy: 6))
            image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1.0)
        }
    }
}

private struct ShotDraggableVideoPreview: NSViewRepresentable {
    let thumbnail: NSImage?
    let videoURL: URL
    let trimStart: TimeInterval
    let trimEnd: TimeInterval
    let isPlaying: Bool
    let provideDragFileURL: () -> URL?
    let onTogglePlay: () -> Void
    let onDoubleClick: () -> Void
    let onPlaybackStopped: () -> Void

    func makeNSView(context: Context) -> ShotDraggableVideoPreviewView {
        let view = ShotDraggableVideoPreviewView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: ShotDraggableVideoPreviewView, context: Context) {
        view.apply(self)
    }

    static func dismantleNSView(_ nsView: ShotDraggableVideoPreviewView, coordinator: ()) {
        nsView.cancelPendingSingleClick()
        nsView.stopPlayer()
    }
}

private final class ShotDraggableVideoPreviewView: ShotDraggablePreviewBaseView {
    private var thumbnail: NSImage?
    private var videoURL: URL?
    private var trimStart: TimeInterval = 0
    private var trimEnd: TimeInterval = 0
    private var isPlaying = false
    private var onPlaybackStopped: (() -> Void)?

    private let loopPlayer = ShotTrimLoopPlayer()
    private var playerLayer: AVPlayerLayer?

    override var dragPreviewImage: NSImage? {
        thumbnail ?? NSImage(size: NSSize(width: 120, height: 68))
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    isolated deinit {
        stopPlayer()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopPlayer() }
    }

    override func layout() {
        super.layout()
        CALayer.shotWithoutAnimation {
            playerLayer?.frame = bounds
        }
    }

    func apply(_ config: ShotDraggableVideoPreview) {
        let thumbChanged = thumbnail !== config.thumbnail
        let urlChanged = videoURL != config.videoURL
        let trimChanged = abs(trimStart - config.trimStart) > 0.02 || abs(trimEnd - config.trimEnd) > 0.02

        thumbnail = config.thumbnail
        videoURL = config.videoURL
        trimStart = config.trimStart
        trimEnd = config.trimEnd
        provideDragFileURL = config.provideDragFileURL
        onSingleClick = config.onTogglePlay
        onDoubleClick = config.onDoubleClick
        onPlaybackStopped = config.onPlaybackStopped

        if thumbChanged { needsDisplay = true }

        if config.isPlaying {
            if !isPlaying || urlChanged || trimChanged {
                let started = startPlayer(url: config.videoURL, trimStart: config.trimStart, trimEnd: config.trimEnd)
                isPlaying = started
                if !started {
                    Task { [weak self] in
                        guard let self, !self.isPlaying else { return }
                        self.onPlaybackStopped?()
                    }
                }
            }
        } else if isPlaying {
            stopPlayer()
        }
    }

    func stopPlayer() {
        loopPlayer.tearDown()
        playerLayer?.removeFromSuperlayer()
        playerLayer = nil
        isPlaying = false
    }

    private func startPlayer(url: URL, trimStart: TimeInterval, trimEnd: TimeInterval) -> Bool {
        stopPlayer()
        guard loopPlayer.load(
            url: url,
            trimStart: trimStart,
            trimEnd: trimEnd,
            muted: true,
            intervalSeconds: 0.1
        ), let avPlayer = loopPlayer.player else {
            return false
        }
        guard loopPlayer.play() else {
            loopPlayer.tearDown()
            return false
        }

        let newLayer = AVPlayerLayer(player: avPlayer)
        newLayer.videoGravity = .resizeAspect
        newLayer.frame = bounds
        newLayer.backgroundColor = nil
        layer?.addSublayer(newLayer)
        playerLayer = newLayer
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        ShotOverlayDrawing.drawVideoPoster(
            thumbnail,
            in: bounds,
            backgroundColor: NSColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 1.0)
        )
    }
}
