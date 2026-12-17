import AppKit
import CoreGraphics
import Foundation
import Observation
import UniformTypeIdentifiers

nonisolated enum ShotImageFormat: String, CaseIterable, Sendable {
    case png
    case jpeg

    var displayName: String {
        switch self {
        case .png: "PNG"
        case .jpeg: "JPEG"
        }
    }

    var fileExtension: String {
        switch self {
        case .png: "png"
        case .jpeg: "jpg"
        }
    }

    var utType: UTType {
        switch self {
        case .png: .png
        case .jpeg: .jpeg
        }
    }
}

enum ShotAfterCaptureAction: String, CaseIterable, Sendable {
    case overlay
    case copyOnly
    case saveOnly
    case copyAndSave

    var displayName: String {
        switch self {
        case .overlay: L10n.tr("悬浮预览卡片", "Quick Access Card")
        case .copyOnly: L10n.tr("仅复制", "Copy Only")
        case .saveOnly: L10n.tr("仅保存", "Save Only")
        case .copyAndSave: L10n.tr("复制并保存", "Copy & Save")
        }
    }
}

enum ShotBackdropPreset: String, CaseIterable, Sendable {
    case frost
    case aurora
    case sunset
    case midnight
    case solidLight
    case solidDark
    case transparent

    var displayName: String {
        switch self {
        case .frost: L10n.tr("霜光", "Frost")
        case .aurora: L10n.tr("极光", "Aurora")
        case .sunset: L10n.tr("暖霞", "Sunset")
        case .midnight: L10n.tr("夜幕", "Midnight")
        case .solidLight: L10n.tr("纯白", "Clean Light")
        case .solidDark: L10n.tr("深墨", "Clean Dark")
        case .transparent: L10n.tr("透明阴影", "Transparent")
        }
    }

    /// sRGB gradient stops used by both the offscreen `ShotRenderer` and UI swatches.
    nonisolated var gradientStops: [ShotColor] {
        switch self {
        case .frost:
            [
                ShotColor(red: 0.86, green: 0.91, blue: 0.98),
                ShotColor(red: 0.77, green: 0.85, blue: 0.96),
                ShotColor(red: 0.90, green: 0.93, blue: 0.98),
            ]
        case .aurora:
            [
                ShotColor(red: 0.14, green: 0.45, blue: 0.68),
                ShotColor(red: 0.25, green: 0.30, blue: 0.62),
                ShotColor(red: 0.15, green: 0.56, blue: 0.64),
            ]
        case .sunset:
            [
                ShotColor(red: 0.96, green: 0.68, blue: 0.56),
                ShotColor(red: 0.88, green: 0.45, blue: 0.56),
                ShotColor(red: 0.55, green: 0.36, blue: 0.68),
            ]
        case .midnight:
            [
                ShotColor(red: 0.08, green: 0.10, blue: 0.16),
                ShotColor(red: 0.13, green: 0.16, blue: 0.25),
                ShotColor(red: 0.09, green: 0.13, blue: 0.20),
            ]
        case .solidLight:
            [ShotColor(red: 0.95, green: 0.96, blue: 0.975)]
        case .solidDark:
            [ShotColor(red: 0.11, green: 0.12, blue: 0.14)]
        case .transparent:
            []
        }
    }
}

