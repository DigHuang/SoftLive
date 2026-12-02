import AppKit
import KeyboardShortcuts
import SwiftUI

/// Control Center `Shot` tab: quick capture triggers, shortcut presets & recorders, output & beautify defaults, and permission status.
struct ShotPaneView: View {
    let shot: ShotController
    let preferences: Preferences

    @State private var hoveredQuickAction: String?
    @State private var activePreset: ShotShortcutPreset? = ShotShortcuts.currentPreset()

    var body: some View {
        VStack(alignment: .leading, spacing: ControlCenterForm.groupSpacing) {
            ControlCenterForm.group(title: L10n.tr("快速截图", "Quick Capture")) {
                HStack(spacing: 10) {
                    quickActionCard(
                        id: "area",
                        symbol: "viewfinder",
                        title: L10n.tr("区域 / 窗口截图", "Area / Window"),
                        isEnabled: true
                    ) {
                        shot.startCapture()
                    }

                    quickActionCard(
                        id: "repeat",
                        symbol: "arrow.counterclockwise",
                        title: L10n.tr("复用上次选区", "Repeat Last"),
                        isEnabled: shot.lastSelection != nil
                    ) {
                        shot.repeatLastCapture()
                    }
                }
                .padding(12)
            }

            ControlCenterForm.group(
                title: L10n.tr("全局快捷键", "Global Shortcuts"),
                trailing: {
                    Button {
                        ShotShortcuts.resetToDefaults()
                        activePreset = ShotShortcuts.currentPreset()
                    } label: {
                        Text(L10n.tr("恢复默认", "Reset Defaults"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(SoftLiveTheme.accent)
                    }
                    .buttonStyle(.plain)
                }
            ) {
                ControlCenterForm.menuPickerRow(
                    L10n.tr("快捷键方案", "Shortcut Preset"),
                    options: ShotShortcutPreset.allCases.map(Optional.some),
                    selection: presetBinding,
                    label: Self.presetLabel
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
                                    "请先开启下方系统拦截，或在系统设置中取消原 ⌘⇧4",
                                    "Enable interception below or uncheck macOS ⌘⇧4"
                                )
                            )
                            .font(.system(size: 11.5, weight: .regular))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        }

                        Spacer(minLength: 8)

                        Button(L10n.tr("系统设置…", "System Settings…")) {
                            ShotShortcuts.openSystemScreenshotShortcutsSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 38)
                }

                ControlCenterForm.rowDivider

                shortcutRecorderRow(
                    L10n.tr("区域 / 窗口截图", "Area / Window Capture"),
                    name: .shotCaptureArea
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

            ControlCenterForm.group(title: L10n.tr("截图与输出", "Capture & Output")) {
                ControlCenterForm.menuPickerRow(
                    L10n.tr("截后默认动作", "After Capture"),
                    options: ShotAfterCaptureAction.allCases,
                    selection: ControlCenterForm.binding(preferences, \.shotAfterCaptureAction),
                    label: { $0.displayName }
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.row(L10n.tr("图片格式", "Image Format")) {
                    ControlCenterForm.segmentedPicker(
                        options: ShotImageFormat.allCases,
                        selection: ControlCenterForm.binding(preferences, \.shotImageFormat),
                        label: { $0.displayName }
                    )
                }

                ControlCenterForm.rowDivider

                ControlCenterForm.toggleRow(
                    L10n.tr("窗口截图保留阴影", "Include Window Shadow"),
                    isOn: ControlCenterForm.binding(preferences, \.shotIncludeWindowShadow)
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.toggleRow(
                    L10n.tr("截图时隐藏 SoftLive 悬浮窗", "Hide SoftLive Overlays"),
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

                        Button(L10n.tr("选择…", "Choose…")) {
                            chooseSaveFolder()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                    }
                }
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
                .allowsHitTesting(preferences.shotDefaultBeautify)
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

                accessibilityPermissionRow
            }
        }
        .onAppear {
            shot.refreshPermissionStatus()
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

    private static func presetLabel(_ preset: ShotShortcutPreset?) -> String {
        guard let preset else {
            return L10n.tr("自定义", "Custom")
        }
        return "\(preset.displayName) (\(preset.summary))"
    }

    private var accessibilityPermissionRow: some View {
        let intercepting = preferences.shotInterceptSystemShortcuts
        let granted = shot.hasAccessibilityPermission
        let tapActive = shot.isInterceptingSystemShortcuts

        let dotColor: Color
        let statusText: String
        let isWarning: Bool
        let showRefresh: Bool

        if intercepting {
            if granted && tapActive {
                dotColor = .green
                statusText = L10n.tr("已授权 · 拦截中", "Granted · Active")
                isWarning = false
                showRefresh = false
            } else if granted {
                dotColor = SoftLiveTheme.warning
                statusText = L10n.tr("已授权 · 监听未激活", "Granted · Tap Inactive")
                isWarning = true
                showRefresh = true
            } else {
                dotColor = SoftLiveTheme.warning
                statusText = L10n.tr("未授权", "Not Granted")
                isWarning = true
                showRefresh = true
            }
        } else if granted {
            dotColor = .green
            statusText = L10n.tr("已授权", "Granted")
            isWarning = false
            showRefresh = false
        } else {
            dotColor = Color.secondary.opacity(0.45)
            statusText = L10n.tr("未授权", "Not Granted")
            isWarning = false
            showRefresh = true
        }

        return permissionRow(
            title: L10n.tr("辅助功能（系统截屏拦截）", "Accessibility (Interception)"),
            dotColor: dotColor,
            statusText: statusText,
            isWarning: isWarning,
            showGrant: !granted,
            isGrantProminent: intercepting,
            showRefresh: showRefresh,
            onGrant: { _ = shot.requestAccessibilityPermission() },
            onRefresh: { shot.refreshAccessibilityStatus() }
        )
    }

    private var displaySavePath: String {
        Self.abbreviatedPath(
            shot.defaultSaveDirectory().path(percentEncoded: false),
            homePath: FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false)
        )
    }

    nonisolated static func abbreviatedPath(_ path: String, homePath: String) -> String {
        let cleanPath = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        let cleanHome = homePath.hasSuffix("/") && homePath.count > 1 ? String(homePath.dropLast()) : homePath
        if cleanPath == cleanHome {
            return "~"
        }
        if cleanPath.hasPrefix(cleanHome + "/") {
            return "~" + cleanPath.dropFirst(cleanHome.count)
        }
        return cleanPath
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

    private func quickActionCard(
        id: String,
        symbol: String,
        title: String,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let isHovered = hoveredQuickAction == id && isEnabled
        return HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(isEnabled ? SoftLiveTheme.accent : Color.secondary.opacity(0.45))
                .frame(width: 18, alignment: .center)

            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(isEnabled ? Color.primary : Color.secondary.opacity(0.55))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 36)
        .padding(.horizontal, 10)
        .background {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isHovered ? SoftLiveTheme.selectionFill : SoftLiveTheme.insetWell)
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(isHovered ? SoftLiveTheme.accent.opacity(0.45) : SoftLiveTheme.hairline, lineWidth: 0.5)
                }
        }
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .onHover { hovering in
            if hovering {
                hoveredQuickAction = id
            } else if hoveredQuickAction == id {
                hoveredQuickAction = nil
            }
        }
        .onTapGesture {
            if isEnabled { action() }
        }
    }

    private func shortcutRecorderRow(_ title: String, name: KeyboardShortcuts.Name) -> some View {
        ControlCenterForm.row(title) {
            KeyboardShortcuts.Recorder(for: name) { _ in
                activePreset = ShotShortcuts.currentPreset()
            }
            .frame(width: 138, height: 24, alignment: .trailing)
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
                    if isGrantProminent {
                        Button(L10n.tr("前往授权", "Grant"), action: onGrant)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .fixedSize()
                    } else {
                        Button(L10n.tr("前往授权", "Grant"), action: onGrant)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize()
                    }
                }

                if showRefresh {
                    Button(L10n.tr("刷新", "Refresh"), action: onRefresh)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                }
            }
        }
    }
}
