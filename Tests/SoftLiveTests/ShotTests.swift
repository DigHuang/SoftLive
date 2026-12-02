import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import KeyboardShortcuts
import Testing
@testable import SoftLive

@Suite(.serialized)
struct ShotTests {
    // MARK: - Coordinate Math, Window Hit-Testing & Annotation Rebasing

    @Test func coordinateTransformsMapPrimaryAndSecondaryDisplaysToRetinaPixels() {
        let primaryHeight: CGFloat = 900
        let quartzWindow = CGRect(x: 120, y: 100, width: 800, height: 500)
        let appKitWindow = ShotCoordinateMath.quartzToAppKit(rect: quartzWindow, primaryScreenHeight: primaryHeight)

        // Top 100 + height 500 = 600 from top -> 300 from bottom.
        #expect(appKitWindow == CGRect(x: 120, y: 300, width: 800, height: 500))

        // Secondary display positioned above primary display (negative Quartz Y).
        let upperDisplayQuartz = CGRect(x: 0, y: -1080, width: 1920, height: 1080)
        let upperDisplayAppKit = ShotCoordinateMath.quartzToAppKit(rect: upperDisplayQuartz, primaryScreenHeight: primaryHeight)
        #expect(upperDisplayAppKit == CGRect(x: 0, y: 900, width: 1920, height: 1080))

        // Retina 2x mapping on primary display with top-left pixel origin.
        let displayFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let imageSize = CGSize(width: 2880, height: 1800)
        let selection = CGRect(x: 100, y: 700, width: 200, height: 150)
        let pixels = ShotCoordinateMath.screenRectToImagePixelRect(
            screenRect: selection,
            displayFrame: displayFrame,
            imageSize: imageSize
        )
        #expect(pixels == CGRect(x: 200, y: 100, width: 400, height: 300))

        // Secondary display with non-zero (x, y) origin and partial clipping.
        let secondaryDisplay = CGRect(x: 1440, y: -300, width: 1920, height: 1080)
        let secondaryImageSize = CGSize(width: 3840, height: 2160)
        let secondarySelection = CGRect(x: 1540, y: 580, width: 200, height: 100)
        // maxY of secondaryDisplay is 780 -> localTopFromMaxY = 780 - 680 = 100 pt (200 px), localMinX = 100 pt (200 px).
        let secondaryPixels = ShotCoordinateMath.screenRectToImagePixelRect(
            screenRect: secondarySelection,
            displayFrame: secondaryDisplay,
            imageSize: secondaryImageSize
        )
        #expect(secondaryPixels == CGRect(x: 200, y: 200, width: 400, height: 200))

        let overhanging = ShotCoordinateMath.screenRectToImagePixelRect(
            screenRect: CGRect(x: 1340, y: 680, width: 200, height: 200),
            displayFrame: secondaryDisplay,
            imageSize: secondaryImageSize
        )
        // Clipped to x: 1440..<1540 (100 pt), y: 680..<780 (100 pt at top edge).
        #expect(overhanging == CGRect(x: 0, y: 0, width: 200, height: 200))

        let topLeftPt = ShotCoordinateMath.screenPointToImagePixel(
            screenPoint: CGPoint(x: 100.5, y: 899.5),
            displayFrame: displayFrame,
            imageSize: imageSize
        )
        #expect(topLeftPt?.x == 201)
        #expect(topLeftPt?.y == 1)

        // 1:1 WYSIWYG Beautify preview layout: in-bounds unshifted, edge-clamped 1:1, and full-screen uniform scale.
        let inBounds = ShotCoordinateMath.beautifyPreviewLayout(
            selectionRect: CGRect(x: 200, y: 150, width: 400, height: 300),
            padding: 36,
            in: displayFrame
        )
        #expect(inBounds.scale == 1.0)
        #expect(inBounds.cardRect == CGRect(x: 200, y: 150, width: 400, height: 300))
        #expect(inBounds.canvasRect == CGRect(x: 164, y: 114, width: 472, height: 372))

        let edgeClamped = ShotCoordinateMath.beautifyPreviewLayout(
            selectionRect: CGRect(x: 10, y: 10, width: 400, height: 300),
            padding: 36,
            in: displayFrame
        )
        #expect(edgeClamped.scale == 1.0)
        #expect(edgeClamped.canvasRect == CGRect(x: 0, y: 0, width: 472, height: 372))
        #expect(edgeClamped.cardRect == CGRect(x: 36, y: 36, width: 400, height: 300))

        let fullScreen = ShotCoordinateMath.beautifyPreviewLayout(
            selectionRect: displayFrame,
            padding: 60,
            in: displayFrame
        )
        #expect(fullScreen.scale < 1.0)
        #expect(displayFrame.insetBy(dx: 12, dy: 12).contains(fullScreen.canvasRect))
        let expectedAspect = (displayFrame.width + 120) / (displayFrame.height + 120)
        #expect(abs(fullScreen.canvasRect.width / fullScreen.canvasRect.height - expectedAspect) < 0.0001)
    }

    @Test func aspectFitRectCentersLetterboxPillarboxAndSupportsRounding() {
        let bounds = CGRect(x: 20, y: 10, width: 400, height: 200)

        // Wider image -> full width, centered vertically.
        let wide = ShotCoordinateMath.aspectFitRect(size: CGSize(width: 800, height: 200), in: bounds)
        #expect(wide == CGRect(x: 20, y: 60, width: 400, height: 100))

        // Taller image -> full height, centered horizontally.
        let tall = ShotCoordinateMath.aspectFitRect(size: CGSize(width: 100, height: 400), in: bounds)
        #expect(tall == CGRect(x: 195, y: 10, width: 50, height: 200))

        // Fractional fit with rounding vs exact.
        let oddBounds = CGRect(x: 0, y: 0, width: 100, height: 100)
        let exact = ShotCoordinateMath.aspectFitRect(size: CGSize(width: 3, height: 1), in: oddBounds, rounded: false)
        let rounded = ShotCoordinateMath.aspectFitRect(size: CGSize(width: 3, height: 1), in: oddBounds, rounded: true)
        #expect(abs(exact.height - 100.0 / 3.0) < 0.001)
        #expect(rounded == CGRect(x: 0, y: 33, width: 100, height: 33))

        // Zero-sized inputs fall back to bounds.
        #expect(ShotCoordinateMath.aspectFitRect(size: .zero, in: bounds) == bounds)
    }

