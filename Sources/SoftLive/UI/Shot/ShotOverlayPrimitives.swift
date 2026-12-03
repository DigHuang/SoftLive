import AppKit
@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import QuartzCore

// MARK: - Shared AppKit & Screen Helpers

extension NSScreen {
    /// Active screen currently under the mouse cursor, falling back to `.main` or the first connected display.
    static var shotActiveScreen: NSScreen? {
        let mouse = NSEvent.mouseLocation
        return screens.first { $0.frame.contains(mouse) } ?? main ?? screens.first
    }

    /// Visible frame of `shotActiveScreen`, falling back to a 1440×900 desktop rectangle when headless.
    static var shotActiveVisibleFrame: NSRect {
        shotActiveScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }
}

extension NSPanel {
    /// Configures common non-activating floating panel behavior across Shot HUD, toast, pin, and card panels.
    func configureShotFloatingPanel(
        level: NSWindow.Level,
        collectionBehavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle],
        hasShadow: Bool = false,
        ignoresMouseEvents: Bool = false
    ) {
        self.level = level
        self.collectionBehavior = collectionBehavior
        isOpaque = false
        backgroundColor = .clear
        self.hasShadow = hasShadow
        self.ignoresMouseEvents = ignoresMouseEvents
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
    }
}

extension NSView {
    /// Updates hovered window under `localPoint`, focuses key window when inactive, and returns the hit window.
    func updateShotHoverWindow(
        at localPoint: CGPoint,
        in snapshot: ShotDisplaySnapshot
    ) -> ShotWindowCandidate? {
        let global = snapshot.localToScreen(localPoint)
        if window?.isKeyWindow == false {
            window?.makeKey()
            window?.makeFirstResponder(self)
        }
        return ShotCoordinateMath.hitTestWindow(at: global, windows: snapshot.windows)
    }

    /// Replaces any prior tracking area with a full-bounds active mouse/cursor tracking region.
    func installShotOverlayTrackingArea(_ trackingArea: inout NSTrackingArea?) {
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }
}

extension ShotDisplaySnapshot {
    /// Computes the initial display-local pointer position and hovered window when the overlay opens.
    func initialCursorHoverState() -> (localPoint: CGPoint, hoveredWindow: ShotWindowCandidate?)? {
        let mouse = NSEvent.mouseLocation
        guard frame.contains(mouse) else { return nil }
        let local = CGPoint(x: mouse.x - frame.minX, y: mouse.y - frame.minY)
        return (local, ShotCoordinateMath.hitTestWindow(at: mouse, windows: windows))
    }
}

extension CALayer {
    /// Performs layer geometry updates without Core Animation's implicit 0.25 s interpolation.
    static func shotWithoutAnimation(_ updates: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updates()
        CATransaction.commit()
    }
}

// MARK: - 8-Handle Selection Geometry & Drawing

