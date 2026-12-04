import AppKit
import CoreGraphics
import Foundation

/// 1:1 WYSIWYG on-screen layout for a beautified capture preview whose `canvasRect` always matches
/// the exact aspect ratio `(W + 2*pad) × (H + 2*pad)` produced by `ShotRenderer.render`.
nonisolated struct ShotBeautifyPreviewLayout: Equatable, Sendable {
    let canvasRect: CGRect
    let cardRect: CGRect
    let scale: CGFloat
}

/// Pure coordinate transforms, window hit-testing, and pixel sampling helpers for Shot.
nonisolated enum ShotCoordinateMath {
    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Allocates an 8-bpc premultiplied-last RGBA `CGContext` with automatic stride.
    static func makeRGBAContext(
        width: Int,
        height: Int,
        colorSpace: CGColorSpace = sRGB
    ) -> CGContext? {
        guard width > 0, height > 0 else { return nil }
        return CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    }

    /// Returns the primary display's height in AppKit points (fallback to first screen when unavailable).
    @MainActor
    static func primaryScreenHeight(from screens: [NSScreen]) -> CGFloat {
        if let primary = screens.first(where: { $0.frame.origin == .zero }) {
            return primary.frame.height
        }
        return screens.first?.frame.height ?? 0
    }

    /// Resolves the `CGDirectDisplayID` backing an `NSScreen`.
    @MainActor
    static func screenDisplayID(for screen: NSScreen) -> CGDirectDisplayID? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    /// Converts a Quartz global rectangle (top-left origin of primary display)
    /// into AppKit global screen coordinates (bottom-left origin of primary display).
    static func quartzToAppKit(rect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: primaryScreenHeight - rect.origin.y - rect.size.height,
            width: rect.size.width,
            height: rect.size.height
        )
    }

    /// Converts an AppKit global screen point (bottom-left origin of primary display)
    /// into Quartz / Accessibility global coordinates (top-left origin of primary display).
    static func appKitToQuartz(point: CGPoint, primaryScreenHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryScreenHeight - point.y)
    }

    /// Returns a centered rectangle matching `size`'s aspect ratio fitted within `bounds`.
    static func aspectFitRect(size: CGSize, in bounds: CGRect, rounded: Bool = false) -> CGRect {
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else {
            return bounds
        }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let w = size.width * scale
        let h = size.height * scale
        let x = bounds.midX - w / 2
        let y = bounds.midY - h / 2
        if rounded {
            return CGRect(x: x.rounded(), y: y.rounded(), width: w.rounded(), height: h.rounded())
        }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// Normalizes a rectangle constructed from arbitrary start/end drag points.
    static func normalizedRect(from start: CGPoint, to end: CGPoint) -> CGRect {
        CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
    }

    /// Clamps `rect` to remain wholly inside `bounds`.
    static func clampedRect(_ rect: CGRect, within bounds: CGRect) -> CGRect {
        let x1 = min(max(rect.minX, bounds.minX), bounds.maxX)
        let y1 = min(max(rect.minY, bounds.minY), bounds.maxY)
        let x2 = min(max(rect.maxX, bounds.minX), bounds.maxX)
        let y2 = min(max(rect.maxY, bounds.minY), bounds.maxY)
        return CGRect(x: x1, y: y1, width: max(0, x2 - x1), height: max(0, y2 - y1))
    }

    /// Maps an AppKit global screen rectangle (bottom-left origin) into display-local top-left logical points
    /// expected by `SCStreamConfiguration.sourceRect`.
    static func displayLocalSourceRect(screenRect: CGRect, displayFrame: CGRect) -> CGRect {
        let clipped = clampedRect(screenRect, within: displayFrame)
        guard clipped.width > 0, clipped.height > 0 else { return .zero }
        return CGRect(
            x: clipped.minX - displayFrame.minX,
            y: displayFrame.maxY - clipped.maxY,
            width: clipped.width,
            height: clipped.height
        ).integral
    }

    /// Maps an AppKit global screen rect (bottom-left origin) on `displayFrame`
    /// into top-left `CGImage` pixel coordinates (`0..<imageSize.width`, `0..<imageSize.height`).
    static func screenRectToImagePixelRect(
        screenRect: CGRect,
        displayFrame: CGRect,
        imageSize: CGSize
    ) -> CGRect {
        guard displayFrame.width > 0, displayFrame.height > 0,
              imageSize.width > 0, imageSize.height > 0
        else { return .zero }

        let clipped = clampedRect(screenRect, within: displayFrame)
        guard clipped.width > 0, clipped.height > 0 else { return .zero }

        let scaleX = imageSize.width / displayFrame.width
        let scaleY = imageSize.height / displayFrame.height

        let localMinX = clipped.minX - displayFrame.minX
        let localTopFromMaxY = displayFrame.maxY - clipped.maxY

        let px = floor(localMinX * scaleX)
        let py = floor(localTopFromMaxY * scaleY)
        let pw = min(ceil(clipped.width * scaleX), imageSize.width - px)
        let ph = min(ceil(clipped.height * scaleY), imageSize.height - py)

        return CGRect(x: max(0, px), y: max(0, py), width: max(1, pw), height: max(1, ph))
    }

    /// Maps a point in AppKit global screen coordinates on `displayFrame` into top-left `CGImage` pixel coordinates.
    static func screenPointToImagePixel(
        screenPoint: CGPoint,
        displayFrame: CGRect,
        imageSize: CGSize
    ) -> (x: Int, y: Int)? {
        guard displayFrame.width > 0, displayFrame.height > 0,
              imageSize.width > 0, imageSize.height > 0,
              displayFrame.contains(screenPoint)
        else { return nil }

        let scaleX = imageSize.width / displayFrame.width
        let scaleY = imageSize.height / displayFrame.height

        let px = Int(floor((screenPoint.x - displayFrame.minX) * scaleX))
        let py = Int(floor((displayFrame.maxY - screenPoint.y) * scaleY))

        let clampedX = min(max(px, 0), Int(imageSize.width) - 1)
        let clampedY = min(max(py, 0), Int(imageSize.height) - 1)
        return (clampedX, clampedY)
    }

    /// Rebases display-anchored pixel annotations into selection-local pixel coordinates for a crop at `cropOrigin`.
    static func rebaseAnnotations(_ annotations: [ShotAnnotation], cropOrigin: CGPoint) -> [ShotAnnotation] {
        annotations.map { $0.translated(dx: -cropOrigin.x, dy: -cropOrigin.y) }
    }

    /// Rebases display-anchored pixel annotations into a desktop-independent window capture's top-left pixel space.
    /// `cropRect` is the window's unclamped rect in top-left display-snapshot pixels and `windowImageSize` is in pixels.
    static func rebaseAnnotationsForWindow(
        _ annotations: [ShotAnnotation],
        cropRect: CGRect,
        windowImageSize: CGSize,
        scaleFactor: CGFloat,
        includeShadow: Bool
    ) -> [ShotAnnotation] {
        guard !annotations.isEmpty else { return [] }
        let insetX: CGFloat
        let insetY: CGFloat
        if includeShadow {
            let extraW = max(0, windowImageSize.width - cropRect.width)
            let extraH = max(0, windowImageSize.height - cropRect.height)
            let minShadowExtra = max(2, 2 * max(scaleFactor, 1))
            insetX = extraW >= minShadowExtra ? extraW / 2 : 0
            insetY = extraH >= minShadowExtra ? extraH * 0.34 : 0
        } else {
            insetX = 0
            insetY = 0
        }
        let origin = CGPoint(x: cropRect.minX - insetX, y: cropRect.minY - insetY)
        return rebaseAnnotations(annotations, cropOrigin: origin)
    }

    /// Computes an aspect-ratio-exact on-screen preview layout for a beautified selection.
    /// Keeps the card 1:1 unshifted when the expanded canvas fits inside `displayBounds`, shifts minimally at edges,
    /// and scales both canvas and card uniformly only when the expanded canvas exceeds `displayBounds`.
    static func beautifyPreviewLayout(
        selectionRect: CGRect,
        padding: CGFloat,
        in displayBounds: CGRect,
        edgeMargin: CGFloat = 12
    ) -> ShotBeautifyPreviewLayout {
        let pad = max(0, padding)
        let rawW = max(1, selectionRect.width + 2 * pad)
        let rawH = max(1, selectionRect.height + 2 * pad)
        let expanded = selectionRect.insetBy(dx: -pad, dy: -pad)

        let fitsUnshifted = expanded.minX >= displayBounds.minX
            && expanded.maxX <= displayBounds.maxX
            && expanded.minY >= displayBounds.minY
            && expanded.maxY <= displayBounds.maxY
        if fitsUnshifted {
            return ShotBeautifyPreviewLayout(canvasRect: expanded, cardRect: selectionRect, scale: 1.0)
        }

        if rawW <= displayBounds.width && rawH <= displayBounds.height {
            let x = min(max(expanded.minX, displayBounds.minX), displayBounds.maxX - rawW)
            let y = min(max(expanded.minY, displayBounds.minY), displayBounds.maxY - rawH)
            let canvas = CGRect(x: x, y: y, width: rawW, height: rawH)
            return ShotBeautifyPreviewLayout(
                canvasRect: canvas,
                cardRect: canvas.insetBy(dx: pad, dy: pad),
                scale: 1.0
            )
        }

        let safeMargin = max(0, min(edgeMargin, min(displayBounds.width, displayBounds.height) / 4))
        let safeBounds = displayBounds.insetBy(dx: safeMargin, dy: safeMargin)
        let scale = min(
            max(0.1, safeBounds.width / rawW),
            max(0.1, safeBounds.height / rawH)
        )
        let scaledW = rawW * scale
        let scaledH = rawH * scale
        let rawX = selectionRect.midX - scaledW / 2
        let rawY = selectionRect.midY - scaledH / 2
        let clampedX = min(max(rawX, safeBounds.minX), max(safeBounds.minX, safeBounds.maxX - scaledW))
        let clampedY = min(max(rawY, safeBounds.minY), max(safeBounds.minY, safeBounds.maxY - scaledH))
        let canvas = CGRect(x: clampedX, y: clampedY, width: scaledW, height: scaledH)
        let scaledPad = pad * scale
        return ShotBeautifyPreviewLayout(
            canvasRect: canvas,
            cardRect: canvas.insetBy(dx: scaledPad, dy: scaledPad),
            scale: scale
        )
    }

    /// Filters raw front-to-back windows to valid normal-layer candidates visible on `displayFrame`.
    static func filterWindowCandidates(
        _ raw: [ShotWindowCandidate],
        excludingPID: pid_t?,
        onDisplay displayFrame: CGRect,
        minimumSize: CGFloat = 24
    ) -> [ShotWindowCandidate] {
        raw.filter { window in
            guard window.windowLayer == 0 else { return false }
            if let excludingPID, window.ownerPID == excludingPID {
                return false
            }
            guard window.frame.width >= minimumSize, window.frame.height >= minimumSize else {
                return false
            }
            let intersection = window.frame.intersection(displayFrame)
            return !intersection.isNull && intersection.width >= minimumSize && intersection.height >= minimumSize
        }
    }

    /// Returns the front-most window candidate containing `point` in AppKit global coordinates.
    static func hitTestWindow(at point: CGPoint, windows: [ShotWindowCandidate]) -> ShotWindowCandidate? {
        windows.first { $0.frame.contains(point) }
    }

    /// Validates and converts a `CGWindowListCopyWindowInfo` dictionary into an on-screen AppKit rect.
    static func onScreenAppKitWindowRect(
        fromWindowInfo info: [String: Any],
        screenFrames: [CGRect],
        primaryScreenHeight: CGFloat
    ) -> CGRect? {
        guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
              let quartzRect = CGRect(dictionaryRepresentation: boundsDict),
              quartzRect.width >= 2, quartzRect.height >= 2
        else { return nil }

        let isOnScreen = (info[kCGWindowIsOnscreen as String] as? Bool)
            ?? ((info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false)
        let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
        guard isOnScreen, alpha > 0.01 else { return nil }

        let appKitRect = quartzToAppKit(rect: quartzRect, primaryScreenHeight: primaryScreenHeight)
        guard screenFrames.contains(where: { $0.intersects(appKitRect) }) else { return nil }
        return appKitRect
    }

    /// Samples a single sRGB pixel at top-left coordinates `(x, y)` from any `CGImage` color space/layout.
    /// Uses a zero-allocation direct read when `image` is already 8-bpc sRGB `premultipliedLast` RGBA.
    static func samplePixelColor(from image: CGImage, x: Int, y: Int) -> ShotColor? {
        guard x >= 0, y >= 0, x < image.width, y < image.height else { return nil }

        if image.bitsPerComponent == 8,
           image.bitsPerPixel == 32,
           image.alphaInfo == .premultipliedLast,
           !image.bitmapInfo.contains(.floatComponents),
           image.byteOrderInfo == .orderDefault || image.byteOrderInfo == .order32Big,
           image.colorSpace?.name == CGColorSpace.sRGB,
           let data = image.dataProvider?.data,
           let ptr = CFDataGetBytePtr(data)
        {
            let offset = y * image.bytesPerRow + x * 4
            if offset >= 0, offset + 3 < CFDataGetLength(data) {
                return decodePremultipliedRGBA(
                    red: ptr[offset],
                    green: ptr[offset + 1],
                    blue: ptr[offset + 2],
                    alpha: ptr[offset + 3]
                )
            }
        }

        guard let cropped = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return nil }

        var pixel: [UInt8] = [0, 0, 0, 0]
        guard let context = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )
        else { return nil }

        context.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return decodePremultipliedRGBA(red: pixel[0], green: pixel[1], blue: pixel[2], alpha: pixel[3])
    }

    private static func decodePremultipliedRGBA(
        red: UInt8,
        green: UInt8,
        blue: UInt8,
        alpha rawAlpha: UInt8
    ) -> ShotColor {
        let alpha = Double(rawAlpha) / 255.0
        guard alpha > 0 else {
            return ShotColor(red: 0, green: 0, blue: 0, alpha: 0)
        }
        return ShotColor(
            red: min(Double(red) / 255.0 / alpha, 1.0),
            green: min(Double(green) / 255.0 / alpha, 1.0),
            blue: min(Double(blue) / 255.0 / alpha, 1.0),
            alpha: alpha
        )
    }

    /// Extracts a square `(2 * radius + 1)` pixel patch centered at `(centerX, centerY)` for the magnifier loupe.
    static func samplePixelPatch(from image: CGImage, centerX: Int, centerY: Int, radius: Int) -> CGImage? {
        guard radius > 0, image.width > 0, image.height > 0 else { return nil }
        let side = radius * 2 + 1
        guard let context = makeRGBAContext(width: side, height: side) else { return nil }

        context.setFillColor(CGColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))

        let srcMinX = max(0, centerX - radius)
        let srcMinY = max(0, centerY - radius)
        let srcMaxX = min(image.width, centerX + radius + 1)
        let srcMaxY = min(image.height, centerY + radius + 1)
        let cropWidth = srcMaxX - srcMinX
        let cropHeight = srcMaxY - srcMinY

        if cropWidth > 0, cropHeight > 0,
           let slice = image.cropping(to: CGRect(x: srcMinX, y: srcMinY, width: cropWidth, height: cropHeight))
        {
            let destX = srcMinX - (centerX - radius)
            let destTopY = srcMinY - (centerY - radius)
            let destY = side - destTopY - cropHeight
            context.interpolationQuality = .none
            context.draw(slice, in: CGRect(x: destX, y: destY, width: cropWidth, height: cropHeight))
        }

        return context.makeImage()
    }
}
