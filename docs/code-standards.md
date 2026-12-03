# 代码规范

写代码和审查改动都以此为准。其中一部分来自用户的明确要求，一部分是 [LESSONS.md](../LESSONS.md) 里反复出现过的教训。
子系统行为的描述方式和更新规则，见 [子系统参考](subsystems/README.md)。

## 改动的内容

| 规则 | 审查时看什么 |
| --- | --- |
| 只做目标需要的改动，不写冗余逻辑，不留死代码。 | 每处行为变化都有理由；同一件事只有一份实现（例如文件监听统一用 `FileWatcher`，歌曲 JSON 统一用 `NetEaseSong`）。用户在第一版就提出过这个要求 |
| 遵守模块边界，避免反向依赖。 | 目录职责见 [AGENTS.md](../AGENTS.md#文件结构与职责)。播放器接入只产出 `PlaybackState`，`PlaybackModel` 负责来源选择、歌词与封面的编排；`Lyrics/` 不碰界面和播放器；`Monitor/` 拥有采样模型与控制接口，不依赖 `UI/` 定义的类型；界面通过模型的方法发起控制，不直接读取播放器存储或调用采样器 |
| 按职责组织文件，保持最小可见性。 | 相互独立的系统接口、排版计算与动画构建应能单独定位；紧密相关的小类型可以同文件。共享 helper 放在最低共同所属模块，不挂在无关类型上。不为分文件放宽整组 `private` 状态，不引入没有实际调用需求的协议或 target |
| 优先事件驱动，轮询必须有明确用途和启停条件。 | 播放进度靠锚点外推，切行用单次定时器，逐字效果用 Core Animation；播放器必要的进度校对与失联检测见 [播放与同步](subsystems/playback.md) 和 [网易云来源](subsystems/netease.md)。连续系统指标的周期与按需采样见 [系统监控](subsystems/monitor.md)，关闭功能时停止对应定时器 |
| 隐藏的界面不做后台工作，保留方式按使用频率选择。 | `NSHostingView` 在窗口 `orderOut` 或 `isHidden` 时仍会响应 `@Observable` 更新；隐藏面板里的位图渲染和 `TimelineView` 调度必须短路。频繁开关的详情弹窗保留视图树、隔离数据更新；配置中心等低频独立窗口关闭时可卸载渲染子树。固定尺寸面板的 `NSHostingView` 设 `sizingOptions = []` |
| 非激活悬浮面板（`.nonactivatingPanel`）的点击交互必须支持首击直达且不触发应用激活。 | 状态栏弹窗或桌面悬浮窗不得在左键点击时调用 `NSApp.activate()`（在刘海屏上切换前台菜单栏会导致状态栏图标跨刘海跳变）；宿主 `NSHostingView` 必须重写 `acceptsFirstMouse(for:) -> true`，且面板内的 SwiftUI 切换/按钮优先使用 `.contentShape(Rectangle()).onTapGesture`（避免 `NSApp.isActive == false` 时 `Button` 忽略首击） |
| 用 Swift 6.2 原生特性减少样板代码。 | `Package.swift` 已对 `SoftLive` 与 `SoftLiveTests` 开启 `.defaultIsolation(MainActor.self)`、`ExistentialAny`、`NonisolatedNonsendingByDefault` 与 `MemberImportVisibility`：不在类型和普通方法上重复标 `@MainActor`；协议存在类型显式写 `any`；跨模块扩展成员显式导入所属模块；需要析构清理时用 `isolated deinit`，不加 `nonisolated(unsafe)`；不可变弱引用用 `weak let`；并发后台工作用 `Task` + `@concurrent` 替代 `Task.detached` + `MainActor.run`；正则统一用 `static let` 原生 `Regex` 字面量，不用 `NSRegularExpression` 字符串桥接；本地文件 URL 构造与路径读取用 `URL(filePath:directoryHint:)` 和 `.path(percentEncoded: false)`（不用已弃用的 `URL(fileURLWithPath:)` / `URL.path`） |
| 不绕过系统权限。 | 不借用系统二进制的授权（例如用 `/usr/bin/perl` 加载 `mediaremote-adapter` 读 MediaRemote），不碰沙盒、TCC、账号或版权保护。读取一个 App 对**用户自己本地数据**做的混淆（例如网易云的 `lastPlaying`）可以，但只读 |
| 其他 App 的数据只读，其他 App 或外部数据格式的行为以本机真实样本实测为准，不能凭字面含义假设字段承诺。 | 不写网易云的数据库、缓存、LevelDB。在一个数据源或歌词/日志字段上建功能前，必须先用本机真实样本核对（例如：`historyTracks` 后台漏写/晚写、`IsRunningOutput` 暂停后恒为 `1`、网易云 LRC 空时间标签常在开唱后 `0.3–0.7s` 作为分段空行打点而非句尾、YRC 行头 `durationMs` 常跨间奏拉通到下一句起点），并将实测结论写进对应子系统页面 |
| 被动观察、读取状态与清理不能隐式启动其他 App。 | 绑定到正在运行的进程（例如按 PID 创建 `SBApplication`）；仅用户明确点击播放时，允许通过对应播放器的控制入口启动它 |
| 保留与改动无关的注释和文档注释。 | 代码注释用英文，文档用中文 |
| 视觉还原同时核对轮廓、材质和明暗衔接；局部反馈先锁定用户认可的区域。 | 用指定参考图做同尺寸对照。不能用整体渐变代替曲面，也不能用堆叠硬边和高光代替细节；收到局部修正意见时，只改目标区域，保留已认可部分 |

## 验证

| 规则 | 审查时看什么 |
| --- | --- |
| 跑全部测试。 | `swift test` 全部通过。纯逻辑（解析、判定、校准）都要有单元测试，用例尽量取自真实数据 |
| 新增或修改界面、品牌图标或交互入口后，必须运行 `Scripts/build-app.sh --run` 更新并重启本机 App，并在真实运行进程上核对所有窗口占位与交互。 | 界面、按钮、标签页切换、URL Scheme 唤起、状态栏弹窗或品牌资源改动后，不能只跑 `swift test` 或 `swift build -c release`；必须打包重启本机正在运行的 `SoftLive.app`，并抓取中英文界面画面肉眼核对：① `.fullSizeContentView` 窗口使用原生 `NSHostingView`（不子类化破坏全尺寸 backing）、显式绑定窗口高度并设 `alignment: .topLeading`，检查顶部/底部无裁切；② 多 Tab 切换时首组标题起点（`y = 28 pt`）、首张卡片上沿（`y = 50 pt`）与组间距（`18 pt`）保持零跳动；③ 卡片内同行文字与操作按钮在中英文下均不折行、不溢出右边界，分段器与列表行无冗余副文案截断；④ 核对应用图标（`BrandAssets.appIcon`）与无封面单色占位（`BrandAssets.syncTemplate`） |
| 改动界面或播放状态后，在真实场景下测 CPU。 | 同时开启桌面歌词和桌面组件，播放带逐字歌词的歌，用 `top` 测；需要定位时用 `sample`。目标：播放时 ≤ 1% |
| 性能结论注明适用场景，前后对比使用相同条件。 | 记录开启的窗口、播放状态、采样时长与启动后时点；已有桌面歌词数据不能外推到新增窗口或新渲染模式。测不了的写明测不了 |
| 写明验证到了什么、没验证到什么。 | 只验证过离屏渲染、没测到真实播放的，要写明。不能把推测写成结论 |
| 测试时不打扰用户。 | 不操作用户正在用的播放器（播放、暂停、切歌、音量）。必须操作时先说明，结束后恢复原状，并在回复里写明 |

## 文档

| 规则 | 审查时看什么 |
| --- | --- |
| 行为变了，在同一改动里更新对应子系统页面。 | 见 [子系统参考](subsystems/README.md) 的维护规则 |
| 需求变了，更新 [requirements.md](requirements.md)。 | 直接在原文上改，状态写现在的；过时的需求直接删掉 |
| 出了值得记住的错，写进 [LESSONS.md](../LESSONS.md)。 | 写成「规则 → 原因 → 证据」，并记录出现次数 |
| 变更日志在发版时集中整理，日常 PR 不改 CHANGELOG。 | 遵循 [Keep a Changelog 2.0.0](https://keepachangelog.com/en/2.0.0/)，仅维护英文版 [CHANGELOG.md](../CHANGELOG.md)；平时保持 `## [Unreleased]` 为空，发版前基于上一版本 tag 到 `HEAD` 的 Conventional Commits 提交历史一次汇总面向用户的摘要，文末只维护版本对比链接，不维护逐条 PR 链接表 |

## 分支与交付

| 规则 | 审查时看什么 |
| --- | --- |
| 独立任务使用独立分支，禁止直接向 `main` 提交；当前分支已有其他任务的工作或已合入时，从最新目标分支新建分支再提交 PR；切分支重新打包前核对本机运行版是否含未合入 `main` 的本地修复。 | 新任务开始前从最新 `origin/main` 新建独立分支并核对当前分支归属（不能仅检查是否有打开的 PR）；运行 `Scripts/build-app.sh --run` 覆盖本机 `build/SoftLive.app` 前，确认本地运行版包含的所有修复均已合入目标分支或迁移至当前分支 |
