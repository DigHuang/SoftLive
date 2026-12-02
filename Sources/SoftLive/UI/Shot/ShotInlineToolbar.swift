import AppKit
import CoreGraphics
import Observation
import SwiftUI

/// Pure layout math locking the primary inline toolbar row in place while contextual sub-panels pop above or below it.
nonisolated enum ShotInlineToolbarLayout {
    struct Placement: Equatable, Sendable {
        let hostFrame: CGRect
        let subPanelAboveMainRow: Bool
        let mainRowCentered: Bool
    }

    /// Computes the locked `mainRow` anchor frame relative to `selection`.
    /// Called ONLY when a selection is newly created, moved, resized, or nudged — never during toolbar operations.
    static func anchorMainRowFrame(
        for selection: CGRect,
        mainRowSize: CGSize,
        in bounds: CGRect,
        margin: CGFloat = 10,
        edgeInset: CGFloat = 12,
        insideBottomInset: CGFloat = 18
    ) -> (frame: CGRect, centered: Bool) {
        let width = ceil(mainRowSize.width)
        let height = ceil(mainRowSize.height)
        let maxX = max(edgeInset, bounds.width - width - edgeInset)
        let maxY = max(edgeInset, bounds.height - height - edgeInset)

        if selection.minY - height - margin >= edgeInset {
            let x = min(max(edgeInset, selection.maxX - width), maxX)
            let y = selection.minY - height - margin
            return (CGRect(x: round(x), y: round(y), width: width, height: height), false)
        } else if selection.maxY + margin + height <= bounds.height - edgeInset {
            let x = min(max(edgeInset, selection.maxX - width), maxX)
            let y = selection.maxY + margin
            return (CGRect(x: round(x), y: round(y), width: width, height: height), false)
        } else {
            let x = min(max(edgeInset, selection.midX - width / 2), maxX)
            let y = min(max(edgeInset, selection.minY + insideBottomInset), maxY)
            return (CGRect(x: round(x), y: round(y), width: width, height: height), true)
        }
    }

    /// Resolves `hostFrame` and sub-panel direction around `lockedMainRowFrame` so `mainRow` moves by 0 pt.
    static func resolvePlacement(
        lockedMainRowFrame: CGRect,
        mainRowCentered: Bool,
        totalSize: CGSize,
        in bounds: CGRect,
        edgeInset: CGFloat = 12
    ) -> Placement {
        let totalWidth = max(lockedMainRowFrame.width, ceil(totalSize.width))
        let totalHeight = max(lockedMainRowFrame.height, ceil(totalSize.height))
        let subHeight = max(0, totalHeight - lockedMainRowFrame.height)

        let maxX = max(edgeInset, bounds.width - totalWidth - edgeInset)
        let rawX: CGFloat
        if totalWidth <= lockedMainRowFrame.width + 0.5 {
            rawX = lockedMainRowFrame.minX
        } else if mainRowCentered {
            rawX = lockedMainRowFrame.midX - totalWidth / 2
        } else {
            rawX = lockedMainRowFrame.maxX - totalWidth
        }
        let x = round(min(max(edgeInset, rawX), maxX))

        let subAbove: Bool
        let y: CGFloat
        if subHeight <= 0.5 {
            subAbove = false
            y = lockedMainRowFrame.minY
        } else if lockedMainRowFrame.minY - subHeight >= edgeInset {
            subAbove = false
            y = round(lockedMainRowFrame.maxY - totalHeight)
        } else {
            subAbove = true
            y = round(lockedMainRowFrame.minY)
        }

        return Placement(
            hostFrame: CGRect(x: x, y: y, width: totalWidth, height: totalHeight),
            subPanelAboveMainRow: subAbove,
            mainRowCentered: mainRowCentered
        )
    }
}

/// Shared 2-tier dark-frost dock shell that locks `mainRow` in place while rendering an optional
/// contextual `subPanel` above or below it, reporting intrinsic `mainRow` and total sizes.
struct ShotAnchoredDockContainer<MainRow: View, SubPanel: View>: View {
    let subPanelAboveMainRow: Bool
    let mainRowCentered: Bool
    var spacing: CGFloat = 6
    let onMainRowSizeChanged: (CGSize) -> Void
    let onTotalSizeChanged: (CGSize) -> Void
    @ViewBuilder let mainRow: () -> MainRow
    @ViewBuilder let subPanel: () -> SubPanel

