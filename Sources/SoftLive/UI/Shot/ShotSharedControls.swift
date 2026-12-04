import AppKit
import CoreGraphics
import SwiftUI

/// GPU-backed static backdrop view hosting a frozen display `CGImage` once without per-frame CPU blitting.
final class ShotBackdropView: NSView {
    private let image: CGImage
    private let scaleFactor: CGFloat

    init(frame: NSRect, image: CGImage, scaleFactor: CGFloat) {
        self.image = image
        self.scaleFactor = scaleFactor
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        needsDisplay = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isOpaque: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        layer.contents = image
        layer.contentsScale = scaleFactor
        layer.contentsGravity = .resize
        layer.magnificationFilter = .nearest
        layer.minificationFilter = .nearest
        layer.isOpaque = true
    }
}

/// Shared dark frost surface tokens for Shot floating HUD pills, inline toolbars, and pinned overlays.
enum ShotSharedPalette {
    fileprivate static let darkFrostSurface = Color(nsColor: NSColor(srgbRed: 0.085, green: 0.095, blue: 0.125, alpha: 0.92))
    static let darkFrostPillNSColor = NSColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 0.84)
    static let darkFrostPillSurface = Color(nsColor: darkFrostPillNSColor)
    static let darkFrostBorder = Color.white.opacity(0.16)
    fileprivate static let darkFrostDivider = Color.white.opacity(0.16)
    static let recordCrimsonNSColor = NSColor(srgbRed: 0.88, green: 0.22, blue: 0.24, alpha: 1.0)
    static let recordCrimson = Color(nsColor: recordCrimsonNSColor)
}

/// Compact 1 pt vertical divider shared across dark-frost Shot toolbars, docks, and recording HUD bars.
struct ShotDarkFrostDivider: View {
    var height: CGFloat = 16
    var horizontalPadding: CGFloat = 3

    var body: some View {
        Rectangle()
            .fill(ShotSharedPalette.darkFrostDivider)
            .frame(width: 1, height: height)
            .padding(.horizontal, horizontalPadding)
    }
}

/// Shared circular dark-frost icon toggle/action button used across Shot inline toolbars,
/// recording docks, recording HUD bars, and pinned image controls.
struct ShotDarkFrostIconButton: View {
    enum Tone: Equatable {
        case standard(hoverOpacity: Double = 0.12)
        case active
        case prominent
        case crimson
    }

    let id: String
    @Binding var hoveredID: String?
    let symbol: String
    var symbolSize: CGFloat = 12.5
    var diameter: CGFloat = 26
    var xOffset: CGFloat = 0
    var idleOpacity: Double = 0.86
    var disabledOpacity: Double = 0.30
    var brightenOnHover: Bool = false
    var tone: Tone = .standard()
    var isEnabled: Bool = true
    let help: String
    let action: () -> Void

    private var isHovered: Bool { hoveredID == id && isEnabled }

    private var foregroundColor: Color {
        guard isEnabled else { return Color.white.opacity(disabledOpacity) }
        switch tone {
        case .prominent, .active, .crimson:
            return .white
        case .standard:
            return Color.white.opacity(isHovered && brightenOnHover ? 1.0 : idleOpacity)
        }
    }

    var body: some View {
        ShotSymbolIcon(symbol, baseSize: symbolSize)
            .offset(x: xOffset)
            .foregroundStyle(foregroundColor)
            .frame(width: diameter, height: diameter)
            .background {
                switch tone {
                case .crimson:
                    Circle().fill(ShotSharedPalette.recordCrimson.opacity(isHovered ? 0.88 : 1.0))
                case .prominent:
                    Circle().fill(SoftLiveTheme.accent)
                case .active:
                    Circle().fill(SoftLiveTheme.accent.opacity(0.45))
                case .standard(let hoverOpacity):
                    if isHovered {
                        Circle().fill(Color.white.opacity(hoverOpacity))
                    }
                }
            }
            .contentShape(Circle())
            .shotTrackHover(id, in: $hoveredID, isEnabled: isEnabled)
            .onTapGesture {
                if isEnabled { action() }
            }
            .help(help)
    }
}

