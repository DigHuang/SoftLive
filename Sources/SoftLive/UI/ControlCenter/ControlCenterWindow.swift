import AppKit
import Observation
import SwiftUI

enum ControlCenterSection: String, CaseIterable, Identifiable, Sendable {
    case player
    case monitor
    case cleaner
    case shot
    case about

    static let navigationTabs: [ControlCenterSection] = [.player, .monitor, .cleaner, .shot]

    var id: String { rawValue }

    var title: String {
        switch self {
        case .player: L10n.tr("播放器", "Player")
        case .monitor: L10n.tr("监听", "Monitor")
        case .cleaner: L10n.tr("清理", "Cleaner")
        case .shot: "Shot"
        case .about: L10n.tr("产品说明", "About")
        }
    }

    var icon: String {
        switch self {
        case .player: "waveform"
        case .monitor: "waveform.path.ecg"
        case .cleaner: "internaldrive"
        case .shot: "camera.viewfinder"
        case .about: "info.circle"
        }
    }
}

@Observable
final class ControlCenterState {
    var isOpen = false
    var selectedSection: ControlCenterSection = {
        if let raw = ProcessInfo.processInfo.environment["SOFTLIVE_INITIAL_SECTION"],
           let initial = ControlCenterSection(rawValue: raw) {
            return initial
        }
        return .player
    }()
    var windowSize: NSSize = ControlCenterWindow.defaultSize
}

/// Unified macOS desktop configuration center with a clean left-right split layout (`播放器` / `监听` / `清理` / `Shot` + bottom brand entry for `产品说明`).
/// Supports user window resizing with an enforced minimum size constraint (`740 × 640 pt`) and unloads its SwiftUI subtree when closed.
final class ControlCenterWindow: NSWindow, NSWindowDelegate {
    static let defaultSize = NSSize(width: 780, height: 680)
    static let minWindowSize = NSSize(width: 740, height: 640)
    private static let frameAutosave = "SoftLiveControlCenterWindow"

    let state = ControlCenterState()
    let cleaner: DiskCleaner

    override var minSize: NSSize {
        get { Self.minWindowSize }
        set { super.minSize = Self.minWindowSize }
    }

    override var contentMinSize: NSSize {
        get { Self.minWindowSize }
        set { super.contentMinSize = Self.minWindowSize }
    }

    init(
        model: PlaybackModel,
        monitor: SystemMonitor,
        cleaner: DiskCleaner? = nil,
        shot: ShotController? = nil,
        virtualDisplayMonitor: VirtualDisplayMonitor? = nil,
        preferences: Preferences
    ) {
        let resolvedCleaner = cleaner ?? DiskCleaner(preferences: preferences)
        self.cleaner = resolvedCleaner
        super.init(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        title = "SoftLive"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenNone]
        standardWindowButton(.zoomButton)?.isEnabled = true
        delegate = self

        let rootView = ControlCenterView(
            model: model,
            monitor: monitor,
            cleaner: resolvedCleaner,
            shot: shot,
            virtualDisplayMonitor: virtualDisplayMonitor,
            preferences: preferences,
            state: state
        )
        let host = NSHostingView(rootView: rootView)
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        host.frame = NSRect(origin: .zero, size: Self.defaultSize)
        contentView = host

        // Set `minSize` and `contentMinSize` AFTER assigning `contentView = host` so AppKit does not reset them.
        enforceMinimumWindowSize()

        let restored = setFrameUsingName(Self.frameAutosave)
        setFrameAutosaveName(Self.frameAutosave)
        if restored {
            enforceMinimumWindowSize()
        } else if let screen = NSScreen.main?.visibleFrame {
            let origin = NSPoint(
                x: round(screen.midX - Self.defaultSize.width / 2),
                y: round(screen.midY - Self.defaultSize.height / 2)
            )
            setFrameOrigin(origin)
        }
        state.windowSize = frame.size
    }