nonisolated struct ShotColor: Equatable, Hashable, Sendable {
    var red: Double
    var green: Double
    var blue: Double
    var alpha: Double

    init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = min(max(red, 0), 1)
        self.green = min(max(green, 0), 1)
        self.blue = min(max(blue, 0), 1)
        self.alpha = min(max(alpha, 0), 1)
    }

    var cgColor: CGColor {
        CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    private var redByte: Int { Int((red * 255).rounded()) }
    private var greenByte: Int { Int((green * 255).rounded()) }
    private var blueByte: Int { Int((blue * 255).rounded()) }

    var hexString: String {
        String(format: "#%02X%02X%02X", redByte, greenByte, blueByte)
    }

    var rgbString: String {
        "rgb(\(redByte), \(greenByte), \(blueByte))"
    }

    /// Relative luminance for picking readable contrasting foreground marks.
    var luminance: Double {
        0.2126 * red + 0.7152 * green + 0.0722 * blue
    }

    static let crimson = ShotColor(red: 0.94, green: 0.27, blue: 0.29)
    static let amber = ShotColor(red: 0.98, green: 0.65, blue: 0.15)
    static let emerald = ShotColor(red: 0.18, green: 0.78, blue: 0.45)
    static let azure = ShotColor(red: 0.15, green: 0.56, blue: 0.98)
    static let violet = ShotColor(red: 0.64, green: 0.36, blue: 0.96)
    static let ink = ShotColor(red: 0.12, green: 0.13, blue: 0.16)
    static let white = ShotColor(red: 0.99, green: 0.99, blue: 1.0)

    static let palette: [ShotColor] = [
        .crimson, .amber, .emerald, .azure, .violet, .ink, .white,
    ]
}

nonisolated struct ShotBeautifyConfig: Equatable, Sendable {
    static let paddingRange: ClosedRange<CGFloat> = 0...120
    static let cornerRadiusRange: ClosedRange<CGFloat> = 0...32
    static let shadowRadiusRange: ClosedRange<CGFloat> = 0...48

    static let defaultPadding: CGFloat = 36
    static let defaultCornerRadius: CGFloat = 12
    static let defaultShadowRadius: CGFloat = 24

    static func clamp(_ value: CGFloat, to range: ClosedRange<CGFloat>) -> CGFloat {
        min(max(value, range.lowerBound), range.upperBound)
    }

    var isEnabled: Bool
    var preset: ShotBackdropPreset
    /// Padding in logical points around the screenshot (`0...120 pt`).
    var padding: CGFloat
    /// Inner screenshot corner radius in logical points (`0...32 pt`).
    var cornerRadius: CGFloat
    /// Ambient drop shadow blur radius in logical points (`0...48 pt`).
    var shadowRadius: CGFloat

    init(
        isEnabled: Bool = false,
        preset: ShotBackdropPreset = .frost,
        padding: CGFloat = Self.defaultPadding,
        cornerRadius: CGFloat = Self.defaultCornerRadius,
        shadowRadius: CGFloat = Self.defaultShadowRadius
    ) {
        self.isEnabled = isEnabled
        self.preset = preset
        self.padding = padding
        self.cornerRadius = cornerRadius
        self.shadowRadius = shadowRadius
    }

    mutating func resetMetrics() {
        padding = Self.defaultPadding
        cornerRadius = Self.defaultCornerRadius
        shadowRadius = Self.defaultShadowRadius
    }
}