/// Shared delivery cluster (`Pin`, `Save`, `Copy` | `Confirm`, `Cancel`) used by both the inline screenshot
/// toolbar and the live scrolling-capture control bar.
struct ShotDarkFrostDeliveryActions: View {
    @Binding var hoveredID: String?
    var diameter: CGFloat = 26
    var idleOpacity: Double = 0.86
    var dividerPadding: CGFloat = 3
    var confirmDimsOnHover: Bool = false
    let onAction: (ShotImmediateAction) -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            ShotDarkFrostIconButton(
                id: "pin",
                hoveredID: $hoveredID,
                symbol: "pin",
                diameter: diameter,
                idleOpacity: idleOpacity,
                help: L10n.tr("贴图置顶 (⌘P)", "Pin to Desktop (⌘P)")
            ) {
                onAction(.pin)
            }

            ShotDarkFrostIconButton(
                id: "save",
                hoveredID: $hoveredID,
                symbol: "square.and.arrow.down",
                diameter: diameter,
                idleOpacity: idleOpacity,
                help: L10n.tr("保存 (⌘S)", "Save (⌘S)")
            ) {
                onAction(.save)
            }

            ShotDarkFrostIconButton(
                id: "copy",
                hoveredID: $hoveredID,
                symbol: "doc.on.doc",
                diameter: diameter,
                idleOpacity: idleOpacity,
                help: L10n.tr("复制 (⌘C)", "Copy (⌘C)")
            ) {
                onAction(.copy)
            }
        }

        ShotDarkFrostDivider(horizontalPadding: dividerPadding)

        HStack(spacing: 2) {
            confirmButton

            ShotDarkFrostIconButton(
                id: "cancel",
                hoveredID: $hoveredID,
                symbol: "xmark",
                diameter: diameter,
                idleOpacity: idleOpacity,
                help: L10n.tr("取消 (Esc)", "Cancel (Esc)"),
                action: onCancel
            )
        }
    }

    private var confirmButton: some View {
        let hovered = confirmDimsOnHover && hoveredID == "confirm"
        return ShotSymbolIcon("checkmark", baseSize: 12.5, weight: .bold)
            .foregroundStyle(Color.white)
            .frame(width: 34, height: diameter)
            .background(SoftLiveTheme.accent.opacity(hovered ? 0.86 : 1.0), in: Capsule())
            .contentShape(Capsule())
            .shotTrackHover("confirm", in: $hoveredID, isEnabled: confirmDimsOnHover)
            .onTapGesture {
                onAction(.followPreference)
            }
            .help(L10n.tr("确认到悬浮卡片 (Return)", "Confirm to Quick Access (Return)"))
    }
}

/// Shared resizable `.fullSizeContentView` window base enforcing minimum size across `NSHostingView`
/// layout passes and unloading its SwiftUI subtree immediately on close.
class ShotStudioWindow: NSWindow, NSWindowDelegate {
    class var minimumWindowSize: NSSize { NSSize(width: 760, height: 540) }

    override var minSize: NSSize {
        get { type(of: self).minimumWindowSize }
        set { super.minSize = type(of: self).minimumWindowSize }
    }

    override var contentMinSize: NSSize {
        get { type(of: self).minimumWindowSize }
        set { super.contentMinSize = type(of: self).minimumWindowSize }
    }

