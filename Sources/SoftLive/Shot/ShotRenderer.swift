import AppKit
import CoreGraphics
import CoreImage
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pure offscreen compositing, beautify backdrop, Retina-aware export, and clipboard helpers for Shot.
nonisolated enum ShotRenderer {
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let ciContext = CIContext(options: [
        .cacheIntermediates: false,
    ])
    private static let filenameDateFormat = Date.VerbatimFormatStyle(
        format: "\(year: .padded(4))-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)",
        locale: Locale(identifier: "en_US_POSIX"),
        timeZone: .autoupdatingCurrent,
        calendar: Calendar(identifier: .gregorian)
    )
    private static let maxDragStagingFiles = 12
    private static let maxDragStagingAge: TimeInterval = 24 * 60 * 60

    /// Renders `baseImage` with annotations, optional crop, and optional beautify backdrop.
    /// Annotation and crop coordinates are expressed in top-left `baseImage` pixels.
    static func render(
        baseImage: CGImage,
        scaleFactor: CGFloat,
        cropRect: CGRect? = nil,
        annotations: [ShotAnnotation] = [],
        beautify: ShotBeautifyConfig = ShotBeautifyConfig()
    ) -> CGImage {
        let scale = max(scaleFactor, 1)
        let annotated = annotations.isEmpty
            ? baseImage
            : applyAnnotations(annotations, onto: baseImage, scaleFactor: scale)

        let cropped: CGImage
        if let cropRect {
            let bounds = CGRect(x: 0, y: 0, width: annotated.width, height: annotated.height)
            let clamped = ShotCoordinateMath.clampedRect(cropRect.integral, within: bounds)
            if clamped.width >= 1, clamped.height >= 1, let slice = annotated.cropping(to: clamped) {
                cropped = slice
            } else {
                cropped = annotated
            }
        } else {
            cropped = annotated
        }

        guard beautify.isEnabled else {
            return cropped
        }
        return applyBeautify(beautify, onto: cropped, scaleFactor: scale)
    }

    /// Encodes `image` to PNG or JPEG with logical DPI metadata matching `scaleFactor`.
    static func encode(
        _ image: CGImage,
        format: ShotImageFormat,
        scaleFactor: CGFloat,
        jpegQuality: CGFloat = 0.92
    ) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData,
            format.utType.identifier as CFString,
            1,
            nil
        ) else { return nil }

        let dpi = 72.0 * max(scaleFactor, 1)
        var properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
        ]
        if format == .jpeg {
            properties[kCGImageDestinationLossyCompressionQuality] = min(max(jpegQuality, 0.1), 1.0)
        }

        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    /// Saves `image` into `directory` with a timestamped, collision-safe filename.
    static func writeImage(
        _ image: CGImage,
        format: ShotImageFormat,
        scaleFactor: CGFloat,
        to directory: URL,
        date: Date = Date()
    ) throws -> URL {
        guard let encoded = encode(image, format: format, scaleFactor: scaleFactor) else {
            throw ShotCaptureError.captureFailed
        }

        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        let baseName = filenameStem(for: date)
        let ext = format.fileExtension
        var candidate = directory.appending(path: "\(baseName).\(ext)")
        var suffix = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = directory.appending(path: "\(baseName) (\(suffix)).\(ext)")
            suffix += 1
        }

        try encoded.write(to: candidate, options: .atomic)
        return candidate
    }

    /// Writes a drag-and-drop staging file in the user's temporary directory.
    static func writeDragStagingFile(
        _ image: CGImage,
        format: ShotImageFormat,
        scaleFactor: CGFloat,
        id: UUID,
        date: Date = Date()
    ) -> URL? {
        guard let encoded = encode(image, format: format, scaleFactor: scaleFactor) else {
            return nil
        }
        let stagingDir = FileManager.default.temporaryDirectory
            .appending(path: "SoftLiveShots", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let shortID = id.uuidString.prefix(6)
        let url = stagingDir.appending(path: "\(filenameStem(for: date))-\(shortID).\(format.fileExtension)")
        do {
            try encoded.write(to: url, options: .atomic)
            pruneDragStagingDirectory(stagingDir, keeping: url)
            return url
        } catch {
            return nil
        }
    }

    private static func pruneDragStagingDirectory(_ directory: URL, keeping currentFile: URL, now: Date = Date()) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let currentPath = currentFile.standardizedFileURL.path(percentEncoded: false)
        let cutoff = now.addingTimeInterval(-maxDragStagingAge)
        var survivors: [(url: URL, modifiedAt: Date)] = []

        for entry in entries {
            guard entry.standardizedFileURL.path(percentEncoded: false) != currentPath else { continue }
            let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let modifiedAt = values?.contentModificationDate ?? .distantPast
            if modifiedAt < cutoff {
                try? fm.removeItem(at: entry)
            } else {
                survivors.append((entry, modifiedAt))
            }
        }

        let allowedOlder = max(0, maxDragStagingFiles - 1)
        if survivors.count > allowedOlder {
            survivors.sort { $0.modifiedAt > $1.modifiedAt }
            for stale in survivors.dropFirst(allowedOlder) {
                try? fm.removeItem(at: stale.url)
            }
        }
    }

    private static func filenameStem(for date: Date) -> String {
        "SoftLive Shot \(date.formatted(filenameDateFormat))"
    }

    @MainActor
    static func copyToPasteboard(_ image: CGImage, scaleFactor: CGFloat) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()

        let scale = max(scaleFactor, 1)
        let logicalSize = NSSize(
            width: CGFloat(image.width) / scale,
            height: CGFloat(image.height) / scale
        )
        let nsImage = NSImage(cgImage: image, size: logicalSize)

        let item = NSPasteboardItem()
        if let pngData = encode(image, format: .png, scaleFactor: scale) {
            item.setData(pngData, forType: .png)
        }
        if let tiffData = nsImage.tiffRepresentation {
            item.setData(tiffData, forType: .tiff)
        }
        pasteboard.writeObjects([item])
    }

    @MainActor
    static func copyTextToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    // MARK: - Annotation Compositing

    private static func applyAnnotations(
        _ annotations: [ShotAnnotation],
        onto baseImage: CGImage,
        scaleFactor: CGFloat
    ) -> CGImage {
        let width = baseImage.width
        let height = baseImage.height
        let colorSpace = baseImage.colorSpace ?? sRGB
        guard width > 0, height > 0,
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return baseImage }

        let canvasBounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(baseImage, in: canvasBounds)

        // Collect spotlight cutouts in top-left pixel coordinates; drawn as one even-odd veil below.
        let spotlightRects: [(CGRect, CGFloat)] = annotations.compactMap { item in
            if case .spotlight(let rect, let dimAlpha) = item.kind {
                return (rect, dimAlpha)
            }
            return nil
        }

        // First render pixel-effect annotations (mosaic & blur) from a cropped padded patch instead of full-bitmap copies.
        var appliedEffectRects: [CGRect] = []
        for annotation in annotations {
            switch annotation.kind {
            case .mosaic(let rect, let blockSize):
                let scaledBlock = max(4, blockSize * scaleFactor)
                if let applied = drawFilteredPatch(
                    baseImage: baseImage,
                    topLeftRect: rect,
                    padding: ceil(scaledBlock * 2),
                    canvasBounds: canvasBounds,
                    appliedEffectRects: appliedEffectRects,
                    into: context,
                    filterName: "CIPixellate",
                    parameters: { paddedTopLeft in
                        let paddedQuartzMinY = CGFloat(height) - paddedTopLeft.maxY
                        return [
                            kCIInputScaleKey: scaledBlock,
                            kCIInputCenterKey: CIVector(x: -paddedTopLeft.minX, y: -paddedQuartzMinY),
                        ]
                    }
                ) {
                    appliedEffectRects.append(applied)
                }
            case .blur(let rect, let radius):
                let scaledRadius = max(2, radius * scaleFactor)
                if let applied = drawFilteredPatch(
                    baseImage: baseImage,
                    topLeftRect: rect,
                    padding: ceil(scaledRadius * 3),
                    canvasBounds: canvasBounds,
                    appliedEffectRects: appliedEffectRects,
                    into: context,
                    filterName: "CIGaussianBlur",
                    parameters: { _ in [kCIInputRadiusKey: scaledRadius] }
                ) {
                    appliedEffectRects.append(applied)
                }
            default:
                break
            }
        }

        // Apply spotlight veil after pixel effects, before crisp vector callouts.
        drawSpotlightVeil(
            topLeftRects: spotlightRects,
            imageHeight: CGFloat(height),
            canvasBounds: canvasBounds,
            scaleFactor: scaleFactor,
            in: context
        )

        // Draw crisp vector shapes, arrows, steps, and text in user order.
        for annotation in annotations {
            drawVectorAnnotation(
                annotation,
                imageHeight: CGFloat(height),
                scaleFactor: scaleFactor,
                in: context
            )
        }

        return context.makeImage() ?? baseImage
    }

    /// Draws a unified dim spotlight veil over `canvasBounds` (Quartz bottom-left pixels) with rounded cut-outs
    /// for `topLeftRects` (top-left pixel coordinates relative to `imageHeight`).
    static func drawSpotlightVeil(
        topLeftRects: [(CGRect, CGFloat)],
        imageHeight: CGFloat,
        canvasBounds: CGRect,
        scaleFactor: CGFloat,
        in context: CGContext
    ) {
        guard !topLeftRects.isEmpty else { return }
        let scale = max(scaleFactor, 1)
        let quartzRects: [(CGRect, CGFloat)] = topLeftRects.compactMap { rect, alpha in
            let qRect = quartzRect(fromTopLeft: rect, imageHeight: imageHeight)
            guard qRect.width >= 2, qRect.height >= 2 else { return nil }
            return (qRect, alpha)
        }
        guard !quartzRects.isEmpty else { return }

        let maxAlpha = quartzRects.map(\.1).max() ?? 0.56
        let corner = min(10 * scale, 24)

        context.saveGState()
        let maskPath = CGMutablePath()
        maskPath.addRect(canvasBounds)
        for (qRect, _) in quartzRects {
            let r = min(corner, min(qRect.width, qRect.height) / 2)
            maskPath.addRoundedRect(in: qRect, cornerWidth: r, cornerHeight: r)
        }
        context.addPath(maskPath)
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: maxAlpha))
        context.fillPath(using: .evenOdd)

        context.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.72))
        context.setLineWidth(1.5 * scale)
        for (qRect, _) in quartzRects {
            let r = min(corner, min(qRect.width, qRect.height) / 2)
            context.addPath(CGPath(roundedRect: qRect, cornerWidth: r, cornerHeight: r, transform: nil))
            context.strokePath()
        }
        context.restoreGState()
    }

    /// Draws a single vector/callout annotation (`.rectangle`, `.ellipse`, `.line`, `.arrow`, `.freehand`, `.step`, `.text`)
    /// in Quartz bottom-left pixel coordinates derived from top-left pixel coordinates with `imageHeight`.
    /// Callers rendering live previews on screen can configure a CTM mapping pixel space onto their view rect and reuse this 1:1.
    static func drawVectorAnnotation(
        _ annotation: ShotAnnotation,
        imageHeight: CGFloat,
        scaleFactor: CGFloat,
        in context: CGContext
    ) {
        let scale = max(scaleFactor, 1)
        switch annotation.kind {
        case .rectangle(let rect, let color, let lineWidth):
            let qRect = quartzRect(fromTopLeft: rect, imageHeight: imageHeight)
            guard qRect.width >= 1, qRect.height >= 1 else { return }
            context.saveGState()
            let stroke = max(1, lineWidth * scale)
            let radius = min(4 * scale, min(qRect.width, qRect.height) / 4)
            let path = CGPath(roundedRect: qRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            context.addPath(path)
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(stroke)
            context.setLineJoin(.round)
            context.strokePath()
            context.restoreGState()

        case .ellipse(let rect, let color, let lineWidth):
            let qRect = quartzRect(fromTopLeft: rect, imageHeight: imageHeight)
            guard qRect.width >= 1, qRect.height >= 1 else { return }
            context.saveGState()
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(max(1, lineWidth * scale))
            context.strokeEllipse(in: qRect)
            context.restoreGState()

        case .line(let start, let end, let color, let lineWidth):
            let qStart = quartzPoint(fromTopLeft: start, imageHeight: imageHeight)
            let qEnd = quartzPoint(fromTopLeft: end, imageHeight: imageHeight)
            context.saveGState()
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(max(1, lineWidth * scale))
            context.setLineCap(.round)
            context.move(to: qStart)
            context.addLine(to: qEnd)
            context.strokePath()
            context.restoreGState()

        case .arrow(let start, let end, let color, let lineWidth):
            let qStart = quartzPoint(fromTopLeft: start, imageHeight: imageHeight)
            let qEnd = quartzPoint(fromTopLeft: end, imageHeight: imageHeight)
            drawArrow(from: qStart, to: qEnd, color: color, lineWidth: max(1, lineWidth * scale), in: context)

        case .freehand(let points, let color, let lineWidth):
            guard points.count >= 2 else { return }
            context.saveGState()
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(max(1, lineWidth * scale))
            context.setLineCap(.round)
            context.setLineJoin(.round)
            let first = quartzPoint(fromTopLeft: points[0], imageHeight: imageHeight)
            context.move(to: first)
            for pt in points.dropFirst() {
                context.addLine(to: quartzPoint(fromTopLeft: pt, imageHeight: imageHeight))
            }
            context.strokePath()
            context.restoreGState()

        case .step(let center, let number, let color, let radius):
            let qCenter = quartzPoint(fromTopLeft: center, imageHeight: imageHeight)
            drawStepBadge(
                at: qCenter,
                number: number,
                color: color,
                radius: max(10, radius * scale),
                scaleFactor: scale,
                in: context
            )

        case .text(let origin, let text, let color, let fontSize):
            guard !text.isEmpty else { return }
            let qOrigin = quartzPoint(fromTopLeft: origin, imageHeight: imageHeight)
            drawTextLabel(
                text,
                topLeftQuartzOrigin: qOrigin,
                color: color,
                fontSize: max(12, fontSize * scale),
                scaleFactor: scale,
                in: context
            )

        case .mosaic, .blur, .spotlight:
            break
        }
    }

    private static func drawFilteredPatch(
        baseImage: CGImage,
        topLeftRect: CGRect,
        padding: CGFloat,
        canvasBounds: CGRect,
        appliedEffectRects: [CGRect],
        into context: CGContext,
        filterName: String,
        parameters: (CGRect) -> [String: Any]
    ) -> CGRect? {
        let clippedTopLeft = ShotCoordinateMath.clampedRect(topLeftRect.standardized.integral, within: canvasBounds)
        guard clippedTopLeft.width >= 2, clippedTopLeft.height >= 2,
              let filter = CIFilter(name: filterName)
        else { return nil }

        let paddedTopLeft = ShotCoordinateMath.clampedRect(
            clippedTopLeft.insetBy(dx: -padding, dy: -padding).integral,
            within: canvasBounds
        )
        let overlapsPriorEffect = appliedEffectRects.contains { $0.intersects(paddedTopLeft) }
        guard let sourceImage = overlapsPriorEffect ? context.makeImage() : baseImage,
              let patchSource = sourceImage.cropping(to: paddedTopLeft)
        else { return nil }

        let input = CIImage(cgImage: patchSource).clampedToExtent()
        filter.setValue(input, forKey: kCIInputImageKey)
        for (key, value) in parameters(paddedTopLeft) {
            filter.setValue(value, forKey: key)
        }

        // Convert `clippedTopLeft` into `patchSource`'s bottom-left Quartz coordinate space.
        let localQuartzRect = CGRect(
            x: clippedTopLeft.minX - paddedTopLeft.minX,
            y: paddedTopLeft.maxY - clippedTopLeft.maxY,
            width: clippedTopLeft.width,
            height: clippedTopLeft.height
        )
        guard let output = filter.outputImage?.cropped(to: localQuartzRect),
              let patch = ciContext.createCGImage(output, from: localQuartzRect)
        else { return nil }

        let destQuartzRect = quartzRect(fromTopLeft: clippedTopLeft, imageHeight: canvasBounds.height)
        context.saveGState()
        context.clip(to: destQuartzRect)
        context.draw(patch, in: destQuartzRect)
        context.restoreGState()
        return clippedTopLeft
    }

    private static func drawArrow(
        from start: CGPoint,
        to end: CGPoint,
        color: ShotColor,
        lineWidth: CGFloat,
        in context: CGContext
    ) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length >= 2 else { return }

        let angle = atan2(dy, dx)
        let headLength = min(length * 0.48, max(14, lineWidth * 4.2))
        let headAngle: CGFloat = .pi / 6.5

        let shaftEnd = CGPoint(
            x: end.x - cos(angle) * (headLength * 0.68),
            y: end.y - sin(angle) * (headLength * 0.68)
        )
        let wing1 = CGPoint(
            x: end.x - cos(angle - headAngle) * headLength,
            y: end.y - sin(angle - headAngle) * headLength
        )
        let wing2 = CGPoint(
            x: end.x - cos(angle + headAngle) * headLength,
            y: end.y - sin(angle + headAngle) * headLength
        )

        context.saveGState()
        context.setStrokeColor(color.cgColor)
        context.setFillColor(color.cgColor)
        context.setLineWidth(lineWidth)
        context.setLineCap(.round)
        context.move(to: start)
        context.addLine(to: shaftEnd)
        context.strokePath()

        let head = CGMutablePath()
        head.move(to: end)
        head.addLine(to: wing1)
        head.addLine(to: wing2)
        head.closeSubpath()
        context.addPath(head)
        context.fillPath()
        context.restoreGState()
    }

    private static func drawStepBadge(
        at center: CGPoint,
        number: Int,
        color: ShotColor,
        radius: CGFloat,
        scaleFactor: CGFloat,
        in context: CGContext
    ) {
        let circleRect = CGRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2,
            height: radius * 2
        )

        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: -1.5 * scaleFactor),
            blur: 4 * scaleFactor,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.32)
        )
        context.setFillColor(color.cgColor)
        context.fillEllipse(in: circleRect)
        context.restoreGState()

        context.saveGState()
        context.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.92))
        context.setLineWidth(max(1.5, 1.5 * scaleFactor))
        context.strokeEllipse(in: circleRect.insetBy(dx: 0.75 * scaleFactor, dy: 0.75 * scaleFactor))

        let label = "\(number)"
        let fontSize = radius * (label.count > 1 ? 1.0 : 1.18)
        let font = CTFontCreateWithName("SFProDisplay-Bold" as CFString, fontSize, nil)
        let textColor: CGColor = color.luminance > 0.72
            ? CGColor(srgbRed: 0.10, green: 0.11, blue: 0.14, alpha: 1)
            : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
        ]
        let attr = NSAttributedString(string: label, attributes: attributes)
        let line = CTLineCreateWithAttributedString(attr)
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        let drawX = center.x - bounds.width / 2 - bounds.origin.x
        let drawY = center.y - bounds.height / 2 - bounds.origin.y
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: drawX, y: drawY)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private static func drawTextLabel(
        _ text: String,
        topLeftQuartzOrigin: CGPoint,
        color: ShotColor,
        fontSize: CGFloat,
        scaleFactor: CGFloat,
        in context: CGContext
    ) {
        let font = CTFontCreateWithName("SFProText-Semibold" as CFString, fontSize, nil)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let lineSpacing = fontSize * 1.28

        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: -1 * scaleFactor),
            blur: 3 * scaleFactor,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: color.luminance > 0.5 ? 0.55 : 0.25)
        )
        context.textMatrix = .identity

        for (index, segment) in lines.enumerated() {
            let attr = NSAttributedString(
                string: segment,
                attributes: [
                    .font: font,
                    .foregroundColor: color.cgColor,
                ]
            )
            let ctLine = CTLineCreateWithAttributedString(attr)
            let baselineY = topLeftQuartzOrigin.y - fontSize - CGFloat(index) * lineSpacing
            context.textPosition = CGPoint(x: topLeftQuartzOrigin.x, y: baselineY)
            CTLineDraw(ctLine, context)
        }
        context.restoreGState()
    }

    // MARK: - Beautify Backdrop

    private static func applyBeautify(
        _ config: ShotBeautifyConfig,
        onto image: CGImage,
        scaleFactor: CGFloat
    ) -> CGImage {
        let paddingPt = max(0, config.padding)
        let paddingPx = (paddingPt * scaleFactor).rounded()
        let cornerRadiusPx = max(0, config.cornerRadius * scaleFactor)
        let shadowPt = max(0, config.shadowRadius)

        let outWidth = image.width + Int(paddingPx * 2)
        let outHeight = image.height + Int(paddingPx * 2)
        guard outWidth > 0, outHeight > 0,
              let context = CGContext(
                  data: nil,
                  width: outWidth,
                  height: outHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: sRGB,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return image }

        let canvasRect = CGRect(x: 0, y: 0, width: outWidth, height: outHeight)
        drawBackdrop(preset: config.preset, in: canvasRect, colorSpace: sRGB, context: context)

        let imageRect = CGRect(
            x: paddingPx,
            y: paddingPx,
            width: CGFloat(image.width),
            height: CGFloat(image.height)
        )
        let clampedCorner = min(cornerRadiusPx, min(imageRect.width, imageRect.height) / 2)
        let clipPath: CGPath? = clampedCorner > 0
            ? CGPath(roundedRect: imageRect, cornerWidth: clampedCorner, cornerHeight: clampedCorner, transform: nil)
            : nil

        let drawClippedImage: () -> Void = {
            context.saveGState()
            if let clipPath {
                context.addPath(clipPath)
                context.clip()
            }
            context.draw(image, in: imageRect)
            context.restoreGState()
        }

        let isOpaque = hasOpaqueOuterCorners(image)

        if shadowPt > 0, paddingPx > 0 {
            // Layer 1: Soft ambient shadow clamped to available padding so blur never clips harshly at canvas edges.
            let ambientBlur = min(shadowPt * scaleFactor, paddingPx * 0.85)
            let ambientOffsetY = -min(shadowPt * 0.36, paddingPt * 0.25) * scaleFactor
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: ambientOffsetY),
                blur: ambientBlur,
                color: CGColor(srgbRed: 0.03, green: 0.05, blue: 0.10, alpha: 0.22)
            )
            if isOpaque {
                // Cast ambient shadow from an inset silhouette path to avoid a second full-bitmap overdraw and AA fringe.
                let inset = min(0.5, min(imageRect.width, imageRect.height) / 4)
                let shadowRect = imageRect.insetBy(dx: inset, dy: inset)
                let shadowCorner = max(0, clampedCorner - inset)
                context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
                if shadowCorner > 0 {
                    context.addPath(
                        CGPath(roundedRect: shadowRect, cornerWidth: shadowCorner, cornerHeight: shadowCorner, transform: nil)
                    )
                    context.fillPath()
                } else {
                    context.fill(shadowRect)
                }
            } else {
                context.beginTransparencyLayer(auxiliaryInfo: nil)
                drawClippedImage()
                context.endTransparencyLayer()
            }
            context.restoreGState()

            // Layer 2: Crisp grounding contact shadow + single final clipped image draw.
            let contactBlur = min(6 * scaleFactor, min(ambientBlur, paddingPx * 0.5))
            let contactOffsetY = -min(2 * scaleFactor, paddingPx * 0.15)
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: contactOffsetY),
                blur: contactBlur,
                color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.14)
            )
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            drawClippedImage()
            context.endTransparencyLayer()
            context.restoreGState()
        } else {
            drawClippedImage()
        }

        // Dual hairline only for opaque rectangular crops; skip on transparent-corner window captures.
        if isOpaque {
            func strokeHairline(inset: CGFloat, width: CGFloat, white: CGFloat, alpha: CGFloat) {
                let rect = imageRect.insetBy(dx: inset, dy: inset)
                let corner = clampedCorner > 0 ? max(0, clampedCorner - inset) : 0
                let path = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
                context.saveGState()
                context.addPath(path)
                context.setStrokeColor(CGColor(srgbRed: white, green: white, blue: white, alpha: alpha))
                context.setLineWidth(width)
                context.strokePath()
                context.restoreGState()
            }

            let outerWidth = max(1, 0.5 * scaleFactor)
            strokeHairline(inset: -outerWidth / 2, width: outerWidth, white: 0, alpha: 0.09)

            let innerWidth = max(1, 0.75 * scaleFactor)
            strokeHairline(inset: innerWidth / 2, width: innerWidth, white: 1, alpha: 0.34)
        }

        return context.makeImage() ?? image
    }

    private static func hasOpaqueOuterCorners(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return true
        default:
            break
        }
        let maxX = image.width - 1
        let maxY = image.height - 1
        guard maxX >= 0, maxY >= 0 else { return false }
        let corners = [(0, 0), (maxX, 0), (0, maxY), (maxX, maxY)]
        return corners.allSatisfy { x, y in
            (ShotCoordinateMath.samplePixelColor(from: image, x: x, y: y)?.alpha ?? 0) >= 0.99
        }
    }

    private static func drawBackdrop(
        preset: ShotBackdropPreset,
        in rect: CGRect,
        colorSpace: CGColorSpace,
        context: CGContext
    ) {
        let stops = preset.gradientStops
        guard !stops.isEmpty else { return }

        context.saveGState()
        context.clip(to: rect)
        defer { context.restoreGState() }

        if stops.count == 1 {
            context.setFillColor(stops[0].cgColor)
            context.fill(rect)
            return
        }

        let colors = stops.map(\.cgColor) as CFArray
        let locations: [CGFloat] = stops.indices.map { index in
            CGFloat(index) / CGFloat(max(1, stops.count - 1))
        }
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: locations) {
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: rect.minX, y: rect.maxY),
                end: CGPoint(x: rect.maxX, y: rect.minY),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }

        // Add a soft ambient Frost highlight orb in the upper-left corner for depth.
        let glowColors = [
            CGColor(srgbRed: 1, green: 1, blue: 1, alpha: preset == .frost ? 0.32 : 0.16),
            CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0),
        ] as CFArray
        if let radial = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0, 1]) {
            let center = CGPoint(x: rect.minX + rect.width * 0.22, y: rect.maxY - rect.height * 0.18)
            context.drawRadialGradient(
                radial,
                startCenter: center,
                startRadius: 0,
                endCenter: center,
                endRadius: max(rect.width, rect.height) * 0.62,
                options: []
            )
        }
    }

    // MARK: - Top-Left Pixel <-> Quartz Bottom-Left Conversions

    private static func quartzPoint(fromTopLeft point: CGPoint, imageHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: imageHeight - point.y)
    }

    private static func quartzRect(fromTopLeft rect: CGRect, imageHeight: CGFloat) -> CGRect {
        let normalized = rect.standardized
        return CGRect(
            x: normalized.minX,
            y: imageHeight - normalized.maxY,
            width: normalized.width,
            height: normalized.height
        )
    }
}
