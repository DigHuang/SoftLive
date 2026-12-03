import AppKit
import SwiftUI

enum FrostMenuEntry {
    case item(
        title: String,
        image: NSImage? = nil,
        isSelected: Bool = false,
        isEnabled: Bool = true,
        action: () -> Void
    )
    case submenu(title: String, entries: [FrostMenuEntry])
    case separator
}

enum FrostDropdownAlignment {
    case leading
    case trailing
}

enum FrostDropdownIndicator {
    case picker
    case menu
    case none

    fileprivate var symbolName: String? {
        switch self {
        case .picker: "chevron.up.chevron.down"
        case .menu: "chevron.down"
        case .none: nil
        }
    }
}

enum FrostDropdownChrome {
    case controlCenter
    case toolbar(height: CGFloat)
    case iconSquare(size: CGFloat)
    case borderless(height: CGFloat)

    fileprivate var height: CGFloat {
        switch self {
        case .controlCenter: 28
        case .toolbar(let height), .borderless(let height): height
        case .iconSquare(let size): size
        }
    }

    fileprivate var fixedWidth: CGFloat? {
        switch self {
        case .iconSquare(let size): size
        case .controlCenter, .toolbar, .borderless: nil
        }
    }

    fileprivate var horizontalPadding: CGFloat {
        switch self {
        case .controlCenter: 10
        case .toolbar: 9
        case .iconSquare: 0
        case .borderless: 7
        }
    }

    fileprivate var cornerRadius: CGFloat {
        switch self {
        case .controlCenter: 7
        case .toolbar, .iconSquare, .borderless: 6.5
        }
    }

    fileprivate var hasBorder: Bool {
        switch self {
        case .controlCenter, .toolbar, .iconSquare: true
        case .borderless: false
        }
    }

    fileprivate var spacing: CGFloat {
        switch self {
        case .controlCenter: 6
        case .toolbar, .borderless: 5
        case .iconSquare: 0
        }
    }

    fileprivate var indicatorPointSize: CGFloat {
        switch self {
        case .controlCenter: 9.5
        case .toolbar, .iconSquare, .borderless: 8.5
        }
    }
}

enum FrostDropdownLayout {
    static let defaultVerticalGap: CGFloat = 6
    private static let menuItemIconSize = NSSize(width: 16, height: 16)

    /// Computes the flipped trigger-view origin so the popup `NSMenu` opens cleanly below the pill.
    static func menuOrigin(
        bounds: CGRect,
        menuWidth: CGFloat,
        alignment: FrostDropdownAlignment,
        verticalGap: CGFloat = defaultVerticalGap
    ) -> NSPoint {
        let effectiveWidth = max(bounds.width, menuWidth)
        let x: CGFloat = switch alignment {
        case .leading:
            0
        case .trailing:
            bounds.width - effectiveWidth
        }
        return NSPoint(x: x, y: bounds.height + verticalGap)
    }

    private static func resizedMenuIcon(_ image: NSImage) -> NSImage {
        let copy = image.copy() as? NSImage ?? image
        copy.size = menuItemIconSize
        return copy
    }

    static func buildMenu(
        entries: [FrostMenuEntry],
        minimumWidth: CGFloat = 0,
        font: NSFont? = NSFont.menuFont(ofSize: 13),
        customAction: (target: AnyObject, action: Selector)? = nil
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if let font {
            menu.font = font
        }
        menu.minimumWidth = minimumWidth

        for entry in entries {
            switch entry {
            case .separator:
                menu.addItem(.separator())
            case let .submenu(title, childEntries):
                let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                parent.submenu = buildMenu(
                    entries: childEntries,
                    minimumWidth: 0,
                    font: font,
                    customAction: customAction
                )
                menu.addItem(parent)
            case let .item(title, image, isSelected, isEnabled, handler):
                let box = FrostMenuActionBox(handler: handler)
                let resolvedTarget: AnyObject? = isEnabled ? (customAction?.target ?? box) : nil
                let resolvedAction: Selector? = isEnabled ? (customAction?.action ?? #selector(FrostMenuActionBox.invoke(_:))) : nil
                let item = NSMenuItem(
                    title: title,
                    action: resolvedAction,
                    keyEquivalent: ""
                )
                item.target = resolvedTarget
                item.isEnabled = isEnabled
                item.state = isSelected ? .on : .off
                if let image {
                    item.image = resizedMenuIcon(image)
                }
                item.representedObject = box
                menu.addItem(item)
            }
        }
        return menu
    }
}

final class FrostMenuActionBox: NSObject {
    let handler: () -> Void