    init(title: String, defaultSize: NSSize) {
        super.init(
            contentRect: NSRect(origin: .zero, size: defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        self.title = title
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenNone]
        delegate = self
    }

    func installStudioContent(_ rootView: some View) {
        let host = NSHostingView(rootView: rootView)
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        host.frame = NSRect(origin: .zero, size: frame.size)
        contentView = host

        let enforcedMin = type(of: self).minimumWindowSize
        minSize = enforcedMin
        contentMinSize = enforcedMin

        if let visible = NSScreen.main?.visibleFrame {
            setFrameOrigin(NSPoint(
                x: round(visible.midX - frame.width / 2),
                y: round(visible.midY - frame.height / 2)
            ))
        }
        didUpdateWindowSize(frame.size)
    }

    func show() {
        didUpdateWindowSize(frame.size)
        contentView?.frame = NSRect(origin: .zero, size: frame.size)
        NSApp.activate()
        makeKeyAndOrderFront(nil)
    }

    func didUpdateWindowSize(_ size: NSSize) {}

    func willCloseStudioWindow() {}

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let enforcedMin = type(of: self).minimumWindowSize
        return NSSize(
            width: max(frameSize.width, enforcedMin.width),
            height: max(frameSize.height, enforcedMin.height)
        )
    }

    func windowDidResize(_ notification: Notification) {
        didUpdateWindowSize(frame.size)
        contentView?.frame = NSRect(origin: .zero, size: frame.size)
    }

    func windowWillClose(_ notification: Notification) {
        willCloseStudioWindow()
        contentView = nil
    }
}

/// Compact icon + single-line title label shared by Shot Studio and Trim footer action buttons.
struct ShotActionButtonLabel: View {
    let title: String
    let symbol: String

    init(_ title: String, symbol: String) {
        self.title = title
        self.symbol = symbol
    }

    var body: some View {
        HStack(alignment: .center, spacing: 4) {
            ShotSymbolIcon(symbol, baseSize: 11.5)
                .frame(width: 14, height: 14, alignment: .center)
            Text(title).lineLimit(1)
        }
    }
}

/// Centered click-through translucent play/pause circle badge overlaid on Shot video previews.
struct ShotPlayBadgeOverlay: View {
    let isPlaying: Bool
    var diameter: CGFloat = 48
    var symbolSize: CGFloat = 18
    var playOffsetX: CGFloat = 1.5

    var body: some View {
        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
            .font(.system(size: symbolSize, weight: .semibold))
            .offset(x: isPlaying ? 0 : playOffsetX)
            .foregroundStyle(Color.white.opacity(0.95))
            .frame(width: diameter, height: diameter)
            .background(Color.black.opacity(0.56), in: Circle())
            .overlay {
                Circle().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.75)
            }
            .allowsHitTesting(false)
    }
}

extension View {
    /// Applies SoftLive's translucent dark frost capsule/card chrome for HUD panels inside opaque overlays.
    func shotDarkFrostChrome<S: InsettableShape>(
        in shape: S,
        shadowOpacity: Double = 0.34,
        shadowRadius: CGFloat = 14,
        shadowY: CGFloat = 5
    ) -> some View {
        background(ShotSharedPalette.darkFrostSurface, in: shape)
            .overlay {
                shape.strokeBorder(ShotSharedPalette.darkFrostBorder, lineWidth: 0.75)
            }
            .shadow(color: Color.black.opacity(shadowOpacity), radius: shadowRadius, y: shadowY)
    }

    /// Updates a single optional hovered-item binding without clobbering sibling hover targets.
    func shotTrackHover<ID: Equatable>(
        _ id: ID,
        in hoveredID: Binding<ID?>,
        isEnabled: Bool = true
    ) -> some View {
        onHover { hovering in
            if hovering, isEnabled {
                hoveredID.wrappedValue = id
            } else if hoveredID.wrappedValue == id {
                hoveredID.wrappedValue = nil
            }
        }
    }
}

/// Visual chrome variant shared by Shot annotation, beautify, and Live Text SwiftUI controls.
enum ShotControlSurfaceStyle: Equatable, Sendable {
    /// Translucent dark frost HUD surface inside non-activating capture overlays.
    case darkFrost
    /// Standard adaptive macOS window surface inside the Studio editor.
    case window
}

/// Shared inline `NSTextField` editing session reused by both the on-screen capture stage and the Studio canvas.
final class ShotInlineTextSession: NSObject, NSTextFieldDelegate {
    private weak var hostView: NSView?
    private var field: NSTextField?
    private var payload: CGPoint?
    private var onCommit: ((String, CGPoint) -> Void)?

