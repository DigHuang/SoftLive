import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit

/// On-demand macOS 26 `ScreenCaptureKit` (`SCStream`) live capture and background stitching engine
/// for vertical scrolling long screenshots, with optional Accessibility-backed adaptive auto-scrolling.
final class ShotScrollEngine {
    private static let captureFPS = 20
    private static let autoScrollInterval: TimeInterval = 0.065
    private static let autoScrollInterruptDistance: CGFloat = 24
    private static let autoScrollBottomStallDuration: Duration = .milliseconds(1200)

    var onProgress: ((ShotScrollProgress) -> Void)?
    var onUnexpectedStop: ((any Error) -> Void)?

    private var stream: SCStream?
    private var session: ScrollCaptureSession?
    private var activeTarget: ShotScrollTarget?
    private var activePrimaryScreenHeight: CGFloat = 0

    // Optional auto-scroll runtime (only active when explicitly enabled by the user).
    private var autoScrollTimer: Timer?
    private var autoScrollAnchorPoint: NSPoint?
    private var autoScrollStepPixels: Int32 = 36
    private var autoScrollLastAdvance: ContinuousClock.Instant = .now
    private var autoScrollGlobalMonitor: Any?
    private var autoScrollLocalMonitor: Any?
    private(set) var isAutoScrolling = false

    isolated deinit {
        stopAutoScrollInternal(notifySession: false, reachedBottom: false)
        cancel()
    }

    func start(
        target: ShotScrollTarget,
        excludeSoftLiveWindows: Bool,
        excludedWindowNumbers: Set<CGWindowID>
    ) async throws {
        guard stream == nil, session == nil else { throw ShotScrollError.alreadyCapturing }
        guard ShotCaptureEngine.hasPermission() else { throw ShotScrollError.permissionDenied }

        try Task.checkCancellation()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()

        let screens = NSScreen.screens
        let primaryHeight = ShotCoordinateMath.primaryScreenHeight(from: screens)
        let ownPID = ProcessInfo.processInfo.processIdentifier

        guard let display = content.displays.first(where: { $0.displayID == target.displayID }) else {
            throw ShotScrollError.targetUnavailable
        }

        let matchedScreen = screens.first { ShotCoordinateMath.screenDisplayID(for: $0) == target.displayID }
        let displayFrame = matchedScreen?.frame ?? ShotCoordinateMath.quartzToAppKit(
            rect: display.frame,
            primaryScreenHeight: primaryHeight
        )
        let scaleFactor = matchedScreen?.backingScaleFactor ?? 2.0
        let sourceRect = ShotCoordinateMath.displayLocalSourceRect(
            screenRect: target.rect,
            displayFrame: displayFrame
        )
        guard sourceRect.width >= 8, sourceRect.height >= 8 else {
            throw ShotScrollError.targetUnavailable
        }

        let pixelWidth = max(4, Int((sourceRect.width * scaleFactor).rounded()))
        let pixelHeight = max(4, Int((sourceRect.height * scaleFactor).rounded()))

        let filter = ShotCaptureEngine.makeDisplayFilter(
            display: display,
            content: content,
            ownPID: ownPID,
            excludeSoftLiveWindows: excludeSoftLiveWindows,
            excludedWindowNumbers: excludedWindowNumbers
        )

        let captureSession = ScrollCaptureSession(
            scaleFactor: scaleFactor,
            onProgress: { [weak self] progress, didAdvance, reachedLimit, tooFast in
                Task { @MainActor [weak self] in
                    self?.handleSessionProgress(
                        progress,
                        didAdvance: didAdvance,
                        reachedLimit: reachedLimit,
                        tooFast: tooFast
                    )
                }
            },
            onStreamError: { [weak self] error in
                Task { @MainActor [weak self] in
                    self?.stopAutoScrollInternal(notifySession: false, reachedBottom: false)
                    self?.onUnexpectedStop?(error)
                }
            }
        )

        let config = SCStreamConfiguration()
        config.width = pixelWidth
        config.height = pixelHeight
        config.sourceRect = sourceRect
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(Self.captureFPS))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.captureDynamicRange = .SDR
        config.captureResolution = .best
        config.showsCursor = false
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.queueDepth = 4

