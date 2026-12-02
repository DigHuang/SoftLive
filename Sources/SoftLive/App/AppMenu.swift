import AppKit
import KeyboardShortcuts
import Observation

@objc private protocol EditMenuActions {
    func undo(_ sender: Any?)
    func redo(_ sender: Any?)
}

/// Compact quick-action menu shown from status items and by right-clicking desktop panels,
/// plus the application's standard `NSApp.mainMenu` for global keyboard shortcuts (`⌘Q`, `⌘W`, `⌘M`, `⌘,`, Edit responder actions).
final class AppMenu: NSObject, NSMenuDelegate {
    private static let offsetStep: TimeInterval = 0.5
    private static let maxTrackTitleLength = 22

    let menu = NSMenu()
    var onOpenControlCenter: ((ControlCenterSection?) -> Void)?
    var onQuit: () -> Void = { NSApp.terminate(nil) }
    private let model: PlaybackModel
    private let preferences: Preferences
    private let shotController: ShotController?
    private var actions: [() -> Void] = []
    private var mainMenuUpdaters: [() -> Void] = []
    private var languageTask: Task<Void, Never>?

    init(
        model: PlaybackModel,
        preferences: Preferences,
        shotController: ShotController? = nil,
        onOpenControlCenter: ((ControlCenterSection?) -> Void)? = nil
    ) {
        self.model = model
        self.preferences = preferences
        self.shotController = shotController
        self.onOpenControlCenter = onOpenControlCenter
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
        languageTask = Task { [weak self] in
            for await _ in Observations({ L10n.resolved }) {
                self?.refreshMainMenuTitles()
            }
        }
    }

    isolated deinit {
        languageTask?.cancel()
    }