enum ShotAnnotationTool: String, CaseIterable, Identifiable, Sendable {
    case select
    case crop
    case rectangle
    case ellipse
    case arrow
    case line
    case freehand
    case text
    case mosaic
    case redact
    case spotlight
    case step

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .select: "cursorarrow"
        case .crop: "crop"
        case .rectangle: "rectangle"
        case .ellipse: "circle"
        case .arrow: "arrow.up.right"
        case .line: "line.diagonal"
        case .freehand: "pencil.tip"
        case .text: "textformat"
        case .mosaic: "checkerboard.rectangle"
        case .redact: "rectangle.fill"
        case .spotlight: "sun.max"
        case .step: "1.circle"
        }
    }

    var title: String {
        switch self {
        case .select: L10n.tr("选择", "Select")
        case .crop: L10n.tr("裁剪", "Crop")
        case .rectangle: L10n.tr("矩形", "Rectangle")
        case .ellipse: L10n.tr("椭圆", "Ellipse")
        case .arrow: L10n.tr("箭头", "Arrow")
        case .line: L10n.tr("直线", "Line")
        case .freehand: L10n.tr("画笔", "Pen")
        case .text: L10n.tr("文字", "Text")
        case .mosaic: L10n.tr("安全马赛克", "Secure Mosaic")
        case .redact: L10n.tr("实心遮挡", "Solid Redact")
        case .spotlight: L10n.tr("聚光灯", "Spotlight")
        case .step: L10n.tr("步骤序号", "Step")
        }
    }

    /// Whether this tool consumes an ink/badge/redaction color swatch.
    nonisolated var supportsColor: Bool {
        switch self {
        case .rectangle, .ellipse, .arrow, .line, .freehand, .text, .redact, .step:
            true
        case .select, .crop, .mosaic, .spotlight:
            false
        }
    }

    /// Whether this tool consumes the 3-tier stroke/font selector (`2.0 / 3.5 / 6.5`).
    nonisolated var supportsSize: Bool {
        switch self {
        case .rectangle, .ellipse, .arrow, .line, .freehand, .text:
            true
        case .select, .crop, .mosaic, .redact, .step, .spotlight:
            false
        }
    }

    nonisolated var hasStyleOptions: Bool {
        supportsColor || supportsSize
    }

    nonisolated static let strokeWidthPresets: [CGFloat] = [2.0, 3.5, 6.5]
    nonisolated static let defaultStepRadius: CGFloat = 13
    nonisolated static let defaultMosaicBlockSize: CGFloat = 6
    nonisolated static let defaultRedactColor: ShotColor = .ink

    nonisolated static func textFontSize(for strokeWidth: CGFloat) -> CGFloat {
        if strokeWidth <= 2.2 { return 15 }
        if strokeWidth <= 4.5 { return 18 }
        return 24
    }

    var sizeControlHelp: String {
        switch self {
        case .text: L10n.tr("字号大小", "Text Size")
        default: L10n.tr("线条粗细", "Stroke Width")
        }
    }

    /// Tools available inside the inline post-selection capture bar.
    static let inlineTools: [ShotAnnotationTool] = [
        .rectangle, .ellipse, .arrow, .line, .freehand, .text, .mosaic, .redact, .spotlight, .step,
    ]
}

/// Vector or irreversible redaction annotation expressed in top-left `baseImage` pixel coordinates.
nonisolated struct ShotAnnotation: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case rectangle(rect: CGRect, color: ShotColor, lineWidth: CGFloat)
        case ellipse(rect: CGRect, color: ShotColor, lineWidth: CGFloat)
        case line(start: CGPoint, end: CGPoint, color: ShotColor, lineWidth: CGFloat)
        case arrow(start: CGPoint, end: CGPoint, color: ShotColor, lineWidth: CGFloat)
        case freehand(points: [CGPoint], color: ShotColor, lineWidth: CGFloat)
        case text(origin: CGPoint, text: String, color: ShotColor, fontSize: CGFloat)
        case mosaic(rect: CGRect, blockSize: CGFloat, seed: UInt64)
        case redact(rect: CGRect, color: ShotColor)
        case spotlight(rect: CGRect, dimAlpha: CGFloat)
        case step(center: CGPoint, number: Int, color: ShotColor, radius: CGFloat)
    }

    let id: UUID
    var kind: Kind

    init(id: UUID = UUID(), kind: Kind) {
        self.id = id
        self.kind = kind
    }

    /// Whether this annotation belongs to the irreversible redaction pass (`.mosaic`, `.redact`).
    var isRedaction: Bool {
        switch kind {
        case .mosaic, .redact:
            true
        default:
            false
        }
    }

    /// Whether this annotation composites above the redaction pass (spotlight veil or crisp vector/text callout).
    var rendersAboveRedaction: Bool {
        !isRedaction
    }
}