    var isActive: Bool { field != nil }

    func contains(_ pointInHost: CGPoint) -> Bool {
        field?.frame.contains(pointInHost) ?? false
    }

    func begin(
        in hostView: NSView,
        at viewPoint: CGPoint,
        payload: CGPoint,
        color: ShotColor,
        fontSize: CGFloat = 15,
        onCommit: @escaping (String, CGPoint) -> Void
    ) {
        commit(save: true)
        let width: CGFloat = 220
        let height = max(28, ceil(fontSize * 1.45))
        let clampedX = min(max(8, viewPoint.x), max(8, hostView.bounds.width - width - 8))
        let clampedY = min(max(8, viewPoint.y - height * 0.55), max(8, hostView.bounds.height - height - 8))
        let textField = NSTextField(frame: NSRect(x: clampedX, y: clampedY, width: width, height: height))
        textField.placeholderString = L10n.tr("输入标注文字，回车确认", "Type note, press Return")
        textField.font = .systemFont(ofSize: fontSize, weight: .semibold)
        textField.textColor = color.nsColor
        textField.backgroundColor = ShotSharedPalette.darkFrostPillNSColor.withAlphaComponent(0.88)
        textField.isBordered = true
        textField.focusRingType = .none
        textField.delegate = self
        hostView.addSubview(textField)

        self.hostView = hostView
        self.field = textField
        self.payload = payload
        self.onCommit = onCommit
        hostView.window?.makeFirstResponder(textField)
    }

    func commit(save: Bool) {
        guard let textField = field else { return }
        let text = textField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = payload
        let commitHandler = onCommit
        let owner = hostView

        field = nil
        payload = nil
        onCommit = nil
        textField.delegate = nil
        textField.removeFromSuperview()
        if let owner {
            owner.window?.makeFirstResponder(owner)
        }

        if save, !text.isEmpty, let origin {
            commitHandler?(text, origin)
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commit(save: true)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            commit(save: false)
            return true
        }
        return false
    }
}

/// Shared SF Symbol view applying optical size calibration so glyphs with tall ascenders
/// (e.g. `doc.on.doc`, `pin`) and compact strokes (e.g. `arrow.up.right`, `line.diagonal`, `xmark`)
/// render at consistent visual height and stroke weight.
struct ShotSymbolIcon: View {
    let symbol: String
    let baseSize: CGFloat
    var weight: Font.Weight = .medium

    init(_ symbol: String, baseSize: CGFloat, weight: Font.Weight = .medium) {
        self.symbol = symbol
        self.baseSize = baseSize
        self.weight = weight
    }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: Self.opticalSize(for: symbol, base: baseSize), weight: weight))
            .imageScale(.medium)
    }

    private static func opticalSize(for symbol: String, base: CGFloat) -> CGFloat {
        let factor: CGFloat = switch symbol {
        case "arrow.up.right", "line.diagonal": 1.16
        case "xmark": 1.14
        case "textformat": 1.06
        case "pencil.tip": 1.05
        case "doc.on.doc": 0.84
        case "pin", "stop.fill": 0.88
        case "sparkles": 0.92
        case "square.and.arrow.down", "scissors", "mic", "mic.slash", "arrow.left.arrow.right", "rectangle.expand.vertical": 0.94
        case "sun.max", "crop", "arrow.counterclockwise", "gearshape", "speaker.wave.2", "speaker.slash", "record.circle": 0.95
        default: 1.0
        }
        return ((base * factor) * 2).rounded() / 2
    }
}

/// Cached 2×2-pixel CoreGraphics tile renderer for drawing adaptive transparency checkerboards in a single tiled blit.
enum ShotCheckerboardPattern {
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let lightTile: CGImage? = makeTile(
        light: CGColor(srgbRed: 0.94, green: 0.95, blue: 0.96, alpha: 1.0),
        dark: CGColor(srgbRed: 0.88, green: 0.89, blue: 0.91, alpha: 1.0)
    )
    private static let darkTile: CGImage? = makeTile(
        light: CGColor(srgbRed: 0.18, green: 0.19, blue: 0.22, alpha: 1.0),
        dark: CGColor(srgbRed: 0.13, green: 0.14, blue: 0.17, alpha: 1.0)
    )