        let scStream = SCStream(filter: filter, configuration: config, delegate: captureSession)
        do {
            try scStream.addStreamOutput(captureSession, type: .screen, sampleHandlerQueue: captureSession.stitchQueue)
            try Task.checkCancellation()
            try await scStream.startCapture()
        } catch {
            captureSession.cancel()
            throw error
        }

        if Task.isCancelled {
            captureSession.cancel()
            try? await scStream.stopCapture()
            throw CancellationError()
        }

        self.stream = scStream
        self.session = captureSession
        self.activeTarget = target
        self.activePrimaryScreenHeight = primaryHeight
    }

    func reset() {
        stopAutoScrollInternal(notifySession: true, reachedBottom: false)
        session?.reset()
    }

    /// Toggles Accessibility-driven synthetic smooth downward scrolling inside `activeTarget`.
    /// Returns `true` if auto-scrolling is now active.
    @discardableResult
    func setAutoScroll(_ enabled: Bool) -> Bool {
        if !enabled {
            stopAutoScrollInternal(notifySession: true, reachedBottom: false)
            return false
        }

        guard let target = activeTarget,
              session != nil,
              ShotSystemHotkeyInterceptor.hasAccessibilityPermission()
        else { return false }

        stopAutoScrollInternal(notifySession: false, reachedBottom: false)

        // Move pointer once to the center of the capture frame so macOS routes wheel events into it.
        let centerAppKit = CGPoint(x: target.rect.midX, y: target.rect.midY)
        let centerQuartz = ShotCoordinateMath.appKitToQuartz(
            point: centerAppKit,
            primaryScreenHeight: activePrimaryScreenHeight
        )
        CGWarpMouseCursorPosition(centerQuartz)
        CGAssociateMouseAndMouseCursorPosition(1)

        isAutoScrolling = true
        autoScrollAnchorPoint = NSEvent.mouseLocation
        autoScrollStepPixels = Self.initialAutoScrollStep(for: target)
        autoScrollLastAdvance = .now
        session?.setAutoScrolling(true, reachedBottom: false)

        installAutoScrollInterruptMonitors()
        autoScrollTimer = Timer.onMain(
            after: Self.autoScrollInterval,
            repeats: true,
            tolerance: 0.01
        ) { [weak self] in
            self?.performAutoScrollTick()
        }
        return true
    }

    func finish() async throws -> ShotScrollOutput {
        stopAutoScrollInternal(notifySession: false, reachedBottom: false)
        guard let scStream = stream, let activeSession = session else {
            throw ShotScrollError.notCapturing
        }
        stream = nil
        session = nil
        activeTarget = nil
        await Self.stopAndDetach(stream: scStream, output: activeSession)
        return try await activeSession.finish()
    }

    func cancel() {
        stopAutoScrollInternal(notifySession: false, reachedBottom: false)
        let activeStream = stream
        let activeSession = session
        stream = nil
        session = nil
        activeTarget = nil
        activeSession?.cancel()
        if let activeStream {
            Task.detached { try? await activeStream.stopCapture() }
        }
    }

    private static func initialAutoScrollStep(for target: ShotScrollTarget) -> Int32 {
        Int32(min(max(22, target.rect.height * 0.065), 64))
    }

    // MARK: - Auto-Scroll Driver

    private func performAutoScrollTick() {
        guard isAutoScrolling, let target = activeTarget else {
            stopAutoScrollInternal(notifySession: true, reachedBottom: false)
            return
        }

        let currentMouse = NSEvent.mouseLocation
        if let anchor = autoScrollAnchorPoint,
           hypot(currentMouse.x - anchor.x, currentMouse.y - anchor.y) > Self.autoScrollInterruptDistance
        {
            stopAutoScrollInternal(notifySession: true, reachedBottom: false)
            return
        }

        if !target.rect.contains(currentMouse) {
            stopAutoScrollInternal(notifySession: true, reachedBottom: false)
            return
        }

        if ContinuousClock.now - autoScrollLastAdvance >= Self.autoScrollBottomStallDuration {
            stopAutoScrollInternal(notifySession: true, reachedBottom: true)
            return
        }

        if let scrollEvent = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: -autoScrollStepPixels,
            wheel2: 0,
            wheel3: 0
        ) {
            scrollEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            scrollEvent.post(tap: .cgSessionEventTap)
        }
    }

    private func handleSessionProgress(
        _ progress: ShotScrollProgress,
        didAdvance: Bool,
        reachedLimit: Bool,
        tooFast: Bool
    ) {
        if isAutoScrolling {
            if reachedLimit {
                stopAutoScrollInternal(notifySession: true, reachedBottom: false)
            } else if didAdvance {
                autoScrollLastAdvance = .now
            } else if tooFast {
                autoScrollStepPixels = max(14, autoScrollStepPixels / 2)
            }
        }
        onProgress?(progress)
    }

    private func installAutoScrollInterruptMonitors() {
        removeAutoScrollInterruptMonitors()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .keyDown]
        autoScrollGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            self?.stopAutoScrollInternal(notifySession: true, reachedBottom: false)
        }
        autoScrollLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.stopAutoScrollInternal(notifySession: true, reachedBottom: false)
            return event
        }
    }

    private func removeAutoScrollInterruptMonitors() {
        if let monitor = autoScrollGlobalMonitor {
            NSEvent.removeMonitor(monitor)
            autoScrollGlobalMonitor = nil
        }
        if let monitor = autoScrollLocalMonitor {
            NSEvent.removeMonitor(monitor)
            autoScrollLocalMonitor = nil
        }
    }

    private func stopAutoScrollInternal(notifySession: Bool, reachedBottom: Bool) {
        let wasActive = isAutoScrolling
        isAutoScrolling = false
        autoScrollTimer?.invalidate()
        autoScrollTimer = nil
        autoScrollAnchorPoint = nil
        removeAutoScrollInterruptMonitors()
        if notifySession && (wasActive || reachedBottom) {
            session?.setAutoScrolling(false, reachedBottom: reachedBottom)
        }
    }

    private static func stopAndDetach(stream: SCStream, output: (any SCStreamOutput)?) async {
        try? await stream.stopCapture()
        if let output {
            try? stream.removeStreamOutput(output, type: .screen)
        }
    }
}

