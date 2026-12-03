import AppKit
import CoreText

/// CoreText measurement, centered glyph outlines, glow bitmap rendering, and shared word row layout.
enum StageTextRenderer {
    private struct MeasuredLine {
        let ctLine: CTLine
        let width: CGFloat
        let ascent: CGFloat
        let descent: CGFloat
    }

    struct WordLayoutBox {
        let width: CGFloat
        let margin: CGFloat
    }

    struct WordRowsLayout {
        let rows: [Range<Int>]
        let topY: CGFloat
        let sideInset: CGFloat
        let minRowY: CGFloat
        let maxRowY: CGFloat
    }

    private static func makeMeasuredLine(_ text: String, font: NSFont, color: NSColor? = nil) -> MeasuredLine {
        var attributes: [NSAttributedString.Key: Any] = [.font: font]
        if let color {
            attributes[.foregroundColor] = color
        }
        let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading))
        return MeasuredLine(ctLine: ctLine, width: width, ascent: ascent, descent: descent)
    }

    static func layoutWordRows(
        boxes: [WordLayoutBox],
        canvasSize: CGSize,
        maxRowWidthRatio: CGFloat,
        rowSpacing: CGFloat,
        biasY: CGFloat = 0
    ) -> WordRowsLayout {
        let maxRowWidth = canvasSize.width * maxRowWidthRatio
        var rows: [Range<Int>] = []
        var rowStart = 0
        var runningW: CGFloat = 0
        for i in boxes.indices {
            let itemW = boxes[i].width + boxes[i].margin
            if i > rowStart && runningW + itemW > maxRowWidth {
                rows.append(rowStart..<i)
                rowStart = i
                runningW = itemW
            } else {
                runningW += itemW
            }
        }
        if rowStart < boxes.count {
            rows.append(rowStart..<boxes.count)
        }

        let totalH = CGFloat(rows.count) * rowSpacing
        let sideInset = max(48, canvasSize.width * 0.08)
        let minRowY: CGFloat = 148
        let maxRowY = max(minRowY, canvasSize.height - 78)
        let rawTopY = floor((canvasSize.height - totalH) / 2 + totalH - rowSpacing / 2 + biasY + 20)
        let spanY = CGFloat(max(0, rows.count - 1)) * rowSpacing
        let topY = min(maxRowY, max(minRowY + min(spanY, maxRowY - minRowY), rawTopY))
        return WordRowsLayout(rows: rows, topY: topY, sideInset: sideInset, minRowY: minRowY, maxRowY: maxRowY)
    }

    static func initialRowCursorX(
        rowRange: Range<Int>,
        boxes: [WordLayoutBox],
        canvasWidth: CGFloat,
        sideInset: CGFloat,
        horizontalOffset: CGFloat
    ) -> CGFloat {
        var rowW: CGFloat = 0
        for idx in rowRange {
            rowW += boxes[idx].width + (idx + 1 < rowRange.upperBound ? boxes[idx].margin : 0)
        }
        let maxCursorX = max(sideInset, canvasWidth - sideInset - rowW)
        return min(maxCursorX, max(sideInset, floor((canvasWidth - rowW) / 2 + horizontalOffset)))
    }

    static func clampedWordCenter(
        cursorX: CGFloat,
        rowY: CGFloat,
        wordWidth: CGFloat,
        dx: CGFloat,
        dy: CGFloat,
        canvasWidth: CGFloat,
        layout: WordRowsLayout
    ) -> CGPoint {
        let halfW = wordWidth / 2
        let minCX = layout.sideInset + halfW
        let maxCX = max(minCX, canvasWidth - layout.sideInset - halfW)
        return CGPoint(
            x: min(maxCX, max(minCX, cursorX + halfW + dx)),
            y: min(layout.maxRowY, max(layout.minRowY, rowY + dy))
        )
    }

    /// Extracts the combined CoreText vector `CGPath` for a word's glyphs centered in `boxSize`.
    static func glyphPath(for text: String, font: NSFont, in boxSize: CGSize) -> CGPath {
        let combined = CGMutablePath()
        let measured = makeMeasuredLine(text, font: font)
        let originX = floor((boxSize.width - measured.width) / 2)
        let baselineY = floor((boxSize.height - (measured.ascent + measured.descent)) / 2 + measured.descent)

        let runs = CTLineGetGlyphRuns(measured.ctLine) as? [CTRun] ?? []
        for run in runs {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            let attrs = CTRunGetAttributes(run) as NSDictionary
            let runFont = (attrs[kCTFontAttributeName] as? NSFont as CTFont?) ?? (font as CTFont)
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRangeMake(0, count), &glyphs)
            CTRunGetPositions(run, CFRangeMake(0, count), &positions)
            for i in 0..<count {
                if let gp = CTFontCreatePathForGlyph(runFont, glyphs[i], nil) {
                    let transform = CGAffineTransform(translationX: originX + positions[i].x, y: baselineY + positions[i].y)
                    combined.addPath(gp, transform: transform)
                }
            }
        }
        return combined
    }

    static func measureWord(_ text: String, font: NSFont) -> CGSize {
        let measured = makeMeasuredLine(text, font: font)
        return CGSize(width: max(4, ceil(measured.width)), height: max(4, ceil(measured.ascent + measured.descent)))
    }

    static func rasterizeWord(
        _ text: String,
        font: NSFont,
        size: CGSize,
        scale: CGFloat,
        color: NSColor,
        glowColor: NSColor,
        glowBlur: CGFloat
    ) -> CGImage? {
        let pixelW = max(1, Int(ceil(size.width * scale)))
        let pixelH = max(1, Int(ceil(size.height * scale)))
        guard let ctx = CGContext(
            data: nil,
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        ctx.scaleBy(x: scale, y: scale)
        let measured = makeMeasuredLine(text, font: font, color: color)
        let textScale = measured.width > 0 ? min(1, max(0.5, (size.width - 16) / measured.width)) : 1
        let drawW = measured.width * textScale
        let originX = floor((size.width - drawW) / 2)
        let baselineY = floor((size.height - (measured.ascent + measured.descent) * textScale) / 2 + measured.descent * textScale)

        ctx.translateBy(x: originX, y: baselineY)
        ctx.scaleBy(x: textScale, y: textScale)
        if glowBlur > 0 {
            ctx.setShadow(offset: .zero, blur: glowBlur, color: glowColor.cgColor)
        }
        ctx.textPosition = .zero
        CTLineDraw(measured.ctLine, ctx)
        return ctx.makeImage()
    }
}
