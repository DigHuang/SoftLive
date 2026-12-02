import AppKit
import CoreGraphics
import Foundation
import Observation

nonisolated enum ShotRecordingFormat: String, CaseIterable, Identifiable, Sendable {
    case mp4
    case gif

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .mp4: "MP4"
        case .gif: "GIF"
        }
    }

    var fileExtension: String {
        switch self {
        case .mp4: "mp4"
        case .gif: "gif"
        }
    }
}

nonisolated enum ShotVideoCodec: String, CaseIterable, Sendable {
    case h264
    case hevc

    var displayName: String {
        switch self {
        case .h264: "H.264"
        case .hevc: "HEVC"
        }
    }
}

nonisolated enum ShotRecordingFPS: Int, CaseIterable, Sendable {
    case fps30 = 30
    case fps60 = 60

    var displayName: String { "\(rawValue) fps" }
}

nonisolated enum ShotGIFFPS: Int, CaseIterable, Sendable {
    case fps12 = 12
    case fps15 = 15
    case fps24 = 24

    var displayName: String { "\(rawValue) fps" }
}

nonisolated enum ShotGIFScale: String, CaseIterable, Sendable {
    case compact480
    case standard720
    case native

    /// Maximum exported width in pixels, or `nil` to keep the native source width.
    var maxPixelWidth: Int? {
        switch self {
        case .compact480: 480
        case .standard720: 720
        case .native: nil
        }
    }

    @MainActor var displayName: String {
        switch self {
        case .compact480: "480p"
        case .standard720: "720p"
        case .native: L10n.tr("原始尺寸", "Native")
        }
    }
}

nonisolated enum ShotRecordingTarget: Equatable, Sendable {
    /// Selected screen region in AppKit global screen points (bottom-left origin).
    case region(rect: CGRect, displayID: CGDirectDisplayID)
    /// Desktop-independent window target that tracks the window as it moves.
    case window(candidate: ShotWindowCandidate, displayID: CGDirectDisplayID)
    /// Full display in AppKit global screen points (bottom-left origin).
    case display(displayID: CGDirectDisplayID, frame: CGRect)

    var displayID: CGDirectDisplayID {
        switch self {
        case .region(_, let displayID): displayID
        case .window(_, let displayID): displayID
        case .display(let displayID, _): displayID
        }
    }

    /// Bounding rectangle in AppKit global screen points for border/HUD placement.
    var screenRect: CGRect {
        switch self {
        case .region(let rect, _): rect
        case .window(let candidate, _): candidate.frame
        case .display(_, let frame): frame
        }
    }
}

nonisolated struct ShotRecordingOptions: Equatable, Sendable {
    var format: ShotRecordingFormat = .mp4
    var codec: ShotVideoCodec = .h264
    var fps: ShotRecordingFPS = .fps30
    var gifFPS: ShotGIFFPS = .fps15
    var gifScale: ShotGIFScale = .standard720
    var includeSystemAudio: Bool = true
    var includeMicrophone: Bool = false
    var showClickHighlight: Bool = false
    var showKeystrokes: Bool = false
    var hideDesktopIcons: Bool = false
}

nonisolated enum ShotRecordingState: Equatable, Sendable {
    case idle
    case preparing
    case recording(startedAt: Date, elapsedBeforePause: TimeInterval)
    case paused(elapsed: TimeInterval)
    case finalizing

    var isActiveSession: Bool {
        switch self {
        case .recording, .paused, .finalizing: true
        case .idle, .preparing: false
        }
    }

    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }

    var isPaused: Bool {
        if case .paused = self { return true }
        return false
    }

    func elapsed(at now: Date = Date()) -> TimeInterval {
        switch self {
        case .idle, .preparing, .finalizing:
            return 0
        case .recording(let startedAt, let elapsedBeforePause):
            return max(0, elapsedBeforePause + max(0, now.timeIntervalSince(startedAt)))
        case .paused(let elapsed):
            return max(0, elapsed)
        }
    }
}

nonisolated struct ShotRecordingOutput: Sendable {
    let videoURL: URL
    let duration: TimeInterval
    let pixelSize: CGSize
    let scaleFactor: CGFloat
}

enum ShotRecordingError: LocalizedError {
    case permissionDenied
    case targetUnavailable
    case alreadyRecording
    case notRecording
    case writerSetupFailed(String)
    case noFramesCaptured
    case exportFailed(String)

