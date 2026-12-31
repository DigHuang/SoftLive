import AppKit
import SwiftUI

/// Control Center `Virtual Display` (`虚拟屏`) top-level tab:
/// live parallel multi-window virtual display list with per-display preview/hide/recenter controls,
/// monitoring & default window preferences, and read-only Screen Recording permission status.
struct VirtualDisplayPaneView: View {
    let monitor: VirtualDisplayMonitor
    let preferences: Preferences

    var body: some View {
        let monitoringEnabled = preferences.enablesVirtualDisplayMonitor

        VStack(alignment: .leading, spacing: ControlCenterForm.groupSpacing) {
            onlineDisplaysGroup(monitoringEnabled: monitoringEnabled)

            ControlCenterForm.group(title: L10n.tr("监控与预览窗口", "Monitoring & Preview Window")) {
                ControlCenterForm.toggleRow(
                    L10n.tr("启用虚拟屏状态栏监测", "Detect Virtual Displays"),
                    isOn: ControlCenterForm.binding(preferences, \.enablesVirtualDisplayMonitor)
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.toggleRow(
                    L10n.tr("预览窗始终置顶", "Always Keep Preview on Top"),
                    isOn: ControlCenterForm.binding(preferences, \.virtualDisplayAlwaysOnTop)
                )
                .disabled(!monitoringEnabled)
                .opacity(monitoringEnabled ? 1 : 0.48)

                ControlCenterForm.rowDivider

                ControlCenterForm.menuPickerRow(
                    L10n.tr("默认窗口尺寸", "Default Window Size"),
                    options: VirtualDisplayPreviewPreset.allCases,
                    selection: ControlCenterForm.binding(preferences, \.virtualDisplayPreviewPreset),
                    label: { $0.displayName }
                )
                .disabled(!monitoringEnabled)
                .opacity(monitoringEnabled ? 1 : 0.48)

                ControlCenterForm.rowDivider

                ControlCenterForm.menuPickerRow(
                    L10n.tr("默认透明度", "Default Opacity"),
                    options: VirtualDisplayPreviewLayout.opacityOptions,
                    selection: opacityPercentBinding,
                    label: { "\($0)%" }
                )
                .disabled(!monitoringEnabled)
                .opacity(monitoringEnabled ? 1 : 0.48)
            }

            ControlCenterForm.group(title: L10n.tr("权限", "Permissions")) {
                screenRecordingPermissionRow
            }
        }
        .onAppear {
            _ = monitor.refreshPermissionStatus()
        }
    }

    // MARK: - Online Virtual Displays (Multi-Window Parallel Status)

    @ViewBuilder
    private func onlineDisplaysGroup(monitoringEnabled: Bool) -> some View {
        let displays = monitor.virtualDisplays
        ControlCenterForm.group(
            title: L10n.tr("在线虚拟屏", "Online Virtual Displays"),
            trailing: {
                if monitoringEnabled && !displays.isEmpty {
                    HStack(spacing: 10) {
                        if monitor.hasOpenPreviews {
                            Button(L10n.tr("全部隐藏", "Hide All")) {
                                monitor.closeAllPreviews()
                            }
                            .buttonStyle(FrostTextButtonStyle(size: .regular))
                        }

                        Text(L10n.tr("\(displays.count) 块在线", "\(displays.count) Online"))
                            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        ) {
            if !monitoringEnabled {
                emptyStateRow(
                    symbol: "display.trianglebadge.exclamationmark",
                    title: L10n.tr("虚拟屏监测已关闭", "Virtual Display Monitoring Disabled"),
                    subtitle: L10n.tr(
                        "开启下方「启用虚拟屏状态栏监测」后，检测到虚拟屏时状态栏会自动出现快捷图标",
                        "Enable detection below to automatically show a menu-bar icon when a virtual display is online"
                    )
                )
            } else if displays.isEmpty {
                emptyStateRow(
                    symbol: "display",
                    title: L10n.tr("当前暂无在线虚拟屏", "No Online Virtual Displays"),
                    subtitle: L10n.tr(
                        "检测到系统虚拟显示器时，菜单栏将自动出现小图标，平时零占用",
                        "A menu-bar icon appears automatically when a virtual display is online; zero footprint when idle"
                    )
                )
            } else {
                ForEach(Array(displays.enumerated()), id: \.element.id) { index, display in
                    if index > 0 {
                        ControlCenterForm.rowDivider
                    }
                    onlineDisplayRow(display)
                }
            }
        }
    }

    private func onlineDisplayRow(_ display: VirtualDisplayInfo) -> some View {
        let session = monitor.windowSession(for: display.id)
        let isOpen = session != nil
        let isPaused = session?.isUserPaused == true || session?.streamState.isPaused == true
        let dotColor: Color = if isOpen {
            isPaused ? SoftLiveTheme.warning : .green
        } else {
            Color.secondary.opacity(0.45)
        }
        let statusText: String = if isOpen {
            isPaused ? L10n.tr("暂停中", "Paused") : L10n.tr("预览中", "Live")
        } else {
            L10n.tr("在线", "Online")
        }

        return HStack(spacing: 10) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)

            Text(display.name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)

            Text(display.resolutionLabel)
                .font(.system(size: 11.5, weight: .regular).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()

            Text(statusText)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(isOpen ? (isPaused ? SoftLiveTheme.warning : SoftLiveTheme.accent) : .secondary)
                .padding(.horizontal, 6.5)
                .padding(.vertical, 2)
                .background(
                    (isOpen ? (isPaused ? SoftLiveTheme.warning : SoftLiveTheme.accent) : Color.secondary)
                        .opacity(isOpen ? 0.14 : 0.10),
                    in: Capsule()
                )
                .lineLimit(1)
                .fixedSize()

            Spacer(minLength: 8)

            if isOpen {
                ControlCenterForm.actionButton(L10n.tr("归位", "Recenter"), role: .secondary) {
                    monitor.recenterPreview(for: display.id)
                }

                ControlCenterForm.actionButton(L10n.tr("收起", "Hide"), role: .secondary) {
                    monitor.closePreview(for: display.id)
                }
            } else {
                ControlCenterForm.actionButton(L10n.tr("预览", "Preview"), role: .prominent) {
                    monitor.openPreview(for: display.id)
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 46)
    }

    private func emptyStateRow(symbol: String, title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28, alignment: .center)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(subtitle)
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    // MARK: - Screen Recording Permission

    private var screenRecordingPermissionRow: some View {
        let granted = monitor.hasScreenCapturePermission
        return ControlCenterForm.row(L10n.tr("屏幕录制", "Screen Recording")) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(granted ? Color.green : SoftLiveTheme.warning)
                        .frame(width: 7, height: 7)
                    Text(granted ? L10n.tr("已授权", "Granted") : L10n.tr("未授权", "Not Granted"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(granted ? Color.secondary : SoftLiveTheme.warning)
                        .lineLimit(1)
                }
                .fixedSize()

                ControlCenterForm.actionButton(
                    L10n.tr("前往设置…", "Settings…"),
                    role: granted ? .secondary : .prominent
                ) {
                    monitor.openScreenRecordingSettings()
                }

                if !granted {
                    ControlCenterForm.actionButton(
                        L10n.tr("刷新", "Refresh"),
                        role: .secondary
                    ) {
                        _ = monitor.refreshPermissionStatus()
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private var opacityPercentBinding: Binding<Int> {
        Binding(
            get: {
                let current = Int((preferences.virtualDisplayPreviewOpacity * 100).rounded())
                return VirtualDisplayPreviewLayout.opacityOptions.min {
                    abs($0 - current) < abs($1 - current)
                } ?? 100
            },
            set: { percent in
                preferences.virtualDisplayPreviewOpacity = Double(percent) / 100.0
            }
        )
    }
}
