import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreText
import Foundation
import ImageIO
import KeyboardShortcuts
import SwiftUI
import Testing
import VisionKit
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

        // Inverse point transform across primary, upper, and lower displays.
        #expect(
            ShotCoordinateMath.appKitToQuartz(point: CGPoint(x: 120, y: 800), primaryScreenHeight: primaryHeight)
                == CGPoint(x: 120, y: 100)
        )
        #expect(
            ShotCoordinateMath.appKitToQuartz(point: CGPoint(x: 400, y: 1200), primaryScreenHeight: primaryHeight)
                == CGPoint(x: 400, y: -300)
        )
        #expect(
            ShotCoordinateMath.appKitToQuartz(point: CGPoint(x: -50, y: -200), primaryScreenHeight: primaryHeight)
                == CGPoint(x: -50, y: 1100)
        )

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
            ShotWindowCandidate(windowID: 1, frame: CGRect(x: 0, y: 876, width: 1440, height: 24), ownerPID: 10, windowLayer: 25),
            ShotWindowCandidate(windowID: 2, frame: CGRect(x: 100, y: 100, width: 500, height: 400), ownerPID: 999, windowLayer: 0),
            ShotWindowCandidate(windowID: 3, frame: CGRect(x: 200, y: 200, width: 600, height: 400), ownerPID: 101, windowLayer: 0),
            ShotWindowCandidate(windowID: 4, frame: CGRect(x: 150, y: 150, width: 700, height: 500), ownerPID: 102, windowLayer: 0),
            ShotWindowCandidate(windowID: 5, frame: CGRect(x: 10, y: 10, width: 12, height: 12), ownerPID: 103, windowLayer: 0),
            ShotWindowCandidate(windowID: 6, frame: CGRect(x: 2000, y: 100, width: 400, height: 300), ownerPID: 104, windowLayer: 0),
        ]

        let filtered = ShotCoordinateMath.filterWindowCandidates(raw, excludingPID: 999, onDisplay: display)
        #expect(filtered.map(\.windowID) == [3, 4])

        // Overlap area hits front window (ID 3); outer rim hits back window (ID 4).
        #expect(ShotCoordinateMath.hitTestWindow(at: CGPoint(x: 300, y: 300), windows: filtered)?.windowID == 3)
        #expect(ShotCoordinateMath.hitTestWindow(at: CGPoint(x: 160, y: 160), windows: filtered)?.windowID == 4)
        #expect(ShotCoordinateMath.hitTestWindow(at: CGPoint(x: 10, y: 10), windows: filtered) == nil)

        let boundsDict = CGRect(x: 100, y: 80, width: 400, height: 300).dictionaryRepresentation
        let validInfo: [String: Any] = [
            kCGWindowBounds as String: boundsDict,
            kCGWindowIsOnscreen as String: true,
            kCGWindowAlpha as String: 1.0,
        ]
        #expect(
            ShotCoordinateMath.onScreenAppKitWindowRect(
                fromWindowInfo: validInfo,
                screenFrames: [display],
                primaryScreenHeight: 900
            ) == CGRect(x: 100, y: 520, width: 400, height: 300)
        )

        var offscreenInfo = validInfo
        offscreenInfo[kCGWindowBounds as String] = CGRect(x: 2000, y: 80, width: 400, height: 300).dictionaryRepresentation
        #expect(ShotCoordinateMath.onScreenAppKitWindowRect(fromWindowInfo: offscreenInfo, screenFrames: [display], primaryScreenHeight: 900) == nil)

        var hiddenInfo = validInfo
        hiddenInfo[kCGWindowIsOnscreen as String] = false
        #expect(ShotCoordinateMath.onScreenAppKitWindowRect(fromWindowInfo: hiddenInfo, screenFrames: [display], primaryScreenHeight: 900) == nil)

        var transparentInfo = validInfo
        transparentInfo[kCGWindowAlpha as String] = 0.0
        #expect(ShotCoordinateMath.onScreenAppKitWindowRect(fromWindowInfo: transparentInfo, screenFrames: [display], primaryScreenHeight: 900) == nil)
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
        #expect(ShotAnnotation.make(tool: .redact, start: .zero, end: CGPoint(x: 5, y: 20), color: .ink, lineWidth: 3) == nil)

        // Tool style capabilities, fixed fine secure mosaic block size, and solid redact color support.
        #expect(ShotAnnotationTool.arrow.supportsColor && ShotAnnotationTool.arrow.supportsSize)
        #expect(ShotAnnotationTool.step.supportsColor && !ShotAnnotationTool.step.supportsSize)
        #expect(!ShotAnnotationTool.mosaic.hasStyleOptions)
        #expect(ShotAnnotationTool.redact.supportsColor && !ShotAnnotationTool.redact.supportsSize)
        #expect(!ShotAnnotationTool.spotlight.hasStyleOptions && !ShotAnnotationTool.select.hasStyleOptions)

        let toolbarState = ShotInlineToolbarState()
        #expect(toolbarState.color(for: .arrow) == .crimson)
        #expect(toolbarState.color(for: .redact) == .ink)
        toolbarState.redactColor = .white
        #expect(toolbarState.color(for: .redact) == .white)
        #expect(toolbarState.color(for: .arrow) == .crimson)

        let mosaicRect = CGRect(x: 0, y: 0, width: 40, height: 40)
        #expect(ShotAnnotation.make(tool: .mosaic, start: .zero, end: CGPoint(x: 40, y: 40), color: .ink, lineWidth: 2.0, mosaicSeed: 42)?.kind == .mosaic(rect: mosaicRect, blockSize: 6, seed: 42))
        #expect(ShotAnnotation.make(tool: .mosaic, start: .zero, end: CGPoint(x: 40, y: 40), color: .ink, lineWidth: 6.5, mosaicSeed: 99)?.kind == .mosaic(rect: mosaicRect, blockSize: 6, seed: 99))
        #expect(ShotAnnotation.make(tool: .redact, start: .zero, end: CGPoint(x: 40, y: 40), color: .ink, lineWidth: 2.0)?.kind == .redact(rect: mosaicRect, color: .ink))
        #expect(ShotAnnotation.make(tool: .redact, start: .zero, end: CGPoint(x: 40, y: 40), color: .white, lineWidth: 6.5)?.kind == .redact(rect: mosaicRect, color: .white))

        // Display-anchored annotations stay anchored across all 10 annotation kinds regardless of crop origin shift.
        let rect = try #require(ShotAnnotation.make(tool: .rectangle, start: CGPoint(x: 260, y: 180), end: CGPoint(x: 200, y: 140), color: .crimson, lineWidth: 3.5))
        let ellipse = try #require(ShotAnnotation.make(tool: .ellipse, start: CGPoint(x: 220, y: 130), end: CGPoint(x: 280, y: 170), color: .violet, lineWidth: 2.0))
        let line = try #require(ShotAnnotation.make(tool: .line, start: CGPoint(x: 160, y: 110), end: CGPoint(x: 240, y: 150), color: .ink, lineWidth: 3.5))
        let arrow = try #require(ShotAnnotation.make(tool: .arrow, start: CGPoint(x: 150, y: 120), end: CGPoint(x: 230, y: 160), color: .azure, lineWidth: 4))
        let freehand = try #require(ShotAnnotation.make(tool: .freehand, start: .zero, end: .zero, points: [CGPoint(x: 120, y: 100), CGPoint(x: 160, y: 130)], color: .emerald, lineWidth: 2))
        let text = ShotAnnotation(kind: .text(origin: CGPoint(x: 180, y: 150), text: "Pin", color: .white, fontSize: 18))
        let mosaic = try #require(ShotAnnotation.make(tool: .mosaic, start: CGPoint(x: 145, y: 95), end: CGPoint(x: 185, y: 135), color: .ink, lineWidth: 3.5, mosaicSeed: 777))
        let redact = try #require(ShotAnnotation.make(tool: .redact, start: CGPoint(x: 130, y: 110), end: CGPoint(x: 190, y: 150), color: .ink, lineWidth: 3))
        let spotlight = try #require(ShotAnnotation.make(tool: .spotlight, start: CGPoint(x: 170, y: 120), end: CGPoint(x: 250, y: 180), color: .ink, lineWidth: 3))
        let step = ShotAnnotation(kind: .step(center: CGPoint(x: 210, y: 170), number: 1, color: .amber, radius: 13))
        let originals = [rect, ellipse, line, arrow, freehand, text, mosaic, redact, spotlight, step]

        #expect(mosaic.isRedaction && !mosaic.rendersAboveRedaction)
        #expect(redact.isRedaction && !redact.rendersAboveRedaction)
        #expect(!spotlight.isRedaction && spotlight.rendersAboveRedaction)
        #expect(!arrow.isRedaction && arrow.rendersAboveRedaction)

        let shiftedCrop = CGPoint(x: 140, y: 90)
        let rebased = ShotCoordinateMath.rebaseAnnotations(originals, cropOrigin: shiftedCrop)
        #expect(rebased.map(\.id) == originals.map(\.id))
        #expect(rebased[0].kind == .rectangle(rect: CGRect(x: 60, y: 50, width: 60, height: 40), color: .crimson, lineWidth: 3.5))
        #expect(rebased[1].kind == .ellipse(rect: CGRect(x: 80, y: 40, width: 60, height: 40), color: .violet, lineWidth: 2.0))
        #expect(rebased[2].kind == .line(start: CGPoint(x: 20, y: 20), end: CGPoint(x: 100, y: 60), color: .ink, lineWidth: 3.5))
        #expect(rebased[6].kind == .mosaic(rect: CGRect(x: 5, y: 5, width: 40, height: 40), blockSize: 6, seed: 777))
        #expect(rebased[7].kind == .redact(rect: CGRect(x: -10, y: 20, width: 60, height: 40), color: .ink))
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
            // Secure mosaic synthesizes border-derived tiles over the Red | Green boundary without reading interior pixels.
            ShotAnnotation(kind: .mosaic(rect: CGRect(x: 84, y: 16, width: 32, height: 24), blockSize: 16, seed: 0x1234_5678)),
            ShotAnnotation(kind: .redact(rect: CGRect(x: 30, y: 16, width: 30, height: 24), color: .ink)),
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

        // 4) Solid ink redact overwrites pure red inside (30..<60, 16..<40) -> cropped (10..<40, 6..<30).
        let redactedPixel = try #require(ShotCoordinateMath.samplePixelColor(from: cropped, x: 25, y: 18))
        #expect(redactedPixel.red < 0.15 && redactedPixel.green < 0.15 && redactedPixel.blue < 0.18)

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

        // Narrow `ShotOverlayDrawing.drawPill` must clip/truncate overflowing text strictly within the pill bounds.
        let narrowBounds = CGRect(x: 0, y: 0, width: 64, height: 48)
        let pillContext = try #require(ShotCoordinateMath.makeRGBAContext(width: 64, height: 48))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: pillContext, flipped: false)
        ShotOverlayDrawing.drawPill(
            "Opacity 80%",
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: NSColor.white,
            ],
            origin: { size in CGPoint(x: narrowBounds.midX - size.width / 2, y: 12) },
            horizontalPadding: 9,
            height: 24,
            cornerRadius: 12,
            in: narrowBounds,
            context: pillContext
        )
        NSGraphicsContext.restoreGraphicsState()
        let pillImage = try #require(pillContext.makeImage())
        // Pill spans x = 10..<54, y = 12..<36; pixels outside right margin (x = 58) must stay transparent.
        for sampleY in stride(from: 14, through: 34, by: 4) {
            let outsideRight = try #require(ShotCoordinateMath.samplePixelColor(from: pillImage, x: 58, y: sampleY))
            #expect(outsideRight.alpha < 0.01)
        }
        let insidePill = try #require(ShotCoordinateMath.samplePixelColor(from: pillImage, x: 32, y: 24))
        #expect(insidePill.alpha > 0.7)
    }

    @Test func secureMosaicAndSolidRedactHaveZeroInteriorLeakage() throws {
        func rgbaBytes(of image: CGImage) throws -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            let ctx = try #require(CGContext(
                data: &bytes,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width * 4,
                space: ShotCoordinateMath.sRGB,
                bitmapInfo: bitmapInfo
            ))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return bytes
        }

        func makeCanvas(
            width: Int,
            height: Int,
            background: CGColor,
            paint: (CGContext) -> Void
        ) throws -> CGImage {
            let ctx = try #require(ShotCoordinateMath.makeRGBAContext(width: width, height: height))
            ctx.setFillColor(background)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            paint(ctx)
            return try #require(ctx.makeImage())
        }

        // 1) Bit-for-bit zero interior leakage for secure pseudo-mosaic on light UI background.
        let targetRect = CGRect(x: 40, y: 30, width: 120, height: 48)
        let quartzTarget = CGRect(x: 40, y: 120 - 78, width: 120, height: 48)
        let whiteBG = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

        let secretA = try makeCanvas(width: 200, height: 120, background: whiteBG) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.05, blue: 0.05, alpha: 1))
            ctx.fill(quartzTarget)
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 44, y: quartzTarget.minY + 8, width: 112, height: 12))
        }
        let secretB = try makeCanvas(width: 200, height: 120, background: whiteBG) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0.05, green: 0.85, blue: 0.95, alpha: 1))
            ctx.fill(quartzTarget)
            ctx.setFillColor(CGColor(srgbRed: 1, green: 0.9, blue: 0.1, alpha: 1))
            ctx.fill(CGRect(x: 50, y: quartzTarget.minY + 24, width: 90, height: 16))
        }

        let mosaicAnnotation = ShotAnnotation(kind: .mosaic(rect: targetRect, blockSize: 10, seed: 0xDEAD_BEEF_CAFE_BABE))
        let mosaicOutA = ShotRenderer.render(baseImage: secretA, scaleFactor: 2.0, annotations: [mosaicAnnotation])
        let mosaicOutB = ShotRenderer.render(baseImage: secretB, scaleFactor: 2.0, annotations: [mosaicAnnotation])
        let mosaicBytesA = try rgbaBytes(of: mosaicOutA)
        let mosaicBytesB = try rgbaBytes(of: mosaicOutB)
        #expect(mosaicBytesA == mosaicBytesB)

        // Verify tiles inside targetRect are strictly opaque, non-flat (adaptive contrast on white), and outside is untouched.
        var distinctRGB = Set<UInt32>()
        for y in 30..<78 {
            for x in 40..<160 {
                let idx = (y * 200 + x) * 4
                #expect(mosaicBytesA[idx + 3] == 255)
                let rgb = (UInt32(mosaicBytesA[idx]) << 16) | (UInt32(mosaicBytesA[idx + 1]) << 8) | UInt32(mosaicBytesA[idx + 2])
                distinctRGB.insert(rgb)
            }
        }
        #expect(distinctRGB.count >= 6)
        let outsidePixel = try #require(ShotCoordinateMath.samplePixelColor(from: mosaicOutA, x: 10, y: 10))
        #expect(outsidePixel.red > 0.99 && outsidePixel.green > 0.99 && outsidePixel.blue > 0.99)

        // Crop-rebased mosaic reproduces the exact same tile grid bytes (zero phase shift across crop/rebase).
        let cropOrigin = CGPoint(x: 20, y: 15)
        let croppedSlice = try #require(secretA.cropping(to: CGRect(x: cropOrigin.x, y: cropOrigin.y, width: 160, height: 90)))
        let rebasedMosaic = ShotCoordinateMath.rebaseAnnotations([mosaicAnnotation], cropOrigin: cropOrigin)
        let rebasedOut = ShotRenderer.render(baseImage: croppedSlice, scaleFactor: 2.0, annotations: rebasedMosaic)
        let directCropped = ShotRenderer.render(
            baseImage: secretA,
            scaleFactor: 2.0,
            cropRect: CGRect(x: cropOrigin.x, y: cropOrigin.y, width: 160, height: 90),
            annotations: [mosaicAnnotation]
        )
        #expect(try rgbaBytes(of: rebasedOut) == rgbaBytes(of: directCropped))

        // 2) Overlapping and touching redactions never read pixels from each other's interiors.
        let r1 = CGRect(x: 30, y: 20, width: 64, height: 36)
        let r2 = CGRect(x: 78, y: 32, width: 64, height: 36) // overlaps r1
        let r3 = CGRect(x: 94, y: 20, width: 52, height: 36) // touches r1 right edge
        let overlapAnnotations: [ShotAnnotation] = [
            ShotAnnotation(kind: .mosaic(rect: r1, blockSize: 8, seed: 101)),
            ShotAnnotation(kind: .mosaic(rect: r2, blockSize: 10, seed: 202)),
            ShotAnnotation(kind: .redact(rect: r3, color: .ink)),
        ]
        let overlapA = try makeCanvas(width: 200, height: 120, background: whiteBG) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0.9, green: 0.1, blue: 0.1, alpha: 1))
            for r in [r1, r2, r3] {
                ctx.fill(CGRect(x: r.minX, y: 120 - r.maxY, width: r.width, height: r.height))
            }
        }
        let overlapB = try makeCanvas(width: 200, height: 120, background: whiteBG) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.2, blue: 0.95, alpha: 1))
            for r in [r1, r2, r3] {
                ctx.fill(CGRect(x: r.minX, y: 120 - r.maxY, width: r.width, height: r.height))
            }
        }
        let overlapOutA = ShotRenderer.render(baseImage: overlapA, scaleFactor: 2.0, annotations: overlapAnnotations)
        let overlapOutB = ShotRenderer.render(baseImage: overlapB, scaleFactor: 2.0, annotations: overlapAnnotations)
        #expect(try rgbaBytes(of: overlapOutA) == rgbaBytes(of: overlapOutB))

        // 3) Full-canvas mosaic (zero exterior border pixels) falls back cleanly with zero leakage.
        let fullRed = try makeCanvas(width: 80, height: 60, background: CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)) { _ in }
        let fullBlue = try makeCanvas(width: 80, height: 60, background: CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)) { _ in }
        let fullMosaic = ShotAnnotation(kind: .mosaic(rect: CGRect(x: 0, y: 0, width: 80, height: 60), blockSize: 8, seed: 0xABCD))
        let fullOutRed = ShotRenderer.render(baseImage: fullRed, scaleFactor: 2.0, annotations: [fullMosaic])
        let fullOutBlue = ShotRenderer.render(baseImage: fullBlue, scaleFactor: 2.0, annotations: [fullMosaic])
        #expect(try rgbaBytes(of: fullOutRed) == rgbaBytes(of: fullOutBlue))

        // 4) Adaptive contrast on pure black dark-mode UI + distinct seeds produce distinct tile grids.
        let pureBlack = try makeCanvas(width: 120, height: 80, background: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)) { _ in }
        let darkSeed1 = ShotRenderer.render(
            baseImage: pureBlack,
            scaleFactor: 2.0,
            annotations: [ShotAnnotation(kind: .mosaic(rect: CGRect(x: 20, y: 20, width: 80, height: 40), blockSize: 8, seed: 1))]
        )
        let darkSeed2 = ShotRenderer.render(
            baseImage: pureBlack,
            scaleFactor: 2.0,
            annotations: [ShotAnnotation(kind: .mosaic(rect: CGRect(x: 20, y: 20, width: 80, height: 40), blockSize: 8, seed: 2))]
        )
        let darkBytes1 = try rgbaBytes(of: darkSeed1)
        let darkBytes2 = try rgbaBytes(of: darkSeed2)
        #expect(darkBytes1 != darkBytes2)
        var maxDarkLuma: UInt8 = 0
        for y in 20..<60 {
            for x in 20..<100 {
                let idx = (y * 120 + x) * 4
                #expect(darkBytes1[idx + 3] == 255)
                maxDarkLuma = max(maxDarkLuma, darkBytes1[idx])
            }
        }
        #expect(maxDarkLuma >= 20)

        // 5) Solid redact forces unconditional alpha = 1.0 with zero interior leakage or edge bleed.
        let translucentInk = ShotColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 0.25)
        let redactAnnotation = ShotAnnotation(kind: .redact(rect: targetRect, color: translucentInk))
        let redactOutA = ShotRenderer.render(baseImage: secretA, scaleFactor: 2.0, annotations: [redactAnnotation])
        let redactOutB = ShotRenderer.render(baseImage: secretB, scaleFactor: 2.0, annotations: [redactAnnotation])
        let redactBytesA = try rgbaBytes(of: redactOutA)
        let redactBytesB = try rgbaBytes(of: redactOutB)
        #expect(redactBytesA == redactBytesB)

        let sampleOffset = (30 * 200 + 40) * 4
        let expectedR = redactBytesA[sampleOffset]
        let expectedG = redactBytesA[sampleOffset + 1]
        let expectedB = redactBytesA[sampleOffset + 2]
        #expect(abs(Int(expectedR) - 31) <= 2)
        #expect(abs(Int(expectedG) - 33) <= 2)
        #expect(abs(Int(expectedB) - 41) <= 2)
        for y in 30..<78 {
            for x in 40..<160 {
                let idx = (y * 200 + x) * 4
                #expect(redactBytesA[idx] == expectedR)
                #expect(redactBytesA[idx + 1] == expectedG)
                #expect(redactBytesA[idx + 2] == expectedB)
                #expect(redactBytesA[idx + 3] == 255)
            }
        }

        // Optional visual verification sheet when dumping preview snapshots.
        if let dumpDir = ProcessInfo.processInfo.environment["SOFTLIVE_DUMP_SHOT_PREVIEW_DIR"], !dumpDir.isEmpty {
            let sheet = try makeCanvas(width: 680, height: 340, background: CGColor(srgbRed: 0.97, green: 0.975, blue: 0.985, alpha: 1)) { ctx in
                // Panel 1: Light UI card (top-left)
                ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
                ctx.fill(CGRect(x: 20, y: 180, width: 300, height: 140))
                ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.14, blue: 0.18, alpha: 1))
                ctx.fill(CGRect(x: 40, y: 274, width: 180, height: 14))
                ctx.fill(CGRect(x: 40, y: 226, width: 220, height: 14))

                // Panel 2: Dark terminal card (top-right)
                ctx.setFillColor(CGColor(srgbRed: 0.11, green: 0.12, blue: 0.15, alpha: 1))
                ctx.fill(CGRect(x: 360, y: 180, width: 300, height: 140))
                ctx.setFillColor(CGColor(srgbRed: 0.35, green: 0.88, blue: 0.52, alpha: 1))
                ctx.fill(CGRect(x: 380, y: 274, width: 190, height: 14))
                ctx.fill(CGRect(x: 380, y: 226, width: 230, height: 14))

                // Panel 3: WeChat-like green bubble (bottom-left)
                ctx.setFillColor(CGColor(srgbRed: 0.58, green: 0.92, blue: 0.41, alpha: 1))
                ctx.fill(CGRect(x: 20, y: 20, width: 300, height: 140))
                ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.12, blue: 0.08, alpha: 1))
                ctx.fill(CGRect(x: 40, y: 112, width: 200, height: 14))
                ctx.fill(CGRect(x: 40, y: 64, width: 220, height: 14))

                // Panel 4: Split colorful panel (bottom-right)
                ctx.setFillColor(CGColor(srgbRed: 0.18, green: 0.48, blue: 0.86, alpha: 1))
                ctx.fill(CGRect(x: 360, y: 20, width: 150, height: 140))
                ctx.setFillColor(CGColor(srgbRed: 0.93, green: 0.45, blue: 0.36, alpha: 1))
                ctx.fill(CGRect(x: 510, y: 20, width: 150, height: 140))
            }
            let demoAnnotations: [ShotAnnotation] = [
                // Top row per card: Secure Mosaic (fixed 6 pt fine grain); Bottom row per card: Solid Redact
                ShotAnnotation(kind: .mosaic(rect: CGRect(x: 36, y: 46, width: 240, height: 34), blockSize: 6, seed: 0x1111_2222)),
                ShotAnnotation(kind: .redact(rect: CGRect(x: 36, y: 94, width: 240, height: 34), color: .ink)),
                ShotAnnotation(kind: .mosaic(rect: CGRect(x: 376, y: 46, width: 240, height: 34), blockSize: 6, seed: 0x3333_4444)),
                ShotAnnotation(kind: .redact(rect: CGRect(x: 376, y: 94, width: 240, height: 34), color: .white)),
                ShotAnnotation(kind: .mosaic(rect: CGRect(x: 36, y: 206, width: 240, height: 34), blockSize: 6, seed: 0x5555_6666)),
                ShotAnnotation(kind: .redact(rect: CGRect(x: 36, y: 254, width: 240, height: 34), color: .ink)),
                ShotAnnotation(kind: .mosaic(rect: CGRect(x: 376, y: 206, width: 240, height: 34), blockSize: 6, seed: 0x7777_8888)),
                ShotAnnotation(kind: .redact(rect: CGRect(x: 376, y: 254, width: 240, height: 34), color: .ink)),
            ]
            let renderedSheet = ShotRenderer.render(baseImage: sheet, scaleFactor: 2.0, annotations: demoAnnotations)
            let png = try #require(ShotRenderer.encode(renderedSheet, format: .png, scaleFactor: 2.0))
            let dirURL = URL(filePath: dumpDir, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            try png.write(to: dirURL.appending(path: "secure_redaction_samples.png"))
        }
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
        #expect(FileManager.default.fileExists(atPath: first.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: second.path(percentEncoded: false)))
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
            // Initial defaults match the macOS-safe ⌘⇧1 / ⌘⇧2 / ⌘⇧7 / ⌘⇧6 bundle.
            #expect(ShotShortcutPreset.macOSCompatible.bindings.count == 4)
            #expect(ShotShortcutPreset.macOSCompatible.summary == "⌘⇧1 · ⌘⇧2 · ⌘⇧7 · ⌘⇧6")
            #expect(ShotShortcutPreset.leftHand.summary == "⌥A · ⌥S · ⌥D · ⌥R")
            #expect(ShotShortcutPreset.replaceSystem.summary == "⌘⇧4 · ⌘⇧5 · ⌘⇧7 · ⌘⇧6")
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
        #expect(ShotSystemHotkeyInterceptor.match(keyCode: 21, flags: cmdShift) == .triggerSoftLiveShot)   // ⌘⇧4
        #expect(ShotSystemHotkeyInterceptor.match(keyCode: 23, flags: cmdShift) == .triggerSoftLiveRecord) // ⌘⇧5
        #expect(ShotSystemHotkeyInterceptor.match(keyCode: 20, flags: cmdShift) == .suppress)              // ⌘⇧3
        #expect(ShotSystemHotkeyInterceptor.match(keyCode: 20, flags: ctrlCmdShift) == .suppress)          // ⌃⌘⇧3
        #expect(ShotSystemHotkeyInterceptor.match(keyCode: 21, flags: ctrlCmdShift) == .suppress)          // ⌃⌘⇧4
        #expect(ShotSystemHotkeyInterceptor.match(keyCode: 18, flags: cmdShift) == nil)                    // ⌘⇧1
        #expect(ShotSystemHotkeyInterceptor.match(keyCode: 8, flags: .maskCommand) == nil)                 // ⌘C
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
            let quickAccessImageDocs: () -> [ShotDocument] = {
                controller.quickAccessItems.compactMap { item in
                    if case .image(let doc) = item { return doc }
                    return nil
                }
            }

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
            #expect(controller.quickAccessItems.count == 1)
            let firstDoc = try #require(quickAccessImageDocs().first)
            #expect(firstDoc.annotations == [note])
            #expect(firstDoc.beautify == beautify)

            // Studio open/close retains document in quickAccessItems.
            controller.openEditor(for: firstDoc)
            #expect(controller.editingDocument?.id == firstDoc.id)
            controller.closeEditor()
            #expect(controller.editingDocument == nil)
            #expect(quickAccessImageDocs().contains(where: { $0.id == firstDoc.id }))

            // Pinning removes from Quick Access and deduplicates repeated pins.
            controller.pinDocument(firstDoc)
            #expect(controller.pinnedDocuments.map(\.id) == [firstDoc.id])
            #expect(controller.quickAccessItems.isEmpty)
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
            #expect(controller.quickAccessItems.isEmpty)
            #expect(NSPasteboard.general.data(forType: .png) != nil)

            // 3) Immediate `.save` writes file into configured save directory without pushing into Quick Access.
            controller.completeInteractiveCapture(
                image: base,
                scaleFactor: 2.0,
                selection: selection,
                beautify: ShotBeautifyConfig(),
                immediateAction: .save
            )
            #expect(controller.quickAccessItems.isEmpty)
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
            #expect(controller.quickAccessItems.isEmpty)

            // 5) `.followPreference` honors `.copyOnly`, `.saveOnly`, and `.copyAndSave`.
            prefs.shotAfterCaptureAction = .copyOnly
            NSPasteboard.general.clearContents()
            controller.completeInteractiveCapture(image: base, scaleFactor: 2.0, selection: selection, beautify: ShotBeautifyConfig())
            #expect(NSPasteboard.general.data(forType: .png) != nil)
            #expect(controller.quickAccessItems.isEmpty)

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

            // 6) Quick Access stack caps cleanly at `ShotController.maxQuickAccessItems == 3`.
            #expect(ShotController.maxQuickAccessItems == 3)
            prefs.shotAfterCaptureAction = .overlay
            for _ in 0..<5 {
                controller.completeInteractiveCapture(
                    image: base,
                    scaleFactor: 2.0,
                    selection: selection,
                    beautify: ShotBeautifyConfig()
                )
            }
            #expect(controller.quickAccessItems.count == ShotController.maxQuickAccessItems)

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

        // String-stored numeric values (e.g. `defaults write ... 90` without `-int`/`-float`) still decode cleanly.
        defaults.set("90", forKey: "monitorCPUAlertThreshold")
        defaults.set("1", forKey: "monitorSampleInterval")
        defaults.set("60", forKey: "shotRecordFPS")
        defaults.set("24", forKey: "shotRecordGIFFPS")
        let coerced = Preferences(defaults: defaults)
        #expect(coerced.monitorCPUAlertThreshold == .high)
        #expect(coerced.monitorSampleInterval == .fast)
        #expect(coerced.shotRecordFPS == .fps60)
        #expect(coerced.shotRecordGIFFPS == .fps24)

        defaults.set("not-a-number", forKey: "monitorCPUAlertThreshold")
        defaults.set("not-a-number", forKey: "monitorSampleInterval")
        let fallbackOnInvalidString = Preferences(defaults: defaults)
        #expect(fallbackOnInvalidString.monitorCPUAlertThreshold == .standard)
        #expect(fallbackOnInvalidString.monitorSampleInterval == .standard)

        #expect(PathUtilities.abbreviatedPath("/Users/alice/Desktop/", homePath: "/Users/alice/") == "~/Desktop")
        #expect(PathUtilities.abbreviatedPath("/Users/alice/", homePath: "/Users/alice/") == "~")
        #expect(PathUtilities.abbreviatedPath("/tmp/shots/", homePath: "/Users/alice/") == "/tmp/shots")

        try withRestoredShortcuts {
            ShotShortcuts.resetToDefaults()

            let shot = ShotController(preferences: prefs)
            let menu = AppMenu(model: PlaybackModel(sources: []), preferences: prefs, shotController: shot)
            menu.menuNeedsUpdate(menu.menu)
            let shotParent = try #require(menu.menu.items.first { $0.title == "Shot" })
            let submenu = try #require(shotParent.submenu)
            #expect(submenu.items.count == 4)
            #expect(submenu.items[0].keyEquivalent == "1")
            #expect(submenu.items[0].keyEquivalentModifierMask == [.command, .shift])
            #expect(submenu.items[1].keyEquivalent == "7")
            #expect(submenu.items[1].keyEquivalentModifierMask == [.command, .shift])
            #expect(submenu.items[1].isEnabled)
            #expect(submenu.items[2].keyEquivalent == "2")
            #expect(submenu.items[2].keyEquivalentModifierMask == [.command, .shift])
            #expect(submenu.items[2].isEnabled)
            #expect(submenu.items[3].keyEquivalent == "6")
            #expect(!submenu.items[3].isEnabled) // Repeat last selection disabled until a capture completes.

            // Main menu exposes a standard Edit menu so VisionKit Live Text & inline text fields support ⌘C / ⌘A.
            let mainMenu = menu.makeMainMenu()
            let editMenu = try #require(mainMenu.items.compactMap(\.submenu).first { submenu in
                submenu.items.contains { $0.action == #selector(NSText.copy(_:)) && $0.keyEquivalent == "c" }
            })
            #expect(editMenu.items.contains { $0.action == #selector(NSText.selectAll(_:)) && $0.keyEquivalent == "a" })
        }
    }

    // MARK: - Screen Recording Core, Pause/Resume Timing & Media Export

    @Test func recordingTimeMapperExcisesPausesAndAlignsRecordingGeometry() throws {
        var mapper = ShotRecordingTimeMapper()
        let t: (Double) -> CMTime = { CMTime(seconds: $0, preferredTimescale: 1_000) }

        // Audio arriving before the first video frame is dropped; pause before frame 0 adds no offset.
        let earlyAudio = mapper.map(rawPTS: t(9.9), stream: .systemAudio)
        #expect(earlyAudio == nil)
        mapper.pause(at: t(9.95))
        mapper.resume(at: t(10.0))

        // First video frame anchors timeline to 0.0s.
        let frame0 = mapper.map(rawPTS: t(10.0), stream: .video)
        #expect(frame0?.seconds == 0.0)
        let frame1Raw = mapper.map(rawPTS: t(10.5), stream: .video)
        let frame1 = try #require(frame1Raw)
        #expect(abs(frame1.seconds - 0.5) < 0.001)
        let audio1Raw = mapper.map(rawPTS: t(10.52), stream: .systemAudio)
        let audio1 = try #require(audio1Raw)
        #expect(abs(audio1.seconds - 0.52) < 0.001)

        // Pause for 5.0s: samples during pause are dropped; resumed video/audio shift cleanly by -5.0s.
        mapper.pause(at: t(10.6))
        let pausedVideo = mapper.map(rawPTS: t(12.0), stream: .video)
        let pausedAudio = mapper.map(rawPTS: t(12.0), stream: .systemAudio)
        #expect(pausedVideo == nil)
        #expect(pausedAudio == nil)
        mapper.resume(at: t(15.6))

        let resumedVideoRaw = mapper.map(rawPTS: t(15.7), stream: .video)
        let resumedAudioRaw = mapper.map(rawPTS: t(15.7), stream: .systemAudio)
        let resumedVideo = try #require(resumedVideoRaw)
        let resumedAudio = try #require(resumedAudioRaw)
        #expect(abs(resumedVideo.seconds - 0.7) < 0.001)
        #expect(abs(resumedAudio.seconds - 0.7) < 0.001)

        // Second pause for 2.5s accumulates totalPausedDuration = 7.5s; non-monotonic samples are dropped.
        mapper.pause(at: t(16.0))
        mapper.resume(at: t(18.5))
        let staleFrame = mapper.map(rawPTS: t(18.0), stream: .video)
        #expect(staleFrame == nil) // Stale pre-resume frame maps to 0.5 <= 0.7.
        let secondResumeRaw = mapper.map(rawPTS: t(18.6), stream: .video, sampleDuration: t(0.033))
        let secondResume = try #require(secondResumeRaw)
        #expect(abs(secondResume.seconds - 1.1) < 0.001)
        #expect(abs(mapper.recordedDuration - 1.133) < 0.01)

        // Display-local sourceRect mapping & encoder dimension alignment (even + 4096 H.264 cap vs HEVC).
        let secondaryDisplay = CGRect(x: 1440, y: -300, width: 1920, height: 1080)
        let region = CGRect(x: 1540, y: 580, width: 200, height: 100)
        #expect(ShotCoordinateMath.displayLocalSourceRect(screenRect: region, displayFrame: secondaryDisplay) == CGRect(x: 100, y: 100, width: 200, height: 100))

        let h264Studio5K = ShotRecordingEngine.alignedVideoDimensions(logicalSize: CGSize(width: 2560, height: 1440), scaleFactor: 2.0, codec: .h264)
        #expect(h264Studio5K.width == 4096 && h264Studio5K.height == 2304)
        let hevcStudio5K = ShotRecordingEngine.alignedVideoDimensions(logicalSize: CGSize(width: 2560, height: 1440), scaleFactor: 2.0, codec: .hevc)
        #expect(hevcStudio5K.width == 5120 && hevcStudio5K.height == 2880)
        let oddRegion = ShotRecordingEngine.alignedVideoDimensions(logicalSize: CGSize(width: 101, height: 75), scaleFactor: 1.0, codec: .h264)
        #expect(oddRegion.width % 2 == 0 && oddRegion.height % 2 == 0)
    }

    @Test func mediaExporterTrimsMP4AndExportsScaledAnimatedGIF() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "SoftLiveRecordingExportTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sourceURL = tempDir.appending(path: "source.mp4")
        try await synthesizeTestMP4(at: sourceURL, width: 640, height: 360, fps: 30, durationSeconds: 1.0)

        // 1) Trim [0.2s, 0.8s] to MP4 and verify trimmed duration ~0.6s.
        let trimmedMP4URL = tempDir.appending(path: "trimmed.mp4")
        _ = try await ShotMediaExporter.exportMP4(
            sourceURL: sourceURL,
            trimRange: 0.2...0.8,
            codec: .h264,
            to: trimmedMP4URL
        )
        let trimmedDuration = try await AVURLAsset(url: trimmedMP4URL).load(.duration).seconds
        #expect(trimmedDuration >= 0.48 && trimmedDuration <= 0.72)

        // 2) Export [0.2s, 0.8s] to animated GIF scaled to 320px width and verify header, frame count, and size.
        let gifURL = tempDir.appending(path: "clip.gif")
        _ = try await ShotMediaExporter.exportGIF(
            sourceURL: sourceURL,
            trimRange: 0.2...0.8,
            fps: 12,
            maxWidth: 320,
            to: gifURL
        )
        let gifData = try Data(contentsOf: gifURL)
        let gifHeader = String(decoding: gifData.prefix(6), as: UTF8.self)
        #expect(gifHeader == "GIF89a" || gifHeader == "GIF87a")
        let gifSource = try #require(CGImageSourceCreateWithURL(gifURL as CFURL, nil))
        let gifFrames = CGImageSourceGetCount(gifSource)
        #expect(gifFrames >= 5)
        let gifProps = try #require(CGImageSourceCopyProperties(gifSource, nil) as? [CFString: Any])
        let gifDict = try #require(gifProps[kCGImagePropertyGIFDictionary] as? [CFString: Any])
        #expect((gifDict[kCGImagePropertyGIFLoopCount] as? Int) == 0)
        let firstGIFFrame = try #require(CGImageSourceCreateImageAtIndex(gifSource, 0, nil))
        #expect(firstGIFFrame.width == 320)
        #expect(firstGIFFrame.height == 180)

        // 3) Thumbnail, filmstrip, and collision-safe save filename.
        let thumb = await ShotMediaExporter.generateThumbnail(for: sourceURL, at: 0.3)
        #expect(thumb != nil)
        let filmstrip = await ShotMediaExporter.generateFilmstrip(for: sourceURL, count: 4, targetHeight: 48)
        #expect(filmstrip.count == 4)

        let fixedDate = Date(timeIntervalSince1970: 1_765_000_000)
        let saved1 = try ShotMediaExporter.saveMedia(from: gifURL, format: .gif, to: tempDir, date: fixedDate)
        let saved2 = try ShotMediaExporter.saveMedia(from: gifURL, format: .gif, to: tempDir, date: fixedDate)
        #expect(saved1.lastPathComponent.hasPrefix("SoftLive Recording "))
        #expect(saved2.lastPathComponent.contains("(2).gif"))
    }

    @Test func recordingPreferencesPersistRoundTrip() throws {
        let suite = "dev.softlive.ShotRecordingPrefsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefs = Preferences(defaults: defaults)
        #expect(prefs.shotRecordFormat == .mp4)
        #expect(prefs.shotRecordCodec == .h264)
        #expect(prefs.shotRecordFPS == .fps30)
        #expect(prefs.shotRecordGIFFPS == .fps15)
        #expect(prefs.shotRecordGIFScale == .standard720)
        #expect(prefs.shotRecordSystemAudio)
        #expect(!prefs.shotRecordMicrophone)
        #expect(!prefs.shotRecordClickHighlight)
        #expect(!prefs.shotRecordKeystrokes)
        #expect(!prefs.shotRecordHideDesktopIcons)

        prefs.shotRecordFormat = .gif
        prefs.shotRecordCodec = .hevc
        prefs.shotRecordFPS = .fps60
        prefs.shotRecordGIFFPS = .fps24
        prefs.shotRecordGIFScale = .compact480
        prefs.shotRecordSystemAudio = false
        prefs.shotRecordMicrophone = true
        prefs.shotRecordClickHighlight = true
        prefs.shotRecordKeystrokes = true
        prefs.shotRecordHideDesktopIcons = true

        let reloaded = Preferences(defaults: defaults)
        #expect(reloaded.shotRecordFormat == .gif)
        #expect(reloaded.shotRecordCodec == .hevc)
        #expect(reloaded.shotRecordFPS == .fps60)
        #expect(reloaded.shotRecordGIFFPS == .fps24)
        #expect(reloaded.shotRecordGIFScale == .compact480)
        #expect(!reloaded.shotRecordSystemAudio)
        #expect(reloaded.shotRecordMicrophone)
        #expect(reloaded.shotRecordClickHighlight)
        #expect(reloaded.shotRecordKeystrokes)
        #expect(reloaded.shotRecordHideDesktopIcons)

        let controller = ShotController(preferences: reloaded)
        #expect(controller.activeRecordingOptions == ShotRecordingOptions(
            format: .gif,
            codec: .hevc,
            fps: .fps60,
            gifFPS: .fps24,
            gifScale: .compact480,
            includeSystemAudio: false,
            includeMicrophone: true,
            showClickHighlight: true,
            showKeystrokes: true,
            hideDesktopIcons: true
        ))

        // Corrupt raw UserDefaults values fall back cleanly to safe defaults on load.
        defaults.set("avi", forKey: "shotRecordFormat")
        defaults.set("vp9", forKey: "shotRecordCodec")
        defaults.set(144, forKey: "shotRecordFPS")
        defaults.set(99, forKey: "shotRecordGIFFPS")
        defaults.set("8k", forKey: "shotRecordGIFScale")
        let fallback = Preferences(defaults: defaults)
        #expect(fallback.shotRecordFormat == .mp4)
        #expect(fallback.shotRecordCodec == .h264)
        #expect(fallback.shotRecordFPS == .fps30)
        #expect(fallback.shotRecordGIFFPS == .fps15)
        #expect(fallback.shotRecordGIFScale == .standard720)
    }

    @Test func appMenuReflectsLiveRecordingStatesBilinguallyAndDisablesScreenshotItems() throws {
        let suite = "dev.softlive.ShotMenuRecordingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        try withRestoredLanguage {
            try withRestoredShortcuts {
                ShotShortcuts.resetToDefaults()

                let prefs = Preferences(defaults: defaults)
                let shot = ShotController(preferences: prefs)
                defer { shot.cancelRecording() }

                // Seed `lastSelection` so `repeatItem` is enabled whenever screenshots are permitted.
                let base = try makeQuadrantImage(width: 40, height: 40)
                shot.completeInteractiveCapture(
                    image: base,
                    scaleFactor: 2.0,
                    selection: ShotSelection(rect: CGRect(x: 10, y: 10, width: 40, height: 40), displayID: 1),
                    beautify: ShotBeautifyConfig()
                )
                #expect(shot.lastSelection != nil)

                let menu = AppMenu(model: PlaybackModel(sources: []), preferences: prefs, shotController: shot)

                let shotItems: (ShotRecordingState, AppLanguage) throws -> (
                    area: NSMenuItem,
                    scroll: NSMenuItem,
                    record: NSMenuItem,
                    repeatItem: NSMenuItem,
                    submenu: NSMenu
                ) = { state, language in
                    prefs.language = language
                    shot.setRecordingStateForTesting(state)
                    menu.menuNeedsUpdate(menu.menu)
                    let shotParent = try #require(menu.menu.items.first { $0.title == "Shot" })
                    let submenu = try #require(shotParent.submenu)
                    #expect(submenu.items.count == 4)
                    return (submenu.items[0], submenu.items[1], submenu.items[2], submenu.items[3], submenu)
                }

                let cases: [(ShotRecordingState, String, String, NSControl.StateValue, Bool, Bool)] = [
                    (.idle, "屏幕录制", "Screen Recording", .off, true, true),
                    (.preparing, "取消录屏准备", "Cancel Recording Prep", .on, true, true),
                    (.recording(startedAt: .now, elapsedBeforePause: 1.5), "停止录制", "Stop Recording", .on, true, false),
                    (.paused(elapsed: 4.2), "停止录制", "Stop Recording", .on, true, false),
                    (.finalizing, "正在处理录屏…", "Finalizing Recording…", .off, false, false),
                ]

                for (state, zhTitle, enTitle, expectedState, recordEnabled, screenshotEnabled) in cases {
                    let zh = try shotItems(state, .zhHans)
                    #expect(zh.record.title == zhTitle)
                    #expect(zh.record.state == expectedState)
                    #expect(zh.record.isEnabled == recordEnabled)
                    #expect(zh.record.keyEquivalent == "2")
                    #expect(zh.record.keyEquivalentModifierMask == [.command, .shift])
                    #expect(zh.area.isEnabled == screenshotEnabled)
                    #expect(zh.scroll.isEnabled == screenshotEnabled)
                    #expect(zh.repeatItem.isEnabled == screenshotEnabled)

                    let en = try shotItems(state, .en)
                    #expect(en.record.title == enTitle)
                    #expect(en.record.state == expectedState)
                    #expect(en.record.isEnabled == recordEnabled)
                    #expect(en.area.isEnabled == screenshotEnabled)
                    #expect(en.scroll.isEnabled == screenshotEnabled)
                    #expect(en.repeatItem.isEnabled == screenshotEnabled)
                }

                // Triggering `recordItem` while `.preparing` cancels recording preparation cleanly.
                var dismissedPrep = 0
                shot.onDismissRecordingPrep = { dismissedPrep += 1 }
                let prep = try shotItems(.preparing, .en)
                prep.submenu.performActionForItem(at: 2)
                #expect(shot.recordingState == .idle)
                #expect(dismissedPrep == 1)
            }
        }
    }

    @Test func recordingModelsClampRangesHandleClockSkewAndFormatDurations() {
        // ShotRecordingState flags & elapsed(at:) including negative clock skew.
        let t0 = Date(timeIntervalSince1970: 1_765_000_000)
        #expect(!ShotRecordingState.idle.isActiveSession && !ShotRecordingState.idle.isRecording && !ShotRecordingState.idle.isPaused)
        #expect(!ShotRecordingState.preparing.isActiveSession && !ShotRecordingState.preparing.isRecording)
        #expect(ShotRecordingState.finalizing.isActiveSession && !ShotRecordingState.finalizing.isRecording && !ShotRecordingState.finalizing.isPaused)
        #expect(ShotRecordingState.idle.elapsed(at: t0) == 0)
        #expect(ShotRecordingState.preparing.elapsed(at: t0) == 0)
        #expect(ShotRecordingState.finalizing.elapsed(at: t0) == 0)

        let recording = ShotRecordingState.recording(startedAt: t0, elapsedBeforePause: 3.5)
        #expect(recording.isActiveSession && recording.isRecording && !recording.isPaused)
        #expect(abs(recording.elapsed(at: t0.addingTimeInterval(2.25)) - 5.75) < 0.0001)
        #expect(abs(recording.elapsed(at: t0.addingTimeInterval(-10.0)) - 3.5) < 0.0001)
        let negRecording = ShotRecordingState.recording(startedAt: t0, elapsedBeforePause: -2.0)
        #expect(negRecording.elapsed(at: t0.addingTimeInterval(-5.0)) == 0)

        let paused = ShotRecordingState.paused(elapsed: 7.2)
        #expect(paused.isActiveSession && !paused.isRecording && paused.isPaused)
        #expect(paused.elapsed(at: t0) == 7.2)
        #expect(ShotRecordingState.paused(elapsed: -3.0).elapsed(at: t0) == 0)

        // ShotRecordingDocument init clamping & derived geometry.
        let dummyURL = URL(filePath: "/tmp/dummy-recording.mp4")
        let negativeDur = ShotRecordingDocument(
            sourceVideoURL: dummyURL,
            format: .mp4,
            duration: -4.0,
            pixelSize: CGSize(width: 800, height: 600),
            scaleFactor: 0.25,
            trimStart: 3.0,
            trimEnd: 1.0
        )
        #expect(negativeDur.duration == 0)
        #expect(negativeDur.trimStart == 0)
        #expect(negativeDur.trimEnd == 0)
        #expect(negativeDur.trimmedDuration == 0)
        #expect(negativeDur.scaleFactor == 1)
        #expect(negativeDur.logicalSize == CGSize(width: 800, height: 600))
        #expect(negativeDur.exportedURL == dummyURL)

        let clampedRanges = ShotRecordingDocument(
            sourceVideoURL: dummyURL,
            format: .gif,
            duration: 5.0,
            pixelSize: CGSize(width: 1920, height: 1080),
            scaleFactor: 2.0,
            trimStart: 8.0,
            trimEnd: 2.0
        )
        #expect(clampedRanges.trimStart == 5.0)
        #expect(clampedRanges.trimEnd == 5.0)
        #expect(clampedRanges.trimmedDuration == 0)
        #expect(clampedRanges.logicalSize == CGSize(width: 960, height: 540))

        let invertedBounds = ShotRecordingDocument(
            sourceVideoURL: dummyURL,
            format: .mp4,
            duration: 10.0,
            pixelSize: CGSize(width: 1280, height: 720),
            scaleFactor: 2.0,
            trimStart: 4.0,
            trimEnd: 2.0
        )
        #expect(invertedBounds.trimStart == 4.0)
        #expect(invertedBounds.trimEnd == 4.0)
        #expect(invertedBounds.revision == 0)
        invertedBounds.markUpdated()
        #expect(invertedBounds.revision == 1)

        // ShotRecordingTarget displayID & screenRect.
        let win = ShotWindowCandidate(windowID: 42, frame: CGRect(x: 10, y: 20, width: 300, height: 200), ownerPID: 1, windowLayer: 0)
        let regionTarget = ShotRecordingTarget.region(rect: CGRect(x: 5, y: 6, width: 100, height: 80), displayID: 7)
        let windowTarget = ShotRecordingTarget.window(candidate: win, displayID: 8)
        let displayTarget = ShotRecordingTarget.display(displayID: 9, frame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        #expect(regionTarget.displayID == 7 && regionTarget.screenRect == CGRect(x: 5, y: 6, width: 100, height: 80))
        #expect(windowTarget.displayID == 8 && windowTarget.screenRect == win.frame)
        #expect(displayTarget.displayID == 9 && displayTarget.screenRect == CGRect(x: 0, y: 0, width: 1440, height: 900))

        // ShotRecordingFormatters.formatDuration edge cases.
        #expect(ShotRecordingFormatters.formatDuration(-5.2, includeTenths: false) == "00:00")
        #expect(ShotRecordingFormatters.formatDuration(-5.2, includeTenths: true) == "00:00.0")
        #expect(ShotRecordingFormatters.formatDuration(0, includeTenths: false) == "00:00")
        #expect(ShotRecordingFormatters.formatDuration(0, includeTenths: true) == "00:00.0")
        #expect(ShotRecordingFormatters.formatDuration(59.96, includeTenths: false) == "00:59")
        #expect(ShotRecordingFormatters.formatDuration(59.96, includeTenths: true) == "01:00.0")
        #expect(ShotRecordingFormatters.formatDuration(125.4, includeTenths: false) == "02:05")
        #expect(ShotRecordingFormatters.formatDuration(125.4, includeTenths: true) == "02:05.4")
        #expect(ShotRecordingFormatters.formatDuration(3661.0, includeTenths: false) == "61:01")
    }

    @Test func localizedErrorsExposeBilingualMessagesAndNonisolatedFallback() async {
        let savedLanguage = L10n.language
        defer { L10n.language = savedLanguage }

        let captureErr = ShotCaptureError.permissionDenied
        let recordErr = ShotRecordingError.exportFailed("disk full")

        L10n.language = .zhHans
        #expect(captureErr.localizedMessage == "需要「屏幕录制」权限才能截图")
        #expect(captureErr.errorDescription == captureErr.localizedMessage)
        #expect(recordErr.localizedMessage == "导出失败：disk full")
        #expect(recordErr.errorDescription == recordErr.localizedMessage)

        // Background-thread `errorDescription` uses the nonisolated English fallback without touching MainActor `L10n`.
        let bgDescriptions = await Task.detached {
            (captureErr.errorDescription, recordErr.errorDescription)
        }.value
        #expect(bgDescriptions.0 == "Screen Recording permission is required to capture.")
        #expect(bgDescriptions.1 == "Export failed: disk full")

        L10n.language = .en
        #expect(captureErr.localizedMessage == "Screen Recording permission is required to capture.")
        #expect(recordErr.localizedMessage == "Export failed: disk full")
    }

    @Test func recordingTimeMapperAndEngineHandleEdgeCases() throws {
        var mapper = ShotRecordingTimeMapper()
        let t: (Double) -> CMTime = { CMTime(seconds: $0, preferredTimescale: 1_000) }

        // Invalid/indefinite times and pre-anchor microphone/tail calls are rejected.
        let invalidVideo = mapper.map(rawPTS: .invalid, stream: .video)
        let indefiniteVideo = mapper.map(rawPTS: .indefinite, stream: .video)
        let infiniteVideo = mapper.map(rawPTS: .positiveInfinity, stream: .video)
        let earlyMic = mapper.map(rawPTS: t(9.5), stream: .microphone)
        let earlyTail = mapper.recordVideoTail(at: t(0.5))
        #expect(invalidVideo == nil)
        #expect(indefiniteVideo == nil)
        #expect(infiniteVideo == nil)
        #expect(earlyMic == nil)
        #expect(!earlyTail)

        // Spurious resume while not paused is a no-op.
        mapper.resume(at: t(10.0))
        #expect(mapper.totalPausedDuration == .zero)

        // Anchor timeline at 10.0s.
        let anchorVideo = mapper.map(rawPTS: t(10.0), stream: .video)
        #expect(anchorVideo == .zero)
        #expect(mapper.lastVideoPTS == .zero)

        // Audio arriving with rawPTS < startTime is dropped; duplicate equal PTS on same stream is dropped.
        let earlySys = mapper.map(rawPTS: t(9.99), stream: .systemAudio)
        let earlyMicPost = mapper.map(rawPTS: t(9.99), stream: .microphone)
        let dupVideo = mapper.map(rawPTS: t(10.0), stream: .video)
        #expect(earlySys == nil)
        #expect(earlyMicPost == nil)
        #expect(dupVideo == nil)

        // Independent microphone vs systemAudio streams accept identical mapped timestamps independently.
        let sysARaw = mapper.map(rawPTS: t(10.2), stream: .systemAudio)
        let micARaw = mapper.map(rawPTS: t(10.2), stream: .microphone)
        let sysA = try #require(sysARaw)
        let micA = try #require(micARaw)
        #expect(abs(sysA.seconds - 0.2) < 0.001)
        #expect(abs(micA.seconds - 0.2) < 0.001)
        let dupMic = mapper.map(rawPTS: t(10.2), stream: .microphone)
        #expect(dupMic == nil) // duplicate equal PTS dropped
        let micBRaw = mapper.map(rawPTS: t(10.35), stream: .microphone)
        let micB = try #require(micBRaw)
        #expect(abs(micB.seconds - 0.35) < 0.001)
        let invalidMic = mapper.map(rawPTS: .invalid, stream: .microphone)
        #expect(invalidMic == nil)

        // Double pause preserves the first pause timestamp; paused tail/samples are rejected.
        mapper.pause(at: t(11.0))
        mapper.pause(at: t(12.5))
        #expect(mapper.isPaused)
        let pausedMic = mapper.map(rawPTS: t(12.6), stream: .microphone)
        let pausedTail = mapper.recordVideoTail(at: t(2.0))
        #expect(pausedMic == nil)
        #expect(!pausedTail)
        mapper.resume(at: t(14.0))
        #expect(abs(mapper.totalPausedDuration.seconds - 3.0) < 0.001) // 14.0 - 11.0, not 14.0 - 12.5

        // Negative pause delta (resume < pause) adds zero pause duration.
        mapper.pause(at: t(15.0))
        mapper.resume(at: t(14.5))
        #expect(abs(mapper.totalPausedDuration.seconds - 3.0) < 0.001)

        // recordVideoTail advances video PTS and recordedDuration only for valid strictly-greater timestamps.
        let invalidTail = mapper.recordVideoTail(at: .invalid)
        let indefiniteTail = mapper.recordVideoTail(at: .indefinite)
        let staleTail = mapper.recordVideoTail(at: .zero)
        let validTail = mapper.recordVideoTail(at: t(1.25))
        let dupTail = mapper.recordVideoTail(at: t(1.25))
        #expect(!invalidTail)
        #expect(!indefiniteTail)
        #expect(!staleTail)
        #expect(validTail)
        #expect(!dupTail)
        #expect(abs((mapper.lastVideoPTS?.seconds ?? -1) - 1.25) < 0.001)
        #expect(abs(mapper.recordedDuration - 1.25) < 0.001)

        // displayLocalSourceRect: overhanging clipped vs completely off-display -> .zero.
        let display = CGRect(x: 100, y: 50, width: 1000, height: 600)
        let overhang = ShotCoordinateMath.displayLocalSourceRect(
            screenRect: CGRect(x: 50, y: 550, width: 200, height: 200),
            displayFrame: display
        )
        // Clipped to x: 100..<250 (width 150), y: 550..<650 (top edge of display, local y = 0, height 100).
        #expect(overhang == CGRect(x: 0, y: 0, width: 150, height: 100))
        let offDisplay = ShotCoordinateMath.displayLocalSourceRect(
            screenRect: CGRect(x: 2000, y: 2000, width: 200, height: 150),
            displayFrame: display
        )
        #expect(offDisplay == .zero)

        // alignedVideoDimensions: zero/tiny -> (2, 2), sub-1 scaleFactor clamped, portrait >7680px HEVC cap.
        #expect(ShotRecordingEngine.alignedVideoDimensions(logicalSize: .zero, scaleFactor: 2.0, codec: .h264) == (2, 2))
        #expect(ShotRecordingEngine.alignedVideoDimensions(logicalSize: CGSize(width: 0.5, height: 0.5), scaleFactor: 0.1, codec: .hevc) == (2, 2))
        let tallHEVC = ShotRecordingEngine.alignedVideoDimensions(logicalSize: CGSize(width: 1200, height: 4500), scaleFactor: 2.0, codec: .hevc)
        #expect(tallHEVC.height == 7680)
        #expect(tallHEVC.width % 2 == 0 && tallHEVC.height % 2 == 0)
        #expect(tallHEVC.width == 2048)
    }

    @Test func mediaExporterEnforcesTempSafetyPruningMP4SelfOverwriteAndStreamingGIF() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "SoftLiveExporterSafetyTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        let siblingPrefixDir = FileManager.default.temporaryDirectory
            .appending(path: "SoftLiveRecordings2", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: siblingPrefixDir, withIntermediateDirectories: true)
        let siblingVictim = siblingPrefixDir.appending(path: "victim-\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            try? FileManager.default.removeItem(at: siblingVictim)
            if (try? FileManager.default.contentsOfDirectory(atPath: siblingPrefixDir.path(percentEncoded: false)))?.isEmpty == true {
                try? FileManager.default.removeItem(at: siblingPrefixDir)
            }
        }

        // 1) `removeFileIfTemporary` refuses outside paths & sibling prefix `SoftLiveRecordings2/`, but deletes inside `SoftLiveRecordings/`.
        let outsideFile = tempDir.appending(path: "keep.mp4")
        try Data("keep".utf8).write(to: outsideFile)
        try Data("sibling".utf8).write(to: siblingVictim)
        ShotMediaExporter.removeFileIfTemporary(outsideFile)
        ShotMediaExporter.removeFileIfTemporary(siblingVictim)
        #expect(FileManager.default.fileExists(atPath: outsideFile.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: siblingVictim.path(percentEncoded: false)))

        let realTempFile = ShotMediaExporter.makeTempURL(prefix: "safety-test", format: .mp4)
        defer { ShotMediaExporter.removeFileIfTemporary(realTempFile) }
        try Data("temp".utf8).write(to: realTempFile)
        #expect(FileManager.default.fileExists(atPath: realTempFile.path(percentEncoded: false)))
        ShotMediaExporter.removeFileIfTemporary(realTempFile)
        #expect(!FileManager.default.fileExists(atPath: realTempFile.path(percentEncoded: false)))

        // 2) `pruneTempDirectory` protects active URLs (even >24h), evicts >24h unprotected, and enforces 12-file combined budget.
        let pruneDir = tempDir.appending(path: "prune", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: pruneDir, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_765_100_000)

        func makePruneFile(_ name: String, ageSeconds: TimeInterval) throws -> URL {
            let url = pruneDir.appending(path: name)
            try Data("x".utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: now.addingTimeInterval(-ageSeconds)],
                ofItemAtPath: url.path(percentEncoded: false)
            )
            return url
        }

        let protectedOld = try makePruneFile("protected-old.mp4", ageSeconds: 48 * 3600)
        let protectedFresh = try makePruneFile("protected-fresh.mp4", ageSeconds: 60)
        let expired1 = try makePruneFile("expired-1.mp4", ageSeconds: 26 * 3600)
        let expired2 = try makePruneFile("expired-2.mp4", ageSeconds: 30 * 3600)
        var freshFiles: [URL] = []
        for idx in 1...12 {
            // idx 1 is newest (1 min ago), idx 12 is oldest fresh (12 mins ago).
            freshFiles.append(try makePruneFile("fresh-\(idx).mp4", ageSeconds: Double(idx) * 60))
        }

        ShotMediaExporter.pruneTempDirectory(keeping: [protectedOld, protectedFresh], now: now, directory: pruneDir)
        let fm = FileManager.default
        #expect(fm.fileExists(atPath: protectedOld.path(percentEncoded: false)))
        #expect(fm.fileExists(atPath: protectedFresh.path(percentEncoded: false)))
        #expect(!fm.fileExists(atPath: expired1.path(percentEncoded: false)))
        #expect(!fm.fileExists(atPath: expired2.path(percentEncoded: false)))
        for idx in 0..<10 {
            #expect(fm.fileExists(atPath: freshFiles[idx].path(percentEncoded: false)))
        }
        #expect(!fm.fileExists(atPath: freshFiles[10].path(percentEncoded: false)))
        #expect(!fm.fileExists(atPath: freshFiles[11].path(percentEncoded: false)))
        #expect(try fm.contentsOfDirectory(at: pruneDir, includingPropertiesForKeys: nil).count == 12)

        // 3) `exportMP4`: same-file self-overwrite (lossless & trimmed atomic replace) + out-of-bounds trim clamping.
        let sourceURL = tempDir.appending(path: "source.mp4")
        try await synthesizeTestMP4(at: sourceURL, width: 640, height: 360, fps: 30, durationSeconds: 1.0)

        let sameUntrimmed = tempDir.appending(path: "same-untrimmed.mp4")
        try fm.copyItem(at: sourceURL, to: sameUntrimmed)
        _ = try await ShotMediaExporter.exportMP4(sourceURL: sameUntrimmed, trimRange: nil, codec: .h264, to: sameUntrimmed)
        let sameUntrimmedDur = try await AVURLAsset(url: sameUntrimmed).load(.duration).seconds
        #expect(sameUntrimmedDur >= 0.85 && sameUntrimmedDur <= 1.15)

        let sameTrimmedDir = tempDir.appending(path: "same-trimmed", directoryHint: .isDirectory)
        try fm.createDirectory(at: sameTrimmedDir, withIntermediateDirectories: true)
        let sameTrimmed = sameTrimmedDir.appending(path: "clip.mp4")
        try fm.copyItem(at: sourceURL, to: sameTrimmed)
        _ = try await ShotMediaExporter.exportMP4(sourceURL: sameTrimmed, trimRange: 0.2...0.7, codec: .h264, to: sameTrimmed)
        let sameTrimmedDur = try await AVURLAsset(url: sameTrimmed).load(.duration).seconds
        #expect(sameTrimmedDur >= 0.38 && sameTrimmedDur <= 0.62)
        // Atomic sibling temp file must not linger after replace.
        let sameTrimmedFiles = try fm.contentsOfDirectory(at: sameTrimmedDir, includingPropertiesForKeys: nil)
        #expect(sameTrimmedFiles.map(\.lastPathComponent) == ["clip.mp4"])

        let clampedMP4 = tempDir.appending(path: "clamped.mp4")
        _ = try await ShotMediaExporter.exportMP4(sourceURL: sourceURL, trimRange: -2.0...99.0, codec: .h264, to: clampedMP4)
        let clampedDur = try await AVURLAsset(url: clampedMP4).load(.duration).seconds
        #expect(clampedDur >= 0.85 && clampedDur <= 1.15)

        let hevcMP4 = tempDir.appending(path: "transcoded-hevc.mp4")
        _ = try await ShotMediaExporter.exportMP4(sourceURL: sourceURL, trimRange: nil, codec: .hevc, to: hevcMP4)
        let hevcTrack = try #require(try await AVURLAsset(url: hevcMP4).loadTracks(withMediaType: .video).first)
        let hevcDesc = try #require(try await hevcTrack.load(.formatDescriptions).first)
        #expect(CMFormatDescriptionGetMediaSubType(hevcDesc) == kCMVideoCodecType_HEVC)

        // 4) Streaming `exportGIF`: loopCount == 0, per-frame local color tables (enabled by HasGlobalColorMap = false),
        //    per-frame unclamped delay, `maxWidth: nil` / oversized `maxWidth` no-upscaling, and `CancellationError` cleanup.
        let nativeGIF = tempDir.appending(path: "native.gif")
        _ = try await ShotMediaExporter.exportGIF(
            sourceURL: sourceURL,
            trimRange: 0.1...0.6,
            fps: 12,
            maxWidth: nil,
            to: nativeGIF
        )
        let gifSource = try #require(CGImageSourceCreateWithURL(nativeGIF as CFURL, nil))
        let gifFileProps = try #require(CGImageSourceCopyProperties(gifSource, nil) as? [CFString: Any])
        let gifFileDict = try #require(gifFileProps[kCGImagePropertyGIFDictionary] as? [CFString: Any])
        #expect((gifFileDict[kCGImagePropertyGIFLoopCount] as? Int) == 0)
        // ImageIO places frame 0's palette in the GIF89a header GCT (reporting HasGlobalColorMap = 1) and emits
        // per-frame Local Color Tables (Image Descriptor packed bit 0x80) on subsequent frames only when
        // `kCGImagePropertyGIFHasGlobalColorMap: false` is set.
        let rawGIF = try Data(contentsOf: nativeGIF)
        let frameLCTFlags = gifFrameLocalColorTableFlags(in: rawGIF)
        #expect(frameLCTFlags.count >= 2)
        #expect(frameLCTFlags.dropFirst().contains(true))
        let frame0Props = try #require(CGImageSourceCopyPropertiesAtIndex(gifSource, 0, nil) as? [CFString: Any])
        let frame0GIF = try #require(frame0Props[kCGImagePropertyGIFDictionary] as? [CFString: Any])
        let frame0Delay = try #require(frame0GIF[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
        #expect(abs(frame0Delay - (1.0 / 12.0)) < 0.015)
        let nativeFrame = try #require(CGImageSourceCreateImageAtIndex(gifSource, 0, nil))
        #expect(nativeFrame.width == 640 && nativeFrame.height == 360)

        let noUpscaleGIF = tempDir.appending(path: "no-upscale.gif")
        _ = try await ShotMediaExporter.exportGIF(
            sourceURL: sourceURL,
            trimRange: 0.1...0.4,
            fps: 12,
            maxWidth: 1280,
            to: noUpscaleGIF
        )
        let noUpscaleSource = try #require(CGImageSourceCreateWithURL(noUpscaleGIF as CFURL, nil))
        let noUpscaleFrame = try #require(CGImageSourceCreateImageAtIndex(noUpscaleSource, 0, nil))
        #expect(noUpscaleFrame.width == 640 && noUpscaleFrame.height == 360)

        let cancelledGIF = tempDir.appending(path: "cancelled.gif")
        let cancelledTask = Task {
            try await withTaskCancellationHandler {
                try await ShotMediaExporter.exportGIF(
                    sourceURL: sourceURL,
                    trimRange: 0.0...1.0,
                    fps: 24,
                    maxWidth: 480,
                    to: cancelledGIF
                )
            } onCancel: {}
        }
        cancelledTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await cancelledTask.value
        }
        #expect(!fm.fileExists(atPath: cancelledGIF.path(percentEncoded: false)))
    }

    @Test func controllerUnifiedQuickAccessRecordingFlowTrimToggleCopySaveAndMutualExclusion() async throws {
        let suite = "dev.softlive.ShotControllerRecordingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "SoftLiveControllerRec-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Place source MP4 inside `SoftLiveRecordings/` so tests also prove `sourceVideoURL` is preserved when temp exports rotate.
        let sourceURL = ShotMediaExporter.makeTempURL(prefix: "ctrl-src", format: .mp4)
        var cleanupTempURLs: Set<URL> = [sourceURL]
        defer { cleanupTempURLs.forEach(ShotMediaExporter.removeFileIfTemporary) }
        try await synthesizeTestMP4(at: sourceURL, width: 320, height: 180, fps: 30, durationSeconds: 1.0)

        let prefs = Preferences(defaults: defaults)
        prefs.shotSaveDirectoryPath = tempDir.path(percentEncoded: false)
        prefs.shotAfterCaptureAction = .overlay

        let controller = ShotController(preferences: prefs)
        defer { controller.cancelRecording() }

        let baseImg = try makeQuadrantImage(width: 60, height: 40)
        let sel = ShotSelection(rect: CGRect(x: 10, y: 10, width: 60, height: 40), displayID: 1)

        func makeRecDoc() -> ShotRecordingDocument {
            ShotRecordingDocument(
                sourceVideoURL: sourceURL,
                format: .mp4,
                codec: .h264,
                duration: 1.0,
                pixelSize: CGSize(width: 320, height: 180),
                scaleFactor: 2.0,
                gifFPS: .fps12,
                gifScale: .compact480
            )
        }

        // 1) Mixed `.image` + `.recording` cap at `ShotController.maxQuickAccessItems == 3` & deduplication.
        controller.completeInteractiveCapture(image: baseImg, scaleFactor: 2.0, selection: sel, beautify: ShotBeautifyConfig())
        controller.completeInteractiveCapture(image: baseImg, scaleFactor: 2.0, selection: sel, beautify: ShotBeautifyConfig())
        let img2ID = try #require(controller.quickAccessItems.first?.id)
        let rec1 = makeRecDoc()
        let rec2 = makeRecDoc()
        controller.deliverRecording(rec1)
        controller.deliverRecording(rec2)
        #expect(controller.quickAccessItems.count == ShotController.maxQuickAccessItems)
        #expect(controller.quickAccessItems.map(\.id) == [rec2.id, rec1.id, img2ID])

        // Re-delivering an existing recording deduplicates and moves it to the top.
        controller.deliverRecording(rec1)
        #expect(controller.quickAccessItems.map(\.id) == [rec1.id, rec2.id, img2ID])
        controller.dismissQuickAccess(id: rec2.id)
        #expect(controller.quickAccessItems.map(\.id) == [rec1.id, img2ID])

        // 2) `openTrim` / `closeTrim` & `rememberRecordingOptions`.
        controller.openTrim(for: rec1)
        #expect(controller.trimmingDocument?.id == rec1.id)
        controller.closeTrim()
        #expect(controller.trimmingDocument == nil)

        let customOptions = ShotRecordingOptions(
            format: .gif,
            codec: .hevc,
            fps: .fps60,
            gifFPS: .fps24,
            gifScale: .native,
            includeSystemAudio: false,
            includeMicrophone: true,
            showClickHighlight: true,
            showKeystrokes: true,
            hideDesktopIcons: true
        )
        controller.rememberRecordingOptions(customOptions)
        #expect(controller.activeRecordingOptions == customOptions)
        #expect(prefs.shotRecordFormat == .gif && prefs.shotRecordCodec == .hevc && prefs.shotRecordFPS == .fps60)
        #expect(prefs.shotRecordGIFFPS == .fps24 && prefs.shotRecordGIFScale == .native)
        #expect(!prefs.shotRecordSystemAudio && prefs.shotRecordMicrophone && prefs.shotRecordClickHighlight && prefs.shotRecordKeystrokes && prefs.shotRecordHideDesktopIcons)

        // 3) `saveRecording`, `copyRecording`, `makeDragFileURL`, `deliverRecording` preference routing.
        let fm = FileManager.default
        try await withRestoredPasteboardAsync {
            let savedURL = try #require(controller.saveRecording(rec1))
            #expect(fm.fileExists(atPath: savedURL.path(percentEncoded: false)))
            #expect(rec1.savedURL == savedURL)
            let revAfterSave = rec1.revision
            #expect(revAfterSave == 1)

            // `copyRecording` prefers `savedURL` when it exists on disk, and falls back to `exportedURL` when deleted.
            controller.copyRecording(rec1)
            let pastedSaved = (NSPasteboard.general.readObjects(forClasses: [NSURL.self]) as? [URL])?.first
            #expect(pastedSaved?.standardizedFileURL == savedURL.standardizedFileURL)

            try fm.removeItem(at: savedURL)
            controller.copyRecording(rec1)
            let pastedFallback = (NSPasteboard.general.readObjects(forClasses: [NSURL.self]) as? [URL])?.first
            #expect(pastedFallback?.standardizedFileURL == rec1.exportedURL.standardizedFileURL)

            // `deliverRecording` honors `.copyAndSave` (saves first so pasteboard gets saved file URL).
            prefs.shotAfterCaptureAction = .copyAndSave
            let recCopySave = makeRecDoc()
            controller.deliverRecording(recCopySave)
            let copySaveSaved = try #require(recCopySave.savedURL)
            let pastedCopySave = (NSPasteboard.general.readObjects(forClasses: [NSURL.self]) as? [URL])?.first
            #expect(pastedCopySave?.standardizedFileURL == copySaveSaved.standardizedFileURL)
            prefs.shotAfterCaptureAction = .overlay

            // 4) `applyTrimAndExport`: trim clamping, old temp export deletion while preserving `sourceVideoURL`, `savedURL` reset & `revision` bump.
            let trimmedMP4 = try #require(await controller.applyTrimAndExport(
                document: rec1,
                trimStart: 0.2,
                trimEnd: 0.8,
                format: .mp4,
                gifFPS: .fps12,
                gifScale: .compact480
            ))
            cleanupTempURLs.insert(trimmedMP4)
            #expect(trimmedMP4 != sourceURL)
            #expect(fm.fileExists(atPath: trimmedMP4.path(percentEncoded: false)))
            #expect(rec1.trimStart == 0.2 && rec1.trimEnd == 0.8)
            #expect(rec1.savedURL == nil)
            #expect(rec1.revision == revAfterSave + 1)
            #expect(!rec1.isExporting)

            // Collapsed near-end trim clamps to minSpan = min(0.1, duration) = 0.1 and deletes old temp export while preserving sourceVideoURL.
            let clampedGIF = try #require(await controller.applyTrimAndExport(
                document: rec1,
                trimStart: 0.98,
                trimEnd: 0.98,
                format: .gif,
                gifFPS: .fps12,
                gifScale: .compact480
            ))
            cleanupTempURLs.insert(clampedGIF)
            #expect(abs(rec1.trimStart - 0.9) < 0.001 && abs(rec1.trimEnd - 1.0) < 0.001)
            #expect(rec1.format == .gif)
            #expect(!fm.fileExists(atPath: trimmedMP4.path(percentEncoded: false)))
            #expect(fm.fileExists(atPath: sourceURL.path(percentEncoded: false)))

            // 5) `toggleRecordingFormat` GIF -> MP4 -> GIF round-trip + untrimmed MP4 sourceVideoURL reuse.
            let untrimmedMP4 = try #require(await controller.applyTrimAndExport(
                document: rec1,
                trimStart: 0,
                trimEnd: 1.0,
                format: .mp4,
                gifFPS: .fps12,
                gifScale: .compact480
            ))
            #expect(untrimmedMP4 == sourceURL)
            #expect(!fm.fileExists(atPath: clampedGIF.path(percentEncoded: false)))
            #expect(fm.fileExists(atPath: sourceURL.path(percentEncoded: false)))

            let toggledGIF = try #require(await controller.toggleRecordingFormat(rec1))
            cleanupTempURLs.insert(toggledGIF)
            #expect(rec1.format == .gif && rec1.exportedURL == toggledGIF)
            #expect(fm.fileExists(atPath: toggledGIF.path(percentEncoded: false)))

            let toggledBackMP4 = try #require(await controller.toggleRecordingFormat(rec1))
            #expect(rec1.format == .mp4 && toggledBackMP4 == sourceURL)
            #expect(!fm.fileExists(atPath: toggledGIF.path(percentEncoded: false)))
            #expect(fm.fileExists(atPath: sourceURL.path(percentEncoded: false)))
        }

        // 6) `makeDragFileURL(for: ShotRecordingDocument)` fallback chain.
        let missingExport = tempDir.appending(path: "missing-export.mp4")
        let missingSource = tempDir.appending(path: "missing-source.mp4")
        let docValidExport = ShotRecordingDocument(sourceVideoURL: sourceURL, exportedURL: sourceURL, format: .mp4, duration: 1, pixelSize: CGSize(width: 320, height: 180), scaleFactor: 1)
        #expect(controller.makeDragFileURL(for: docValidExport) == sourceURL)
        let docFallbackSource = ShotRecordingDocument(sourceVideoURL: sourceURL, exportedURL: missingExport, format: .gif, duration: 1, pixelSize: CGSize(width: 320, height: 180), scaleFactor: 1)
        #expect(controller.makeDragFileURL(for: docFallbackSource) == sourceURL)
        let docBothMissing = ShotRecordingDocument(sourceVideoURL: missingSource, exportedURL: missingExport, format: .mp4, duration: 1, pixelSize: CGSize(width: 320, height: 180), scaleFactor: 1)
        #expect(controller.makeDragFileURL(for: docBothMissing) == nil)

        // 7) Screenshot / recording mutual exclusion & safe idle/preparing state handling.
        let freshController = ShotController(preferences: prefs) // lastSelection == nil
        defer { freshController.cancelRecording() }
        var prepDismissCount = 0
        freshController.onDismissRecordingPrep = { prepDismissCount += 1 }

        // Safe no-ops in `.idle`.
        freshController.pauseRecording()
        freshController.resumeRecording()
        freshController.stopRecording()
        freshController.restartRecording()
        #expect(freshController.recordingState == .idle)

        // During active recording/paused/finalizing, `startCapture()` and `repeatLastCapture()` are blocked without emitting toast.
        for activeState: ShotRecordingState in [
            .recording(startedAt: .now, elapsedBeforePause: 0),
            .paused(elapsed: 2.0),
            .finalizing,
        ] {
            freshController.setRecordingStateForTesting(activeState)
            freshController.startCapture()
            freshController.repeatLastCapture()
            #expect(freshController.recordingState == activeState)
            #expect(freshController.activeToast == nil)
        }

        // During `.preparing`, `repeatLastCapture()` cancels prep first before checking `lastSelection`.
        freshController.setRecordingStateForTesting(.preparing)
        freshController.repeatLastCapture()
        #expect(freshController.recordingState == .idle)
        #expect(prepDismissCount == 1)
        #expect(freshController.activeToast != nil)

        // Pause/resume state transitions & cleanup.
        freshController.setRecordingStateForTesting(.recording(startedAt: Date.now.addingTimeInterval(-1.0), elapsedBeforePause: 2.0))
        freshController.pauseRecording()
        #expect(freshController.recordingState.isPaused)
        #expect(freshController.recordingElapsed >= 2.9)
        freshController.resumeRecording()
        #expect(freshController.recordingState.isRecording)
        freshController.cancelRecording()
        #expect(freshController.recordingState == .idle)
    }

    @Test func trimWindowStateClampsHandlesResetsAndGatesExportNeed() {
        let dummyURL = URL(filePath: "/tmp/trim-state-test.mp4")
        let mp4Doc = ShotRecordingDocument(
            sourceVideoURL: dummyURL,
            format: .mp4,
            duration: 5.0,
            pixelSize: CGSize(width: 1280, height: 720),
            scaleFactor: 2.0,
            gifFPS: .fps15,
            gifScale: .standard720
        )
        let state = ShotTrimWindowState(document: mp4Doc)
        defer { state.tearDown() }

        #expect(!state.isTrimModified)
        #expect(!state.needsExport(comparedTo: mp4Doc))
        #expect(state.selectedDuration == 5.0)

        // Changing GIF-only options does NOT trigger export need when format == .mp4.
        state.gifFPS = .fps24
        state.gifScale = .compact480
        #expect(!state.needsExport(comparedTo: mp4Doc))

        // Switching to .gif DOES trigger export need; switching back clears it.
        state.format = .gif
        #expect(state.needsExport(comparedTo: mp4Doc))
        state.format = .mp4
        #expect(!state.needsExport(comparedTo: mp4Doc))

        // Handle clamping enforces 0.2s minimum span and [0, duration] bounds.
        state.updateTrimStart(-2.0)
        #expect(state.trimStart == 0)
        state.updateTrimEnd(99.0)
        #expect(state.trimEnd == 5.0)

        state.updateTrimStart(4.95)
        #expect(abs(state.trimStart - 4.8) < 0.0001)
        #expect(state.isTrimModified)
        #expect(state.needsExport(comparedTo: mp4Doc))

        state.updateTrimEnd(1.0)
        #expect(abs(state.trimEnd - 5.0) < 0.0001)

        state.resetTrim()
        #expect(state.trimStart == 0 && state.trimEnd == 5.0 && state.currentTime == 0)
        #expect(!state.isTrimModified)
        #expect(!state.needsExport(comparedTo: mp4Doc))

        // When format == .gif, changing gifFPS or gifScale triggers export need.
        let gifDoc = ShotRecordingDocument(
            sourceVideoURL: dummyURL,
            format: .gif,
            duration: 5.0,
            pixelSize: CGSize(width: 1280, height: 720),
            scaleFactor: 2.0,
            gifFPS: .fps15,
            gifScale: .standard720
        )
        let gifState = ShotTrimWindowState(document: gifDoc)
        defer { gifState.tearDown() }
        #expect(!gifState.needsExport(comparedTo: gifDoc))
        gifState.gifFPS = .fps24
        #expect(gifState.needsExport(comparedTo: gifDoc))
        gifState.gifFPS = .fps15
        #expect(!gifState.needsExport(comparedTo: gifDoc))
        gifState.gifScale = .native
        #expect(gifState.needsExport(comparedTo: gifDoc))

        // Ultra-short clip (<0.2s) clamps minSpan to duration without inverting bounds.
        let shortDoc = ShotRecordingDocument(
            sourceVideoURL: dummyURL,
            format: .mp4,
            duration: 0.1,
            pixelSize: CGSize(width: 320, height: 180),
            scaleFactor: 1.0
        )
        let shortState = ShotTrimWindowState(document: shortDoc)
        defer { shortState.tearDown() }
        shortState.updateTrimStart(0.08)
        #expect(shortState.trimStart == 0 && shortState.trimEnd == 0.1)
    }

    @Test func elementHierarchyBuilderClipsScrollContainersDeduplicatesWrappersAndValidatesWindow() {
        let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let window = ShotWindowCandidate(
            windowID: 501,
            frame: CGRect(x: 100, y: 100, width: 1000, height: 700),
            ownerPID: 999,
            windowLayer: 0
        )
        let cursor = CGPoint(x: 260, y: 240)

        // Realistic nested DOM / AppKit chain (innermost -> outermost):
        // tiny icon (<10pt, dropped) -> button -> duplicate wrapper -> scrolled card extending below scroll area
        // -> collapsed malformed parent (smaller than card, dropped) -> giant AXWebArea -> AXScrollArea viewport -> AXWindow.
        let rawChain: [ShotRawAXNode] = [
            ShotRawAXNode(frame: CGRect(x: 256, y: 236, width: 8, height: 8), role: "AXImage"),
            ShotRawAXNode(frame: CGRect(x: 220, y: 220, width: 100, height: 40), role: "AXButton"),
            ShotRawAXNode(frame: CGRect(x: 218, y: 219, width: 103, height: 42), role: "AXGroup"), // <=4pt dup
            ShotRawAXNode(frame: CGRect(x: 180, y: 60, width: 320, height: 300), role: "AXGroup"), // clipped by scroll area minY=160
            ShotRawAXNode(frame: CGRect(x: 200, y: 180, width: 140, height: 120), role: "AXGroup"), // malformed smaller parent
            ShotRawAXNode(frame: CGRect(x: 140, y: -400, width: 900, height: 2200), role: "AXWebArea"), // clipped to scroll area
            ShotRawAXNode(frame: CGRect(x: 140, y: 160, width: 900, height: 560), role: "AXScrollArea"),
            ShotRawAXNode(frame: CGRect(x: 101, y: 101, width: 998, height: 698), role: "AXGroup"), // nearly same as window
            ShotRawAXNode(frame: CGRect(x: 100, y: 100, width: 1000, height: 700), role: "AXWindow"),
        ]

        let hierarchy = ShotElementHierarchyBuilder.build(
            rawChain: rawChain,
            window: window,
            displayFrame: display,
            cursorPoint: cursor
        )

        // Expect 4 clean levels: button -> clipped card -> scroll area -> window.
        #expect(hierarchy.levelCount == 4)
        #expect(hierarchy.selectedIndex == 0)
        #expect(hierarchy.levels[0] == .element(frame: CGRect(x: 220, y: 220, width: 100, height: 40), ownerWindow: window))
        #expect(hierarchy.levels[1] == .element(frame: CGRect(x: 180, y: 160, width: 320, height: 200), ownerWindow: window))
        #expect(hierarchy.levels[2] == .element(frame: CGRect(x: 140, y: 160, width: 900, height: 560), ownerWindow: window))
        #expect(hierarchy.levels[3] == .window(window))

        // Stepping clamps cleanly at both ends.
        #expect(hierarchy.stepping(by: -2).selectedIndex == 0)
        #expect(hierarchy.stepping(by: 1).selectedIndex == 1)
        #expect(hierarchy.stepping(by: 10).selectedIndex == 3)
        #expect(hierarchy.stepping(by: 10).activeTarget?.isWindow == true)

        // Misaligned AXWindow (different window of the same app) falls back to window-only.
        let wrongWindowChain: [ShotRawAXNode] = [
            ShotRawAXNode(frame: CGRect(x: 220, y: 220, width: 100, height: 40), role: "AXButton"),
            ShotRawAXNode(frame: CGRect(x: 1120, y: 100, width: 300, height: 500), role: "AXWindow"),
        ]
        let fallback = ShotElementHierarchyBuilder.build(
            rawChain: wrongWindowChain,
            window: window,
            displayFrame: display,
            cursorPoint: cursor
        )
        #expect(fallback == .windowOnly(window))

        // Deep chain truncated before AXWindow still clips to window & display and appends `.window`.
        let truncatedChain: [ShotRawAXNode] = [
            ShotRawAXNode(frame: CGRect(x: 220, y: 220, width: 120, height: 50), role: "AXButton"),
            ShotRawAXNode(frame: CGRect(x: 50, y: 50, width: 400, height: 400), role: "AXGroup"),
        ]
        let truncated = ShotElementHierarchyBuilder.build(
            rawChain: truncatedChain,
            window: window,
            displayFrame: display,
            cursorPoint: cursor
        )
        #expect(truncated.levelCount == 3)
        #expect(truncated.levels[1].frame == CGRect(x: 100, y: 100, width: 350, height: 350))
        #expect(truncated.levels[2] == .window(window))
    }

    @Test func hoverScrollFilterNormalizesDirectionIgnoresMomentumAndEnforcesDeadZone() async throws {
        var filter = ShotHoverScrollFilter(preciseStepThreshold: 24, scrollLockDeadZone: 8)

        // Discrete mouse wheel: physical UP expands (+1), physical DOWN shrinks (-1) regardless of Natural Scrolling.
        #expect(filter.consumeScroll(scrollingDeltaY: 1, hasPreciseScrollingDeltas: false, isDirectionInvertedFromDevice: false, isMomentum: false, isGestureEnded: false) == 1)
        #expect(filter.consumeScroll(scrollingDeltaY: -1, hasPreciseScrollingDeltas: false, isDirectionInvertedFromDevice: false, isMomentum: false, isGestureEnded: false) == -1)
        #expect(filter.consumeScroll(scrollingDeltaY: -1, hasPreciseScrollingDeltas: false, isDirectionInvertedFromDevice: true, isMomentum: false, isGestureEnded: false) == 1)
        #expect(filter.consumeScroll(scrollingDeltaY: 1, hasPreciseScrollingDeltas: false, isDirectionInvertedFromDevice: true, isMomentum: false, isGestureEnded: false) == -1)

        // Trackpad with Natural Scrolling ON: pushing two fingers UP yields negative scrollingDeltaY -> positive expand.
        #expect(filter.consumeScroll(scrollingDeltaY: -10, hasPreciseScrollingDeltas: true, isDirectionInvertedFromDevice: true, isMomentum: false, isGestureEnded: false) == 0)
        #expect(filter.consumeScroll(scrollingDeltaY: -10, hasPreciseScrollingDeltas: true, isDirectionInvertedFromDevice: true, isMomentum: false, isGestureEnded: false) == 0)
        #expect(filter.consumeScroll(scrollingDeltaY: -6, hasPreciseScrollingDeltas: true, isDirectionInvertedFromDevice: true, isMomentum: false, isGestureEnded: false) == 1)

        // Direction reversal zeros partial accumulator immediately.
        #expect(filter.consumeScroll(scrollingDeltaY: -18, hasPreciseScrollingDeltas: true, isDirectionInvertedFromDevice: true, isMomentum: false, isGestureEnded: false) == 0)
        #expect(filter.consumeScroll(scrollingDeltaY: 12, hasPreciseScrollingDeltas: true, isDirectionInvertedFromDevice: true, isMomentum: false, isGestureEnded: false) == 0)
        #expect(filter.consumeScroll(scrollingDeltaY: 12, hasPreciseScrollingDeltas: true, isDirectionInvertedFromDevice: true, isMomentum: false, isGestureEnded: false) == -1)

        // Momentum coasting is completely ignored; gesture end clears partial accumulator.
        #expect(filter.consumeScroll(scrollingDeltaY: -16, hasPreciseScrollingDeltas: true, isDirectionInvertedFromDevice: true, isMomentum: false, isGestureEnded: false) == 0)
        #expect(filter.consumeScroll(scrollingDeltaY: -40, hasPreciseScrollingDeltas: true, isDirectionInvertedFromDevice: true, isMomentum: true, isGestureEnded: false) == 0)
        #expect(filter.consumeScroll(scrollingDeltaY: 0, hasPreciseScrollingDeltas: true, isDirectionInvertedFromDevice: true, isMomentum: false, isGestureEnded: true) == 0)
        #expect(filter.consumeScroll(scrollingDeltaY: -16, hasPreciseScrollingDeltas: true, isDirectionInvertedFromDevice: true, isMomentum: false, isGestureEnded: false) == 0)

        // Post-scroll jitter dead zone holds lock within 8 pt and releases once cursor intentionally moves away.
        filter.lockAnchor(at: CGPoint(x: 200, y: 200))
        let holdsInsideDeadZone = filter.shouldHoldScrollLock(at: CGPoint(x: 204, y: 203))
        let holdsOutsideDeadZone = filter.shouldHoldScrollLock(at: CGPoint(x: 210, y: 200))
        #expect(holdsInsideDeadZone)
        #expect(!holdsOutsideDeadZone)
        #expect(filter.scrollAnchorPoint == nil)

        // Untrusted detector returns window-only fallback without performing AX IPC.
        let window = ShotWindowCandidate(
            windowID: 12,
            frame: CGRect(x: 0, y: 0, width: 600, height: 400),
            ownerPID: 123,
            windowLayer: 0
        )
        let detector = ShotElementDetector(isAccessibilityEnabled: false)
        defer { detector.tearDown() }
        let probe = await detector.probe(
            screenPoint: CGPoint(x: 100, y: 100),
            window: window,
            displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            primaryScreenHeight: 900
        )
        #expect(probe == ShotElementProbeResult(hierarchy: .windowOnly(window), didActivateWebAccessibility: false))

        // Hover rect animator snaps on first target, smoothly interpolates rect + corner radius, retargets, and settles.
        var animator = ShotHoverRectAnimator()
        let firstRect = CGRect(x: 100, y: 100, width: 200, height: 120)
        animator.setTarget(rect: firstRect, cornerRadius: 0)
        #expect(animator.currentRect == firstRect)
        #expect(animator.currentCornerRadius == 0)
        #expect(!animator.isAnimating)

        let windowRect = CGRect(x: 20, y: 20, width: 900, height: 600)
        animator.setTarget(rect: windowRect, cornerRadius: 16)
        #expect(animator.isAnimating)

        let keepAnimating = animator.step(dt: 1.0 / 60.0)
        #expect(keepAnimating)
        let midRect = try #require(animator.currentRect)
        #expect(midRect.minX < firstRect.minX && midRect.minX > windowRect.minX)
        #expect(midRect.width > firstRect.width && midRect.width < windowRect.width)
        #expect(animator.currentCornerRadius > 0 && animator.currentCornerRadius < 16)

        // Mid-flight retargeting preserves continuity without snapping back.
        let cardRect = CGRect(x: 80, y: 80, width: 420, height: 280)
        animator.setTarget(rect: cardRect, cornerRadius: 0)
        #expect(animator.currentRect == midRect)
        for _ in 0..<40 {
            if !animator.step(dt: 1.0 / 60.0) { break }
        }
        #expect(!animator.isAnimating)
        #expect(animator.currentRect == cardRect)
        #expect(animator.currentCornerRadius == 0)

        animator.setTarget(rect: nil, cornerRadius: 0)
        #expect(animator.currentRect == nil && !animator.isAnimating)
    }

    // MARK: - Helpers

    private func withRestoredShortcuts(_ body: () throws -> Void) rethrows {
        let ud = UserDefaults.standard
        let keys = [
            "KeyboardShortcuts_shotCaptureArea",
            "KeyboardShortcuts_shotRecordScreen",
            "KeyboardShortcuts_shotRepeatLast",
        ]
        let saved = keys.map { ud.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) {
                if let value { ud.set(value, forKey: key) } else { ud.removeObject(forKey: key) }
            }
        }
        try body()
    }

    private func withRestoredLanguage(_ body: () throws -> Void) rethrows {
        let savedLanguage = L10n.language
        defer { L10n.language = savedLanguage }
        try body()
    }

    private func snapshotPasteboard() -> [[(NSPasteboard.PasteboardType, Data)]] {
        (NSPasteboard.general.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in
                guard let data = item.data(forType: type) else { return nil }
                return (type, data)
            }
        }
    }

    private func restorePasteboard(_ savedItems: [[(NSPasteboard.PasteboardType, Data)]]) {
        let pasteboard = NSPasteboard.general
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

    private func withRestoredPasteboard(_ body: () throws -> Void) rethrows {
        let savedItems = snapshotPasteboard()
        defer { restorePasteboard(savedItems) }
        try body()
    }

    private func withRestoredPasteboardAsync(_ body: () async throws -> Void) async rethrows {
        let savedItems = snapshotPasteboard()
        defer { restorePasteboard(savedItems) }
        try await body()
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

    /// Parses GIF89a block framing and returns each frame's Image Descriptor Local Color Table flag (bit 7).
    private func gifFrameLocalColorTableFlags(in data: Data) -> [Bool] {
        guard data.count > 13 else { return [] }
        let lsdPacked = data[10]
        let gctSize = (lsdPacked & 0x80) != 0 ? (1 << (Int(lsdPacked & 0x07) + 1)) : 0
        var i = 13 + gctSize * 3
        var flags: [Bool] = []
        while i < data.count {
            let marker = data[i]
            i += 1
            if marker == 0x21 {
                i += 1 // extension label
                while i < data.count {
                    let subBlockSize = Int(data[i])
                    i += 1
                    if subBlockSize == 0 { break }
                    i += subBlockSize
                }
            } else if marker == 0x2C, i + 8 < data.count {
                let packed = data[i + 8]
                let hasLCT = (packed & 0x80) != 0
                let lctColors = hasLCT ? (1 << (Int(packed & 0x07) + 1)) : 0
                flags.append(hasLCT)
                i += 9 + lctColors * 3 + 1 // descriptor + LCT + LZW min code size
                while i < data.count {
                    let subBlockSize = Int(data[i])
                    i += 1
                    if subBlockSize == 0 { break }
                    i += subBlockSize
                }
            } else if marker == 0x3B {
                break
            } else {
                break
            }
        }
        return flags
    }

    private func synthesizeTestMP4(
        at url: URL,
        width: Int,
        height: Int,
        fps: Int,
        durationSeconds: Double
    ) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let totalFrames = max(2, Int((durationSeconds * Double(fps)).rounded()))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        for frameIndex in 0..<totalFrames {
            while !input.isReadyForMoreMediaData && writer.status == .writing {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(writer.status == .writing)
            var pixelBuffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_32BGRA,
                nil,
                &pixelBuffer
            )
            #expect(status == kCVReturnSuccess)
            let buffer = try #require(pixelBuffer)
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer),
               let ctx = CGContext(
                   data: base,
                   width: width,
                   height: height,
                   bitsPerComponent: 8,
                   bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                   space: colorSpace,
                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
               )
            {
                let progress = CGFloat(frameIndex) / CGFloat(max(1, totalFrames - 1))
                ctx.setFillColor(CGColor(srgbRed: progress, green: 0.35, blue: 1 - progress, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
                ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
                ctx.fill(CGRect(x: progress * CGFloat(width - 40), y: CGFloat(height / 2 - 20), width: 40, height: 40))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let pts = CMTime(value: CMTimeValue(frameIndex), timescale: CMTimeScale(fps))
            #expect(adaptor.append(buffer, withPresentationTime: pts))
        }

        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }

    // MARK: - Scrolling Long-Screenshot Stitcher, HUD Layout & Menu / Controller Lifecycle

    @Test func scrollStitcherAssemblesMultiStepScrollWithExactPixelContinuityAndPendingTail() throws {
        // Synthesize a rich 1200 px tall page and capture 400 px viewports at mixed large & small scroll offsets.
        let width = 320
        let viewportHeight = 400
        let fullPageHeight = 1200
        let fullPage = try makeSyntheticScrollPage(width: width, height: fullPageHeight)

        var stitcher = ShotScrollStitcher()
        let offsets = [0, 30, 60, 180, 340, 365, 540, 720, 760, 800]

        for (index, yOffset) in offsets.enumerated() {
            let slice = try #require(fullPage.cropping(to: CGRect(x: 0, y: yOffset, width: width, height: viewportHeight)))
            let frame = try #require(ShotScrollFrame(cgImage: slice, scaleFactor: 2.0))
            assertForwardStitchStep(
                result: stitcher.append(frame),
                isFirst: index == 0,
                expectedHeight: viewportHeight + yOffset,
                context: "offset \(yOffset)"
            )
        }

        let finalImage = try #require(stitcher.makeFinalImage())
        #expect(finalImage.width == width)
        #expect(finalImage.height == fullPageHeight)

        // Verify pixel-exact top-to-bottom continuity across the full 1200 px stitched canvas.
        for sampleY in stride(from: 4, to: fullPageHeight, by: 23) {
            for sampleX in [24, 96, 160, 240] {
                let expected = try #require(ShotCoordinateMath.samplePixelColor(from: fullPage, x: sampleX, y: sampleY))
                let actual = try #require(ShotCoordinateMath.samplePixelColor(from: finalImage, x: sampleX, y: sampleY))
                #expect(abs(expected.red - actual.red) < 0.02)
                #expect(abs(expected.green - actual.green) < 0.02)
                #expect(abs(expected.blue - actual.blue) < 0.02)
            }
        }

        // Preview generation produces a compact downsampled CGImage without mutating state.
        let preview = try #require(stitcher.makePreviewImage(maxWidth: 160))
        #expect(preview.width == 160)
        #expect(preview.height == 600)

        // Consuming finalizer produces the same dimensions and clears stitcher memory.
        let consumedImage = stitcher.takeFinalImage()
        let consumed = try #require(consumedImage)
        #expect(consumed.width == width && consumed.height == fullPageHeight)
        #expect(stitcher.frameCount == 0 && stitcher.totalPixelHeight == 0)
    }

    @Test func scrollStitcherDeduplicatesStickyHeaderFooterAndIgnoresMovingScrollbar() throws {
        let width = 360
        let viewportHeight = 420
        let headerHeight = 64
        let footerHeight = 52
        let movingHeight = viewportHeight - headerHeight - footerHeight
        let bodyHeight = 900
        let bodyPage = try makeSyntheticScrollPage(width: width, height: bodyHeight)

        var stitcher = ShotScrollStitcher()
        let offsets = [0, 120, 260, 410, 540]

        for (stepIdx, yOffset) in offsets.enumerated() {
            let viewport = try makeStickyViewportImage(
                bodyPage: bodyPage,
                bodyOffsetY: yOffset,
                viewportHeight: viewportHeight,
                headerHeight: headerHeight,
                footerHeight: footerHeight,
                scrollbarThumbY: headerHeight + stepIdx * 48
            )
            let frame = try #require(ShotScrollFrame(cgImage: viewport, scaleFactor: 2.0))
            assertForwardStitchStep(
                result: stitcher.append(frame),
                isFirst: stepIdx == 0,
                expectedHeight: viewportHeight + yOffset,
                context: "sticky viewport offset \(yOffset)"
            )
        }

        let finalImage = try #require(stitcher.makeFinalImage())
        let expectedTotalHeight = headerHeight + movingHeight + 540 + footerHeight
        #expect(finalImage.width == width)
        #expect(finalImage.height == expectedTotalHeight)

        // Header appears once at the top (distinct navy tint).
        let topHeader = try #require(ShotCoordinateMath.samplePixelColor(from: finalImage, x: 100, y: 20))
        #expect(topHeader.blue > topHeader.red + 0.15)

        // Footer appears once at the very bottom (distinct deep purple tint).
        let bottomFooter = try #require(ShotCoordinateMath.samplePixelColor(from: finalImage, x: 100, y: expectedTotalHeight - 20))
        #expect(bottomFooter.red > 0.3 && bottomFooter.blue > 0.4)

        // Mid-document body row (past the first viewport) matches original body content with zero duplicated header/footer.
        let checkBodyY = 380
        let expectedBody = try #require(ShotCoordinateMath.samplePixelColor(from: bodyPage, x: 120, y: checkBodyY))
        let actualBody = try #require(ShotCoordinateMath.samplePixelColor(from: finalImage, x: 120, y: headerHeight + checkBodyY))
        #expect(abs(expectedBody.red - actualBody.red) < 0.02)
        #expect(abs(expectedBody.green - actualBody.green) < 0.02)
        #expect(abs(expectedBody.blue - actualBody.blue) < 0.02)

        // Translucent frosted sticky header (slightly changing color per scroll frame) is also deduplicated cleanly.
        var glassStitcher = ShotScrollStitcher()
        let glassHeaderH = 56
        for (idx, yOffset) in [0, 120, 260].enumerated() {
            let vp = try makeTranslucentHeaderViewportImage(
                bodyPage: bodyPage,
                bodyOffsetY: yOffset,
                viewportHeight: viewportHeight,
                headerHeight: glassHeaderH,
                tintShift: CGFloat(idx) * 0.05
            )
            let frame = try #require(ShotScrollFrame(cgImage: vp, scaleFactor: 2.0))
            assertForwardStitchStep(
                result: glassStitcher.append(frame),
                isFirst: idx == 0,
                expectedHeight: viewportHeight + yOffset,
                context: "translucent sticky header offset \(yOffset)"
            )
        }
        let glassFinal = try #require(glassStitcher.makeFinalImage())
        #expect(glassFinal.height == viewportHeight + 260)
    }

    @Test func scrollStitcherHandlesUnchangedBackwardOverscrollTooFastPromotionMaxHeightAndReset() throws {
        let width = 280
        let viewportHeight = 320
        let fullPage = try makeSyntheticScrollPage(width: width, height: 1400)

        func frameAt(_ y: Int) throws -> ShotScrollFrame {
            let slice = try #require(fullPage.cropping(to: CGRect(x: 0, y: y, width: width, height: viewportHeight)))
            return try #require(ShotScrollFrame(cgImage: slice, scaleFactor: 2.0))
        }

        var stitcher = ShotScrollStitcher(maxPixelHeight: 700)
        #expect(stitcher.append(try frameAt(0)) == .initial(totalHeight: 320))

        // Duplicate frame -> unchanged.
        #expect(stitcher.append(try frameAt(0)) == .unchanged)

        // Small pending advance (< commitStride) then duplicate -> unchanged.
        let pending = stitcher.append(try frameAt(40))
        #expect(pending == .pendingAdvance(deltaHeight: 40, totalHeight: 360))
        #expect(stitcher.append(try frameAt(40)) == .unchanged)

        // Rubber-band bounce back up to offset 15 -> scrolledBackward without shrinking total height.
        let bounce = stitcher.append(try frameAt(15))
        #expect(bounce == .scrolledBackward(shift: 25))
        #expect(stitcher.totalPixelHeight == 360)

        // Sudden large jump to offset 300: past liveAnchor(0) maxShift (281), but overlaps pendingTail(40) by 60 px!
        // Stitcher should promote pendingTail and recover the jump seamlessly.
        let recovered = stitcher.append(try frameAt(300))
        switch recovered {
        case .stitched(_, let totalHeight):
            #expect(totalHeight == 620)
        default:
            Issue.record("Expected pendingTail promotion to recover fast jump, got \(recovered)")
        }

        // Completely disjoint jump with zero overlap -> mismatchTooFast without corrupting height.
        #expect(stitcher.append(try frameAt(950)) == .mismatchTooFast)
        #expect(stitcher.totalPixelHeight == 620)

        // Scrolling past maxPixelHeight (700) caps cleanly at 700.
        let capped = stitcher.append(try frameAt(460))
        #expect(capped == .reachedMaxHeight(totalHeight: 700))
        let cappedImg = try #require(stitcher.makeFinalImage())
        #expect(cappedImg.height == 700)

        // Reset clears everything cleanly and accepts a fresh initial frame.
        stitcher.reset()
        #expect(stitcher.frameCount == 0)
        #expect(stitcher.totalPixelHeight == 0)
        #expect(stitcher.append(try frameAt(100)) == .initial(totalHeight: 320))
    }

    @Test func scrollStitcherResistsAliasingOnSparseTextAndRepeatingRows() throws {
        let width = 320
        let viewportHeight = 360
        let pageHeight = 840
        // White page with sparse thin dark text bands + subtle repeating 30 px row stripes + unique colored markers.
        let sparsePage = try makeSparseRepeatingPage(width: width, height: pageHeight)

        var stitcher = ShotScrollStitcher()
        for y in [0, 90, 210, 360, 480] {
            let slice = try #require(sparsePage.cropping(to: CGRect(x: 0, y: y, width: width, height: viewportHeight)))
            let frame = try #require(ShotScrollFrame(cgImage: slice, scaleFactor: 2.0))
            assertForwardStitchStep(
                result: stitcher.append(frame),
                isFirst: y == 0,
                expectedHeight: viewportHeight + y,
                context: "sparse repeating page y=\(y)"
            )
        }
        #expect(stitcher.totalPixelHeight == pageHeight)
    }

    @Test func scrollStitcherHandlesInPlaceAnimationTopProgressBarAndLateStickyFooterWithoutDeadlock() throws {
        let width = 320
        let viewportHeight = 400
        let fullPage = try makeSyntheticScrollPage(width: width, height: 1500)

        // 1. Localized in-place animation (blinking cursor / badge / spinner) on a stationary viewport -> `.unchanged`, never `.mismatchTooFast`.
        var animStitcher = ShotScrollStitcher()
        let baseSlice = try #require(fullPage.cropping(to: CGRect(x: 0, y: 0, width: width, height: viewportHeight)))
        let baseFrame = try #require(ShotScrollFrame(cgImage: baseSlice, scaleFactor: 2.0))
        #expect(animStitcher.append(baseFrame) == .initial(totalHeight: viewportHeight))

        let animatedCtx = try #require(ShotCoordinateMath.makeRGBAContext(width: width, height: viewportHeight))
        animatedCtx.draw(baseSlice, in: CGRect(x: 0, y: 0, width: width, height: viewportHeight))
        // Paint a high-contrast 16x14 animated badge/spinner in the middle of the page while stationary.
        animatedCtx.setFillColor(CGColor(srgbRed: 0.95, green: 0.12, blue: 0.12, alpha: 1))
        animatedCtx.fill(CGRect(x: 140, y: 190, width: 28, height: 14))
        let animatedImage = try #require(animatedCtx.makeImage())
        let animatedFrame = try #require(ShotScrollFrame(cgImage: animatedImage, scaleFactor: 2.0))
        #expect(animStitcher.append(animatedFrame) == .unchanged)

        // 2. Thin animated progress bar (6 px at very top) above a tall unchanged textured body must NOT truncate bandEnd at maxTop.
        let topBarCtx = try #require(ShotCoordinateMath.makeRGBAContext(width: width, height: viewportHeight))
        topBarCtx.draw(baseSlice, in: CGRect(x: 0, y: 0, width: width, height: viewportHeight))
        topBarCtx.setFillColor(CGColor(srgbRed: 0.1, green: 0.65, blue: 0.98, alpha: 1))
        topBarCtx.fill(CGRect(x: 0, y: viewportHeight - 6, width: width, height: 6))
        let topBarImage = try #require(topBarCtx.makeImage())
        let topBarFrame = try #require(ShotScrollFrame(cgImage: topBarImage, scaleFactor: 2.0))
        #expect(animStitcher.append(topBarFrame) == .unchanged)

        // 3. Repeated noisy commits followed by a newly appearing sticky footer must never ratchet chooseSeam into deadlock.
        var noisyStitcher = ShotScrollStitcher()
        let offsets = [0, 80, 160, 240, 320, 400, 480, 560, 640]
        for (idx, yOffset) in offsets.enumerated() {
            let slice = try #require(fullPage.cropping(to: CGRect(x: 0, y: yOffset, width: width, height: viewportHeight)))
            let ctx = try #require(ShotCoordinateMath.makeRGBAContext(width: width, height: viewportHeight))
            ctx.draw(slice, in: CGRect(x: 0, y: 0, width: width, height: viewportHeight))
            // Simulate subtle per-frame AA/color jitter (~1.5 luma shift) across alternating frames.
            if idx.isMultiple(of: 2) {
                ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.015))
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: viewportHeight))
            }
            // Introduce a 110 px sticky bottom bar halfway through the capture.
            if idx >= 5 {
                ctx.setFillColor(CGColor(srgbRed: 0.18, green: 0.16, blue: 0.24, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: 110))
                ctx.setFillColor(CGColor(srgbRed: 0.92, green: 0.94, blue: 0.98, alpha: 1))
                ctx.fill(CGRect(x: 24, y: 36, width: width - 64, height: 32))
            }
            let rendered = try #require(ctx.makeImage())
            let frame = try #require(ShotScrollFrame(cgImage: rendered, scaleFactor: 2.0))
            assertForwardStitchStep(
                result: noisyStitcher.append(frame),
                isFirst: idx == 0,
                expectedHeight: viewportHeight + yOffset,
                context: "noisy + late sticky footer offset \(yOffset)"
            )
        }
        #expect(noisyStitcher.totalPixelHeight == viewportHeight + 640)
    }

    @Test func scrollHUDLayoutModelsErrorsAppMenuAndControllerMutualExclusion() throws {
        // HUD preview panel places right when room exists, falls back left near right edge, clamps on full-width,
        // and hugs the actual stitched aspect ratio while growing downward from its top edge.
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let shadow = ShotScrollHUDLayout.previewShadowInset
        let target = CGRect(x: 300, y: 150, width: 500, height: 500)
        let centered = ShotScrollHUDLayout.previewPanelFrame(
            targetRect: target,
            visibleFrame: screen
        )
        let centeredCard = centered.insetBy(dx: shadow, dy: shadow)
        #expect(centeredCard.minX == 814)
        #expect(centeredCard.maxY == target.maxY)
        #expect(centeredCard.height == ShotScrollHUDLayout.previewCardVerticalChrome + ShotScrollHUDLayout.previewImageWidth)

        let nearRightEdge = ShotScrollHUDLayout.previewPanelFrame(
            targetRect: CGRect(x: 860, y: 150, width: 520, height: 500),
            visibleFrame: screen
        )
        #expect(nearRightEdge.insetBy(dx: shadow, dy: shadow).maxX == 846)

        let fullWidth = ShotScrollHUDLayout.previewPanelFrame(
            targetRect: CGRect(x: 10, y: 100, width: 1420, height: 600),
            visibleFrame: screen
        )
        #expect(fullWidth.insetBy(dx: shadow, dy: shadow).maxX <= screen.maxX)

        // Landscape first frame starts compact (no tall empty black box), then grows downward pinned at top edge.
        let wideTarget = CGRect(x: 260, y: 160, width: 1000, height: 625)
        let frame1x = ShotScrollHUDLayout.previewPanelFrame(
            targetRect: wideTarget,
            visibleFrame: screen,
            contentSize: CGSize(width: 264, height: 165)
        ).insetBy(dx: shadow, dy: shadow)
        let frame2x = ShotScrollHUDLayout.previewPanelFrame(
            targetRect: wideTarget,
            visibleFrame: screen,
            contentSize: CGSize(width: 264, height: 330)
        ).insetBy(dx: shadow, dy: shadow)
        let frameTall = ShotScrollHUDLayout.previewPanelFrame(
            targetRect: wideTarget,
            visibleFrame: screen,
            contentSize: CGSize(width: 264, height: 1120)
        ).insetBy(dx: shadow, dy: shadow)
        #expect(frame1x.height < 160)
        #expect(frame2x.height > frame1x.height)
        #expect(frameTall.height == 480)
        #expect(frame1x.maxY == wideTarget.maxY)
        #expect(frame2x.maxY == wideTarget.maxY)
        #expect(frameTall.maxY == wideTarget.maxY)

        // Ultra-short target clamps to minimum image height instead of collapsing.
        let sliverCard = ShotScrollHUDLayout.previewPanelFrame(
            targetRect: wideTarget,
            visibleFrame: screen,
            contentSize: CGSize(width: 1200, height: 80)
        ).insetBy(dx: shadow, dy: shadow)
        #expect(sliverCard.height == ShotScrollHUDLayout.previewCardVerticalChrome + ShotScrollHUDLayout.previewMinImageHeight)

        // User-dragged preview preserves its top-left corner while growing downward and clamps above screen bottom.
        let draggedStart = CGRect(x: 60 - shadow, y: 500 - shadow, width: 148 + shadow * 2, height: 123 + shadow * 2)
        let draggedGrown = ShotScrollHUDLayout.resizedPreviewPanelFrame(
            preservingTopLeftOf: draggedStart,
            contentSize: CGSize(width: 264, height: 528),
            visibleFrame: screen
        )
        let draggedStartCard = draggedStart.insetBy(dx: shadow, dy: shadow)
        let draggedGrownCard = draggedGrown.insetBy(dx: shadow, dy: shadow)
        #expect(draggedGrownCard.minX == draggedStartCard.minX)
        #expect(draggedGrownCard.maxY == draggedStartCard.maxY)
        #expect(draggedGrownCard.height > draggedStartCard.height)

        let draggedNearBottom = CGRect(x: 60 - shadow, y: 30 - shadow, width: 148 + shadow * 2, height: 123 + shadow * 2)
        let clampedNearBottom = ShotScrollHUDLayout.resizedPreviewPanelFrame(
            preservingTopLeftOf: draggedNearBottom,
            contentSize: CGSize(width: 264, height: 1120),
            visibleFrame: screen
        ).insetBy(dx: shadow, dy: shadow)
        #expect(clampedNearBottom.minY >= screen.minY + 12)

        // Control bar places below target when space allows, above when near bottom, and inside screen when full height.
        let barSize = CGSize(width: 340, height: 106)
        let barBelow = ShotScrollHUDLayout.controlBarOrigin(
            size: barSize,
            targetRect: CGRect(x: 400, y: 200, width: 500, height: 400),
            visibleFrame: screen
        )
        #expect(barBelow.y < 200)

        let barAbove = ShotScrollHUDLayout.controlBarOrigin(
            size: barSize,
            targetRect: CGRect(x: 400, y: 20, width: 500, height: 400),
            visibleFrame: screen
        )
        #expect(barAbove.y > 400)

        // Guidance pill clears both standard menu bars and a 38 pt MacBook Pro camera notch.
        let notchedPillY = ShotScrollHUDLayout.guidancePillOriginY(boundsHeight: 982, topBarInset: 38, pillHeight: 30)
        #expect(notchedPillY + 30 <= 982 - 38 - 14)
        let standardPillY = ShotScrollHUDLayout.guidancePillOriginY(boundsHeight: 900, topBarInset: 24, pillHeight: 30)
        #expect(standardPillY + 30 <= 900 - 44)

        // ShotScrollState & ShotScrollError bilingual contracts.
        #expect(!ShotScrollState.idle.isActiveSession && !ShotScrollState.selecting.isActiveSession)
        #expect(ShotScrollState.capturing.isActiveSession)
        #expect(ShotScrollState.finalizing.isActiveSession)

        try withRestoredLanguage {
            L10n.language = .zhHans
            #expect(ShotScrollError.permissionDenied.localizedDescription.contains("屏幕录制"))
            L10n.language = .en
            #expect(ShotScrollError.stitchFailed.localizedDescription.contains("composite"))

            // AppMenu live ShotScrollState bilingual reflection & mutual exclusion with recording / screenshots.
            let suite = "dev.softlive.ShotScrollMenuTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }

            try withRestoredShortcuts {
                ShotShortcuts.resetToDefaults()
                let prefs = Preferences(defaults: defaults)
                let shot = ShotController(preferences: prefs)
                defer { shot.cancelScrollCapture() }

                let base = try makeQuadrantImage(width: 40, height: 40)
                shot.completeInteractiveCapture(
                    image: base,
                    scaleFactor: 2.0,
                    selection: ShotSelection(rect: CGRect(x: 10, y: 10, width: 40, height: 40), displayID: 1),
                    beautify: ShotBeautifyConfig()
                )
                let menu = AppMenu(model: PlaybackModel(sources: []), preferences: prefs, shotController: shot)

                let cases: [(ShotScrollState, String, String, NSControl.StateValue, Bool, Bool)] = [
                    (.idle, "滚动长截图", "Scrolling Capture", .off, true, true),
                    (.selecting, "取消长截图选择", "Cancel Scroll Selection", .on, true, true),
                    (.capturing, "完成长截图", "Finish Scrolling Capture", .on, true, false),
                    (.finalizing, "正在合成长图…", "Compositing Long Shot…", .off, false, false),
                ]

                for (state, zhTitle, enTitle, expectedMenuState, scrollEnabled, othersEnabled) in cases {
                    shot.setScrollStateForTesting(state)

                    prefs.language = .zhHans
                    menu.menuNeedsUpdate(menu.menu)
                    let zhSub = try #require(menu.menu.items.first { $0.title == "Shot" }?.submenu)
                    #expect(zhSub.items[1].title == zhTitle)
                    #expect(zhSub.items[1].state == expectedMenuState)
                    #expect(zhSub.items[1].isEnabled == scrollEnabled)
                    #expect(zhSub.items[1].keyEquivalent == "7")
                    #expect(zhSub.items[0].isEnabled == othersEnabled)
                    #expect(zhSub.items[2].isEnabled == othersEnabled)
                    #expect(zhSub.items[3].isEnabled == othersEnabled)

                    prefs.language = .en
                    menu.menuNeedsUpdate(menu.menu)
                    let enSub = try #require(menu.menu.items.first { $0.title == "Shot" }?.submenu)
                    #expect(enSub.items[1].title == enTitle)
                    #expect(enSub.items[1].state == expectedMenuState)
                    #expect(enSub.items[1].isEnabled == scrollEnabled)
                    #expect(enSub.items[0].isEnabled == othersEnabled)
                    #expect(enSub.items[2].isEnabled == othersEnabled)
                    #expect(enSub.items[3].isEnabled == othersEnabled)
                }

                // Active scroll capture blocks starting recording or regular area capture.
                shot.setScrollStateForTesting(.capturing)
                shot.startRecordingPreparation()
                #expect(shot.recordingState == .idle)

                // Active recording blocks starting scroll capture.
                shot.setScrollStateForTesting(.idle)
                shot.setRecordingStateForTesting(.recording(startedAt: .now, elapsedBeforePause: 0))
                shot.startScrollCapture()
                #expect(shot.scrollState == .idle)

                // Color-pick or static capture completion while scrollState == .selecting resets back to .idle.
                let savedPasteboard = snapshotPasteboard()
                defer { restorePasteboard(savedPasteboard) }
                shot.setRecordingStateForTesting(.idle)
                shot.setScrollStateForTesting(.selecting)
                shot.copyColorSample(ShotColor(red: 0.2, green: 0.4, blue: 0.8), asRGB: false)
                #expect(shot.scrollState == .idle)

                shot.setScrollStateForTesting(.selecting)
                shot.completeInteractiveCapture(
                    image: base,
                    scaleFactor: 2.0,
                    selection: ShotSelection(rect: CGRect(x: 10, y: 10, width: 40, height: 40), displayID: 1),
                    beautify: ShotBeautifyConfig()
                )
                #expect(shot.scrollState == .idle)
            }
        }
    }

    @Test func rendersShotPaneAndScrollHUDViewsBilingually() throws {
        let suite = "dev.softlive.ShotScrollViewTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let dumpDir = ProcessInfo.processInfo.environment["SOFTLIVE_DUMP_SHOT_PREVIEW_DIR"]
        func renderPNG<V: View>(_ view: V, size: NSSize, filename: String) throws {
            let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
            host.frame = NSRect(origin: .zero, size: size)
            host.appearance = NSAppearance(named: .aqua)
            host.layoutSubtreeIfNeeded()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            #expect(png.count > 2_000)
            if let dumpDir, !dumpDir.isEmpty {
                let dirURL = URL(filePath: dumpDir, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                try png.write(to: dirURL.appending(path: filename))
            }
        }

        try withRestoredLanguage {
            let prefs = Preferences(defaults: defaults)
            let shot = ShotController(preferences: prefs)
            let samplePreview = try makeSyntheticScrollPage(width: 200, height: 600)
            let scrollProgress = ShotScrollProgress(
                pixelWidth: 1680,
                pixelHeight: 4920,
                scaleFactor: 2.0,
                feedback: .tooFast,
                isAutoScrolling: false,
                previewImage: samplePreview
            )

            for (lang, suffix) in [(AppLanguage.zhHans, "zh"), (AppLanguage.en, "en")] {
                prefs.language = lang

                let pane = ScrollView {
                    ShotPaneView(shot: shot, preferences: prefs)
                        .padding(.horizontal, 28)
                        .padding(.vertical, 24)
                }
                .background(SoftLiveTheme.windowBackdrop)
                try renderPNG(pane, size: NSSize(width: 560, height: 760), filename: "shot_pane_\(suffix).png")

                let controlBar = ZStack {
                    Color(white: 0.25)
                    VStack(spacing: 18) {
                        ShotScrollControlBarView(
                            state: .capturing,
                            targetSize: CGSize(width: 840, height: 600),
                            progress: scrollProgress,
                            onToggleAutoScroll: {},
                            onReset: {},
                            onAction: { _ in },
                            onCancel: {}
                        )
                        ShotScrollControlBarView(
                            state: .capturing,
                            targetSize: CGSize(width: 840, height: 600),
                            progress: ShotScrollProgress(
                                pixelWidth: 1680,
                                pixelHeight: 4920,
                                scaleFactor: 2.0,
                                feedback: .autoScrolling,
                                isAutoScrolling: true,
                                previewImage: samplePreview
                            ),
                            onToggleAutoScroll: {},
                            onReset: {},
                            onAction: { _ in },
                            onCancel: {}
                        )
                        ShotScrollControlBarView(
                            state: .finalizing,
                            targetSize: CGSize(width: 840, height: 600),
                            progress: nil,
                            onToggleAutoScroll: {},
                            onReset: {},
                            onAction: { _ in },
                            onCancel: {}
                        )
                    }
                    .padding(24)
                }
                try renderPNG(controlBar, size: NSSize(width: 560, height: 340), filename: "scroll_bar_\(suffix).png")

                let inlineToolbar = ZStack {
                    Color(white: 0.22)
                    ShotInlineToolbarView(
                        state: ShotInlineToolbarState(includeWindowShadow: true),
                        placement: ShotAnchoredDockPlacement(),
                        onSelectTool: { _ in },
                        onUndo: {},
                        onRedo: {},
                        onToggleBeautify: {},
                        onBeautifyChanged: {},
                        onBeautifyStyleCommitted: {},
                        onToggleWindowShadow: {},
                        onStartScrollCapture: {},
                        onCopySelectedText: {},
                        onCopyAllText: {},
                        onAction: { _ in },
                        onCancel: {},
                        onMainRowSizeChanged: { _ in },
                        onSizeChanged: { _ in }
                    )
                }
                try renderPNG(inlineToolbar, size: NSSize(width: 680, height: 84), filename: "inline_toolbar_\(suffix).png")

                let mosaicState = ShotInlineToolbarState(includeWindowShadow: true)
                mosaicState.activeTool = .mosaic
                let redactState = ShotInlineToolbarState(includeWindowShadow: true)
                redactState.activeTool = .redact
                let redactionToolbars = ZStack {
                    Color(white: 0.22)
                    VStack(spacing: 24) {
                        ShotInlineToolbarView(
                            state: mosaicState,
                            placement: ShotAnchoredDockPlacement(),
                            onSelectTool: { _ in },
                            onUndo: {},
                            onRedo: {},
                            onToggleBeautify: {},
                            onBeautifyChanged: {},
                            onBeautifyStyleCommitted: {},
                            onToggleWindowShadow: {},
                            onStartScrollCapture: {},
                            onCopySelectedText: {},
                            onCopyAllText: {},
                            onAction: { _ in },
                            onCancel: {},
                            onMainRowSizeChanged: { _ in },
                            onSizeChanged: { _ in }
                        )
                        ShotInlineToolbarView(
                            state: redactState,
                            placement: ShotAnchoredDockPlacement(),
                            onSelectTool: { _ in },
                            onUndo: {},
                            onRedo: {},
                            onToggleBeautify: {},
                            onBeautifyChanged: {},
                            onBeautifyStyleCommitted: {},
                            onToggleWindowShadow: {},
                            onStartScrollCapture: {},
                            onCopySelectedText: {},
                            onCopyAllText: {},
                            onAction: { _ in },
                            onCancel: {},
                            onMainRowSizeChanged: { _ in },
                            onSizeChanged: { _ in }
                        )
                    }
                    .padding(16)
                }
                try renderPNG(redactionToolbars, size: NSSize(width: 680, height: 220), filename: "inline_toolbar_redaction_\(suffix).png")

                let preview1x = try makeSyntheticScrollPage(width: 264, height: 170)
                let preview2x = try makeSyntheticScrollPage(width: 264, height: 420)
                let previewTall = try makeSyntheticScrollPage(width: 264, height: 1120)
                let visibleScreen = CGRect(x: 0, y: 0, width: 1440, height: 900)
                let cardW = ShotScrollHUDLayout.previewCardWidth + ShotScrollHUDLayout.previewShadowInset * 2
                let h1x = ShotScrollHUDLayout.previewCardHeight(contentSize: CGSize(width: 264, height: 170), visibleFrame: visibleScreen) + ShotScrollHUDLayout.previewShadowInset * 2
                let h2x = ShotScrollHUDLayout.previewCardHeight(contentSize: CGSize(width: 264, height: 420), visibleFrame: visibleScreen) + ShotScrollHUDLayout.previewShadowInset * 2
                let hTall = ShotScrollHUDLayout.previewCardHeight(contentSize: CGSize(width: 264, height: 1120), visibleFrame: visibleScreen) + ShotScrollHUDLayout.previewShadowInset * 2

                let previewCards = ZStack {
                    Color(white: 0.90)
                    HStack(alignment: .top, spacing: 12) {
                        ShotScrollPreviewCardView(image: preview1x, heightRatioTenths: 10)
                            .frame(width: cardW, height: h1x)
                        ShotScrollPreviewCardView(image: preview2x, heightRatioTenths: 22)
                            .frame(width: cardW, height: h2x)
                        ShotScrollPreviewCardView(image: previewTall, heightRatioTenths: 45)
                            .frame(width: cardW, height: hTall)
                    }
                    .padding(16)
                }
                try renderPNG(previewCards, size: NSSize(width: 600, height: 550), filename: "scroll_preview_\(suffix).png")
            }
        }
    }

    // MARK: - Synthetic Scroll Page Fixtures

    private func assertForwardStitchStep(
        result: ShotScrollMatchResult,
        isFirst: Bool,
        expectedHeight: Int,
        context: String
    ) {
        if isFirst {
            #expect(result == .initial(totalHeight: expectedHeight))
        } else {
            switch result {
            case .stitched(_, let totalHeight), .pendingAdvance(_, let totalHeight):
                #expect(totalHeight == expectedHeight)
            default:
                Issue.record("Unexpected stitch result \(result) at \(context)")
            }
        }
    }

    private func makeSyntheticScrollPage(width: Int, height: Int) throws -> CGImage {
        let ctx = try #require(ShotCoordinateMath.makeRGBAContext(width: width, height: height))
        // Paint unique non-repeating multi-frequency color bands and geometric cards every 28 px.
        ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.97, blue: 0.98, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let bandHeight = 28
        let bandCount = (height + bandHeight - 1) / bandHeight
        for i in 0..<bandCount {
            // Convert top-down band index into CGContext bottom-left y.
            let topY = i * bandHeight
            let cgY = height - topY - bandHeight
            let r = CGFloat((i * 53 + 29) % 210 + 30) / 255.0
            let g = CGFloat((i * 97 + 71) % 210 + 30) / 255.0
            let b = CGFloat((i * 139 + 113) % 210 + 30) / 255.0

            ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
            let barX = CGFloat((i * 37) % max(1, width - 120)) + 16
            let barW = CGFloat(64 + (i * 23) % 52)
            ctx.fill(CGRect(x: barX, y: CGFloat(cgY + 4), width: min(barW, CGFloat(width) - barX - 8), height: 12))

            // Secondary high-contrast glyph-like blocks at distinct horizontal positions per band.
            ctx.setFillColor(CGColor(srgbRed: 1 - r * 0.6, green: 0.18, blue: 1 - b * 0.5, alpha: 1))
            for k in 0..<4 {
                let bx = CGFloat(14 + ((i * 19 + k * 67) % max(1, width - 40)))
                ctx.fill(CGRect(x: bx, y: CGFloat(cgY + 18), width: 14, height: 6))
            }
        }
        return try #require(ctx.makeImage())
    }

    private func makeStickyViewportImage(
        bodyPage: CGImage,
        bodyOffsetY: Int,
        viewportHeight: Int,
        headerHeight: Int,
        footerHeight: Int,
        scrollbarThumbY: Int
    ) throws -> CGImage {
        let width = bodyPage.width
        let movingHeight = viewportHeight - headerHeight - footerHeight
        let bodySlice = try #require(
            bodyPage.cropping(to: CGRect(x: 0, y: bodyOffsetY, width: width, height: movingHeight))
        )

        let ctx = try #require(ShotCoordinateMath.makeRGBAContext(width: width, height: viewportHeight))
        // Body in middle (CG bottom-left y = footerHeight ..< footerHeight + movingHeight).
        ctx.draw(bodySlice, in: CGRect(x: 0, y: footerHeight, width: width, height: movingHeight))

        // Fixed textured navy header at top (CG y = viewportHeight - headerHeight ..< viewportHeight).
        let headerBottomY = viewportHeight - headerHeight
        ctx.setFillColor(CGColor(srgbRed: 0.10, green: 0.18, blue: 0.42, alpha: 1))
        ctx.fill(CGRect(x: 0, y: headerBottomY, width: width, height: headerHeight))
        ctx.setFillColor(CGColor(srgbRed: 0.94, green: 0.96, blue: 1.0, alpha: 1))
        for col in stride(from: 20, to: width - 30, by: 46) {
            ctx.fill(CGRect(x: col, y: headerBottomY + 20, width: 24, height: 20))
        }

        // Fixed textured deep-purple footer at bottom (CG y = 0 ..< footerHeight).
        ctx.setFillColor(CGColor(srgbRed: 0.36, green: 0.18, blue: 0.46, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: footerHeight))
        ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.85, blue: 0.98, alpha: 1))
        ctx.fill(CGRect(x: 24, y: 14, width: width - 88, height: 24))

        // Moving overlay scrollbar thumb inside rightmost 14 px gutter (moves in opposite direction of content).
        let thumbTopDown = min(max(headerHeight, scrollbarThumbY), viewportHeight - footerHeight - 36)
        let thumbCGY = viewportHeight - thumbTopDown - 36
        ctx.setFillColor(CGColor(srgbRed: 0.15, green: 0.15, blue: 0.15, alpha: 0.9))
        ctx.fill(CGRect(x: width - 12, y: thumbCGY, width: 8, height: 36))

        return try #require(ctx.makeImage())
    }

    private func makeTranslucentHeaderViewportImage(
        bodyPage: CGImage,
        bodyOffsetY: Int,
        viewportHeight: Int,
        headerHeight: Int,
        tintShift: CGFloat
    ) throws -> CGImage {
        let width = bodyPage.width
        let bodySlice = try #require(
            bodyPage.cropping(to: CGRect(x: 0, y: bodyOffsetY, width: width, height: viewportHeight))
        )
        let ctx = try #require(ShotCoordinateMath.makeRGBAContext(width: width, height: viewportHeight))
        ctx.draw(bodySlice, in: CGRect(x: 0, y: 0, width: width, height: viewportHeight))

        // Semi-transparent frosted header whose tint shifts slightly per frame as background scrolls behind it.
        let headerBottomY = viewportHeight - headerHeight
        ctx.setFillColor(CGColor(srgbRed: 0.14 + tintShift, green: 0.22 + tintShift * 0.5, blue: 0.36, alpha: 0.88))
        ctx.fill(CGRect(x: 0, y: headerBottomY, width: width, height: headerHeight))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.92))
        ctx.fill(CGRect(x: 20, y: headerBottomY + 18, width: 110, height: 18))
        return try #require(ctx.makeImage())
    }

    private func makeSparseRepeatingPage(width: Int, height: Int) throws -> CGImage {
        let ctx = try #require(ShotCoordinateMath.makeRGBAContext(width: width, height: height))
        let rowHeight = 30
        let rows = (height + rowHeight - 1) / rowHeight

        for i in 0..<rows {
            let topY = i * rowHeight
            let cgY = height - topY - rowHeight
            // Repeating zebra background.
            let bg: CGFloat = i.isMultiple(of: 2) ? 1.0 : 0.96
            ctx.setFillColor(CGColor(srgbRed: bg, green: bg, blue: bg, alpha: 1))
            ctx.fill(CGRect(x: 0, y: cgY, width: width, height: rowHeight))

            // Sparse thin text-like strokes with unique per-row lengths & colored tags.
            let tagR = CGFloat((i * 41 + 20) % 200) / 255.0
            let tagG = CGFloat((i * 83 + 50) % 200) / 255.0
            let tagB = CGFloat((i * 127 + 90) % 200) / 255.0
            ctx.setFillColor(CGColor(srgbRed: tagR, green: tagG, blue: tagB, alpha: 1))
            ctx.fill(CGRect(x: 24, y: cgY + 10, width: 12, height: 8))

            ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.14, blue: 0.18, alpha: 1))
            let word1W = 36 + (i * 17) % 60
            let word2X = 48 + word1W + 10
            let word2W = 24 + (i * 29) % 50
            ctx.fill(CGRect(x: 44, y: cgY + 12, width: word1W, height: 4))
            if word2X + word2W < width - 36 {
                ctx.fill(CGRect(x: word2X, y: cgY + 12, width: word2W, height: 4))
            }
        }
        return try #require(ctx.makeImage())
    }
}
