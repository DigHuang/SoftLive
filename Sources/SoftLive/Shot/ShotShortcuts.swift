import AppKit
import Foundation
import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    /// Capture a region or highlighted window (interactive overlay with magnifier, color picker, inline tools, and automatic Live Text).
    static let shotCaptureArea = Self(
        "shotCaptureArea",
        initial: .init(.one, modifiers: [.command, .shift])
    )

    /// Start interactive screen recording (region, window, or full display) into MP4 or GIF.
    static let shotRecordScreen = Self(
        "shotRecordScreen",
        initial: .init(.two, modifiers: [.command, .shift])
    )

    /// Start vertical scrolling long-screenshot capture (select scrollable region/element, then scroll to stitch).
    static let shotScrollCapture = Self(
        "shotScrollCapture",
        initial: .init(.seven, modifiers: [.command, .shift])
    )

    /// Re-capture the previous selection bounds without re-opening the overlay.
    static let shotRepeatLast = Self(
        "shotRepeatLast",
        initial: .init(.six, modifiers: [.command, .shift])
    )
}

/// Curated global shortcut bundles for Shot actions.
enum ShotShortcutPreset: String, CaseIterable, Sendable {
    case macOSCompatible
    case leftHand
    case replaceSystem

    var displayName: String {
        switch self {
        case .macOSCompatible: L10n.tr("macOS 兼容", "macOS Safe")
        case .leftHand: L10n.tr("左手单手", "Left-Hand")
        case .replaceSystem: L10n.tr("接管系统 ⌘⇧4/5", "Replace ⌘⇧4/5")
        }
    }

    var summary: String {
        switch self {
        case .macOSCompatible: "⌘⇧1 · ⌘⇧2 · ⌘⇧7 · ⌘⇧6"
        case .leftHand: "⌥A · ⌥S · ⌥D · ⌥R"
        case .replaceSystem: "⌘⇧4 · ⌘⇧5 · ⌘⇧7 · ⌘⇧6"
        }
    }

    var bindings: [(name: KeyboardShortcuts.Name, shortcut: KeyboardShortcuts.Shortcut)] {
        switch self {
        case .macOSCompatible:
            ShotShortcuts.allNames.compactMap { name in
                name.initialShortcut.map { (name, $0) }
            }
        case .leftHand:
            [
                (.shotCaptureArea, .init(.a, modifiers: [.option])),
                (.shotRecordScreen, .init(.s, modifiers: [.option])),
                (.shotScrollCapture, .init(.d, modifiers: [.option])),
                (.shotRepeatLast, .init(.r, modifiers: [.option])),
            ]
        case .replaceSystem:
            [
                (.shotCaptureArea, .init(.four, modifiers: [.command, .shift])),
                (.shotRecordScreen, .init(.five, modifiers: [.command, .shift])),
                (.shotScrollCapture, KeyboardShortcuts.Name.shotScrollCapture.initialShortcut ?? .init(.seven, modifiers: [.command, .shift])),
                (.shotRepeatLast, KeyboardShortcuts.Name.shotRepeatLast.initialShortcut ?? .init(.six, modifiers: [.command, .shift])),
            ]
        }
    }
}

/// Registry for Shot global keyboard shortcuts backed by `KeyboardShortcuts`.
enum ShotShortcuts {
    static let allNames: [KeyboardShortcuts.Name] = [
        .shotCaptureArea,
        .shotRecordScreen,
        .shotScrollCapture,
        .shotRepeatLast,
    ]

    static func apply(_ preset: ShotShortcutPreset) {
        for (name, shortcut) in preset.bindings {
            KeyboardShortcuts.setShortcut(shortcut, for: name)
        }
    }

    static func currentPreset() -> ShotShortcutPreset? {
        ShotShortcutPreset.allCases.first { preset in
            preset.bindings.allSatisfy { name, shortcut in
                KeyboardShortcuts.getShortcut(for: name) == shortcut
            }
        }
    }

    static func resetToDefaults() {
        KeyboardShortcuts.reset(allNames)
    }

    /// Opens macOS Keyboard Shortcuts settings so the user can uncheck native `⌘⇧4/5` before replacing them.
    static func openSystemScreenshotShortcutsSettings() {
        ShotSystemSettings.open("x-apple.systempreferences:com.apple.Keyboard-Settings.extension")
    }
}

enum ShotSystemSettings {
    static func open(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        NSWorkspace.shared.open(url)
    }
}