    init(handler: @escaping () -> Void) {
        self.handler = handler
    }

    @objc func invoke(_ sender: NSMenuItem) {
        handler()
    }
}

/// Standardized `.controlCenter` `FrostDropdown` picker backed by a binding over `Hashable` options.
struct FrostPicker<Option: Hashable>: View {
    let title: String
    let options: [Option]
    @Binding var selection: Option
    var alignment: FrostDropdownAlignment = .trailing
    var fontSize: CGFloat = 12.5
    var minWidth: CGFloat? = nil
    let label: (Option) -> String
    var menuLabel: ((Option) -> String)? = nil
    var icon: ((Option) -> NSImage?)? = nil

    var body: some View {
        let current = selection
        let currentLabel = label(current)
        let currentIcon = icon?(current)
        let entries: [FrostMenuEntry] = options.map { option in
            .item(
                title: (menuLabel ?? label)(option),
                image: icon?(option),
                isSelected: option == current
            ) {
                selection = option
            }
        }

        return FrostDropdown(
            entries: entries,
            chrome: .controlCenter,
            alignment: alignment,
            indicator: .picker,
            minWidth: minWidth,
            accessibilityLabel: title,
            accessibilityValue: currentLabel
        ) {
            HStack(spacing: 6) {
                if let currentIcon {
                    Image(nsImage: currentIcon)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 15, height: 15)
                }
                Text(currentLabel)
                    .font(.system(size: fontSize, weight: .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
        }
    }
}

/// Compact Frost pill trigger backed by a native AppKit `NSMenu` anchored strictly below its frame.
struct FrostDropdown<Label: View>: View {
    private let entries: [FrostMenuEntry]
    private let chrome: FrostDropdownChrome
    private let alignment: FrostDropdownAlignment
    private let indicator: FrostDropdownIndicator
    private let minWidth: CGFloat?
    private let accessibilityLabelText: String?
    private let accessibilityValueText: String?
    private let toolTipText: String?
    @ViewBuilder private let label: () -> Label

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false
    @State private var isMenuOpen = false

    init(
        entries: [FrostMenuEntry],
        chrome: FrostDropdownChrome,
        alignment: FrostDropdownAlignment = .trailing,
        indicator: FrostDropdownIndicator = .picker,
        minWidth: CGFloat? = nil,
        accessibilityLabel: String? = nil,
        accessibilityValue: String? = nil,
        toolTip: String? = nil,
        @ViewBuilder label: @escaping () -> Label
    ) {
        self.entries = entries
        self.chrome = chrome
        self.alignment = alignment
        self.indicator = indicator
        self.minWidth = minWidth
        self.accessibilityLabelText = accessibilityLabel
        self.accessibilityValueText = accessibilityValue
        self.toolTipText = toolTip
        self.label = label
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: chrome.cornerRadius, style: .continuous)
        let effectiveMinWidth = chrome.fixedWidth == nil ? minWidth : nil

        HStack(spacing: chrome.spacing) {
            label()
            if effectiveMinWidth != nil {
                Spacer(minLength: 0)
            }
            indicatorView
        }
        .accessibilityHidden(true)
        .padding(.horizontal, chrome.horizontalPadding)
        .frame(minWidth: effectiveMinWidth, minHeight: chrome.height, maxHeight: chrome.height)
        .frame(width: chrome.fixedWidth)
        .fixedSize(horizontal: chrome.fixedWidth == nil, vertical: true)
        .background(backgroundFill, in: shape)
        .overlay {
            if chrome.hasBorder {
                shape.strokeBorder(SoftLiveTheme.hairline, lineWidth: 0.5)
            }
        }
        .overlay {
            DropdownTriggerRepresentable(
                entries: entries,
                alignment: alignment,
                accessibilityTitle: accessibilityLabelText,
                accessibilityCurrentValue: accessibilityValueText,
                toolTipText: toolTipText,
                onHoverChange: { hovering in
                    isHovered = hovering
                },
                onMenuOpenChange: { open in
                    isMenuOpen = open
                }
            )
        }
        .contentShape(shape)
        .onChange(of: isEnabled) { _, enabled in
            if !enabled {
                isHovered = false
            }
        }
    }

    private var backgroundFill: Color {
        guard isEnabled else {
            return chrome.hasBorder ? SoftLiveTheme.insetWell : .clear
        }
        if isMenuOpen {
            return SoftLiveTheme.controlActive
        }
        if isHovered {
            return SoftLiveTheme.controlHover
        }
        return chrome.hasBorder ? SoftLiveTheme.insetWell : .clear
    }

    @ViewBuilder
    private var indicatorView: some View {
        if let symbolName = indicator.symbolName {
            Image(systemName: symbolName)
                .font(.system(size: chrome.indicatorPointSize, weight: .semibold))
                .foregroundStyle(.secondary)
        }
    }
}

private struct DropdownTriggerRepresentable: NSViewRepresentable {
    let entries: [FrostMenuEntry]
    let alignment: FrostDropdownAlignment
    let accessibilityTitle: String?
    let accessibilityCurrentValue: String?
    let toolTipText: String?
    let onHoverChange: (Bool) -> Void
    let onMenuOpenChange: (Bool) -> Void

