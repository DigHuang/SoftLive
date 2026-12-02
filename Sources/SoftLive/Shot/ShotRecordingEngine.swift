import AppKit
@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
@preconcurrency import ScreenCaptureKit

/// Pure pause/resume `CMTime` offset mapper that keeps video and audio presentation timestamps
/// monotonically continuous across arbitrary pause/resume intervals with zero freeze gaps.
nonisolated struct ShotRecordingTimeMapper: Sendable {
    enum StreamKind: Hashable, Sendable {
        case video
        case systemAudio
        case microphone
    }

    private var startTime: CMTime?
    private(set) var isPaused = false
    private(set) var totalPausedDuration: CMTime = .zero
    private var pauseStartedAt: CMTime?
    private var lastMappedByStream: [StreamKind: CMTime] = [:]
    private var lastWrittenDuration: CMTime = .zero

    /// Total mapped media span in seconds observed so far.
    var recordedDuration: TimeInterval {
        let seconds = lastWrittenDuration.seconds
        return seconds.isFinite ? max(0, seconds) : 0
    }

    /// Last mapped video presentation timestamp, if at least one video frame has been accepted.
    var lastVideoPTS: CMTime? {
        lastMappedByStream[.video]
    }

    mutating func pause(at hostTime: CMTime) {
        guard !isPaused else { return }
        isPaused = true
        if startTime != nil {
            pauseStartedAt = hostTime
        }
    }

    mutating func resume(at hostTime: CMTime) {
        guard isPaused else { return }
        isPaused = false
        if let pauseStart = pauseStartedAt {
            let delta = CMTimeSubtract(hostTime, pauseStart)
            if delta.isValid && delta.isNumeric && delta > .zero {
                totalPausedDuration = CMTimeAdd(totalPausedDuration, delta)
            }
        }
        pauseStartedAt = nil
    }

    /// Maps a raw sample presentation timestamp into a zero-based, pause-excised output timestamp.
    /// Returns `nil` when paused, before the initial video frame anchors the timeline, or for non-monotonic samples.
    mutating func map(
        rawPTS: CMTime,
        stream: StreamKind,
        sampleDuration: CMTime = .zero
    ) -> CMTime? {
        guard !isPaused, rawPTS.isValid, rawPTS.isNumeric else { return nil }

        if startTime == nil {
            // Anchor the clip timeline on the first accepted video frame so audio never precedes frame 0.
            guard stream == .video else { return nil }
            startTime = rawPTS
            lastMappedByStream[.video] = .zero
            if sampleDuration.isValid && sampleDuration.isNumeric && sampleDuration > .zero {
                lastWrittenDuration = max(lastWrittenDuration, sampleDuration)
            }
            return .zero
        }

        let mapped = CMTimeSubtract(CMTimeSubtract(rawPTS, startTime!), totalPausedDuration)
        guard mapped.isValid, mapped.isNumeric, mapped >= .zero else { return nil }
        if let previous = lastMappedByStream[stream], mapped <= previous { return nil }

        lastMappedByStream[stream] = mapped
        let endPTS = (sampleDuration.isValid && sampleDuration.isNumeric && sampleDuration > .zero)
            ? CMTimeAdd(mapped, sampleDuration)
            : mapped
        if endPTS > lastWrittenDuration {
            lastWrittenDuration = endPTS
        }
        return mapped
    }

    /// Advances video timeline bookkeeping when extending a static frame to `mappedPTS` on pause or stop.
    mutating func recordVideoTail(at mappedPTS: CMTime) -> Bool {
        guard !isPaused, startTime != nil, mappedPTS.isValid, mappedPTS.isNumeric else { return false }
        if let previous = lastMappedByStream[.video], mappedPTS <= previous { return false }
        lastMappedByStream[.video] = mappedPTS
        if mappedPTS > lastWrittenDuration {
            lastWrittenDuration = mappedPTS
        }
        return true
    }
}

/// On-demand macOS 26 `ScreenCaptureKit` (`SCStream`) + `AVAssetWriter` recording engine with pause/resume,
/// system audio, optional microphone capture, and fine-grained window exclusion/inclusion.
final class ShotRecordingEngine {
    fileprivate nonisolated static let systemAudioSampleRate = 48_000
    fileprivate nonisolated static let systemAudioChannelCount = 2