    func show(section: ControlCenterSection? = nil) {
        if let section {
            state.selectedSection = section
        }
        enforceMinimumWindowSize()
        state.windowSize = frame.size
        state.isOpen = true
        contentView?.isHidden = false
        contentView?.frame = NSRect(origin: .zero, size: frame.size)
        NSApp.activate()
        makeKeyAndOrderFront(nil)
    }

    private func enforceMinimumWindowSize() {
        minSize = Self.minWindowSize
        contentMinSize = Self.minWindowSize
        let targetWidth = max(frame.width, Self.minWindowSize.width)
        let targetHeight = max(frame.height, Self.minWindowSize.height)
        if abs(frame.width - targetWidth) > 0.5 || abs(frame.height - targetHeight) > 0.5 {
            setFrame(
                NSRect(
                    x: frame.minX,
                    y: frame.maxY - targetHeight,
                    width: targetWidth,
                    height: targetHeight
                ),
                display: false
            )
        }
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        NSSize(
            width: max(frameSize.width, Self.minWindowSize.width),
            height: max(frameSize.height, Self.minWindowSize.height)
        )
    }

    func windowDidResize(_ notification: Notification) {
        state.windowSize = frame.size
        contentView?.frame = NSRect(origin: .zero, size: frame.size)
    }

    func windowWillClose(_ notification: Notification) {
        cleaner.cancelInFlightScan()
        state.isOpen = false
        contentView?.isHidden = true
    }
}

struct ControlCenterView: View {
    private static let sidebarWidth: CGFloat = 172
    private static let githubURL = URL(string: "https://github.com/DigHuang/SoftLive")!

    private let model: PlaybackModel
    private let monitor: SystemMonitor
    private let cleaner: DiskCleaner
    private let shot: ShotController
    private let virtualDisplayMonitor: VirtualDisplayMonitor
    private let preferences: Preferences
    private let state: ControlCenterState

    @State private var hoveredSection: ControlCenterSection?

    init(
        model: PlaybackModel,
        monitor: SystemMonitor,
        cleaner: DiskCleaner? = nil,
        shot: ShotController? = nil,
        virtualDisplayMonitor: VirtualDisplayMonitor? = nil,
        preferences: Preferences,
        state: ControlCenterState
    ) {
        self.model = model
        self.monitor = monitor
        self.cleaner = cleaner ?? DiskCleaner(preferences: preferences)
        self.shot = shot ?? ShotController(preferences: preferences)
        self.virtualDisplayMonitor = virtualDisplayMonitor ?? VirtualDisplayMonitor(preferences: preferences)
        self.preferences = preferences
        self.state = state
    }

