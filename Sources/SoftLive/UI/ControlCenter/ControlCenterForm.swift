import AppKit
import SwiftUI

/// Shared form layout primitives for `ControlCenterWindow` and its tab panes.
/// Preserves uniform header/card/row metrics (`15 pt` title + `7 pt` gap -> card top at `y = 50 pt`, `18 pt` group spacing)
/// so switching between Control Center tabs never shifts vertical alignment.
enum ControlCenterForm {
    static let groupSpacing: CGFloat = 18
    /// Baseline trailing control width aligned with `KeyboardShortcuts.Recorder`, `FrostPicker`, and 2-segment `FrostSegmentedControl`.
    static let controlMinWidth: CGFloat = 138

    static var rowDivider: some View {
        SoftLiveTheme.hairlineDivider()
            .padding(.leading, 16)
    }

    static func group<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        groupContainer(
            header: { groupTitle(title) },
            content: content
        )
    }

    static func group<Trailing: View, Content: View>(
        title: String,
        @ViewBuilder trailing: () -> Trailing,
        @ViewBuilder content: () -> Content
    ) -> some View {
        groupContainer(
            header: {
                HStack(alignment: .center, spacing: 8) {
                    groupTitle(title)
                    Spacer(minLength: 8)
                    trailing()
                        .padding(.trailing, 4)
                }
            },
            content: content
        )
    }

    static func row<Control: View>(
        _ title: String,
        height: CGFloat = 42,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 8)
            control()
        }
        .padding(.horizontal, 16)
        .frame(height: height)
    }

    static func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        row(title) {
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }

    static func menuPickerRow<Option: Hashable>(
        _ title: String,
        options: [Option],
        selection: Binding<Option>,
        label: @escaping (Option) -> String,
        menuLabel: ((Option) -> String)? = nil,
        icon: ((Option) -> NSImage?)? = nil
    ) -> some View {
        row(title) {
            FrostPicker(
                title: title,
                options: options,
                selection: selection,
                minWidth: controlMinWidth,
                label: label,
                menuLabel: menuLabel,
                icon: icon
            )
        }
    }

    static func segmentedPicker<Option: Hashable>(
        options: [Option],
        selection: Binding<Option>,
        size: FrostControlSize = .regular,
        minWidth: CGFloat? = controlMinWidth,
        label: @escaping (Option) -> String
    ) -> some View {
        FrostSegmentedControl(
            options: options,
            selection: selection,
            size: size,
            minWidth: minWidth,
            label: label
        )
    }

    static func actionButton(
        _ title: String,
        role: FrostButtonRole = .secondary,
        size: FrostControlSize = .regular,
        action: @escaping () -> Void
    ) -> some View {
        Button(title, action: action)
            .buttonStyle(FrostButtonStyle(role: role, size: size))
    }

    static func binding<Value>(
        _ preferences: Preferences,
        _ keyPath: ReferenceWritableKeyPath<Preferences, Value>
    ) -> Binding<Value> {
        Binding(
            get: { preferences[keyPath: keyPath] },
            set: { preferences[keyPath: keyPath] = $0 }
        )
    }

    private static func groupTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 4)
    }

    private static func groupContainer<Header: View, Content: View>(
        @ViewBuilder header: () -> Header,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            header()
                .frame(height: 15, alignment: .leading)

            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .frostSurfaceCard(cornerRadius: 12)
        }
    }
}
