import CoreGraphics
import CoreVideo
import Foundation

/// Compact tightly-packed BGRA frame paired with a downsampled horizontal luma signature for fast vertical alignment.
nonisolated struct ShotScrollFrame: Sendable {
    static let bgraBitmapInfo = CGBitmapInfo(
        rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
    )

    struct LumaSignature: Sendable {
        let height: Int
        let sampleCount: Int
        let sampleXs: [Int]
        /// Row-major `height * sampleCount` 8-bit luma values sampled across the inner (scrollbar-free) columns.
        let luma: [UInt8]
        /// Row-major `height * 8` coarse horizontal bucket means for fast vertical alignment.
        let coarseBuckets: [Float]
        /// 4x vertically box-averaged coarse buckets (`coarseHeight4 * 8`) preventing thin-stroke aliasing during coarse search.
        let pyramid4Buckets: [Float]
        /// Per-coarse-row maximum horizontal detail energy across its 4 constituent scanlines.
        let pyramid4Energy: [Float]
        let pyramid4Height: Int
        /// Per-row horizontal detail energy (mean adjacent luma gradient), distinguishing text/UI from blank rows.
        let rowEnergy: [Float]
        /// Per-row maximum adjacent horizontal luma step (catches wide input boxes / single buttons with few edges).
        let rowMaxJump: [UInt8]
        /// Per-row mean luma across sampled columns.
        let rowMean: [Float]

        static let coarseBucketCount = 8
        static let pyramidStep = 4

        static func build(
            from bgraData: Data,
            width: Int,
            height: Int,
            bytesPerRow: Int,
            scaleFactor: CGFloat
        ) -> LumaSignature {
            bgraData.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else {
                    return LumaSignature(
                        height: 0,
                        sampleCount: 0,
                        sampleXs: [],
                        luma: [],
                        coarseBuckets: [],
                        pyramid4Buckets: [],
                        pyramid4Energy: [],
                        pyramid4Height: 0,
                        rowEnergy: [],
                        rowMaxJump: [],
                        rowMean: []
                    )
                }
                return build(
                    fromBase: base,
                    totalBytes: raw.count,
                    width: width,
                    height: height,
                    bytesPerRow: bytesPerRow,
                    scaleFactor: scaleFactor
                )
            }
        }

        static func build(
            fromBase base: UnsafePointer<UInt8>,
            totalBytes: Int,
            width: Int,
            height: Int,
            bytesPerRow: Int,
            scaleFactor: CGFloat
        ) -> LumaSignature {
            let scale = max(scaleFactor, 1)
            let marginLeft: Int
            let marginRight: Int
            if width >= 100 {
                marginLeft = min(max(2, Int((4 * scale).rounded())), width / 20)
                marginRight = min(max(12, Int((18 * scale).rounded())), width / 5)
            } else if width >= 48 {
                marginLeft = 1
                marginRight = min(8, width / 6)
            } else {
                marginLeft = 0
                marginRight = 0
            }

            let innerStart = marginLeft
            let innerWidth = max(1, width - marginLeft - marginRight)
            let sampleCount = min(innerWidth, 96)

            var sampleXs = [Int](repeating: 0, count: sampleCount)
            if sampleCount == 1 {
                sampleXs[0] = innerStart
            } else {
                let span = innerWidth - 1
                for k in 0..<sampleCount {
                    sampleXs[k] = innerStart + (k * span) / (sampleCount - 1)
                }
            }

            var luma = [UInt8](repeating: 0, count: height * sampleCount)
            var coarse = [Float](repeating: 0, count: height * coarseBucketCount)
            var rowEnergy = [Float](repeating: 0, count: height)
            var rowMaxJump = [UInt8](repeating: 0, count: height)
            var rowMean = [Float](repeating: 0, count: height)

            var bucketCounts = [Int](repeating: 0, count: coarseBucketCount)
            var sampleBuckets = [Int](repeating: 0, count: sampleCount)
            for k in 0..<sampleCount {
                let bucket = min(coarseBucketCount - 1, (k * coarseBucketCount) / sampleCount)
                sampleBuckets[k] = bucket
                bucketCounts[bucket] += 1
            }

            for y in 0..<height {
                let rowOffset = y * bytesPerRow
                let lumaRowOffset = y * sampleCount
                let coarseRowOffset = y * coarseBucketCount
                var lumaSum = 0
                var energySum = 0
                var maxJump = 0
                var prevLuma = 0

                for k in 0..<sampleCount {
                    let pxOffset = rowOffset + sampleXs[k] * 4
                    guard pxOffset + 2 < totalBytes else { continue }
                    let b = Int(base[pxOffset])
                    let g = Int(base[pxOffset + 1])
                    let r = Int(base[pxOffset + 2])
                    let yVal = (29 * b + 150 * g + 77 * r) >> 8
                    luma[lumaRowOffset + k] = UInt8(yVal)
                    lumaSum += yVal
                    coarse[coarseRowOffset + sampleBuckets[k]] += Float(yVal)
                    if k > 0 {
                        let jump = abs(yVal - prevLuma)
                        energySum += jump
                        if jump > maxJump { maxJump = jump }
                    }
                    prevLuma = yVal
                }

                rowMean[y] = Float(lumaSum) / Float(sampleCount)
                rowEnergy[y] = sampleCount > 1 ? Float(energySum) / Float(sampleCount - 1) : 0
                rowMaxJump[y] = UInt8(min(255, maxJump))
                for b in 0..<coarseBucketCount {
                    let count = bucketCounts[b]
                    if count > 0 {
                        coarse[coarseRowOffset + b] /= Float(count)
                    }
                }
            }

            let pyramid4Height = height / pyramidStep
            var pyramid4Buckets = [Float](repeating: 0, count: pyramid4Height * coarseBucketCount)
            var pyramid4Energy = [Float](repeating: 0, count: pyramid4Height)
            for py in 0..<pyramid4Height {
                let srcStart = py * pyramidStep
                let dstOff = py * coarseBucketCount
                var maxE: Float = 0
                for dy in 0..<pyramidStep {
                    let row = srcStart + dy
                    let srcOff = row * coarseBucketCount
                    if rowEnergy[row] > maxE { maxE = rowEnergy[row] }
                    for b in 0..<coarseBucketCount {
                        pyramid4Buckets[dstOff + b] += coarse[srcOff + b]
                    }
                }
                let inv = 1.0 / Float(pyramidStep)
                for b in 0..<coarseBucketCount {
                    pyramid4Buckets[dstOff + b] *= inv
                }
                pyramid4Energy[py] = maxE
            }

            return LumaSignature(
                height: height,
                sampleCount: sampleCount,
                sampleXs: sampleXs,
                luma: luma,
                coarseBuckets: coarse,
                pyramid4Buckets: pyramid4Buckets,
                pyramid4Energy: pyramid4Energy,
                pyramid4Height: pyramid4Height,
                rowEnergy: rowEnergy,
                rowMaxJump: rowMaxJump,
                rowMean: rowMean
            )
        }
    }

    let width: Int
    let height: Int
    let bytesPerRow: Int
    let bgraData: Data
    let signature: LumaSignature

    /// Allocates an uninitialized 16-byte-aligned BGRA `Data` buffer so callers that immediately overwrite
    /// every byte (`memcpy` / full rasterization) skip redundant multi-megabyte zero-filling.
    static func allocateUninitializedData(byteCount: Int) -> Data {
        guard byteCount > 0 else { return Data() }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        return Data(bytesNoCopy: raw, count: byteCount, deallocator: .custom { ptr, _ in ptr.deallocate() })
    }

    static func copyTightBGRA(
        from srcBase: UnsafeRawPointer,
        width: Int,
        height: Int,
        srcBytesPerRow: Int
    ) -> Data {
        let dstBytesPerRow = width * 4
        var data = allocateUninitializedData(byteCount: height * dstBytesPerRow)
        data.withUnsafeMutableBytes { dstRaw in
            guard let dstBase = dstRaw.baseAddress else { return }
            if srcBytesPerRow == dstBytesPerRow {
                memcpy(dstBase, srcBase, height * dstBytesPerRow)
            } else {
                for row in 0..<height {
                    memcpy(
                        dstBase.advanced(by: row * dstBytesPerRow),
                        srcBase.advanced(by: row * srcBytesPerRow),
                        dstBytesPerRow
                    )
                }
            }
        }
        return data
    }

    init(width: Int, height: Int, bytesPerRow: Int, bgraData: Data, signature: LumaSignature) {
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.bgraData = bgraData
        self.signature = signature
    }

    init?(pixelBuffer: CVPixelBuffer, scaleFactor: CGFloat) {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width >= 4, height >= 4 else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let srcBase = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let srcBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let dstBytesPerRow = width * 4
        guard srcBytesPerRow >= dstBytesPerRow else { return nil }

        let data = Self.copyTightBGRA(from: srcBase, width: width, height: height, srcBytesPerRow: srcBytesPerRow)
        self.width = width
        self.height = height
        self.bytesPerRow = dstBytesPerRow
        self.bgraData = data
        self.signature = LumaSignature.build(
            from: data,
            width: width,
            height: height,
            bytesPerRow: dstBytesPerRow,
            scaleFactor: scaleFactor
        )
    }

    init?(cgImage: CGImage, scaleFactor: CGFloat) {
        let width = cgImage.width
        let height = cgImage.height
        guard width >= 4, height >= 4 else { return nil }

        let bytesPerRow = width * 4
        var data = Data(count: height * bytesPerRow)
        let rendered = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: ShotCoordinateMath.sRGB,
                      bitmapInfo: Self.bgraBitmapInfo.rawValue
                  )
            else { return false }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }

        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.bgraData = data
        self.signature = LumaSignature.build(
            from: data,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            scaleFactor: scaleFactor
        )
    }

    /// Copies only `yRange` scanlines into a standalone strip buffer so the parent frame can be freed.
    func extractStripData(yRange: Range<Int>) -> (data: Data, height: Int)? {
        let lower = max(0, yRange.lowerBound)
        let upper = min(height, yRange.upperBound)
        guard upper > lower else { return nil }
        let startByte = lower * bytesPerRow
        let endByte = upper * bytesPerRow
        return (Data(bgraData[startByte..<endByte]), upper - lower)
    }
}

