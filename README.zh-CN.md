<p align="right">
  <a href="README.md">English</a> · <strong>简体中文</strong>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/banner-zh-dark.webp">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/banner-zh-light.webp">
    <img src="docs/assets/readme/banner-zh-light.webp" width="100%" alt="SoftLive — 专为 macOS 26 打造的原生菜单栏效率套件，集逐字歌词、系统监控、安全清理与 Shot 截图录屏于一体">
  </picture>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/hero-zh-dark.webp">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/hero-zh-light.webp">
    <img src="docs/assets/readme/hero-zh-light.webp" width="100%" alt="SoftLive macOS 26 桌面全景预览：菜单栏歌词、Liquid Glass 系统监控弹窗、桌面组件、悬浮歌词与桌面配置中心">
  </picture>
</p>

<p align="center">
  <a href="https://github.com/DigHuang/SoftLive/releases"><img src="https://img.shields.io/github/v/release/DigHuang/SoftLive?style=flat-square&color=0a84ff&label=Release" alt="最新版本"></a>
  <a href="https://github.com/DigHuang/SoftLive/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/DigHuang/SoftLive/ci.yml?style=flat-square&logo=githubactions&logoColor=white&label=CI" alt="CI"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/DigHuang/SoftLive?style=flat-square&color=2ea043&label=License" alt="MIT 许可证"></a>
</p>

<p align="center">
  <a href="#构建与运行">构建与运行</a> ·
  <a href="#核心模块">核心模块</a> ·
  <a href="#隐私与架构">隐私与架构</a> ·
  <a href="#快捷键">快捷键</a> ·
  <a href="#文档">文档</a>
</p>

<br>

**SoftLive** 将桌面歌词、菜单栏系统监控、空间清理与应用卸载、截图录屏四类高频工具收敛进一个持续维护的 **Swift 6.2 + AppKit + SwiftUI** 原生 **macOS 26+** 应用。零 Electron、零遥测上报、零 root 特权 Helper，未开启的功能在后台零唤醒、零采样开销。

<br>

<a id="构建与运行"></a>
<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/section-01-zh-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/section-01-zh-light.svg">
    <img src="docs/assets/readme/section-01-zh-light.svg" width="100%" alt="01 快速开始 — 一条命令原生构建并启动">
  </picture>
</p>

**环境要求：** macOS 26.0+（推荐 Apple Silicon 以获取完整 SoC 热力与功耗读数）以及 Swift 6.2+ / Xcode 26+。

```bash
git clone https://github.com/DigHuang/SoftLive.git
cd SoftLive
Scripts/build-app.sh --run
```

以 Release 模式打包 `build/SoftLive.app`、编译原生 macOS 26 Sync 霜光 `.icon` 图标工程、签名并自动重启 SoftLive（仅打包不启动时省略 `--run`）。

> [!TIP]
> **跨重建保留 macOS 系统授权：** macOS 将 TCC 权限与代码签名绑定。可在钥匙串中创建名为 **`SoftLive Local Sign`** 的本地自签名证书（`Scripts/build-app.sh` 会自动选用），或传入 `SIGN_IDENTITY="Apple Development: …" Scripts/build-app.sh --run`。

<br>

<a id="核心模块"></a>
<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/section-02-zh-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/section-02-zh-light.svg">
    <img src="docs/assets/readme/section-02-zh-light.svg" width="100%" alt="02 核心套件 — 四大原生模块，闲置零后台开销">
  </picture>
</p>

### 实时同步歌词

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/lyrics-dark.webp">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/lyrics-light.webp">
    <img src="docs/assets/readme/lyrics-light.webp" width="100%" alt="SoftLive 状态栏歌词、封面流光桌面组件与唤醒态悬浮歌词预览">
  </picture>
</p>

