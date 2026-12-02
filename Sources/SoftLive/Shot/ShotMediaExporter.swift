import AppKit
@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Shared timestamped filename, collision-safe destination, and temp-directory pruning helpers for Shot.
nonisolated enum ShotFileStorage {
    private static let filenameDateFormat = Date.VerbatimFormatStyle(
        format: "\(year: .padded(4))-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)",
        locale: Locale(identifier: "en_US_POSIX"),
        timeZone: .autoupdatingCurrent,
        calendar: Calendar(identifier: .gregorian)
    )

    static let defaultMaxStagingFiles = 12
    static let defaultMaxStagingAge: TimeInterval = 24 * 60 * 60

    static func filenameStem(prefix: String, date: Date) -> String {
        "\(prefix) \(date.formatted(filenameDateFormat))"
    }

    static func ensureDirectory(_ directory: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path(percentEncoded: false)) {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    static func uniqueSaveURL(
        prefix: String,
        fileExtension: String,
        in directory: URL,
        date: Date = Date()
    ) -> URL {
        let fm = FileManager.default
        let baseName = filenameStem(prefix: prefix, date: date)
        var candidate = directory.appending(path: "\(baseName).\(fileExtension)")
        var suffix = 2
        while fm.fileExists(atPath: candidate.path(percentEncoded: false)) {
            candidate = directory.appending(path: "\(baseName) (\(suffix)).\(fileExtension)")
            suffix += 1
        }
        return candidate
    }

    static func canonicalPath(_ url: URL) -> String {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
        return path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
    }

    static func isFile(_ url: URL, inside directory: URL) -> Bool {
        let root = canonicalPath(directory)
        let target = canonicalPath(url)
        return target.hasPrefix(root + "/")
    }

    static func pruneDirectory(
        _ directory: URL,
        keeping protectedURLs: Set<URL> = [],
        maxFiles: Int = defaultMaxStagingFiles,
        maxAge: TimeInterval = defaultMaxStagingAge,
        now: Date = Date()
    ) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let protectedPaths = Set(protectedURLs.map(canonicalPath))
        let cutoff = now.addingTimeInterval(-maxAge)
        var protectedCount = 0
        var candidates: [(url: URL, modifiedAt: Date)] = []

        for entry in entries {
            let path = canonicalPath(entry)
            if protectedPaths.contains(path) {
                protectedCount += 1
                continue
            }
            let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let modifiedAt = values?.contentModificationDate ?? .distantPast
            if modifiedAt < cutoff {
                try? fm.removeItem(at: entry)
            } else {
                candidates.append((entry, modifiedAt))
            }
        }

        let allowedUnprotected = max(0, maxFiles - protectedCount)
        if candidates.count > allowedUnprotected {
            candidates.sort { $0.modifiedAt > $1.modifiedAt }
            for stale in candidates.dropFirst(allowedUnprotected) {
                try? fm.removeItem(at: stale.url)
            }
        }
    }
}