    @Test func windowFilteringExcludesOwnPIDNonZeroLayerAndPreservesFrontMostHitTest() {
        let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let raw: [ShotWindowCandidate] = [
            ShotWindowCandidate(windowID: 1, frame: CGRect(x: 0, y: 876, width: 1440, height: 24), title: "Menu", appName: "WindowServer", ownerPID: 10, windowLayer: 25),
            ShotWindowCandidate(windowID: 2, frame: CGRect(x: 100, y: 100, width: 500, height: 400), title: "SoftLive", appName: "SoftLive", ownerPID: 999, windowLayer: 0),
            ShotWindowCandidate(windowID: 3, frame: CGRect(x: 200, y: 200, width: 600, height: 400), title: "Front", appName: "Safari", ownerPID: 101, windowLayer: 0),
            ShotWindowCandidate(windowID: 4, frame: CGRect(x: 150, y: 150, width: 700, height: 500), title: "Back", appName: "Finder", ownerPID: 102, windowLayer: 0),
            ShotWindowCandidate(windowID: 5, frame: CGRect(x: 10, y: 10, width: 12, height: 12), title: "Tiny", appName: "Helper", ownerPID: 103, windowLayer: 0),
            ShotWindowCandidate(windowID: 6, frame: CGRect(x: 2000, y: 100, width: 400, height: 300), title: "OtherScreen", appName: "Mail", ownerPID: 104, windowLayer: 0),
        ]

        let filtered = ShotCoordinateMath.filterWindowCandidates(raw, excludingPID: 999, onDisplay: display)
        #expect(filtered.map(\.windowID) == [3, 4])

        // Overlap area hits front window (ID 3); outer rim hits back window (ID 4).
        #expect(ShotCoordinateMath.hitTestWindow(at: CGPoint(x: 300, y: 300), windows: filtered)?.windowID == 3)
        #expect(ShotCoordinateMath.hitTestWindow(at: CGPoint(x: 160, y: 160), windows: filtered)?.windowID == 4)
        #expect(ShotCoordinateMath.hitTestWindow(at: CGPoint(x: 10, y: 10), windows: filtered) == nil)
    }

    @Test func pixelSamplerReadsExactSRGBColorAndMagnifierPatchOrientation() throws {
        // 60x60 quadrants (top-left pixel coordinates):
        // [0..29, 0..29] Red, [30..59, 0..29] Green, [0..29, 30..59] Yellow, [30..59, 30..59] Blue.
        let image = try makeQuadrantImage(width: 60, height: 60)

        let topLeft = try #require(ShotCoordinateMath.samplePixelColor(from: image, x: 5, y: 5))
        #expect(topLeft.hexString == "#FF0000")
        #expect(topLeft.rgbString == "rgb(255, 0, 0)")

        let bottomRight = try #require(ShotCoordinateMath.samplePixelColor(from: image, x: 50, y: 50))
        #expect(bottomRight.hexString == "#0000FF")

        // Sampling at the quadrant seam (29, 29) catches any X/Y flip or offset bug in the 11x11 loupe patch.
        let seamPatch = try #require(ShotCoordinateMath.samplePixelPatch(from: image, centerX: 29, centerY: 29, radius: 5))
        #expect(seamPatch.width == 11)
        #expect(seamPatch.height == 11)
        #expect(ShotCoordinateMath.samplePixelColor(from: seamPatch, x: 5, y: 5)?.hexString == "#FF0000")
        #expect(ShotCoordinateMath.samplePixelColor(from: seamPatch, x: 6, y: 5)?.hexString == "#00FF00")
        #expect(ShotCoordinateMath.samplePixelColor(from: seamPatch, x: 5, y: 6)?.hexString == "#FFFF00")
        #expect(ShotCoordinateMath.samplePixelColor(from: seamPatch, x: 6, y: 6)?.hexString == "#0000FF")

        // Corner clamping keeps center pixel exact while padding out-of-bounds pixels with dark fill.
        let cornerPatch = try #require(ShotCoordinateMath.samplePixelPatch(from: image, centerX: 0, centerY: 0, radius: 5))
        #expect(cornerPatch.width == 11)
        #expect(cornerPatch.height == 11)
        #expect(ShotCoordinateMath.samplePixelColor(from: cornerPatch, x: 5, y: 5)?.hexString == "#FF0000")
        let outOfBounds = try #require(ShotCoordinateMath.samplePixelColor(from: cornerPatch, x: 0, y: 0))
        #expect(outOfBounds.luminance < 0.2)
    }