    private var appVersionNumber: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
    }

    private var appVersionString: String {
        "v\(appVersionNumber)"
    }

    var body: some View {
        if !state.isOpen {
            Color.clear.frame(width: 0, height: 0)
        } else {
            let winWidth = max(state.windowSize.width, ControlCenterWindow.minWindowSize.width)
            let winHeight = max(state.windowSize.height, ControlCenterWindow.minWindowSize.height)
            let rightWidth = max(winWidth - Self.sidebarWidth - 0.5, 400)

            HStack(alignment: .top, spacing: 0) {
                sidebar
                    .frame(width: Self.sidebarWidth, height: winHeight, alignment: .topLeading)
                    .background(VisualEffectBackground(material: .sidebar, blendingMode: .behindWindow))

                SoftLiveTheme.hairlineDivider(.vertical)
                    .frame(height: winHeight)
                    .background(SoftLiveTheme.windowBackdrop)

                detailPane
                    .frame(width: rightWidth, height: winHeight, alignment: .topLeading)
                    .background(SoftLiveTheme.windowBackdrop)
                    .clipped()
            }
            .frame(width: winWidth, height: winHeight, alignment: .topLeading)
            .ignoresSafeArea()
        }
    }

    // MARK: - Left Sidebar (172 pt)

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(ControlCenterSection.navigationTabs) { section in
                sidebarItem(section)
            }

            Spacer(minLength: 0)

            brandFooterEntry
        }
        .padding(.top, 50)
        .padding(.bottom, 14)
        .padding(.horizontal, 10)
    }

    private func sidebarItem(_ section: ControlCenterSection) -> some View {
        let isSelected = state.selectedSection == section

        return sidebarRow(for: section) {
            HStack(spacing: 9) {
                Image(systemName: section.icon)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(isSelected ? SoftLiveTheme.accent : .secondary)
                    .frame(width: 20, alignment: .center)

                Text(section.title)
                    .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(isSelected ? .primary : .secondary)

                Spacer(minLength: 0)
            }
        }
    }

    private var brandFooterEntry: some View {
        let isSelected = state.selectedSection == .about

        return sidebarRow(for: .about) {
            HStack(spacing: 8) {
                Image(nsImage: BrandAssets.appIcon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 20, height: 20)

                Text("SoftLive")
                    .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text(appVersionString)
                    .font(.system(size: 10.5, weight: .regular).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
    }

    private func sidebarRow<Content: View>(
        for section: ControlCenterSection,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let isSelected = state.selectedSection == section
        let isHovered = hoveredSection == section
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        return content()
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background {
                if isSelected {
                    shape.fill(SoftLiveTheme.selectionFill)
                } else if isHovered {
                    shape.fill(SoftLiveTheme.insetWell)
                }
            }
            .contentShape(shape)
            .onHover { hovering in
                if hovering {
                    if hoveredSection != section { hoveredSection = section }
                } else if hoveredSection == section {
                    hoveredSection = nil
                }
            }
            .onTapGesture {
                withAnimation(.snappy(duration: 0.16)) {
                    state.selectedSection = section
                }
            }
    }

    // MARK: - Right Detail Pane

    private var detailPane: some View {
        Group {
            switch state.selectedSection {
            case .player:
                scrollableSection { playerSettings }
            case .monitor:
                scrollableSection { monitorSettings }
            case .cleaner:
                CleanerPaneView(cleaner: cleaner, preferences: preferences)
                    .padding(.horizontal, 28)
                    .padding(.top, 28)
                    .padding(.bottom, 22)
            case .shot:
                scrollableSection {
                    ShotPaneView(shot: shot, preferences: preferences)
                }
            case .about:
                scrollableSection { aboutProductView }
            }
        }
    }

    private func scrollableSection<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            content()
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(.horizontal, 28)
                .padding(.top, 28)
                .padding(.bottom, 22)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Tab 1: 播放器

    private var playerSettings: some View {
        VStack(alignment: .leading, spacing: ControlCenterForm.groupSpacing) {
            ControlCenterForm.group(title: L10n.tr("音源与状态栏", "Source & Status Bar")) {
                ControlCenterForm.menuPickerRow(
                    L10n.tr("首选播放器", "Preferred Player"),
                    options: PlayerKind.allCases,
                    selection: ControlCenterForm.binding(preferences, \.preferredPlayer),
                    label: { $0.displayName },
                    icon: { $0.icon }
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.toggleRow(
                    L10n.tr("桌面常驻组件", "Desktop Widget"),
                    isOn: ControlCenterForm.binding(preferences, \.showsDesktopWidget)
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.toggleRow(
                    L10n.tr("状态栏歌词", "Status Bar Lyrics"),
                    isOn: ControlCenterForm.binding(preferences, \.showsStatusBarLyrics)
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.menuPickerRow(
                    L10n.tr("状态栏最大宽度", "Status Bar Max Width"),
                    options: StatusBarWidthPreset.allCases,
                    selection: ControlCenterForm.binding(preferences, \.statusBarWidthPreset),
                    label: { $0.displayName }
                )
            }

            ControlCenterForm.group(title: L10n.tr("桌面悬浮歌词", "Desktop Lyrics")) {
                ControlCenterForm.toggleRow(
                    L10n.tr("显示桌面歌词", "Show Desktop Lyrics"),
                    isOn: ControlCenterForm.binding(preferences, \.showsDesktopLyrics)
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.toggleRow(
                    L10n.tr("锁定鼠标穿透（按住 ⌘ 唤醒）", "Click-Through Lock (Hold ⌘ to Wake)"),
                    isOn: ControlCenterForm.binding(preferences, \.desktopLyricsLocked)
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.menuPickerRow(
                    L10n.tr("歌词字号", "Font Size"),
                    options: DesktopLyricsSize.allCases,
                    selection: ControlCenterForm.binding(preferences, \.desktopLyricsSize),
                    label: { $0.displayName }
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.menuPickerRow(
                    L10n.tr("副句内容", "Subline Mode"),
                    options: DesktopLyricsSublineMode.allCases,
                    selection: ControlCenterForm.binding(preferences, \.desktopLyricsSublineMode),
                    label: { $0.displayName }
                )
            }
        }
    }

    // MARK: - Tab 2: 监听

    private var monitorSettings: some View {
        VStack(alignment: .leading, spacing: ControlCenterForm.groupSpacing) {
            ControlCenterForm.group(title: L10n.tr("状态栏与面板", "Status Bar & Popover")) {
                ControlCenterForm.toggleRow(
                    L10n.tr("显示状态栏监控", "Show System Monitor"),
                    isOn: ControlCenterForm.binding(preferences, \.showsSystemMonitor)
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.menuPickerRow(
                    L10n.tr("状态栏样式", "Status Bar Style"),
                    options: MonitorStatusBarStyle.allCases,
                    selection: ControlCenterForm.binding(preferences, \.monitorStatusBarStyle),
                    label: { $0.displayName }
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.toggleRow(
                    L10n.tr("柱状图彩色显示", "Colored Bars"),
                    isOn: ControlCenterForm.binding(preferences, \.monitorColoredBars)
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.row(L10n.tr("弹窗默认页面", "Default Popover Tab")) {
                    ControlCenterForm.segmentedPicker(
                        options: MonitorTab.allCases,
                        selection: ControlCenterForm.binding(preferences, \.monitorDefaultTab),
                        label: { $0.rawValue }
                    )
                }
            }

            ControlCenterForm.group(title: L10n.tr("采样与告警阈值", "Sampling & Alert Thresholds")) {
                ControlCenterForm.menuPickerRow(
                    L10n.tr("采样间隔", "Refresh Interval"),
                    options: MonitorSampleInterval.allCases,
                    selection: ControlCenterForm.binding(preferences, \.monitorSampleInterval),
                    label: { $0.displayName }
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.menuPickerRow(
                    L10n.tr("CPU 告警阈值", "CPU Alert Threshold"),
                    options: MonitorCPUAlertThreshold.allCases,
                    selection: ControlCenterForm.binding(preferences, \.monitorCPUAlertThreshold),
                    label: { $0.displayName }
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.menuPickerRow(
                    L10n.tr("内存告警阈值", "RAM Alert Threshold"),
                    options: MonitorRAMAlertThreshold.allCases,
                    selection: ControlCenterForm.binding(preferences, \.monitorRAMAlertThreshold),
                    label: { $0.displayName }
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.menuPickerRow(
                    L10n.tr("温度告警阈值", "Temp Alert Threshold"),
                    options: MonitorThermalAlertThreshold.allCases,
                    selection: ControlCenterForm.binding(preferences, \.monitorThermalAlertThreshold),
                    label: { $0.displayName }
                )
            }

            ControlCenterForm.group(title: L10n.tr("虚拟屏监控", "Virtual Display Monitor")) {
                ControlCenterForm.toggleRow(
                    L10n.tr("启用虚拟屏监测", "Detect Virtual Displays"),
                    isOn: ControlCenterForm.binding(preferences, \.enablesVirtualDisplayMonitor)
                )

                ControlCenterForm.rowDivider

                ControlCenterForm.toggleRow(
                    L10n.tr("预览窗始终置顶", "Always Keep Preview on Top"),
                    isOn: ControlCenterForm.binding(preferences, \.virtualDisplayAlwaysOnTop)
                )
                .disabled(!preferences.enablesVirtualDisplayMonitor)
                .opacity(preferences.enablesVirtualDisplayMonitor ? 1 : 0.48)

                ControlCenterForm.rowDivider

                ControlCenterForm.row(L10n.tr("屏幕录制权限", "Screen Recording")) {
                    let granted = virtualDisplayMonitor.hasScreenCapturePermission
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
                            L10n.tr("系统设置…", "Settings…"),
                            role: granted ? .secondary : .prominent
                        ) {
                            virtualDisplayMonitor.openScreenRecordingSettings()
                        }

                        if !granted {
                            ControlCenterForm.actionButton(
                                L10n.tr("刷新", "Refresh"),
                                role: .secondary
                            ) {
                                _ = virtualDisplayMonitor.refreshPermissionStatus()
                            }
                        }
                    }
                }
            }
        }
        .onAppear {
            _ = virtualDisplayMonitor.refreshPermissionStatus()
        }
    }

    // MARK: - Tab 5: 关于 (About)

    private var aboutProductView: some View {
        VStack(alignment: .leading, spacing: ControlCenterForm.groupSpacing) {
            ControlCenterForm.group(title: L10n.tr("关于应用", "About")) {
                HStack(spacing: 16) {
                    Image(nsImage: BrandAssets.appIcon)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 56, height: 56)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("SoftLive")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.primary)
                            Text("Version \(appVersionNumber)")
                                .font(.system(size: 11.5, weight: .regular).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Text(L10n.tr("macOS 逐字歌词、硬件监控、空间清理与 Shot 截图/录屏", "Lyrics, telemetry, cleaner & Shot screenshots/recording"))
                            .font(.system(size: 12.5, weight: .regular))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Link(destination: Self.githubURL) {
                        HStack(spacing: 3) {
                            Text("GitHub")
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                    }
                    .buttonStyle(FrostTextButtonStyle(size: .regular))
                }
                .padding(16)
            }

            ControlCenterForm.group(title: L10n.tr("通用", "General")) {
                ControlCenterForm.row(L10n.tr("界面语言", "Language")) {
                    ControlCenterForm.segmentedPicker(
                        options: AppLanguage.allCases,
                        selection: ControlCenterForm.binding(preferences, \.language),
                        label: { $0.displayName }
                    )
                }
            }

            ControlCenterForm.group(title: L10n.tr("快捷键与手势", "Shortcuts & Gestures")) {
                shortcutRow(
                    title: L10n.tr("唤醒悬浮歌词控制栏", "Wake desktop lyrics controls"),
                    shortcut: L10n.tr("⌘ + 悬停", "⌘ + Hover")
                )
                ControlCenterForm.rowDivider
                shortcutRow(
                    title: L10n.tr("切下一首（悬浮歌词 / 桌面组件）", "Skip to next track (Lyrics / Widget)"),
                    shortcut: L10n.tr("双击", "Double-Click")
                )
                ControlCenterForm.rowDivider
                shortcutRow(
                    title: L10n.tr("打开配置中心", "Open Control Center"),
                    shortcut: "⌘,"
                )
                ControlCenterForm.rowDivider
                shortcutRow(
                    title: L10n.tr("切换配置分页", "Switch Control Center tab"),
                    shortcut: "⌘1–5"
                )
                ControlCenterForm.rowDivider
                shortcutRow(
                    title: L10n.tr("关闭当前窗口", "Close active window"),
                    shortcut: "⌘W"
                )
            }
        }
    }

    private func shortcutRow(title: String, shortcut: String) -> some View {
        ControlCenterForm.row(title, height: 40) {
            Text(shortcut)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .frame(height: 22)
                .frostInsetChrome(cornerRadius: 5)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}
