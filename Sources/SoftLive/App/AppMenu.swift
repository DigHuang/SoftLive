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
    private static let maxTrackTitleLength = 22

    let menu = NSMenu()
    var onQuit: () -> Void = { NSApp.terminate(nil) }
    private let onOpenControlCenter: ((ControlCenterSection?) -> Void)?
    private let model: PlaybackModel
    private let preferences: Preferences
    private let shotController: ShotController?
    private let virtualDisplayMonitor: VirtualDisplayMonitor?
    private var actions: [() -> Void] = []
    private var mainMenuUpdaters: [() -> Void] = []
    private var languageTask: Task<Void, Never>?

    init(
        model: PlaybackModel,
        preferences: Preferences,
        shotController: ShotController? = nil,
        virtualDisplayMonitor: VirtualDisplayMonitor? = nil,
        onOpenControlCenter: ((ControlCenterSection?) -> Void)? = nil
    ) {
        self.model = model
        self.preferences = preferences
        self.shotController = shotController
        self.virtualDisplayMonitor = virtualDisplayMonitor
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

        func localizedSubmenu(_ title: @escaping () -> String) -> NSMenu {
            let submenu = NSMenu(title: title())
            submenu.delegate = self
            mainMenuUpdaters.append { [weak submenu] in submenu?.title = title() }
            return submenu
        }

        func addLocalizedItem(
            to submenu: NSMenu,
            action: Selector,
            keyEquivalent: String = "",
            modifiers: NSEvent.ModifierFlags? = nil,
            target: AnyObject? = nil,
            tag: Int = 0,
            title: @escaping () -> String
        ) {
            let item = NSMenuItem(title: title(), action: action, keyEquivalent: keyEquivalent)
            if let modifiers {
                item.keyEquivalentModifierMask = modifiers
            }
            item.target = target
            item.tag = tag
            submenu.addItem(item)
            mainMenuUpdaters.append { [weak item] in item?.title = title() }
        }

        let appRootItem = NSMenuItem()
        mainMenu.addItem(appRootItem)
        let appSubmenu = NSMenu(title: "SoftLive")
        appSubmenu.delegate = self
        addLocalizedItem(
            to: appSubmenu,
            action: #selector(openControlCenterFromShortcut(_:)),
            keyEquivalent: ",",
            target: self
        ) { L10n.tr("配置中心…", "Control Center…") }
        appSubmenu.addItem(.separator())
        addLocalizedItem(
            to: appSubmenu,
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        ) { L10n.tr("隐藏 SoftLive", "Hide SoftLive") }
        addLocalizedItem(
            to: appSubmenu,
            action: #selector(quitFromShortcut(_:)),
            keyEquivalent: "q",
            target: self
        ) { L10n.tr("退出 SoftLive", "Quit SoftLive") }
        appRootItem.submenu = appSubmenu

        let editRootItem = NSMenuItem()
        mainMenu.addItem(editRootItem)
        let editSubmenu = localizedSubmenu { L10n.tr("编辑", "Edit") }
        addLocalizedItem(to: editSubmenu, action: #selector((any EditMenuActions).undo(_:)), keyEquivalent: "z") {
            L10n.tr("撤销", "Undo")
        }
        addLocalizedItem(
            to: editSubmenu,
            action: #selector((any EditMenuActions).redo(_:)),
            keyEquivalent: "z",
            modifiers: [.command, .shift]
        ) { L10n.tr("重做", "Redo") }
        editSubmenu.addItem(.separator())
        addLocalizedItem(to: editSubmenu, action: #selector(NSText.cut(_:)), keyEquivalent: "x") {
            L10n.tr("剪切", "Cut")
        }
        addLocalizedItem(to: editSubmenu, action: #selector(NSText.copy(_:)), keyEquivalent: "c") {
            L10n.tr("复制", "Copy")
        }
        addLocalizedItem(to: editSubmenu, action: #selector(NSText.paste(_:)), keyEquivalent: "v") {
            L10n.tr("粘贴", "Paste")
        }
        addLocalizedItem(to: editSubmenu, action: #selector(NSText.selectAll(_:)), keyEquivalent: "a") {
            L10n.tr("全选", "Select All")
        }
        editRootItem.submenu = editSubmenu

        let windowRootItem = NSMenuItem()
        mainMenu.addItem(windowRootItem)
        let windowSubmenu = localizedSubmenu { L10n.tr("窗口", "Window") }
        addLocalizedItem(to: windowSubmenu, action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w") {
            L10n.tr("关闭窗口", "Close Window")
        }
        addLocalizedItem(to: windowSubmenu, action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m") {
            L10n.tr("最小化", "Minimize")
        }
        windowSubmenu.addItem(.separator())
        for (index, section) in ControlCenterSection.allCases.enumerated() {
            addLocalizedItem(
                to: windowSubmenu,
                action: #selector(openSectionFromShortcut(_:)),
                keyEquivalent: "\(index + 1)",
                target: self,
                tag: index
            ) { section.title }
        }
        windowRootItem.submenu = windowSubmenu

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

        let hasLyrics = model.lyrics != nil
        let offsetSubmenu = NSMenu()
        offsetSubmenu.autoenablesItems = false
        offsetSubmenu.addItem(item(L10n.tr("提前 0.5 秒", "Earlier +0.5s"), isEnabled: hasLyrics) { [model] in
            model.offset += PlaybackModel.offsetStep
        })
        offsetSubmenu.addItem(item(L10n.tr("延后 0.5 秒", "Later -0.5s"), isEnabled: hasLyrics) { [model] in
            model.offset -= PlaybackModel.offsetStep
        })
        offsetSubmenu.addItem(.separator())
        let offsetText = model.formattedOffset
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
            let scrollState = shotController.scrollState
            let canStartScreenshot = !recordingState.isActiveSession && !scrollState.isActiveSession

            let areaItem = item(
                L10n.tr("区域 / 窗口截图", "Area / Window Capture"),
                isEnabled: canStartScreenshot
            ) { [shotController] in
                shotController.startCapture()
            }
            areaItem.setShortcut(for: .shotCaptureArea)
            shotSubmenu.addItem(areaItem)

            let scrollItem: NSMenuItem = switch scrollState {
            case .idle:
                item(
                    L10n.tr("滚动长截图", "Scrolling Capture"),
                    isOn: false,
                    isEnabled: !recordingState.isActiveSession
                ) { [shotController] in
                    shotController.startScrollCapture()
                }
            case .selecting:
                item(
                    L10n.tr("取消长截图选择", "Cancel Scroll Selection"),
                    isOn: true,
                    isEnabled: !recordingState.isActiveSession
                ) { [shotController] in
                    shotController.cancelScrollCapture()
                }
            case .capturing:
                item(L10n.tr("完成长截图", "Finish Scrolling Capture"), isOn: true) { [shotController] in
                    shotController.finishScrollCapture()
                }
            case .finalizing:
                item(L10n.tr("正在合成长图…", "Compositing Long Shot…"), isOn: false, isEnabled: false) {}
            }
            scrollItem.setShortcut(for: .shotScrollCapture)
            shotSubmenu.addItem(scrollItem)

            let recordItem: NSMenuItem = switch recordingState {
            case .idle:
                item(
                    L10n.tr("屏幕录制", "Screen Recording"),
                    isOn: false,
                    isEnabled: !scrollState.isActiveSession
                ) { [shotController] in
                    shotController.startRecordingPreparation()
                }
            case .preparing:
                item(
                    L10n.tr("取消录屏准备", "Cancel Recording Prep"),
                    isOn: true,
                    isEnabled: !scrollState.isActiveSession
                ) { [shotController] in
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

        if let virtualDisplayMonitor, virtualDisplayMonitor.hasVirtualDisplays {
            menu.addItem(.separator())
            let displays = virtualDisplayMonitor.virtualDisplays
            if displays.count == 1 {
                menu.addItem(
                    item(
                        L10n.tr("虚拟屏预览", "Virtual Display Preview"),
                        isOn: virtualDisplayMonitor.isPreviewOpen
                    ) { [virtualDisplayMonitor] in
                        virtualDisplayMonitor.togglePreview()
                    }
                )
            } else {
                let vdSubmenu = NSMenu()
                vdSubmenu.autoenablesItems = false
                vdSubmenu.addItem(
                    item(
                        virtualDisplayMonitor.isPreviewOpen
                            ? L10n.tr("收起预览窗", "Hide Preview")
                            : L10n.tr("打开预览窗", "Show Preview")
                    ) { [virtualDisplayMonitor] in
                        virtualDisplayMonitor.togglePreview()
                    }
                )
                vdSubmenu.addItem(.separator())
                let activeID = virtualDisplayMonitor.selectedDisplayID
                for display in displays {
                    vdSubmenu.addItem(
                        item(
                            "\(display.name) (\(display.resolutionLabel))",
                            isOn: display.id == activeID
                        ) { [virtualDisplayMonitor] in
                            virtualDisplayMonitor.selectDisplay(display.id)
                            if !virtualDisplayMonitor.isPreviewOpen {
                                virtualDisplayMonitor.openPreview()
                            }
                        }
                    )
                }
                let vdParent = NSMenuItem(
                    title: L10n.tr("虚拟屏预览", "Virtual Display Preview"),
                    action: nil,
                    keyEquivalent: ""
                )
                vdParent.submenu = vdSubmenu
                menu.addItem(vdParent)
            }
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
