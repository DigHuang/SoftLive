import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Action produced by matching a raw HID keyboard event against macOS system screenshot shortcuts.
nonisolated enum ShotSystemHotkeyAction: Equatable, Sendable {
    case triggerSoftLiveShot
    case triggerSoftLiveRecord
    case suppress
}

/// Opt-in HID event tap (`CGEventTap`) that suppresses macOS built-in screenshot shortcuts (`⌘⇧3/4/5`, `⌃⌘⇧3/4`)
/// while SoftLive is running, routing `⌘⇧4` to Shot capture and `⌘⇧5` to Shot screen recording.
/// Leaves `com.apple.symbolichotkeys` untouched so macOS shortcuts restore atomically on quit or crash.
final class ShotSystemHotkeyInterceptor {
    private var machPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var swallowedKeyCodes: Set<Int64> = []
    private let onTriggerSoftLiveShot: () -> Void
    private let onTriggerSoftLiveRecord: () -> Void

    init(
        onTriggerSoftLiveShot: @escaping () -> Void,
        onTriggerSoftLiveRecord: @escaping () -> Void
    ) {
        self.onTriggerSoftLiveShot = onTriggerSoftLiveShot
        self.onTriggerSoftLiveRecord = onTriggerSoftLiveRecord
    }

    isolated deinit {
        stop()
    }

    static func hasAccessibilityPermission() -> Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    static func requestAccessibilityPermission() -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    static func openAccessibilitySettings() {
        ShotSystemSettings.open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    /// Pure shortcut matcher for macOS built-in screenshot chords (`⌘⇧3/4/5` and `⌃⌘⇧3/4`).
    nonisolated static func match(keyCode: Int64, flags: CGEventFlags) -> ShotSystemHotkeyAction? {
        let relevantModifiers: CGEventFlags = [.maskCommand, .maskShift, .maskControl, .maskAlternate]
        let mods = flags.intersection(relevantModifiers)

        if mods == [.maskCommand, .maskShift] {
            switch keyCode {
            case 21: return .triggerSoftLiveShot   // ANSI 4 (`⌘⇧4`)
            case 23: return .triggerSoftLiveRecord // ANSI 5 (`⌘⇧5`)
            case 20: return .suppress              // ANSI 3 (`⌘⇧3`)
            default: return nil
            }
        }

        if mods == [.maskControl, .maskCommand, .maskShift] {
            switch keyCode {
            case 20, 21: return .suppress        // `⌃⌘⇧3`, `⌃⌘⇧4`
            default: return nil
            }
        }

        return nil
    }

    @discardableResult
    func start(verifiedTrusted: Bool = false) -> Bool {
        if machPort != nil {
            return true
        }
        guard verifiedTrusted || Self.hasAccessibilityPermission() else {
            return false
        }

        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: Self.eventTapCallback,
            userInfo: userInfo
        ) else {
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port)
            return false
        }

        machPort = port
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return true
    }

    func stop() {
        if let port = machPort {
            CGEvent.tapEnable(tap: port, enable: false)
            if let source = runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
            CFMachPortInvalidate(port)
        }
        runLoopSource = nil
        machPort = nil
        swallowedKeyCodes.removeAll()
    }

    private static let eventTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo else {
            return Unmanaged.passUnretained(event)
        }
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        let isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let interceptor = Unmanaged<ShotSystemHotkeyInterceptor>.fromOpaque(userInfo).takeUnretainedValue()
        let shouldSwallow = MainActor.assumeIsolated {
            interceptor.handleEvent(type: type, keyCode: keyCode, flags: flags, isAutoRepeat: isAutoRepeat)
        }
        return shouldSwallow ? nil : Unmanaged.passUnretained(event)
    }

    /// Returns `true` to swallow the event, `false` to pass it through.
    private func handleEvent(
        type: CGEventType,
        keyCode: Int64,
        flags: CGEventFlags,
        isAutoRepeat: Bool
    ) -> Bool {
        if type == .tapDisabledByTimeout {
            if let machPort {
                CGEvent.tapEnable(tap: machPort, enable: true)
            }
            swallowedKeyCodes.removeAll()
            return false
        }

        if type == .tapDisabledByUserInput {
            swallowedKeyCodes.removeAll()
            return false
        }

        if type == .keyUp {
            return swallowedKeyCodes.remove(keyCode) != nil
        }

        guard type == .keyDown,
              let action = Self.match(keyCode: keyCode, flags: flags)
        else {
            return false
        }

        swallowedKeyCodes.insert(keyCode)
        if !isAutoRepeat {
            switch action {
            case .triggerSoftLiveShot, .triggerSoftLiveRecord:
                let isRecord = action == .triggerSoftLiveRecord
                // Return from the HID tap in microseconds and trigger capture on the next main-actor turn.
                Task { [weak self] in
                    guard let self, self.machPort != nil else { return }
                    if isRecord {
                        self.onTriggerSoftLiveRecord()
                    } else {
                        self.onTriggerSoftLiveShot()
                    }
                }
            case .suppress:
                break
            }
        }
        return true
    }
}