    /// Builds the application `mainMenu` so standard App (`⌘,`, `⌘H`, `⌘Q`), Edit (`⌘Z`, `⇧⌘Z`, `⌘X`, `⌘C`, `⌘V`, `⌘A`),
    /// and Window (`⌘W`, `⌘M`, `⌘1–5`) shortcuts work across key windows, inline text fields, and VisionKit Live Text.
    func makeMainMenu() -> NSMenu {
        _ = NSApplication.shared
        let mainMenu = NSMenu()
        mainMenuUpdaters.removeAll()

        let appRootItem = NSMenuItem()
        mainMenu.addItem(appRootItem)
        let appSubmenu = NSMenu(title: "SoftLive")
        appSubmenu.delegate = self
        let settingsItem = NSMenuItem(
            title: L10n.tr("配置中心…", "Control Center…"),
            action: #selector(openControlCenterFromShortcut(_:)),
            keyEquivalent: ","
        )
        settingsItem.target = self
        appSubmenu.addItem(settingsItem)
        appSubmenu.addItem(.separator())
        let hideItem = appSubmenu.addItem(
            withTitle: L10n.tr("隐藏 SoftLive", "Hide SoftLive"),
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        let quitItem = NSMenuItem(
            title: L10n.tr("退出 SoftLive", "Quit SoftLive"),
            action: #selector(quitFromShortcut(_:)),
            keyEquivalent: "q"
        )
        quitItem.target = self
        appSubmenu.addItem(quitItem)
        appRootItem.submenu = appSubmenu

        let editRootItem = NSMenuItem()
        mainMenu.addItem(editRootItem)
        let editSubmenu = NSMenu(title: L10n.tr("编辑", "Edit"))
        editSubmenu.delegate = self
        let undoItem = editSubmenu.addItem(
            withTitle: L10n.tr("撤销", "Undo"),
            action: #selector(EditMenuActions.undo(_:)),
            keyEquivalent: "z"
        )
        let redoItem = editSubmenu.addItem(
            withTitle: L10n.tr("重做", "Redo"),
            action: #selector(EditMenuActions.redo(_:)),
            keyEquivalent: "z"
        )
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editSubmenu.addItem(.separator())
        let cutItem = editSubmenu.addItem(
            withTitle: L10n.tr("剪切", "Cut"),
            action: #selector(NSText.cut(_:)),
            keyEquivalent: "x"
        )
        let copyItem = editSubmenu.addItem(
            withTitle: L10n.tr("复制", "Copy"),
            action: #selector(NSText.copy(_:)),
            keyEquivalent: "c"
        )
        let pasteItem = editSubmenu.addItem(
            withTitle: L10n.tr("粘贴", "Paste"),
            action: #selector(NSText.paste(_:)),
            keyEquivalent: "v"
        )
        let selectAllItem = editSubmenu.addItem(
            withTitle: L10n.tr("全选", "Select All"),
            action: #selector(NSText.selectAll(_:)),
            keyEquivalent: "a"
        )
        editRootItem.submenu = editSubmenu

        let windowRootItem = NSMenuItem()
        mainMenu.addItem(windowRootItem)
        let windowSubmenu = NSMenu(title: L10n.tr("窗口", "Window"))
        windowSubmenu.delegate = self
        let closeItem = windowSubmenu.addItem(
            withTitle: L10n.tr("关闭窗口", "Close Window"),
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )
        let minimizeItem = windowSubmenu.addItem(
            withTitle: L10n.tr("最小化", "Minimize"),
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        )
        windowSubmenu.addItem(.separator())
        var tabItems: [(ControlCenterSection, NSMenuItem)] = []
        for (index, section) in ControlCenterSection.allCases.enumerated() {
            let tabItem = NSMenuItem(
                title: section.title,
                action: #selector(openSectionFromShortcut(_:)),
                keyEquivalent: "\(index + 1)"
            )
            tabItem.tag = index
            tabItem.target = self
            windowSubmenu.addItem(tabItem)
            tabItems.append((section, tabItem))
        }
        windowRootItem.submenu = windowSubmenu

        mainMenuUpdaters.append {
            [
                weak settingsItem, weak hideItem, weak quitItem,
                weak editSubmenu, weak undoItem, weak redoItem, weak cutItem, weak copyItem, weak pasteItem, weak selectAllItem,
                weak windowSubmenu, weak closeItem, weak minimizeItem,
            ] in
            settingsItem?.title = L10n.tr("配置中心…", "Control Center…")
            hideItem?.title = L10n.tr("隐藏 SoftLive", "Hide SoftLive")
            quitItem?.title = L10n.tr("退出 SoftLive", "Quit SoftLive")
            editSubmenu?.title = L10n.tr("编辑", "Edit")
            undoItem?.title = L10n.tr("撤销", "Undo")
            redoItem?.title = L10n.tr("重做", "Redo")
            cutItem?.title = L10n.tr("剪切", "Cut")
            copyItem?.title = L10n.tr("复制", "Copy")
            pasteItem?.title = L10n.tr("粘贴", "Paste")
            selectAllItem?.title = L10n.tr("全选", "Select All")
            windowSubmenu?.title = L10n.tr("窗口", "Window")
            closeItem?.title = L10n.tr("关闭窗口", "Close Window")
            minimizeItem?.title = L10n.tr("最小化", "Minimize")
        }
        for (section, item) in tabItems {
            mainMenuUpdaters.append { [weak item] in
                item?.title = section.title
            }
        }

        return mainMenu
    }

    private func refreshMainMenuTitles() {
        for update in mainMenuUpdaters {
            update()
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else {
            refreshMainMenuTitles()
            return
        }
        menu.removeAllItems()
        actions.removeAll()

        if let track = model.playback?.track {
            let raw = track.artist.isEmpty ? track.title : "\(track.title) — \(track.artist)"
            menu.addItem(info(Self.truncated(raw, limit: Self.maxTrackTitleLength)))
        } else {
            menu.addItem(info(L10n.tr("暂未播放", "Not Playing")))
        }
        menu.addItem(.separator())

        menu.addItem(item(L10n.tr("桌面歌词", "Desktop Lyrics"), isOn: preferences.showsDesktopLyrics) { [preferences] in
            preferences.showsDesktopLyrics.toggle()
        })
        menu.addItem(item(L10n.tr("锁定桌面歌词", "Lock Desktop Lyrics"), isOn: preferences.desktopLyricsLocked) { [preferences] in
            preferences.desktopLyricsLocked.toggle()
        })
        menu.addItem(item(L10n.tr("桌面组件", "Desktop Widget"), isOn: preferences.showsDesktopWidget) { [preferences] in
            preferences.showsDesktopWidget.toggle()
        })
        menu.addItem(item(L10n.tr("演示舞台", "Stage Window"), isOn: preferences.showsStageWindow) { [preferences] in
            preferences.showsStageWindow.toggle()
        })

        let hasLyrics = model.lyrics != nil
        let offsetSubmenu = NSMenu()
        offsetSubmenu.autoenablesItems = false
        offsetSubmenu.addItem(item(L10n.tr("提前 0.5 秒", "Earlier +0.5s"), isEnabled: hasLyrics) { [model] in
            model.offset += Self.offsetStep
        })
        offsetSubmenu.addItem(item(L10n.tr("延后 0.5 秒", "Later -0.5s"), isEnabled: hasLyrics) { [model] in
            model.offset -= Self.offsetStep
        })
        offsetSubmenu.addItem(.separator())
        let offsetText = String(format: "%+.1fs", model.offset)
        offsetSubmenu.addItem(item(L10n.tr("重置偏移（\(offsetText)）", "Reset (\(offsetText))"), isEnabled: model.offset != 0) { [model] in
            model.offset = 0
        })
        let offsetItem = NSMenuItem(
            title: L10n.tr("歌词偏移", "Lyrics Offset"),
            action: nil,
            keyEquivalent: ""
        )
        offsetItem.isEnabled = hasLyrics
        offsetItem.submenu = offsetSubmenu
        menu.addItem(offsetItem)

        if let shotController {
            menu.addItem(.separator())
            let shotSubmenu = NSMenu()
            shotSubmenu.autoenablesItems = false

            let recordingState = shotController.recordingState
            let canStartScreenshot = !recordingState.isActiveSession

            let areaItem = item(
                L10n.tr("区域 / 窗口截图", "Area / Window Capture"),
                isEnabled: canStartScreenshot
            ) { [shotController] in
                shotController.startCapture()
            }
            areaItem.setShortcut(for: .shotCaptureArea)
            shotSubmenu.addItem(areaItem)

            let recordItem: NSMenuItem = switch recordingState {
            case .idle:
                item(L10n.tr("屏幕录制", "Screen Recording"), isOn: false) { [shotController] in
                    shotController.startRecordingPreparation()
                }
            case .preparing:
                item(L10n.tr("取消录屏准备", "Cancel Recording Prep"), isOn: true) { [shotController] in
                    shotController.cancelRecordingPreparation()
                }
            case .recording, .paused:
                item(L10n.tr("停止录制", "Stop Recording"), isOn: true) { [shotController] in
                    shotController.stopRecording()
                }
            case .finalizing:
                item(L10n.tr("正在处理录屏…", "Finalizing Recording…"), isOn: false, isEnabled: false) {}
            }
            recordItem.setShortcut(for: .shotRecordScreen)
            shotSubmenu.addItem(recordItem)

            let repeatItem = item(
                L10n.tr("复用上次选区", "Repeat Last Selection"),
                isEnabled: canStartScreenshot && shotController.lastSelection != nil
            ) { [shotController] in
                shotController.repeatLastCapture()
            }
            repeatItem.setShortcut(for: .shotRepeatLast)
            shotSubmenu.addItem(repeatItem)

            let shotParent = NSMenuItem(title: "Shot", action: nil, keyEquivalent: "")
            shotParent.submenu = shotSubmenu
            menu.addItem(shotParent)
        }

        menu.addItem(.separator())

        menu.addItem(item(L10n.tr("配置中心…", "Control Center…"), key: ",") { [weak self] in
            self?.onOpenControlCenter?(nil)
        })
        menu.addItem(item(L10n.tr("退出 SoftLive", "Quit SoftLive"), key: "q") { [weak self] in
            self?.onQuit()
        })
    }

    private static func truncated(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }

    private func item(
        _ title: String, isOn: Bool? = nil, isEnabled: Bool = true, key: String = "", action: @escaping () -> Void
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(runAction(_:)), keyEquivalent: key)
        item.target = self
        item.tag = actions.count
        item.isEnabled = isEnabled
        if let isOn { item.state = isOn ? .on : .off }
        actions.append(action)
        return item
    }

    private func info(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func runAction(_ sender: NSMenuItem) {
        guard actions.indices.contains(sender.tag) else { return }
        actions[sender.tag]()
    }

    @objc private func openControlCenterFromShortcut(_ sender: Any?) {
        onOpenControlCenter?(nil)
    }

    @objc private func openSectionFromShortcut(_ sender: NSMenuItem) {
        let sections = ControlCenterSection.allCases
        guard sections.indices.contains(sender.tag) else { return }
        onOpenControlCenter?(sections[sender.tag])
    }

    @objc private func quitFromShortcut(_ sender: Any?) {
        onQuit()
    }
}
