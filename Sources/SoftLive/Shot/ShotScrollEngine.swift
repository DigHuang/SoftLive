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
    private var latestStitch: StitchUpdate?
    private var lastStitchFeedback: ShotScrollFeedback = .ready
    private var autoScrollReachedBottom = false

    // Optional auto-scroll runtime (only active when explicitly enabled by the user).
    private var autoScrollTimer: Timer?
    private var autoScrollAnchorPoint: NSPoint?
    private var autoScrollStepPixels: Int32 = 36
    private var autoScrollLastAdvance: ContinuousClock.Instant = .now
    private var autoScrollConsecutiveTooFast = 0
    private var autoScrollGlobalMonitor: Any?
    private var autoScrollLocalMonitor: Any?
    private var suppressedLocalMouseEventNumber: Int?
    private var suppressedLocalMouseStopTime: ContinuousClock.Instant?
    private(set) var isAutoScrolling = false

    isolated deinit {
        stopAutoScrollInternal(emitUpdate: false, reachedBottom: false)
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

        let geometry = ShotCaptureEngine.resolveDisplayGeometry(
            for: display,
            screens: screens,
            primaryHeight: primaryHeight
        )
        let sourceRect = ShotCoordinateMath.displayLocalSourceRect(
            screenRect: target.rect,
            displayFrame: geometry.frame
        )
        let pixelWidth = Int((sourceRect.width * geometry.scaleFactor).rounded())
        let pixelHeight = Int((sourceRect.height * geometry.scaleFactor).rounded())
        guard sourceRect.width >= 24, sourceRect.height >= 24,
              pixelWidth >= 24, pixelHeight >= 24
        else {
            throw ShotScrollError.targetUnavailable
        }

        let filter = ShotCaptureEngine.makeDisplayFilter(
            display: display,
            content: content,
            ownPID: ownPID,
            excludeSoftLiveWindows: excludeSoftLiveWindows,
            excludedWindowNumbers: excludedWindowNumbers
        )

        let captureSession = ScrollCaptureSession(
            scaleFactor: geometry.scaleFactor,
            onUpdate: { [weak self] update in
                Task { @MainActor [weak self] in
                    self?.handleStitchUpdate(update)
                }
            },
            onStreamError: { [weak self] error in
                Task { @MainActor [weak self] in
                    self?.stopAutoScrollInternal(emitUpdate: false, reachedBottom: false)
                    self?.onUnexpectedStop?(error)
                }
            }
        )

        let config = ShotCaptureEngine.makeStreamConfiguration(
            width: pixelWidth,
            height: pixelHeight,
            fps: Self.captureFPS,
            sourceRect: sourceRect,
            showsCursor: false,
            queueDepth: 4
        )

        let scStream = SCStream(filter: filter, configuration: config, delegate: captureSession)
        self.latestStitch = nil
        self.lastStitchFeedback = .ready
        self.autoScrollReachedBottom = false
        do {
            try scStream.addStreamOutput(captureSession, type: .screen, sampleHandlerQueue: captureSession.stitchQueue)
            try Task.checkCancellation()
            try await scStream.startCapture()
        } catch {
            captureSession.cancel()
            self.latestStitch = nil
            throw error
        }

        if Task.isCancelled {
            captureSession.cancel()
            self.latestStitch = nil
            await ShotCaptureEngine.stopAndDetach(stream: scStream, output: captureSession, outputTypes: [.screen])
            throw CancellationError()
        }

        self.stream = scStream
        self.session = captureSession
        self.activeTarget = target
    }

    func reset() {
        stopAutoScrollInternal(emitUpdate: false, reachedBottom: false)
        clearLocalMouseSuppression()
        lastStitchFeedback = .ready
        autoScrollReachedBottom = false
        session?.reset()
    }

    /// Consumes a monitor-triggered `.leftMouseDown` auto-scroll stop if it belongs to the same click
    /// whose `mouseUp` just invoked a toggle action (prevents "Stop Auto" from immediately re-enabling).
    func consumeRecentLocalMouseInterrupt(
        for event: NSEvent? = NSApp.currentEvent,
        now: ContinuousClock.Instant = .now
    ) -> Bool {
        defer { clearLocalMouseSuppression() }
        if let event {
            if let suppressedNumber = suppressedLocalMouseEventNumber,
               event.eventNumber == suppressedNumber
            {
                return true
            }
            if event.type == .leftMouseUp || event.type == .leftMouseDown {
                return false
            }
        }
        if let stopTime = suppressedLocalMouseStopTime, now - stopTime <= .milliseconds(450) {
            return true
        }
        return false
    }

    /// Toggles Accessibility-driven synthetic smooth downward scrolling inside `activeTarget`.
    func setAutoScroll(_ enabled: Bool) {
        if !enabled {
            stopAutoScrollInternal(emitUpdate: true, reachedBottom: false)
            return
        }

        guard let target = activeTarget,
              session != nil,
              ShotSystemHotkeyInterceptor.hasAccessibilityPermission()
        else { return }

        stopAutoScrollInternal(emitUpdate: false, reachedBottom: false)
        clearLocalMouseSuppression()

        // Move pointer once to the center of the capture frame so macOS routes wheel events into it.
        let centerAppKit = CGPoint(x: target.rect.midX, y: target.rect.midY)
        let centerQuartz = ShotCoordinateMath.appKitToQuartz(
            point: centerAppKit,
            primaryScreenHeight: ShotCoordinateMath.primaryScreenHeight(from: NSScreen.screens)
        )
        CGWarpMouseCursorPosition(centerQuartz)
        CGAssociateMouseAndMouseCursorPosition(1)

        isAutoScrolling = true
        autoScrollReachedBottom = false
        autoScrollConsecutiveTooFast = 0
        if lastStitchFeedback == .tooFast || lastStitchFeedback == .scrolledBackward {
            lastStitchFeedback = .ready
        }
        autoScrollAnchorPoint = centerAppKit
        autoScrollStepPixels = Self.initialAutoScrollStep(for: target)
        autoScrollLastAdvance = .now
        emitCurrentProgress()

        installAutoScrollInterruptMonitors()
        autoScrollTimer = Timer.onMain(
            after: Self.autoScrollInterval,
            repeats: true,
            tolerance: 0.01
        ) { [weak self] in
            self?.performAutoScrollTick()
        }
    }

    func finish() async throws -> ShotScrollOutput {
        stopAutoScrollInternal(emitUpdate: false, reachedBottom: false)
        clearLocalMouseSuppression()
        guard let scStream = stream, let activeSession = session else {
            throw ShotScrollError.notCapturing
        }
        stream = nil
        session = nil
        activeTarget = nil
        latestStitch = nil
        async let stopStream: Void = ShotCaptureEngine.stopAndDetach(
            stream: scStream,
            output: activeSession,
            outputTypes: [.screen]
        )
        async let output = activeSession.finish()
        _ = await stopStream
        return try await output
    }

    func cancel() {
        stopAutoScrollInternal(emitUpdate: false, reachedBottom: false)
        clearLocalMouseSuppression()
        let activeStream = stream
        let activeSession = session
        stream = nil
        session = nil
        activeTarget = nil
        latestStitch = nil
        activeSession?.cancel()
        if let activeStream {
            Task {
                await ShotCaptureEngine.stopAndDetach(
                    stream: activeStream,
                    output: activeSession,
                    outputTypes: [.screen]
                )
            }
        }
    }

    private func clearLocalMouseSuppression() {
        suppressedLocalMouseEventNumber = nil
        suppressedLocalMouseStopTime = nil
    }

    private static func initialAutoScrollStep(for target: ShotScrollTarget) -> Int32 {
        Int32(min(max(22, target.rect.height * 0.065), 64))
    }

    // MARK: - Auto-Scroll Driver

    private func performAutoScrollTick() {
        guard isAutoScrolling, let target = activeTarget else {
            stopAutoScrollInternal(emitUpdate: true, reachedBottom: false)
            return
        }

        let currentMouse = NSEvent.mouseLocation
        if let anchor = autoScrollAnchorPoint,
           hypot(currentMouse.x - anchor.x, currentMouse.y - anchor.y) > Self.autoScrollInterruptDistance
        {
            stopAutoScrollInternal(emitUpdate: true, reachedBottom: false)
            return
        }

        if !target.rect.contains(currentMouse) {
            stopAutoScrollInternal(emitUpdate: true, reachedBottom: false)
            return
        }

        if ContinuousClock.now - autoScrollLastAdvance >= Self.autoScrollBottomStallDuration {
            stopAutoScrollInternal(emitUpdate: true, reachedBottom: lastStitchFeedback != .tooFast)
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

    private func handleStitchUpdate(_ update: StitchUpdate) {
        latestStitch = update
        switch update.event {
        case .initial, .reset:
            autoScrollReachedBottom = false
            autoScrollConsecutiveTooFast = 0
            lastStitchFeedback = .ready

        case .advanced(let didAdvance):
            autoScrollReachedBottom = false
            lastStitchFeedback = .stitching
            if isAutoScrolling && didAdvance {
                autoScrollConsecutiveTooFast = 0
                autoScrollLastAdvance = .now
            }

        case .scrolledBackward:
            lastStitchFeedback = .scrolledBackward

        case .tooFast:
            lastStitchFeedback = .tooFast
            if isAutoScrolling {
                autoScrollConsecutiveTooFast += 1
                autoScrollStepPixels = max(14, autoScrollStepPixels / 2)
                if autoScrollConsecutiveTooFast >= 2 {
                    stopAutoScrollInternal(emitUpdate: false, reachedBottom: false)
                }
            }

        case .reachedLimit:
            lastStitchFeedback = .reachedLimit
            if isAutoScrolling {
                stopAutoScrollInternal(emitUpdate: false, reachedBottom: false)
            }

        case .previewRefresh:
            break
        }
        emitCurrentProgress()
    }

    private func emitCurrentProgress() {
        guard let stitch = latestStitch else { return }
        let feedback: ShotScrollFeedback
        if autoScrollReachedBottom {
            feedback = .reachedBottom
        } else if lastStitchFeedback == .reachedLimit
            || lastStitchFeedback == .tooFast
            || lastStitchFeedback == .scrolledBackward
        {
            feedback = lastStitchFeedback
        } else if isAutoScrolling {
            feedback = .autoScrolling
        } else {
            feedback = lastStitchFeedback
        }

        onProgress?(
            ShotScrollProgress(
                pixelWidth: stitch.pixelWidth,
                pixelHeight: stitch.pixelHeight,
                scaleFactor: stitch.scaleFactor,
                feedback: feedback,
                isAutoScrolling: isAutoScrolling,
                previewImage: stitch.previewImage
            )
        )
    }

    private func installAutoScrollInterruptMonitors() {
        removeAutoScrollInterruptMonitors()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .keyDown]
        autoScrollGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            self?.stopAutoScrollInternal(emitUpdate: true, reachedBottom: false)
        }
        autoScrollLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self else { return event }
            if self.isAutoScrolling && event.type == .leftMouseDown {
                self.suppressedLocalMouseEventNumber = event.eventNumber
                self.suppressedLocalMouseStopTime = .now
            }
            self.stopAutoScrollInternal(emitUpdate: true, reachedBottom: false)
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

    private func stopAutoScrollInternal(emitUpdate: Bool, reachedBottom: Bool) {
        let wasActive = isAutoScrolling
        isAutoScrolling = false
        autoScrollConsecutiveTooFast = 0
        autoScrollTimer?.invalidate()
        autoScrollTimer = nil
        autoScrollAnchorPoint = nil
        removeAutoScrollInterruptMonitors()
        if reachedBottom {
            autoScrollReachedBottom = true
        } else if wasActive && lastStitchFeedback == .stitching {
            lastStitchFeedback = .ready
        }
        if emitUpdate && (wasActive || reachedBottom) {
            emitCurrentProgress()
        }
    }
}

