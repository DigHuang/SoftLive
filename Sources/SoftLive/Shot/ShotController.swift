import AppKit
import CoreGraphics
import Foundation
import KeyboardShortcuts
import Observation

enum ShotImmediateAction: Sendable {
    case followPreference
    case copy
    case save
    case pin
}

/// Coordinates Shot global shortcuts, screenshot & screen-recording orchestration, Quick Access cards,
/// pinned shots, Studio editing, and Trim & Export sessions.
/// Keeps zero active UI, streams, or timers when idle; UI presenters subscribe via observable state & hooks.
@Observable
final class ShotController {
    private struct TaskSlot {
        var task: Task<Void, Never>?
        var token: UInt64 = 0
        var isActive: Bool { task != nil }

        mutating func cancel() {
            task?.cancel()
            token &+= 1
            task = nil
        }
    }

    static let maxQuickAccessItems = 3
    private static let hotkeyDebounceInterval: CFAbsoluteTime = 0.15

    private(set) var hasScreenCapturePermission: Bool
    private(set) var hasAccessibilityPermission: Bool
    private(set) var hasMicrophonePermission: Bool
    private(set) var isInterceptingSystemShortcuts = false
    private(set) var lastSelection: ShotSelection?
    private(set) var quickAccessItems: [ShotQuickAccessItem] = []
    private(set) var pinnedDocuments: [ShotDocument] = []
    private(set) var editingDocument: ShotDocument?
    private(set) var activeToast: ShotToastMessage?

    // Recording state
    private(set) var recordingState: ShotRecordingState = .idle
    private(set) var activeRecordingTarget: ShotRecordingTarget?
    private(set) var lastRecordingTarget: ShotRecordingTarget?
    private(set) var activeRecordingOptions: ShotRecordingOptions
    private(set) var recordingElapsed: TimeInterval = 0
    private(set) var trimmingDocument: ShotRecordingDocument?

    /// Presenters bound by the UI layer (`ShotCoordinator`) so `Shot/` never imports `UI/`.
    @ObservationIgnored var onPresentSelectionOverlay: (([ShotDisplaySnapshot]) -> Void)?
    @ObservationIgnored var onDismissSelectionOverlay: (() -> Void)?
    @ObservationIgnored var onPresentRecordingPrep: (([ShotDisplaySnapshot]) -> Void)?
    @ObservationIgnored var onDismissRecordingPrep: (() -> Void)?
    @ObservationIgnored var onWillStartRecording: ((ShotRecordingTarget, ShotRecordingOptions) -> Void)?
    @ObservationIgnored var onRecordingHUDWindowNumbers: (() -> (excluded: Set<CGWindowID>, included: Set<CGWindowID>))?

    @ObservationIgnored private let preferences: Preferences
    @ObservationIgnored private var isCapturing = false
    @ObservationIgnored private var shortcutsRegistered = false
    @ObservationIgnored private var toastTimer: Timer?
    @ObservationIgnored private var recordingElapsedTimer: Timer?
    @ObservationIgnored private var captureSlot = TaskSlot()
    @ObservationIgnored private var recordingSlot = TaskSlot()
    @ObservationIgnored private var recordingEngine: ShotRecordingEngine?
    @ObservationIgnored private var hotkeyInterceptor: ShotSystemHotkeyInterceptor?
    @ObservationIgnored private var interceptPreferenceTask: Task<Void, Never>?
    @ObservationIgnored private var lastHotkeyTriggerTime: CFAbsoluteTime = 0
    @ObservationIgnored private var ownedTempRecordingURLs: Set<URL> = []

    init(preferences: Preferences) {
        self.preferences = preferences
        self.hasScreenCapturePermission = ShotCaptureEngine.hasPermission()
        self.hasAccessibilityPermission = ShotSystemHotkeyInterceptor.hasAccessibilityPermission()
        self.hasMicrophonePermission = ShotRecordingEngine.hasMicrophonePermission()
        self.activeRecordingOptions = Self.buildRecordingOptions(from: preferences)
    }

    isolated deinit {
        captureSlot.cancel()
        recordingSlot.cancel()
        interceptPreferenceTask?.cancel()
        toastTimer?.invalidate()
        recordingElapsedTimer?.invalidate()
        recordingEngine?.cancel()
        recordingEngine = nil
        hotkeyInterceptor?.stop()
        hotkeyInterceptor = nil
        unregisterShortcuts()
        for url in ownedTempRecordingURLs {
            ShotMediaExporter.removeFileIfTemporary(url)
        }
        ownedTempRecordingURLs.removeAll()
    }

