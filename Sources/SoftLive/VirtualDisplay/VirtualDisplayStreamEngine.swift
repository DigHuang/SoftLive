import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import os
@preconcurrency import ScreenCaptureKit
import VideoToolbox

/// Zero-copy frame container holding either a GPU-backed `IOSurface` (preferred) or a fallback `CGImage`
/// ready for direct assignment to `CALayer.contents`.
nonisolated final class VirtualDisplayFrame: @unchecked Sendable {
    let contents: AnyObject
    let pixelWidth: Int
    let pixelHeight: Int

    init(contents: AnyObject, pixelWidth: Int, pixelHeight: Int) {
        self.contents = contents
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    static func make(from pixelBuffer: CVPixelBuffer) -> VirtualDisplayFrame? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return nil }

        if let unmanagedSurface = CVPixelBufferGetIOSurface(pixelBuffer) {
            let surface: IOSurface = unmanagedSurface.takeUnretainedValue()
            return VirtualDisplayFrame(contents: surface, pixelWidth: width, pixelHeight: height)
        }

        var fallbackImage: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &fallbackImage)
        guard status == noErr, let cgImage = fallbackImage else { return nil }
        return VirtualDisplayFrame(contents: cgImage, pixelWidth: width, pixelHeight: height)
    }
}

nonisolated enum VirtualDisplayStreamError: Error, Sendable {
    case permissionDenied
    case displayUnavailable
}

/// On-demand zero-copy `ScreenCaptureKit` stream engine for a single virtual display.
/// Supports both full-resolution 60 fps desktop preview and lightweight Popover thumbnail profiles,
/// reusing `ShotCaptureEngine`'s stream configuration, complete-frame filtering, and off-actor teardown.
final class VirtualDisplayStreamEngine {
    var onFrame: ((VirtualDisplayFrame) -> Void)?
    var onStreamStopped: ((CGDirectDisplayID, any Error) -> Void)?

    private(set) var activeDisplayID: CGDirectDisplayID?
    private(set) var activeProfile: VirtualDisplayStreamProfile?
    private(set) var activeCaptureWidth: Int = 0
    private(set) var activeCaptureHeight: Int = 0

    private var stream: SCStream?
    private var session: VirtualDisplayStreamSession?
    private var startGeneration: UInt64 = 0

    var isRunning: Bool { stream != nil }

    isolated deinit {
        stop()
    }

    func matches(display: VirtualDisplayInfo, profile: VirtualDisplayStreamProfile) -> Bool {
        guard isRunning, activeDisplayID == display.id, activeProfile == profile else { return false }
        let dims = profile.captureDimensions(for: display)
        return activeCaptureWidth == dims.width && activeCaptureHeight == dims.height
    }

    func start(
        display: VirtualDisplayInfo,
        profile: VirtualDisplayStreamProfile = .desktopFull,
        excludedWindowIDs: Set<CGWindowID> = []
    ) async throws {
        stop()
        guard ShotCaptureEngine.hasPermission() else {
            throw VirtualDisplayStreamError.permissionDenied
        }

        startGeneration &+= 1
        let generation = startGeneration

        try Task.checkCancellation()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard generation == startGeneration else { throw CancellationError() }

        guard let scDisplay = content.displays.first(where: { $0.displayID == display.id }) else {
            throw VirtualDisplayStreamError.displayUnavailable
        }

        let excludedWindows = excludedWindowIDs.isEmpty
            ? []
            : content.windows.filter { excludedWindowIDs.contains($0.windowID) }
        let filter = SCContentFilter(display: scDisplay, excludingWindows: excludedWindows)

        let dims = profile.captureDimensions(for: display)
        let config = ShotCaptureEngine.makeStreamConfiguration(
            width: dims.width,
            height: dims.height,
            fps: profile.fps,
            sourceRect: nil,
            showsCursor: true,
            queueDepth: profile.queueDepth
        )
        config.capturesAudio = false

        let targetID = display.id
        let captureSession = VirtualDisplayStreamSession(
            displayID: targetID,
            onFrameOnMain: { [weak self] frame in
                guard let self, self.startGeneration == generation, self.activeDisplayID == targetID else { return }
                self.onFrame?(frame)
            },
            onUnexpectedStopOnMain: { [weak self] stoppedID, error in
                guard let self, self.startGeneration == generation else { return }
                self.detachAfterUnexpectedStop()
                self.onStreamStopped?(stoppedID, error)
            }
        )

        let scStream = SCStream(filter: filter, configuration: config, delegate: captureSession)
        do {
            try scStream.addStreamOutput(captureSession, type: .screen, sampleHandlerQueue: captureSession.captureQueue)
            try Task.checkCancellation()
            guard generation == startGeneration else { throw CancellationError() }
            try await scStream.startCapture()
        } catch {
            captureSession.markStopped()
            await ShotCaptureEngine.stopAndDetach(stream: scStream, output: captureSession, outputTypes: [.screen])
            throw error
        }

        if Task.isCancelled || generation != startGeneration {
            captureSession.markStopped()
            await ShotCaptureEngine.stopAndDetach(stream: scStream, output: captureSession, outputTypes: [.screen])
            throw CancellationError()
        }

        self.stream = scStream
        self.session = captureSession
        self.activeDisplayID = targetID
        self.activeProfile = profile
        self.activeCaptureWidth = dims.width
        self.activeCaptureHeight = dims.height
    }

