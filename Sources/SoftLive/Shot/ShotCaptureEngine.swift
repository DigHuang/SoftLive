import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit

nonisolated enum ShotCaptureError: ShotLocalizedError {
    case permissionDenied
    case noDisplaysFound
    case windowNotFound
    case captureFailed

    var bilingualMessages: (zh: String, en: String) {
        switch self {
        case .permissionDenied:
            ("需要「屏幕录制」权限才能截图", "Screen Recording permission is required to capture.")
        case .noDisplaysFound:
            ("未检测到可用显示器", "No available display was found.")
        case .windowNotFound:
            ("目标窗口已关闭或不可用", "The target window is no longer available.")
        case .captureFailed:
            ("截图未能完成，请重试", "Screenshot capture failed. Please try again.")
        }
    }
}

/// On-demand ScreenCaptureKit capture engine. Never starts streams or prompts permissions until invoked.
enum ShotCaptureEngine {
    static func hasPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    static func requestPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    static func openScreenRecordingSettings() {
        ShotSystemSettings.open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    /// Returns the current on-screen AppKit frame for `windowID`, or `nil` if off-screen, hidden, or closed.
    static func onScreenWindowFrame(windowID: CGWindowID) -> CGRect? {
        guard let infoList = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]],
              let info = infoList.first
        else { return nil }

