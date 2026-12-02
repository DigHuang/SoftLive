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

/// Coordinates Shot global shortcuts, capture orchestration, Quick Access cards, pinned shots, and Studio editing.
/// Keeps zero active UI or capture streams when idle; UI presenters subscribe via observable state & hooks.
@Observable
final class ShotController {
    private static let maxRecentDocuments = 3
    private static let hotkeyDebounceInterval: CFAbsoluteTime = 0.15

    private(set) var hasScreenCapturePermission: Bool
    private(set) var hasAccessibilityPermission: Bool
    private(set) var isInterceptingSystemShortcuts = false
    private(set) var lastSelection: ShotSelection?
    private(set) var recentDocuments: [ShotDocument] = []
    private(set) var pinnedDocuments: [ShotDocument] = []
    private(set) var editingDocument: ShotDocument?
    private(set) var activeToast: ShotToastMessage?

    /// Presenters bound by the UI layer (`ShotCoordinator`) so `Shot/` never imports `UI/`.
    @ObservationIgnored var onPresentSelectionOverlay: (([ShotDisplaySnapshot]) -> Void)?
    @ObservationIgnored var onDismissSelectionOverlay: (() -> Void)?

    @ObservationIgnored private let preferences: Preferences
    @ObservationIgnored private var isCapturing = false
    @ObservationIgnored private var shortcutsRegistered = false
    @ObservationIgnored private var toastTimer: Timer?
    @ObservationIgnored private var captureTask: Task<Void, Never>?
    @ObservationIgnored private var hotkeyInterceptor: ShotSystemHotkeyInterceptor?
    @ObservationIgnored private var interceptPreferenceTask: Task<Void, Never>?
    @ObservationIgnored private var lastHotkeyTriggerTime: CFAbsoluteTime = 0

    init(preferences: Preferences) {
        self.preferences = preferences
        self.hasScreenCapturePermission = ShotCaptureEngine.hasPermission()
        self.hasAccessibilityPermission = ShotSystemHotkeyInterceptor.hasAccessibilityPermission()
    }

    isolated deinit {
        captureTask?.cancel()
        interceptPreferenceTask?.cancel()
        toastTimer?.invalidate()
        hotkeyInterceptor?.stop()
        hotkeyInterceptor = nil
        unregisterShortcuts()
    }