// MARK: - Serialized Background Stitcher Session

private nonisolated enum StitchEvent: Equatable, Sendable {
    case initial
    case advanced(didAdvance: Bool)
    case scrolledBackward
    case tooFast
    case reachedLimit
    case reset
    case previewRefresh
}

private nonisolated struct StitchUpdate: Sendable {
    let pixelWidth: Int
    let pixelHeight: Int
    let scaleFactor: CGFloat
    let previewImage: CGImage?
    let event: StitchEvent
}

private nonisolated final class ScrollCaptureSession: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private static let previewThrottleInterval: Duration = .milliseconds(110)

    let stitchQueue = DispatchQueue(label: "dev.softlive.shot.scroll.stitcher", qos: .userInitiated)

    private let scaleFactor: CGFloat
    private let onUpdate: @Sendable (StitchUpdate) -> Void
    private let onStreamError: @Sendable (any Error) -> Void

    private var stitcher = ShotScrollStitcher()
    private var lastReceivedFrame: ShotScrollFrame?
    private var isStopped = false
    private var reportedStreamError = false
    private var reachedMaxHeight = false
    private var lastEmittedEvent: StitchEvent?
    private var lastTooFastEmitTime: ContinuousClock.Instant?
    private var lastPreviewBuildTime: ContinuousClock.Instant?
    private var lastPreviewImage: CGImage?
    private var lastEmittedHeight = 0
    private var trailingPreviewWorkItem: DispatchWorkItem?

    init(
        scaleFactor: CGFloat,
        onUpdate: @escaping @Sendable (StitchUpdate) -> Void,
        onStreamError: @escaping @Sendable (any Error) -> Void
    ) {
        self.scaleFactor = max(scaleFactor, 1)
        self.onUpdate = onUpdate
        self.onStreamError = onStreamError
        super.init()
    }

    func reset() {
        stitchQueue.async {
            guard !self.isStopped else { return }
            self.trailingPreviewWorkItem?.cancel()
            self.trailingPreviewWorkItem = nil
            self.stitcher.reset()
            self.reachedMaxHeight = false
            self.lastEmittedEvent = nil
            self.lastTooFastEmitTime = nil
            self.lastPreviewImage = nil
            self.lastPreviewBuildTime = nil
            self.lastEmittedHeight = 0
            if let latest = self.lastReceivedFrame {
                _ = self.stitcher.append(latest)
            }
            self.emitUpdate(event: .reset, forcePreview: true)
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
                self.trailingPreviewWorkItem?.cancel()
                self.trailingPreviewWorkItem = nil
                self.lastReceivedFrame = nil
                self.lastPreviewImage = nil
                guard self.stitcher.frameCount > 0 else {
                    self.stitcher.reset()
                    continuation.resume(throwing: ShotScrollError.noFramesCaptured)
                    return
                }
                guard let finalImage = self.stitcher.takeFinalImage() else {
                    continuation.resume(throwing: ShotScrollError.stitchFailed)
                    return
                }
                continuation.resume(returning: ShotScrollOutput(image: finalImage, scaleFactor: self.scaleFactor))
            }
        }
    }

    func cancel() {
        stitchQueue.async {
            guard !self.isStopped else { return }
            self.isStopped = true
            self.trailingPreviewWorkItem?.cancel()
            self.trailingPreviewWorkItem = nil
            self.stitcher.reset()
            self.lastReceivedFrame = nil
            self.lastPreviewImage = nil
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !isStopped, !reachedMaxHeight, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        guard let pixelBuffer = ShotCaptureEngine.completeScreenPixelBuffer(from: sampleBuffer) else { return }

        guard let outcome = stitcher.append(pixelBuffer: pixelBuffer, scaleFactor: scaleFactor) else { return }
        if let frame = outcome.frame {
            lastReceivedFrame = frame
        }

        switch outcome.result {
        case .initial:
            emitUpdate(event: .initial, forcePreview: true)

        case .unchanged:
            break

        case .stitched(let deltaHeight, _), .pendingAdvance(let deltaHeight, _):
            emitUpdate(event: .advanced(didAdvance: deltaHeight > 0), forcePreview: false)

        case .scrolledBackward:
            if lastEmittedEvent != .scrolledBackward {
                emitUpdate(event: .scrolledBackward, forcePreview: false)
            }

        case .mismatchTooFast:
            let now = ContinuousClock.now
            let shouldEmit = lastEmittedEvent != .tooFast
                || lastTooFastEmitTime.map { now - $0 >= Self.previewThrottleInterval } ?? true
            if shouldEmit {
                lastTooFastEmitTime = now
                emitUpdate(event: .tooFast, forcePreview: false)
            }

        case .reachedMaxHeight:
            reachedMaxHeight = true
            if lastEmittedEvent != .reachedLimit {
                emitUpdate(event: .reachedLimit, forcePreview: true)
            }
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

    // MARK: - Update Emission

    private func emitUpdate(event: StitchEvent, forcePreview: Bool) {
        if event != .previewRefresh {
            lastEmittedEvent = event
        }
        let currentHeight = stitcher.totalPixelHeight
        let now = ContinuousClock.now
        let shouldRebuildPreview = forcePreview
            || lastPreviewImage == nil
            || (currentHeight != lastEmittedHeight
                && (lastPreviewBuildTime.map { now - $0 >= Self.previewThrottleInterval } ?? true))

        if shouldRebuildPreview {
            trailingPreviewWorkItem?.cancel()
            trailingPreviewWorkItem = nil
            lastPreviewImage = stitcher.makePreviewImage()
            lastPreviewBuildTime = now
            lastEmittedHeight = currentHeight
        } else if currentHeight != lastEmittedHeight, trailingPreviewWorkItem == nil {
            // Schedule one trailing preview rebuild so stopping mid-throttle always catches up to final height.
            let workItem = DispatchWorkItem { [weak self] in
                guard let self, !self.isStopped else { return }
                self.trailingPreviewWorkItem = nil
                guard self.stitcher.totalPixelHeight != self.lastEmittedHeight else { return }
                self.emitUpdate(event: .previewRefresh, forcePreview: true)
            }
            trailingPreviewWorkItem = workItem
            stitchQueue.asyncAfter(deadline: .now() + .milliseconds(110), execute: workItem)
        }

        onUpdate(
            StitchUpdate(
                pixelWidth: stitcher.pixelWidth,
                pixelHeight: currentHeight,
                scaleFactor: scaleFactor,
                previewImage: lastPreviewImage,
                event: event
            )
        )
    }
}
