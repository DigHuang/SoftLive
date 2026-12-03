# 更新日志 (Changelog)

[English](CHANGELOG.md) | **简体中文**

本项目所有面向用户的显著变更均记录于此文件。

格式遵循 [Keep a Changelog 2.0.0](https://keepachangelog.com/en/2.0.0/)，版本号遵循 [语义化版本 2.0.0](https://semver.org/lang/zh-CN/)。

## [Unreleased]

## [0.0.3] - 2026-12-03

### Added

- **轻量白名单空间清理与应用卸载子系统（`Cleaner`）及可缩放配置中心**：新增与 `Playback`、`Lyrics`、`Monitor` 平级的独立 `Cleaner` 子系统（`CleanModels`、`CleanRuleEngine`、`AppUninstallEngine`、`DiskCleaner`）及配置中心「清理」双模式工作台（`CleanerPaneView`），并将配置中心升级为支持用户自由拖拽缩放的窗口（默认 `780 × 680 pt`，最小 `740 × 640 pt`，支持 `⌘1–⌘5` 切换分页）：([#21], [#24])
  - **缓存与残留模式**：无需完全磁盘访问权限或特权守护进程，基于 POSIX `fts_open(FTS_PHYSICAL)` 与硬链接 inode 去重并发扫描四大白名单分类（应用缓存与日志、开发工具与包缓存、支持 monorepo `.git` 活跃感知的闲置项目构建产物、已卸载应用残留与安装包）。
  - **应用卸载与重置模式**：主从双栏展示 `/Applications` 与 `~/Applications` 已安装应用（支持直接从访达拖入 `.app` 自动解析），自动关联 `Application Support`、`Caches`、`Containers`、`Preferences` 等 8 类 `~/Library` 残留文件，支持一键切换「完整卸载」与保留 `.app` 本体的「仅清数据」，二次确认后统一移入系统废纸篓。
- **Shot 截图套件与静默自动 Live Text（`Shot` 子系统）**：新增基于 `ScreenCaptureKit` 的按需截图子系统（`ShotCaptureEngine`、`ShotRenderer`、`ShotOCRService`、`ShotController`），闲置时零窗口、零流、零定时器且不新增状态栏图标：([#24])
  - **统一静帧截图与标注**：支持区域框选与脱离桌面的透明圆角窗口抠图、像素放大镜取色（`C` / `⇧C`）、10 类防漂移矢量与隐私标注（含三档马赛克/模糊强度）、1:1 所见即所得美化套壳（自由调节 `边距 / 圆角 / 阴影`）、桌面贴图、工作室再编辑与支持直接拖出的悬浮预览卡片。
  - **静默自动 `VisionKit` Live Text 与标准编辑菜单**：在截图选区、桌面贴图与工作室中自动启用零按钮划词选字（`zh-Hans` / `zh-Hant` / `en-US`），并为应用主菜单补齐本地化「编辑」菜单（`⌘Z / ⇧⌘Z / ⌘X / ⌘C / ⌘V / ⌘A`）。
  - **全局快捷键与可选系统截屏拦截**：基于 MIT 许可的 `KeyboardShortcuts` 提供三档快捷键预设与自定义录制（默认 `⌘⇧1` 区域/窗口截图、`⌘⇧2` 屏幕录制、`⌘⇧6` 复用上次选区），支持可选的运行期 `CGEventTap` 拦截 macOS 系统 `⌘⇧3/4/5`（默认关闭，不改写系统 plist），并在右键菜单与配置中心新增 `Shot` 入口。
- **原生屏幕录制、MP4/GIF 导出与裁剪工作室**：新增基于 `ScreenCaptureKit` 与 `AVAssetWriter` 的按需录屏能力（`ShotRecordingEngine`、`ShotMediaExporter`、`ShotRecordingPrepOverlay`、`ShotRecordingHUD`、`ShotTrimWindow`），支持区域、窗口跟随、全屏与上次区域录制硬件加速 H.264/HEVC MP4（30/60 fps），内置无缝暂停/继续时间轴映射、可选系统声音与按需鉴权麦克风、录制画面自动排除的悬浮控制栏、可选点击波纹、辅助功能门控按键提示及零 Finder 改动的隐藏桌面图标遮罩；录后进入统一悬浮预览卡片（静音内联预览、拖出文件、一键 MP4 ↔ GIF 互转）与支持自由缩放的胶片条裁剪工作室（最小 `760 × 540 pt`），采用原生 `ImageIO` 流式导出逐帧独立色表动画 GIF。([#25])

### Changed

- **Frost Instrument 视觉焕新与统一控件规范**：通过 `SoftLiveTheme` 统一界面材质、描边与状态令牌，全面采用系统原生强调色（`NSColor.controlAccentColor`）；以基于 AppKit `NSMenu.popUp` 的 `FrostDropdown`（下移 `6 pt` 右对齐）替代错位的 SwiftUI 弹出菜单，并通过共享 `FrostControls` 原语（表单 `.regular` 28 pt / 工具栏 `.compact` 26 pt）统一配置中心按钮、文字链接、下拉框（`138 pt` 基准宽）与共心等宽分段控制器。([#23], [#27])
- **监控、清理与配置中心细节打磨**：重构 `CleanerPaneView` 为紧凑双色容量条与内联范围栏；精简 `MonitorStatusBar` 去掉上下行箭头，将 `MonitorPopover` 进程行结束按钮改为悬停原地切换 `结束` / `确认`，并在配置中心底栏与产品说明页展示全彩 `BrandAssets.appIcon`。([#23])
- **Swift 6.2 现代化与打包改进**：在 `.defaultIsolation(MainActor.self)` 基础上启用 `ExistentialAny`、`NonisolatedNonsendingByDefault` 与 `MemberImportVisibility`，抽离共享的 `Support` / `UI/Theme` / `Shot` 基础设施并迁移至现代 `URL(filePath:)` 与 `@concurrent` 并发写法；`Scripts/build-app.sh` 支持打包 SwiftPM 资源包，并在本机存在 `"SoftLive Local Sign"` 证书时自动选用以在重打包后保留系统 TCC 授权。([#24], [#26])

### Removed

- **独立舞台模式（`UI/Stage`）**：完整移除演示舞台窗口、律动排版渲染器（「流光」/「描金」）、星火特效、黑胶间奏以及相关偏好项、右键菜单入口与配置中心分组；将桌面组件使用的封面取色缓存收敛为 `UI/Overlay/ArtworkPalette.swift`。([#28])

### Fixed

- **两阶段 TCC 磁盘扫描与清理安全性加固**：将受 macOS TCC 保护的 `~/Documents/GitHub` 与 `~/Downloads` 拆分为独立的第二阶段异步扫描，避免权限弹窗阻塞零授权分类，补齐本地化目录访问说明文案，加固白名单/符号链接/TOCTOU 校验，并修复超长 `bundleID` 截断、根目录 `"/"` 排除判定与 `.app` 拖入中途取消状态残留问题。([#22], [#26])
- **播放、歌词、监控与悬浮窗全量审计修复**：修复网易云 `lastPlaying` / `online_play_cache` 解析与曲目匹配边界、元数据升级时的封面/歌词竞态、`FileWatcher` 非原子删建后的退避重连、监控采样器 Mach 端口与受保护进程终止安全校验、悬浮窗命中穿透持久化以及 `KaraokeLayerView` 文本与动画边界问题。([#22], [#26])
- **录屏、导出与 Swift 6.2 隔离修复**：消除 `AVAssetWriter` 失败状态下的 ObjC 异常风险，将 GIF 导出改为 `autoreleasepool` 内的 O(1) 内存逐帧流式写入，为 `ShotMediaExporter` 异步方法显式标注 `@concurrent`，在录屏准备层触发 TCC 弹窗或跳转系统设置前自动避让全屏遮罩，恢复 `UserDefaults.decoded` 数值字符串兼容，并解耦 `FirstMouseHostingView` 的焦点与拖动行为。([#25], [#26])

## [0.0.2] - 2026-11-08

### Added

- **Sync 霜光品牌图标**：新增可编辑的缎带 SVG、macOS 26 原生图标工程与预览资源，App 打包时通过 `actool` 生成应用图标。([#14])
- **桌面端配置中心**：新增 `640 × 636 pt` 左右分栏配置窗口（左侧「播放器 / 监听」双 Tab 与底部 `SoftLive` 产品说明入口），支持通过再次打开 App、右键菜单 `配置中心… (⌘,)` 或监控弹窗底栏唤起；窗口关闭时自动卸载内部 SwiftUI 视图树以保持零后台开销，并挂载应用级 `NSApp.mainMenu` 使窗口聚焦时原生支持 `⌘Q`、`⌘W`、`⌘M`、`⌘,` 与 `⌘H` 快捷键。([#16], [#19])
- **歌词与监控自定义项**：新增状态栏歌词最大宽度（`180 / 260 / 340 pt`）、桌面悬浮歌词字号（`22 / 26 / 30 pt`）与副句模式（`翻译优先 / 仅翻译 / 单行`）、状态栏监控样式（`52 × 22 pt` 网速+柱状图 / `20 × 22 pt` 仅柱状图）、柱状图彩色/单色模板显示开关、弹窗默认标签页、后台采样间隔（`1 秒 / 2 秒 / 5 秒`）及 `CPU / 内存 / 温度` 三项告警阈值。([#16], [#17])
- **中英双语国际化（`zh-Hans` / `en`）**：为配置中心、右键菜单、状态栏监控面板、桌面歌词、桌面组件与演示舞台补齐编译期安全的中英双语支持，支持应用内免重启实时切换（`跟随系统 / 简体中文 / English`），并提供本地化 `InfoPlist.strings` 自动化授权说明。([#18])
- **中英双语文档与开源社区规范**：新增中英双语 README / CHANGELOG 互链、`CONTRIBUTING.md`、`CODE_OF_CONDUCT.md`、`SECURITY.md` 以及 GitHub Issue / PR 模板。([#15])

### Changed

- **状态栏标志与精简右键菜单**：无歌词文字时使用 18 pt 单色 Sync 模板图标（随系统深浅外观适配），并精简状态栏右键快捷菜单，仅保留简短播放状态、高频桌面面板开关、紧凑的 `歌词偏移` 子菜单、`配置中心… (⌘,)` 与 `退出 SoftLive (⌘Q)`。([#14], [#19])
- **桌面组件与舞台占位图**：无封面时桌面组件与演示舞台统一显示单色 Sync 标志，与状态栏共用品牌模板。([#14], [#16])
- **桌面组件、悬浮歌词与舞台 HUD 升级**：桌面组件复用 `StagePalette.cached(for:)` 叠加封面流光环境层与明暗自适应控制按钮；桌面悬浮歌词唤醒栏支持显示当前曲目与 `±0.5s` 偏移微调胶囊；演示舞台固定 `darkAqua` 外观、改用无底栏的四角悬浮控制并支持双击舞台切下一首。([#16])

### Fixed

- **配置中心跨 Tab 顶部与组间距对齐**：修复配置中心在「播放器」「监听」与「产品说明」之间切换时顶部高度偏移 `5 pt` 与组间距不一致的问题，使各 Tab 首张卡片上沿（`y = 50 pt`）与左侧首项导航严格齐平。([#19])
- **状态栏监控二次点击收起**：消除外部点击事件监听先于 `NSStatusBarButton` 动作触发导致的同次点击重开，并将弹窗命中检测收敛至卡片实际内框。([#16])

## [0.0.1] - 2026-11-06

SoftLive 首个版本：提供 macOS 状态栏、桌面悬浮窗、桌面组件与独立律动舞台窗口的 Apple Music / 网易云音乐逐字歌词同步，以及零权限菜单栏系统监控与 Liquid Glass 详情面板。

### Added

- **双播放器歌词同步**：原生支持 **Apple Music**（ScriptingBridge + `playerInfo` 分布式通知）与 **网易云音乐**（流媒体缓存 `.info`、本地 SQLite 历史表与 Chromium LevelDB 只读监听），无需辅助功能权限即可后台跟随切歌、暂停/继续与拖动进度。([#1])
- **多来源歌词与逐字高亮**：支持网易云逐字歌词（YRC）、逐行歌词（LRC）、双语翻译对齐、长前奏/演职员表后/句间长间奏呼吸圆点指示器，以及 LRCLIB 回退搜索与本地磁盘缓存；提供菜单内 ±0.5 秒手动偏移微调。([#9])
- **三种常驻歌词界面**：
  - **状态栏歌词**：自适应截断，关闭歌词且开启监控时自动释放菜单栏空间。
  - **桌面悬浮歌词**：跨空间与全屏置顶、双层柔光阴影、默认鼠标穿透；按住 `⌘` 移入唤醒 Liquid Glass 背景与迷你控制栏，支持拖动与双击切歌。([#2])
  - **桌面组件**：位于桌面图标之上、应用窗口之下的 Liquid Glass 卡片；未播放时收起为播放器选择紧凑卡片，播放时展开封面、进度、控制按钮与双行逐字歌词。([#2])
- **独立舞台模式（Stage Mode）**：可缩放/最大化的独立窗口，内置基于封面取色的动态极光背景、「流光」与「描金」两种 Core Animation 律动排版风格、星火粒子开关及黑胶唱片间奏动画。([#10])
- **菜单栏系统监控**：独立 `52 × 22 pt` 状态栏项实时显示上下行网速及 `CPU / RAM / TMP` 语义彩色柱；点击展开 macOS 26+ Liquid Glass 动态高度详情面板，含 60 秒趋势图、E/P 核心与 GPU 负载矩阵、支持二次确认结束进程的 **Top 10 进程 CPU/内存排行**、内存压力与 Swap、SoC/SSD/电池温度及 AppleSMC 整机功耗与风扇转速。([#5])

### Changed

- **Core Animation 逐字渲染**：单行歌词通过 CoreText 一次性光栅化位图，由单条 `CAKeyframeAnimation` 驱动高亮裁剪，替代 30 fps 逐帧重排版；桌面歌词与桌面组件双开播放逐字歌词时 CPU 占用降至 `0–0.8%`。([#1], [#6])
- **隐藏面板零后台开销与按需采样**：面板隐藏时短路位图光栅化、动画构建、全局修饰键监听与 `TimelineView` 调度；监控详情面板保持常驻视图树并按当前激活标签页（`CPU / RAM / TMP`）按需采样，消除开关弹窗时的主线程重建与 CPU 尖峰。([#6], [#7])
- **低开销播放器校对**：网易云同曲目进度汇报直接进入 `ProgressCalibration` 区间交集校准，不再重复扫描 SQLite 与缓存目录；Apple Music 拖动校对仅单次读取 `playerPosition`。([#6])

### Fixed

- **LevelDB 跨块解析与轮换续读**：修复网易云 LevelDB `.log` 跨越 32 KiB 块边界时未跳过 7 字节续写头导致 `playingInfo` Base64 解码失败的问题，并在日志轮换切换前读完旧文件尾部。([#8])
- **暂停恢复与进度校准收敛**：基于实测缓冲提前量将 `ProgressCalibration` 窗口收窄至 `1.2s`，修正暂停恢复后误判过期会话或同曲重播、切歌封面滞后一首以及首次封面拉取失败后不重试的问题。([#2], [#8])
- **YRC 词间空格与游标对齐**：归并 YRC 词间独立空白分词并保持整行文本与分词 UTF-16 长度一致，修复含行首空格或英文分词时的逐字高亮偏移。([#8], [#9])
- **系统采样边界修复**：补齐 `AppleSMC` `SMCKeyData_t` 80 字节结构体对齐填充，通过 `KERN_PROCARGS2` 与工作目录区分通用宿主进程（如 `node` / `next-server`），并过滤 `utun*` 虚拟网卡重复流量与 `tcal` 固定校准温度项。([#5], [#7], [#8])

[Unreleased]: https://github.com/DigHuang/SoftLive/compare/v0.0.3...HEAD
[0.0.3]: https://github.com/DigHuang/SoftLive/compare/v0.0.2...v0.0.3
[0.0.2]: https://github.com/DigHuang/SoftLive/compare/v0.0.1...v0.0.2
[0.0.1]: https://github.com/DigHuang/SoftLive/releases/tag/v0.0.1
[#1]: https://github.com/DigHuang/SoftLive/pull/1
[#2]: https://github.com/DigHuang/SoftLive/pull/2
[#5]: https://github.com/DigHuang/SoftLive/pull/5
[#6]: https://github.com/DigHuang/SoftLive/pull/6
[#7]: https://github.com/DigHuang/SoftLive/pull/7
[#8]: https://github.com/DigHuang/SoftLive/pull/8
[#9]: https://github.com/DigHuang/SoftLive/pull/9
[#10]: https://github.com/DigHuang/SoftLive/pull/10
[#14]: https://github.com/DigHuang/SoftLive/pull/14
[#15]: https://github.com/DigHuang/SoftLive/pull/15
[#16]: https://github.com/DigHuang/SoftLive/pull/16
[#17]: https://github.com/DigHuang/SoftLive/pull/17
[#18]: https://github.com/DigHuang/SoftLive/pull/18
[#19]: https://github.com/DigHuang/SoftLive/pull/19
[#21]: https://github.com/DigHuang/SoftLive/pull/21
[#22]: https://github.com/DigHuang/SoftLive/pull/22
[#23]: https://github.com/DigHuang/SoftLive/pull/23
[#24]: https://github.com/DigHuang/SoftLive/pull/24
[#25]: https://github.com/DigHuang/SoftLive/pull/25
[#26]: https://github.com/DigHuang/SoftLive/pull/26
[#27]: https://github.com/DigHuang/SoftLive/pull/27
[#28]: https://github.com/DigHuang/SoftLive/pull/28