    func start() {
        guard !shortcutsRegistered else { return }
        shortcutsRegistered = true

        KeyboardShortcuts.onKeyUp(for: .shotCaptureArea) { [weak self] in
            self?.triggerCaptureFromHotkey()
        }
        KeyboardShortcuts.onKeyUp(for: .shotRepeatLast) { [weak self] in
            self?.repeatLastCapture()
        }

        let initialInterceptEnabled = preferences.shotInterceptSystemShortcuts
        syncSystemHotkeyInterception(granted: hasAccessibilityPermission)
        interceptPreferenceTask?.cancel()
        interceptPreferenceTask = Task { [weak self] in
            guard let self else { return }
            var lastInterceptEnabled = initialInterceptEnabled
            for await enabled in Observations({ self.preferences.shotInterceptSystemShortcuts }) {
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

    func refreshPermissionStatus() {
        let granted = ShotCaptureEngine.hasPermission()
        if hasScreenCapturePermission != granted {
            hasScreenCapturePermission = granted
        }
    }

    @discardableResult
    func requestScreenCapturePermission() -> Bool {
        let granted = ShotCaptureEngine.requestPermission()
        hasScreenCapturePermission = granted
        if !granted {
            ShotCaptureEngine.openScreenRecordingSettings()
        }
        return granted
    }

    func refreshAccessibilityStatus() {
        syncSystemHotkeyInterception(granted: ShotSystemHotkeyInterceptor.hasAccessibilityPermission())
    }

    @discardableResult
    func requestAccessibilityPermission() -> Bool {
        let granted = ShotSystemHotkeyInterceptor.requestAccessibilityPermission()
        if !granted {
            ShotSystemHotkeyInterceptor.openAccessibilitySettings()
        }
        syncSystemHotkeyInterception(granted: granted)
        return granted
    }

    private func syncSystemHotkeyInterception(granted: Bool? = nil) {
        if let granted {
            if hasAccessibilityPermission != granted {
                hasAccessibilityPermission = granted
            }
        } else if preferences.shotInterceptSystemShortcuts {
            let trusted = ShotSystemHotkeyInterceptor.hasAccessibilityPermission()
            if hasAccessibilityPermission != trusted {
                hasAccessibilityPermission = trusted
            }
        }

        guard preferences.shotInterceptSystemShortcuts, hasAccessibilityPermission else {
            hotkeyInterceptor?.stop()
            hotkeyInterceptor = nil
            if isInterceptingSystemShortcuts {
                isInterceptingSystemShortcuts = false
            }
            return
        }

        let interceptor = hotkeyInterceptor ?? ShotSystemHotkeyInterceptor { [weak self] in
            self?.triggerCaptureFromHotkey()
        }
        hotkeyInterceptor = interceptor
        let active = interceptor.start(verifiedTrusted: true)
        if !active {
            hotkeyInterceptor = nil
        }
        if isInterceptingSystemShortcuts != active {
            isInterceptingSystemShortcuts = active
        }
    }

    func defaultSaveDirectory() -> URL {
        let custom = preferences.shotSaveDirectoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            return URL(filePath: custom, directoryHint: .isDirectory)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Desktop", directoryHint: .isDirectory)
    }

    func updateSaveDirectory(_ url: URL) {
        preferences.shotSaveDirectoryPath = url.path(percentEncoded: false)
    }

    var defaultIncludeWindowShadow: Bool {
        preferences.shotIncludeWindowShadow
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
        if preferences.shotBeautifyPreset != config.preset {
            preferences.shotBeautifyPreset = config.preset
        }
        let clampedPadding = min(max(config.padding, 0), 120)
        if preferences.shotBeautifyPadding != clampedPadding {
            preferences.shotBeautifyPadding = clampedPadding
        }
        let clampedRadius = min(max(config.cornerRadius, 0), 32)
        if preferences.shotBeautifyCornerRadius != clampedRadius {
            preferences.shotBeautifyCornerRadius = clampedRadius
        }
        let clampedShadow = min(max(config.shadowRadius, 0), 48)
        if preferences.shotBeautifyShadowRadius != clampedShadow {
            preferences.shotBeautifyShadowRadius = clampedShadow
        }
    }

    /// Captures both shadowed and shadowless desktop-independent window images in one query without exposing `ShotCaptureEngine` to UI.
    func fetchWindowCapturePair(
        windowID: CGWindowID
    ) async -> (withShadow: CGImage?, withoutShadow: CGImage?) {
        (try? await ShotCaptureEngine.captureWindowPair(windowID: windowID)) ?? (nil, nil)
    }

    // MARK: - Capture Entry Points

    private func triggerCaptureFromHotkey() {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastHotkeyTriggerTime >= Self.hotkeyDebounceInterval else { return }
        lastHotkeyTriggerTime = now
        startCapture()
    }

    func startCapture() {
        if isCapturing {
            cancelCapture()
            return
        }

        guard ensureScreenCapturePermission() else { return }

        isCapturing = true
        let excludeOwn = preferences.shotExcludeSoftLiveWindows
        captureTask?.cancel()
        captureTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.captureTask = nil
                }
            }
            do {
                let snapshots = try await ShotCaptureEngine.captureAllDisplays(excludeOwnWindows: excludeOwn)
                guard !Task.isCancelled, self.isCapturing else { return }
                self.onPresentSelectionOverlay?(snapshots)
            } catch {
                guard !Task.isCancelled else { return }
                self.isCapturing = false
                self.refreshPermissionStatus()
                let message = (error as? ShotCaptureError)?.localizedMessage
                    ?? L10n.tr("无法启动截图，请检查屏幕录制权限", "Unable to start capture. Check Screen Recording permission.")
                self.showToast(ShotToastMessage(symbolName: "exclamationmark.triangle", title: message))
            }
        }
    }

