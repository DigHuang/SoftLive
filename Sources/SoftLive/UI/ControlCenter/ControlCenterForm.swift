import AppKit
import SwiftUI

/// Shared form layout primitives for `ControlCenterWindow` and its tab panes.
/// Preserves uniform header/card/row metrics (`15 pt` title + `7 pt` gap -> card top at `y = 50 pt`, `18 pt` group spacing)
/// so switching between Control Center tabs never shifts vertical alignment.
enum ControlCenterForm {
    static let groupSpacing: CGFloat = 18

    static var rowDivider: some View {
        Rectangle()
            .fill(SoftLiveTheme.hairline)
            .frame(height: 0.5)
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
        .frame(height: 42)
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
        icon: ((Option) -> NSImage?)? = nil
    ) -> some View {
        let current = selection.wrappedValue
        let currentLabel = label(current)
        let currentIcon = icon?(current)
        let entries: [FrostMenuEntry] = options.map { option in
            .item(
                title: label(option),
                image: icon?(option),
                isSelected: option == current
            ) {
                selection.wrappedValue = option
            }
        }

        return row(title) {
            FrostDropdown(
                entries: entries,
                chrome: .controlCenter,
                alignment: .trailing,
                indicator: .picker,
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
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
            }
        }
    }

    static func segmentedPicker<Option: Hashable>(
        options: [Option],
        selection: Binding<Option>,
        label: @escaping (Option) -> String
    ) -> some View {
        Picker("", selection: selection) {
            ForEach(options, id: \.self) { option in
                Text(label(option))
                    .tag(option)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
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
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(SoftLiveTheme.surface)
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(SoftLiveTheme.hairline, lineWidth: 0.5)
                    }
            }
        }
    }
}
