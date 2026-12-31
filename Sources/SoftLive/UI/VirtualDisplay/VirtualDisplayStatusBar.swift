import AppKit
import Observation
import SwiftUI

/// Non-activating Liquid Glass Popover panel for `VirtualDisplayStatusBar`.
/// Mirrors `MonitorPopoverPanel` so clicks never activate SoftLive or jump notched menu-bar icons.
private final class VirtualDisplayPopoverPanel: NSPanel {
    private static let outsideDismissSuppressionWindow: Duration = .milliseconds(300)
    private static let postShowIgnoreWindow: Duration = .milliseconds(150)

    var onClose: (() -> Void)?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private weak var statusBarWindow: NSWindow?
    private weak var statusBarButton: NSStatusBarButton?
    private var hostView: FirstMouseHostingView<VirtualDisplayPopoverView>?
    private var lastShowTime: ContinuousClock.Instant?
    private var lastOutsideDismissTime: ContinuousClock.Instant?
    private var openingEventNumber: Int?

    init(rootView: VirtualDisplayPopoverView) {
        let size = VirtualDisplayPopoverView.panelSize
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false

        var view = rootView
        view.onActiveHeightChange = { [weak self] activeHeight in
            self?.hostView?.activeTopHeight = activeHeight
        }
        let host = FirstMouseHostingView(
            rootView: view,
            sizingOptions: [],
            hitTestMargin: VirtualDisplayPopoverView.margin
        )
        host.frame = NSRect(origin: .zero, size: size)
        contentView = host
        hostView = host
    }

    isolated deinit {
        removeMonitors()
    }

    override var canBecomeKey: Bool { true }

    func show(below button: NSStatusBarButton, now: ContinuousClock.Instant = .now) {
        statusBarWindow = button.window
        statusBarButton = button
        lastOutsideDismissTime = nil
        lastShowTime = now
        let eventNumber = NSApp.currentEvent?.eventNumber ?? 0
        openingEventNumber = eventNumber != 0 ? eventNumber : nil
        let size = VirtualDisplayPopoverView.panelSize
        let margin = VirtualDisplayPopoverView.margin
        if let buttonWindow = button.window {
            let buttonFrame = buttonWindow.frame
            let screenFrame = buttonWindow.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
            var x = buttonFrame.midX - size.width / 2
            if screenFrame.width > 0 {
                x = min(max(x, screenFrame.minX + 8 - margin), screenFrame.maxX - size.width - 8 + margin)
            }
            let y = buttonFrame.minY - size.height + margin - 6
            setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        }
        contentView?.isHidden = false
        makeKeyAndOrderFront(nil)
        scheduleButtonHighlight(true, immediate: true)
        installMonitors()
    }

    func dismiss(fromOutsideClick: Bool = false, now: ContinuousClock.Instant = .now) {
        removeMonitors()
        scheduleButtonHighlight(false, immediate: true)
        guard isVisible else { return }
        lastOutsideDismissTime = fromOutsideClick ? now : nil
        contentView?.isHidden = true
        orderOut(nil)
        onClose?()
    }

    func consumeRecentOutsideDismiss(now: ContinuousClock.Instant = .now) -> Bool {
        guard let lastOutsideDismissTime else { return false }
        self.lastOutsideDismissTime = nil
        let isRecent = now - lastOutsideDismissTime < Self.outsideDismissSuppressionWindow
        if isRecent {
            scheduleButtonHighlight(false, immediate: true)
        }
        return isRecent
    }

    private func scheduleButtonHighlight(_ highlighted: Bool, immediate: Bool = false) {
        let button = statusBarButton
        if immediate {
            button?.highlight(highlighted)
        }
        DispatchQueue.main.async { [weak self, weak button] in
            if (self?.isVisible == true) == highlighted {
                button?.highlight(highlighted)
            }
        }
    }

    private func isPointInsideCard(_ pointInWindow: NSPoint) -> Bool {
        let margin = VirtualDisplayPopoverView.margin
        let fromTop = frame.height - pointInWindow.y
        let maxTop = (hostView?.activeTopHeight ?? frame.height) - margin
        return pointInWindow.x >= margin
            && pointInWindow.x <= frame.width - margin
            && fromTop >= margin
            && fromTop <= maxTop
    }

    private func isOpeningClickEvent(_ event: NSEvent, now: ContinuousClock.Instant = .now) -> Bool {
        guard let lastShowTime, now - lastShowTime < Self.postShowIgnoreWindow else {
            return false
        }
        if let openingEventNumber, event.eventNumber == openingEventNumber {
            return true
        }
        if let eventWindow = event.window,
           eventWindow === statusBarWindow || eventWindow === statusBarButton?.window
        {
            return true
        }
        if let buttonWindow = statusBarButton?.window ?? statusBarWindow {
            return buttonWindow.frame.insetBy(dx: -4, dy: -4).contains(NSEvent.mouseLocation)
        }
        return false
    }