    var onUnexpectedStop: ((Error) -> Void)?

    private var stream: SCStream?
    private var session: RecordingSession?

    isolated deinit {
        cancel()
    }

    static func hasMicrophonePermission() -> Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    static func requestMicrophonePermission(openSettingsIfDenied: Bool = true) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            if openSettingsIfDenied { openMicrophoneSettings() }
            return false
        @unknown default:
            return false
        }
    }

    private static func openMicrophoneSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// Maps an AppKit global screen rectangle (bottom-left origin) into display-local top-left logical points
    /// expected by `SCStreamConfiguration.sourceRect`.
    nonisolated static func displayLocalSourceRect(screenRect: CGRect, displayFrame: CGRect) -> CGRect {
        let clipped = ShotCoordinateMath.clampedRect(screenRect, within: displayFrame)
        guard clipped.width > 0, clipped.height > 0 else { return .zero }
        return CGRect(
            x: clipped.minX - displayFrame.minX,
            y: displayFrame.maxY - clipped.maxY,
            width: clipped.width,
            height: clipped.height
        ).integral
    }

    /// Computes even pixel dimensions bounded by VideoToolbox hardware encoder limits (4096 px H.264, 7680 px HEVC).
    nonisolated static func alignedVideoDimensions(
        logicalSize: CGSize,
        scaleFactor: CGFloat,
        codec: ShotVideoCodec
    ) -> (width: Int, height: Int) {
        let scale = max(scaleFactor, 1)
        var width = max(2, logicalSize.width * scale)
        var height = max(2, logicalSize.height * scale)

        let maxDimension: CGFloat = codec == .hevc ? 7680 : 4096
        let longest = max(width, height)
        if longest > maxDimension {
            let downscale = maxDimension / longest
            width *= downscale
            height *= downscale
        }
        return (max(2, (Int(width.rounded()) / 2) * 2), max(2, (Int(height.rounded()) / 2) * 2))
    }

    func start(
        target: ShotRecordingTarget,
        options: ShotRecordingOptions,
        excludeSoftLiveWindows: Bool,
        excludedWindowNumbers: Set<CGWindowID>,
        includedOwnWindowNumbers: Set<CGWindowID>
    ) async throws {
        guard stream == nil, session == nil else { throw ShotRecordingError.alreadyRecording }
        guard ShotCaptureEngine.hasPermission() else { throw ShotRecordingError.permissionDenied }

        try Task.checkCancellation()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()

        let screens = NSScreen.screens
        let primaryHeight = ShotCoordinateMath.primaryScreenHeight(from: screens)
        let ownPID = ProcessInfo.processInfo.processIdentifier

        let filter: SCContentFilter
        let sourceRect: CGRect?
        let logicalSize: CGSize
        let scaleFactor: CGFloat
        let isSingleWindow: Bool

        switch target {
        case .window(let candidate, let displayID):
            guard let scWindow = content.windows.first(where: { $0.windowID == candidate.windowID }) else {
                throw ShotRecordingError.targetUnavailable
            }
            let matchedScreen = screens.first { ShotCoordinateMath.screenDisplayID(for: $0) == displayID }
            scaleFactor = matchedScreen?.backingScaleFactor ?? 2.0
            logicalSize = CGSize(width: max(2, scWindow.frame.width), height: max(2, scWindow.frame.height))
            filter = SCContentFilter(desktopIndependentWindow: scWindow)
            sourceRect = nil
            isSingleWindow = true

        case .region(_, let displayID), .display(let displayID, _):
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw ShotRecordingError.targetUnavailable
            }
            let matchedScreen = screens.first { ShotCoordinateMath.screenDisplayID(for: $0) == displayID }
            let displayFrame = matchedScreen?.frame ?? ShotCoordinateMath.quartzToAppKit(
                rect: display.frame,
                primaryScreenHeight: primaryHeight
            )
            scaleFactor = matchedScreen?.backingScaleFactor ?? 2.0
            if case .region(let regionRect, _) = target {
                let localRect = Self.displayLocalSourceRect(screenRect: regionRect, displayFrame: displayFrame)
                guard localRect.width >= 2, localRect.height >= 2 else {
                    throw ShotRecordingError.targetUnavailable
                }
                logicalSize = localRect.size
                sourceRect = localRect
            } else {
                logicalSize = displayFrame.size
                sourceRect = nil
            }
            filter = makeDisplayFilter(
                display: display,
                content: content,
                ownPID: ownPID,
                excludeSoftLiveWindows: excludeSoftLiveWindows,
                excludedWindowNumbers: excludedWindowNumbers,
                includedOwnWindowNumbers: includedOwnWindowNumbers
            )
            isSingleWindow = false
        }

        let dims = Self.alignedVideoDimensions(logicalSize: logicalSize, scaleFactor: scaleFactor, codec: options.codec)

        // GIF exports carry no audio — gate both audio tracks on `.mp4` so GIF mode never activates the mic indicator.
        let captureSystemAudio = options.format == .mp4 && options.includeSystemAudio
        let captureMic = options.format == .mp4
            && options.includeMicrophone
            && Self.hasMicrophonePermission()
            && AVCaptureDevice.default(for: .audio) != nil
        let micChannels = captureMic ? defaultMicrophoneChannelCount() : nil

        let outputURL = ShotMediaExporter.makeTempURL(prefix: "recording", format: .mp4)
        let recordingSession = try RecordingSession(
            outputURL: outputURL,
            width: dims.width,
            height: dims.height,
            fps: options.fps.rawValue,
            codec: options.codec,
            scaleFactor: scaleFactor,
            captureSystemAudio: captureSystemAudio,
            microphoneChannelCount: micChannels,
            onStreamError: { [weak self] error in
                Task { @MainActor [weak self] in
                    self?.onUnexpectedStop?(error)
                }
            }
        )

        let config = SCStreamConfiguration()
        config.width = dims.width
        config.height = dims.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(options.fps.rawValue))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.captureDynamicRange = .SDR
        config.captureResolution = .best
        config.showsCursor = true
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.queueDepth = 6
        if let sourceRect { config.sourceRect = sourceRect }
        if isSingleWindow {
            config.ignoreShadowsSingleWindow = true
            config.shouldBeOpaque = true
            config.includeChildWindows = true
        }
        if captureSystemAudio {
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = false
            config.sampleRate = Self.systemAudioSampleRate
            config.channelCount = Self.systemAudioChannelCount
        }
        if captureMic { config.captureMicrophone = true }

        let scStream = SCStream(filter: filter, configuration: config, delegate: recordingSession)
        do {
            try scStream.addStreamOutput(recordingSession, type: .screen, sampleHandlerQueue: recordingSession.writerQueue)
            if captureSystemAudio {
                try scStream.addStreamOutput(recordingSession, type: .audio, sampleHandlerQueue: recordingSession.writerQueue)
            }
            if captureMic {
                try scStream.addStreamOutput(recordingSession, type: .microphone, sampleHandlerQueue: recordingSession.writerQueue)
            }
            try Task.checkCancellation()
            try await scStream.startCapture()
        } catch {
            recordingSession.cancel()
            throw error
        }

        if Task.isCancelled {
            recordingSession.cancel()
            try? await scStream.stopCapture()
            throw CancellationError()
        }

        self.stream = scStream
        self.session = recordingSession
    }

    func pause() {
        session?.pause(at: CMClockGetTime(CMClockGetHostTimeClock()))
    }

    func resume() {
        session?.resume(at: CMClockGetTime(CMClockGetHostTimeClock()))
    }

    func stop() async throws -> ShotRecordingOutput {
        guard let scStream = stream, let activeSession = session else {
            throw ShotRecordingError.notRecording
        }
        stream = nil
        session = nil
        await Self.stopAndDetach(stream: scStream, output: activeSession)
        return try await activeSession.finish(at: CMClockGetTime(CMClockGetHostTimeClock()))
    }

    func cancel() {
        let activeStream = stream
        let activeSession = session
        stream = nil
        session = nil
        activeSession?.cancel()
        if let activeStream {
            Task.detached { try? await activeStream.stopCapture() }
        }
    }

    /// Cancels the active session and awaits `SCStream.stopCapture()` before returning, avoiding overlapping streams on restart.
    func cancelAndWait() async {
        let activeStream = stream
        let activeSession = session
        stream = nil
        session = nil
        activeSession?.cancel()
        if let activeStream {
            await Self.stopAndDetach(stream: activeStream, output: activeSession)
        }
    }

    // MARK: - Helpers

    private static func stopAndDetach(stream: SCStream, output: SCStreamOutput?) async {
        try? await stream.stopCapture()
        guard let output else { return }
        for type: SCStreamOutputType in [.screen, .audio, .microphone] {
            try? stream.removeStreamOutput(output, type: type)
        }
    }

    private func makeDisplayFilter(
        display: SCDisplay,
        content: SCShareableContent,
        ownPID: pid_t,
        excludeSoftLiveWindows: Bool,
        excludedWindowNumbers: Set<CGWindowID>,
        includedOwnWindowNumbers: Set<CGWindowID>
    ) -> SCContentFilter {
        let effectiveIncluded = includedOwnWindowNumbers.subtracting(excludedWindowNumbers)
        if excludeSoftLiveWindows {
            let ownApps = content.applications.filter { $0.processID == ownPID }
            let excepted = content.windows.filter { effectiveIncluded.contains($0.windowID) }
            return SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: excepted)
        }
        let excluded = content.windows.filter { excludedWindowNumbers.contains($0.windowID) }
        return SCContentFilter(display: display, excludingWindows: excluded)
    }

    private func defaultMicrophoneChannelCount() -> Int {
        guard let device = AVCaptureDevice.default(for: .audio),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(device.activeFormat.formatDescription)?.pointee
        else { return 1 }
        return min(max(Int(asbd.mChannelsPerFrame), 1), 2)
    }
}

