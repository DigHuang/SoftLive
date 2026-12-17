import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pure offscreen compositing, beautify backdrop, Retina-aware export, and clipboard helpers for Shot.
nonisolated enum ShotRenderer {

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
        date: Date = .now
    ) throws -> URL {
        guard let encoded = encode(image, format: format, scaleFactor: scaleFactor) else {
            throw ShotCaptureError.captureFailed
        }

        try ShotFileStorage.ensureDirectory(directory)
        let candidate = ShotFileStorage.uniqueSaveURL(
            prefix: "SoftLive Shot",
            fileExtension: format.fileExtension,
            in: directory,
            date: date
        )
        try encoded.write(to: candidate, options: .atomic)
        return candidate
    }

    /// Writes a drag-and-drop staging file in the user's temporary directory.
    static func writeDragStagingFile(
        _ image: CGImage,
        format: ShotImageFormat,
        scaleFactor: CGFloat,
        id: UUID,
        date: Date = .now
    ) -> URL? {
        guard let encoded = encode(image, format: format, scaleFactor: scaleFactor) else {
            return nil
        }
        let stagingDir = FileManager.default.temporaryDirectory
            .appending(path: "SoftLiveShots", directoryHint: .isDirectory)
        try? ShotFileStorage.ensureDirectory(stagingDir)
        let shortID = id.uuidString.prefix(6)
        let stem = ShotFileStorage.filenameStem(prefix: "SoftLive Shot", date: date)
        let url = stagingDir.appending(path: "\(stem)-\(shortID).\(format.fileExtension)")
        do {
            try encoded.write(to: url, options: .atomic)
            ShotFileStorage.pruneDirectory(stagingDir, keeping: [url])
            return url
        } catch {
            return nil
        }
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
        let colorSpace = baseImage.colorSpace ?? ShotCoordinateMath.sRGB
        guard let context = ShotCoordinateMath.makeRGBAContext(
            width: width,
            height: height,
            colorSpace: colorSpace
        ) else { return baseImage }

        let canvasBounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(baseImage, in: canvasBounds)

        // Collect spotlight cutouts in top-left pixel coordinates; drawn as one even-odd veil below.
        let spotlightRects: [(CGRect, CGFloat)] = annotations.compactMap { item in
            if case .spotlight(let rect, let dimAlpha) = item.kind {
                return (rect, dimAlpha)
            }
            return nil
        }

        // Collect every redaction region up front so border sampling for secure mosaic
        // never reads a single pixel inside any redacted area (even overlapping ones).
        let excludedRedactionRects: [CGRect] = annotations.compactMap { annotation in
            switch annotation.kind {
            case .mosaic(let rect, _, _), .redact(let rect, _):
                let clipped = ShotCoordinateMath.clampedRect(rect.standardized.integral, within: canvasBounds)
                return (clipped.width >= 1 && clipped.height >= 1) ? clipped : nil
            default:
                return nil
            }
        }

        // First render irreversible redactions (zero-leak pseudo-mosaic & solid opaque redact).
        for annotation in annotations {
            switch annotation.kind {
            case .mosaic(let rect, let blockSize, let seed):
                drawSecureMosaic(
                    topLeftRect: rect,
                    blockSize: blockSize,
                    seed: seed,
                    baseImage: baseImage,
                    canvasBounds: canvasBounds,
                    excludedRects: excludedRedactionRects,
                    scaleFactor: scaleFactor,
                    in: context
                )
            case .redact(let rect, let color):
                drawSolidRedact(
                    topLeftRect: rect,
                    color: color,
                    imageHeight: CGFloat(height),
                    canvasBounds: canvasBounds,
                    in: context
                )
            default:
                break
            }
        }

        // Apply spotlight veil after redactions, before crisp vector callouts.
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

        case .mosaic, .redact, .spotlight:
            break
        }
    }

    /// Draws an unconditionally opaque, pixel-aligned solid redaction block with zero antialiasing bleed.
    static func drawSolidRedact(
        topLeftRect: CGRect,
        color: ShotColor,
        imageHeight: CGFloat,
        canvasBounds: CGRect,
        in context: CGContext
    ) {
        let clippedTopLeft = ShotCoordinateMath.clampedRect(topLeftRect.standardized.integral, within: canvasBounds)
        guard clippedTopLeft.width >= 2, clippedTopLeft.height >= 2 else { return }

        let destQuartzRect = quartzRect(fromTopLeft: clippedTopLeft, imageHeight: imageHeight)
        context.saveGState()
        context.setShouldAntialias(false)
        context.setFillColor(CGColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: 1.0))
        context.fill(destQuartzRect)
        context.restoreGState()
    }

    // MARK: - Zero-Leak Pseudo-Mosaic

    private struct RGBSample {
        let r: UInt8
        let g: UInt8
        let b: UInt8
    }

    private struct WeightedColor {
        let color: ShotColor
        let cumulativeWeight: Double
    }

    /// Synthesizes an irreversible pseudo-mosaic over `topLeftRect` with strictly zero dependence on
    /// pixels inside `topLeftRect` or any rect in `excludedRects`. Colors are derived solely from
    /// unredacted exterior border pixels and the annotation's random `seed`.
    private static func drawSecureMosaic(
        topLeftRect: CGRect,
        blockSize: CGFloat,
        seed: UInt64,
        baseImage: CGImage,
        canvasBounds: CGRect,
        excludedRects: [CGRect],
        scaleFactor: CGFloat,
        in context: CGContext
    ) {
        let clippedTopLeft = ShotCoordinateMath.clampedRect(topLeftRect.standardized.integral, within: canvasBounds)
        guard clippedTopLeft.width >= 2, clippedTopLeft.height >= 2 else { return }

        let ringDepth = max(2, Int((2 * max(scaleFactor, 1)).rounded()))
        let borderSamples = sampleExteriorBorderPixels(
            from: baseImage,
            around: clippedTopLeft,
            excluding: excludedRects,
            ringDepth: ringDepth
        )
        let palette = extractBorderPalette(from: borderSamples)

        let tilePx = max(4, Int((blockSize * max(scaleFactor, 1)).rounded()))
        let cols = max(1, Int(ceil(clippedTopLeft.width / CGFloat(tilePx))))
        let rows = max(1, Int(ceil(clippedTopLeft.height / CGFloat(tilePx))))

        guard let tileGrid = makePseudoMosaicGridImage(
            cols: cols,
            rows: rows,
            seed: seed,
            palette: palette
        ) else { return }

        let destQuartzRect = quartzRect(fromTopLeft: clippedTopLeft, imageHeight: canvasBounds.height)
        let targetGridRect = CGRect(
            x: destQuartzRect.minX,
            y: destQuartzRect.maxY - CGFloat(rows * tilePx),
            width: CGFloat(cols * tilePx),
            height: CGFloat(rows * tilePx)
        )

        context.saveGState()
        context.clip(to: destQuartzRect)
        context.setShouldAntialias(false)
        context.interpolationQuality = .none
        context.draw(tileGrid, in: targetGridRect)
        context.restoreGState()
    }

    /// Samples up to ~256 pixels per cardinal exterior strip strictly outside `rect` and `excludedRects`.
    private static func sampleExteriorBorderPixels(
        from image: CGImage,
        around rect: CGRect,
        excluding excludedRects: [CGRect],
        ringDepth: Int
    ) -> [RGBSample] {
        let imgW = image.width
        let imgH = image.height
        let minX = Int(rect.minX)
        let maxX = Int(rect.maxX)
        let minY = Int(rect.minY)
        let maxY = Int(rect.maxY)

        let excludedBounds: [(minX: Int, minY: Int, maxX: Int, maxY: Int)] = excludedRects.map {
            (Int($0.minX), Int($0.minY), Int($0.maxX), Int($0.maxY))
        }

        let topMinY = max(0, minY - ringDepth)
        let bottomMaxY = min(imgH, maxY + ringDepth)
        let leftMinX = max(0, minX - ringDepth)
        let rightMaxX = min(imgW, maxX + ringDepth)

        let strips: [CGRect] = [
            CGRect(x: minX, y: topMinY, width: maxX - minX, height: minY - topMinY),
            CGRect(x: minX, y: maxY, width: maxX - minX, height: bottomMaxY - maxY),
            CGRect(x: leftMinX, y: minY, width: minX - leftMinX, height: maxY - minY),
            CGRect(x: maxX, y: minY, width: rightMaxX - maxX, height: maxY - minY),
        ]

        var samples: [RGBSample] = []
        samples.reserveCapacity(256)

        for strip in strips {
            let stripW = Int(strip.width)
            let stripH = Int(strip.height)
            guard stripW > 0, stripH > 0, let cropped = image.cropping(to: strip) else { continue }

            var bytes = [UInt8](repeating: 0, count: stripW * stripH * 4)
            let bytesPerRow = stripW * 4
            let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            guard let stripContext = CGContext(
                data: &bytes,
                width: stripW,
                height: stripH,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: ShotCoordinateMath.sRGB,
                bitmapInfo: bitmapInfo
            ) else { continue }

            stripContext.draw(cropped, in: CGRect(x: 0, y: 0, width: stripW, height: stripH))

            let stripMinX = Int(strip.minX)
            let stripMinY = Int(strip.minY)
            let strideX = stripW >= stripH ? max(1, stripW / 64) : max(1, stripW / 4)
            let strideY = stripH > stripW ? max(1, stripH / 64) : max(1, stripH / 4)

            var ly = 0
            while ly < stripH {
                let globalY = stripMinY + ly
                let rowOffset = ly * bytesPerRow
                var lx = 0
                while lx < stripW {
                    let globalX = stripMinX + lx
                    let isExcluded = excludedBounds.contains { box in
                        globalX >= box.minX && globalX < box.maxX && globalY >= box.minY && globalY < box.maxY
                    }
                    if !isExcluded {
                        let idx = rowOffset + lx * 4
                        let alpha = Int(bytes[idx + 3])
                        if alpha >= 51 {
                            let r = UInt8(min(255, Int(bytes[idx]) * 255 / alpha))
                            let g = UInt8(min(255, Int(bytes[idx + 1]) * 255 / alpha))
                            let b = UInt8(min(255, Int(bytes[idx + 2]) * 255 / alpha))
                            samples.append(RGBSample(r: r, g: g, b: b))
                        }
                    }
                    lx += strideX
                }
                ly += strideY
            }
        }
        return samples
    }

    /// Builds a 1–3 color weighted background palette from exterior border samples using a 4-bit quantized
    /// RGB histogram mode so stray neighbor text strokes do not muddy the dominant background tone.
    private static func extractBorderPalette(from samples: [RGBSample]) -> [WeightedColor] {
        guard !samples.isEmpty else {
            return [WeightedColor(color: ShotColor(red: 0.54, green: 0.56, blue: 0.60), cumulativeWeight: 1.0)]
        }

        struct Bucket {
            var count = 0
            var sumR = 0
            var sumG = 0
            var sumB = 0
        }

        var buckets: [Int: Bucket] = [:]
        buckets.reserveCapacity(32)
        for sample in samples {
            let key = (Int(sample.r >> 4) << 8) | (Int(sample.g >> 4) << 4) | Int(sample.b >> 4)
            var bucket = buckets[key] ?? Bucket()
            bucket.count += 1
            bucket.sumR += Int(sample.r)
            bucket.sumG += Int(sample.g)
            bucket.sumB += Int(sample.b)
            buckets[key] = bucket
        }

        let sorted = buckets.sorted { lhs, rhs in
            if lhs.value.count != rhs.value.count { return lhs.value.count > rhs.value.count }
            return lhs.key < rhs.key
        }

        let totalCount = Double(samples.count)
        var picked: [(color: ShotColor, count: Int)] = []

        for (_, bucket) in sorted {
            let color = ShotColor(
                red: Double(bucket.sumR) / Double(bucket.count) / 255.0,
                green: Double(bucket.sumG) / Double(bucket.count) / 255.0,
                blue: Double(bucket.sumB) / Double(bucket.count) / 255.0
            )
            if picked.isEmpty {
                picked.append((color, bucket.count))
                continue
            }
            guard picked.count < 3, Double(bucket.count) >= totalCount * 0.14 else { break }
            let isDistinct = picked.allSatisfy { existing in
                let dr = existing.color.red - color.red
                let dg = existing.color.green - color.green
                let db = existing.color.blue - color.blue
                return (dr * dr + dg * dg + db * db) >= 0.08 * 0.08
            }
            if isDistinct {
                picked.append((color, bucket.count))
            }
        }

        let totalPickedWeight = Double(picked.reduce(0) { $0 + $1.count })
        var cumulative = 0.0
        return picked.enumerated().map { index, entry in
            cumulative += Double(entry.count) / max(totalPickedWeight, 1.0)
            return WeightedColor(
                color: entry.color,
                cumulativeWeight: index == picked.count - 1 ? 1.0 : cumulative
            )
        }
    }

    private static func makePseudoMosaicGridImage(
        cols: Int,
        rows: Int,
        seed: UInt64,
        palette: [WeightedColor]
    ) -> CGImage? {
        var bytes = [UInt8](repeating: 255, count: cols * rows * 4)
        for row in 0..<rows {
            let rowOffset = row * cols * 4
            for col in 0..<cols {
                let hash = mosaicTileHash(seed: seed, col: col, row: row)
                let uPick = Double(hash & 0xFFFF) / 65535.0
                let uLuma = Double((hash >> 16) & 0xFFFF) / 65535.0
                let uTone = Double((hash >> 32) & 0xFFFF) / 65535.0
                let uMicro = Double((hash >> 48) & 0xFFFF) / 65535.0

                let baseColor = (palette.first { uPick <= $0.cumulativeWeight } ?? palette[0]).color
                let luma = baseColor.luminance
                let centerShift: Double
                if luma > 0.70 {
                    centerShift = -0.13 * min((luma - 0.70) / 0.25, 1.0)
                } else if luma < 0.30 {
                    centerShift = 0.13 * min((0.30 - luma) / 0.25, 1.0)
                } else {
                    centerShift = 0.0
                }

                let checker: Double = ((col + row) & 1) == 0 ? 1.0 : -1.0
                let delta = centerShift + (uLuma * 2.0 - 1.0) * 0.105 + checker * 0.022
                let warmShift = (uTone * 2.0 - 1.0) * 0.018
                let greenShift = (uMicro * 2.0 - 1.0) * 0.012

                let r = min(max(baseColor.red + delta + warmShift, 0), 1)
                let g = min(max(baseColor.green + delta + greenShift, 0), 1)
                let b = min(max(baseColor.blue + delta - warmShift, 0), 1)

                let idx = rowOffset + col * 4
                bytes[idx] = UInt8((r * 255.0).rounded())
                bytes[idx + 1] = UInt8((g * 255.0).rounded())
                bytes[idx + 2] = UInt8((b * 255.0).rounded())
                bytes[idx + 3] = 255
            }
        }

        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(
            width: cols,
            height: rows,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: cols * 4,
            space: ShotCoordinateMath.sRGB,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private static func mosaicTileHash(seed: UInt64, col: Int, row: Int) -> UInt64 {
        var z = seed
            ^ (UInt64(bitPattern: Int64(col)) &* 0x9E37_79B9_7F4A_7C15)
            ^ (UInt64(bitPattern: Int64(row)) &* 0xBF58_476D_1CE4_E5B9)
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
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
        guard let context = ShotCoordinateMath.makeRGBAContext(width: outWidth, height: outHeight) else {
            return image
        }

        let canvasRect = CGRect(x: 0, y: 0, width: outWidth, height: outHeight)
        drawBackdrop(preset: config.preset, in: canvasRect, colorSpace: ShotCoordinateMath.sRGB, context: context)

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