    var body: some View {
        let alignment: HorizontalAlignment = mainRowCentered ? .center : .trailing
        let frameAlignment: Alignment = switch (subPanelAboveMainRow, mainRowCentered) {
        case (true, true): .bottom
        case (true, false): .bottomTrailing
        case (false, true): .top
        case (false, false): .topTrailing
        }

        VStack(alignment: alignment, spacing: spacing) {
            if subPanelAboveMainRow {
                subPanel()
            }
            mainRow()
                .onGeometryChange(for: CGSize.self) { proxy in
                    proxy.size
                } action: { newSize in
                    onMainRowSizeChanged(newSize)
                }
            if !subPanelAboveMainRow {
                subPanel()
            }
        }
        .fixedSize()
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { newSize in
            onTotalSizeChanged(newSize)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: frameAlignment)
        .environment(\.colorScheme, .dark)
    }
}

/// Hosts a lazily mounted dark-frost SwiftUI dock inside an AppKit overlay canvas and rigidly locks
/// its primary row via `ShotInlineToolbarLayout` while contextual sub-panels pop above or below.
final class ShotAnchoredOverlayHost<Content: View> {
    private let fallbackMainRowSize: CGSize
    private let onPlacementChanged: (ShotInlineToolbarLayout.Placement) -> Void

    private var host: ShotFirstMouseHostingView<Content>?
    private var cachedMainRowSize: CGSize = .zero
    private var cachedTotalSize: CGSize = .zero
    private var lockedMainRowFrame: CGRect?
    private var lockedMainRowCentered = false

    init(
        fallbackMainRowSize: CGSize,
        onPlacementChanged: @escaping (ShotInlineToolbarLayout.Placement) -> Void
    ) {
        self.fallbackMainRowSize = fallbackMainRowSize
        self.onPlacementChanged = onPlacementChanged
    }

    isolated deinit {
        tearDown()
    }

    /// Underlying `NSView` for sibling z-order operations (e.g. placing Live Text below the toolbar).
    var view: NSView? { host }

    func contains(_ pointInSuperview: CGPoint) -> Bool {
        guard let host, !host.isHidden else { return false }
        return host.frame.contains(pointInSuperview)
    }

    func show(
        in parent: NSView,
        for selection: CGRect,
        hasSubPanel: Bool,
        reanchor: Bool,
        makeContent: (
            _ onMainRowSizeChanged: @escaping (CGSize) -> Void,
            _ onTotalSizeChanged: @escaping (CGSize) -> Void
        ) -> Content
    ) {
        if host == nil {
            let content = makeContent(
                { [weak self] in self?.updateMainRowSize($0) },
                { [weak self] in self?.updateTotalSize($0) }
            )
            let hostingView = ShotFirstMouseHostingView(
                rootView: content,
                sizingOptions: [.intrinsicContentSize]
            )
            hostingView.wantsLayer = true
            hostingView.layer?.backgroundColor = NSColor.clear.cgColor
            hostingView.layer?.masksToBounds = false
            parent.addSubview(hostingView)
            host = hostingView
        }

        guard let host else { return }
        host.isHidden = false
        host.invalidateIntrinsicContentSize()
        host.layoutSubtreeIfNeeded()
        let totalSize = host.fittingSize.width > 1 ? host.fittingSize : cachedTotalSize
        if totalSize.width > 1, totalSize.height > 1 {
            cachedTotalSize = totalSize
        }

        if reanchor || lockedMainRowFrame == nil {
            let mainSize: CGSize
            if !hasSubPanel, totalSize.width > 1, totalSize.height > 1 {
                mainSize = totalSize
                cachedMainRowSize = totalSize
            } else if cachedMainRowSize.width > 1, cachedMainRowSize.height > 1 {
                mainSize = cachedMainRowSize
            } else {
                mainSize = CGSize(
                    width: max(totalSize.width, fallbackMainRowSize.width),
                    height: fallbackMainRowSize.height
                )
            }

            let anchored = ShotInlineToolbarLayout.anchorMainRowFrame(
                for: selection,
                mainRowSize: mainSize,
                in: parent.bounds
            )
            lockedMainRowFrame = anchored.frame
            lockedMainRowCentered = anchored.centered
        }

        if cachedTotalSize.width > 1, cachedTotalSize.height > 1 {
            applyLockedLayout(totalSize: cachedTotalSize, in: parent.bounds)
        }
    }