    @Test func annotationFactoryThresholdsAndRebaseCoverAllTenKindsAndWindowShadowInset() throws {
        // Non-drag tools and sub-threshold drags return nil.
        for tool: ShotAnnotationTool in [.select, .crop, .text, .step] {
            #expect(ShotAnnotation.make(tool: tool, start: .zero, end: CGPoint(x: 40, y: 40), points: [.zero, CGPoint(x: 40, y: 40)], color: .crimson, lineWidth: 3) == nil)
        }
        #expect(ShotAnnotation.make(tool: .rectangle, start: .zero, end: CGPoint(x: 2, y: 20), color: .crimson, lineWidth: 3) == nil)
        #expect(ShotAnnotation.make(tool: .arrow, start: .zero, end: CGPoint(x: 2, y: 2), color: .crimson, lineWidth: 3) == nil)
        #expect(ShotAnnotation.make(tool: .freehand, start: .zero, end: .zero, points: [CGPoint(x: 5, y: 5)], color: .crimson, lineWidth: 3) == nil)
        #expect(ShotAnnotation.make(tool: .mosaic, start: .zero, end: CGPoint(x: 5, y: 20), color: .crimson, lineWidth: 3) == nil)

        // Tool style capabilities & mosaic/blur 3-tier strength scaling.
        #expect(ShotAnnotationTool.arrow.supportsColor && ShotAnnotationTool.arrow.supportsSize)
        #expect(ShotAnnotationTool.step.supportsColor && !ShotAnnotationTool.step.supportsSize)
        #expect(!ShotAnnotationTool.mosaic.supportsColor && ShotAnnotationTool.mosaic.supportsSize)
        #expect(!ShotAnnotationTool.spotlight.hasStyleOptions && !ShotAnnotationTool.select.hasStyleOptions)

        let mosaicRect = CGRect(x: 0, y: 0, width: 40, height: 40)
        #expect(ShotAnnotation.make(tool: .mosaic, start: .zero, end: CGPoint(x: 40, y: 40), color: .ink, lineWidth: 2.0)?.kind == .mosaic(rect: mosaicRect, blockSize: 6))
        #expect(ShotAnnotation.make(tool: .mosaic, start: .zero, end: CGPoint(x: 40, y: 40), color: .ink, lineWidth: 6.5)?.kind == .mosaic(rect: mosaicRect, blockSize: 16))
        #expect(ShotAnnotation.make(tool: .blur, start: .zero, end: CGPoint(x: 40, y: 40), color: .ink, lineWidth: 2.0)?.kind == .blur(rect: mosaicRect, radius: 6))
        #expect(ShotAnnotation.make(tool: .blur, start: .zero, end: CGPoint(x: 40, y: 40), color: .ink, lineWidth: 6.5)?.kind == .blur(rect: mosaicRect, radius: 18))

        // Display-anchored annotations stay anchored across all 10 annotation kinds regardless of crop origin shift.
        let rect = try #require(ShotAnnotation.make(tool: .rectangle, start: CGPoint(x: 260, y: 180), end: CGPoint(x: 200, y: 140), color: .crimson, lineWidth: 3.5))
        let ellipse = try #require(ShotAnnotation.make(tool: .ellipse, start: CGPoint(x: 220, y: 130), end: CGPoint(x: 280, y: 170), color: .violet, lineWidth: 2.0))
        let line = try #require(ShotAnnotation.make(tool: .line, start: CGPoint(x: 160, y: 110), end: CGPoint(x: 240, y: 150), color: .ink, lineWidth: 3.5))
        let arrow = try #require(ShotAnnotation.make(tool: .arrow, start: CGPoint(x: 150, y: 120), end: CGPoint(x: 230, y: 160), color: .azure, lineWidth: 4))
        let freehand = try #require(ShotAnnotation.make(tool: .freehand, start: .zero, end: .zero, points: [CGPoint(x: 120, y: 100), CGPoint(x: 160, y: 130)], color: .emerald, lineWidth: 2))
        let text = ShotAnnotation(kind: .text(origin: CGPoint(x: 180, y: 150), text: "Pin", color: .white, fontSize: 18))
        let mosaic = try #require(ShotAnnotation.make(tool: .mosaic, start: CGPoint(x: 145, y: 95), end: CGPoint(x: 185, y: 135), color: .ink, lineWidth: 3.5))
        let blur = try #require(ShotAnnotation.make(tool: .blur, start: CGPoint(x: 130, y: 110), end: CGPoint(x: 190, y: 150), color: .ink, lineWidth: 3))
        let spotlight = try #require(ShotAnnotation.make(tool: .spotlight, start: CGPoint(x: 170, y: 120), end: CGPoint(x: 250, y: 180), color: .ink, lineWidth: 3))
        let step = ShotAnnotation(kind: .step(center: CGPoint(x: 210, y: 170), number: 1, color: .amber, radius: 13))
        let originals = [rect, ellipse, line, arrow, freehand, text, mosaic, blur, spotlight, step]

        let shiftedCrop = CGPoint(x: 140, y: 90)
        let rebased = ShotCoordinateMath.rebaseAnnotations(originals, cropOrigin: shiftedCrop)
        #expect(rebased.map(\.id) == originals.map(\.id))
        #expect(rebased[0].kind == .rectangle(rect: CGRect(x: 60, y: 50, width: 60, height: 40), color: .crimson, lineWidth: 3.5))
        #expect(rebased[1].kind == .ellipse(rect: CGRect(x: 80, y: 40, width: 60, height: 40), color: .violet, lineWidth: 2.0))
        #expect(rebased[2].kind == .line(start: CGPoint(x: 20, y: 20), end: CGPoint(x: 100, y: 60), color: .ink, lineWidth: 3.5))
        #expect(rebased[6].kind == .mosaic(rect: CGRect(x: 5, y: 5, width: 40, height: 40), blockSize: 10))
        #expect(rebased[8].kind == .spotlight(rect: CGRect(x: 30, y: 30, width: 80, height: 60), dimAlpha: 0.56))
        // Translating back by +cropOrigin reproduces the exact screen-anchored geometry (zero drift).
        #expect(rebased.map { $0.translated(dx: shiftedCrop.x, dy: shiftedCrop.y) } == originals)

        // Window rebase: shadowless aligns to cropRect.origin; shadowed accounts for symmetric X & 0.34 top shadow inset.
        let windowCrop = CGRect(x: 140, y: 90, width: 400, height: 300)
        let shadowless = ShotCoordinateMath.rebaseAnnotationsForWindow(
            [rect],
            cropRect: windowCrop,
            windowImageSize: CGSize(width: 400, height: 300),
            scaleFactor: 2.0,
            includeShadow: false
        )
        #expect(shadowless[0].kind == .rectangle(rect: CGRect(x: 60, y: 50, width: 60, height: 40), color: .crimson, lineWidth: 3.5))

        let shadowed = ShotCoordinateMath.rebaseAnnotationsForWindow(
            [rect],
            cropRect: windowCrop,
            windowImageSize: CGSize(width: 500, height: 400),
            scaleFactor: 2.0,
            includeShadow: true
        )
        // extraW = 100 -> insetX = 50; extraH = 100 -> insetY = 34. Origin shifts by (-50, -34) -> +50, +34 in window pixels.
        #expect(shadowed[0].kind == .rectangle(rect: CGRect(x: 110, y: 84, width: 60, height: 40), color: .crimson, lineWidth: 3.5))
        #expect(ShotCoordinateMath.rebaseAnnotationsForWindow([], cropRect: windowCrop, windowImageSize: CGSize(width: 500, height: 400), scaleFactor: 2.0, includeShadow: true).isEmpty)
    }

    // MARK: - Renderer, Annotations, Beautify & Export

