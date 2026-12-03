import AppKit
import SwiftUI

/// Two-tier Frost Instrument control scale shared across Control Center forms and workbench toolbars.
enum FrostControlSize: Equatable, Sendable {
    /// Form tier (`42 pt` rows and empty-state primary actions): `28 pt` height, `7 pt` radius.
    case regular
    /// Workbench / toolbar tier (Cleaner workspace bars and inline toolbars): `26 pt` height, `6.5 pt` radius.
    case compact

    var height: CGFloat {
        switch self {
        case .regular: 28
        case .compact: 26
        }
    }

    var cornerRadius: CGFloat {
        switch self {
        case .regular: 7
        case .compact: 6.5
        }
    }

    /// Concentric inner radius (`cornerRadius - trackPadding`) for segmented thumbs.
    var innerCornerRadius: CGFloat {
        switch self {
        case .regular: 5
        case .compact: 4.5
        }
    }

    var fontSize: CGFloat {
        switch self {
        case .regular: 12.5
        case .compact: 11.5
        }
    }

    var segmentFontSize: CGFloat {
        switch self {
        case .regular: 12
        case .compact: 11
        }
    }

    var textButtonFontSize: CGFloat {
        switch self {
        case .regular: 11.5
        case .compact: 11
        }
    }

    var horizontalPadding: CGFloat {
        switch self {
        case .regular: 11
        case .compact: 10
        }
    }

    var segmentHorizontalPadding: CGFloat {
        switch self {
        case .regular: 8
        case .compact: 9
        }
    }

    var iconSize: CGFloat {
        switch self {
        case .regular: 11.5
        case .compact: 10.5
        }
    }

    var defaultMinButtonWidth: CGFloat? {
        switch self {
        case .regular: 68
        case .compact: nil
        }
    }
}

/// Visual emphasis role for `FrostButtonStyle`.
enum FrostButtonRole: Equatable, Sendable {
    case secondary
    case prominent
    case destructive

    fileprivate var fontWeight: Font.Weight {
        switch self {
        case .secondary: .medium
        case .prominent, .destructive: .semibold
        }
    }
}

/// Unified Frost Instrument button style with crisp hover, press, and disabled states.
struct FrostButtonStyle: ButtonStyle {
    var role: FrostButtonRole = .secondary
    var size: FrostControlSize = .regular
    var minWidth: CGFloat? = nil

    func makeBody(configuration: Configuration) -> some View {
        Content(
            configuration: configuration,
            role: role,
            size: size,
            minWidth: minWidth
        )
    }

    private struct Content: View {
        let configuration: Configuration
        let role: FrostButtonRole
        let size: FrostControlSize
        let minWidth: CGFloat?

        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorScheme) private var colorScheme
        @State private var isHovered = false

        private var isDark: Bool { colorScheme == .dark }
        private var resolvedMinWidth: CGFloat? {
            if let minWidth {
                return minWidth > 0 ? minWidth : nil
            }
            return size.defaultMinButtonWidth
        }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: size.cornerRadius, style: .continuous)

            configuration.label
                .font(.system(size: size.fontSize, weight: role.fontWeight))
                .foregroundStyle(foregroundColor)
                .lineLimit(1)
                .padding(.horizontal, size.horizontalPadding)
                .frame(minWidth: resolvedMinWidth, minHeight: size.height, maxHeight: size.height)
                .fixedSize(horizontal: true, vertical: true)
                .background {
                    buttonBackground(shape: shape)
                }
                .overlay {
                    if role == .secondary {
                        shape.strokeBorder(SoftLiveTheme.hairline, lineWidth: 0.5)
                    }
                }
                .opacity(isEnabled ? 1 : 0.45)
                .contentShape(shape)
                .onHover { hovering in
                    isHovered = isEnabled && hovering
                }
                .onChange(of: isEnabled) { _, enabled in
                    if !enabled {
                        isHovered = false
                    }
                }
        }

        private var foregroundColor: Color {
            switch role {
            case .secondary: .primary
            case .prominent, .destructive: .white
            }
        }

        @ViewBuilder
        private func buttonBackground(shape: RoundedRectangle) -> some View {
            switch role {
            case .secondary:
                shape.fill(secondaryFill)
            case .prominent:
                filledBackground(
                    token: SoftLiveTheme.accent,
                    darkOpacity: 0.88,
                    shape: shape
                )
            case .destructive:
                filledBackground(
                    token: SoftLiveTheme.critical,
                    darkOpacity: 0.72,
                    shape: shape
                )
            }
        }

        private var secondaryFill: Color {
            guard isEnabled else { return SoftLiveTheme.insetWell }
            if configuration.isPressed { return SoftLiveTheme.controlActive }
            if isHovered { return SoftLiveTheme.controlHover }
            return SoftLiveTheme.insetWell
        }

        private func filledBackground(
            token: Color,
            darkOpacity: Double,
            shape: RoundedRectangle
        ) -> some View {
            shape
                .fill(Color.black)
                .overlay {
                    shape.fill(token.opacity(isDark ? darkOpacity : 1.0))
                }
                .overlay {
                    if isEnabled {
                        if configuration.isPressed {
                            shape.fill(Color.black.opacity(0.14))
                        } else if isHovered {
                            shape.fill(Color.white.opacity(0.08))
                        }
                    }
                }
        }
    }
}

