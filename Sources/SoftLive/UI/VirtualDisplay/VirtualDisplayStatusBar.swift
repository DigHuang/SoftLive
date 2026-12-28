import AppKit
import Observation

/// Dynamic menu-bar status item for online software virtual displays.
/// Removes its `NSStatusItem` completely (zero menu-bar footprint) whenever no virtual display is online.
final class VirtualDisplayStatusBar: NSObject {
    private let monitor: VirtualDisplayMonitor
    private let preferences: Preferences
    private let onOpenSettings: (() -> Void)?

    private var statusItem: NSStatusItem?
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
                    monitor.selectedDisplayID,
                    monitor.isPreviewOpen,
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
        removeStatusItem()
    }

    var isStatusItemVisible: Bool {
        statusItem != nil
    }

    /// Builds context-menu entries for the dynamic status item (exposed for unit testing).
    static func menuEntries(
        displays: [VirtualDisplayInfo],
        selectedDisplayID: CGDirectDisplayID?,
        isPreviewOpen: Bool,
        alwaysOnTop: Bool,
        previewPreset: VirtualDisplayPreviewPreset,
        onTogglePreview: @escaping () -> Void,
        onSelectDisplay: @escaping (CGDirectDisplayID) -> Void,
        onToggleAlwaysOnTop: @escaping () -> Void,
        onSelectPreset: @escaping (VirtualDisplayPreviewPreset) -> Void,
        onOpenSettings: (() -> Void)?
    ) -> [FrostMenuEntry] {
        var entries: [FrostMenuEntry] = [
            .item(
                title: isPreviewOpen
                    ? L10n.tr("收起虚拟屏预览", "Hide Virtual Display Preview")
                    : L10n.tr("打开虚拟屏预览", "Show Virtual Display Preview"),
                action: onTogglePreview
            ),
        ]

        if displays.count >= 2 {
            entries.append(.separator)
            for display in displays {
                entries.append(
                    .item(
                        title: "\(display.name) (\(display.resolutionLabel))",
                        isSelected: display.id == selectedDisplayID
                    ) {
                        onSelectDisplay(display.id)
                    }
                )
            }
        }

        entries.append(contentsOf: [
            .separator,
            .item(
                title: L10n.tr("始终置顶", "Always on Top"),
                isSelected: alwaysOnTop,
                action: onToggleAlwaysOnTop
            ),
            .submenu(
                title: L10n.tr("窗口尺寸", "Window Size"),
                entries: VirtualDisplayPreviewPreset.allCases.map { preset in
                    .item(
                        title: preset.displayName,
                        isSelected: preset == previewPreset
                    ) {
                        onSelectPreset(preset)
                    }
                }
            ),
        ])

        if let onOpenSettings {
            entries.append(contentsOf: [
                .separator,
                .item(title: L10n.tr("配置中心…", "Control Center…"), action: onOpenSettings),
            ])
        }

        return entries
    }

    static func tooltipText(displays: [VirtualDisplayInfo], selected: VirtualDisplayInfo?) -> String {
        guard !displays.isEmpty else { return "" }
        if displays.count == 1, let only = selected ?? displays.first {
            return "\(only.name) · \(only.resolutionLabel)"
        }
        if let active = selected {
            return L10n.tr(
                "\(active.name) · \(active.resolutionLabel)（共 \(displays.count) 块虚拟屏）",
                "\(active.name) · \(active.resolutionLabel) (\(displays.count) Virtual Displays)"
            )
        }
        return L10n.tr("共 \(displays.count) 块虚拟屏", "\(displays.count) Virtual Displays")
    }

    static func iconImage(displayCount: Int, isPreviewOpen: Bool) -> NSImage {
        let symbolName = displayCount >= 2 ? "display.2" : "display"
        let weight: NSFont.Weight = isPreviewOpen ? .semibold : .medium
        let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: weight)
        if let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: L10n.tr("虚拟显示器", "Virtual Display"))?
            .withSymbolConfiguration(config)
        {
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

    private func syncStatusItem() {
        let shouldShow = preferences.enablesVirtualDisplayMonitor && monitor.hasVirtualDisplays
        guard shouldShow else {
            removeStatusItem()
            return
        }

        let item = ensureStatusItem()
        guard let button = item.button else { return }
        button.image = Self.iconImage(
            displayCount: monitor.virtualDisplays.count,
            isPreviewOpen: monitor.isPreviewOpen
        )
        let tip = Self.tooltipText(displays: monitor.virtualDisplays, selected: monitor.selectedDisplay)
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
            showContextMenu(event: currentEvent)
            return
        }
        monitor.togglePreview()
    }

    private func showContextMenu(event: NSEvent?) {
        let entries = Self.menuEntries(
            displays: monitor.virtualDisplays,
            selectedDisplayID: monitor.selectedDisplayID,
            isPreviewOpen: monitor.isPreviewOpen,
            alwaysOnTop: preferences.virtualDisplayAlwaysOnTop,
            previewPreset: preferences.virtualDisplayPreviewPreset,
            onTogglePreview: { [weak self] in self?.monitor.togglePreview() },
            onSelectDisplay: { [weak self] id in self?.monitor.selectDisplay(id) },
            onToggleAlwaysOnTop: { [weak self] in self?.preferences.virtualDisplayAlwaysOnTop.toggle() },
            onSelectPreset: { [weak self] preset in self?.preferences.virtualDisplayPreviewPreset = preset },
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