/// Pure offscreen media trim, MP4/GIF export, thumbnail/filmstrip generation, and file pasteboard helpers for Shot recording.
nonisolated enum ShotMediaExporter {
    private static var recordingsTempDirectory: URL {
        FileManager.default.temporaryDirectory
            .appending(path: "SoftLiveRecordings", directoryHint: .isDirectory)
    }

    static func makeTempURL(prefix: String = "recording", format: ShotRecordingFormat) -> URL {
        let dir = recordingsTempDirectory
        try? ShotFileStorage.ensureDirectory(dir)
        let shortID = UUID().uuidString.prefix(8)
        return dir.appending(path: "\(prefix)-\(shortID).\(format.fileExtension)")
    }

    /// Removes `url` only when it resolves strictly inside `recordingsTempDirectory`.
    static func removeFileIfTemporary(_ url: URL) {
        guard ShotFileStorage.isFile(url, inside: recordingsTempDirectory) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Prunes stale temporary recording files while retaining active URLs.
    static func pruneTempDirectory(
        keeping activeURLs: Set<URL> = [],
        now: Date = Date(),
        directory: URL = recordingsTempDirectory
    ) {
        ShotFileStorage.pruneDirectory(directory, keeping: activeURLs, now: now)
    }

    /// Dispatches a trim/conversion export to either MP4 or GIF based on `format`.
    static func export(
        sourceURL: URL,
        trimRange: ClosedRange<TimeInterval>? = nil,
        format: ShotRecordingFormat,
        codec: ShotVideoCodec = .h264,
        gifFPS: ShotGIFFPS = .fps15,
        gifScale: ShotGIFScale = .standard720,
        to destinationURL: URL
    ) async throws -> URL {
        switch format {
        case .mp4:
            return try await exportMP4(
                sourceURL: sourceURL,
                trimRange: trimRange,
                codec: codec,
                to: destinationURL
            )
        case .gif:
            return try await exportGIF(
                sourceURL: sourceURL,
                trimRange: trimRange,
                fps: gifFPS.rawValue,
                maxWidth: gifScale.maxPixelWidth,
                to: destinationURL
            )
        }
    }

    /// Exports `sourceURL` as MP4, optionally trimmed to `trimRange` and encoded with `codec`.
    /// Uses an instant lossless copy when untrimmed and the source already uses `codec`.
    static func exportMP4(
        sourceURL: URL,
        trimRange: ClosedRange<TimeInterval>? = nil,
        codec: ShotVideoCodec = .h264,
        to destinationURL: URL
    ) async throws -> URL {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: sourceURL)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else {
            throw ShotRecordingError.exportFailed("Invalid source duration")
        }
        try Task.checkCancellation()

        let isTrimmed: Bool
        let resolvedRange: CMTimeRange
        if let trimRange {
            let start = min(max(0, trimRange.lowerBound), max(0, duration - 0.05))
            let end = min(max(start + 0.05, trimRange.upperBound), duration)
            isTrimmed = start > 0.05 || (duration - end) > 0.05
            resolvedRange = CMTimeRange(
                start: CMTime(seconds: start, preferredTimescale: 600),
                end: CMTime(seconds: end, preferredTimescale: 600)
            )
        } else {
            isTrimmed = false
            resolvedRange = CMTimeRange(
                start: .zero,
                duration: CMTime(seconds: duration, preferredTimescale: 600)
            )
        }

        let sameFile = ShotFileStorage.canonicalPath(sourceURL) == ShotFileStorage.canonicalPath(destinationURL)
        let sourceMatchesCodec = await videoTrackMatchesCodec(asset: asset, codec: codec)
        try Task.checkCancellation()

        if !isTrimmed && sourceMatchesCodec {
            if sameFile {
                return destinationURL
            }
            try prepareDestination(destinationURL)
            try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
            return destinationURL
        }

        let exportTargetURL: URL
        if sameFile {
            let parent = destinationURL.deletingLastPathComponent()
            try ShotFileStorage.ensureDirectory(parent)
            exportTargetURL = parent.appending(
                path: ".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString.prefix(8)).mp4"
            )
        } else {
            try prepareDestination(destinationURL)
            exportTargetURL = destinationURL
        }

        let preset = exportPreset(for: codec)
        guard let session = AVAssetExportSession(asset: asset, presetName: preset)
            ?? AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality)
        else {
            throw ShotRecordingError.exportFailed("Unable to create export session")
        }

        session.timeRange = resolvedRange
        session.shouldOptimizeForNetworkUse = true

        do {
            try await session.export(to: exportTargetURL, as: .mp4)
            try Task.checkCancellation()
            if sameFile {
                _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: exportTargetURL)
            }
            return destinationURL
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: exportTargetURL)
            throw CancellationError()
        } catch {
            try? FileManager.default.removeItem(at: exportTargetURL)
            if Task.isCancelled {
                throw CancellationError()
            }
            throw ShotRecordingError.exportFailed(error.localizedDescription)
        }
    }

    /// Exports `sourceURL` (optionally trimmed to `trimRange`) as an animated GIF via native ImageIO.
    /// Streams one decoded frame at a time into `CGImageDestination` for O(1) RAM usage and crisp per-frame local color tables.
    static func exportGIF(
        sourceURL: URL,
        trimRange: ClosedRange<TimeInterval>? = nil,
        fps: Int = 15,
        maxWidth: Int? = 720,
        to destinationURL: URL
    ) async throws -> URL {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: sourceURL)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else {
            throw ShotRecordingError.exportFailed("Invalid source duration")
        }
        try Task.checkCancellation()

        let clampedFPS = min(max(fps, 1), 30)
        let start = min(max(0, trimRange?.lowerBound ?? 0), max(0, duration - 0.05))
        let end = min(max(start + 0.05, trimRange?.upperBound ?? duration), duration)
        let span = max(0.05, end - start)
        let frameDelay = 1.0 / Double(clampedFPS)

        let frameCount = max(2, Int(ceil(span * Double(clampedFPS))))
        let requestedTimes: [CMTime] = (0..<frameCount).map { index in
            let offset = min(Double(index) * frameDelay, max(0, span - 0.005))
            return CMTime(seconds: start + offset, preferredTimescale: 600)
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let tolerance = CMTime(seconds: min(0.015, frameDelay * 0.25), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        if let maxWidth, maxWidth > 0, let naturalSize = await transformedVideoSize(asset: asset), naturalSize.width > CGFloat(maxWidth) {
            let scale = CGFloat(maxWidth) / naturalSize.width
            generator.maximumSize = CGSize(
                width: CGFloat(maxWidth),
                height: max(2, (naturalSize.height * scale).rounded())
            )
        }
        try Task.checkCancellation()

        let fileProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0,
                kCGImagePropertyGIFHasGlobalColorMap: false,
            ] as [CFString: Any],
        ]
        let frameProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFUnclampedDelayTime: frameDelay,
                kCGImagePropertyGIFDelayTime: frameDelay,
            ] as [CFString: Any],
        ]

        var destination: CGImageDestination?
        var lastImage: CGImage?
        var finalized = false
        defer {
            if destination != nil, !finalized {
                try? FileManager.default.removeItem(at: destinationURL)
            }
        }

        for (index, time) in requestedTimes.enumerated() {
            try Task.checkCancellation()
            let decoded = try? await generator.image(at: time).image
            try Task.checkCancellation()

            guard let frame = decoded ?? lastImage else {
                continue
            }
            lastImage = frame

            if destination == nil {
                try prepareDestination(destinationURL)
                let remainingCount = requestedTimes.count - index
                guard let created = CGImageDestinationCreateWithURL(
                    destinationURL as CFURL,
                    UTType.gif.identifier as CFString,
                    remainingCount,
                    nil
                ) else {
                    throw ShotRecordingError.exportFailed("Unable to create GIF destination")
                }
                CGImageDestinationSetProperties(created, fileProperties as CFDictionary)
                destination = created
            }

            if let destination {
                autoreleasepool {
                    CGImageDestinationAddImage(destination, frame, frameProperties as CFDictionary)
                }
            }
        }

        guard let destination else {
            throw ShotRecordingError.exportFailed("No frames decoded for GIF")
        }
        try Task.checkCancellation()

        guard autoreleasepool(invoking: { CGImageDestinationFinalize(destination) }) else {
            throw ShotRecordingError.exportFailed("Failed to finalize GIF file")
        }
        finalized = true
        return destinationURL
    }

    /// Generates a single thumbnail frame at `time` (seconds), falling back to `0s` if needed.
    static func generateThumbnail(for url: URL, at time: TimeInterval = 0) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.2, preferredTimescale: 600)

        let requested = CMTime(seconds: max(0, time), preferredTimescale: 600)
        if let result = try? await generator.image(at: requested) {
            return result.image
        }
        if time > 0, let fallback = try? await generator.image(at: .zero) {
            return fallback.image
        }
        return nil
    }

    /// Generates a Retina-scaled `NSImage` thumbnail at `time` (seconds).
    @MainActor
    static func generateThumbnailImage(
        for url: URL,
        at time: TimeInterval = 0,
        scaleFactor: CGFloat
    ) async -> NSImage? {
        guard let cg = await generateThumbnail(for: url, at: time) else { return nil }
        let scale = max(scaleFactor, 1)
        return NSImage(
            cgImage: cg,
            size: NSSize(width: CGFloat(cg.width) / scale, height: CGFloat(cg.height) / scale)
        )
    }

    /// Generates `count` evenly spaced filmstrip frames scaled to `targetHeight` for the trim timeline.
    static func generateFilmstrip(for url: URL, count: Int, targetHeight: CGFloat) async -> [CGImage] {
        let clampedCount = min(max(count, 1), 32)
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration).seconds,
              duration.isFinite, duration > 0
        else { return [] }

        let safeHeight = max(24, targetHeight)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: safeHeight * 4, height: safeHeight)
        let tolerance = CMTime(seconds: max(0.05, duration / Double(clampedCount * 2)), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        let maxSampleTime = max(0, duration - 0.02)
        let times: [CMTime] = (0..<clampedCount).map { index in
            let fraction = clampedCount == 1 ? 0 : Double(index) / Double(clampedCount - 1)
            return CMTime(seconds: maxSampleTime * fraction, preferredTimescale: 600)
        }

        var frames: [(CMTime, CGImage)] = []
        frames.reserveCapacity(clampedCount)
        for await result in generator.images(for: times) {
            if Task.isCancelled { return [] }
            if let image = try? result.image {
                frames.append((result.requestedTime, image))
            }
        }
        frames.sort { $0.0 < $1.0 }
        return frames.map(\.1)
    }

    /// Writes `url` as a file reference on the system pasteboard for direct pasting into Messenger, Slack, Finder, or browsers.
    @MainActor
    static func copyFileToPasteboard(_ url: URL) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([url as NSURL])
    }

    /// Copies `sourceURL` into `directory` using a collision-safe timestamped `SoftLive Recording` filename.
    static func saveMedia(
        from sourceURL: URL,
        format: ShotRecordingFormat,
        to directory: URL,
        date: Date = Date()
    ) throws -> URL {
        try ShotFileStorage.ensureDirectory(directory)
        let destination = ShotFileStorage.uniqueSaveURL(
            prefix: "SoftLive Recording",
            fileExtension: format.fileExtension,
            in: directory,
            date: date
        )
        try FileManager.default.copyItem(at: sourceURL, to: destination)
        return destination
    }

    // MARK: - Private Helpers

    private static func exportPreset(for codec: ShotVideoCodec) -> String {
        switch codec {
        case .h264: AVAssetExportPresetHighestQuality
        case .hevc: AVAssetExportPresetHEVCHighestQuality
        }
    }

    private static func videoTrackMatchesCodec(asset: AVURLAsset, codec: ShotVideoCodec) async -> Bool {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let descriptions = try? await track.load(.formatDescriptions),
              let firstDesc = descriptions.first
        else { return false }

        let subType = CMFormatDescriptionGetMediaSubType(firstDesc)
        switch codec {
        case .h264: return subType == kCMVideoCodecType_H264
        case .hevc: return subType == kCMVideoCodecType_HEVC
        }
    }

    private static func transformedVideoSize(asset: AVURLAsset) async -> CGSize? {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let natural = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform)
        else { return nil }

        let transformed = CGRect(origin: .zero, size: natural).applying(transform)
        return CGSize(width: abs(transformed.width), height: abs(transformed.height))
    }

    private static func prepareDestination(_ url: URL) throws {
        try ShotFileStorage.ensureDirectory(url.deletingLastPathComponent())
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path(percentEncoded: false)) {
            try fm.removeItem(at: url)
        }
    }
}
