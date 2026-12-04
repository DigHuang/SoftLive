import AppKit
import SwiftUI

/// Type-erased hit-testing target for floating `FirstMouseHostingView` hosts whose clickable height changes dynamically.
protocol FirstMouseHitTesting: AnyObject {
    var activeTopHeight: CGFloat? { get set }
}

/// Non-activating `NSHostingView` subclass providing first-click responsiveness for floating panels,
/// optional region hit-testing, background drag-to-move, Command stripping, and right-click context menus.
/// Never use on `.fullSizeContentView` windows (`ControlCenterWindow`, `ShotStudioWindow`), which require native `NSHostingView`.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content>, FirstMouseHitTesting {
    var activeTopHeight: CGFloat?
    var hitTestMargin: CGFloat = 0
    var isWindowMovableByDrag = false
    var stripsCommandModifier = false
    var forwardsRightClickMenu = false

    private var mouseDownPoint: NSPoint?

    required init(rootView: Content) {
        super.init(rootView: rootView)
        self.sizingOptions = []
    }

    convenience init(
        rootView: Content,
        sizingOptions: NSHostingSizingOptions = [],
        hitTestMargin: CGFloat = 0,
        isWindowMovableByDrag: Bool = false,
        stripsCommandModifier: Bool = false,
        forwardsRightClickMenu: Bool = false
    ) {
        self.init(rootView: rootView)
        self.sizingOptions = sizingOptions
        self.hitTestMargin = hitTestMargin
        self.isWindowMovableByDrag = isWindowMovableByDrag
        self.stripsCommandModifier = stripsCommandModifier
        self.forwardsRightClickMenu = forwardsRightClickMenu
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Measures SwiftUI intrinsic `fittingSize` on macOS 26 (where `sizingOptions = []` reports `.zero`),
    /// then clears `sizingOptions` back to `[]` so the host never resizes its owning `NSPanel`.
    func measureFittingSize() -> CGSize {
        sizingOptions = [.intrinsicContentSize]
        invalidateIntrinsicContentSize()
        layoutSubtreeIfNeeded()
        let size = fittingSize
        sizingOptions = []
        return size
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if hitTestMargin > 0 || activeTopHeight != nil {
            let local = convert(point, from: superview)
            let fromTop = isFlipped ? local.y : bounds.height - local.y
            let maxTop = (activeTopHeight ?? bounds.height) - hitTestMargin
            if local.x < hitTestMargin
                || local.x > bounds.width - hitTestMargin
                || fromTop < hitTestMargin
                || fromTop > maxTop
            {
                return nil
            }
        }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = isWindowMovableByDrag ? event.locationInWindow : nil
        super.mouseDown(with: eventForForwarding(event))
    }

    override func mouseDragged(with event: NSEvent) {
        let forwarded = eventForForwarding(event)
        if isWindowMovableByDrag,
           let start = mouseDownPoint,
           hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) >= 4
        {
            mouseDownPoint = nil
            window?.performDrag(with: forwarded)
            return
        }
        super.mouseDragged(with: forwarded)
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
        super.mouseUp(with: eventForForwarding(event))
    }

    override func rightMouseDown(with event: NSEvent) {
        guard forwardsRightClickMenu, let menu else {
            super.rightMouseDown(with: event)
            return
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    /// Strips the Command (⌘) modifier so clicking controls while holding ⌘ behaves like a normal click.
    private func eventForForwarding(_ event: NSEvent) -> NSEvent {
        guard stripsCommandModifier, event.modifierFlags.contains(.command) else { return event }
        return NSEvent.mouseEvent(
            with: event.type,
            location: event.locationInWindow,
            modifierFlags: event.modifierFlags.subtracting(.command),
            timestamp: event.timestamp,
            windowNumber: event.windowNumber,
            context: nil,
            eventNumber: event.eventNumber,
            clickCount: event.clickCount,
            pressure: event.pressure
        ) ?? event
    }
}