// MARK: - Serialized Background Writer Session

/// Serializes all `SCStreamOutput` callbacks and `AVAssetWriter` appends onto a dedicated background queue.
private nonisolated final class RecordingSession: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let writerQueue = DispatchQueue(label: "dev.softlive.shot.recording.writer", qos: .userInitiated)

    private let onStreamError: @Sendable (Error) -> Void
    private let outputURL: URL
    private let pixelSize: CGSize
    private let scaleFactor: CGFloat
    private let fps: Int
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor
    private let systemAudioInput: AVAssetWriterInput?
    private let micAudioInput: AVAssetWriterInput?

    private var timeMapper = ShotRecordingTimeMapper()
    private var sessionStarted = false
    private var isStopped = false
    private var reportedStreamError = false
    private var terminalError: Error?
    private var frameCount = 0
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastVideoHostTime: CMTime?

    init(
        outputURL: URL,
        width: Int,
        height: Int,
        fps: Int,
        codec: ShotVideoCodec,
        scaleFactor: CGFloat,
        captureSystemAudio: Bool,
        microphoneChannelCount: Int?,
        onStreamError: @escaping @Sendable (Error) -> Void
    ) throws {
        self.outputURL = outputURL
        self.pixelSize = CGSize(width: width, height: height)
        self.scaleFactor = scaleFactor
        self.fps = fps
        self.onStreamError = onStreamError

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        self.writer = writer

        let bitsPerPixelPerFrame: Double = codec == .hevc ? 0.09 : 0.14
        let rawBitrate = Double(width * height * fps) * bitsPerPixelPerFrame
        let targetBitrate = Int(min(max(rawBitrate, 2_000_000), 32_000_000))

        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: targetBitrate,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: fps * 2,
            AVVideoAllowFrameReorderingKey: false,
        ]
        if codec == .h264 {
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: codec == .hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ]

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput) else {
            throw ShotRecordingError.writerSetupFailed("Cannot add video track")
        }
        writer.add(videoInput)
        self.videoInput = videoInput

        self.pixelBufferAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )

        self.systemAudioInput = captureSystemAudio
            ? try Self.addAudioInput(
                to: writer,
                channels: ShotRecordingEngine.systemAudioChannelCount,
                bitRate: 192_000,
                label: "system audio"
            )
            : nil

        // Standardize mic AAC output to 48 kHz so AVAssetWriter resamples safely across all audio interfaces.
        self.micAudioInput = try microphoneChannelCount.map { channels in
            try Self.addAudioInput(
                to: writer,
                channels: channels,
                bitRate: channels == 1 ? 96_000 : 128_000,
                label: "microphone"
            )
        }

        guard writer.startWriting() else {
            throw ShotRecordingError.writerSetupFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }

        super.init()
    }

    private static func addAudioInput(
        to writer: AVAssetWriter,
        channels: Int,
        bitRate: Int,
        label: String
    ) throws -> AVAssetWriterInput {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: ShotRecordingEngine.systemAudioSampleRate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: bitRate,
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else {
            throw ShotRecordingError.writerSetupFailed("Cannot add \(label) track")
        }
        writer.add(input)
        return input
    }

    func pause(at hostTime: CMTime) {
        writerQueue.async {
            guard !self.isStopped, !self.timeMapper.isPaused else { return }
            self.appendTailFrame(at: hostTime)
            self.timeMapper.pause(at: hostTime)
            self.lastVideoHostTime = nil
        }
    }

    func resume(at hostTime: CMTime) {
        writerQueue.async {
            guard !self.isStopped, self.timeMapper.isPaused else { return }
            self.timeMapper.resume(at: hostTime)
            if self.lastPixelBuffer != nil {
                self.lastVideoHostTime = hostTime
            }
        }
    }

    func finish(at hostTime: CMTime) async throws -> ShotRecordingOutput {
        try await withCheckedThrowingContinuation { continuation in
            writerQueue.async {
                let abortWithWriterError = {
                    self.lastPixelBuffer = nil
                    self.lastVideoHostTime = nil
                    try? FileManager.default.removeItem(at: self.outputURL)
                    let detail = self.writer.error?.localizedDescription ?? "Writer failed"
                    continuation.resume(throwing: ShotRecordingError.writerSetupFailed(detail))
                }

                guard !self.isStopped else {
                    try? FileManager.default.removeItem(at: self.outputURL)
                    continuation.resume(throwing: self.terminalError ?? ShotRecordingError.notRecording)
                    return
                }
                self.isStopped = true

                guard self.sessionStarted, self.frameCount > 0 else {
                    self.lastPixelBuffer = nil
                    self.lastVideoHostTime = nil
                    if self.writer.status == .writing { self.writer.cancelWriting() }
                    try? FileManager.default.removeItem(at: self.outputURL)
                    continuation.resume(throwing: ShotRecordingError.noFramesCaptured)
                    return
                }

                // Guard against AVAssetWriter ObjC exception when writer failed mid-session or on tail append.
                guard self.writer.status == .writing else { abortWithWriterError(); return }
                self.appendTailFrame(at: hostTime)
                self.lastPixelBuffer = nil
                self.lastVideoHostTime = nil
                guard self.writer.status == .writing else { abortWithWriterError(); return }

                self.videoInput.markAsFinished()
                self.systemAudioInput?.markAsFinished()
                self.micAudioInput?.markAsFinished()

                let outputURL = self.outputURL
                let pixelSize = self.pixelSize
                let scaleFactor = self.scaleFactor
                let fallbackDuration = self.timeMapper.recordedDuration

                self.writer.finishWriting {
                    if self.writer.status == .completed {
                        Task {
                            let asset = AVURLAsset(url: outputURL)
                            let loadedDuration = (try? await asset.load(.duration).seconds) ?? fallbackDuration
                            let duration = (loadedDuration.isFinite && loadedDuration > 0) ? loadedDuration : fallbackDuration
                            continuation.resume(
                                returning: ShotRecordingOutput(
                                    videoURL: outputURL,
                                    duration: duration,
                                    pixelSize: pixelSize,
                                    scaleFactor: scaleFactor
                                )
                            )
                        }
                    } else {
                        try? FileManager.default.removeItem(at: outputURL)
                        let detail = self.writer.error?.localizedDescription ?? "Writer failed"
                        continuation.resume(throwing: ShotRecordingError.writerSetupFailed(detail))
                    }
                }
            }
        }
    }

    func cancel() {
        writerQueue.async {
            guard !self.isStopped else { return }
            self.isStopped = true
            self.lastPixelBuffer = nil
            self.lastVideoHostTime = nil
            if self.writer.status == .writing {
                self.writer.cancelWriting()
            }
            try? FileManager.default.removeItem(at: self.outputURL)
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !isStopped, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        guard writer.status == .writing else {
            handleWriterFailureIfNeeded()
            return
        }

        switch type {
        case .screen:
            handleVideoSample(sampleBuffer)
        case .audio:
            handleAudioSample(sampleBuffer, input: systemAudioInput, streamKind: .systemAudio)
        case .microphone:
            handleAudioSample(sampleBuffer, input: micAudioInput, streamKind: .microphone)
        @unknown default:
            break
        }
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        writerQueue.async {
            guard !self.isStopped, !self.reportedStreamError else { return }
            self.reportedStreamError = true
            self.onStreamError(error)
        }
    }

    // MARK: - Sample Handlers (always on writerQueue)

    private func handleVideoSample(_ sampleBuffer: CMSampleBuffer) {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              videoInput.isReadyForMoreMediaData
        else { return }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        guard let mappedPTS = timeMapper.map(rawPTS: rawPTS, stream: .video, sampleDuration: duration) else { return }

        if !sessionStarted {
            writer.startSession(atSourceTime: .zero)
            sessionStarted = true
        }

        if pixelBufferAdaptor.append(pixelBuffer, withPresentationTime: mappedPTS) {
            frameCount += 1
            lastPixelBuffer = pixelBuffer
            lastVideoHostTime = CMClockGetTime(CMClockGetHostTimeClock())
        } else {
            handleWriterFailureIfNeeded()
        }
    }

    private func handleAudioSample(
        _ sampleBuffer: CMSampleBuffer,
        input: AVAssetWriterInput?,
        streamKind: ShotRecordingTimeMapper.StreamKind
    ) {
        guard sessionStarted, let input, input.isReadyForMoreMediaData else { return }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        guard let mappedPTS = timeMapper.map(rawPTS: rawPTS, stream: streamKind, sampleDuration: duration),
              let retimed = Self.retimedAudioSampleBuffer(sampleBuffer, presentationTimeStamp: mappedPTS)
        else { return }

        if !input.append(retimed) {
            handleWriterFailureIfNeeded()
        }
    }

    private func appendTailFrame(at hostTime: CMTime) {
        guard writer.status == .writing,
              sessionStarted,
              !timeMapper.isPaused,
              let buffer = lastPixelBuffer,
              let lastVideoPTS = timeMapper.lastVideoPTS,
              let lastHost = lastVideoHostTime,
              videoInput.isReadyForMoreMediaData
        else { return }

        let tailDelta = CMTimeSubtract(hostTime, lastHost)
        let minTail = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
        guard tailDelta.isValid, tailDelta.isNumeric, tailDelta > minTail else { return }

        let tailPTS = CMTimeAdd(lastVideoPTS, tailDelta)
        if pixelBufferAdaptor.append(buffer, withPresentationTime: tailPTS) {
            frameCount += 1
            _ = timeMapper.recordVideoTail(at: tailPTS)
            lastVideoHostTime = hostTime
        } else {
            handleWriterFailureIfNeeded()
        }
    }

    private func handleWriterFailureIfNeeded() {
        guard !isStopped, writer.status == .failed else { return }
        isStopped = true
        reportedStreamError = true
        lastPixelBuffer = nil
        lastVideoHostTime = nil
        try? FileManager.default.removeItem(at: outputURL)
        let detail = writer.error?.localizedDescription ?? "Writer failed"
        let failure = ShotRecordingError.writerSetupFailed(detail)
        terminalError = failure
        onStreamError(failure)
    }

    private static func retimedAudioSampleBuffer(
        _ sampleBuffer: CMSampleBuffer,
        presentationTimeStamp: CMTime
    ) -> CMSampleBuffer? {
        var timingCount: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(
            sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &timingCount
        ) == noErr, timingCount > 0 else { return nil }

        var timings = Array(repeating: CMSampleTimingInfo(), count: timingCount)
        guard CMSampleBufferGetSampleTimingInfoArray(
            sampleBuffer, entryCount: timingCount, arrayToFill: &timings, entriesNeededOut: &timingCount
        ) == noErr else { return nil }

        let delta = CMTimeSubtract(presentationTimeStamp, CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        for index in timings.indices {
            if timings[index].presentationTimeStamp.isValid {
                timings[index].presentationTimeStamp = CMTimeAdd(timings[index].presentationTimeStamp, delta)
            } else {
                timings[index].presentationTimeStamp = presentationTimeStamp
            }
            if timings[index].decodeTimeStamp.isValid {
                timings[index].decodeTimeStamp = CMTimeAdd(timings[index].decodeTimeStamp, delta)
            }
        }

        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: timingCount,
            sampleTimingArray: &timings,
            sampleBufferOut: &copy
        )
        return status == noErr ? copy : nil
    }
}