    /// Idempotently stops and detaches any running `SCStream` off the main actor.
    func stop() {
        startGeneration &+= 1
        let activeStream = stream
        let activeSession = session
        stream = nil
        session = nil
        activeDisplayID = nil
        activeProfile = nil
        activeCaptureWidth = 0
        activeCaptureHeight = 0
        activeSession?.markStopped()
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

    private func detachAfterUnexpectedStop() {
        let activeStream = stream
        let activeSession = session
        stream = nil
        session = nil
        activeDisplayID = nil
        activeProfile = nil
        activeCaptureWidth = 0
        activeCaptureHeight = 0
        activeSession?.markStopped()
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
}

/// Serialized `SCStreamOutput` / `SCStreamDelegate` bridge with latest-frame coalescing so
/// `SCStream`'s IOSurface pool never backs up on main-thread spikes.
private nonisolated final class VirtualDisplayStreamSession: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let captureQueue: DispatchQueue

    private let displayID: CGDirectDisplayID
    private let onFrameOnMain: @MainActor @Sendable (VirtualDisplayFrame) -> Void
    private let onUnexpectedStopOnMain: @MainActor @Sendable (CGDirectDisplayID, any Error) -> Void

    private struct Mailbox {
        var pendingFrame: VirtualDisplayFrame?
        var isStopped = false
        var reportedStop = false
    }

    private let mailbox = OSAllocatedUnfairLock(initialState: Mailbox())

    init(
        displayID: CGDirectDisplayID,
        onFrameOnMain: @escaping @MainActor @Sendable (VirtualDisplayFrame) -> Void,
        onUnexpectedStopOnMain: @escaping @MainActor @Sendable (CGDirectDisplayID, any Error) -> Void
    ) {
        self.displayID = displayID
        self.captureQueue = DispatchQueue(label: "dev.softlive.virtualdisplay.stream.\(displayID)", qos: .userInteractive)
        self.onFrameOnMain = onFrameOnMain
        self.onUnexpectedStopOnMain = onUnexpectedStopOnMain
        super.init()
    }

    func markStopped() {
        mailbox.withLock { state in
            state.isStopped = true
            state.pendingFrame = nil
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        // Reuses ShotCaptureEngine's `.complete` filter, skipping `.idle` frames for zero CPU when static.
        guard let pixelBuffer = ShotCaptureEngine.completeScreenPixelBuffer(from: sampleBuffer),
              let frame = VirtualDisplayFrame.make(from: pixelBuffer)
        else { return }

        let shouldSchedule = mailbox.withLock { state -> Bool in
            guard !state.isStopped else { return false }
            let wasEmpty = (state.pendingFrame == nil)
            state.pendingFrame = frame
            return wasEmpty
        }

        guard shouldSchedule else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let nextFrame = self.mailbox.withLock { state -> VirtualDisplayFrame? in
                guard !state.isStopped else {
                    state.pendingFrame = nil
                    return nil
                }
                let frame = state.pendingFrame
                state.pendingFrame = nil
                return frame
            }
            guard let nextFrame else { return }
            self.onFrameOnMain(nextFrame)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let shouldReport = mailbox.withLock { state -> Bool in
            guard !state.isStopped, !state.reportedStop else { return false }
            state.isStopped = true
            state.reportedStop = true
            state.pendingFrame = nil
            return true
        }
        guard shouldReport else { return }
        let stoppedID = displayID
        DispatchQueue.main.async { [weak self] in
            self?.onUnexpectedStopOnMain(stoppedID, error)
        }
    }
}
