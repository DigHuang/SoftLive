import CoreGraphics
import Foundation

/// Selection intent when opening the full-screen frozen capture overlay.
nonisolated enum ShotCaptureIntent: Equatable, Sendable {
    /// Standard screenshot flow (hover/drag -> frozen inline annotation toolbar -> commit or transition to scroll).
    case standard
    /// Direct scrolling-capture flow (hover/drag -> immediately start live vertical scrolling capture).
    case scrollCapture
}

/// Lifecycle state for an active scrolling long-screenshot session.
nonisolated enum ShotScrollState: Equatable, Sendable {
    case idle
    case selecting
    case capturing
    case finalizing

    var isActiveSession: Bool {
        switch self {
        case .capturing, .finalizing: true
        case .idle, .selecting: false
        }
    }
}

/// Real-time guidance shown on the scrolling-capture HUD border and control bar.
nonisolated enum ShotScrollFeedback: Equatable, Sendable {
    case ready
    case stitching
    case autoScrolling
    case reachedBottom
    case tooFast
    case scrolledBackward
    case reachedLimit

    @MainActor var localizedTitle: String {
        switch self {
        case .ready:
            L10n.tr("在框内向下滚动", "Scroll down inside frame")
        case .stitching:
            L10n.tr("正在拼接…", "Stitching…")
        case .autoScrolling:
            L10n.tr("自动滚动中 · 移开鼠标停止", "Auto-scrolling · Move mouse to stop")
        case .reachedBottom:
            L10n.tr("已到达底部", "Reached bottom")
        case .tooFast:
            L10n.tr("滚动过快，请慢一点或稍向上回调", "Too fast — slow down or scroll back")
        case .scrolledBackward:
            L10n.tr("请继续向下滚动", "Keep scrolling down")
        case .reachedLimit:
            L10n.tr("已达最大高度上限", "Maximum height reached")
        }
    }
}

/// Target display region and inherited styling for a live scrolling-capture session.
nonisolated struct ShotScrollTarget: Equatable, Sendable {
    /// Selected screen region in AppKit global screen points (bottom-left origin).
    let rect: CGRect
    let displayID: CGDirectDisplayID
    let beautify: ShotBeautifyConfig
}

/// Periodic snapshot delivered from `ShotScrollEngine` to the scrolling-capture HUD.
nonisolated struct ShotScrollProgress: Sendable {
    let pixelWidth: Int
    let pixelHeight: Int
    let scaleFactor: CGFloat
    let feedback: ShotScrollFeedback
    let isAutoScrolling: Bool
    let previewImage: CGImage?

    var logicalWidth: Int {
        Int((CGFloat(pixelWidth) / max(scaleFactor, 1)).rounded())
    }

    var logicalHeight: Int {
        Int((CGFloat(pixelHeight) / max(scaleFactor, 1)).rounded())
    }
}

/// Low-frequency preview snapshot so the side preview panel redraws only when image or displayed scale changes.
nonisolated struct ShotScrollPreviewSnapshot: Sendable {
    let image: CGImage?
    let heightRatioTenths: Int
}

nonisolated struct ShotScrollOutput: Sendable {
    let image: CGImage
    let scaleFactor: CGFloat
}

nonisolated enum ShotScrollError: ShotLocalizedError {
    case permissionDenied
    case targetUnavailable
    case alreadyCapturing
    case notCapturing
    case noFramesCaptured
    case stitchFailed

    var bilingualMessages: (zh: String, en: String) {
        switch self {
        case .permissionDenied:
            ("需要「屏幕录制」权限才能滚动截长图", "Screen Recording permission is required for Scrolling Capture.")
        case .targetUnavailable:
            ("长截图目标区域或显示器不可用", "The scrolling capture region or display is no longer available.")
        case .alreadyCapturing:
            ("已有正在进行的滚动长截图", "A scrolling capture session is already active.")
        case .notCapturing:
            ("当前没有正在进行的滚动长截图", "No active scrolling capture session.")
        case .noFramesCaptured:
            ("未捕获到有效画面", "No frames were captured.")
        case .stitchFailed:
            ("长图拼接合成失败，请重试", "Failed to composite the stitched image. Please try again.")
        }
    }
}