    func start() {
        guard !shortcutsRegistered else { return }
        shortcutsRegistered = true

        KeyboardShortcuts.onKeyUp(for: .shotCaptureArea) { [weak self] in
            guard let self else { return }
            self.runDebouncedHotkey { self.startCapture() }
        }
        KeyboardShortcuts.onKeyUp(for: .shotRecordScreen) { [weak self] in
            guard let self else { return }
            self.runDebouncedHotkey { self.startRecordingPreparation() }
        }
        KeyboardShortcuts.onKeyUp(for: .shotRepeatLast) { [weak self] in
            self?.repeatLastCapture()
        }

        let prefs = preferences
        let initialInterceptEnabled = prefs.shotInterceptSystemShortcuts
        syncSystemHotkeyInterception(granted: hasAccessibilityPermission)
        interceptPreferenceTask?.cancel()
        interceptPreferenceTask = Task { [weak self] in
            var lastInterceptEnabled = initialInterceptEnabled
            for await enabled in Observations({ prefs.shotInterceptSystemShortcuts }) {
                guard let self else { return }
                guard enabled != lastInterceptEnabled else { continue }
                lastInterceptEnabled = enabled
                self.syncSystemHotkeyInterception()
            }
        }
    }

    private func unregisterShortcuts() {
        guard shortcutsRegistered else { return }
        shortcutsRegistered = false
        for name in ShotShortcuts.allNames {
            KeyboardShortcuts.removeHandler(for: name)
        }
    }

    // MARK: - Permissions

    func refreshPermissionStatus() {
        let granted = ShotCaptureEngine.hasPermission()
        if hasScreenCapturePermission != granted { hasScreenCapturePermission = granted }
    }

    @discardableResult
    func requestScreenCapturePermission() -> Bool {
        let granted = ShotCaptureEngine.requestPermission()
        hasScreenCapturePermission = granted
        if !granted { ShotCaptureEngine.openScreenRecordingSettings() }
        return granted
    }

    func refreshAccessibilityStatus() {
        syncSystemHotkeyInterception(granted: ShotSystemHotkeyInterceptor.hasAccessibilityPermission())
    }

    @discardableResult
    func requestAccessibilityPermission() -> Bool {
        let granted = ShotSystemHotkeyInterceptor.requestAccessibilityPermission()
        if !granted { ShotSystemHotkeyInterceptor.openAccessibilitySettings() }
        syncSystemHotkeyInterception(granted: granted)
        return granted
    }

    @discardableResult
    func checkMicrophonePermission() -> Bool {
        let granted = ShotRecordingEngine.hasMicrophonePermission()
        if hasMicrophonePermission != granted { hasMicrophonePermission = granted }
        return granted
    }

    @discardableResult
    func requestMicrophonePermission(openSettingsIfDenied: Bool = true) async -> Bool {
        let granted = await ShotRecordingEngine.requestMicrophonePermission(openSettingsIfDenied: openSettingsIfDenied)
        if hasMicrophonePermission != granted { hasMicrophonePermission = granted }
        return granted
    }

    private func syncSystemHotkeyInterception(granted: Bool? = nil) {
        if let granted {
            if hasAccessibilityPermission != granted { hasAccessibilityPermission = granted }
        } else if preferences.shotInterceptSystemShortcuts {
            let trusted = ShotSystemHotkeyInterceptor.hasAccessibilityPermission()
            if hasAccessibilityPermission != trusted { hasAccessibilityPermission = trusted }
        }

        guard preferences.shotInterceptSystemShortcuts, hasAccessibilityPermission else {
            hotkeyInterceptor?.stop()
            hotkeyInterceptor = nil
            if isInterceptingSystemShortcuts { isInterceptingSystemShortcuts = false }
            return
        }

        let interceptor = hotkeyInterceptor ?? ShotSystemHotkeyInterceptor(
            onTriggerSoftLiveShot: { [weak self] in
                guard let self else { return }
                self.runDebouncedHotkey { self.startCapture() }
            },
            onTriggerSoftLiveRecord: { [weak self] in
                guard let self else { return }
                self.runDebouncedHotkey { self.startRecordingPreparation() }
            }
        )
        hotkeyInterceptor = interceptor
        let active = interceptor.start(verifiedTrusted: true)
        if !active { hotkeyInterceptor = nil }
        if isInterceptingSystemShortcuts != active { isInterceptingSystemShortcuts = active }
    }

    // MARK: - Directories & Defaults