    @Test func rendererAppliesCropAnnotationsBeautifyAndRetinaDPIMetadata() throws {
        let base = try makeQuadrantImage(width: 200, height: 160)
        let cropRect = CGRect(x: 20, y: 10, width: 160, height: 120)
        let annotations: [ShotAnnotation] = [
            // Mosaic straddles the Red | Green boundary at x = 100 so pixelation mutates seam pixels.
            ShotAnnotation(kind: .mosaic(rect: CGRect(x: 84, y: 16, width: 32, height: 24), blockSize: 16)),
            ShotAnnotation(kind: .blur(rect: CGRect(x: 30, y: 16, width: 30, height: 24), radius: 6)),
            // Spotlight keeps (110..<176, 20..<76) bright while dimming pixels outside.
            ShotAnnotation(kind: .spotlight(rect: CGRect(x: 110, y: 20, width: 66, height: 56), dimAlpha: 0.5)),
            ShotAnnotation(kind: .rectangle(rect: CGRect(x: 20, y: 70, width: 60, height: 40), color: .crimson, lineWidth: 3)),
            ShotAnnotation(kind: .ellipse(rect: CGRect(x: 90, y: 70, width: 50, height: 40), color: .emerald, lineWidth: 3)),
            ShotAnnotation(kind: .line(start: CGPoint(x: 24, y: 118), end: CGPoint(x: 90, y: 118), color: .azure, lineWidth: 4)),
            ShotAnnotation(kind: .arrow(start: CGPoint(x: 96, y: 118), end: CGPoint(x: 170, y: 110), color: .azure, lineWidth: 4)),
            ShotAnnotation(kind: .freehand(points: [CGPoint(x: 24, y: 124), CGPoint(x: 50, y: 126), CGPoint(x: 78, y: 122)], color: .violet, lineWidth: 3)),
            ShotAnnotation(kind: .step(center: CGPoint(x: 156, y: 48), number: 1, color: .crimson, radius: 8)),
            ShotAnnotation(kind: .text(origin: CGPoint(x: 24, y: 95), text: "Note", color: .white, fontSize: 16)),
        ]

        let unannotated = ShotRenderer.render(
            baseImage: base,
            scaleFactor: 2.0,
            cropRect: cropRect,
            annotations: [],
            beautify: ShotBeautifyConfig(isEnabled: false)
        )
        let cropped = ShotRenderer.render(
            baseImage: base,
            scaleFactor: 2.0,
            cropRect: cropRect,
            annotations: annotations,
            beautify: ShotBeautifyConfig(isEnabled: false)
        )
        #expect(cropped.width == 160)
        #expect(cropped.height == 120)

        // Verify annotations actually mutate rendered pixels:
        // 1) Spotlight dims an un-annotated red pixel outside the cutout (base 65,55 -> cropped 45,45) while keeping cutout green bright (base 122,62 -> cropped 102,52).
        let unannotatedOutside = try #require(ShotCoordinateMath.samplePixelColor(from: unannotated, x: 45, y: 45))
        let annotatedOutside = try #require(ShotCoordinateMath.samplePixelColor(from: cropped, x: 45, y: 45))
        #expect(unannotatedOutside.red > 0.95)
        #expect(annotatedOutside.red < 0.65)

        let cutoutGreen = try #require(ShotCoordinateMath.samplePixelColor(from: cropped, x: 102, y: 52))
        #expect(cutoutGreen.green > 0.95 && cutoutGreen.red < 0.05)

        // 2) Step badge draws crimson ink on top of pure green inside the spotlight (center at cropped 136,38; ring offset +10 px).
        let unannotatedBadgeArea = try #require(ShotCoordinateMath.samplePixelColor(from: unannotated, x: 146, y: 38))
        let annotatedBadgeArea = try #require(ShotCoordinateMath.samplePixelColor(from: cropped, x: 146, y: 38))
        #expect(unannotatedBadgeArea.green > 0.95 && unannotatedBadgeArea.red < 0.05)
        #expect(annotatedBadgeArea.red > 0.7 && annotatedBadgeArea.green < 0.45)

        // 3) Azure horizontal line at base y=118 (cropped x=35, y=108) overwrites bottom-left pure yellow with blue channel ink.
        let unannotatedLine = try #require(ShotCoordinateMath.samplePixelColor(from: unannotated, x: 35, y: 108))
        let annotatedLine = try #require(ShotCoordinateMath.samplePixelColor(from: cropped, x: 35, y: 108))
        #expect(unannotatedLine.blue < 0.05)
        #expect(annotatedLine.blue > 0.75)

        let beautified = ShotRenderer.render(
            baseImage: base,
            scaleFactor: 2.0,
            cropRect: cropRect,
            annotations: annotations,
            beautify: ShotBeautifyConfig(isEnabled: true, preset: .frost, padding: 24, cornerRadius: 12, shadowRadius: 16)
        )
        // Explicit 24 pt * 2x scale = 48 px per side -> +96 px total.
        #expect(beautified.width == 256)
        #expect(beautified.height == 216)

        let pngData = try #require(ShotRenderer.encode(beautified, format: .png, scaleFactor: 2.0))
        let source = try #require(CGImageSourceCreateWithData(pngData as CFData, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let dpiWidth = try #require(props[kCGImagePropertyDPIWidth] as? Double)
        #expect(abs(dpiWidth - 144.0) < 1.0)

        let jpegData = try #require(ShotRenderer.encode(beautified, format: .jpeg, scaleFactor: 2.0))
        let jpegSource = try #require(CGImageSourceCreateWithData(jpegData as CFData, nil))
        let decodedJPEG = try #require(CGImageSourceCreateImageAtIndex(jpegSource, 0, nil))
        #expect(decodedJPEG.width == beautified.width)
        #expect(decodedJPEG.height == beautified.height)
        let jpegProps = try #require(CGImageSourceCopyPropertiesAtIndex(jpegSource, 0, nil) as? [CFString: Any])
        let jpegDPI = try #require(jpegProps[kCGImagePropertyDPIWidth] as? Double)
        #expect(abs(jpegDPI - 144.0) < 1.0)

        // Shadowless transparent-corner window captures must preserve native alpha corners with zero black backing.
        let transparentWindow = try makeTransparentBorderedImage(size: 60, inset: 20)
        let beautifiedWindow = ShotRenderer.render(
            baseImage: transparentWindow,
            scaleFactor: 1.0,
            beautify: ShotBeautifyConfig(isEnabled: true, preset: .solidLight, padding: 10, cornerRadius: 6, shadowRadius: 6)
        )
        let marginColor = try #require(ShotCoordinateMath.samplePixelColor(from: beautifiedWindow, x: 15, y: 15))
        #expect(marginColor.luminance > 0.9)

        let transparentBackdrop = ShotRenderer.render(
            baseImage: transparentWindow,
            scaleFactor: 1.0,
            beautify: ShotBeautifyConfig(isEnabled: true, preset: .transparent, padding: 10, cornerRadius: 6, shadowRadius: 6)
        )
        let cornerAlpha = try #require(ShotCoordinateMath.samplePixelColor(from: transparentBackdrop, x: 12, y: 12)).alpha
        #expect(cornerAlpha < 0.05)
    }

    @Test func writeImageAvoidsFilenameCollisions() throws {
        let base = try makeQuadrantImage(width: 40, height: 40)
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "SoftLiveShotTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fixedDate = Date(timeIntervalSince1970: 1_765_000_000)
        let first = try ShotRenderer.writeImage(base, format: .png, scaleFactor: 2.0, to: tempDir, date: fixedDate)
        let second = try ShotRenderer.writeImage(base, format: .png, scaleFactor: 2.0, to: tempDir, date: fixedDate)

        #expect(first.lastPathComponent != second.lastPathComponent)
        #expect(second.lastPathComponent.contains("(2).png"))
        #expect(FileManager.default.fileExists(atPath: first.path))
        #expect(FileManager.default.fileExists(atPath: second.path))
    }

    // MARK: - Document Undo/Redo & Revision Tracking