nonisolated extension ShotAnnotation {
    /// Single-source factory for drag-based annotations in top-left pixel space.
    /// Returns `nil` for non-drag tools (`select`, `crop`, `text`, `step`) or sub-threshold drags.
    static func make(
        tool: ShotAnnotationTool,
        start: CGPoint,
        end: CGPoint,
        points: [CGPoint] = [],
        color: ShotColor,
        lineWidth: CGFloat,
        mosaicSeed: UInt64 = UInt64.random(in: .min ... .max)
    ) -> ShotAnnotation? {
        let rect = ShotCoordinateMath.normalizedRect(from: start, to: end)
        switch tool {
        case .rectangle:
            guard rect.width >= 3, rect.height >= 3 else { return nil }
            return ShotAnnotation(kind: .rectangle(rect: rect, color: color, lineWidth: lineWidth))
        case .ellipse:
            guard rect.width >= 3, rect.height >= 3 else { return nil }
            return ShotAnnotation(kind: .ellipse(rect: rect, color: color, lineWidth: lineWidth))
        case .line:
            guard hypot(end.x - start.x, end.y - start.y) >= 3 else { return nil }
            return ShotAnnotation(kind: .line(start: start, end: end, color: color, lineWidth: lineWidth))
        case .arrow:
            guard hypot(end.x - start.x, end.y - start.y) >= 4 else { return nil }
            return ShotAnnotation(kind: .arrow(start: start, end: end, color: color, lineWidth: lineWidth))
        case .freehand:
            guard points.count >= 2 else { return nil }
            return ShotAnnotation(kind: .freehand(points: points, color: color, lineWidth: lineWidth))
        case .mosaic:
            guard rect.width >= 6, rect.height >= 6 else { return nil }
            return ShotAnnotation(
                kind: .mosaic(rect: rect, blockSize: ShotAnnotationTool.defaultMosaicBlockSize, seed: mosaicSeed)
            )
        case .redact:
            guard rect.width >= 6, rect.height >= 6 else { return nil }
            return ShotAnnotation(kind: .redact(rect: rect, color: color))
        case .spotlight:
            guard rect.width >= 6, rect.height >= 6 else { return nil }
            return ShotAnnotation(kind: .spotlight(rect: rect, dimAlpha: 0.56))
        case .select, .crop, .text, .step:
            return nil
        }
    }

    /// Returns a copy whose geometry is translated by `(dx, dy)` in pixel coordinates while preserving `id`.
    func translated(dx: CGFloat, dy: CGFloat) -> ShotAnnotation {
        let shiftPoint: (CGPoint) -> CGPoint = { CGPoint(x: $0.x + dx, y: $0.y + dy) }
        let shiftRect: (CGRect) -> CGRect = { $0.offsetBy(dx: dx, dy: dy) }
        let shiftedKind: Kind = switch kind {
        case .rectangle(let rect, let color, let lineWidth):
            .rectangle(rect: shiftRect(rect), color: color, lineWidth: lineWidth)
        case .ellipse(let rect, let color, let lineWidth):
            .ellipse(rect: shiftRect(rect), color: color, lineWidth: lineWidth)
        case .line(let start, let end, let color, let lineWidth):
            .line(start: shiftPoint(start), end: shiftPoint(end), color: color, lineWidth: lineWidth)
        case .arrow(let start, let end, let color, let lineWidth):
            .arrow(start: shiftPoint(start), end: shiftPoint(end), color: color, lineWidth: lineWidth)
        case .freehand(let points, let color, let lineWidth):
            .freehand(points: points.map(shiftPoint), color: color, lineWidth: lineWidth)
        case .text(let origin, let text, let color, let fontSize):
            .text(origin: shiftPoint(origin), text: text, color: color, fontSize: fontSize)
        case .mosaic(let rect, let blockSize, let seed):
            .mosaic(rect: shiftRect(rect), blockSize: blockSize, seed: seed)
        case .redact(let rect, let color):
            .redact(rect: shiftRect(rect), color: color)
        case .spotlight(let rect, let dimAlpha):
            .spotlight(rect: shiftRect(rect), dimAlpha: dimAlpha)
        case .step(let center, let number, let color, let radius):
            .step(center: shiftPoint(center), number: number, color: color, radius: radius)
        }
        return ShotAnnotation(id: id, kind: shiftedKind)
    }
}

