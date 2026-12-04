import AppKit
import KeyboardShortcuts
import SwiftUI

/// Control Center `Shot` tab: quick capture/record triggers, shortcut presets & recorders,
/// capture, recording & beautify defaults, and permission status.
struct ShotPaneView: View {
    let shot: ShotController
    let preferences: Preferences

    @State private var activePreset: ShotShortcutPreset? = ShotShortcuts.currentPreset()

    var body: some View {
        VStack(alignment: .leading, spacing: ControlCenterForm.groupSpacing) {
            ControlCenterForm.group(title: L10n.tr("快速捕获", "Quick Capture")) {
                let recordingState = shot.recordingState
                let scrollState = shot.scrollState
                let canStartScreenshot = !recordingState.isActiveSession && !scrollState.isActiveSession
                let recordAction = recordQuickAction(for: recordingState, isBlockedByScroll: scrollState.isActiveSession)
                let scrollAction = scrollQuickAction(for: scrollState, isBlockedByRecording: recordingState.isActiveSession)
                let gridColumns = [
                    GridItem(.flexible(), spacing: 8),
                    GridItem(.flexible(), spacing: 8),
                ]

                LazyVGrid(columns: gridColumns, spacing: 8) {
                    quickActionCard(
                        symbol: "viewfinder",
                        title: L10n.tr("区域 / 窗口截图", "Area / Window"),
                        isEnabled: canStartScreenshot
                    ) {
                        shot.startCapture()
                    }

                    quickActionCard(
                        symbol: scrollAction.symbol,
                        title: scrollAction.title,
                        isEnabled: scrollAction.isEnabled,
                        action: scrollAction.action
                    )

                    quickActionCard(
                        symbol: recordAction.symbol,
                        title: recordAction.title,
                        isEnabled: recordAction.isEnabled,
                        action: recordAction.action
                    )

                    quickActionCard(
                        symbol: "arrow.counterclockwise",
                        title: L10n.tr("复用上次选区", "Repeat Last"),
                        isEnabled: canStartScreenshot && shot.lastSelection != nil
                    ) {
                        shot.repeatLastCapture()
                    }
                }
                .padding(12)
            }

            ControlCenterForm.group(
                title: L10n.tr("全局快捷键", "Global Shortcuts"),
                trailing: {
                    Button(L10n.tr("恢复默认", "Reset Defaults")) {
                        ShotShortcuts.resetToDefaults()
                        activePreset = ShotShortcuts.currentPreset()
                    }
                    .buttonStyle(FrostTextButtonStyle(size: .regular))
                }
            ) {
                ControlCenterForm.menuPickerRow(
                    L10n.tr("快捷键方案", "Shortcut Preset"),
                    options: ShotShortcutPreset.allCases.map(Optional.some),
                    selection: presetBinding,
                    label: Self.presetTriggerLabel,
                    menuLabel: Self.presetMenuLabel
                )

                if activePreset == .replaceSystem && !shot.isInterceptingSystemShortcuts {
                    ControlCenterForm.rowDivider

                    HStack(spacing: 10) {
                        HStack(spacing: 6) {
                            Image(systemName: "info.circle")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(SoftLiveTheme.accent)
                            Text(
                                L10n.tr(
                                    "请先开启下方系统拦截，或在系统设置中取消原 ⌘⇧4/5",
                                    "Enable interception below or uncheck macOS ⌘⇧4/5"
                                )
                            )
                            .font(.system(size: 11.5, weight: .regular))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        }

                        Spacer(minLength: 8)

                        ControlCenterForm.actionButton(L10n.tr("系统设置…", "System Settings…")) {
                            ShotShortcuts.openSystemScreenshotShortcutsSettings()
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 42)
                }

                ControlCenterForm.rowDivider

                shortcutRecorderRow(
                    L10n.tr("区域 / 窗口截图", "Area / Window Capture"),
                    name: .shotCaptureArea
                )

                ControlCenterForm.rowDivider

                shortcutRecorderRow(
                    L10n.tr("屏幕录制", "Screen Recording"),
                    name: .shotRecordScreen
                )

                ControlCenterForm.rowDivider

                shortcutRecorderRow(
                    L10n.tr("滚动长截图", "Scrolling Capture"),
                    name: .shotScrollCapture
                )

                ControlCenterForm.rowDivider

                shortcutRecorderRow(
                    L10n.tr("复用上次选区", "Repeat Last Selection"),
                    name: .shotRepeatLast
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.toggleRow(
                    L10n.tr("运行期间拦截系统截屏 (⌘⇧3/4/5)", "Intercept System Screenshots (⌘⇧3/4/5)"),
                    isOn: ControlCenterForm.binding(preferences, \.shotInterceptSystemShortcuts)
                )
            }

            ControlCenterForm.group(title: L10n.tr("采集与输出", "Capture & Output")) {
                ControlCenterForm.menuPickerRow(
                    L10n.tr("完成后默认动作", "After Capture"),
                    options: ShotAfterCaptureAction.allCases,
                    selection: ControlCenterForm.binding(preferences, \.shotAfterCaptureAction),
                    label: { $0.displayName }
                )

                ControlCenterForm.rowDivider

                segmentedRow(L10n.tr("图片格式", "Image Format"), keyPath: \.shotImageFormat, label: \.displayName)

                ControlCenterForm.rowDivider

                ControlCenterForm.toggleRow(
                    L10n.tr("窗口截图保留阴影", "Include Window Shadow"),
                    isOn: ControlCenterForm.binding(preferences, \.shotIncludeWindowShadow)
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.toggleRow(
                    L10n.tr("采集时隐藏 SoftLive 悬浮窗", "Hide SoftLive Overlays"),
                    isOn: ControlCenterForm.binding(preferences, \.shotExcludeSoftLiveWindows)
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.row(L10n.tr("默认保存目录", "Save Folder")) {
                    HStack(spacing: 8) {
                        Text(displaySavePath)
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 190, alignment: .trailing)

                        ControlCenterForm.actionButton(L10n.tr("选择…", "Choose…")) {
                            chooseSaveFolder()
                        }
                    }
                }
            }

            ControlCenterForm.group(title: L10n.tr("录屏与导出", "Recording & Export")) {
                segmentedRow(L10n.tr("默认格式", "Default Format"), keyPath: \.shotRecordFormat, label: \.displayName)

                ControlCenterForm.rowDivider

                segmentedRow(L10n.tr("视频编码", "Video Codec"), keyPath: \.shotRecordCodec, label: \.displayName)

                ControlCenterForm.rowDivider

                segmentedRow(L10n.tr("录制帧率", "Frame Rate"), keyPath: \.shotRecordFPS, label: \.displayName)

                ControlCenterForm.rowDivider

                ControlCenterForm.menuPickerRow(
                    L10n.tr("GIF 帧率", "GIF Frame Rate"),
                    options: ShotGIFFPS.allCases,
                    selection: ControlCenterForm.binding(preferences, \.shotRecordGIFFPS),
                    label: { $0.displayName }
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.menuPickerRow(
                    L10n.tr("GIF 分辨率", "GIF Size"),
                    options: ShotGIFScale.allCases,
                    selection: ControlCenterForm.binding(preferences, \.shotRecordGIFScale),
                    label: { $0.displayName }
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.toggleRow(
                    L10n.tr("默认录制系统声音", "Record System Audio"),
                    isOn: ControlCenterForm.binding(preferences, \.shotRecordSystemAudio)
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.toggleRow(
                    L10n.tr("默认录制麦克风", "Record Microphone"),
                    isOn: microphoneToggleBinding
                )
            }

            ControlCenterForm.group(title: L10n.tr("美化套壳", "Beautify")) {
                ControlCenterForm.toggleRow(
                    L10n.tr("默认开启美化套壳", "Enable Beautify by Default"),
                    isOn: ControlCenterForm.binding(preferences, \.shotDefaultBeautify)
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.menuPickerRow(
                    L10n.tr("默认套壳背景", "Default Backdrop"),
                    options: ShotBackdropPreset.allCases,
                    selection: ControlCenterForm.binding(preferences, \.shotBeautifyPreset),
                    label: { $0.displayName }
                )
                .disabled(!preferences.shotDefaultBeautify)
                .opacity(preferences.shotDefaultBeautify ? 1 : 0.48)
            }

            ControlCenterForm.group(title: L10n.tr("权限", "Permissions")) {
                permissionRow(
                    title: L10n.tr("屏幕录制", "Screen Recording"),
                    dotColor: shot.hasScreenCapturePermission ? .green : SoftLiveTheme.warning,
                    statusText: shot.hasScreenCapturePermission
                        ? L10n.tr("已授权", "Granted")
                        : L10n.tr("未授权", "Not Granted"),
                    isWarning: !shot.hasScreenCapturePermission,
                    showGrant: !shot.hasScreenCapturePermission,
                    isGrantProminent: true,
                    showRefresh: !shot.hasScreenCapturePermission,
                    onGrant: { _ = shot.requestScreenCapturePermission() },
                    onRefresh: { shot.refreshPermissionStatus() }
                )

                ControlCenterForm.rowDivider

                microphonePermissionRow

                ControlCenterForm.rowDivider

                accessibilityPermissionRow
            }
        }
        .onAppear {
            shot.refreshPermissionStatus()
            _ = shot.checkMicrophonePermission()
            shot.refreshAccessibilityStatus()
            activePreset = ShotShortcuts.currentPreset()
        }
    }

    private var presetBinding: Binding<ShotShortcutPreset?> {
        Binding(
            get: { activePreset },
            set: { preset in
                guard let preset else { return }
                ShotShortcuts.apply(preset)
                activePreset = ShotShortcuts.currentPreset()
            }
        )
    }

    private var microphoneToggleBinding: Binding<Bool> {
        Binding(
            get: { preferences.shotRecordMicrophone },
            set: { enabled in
                guard enabled else {
                    preferences.shotRecordMicrophone = false
                    return
                }
                if shot.checkMicrophonePermission() {
                    preferences.shotRecordMicrophone = true
                    return
                }
                Task {
                    let granted = await shot.requestMicrophonePermission()
                    preferences.shotRecordMicrophone = granted
                }
            }
        )
    }

    private static func presetTriggerLabel(_ preset: ShotShortcutPreset?) -> String {
        preset?.displayName ?? L10n.tr("自定义", "Custom")
    }

    private static func presetMenuLabel(_ preset: ShotShortcutPreset?) -> String {
        guard let preset else {
            return L10n.tr("自定义", "Custom")
        }
        return "\(preset.displayName) (\(preset.summary))"
    }

    private var microphonePermissionRow: some View {
        let wantsMic = preferences.shotRecordMicrophone
        let granted = shot.hasMicrophonePermission
        return permissionRow(
            title: L10n.tr("麦克风", "Microphone"),
            dotColor: granted ? .green : (wantsMic ? SoftLiveTheme.warning : Color.secondary.opacity(0.45)),
            statusText: granted ? L10n.tr("已授权", "Granted") : L10n.tr("未授权", "Not Granted"),
            isWarning: wantsMic && !granted,
            showGrant: !granted,
            isGrantProminent: wantsMic,
            showRefresh: !granted,
            onGrant: {
                Task { _ = await shot.requestMicrophonePermission() }
            },
            onRefresh: { _ = shot.checkMicrophonePermission() }
        )
    }

    private var accessibilityPermissionRow: some View {
        let intercepting = preferences.shotInterceptSystemShortcuts
        let needsAccessibility = intercepting || preferences.shotRecordKeystrokes
        let granted = shot.hasAccessibilityPermission
        let tapActive = shot.isInterceptingSystemShortcuts

        let dotColor: Color
        let statusText: String
        let isWarning: Bool
        let showRefresh: Bool

        if granted {
            if intercepting && tapActive {
                dotColor = .green
                statusText = L10n.tr("已授权 · 拦截中", "Granted · Active")
                isWarning = false
                showRefresh = false
            } else if intercepting {
                dotColor = SoftLiveTheme.warning
                statusText = L10n.tr("已授权 · 监听未激活", "Granted · Tap Inactive")
                isWarning = true
                showRefresh = true
            } else {
                dotColor = .green
                statusText = L10n.tr("已授权", "Granted")
                isWarning = false
                showRefresh = false
            }
        } else {
            dotColor = needsAccessibility ? SoftLiveTheme.warning : Color.secondary.opacity(0.45)
            statusText = L10n.tr("未授权", "Not Granted")
            isWarning = needsAccessibility
            showRefresh = true
        }

        return permissionRow(
            title: L10n.tr("辅助功能（局部 / 拦截 / 按键）", "Accessibility (Elements / Hotkeys)"),
            dotColor: dotColor,
            statusText: statusText,
            isWarning: isWarning,
            showGrant: !granted,
            isGrantProminent: needsAccessibility,
            showRefresh: showRefresh,
            onGrant: { _ = shot.requestAccessibilityPermission() },
            onRefresh: { shot.refreshAccessibilityStatus() }
        )
    }

    private var displaySavePath: String {
        PathUtilities.abbreviatedPath(shot.defaultSaveDirectory())
    }

    private func chooseSaveFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = shot.defaultSaveDirectory()
        panel.prompt = L10n.tr("选择", "Choose")
        if panel.runModal() == .OK, let url = panel.url {
            shot.updateSaveDirectory(url)
        }
    }

    // MARK: - Shot-Specific Controls

    private func recordQuickAction(
        for state: ShotRecordingState,
        isBlockedByScroll: Bool
    ) -> (symbol: String, title: String, isEnabled: Bool, action: () -> Void) {
        switch state {
        case .idle:
            ("record.circle", L10n.tr("屏幕录制", "Record Screen"), !isBlockedByScroll, { shot.startRecordingPreparation() })
        case .preparing:
            ("xmark.circle", L10n.tr("取消准备", "Cancel Prep"), !isBlockedByScroll, { shot.cancelRecordingPreparation() })
        case .recording, .paused:
            ("stop.circle", L10n.tr("停止录制", "Stop Recording"), true, { shot.stopRecording() })
        case .finalizing:
            ("record.circle", L10n.tr("正在处理…", "Finalizing…"), false, {})
        }
    }

    private func scrollQuickAction(
        for state: ShotScrollState,
        isBlockedByRecording: Bool
    ) -> (symbol: String, title: String, isEnabled: Bool, action: () -> Void) {
        switch state {
        case .idle:
            ("rectangle.expand.vertical", L10n.tr("滚动长截图", "Scrolling Capture"), !isBlockedByRecording, { shot.startScrollCapture() })
        case .selecting:
            ("xmark.circle", L10n.tr("取消长截图", "Cancel Scroll"), !isBlockedByRecording, { shot.cancelScrollCapture() })
        case .capturing:
            ("checkmark.circle", L10n.tr("完成长截图", "Finish Scroll"), true, { shot.finishScrollCapture() })
        case .finalizing:
            ("rectangle.expand.vertical", L10n.tr("正在合成…", "Compositing…"), false, {})
        }
    }

    private func quickActionCard(
        symbol: String,
        title: String,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                ShotSymbolIcon(symbol, baseSize: 13.5, weight: .semibold)
                    .foregroundStyle(SoftLiveTheme.accent)
                    .frame(width: 18, alignment: .center)

                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(FrostQuickActionButtonStyle())
        .disabled(!isEnabled)
    }

    private func segmentedRow<Option: CaseIterable & Hashable>(
        _ title: String,
        keyPath: ReferenceWritableKeyPath<Preferences, Option>,
        label: @escaping (Option) -> String
    ) -> some View {
        ControlCenterForm.row(title) {
            ControlCenterForm.segmentedPicker(
                options: Array(Option.allCases),
                selection: ControlCenterForm.binding(preferences, keyPath),
                label: label
            )
        }
    }

    private func shortcutRecorderRow(_ title: String, name: KeyboardShortcuts.Name) -> some View {
        ControlCenterForm.row(title) {
            KeyboardShortcuts.Recorder(for: name) { _ in
                activePreset = ShotShortcuts.currentPreset()
            }
            .frame(width: ControlCenterForm.controlMinWidth, alignment: .trailing)
        }
    }

    private func permissionRow(
        title: String,
        dotColor: Color,
        statusText: String,
        isWarning: Bool,
        showGrant: Bool,
        isGrantProminent: Bool,
        showRefresh: Bool,
        onGrant: @escaping () -> Void,
        onRefresh: @escaping () -> Void
    ) -> some View {
        ControlCenterForm.row(title) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                    Text(statusText)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isWarning ? SoftLiveTheme.warning : Color.secondary)
                        .lineLimit(1)
                }
                .fixedSize()

                if showGrant {
                    ControlCenterForm.actionButton(
                        L10n.tr("前往授权", "Grant"),
                        role: isGrantProminent ? .prominent : .secondary,
                        action: onGrant
                    )
                }

                if showRefresh {
                    ControlCenterForm.actionButton(
                        L10n.tr("刷新", "Refresh"),
                        role: .secondary,
                        action: onRefresh
                    )
                }
            }
        }
    }
}