    @Test func documentTracksUndoRedoClearAnnotationsAndContentRevision() throws {
        let base = try makeQuadrantImage(width: 100, height: 80)
        let doc = ShotDocument(baseImage: base, scaleFactor: 2.0)
        #expect(!doc.canUndo)
        #expect(!doc.canRedo)
        #expect(doc.nextStepNumber == 1)
        #expect(doc.revision == 0)
        #expect(doc.contentRevision == 0)

        // Clearing when already empty is a no-op.
        doc.clearAnnotations()
        #expect(!doc.canUndo)
        #expect(doc.revision == 0)

        let step1 = ShotAnnotation(kind: .step(center: CGPoint(x: 20, y: 20), number: doc.nextStepNumber, color: .crimson, radius: 12))
        doc.pushAnnotation(step1)
        #expect(doc.nextStepNumber == 2)
        #expect(doc.canUndo)
        #expect(doc.revision == 1)
        #expect(doc.contentRevision == 1)

        // Beautify-only change increments `revision` (invalidating rendered cache) without bumping `contentRevision`.
        let preBeautifyWidth = doc.renderedCGImage().width
        doc.beautify = ShotBeautifyConfig(isEnabled: true, preset: .aurora, padding: 20, cornerRadius: 8, shadowRadius: 12)
        #expect(doc.revision == 2)
        #expect(doc.contentRevision == 1)
        #expect(doc.renderedCGImage().width > preBeautifyWidth)

        // Re-assigning the same beautify value is a no-op.
        doc.beautify = ShotBeautifyConfig(isEnabled: true, preset: .aurora, padding: 20, cornerRadius: 8, shadowRadius: 12)
        #expect(doc.revision == 2)

        doc.applyCrop(CGRect(x: 10, y: 10, width: 60, height: 50))
        #expect(doc.cropRect == CGRect(x: 10, y: 10, width: 60, height: 50))
        #expect(doc.revision == 3)
        #expect(doc.contentRevision == 2)

        // Single-step undo/redo each bump revision and contentRevision by exactly 1.
        doc.undo()
        #expect(doc.cropRect == nil)
        #expect(doc.canRedo)
        #expect(doc.revision == 4)
        #expect(doc.contentRevision == 3)

        doc.redo()
        #expect(doc.cropRect == CGRect(x: 10, y: 10, width: 60, height: 50))
        #expect(!doc.canRedo)
        #expect(doc.revision == 5)
        #expect(doc.contentRevision == 4)

        // New edit after undo clears redo stack.
        doc.undo()
        #expect(doc.canRedo)
        doc.pushAnnotation(ShotAnnotation(kind: .step(center: CGPoint(x: 40, y: 40), number: doc.nextStepNumber, color: .azure, radius: 12)))
        #expect(!doc.canRedo)
        #expect(doc.annotations.count == 2)

        // `clearAnnotations()` removes all annotations and is reversible via a single undo.
        let preClearRevision = doc.revision
        doc.clearAnnotations()
        #expect(doc.annotations.isEmpty)
        #expect(doc.revision == preClearRevision + 1)
        doc.undo()
        #expect(doc.annotations.count == 2)
        #expect(doc.revision == preClearRevision + 2)
    }

    // MARK: - VisionKit Live Text Analysis & Passthrough Hit-Testing

    @Test func liveTextRecognizesRenderedTextImage() async throws {
        guard ShotOCRService.isLiveTextSupported else { return }
        let image = try makeTextImage("SoftLive Shot 2026")
        let analysis = try await ShotOCRService.analyzeLiveText(in: image)
        #expect(analysis.transcript.localizedCaseInsensitiveContains("SoftLive"))
        #expect(analysis.transcript.contains("2026"))
    }