nonisolated extension [ShotAnnotation] {
    /// Returns the next sequential step badge number (`highest existing + 1`, starting at `1`).
    var nextStepNumber: Int {
        let highest = reduce(0) { partial, item in
            if case .step(_, let number, _, _) = item.kind {
                return Swift.max(partial, number)
            }
            return partial
        }
        return highest + 1
    }
}

nonisolated struct ShotSelection: Equatable, Sendable {
    /// Selected rectangle in AppKit global screen points (bottom-left origin).
    let rect: CGRect
    let displayID: CGDirectDisplayID
}

nonisolated struct ShotWindowCandidate: Equatable, Sendable {
    let windowID: CGWindowID
    /// Window frame in AppKit global screen points (bottom-left origin).
    let frame: CGRect
    let ownerPID: pid_t
    let windowLayer: Int
}

nonisolated struct ShotDisplaySnapshot: Sendable {
    let displayID: CGDirectDisplayID
    /// Display frame in AppKit global screen points (bottom-left origin).
    let frame: CGRect
    /// Primary display height in AppKit points captured alongside the snapshot for Quartz/AX conversions.
    let primaryScreenHeight: CGFloat
    let scaleFactor: CGFloat
    let image: CGImage
    /// Front-to-back filtered window candidates intersecting this display.
    let windows: [ShotWindowCandidate]

    /// Converts a display-local AppKit point (relative to `frame.origin`) into AppKit global screen coordinates.
    func localToScreen(_ point: CGPoint) -> CGPoint {
        CGPoint(x: frame.minX + point.x, y: frame.minY + point.y)
    }

    /// Converts a display-local AppKit rectangle into AppKit global screen coordinates.
    func localRectToScreen(_ rect: CGRect) -> CGRect {
        rect.offsetBy(dx: frame.minX, dy: frame.minY)
    }

    /// Converts an AppKit global screen rectangle into display-local coordinates relative to `frame.origin`.
    func screenRectToLocal(_ rect: CGRect) -> CGRect {
        rect.offsetBy(dx: -frame.minX, dy: -frame.minY)
    }

    /// Clamps a display-local point within `bounds`.
    func clampedLocalPoint(_ point: CGPoint, in bounds: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(point.x, bounds.minX), bounds.maxX),
            y: min(max(point.y, bounds.minY), bounds.maxY)
        )
    }
}

/// Editable screenshot document shared across Quick Access cards, the Editor Studio, and Pinned panels.
@Observable
final class ShotDocument: Identifiable {
    private struct EditSnapshot: Equatable {
        let cropRect: CGRect?
        let annotations: [ShotAnnotation]
    }

    let id: UUID
    let createdAt: Date
    let baseImage: CGImage
    let scaleFactor: CGFloat

    var cropRect: CGRect? {
        didSet {
            guard !isApplyingSnapshot, oldValue != cropRect else { return }
            invalidateCache(contentChanged: true)
        }
    }

    var annotations: [ShotAnnotation] {
        didSet {
            guard !isApplyingSnapshot, oldValue != annotations else { return }
            invalidateCache(contentChanged: true)
        }
    }

    var beautify: ShotBeautifyConfig {
        didSet {
            guard oldValue != beautify else { return }
            invalidateCache(contentChanged: false)
        }
    }

    var savedURL: URL?

    private var undoStack: [EditSnapshot] = []
    private var redoStack: [EditSnapshot] = []
    private(set) var revision: Int = 0
    private(set) var contentRevision: Int = 0

    @ObservationIgnored private var isApplyingSnapshot = false
    @ObservationIgnored private var cachedRenderedCGImage: CGImage?
    @ObservationIgnored private var cachedRenderedNSImage: NSImage?

    init(
        id: UUID = UUID(),
        createdAt: Date = .now,
        baseImage: CGImage,
        scaleFactor: CGFloat,
        cropRect: CGRect? = nil,
        annotations: [ShotAnnotation] = [],
        beautify: ShotBeautifyConfig = ShotBeautifyConfig(),
        savedURL: URL? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.baseImage = baseImage
        self.scaleFactor = max(scaleFactor, 1)
        self.cropRect = cropRect
        self.annotations = annotations
        self.beautify = beautify
        self.savedURL = savedURL
    }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    var nextStepNumber: Int {
        annotations.nextStepNumber
    }