/// Unified text-link button style for section header trailing actions and inline links.
struct FrostTextButtonStyle: ButtonStyle {
    var size: FrostControlSize = .regular
    var foreground: Color = SoftLiveTheme.accent

    func makeBody(configuration: Configuration) -> some View {
        Content(configuration: configuration, size: size, foreground: foreground)
    }

    private struct Content: View {
        let configuration: Configuration
        let size: FrostControlSize
        let foreground: Color

        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .font(.system(size: size.textButtonFontSize, weight: .medium))
                .foregroundStyle(foreground)
                .lineLimit(1)
                .opacity(effectiveOpacity)
                .fixedSize(horizontal: true, vertical: false)
                .contentShape(Rectangle())
                .onHover { hovering in
                    isHovered = isEnabled && hovering
                }
                .onChange(of: isEnabled) { _, enabled in
                    if !enabled {
                        isHovered = false
                    }
                }
        }

        private var effectiveOpacity: Double {
            guard isEnabled else { return 0.45 }
            if configuration.isPressed { return 0.58 }
            if isHovered { return 0.78 }
            return 1.0
        }
    }
}

/// Tactile `36 pt` quick-launch card button style for top-level action strips (such as Shot Quick Capture).
struct FrostQuickActionButtonStyle: ButtonStyle {
    static let height: CGFloat = 36
    static let cornerRadius: CGFloat = 9

    func makeBody(configuration: Configuration) -> some View {
        Content(configuration: configuration)
    }

    private struct Content: View {
        let configuration: Configuration

        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: FrostQuickActionButtonStyle.cornerRadius, style: .continuous)

            configuration.label
                .frame(maxWidth: .infinity)
                .frame(height: FrostQuickActionButtonStyle.height)
                .padding(.horizontal, 8)
                .background {
                    shape.fill(backgroundFill)
                }
                .overlay {
                    shape.strokeBorder(borderColor, lineWidth: 0.5)
                }
                .opacity(isEnabled ? 1 : 0.48)
                .contentShape(shape)
                .onHover { hovering in
                    isHovered = isEnabled && hovering
                }
                .onChange(of: isEnabled) { _, enabled in
                    if !enabled {
                        isHovered = false
                    }
                }
        }

        private var backgroundFill: Color {
            guard isEnabled else { return SoftLiveTheme.insetWell }
            if configuration.isPressed { return SoftLiveTheme.controlActive }
            if isHovered { return SoftLiveTheme.selectionFill }
            return SoftLiveTheme.insetWell
        }

        private var borderColor: Color {
            guard isEnabled else { return SoftLiveTheme.hairline }
            if configuration.isPressed { return SoftLiveTheme.accent.opacity(0.60) }
            if isHovered { return SoftLiveTheme.accent.opacity(0.45) }
            return SoftLiveTheme.hairline
        }
    }
}

/// Unified Frost Instrument segmented control with equal-width segments and concentric track/thumb radii.
/// Supports both required bindings and optional selection states (such as Cleaner's Full Uninstall / Reset Data presets).
struct FrostSegmentedControl<Option: Hashable>: View {
    private static var trackPadding: CGFloat { 2 }
    private static var segmentSpacing: CGFloat { 2 }

    private let options: [Option]
    private let selected: Option?
    private let size: FrostControlSize
    private let minWidth: CGFloat?
    private let label: (Option) -> String
    private let onSelect: (Option) -> Void

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    init(
        options: [Option],
        selection: Binding<Option>,
        size: FrostControlSize = .regular,
        minWidth: CGFloat? = nil,
        label: @escaping (Option) -> String
    ) {
        self.options = options
        self.selected = selection.wrappedValue
        self.size = size
        self.minWidth = minWidth
        self.label = label
        self.onSelect = { selection.wrappedValue = $0 }
    }

    init(
        options: [Option],
        selected: Option?,
        size: FrostControlSize = .regular,
        minWidth: CGFloat? = nil,
        label: @escaping (Option) -> String,
        onSelect: @escaping (Option) -> Void
    ) {
        self.options = options
        self.selected = selected
        self.size = size
        self.minWidth = minWidth
        self.label = label
        self.onSelect = onSelect
    }