    /// Draws an adaptive transparency checkerboard across `rect` in a single CoreGraphics tiled draw call.
    static func drawCheckerboard(
        in rect: CGRect,
        context: CGContext,
        appearance: NSAppearance,
        tileSize: CGFloat = 8,
        alpha: CGFloat = 0.96
    ) {
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        guard rect.width > 0, rect.height > 0, tileSize > 0,
              let tile = isDark ? darkTile : lightTile
        else { return }
        context.saveGState()
        context.clip(to: rect)
        context.setAlpha(alpha)
        context.interpolationQuality = .none
        let period = tileSize * 2
        context.draw(
            tile,
            in: CGRect(origin: rect.origin, size: CGSize(width: period, height: period)),
            byTiling: true
        )
        context.restoreGState()
    }

    private static func makeTile(light: CGColor, dark: CGColor) -> CGImage? {
        guard let ctx = CGContext(
            data: nil,
            width: 2,
            height: 2,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.setFillColor(dark)
        ctx.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        ctx.fill(CGRect(x: 1, y: 1, width: 1, height: 1))
        ctx.setFillColor(light)
        ctx.fill(CGRect(x: 1, y: 0, width: 1, height: 1))
        ctx.fill(CGRect(x: 0, y: 1, width: 1, height: 1))
        return ctx.makeImage()
    }
}

/// Shared backdrop preset swatch reused by both the inline Beautify popover and the Studio Beautify inspector.
private struct ShotBackdropSwatch: View {
    let preset: ShotBackdropPreset
    let isSelected: Bool
    let style: ShotControlSurfaceStyle
    let onSelect: () -> Void