    func defaultSaveDirectory() -> URL {
        let custom = preferences.shotSaveDirectoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            return URL(filePath: custom, directoryHint: .isDirectory)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: "Desktop", directoryHint: .isDirectory)
    }

    func updateSaveDirectory(_ url: URL) {
        preferences.shotSaveDirectoryPath = url.path(percentEncoded: false)
    }

    var defaultIncludeWindowShadow: Bool {
        preferences.shotIncludeWindowShadow
    }

    var excludeSoftLiveWindows: Bool {
        preferences.shotExcludeSoftLiveWindows
    }

    func makeDefaultBeautifyConfig() -> ShotBeautifyConfig {
        ShotBeautifyConfig(
            isEnabled: preferences.shotDefaultBeautify,
            preset: preferences.shotBeautifyPreset,
            padding: preferences.shotBeautifyPadding,
            cornerRadius: preferences.shotBeautifyCornerRadius,
            shadowRadius: preferences.shotBeautifyShadowRadius
        )
    }

    /// Persists the user's chosen Beautify style without altering `shotDefaultBeautify`.
    func rememberBeautifyStyle(_ config: ShotBeautifyConfig) {
        setPref(\.shotBeautifyPreset, config.preset)
        setPref(\.shotBeautifyPadding, min(max(config.padding, 0), 120))
        setPref(\.shotBeautifyCornerRadius, min(max(config.cornerRadius, 0), 32))
        setPref(\.shotBeautifyShadowRadius, min(max(config.shadowRadius, 0), 48))
    }

    /// Persists recording options updated from the preparation dock.
    func rememberRecordingOptions(_ options: ShotRecordingOptions) {
        activeRecordingOptions = options
        setPref(\.shotRecordFormat, options.format)
        setPref(\.shotRecordCodec, options.codec)
        setPref(\.shotRecordFPS, options.fps)
        setPref(\.shotRecordGIFFPS, options.gifFPS)
        setPref(\.shotRecordGIFScale, options.gifScale)
        setPref(\.shotRecordSystemAudio, options.includeSystemAudio)
        setPref(\.shotRecordMicrophone, options.includeMicrophone)
        setPref(\.shotRecordClickHighlight, options.showClickHighlight)
        setPref(\.shotRecordKeystrokes, options.showKeystrokes)
        setPref(\.shotRecordHideDesktopIcons, options.hideDesktopIcons)
    }

    /// Captures both shadowed and shadowless desktop-independent window images in one query without exposing `ShotCaptureEngine` to UI.
    func fetchWindowCapturePair(windowID: CGWindowID) async -> (withShadow: CGImage?, withoutShadow: CGImage?) {
        (try? await ShotCaptureEngine.captureWindowPair(windowID: windowID)) ?? (nil, nil)
    }

    // MARK: - Screenshot Entry Points

    func startCapture() {
        guard !isLaunchingRecording, !recordingState.isActiveSession else { return }
        if recordingState == .preparing { cancelRecordingPreparation() }
        if isCapturing { cancelCapture(); return }
        guard ensureScreenCapturePermission() else { return }

        isCapturing = true
        launchDisplayCapture(
            isStillValid: { $0.isCapturing },
            fallbackErrorMessage: L10n.tr(
                "无法启动截图，请检查屏幕录制权限",
                "Unable to start capture. Check Screen Recording permission."
            ),
            onCaptured: { $0.onPresentSelectionOverlay?($1) },
            onFailure: { $0.isCapturing = false }
        )
    }

    func repeatLastCapture() {
        guard !isLaunchingRecording, !recordingState.isActiveSession else { return }
        if isCapturing { endCaptureSession() }
        if recordingState == .preparing { cancelRecordingPreparation() }

        guard let selection = lastSelection else {
            showToast(
                symbol: "rectangle.dashed",
                title: L10n.tr("尚无上次选区", "No Previous Selection"),
                subtitle: L10n.tr("先框选截图一次即可复用区域", "Capture a region once to repeat it")
            )
            return
        }
        guard ensureScreenCapturePermission() else { return }

        let excludeOwn = preferences.shotExcludeSoftLiveWindows
        replaceTask(\.captureSlot) { [weak self] in
            guard let self else { return }
            do {
                let result = try await ShotCaptureEngine.captureRegion(selection: selection, excludeOwnWindows: excludeOwn)
                guard !Task.isCancelled else { return }
                let doc = ShotDocument(
                    baseImage: result.image,
                    scaleFactor: result.scaleFactor,
                    beautify: self.makeDefaultBeautifyConfig()
                )
                self.deliverDocument(doc, immediateAction: .followPreference)
            } catch {
                guard !Task.isCancelled else { return }
                self.showErrorToast(L10n.tr("复用选区截图失败", "Repeat Capture Failed"))
            }
        }
    }

    func cancelCapture() {
        endCaptureSession()
    }

    // MARK: - Screen Recording Lifecycle

    private var isLaunchingRecording: Bool {
        !recordingState.isActiveSession && (recordingSlot.isActive || recordingEngine != nil || activeRecordingTarget != nil)
    }

    func startRecordingPreparation() {
        if isLaunchingRecording { cancelRecording(); return }
        switch recordingState {
        case .preparing: cancelRecordingPreparation(); return
        case .recording, .paused: stopRecording(); return
        case .finalizing: return
        case .idle: break
        }
        if isCapturing { endCaptureSession() }
        guard ensureScreenCapturePermission() else { return }

        _ = checkMicrophonePermission()
        refreshAccessibilityStatus()
        var options = Self.buildRecordingOptions(from: preferences)
        options.includeMicrophone = options.includeMicrophone && hasMicrophonePermission
        activeRecordingOptions = options
        recordingState = .preparing

        launchDisplayCapture(
            isStillValid: { $0.recordingState == .preparing },
            fallbackErrorMessage: L10n.tr(
                "无法启动录屏，请检查屏幕录制权限",
                "Unable to start recording. Check Screen Recording permission."
            ),
            onCaptured: { $0.onPresentRecordingPrep?($1) },
            onFailure: { $0.recordingState = .idle }
        )
    }

    func cancelRecordingPreparation() {
        guard !isLaunchingRecording else { return }
        captureSlot.cancel()
        if recordingState == .preparing { recordingState = .idle }
        onDismissRecordingPrep?()
    }

    func beginRecording(target: ShotRecordingTarget, options: ShotRecordingOptions) {
        guard !recordingState.isActiveSession, !recordingSlot.isActive, recordingEngine == nil else { return }
        startRecordingSession(target: target, options: options, priorEngine: nil)
    }

    private func startRecordingSession(
        target: ShotRecordingTarget,
        options: ShotRecordingOptions,
        priorEngine: ShotRecordingEngine?
    ) {
        guard ensureScreenCapturePermission() else {
            priorEngine?.cancel()
            cancelRecording()
            return
        }

        captureSlot.cancel()
        onDismissRecordingPrep?()
        refreshAccessibilityStatus()

        rememberRecordingOptions(options)
        activeRecordingTarget = target
        lastRecordingTarget = target
        recordingElapsed = 0

        ShotMediaExporter.pruneTempDirectory(keeping: activeTempRecordingURLs())

        onWillStartRecording?(target, options)
        let hasHUDHooks = onWillStartRecording != nil || onRecordingHUDWindowNumbers != nil
        let excludeOwn = preferences.shotExcludeSoftLiveWindows

        replaceTask(\.recordingSlot) { [weak self] in
            guard let self else { return }

            if let priorEngine {
                await priorEngine.cancelAndWait()
                guard !Task.isCancelled else { return }
            }

            // Allow newly ordered-front HUD panels one compositor frame to register in SCShareableContent.
            if hasHUDHooks {
                try? await Task.sleep(for: .milliseconds(30))
                guard !Task.isCancelled else { return }
            }

            let hudNumbers = self.onRecordingHUDWindowNumbers?() ?? (excluded: [], included: [])
            let engine = ShotRecordingEngine()
            engine.onUnexpectedStop = { [weak self] error in
                self?.handleUnexpectedStreamStop(error)
            }
            self.recordingEngine = engine
            var started = false
            defer {
                if !started {
                    engine.cancel()
                    if self.recordingEngine === engine { self.recordingEngine = nil }
                }
            }

            do {
                try await engine.start(
                    target: target,
                    options: options,
                    excludeSoftLiveWindows: excludeOwn,
                    excludedWindowNumbers: hudNumbers.excluded,
                    includedOwnWindowNumbers: hudNumbers.included
                )
                try Task.checkCancellation()
                started = true
                self.recordingState = .recording(startedAt: Date(), elapsedBeforePause: 0)
                self.recordingElapsed = 0
                self.startRecordingElapsedTimer()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.resetRecordingRuntime()
                let message = (error as? ShotRecordingError)?.localizedMessage
                    ?? L10n.tr(
                        "录屏启动失败：\(error.localizedDescription)",
                        "Recording failed to start: \(error.localizedDescription)"
                    )
                self.showErrorToast(message)
            }
        }
    }

    func pauseRecording() {
        guard case .recording = recordingState else { return }
        let elapsed = recordingState.elapsed()
        stopRecordingElapsedTimer()
        recordingEngine?.pause()
        recordingElapsed = elapsed
        recordingState = .paused(elapsed: elapsed)
    }

    func resumeRecording() {
        guard case .paused(let elapsed) = recordingState else { return }
        recordingEngine?.resume()
        recordingElapsed = elapsed
        recordingState = .recording(startedAt: Date(), elapsedBeforePause: elapsed)
        startRecordingElapsedTimer()
    }

    func stopRecording() {
        finishActiveRecording(unexpectedStop: false)
    }

    private func finishActiveRecording(unexpectedStop: Bool) {
        guard recordingState.isRecording || recordingState.isPaused,
              let engine = recordingEngine
        else { return }

        recordingElapsed = recordingState.elapsed()
        stopRecordingElapsedTimer()
        recordingState = .finalizing
        recordingEngine = nil

        let options = activeRecordingOptions
        replaceTask(\.recordingSlot) { [weak self] in
            guard let self else { return }
            var tempURLs: [URL] = []
            var committed = false
            defer {
                if !committed {
                    tempURLs.forEach(ShotMediaExporter.removeFileIfTemporary)
                }
            }

            do {
                let output = try await engine.stop()
                tempURLs.append(output.videoURL)
                try Task.checkCancellation()

                var finalFormat = options.format
                var exportedURL = output.videoURL
                var gifFallbackFailed = false

                if options.format == .gif {
                    let gifURL = ShotMediaExporter.makeTempURL(prefix: "recording", format: .gif)
                    tempURLs.append(gifURL)
                    do {
                        exportedURL = try await ShotMediaExporter.export(
                            sourceURL: output.videoURL,
                            format: .gif,
                            gifFPS: options.gifFPS,
                            gifScale: options.gifScale,
                            to: gifURL
                        )
                        try Task.checkCancellation()
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if Task.isCancelled { throw CancellationError() }
                        ShotMediaExporter.removeFileIfTemporary(gifURL)
                        tempURLs.removeAll { $0 == gifURL }
                        finalFormat = .mp4
                        exportedURL = output.videoURL
                        gifFallbackFailed = true
                    }
                }

                let thumbNS = await ShotMediaExporter.generateThumbnailImage(
                    for: output.videoURL,
                    at: 0,
                    scaleFactor: output.scaleFactor
                )
                try Task.checkCancellation()

                let doc = ShotRecordingDocument(
                    sourceVideoURL: output.videoURL,
                    exportedURL: exportedURL,
                    format: finalFormat,
                    codec: options.codec,
                    duration: output.duration,
                    pixelSize: output.pixelSize,
                    scaleFactor: output.scaleFactor,
                    thumbnail: thumbNS,
                    gifFPS: options.gifFPS,
                    gifScale: options.gifScale
                )

                committed = true
                self.ownedTempRecordingURLs.formUnion(tempURLs)
                self.resetRecordingRuntime()
                self.deliverRecording(doc)

                if gifFallbackFailed {
                    self.showErrorToast(L10n.tr("GIF 转换失败，已保留 MP4", "GIF Export Failed — Kept MP4"))
                } else if unexpectedStop {
                    self.showErrorToast(
                        L10n.tr("录屏意外中断，已保留已录画面", "Recording Interrupted — Saved Captured Clip")
                    )
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.resetRecordingRuntime()
                let message = (error as? ShotRecordingError)?.localizedMessage
                    ?? L10n.tr("结束录屏失败", "Unable to Finalize Recording")
                self.showErrorToast(message)
            }
        }
    }

    func restartRecording() {
        guard let target = activeRecordingTarget,
              recordingState.isRecording || recordingState.isPaused
        else { return }
        let options = activeRecordingOptions
        let priorEngine = recordingEngine
        recordingEngine = nil
        resetRecordingRuntime(clearTarget: false, cancelTasks: true)
        startRecordingSession(target: target, options: options, priorEngine: priorEngine)
    }

    func cancelRecording() {
        captureSlot.cancel()
        resetRecordingRuntime(clearTarget: true, cancelTasks: true)
        onDismissRecordingPrep?()
    }

    // MARK: - Selection Completion

    func completeInteractiveCapture(
        image: CGImage,
        scaleFactor: CGFloat,
        selection: ShotSelection,
        annotations: [ShotAnnotation] = [],
        beautify: ShotBeautifyConfig,
        immediateAction: ShotImmediateAction = .followPreference
    ) {
        endCaptureSession()
        lastSelection = selection
        let doc = ShotDocument(baseImage: image, scaleFactor: scaleFactor, annotations: annotations, beautify: beautify)
        deliverDocument(doc, immediateAction: immediateAction)
    }

    func copyColorSample(_ color: ShotColor, asRGB: Bool) {
        endCaptureSession()
        let text = asRGB ? color.rgbString : color.hexString
        ShotRenderer.copyTextToPasteboard(text)
        showToast(
            symbol: "eyedropper",
            title: L10n.tr("已复制色值 \(text)", "Copied \(text)"),
            subtitle: asRGB ? color.hexString : color.rgbString,
            swatchColor: color
        )
    }

    // MARK: - Screenshot Document Actions

    func copyDocument(_ document: ShotDocument) {
        ShotRenderer.copyToPasteboard(document.renderedCGImage(), scaleFactor: document.scaleFactor)
        showToast(symbol: "doc.on.doc", title: L10n.tr("已复制到剪贴板", "Copied to Clipboard"))
    }

    @discardableResult
    func saveDocument(_ document: ShotDocument) -> URL? {
        do {
            let url = try ShotRenderer.writeImage(
                document.renderedCGImage(),
                format: preferences.shotImageFormat,
                scaleFactor: document.scaleFactor,
                to: defaultSaveDirectory(),
                date: document.createdAt
            )
            document.savedURL = url
            showToast(
                symbol: "checkmark.circle",
                title: L10n.tr("已保存截图", "Screenshot Saved"),
                subtitle: url.lastPathComponent
            )
            return url
        } catch {
            showErrorToast(L10n.tr("保存失败", "Save Failed"), subtitle: error.localizedDescription)
            return nil
        }
    }

    /// Copies recognized or drag-selected Live Text to the pasteboard and displays a compact confirmation toast.
    func copyRecognizedText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showToast(symbol: "text.viewfinder", title: L10n.tr("未识别到文字", "No Text Recognized"))
            return
        }
        ShotRenderer.copyTextToPasteboard(trimmed)
        let singleLine = trimmed.replacingOccurrences(of: "\n", with: " ")
        let snippet = singleLine.count > 36 ? String(singleLine.prefix(36)) + "…" : singleLine
        showToast(
            symbol: "text.viewfinder",
            title: L10n.tr("已复制 \(trimmed.count) 字", "Copied \(trimmed.count) chars"),
            subtitle: snippet
        )
    }

    func pinDocument(_ document: ShotDocument) {
        if !pinnedDocuments.contains(where: { $0.id == document.id }) {
            pinnedDocuments.append(document)
        }
        dismissQuickAccess(id: document.id)
    }

    func unpinDocument(id: UUID) {
        pinnedDocuments.removeAll { $0.id == id }
    }

    func openEditor(for document: ShotDocument) {
        editingDocument = document
    }

    func closeEditor() {
        editingDocument = nil
    }

    // MARK: - Recording Document Actions

    func copyRecording(_ document: ShotRecordingDocument) {
        let pasteURL = if let saved = document.savedURL,
                          FileManager.default.fileExists(atPath: saved.path(percentEncoded: false))
        {
            saved
        } else {
            document.exportedURL
        }
        ShotMediaExporter.copyFileToPasteboard(pasteURL)
        showToast(
            symbol: "doc.on.doc",
            title: L10n.tr("已复制 \(document.format.displayName) 文件", "Copied \(document.format.displayName) File")
        )
    }

    @discardableResult
    func saveRecording(_ document: ShotRecordingDocument) -> URL? {
        do {
            let url = try ShotMediaExporter.saveMedia(
                from: document.exportedURL,
                format: document.format,
                to: defaultSaveDirectory(),
                date: document.createdAt
            )
            document.savedURL = url
            document.markUpdated()
            showToast(
                symbol: "checkmark.circle",
                title: L10n.tr("已保存录屏", "Recording Saved"),
                subtitle: url.lastPathComponent
            )
            return url
        } catch {
            showErrorToast(L10n.tr("保存失败", "Save Failed"), subtitle: error.localizedDescription)
            return nil
        }
    }

    func openTrim(for document: ShotRecordingDocument) {
        trimmingDocument = document
    }

    func closeTrim() {
        trimmingDocument = nil
    }

    @discardableResult
    func applyTrimAndExport(
        document: ShotRecordingDocument,
        trimStart: TimeInterval,
        trimEnd: TimeInterval,
        format: ShotRecordingFormat,
        gifFPS: ShotGIFFPS,
        gifScale: ShotGIFScale
    ) async -> URL? {
        guard !document.isExporting else { return nil }

        let safeDuration = max(0, document.duration)
        let minSpan = min(0.1, safeDuration)
        let clampedStart = min(max(0, trimStart), max(0, safeDuration - minSpan))
        let clampedEnd = min(max(clampedStart + minSpan, trimEnd), safeDuration)
        let isTrimmed = clampedStart > 0.05 || (safeDuration - clampedEnd) > 0.05
        let wasActiveInUI = isDocumentActiveInUI(document.id)

        document.isExporting = true
        defer { document.isExporting = false }

        let reuseSource = format == .mp4 && !isTrimmed
            && FileManager.default.fileExists(atPath: document.sourceVideoURL.path(percentEncoded: false))
        var uncommittedTempURL: URL? = reuseSource
            ? nil
            : ShotMediaExporter.makeTempURL(prefix: "export", format: format)
        defer {
            if let stale = uncommittedTempURL { ShotMediaExporter.removeFileIfTemporary(stale) }
        }

        do {
            let outputURL: URL
            if let destinationURL = uncommittedTempURL {
                outputURL = try await ShotMediaExporter.export(
                    sourceURL: document.sourceVideoURL,
                    trimRange: clampedStart...clampedEnd,
                    format: format,
                    codec: document.codec,
                    gifFPS: gifFPS,
                    gifScale: gifScale,
                    to: destinationURL
                )
            } else {
                try Task.checkCancellation()
                outputURL = document.sourceVideoURL
            }
            try Task.checkCancellation()
            guard !wasActiveInUI || isDocumentActiveInUI(document.id) else { return nil }

            let needsThumbnail = abs(clampedStart - document.trimStart) > 0.02 || document.thumbnail == nil
            let updatedThumb: NSImage? = needsThumbnail
                ? await ShotMediaExporter.generateThumbnailImage(
                    for: document.sourceVideoURL, at: clampedStart, scaleFactor: document.scaleFactor
                )
                : nil
            try Task.checkCancellation()
            guard !wasActiveInUI || isDocumentActiveInUI(document.id) else { return nil }

            uncommittedTempURL = nil
            let previousExport = document.exportedURL
            ownedTempRecordingURLs.insert(outputURL)

            document.trimStart = clampedStart
            document.trimEnd = clampedEnd
            document.format = format
            document.gifFPS = gifFPS
            document.gifScale = gifScale
            document.exportedURL = outputURL
            document.savedURL = nil
            if let updatedThumb { document.thumbnail = updatedThumb }
            document.markUpdated()

            if previousExport != document.sourceVideoURL && previousExport != outputURL {
                ownedTempRecordingURLs.remove(previousExport)
                ShotMediaExporter.removeFileIfTemporary(previousExport)
            }
            return outputURL
        } catch is CancellationError {
            return nil
        } catch {
            guard !Task.isCancelled else { return nil }
            if !wasActiveInUI || isDocumentActiveInUI(document.id) {
                let message = (error as? ShotRecordingError)?.localizedMessage
                    ?? L10n.tr("导出失败：\(error.localizedDescription)", "Export failed: \(error.localizedDescription)")
                showErrorToast(message)
            }
            return nil
        }
    }

    /// Converts a recording card between MP4 and GIF while preserving its current trim bounds.
    @discardableResult
    func toggleRecordingFormat(_ document: ShotRecordingDocument) async -> URL? {
        let nextFormat: ShotRecordingFormat = document.format == .mp4 ? .gif : .mp4
        let result = await applyTrimAndExport(
            document: document,
            trimStart: document.trimStart,
            trimEnd: document.trimEnd,
            format: nextFormat,
            gifFPS: document.gifFPS,
            gifScale: document.gifScale
        )
        if result != nil {
            showToast(
                symbol: "sparkles",
                title: L10n.tr("已转为 \(nextFormat.displayName)", "Converted to \(nextFormat.displayName)")
            )
        }
        return result
    }

    // MARK: - Quick Access & Drag Staging

    func dismissQuickAccess(id: UUID) {
        quickAccessItems.removeAll { $0.id == id }
    }

    func dismissAllQuickAccess() {
        quickAccessItems.removeAll()
    }

    func makeDragFileURL(for document: ShotDocument) -> URL? {
        ShotRenderer.writeDragStagingFile(
            document.renderedCGImage(),
            format: preferences.shotImageFormat,
            scaleFactor: document.scaleFactor,
            id: document.id,
            date: document.createdAt
        )
    }

    func makeDragFileURL(for document: ShotRecordingDocument) -> URL? {
        let fm = FileManager.default
        if fm.fileExists(atPath: document.exportedURL.path(percentEncoded: false)) {
            return document.exportedURL
        }
        return fm.fileExists(atPath: document.sourceVideoURL.path(percentEncoded: false)) ? document.sourceVideoURL : nil
    }

    func showToast(_ message: ShotToastMessage, duration: TimeInterval = 2.0) {
        toastTimer?.invalidate()
        activeToast = message
        toastTimer = Timer.onMain(after: duration) { [weak self] in
            guard let self, self.activeToast?.id == message.id else { return }
            self.activeToast = nil
            self.toastTimer = nil
        }
    }

    // MARK: - Private Helpers

    private static func buildRecordingOptions(from preferences: Preferences) -> ShotRecordingOptions {
        ShotRecordingOptions(
            format: preferences.shotRecordFormat,
            codec: preferences.shotRecordCodec,
            fps: preferences.shotRecordFPS,
            gifFPS: preferences.shotRecordGIFFPS,
            gifScale: preferences.shotRecordGIFScale,
            includeSystemAudio: preferences.shotRecordSystemAudio,
            includeMicrophone: preferences.shotRecordMicrophone,
            showClickHighlight: preferences.shotRecordClickHighlight,
            showKeystrokes: preferences.shotRecordKeystrokes,
            hideDesktopIcons: preferences.shotRecordHideDesktopIcons
        )
    }

    private func setPref<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<Preferences, T>, _ value: T) {
        if preferences[keyPath: keyPath] != value {
            preferences[keyPath: keyPath] = value
        }
    }

    private func runDebouncedHotkey(_ action: () -> Void) {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastHotkeyTriggerTime >= Self.hotkeyDebounceInterval else { return }
        lastHotkeyTriggerTime = now
        action()
    }

    private func replaceTask(
        _ keyPath: ReferenceWritableKeyPath<ShotController, TaskSlot>,
        _ operation: @escaping @MainActor () async -> Void
    ) {
        self[keyPath: keyPath].cancel()
        let token = self[keyPath: keyPath].token
        self[keyPath: keyPath].task = Task { [weak self] in
            defer {
                if let self, self[keyPath: keyPath].token == token {
                    self[keyPath: keyPath].task = nil
                }
            }
            await operation()
        }
    }

    private func launchDisplayCapture(
        isStillValid: @escaping @MainActor (ShotController) -> Bool,
        fallbackErrorMessage: String,
        onCaptured: @escaping @MainActor (ShotController, [ShotDisplaySnapshot]) -> Void,
        onFailure: @escaping @MainActor (ShotController) -> Void
    ) {
        let excludeOwn = preferences.shotExcludeSoftLiveWindows
        replaceTask(\.captureSlot) { [weak self] in
            guard let self else { return }
            do {
                let snapshots = try await ShotCaptureEngine.captureAllDisplays(excludeOwnWindows: excludeOwn)
                guard !Task.isCancelled, isStillValid(self) else { return }
                onCaptured(self, snapshots)
            } catch {
                guard !Task.isCancelled else { return }
                onFailure(self)
                self.refreshPermissionStatus()
                self.showErrorToast((error as? ShotCaptureError)?.localizedMessage ?? fallbackErrorMessage)
            }
        }
    }

    private func resetRecordingRuntime(clearTarget: Bool = true, cancelTasks: Bool = false) {
        if cancelTasks {
            recordingSlot.cancel()
            recordingEngine?.cancel()
            recordingEngine = nil
        }
        stopRecordingElapsedTimer()
        recordingState = .idle
        if clearTarget { activeRecordingTarget = nil }
        recordingElapsed = 0
    }

    private func startRecordingElapsedTimer() {
        stopRecordingElapsedTimer()
        recordingElapsedTimer = Timer.onMain(after: 0.25, repeats: true, tolerance: 0.05) { [weak self] in
            guard let self else { return }
            guard case .recording = self.recordingState else {
                self.stopRecordingElapsedTimer()
                return
            }
            self.recordingElapsed = self.recordingState.elapsed()
        }
    }

    private func stopRecordingElapsedTimer() {
        recordingElapsedTimer?.invalidate()
        recordingElapsedTimer = nil
    }

    private func handleUnexpectedStreamStop(_ error: Error) {
        if recordingState.isRecording || recordingState.isPaused {
            finishActiveRecording(unexpectedStop: true)
            return
        }
        guard isLaunchingRecording else { return }
        resetRecordingRuntime(clearTarget: true, cancelTasks: true)
        let message = (error as? ShotRecordingError)?.localizedMessage
            ?? L10n.tr(
                "录屏意外中断：\(error.localizedDescription)",
                "Recording stopped unexpectedly: \(error.localizedDescription)"
            )
        showErrorToast(message)
    }

    private func isDocumentActiveInUI(_ id: UUID) -> Bool {
        trimmingDocument?.id == id || quickAccessItems.contains { $0.id == id }
    }

    private func activeTempRecordingURLs() -> Set<URL> {
        var urls: Set<URL> = []
        for item in quickAccessItems {
            if case .recording(let doc) = item {
                urls.insert(doc.sourceVideoURL)
                urls.insert(doc.exportedURL)
            }
        }
        if let trimming = trimmingDocument {
            urls.insert(trimming.sourceVideoURL)
            urls.insert(trimming.exportedURL)
        }
        return urls
    }

    private func ensureScreenCapturePermission() -> Bool {
        refreshPermissionStatus()
        if hasScreenCapturePermission { return true }
        let granted = ShotCaptureEngine.requestPermission()
        hasScreenCapturePermission = granted
        if !granted {
            showToast(
                symbol: "lock.shield",
                title: L10n.tr("需要「屏幕录制」权限", "Screen Recording Permission Needed"),
                subtitle: L10n.tr("请在系统设置授权后重试", "Enable SoftLive in Privacy & Security, then retry")
            )
        }
        return granted
    }

    private func endCaptureSession() {
        captureSlot.cancel()
        isCapturing = false
        onDismissSelectionOverlay?()
    }

    private func insertQuickAccessItem(_ item: ShotQuickAccessItem) {
        quickAccessItems.removeAll { $0.id == item.id }
        quickAccessItems.insert(item, at: 0)
        if quickAccessItems.count > Self.maxQuickAccessItems {
            quickAccessItems.removeLast(quickAccessItems.count - Self.maxQuickAccessItems)
        }
    }

    private func deliverByPreference(overlay: () -> Void, copy: () -> Void, save: () -> Void) {
        switch preferences.shotAfterCaptureAction {
        case .overlay: overlay()
        case .copyOnly: copy()
        case .saveOnly: save()
        case .copyAndSave:
            save()
            copy()
        }
    }

    private func deliverDocument(_ document: ShotDocument, immediateAction: ShotImmediateAction) {
        switch immediateAction {
        case .copy: copyDocument(document)
        case .save: _ = saveDocument(document)
        case .pin: pinDocument(document)
        case .followPreference:
            deliverByPreference(
                overlay: { insertQuickAccessItem(.image(document)) },
                copy: { copyDocument(document) },
                save: { _ = saveDocument(document) }
            )
        }
    }

    func deliverRecording(_ document: ShotRecordingDocument) {
        deliverByPreference(
            overlay: { insertQuickAccessItem(.recording(document)) },
            copy: { copyRecording(document) },
            save: { _ = saveRecording(document) }
        )
    }

    #if DEBUG
    func setRecordingStateForTesting(_ state: ShotRecordingState) {
        recordingState = state
    }
    #endif

    private func showToast(
        symbol: String,
        title: String,
        subtitle: String? = nil,
        swatchColor: ShotColor? = nil
    ) {
        showToast(ShotToastMessage(symbolName: symbol, title: title, subtitle: subtitle, swatchColor: swatchColor))
    }

    private func showErrorToast(_ title: String, subtitle: String? = nil) {
        showToast(symbol: "exclamationmark.triangle", title: title, subtitle: subtitle)
    }
}