- **三端原生呈现：** 状态栏当前行（`180 / 260 / 340 pt`）、默认鼠标穿透的置顶**桌面悬浮歌词**（按住 `⌘` 移入唤醒曲目名、`±0.5s` 偏移微调与播控/锁定/隐藏按钮），以及位于桌面图标之上、应用窗口之下的封面流光**桌面组件**。
- **Core Animation 逐字填色：** 支持 **Apple Music** 与 **网易云音乐**，支持网易云 YRC 逐字高亮、LRC 与 [LRCLIB](https://lrclib.net) 回退、双语翻译对齐及长间奏呼吸指示器。
- **实测 `0–0.8%` CPU：** 双窗口同时播放逐字歌词的实测数据见 [界面与渲染](docs/subsystems/ui.md#约束与失败行为)；隐藏面板自动短路全部光栅化与定时器。

<br>

### Liquid Glass 系统监控

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/monitor-zh-dark.webp">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/monitor-zh-light.webp">
    <img src="docs/assets/readme/monitor-zh-light.webp" width="100%" alt="SoftLive Liquid Glass 系统监控 CPU、RAM、TMP 三分页与 52pt/20pt 状态栏样式预览">
  </picture>
</p>

- **双样式紧凑状态栏：** 支持 `52 × 22 pt`（实时网速 + 三柱）与 `20 × 22 pt`（仅三柱），可选单色模板或彩色柱，越过自定义告警阈值时自动高亮。
- **三页按需详情面板：** 不激活前台应用即可展开 **Liquid Glass** 弹窗，查看 60 秒趋势、能效/性能核与 GPU 负载矩阵、**Top 10 CPU/内存进程**（悬停原地 `结束 → 确认`）、内存构成与 Swap、SoC/SSD/电池热力、AppleSMC 整机功耗（Watts）与风扇转速（RPM）。
- **闲置零定时采样：** 弹窗展开时仅采样当前激活分页；关闭系统监控后立即停止全部定时器。

<br>

### 空间清理与应用卸载

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/cleaner-zh-dark.webp">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/cleaner-zh-light.webp">
    <img src="docs/assets/readme/cleaner-zh-light.webp" width="100%" alt="SoftLive 桌面配置中心空间清理页预览，含存储占比条与白名单缓存列表">
  </picture>
</p>

- **缓存与残留模式：** 基于 POSIX `fts_open(FTS_PHYSICAL)` 与硬链接去重，并发扫描应用缓存、开发工具与包缓存（Xcode、Homebrew、npm/pnpm/Yarn/Bun、SwiftPM、Cargo、pip/uv、Go、Gradle）、支持 monorepo 活跃判定的闲置构建产物与卸载残留。
- **应用卸载与仅清数据：** 自动关联 8 类 `~/Library` 残留文件，支持直接从 Finder 拖入 `.app`，可选择完整卸载或**保留 `.app` 本体仅重置数据**。
- **废纸篓安全回收、免完全磁盘权限：** 自动跳过运行中应用，所有确认条目统一移入 macOS 系统废纸篓。

<br>

### Shot 截图、滚动长截图与录屏

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/shot-zh-dark.webp">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/shot-zh-light.webp">
    <img src="docs/assets/readme/shot-zh-light.webp" width="100%" alt="SoftLive 配置中心 Shot 页、暗色霜光 10 类标注工具条与实时滚动长截图控制条预览">
  </picture>
</p>

- **冻结原地截图：** 局部 UI 元素智能吸附与滚轮层级扩缩、透明圆角独立窗口抠图、像素放大镜取色（`C` / `⇧C`）、10 类矢量与隐私标注、1:1 所见即所得**美化套壳**、桌面贴图、工作室再编辑与静默自动 **`VisionKit` Live Text** 选字。
- **实时纵向滚动长截图（`⌘⇧7`）：** 零光标 `SCStream` + 4× 盒滤波金字塔拼接（上限 `32,768 px`），自动去重不透明与毛玻璃吸顶/吸底栏，附侧边实时预览条、零额外权限手动滚动与可选辅助功能自动滚动。
- **原生录屏与裁剪工作室（`⌘⇧2`）：** 硬件加速 H.264/HEVC MP4（`30 / 60 fps`）与流式 O(1) 内存 GIF 录屏，支持区域/跟踪窗口/全屏、暂停继续、系统声音与按需麦克风、点击波纹、按键提示、零 Finder 改动隐藏桌面图标、悬浮拖出卡片与胶片条裁剪 — **不新增状态栏图标**，闲置零开销。

> [!NOTE]
> 按 `⌘,` 或再次打开 App 即可呼出自由缩放的**桌面配置中心**，支持免重启实时切换 `跟随系统 / 简体中文 / English`。以上界面图均由 SoftLive 真实 SwiftUI / AppKit 视图结合示例数据离屏渲染，真机验证边界见 [需求文档](docs/requirements.md#待验证)。

<br>

<a id="隐私与架构"></a>
<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/section-03-zh-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/section-03-zh-light.svg">
    <img src="docs/assets/readme/section-03-zh-light.svg" width="100%" alt="03 隐私与架构 — 最小权限与零特权架构设计">
  </picture>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/architecture-zh-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/architecture-zh-light.svg">
    <img src="docs/assets/readme/architecture-zh-light.svg" width="100%" alt="SoftLive 架构与最小权限边界图：四大原生 Swift 6.2 子系统对应严格只读、纯用户态、纯白名单与按需 TCC 边界">
  </picture>
</p>

| 功能模块 | 所需系统权限 | 申请时机 | 安全与隐私边界 |
| :--- | :--- | :--- | :--- |
| **网易云音乐歌词** | 无需权限 | — | 严格只读访问本地缓存、SQLite 与 LevelDB |
| **系统监控** | 无需权限 | — | 纯用户态 Mach、BSD、IOKit 与 AppleSMC 读取 |
| **空间清理与应用卸载** | 无需完全磁盘权限 | — | 纯白名单；`~/Documents` 与 `~/Downloads` 独立非阻塞二阶段扫描；统一移入废纸篓 |
| **Apple Music 歌词** | 自动化 → Music | 首次使用 Apple Music 时 | 标准 `ScriptingBridge`，绝不隐式拉起已退出的播放器 |
| **Shot 截图 / 长截图 / 录屏** | 屏幕录制 | 主动触发采集时按需申请 | 启动时不弹窗、闲置零采集流 |
| **Shot 麦克风录音** | 麦克风 | 主动勾选麦克风时按需申请 | GIF 录屏模式下自动关闭系统音频与麦克风采集 |
| **系统热键拦截 / 按键提示 / 自动滚动** | 辅助功能 | 仅手动开启对应增强项时 | 未授权时核心截图、手动长截图与选窗不受阻断 |

对外网络请求**仅**发生在向网易云音乐与 [LRCLIB](https://lrclib.net) 公开接口查询歌词与曲目元数据时。完整说明见 [安全策略](.github/SECURITY.zh-CN.md)。

<br>

<a id="快捷键"></a>
<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/section-04-zh-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/section-04-zh-light.svg">
    <img src="docs/assets/readme/section-04-zh-light.svg" width="100%" alt="04 参考速查 — 快捷键速查、架构文档与验证边界">
  </picture>
</p>

### 快捷键与手势

| 操作 | 默认键位 / 手势 | 说明 |
| :--- | :--- | :--- |
| 打开配置中心 / 切换分页 | <kbd>⌘</kbd> <kbd>,</kbd> · <kbd>⌘</kbd> <kbd>1</kbd>–<kbd>5</kbd> | 也可通过再次打开 SoftLive 或监控弹窗底栏齿轮打开 |
| 唤醒桌面悬浮歌词控制栏 | 按住 <kbd>⌘</kbd> + 悬停 | 展开霜光背景、曲目名与 `±0.5s` 偏移微调胶囊 |
| 切换下一首 | 双击 | 桌面组件与唤醒态悬浮歌词均支持 |
| Shot · 区域 / 窗口截图 | <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>1</kbd> | 滚轮扩缩局部 UI 层级；<kbd>C</kbd> / <kbd>⇧</kbd> <kbd>C</kbd> 复制像素色值 |
| Shot · 屏幕录制 | <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>2</kbd> | 支持区域、跟踪窗口、全屏与上次区域 |
| Shot · 滚动长截图 | <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>7</kbd> | 手动滚动零额外权限，可选辅助功能自动滚动 |
| Shot · 复用上次选区 | <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>6</kbd> | 一键沿用上一次截图区域 |
| 可选系统截屏热键拦截 | <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>3</kbd> / <kbd>4</kbd> / <kbd>5</kbd> | 默认关闭，运行期 `CGEventTap` 分流，绝不修改系统 plist |

<a id="文档"></a>
### 文档与架构

| 文档 | 内容说明 |
| :--- | :--- |
| [更新日志](CHANGELOG.md) | 遵循 Keep a Changelog 2.0.0 的版本演进记录 |
| [需求文档](docs/requirements.md) | 项目目标、验收标准、明确不做的事与待验证项 |
| [子系统参考](docs/subsystems/README.md) | 各子系统的职责、数据来源、运行路径与实测约束 |
| [代码规范](docs/code-standards.md) | Swift 6.2 编码约束、模块边界与验证要求 |
| [AGENTS.md](AGENTS.md) · [LESSONS.md](LESSONS.md) | 开发者入口、常用命令与真实故障复盘 |
| [品牌资源](Resources/Branding/README.md) | Sync 霜光 `.icon` 工程、矢量源文件与模板规范 |
| [参与贡献](.github/CONTRIBUTING.zh-CN.md) · [安全策略](.github/SECURITY.zh-CN.md) | PR 规范、隐私边界与安全漏洞私密报告 |

<details>
<summary><strong>开发与验证常用命令</strong></summary>

```bash
# 运行全部 Swift Testing 单元测试
swift test

# 仅验证 Release 编译，不替换当前运行的 build/SoftLive.app
swift build -c release

# 查看最近 10 分钟运行日志（zsh 中 log 为内置命令，需写全路径）
/usr/bin/log show --last 10m --info --predicate 'subsystem == "dev.softlive.SoftLive"' --style compact

# 测量当前 SoftLive 进程的 CPU、唤醒与内存占用
top -l 5 -s 1 -stats pid,cpu,idlew,mem -pid $(pgrep -x SoftLive)
```

</details>

<details>
<summary><strong>已知限制与验证边界</strong></summary>

- **网易云拖动进度约有 1–2 秒延迟：** 客户端本地进度记录为整数秒且约每 2 秒落盘一次，记录到达后即刻收敛（见 [网易云来源](docs/subsystems/netease.md)）。
- **依赖网易云私有本地格式：** 客户端更新可能变更缓存命名或 LevelDB 混淆方式，回退行为见 [网易云来源](docs/subsystems/netease.md)。
- **刘海屏菜单栏拥挤时可能被隐藏：** 右键未锁定的悬浮歌词或桌面组件，或再次打开 SoftLive 直接唤起配置中心。
- **逐字歌词依赖网易云 YRC 数据：** 无 YRC 曲目与 LRCLIB 来源平滑回退为逐行歌词。
- **验证边界：** Apple Music 完整播放流程、实际屏幕 Liquid Glass 呈现与授予权限后的 Shot 交互边界见 [需求文档](docs/requirements.md#待验证)；双窗口逐字歌词的 `0–0.8%` CPU 实测依据见 [界面与渲染](docs/subsystems/ui.md#约束与失败行为)。

</details>

---

<p align="center">
  <strong>参与贡献：</strong>欢迎提交 Issue 与 PR — 请先阅读 <a href=".github/CONTRIBUTING.zh-CN.md">贡献指南</a> 与 <a href=".github/CODE_OF_CONDUCT.md">行为准则</a>。<br>
  <strong>致谢：</strong><a href="https://github.com/hellomyonly55/CloudLyrics-for-macOS">CloudLyrics-for-macOS</a> · 网易云音乐 · <a href="https://lrclib.net">LRCLIB</a> · <a href="https://github.com/sindresorhus/KeyboardShortcuts">KeyboardShortcuts</a>（MIT）<br>
  <sub>基于 <a href="LICENSE">MIT 许可证</a> 开源 · 使用 Swift 6.2、AppKit 与 SwiftUI 为 macOS 26 原生打造</sub>
</p>