    private func installMonitors() {
        removeMonitors()
        globalMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let self, !self.isOpeningClickEvent(event) else { return }
            self.dismiss(fromOutsideClick: true)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .keyDown]
        ) { [weak self] event in
            guard let self else { return event }
            switch event.type {
            case .leftMouseUp:
                if self.isVisible {
                    self.scheduleButtonHighlight(true)
                }
                return event
            case .keyDown:
                if event.keyCode == 53 {
                    self.dismiss()
                    return nil
                }
                return event
            default:
                if self.isOpeningClickEvent(event) {
                    return event
                }
                if event.window === self, self.isPointInsideCard(event.locationInWindow) {
                    return event
                }
                self.dismiss(fromOutsideClick: true)
                return event
            }
        }
    }

    private func removeMonitors() {
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
    }
}

/// Dynamic menu-bar status item for online software virtual displays.
/// Removes its `NSStatusItem` completely (zero menu-bar footprint) whenever no virtual display is online.
/// Left-clicking opens the live-thumbnail Liquid Glass Popover; clicking any card pops out a desktop preview window.
final class VirtualDisplayStatusBar: NSObject {
    private let monitor: VirtualDisplayMonitor
    private let preferences: Preferences
    private let onOpenSettings: (() -> Void)?

    private var statusItem: NSStatusItem?
    private var popoverPanel: VirtualDisplayPopoverPanel?
    private var observeTask: Task<Void, Never>?

    init(
        monitor: VirtualDisplayMonitor,
        preferences: Preferences,
        onOpenSettings: (() -> Void)? = nil
    ) {
        self.monitor = monitor
        self.preferences = preferences
        self.onOpenSettings = onOpenSettings
        super.init()

        syncStatusItem()
        observeTask = Task { [weak self] in
            for await _ in Observations({
                (
                    monitor.virtualDisplays,
                    monitor.openWindows,
                    monitor.isPopoverOpen,
                    preferences.enablesVirtualDisplayMonitor,
                    L10n.resolved
                )
            }) {
                guard let self else { return }
                self.syncStatusItem()
            }
        }
    }

    isolated deinit {
        observeTask?.cancel()
        popoverPanel?.dismiss()
        popoverPanel = nil
        removeStatusItem()
    }

    var isStatusItemVisible: Bool {
        statusItem != nil
    }

    var isPopoverVisible: Bool {
        popoverPanel?.isVisible ?? false
    }

    func handleLeftClick(now: ContinuousClock.Instant = .now) {
        guard let button = statusItem?.button else { return }
        let panel = ensurePopoverPanel()
        if panel.isVisible {
            panel.dismiss(now: now)
        } else if panel.consumeRecentOutsideDismiss(now: now) {
            return
        } else {
            monitor.setPopoverOpen(true)
            panel.show(below: button, now: now)
        }
    }

    func dismissFromOutsideClick(now: ContinuousClock.Instant = .now) {
        popoverPanel?.dismiss(fromOutsideClick: true, now: now)
    }

    /// Builds lightweight right-click auxiliary menu entries (all primary actions live in the left-click Popover).
    static func menuEntries(
        displays: [VirtualDisplayInfo],
        openDisplayIDs: Set<CGDirectDisplayID>,
        onShowPopover: @escaping () -> Void,
        onToggleDisplay: @escaping (CGDirectDisplayID) -> Void,
        onHideAll: @escaping () -> Void,
        onOpenSettings: (() -> Void)?
    ) -> [FrostMenuEntry] {
        var entries: [FrostMenuEntry] = [
            .item(title: L10n.tr("打开虚拟屏预览面板", "Open Virtual Display Popover"), action: onShowPopover),
        ]

        if !displays.isEmpty {
            entries.append(.separator)
            for display in displays {
                entries.append(
                    .item(
                        title: "\(display.name) (\(display.resolutionLabel))",
                        isSelected: openDisplayIDs.contains(display.id)
                    ) {
                        onToggleDisplay(display.id)
                    }
                )
            }
        }

        if !openDisplayIDs.isEmpty {
            entries.append(.separator)
            entries.append(.item(title: L10n.tr("全部隐藏预览窗", "Hide All Preview Windows"), action: onHideAll))
        }

        if let onOpenSettings {
            entries.append(contentsOf: [
                .separator,
                .item(title: L10n.tr("配置中心…", "Control Center…"), action: onOpenSettings),
            ])
        }

        return entries
    }

