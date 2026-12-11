<p align="right">
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/banner-dark.webp">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/banner-light.webp">
    <img src="docs/assets/readme/banner-light.webp" width="100%" alt="SoftLive — One native macOS 26 menu bar suite for synced lyrics, Liquid Glass telemetry, safe cleanup, and Shot capture">
  </picture>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/hero-dark.webp">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/hero-light.webp">
    <img src="docs/assets/readme/hero-light.webp" width="100%" alt="SoftLive macOS 26 desktop preview showing menu bar lyrics, Liquid Glass system monitor popover, desktop widget, floating lyrics, and Control Center">
  </picture>
</p>

<p align="center">
  <a href="https://github.com/DigHuang/SoftLive/releases"><img src="https://img.shields.io/github/v/release/DigHuang/SoftLive?style=flat-square&color=0a84ff&label=Release" alt="Latest Release"></a>
  <a href="https://github.com/DigHuang/SoftLive/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/DigHuang/SoftLive/ci.yml?style=flat-square&logo=githubactions&logoColor=white&label=CI" alt="CI"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/DigHuang/SoftLive?style=flat-square&color=2ea043&label=License" alt="MIT License"></a>
</p>

<p align="center">
  <a href="#quick-start">Quick Start</a> ·
  <a href="#modules">Modules</a> ·
  <a href="#privacy">Privacy &amp; Architecture</a> ·
  <a href="#shortcuts">Shortcuts</a> ·
  <a href="#documentation">Docs</a>
</p>

<br>

**SoftLive** replaces four separate Mac utilities — a lyrics overlay, a menu bar monitor, a disk cleaner, and a screenshot/recording tool — with one actively maintained, core-native **Swift 6.2 + AppKit + SwiftUI** app built exclusively for **macOS 26+**. No Electron, no telemetry, no privileged root helper, and zero background polling when a feature is off.

<br>

<a id="quick-start"></a>
<a id="build--run"></a>
<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/section-01-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/section-01-light.svg">
    <img src="docs/assets/readme/section-01-light.svg" width="100%" alt="01 Quick Start — Build and run natively in seconds">
  </picture>
</p>

**Requirements:** macOS 26.0+ (Apple Silicon recommended for full SoC/SMC telemetry) and Swift 6.2+ / Xcode 26+.

```bash
git clone https://github.com/DigHuang/SoftLive.git
cd SoftLive
Scripts/build-app.sh --run
```

Packages `build/SoftLive.app` in Release mode, compiles the native macOS 26 Sync Frost `.icon` bundle, signs the app, and launches SoftLive (omit `--run` to build without launching).

> [!TIP]
> **Preserve macOS permissions across rebuilds:** macOS ties TCC grants to code signatures. Create a local self-signed certificate named **`SoftLive Local Sign`** in Keychain Access (auto-selected by `Scripts/build-app.sh`), or pass `SIGN_IDENTITY="Apple Development: …" Scripts/build-app.sh --run`.

<br>

<a id="modules"></a>
<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/section-02-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/section-02-light.svg">
    <img src="docs/assets/readme/section-02-light.svg" width="100%" alt="02 Core Suite — Four native modules, zero idle overhead">
  </picture>
</p>

### Synced Lyrics

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/lyrics-dark.webp">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/lyrics-light.webp">
    <img src="docs/assets/readme/lyrics-light.webp" width="100%" alt="SoftLive synced lyrics across menu bar, artwork-tinted desktop widget, and awake frost floating overlay">
  </picture>
</p>

