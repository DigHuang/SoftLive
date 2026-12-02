import AppKit
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

enum ShotCaptureError: LocalizedError {
    case permissionDenied
    case noDisplaysFound
    case windowNotFound
    case captureFailed

    private var messages: (zh: String, en: String) {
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
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") else {
            return
        }
        NSWorkspace.shared.open(url)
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
        let primaryHeight = primaryScreenHeight(from: screens)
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
                title: scWindow.title ?? "",
                appName: scWindow.owningApplication?.applicationName ?? "",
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
        let primaryHeight = primaryScreenHeight(from: screens)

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
        let matchedScreen = screens.first { screenDisplayID($0) == display.displayID }
        let displayFrame = matchedScreen?.frame ?? ShotCoordinateMath.quartzToAppKit(
            rect: display.frame,
            primaryScreenHeight: primaryHeight
        )
        let scaleFactor = matchedScreen?.backingScaleFactor ?? 2.0

        let filter = SCContentFilter(
            display: display,
            excludingApplications: excludedApps,
            exceptingWindows: []
        )
        let config = makeBaseConfiguration(
            width: Int((displayFrame.width * scaleFactor).rounded()),
            height: Int((displayFrame.height * scaleFactor).rounded())
        )

        let output = try await SCScreenshotManager.captureScreenshot(
            contentFilter: filter,
            configuration: config
        )
        guard let image = output.sdrImage else {
            throw ShotCaptureError.captureFailed
        }
        return (image, displayFrame, scaleFactor)
    }

    private static func captureWindowImage(
        filter: SCContentFilter,
        includeShadow: Bool
    ) async throws -> CGImage {
        let config = makeBaseConfiguration()
        config.ignoreShadows = !includeShadow
        config.includeChildWindows = true

        let output = try await SCScreenshotManager.captureScreenshot(
            contentFilter: filter,
            configuration: config
        )
        guard let image = output.sdrImage else {
            throw ShotCaptureError.captureFailed
        }
        return image
    }

    private static func excludedApplications(
        from content: SCShareableContent,
        ownPID: pid_t,
        excludeOwnWindows: Bool
    ) -> [SCRunningApplication] {
        excludeOwnWindows ? content.applications.filter { $0.processID == ownPID } : []
    }

    private static func primaryScreenHeight(from screens: [NSScreen]) -> CGFloat {
        if let primary = screens.first(where: { $0.frame.origin == .zero }) {
            return primary.frame.height
        }
        return screens.first?.frame.height ?? 0
    }

    private static func screenDisplayID(_ screen: NSScreen) -> CGDirectDisplayID? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}