        let screens = NSScreen.screens
        return ShotCoordinateMath.onScreenAppKitWindowRect(
            fromWindowInfo: info,
            screenFrames: screens.map(\.frame),
            primaryScreenHeight: ShotCoordinateMath.primaryScreenHeight(from: screens)
        )
    }

    /// Captures a frozen full-resolution snapshot of every connected display along with front-to-back window geometry.
    static func captureAllDisplays(excludeOwnWindows: Bool) async throws -> [ShotDisplaySnapshot] {
        guard hasPermission() else {
            throw ShotCaptureError.permissionDenied
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !content.displays.isEmpty else {
            throw ShotCaptureError.noDisplaysFound
        }

        let screens = NSScreen.screens
        let primaryHeight = ShotCoordinateMath.primaryScreenHeight(from: screens)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = excludedApplications(from: content, ownPID: ownPID, excludeOwnWindows: excludeOwnWindows)

        let rawWindows: [ShotWindowCandidate] = content.windows.compactMap { scWindow in
            guard scWindow.isOnScreen else { return nil }
            let appKitFrame = ShotCoordinateMath.quartzToAppKit(
                rect: scWindow.frame,
                primaryScreenHeight: primaryHeight
            )
            return ShotWindowCandidate(
                windowID: scWindow.windowID,
                frame: appKitFrame,
                ownerPID: scWindow.owningApplication?.processID ?? 0,
                windowLayer: scWindow.windowLayer
            )
        }

        var snapshots: [ShotDisplaySnapshot] = []
        for display in content.displays {
            let captured = try await captureDisplay(
                display,
                screens: screens,
                primaryHeight: primaryHeight,
                excludedApps: excludedApps
            )
            let displayWindows = ShotCoordinateMath.filterWindowCandidates(
                rawWindows,
                excludingPID: excludeOwnWindows ? ownPID : nil,
                onDisplay: captured.frame
            )
            snapshots.append(
                ShotDisplaySnapshot(
                    displayID: display.displayID,
                    frame: captured.frame,
                    primaryScreenHeight: primaryHeight,
                    scaleFactor: captured.scaleFactor,
                    image: captured.image,
                    windows: displayWindows
                )
            )
        }

        return snapshots
    }

    /// Captures both shadowed and shadowless desktop-independent images of a single window in one `SCShareableContent` query.
    static func captureWindowPair(
        windowID: CGWindowID
    ) async throws -> (withShadow: CGImage?, withoutShadow: CGImage?) {
        guard hasPermission() else {
            throw ShotCaptureError.permissionDenied
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let target = content.windows.first(where: { $0.windowID == windowID }) else {
            throw ShotCaptureError.windowNotFound
        }

        let filter = SCContentFilter(desktopIndependentWindow: target)
        let withShadow = try? await captureWindowImage(filter: filter, includeShadow: true)
        let withoutShadow = try? await captureWindowImage(filter: filter, includeShadow: false)
        guard withShadow != nil || withoutShadow != nil else {
            throw ShotCaptureError.captureFailed
        }
        return (withShadow, withoutShadow)
    }

    /// Re-captures a previously saved screen selection without opening the interactive overlay.
    static func captureRegion(
        selection: ShotSelection,
        excludeOwnWindows: Bool
    ) async throws -> (image: CGImage, scaleFactor: CGFloat) {
        guard hasPermission() else {
            throw ShotCaptureError.permissionDenied
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let screens = NSScreen.screens
        let primaryHeight = ShotCoordinateMath.primaryScreenHeight(from: screens)

        let targetDisplay = content.displays.first(where: { $0.displayID == selection.displayID })
            ?? content.displays.first(where: { display in
                let frame = ShotCoordinateMath.quartzToAppKit(
                    rect: display.frame,
                    primaryScreenHeight: primaryHeight
                )
                return frame.intersects(selection.rect)
            })
            ?? content.displays.first

        guard let display = targetDisplay else {
            throw ShotCaptureError.noDisplaysFound
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = excludedApplications(from: content, ownPID: ownPID, excludeOwnWindows: excludeOwnWindows)
        let captured = try await captureDisplay(
            display,
            screens: screens,
            primaryHeight: primaryHeight,
            excludedApps: excludedApps
        )

        let cropPixels = ShotCoordinateMath.screenRectToImagePixelRect(
            screenRect: selection.rect,
            displayFrame: captured.frame,
            imageSize: CGSize(width: captured.image.width, height: captured.image.height)
        )
        guard cropPixels.width >= 1, cropPixels.height >= 1,
              let cropped = captured.image.cropping(to: cropPixels)
        else {
            throw ShotCaptureError.captureFailed
        }

        return (cropped, captured.scaleFactor)
    }

    private static func makeBaseConfiguration(
        width: Int? = nil,
        height: Int? = nil
    ) -> SCScreenshotConfiguration {
        let config = SCScreenshotConfiguration()
        if let width, let height {
            config.width = max(1, width)
            config.height = max(1, height)
        }
        config.showsCursor = false
        config.dynamicRange = .sdr
        config.displayIntent = .local
        return config
    }

    private static func captureDisplay(
        _ display: SCDisplay,
        screens: [NSScreen],
        primaryHeight: CGFloat,
        excludedApps: [SCRunningApplication]
    ) async throws -> (image: CGImage, frame: CGRect, scaleFactor: CGFloat) {
        let geometry = resolveDisplayGeometry(for: display, screens: screens, primaryHeight: primaryHeight)

        let filter = SCContentFilter(
            display: display,
            excludingApplications: excludedApps,
            exceptingWindows: []
        )
        let config = makeBaseConfiguration(
            width: Int((geometry.frame.width * geometry.scaleFactor).rounded()),
            height: Int((geometry.frame.height * geometry.scaleFactor).rounded())
        )

        let image = try await captureSDRImage(filter: filter, configuration: config)
        return (image, geometry.frame, geometry.scaleFactor)
    }

    private static func captureWindowImage(
        filter: SCContentFilter,
        includeShadow: Bool
    ) async throws -> CGImage {
        let config = makeBaseConfiguration()
        config.ignoreShadows = !includeShadow
        config.includeChildWindows = true
        return try await captureSDRImage(filter: filter, configuration: config)
    }

    private static func captureSDRImage(
        filter: SCContentFilter,
        configuration: SCScreenshotConfiguration
    ) async throws -> CGImage {
        let output = try await SCScreenshotManager.captureScreenshot(
            contentFilter: filter,
            configuration: configuration
        )
        guard let image = output.sdrImage else {
            throw ShotCaptureError.captureFailed
        }
        return image
    }

    /// Resolves the AppKit global frame and backing scale factor for an `SCDisplay`.
    static func resolveDisplayGeometry(
        for display: SCDisplay,
        screens: [NSScreen],
        primaryHeight: CGFloat
    ) -> (frame: CGRect, scaleFactor: CGFloat) {
        let matchedScreen = screens.first { ShotCoordinateMath.screenDisplayID(for: $0) == display.displayID }
        let displayFrame = matchedScreen?.frame ?? ShotCoordinateMath.quartzToAppKit(
            rect: display.frame,
            primaryScreenHeight: primaryHeight
        )
        return (displayFrame, matchedScreen?.backingScaleFactor ?? 2.0)
    }

    /// Creates a shared SDR/32BGRA/sRGB `SCStreamConfiguration` for live screen recording and scrolling capture.
    static func makeStreamConfiguration(
        width: Int,
        height: Int,
        fps: Int,
        sourceRect: CGRect?,
        showsCursor: Bool,
        queueDepth: Int
    ) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.captureDynamicRange = .SDR
        config.captureResolution = .best
        config.showsCursor = showsCursor
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.queueDepth = queueDepth
        if let sourceRect { config.sourceRect = sourceRect }
        return config
    }

    /// Extracts the `CVPixelBuffer` from a `.complete` `SCStream` screen sample buffer, or `nil` for idle/incomplete frames.
    nonisolated static func completeScreenPixelBuffer(from sampleBuffer: CMSampleBuffer) -> CVPixelBuffer? {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete
        else { return nil }
        return CMSampleBufferGetImageBuffer(sampleBuffer)
    }

    /// Stops an active `SCStream` and detaches the specified output types off the main actor.
    @concurrent
    nonisolated static func stopAndDetach(
        stream: SCStream,
        output: (any SCStreamOutput & Sendable)?,
        outputTypes: [SCStreamOutputType]
    ) async {
        try? await stream.stopCapture()
        guard let output else { return }
        for type in outputTypes {
            try? stream.removeStreamOutput(output, type: type)
        }
    }

    /// Builds a display `SCContentFilter` excluding SoftLive's own windows or specific HUD window IDs,
    /// while optionally keeping explicitly included own overlay windows (e.g. click ripples or keystroke HUD).
    static func makeDisplayFilter(
        display: SCDisplay,
        content: SCShareableContent,
        ownPID: pid_t,
        excludeSoftLiveWindows: Bool,
        excludedWindowNumbers: Set<CGWindowID>,
        includedOwnWindowNumbers: Set<CGWindowID> = []
    ) -> SCContentFilter {
        let effectiveIncluded = includedOwnWindowNumbers.subtracting(excludedWindowNumbers)
        if excludeSoftLiveWindows {
            let ownApps = content.applications.filter { $0.processID == ownPID }
            let excepted = effectiveIncluded.isEmpty
                ? []
                : content.windows.filter { effectiveIncluded.contains($0.windowID) }
            return SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: excepted)
        }
        let excluded = content.windows.filter { excludedWindowNumbers.contains($0.windowID) }
        return SCContentFilter(display: display, excludingWindows: excluded)
    }

    private static func excludedApplications(
        from content: SCShareableContent,
        ownPID: pid_t,
        excludeOwnWindows: Bool
    ) -> [SCRunningApplication] {
        excludeOwnWindows ? content.applications.filter { $0.processID == ownPID } : []
    }
}