/// Outcome of submitting a newly captured live frame to `ShotScrollStitcher`.
nonisolated enum ShotScrollMatchResult: Equatable, Sendable {
    case initial(totalHeight: Int)
    case unchanged
    case stitched(deltaHeight: Int, totalHeight: Int)
    case pendingAdvance(deltaHeight: Int, totalHeight: Int)
    case scrolledBackward(shift: Int)
    case mismatchTooFast
    case reachedMaxHeight(totalHeight: Int)
}

/// Pure, deterministic vertical scroll-stitching engine.
///
/// Key invariants:
/// - Maintains `committedStrips` (all rows strictly above `anchorContentTop` in `liveAnchor`),
///   an active `liveAnchor`, and an optional `pendingTail` (small advance `< commitStride`).
/// - Cuts near the top of each verified overlap region (right below any sticky header and drop shadow),
///   which naturally deduplicates sticky headers, keeps sticky footers once at the very bottom,
///   and commits pixels only after lazy-loaded content has scrolled cleanly into view.
/// - Excludes horizontal scrollbar gutters and uses energy-weighted coarse-to-fine + RGB verification
///   so sparse text pages, repeating rows, and macOS rubber-band overscroll never corrupt the output.
nonisolated struct ShotScrollStitcher: Sendable {
    static let defaultMaxPixelHeight = 32_768
    private static let activeRowEnergyThreshold: Float = 3.0
    private static let robustRowDiffCap: Float = 28.0

    private struct StaticBands: Equatable, Sendable {
        let stickyTop: Int
        let stickyBottom: Int
        let isUnchanged: Bool
        let rowDiffs: [Float]
    }

    private enum ShiftEstimate: Equatable, Sendable {
        case unchanged
        case forward(dy: Int, overlapTop: Int, overlapBottom: Int, bodyResidual: Float)
        case backward(dy: Int)
        case mismatchTooFast
    }

    private struct RowSegment: Sendable {
        let data: Data
        let bytesPerRow: Int
        let startRow: Int
        let rowCount: Int
    }

    private struct PendingTail: Sendable {
        let frame: ShotScrollFrame
        let dy: Int
        let seamYNew: Int
        let seamYOld: Int
    }

    private struct ScoredShift {
        let dy: Int
        let score: Float
        let activeCount: Int
        let hasVerticalGradient: Bool
    }

    private struct RGBVerification {
        let mad: Float
        let activeInlierRatio: Float
        let activeInlierMAD: Float
        let allInlierRatio: Float
    }

    let maxPixelHeight: Int

    private var committedStrips: [RowSegment] = []
    private var committedHeight = 0
    private var liveAnchor: ShotScrollFrame?
    private var anchorContentTop = 0
    private var pendingTail: PendingTail?

    private(set) var frameCount = 0

    init(maxPixelHeight: Int = ShotScrollStitcher.defaultMaxPixelHeight) {
        self.maxPixelHeight = max(256, maxPixelHeight)
    }

    var pixelWidth: Int {
        liveAnchor?.width ?? 0
    }

    var totalPixelHeight: Int {
        guard let anchor = liveAnchor else { return 0 }
        let raw: Int
        if let tail = pendingTail {
            let anchorSlice = max(0, tail.seamYOld - anchorContentTop)
            let tailSlice = max(0, tail.frame.height - tail.seamYNew)
            raw = committedHeight + anchorSlice + tailSlice
        } else {
            raw = committedHeight + max(0, anchor.height - anchorContentTop)
        }
        return min(raw, maxPixelHeight)
    }

    mutating func reset() {
        committedStrips.removeAll(keepingCapacity: false)
        committedHeight = 0
        liveAnchor = nil
        anchorContentTop = 0
        pendingTail = nil
        frameCount = 0
    }

    /// Fast live-capture entry point that builds the luma signature directly from a locked `CVPixelBuffer`
    /// and rejects unchanged or max-height frames before copying the full BGRA pixel buffer.
    mutating func append(
        pixelBuffer: CVPixelBuffer,
        scaleFactor: CGFloat
    ) -> (result: ShotScrollMatchResult, frame: ShotScrollFrame?)? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width >= 4, height >= 4 else { return nil }

        if let anchor = liveAnchor {
            guard width == anchor.width, height == anchor.height else {
                return (.mismatchTooFast, nil)
            }
            if totalPixelHeight >= maxPixelHeight {
                return (.reachedMaxHeight(totalHeight: maxPixelHeight), nil)
            }
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let srcBase = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let srcBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let dstBytesPerRow = width * 4
        guard srcBytesPerRow >= dstBytesPerRow else { return nil }

        let signature = ShotScrollFrame.LumaSignature.build(
            fromBase: srcBase.assumingMemoryBound(to: UInt8.self),
            totalBytes: height * srcBytesPerRow,
            width: width,
            height: height,
            bytesPerRow: srcBytesPerRow,
            scaleFactor: scaleFactor
        )

        // Skip allocating/copying a full multi-megabyte BGRA buffer when the viewport is unchanged.
        if let tail = pendingTail {
            if Self.isFrameUnchanged(prev: tail.frame.signature, curr: signature) {
                return (.unchanged, nil)
            }
        } else if let anchor = liveAnchor {
            if Self.isFrameUnchanged(prev: anchor.signature, curr: signature) {
                return (.unchanged, nil)
            }
        }

        let bgraData = ShotScrollFrame.copyTightBGRA(
            from: srcBase,
            width: width,
            height: height,
            srcBytesPerRow: srcBytesPerRow
        )
        let frame = ShotScrollFrame(
            width: width,
            height: height,
            bytesPerRow: dstBytesPerRow,
            bgraData: bgraData,
            signature: signature
        )
        return (append(frame), frame)
    }

    mutating func append(_ frame: ShotScrollFrame) -> ShotScrollMatchResult {
        guard let anchor = liveAnchor else {
            liveAnchor = frame
            anchorContentTop = 0
            frameCount = 1
            return .initial(totalHeight: min(frame.height, maxPixelHeight))
        }

        guard frame.width == anchor.width, frame.height == anchor.height else {
            return .mismatchTooFast
        }

        if totalPixelHeight >= maxPixelHeight {
            return .reachedMaxHeight(totalHeight: maxPixelHeight)
        }

        let previousHeight = totalPixelHeight
        let result = matchAndIntegrate(frame, against: anchor, previousHeight: previousHeight)

        // If the user flicked fast past `liveAnchor` while we held an uncommitted `pendingTail`,
        // promote `pendingTail` to the new `liveAnchor` and retry matching against it before declaring too-fast.
        if case .mismatchTooFast = result, let tail = pendingTail {
            commitPendingTail(tail)
            if let promotedAnchor = liveAnchor {
                return matchAndIntegrate(frame, against: promotedAnchor, previousHeight: totalPixelHeight)
            }
        }

        return result
    }

    private func activeSegments() -> [RowSegment] {
        guard let anchor = liveAnchor else { return [] }
        var segments = committedStrips
        segments.reserveCapacity(committedStrips.count + 2)
        appendTailSegments(from: anchor, into: &segments)
        return segments
    }

    private func appendTailSegments(from anchor: ShotScrollFrame, into segments: inout [RowSegment]) {
        if let tail = pendingTail {
            let anchorSlice = max(0, tail.seamYOld - anchorContentTop)
            if anchorSlice > 0 {
                segments.append(RowSegment(data: anchor.bgraData, bytesPerRow: anchor.bytesPerRow, startRow: anchorContentTop, rowCount: anchorSlice))
            }
            let tailSlice = max(0, tail.frame.height - tail.seamYNew)
            if tailSlice > 0 {
                segments.append(RowSegment(data: tail.frame.bgraData, bytesPerRow: tail.frame.bytesPerRow, startRow: tail.seamYNew, rowCount: tailSlice))
            }
        } else {
            let anchorSlice = max(0, anchor.height - anchorContentTop)
            if anchorSlice > 0 {
                segments.append(RowSegment(data: anchor.bgraData, bytesPerRow: anchor.bytesPerRow, startRow: anchorContentTop, rowCount: anchorSlice))
            }
        }
    }

    /// Composites all committed strips plus the current anchor/tail into a pixel-exact `CGImage`.
    func makeFinalImage() -> CGImage? {
        guard let anchor = liveAnchor else { return nil }
        return Self.compositeFinalImage(
            segments: activeSegments(),
            width: anchor.width,
            bytesPerRow: anchor.bytesPerRow,
            targetHeight: totalPixelHeight
        )
    }

    /// Consuming finalizer that frees committed strips and anchor frames incrementally during compositing
    /// to keep peak memory near 1x (instead of 2x) final image size on very tall Retina captures.
    mutating func takeFinalImage() -> CGImage? {
        guard let anchor = liveAnchor else { return nil }
        let width = anchor.width
        let bytesPerRow = anchor.bytesPerRow
        let targetHeight = totalPixelHeight
        guard width > 0, targetHeight > 0 else {
            reset()
            return nil
        }

        var tailSegments: [RowSegment] = []
        tailSegments.reserveCapacity(2)
        appendTailSegments(from: anchor, into: &tailSegments)

        var strips = committedStrips
        committedStrips = []
        committedHeight = 0
        liveAnchor = nil
        anchorContentTop = 0
        pendingTail = nil
        frameCount = 0

        var composite = ShotScrollFrame.allocateUninitializedData(byteCount: targetHeight * bytesPerRow)
        var rowsWritten = 0

        composite.withUnsafeMutableBytes { dstRaw in
            guard let dstBase = dstRaw.baseAddress else { return }

            func copySegment(_ segment: RowSegment) {
                guard rowsWritten < targetHeight else { return }
                let clampedCount = min(segment.rowCount, targetHeight - rowsWritten)
                let startByte = segment.startRow * segment.bytesPerRow
                let byteCount = clampedCount * segment.bytesPerRow
                guard startByte >= 0, startByte + byteCount <= segment.data.count else { return }
                segment.data.withUnsafeBytes { srcRaw in
                    guard let srcBase = srcRaw.baseAddress else { return }
                    memcpy(dstBase.advanced(by: rowsWritten * bytesPerRow), srcBase.advanced(by: startByte), byteCount)
                }
                rowsWritten += clampedCount
            }

            // Copy and drop each committed strip in order so freed VM regions can be reclaimed while faulting composite pages.
            for idx in strips.indices {
                let seg = strips[idx]
                strips[idx] = RowSegment(data: Data(), bytesPerRow: 0, startRow: 0, rowCount: 0)
                copySegment(seg)
            }
            strips.removeAll(keepingCapacity: false)

            for idx in tailSegments.indices {
                let seg = tailSegments[idx]
                tailSegments[idx] = RowSegment(data: Data(), bytesPerRow: 0, startRow: 0, rowCount: 0)
                copySegment(seg)
            }
        }

        guard rowsWritten > 0 else { return nil }
        return Self.makeCGImage(fromBGRA: composite, width: width, height: rowsWritten)
    }

    private static func compositeFinalImage(
        segments: [RowSegment],
        width: Int,
        bytesPerRow: Int,
        targetHeight: Int
    ) -> CGImage? {
        guard width > 0, targetHeight > 0 else { return nil }

        var composite = ShotScrollFrame.allocateUninitializedData(byteCount: targetHeight * bytesPerRow)
        var rowsWritten = 0
        composite.withUnsafeMutableBytes { dstRaw in
            guard let dstBase = dstRaw.baseAddress else { return }
            for segment in segments {
                guard rowsWritten < targetHeight else { break }
                let clampedCount = min(segment.rowCount, targetHeight - rowsWritten)
                let startByte = segment.startRow * segment.bytesPerRow
                let byteCount = clampedCount * segment.bytesPerRow
                guard startByte >= 0, startByte + byteCount <= segment.data.count else { continue }
                segment.data.withUnsafeBytes { srcRaw in
                    guard let srcBase = srcRaw.baseAddress else { return }
                    memcpy(dstBase.advanced(by: rowsWritten * bytesPerRow), srcBase.advanced(by: startByte), byteCount)
                }
                rowsWritten += clampedCount
            }
        }

        guard rowsWritten > 0 else { return nil }
        return makeCGImage(fromBGRA: composite, width: width, height: rowsWritten)
    }

    /// Produces a compact downsampled preview strip for real-time HUD feedback without allocating a full-res composite.
    func makePreviewImage(maxWidth: Int = 264, maxHeight: Int = 1120) -> CGImage? {
        guard let anchor = liveAnchor else { return nil }
        let srcWidth = anchor.width
        let srcHeight = totalPixelHeight
        guard srcWidth > 0, srcHeight > 0 else { return nil }

        let dstWidth = max(1, min(maxWidth, srcWidth))
        let scale = Double(dstWidth) / Double(srcWidth)
        let idealHeight = max(1, Int((Double(srcHeight) * scale).rounded()))
        let dstHeight = min(maxHeight, idealHeight)
        let rowStartSrc = idealHeight > maxHeight
            ? max(0, srcHeight - Int((Double(maxHeight) / scale).rounded()))
            : 0
        let coveredSrcHeight = max(1, srcHeight - rowStartSrc)

        let segments = activeSegments()
        guard !segments.isEmpty else { return nil }

        var xByteOffsets = [Int](repeating: 0, count: dstWidth)
        for dx in 0..<dstWidth {
            xByteOffsets[dx] = min(srcWidth - 1, (dx * srcWidth) / dstWidth) * 4
        }

        let dstBytesPerRow = dstWidth * 4
        var previewData = ShotScrollFrame.allocateUninitializedData(byteCount: dstHeight * dstBytesPerRow)

        var segmentOffsets = [Int](repeating: 0, count: segments.count)
        var running = 0
        for idx in segments.indices {
            segmentOffsets[idx] = running
            running += segments[idx].rowCount
        }
        guard running > 0 else { return nil }

        previewData.withUnsafeMutableBytes { dstRaw in
            guard let dstBase = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return }
            xByteOffsets.withUnsafeBufferPointer { xOffBuf in
                var dy = 0
                var segIdx = 0

                while dy < dstHeight {
                    let firstSrcY = min(
                        running - 1,
                        rowStartSrc + (dy * coveredSrcHeight) / max(1, dstHeight)
                    )
                    while segIdx + 1 < segments.count && firstSrcY >= segmentOffsets[segIdx] + segments[segIdx].rowCount {
                        segIdx += 1
                    }
                    let seg = segments[segIdx]
                    let segStart = segmentOffsets[segIdx]
                    let segEnd = segStart + seg.rowCount
                    let isLastSegment = segIdx + 1 == segments.count

                    // Lock each segment's bytes once for all consecutive preview rows falling inside it.
                    seg.data.withUnsafeBytes { srcRaw in
                        guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else {
                            dy += 1
                            return
                        }
                        let srcLimit = srcRaw.count
                        while dy < dstHeight {
                            let srcY = min(
                                running - 1,
                                rowStartSrc + (dy * coveredSrcHeight) / max(1, dstHeight)
                            )
                            if !isLastSegment && srcY >= segEnd { break }

                            let localRow = seg.startRow + (srcY - segStart)
                            let srcRowOffset = localRow * seg.bytesPerRow
                            let dstRowOffset = dy * dstBytesPerRow

                            for dx in 0..<dstWidth {
                                let sx = srcRowOffset + xOffBuf[dx]
                                let dd = dstRowOffset + dx * 4
                                if sx + 2 < srcLimit {
                                    dstBase[dd] = srcBase[sx]
                                    dstBase[dd + 1] = srcBase[sx + 1]
                                    dstBase[dd + 2] = srcBase[sx + 2]
                                } else {
                                    dstBase[dd] = 0
                                    dstBase[dd + 1] = 0
                                    dstBase[dd + 2] = 0
                                }
                                dstBase[dd + 3] = 255
                            }
                            dy += 1
                        }
                    }
                }
            }
        }

        return Self.makeCGImage(fromBGRA: previewData, width: dstWidth, height: dstHeight)
    }

    // MARK: - Core Integration

    private mutating func matchAndIntegrate(
        _ frame: ShotScrollFrame,
        against anchor: ShotScrollFrame,
        previousHeight: Int
    ) -> ShotScrollMatchResult {
        // Fast allocation-free check against pendingTail when already partially scrolled.
        if let tail = pendingTail,
           Self.isFrameUnchanged(prev: tail.frame.signature, curr: frame.signature)
        {
            return .unchanged
        }

        let bands = Self.detectStaticBands(prev: anchor.signature, curr: frame.signature)
        if bands.isUnchanged {
            if let tail = pendingTail {
                return .scrolledBackward(shift: tail.dy)
            }
            return .unchanged
        }

        let estimate = Self.estimateVerticalShift(prev: anchor, curr: frame, bands: bands)
        switch estimate {
        case .unchanged:
            if let tail = pendingTail {
                return .scrolledBackward(shift: tail.dy)
            }
            return .unchanged

        case .backward(let dy):
            return .scrolledBackward(shift: dy)

        case .mismatchTooFast:
            return .mismatchTooFast

        case .forward(let dy, let overlapTop, let overlapBottom, let bodyResidual):
            if let tail = pendingTail {
                if dy == tail.dy {
                    return .unchanged
                }
                if dy < tail.dy {
                    return .scrolledBackward(shift: tail.dy - dy)
                }
            }

            guard let seam = Self.chooseSeam(
                prev: anchor.signature,
                curr: frame.signature,
                dy: dy,
                overlapTop: overlapTop,
                overlapBottom: overlapBottom,
                stickyTop: bands.stickyTop,
                anchorContentTop: anchorContentTop,
                bodyResidual: bodyResidual
            ) else {
                return .mismatchTooFast
            }

            let movingHeight = max(1, frame.height - bands.stickyTop - bands.stickyBottom)
            let commitStride = min(160, max(28, movingHeight / 5))
            let candidateTail = PendingTail(frame: frame, dy: dy, seamYNew: seam.seamYNew, seamYOld: seam.seamYOld)
            let shouldCommit = dy >= commitStride

            if shouldCommit {
                commitPendingTail(candidateTail)
            } else {
                pendingTail = candidateTail
            }

            let newHeight = totalPixelHeight
            if newHeight >= maxPixelHeight {
                if !shouldCommit, let tail = pendingTail {
                    commitPendingTail(tail)
                }
                return .reachedMaxHeight(totalHeight: maxPixelHeight)
            }

            let delta = max(0, newHeight - previousHeight)
            return shouldCommit
                ? .stitched(deltaHeight: delta, totalHeight: newHeight)
                : .pendingAdvance(deltaHeight: delta, totalHeight: newHeight)
        }
    }

    private mutating func commitPendingTail(_ tail: PendingTail) {
        guard let anchor = liveAnchor else { return }
        if tail.seamYOld > anchorContentTop,
           let extracted = anchor.extractStripData(yRange: anchorContentTop..<tail.seamYOld)
        {
            committedStrips.append(
                RowSegment(data: extracted.data, bytesPerRow: anchor.bytesPerRow, startRow: 0, rowCount: extracted.height)
            )
            committedHeight += extracted.height
        }
        liveAnchor = tail.frame
        anchorContentTop = tail.seamYNew
        pendingTail = nil
        frameCount += 1
    }

    // MARK: - Pure Matching Algorithms

    /// Allocation-free early-exit check for whether two frames are effectively identical.
    private static func isFrameUnchanged(
        prev: ShotScrollFrame.LumaSignature,
        curr: ShotScrollFrame.LumaSignature
    ) -> Bool {
        let height = min(prev.height, curr.height)
        let sampleCount = min(prev.sampleCount, curr.sampleCount)
        guard height > 0, sampleCount > 0 else { return true }

        let minChangedRows = max(2, height / 250)
        var changedRows = 0
        var maxDiff: Float = 0

        return prev.luma.withUnsafeBufferPointer { pLuma in
            curr.luma.withUnsafeBufferPointer { cLuma in
                for y in 0..<height {
                    let offset = y * sampleCount
                    var sum = 0
                    for k in 0..<sampleCount {
                        sum += abs(Int(pLuma[offset + k]) - Int(cLuma[offset + k]))
                    }
                    let meanDiff = Float(sum) / Float(sampleCount)
                    if meanDiff > 2.5 { changedRows += 1 }
                    if meanDiff > maxDiff { maxDiff = meanDiff }
                    if changedRows >= minChangedRows || maxDiff >= 6.0 {
                        return false
                    }
                }
                return true
            }
        }
    }

    /// Classifies unchanged frames and detects textured sticky top headers and bottom footers.
    private static func detectStaticBands(
        prev: ShotScrollFrame.LumaSignature,
        curr: ShotScrollFrame.LumaSignature
    ) -> StaticBands {
        let height = min(prev.height, curr.height)
        let sampleCount = min(prev.sampleCount, curr.sampleCount)
        guard height > 0, sampleCount > 0 else {
            return StaticBands(stickyTop: 0, stickyBottom: 0, isUnchanged: true, rowDiffs: [])
        }

        var rowDiffs = [Float](repeating: 0, count: height)
        var changedRows = 0
        var maxDiff: Float = 0

        prev.luma.withUnsafeBufferPointer { pLuma in
            curr.luma.withUnsafeBufferPointer { cLuma in
                for y in 0..<height {
                    let offset = y * sampleCount
                    var sum = 0
                    for k in 0..<sampleCount {
                        sum += abs(Int(pLuma[offset + k]) - Int(cLuma[offset + k]))
                    }
                    let meanDiff = Float(sum) / Float(sampleCount)
                    rowDiffs[y] = meanDiff
                    if meanDiff > 2.5 {
                        changedRows += 1
                    }
                    if meanDiff > maxDiff {
                        maxDiff = meanDiff
                    }
                }
            }
        }

        let minChangedRows = max(2, height / 250)
        if changedRows < minChangedRows && maxDiff < 6.0 {
            return StaticBands(stickyTop: 0, stickyBottom: 0, isUnchanged: true, rowDiffs: rowDiffs)
        }

        let staticThreshold: Float = 3.0
        let maxTop = Int(Double(height) * 0.45)
        let maxBottom = Int(Double(height) * 0.40)

        func isTexturedStaticBand(_ range: Range<Int>, minFeatures: Int = 2) -> Bool {
            var horizontalFeatures = 0
            var hasVerticalTransition = false
            for y in range {
                if prev.rowEnergy[y] >= 1.5 || prev.rowMaxJump[y] >= 18 {
                    horizontalFeatures += 1
                    if horizontalFeatures >= minFeatures { return true }
                }
                if y > range.lowerBound && abs(prev.rowMean[y] - prev.rowMean[y - 1]) >= 10 {
                    hasVerticalTransition = true
                }
            }
            if hasVerticalTransition { return true }
            // Check boundary contrast against the adjacent scrolling content row.
            if range.upperBound < height,
               abs(prev.rowMean[range.upperBound - 1] - prev.rowMean[range.upperBound]) >= 10
            {
                return true
            }
            if range.lowerBound > 0,
               abs(prev.rowMean[range.lowerBound] - prev.rowMean[range.lowerBound - 1]) >= 10
            {
                return true
            }
            return false
        }

        // Leading static top band (sticky header).
        var leadingStaticEnd = 0
        while leadingStaticEnd < height && rowDiffs[leadingStaticEnd] <= staticThreshold {
            leadingStaticEnd += 1
        }

        var stickyTop = 0
        if leadingStaticEnd >= 4 && leadingStaticEnd <= maxTop && isTexturedStaticBand(0..<leadingStaticEnd) {
            stickyTop = leadingStaticEnd
        }

        // Handle thin animated reading-progress bars (<= 10 px at very top) sitting above a real sticky navbar.
        if stickyTop == 0 && maxTop >= 32 {
            var y = 0
            while y <= min(12, maxTop - 24) {
                if rowDiffs[y] <= staticThreshold {
                    var bandEnd = y
                    while bandEnd < height && rowDiffs[bandEnd] <= staticThreshold {
                        bandEnd += 1
                    }
                    if bandEnd <= maxTop && bandEnd - y >= 24 && isTexturedStaticBand(y..<bandEnd, minFeatures: 4) {
                        stickyTop = bandEnd
                        break
                    }
                    y = bandEnd
                } else {
                    y += 1
                }
            }
        }

        // Trailing static bottom band (sticky footer / chat input bar).
        var trailingStaticStart = height
        while trailingStaticStart > stickyTop && rowDiffs[trailingStaticStart - 1] <= staticThreshold {
            trailingStaticStart -= 1
        }
        let rawBottom = height - trailingStaticStart
        var stickyBottom = 0
        if rawBottom >= 4 && rawBottom <= maxBottom && isTexturedStaticBand(trailingStaticStart..<height) {
            stickyBottom = rawBottom
        }

        return StaticBands(
            stickyTop: stickyTop,
            stickyBottom: stickyBottom,
            isUnchanged: false,
            rowDiffs: rowDiffs
        )
    }

    /// Estimates pixel-exact vertical scroll shift between `prev` and `curr` inside the non-sticky moving region.
    private static func estimateVerticalShift(
        prev: ShotScrollFrame,
        curr: ShotScrollFrame,
        bands: StaticBands
    ) -> ShiftEstimate {
        let pSig = prev.signature
        let cSig = curr.signature
        let height = min(pSig.height, cSig.height)
        let movingTop = bands.stickyTop
        let movingBottom = height - bands.stickyBottom
        let movingHeight = movingBottom - movingTop
        guard movingHeight >= 24 else { return .mismatchTooFast }

        let minOverlap = max(16, min(48, movingHeight / 6))
        let maxShift = min(Int(Double(movingHeight) * 0.88), movingHeight - minOverlap)
        guard maxShift >= 1 else { return .mismatchTooFast }

        let zeroShiftScore = computeZeroShiftScore(
            prev: pSig,
            curr: cSig,
            rowDiffs: bands.rowDiffs,
            movingTop: movingTop,
            movingBottom: movingBottom
        )

        // Stage 1 & 2: Forward downward scroll (`curr[y] ≈ prev[y + dy]`).
        if let forward = findBestShift(
            prev: prev,
            curr: curr,
            movingTop: movingTop,
            movingBottom: movingBottom,
            maxShift: maxShift,
            zeroShiftScore: zeroShiftScore,
            isForward: true
        ) {
            return .forward(
                dy: forward.candidate.dy,
                overlapTop: movingTop,
                overlapBottom: movingBottom - forward.candidate.dy,
                bodyResidual: forward.bodyResidual
            )
        }

        // Stage 3: Check for backward upward scroll (`curr[y + dy] ≈ prev[y]`) so rubber-band bounce doesn't warn.
        let maxBackwardShift = min(maxShift, max(16, movingHeight / 2))
        if let backward = findBestShift(
            prev: prev,
            curr: curr,
            movingTop: movingTop,
            movingBottom: movingBottom,
            maxShift: maxBackwardShift,
            zeroShiftScore: zeroShiftScore,
            isForward: false
        ), backward.candidate.score <= 8.0 {
            return .backward(dy: backward.candidate.dy)
        }

        // Stage 4: Localized in-place UI updates (blinking caret, spinner, hover highlight, ticking clock) with no scroll.
        // If no shifted alignment won and the vast majority of moving and textured rows stay static at dy == 0,
        // treat the frame as unchanged instead of flashing a false "Too fast" warning.
        var staticMovingRows = 0
        var activeMovingRows = 0
        var staticActiveRows = 0
        for y in movingTop..<movingBottom {
            let isStatic = bands.rowDiffs[y] <= 3.0
            if isStatic { staticMovingRows += 1 }
            if pSig.rowEnergy[y] >= activeRowEnergyThreshold || cSig.rowEnergy[y] >= activeRowEnergyThreshold {
                activeMovingRows += 1
                if isStatic { staticActiveRows += 1 }
            }
        }
        let staticRatio = Float(staticMovingRows) / Float(movingHeight)
        let activeStaticRatio = activeMovingRows > 0
            ? Float(staticActiveRows) / Float(activeMovingRows)
            : staticRatio
        if staticRatio >= 0.85 && activeStaticRatio >= 0.80 && zeroShiftScore <= 5.0 {
            return .unchanged
        }

        return .mismatchTooFast
    }

    @inline(__always)
    private static func weightedRowScore(
        allSum: Float,
        allCount: Int,
        activeSum: Float,
        activeCount: Int,
        emptyValue: Float
    ) -> Float {
        let allMean = allCount > 0 ? allSum / Float(allCount) : emptyValue
        if activeCount >= 2 {
            return 0.7 * (activeSum / Float(activeCount)) + 0.3 * allMean
        }
        return allMean
    }

    @inline(__always)
    private static func oddRowStep(overlap: Int, targetSamples: Int) -> Int {
        // Force an odd stride so even-aligned 2x Retina elements never alias dy with dy ± 1.
        max(1, overlap / targetSamples) | 1
    }

    @inline(__always)
    private static func alignedRowPair(
        base: Int,
        offset: Int,
        dy: Int,
        isForward: Bool
    ) -> (yPrev: Int, yCurr: Int) {
        isForward
            ? (base + dy + offset, base + offset)
            : (base + offset, base + dy + offset)
    }

    private static func computeZeroShiftScore(
        prev: ShotScrollFrame.LumaSignature,
        curr: ShotScrollFrame.LumaSignature,
        rowDiffs: [Float],
        movingTop: Int,
        movingBottom: Int
    ) -> Float {
        var allSum: Float = 0
        var allCount = 0
        var activeSum: Float = 0
        var activeCount = 0

        for y in movingTop..<movingBottom {
            let diff = min(robustRowDiffCap, rowDiffs[y])
            allSum += diff
            allCount += 1
            if prev.rowEnergy[y] >= activeRowEnergyThreshold || curr.rowEnergy[y] >= activeRowEnergyThreshold {
                activeSum += diff
                activeCount += 1
            }
        }

        return weightedRowScore(
            allSum: allSum,
            allCount: allCount,
            activeSum: activeSum,
            activeCount: activeCount,
            emptyValue: 0
        )
    }

    private static func findBestShift(
        prev: ShotScrollFrame,
        curr: ShotScrollFrame,
        movingTop: Int,
        movingBottom: Int,
        maxShift: Int,
        zeroShiftScore: Float,
        isForward: Bool
    ) -> (candidate: ScoredShift, bodyResidual: Float)? {
        let pSig = prev.signature
        let cSig = curr.signature
        let movingHeight = movingBottom - movingTop
        let step = ShotScrollFrame.LumaSignature.pyramidStep

        var fineCandidates = Set<Int>()
        for small in 1...min(12, maxShift) {
            fineCandidates.insert(small)
        }

        if movingHeight < 96 || pSig.pyramid4Height < 12 {
            // Small region: exhaustive 1-pixel coarse search directly over 8-bucket rows.
            var scores: [(dy: Int, score: Float)] = []
            scores.reserveCapacity(maxShift)
            for dy in 1...maxShift {
                let s = evaluateBucketShift(
                    prevBuckets: pSig.coarseBuckets,
                    prevEnergy: pSig.rowEnergy,
                    currBuckets: cSig.coarseBuckets,
                    currEnergy: cSig.rowEnergy,
                    start: movingTop,
                    end: movingBottom,
                    dy: dy,
                    maxSamples: 48,
                    isForward: isForward
                )
                scores.append((dy, s))
            }
            scores.sort { lhs, rhs in
                if abs(lhs.score - rhs.score) < 0.001 { return lhs.dy < rhs.dy }
                return lhs.score < rhs.score
            }
            for item in scores.prefix(20) {
                fineCandidates.insert(item.dy)
            }
        } else {
            // 4x box-averaged pyramid search: low-pass vertical averaging prevents thin text lines
            // from aliasing out between coarse steps and runs ~16x faster than unsmoothed scanning.
            let top4 = (movingTop + step - 1) / step
            let bottom4 = min(pSig.pyramid4Height, movingBottom / step)
            let moving4 = bottom4 - top4
            let maxShift4 = min(maxShift / step + 1, max(1, moving4 - 4))

            var coarseScores: [(dy4: Int, score: Float)] = []
            coarseScores.reserveCapacity(maxShift4)
            for dy4 in 1...maxShift4 {
                let s = evaluateBucketShift(
                    prevBuckets: pSig.pyramid4Buckets,
                    prevEnergy: pSig.pyramid4Energy,
                    currBuckets: cSig.pyramid4Buckets,
                    currEnergy: cSig.pyramid4Energy,
                    start: top4,
                    end: bottom4,
                    dy: dy4,
                    maxSamples: 64,
                    isForward: isForward
                )
                coarseScores.append((dy4, s))
            }

            coarseScores.sort { lhs, rhs in
                if abs(lhs.score - rhs.score) < 0.001 { return lhs.dy4 < rhs.dy4 }
                return lhs.score < rhs.score
            }

            // Keep top 12 distinct coarse peaks (including adjacent coarse bins for fractional multiples like 150 = 37.5 * 4).
            var peaks4: [Int] = []
            for item in coarseScores {
                if peaks4.allSatisfy({ abs($0 - item.dy4) >= 2 }) {
                    peaks4.append(item.dy4)
                    if peaks4.count == 12 { break }
                }
            }

            for peak4 in peaks4 {
                let center = peak4 * step
                let low = max(1, center - step)
                let high = min(maxShift, center + step)
                for dy in low...high {
                    fineCandidates.insert(dy)
                }
            }
        }

        // Fine search using full luma sample columns with odd-stride coverage so 2x Retina even rows never alias.
        var fineResults: [ScoredShift] = []
        fineResults.reserveCapacity(fineCandidates.count)
        for dy in fineCandidates.sorted() {
            let scored = evaluateFineShift(
                prev: pSig,
                curr: cSig,
                movingTop: movingTop,
                movingBottom: movingBottom,
                dy: dy,
                isForward: isForward
            )
            fineResults.append(scored)
        }

        fineResults.sort { lhs, rhs in
            if abs(lhs.score - rhs.score) < 0.01 { return lhs.dy < rhs.dy }
            return lhs.score < rhs.score
        }

        // RGB full-channel verification on top 3 distinct refined candidates + immediate ±1 px neighbors of top candidate.
        var verifyCandidates: [ScoredShift] = []
        for candidate in fineResults {
            if verifyCandidates.allSatisfy({ abs($0.dy - candidate.dy) >= 4 }) {
                verifyCandidates.append(candidate)
                if verifyCandidates.count == 3 { break }
            }
        }
        if let top = verifyCandidates.first {
            for delta in [-1, 1] {
                let neighbor = top.dy + delta
                if neighbor >= 1, neighbor <= maxShift,
                   !verifyCandidates.contains(where: { $0.dy == neighbor })
                {
                    let scored = fineResults.first(where: { $0.dy == neighbor })
                        ?? evaluateFineShift(
                            prev: pSig,
                            curr: cSig,
                            movingTop: movingTop,
                            movingBottom: movingBottom,
                            dy: neighbor,
                            isForward: isForward
                        )
                    verifyCandidates.append(scored)
                }
            }
        }

        var winner: (candidate: ScoredShift, rgb: RGBVerification)?
        for candidate in verifyCandidates {
            let rgb = evaluateRGBShift(
                prev: prev,
                curr: curr,
                movingTop: movingTop,
                movingBottom: movingBottom,
                dy: candidate.dy,
                isForward: isForward
            )
            if let current = winner {
                // Prefer noticeably lower robust RGB error; if virtually tied (< 0.15), prefer smaller shift (larger overlap).
                if rgb.mad + 0.15 < current.rgb.mad
                    || (abs(rgb.mad - current.rgb.mad) <= 0.15 && candidate.dy < current.candidate.dy)
                {
                    winner = (candidate, rgb)
                }
            } else {
                winner = (candidate, rgb)
            }
        }

        guard let best = winner else { return nil }
        let overlapH = movingHeight - best.candidate.dy
        let minActive = max(2, min(8, overlapH / 24))
        let maxLumaThreshold: Float = isForward ? 12.0 : 8.0
        let maxRGBThreshold: Float = isForward ? 14.0 : 9.5

        let bodyResidual = best.rgb.activeInlierMAD.isFinite ? best.rgb.activeInlierMAD : best.rgb.mad
        if best.candidate.activeCount >= minActive {
            let improvesOverZero = best.candidate.score < zeroShiftScore * 0.65
                || (zeroShiftScore - best.candidate.score >= 3.0 && best.candidate.score <= 6.0)
            let standardMatch = best.candidate.score <= maxLumaThreshold
                && best.rgb.mad <= maxRGBThreshold
                && improvesOverZero
            // Robust partial-occluder match: handles translucent Liquid Glass sticky headers/footers or floating buttons
            // that shift color slightly on scroll while >= 60% of textured overlap rows align pixel-for-pixel.
            // Require overall robust RGB error to beat `dy == 0` so stationary in-place animations never phantom-match `dy = 1`.
            let robustOccludedMatch = isForward
                && zeroShiftScore >= 4.0
                && best.rgb.mad < zeroShiftScore * 0.85
                && best.rgb.activeInlierRatio >= 0.60
                && best.rgb.allInlierRatio >= 0.58
                && best.rgb.activeInlierMAD <= 6.5
                && best.rgb.activeInlierMAD < zeroShiftScore * 0.45
            guard standardMatch || robustOccludedMatch else { return nil }
            return (best.candidate, bodyResidual)
        }

        // Low-texture fallback (e.g. smooth vertical color gradient with no sharp horizontal edges).
        guard best.candidate.hasVerticalGradient,
              best.rgb.mad <= 3.0,
              zeroShiftScore >= 6.0,
              best.rgb.mad < zeroShiftScore * 0.45
        else { return nil }

        return (best.candidate, bodyResidual)
    }

    private static func evaluateBucketShift(
        prevBuckets: [Float],
        prevEnergy: [Float],
        currBuckets: [Float],
        currEnergy: [Float],
        start: Int,
        end: Int,
        dy: Int,
        maxSamples: Int,
        isForward: Bool
    ) -> Float {
        let overlap = (end - start) - dy
        guard overlap > 0 else { return .greatestFiniteMagnitude }

        let rowStep = max(1, overlap / maxSamples)
        let buckets = ShotScrollFrame.LumaSignature.coarseBucketCount

        return prevBuckets.withUnsafeBufferPointer { pBuf in
            currBuckets.withUnsafeBufferPointer { cBuf in
                prevEnergy.withUnsafeBufferPointer { pE in
                    currEnergy.withUnsafeBufferPointer { cE in
                        var allSum: Float = 0
                        var allCount = 0
                        var activeSum: Float = 0
                        var activeCount = 0

                        var i = 0
                        while i < overlap {
                            let (yPrev, yCurr) = alignedRowPair(base: start, offset: i, dy: dy, isForward: isForward)
                            let pOff = yPrev * buckets
                            let cOff = yCurr * buckets
                            var diff: Float = 0
                            for b in 0..<buckets {
                                diff += abs(pBuf[pOff + b] - cBuf[cOff + b])
                            }
                            diff = min(robustRowDiffCap, diff / Float(buckets))
                            allSum += diff
                            allCount += 1
                            if pE[yPrev] >= activeRowEnergyThreshold || cE[yCurr] >= activeRowEnergyThreshold {
                                activeSum += diff
                                activeCount += 1
                            }
                            i += rowStep
                        }

                        return weightedRowScore(
                            allSum: allSum,
                            allCount: allCount,
                            activeSum: activeSum,
                            activeCount: activeCount,
                            emptyValue: .greatestFiniteMagnitude
                        )
                    }
                }
            }
        }
    }

    private static func evaluateFineShift(
        prev: ShotScrollFrame.LumaSignature,
        curr: ShotScrollFrame.LumaSignature,
        movingTop: Int,
        movingBottom: Int,
        dy: Int,
        isForward: Bool
    ) -> ScoredShift {
        let overlapH = (movingBottom - movingTop) - dy
        guard overlapH > 0 else {
            return ScoredShift(dy: dy, score: .greatestFiniteMagnitude, activeCount: 0, hasVerticalGradient: false)
        }

        let sampleCount = prev.sampleCount
        let rowStep = oddRowStep(overlap: overlapH, targetSamples: 160)

        return prev.luma.withUnsafeBufferPointer { pLuma in
            curr.luma.withUnsafeBufferPointer { cLuma in
                prev.rowEnergy.withUnsafeBufferPointer { pEnergy in
                    curr.rowEnergy.withUnsafeBufferPointer { cEnergy in
                        curr.rowMean.withUnsafeBufferPointer { cMean in
                            var allSum: Float = 0
                            var allCount = 0
                            var activeSum: Float = 0
                            var activeCount = 0
                            var verticalGradSum: Float = 0
                            var prevMeanSample: Float?

                            var i = 0
                            while i < overlapH {
                                let (yPrev, yCurr) = alignedRowPair(base: movingTop, offset: i, dy: dy, isForward: isForward)
                                let pOff = yPrev * sampleCount
                                let cOff = yCurr * sampleCount
                                var sum = 0
                                for k in 0..<sampleCount {
                                    sum += abs(Int(pLuma[pOff + k]) - Int(cLuma[cOff + k]))
                                }
                                let diff = min(robustRowDiffCap, Float(sum) / Float(sampleCount))
                                allSum += diff
                                allCount += 1

                                if pEnergy[yPrev] >= activeRowEnergyThreshold || cEnergy[yCurr] >= activeRowEnergyThreshold {
                                    activeSum += diff
                                    activeCount += 1
                                }

                                let curMean = cMean[yCurr]
                                if let last = prevMeanSample {
                                    verticalGradSum += abs(curMean - last)
                                }
                                prevMeanSample = curMean
                                i += rowStep
                            }

                            let hasVerticalGradient = allCount > 2 && (verticalGradSum / Float(allCount - 1)) >= 1.2
                            let score = weightedRowScore(
                                allSum: allSum,
                                allCount: allCount,
                                activeSum: activeSum,
                                activeCount: activeCount,
                                emptyValue: .greatestFiniteMagnitude
                            )

                            return ScoredShift(
                                dy: dy,
                                score: score,
                                activeCount: activeCount,
                                hasVerticalGradient: hasVerticalGradient
                            )
                        }
                    }
                }
            }
        }
    }

    private static func evaluateRGBShift(
        prev: ShotScrollFrame,
        curr: ShotScrollFrame,
        movingTop: Int,
        movingBottom: Int,
        dy: Int,
        isForward: Bool
    ) -> RGBVerification {
        let fallback = RGBVerification(
            mad: .greatestFiniteMagnitude,
            activeInlierRatio: 0,
            activeInlierMAD: .greatestFiniteMagnitude,
            allInlierRatio: 0
        )
        let overlapH = (movingBottom - movingTop) - dy
        guard overlapH > 0 else { return fallback }

        let sampleXs = prev.signature.sampleXs
        let sampleCount = sampleXs.count
        guard sampleCount > 0 else { return fallback }

        let rowStep = oddRowStep(overlap: overlapH, targetSamples: 220)
        let pStride = prev.bytesPerRow
        let cStride = curr.bytesPerRow
        let inlierThreshold: Float = 10.0

        return prev.bgraData.withUnsafeBytes { pRaw in
            curr.bgraData.withUnsafeBytes { cRaw in
                guard let pBase = pRaw.bindMemory(to: UInt8.self).baseAddress,
                      let cBase = cRaw.bindMemory(to: UInt8.self).baseAddress
                else { return fallback }

                var allSum: Float = 0
                var allCount = 0
                var allInliers = 0
                var activeSum: Float = 0
                var activeCount = 0
                var activeInliers = 0
                var activeInlierSum: Float = 0

                var i = 0
                while i < overlapH {
                    let (yPrev, yCurr) = alignedRowPair(base: movingTop, offset: i, dy: dy, isForward: isForward)
                    let pRow = yPrev * pStride
                    let cRow = yCurr * cStride
                    var diffSum = 0

                    for k in 0..<sampleCount {
                        let px = sampleXs[k] * 4
                        let pIdx = pRow + px
                        let cIdx = cRow + px
                        diffSum += abs(Int(pBase[pIdx]) - Int(cBase[cIdx]))
                        diffSum += abs(Int(pBase[pIdx + 1]) - Int(cBase[cIdx + 1]))
                        diffSum += abs(Int(pBase[pIdx + 2]) - Int(cBase[cIdx + 2]))
                    }

                    let rawMAD = Float(diffSum) / Float(sampleCount * 3)
                    let cappedMAD = min(robustRowDiffCap, rawMAD)
                    allSum += cappedMAD
                    allCount += 1
                    if rawMAD <= inlierThreshold {
                        allInliers += 1
                    }
                    if prev.signature.rowEnergy[yPrev] >= activeRowEnergyThreshold
                        || curr.signature.rowEnergy[yCurr] >= activeRowEnergyThreshold
                    {
                        activeSum += cappedMAD
                        activeCount += 1
                        if rawMAD <= inlierThreshold {
                            activeInliers += 1
                            activeInlierSum += rawMAD
                        }
                    }
                    i += rowStep
                }

                let mad = weightedRowScore(
                    allSum: allSum,
                    allCount: allCount,
                    activeSum: activeSum,
                    activeCount: activeCount,
                    emptyValue: .greatestFiniteMagnitude
                )
                let allInlierRatio = allCount > 0 ? Float(allInliers) / Float(allCount) : 0
                let activeInlierRatio = activeCount > 0 ? Float(activeInliers) / Float(activeCount) : 0
                let activeInlierMAD = activeInliers > 0
                    ? activeInlierSum / Float(activeInliers)
                    : .greatestFiniteMagnitude
                return RGBVerification(
                    mad: mad,
                    activeInlierRatio: activeInlierRatio,
                    activeInlierMAD: activeInlierMAD,
                    allInlierRatio: allInlierRatio
                )
            }
        }
    }

    /// Selects a pixel-exact handoff row near the top of the verified overlap, clear of opaque or translucent sticky headers.
    private static func chooseSeam(
        prev: ShotScrollFrame.LumaSignature,
        curr: ShotScrollFrame.LumaSignature,
        dy: Int,
        overlapTop: Int,
        overlapBottom: Int,
        stickyTop: Int,
        anchorContentTop: Int,
        bodyResidual: Float
    ) -> (seamYNew: Int, seamYOld: Int)? {
        let minAllowed = max(overlapTop, anchorContentTop - dy)
        if minAllowed >= overlapBottom {
            // If a newly appearing sticky footer shrank `overlapBottom` below `anchorContentTop - dy`,
            // perform a zero-row handoff from `anchor` into `curr` so `anchorContentTop` moves back into the moving band.
            let fallbackYNew = anchorContentTop - dy
            if fallbackYNew >= overlapTop, fallbackYNew >= 0, fallbackYNew < curr.height, anchorContentTop < prev.height {
                return (seamYNew: fallbackYNew, seamYOld: anchorContentTop)
            }
            return nil
        }

        let availableOverlap = overlapBottom - minAllowed
        let shadowClearance = stickyTop > 0 ? min(14, availableOverlap / 4) : 0
        let searchStart = min(minAllowed + shadowClearance, overlapBottom - 1)
        // Anchor the translucent-header scan window to `overlapTop` (never ratcheting downward from `anchorContentTop`)
        // and keep the seam safely above `overlapBottom - 1` so future frames cannot deadlock.
        let maxSeamFromTop = overlapTop + max(40, Int(Double(curr.height) * 0.35))
        let tailMargin = availableOverlap > 2 ? min(16, availableOverlap / 3) : 0
        let maxSafeSeam = max(searchStart + 1, overlapBottom - tailMargin)
        let searchEnd = min(maxSafeSeam, max(searchStart + 16, maxSeamFromTop))
        let cleanRowThreshold = max(1.5, min(5.0, bodyResidual * 1.5 + 1.0))

        let sampleCount = prev.sampleCount
        var bestY = searchStart
        var bestErr: Float = .greatestFiniteMagnitude

        prev.luma.withUnsafeBufferPointer { pLuma in
            curr.luma.withUnsafeBufferPointer { cLuma in
                for y in searchStart..<searchEnd {
                    let low = max(minAllowed, y - 1)
                    let high = min(overlapBottom - 1, y + 1)
                    var sum = 0
                    var rows = 0
                    for r in low...high {
                        let pOff = (r + dy) * sampleCount
                        let cOff = r * sampleCount
                        for k in 0..<sampleCount {
                            sum += abs(Int(pLuma[pOff + k]) - Int(cLuma[cOff + k]))
                        }
                        rows += 1
                    }
                    let err = Float(sum) / Float(max(1, rows * sampleCount))
                    if err < bestErr {
                        bestErr = err
                        bestY = y
                        // Stop promptly once a row matches the verified scrolling body residual.
                        if err <= cleanRowThreshold { break }
                    }
                }
            }
        }

        return (seamYNew: bestY, seamYOld: bestY + dy)
    }

    private static func makeCGImage(fromBGRA data: Data, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let bytesPerRow = width * 4
        guard data.count >= height * bytesPerRow,
              let provider = CGDataProvider(data: data as CFData)
        else { return nil }

        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: ShotCoordinateMath.sRGB,
            bitmapInfo: ShotScrollFrame.bgraBitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
