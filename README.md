# SoftLive

<img src="Resources/Branding/app-icon.png" width="96" alt="SoftLive · Sync Frost Icon">

**English** | [简体中文](README.zh-CN.md)

[![CI](https://github.com/DigHuang/SoftLive/actions/workflows/ci.yml/badge.svg)](https://github.com/DigHuang/SoftLive/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/DigHuang/SoftLive)](https://github.com/DigHuang/SoftLive/releases)
![Platform](https://img.shields.io/badge/platform-macOS%2026%2B-blue)
![Swift](https://img.shields.io/badge/Swift-6.2%2B-F05138?logo=swift&logoColor=white)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

A native macOS app that displays real-time synced lyrics for **Apple Music** and **NetEase Cloud Music** across the menu bar, a floating desktop overlay, a desktop widget, and a standalone kinetic Stage Mode window — paired with a lightweight menu bar system monitor for **CPU, memory, SoC temperature, and network throughput**, a safe **Disk Cleaner & App Uninstaller**, and an on-demand **Shot** screenshot & screen recording tool.

- **Menu Bar Lyrics**: Displays the active lyric line in the menu bar with configurable max-width (`180 / 260 / 340 pt`) and automatic tail truncation; hides its status item when lyrics are turned off and the system monitor is active.
- **System Monitor**: Dedicated compact menu bar item (`52 × 22 pt` rate + bars or `20 × 22 pt` bars-only, with optional colored or monochrome template bars); click to expand a native **Liquid Glass** popover with 60-second sparklines, E/P-core and GPU load matrices, Top 10 processes (with two-step process termination), memory breakdown & swap, thermal sensors, system power (Watts), and fan RPM. Stops all sampling timers when disabled.
- **Desktop Floating Lyrics**: Always-on-top, non-activating, and click-through by default, with configurable font size (`22 / 26 / 30 pt`) and subline mode (translation-first, translation-only, or single-line); hold `⌘` and hover to reveal the glass backdrop, track title, `±0.5s` offset pills, and playback/lock/hide controls, with drag repositioning and double-click to skip tracks.
- **Desktop Widget**: Pinned above desktop icons and below normal application windows, with an artwork-tinted ambient aura. Collapses into a source selector card when idle, and expands with album artwork, track metadata, accent progress bar, and two-line karaoke lyrics during playback.
- **Stage Mode**: Standalone resizable window featuring **Luminous** and **Ink Trace** kinetic typography styles, artwork-driven aurora palette backgrounds, optional spark particles, a spinning vinyl interlude view, and double-click to skip tracks.
- **Desktop Configuration Center, Disk Cleaner & App Uninstaller**: Resizable split-view window (`Player`, `Monitor`, `Cleaner`, and `Shot` tabs plus `About` overview) accessible by reopening SoftLive, pressing `⌘,` from the menu, or clicking the settings button in the monitor popover. Includes a dual-mode, zero-permission **Cleaner** (`Junk & Caches` + `App Uninstaller` with Finder `.app` drag-and-drop and `Reset Data Only` support) that moves selected caches, stale build artifacts, and app leftovers to the macOS Trash.
- **Shot Screenshots & Recording**: On-demand `ScreenCaptureKit` capture and `SCStream`/`AVAssetWriter` screen recording (zero idle windows, streams, or timers; no extra menu bar icon) triggered via global shortcuts (default `⌘⇧1` / `⌘⇧2` / `⌘⇧6`, presets, or opt-in runtime interception of macOS `⌘⇧3/4/5`), the right-click `Shot` submenu, or Control Center. Screenshots include a pixel magnifier & color picker (`C` / `⇧C`), 10 drift-free vector & privacy annotations, real-time 1:1 Beautify backdrops, desktop pinned shots, Studio re-edit, and automatic `VisionKit` Live Text selection; recordings support area/window/full-screen/last-area capture, system audio & on-demand microphone, pause/resume, optional click ripples, keystroke HUD, and zero-Finder-mutation desktop icon hiding, flowing into unified Quick Access cards (inline muted playback, drag-out, one-click MP4 ↔ GIF conversion) and a filmstrip Trim & Export window.
- **Word-by-Word Sync**: Supports NetEase YRC word-by-word karaoke fill (falling back to line-by-line LRC), bilingual translation alignment, breathing interlude indicators, and manual `±0.5s` offset calibration per track.
- **Core Native**: Built with Swift 6.2, SwiftPM, AppKit, and SwiftUI; core capture, monitoring, cleaning, and rendering are 100% native, with MIT-licensed [`KeyboardShortcuts`](https://github.com/sindresorhus/KeyboardShortcuts) used solely for Shot global hotkeys. Requires **macOS 26+**.

## Build & Run

```bash
Scripts/build-app.sh --run
```

Builds `build/SoftLive.app` and restarts SoftLive. Omit `--run` to package without launching; to verify a Release build without replacing the running app bundle:

```bash
swift build -c release
```

Run the full test suite:

```bash
swift test
```

Apple Music requires granting **Automation → Music** permission on first launch; NetEase Cloud Music requires no system permissions. Shot requests **Screen Recording** permission on demand when capturing or recording, optional **Microphone** permission only when microphone recording is enabled, and optional **Accessibility** permission only if you enable runtime interception of macOS screenshot shortcuts (`⌘⇧3/4/5`) or the Keystroke HUD.

> [!NOTE]
> macOS binds Automation, Screen Recording, Microphone, and Accessibility permissions to the app's code signature. Because default ad-hoc signatures change on rebuild, you may be prompted again after rebuilding. Pass a stable signing identity to preserve permissions across builds:
> `SIGN_IDENTITY="Apple Development: …" Scripts/build-app.sh` (list available identities with `security find-identity -p codesigning`).

## Documentation

| Document | Description |
| --- | --- |
| [Changelog](CHANGELOG.md) ([中文](CHANGELOG.zh-CN.md)) | Version history, new features, performance improvements, and bug fixes |
| [AGENTS.md](AGENTS.md) | Developer entry point, directory structure, commands, and validation rules |
| [Requirements](docs/requirements.md) | Goals, acceptance criteria, non-goals, and pending verification items |
| [Subsystem Reference](docs/subsystems/README.md) | Architecture, data sources, runtime paths, and measured constraints |
| [Code Standards](docs/code-standards.md) | Coding and code-review standards |
| [Branding Assets](Resources/Branding/README.md) | Sync Frost icon sources and packaging commands |
| [Contributing](.github/CONTRIBUTING.md) ([中文](.github/CONTRIBUTING.zh-CN.md)) | Local development workflow, core boundaries, and PR guidelines |
| [Security Policy](.github/SECURITY.md) ([中文](.github/SECURITY.zh-CN.md)) | Permission model, privacy boundaries, and private vulnerability reporting |
| [LESSONS.md](LESSONS.md) | Engineering postmortems and rules derived from past bugs |

## Known Limitations

- **NetEase seek sync has a ~1–2s delay.** The NetEase client flushes whole-second progress records to disk roughly every 2 seconds; SoftLive converges immediately once the record lands. See [NetEase Source](docs/subsystems/netease.md).
- **Relies on NetEase private local storage formats.** Client updates may change cache naming or LevelDB encryption; fallback behavior is documented in [NetEase Source](docs/subsystems/netease.md).
- **macOS may hide menu bar items when crowded by the notch.** You can always access the main menu by right-clicking the unlocked desktop lyrics, desktop widget, or Stage Mode window, or by launching SoftLive again.
- **Word-by-word timing requires NetEase YRC data.** Not every track on NetEase has YRC timing, and LRCLIB provides line-synced LRC only.
- **Verification scope.** End-to-end Apple Music playback, on-screen Liquid Glass appearance, and Stage Mode live CPU benchmarks have documented verification boundaries in [Requirements](docs/requirements.md#待验证); dual-window desktop karaoke is measured at `0–0.8% CPU` in [UI & Rendering](docs/subsystems/ui.md#约束与失败行为).

## Acknowledgments

- **NetEase `lastPlaying` decoding**: [CloudLyrics-for-macOS](https://github.com/hellomyonly55/CloudLyrics-for-macOS).
- **Lyrics providers**: NetEase Cloud Music, [LRCLIB](https://lrclib.net).

## License

[MIT](LICENSE)
