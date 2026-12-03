import AppKit
import SwiftUI
import Testing
@testable import SoftLive

struct FrostDropdownTests {
    @Test func menuOriginPlacesMenuStrictlyBelowTriggerAndAlignsEdge() {
        let bounds = CGRect(x: 0, y: 0, width: 120, height: 28)

        let leadingWider = FrostDropdownLayout.menuOrigin(
            bounds: bounds,
            menuWidth: 180,
            alignment: .leading
        )
        #expect(leadingWider == NSPoint(x: 0, y: 34))

        let trailingWider = FrostDropdownLayout.menuOrigin(
            bounds: bounds,
            menuWidth: 180,
            alignment: .trailing
        )
        #expect(trailingWider == NSPoint(x: -60, y: 34))
        #expect(trailingWider.x + 180 == bounds.width)

        let trailingNarrower = FrostDropdownLayout.menuOrigin(
            bounds: bounds,
            menuWidth: 90,
            alignment: .trailing
        )
        #expect(trailingNarrower == NSPoint(x: 0, y: 34))
    }

    @Test func buildMenuPreservesCheckmarksIconsSeparatorsEnabledStateAndActions() throws {
        final class Receiver: NSObject {
            @objc func handle(_ sender: NSMenuItem) {
                guard let box = sender.representedObject as? FrostMenuActionBox else { return }
                box.handler()
            }
        }

        let sourceIcon = NSImage(size: NSSize(width: 24, height: 24))
        var invokedTitle: String?
        let receiver = Receiver()

        let menu = FrostDropdownLayout.buildMenu(
            entries: [
                .item(title: "First", image: sourceIcon, isSelected: true) {
                    invokedTitle = "First"
                },
                .separator,
                .item(title: "Disabled", isEnabled: false) {
                    invokedTitle = "Disabled"
                },
                .item(title: "Third") {
                    invokedTitle = "Third"
                },
            ],
            minimumWidth: 132,
            customAction: (target: receiver, action: #selector(Receiver.handle(_:)))
        )

        #expect(menu.minimumWidth == 132)
        #expect(menu.items.count == 4)

        let first = menu.items[0]
        #expect(first.title == "First")
        #expect(first.state == .on)
        #expect(first.isEnabled)
        #expect(first.image?.size == NSSize(width: 16, height: 16))
        #expect(sourceIcon.size == NSSize(width: 24, height: 24))

        #expect(menu.items[1].isSeparatorItem)

        let disabled = menu.items[2]
        #expect(!disabled.isEnabled)
        #expect(disabled.action == nil)
        #expect(disabled.target == nil)

        let third = menu.items[3]
        #expect(third.state == .off)
        #expect(third.isEnabled)
        let selector = try #require(third.action)
        _ = (third.target as? NSObject)?.perform(selector, with: third)
        #expect(invokedTitle == "Third")
    }

    @Test func hostedDropdownExposesPopUpButtonAccessibility() throws {
        let dropdown = FrostDropdown(
            entries: [
                .item(title: "NetEase Music", isSelected: false) {},
                .item(title: "Apple Music", isSelected: true) {},
            ],
            chrome: .controlCenter,
            alignment: .trailing,
            indicator: .picker,
            accessibilityLabel: "Preferred Player",
            accessibilityValue: "Apple Music"
        ) {
            Text("Apple Music")
                .font(.system(size: 12.5))
        }

        let host = NSHostingView(rootView: dropdown)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()

        #expect(host.fittingSize.height == 28)

        let trigger = try #require(findSubview(ofType: DropdownTriggerNSView.self, in: host))
        #expect(trigger.isFlipped)
        #expect(trigger.acceptsFirstMouse(for: nil))
        #expect(trigger.isAccessibilityElement())
        #expect(trigger.accessibilityRole() == .popUpButton)
        #expect(trigger.accessibilityLabel() == "Preferred Player")
        #expect(trigger.accessibilityValue() as? String == "Apple Music")
        #expect(trigger.bounds.size.width >= 90)
        #expect(trigger.bounds.size.height == 28)
    }

    @Test func disabledDropdownDisablesFirstMouseTrackingAndAccessibilityPress() throws {
        let dropdown = FrostDropdown(
            entries: [.item(title: "Frost", isSelected: true) {}],
            chrome: .controlCenter,
            accessibilityLabel: "Default Backdrop",
            accessibilityValue: "Frost"
        ) {
            Text("Frost")
        }
        .disabled(true)

        let host = NSHostingView(rootView: dropdown)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()

        let trigger = try #require(findSubview(ofType: DropdownTriggerNSView.self, in: host))
        #expect(!trigger.isEnabled)
        #expect(!trigger.acceptsFirstMouse(for: nil))
        #expect(!trigger.isAccessibilityEnabled())
        #expect(!trigger.accessibilityPerformPress())
        #expect(trigger.trackingAreas.isEmpty)
    }

    @Test func buildMenuSubmenuAndDefaultDispatcherWorkCleanly() throws {
        var selectedValue: Int?
        let menu = FrostDropdownLayout.buildMenu(entries: [
            .submenu(
                title: "Opacity",
                entries: [
                    .item(title: "100%", isSelected: true) { selectedValue = 100 },
                    .item(title: "60%") { selectedValue = 60 },
                ]
            ),
        ])

        #expect(menu.items.count == 1)
        let submenuItem = menu.items[0]
        #expect(submenuItem.title == "Opacity")
        let submenu = try #require(submenuItem.submenu)
        #expect(submenu.items.count == 2)
        #expect(submenu.items[0].state == .on)

        let second = submenu.items[1]
        let selector = try #require(second.action)
        _ = (second.target as? NSObject)?.perform(selector, with: second)
        #expect(selectedValue == 60)
    }

    @Test func firstMouseHostingViewStripsCommandModifierEvenWhenDragDisabled() throws {
        final class MouseProbeResponder: NSResponder {
            var lastDownHadCommand: Bool?
            var lastUpHadCommand: Bool?

            override func mouseDown(with event: NSEvent) {
                lastDownHadCommand = event.modifierFlags.contains(.command)
            }

            override func mouseUp(with event: NSEvent) {
                lastUpHadCommand = event.modifierFlags.contains(.command)
            }
        }

        let host = FirstMouseHostingView(
            rootView: EmptyView(),
            sizingOptions: [],
            isWindowMovableByDrag: false,
            stripsCommandModifier: true
        )
        host.frame = NSRect(x: 0, y: 0, width: 100, height: 40)
        let probe = MouseProbeResponder()
        host.nextResponder = probe

        let downEvent = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: 20, y: 20),
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )
        )
        let upEvent = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: NSPoint(x: 20, y: 20),
                modifierFlags: [.command],
                timestamp: 0.05,
                windowNumber: 0,
                context: nil,
                eventNumber: 2,
                clickCount: 1,
                pressure: 0
            )
        )

        host.mouseDown(with: downEvent)
        host.mouseUp(with: upEvent)
        #expect(probe.lastDownHadCommand == false)
        #expect(probe.lastUpHadCommand == false)
    }

    @Test func frostDropdownRespectsMinWidthAndExpandsForLongLabels() throws {
        let shortDropdown = FrostDropdown(
            entries: [.item(title: "80%", isSelected: true) {}],
            chrome: .controlCenter,
            minWidth: ControlCenterForm.controlMinWidth,
            accessibilityLabel: "CPU Alert Threshold",
            accessibilityValue: "80%"
        ) {
            Text("80%")
                .font(.system(size: 12.5))
        }

        let shortHost = NSHostingView(rootView: shortDropdown)
        shortHost.frame = NSRect(origin: .zero, size: shortHost.fittingSize)
        shortHost.layoutSubtreeIfNeeded()
        #expect(shortHost.fittingSize.width == ControlCenterForm.controlMinWidth)
        #expect(shortHost.fittingSize.height == FrostControlSize.regular.height)

        let shortTrigger = try #require(findSubview(ofType: DropdownTriggerNSView.self, in: shortHost))
        #expect(shortTrigger.bounds.size.width == ControlCenterForm.controlMinWidth)
        #expect(shortTrigger.bounds.size.height == FrostControlSize.regular.height)

        let longDropdown = FrostDropdown(
            entries: [.item(title: "Very Long Localized Option Label", isSelected: true) {}],
            chrome: .controlCenter,
            minWidth: ControlCenterForm.controlMinWidth
        ) {
            Text("Very Long Localized Option Label")
                .font(.system(size: 12.5))
        }

        let longHost = NSHostingView(rootView: longDropdown)
        longHost.frame = NSRect(origin: .zero, size: longHost.fittingSize)
        longHost.layoutSubtreeIfNeeded()
        #expect(longHost.fittingSize.width > ControlCenterForm.controlMinWidth)
        #expect(longHost.fittingSize.height == FrostControlSize.regular.height)
    }

    @Test func frostPickerSeparatesConciseTriggerLabelFromDetailedMenuLabel() throws {
        let picker = FrostPicker(
            title: "Shortcut Preset",
            options: ShotShortcutPreset.allCases,
            selection: .constant(.macOSCompatible),
            minWidth: ControlCenterForm.controlMinWidth,
            label: { $0.displayName },
            menuLabel: { "\($0.displayName) (\($0.summary))" }
        )

        let host = NSHostingView(rootView: picker)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()

        #expect(host.fittingSize.width == ControlCenterForm.controlMinWidth)
        #expect(host.fittingSize.height == FrostControlSize.regular.height)

        let trigger = try #require(findSubview(ofType: DropdownTriggerNSView.self, in: host))
        #expect(trigger.accessibilityValue() as? String == ShotShortcutPreset.macOSCompatible.displayName)
        let menu = FrostDropdownLayout.buildMenu(entries: trigger.entries)
        #expect(menu.items.count == ShotShortcutPreset.allCases.count)
        #expect(menu.items[0].title.contains(ShotShortcutPreset.macOSCompatible.summary))
    }

    @Test func frostButtonsAndSegmentedControlsEnforceTwoTierScaleAndConcentricRadii() {
        #expect(FrostControlSize.regular.height == 28)
        #expect(FrostControlSize.regular.cornerRadius == 7)
        #expect(FrostControlSize.regular.innerCornerRadius == 5)
        #expect(FrostControlSize.compact.height == 26)
        #expect(FrostControlSize.compact.cornerRadius == 6.5)
        #expect(FrostControlSize.compact.innerCornerRadius == 4.5)

        let regularButtonHost = NSHostingView(
            rootView: Button("Choose…") {}
                .buttonStyle(FrostButtonStyle(role: .secondary, size: .regular))
        )
        #expect(regularButtonHost.fittingSize.height == 28)
        #expect(regularButtonHost.fittingSize.width >= 68)

        let compactButtonHost = NSHostingView(
            rootView: Button("Rescan") {}
                .buttonStyle(FrostButtonStyle(role: .destructive, size: .compact))
        )
        #expect(compactButtonHost.fittingSize.height == 26)

        let quickActionHost = NSHostingView(
            rootView: Button("Record Screen") {}
                .buttonStyle(FrostQuickActionButtonStyle())
        )
        #expect(quickActionHost.fittingSize.height == FrostQuickActionButtonStyle.height)

        let twoSegmentHost = NSHostingView(
            rootView: FrostSegmentedControl(
                options: ShotRecordingFormat.allCases,
                selection: .constant(.mp4),
                size: .regular,
                minWidth: ControlCenterForm.controlMinWidth,
                label: { $0.displayName }
            )
        )
        #expect(twoSegmentHost.fittingSize.width == ControlCenterForm.controlMinWidth)
        #expect(twoSegmentHost.fittingSize.height == 28)

        let wideSegmentHost = NSHostingView(
            rootView: FrostSegmentedControl(
                options: AppLanguage.allCases,
                selection: .constant(.system),
                size: .regular,
                minWidth: ControlCenterForm.controlMinWidth,
                label: { $0.displayName }
            )
        )
        #expect(wideSegmentHost.fittingSize.width >= ControlCenterForm.controlMinWidth)
        #expect(wideSegmentHost.fittingSize.height == 28)

        let compactOptionalHost = NSHostingView(
            rootView: FrostSegmentedControl(
                options: ["Full Uninstall", "Reset Data"],
                selected: nil,
                size: .compact,
                label: { $0 },
                onSelect: { _ in }
            )
        )
        #expect(compactOptionalHost.fittingSize.height == 26)
    }

    private func findSubview<T: NSView>(ofType type: T.Type, in root: NSView) -> T? {
        if let match = root as? T {
            return match
        }
        for subview in root.subviews {
            if let match = findSubview(ofType: type, in: subview) {
                return match
            }
        }
        return nil
    }
}