    var logicalSize: CGSize {
        let image = renderedCGImage()
        return CGSize(
            width: CGFloat(image.width) / scaleFactor,
            height: CGFloat(image.height) / scaleFactor
        )
    }

    func pushAnnotation(_ annotation: ShotAnnotation) {
        recordUndoCheckpoint()
        annotations.append(annotation)
    }

    func applyCrop(_ rect: CGRect?) {
        guard rect != cropRect else { return }
        recordUndoCheckpoint()
        cropRect = rect
    }

    func clearAnnotations() {
        guard !annotations.isEmpty else { return }
        recordUndoCheckpoint()
        annotations.removeAll()
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(EditSnapshot(cropRect: cropRect, annotations: annotations))
        applyEditSnapshot(previous)
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(EditSnapshot(cropRect: cropRect, annotations: annotations))
        applyEditSnapshot(next)
    }

    func renderedCGImage() -> CGImage {
        if let cachedRenderedCGImage {
            return cachedRenderedCGImage
        }
        let image = ShotRenderer.render(
            baseImage: baseImage,
            scaleFactor: scaleFactor,
            cropRect: cropRect,
            annotations: annotations,
            beautify: beautify
        )
        cachedRenderedCGImage = image
        return image
    }

    func renderedNSImage() -> NSImage {
        if let cachedRenderedNSImage {
            return cachedRenderedNSImage
        }
        let cgImage = renderedCGImage()
        let image = NSImage(cgImage: cgImage, size: logicalSize)
        cachedRenderedNSImage = image
        return image
    }

    private func recordUndoCheckpoint() {
        undoStack.append(EditSnapshot(cropRect: cropRect, annotations: annotations))
        if undoStack.count > 40 {
            undoStack.removeFirst(undoStack.count - 40)
        }
        redoStack.removeAll()
    }

    private func applyEditSnapshot(_ snapshot: EditSnapshot) {
        let cropChanged = cropRect != snapshot.cropRect
        let annotationsChanged = annotations != snapshot.annotations
        guard cropChanged || annotationsChanged else { return }
        isApplyingSnapshot = true
        if cropChanged {
            cropRect = snapshot.cropRect
        }
        if annotationsChanged {
            annotations = snapshot.annotations
        }
        isApplyingSnapshot = false
        invalidateCache(contentChanged: true)
    }

    private func invalidateCache(contentChanged: Bool) {
        cachedRenderedCGImage = nil
        cachedRenderedNSImage = nil
        revision &+= 1
        if contentChanged {
            contentRevision &+= 1
        }
    }
}

struct ShotToastMessage: Identifiable, Equatable, Sendable {
    let id: UUID
    let symbolName: String
    let title: String
    let subtitle: String?
    let swatchColor: ShotColor?

    init(
        id: UUID = UUID(),
        symbolName: String,
        title: String,
        subtitle: String? = nil,
        swatchColor: ShotColor? = nil
    ) {
        self.id = id
        self.symbolName = symbolName
        self.title = title
        self.subtitle = subtitle
        self.swatchColor = swatchColor
    }
}

/// Shared localized error contract for Shot capture and recording errors.
/// `nonisolated` ensures `NSError` bridging on background queues safely reads the English fallback
/// without touching `@MainActor`-isolated `L10n` state.
nonisolated protocol ShotLocalizedError: LocalizedError {
    var bilingualMessages: (zh: String, en: String) { get }
}

nonisolated extension ShotLocalizedError {
    @MainActor var localizedMessage: String {
        let pair = bilingualMessages
        return L10n.tr(pair.zh, pair.en)
    }

    var errorDescription: String? {
        if Thread.isMainThread {
            return MainActor.assumeIsolated { localizedMessage }
        }
        return bilingualMessages.en
    }
}