    func makeNSView(context: Context) -> DropdownTriggerNSView {
        let view = DropdownTriggerNSView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: DropdownTriggerNSView, context: Context) {
        view.entries = entries
        view.alignment = alignment
        view.isEnabled = context.environment.isEnabled
        view.accessibilityTitle = accessibilityTitle
        view.accessibilityCurrentValue = accessibilityCurrentValue
        view.toolTip = toolTipText
        view.onHoverChange = onHoverChange
        view.onMenuOpenChange = onMenuOpenChange
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: DropdownTriggerNSView,
        context: Context
    ) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

final class DropdownTriggerNSView: NSView {
    var entries: [FrostMenuEntry] = []
    var alignment: FrostDropdownAlignment = .trailing
    var isEnabled = true {
        didSet {
            guard oldValue != isEnabled else { return }
            updateTrackingAreas()
            if !isEnabled, isHovering {
                isHovering = false
                Task { [weak self] in
                    guard let self, !self.isEnabled else { return }
                    self.onHoverChange?(false)
                }
            }
        }
    }
    var accessibilityTitle: String?
    var accessibilityCurrentValue: String?
    var onHoverChange: ((Bool) -> Void)?
    var onMenuOpenChange: ((Bool) -> Void)?

    private var trackingArea: NSTrackingArea?
    private var isHovering = false

    override var isFlipped: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { isEnabled }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
        guard isEnabled else { return }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        isHovering = true
        onHoverChange?(true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        onHoverChange?(false)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        guard event.buttonNumber == 0 else {
            super.mouseDown(with: event)
            return
        }
        openMenu()
    }

    override func isAccessibilityElement() -> Bool { true }

    override func isAccessibilityEnabled() -> Bool { isEnabled }

    override func accessibilityRole() -> NSAccessibility.Role? { .popUpButton }

    override func accessibilityLabel() -> String? { accessibilityTitle }

    override func accessibilityValue() -> Any? { accessibilityCurrentValue }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        openMenu()
        return true
    }

    private func openMenu() {
        guard isEnabled else { return }
        onMenuOpenChange?(true)
        let menu = FrostDropdownLayout.buildMenu(
            entries: entries,
            minimumWidth: bounds.width
        )
        let origin = FrostDropdownLayout.menuOrigin(
            bounds: bounds,
            menuWidth: menu.size.width,
            alignment: alignment
        )
        menu.popUp(positioning: nil, at: origin, in: self)
        onMenuOpenChange?(false)
        syncHoverState()
    }

    private func syncHoverState() {
        guard isEnabled, let window else {
            isHovering = false
            onHoverChange?(false)
            return
        }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let hovering = bounds.contains(point)
        isHovering = hovering
        onHoverChange?(hovering)
    }
}