    private var innerMinWidth: CGFloat? {
        guard let minWidth else { return nil }
        return max(0, minWidth - Self.trackPadding * 2)
    }

    var body: some View {
        let trackShape = RoundedRectangle(cornerRadius: size.cornerRadius, style: .continuous)

        EqualWidthSegmentsLayout(minTotalWidth: innerMinWidth, spacing: Self.segmentSpacing) {
            ForEach(options, id: \.self) { option in
                let isSelected = selected == option
                Button {
                    guard isEnabled else { return }
                    withAnimation(.snappy(duration: 0.14)) {
                        onSelect(option)
                    }
                } label: {
                    Text(label(option))
                        .lineLimit(1)
                }
                .buttonStyle(
                    FrostSegmentButtonStyle(
                        isSelected: isSelected,
                        size: size,
                        isDark: colorScheme == .dark
                    )
                )
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(Self.trackPadding)
        .frame(height: size.height)
        .fixedSize(horizontal: true, vertical: true)
        .background(SoftLiveTheme.insetWell, in: trackShape)
        .overlay {
            trackShape.strokeBorder(SoftLiveTheme.hairline, lineWidth: 0.5)
        }
        .opacity(isEnabled ? 1 : 0.48)
    }
}

private struct FrostSegmentButtonStyle: ButtonStyle {
    let isSelected: Bool
    let size: FrostControlSize
    let isDark: Bool

    func makeBody(configuration: Configuration) -> some View {
        Content(
            configuration: configuration,
            isSelected: isSelected,
            size: size,
            isDark: isDark
        )
    }

    private struct Content: View {
        let configuration: Configuration
        let isSelected: Bool
        let size: FrostControlSize
        let isDark: Bool

        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: size.innerCornerRadius, style: .continuous)

            configuration.label
                .font(.system(size: size.segmentFontSize, weight: isSelected ? .medium : .regular))
                .foregroundStyle(foregroundColor)
                .padding(.horizontal, size.segmentHorizontalPadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    segmentBackground(shape: shape)
                }
                .contentShape(shape)
                .onHover { hovering in
                    isHovered = isEnabled && hovering
                }
                .onChange(of: isEnabled) { _, enabled in
                    if !enabled {
                        isHovered = false
                    }
                }
        }

        private var foregroundColor: Color {
            if isSelected { return .primary }
            if isEnabled && (isHovered || configuration.isPressed) {
                return .primary.opacity(0.85)
            }
            return .secondary
        }

        @ViewBuilder
        private func segmentBackground(shape: RoundedRectangle) -> some View {
            if isSelected {
                if isDark {
                    shape
                        .fill(Color.white.opacity(0.14))
                        .overlay {
                            shape.strokeBorder(Color.white.opacity(0.11), lineWidth: 0.5)
                        }
                } else {
                    shape
                        .fill(SoftLiveTheme.surface)
                        .overlay {
                            shape.strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5)
                        }
                        .shadow(color: Color.black.opacity(0.08), radius: 1.5, x: 0, y: 0.5)
                }
            } else if isEnabled && configuration.isPressed {
                shape.fill(SoftLiveTheme.controlActive.opacity(0.75))
            } else if isEnabled && isHovered {
                shape.fill(SoftLiveTheme.controlHover.opacity(0.65))
            }
        }
    }
}

/// Equal-width horizontal layout for `FrostSegmentedControl` without `GeometryReader`.
private nonisolated struct EqualWidthSegmentsLayout: Layout {
    let minTotalWidth: CGFloat?
    let spacing: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard !subviews.isEmpty else { return .zero }

        var maxCellWidth: CGFloat = 0
        var maxHeight: CGFloat = 0
        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            maxCellWidth = max(maxCellWidth, ideal.width)
            maxHeight = max(maxHeight, ideal.height)
        }

        let totalSpacing = spacing * CGFloat(max(subviews.count - 1, 0))
        let naturalTotal = ceil(maxCellWidth) * CGFloat(subviews.count) + totalSpacing
        let resolvedWidth = max(naturalTotal, minTotalWidth ?? 0)
        let resolvedHeight = proposal.height ?? maxHeight
        return CGSize(width: ceil(resolvedWidth), height: resolvedHeight)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard !subviews.isEmpty else { return }

        let totalSpacing = spacing * CGFloat(max(subviews.count - 1, 0))
        let cellWidth = max(0, (bounds.width - totalSpacing) / CGFloat(subviews.count))
        let cellProposal = ProposedViewSize(width: cellWidth, height: bounds.height)

        for (index, subview) in subviews.enumerated() {
            let x = bounds.minX + CGFloat(index) * (cellWidth + spacing)
            subview.place(
                at: CGPoint(x: x, y: bounds.midY),
                anchor: .leading,
                proposal: cellProposal
            )
        }
    }
}