- **Three native surfaces:** Menu bar active line (`180 / 260 / 340 pt`), always-on-top click-through **Desktop Floating Lyrics** (hold `⌘` + hover to wake track info, `±0.5s` offset pills, and playback/lock/hide controls), and an artwork-aura **Desktop Widget** pinned above desktop icons and below normal windows.
- **Word-by-word Core Animation fill:** Supports **Apple Music** and **NetEase Cloud Music** with NetEase YRC word timing, LRC & [LRCLIB](https://lrclib.net) fallback, bilingual translation alignment, and breathing interlude indicators.
- **Measured `0–0.8%` CPU** with both desktop lyrics and desktop widget playing ([UI & Rendering](docs/subsystems/ui.md#约束与失败行为)); hidden surfaces short-circuit all rasterization and timers.

<br>

### Liquid Glass System Monitor

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/monitor-dark.webp">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/monitor-light.webp">
    <img src="docs/assets/readme/monitor-light.webp" width="100%" alt="SoftLive Liquid Glass System Monitor showing CPU, RAM, and TMP popovers plus 52pt and 20pt menu bar styles">
  </picture>
</p>

- **Compact menu bar telemetry:** Choose `52 × 22 pt` (upload/download rates + 3 bars) or `20 × 22 pt` (bars-only) in monochrome template or colored mode, highlighting automatically on custom alert thresholds.
- **Three on-demand detail tabs:** Non-activating **Liquid Glass** popover with 60-second sparklines, E/P-core & GPU matrices, **Top 10 CPU/RAM processes** (with in-place hover `Quit` → `Confirm`), memory composition & swap, SoC/SSD/battery thermals, AppleSMC power (Watts), and fan RPM.
- **Zero idle timers:** Only samples the visible tab while open and tears down every timer immediately when disabled.

<br>

### Disk Cleaner & App Uninstaller

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/cleaner-dark.webp">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/cleaner-light.webp">
    <img src="docs/assets/readme/cleaner-light.webp" width="100%" alt="SoftLive Control Center Cleaner showing storage summary and allowlisted developer caches">
  </picture>
</p>

- **Junk & Caches mode:** Concurrent POSIX `fts_open(FTS_PHYSICAL)` allowlist scan with hard-link inode deduplication across app caches, dev tool caches (Xcode, Homebrew, npm/pnpm/Yarn/Bun, SwiftPM, Cargo, pip/uv, Go, Gradle), monorepo-aware stale builds, and orphaned leftovers.
- **App Uninstaller & Reset Data Only:** Inspects 8 `~/Library` residual categories, supports Finder `.app` drag-and-drop, and lets you remove an app completely or **reset its data while keeping the `.app`**.
- **Trash-safe, zero Full Disk Access:** Skips running apps automatically and moves every confirmed selection to the macOS Trash.

<br>

### Shot — Screenshots, Scroll Capture & Recording

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/shot-dark.webp">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/shot-light.webp">
    <img src="docs/assets/readme/shot-light.webp" width="100%" alt="SoftLive Shot Control Center pane alongside Dark Frost 10-tool annotation toolbar and live vertical scrolling capture HUD">
  </picture>
</p>

- **Freeze-frame screenshots:** Local UI element detection with scroll-wheel hierarchy resizing, transparent rounded window cutouts, pixel magnifier (`C` / `⇧C`), 10 vector & privacy annotations, 1:1 WYSIWYG **Beautify** backdrops, desktop pinned shots, Studio re-edit, and silent **`VisionKit` Live Text**.
- **Live vertical scrolling capture (`⌘⇧7`):** Zero-cursor `SCStream` + 4× box-filter pyramid stitcher (`32,768 px` cap) with opaque & frosted sticky bar deduplication, adaptive live side preview, zero-permission manual scroll, and optional Accessibility auto-scroll.
- **Screen recording & Trim Studio (`⌘⇧2`):** Hardware H.264/HEVC MP4 (`30 / 60 fps`) and streaming O(1)-memory GIF capture across area, tracked window, or full screen with Pause/Resume, system audio & on-demand mic, click ripples, keystroke HUD, zero-Finder-mutation desktop icon hiding, Quick Access drag-out cards, and filmstrip trimming — with **no extra menu bar icon** and zero idle overhead.

> [!NOTE]
> Open the resizable split-view **Control Center** (`⌘,`) to configure all four modules or switch UI language live (`System / English / 简体中文`) without restarting. Visual previews above are rendered directly from SoftLive's native SwiftUI & AppKit views with sample telemetry and lyrics; see [Requirements](docs/requirements.md#待验证) for on-screen verification boundaries.

<br>

<a id="privacy"></a>
<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/section-03-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/section-03-light.svg">
    <img src="docs/assets/readme/section-03-light.svg" width="100%" alt="03 Privacy and Architecture — Least privilege by construction">
  </picture>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/architecture-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/architecture-light.svg">
    <img src="docs/assets/readme/architecture-light.svg" width="100%" alt="SoftLive architecture mapping four native Swift 6.2 subsystems to strict read-only, user-space, allowlist, and on-demand TCC boundaries">
  </picture>
</p>

| Module | System Permission | Requested | Guarantee |
| :--- | :--- | :--- | :--- |
| **NetEase Cloud Music** | None | — | Strictly read-only local cache, SQLite & LevelDB access |
| **System Monitor** | None | — | Unprivileged user-space Mach, BSD, IOKit & AppleSMC reads |
| **Disk Cleaner & Uninstaller** | None *(Zero FDA)* | — | Allowlist-only; `~/Documents` & `~/Downloads` run as non-blocking Stage 2; moves to Trash |
| **Apple Music** | Automation → Music | First launch (if used) | Standard `ScriptingBridge`; never launches a quit player |
| **Shot Capture & Recording** | Screen Recording | On-demand when triggered | Never prompted on launch; zero idle streams |
| **Shot Microphone** | Microphone | On-demand when enabled | Automatically disabled in GIF recording mode |
| **System Interception / HUD / Auto-Scroll** | Accessibility | Optional, opt-in only | Core screenshots, manual scroll & window snap work without it |

Outbound requests go **only** to public NetEase Cloud Music and [LRCLIB](https://lrclib.net) endpoints for lyrics and metadata. Full details in [Security Policy](.github/SECURITY.md).

<br>

<a id="reference"></a>
<a id="shortcuts"></a>
<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/section-04-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/readme/section-04-light.svg">
    <img src="docs/assets/readme/section-04-light.svg" width="100%" alt="04 Reference — Shortcuts, docs, and verification scope">
  </picture>
</p>

### Shortcuts & Gestures

| Action | Default Binding | Notes |
| :--- | :--- | :--- |
| Control Center / Switch Tabs | <kbd>⌘</kbd> <kbd>,</kbd> · <kbd>⌘</kbd> <kbd>1</kbd>–<kbd>5</kbd> | Also opens by reopening SoftLive or clicking the popover gear |
| Wake Floating Lyrics Controls | Hold <kbd>⌘</kbd> + Hover | Reveals frost backdrop, track title & `±0.5s` offset pills |
| Skip to Next Track | Double-Click | Works on Desktop Widget and awake Floating Lyrics |
| Shot · Area / Window Capture | <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>1</kbd> | Scroll wheel resizes UI hierarchy; <kbd>C</kbd> / <kbd>⇧</kbd> <kbd>C</kbd> copies pixel color |
| Shot · Screen Recording | <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>2</kbd> | Area, tracked window, full screen, or repeat last |
| Shot · Scrolling Capture | <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>7</kbd> | Zero-permission manual scroll or optional auto-scroll |
| Shot · Repeat Last Selection | <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>6</kbd> | Reuses previous bounds immediately |
| Optional System Interception | <kbd>⌘</kbd> <kbd>⇧</kbd> <kbd>3</kbd> / <kbd>4</kbd> / <kbd>5</kbd> | Opt-in runtime `CGEventTap` (off by default; never mutates system plists) |

<a id="documentation"></a>
### Documentation

| Document | Scope |
| :--- | :--- |
| [Changelog](CHANGELOG.md) | Release history (Keep a Changelog 2.0.0) |
| [Requirements](docs/requirements.md) | Goals, acceptance criteria, non-goals, and verification status |
| [Subsystem Reference](docs/subsystems/README.md) | Architecture, data sources, runtime paths, and measured constraints |
| [Code Standards](docs/code-standards.md) | Swift 6.2 conventions, module boundaries, and validation rules |
| [AGENTS.md](AGENTS.md) · [LESSONS.md](LESSONS.md) | Developer entry point, commands, and engineering postmortems |
| [Branding Assets](Resources/Branding/README.md) | Sync Frost `.icon` bundle, vector sources, and template specs |
| [Contributing](.github/CONTRIBUTING.md) · [Security](.github/SECURITY.md) | PR guidelines, privacy boundaries, and vulnerability reporting |

<details>
<summary><strong>Developer &amp; Verification Commands</strong></summary>

```bash
# Run the full Swift Testing suite
swift test

# Verify Release compilation without replacing build/SoftLive.app
swift build -c release

# Inspect recent runtime logs (use full /usr/bin/log path in zsh)
/usr/bin/log show --last 10m --info --predicate 'subsystem == "dev.softlive.SoftLive"' --style compact

# Measure live CPU & memory of SoftLive
top -l 5 -s 1 -stats pid,cpu,idlew,mem -pid $(pgrep -x SoftLive)
```

</details>

<details>
<summary><strong>Known Limitations &amp; Verification Scope</strong></summary>

- **NetEase seek sync (~1–2s delay):** The NetEase client flushes integer-second progress records roughly every 2 seconds; SoftLive converges once the record lands ([NetEase Source](docs/subsystems/netease.md)).
- **NetEase private local storage:** Client updates may change cache naming or LevelDB obfuscation; fallback paths are documented in [NetEase Source](docs/subsystems/netease.md).
- **Menu bar crowding on notch MacBooks:** Right-click unlocked floating lyrics or the desktop widget, or reopen SoftLive to access Control Center directly.
- **Word-by-word timing source:** Requires NetEase YRC data; tracks without YRC and LRCLIB matches display line-synced lyrics.
- **Verification scope:** End-to-end Apple Music playback, live on-screen Liquid Glass refraction, and TCC-granted interactive Shot flows have documented boundaries in [Requirements](docs/requirements.md#待验证); dual-window karaoke CPU (`0–0.8%`) is measured in [UI & Rendering](docs/subsystems/ui.md#约束与失败行为).

</details>

---

<p align="center">
  <strong>Contributing:</strong> PRs &amp; issues welcome — see <a href=".github/CONTRIBUTING.md">Contributing Guide</a> &amp; <a href=".github/CODE_OF_CONDUCT.md">Code of Conduct</a>.<br>
  <strong>Acknowledgments:</strong> <a href="https://github.com/hellomyonly55/CloudLyrics-for-macOS">CloudLyrics-for-macOS</a> · NetEase Cloud Music · <a href="https://lrclib.net">LRCLIB</a> · <a href="https://github.com/sindresorhus/KeyboardShortcuts">KeyboardShortcuts</a> (MIT)<br>
  <sub>Released under the <a href="LICENSE">MIT License</a> · Built natively for macOS 26 with Swift 6.2, AppKit &amp; SwiftUI</sub>
</p>