    private var messages: (zh: String, en: String) {
        switch self {
        case .permissionDenied:
            ("需要「屏幕录制」权限才能录屏", "Screen Recording permission is required to record.")
        case .targetUnavailable:
            ("录制目标显示器或窗口不可用", "The recording display or window is no longer available.")
        case .alreadyRecording:
            ("已有正在进行的录屏会话", "A recording session is already active.")
        case .notRecording:
            ("当前没有正在进行的录屏", "No active recording session.")
        case .writerSetupFailed(let detail):
            ("视频编码写入失败：\(detail)", "Video encoding failed: \(detail)")
        case .noFramesCaptured:
            ("未捕获到有效画面", "No video frames were captured.")
        case .exportFailed(let detail):
            ("导出失败：\(detail)", "Export failed: \(detail)")
        }
    }

    @MainActor var localizedMessage: String {
        let pair = messages
        return L10n.tr(pair.zh, pair.en)
    }

    var errorDescription: String? {
        if Thread.isMainThread {
            return MainActor.assumeIsolated { localizedMessage }
        }
        return messages.en
    }
}

/// Recorded clip shared across Quick Access cards and the Trim & Export window.
@Observable
final class ShotRecordingDocument: Identifiable {
    let id: UUID
    let createdAt: Date
    /// Temporary high-quality MP4 source produced directly by `ShotRecordingEngine`.
    let sourceVideoURL: URL
    /// Current exported output file (MP4 or GIF), updated after trim or format conversion.
    var exportedURL: URL
    var format: ShotRecordingFormat
    let codec: ShotVideoCodec
    /// Total duration of `sourceVideoURL` in seconds.
    let duration: TimeInterval
    let pixelSize: CGSize
    let scaleFactor: CGFloat
    var thumbnail: NSImage?
    var trimStart: TimeInterval
    var trimEnd: TimeInterval
    var gifFPS: ShotGIFFPS
    var gifScale: ShotGIFScale
    var savedURL: URL?
    var isExporting: Bool = false
    private(set) var revision: Int = 0

    init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        sourceVideoURL: URL,
        exportedURL: URL? = nil,
        format: ShotRecordingFormat,
        codec: ShotVideoCodec = .h264,
        duration: TimeInterval,
        pixelSize: CGSize,
        scaleFactor: CGFloat,
        thumbnail: NSImage? = nil,
        trimStart: TimeInterval = 0,
        trimEnd: TimeInterval? = nil,
        gifFPS: ShotGIFFPS = .fps15,
        gifScale: ShotGIFScale = .standard720,
        savedURL: URL? = nil
    ) {
        let safeDuration = max(0, duration)
        let clampedStart = min(max(0, trimStart), safeDuration)
        let resolvedEnd = min(max(clampedStart, trimEnd ?? safeDuration), safeDuration)
        self.id = id
        self.createdAt = createdAt
        self.sourceVideoURL = sourceVideoURL
        self.exportedURL = exportedURL ?? sourceVideoURL
        self.format = format
        self.codec = codec
        self.duration = safeDuration
        self.pixelSize = pixelSize
        self.scaleFactor = max(scaleFactor, 1)
        self.thumbnail = thumbnail
        self.trimStart = clampedStart
        self.trimEnd = resolvedEnd
        self.gifFPS = gifFPS
        self.gifScale = gifScale
        self.savedURL = savedURL
    }

    var trimmedDuration: TimeInterval {
        max(0, trimEnd - trimStart)
    }

    var logicalSize: CGSize {
        CGSize(
            width: pixelSize.width / scaleFactor,
            height: pixelSize.height / scaleFactor
        )
    }

    func markUpdated() {
        revision &+= 1
    }
}

/// Unified Quick Access stack item representing either a screenshot or a screen recording.
enum ShotQuickAccessItem: Identifiable {
    case image(ShotDocument)
    case recording(ShotRecordingDocument)

    var id: UUID {
        switch self {
        case .image(let doc): doc.id
        case .recording(let doc): doc.id
        }
    }
}

nonisolated enum ShotRecordingFormatters {
    /// Formats a clip duration as `MM:SS` (or `MM:SS.t` when `includeTenths` is true).
    static func formatDuration(_ seconds: TimeInterval, includeTenths: Bool = false) -> String {
        let clamped = max(0, seconds)
        if includeTenths {
            let totalTenths = Int((clamped * 10).rounded())
            let mins = totalTenths / 600
            let secs = (totalTenths % 600) / 10
            let tenths = totalTenths % 10
            return String(format: "%02d:%02d.%d", mins, secs, tenths)
        }
        let totalSeconds = Int(clamped.rounded(.down))
        let mins = totalSeconds / 60
        let secs = totalSeconds % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}
