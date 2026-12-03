import AppKit

/// Cohesive color palette derived from album artwork for the desktop widget's ambient aura and accent.
struct ArtworkPalette: Equatable {
    let accent: NSColor
    let secondaryGlow: NSColor

    static let fallback = ArtworkPalette(
        accent: NSColor(deviceRed: 0.52, green: 0.82, blue: 1.0, alpha: 1),
        secondaryGlow: NSColor(deviceRed: 0.62, green: 0.28, blue: 0.92, alpha: 0.34)
    )

    private final class PaletteEntry: NSObject {
        let palette: ArtworkPalette
        init(_ palette: ArtworkPalette) { self.palette = palette }
    }

    private static let cache = NSMapTable<NSImage, PaletteEntry>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .strongMemory
    )

    /// Returns a palette for `image`, reusing extracted results while each `NSImage` instance stays alive.
    static func cached(for image: NSImage?) -> ArtworkPalette {
        guard let image else { return .fallback }
        if let entry = cache.object(forKey: image) {
            return entry.palette
        }
        let extracted = extract(from: image)
        if cache.count >= 16 {
            cache.removeAllObjects()
        }
        cache.setObject(PaletteEntry(extracted), forKey: image)
        return extracted
    }

    static func extract(from image: NSImage?) -> ArtworkPalette {
        guard let image,
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return .fallback }

        let sampleSize = 12
        var pixels = [UInt8](repeating: 0, count: sampleSize * sampleSize * 4)
        guard let ctx = CGContext(
            data: &pixels,
            width: sampleSize,
            height: sampleSize,
            bitsPerComponent: 8,
            bytesPerRow: sampleSize * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else { return .fallback }

        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))

        struct Swatch {
            var r: CGFloat
            var g: CGFloat
            var b: CGFloat
            var score: CGFloat
        }

        var swatches: [Swatch] = []
        swatches.reserveCapacity(sampleSize * sampleSize)
        var avgR: CGFloat = 0
        var avgG: CGFloat = 0
        var avgB: CGFloat = 0
        var opaqueCount = 0

        for i in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = CGFloat(pixels[i + 3]) / 255
            guard alpha > 0.05 else { continue }
            let r = min(1, CGFloat(pixels[i]) / 255 / alpha)
            let g = min(1, CGFloat(pixels[i + 1]) / 255 / alpha)
            let b = min(1, CGFloat(pixels[i + 2]) / 255 / alpha)
            opaqueCount += 1
            avgR += r
            avgG += g
            avgB += b

            let maxC = max(r, g, b)
            let minC = min(r, g, b)
            let delta = maxC - minC
            let sat = maxC > 0.01 ? delta / maxC : 0
            let lum = 0.299 * r + 0.587 * g + 0.114 * b
            // Prefer vibrant mid-to-bright tones and avoid near-black or washed-out white.
            let lumWeight = max(0, 1 - abs(lum - 0.58) * 1.9)
            let score = (sat * 0.75 + 0.25) * lumWeight
            swatches.append(Swatch(r: r, g: g, b: b, score: score))
        }

        guard opaqueCount > 0 else { return .fallback }
        let count = CGFloat(opaqueCount)
        avgR /= count
        avgG /= count
        avgB /= count

        swatches.sort { $0.score > $1.score }
        let primary = swatches.first ?? Swatch(r: avgR, g: avgG, b: avgB, score: 0)
        let secondary = swatches.dropFirst().first { cand in
            let dist = hypot(cand.r - primary.r, hypot(cand.g - primary.g, cand.b - primary.b))
            return dist > 0.24
        } ?? Swatch(
            r: min(1, avgR * 0.85 + 0.12),
            g: min(1, avgG * 0.75 + 0.08),
            b: min(1, avgB * 0.95 + 0.18),
            score: 0
        )

        let pColor = NSColor(deviceRed: primary.r, green: primary.g, blue: primary.b, alpha: 1)
        let sColor = NSColor(deviceRed: secondary.r, green: secondary.g, blue: secondary.b, alpha: 1)

        return ArtworkPalette(
            accent: Self.boostedAccent(from: pColor),
            secondaryGlow: Self.boostedAccent(from: sColor).withAlphaComponent(0.32)
        )
    }

    private static func boostedAccent(from color: NSColor) -> NSColor {
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 1
        let rgb = color.usingColorSpace(.deviceRGB) ?? color
        rgb.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        // Keep monochrome artwork neutral instead of boosting achromatic hue 0 into pink/red.
        if s < 0.08 {
            return NSColor(deviceHue: 0.60, saturation: min(s, 0.06), brightness: min(0.96, max(0.84, b * 1.15)), alpha: 1)
        }
        let targetS = min(0.85, max(0.42, s * 1.15))
        let targetB = min(1.0, max(0.84, b * 1.25))
        return NSColor(deviceHue: h, saturation: targetS, brightness: targetB, alpha: 1)
    }
}