    /// Updates sub-panel framing around the locked main-row anchor without moving the main row.
    /// Must only be called from explicit AppKit/SwiftUI actions, never inside `.onGeometryChange`.
    func reposition() {
        guard let host, !host.isHidden, let bounds = host.superview?.bounds else { return }
        host.invalidateIntrinsicContentSize()
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize.width > 1 ? host.fittingSize : cachedTotalSize
        if size.width > 1, size.height > 1 {
            cachedTotalSize = size
            applyLockedLayout(totalSize: size, in: bounds)
        }
    }

    func invalidateMainRowSize() {
        cachedMainRowSize = .zero
    }

    func hide(resetAnchor: Bool = false) {
        if resetAnchor {
            lockedMainRowFrame = nil
        }
        host?.isHidden = true
    }

    func tearDown() {
        host?.removeFromSuperview()
        host = nil
        cachedMainRowSize = .zero
        cachedTotalSize = .zero
        lockedMainRowFrame = nil
        lockedMainRowCentered = false
    }

    private func updateMainRowSize(_ size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        cachedMainRowSize = size
    }

    /// Applies updated total geometry reported by `.onGeometryChange` without invoking `layoutSubtreeIfNeeded()`.
    private func updateTotalSize(_ size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        cachedTotalSize = size
        if let host, !host.isHidden, let bounds = host.superview?.bounds {
            applyLockedLayout(totalSize: size, in: bounds)
        }
    }

    private func applyLockedLayout(totalSize: CGSize, in bounds: CGRect) {
        guard let host, let lockedFrame = lockedMainRowFrame else { return }
        let placement = ShotInlineToolbarLayout.resolvePlacement(
            lockedMainRowFrame: lockedFrame,
            mainRowCentered: lockedMainRowCentered,
            totalSize: totalSize,
            in: bounds
        )
        onPlacementChanged(placement)
        if host.frame != placement.hostFrame {
            host.frame = placement.hostFrame
        }
    }
}

@Observable
final class ShotInlineToolbarState {
    var activeTool: ShotAnnotationTool? = nil
    var activeColor: ShotColor = .crimson
    var lineWidth: CGFloat = ShotAnnotationTool.strokeWidthPresets[1]
    var canUndo = false
    var canRedo = false
    var isBeautifyOpen = false
    var beautify: ShotBeautifyConfig
    var isWindowLocked = false
    var includeWindowShadow: Bool
    var subPanelAboveMainRow = false
    var subBarCentered = false
    let liveText: ShotLiveTextState

    init(
        beautify: ShotBeautifyConfig = ShotBeautifyConfig(),
        includeWindowShadow: Bool = true,
        liveText: ShotLiveTextState = ShotLiveTextState()
    ) {
        self.beautify = beautify
        self.includeWindowShadow = includeWindowShadow
        self.liveText = liveText
    }

    func applyPlacement(_ placement: ShotInlineToolbarLayout.Placement) {
        if subPanelAboveMainRow != placement.subPanelAboveMainRow {
            subPanelAboveMainRow = placement.subPanelAboveMainRow
        }
        if subBarCentered != placement.mainRowCentered {
            subBarCentered = placement.mainRowCentered
        }
    }
}

/// 2-tier translucent dark frost floating toolbar rendered inside the opaque full-screen capture overlay.
/// Deliberately avoids `.glassEffect` so it never samples behind the opaque frozen canvas window.
struct ShotInlineToolbarView: View {
    @Bindable var state: ShotInlineToolbarState
    let onSelectTool: (ShotAnnotationTool) -> Void
    let onUndo: () -> Void
    let onRedo: () -> Void
    let onToggleBeautify: () -> Void
    let onBeautifyChanged: () -> Void
    let onBeautifyStyleCommitted: () -> Void
    let onToggleWindowShadow: () -> Void
    let onCopySelectedText: () -> Void
    let onCopyAllText: () -> Void
    let onAction: (ShotImmediateAction) -> Void
    let onCancel: () -> Void
    let onMainRowSizeChanged: (CGSize) -> Void
    let onSizeChanged: (CGSize) -> Void