    static func tooltipText(displays: [VirtualDisplayInfo], openCount: Int) -> String {
        guard !displays.isEmpty else { return "" }
        if displays.count == 1, let only = displays.first {
            return "\(only.name) · \(only.resolutionLabel)"
        }
        if openCount > 0 {
            return L10n.tr(
                "\(displays.count) 块虚拟屏在线（\(openCount) 个桌面预览中）",
                "\(displays.count) Virtual Displays Online (\(openCount) On Desktop)"
            )
        }
        return L10n.tr("\(displays.count) 块虚拟屏在线", "\(displays.count) Virtual Displays Online")
    }

    static func iconImage(displayCount: Int, hasOpenPreviews: Bool) -> NSImage {
        let symbolName = displayCount >= 2 ? "display.2" : "display"
        let weight: NSFont.Weight = hasOpenPreviews ? .semibold : .medium
        let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: weight)
        if let symbol = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: L10n.tr("虚拟显示器", "Virtual Display")
        )?.withSymbolConfiguration(config) {
            symbol.isTemplate = true
            return symbol
        }

        // Crisp monochrome fallback icon if SF Symbol lookup fails.
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.labelColor.setStroke()
            let screenPath = NSBezierPath(roundedRect: NSRect(x: 2, y: 5, width: 14, height: 10), xRadius: 2, yRadius: 2)
            screenPath.lineWidth = 1.4
            screenPath.stroke()
            let stand = NSBezierPath()
            stand.move(to: NSPoint(x: 6, y: 2.5))
            stand.line(to: NSPoint(x: 12, y: 2.5))
            stand.lineWidth = 1.4
            stand.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }

    private func ensurePopoverPanel() -> VirtualDisplayPopoverPanel {
        if let popoverPanel {
            return popoverPanel
        }
        let panel = VirtualDisplayPopoverPanel(
            rootView: VirtualDisplayPopoverView(
                monitor: monitor,
                onPopOut: { [weak self] displayID in
                    self?.popoverPanel?.dismiss()
                    self?.monitor.openPreview(for: displayID)
                },
                onOpenSettings: { [weak self] in
                    self?.popoverPanel?.dismiss()
                    self?.onOpenSettings?()
                }
            )
        )
        panel.onClose = { [weak monitor] in
            monitor?.setPopoverOpen(false)
        }
        popoverPanel = panel
        return panel
    }

    private func syncStatusItem() {
        let shouldShow = preferences.enablesVirtualDisplayMonitor && monitor.hasVirtualDisplays
        guard shouldShow else {
            popoverPanel?.dismiss()
            popoverPanel = nil
            removeStatusItem()
            return
        }

        let item = ensureStatusItem()
        guard let button = item.button else { return }
        button.image = Self.iconImage(
            displayCount: monitor.virtualDisplays.count,
            hasOpenPreviews: monitor.hasOpenPreviews
        )
        let tip = Self.tooltipText(displays: monitor.virtualDisplays, openCount: monitor.openWindows.count)
        if button.toolTip != tip {
            button.toolTip = tip
        }
    }

    private func ensureStatusItem() -> NSStatusItem {
        if let statusItem {
            return statusItem
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        item.button?.sendAction(on: [.leftMouseDown, .rightMouseUp])
        statusItem = item
        return item
    }

    private func removeStatusItem() {
        guard let item = statusItem else { return }
        statusItem = nil
        NSStatusBar.system.removeStatusItem(item)
    }

    @objc private func statusItemClicked() {
        let currentEvent = NSApp.currentEvent
        let eventType = currentEvent?.type
        if eventType == .rightMouseUp || eventType == .rightMouseDown {
            popoverPanel?.dismiss()
            showContextMenu(event: currentEvent)
            return
        }
        handleLeftClick()
    }

    private func showContextMenu(event: NSEvent?) {
        let entries = Self.menuEntries(
            displays: monitor.virtualDisplays,
            openDisplayIDs: Set(monitor.openWindows.keys),
            onShowPopover: { [weak self] in self?.handleLeftClick() },
            onToggleDisplay: { [weak self] id in self?.monitor.togglePreview(for: id) },
            onHideAll: { [weak self] in self?.monitor.closeAllPreviews() },
            onOpenSettings: onOpenSettings
        )
        let menu = FrostDropdownLayout.buildMenu(entries: entries, font: nil)
        if let event, let button = statusItem?.button {
            NSMenu.popUpContextMenu(menu, with: event, for: button)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }
}