    @Test func liveTextHitTestingProbesFlippedCoordinatesAndHonorsModesAndDragStickiness() {
        // Flipped vs unflipped Y probe conversion and edge clamping.
        let bounds = CGSize(width: 200, height: 100)
        let flippedProbes = ShotLiveTextOverlay.textProbePoints(
            localPoint: CGPoint(x: 50, y: 20),
            boundsSize: bounds,
            isFlipped: true,
            tolerance: 5
        )
        #expect(flippedProbes == [
            CGPoint(x: 50, y: 20),
            CGPoint(x: 45, y: 20),
            CGPoint(x: 55, y: 20),
            CGPoint(x: 50, y: 15),
            CGPoint(x: 50, y: 25),
        ])

        let unflippedProbes = ShotLiveTextOverlay.textProbePoints(
            localPoint: CGPoint(x: 2, y: 20),
            boundsSize: bounds,
            isFlipped: false,
            tolerance: 5
        )
        // AppKit y=20 in height=100 maps to VisionKit top-left y=80; x=2 - 5 clamps to 0.
        #expect(unflippedProbes[0] == CGPoint(x: 2, y: 80))
        #expect(unflippedProbes[1] == CGPoint(x: 0, y: 80))
        #expect(unflippedProbes[3] == CGPoint(x: 2, y: 75))
        #expect(unflippedProbes[4] == CGPoint(x: 2, y: 85))
        #expect(ShotLiveTextOverlay.textProbePoints(localPoint: .zero, boundsSize: .zero, isFlipped: false).isEmpty)

        // Guard short-circuits: disabled, hidden, missing analysis, explicit passthrough (handles/Space-pan), or out-of-bounds.
        var probeCalled = false
        let failIfProbed = { probeCalled = true; return true }
        #expect(ShotLiveTextOverlay.shouldClaimHit(isInteractionEnabled: false, isHidden: false, hasAnalysis: true, hitMode: .fullInterior, pointInBounds: true, passesThrough: false, isTrackingTextDrag: true, eventType: .leftMouseDown, pressedMouseButtons: 1, hasTextAtPoint: failIfProbed) == (false, false))
        #expect(ShotLiveTextOverlay.shouldClaimHit(isInteractionEnabled: true, isHidden: true, hasAnalysis: true, hitMode: .fullInterior, pointInBounds: true, passesThrough: false, isTrackingTextDrag: false, eventType: .leftMouseDown, pressedMouseButtons: 1, hasTextAtPoint: failIfProbed) == (false, false))
        #expect(ShotLiveTextOverlay.shouldClaimHit(isInteractionEnabled: true, isHidden: false, hasAnalysis: false, hitMode: .fullInterior, pointInBounds: true, passesThrough: false, isTrackingTextDrag: false, eventType: .leftMouseDown, pressedMouseButtons: 1, hasTextAtPoint: failIfProbed) == (false, false))
        #expect(ShotLiveTextOverlay.shouldClaimHit(isInteractionEnabled: true, isHidden: false, hasAnalysis: true, hitMode: .fullInterior, pointInBounds: true, passesThrough: true, isTrackingTextDrag: true, eventType: .leftMouseDown, pressedMouseButtons: 1, hasTextAtPoint: failIfProbed) == (false, false))
        #expect(ShotLiveTextOverlay.shouldClaimHit(isInteractionEnabled: true, isHidden: false, hasAnalysis: true, hitMode: .textOnly, pointInBounds: false, passesThrough: false, isTrackingTextDrag: false, eventType: .leftMouseDown, pressedMouseButtons: 1, hasTextAtPoint: failIfProbed) == (false, false))
        #expect(!probeCalled)

        // `.fullInterior` claims any non-passthrough interior point without invoking text probe.
        #expect(ShotLiveTextOverlay.shouldClaimHit(isInteractionEnabled: true, isHidden: false, hasAnalysis: true, hitMode: .fullInterior, pointInBounds: true, passesThrough: false, isTrackingTextDrag: false, eventType: .leftMouseDown, pressedMouseButtons: 1, hasTextAtPoint: failIfProbed) == (true, false))
        #expect(!probeCalled)

        // `.textOnly`: leftMouseDown on text claims & arms drag stickiness; on empty space passes through.
        #expect(ShotLiveTextOverlay.shouldClaimHit(isInteractionEnabled: true, isHidden: false, hasAnalysis: true, hitMode: .textOnly, pointInBounds: true, passesThrough: false, isTrackingTextDrag: false, eventType: .leftMouseDown, pressedMouseButtons: 1, hasTextAtPoint: { true }) == (true, true))
        #expect(ShotLiveTextOverlay.shouldClaimHit(isInteractionEnabled: true, isHidden: false, hasAnalysis: true, hitMode: .textOnly, pointInBounds: true, passesThrough: false, isTrackingTextDrag: false, eventType: .leftMouseDown, pressedMouseButtons: 1, hasTextAtPoint: { false }) == (false, false))

        // Active text-drag stays sticky even when dragging across empty margin pixels.
        #expect(ShotLiveTextOverlay.shouldClaimHit(isInteractionEnabled: true, isHidden: false, hasAnalysis: true, hitMode: .textOnly, pointInBounds: true, passesThrough: false, isTrackingTextDrag: true, eventType: .leftMouseDragged, pressedMouseButtons: 1, hasTextAtPoint: { false }) == (true, true))

        // Window drag that did NOT start on text passes through even when sweeping across text.
        #expect(ShotLiveTextOverlay.shouldClaimHit(isInteractionEnabled: true, isHidden: false, hasAnalysis: true, hitMode: .textOnly, pointInBounds: true, passesThrough: false, isTrackingTextDrag: false, eventType: .leftMouseDragged, pressedMouseButtons: 1, hasTextAtPoint: { true }) == (false, false))

        // Releasing mouse resets drag stickiness and probes hover point normally.
        #expect(ShotLiveTextOverlay.shouldClaimHit(isInteractionEnabled: true, isHidden: false, hasAnalysis: true, hitMode: .textOnly, pointInBounds: true, passesThrough: false, isTrackingTextDrag: true, eventType: .mouseMoved, pressedMouseButtons: 0, hasTextAtPoint: { false }) == (false, false))
        #expect(ShotLiveTextOverlay.shouldClaimHit(isInteractionEnabled: true, isHidden: false, hasAnalysis: true, hitMode: .textOnly, pointInBounds: true, passesThrough: false, isTrackingTextDrag: true, eventType: .rightMouseDown, pressedMouseButtons: 2, hasTextAtPoint: { true }) == (true, false))
    }

    // MARK: - Inline Toolbar Layout

    @Test func inlineToolbarLayoutFallsBackBelowAboveThenInsetBottomCenterAndLocksMainRow() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let mainSize = CGSize(width: 520, height: 34)

        // 1) Preferred: below selection when space permits.
        let belowSel = CGRect(x: 300, y: 200, width: 400, height: 300)
        let below = ShotInlineToolbarLayout.anchorMainRowFrame(for: belowSel, mainRowSize: mainSize, in: bounds)
        #expect(!below.centered)
        #expect(below.frame == CGRect(x: 180, y: 156, width: 520, height: 34))

        // 2) Fallback: above selection when near bottom edge.
        let bottomSel = CGRect(x: 300, y: 20, width: 400, height: 300)
        let above = ShotInlineToolbarLayout.anchorMainRowFrame(for: bottomSel, mainRowSize: mainSize, in: bounds)
        #expect(!above.centered)
        #expect(above.frame == CGRect(x: 180, y: 330, width: 520, height: 34))

        // 3) Fallback: inset bottom center when selection fills full vertical height.
        let fullHeightSel = CGRect(x: 200, y: 10, width: 600, height: 880)
        let inset = ShotInlineToolbarLayout.anchorMainRowFrame(for: fullHeightSel, mainRowSize: mainSize, in: bounds)
        #expect(inset.centered)
        #expect(inset.frame == CGRect(x: 240, y: 28, width: 520, height: 34))

        // Expanding contextual sub-panel keeps mainRow Y locked (0 pt shift): opens below when room exists, flips above near bottom.
        let expandedBelow = ShotInlineToolbarLayout.resolvePlacement(
            lockedMainRowFrame: below.frame,
            mainRowCentered: below.centered,
            totalSize: CGSize(width: 520, height: 74),
            in: bounds
        )
        #expect(!expandedBelow.subPanelAboveMainRow)
        #expect(expandedBelow.hostFrame.maxY == below.frame.maxY)

        let expandedAbove = ShotInlineToolbarLayout.resolvePlacement(
            lockedMainRowFrame: inset.frame,
            mainRowCentered: inset.centered,
            totalSize: CGSize(width: 520, height: 74),
            in: bounds
        )
        #expect(expandedAbove.subPanelAboveMainRow)
        #expect(expandedAbove.hostFrame.minY == inset.frame.minY)
    }

    // MARK: - Shortcuts, System Hotkey Matcher, Controller Delivery & Preferences

    @Test func shortcutDefaultsPresetsAndSystemHotkeyMatcher() {
        withRestoredShortcuts {
            // Initial defaults match the macOS-safe ⌘⇧1 / ⌘⇧6 bundle.
            for (name, expected) in ShotShortcutPreset.macOSCompatible.bindings {
                #expect(name.initialShortcut == expected)
            }

            ShotShortcuts.apply(.leftHand)
            #expect(ShotShortcuts.currentPreset() == .leftHand)

            ShotShortcuts.apply(.replaceSystem)
            #expect(ShotShortcuts.currentPreset() == .replaceSystem)

            ShotShortcuts.resetToDefaults()
            #expect(ShotShortcuts.currentPreset() == .macOSCompatible)

            // Customizing any shortcut yields nil preset.
            KeyboardShortcuts.setShortcut(.init(.a, modifiers: [.command, .shift]), for: .shotCaptureArea)
            #expect(ShotShortcuts.currentPreset() == nil)
        }

        // System screenshot shortcut matcher covers all 5 macOS chords and ignores unrelated chords.
        let cmdShift: CGEventFlags = [.maskCommand, .maskShift]
        let ctrlCmdShift: CGEventFlags = [.maskControl, .maskCommand, .maskShift]
        #expect(ShotSystemHotkeyInterceptor.match(keyCode: 21, flags: cmdShift) == .triggerSoftLiveShot) // ⌘⇧4
        #expect(ShotSystemHotkeyInterceptor.match(keyCode: 20, flags: cmdShift) == .suppress)            // ⌘⇧3
        #expect(ShotSystemHotkeyInterceptor.match(keyCode: 23, flags: cmdShift) == .suppress)            // ⌘⇧5
        #expect(ShotSystemHotkeyInterceptor.match(keyCode: 20, flags: ctrlCmdShift) == .suppress)        // ⌃⌘⇧3
        #expect(ShotSystemHotkeyInterceptor.match(keyCode: 21, flags: ctrlCmdShift) == .suppress)        // ⌃⌘⇧4
        #expect(ShotSystemHotkeyInterceptor.match(keyCode: 18, flags: cmdShift) == nil)                  // ⌘⇧1
        #expect(ShotSystemHotkeyInterceptor.match(keyCode: 8, flags: .maskCommand) == nil)               // ⌘C
        #expect(ShotSystemHotkeyInterceptor.match(keyCode: 21, flags: [.maskAlternate, .maskShift]) == nil) // ⌥⇧4
    }

    @Test func controllerDeliveryModesRecentCapPinDeduplicationBeautifyClampingAndCopyText() throws {
        let suite = "dev.softlive.ShotControllerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "SoftLiveShotController-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let prefs = Preferences(defaults: defaults)
        prefs.shotDefaultBeautify = false
        prefs.shotBeautifyPreset = .aurora
        prefs.shotSaveDirectoryPath = tempDir.path(percentEncoded: false)
        let controller = ShotController(preferences: prefs)
        #expect(controller.defaultIncludeWindowShadow)
        #expect(controller.makeDefaultBeautifyConfig().preset == .aurora)

        // rememberBeautifyStyle persists preset & clamps padding (0...120), cornerRadius (0...32), shadowRadius (0...48) without altering shotDefaultBeautify.
        controller.rememberBeautifyStyle(
            ShotBeautifyConfig(isEnabled: true, preset: .sunset, padding: 999, cornerRadius: -8, shadowRadius: 200)
        )
        #expect(!prefs.shotDefaultBeautify)
        #expect(controller.makeDefaultBeautifyConfig() == ShotBeautifyConfig(isEnabled: false, preset: .sunset, padding: 120, cornerRadius: 0, shadowRadius: 48))

        controller.rememberBeautifyStyle(
            ShotBeautifyConfig(isEnabled: true, preset: .midnight, padding: -20, cornerRadius: 50, shadowRadius: -5)
        )
        #expect(controller.makeDefaultBeautifyConfig() == ShotBeautifyConfig(isEnabled: false, preset: .midnight, padding: 0, cornerRadius: 32, shadowRadius: 0))

        let base = try makeQuadrantImage(width: 80, height: 60)
        let selection = ShotSelection(rect: CGRect(x: 100, y: 120, width: 80, height: 60), displayID: 1)
        let note = ShotAnnotation(kind: .step(center: CGPoint(x: 20, y: 20), number: 1, color: .crimson, radius: 13))
        let beautify = ShotBeautifyConfig(isEnabled: true, preset: .sunset, padding: 52, cornerRadius: 18, shadowRadius: 30)

        var dismissed = 0
        controller.onDismissSelectionOverlay = { dismissed += 1 }

        try withRestoredPasteboard {
            // 1) `.followPreference` (.overlay) delivers to Quick Access.
            controller.completeInteractiveCapture(
                image: base,
                scaleFactor: 2.0,
                selection: selection,
                annotations: [note],
                beautify: beautify,
                immediateAction: .followPreference
            )
            #expect(dismissed == 1)
            #expect(controller.lastSelection == selection)
            #expect(controller.recentDocuments.count == 1)
            let firstDoc = controller.recentDocuments[0]
            #expect(firstDoc.annotations == [note])
            #expect(firstDoc.beautify == beautify)

            // Studio open/close retains document in recentDocuments.
            controller.openEditor(for: firstDoc)
            #expect(controller.editingDocument?.id == firstDoc.id)
            controller.closeEditor()
            #expect(controller.editingDocument == nil)
            #expect(controller.recentDocuments.contains(where: { $0.id == firstDoc.id }))

            // Pinning removes from Quick Access and deduplicates repeated pins.
            controller.pinDocument(firstDoc)
            #expect(controller.pinnedDocuments.map(\.id) == [firstDoc.id])
            #expect(controller.recentDocuments.isEmpty)
            controller.pinDocument(firstDoc)
            #expect(controller.pinnedDocuments.count == 1)
            controller.unpinDocument(id: firstDoc.id)
            #expect(controller.pinnedDocuments.isEmpty)

            // 2) Immediate `.copy` writes PNG to pasteboard without pushing into Quick Access.
            controller.completeInteractiveCapture(
                image: base,
                scaleFactor: 2.0,
                selection: selection,
                beautify: ShotBeautifyConfig(),
                immediateAction: .copy
            )
            #expect(controller.recentDocuments.isEmpty)
            #expect(NSPasteboard.general.data(forType: .png) != nil)

            // 3) Immediate `.save` writes file into configured save directory without pushing into Quick Access.
            controller.completeInteractiveCapture(
                image: base,
                scaleFactor: 2.0,
                selection: selection,
                beautify: ShotBeautifyConfig(),
                immediateAction: .save
            )
            #expect(controller.recentDocuments.isEmpty)
            let savedFilesAfterSave = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            #expect(savedFilesAfterSave.count == 1)
            #expect(controller.activeToast?.subtitle == savedFilesAfterSave[0].lastPathComponent)

            // 4) Immediate `.pin` creates a pinned document directly.
            controller.completeInteractiveCapture(
                image: base,
                scaleFactor: 2.0,
                selection: selection,
                beautify: ShotBeautifyConfig(),
                immediateAction: .pin
            )
            #expect(controller.pinnedDocuments.count == 1)
            #expect(controller.recentDocuments.isEmpty)

            // 5) `.followPreference` honors `.copyOnly`, `.saveOnly`, and `.copyAndSave`.
            prefs.shotAfterCaptureAction = .copyOnly
            NSPasteboard.general.clearContents()
            controller.completeInteractiveCapture(image: base, scaleFactor: 2.0, selection: selection, beautify: ShotBeautifyConfig())
            #expect(NSPasteboard.general.data(forType: .png) != nil)
            #expect(controller.recentDocuments.isEmpty)

            prefs.shotAfterCaptureAction = .saveOnly
            NSPasteboard.general.clearContents()
            controller.completeInteractiveCapture(image: base, scaleFactor: 2.0, selection: selection, beautify: ShotBeautifyConfig())
            #expect(NSPasteboard.general.data(forType: .png) == nil)
            #expect(try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil).count == 2)

            prefs.shotAfterCaptureAction = .copyAndSave
            NSPasteboard.general.clearContents()
            controller.completeInteractiveCapture(image: base, scaleFactor: 2.0, selection: selection, beautify: ShotBeautifyConfig())
            #expect(NSPasteboard.general.data(forType: .png) != nil)
            #expect(try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil).count == 3)

            // 6) Quick Access stack caps cleanly at `maxRecentDocuments == 3`.
            prefs.shotAfterCaptureAction = .overlay
            for _ in 0..<5 {
                controller.completeInteractiveCapture(
                    image: base,
                    scaleFactor: 2.0,
                    selection: selection,
                    beautify: ShotBeautifyConfig()
                )
            }
            #expect(controller.recentDocuments.count == 3)

            // 7) `copyRecognizedText`: empty/whitespace leaves pasteboard untouched; non-empty trims & truncates toast preview.
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("sentinel", forType: .string)
            controller.copyRecognizedText("   \n\t  ")
            #expect(NSPasteboard.general.string(forType: .string) == "sentinel")
            #expect(controller.activeToast?.subtitle == nil)

            let longText = "  Line one of recognized text\nLine two exceeds thirty-six characters easily  "
            controller.copyRecognizedText(longText)
            #expect(NSPasteboard.general.string(forType: .string) == "Line one of recognized text\nLine two exceeds thirty-six characters easily")
            let snippet = try #require(controller.activeToast?.subtitle)
            #expect(!snippet.contains("\n"))
            #expect(snippet.hasSuffix("…"))
            #expect(snippet.count == 37)
        }
    }

    @Test func shotPreferencesPersistAllElevenKeysClampOnLoadAndMenuIncludesShotSubmenu() throws {
        let suite = "dev.softlive.ShotTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefs = Preferences(defaults: defaults)
        #expect(prefs.shotImageFormat == .png)
        #expect(prefs.shotAfterCaptureAction == .overlay)
        #expect(prefs.shotIncludeWindowShadow)
        #expect(prefs.shotExcludeSoftLiveWindows)
        #expect(prefs.shotSaveDirectoryPath.isEmpty)
        #expect(!prefs.shotDefaultBeautify)
        #expect(prefs.shotBeautifyPreset == .frost)
        #expect(!prefs.shotInterceptSystemShortcuts)

        // Mutate all 11 Shot preferences and verify full reload persistence.
        prefs.shotImageFormat = .jpeg
        prefs.shotAfterCaptureAction = .copyAndSave
        prefs.shotIncludeWindowShadow = false
        prefs.shotExcludeSoftLiveWindows = false
        prefs.shotSaveDirectoryPath = "/tmp/softlive-shots"
        prefs.shotDefaultBeautify = true
        prefs.shotBeautifyPreset = .aurora
        prefs.shotBeautifyPadding = 48
        prefs.shotBeautifyCornerRadius = 20
        prefs.shotBeautifyShadowRadius = 32
        prefs.shotInterceptSystemShortcuts = true

        let reloaded = Preferences(defaults: defaults)
        #expect(reloaded.shotImageFormat == .jpeg)
        #expect(reloaded.shotAfterCaptureAction == .copyAndSave)
        #expect(!reloaded.shotIncludeWindowShadow)
        #expect(!reloaded.shotExcludeSoftLiveWindows)
        #expect(reloaded.shotSaveDirectoryPath == "/tmp/softlive-shots")
        #expect(reloaded.shotDefaultBeautify)
        #expect(reloaded.shotBeautifyPreset == .aurora)
        #expect(reloaded.shotBeautifyPadding == 48)
        #expect(reloaded.shotBeautifyCornerRadius == 20)
        #expect(reloaded.shotBeautifyShadowRadius == 32)
        #expect(reloaded.shotInterceptSystemShortcuts)

        // Out-of-range raw UserDefaults values clamp on load (0...120, 0...32, 0...48).
        defaults.set(-15.0, forKey: "shotBeautifyPadding")
        defaults.set(99.0, forKey: "shotBeautifyCornerRadius")
        defaults.set(-4.0, forKey: "shotBeautifyShadowRadius")
        let clampedLowHigh = Preferences(defaults: defaults)
        #expect(clampedLowHigh.shotBeautifyPadding == 0)
        #expect(clampedLowHigh.shotBeautifyCornerRadius == 32)
        #expect(clampedLowHigh.shotBeautifyShadowRadius == 0)

        defaults.set(500.0, forKey: "shotBeautifyPadding")
        defaults.set(-1.0, forKey: "shotBeautifyCornerRadius")
        defaults.set(120.0, forKey: "shotBeautifyShadowRadius")
        let clampedHighLow = Preferences(defaults: defaults)
        #expect(clampedHighLow.shotBeautifyPadding == 120)
        #expect(clampedHighLow.shotBeautifyCornerRadius == 0)
        #expect(clampedHighLow.shotBeautifyShadowRadius == 48)

        #expect(ShotPaneView.abbreviatedPath("/Users/alice/Desktop/", homePath: "/Users/alice/") == "~/Desktop")
        #expect(ShotPaneView.abbreviatedPath("/Users/alice/", homePath: "/Users/alice/") == "~")
        #expect(ShotPaneView.abbreviatedPath("/tmp/shots/", homePath: "/Users/alice/") == "/tmp/shots")

        try withRestoredShortcuts {
            ShotShortcuts.resetToDefaults()

            let shot = ShotController(preferences: prefs)
            let menu = AppMenu(model: PlaybackModel(sources: []), preferences: prefs, shotController: shot)
            menu.menuNeedsUpdate(menu.menu)
            let shotParent = try #require(menu.menu.items.first { $0.title == "Shot" })
            let submenu = try #require(shotParent.submenu)
            #expect(submenu.items.count == 2)
            #expect(submenu.items[0].keyEquivalent == "1")
            #expect(submenu.items[0].keyEquivalentModifierMask == [.command, .shift])
            #expect(submenu.items[1].keyEquivalent == "6")
            #expect(!submenu.items[1].isEnabled) // Repeat last selection disabled until a capture completes.

            // Main menu exposes a standard Edit menu so VisionKit Live Text & inline text fields support ⌘C / ⌘A.
            let mainMenu = menu.makeMainMenu()
            let editMenu = try #require(mainMenu.items.compactMap(\.submenu).first { submenu in
                submenu.items.contains { $0.action == #selector(NSText.copy(_:)) && $0.keyEquivalent == "c" }
            })
            #expect(editMenu.items.contains { $0.action == #selector(NSText.selectAll(_:)) && $0.keyEquivalent == "a" })
        }
    }

    // MARK: - Helpers

    private func withRestoredShortcuts(_ body: () throws -> Void) rethrows {
        let ud = UserDefaults.standard
        let keys = ["KeyboardShortcuts_shotCaptureArea", "KeyboardShortcuts_shotRepeatLast"]
        let saved = keys.map { ud.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) {
                if let value { ud.set(value, forKey: key) } else { ud.removeObject(forKey: key) }
            }
        }
        try body()
    }

    private func withRestoredPasteboard(_ body: () throws -> Void) rethrows {
        let pasteboard = NSPasteboard.general
        let savedItems: [[(NSPasteboard.PasteboardType, Data)]] = (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in
                guard let data = item.data(forType: type) else { return nil }
                return (type, data)
            }
        }
        defer {
            pasteboard.clearContents()
            let restored: [NSPasteboardItem] = savedItems.compactMap { entries in
                guard !entries.isEmpty else { return nil }
                let item = NSPasteboardItem()
                for (type, data) in entries {
                    item.setData(data, forType: type)
                }
                return item
            }
            if !restored.isEmpty {
                pasteboard.writeObjects(restored)
            }
        }
        try body()
    }

    private func makeQuadrantImage(width: Int, height: Int) throws -> CGImage {
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        let halfW = CGFloat(width) / 2
        let halfH = CGFloat(height) / 2
        // Quartz origin is bottom-left; top-left quadrant is y = halfH..<height.
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: halfH, width: halfW, height: halfH))
        ctx.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: halfW, y: halfH, width: halfW, height: halfH))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: halfW, height: halfH))
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: halfW, y: 0, width: halfW, height: halfH))
        return try #require(ctx.makeImage())
    }

    private func makeTextImage(_ text: String) throws -> CGImage {
        let width = 640
        let height = 160
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 48, nil)
        let attr = NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: CGColor(srgbRed: 0.05, green: 0.05, blue: 0.05, alpha: 1),
            ]
        )
        let line = CTLineCreateWithAttributedString(attr)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: 40, y: 60)
        CTLineDraw(line, ctx)
        return try #require(ctx.makeImage())
    }

    private func makeTransparentBorderedImage(size: Int, inset: Int) throws -> CGImage {
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(
            CGContext(
                data: nil,
                width: size,
                height: size,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.6, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2))
        return try #require(ctx.makeImage())
    }
}
