import AppKit
import SwiftUI

/// CleanShot X-inspired floating Liquid Glass Quick Access thumbnail stack in the bottom-left corner.
/// Created only while `controller.recentDocuments` is non-empty and released immediately when empty.
final class ShotQuickAccessPanel: NSPanel {
    fileprivate static let cardWidth: CGFloat = 264
    fileprivate static let cardHeight: CGFloat = 196
    fileprivate static let stackSpacing: CGFloat = 10
    fileprivate static let headerHeight: CGFloat = 30
    fileprivate static let horizontalShadowPadding: CGFloat = 16
    fileprivate static let topShadowPadding: CGFloat = 14
    fileprivate static let bottomShadowPadding: CGFloat = 22
    private static let screenMargin: CGFloat = 16

    private let hostView: ShotFirstMouseHostingView<ShotQuickAccessStackView>

    init(controller: ShotController) {
        let rootView = ShotQuickAccessStackView(controller: controller)
        self.hostView = ShotFirstMouseHostingView(rootView: rootView)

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

        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false

        hostView.autoresizingMask = [.width, .height]
        contentView = hostView
        updateLayout(documentCount: controller.recentDocuments.count)
    }

    func updateLayout(documentCount: Int) {
        let visibleCount = min(max(documentCount, 1), 3)
        let headerBlockHeight: CGFloat = visibleCount > 1 ? (Self.headerHeight + Self.stackSpacing) : 0
        let totalHeight = CGFloat(visibleCount) * Self.cardHeight
            + CGFloat(max(0, visibleCount - 1)) * Self.stackSpacing
            + headerBlockHeight
            + Self.topShadowPadding
            + Self.bottomShadowPadding
        let totalWidth = Self.cardWidth + Self.horizontalShadowPadding * 2

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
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
        let visibleDocs = Array(controller.recentDocuments.prefix(3))
        VStack(alignment: .leading, spacing: ShotQuickAccessPanel.stackSpacing) {
            if controller.recentDocuments.count > 1 {
                HStack {
                    Text(L10n.tr("最近截图 (\(controller.recentDocuments.count))", "Recent Shots (\(controller.recentDocuments.count))"))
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
                        .onTapGesture {
                            controller.dismissAllQuickAccess()
                        }
                }
                .padding(.horizontal, 10)
                .frame(height: ShotQuickAccessPanel.headerHeight)
                .glassEffect(.regular, in: Capsule())
            }

            ForEach(visibleDocs) { doc in
                ShotQuickAccessCard(document: doc, controller: controller)
            }
        }
        .padding(.top, ShotQuickAccessPanel.topShadowPadding)
        .padding(.bottom, ShotQuickAccessPanel.bottomShadowPadding)
        .padding(.horizontal, ShotQuickAccessPanel.horizontalShadowPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
    }
}

private struct ShotQuickAccessCard: View {
    let document: ShotDocument
    let controller: ShotController

    @State private var hoveredAction: String?

    var body: some View {
        // Observe `revision` so editing or beautifying in Studio refreshes the card thumbnail live.
        let _ = document.revision
        let image = document.renderedNSImage()
        let logical = document.logicalSize

        VStack(spacing: 0) {
            ZStack(alignment: .topTrailing) {
                ShotDraggableThumbnail(image: image) {
                    controller.makeDragFileURL(for: document)
                } onDoubleClick: {
                    controller.openEditor(for: document)
                }
                .frame(width: 244, height: 132)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(SoftLiveTheme.hairline, lineWidth: 0.5)
                }

                HStack(alignment: .center, spacing: 4) {
                    Text("\(Int(logical.width.rounded())) × \(Int(logical.height.rounded()))")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(Color.white.opacity(0.92))
                        .padding(.horizontal, 7)
                        .frame(height: 20)
                        .background(Color.black.opacity(0.56), in: Capsule())

                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .frame(width: 20, height: 20)
                        .background(Color.black.opacity(0.56), in: Circle())
                        .contentShape(Circle())
                        .onTapGesture {
                            controller.dismissQuickAccess(id: document.id)
                        }
                        .help(L10n.tr("关闭卡片", "Dismiss"))
                }
                .padding(6)
            }
            .padding([.top, .horizontal], 10)

            HStack(alignment: .center, spacing: 4) {
                cardActionButton(
                    id: "copy",
                    symbol: "doc.on.doc",
                    label: L10n.tr("复制", "Copy")
                ) {
                    controller.copyDocument(document)
                }

                cardActionButton(
                    id: "save",
                    symbol: document.savedURL == nil ? "square.and.arrow.down" : "checkmark.circle",
                    label: L10n.tr("保存", "Save")
                ) {
                    _ = controller.saveDocument(document)
                }

                cardActionButton(
                    id: "edit",
                    symbol: "square.and.pencil",
                    label: L10n.tr("再编辑", "Re-edit")
                ) {
                    controller.openEditor(for: document)
                }
                .help(L10n.tr("再次编辑标注与美化套壳", "Re-edit Annotations & Beautify"))

                cardActionButton(
                    id: "pin",
                    symbol: "pin",
                    label: L10n.tr("贴图", "Pin")
                ) {
                    controller.pinDocument(document)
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

    private func cardActionButton(
        id: String,
        symbol: String,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        let isHovered = hoveredAction == id
        return VStack(spacing: 3) {
            ShotSymbolIcon(symbol, baseSize: 13.5)
                .foregroundStyle(isHovered ? SoftLiveTheme.accent : .primary)
                .frame(width: 20, height: 16, alignment: .center)

            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(isHovered ? .primary : .secondary)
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
        .onHover { hovering in
            if hovering {
                hoveredAction = id
            } else if hoveredAction == id {
                hoveredAction = nil
            }
        }
        .onTapGesture(perform: action)
    }
}

/// AppKit thumbnail view that supports native macOS drag-and-drop into Messenger, Slack, Finder, and Browsers.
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
        if view.image !== image {
            view.image = image
        }
        view.provideDragFileURL = provideDragFileURL
        view.onDoubleClick = onDoubleClick
    }
}

private final class ShotDraggableThumbnailView: NSView, NSDraggingSource {
    var image: NSImage? {
        didSet { needsDisplay = true }
    }
    var provideDragFileURL: (() -> URL?)?
    var onDoubleClick: (() -> Void)?

    private var mouseDownPoint: NSPoint?
    private var startedDrag = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        startedDrag = false
        if event.clickCount == 2 {
            onDoubleClick?()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard !startedDrag, let start = mouseDownPoint else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - start.x, current.y - start.y) >= 4 else { return }
        startedDrag = true

        guard let fileURL = provideDragFileURL?(), let previewImage = image else { return }
        let draggingItem = NSDraggingItem(pasteboardWriter: fileURL as NSURL)
        let dragFrame = ShotCoordinateMath.aspectFitRect(size: previewImage.size, in: bounds)
        draggingItem.setDraggingFrame(dragFrame, contents: previewImage)
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
        startedDrag = false
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }

    override func draw(_ dirtyRect: NSRect) {
        // Subtle checkerboard backdrop for transparent window screenshots.
        if let ctx = NSGraphicsContext.current?.cgContext {
            ShotCheckerboardPattern.drawCheckerboard(
                in: bounds,
                context: ctx,
                appearance: effectiveAppearance,
                tileSize: 8,
                alpha: 0.85
            )
        }

        guard let image else { return }
        let target = ShotCoordinateMath.aspectFitRect(size: image.size, in: bounds.insetBy(dx: 6, dy: 6))
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1.0)
    }
}