    var body: some View {
        let isDarkFrost = style == .darkFrost
        let cornerRadius: CGFloat = isDarkFrost ? 6 : 8
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let stops = preset.gradientStops

        VStack(spacing: isDarkFrost ? 3 : 4) {
            ZStack {
                if stops.isEmpty {
                    shape
                        .fill(isDarkFrost ? Color.white.opacity(0.10) : SoftLiveTheme.insetWell)
                        .overlay {
                            Image(systemName: "checkerboard.rectangle")
                                .font(.system(size: isDarkFrost ? 11 : 13))
                                .foregroundStyle(isDarkFrost ? Color.white.opacity(0.75) : Color.secondary)
                        }
                } else if stops.count == 1 {
                    shape
                        .fill(Color(nsColor: stops[0].nsColor))
                } else {
                    shape
                        .fill(
                            LinearGradient(
                                colors: stops.map { Color(nsColor: $0.nsColor) },
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                }
            }
            .frame(width: isDarkFrost ? 48 : nil, height: isDarkFrost ? 24 : 36)
            .overlay {
                shape
                    .strokeBorder(
                        isSelected
                            ? (isDarkFrost ? Color.white : SoftLiveTheme.accent)
                            : (isDarkFrost ? Color.white.opacity(0.22) : SoftLiveTheme.hairline),
                        lineWidth: isSelected ? 2 : 0.75
                    )
            }

            Text(preset.displayName)
                .font(.system(size: isDarkFrost ? 9.5 : 10.5, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(
                    isDarkFrost
                        ? (isSelected ? Color.white : Color.white.opacity(0.68))
                        : (isSelected ? Color.primary : Color.secondary)
                )
                .lineLimit(1)
        }
        .frame(width: isDarkFrost ? 58 : nil)
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }
}

/// Shared Beautify configuration controls supporting both the compact dark-frost popover and the Studio sidebar inspector.
struct ShotBeautifyControls: View {
    enum Layout: Equatable, Sendable {
        /// Compact single-row swatch strip + inline sliders for the full-screen capture overlay popover.
        case popover
        /// Two-column swatch grid + stacked sliders for the Studio sidebar inspector.
        case inspector
    }

    @Binding var config: ShotBeautifyConfig
    let layout: Layout
    var onChanged: (() -> Void)? = nil
    var onCommitStyle: (() -> Void)? = nil
    var onSliderEditingChanged: ((Bool) -> Void)? = nil

    @State private var isResetHovered = false

    private var surfaceStyle: ShotControlSurfaceStyle {
        layout == .popover ? .darkFrost : .window
    }

    var body: some View {
        VStack(alignment: .leading, spacing: layout == .popover ? 10 : 16) {
            headerRow
            swatchSection
            sliderSection
        }
        .frame(width: layout == .popover ? 442 : nil, alignment: .leading)
    }

    private var headerRow: some View {
        let isPopover = layout == .popover
        return HStack(spacing: 8) {
            HStack(spacing: 5) {
                if isPopover {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(config.isEnabled ? SoftLiveTheme.accent : Color.white.opacity(0.75))
                }
                Text(L10n.tr("美化套壳", "Beautify"))
                    .font(.system(size: isPopover ? 12 : 13, weight: .semibold))
                    .foregroundStyle(isPopover ? Color.white.opacity(0.95) : Color.primary)
                    .lineLimit(1)
            }

            Spacer(minLength: isPopover ? 12 : 4)

            resetControl

            Toggle(
                "",
                isOn: Binding(
                    get: { config.isEnabled },
                    set: { newValue in
                        guard config.isEnabled != newValue else { return }
                        config.isEnabled = newValue
                        onChanged?()
                    }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        }
    }

    @ViewBuilder
    private var resetControl: some View {
        if layout == .popover {
            Text(L10n.tr("重置", "Reset"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isResetHovered ? Color.white : Color.white.opacity(0.65))
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(
                    isResetHovered ? Color.white.opacity(0.12) : Color.white.opacity(0.06),
                    in: Capsule()
                )
                .contentShape(Capsule())
                .onHover { isResetHovered = $0 }
                .onTapGesture(perform: resetMetrics)
        } else {
            Button(L10n.tr("重置", "Reset"), action: resetMetrics)
                .buttonStyle(.borderless)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var swatchSection: some View {
        if layout == .popover {
            HStack(spacing: 6) {
                ForEach(ShotBackdropPreset.allCases, id: \.self) { preset in
                    swatch(for: preset)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.tr("背景风格", "Backdrop"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                    spacing: 8
                ) {
                    ForEach(ShotBackdropPreset.allCases, id: \.self) { preset in
                        swatch(for: preset)
                    }
                }
            }
        }
    }

    private var sliderSection: some View {
        VStack(alignment: .leading, spacing: layout == .popover ? 7 : 12) {
            sliderRow(
                title: L10n.tr("边距", "Padding"),
                value: metricBinding(for: \.padding),
                range: ShotBeautifyConfig.paddingRange
            )
            sliderRow(
                title: L10n.tr("圆角", "Corners"),
                value: metricBinding(for: \.cornerRadius),
                range: ShotBeautifyConfig.cornerRadiusRange
            )
            sliderRow(
                title: L10n.tr("阴影", "Shadow"),
                value: metricBinding(for: \.shadowRadius),
                range: ShotBeautifyConfig.shadowRadiusRange
            )
        }
    }

    private func swatch(for preset: ShotBackdropPreset) -> some View {
        ShotBackdropSwatch(
            preset: preset,
            isSelected: config.isEnabled && config.preset == preset,
            style: surfaceStyle
        ) {
            var next = config
            next.isEnabled = true
            next.preset = preset
            config = next
            onChanged?()
            onCommitStyle?()
        }
    }

    @ViewBuilder
    private func sliderRow(
        title: String,
        value: Binding<CGFloat>,
        range: ClosedRange<CGFloat>
    ) -> some View {
        let valueText = "\(Int(value.wrappedValue.rounded())) pt"
        let slider = Slider(value: value, in: range) { editing in
            onSliderEditingChanged?(editing)
            if !editing {
                onCommitStyle?()
            }
        }
        .controlSize(.small)

        if layout == .popover {
            HStack(spacing: 10) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.75))
                    .lineLimit(1)
                    .frame(width: 54, alignment: .leading)

                slider

                Text(valueText)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.84))
                    .lineLimit(1)
                    .frame(width: 44, alignment: .trailing)
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(valueText)
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                slider
            }
        }
    }

    private func metricBinding(for keyPath: WritableKeyPath<ShotBeautifyConfig, CGFloat>) -> Binding<CGFloat> {
        Binding(
            get: { config[keyPath: keyPath] },
            set: { newValue in
                let rounded = newValue.rounded()
                guard !config.isEnabled || config[keyPath: keyPath] != rounded else { return }
                var next = config
                next.isEnabled = true
                next[keyPath: keyPath] = rounded
                config = next
                onChanged?()
            }
        )
    }

    private func resetMetrics() {
        var next = config
        next.resetMetrics()
        config = next
        onChanged?()
        onCommitStyle?()
    }
}

/// Shared 7-color annotation palette with 22 pt hit targets for both dark frost pills and Studio toolbars.
private struct ShotColorPaletteRow: View {
    @Binding var selectedColor: ShotColor
    let style: ShotControlSurfaceStyle

    @State private var hoveredColor: ShotColor?

    var body: some View {
        let isDarkFrost = style == .darkFrost
        HStack(spacing: isDarkFrost ? 2 : 0) {
            ForEach(ShotColor.palette, id: \.self) { color in
                let isSelected = selectedColor == color
                let isHovered = hoveredColor == color
                let isDarkDot = color.luminance < 0.2

                Circle()
                    .fill(Color(nsColor: color.nsColor))
                    .frame(width: 14, height: 14)
                    .overlay {
                        Circle()
                            .strokeBorder(
                                isSelected
                                    ? (isDarkFrost ? Color.white : SoftLiveTheme.accent)
                                    : (isDarkFrost
                                        ? Color.white.opacity(isDarkDot ? 0.42 : 0.24)
                                        : SoftLiveTheme.hairline),
                                lineWidth: isSelected ? 2 : 0.75
                            )
                    }
                    .frame(width: 22, height: 22)
                    .background {
                        if isHovered, !isSelected {
                            Circle()
                                .fill(isDarkFrost ? Color.white.opacity(0.12) : SoftLiveTheme.controlHover)
                        }
                    }
                    .contentShape(Circle())
                    .shotTrackHover(color, in: $hoveredColor)
                    .onTapGesture {
                        selectedColor = color
                    }
            }
        }
    }
}

/// Shared 3-tier stroke/font/strength selector backed by `ShotAnnotationTool.strokeWidthPresets`.
private struct ShotStrokeSizePicker: View {
    @Binding var lineWidth: CGFloat
    let tool: ShotAnnotationTool
    let style: ShotControlSurfaceStyle

    @State private var hoveredIndex: Int?

    var body: some View {
        let isDarkFrost = style == .darkFrost
        let presets = Array(ShotAnnotationTool.strokeWidthPresets.enumerated())

        let row = HStack(spacing: isDarkFrost ? 3 : 2) {
            ForEach(presets, id: \.element) { index, width in
                let selected = abs(lineWidth - width) < 0.2
                let hovered = hoveredIndex == index
                let dotSize = Self.dotDiameter(for: index, style: style)

                Circle()
                    .fill(
                        isDarkFrost
                            ? (selected ? Color.white : Color.white.opacity(0.62))
                            : (selected ? SoftLiveTheme.accent : Color.secondary.opacity(0.6))
                    )
                    .frame(width: dotSize, height: dotSize)
                    .frame(width: isDarkFrost ? 24 : 22, height: isDarkFrost ? 24 : 22)
                    .background {
                        if selected {
                            Circle().fill(isDarkFrost ? SoftLiveTheme.accent : SoftLiveTheme.selectionFill)
                        } else if hovered {
                            Circle().fill(isDarkFrost ? Color.white.opacity(0.12) : SoftLiveTheme.controlHover)
                        }
                    }
                    .contentShape(Circle())
                    .shotTrackHover(index, in: $hoveredIndex)
                    .onTapGesture {
                        lineWidth = width
                    }
            }
        }

        Group {
            if isDarkFrost {
                row
            } else {
                row
                    .padding(3)
                    .background(SoftLiveTheme.insetWell, in: Capsule())
            }
        }
        .help(tool.sizeControlHelp)
    }

    private static func dotDiameter(for index: Int, style: ShotControlSurfaceStyle) -> CGFloat {
        let sizes: [CGFloat] = style == .darkFrost ? [5.0, 7.5, 10.5] : [5.0, 7.0, 9.5]
        return sizes[min(index, sizes.count - 1)]
    }
}

/// Shared composite annotation style strip combining color palette and 3-tier stroke/size picker for an active tool.
struct ShotAnnotationStyleControls: View {
    let tool: ShotAnnotationTool
    @Binding var activeColor: ShotColor
    @Binding var lineWidth: CGFloat
    let style: ShotControlSurfaceStyle

    var body: some View {
        let isDarkFrost = style == .darkFrost
        HStack(spacing: isDarkFrost ? 6 : 8) {
            if tool.supportsColor {
                ShotColorPaletteRow(selectedColor: $activeColor, style: style)
            }

            if tool.supportsColor && tool.supportsSize && isDarkFrost {
                ShotDarkFrostDivider()
            }

            if tool.supportsSize {
                HStack(spacing: 4) {
                    if !tool.supportsColor {
                        Text(tool.sizeControlLabel)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(isDarkFrost ? Color.white.opacity(0.76) : Color.secondary)
                            .lineLimit(1)
                            .padding(.leading, isDarkFrost ? 4 : 0)
                    }

                    ShotStrokeSizePicker(lineWidth: $lineWidth, tool: tool, style: style)
                }
            }
        }
    }
}

/// Shared Live Text selection badge + "Copy Selected" / "Copy All" actions for the inline toolbar and Studio bottom bar.
struct ShotLiveTextCopyControls: View {
    let liveText: ShotLiveTextState
    let style: ShotControlSurfaceStyle
    let onCopySelected: () -> Void
    let onCopyAll: () -> Void

    @State private var hoveredAction: String?

    var body: some View {
        let countLabel = L10n.tr(
            "已选 \(liveText.selectedText.count) 字",
            "\(liveText.selectedText.count) selected"
        )
        let copySelectedTitle = L10n.tr("复制选中", "Copy Selected")
        let copyAllTitle = L10n.tr("复制全部", "Copy All")

        if style == .darkFrost {
            HStack(spacing: 8) {
                Text(countLabel)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.86))
                    .lineLimit(1)

                ShotDarkFrostDivider()

                darkFrostPillButton(id: "copySelected", title: copySelectedTitle, isProminent: true, action: onCopySelected)

                if !liveText.fullText.isEmpty {
                    darkFrostPillButton(id: "copyAll", title: copyAllTitle, isProminent: false, action: onCopyAll)
                }
            }
        } else {
            HStack(spacing: 8) {
                Text(countLabel)
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                Button(copySelectedTitle, action: onCopySelected)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)

                if !liveText.fullText.isEmpty {
                    Button(copyAllTitle, action: onCopyAll)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
    }

    private func darkFrostPillButton(
        id: String,
        title: String,
        isProminent: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let hovered = hoveredAction == id
        return Text(title)
            .font(.system(size: 11, weight: isProminent ? .semibold : .medium))
            .foregroundStyle(Color.white.opacity(isProminent ? 1.0 : 0.90))
            .lineLimit(1)
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background {
                if isProminent {
                    Capsule().fill(SoftLiveTheme.accent)
                } else if hovered {
                    Capsule().fill(Color.white.opacity(0.18))
                } else {
                    Capsule().fill(Color.white.opacity(0.11))
                }
            }
            .contentShape(Capsule())
            .shotTrackHover(id, in: $hoveredAction)
            .onTapGesture(perform: action)
    }
}