// MARK: - Serialized Background Stitcher Session

private nonisolated final class ScrollCaptureSession: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private static let previewThrottleInterval: Duration = .milliseconds(110)

    let stitchQueue = DispatchQueue(label: "dev.softlive.shot.scroll.stitcher", qos: .userInitiated)

    private let scaleFactor: CGFloat
    private let onProgress: @Sendable (ShotScrollProgress, Bool, Bool, Bool) -> Void
    private let onStreamError: @Sendable (any Error) -> Void

    private var stitcher = ShotScrollStitcher()
    private var lastReceivedFrame: ShotScrollFrame?
    private var isStopped = false
    private var reportedStreamError = false
    private var isAutoScrolling = false
    private var lastFeedback: ShotScrollFeedback = .ready
    private var lastPreviewBuildTime: ContinuousClock.Instant?
    private var lastPreviewImage: CGImage?
    private var lastEmittedHeight = 0

    init(
        scaleFactor: CGFloat,
        onProgress: @escaping @Sendable (ShotScrollProgress, Bool, Bool, Bool) -> Void,
        onStreamError: @escaping @Sendable (any Error) -> Void
    ) {
        self.scaleFactor = max(scaleFactor, 1)
        self.onProgress = onProgress
        self.onStreamError = onStreamError
        super.init()
    }

    func reset() {
        stitchQueue.async {
            guard !self.isStopped else { return }
            self.stitcher.reset()
            self.lastFeedback = .ready
            self.lastPreviewImage = nil
            self.lastPreviewBuildTime = nil
            self.lastEmittedHeight = 0
            if let latest = self.lastReceivedFrame {
                _ = self.stitcher.append(latest)
            }
            self.emitProgress(feedback: .ready, forcePreview: true, didAdvance: false, reachedLimit: false, tooFast: false)
        }
    }

    func setAutoScrolling(_ enabled: Bool, reachedBottom: Bool) {
        stitchQueue.async {
            guard !self.isStopped else { return }
            self.isAutoScrolling = enabled
            let nextFeedback: ShotScrollFeedback
            if reachedBottom {
                nextFeedback = .reachedBottom
            } else if enabled {
                nextFeedback = .autoScrolling
            } else if self.lastFeedback == .autoScrolling {
                nextFeedback = .ready
            } else {
                nextFeedback = self.lastFeedback
            }
            self.lastFeedback = nextFeedback
            self.emitProgress(feedback: nextFeedback, forcePreview: false, didAdvance: false, reachedLimit: false, tooFast: false)
        }
    }

    func finish() async throws -> ShotScrollOutput {
        try await withCheckedThrowingContinuation { continuation in
            stitchQueue.async {
                guard !self.isStopped else {
                    continuation.resume(throwing: ShotScrollError.notCapturing)
                    return
                }
                self.isStopped = true
                guard self.stitcher.frameCount > 0 else {
                    continuation.resume(throwing: ShotScrollError.noFramesCaptured)
                    return
                }
                guard let finalImage = self.stitcher.makeFinalImage() else {
                    continuation.resume(throwing: ShotScrollError.stitchFailed)
                    return
                }
                let scale = self.scaleFactor
                self.stitcher.reset()
                self.lastReceivedFrame = nil
                self.lastPreviewImage = nil
                continuation.resume(returning: ShotScrollOutput(image: finalImage, scaleFactor: scale))
            }
        }
    }

    func cancel() {
        stitchQueue.async {
            guard !self.isStopped else { return }
            self.isStopped = true
            self.stitcher.reset()
            self.lastReceivedFrame = nil
            self.lastPreviewImage = nil
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !isStopped, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }

        guard let frame = ShotScrollFrame(pixelBuffer: pixelBuffer, scaleFactor: scaleFactor) else { return }
        lastReceivedFrame = frame
        let match = stitcher.append(frame)

        switch match {
        case .initial:
            lastFeedback = isAutoScrolling ? .autoScrolling : .ready
            emitProgress(feedback: lastFeedback, forcePreview: true, didAdvance: true, reachedLimit: false, tooFast: false)

        case .unchanged:
            break

        case .stitched(let deltaHeight, _), .pendingAdvance(let deltaHeight, _):
            let feedback: ShotScrollFeedback = isAutoScrolling ? .autoScrolling : .stitching
            lastFeedback = feedback
            let advanced = deltaHeight > 0
            emitProgress(feedback: feedback, forcePreview: false, didAdvance: advanced, reachedLimit: false, tooFast: false)

        case .scrolledBackward:
            if lastFeedback != .scrolledBackward {
                lastFeedback = .scrolledBackward
                emitProgress(feedback: .scrolledBackward, forcePreview: false, didAdvance: false, reachedLimit: false, tooFast: false)
            }

        case .mismatchTooFast:
            lastFeedback = .tooFast
            emitProgress(feedback: .tooFast, forcePreview: false, didAdvance: false, reachedLimit: false, tooFast: true)

        case .reachedMaxHeight:
            lastFeedback = .reachedLimit
            emitProgress(feedback: .reachedLimit, forcePreview: true, didAdvance: false, reachedLimit: true, tooFast: false)
        }
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        stitchQueue.async {
            guard !self.isStopped, !self.reportedStreamError else { return }
            self.reportedStreamError = true
            self.onStreamError(error)
        }
    }

    // MARK: - Progress Emission

    private func emitProgress(
        feedback: ShotScrollFeedback,
        forcePreview: Bool,
        didAdvance: Bool,
        reachedLimit: Bool,
        tooFast: Bool
    ) {
        let currentHeight = stitcher.totalPixelHeight
        let now = ContinuousClock.now
        let shouldRebuildPreview = forcePreview
            || lastPreviewImage == nil
            || (currentHeight != lastEmittedHeight
                && (lastPreviewBuildTime == nil || now - lastPreviewBuildTime! >= Self.previewThrottleInterval))

        if shouldRebuildPreview {
            lastPreviewImage = stitcher.makePreviewImage()
            lastPreviewBuildTime = now
            lastEmittedHeight = currentHeight
        }

        let progress = ShotScrollProgress(
            pixelWidth: stitcher.pixelWidth,
            pixelHeight: currentHeight,
            scaleFactor: scaleFactor,
            frameCount: stitcher.frameCount,
            feedback: feedback,
            isAutoScrolling: isAutoScrolling,
            previewImage: lastPreviewImage
        )
        onProgress(progress, didAdvance, reachedLimit, tooFast)
    }
}