    @State private var hoveredID: String?

    var body: some View {
        ShotAnchoredDockContainer(
            subPanelAboveMainRow: state.subPanelAboveMainRow,
            mainRowCentered: state.subBarCentered,
            onMainRowSizeChanged: onMainRowSizeChanged,
            onTotalSizeChanged: onSizeChanged
        ) {
            mainRow
        } subPanel: {
            contextualSubPill
        }
    }

    // MARK: - Tier 1: Primary Compact Capsule

    private var mainRow: some View {
        HStack(spacing: 2) {
            ForEach(ShotAnnotationTool.inlineTools) { tool in
                toolButton(tool)
            }

            ShotDarkFrostDivider()

            actionIcon(
                id: "undo",
                symbol: "arrow.uturn.backward",
                help: L10n.tr("撤销 (⌘Z)", "Undo (⌘Z)"),
                isEnabled: state.canUndo,
                action: onUndo
            )

            actionIcon(
                id: "redo",
                symbol: "arrow.uturn.forward",
                help: L10n.tr("重做 (⇧⌘Z)", "Redo (⇧⌘Z)"),
                isEnabled: state.canRedo,
                action: onRedo
            )

            ShotDarkFrostDivider()

            beautifyToggleButton

            if state.isWindowLocked {
                windowShadowChip
            }

            ShotDarkFrostDivider()

            actionIcon(id: "pin", symbol: "pin", help: L10n.tr("贴图置顶 (⌘P)", "Pin to Desktop (⌘P)")) {
                onAction(.pin)
            }
            actionIcon(id: "save", symbol: "square.and.arrow.down", help: L10n.tr("保存 (⌘S)", "Save (⌘S)")) {
                onAction(.save)
            }
            actionIcon(id: "copy", symbol: "doc.on.doc", help: L10n.tr("复制 (⌘C)", "Copy (⌘C)")) {
                onAction(.copy)
            }

            ShotDarkFrostDivider()

            confirmButton

            actionIcon(id: "cancel", symbol: "xmark", help: L10n.tr("取消 (Esc)", "Cancel (Esc)"), action: onCancel)
        }
        .padding(4)
        .frame(height: 34)
        .shotDarkFrostChrome(in: Capsule(), shadowOpacity: 0.38, shadowRadius: 16, shadowY: 6)
    }

    // MARK: - Tier 2: Contextual Sub-Pill (Beautify Popover OR Drawing Style OR Active Text Selection)

    @ViewBuilder
    private var contextualSubPill: some View {
        if state.isBeautifyOpen {
            beautifyPopover
        } else if let tool = state.activeTool, tool.hasStyleOptions {
            drawingStylePill(for: tool)
        } else if state.liveText.hasSelection {
            liveTextSelectionPill
        }
    }

    private var liveTextSelectionPill: some View {
        ShotLiveTextCopyControls(
            liveText: state.liveText,
            style: .darkFrost,
            onCopySelected: onCopySelectedText,
            onCopyAll: onCopyAllText
        )
        .padding(.horizontal, 10)
        .frame(height: 32)
        .shotDarkFrostChrome(in: Capsule())
    }

    private func drawingStylePill(for tool: ShotAnnotationTool) -> some View {
        ShotAnnotationStyleControls(
            tool: tool,
            activeColor: $state.activeColor,
            lineWidth: $state.lineWidth,
            style: .darkFrost
        )
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .shotDarkFrostChrome(in: Capsule())
    }

    private var beautifyPopover: some View {
        ShotBeautifyControls(
            config: $state.beautify,
            layout: .popover,
            onChanged: onBeautifyChanged,
            onCommitStyle: onBeautifyStyleCommitted
        )
        .padding(12)
        .shotDarkFrostChrome(
            in: RoundedRectangle(cornerRadius: 14, style: .continuous),
            shadowOpacity: 0.40,
            shadowRadius: 18,
            shadowY: 6
        )
    }

    // MARK: - Shared Row Controls