/// Unified 8-handle resize, arrow-nudge, cursor, and CoreGraphics chrome helper shared by
/// `ShotSelectionOverlay` and `ShotRecordingPrepOverlay`.
enum ShotSelectionHandle: CaseIterable, Equatable, Sendable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

    var cursor: NSCursor {
        switch self {
        case .topLeft: .frameResize(position: .topLeft, directions: .all)
        case .top: .frameResize(position: .top, directions: .all)
        case .topRight: .frameResize(position: .topRight, directions: .all)
        case .right: .frameResize(position: .right, directions: .all)
        case .bottomRight: .frameResize(position: .bottomRight, directions: .all)
        case .bottom: .frameResize(position: .bottom, directions: .all)
        case .bottomLeft: .frameResize(position: .bottomLeft, directions: .all)
        case .left: .frameResize(position: .left, directions: .all)
        }
    }

    func point(in rect: CGRect) -> CGPoint {
        switch self {
        case .topLeft: CGPoint(x: rect.minX, y: rect.maxY)
        case .top: CGPoint(x: rect.midX, y: rect.maxY)
        case .topRight: CGPoint(x: rect.maxX, y: rect.maxY)
        case .right: CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: CGPoint(x: rect.maxX, y: rect.minY)
        case .bottom: CGPoint(x: rect.midX, y: rect.minY)
        case .bottomLeft: CGPoint(x: rect.minX, y: rect.minY)
        case .left: CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    static func hitTest(at point: CGPoint, in rect: CGRect, radius: CGFloat = 9) -> ShotSelectionHandle? {
        for handle in allCases {
            let hp = handle.point(in: rect)
            if hypot(point.x - hp.x, point.y - hp.y) <= radius {
                return handle
            }
        }
        return nil
    }

    func resizedRect(
        from anchor: CGRect,
        dx: CGFloat,
        dy: CGFloat,
        minSize: CGFloat,
        in bounds: CGRect
    ) -> CGRect {
        var minX = anchor.minX
        var maxX = anchor.maxX
        var minY = anchor.minY
        var maxY = anchor.maxY

        switch self {
        case .topLeft: minX += dx; maxY += dy
        case .top: maxY += dy
        case .topRight: maxX += dx; maxY += dy
        case .right: maxX += dx
        case .bottomRight: maxX += dx; minY += dy
        case .bottom: minY += dy
        case .bottomLeft: minX += dx; minY += dy
        case .left: minX += dx
        }

        let normalized = CGRect(
            x: min(minX, maxX),
            y: min(minY, maxY),
            width: max(minSize, abs(maxX - minX)),
            height: max(minSize, abs(maxY - minY))
        )
        return ShotCoordinateMath.clampedRect(normalized, within: bounds)
    }

    /// Maps macOS arrow key codes (`123`–`126`) to `(dx, dy)` in AppKit coordinates, or `nil` for other keys.
    static func arrowDelta(for keyCode: UInt16, step: CGFloat) -> (dx: CGFloat, dy: CGFloat)? {
        switch keyCode {
        case 123: (-step, 0)
        case 124: (step, 0)
        case 125: (0, -step)
        case 126: (0, step)
        default: nil
        }
    }

    static let corners: [ShotSelectionHandle] = [.bottomLeft, .bottomRight, .topLeft, .topRight]

    /// Updates a drag-creation `anchor` (shifting on Space-pan) and returns the clamped selection rect.
    static func draggedRect(
        anchor start: inout CGPoint,
        current: CGPoint,
        previous: CGPoint,
        spacePressed: Bool,
        in bounds: CGRect
    ) -> CGRect {
        if spacePressed {
            start = CGPoint(x: start.x + current.x - previous.x, y: start.y + current.y - previous.y)
        }
        return ShotCoordinateMath.clampedRect(
            ShotCoordinateMath.normalizedRect(from: start, to: current),
            within: bounds
        )
    }

    /// Translates `rect` by `(dx, dy)` while keeping it wholly within `bounds`.
    static func movedRect(_ rect: CGRect, dx: CGFloat, dy: CGFloat, in bounds: CGRect) -> CGRect {
        var result = rect
        let maxOriginX = max(bounds.minX, bounds.maxX - result.width)
        let maxOriginY = max(bounds.minY, bounds.maxY - result.height)
        result.origin.x = min(max(bounds.minX, result.origin.x + dx), maxOriginX)
        result.origin.y = min(max(bounds.minY, result.origin.y + dy), maxOriginY)
        return result
    }

    /// Moves or resizes `rect` by `(deltaX, deltaY)` clamped to `bounds` with minimum edge `minSize`.
    static func nudgedRect(
        _ rect: CGRect,
        deltaX: CGFloat,
        deltaY: CGFloat,
        resize: Bool,
        minSize: CGFloat,
        in bounds: CGRect
    ) -> CGRect {
        var result = rect
        if resize {
            if deltaX < 0 {
                result.size.width = max(minSize, result.width + deltaX)
            } else if deltaX > 0 {
                result.size.width = min(bounds.maxX - result.origin.x, result.width + deltaX)
            }
            if deltaY < 0 {
                result.size.height = max(minSize, result.height + deltaY)
            } else if deltaY > 0 {
                result.size.height = min(bounds.maxY - result.origin.y, result.height + deltaY)
            }
        } else {
            if deltaX != 0 {
                result.origin.x = movedRect(result, dx: deltaX, dy: 0, in: bounds).origin.x
            }
            if deltaY != 0 {
                result.origin.y = movedRect(result, dx: 0, dy: deltaY, in: bounds).origin.y
            }
        }
        return result
    }

    /// Returns an updated selection rect when `event` is an arrow key (`⇧` 10 pt, `⌥` resize) and changes `rect`.
    static func nudgedRect(_ rect: CGRect, for event: NSEvent, minSize: CGFloat, in bounds: CGRect) -> CGRect? {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let delta: CGFloat = mods.contains(.shift) ? 10 : 1
        guard let (dx, dy) = arrowDelta(for: event.keyCode, step: delta) else { return nil }
        let next = nudgedRect(
            rect,
            deltaX: dx,
            deltaY: dy,
            resize: mods.contains(.option),
            minSize: minSize,
            in: bounds
        )
        return next == rect ? nil : next
    }

    static func drawHandles(
        around rect: CGRect,
        handles: [ShotSelectionHandle] = allCases,
        in ctx: CGContext,
        strokeColor: CGColor
    ) {
        ctx.saveGState()
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.setStrokeColor(strokeColor)
        ctx.setLineWidth(1.5)
        for handle in handles {
            let pt = handle.point(in: rect)
            let dot = CGRect(x: pt.x - 4, y: pt.y - 4, width: 8, height: 8)
            ctx.fillEllipse(in: dot)
            ctx.strokeEllipse(in: dot)
        }
        ctx.restoreGState()
    }
}

// MARK: - Full-Screen Frozen Display Panel

/// Borderless `.screenSaver` full-screen display panel hosting a GPU-backed `ShotBackdropView`
/// underneath an interactive `Canvas` view, with an optional Space-key `sendEvent` hook.
final class ShotFrozenDisplayPanel<Canvas: NSView>: NSPanel {
    let canvasView: Canvas
    private let onSpaceKey: ((NSEvent) -> Bool)?

    init(
        snapshot: ShotDisplaySnapshot,
        canvasView: Canvas,
        onSpaceKey: ((NSEvent) -> Bool)? = nil
    ) {
        self.canvasView = canvasView
        self.onSpaceKey = onSpaceKey
        super.init(
            contentRect: snapshot.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = true
        backgroundColor = .black
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        ignoresMouseEvents = false

        let backdropView = ShotBackdropView(
            frame: NSRect(origin: .zero, size: snapshot.frame.size),
            image: snapshot.image,
            scaleFactor: snapshot.scaleFactor
        )
        canvasView.frame = backdropView.bounds
        canvasView.autoresizingMask = [.width, .height]
        backdropView.addSubview(canvasView)
        contentView = backdropView
        initialFirstResponder = canvasView
        setFrame(snapshot.frame, display: true)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if (event.type == .keyDown || event.type == .keyUp),
           event.keyCode == 49,
           onSpaceKey?(event) == true
        {
            return
        }
        super.sendEvent(event)
    }

    /// Presents all display panels and activates/focuses the display containing the cursor.
    static func presentAll(_ panels: [ShotFrozenDisplayPanel<Canvas>]) {
        let mouse = NSEvent.mouseLocation
        let primary = panels.first { $0.frame.contains(mouse) } ?? panels.first
        NSApp.activate()
        for panel in panels {
            panel.orderFrontRegardless()
        }
        if let primary {
            primary.makeKeyAndOrderFront(nil)
            primary.makeFirstResponder(primary.canvasView)
        }
        NSCursor.crosshair.set()
    }

    /// Tears down all display panels, clears their canvas views, and restores the arrow cursor.
    static func tearDownAll(
        _ panels: inout [ShotFrozenDisplayPanel<Canvas>],
        tearDownCanvas: (Canvas) -> Void
    ) {
        for panel in panels {
            tearDownCanvas(panel.canvasView)
            panel.orderOut(nil)
            panel.contentView = nil
        }
        panels.removeAll()
        NSCursor.arrow.set()
    }

    /// Runs `action` on every display panel's canvas view except `excludedPanel`.
    static func forEachOther(
        in panels: [ShotFrozenDisplayPanel<Canvas>],
        except excludedPanel: ShotFrozenDisplayPanel<Canvas>?,
        perform action: (Canvas) -> Void
    ) {
        for panel in panels where panel !== excludedPanel {
            action(panel.canvasView)
        }
    }
}

// MARK: - Shared Overlay CoreGraphics Drawing

/// Shared CoreGraphics chrome helpers for full-screen screenshot and recording preparation overlays.
enum ShotOverlayDrawing {
    /// macOS 26 (Tahoe) standard window corner radius for hover highlight, scrim cutout, and window-locked clip.
    static let windowCornerRadius: CGFloat = 16

    private static let infoPillTextAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
        .foregroundColor: NSColor.white,
    ]

    /// Fills a dimmed scrim across `bounds` with an optional rectangular or rounded cutout.
    static func drawDimmedScrim(
        in bounds: CGRect,
        cutout: CGRect?,
        cornerRadius: CGFloat = 0,
        alpha: CGFloat,
        context ctx: CGContext
    ) {
        ctx.saveGState()
        let scrimPath = CGMutablePath()
        scrimPath.addRect(bounds)
        if let cutout, cutout.width > 0, cutout.height > 0 {
            let r = min(cornerRadius, min(cutout.width, cutout.height) / 2)
            if r > 0 {
                scrimPath.addRoundedRect(in: cutout, cornerWidth: r, cornerHeight: r)
            } else {
                scrimPath.addRect(cutout)
            }
        }
        ctx.addPath(scrimPath)
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: alpha))
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()
    }

    /// Clips `ctx` to `rect`, optionally rounding corners when `cornerRadius > 0`.
    static func clip(to rect: CGRect, cornerRadius: CGFloat, in ctx: CGContext) {
        if cornerRadius > 0 {
            let r = min(cornerRadius, min(rect.width, rect.height) / 2)
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil))
            ctx.clip()
        } else {
            ctx.clip(to: rect)
        }
    }

    /// Strokes an inset rounded rectangle clamped to half the shorter edge.
    static func drawRoundedStroke(
        in rect: CGRect,
        inset: CGFloat,
        cornerRadius: CGFloat,
        color: CGColor,
        lineWidth: CGFloat,
        in ctx: CGContext
    ) {
        let insetRect = rect.insetBy(dx: inset, dy: inset)
        guard insetRect.width > 0, insetRect.height > 0 else { return }
        ctx.saveGState()
        let r = min(cornerRadius, min(insetRect.width, insetRect.height) / 2)
        ctx.addPath(CGPath(roundedRect: insetRect, cornerWidth: r, cornerHeight: r, transform: nil))
        ctx.setStrokeColor(color)
        ctx.setLineWidth(lineWidth)
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// Strokes a crisp two-pass selection/recording border: solid under-stroke topped by a dashed accent stroke.
    static func drawDashedRectBorder(
        in rect: CGRect,
        inset: CGFloat,
        baseColor: CGColor,
        baseWidth: CGFloat,
        dashColor: CGColor,
        dashWidth: CGFloat,
        dashPattern: [CGFloat],
        in ctx: CGContext
    ) {
        let strokeRect = rect.insetBy(dx: inset, dy: inset)
        guard strokeRect.width > 0, strokeRect.height > 0 else { return }
        ctx.saveGState()
        ctx.setStrokeColor(baseColor)
        ctx.setLineWidth(baseWidth)
        ctx.stroke(strokeRect)

        ctx.setStrokeColor(dashColor)
        ctx.setLineWidth(dashWidth)
        ctx.setLineDash(phase: 0, lengths: dashPattern)
        ctx.stroke(strokeRect)
        ctx.restoreGState()
    }

    /// Border stroke variants for active selection/recording chrome.
    enum SelectionChromeBorder {
        case solid(color: CGColor, lineWidth: CGFloat, inset: CGFloat)
        case roundedWindow(color: CGColor, lineWidth: CGFloat, inset: CGFloat)
        case dashed(
            baseColor: CGColor,
            baseWidth: CGFloat,
            dashColor: CGColor,
            dashWidth: CGFloat,
            dashPattern: [CGFloat]
        )
    }

    /// Draws the dimmed full-screen backdrop scrim and, when hovering a window with no active selection,
    /// renders its rounded macOS hover highlight border and dimension pill.
    static func drawOverlayBackdrop(
        in bounds: CGRect,
        snapshot: ShotDisplaySnapshot,
        selectionCutout: CGRect?,
        isSelectionRoundedWindow: Bool,
        hoveredWindow: ShotWindowCandidate?,
        context ctx: CGContext
    ) {
        let activeCutout: CGRect?
        let cornerRadius: CGFloat
        let isHoverHighlight: Bool

        if let selectionCutout, selectionCutout.width >= 2, selectionCutout.height >= 2 {
            activeCutout = selectionCutout
            cornerRadius = isSelectionRoundedWindow ? windowCornerRadius : 0
            isHoverHighlight = false
        } else if let hoveredWindow {
            activeCutout = ShotCoordinateMath.clampedRect(snapshot.screenRectToLocal(hoveredWindow.frame), within: bounds)
            cornerRadius = windowCornerRadius
            isHoverHighlight = true
        } else {
            activeCutout = nil
            cornerRadius = 0
            isHoverHighlight = false
        }

        drawDimmedScrim(
            in: bounds,
            cutout: activeCutout,
            cornerRadius: cornerRadius,
            alpha: isHoverHighlight ? 0.24 : 0.36,
            context: ctx
        )

        if isHoverHighlight, let activeCutout, let hoveredWindow {
            drawWindowHighlight(activeCutout, label: hoveredWindow.displayLabel, in: bounds, context: ctx)
        }
    }

    /// Draws the selection/recording border, optional 8 resize handles, and top/inside dimension info pill.
    static func drawSelectionChrome(
        frameRect: CGRect,
        handleRect: CGRect,
        border: SelectionChromeBorder,
        showHandles: Bool,
        handleStrokeColor: CGColor,
        pillText: String,
        in bounds: CGRect,
        context ctx: CGContext
    ) {
        switch border {
        case .solid(let color, let lineWidth, let inset):
            ctx.saveGState()
            ctx.setStrokeColor(color)
            ctx.setLineWidth(lineWidth)
            ctx.stroke(frameRect.insetBy(dx: inset, dy: inset))
            ctx.restoreGState()
        case .roundedWindow(let color, let lineWidth, let inset):
            drawRoundedStroke(
                in: frameRect,
                inset: inset,
                cornerRadius: windowCornerRadius,
                color: color,
                lineWidth: lineWidth,
                in: ctx
            )
        case .dashed(let baseColor, let baseWidth, let dashColor, let dashWidth, let dashPattern):
            drawDashedRectBorder(
                in: frameRect,
                inset: 0.5,
                baseColor: baseColor,
                baseWidth: baseWidth,
                dashColor: dashColor,
                dashWidth: dashWidth,
                dashPattern: dashPattern,
                in: ctx
            )
        }

        if showHandles {
            ShotSelectionHandle.drawHandles(around: handleRect, in: ctx, strokeColor: handleStrokeColor)
        }
        drawSelectionInfoPill(pillText, around: frameRect, in: bounds, context: ctx)
    }

    /// Draws a rounded accent hover border around a window candidate and draws its dimension badge pill.
    private static func drawWindowHighlight(
        _ rect: CGRect,
        label: String,
        in bounds: CGRect,
        context ctx: CGContext
    ) {
        drawRoundedStroke(
            in: rect,
            inset: 1,
            cornerRadius: windowCornerRadius,
            color: SoftLiveTheme.accentNSColor.cgColor,
            lineWidth: 2.5,
            in: ctx
        )

        let text = "\(label)  ·  \(Int(rect.width.rounded())) × \(Int(rect.height.rounded()))"
        drawInfoPill(
            text,
            anchor: CGPoint(x: rect.minX + 10, y: min(bounds.height - 34, rect.maxY + 8)),
            in: bounds,
            context: ctx
        )
    }

    /// Draws an info pill anchored just above `rect`, falling back inside the top edge when near the screen top.
    private static func drawSelectionInfoPill(
        _ text: String,
        around rect: CGRect,
        in bounds: CGRect,
        context ctx: CGContext
    ) {
        let pillY = rect.maxY + 8 <= bounds.height - 30 ? rect.maxY + 8 : max(10, rect.maxY - 30)
        drawInfoPill(text, anchor: CGPoint(x: max(10, rect.minX), y: pillY), in: bounds, context: ctx)
    }

    /// Fills a dark video stage backdrop and draws an optional aspect-fitted poster thumbnail.
    static func drawVideoPoster(_ image: NSImage?, in bounds: CGRect, backgroundColor: NSColor) {
        backgroundColor.setFill()
        bounds.fill()
        guard let image else { return }
        let target = ShotCoordinateMath.aspectFitRect(size: image.size, in: bounds)
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1.0)
    }

    /// Draws a compact dark-frost info pill clamped within `bounds`.
    static func drawInfoPill(
        _ text: String,
        anchor: CGPoint,
        in bounds: CGRect,
        context ctx: CGContext
    ) {
        drawPill(
            text,
            attributes: infoPillTextAttributes,
            origin: { _ in anchor },
            horizontalPadding: 8,
            height: 22,
            cornerRadius: 6,
            hasBorder: false,
            in: bounds,
            context: ctx
        )
    }

    /// Draws a dark-frost pill with custom typography, origin resolver, and optional subtle hairline border.
    static func drawPill(
        _ text: String,
        attributes: [NSAttributedString.Key: Any],
        origin: (CGSize) -> CGPoint,
        horizontalPadding: CGFloat,
        height: CGFloat,
        cornerRadius: CGFloat,
        hasBorder: Bool,
        in bounds: CGRect,
        context ctx: CGContext
    ) {
        let textSize = (text as NSString).size(withAttributes: attributes)
        let maxWidth = max(0, bounds.width - 20)
        let pillWidth = min(maxWidth, ceil(textSize.width) + horizontalPadding * 2)
        guard pillWidth > 0 else { return }
        let rawOrigin = origin(CGSize(width: pillWidth, height: height))
        let minMarginX = min(10, max(0, (bounds.width - pillWidth) / 2))
        let maxOriginX = max(minMarginX, bounds.width - pillWidth - minMarginX)
        let minMarginY = min(10, max(0, (bounds.height - height) / 2))
        let maxOriginY = max(minMarginY, bounds.height - height - minMarginY)
        let rect = CGRect(
            x: round(min(max(minMarginX, rawOrigin.x), maxOriginX)),
            y: round(min(max(minMarginY, rawOrigin.y), maxOriginY)),
            width: pillWidth,
            height: height
        )
        let clampedRadius = min(cornerRadius, min(rect.width, rect.height) / 2)
        let path = CGPath(roundedRect: rect, cornerWidth: clampedRadius, cornerHeight: clampedRadius, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(ShotSharedPalette.darkFrostPillNSColor.cgColor)
        ctx.fillPath()
        if hasBorder {
            ctx.addPath(path)
            ctx.setStrokeColor(ShotSharedPalette.darkFrostBorderCGColor)
            ctx.setLineWidth(0.75)
            ctx.strokePath()
        }
        ctx.restoreGState()

        let insetX = min(horizontalPadding, rect.width / 2)
        let availableWidth = max(0, rect.width - insetX * 2)
        guard availableWidth > 0 else { return }

        let textOrigin = NSPoint(
            x: rect.minX + insetX,
            y: rect.minY + round((height - textSize.height) / 2)
        )
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        if ceil(textSize.width) <= availableWidth {
            (text as NSString).draw(at: textOrigin, withAttributes: attributes)
        } else {
            var truncatedAttributes = attributes
            let paragraphStyle = (attributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
                ?? NSMutableParagraphStyle()
            paragraphStyle.lineBreakMode = .byTruncatingTail
            truncatedAttributes[.paragraphStyle] = paragraphStyle
            let textRect = NSRect(
                x: textOrigin.x,
                y: textOrigin.y,
                width: availableWidth,
                height: ceil(textSize.height)
            )
            (text as NSString).draw(in: textRect, withAttributes: truncatedAttributes)
        }
        ctx.restoreGState()
    }
}

// MARK: - Shared Trim-Loop AVPlayer Helper

/// Race-free trim-loop `AVPlayer` controller shared by `ShotTrimWindow` and `ShotQuickAccessOverlay`.
/// Guards short/zero-duration clips against seek storms and gates loop restarts on async seek completion.
final class ShotTrimLoopPlayer {
    private static let minimumPlayableDuration: TimeInterval = 0.05
    private static let loopThreshold: TimeInterval = 0.025

    private(set) var player: AVPlayer?
    private var isPlaying = false
    private var trimStart: TimeInterval = 0
    private var trimEnd: TimeInterval = 0

    private var intervalSeconds: TimeInterval = 1.0 / 30.0
    private var onTimeUpdate: ((TimeInterval) -> Void)?
    private var timeObserver: Any?
    private var endObserver: (any NSObjectProtocol)?
    private var isLoopSeeking = false
    private var seekGeneration: UInt64 = 0
    private var logicalTime: TimeInterval = 0

    private var selectedDuration: TimeInterval {
        max(0, trimEnd - trimStart)
    }

    isolated deinit {
        tearDown()
    }

    /// Loads `url` if the backing file exists on disk and seeks to `trimStart`.
    /// Returns `false` (leaving `player == nil`) when the file is missing.
    @discardableResult
    func load(
        url: URL,
        trimStart: TimeInterval,
        trimEnd: TimeInterval,
        muted: Bool,
        intervalSeconds: TimeInterval = 1.0 / 30.0,
        onTimeUpdate: ((TimeInterval) -> Void)? = nil
    ) -> Bool {
        tearDown()

        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            return false
        }

        let clampedStart = max(0, trimStart)
        let clampedEnd = max(clampedStart, trimEnd)
        self.trimStart = clampedStart
        self.trimEnd = clampedEnd
        self.intervalSeconds = max(1.0 / 60.0, intervalSeconds)
        self.onTimeUpdate = onTimeUpdate
        self.logicalTime = clampedStart

        let item = AVPlayerItem(url: url)
        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.actionAtItemEnd = .none
        avPlayer.isMuted = muted
        if clampedStart > 0 {
            let startCM = Self.cmTime(clampedStart)
            avPlayer.seek(to: startCM, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        self.player = avPlayer

        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleReachedTrimEnd()
            }
        }
        return true
    }

    func updateTrimBounds(start: TimeInterval, end: TimeInterval) {
        let clampedStart = max(0, start)
        let clampedEnd = max(clampedStart, end)
        trimStart = clampedStart
        trimEnd = clampedEnd

        if isPlaying {
            guard selectedDuration > Self.minimumPlayableDuration else {
                pause()
                return
            }
            if logicalTime < trimStart - 0.01 || logicalTime >= trimEnd - Self.loopThreshold {
                loopToStart()
            }
        }
    }

    func setMuted(_ muted: Bool) {
        player?.isMuted = muted
    }

    /// Starts looped playback within `[trimStart, trimEnd]`.
    /// Returns `false` if no player is loaded or the selected span is too short (`<= 0.05 s`).
    @discardableResult
    func play() -> Bool {
        guard let player, selectedDuration > Self.minimumPlayableDuration else {
            isPlaying = false
            return false
        }

        isPlaying = true
        attachTimeObserver(to: player)

        let needsRewind = logicalTime < trimStart - 0.01
            || logicalTime >= trimEnd - Self.loopThreshold
        if needsRewind {
            loopToStart()
        } else if !isLoopSeeking {
            player.play()
        }
        return true
    }

    func pause() {
        if isPlaying, !isLoopSeeking,
           let secs = player?.currentTime().seconds,
           secs.isFinite
        {
            logicalTime = clampedTime(secs)
        }
        seekGeneration &+= 1
        isLoopSeeking = false
        isPlaying = false
        detachTimeObserver()
        player?.pause()
    }

    func seek(to seconds: TimeInterval, exact: Bool = true) {
        let clamped = clampedTime(seconds)
        logicalTime = clamped
        seekGeneration &+= 1
        isLoopSeeking = false
        onTimeUpdate?(clamped)
        guard let player else { return }
        let target = Self.cmTime(clamped)
        if exact {
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        } else {
            player.seek(to: target)
        }
    }

    func tearDown() {
        seekGeneration &+= 1
        isLoopSeeking = false
        isPlaying = false
        detachTimeObserver()
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        onTimeUpdate = nil
    }

    private func attachTimeObserver(to player: AVPlayer) {
        detachTimeObserver()
        let interval = CMTime(seconds: intervalSeconds, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying, !self.isLoopSeeking else { return }
                let secs = time.seconds
                guard secs.isFinite else { return }
                guard self.selectedDuration > Self.minimumPlayableDuration else {
                    self.pause()
                    return
                }
                if secs >= self.trimEnd - Self.loopThreshold {
                    self.handleReachedTrimEnd()
                } else {
                    let clamped = self.clampedTime(secs)
                    self.logicalTime = clamped
                    self.onTimeUpdate?(clamped)
                }
            }
        }
    }

    private func detachTimeObserver() {
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
    }

    private func handleReachedTrimEnd() {
        guard isPlaying, !isLoopSeeking, selectedDuration > Self.minimumPlayableDuration else { return }
        loopToStart()
    }

    private func loopToStart() {
        guard let player else { return }
        player.pause()
        isLoopSeeking = true
        seekGeneration &+= 1
        let gen = seekGeneration
        logicalTime = trimStart
        onTimeUpdate?(trimStart)

        let startCM = Self.cmTime(trimStart)
        player.seek(to: startCM, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.seekGeneration == gen else { return }
                self.isLoopSeeking = false
                guard finished, self.isPlaying, let activePlayer = self.player else { return }
                activePlayer.play()
            }
        }
    }

    private func clampedTime(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite else { return trimStart }
        return min(max(trimStart, seconds), trimEnd)
    }

    private static func cmTime(_ seconds: TimeInterval) -> CMTime {
        CMTime(seconds: max(0, seconds), preferredTimescale: 600)
    }
}