    func repeatLastCapture() {
        if isCapturing {
            endCaptureSession()
        }

        guard let selection = lastSelection else {
            showToast(
                ShotToastMessage(
                    symbolName: "rectangle.dashed",
                    title: L10n.tr("尚无上次选区", "No Previous Selection"),
                    subtitle: L10n.tr("先框选截图一次即可复用区域", "Capture a region once to repeat it")
                )
            )
            return
        }

        guard ensureScreenCapturePermission() else { return }

        let excludeOwn = preferences.shotExcludeSoftLiveWindows
        captureTask?.cancel()
        captureTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.captureTask = nil
                }
            }
            do {
                let result = try await ShotCaptureEngine.captureRegion(
                    selection: selection,
                    excludeOwnWindows: excludeOwn
                )
                guard !Task.isCancelled else { return }
                let doc = ShotDocument(
                    baseImage: result.image,
                    scaleFactor: result.scaleFactor,
                    beautify: self.makeDefaultBeautifyConfig()
                )
                self.deliverDocument(doc, immediateAction: .followPreference)
            } catch {
                guard !Task.isCancelled else { return }
                self.showToast(
                    ShotToastMessage(
                        symbolName: "exclamationmark.triangle",
                        title: L10n.tr("复用选区截图失败", "Repeat Capture Failed")
                    )
                )
            }
        }
    }

    func cancelCapture() {
        endCaptureSession()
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

        let doc = ShotDocument(
            baseImage: image,
            scaleFactor: scaleFactor,
            annotations: annotations,
            beautify: beautify
        )
        deliverDocument(doc, immediateAction: immediateAction)
    }

    func copyColorSample(_ color: ShotColor, asRGB: Bool) {
        endCaptureSession()

        let text = asRGB ? color.rgbString : color.hexString
        ShotRenderer.copyTextToPasteboard(text)
        showToast(
            ShotToastMessage(
                symbolName: "eyedropper",
                title: L10n.tr("已复制色值 \(text)", "Copied \(text)"),
                subtitle: asRGB ? color.hexString : color.rgbString,
                swatchColor: color
            )
        )
    }

    // MARK: - Document Actions

    func copyDocument(_ document: ShotDocument) {
        let image = document.renderedCGImage()
        ShotRenderer.copyToPasteboard(image, scaleFactor: document.scaleFactor)
        showToast(
            ShotToastMessage(
                symbolName: "doc.on.doc",
                title: L10n.tr("已复制到剪贴板", "Copied to Clipboard")
            )
        )
    }

    @discardableResult
    func saveDocument(_ document: ShotDocument) -> URL? {
        let image = document.renderedCGImage()
        let directory = defaultSaveDirectory()
        do {
            let url = try ShotRenderer.writeImage(
                image,
                format: preferences.shotImageFormat,
                scaleFactor: document.scaleFactor,
                to: directory,
                date: document.createdAt
            )
            document.savedURL = url
            showToast(
                ShotToastMessage(
                    symbolName: "checkmark.circle",
                    title: L10n.tr("已保存截图", "Screenshot Saved"),
                    subtitle: url.lastPathComponent
                )
            )
            return url
        } catch {
            showToast(
                ShotToastMessage(
                    symbolName: "exclamationmark.triangle",
                    title: L10n.tr("保存失败", "Save Failed"),
                    subtitle: error.localizedDescription
                )
            )
            return nil
        }
    }

    /// Copies recognized or drag-selected Live Text to the pasteboard and displays a compact confirmation toast.
    func copyRecognizedText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showToast(
                ShotToastMessage(
                    symbolName: "text.viewfinder",
                    title: L10n.tr("未识别到文字", "No Text Recognized")
                )
            )
            return
        }
        ShotRenderer.copyTextToPasteboard(trimmed)
        let singleLinePreview = trimmed.replacingOccurrences(of: "\n", with: " ")
        let snippet = singleLinePreview.count > 36
            ? String(singleLinePreview.prefix(36)) + "…"
            : singleLinePreview
        showToast(
            ShotToastMessage(
                symbolName: "text.viewfinder",
                title: L10n.tr("已复制 \(trimmed.count) 字", "Copied \(trimmed.count) chars"),
                subtitle: snippet
            )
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

    func dismissQuickAccess(id: UUID) {
        recentDocuments.removeAll { $0.id == id }
    }

    func dismissAllQuickAccess() {
        recentDocuments.removeAll()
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

    private func showToast(_ message: ShotToastMessage, duration: TimeInterval = 2.0) {
        toastTimer?.invalidate()
        activeToast = message
        toastTimer = Timer.onMain(after: duration) { [weak self] in
            guard let self, self.activeToast?.id == message.id else { return }
            self.activeToast = nil
            self.toastTimer = nil
        }
    }

    // MARK: - Helpers

    private func ensureScreenCapturePermission() -> Bool {
        refreshPermissionStatus()
        if hasScreenCapturePermission {
            return true
        }
        let granted = ShotCaptureEngine.requestPermission()
        hasScreenCapturePermission = granted
        if !granted {
            showToast(
                ShotToastMessage(
                    symbolName: "lock.shield",
                    title: L10n.tr("需要「屏幕录制」权限", "Screen Recording Permission Needed"),
                    subtitle: L10n.tr("请在系统设置授权后重试", "Enable SoftLive in Privacy & Security, then retry")
                )
            )
        }
        return granted
    }

    private func endCaptureSession() {
        captureTask?.cancel()
        captureTask = nil
        isCapturing = false
        onDismissSelectionOverlay?()
    }

    private func insertRecentDocument(_ document: ShotDocument) {
        recentDocuments.removeAll { $0.id == document.id }
        recentDocuments.insert(document, at: 0)
        if recentDocuments.count > Self.maxRecentDocuments {
            recentDocuments.removeLast(recentDocuments.count - Self.maxRecentDocuments)
        }
    }

    private func deliverDocument(_ document: ShotDocument, immediateAction: ShotImmediateAction) {
        switch immediateAction {
        case .copy:
            copyDocument(document)
            return
        case .save:
            _ = saveDocument(document)
            return
        case .pin:
            pinDocument(document)
            return
        case .followPreference:
            break
        }

        switch preferences.shotAfterCaptureAction {
        case .overlay:
            insertRecentDocument(document)
        case .copyOnly:
            copyDocument(document)
        case .saveOnly:
            _ = saveDocument(document)
        case .copyAndSave:
            copyDocument(document)
            _ = saveDocument(document)
        }
    }
}