    private var beautifyToggleButton: some View {
        let active = state.isBeautifyOpen || state.beautify.isEnabled
        let hovered = hoveredID == "beautify"
        return ShotSymbolIcon("sparkles", baseSize: 12.5)
            .foregroundStyle(active ? Color.white : Color.white.opacity(0.86))
            .frame(width: 26, height: 26)
            .background {
                if state.isBeautifyOpen {
                    Circle().fill(SoftLiveTheme.accent)
                } else if state.beautify.isEnabled {
                    Circle().fill(SoftLiveTheme.accent.opacity(0.45))
                } else if hovered {
                    Circle().fill(Color.white.opacity(0.12))
                }
            }
            .contentShape(Circle())
            .shotTrackHover("beautify", in: $hoveredID)
            .onTapGesture(perform: onToggleBeautify)
            .help(L10n.tr("美化套壳", "Beautify"))
    }

    private var windowShadowChip: some View {
        let disabledByBeautify = state.beautify.isEnabled
        let on = state.includeWindowShadow && !disabledByBeautify
        let hovered = hoveredID == "shadow" && !disabledByBeautify
        return HStack(alignment: .center, spacing: 4) {
            ShotSymbolIcon("square.filled.on.square", baseSize: 11.5)
                .symbolRenderingMode(.hierarchical)
                .frame(width: 14, height: 14, alignment: .center)
            Text(L10n.tr("阴影", "Shadow"))
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(on ? Color.white : Color.white.opacity(0.68))
        .padding(.horizontal, 8)
        .frame(height: 26, alignment: .center)
        .background {
            if on {
                Capsule().fill(SoftLiveTheme.accent.opacity(0.50))
            } else if hovered {
                Capsule().fill(Color.white.opacity(0.12))
            } else {
                Capsule().fill(Color.white.opacity(0.07))
            }
        }
        .opacity(disabledByBeautify ? 0.35 : 1.0)
        .contentShape(Capsule())
        .shotTrackHover("shadow", in: $hoveredID, isEnabled: !disabledByBeautify)
        .onTapGesture {
            guard !disabledByBeautify else { return }
            onToggleWindowShadow()
        }
        .help(
            disabledByBeautify
                ? L10n.tr("美化套壳已开启，阴影由美化面板控制", "Shadow is controlled by Beautify while enabled")
                : L10n.tr("切换窗口原生阴影", "Toggle Native Window Shadow")
        )
    }

    private var confirmButton: some View {
        ShotSymbolIcon("checkmark", baseSize: 12.5, weight: .bold)
            .foregroundStyle(Color.white)
            .frame(width: 34, height: 26)
            .background(SoftLiveTheme.accent, in: Capsule())
            .contentShape(Capsule())
            .onTapGesture {
                onAction(.followPreference)
            }
            .help(L10n.tr("确认到悬浮卡片 (Return)", "Confirm to Quick Access (Return)"))
    }

    private func toolButton(_ tool: ShotAnnotationTool) -> some View {
        let isSelected = state.activeTool == tool
        let id = "tool.\(tool.rawValue)"
        let isHovered = hoveredID == id
        return ShotSymbolIcon(tool.symbolName, baseSize: 12.5)
            .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.84))
            .frame(width: 26, height: 26)
            .background {
                if isSelected {
                    Circle().fill(SoftLiveTheme.accent)
                } else if isHovered {
                    Circle().fill(Color.white.opacity(0.12))
                }
            }
            .contentShape(Circle())
            .shotTrackHover(id, in: $hoveredID)
            .onTapGesture {
                onSelectTool(tool)
            }
            .help(tool.title)
    }

    private func actionIcon(
        id: String,
        symbol: String,
        help: String,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        let isHovered = hoveredID == id && isEnabled
        return ShotSymbolIcon(symbol, baseSize: 12.5)
            .foregroundStyle(Color.white.opacity(isEnabled ? 0.88 : 0.30))
            .frame(width: 26, height: 26)
            .background {
                if isHovered {
                    Circle().fill(Color.white.opacity(0.12))
                }
            }
            .contentShape(Circle())
            .shotTrackHover(id, in: $hoveredID, isEnabled: isEnabled)
            .onTapGesture {
                if isEnabled { action() }
            }
            .help(help)
    }
}
