import AppKit
import CoreGraphics
import Observation
import VisionKit

@Observable
final class ShotLiveTextState {
    var isActive = false
    var hasSelection = false
    var selectedText = ""
    var fullText = ""
}

enum ShotLiveTextHitMode: Sendable {
    /// Claims only recognized text regions (with margin tolerance); empty pixels pass through (e.g. pinned windows).
    case textOnly
    /// Claims the full overlay interior (yielding only to `shouldPassThroughPoint`), enabling margin-start multi-line sweeps.
    case fullInterior
}

/// Transparent `NSView` container around Apple VisionKit's `ImageAnalysisOverlayView` that supports
/// either text-only passthrough (`.textOnly`) or full-interior selection (`.fullInterior`), always yielding
/// to explicit passthrough zones such as resize handles or Space-pan.
private final class ShotPassthroughLiveTextView: NSView {
    let overlayView: ImageAnalysisOverlayView

    var hitMode: ShotLiveTextHitMode = .textOnly {
        didSet {
            if hitMode != oldValue {
                isTrackingTextDrag = false
            }
        }
    }

    var isInteractionEnabled = true {
        didSet {
            if !isInteractionEnabled {
                isTrackingTextDrag = false
            }
        }
    }

    /// Optional superview-coordinate predicate that forces passthrough (e.g. selection resize handles or Space-pan).
    var shouldPassThroughPoint: ((CGPoint) -> Bool)?

    private var isTrackingTextDrag = false

    override init(frame frameRect: NSRect) {
        let overlay = ImageAnalysisOverlayView(frame: NSRect(origin: .zero, size: frameRect.size))
        overlay.autoresizingMask = [.width, .height]
        overlay.preferredInteractionTypes = [.textSelection]
        overlay.isSupplementaryInterfaceHidden = true
        overlay.selectableItemsHighlighted = false
        self.overlayView = overlay
        super.init(frame: frameRect)
        addSubview(overlay)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        if overlayView.frame != bounds {
            overlayView.frame = bounds
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let currentType = NSApp.currentEvent?.type
        let passesThrough = shouldPassThroughPoint?(point) ?? false
        let local = convert(point, from: superview)
        let hitTolerance: CGFloat = (overlayView.hasActiveTextSelection && currentType == .rightMouseDown) ? 12 : 5

        let decision = ShotLiveTextOverlay.shouldClaimHit(
            isInteractionEnabled: isInteractionEnabled,
            isHidden: isHidden,
            hasAnalysis: overlayView.analysis != nil,
            hitMode: hitMode,
            pointInBounds: bounds.contains(local),
            passesThrough: passesThrough,
            isTrackingTextDrag: isTrackingTextDrag,
            eventType: currentType,
            pressedMouseButtons: NSEvent.pressedMouseButtons
        ) {
            hasTextNear(local, tolerance: hitTolerance)
        }

        isTrackingTextDrag = decision.nextTrackingTextDrag
        return decision.shouldClaim ? super.hitTest(point) : nil
    }

    /// Queries VisionKit's `hasText(at:)` in flipped top-left view coordinates (matching its internal `VKCImageAnalysisOverlayView`)
    /// with a small neighborhood margin so glyph edges feel natural without intercepting nearby empty space.
    private func hasTextNear(_ localPoint: CGPoint, tolerance: CGFloat = 5) -> Bool {
        guard overlayView.analysis != nil else { return false }
        let probes = ShotLiveTextOverlay.textProbePoints(
            localPoint: localPoint,
            boundsSize: overlayView.bounds.size,
            isFlipped: overlayView.isFlipped,
            tolerance: tolerance
        )
        return probes.contains { overlayView.hasText(at: $0) }
    }
}

/// Shared AppKit wrapper around `ImageAnalysisOverlayView` for automatic silent on-screenshot text selection.
/// Analyzes on demand when a capture/pin/editor surface is shown, passes empty pixels through, and unmounts on close.
final class ShotLiveTextOverlay: NSObject, ImageAnalysisOverlayViewDelegate {
    let state = ShotLiveTextState()

    var onCopyText: ((String) -> Void)?
    var onEscape: (() -> Void)?
    var onSelectionChanged: ((Bool) -> Void)?

    var hitMode: ShotLiveTextHitMode = .textOnly {
        didSet {
            containerView?.hitMode = hitMode
        }
    }

    var shouldPassThroughPoint: ((CGPoint) -> Bool)? {
        didSet {
            containerView?.shouldPassThroughPoint = shouldPassThroughPoint
        }
    }

    /// Suspends hit-testing and hides selection chrome without discarding the cached `ImageAnalysis`.
    var isInteractionEnabled = true {
        didSet {
            guard isInteractionEnabled != oldValue else { return }
            if !isInteractionEnabled {
                _ = clearSelection()
            }
            containerView?.isInteractionEnabled = isInteractionEnabled
            containerView?.isHidden = !isInteractionEnabled
        }
    }

    var hasRecognizedText: Bool {
        !state.fullText.isEmpty
    }

    private weak var hostView: NSView?
    private var containerView: ShotPassthroughLiveTextView?
    private var analysisTask: Task<Void, Never>?

    isolated deinit {
        deactivate()
    }

    /// Returns `true` when `view` is the Live Text container or any of its VisionKit descendants.
    func containsHit(_ view: NSView?) -> Bool {
        guard let view, let containerView else { return false }
        return view.isDescendant(of: containerView)
    }

    /// Pure neighborhood probe generator in VisionKit's top-left coordinate space (shared with unit tests).
    static func textProbePoints(
        localPoint: CGPoint,
        boundsSize: CGSize,
        isFlipped: Bool,
        tolerance: CGFloat = 5
    ) -> [CGPoint] {
        guard boundsSize.width > 0, boundsSize.height > 0 else { return [] }
        let flippedY = isFlipped ? localPoint.y : (boundsSize.height - localPoint.y)
        let center = CGPoint(x: localPoint.x, y: flippedY)
        guard tolerance > 0 else { return [center] }
        let offsets: [(CGFloat, CGFloat)] = [
            (-tolerance, 0),
            (tolerance, 0),
            (0, -tolerance),
            (0, tolerance),
        ]
        var points = [center]
        points.reserveCapacity(5)
        for (dx, dy) in offsets {
            points.append(
                CGPoint(
                    x: min(max(0, center.x + dx), boundsSize.width),
                    y: min(max(0, center.y + dy), boundsSize.height)
                )
            )
        }
        return points
    }

    /// Pure hit-testing decision shared by the passthrough container and unit tests.
    static func shouldClaimHit(
        isInteractionEnabled: Bool,
        isHidden: Bool,
        hasAnalysis: Bool,
        hitMode: ShotLiveTextHitMode,
        pointInBounds: Bool,
        passesThrough: Bool,
        isTrackingTextDrag: Bool,
        eventType: NSEvent.EventType?,
        pressedMouseButtons: Int,
        hasTextAtPoint: () -> Bool
    ) -> (shouldClaim: Bool, nextTrackingTextDrag: Bool) {
        guard isInteractionEnabled, !isHidden, hasAnalysis, !passesThrough, pointInBounds else {
            return (false, false)
        }
        if hitMode == .fullInterior {
            return (true, isTrackingTextDrag)
        }
        let resetTracking = eventType == .leftMouseDown
            || eventType == .rightMouseDown
            || pressedMouseButtons == 0
        if !resetTracking {
            if isTrackingTextDrag {
                return (true, true)
            }
            if eventType == .leftMouseDragged {
                return (false, false)
            }
        }
        guard hasTextAtPoint() else {
            return (false, false)
        }
        return (true, eventType == .leftMouseDown)
    }

    /// Mounts the passthrough VisionKit container into `hostView` aligned to `frame` (strictly below `sibling` if provided)
    /// and starts a silent background VisionKit analysis for `image`.
    func activate(
        in hostView: NSView,
        for image: CGImage,
        frame: CGRect,
        below sibling: NSView? = nil
    ) {
        guard ShotOCRService.isLiveTextSupported else {
            deactivate()
            return
        }

        analysisTask?.cancel()
        analysisTask = nil

        self.hostView = hostView
        let container: ShotPassthroughLiveTextView
        if let existing = containerView {
            container = existing
            container.overlayView.analysis = nil
            container.frame = frame
            container.hitMode = hitMode
            container.shouldPassThroughPoint = shouldPassThroughPoint
            container.isInteractionEnabled = isInteractionEnabled
            container.isHidden = !isInteractionEnabled
            if container.superview !== hostView {
                container.removeFromSuperview()
                mount(container, in: hostView, below: sibling)
            }
        } else {
            let created = ShotPassthroughLiveTextView(frame: frame)
            created.hitMode = hitMode
            created.shouldPassThroughPoint = shouldPassThroughPoint
            created.isInteractionEnabled = isInteractionEnabled
            created.isHidden = !isInteractionEnabled
            created.overlayView.delegate = self
            mount(created, in: hostView, below: sibling)
            containerView = created
            container = created
        }

        let selectionWasActive = state.hasSelection
        state.isActive = true
        state.hasSelection = false
        state.selectedText = ""
        state.fullText = ""
        if selectionWasActive {
            onSelectionChanged?(false)
        }

        analysisTask = Task { [weak self, weak container] in
            guard let analysis = try? await ShotOCRService.analyzeLiveText(in: image),
                  !Task.isCancelled,
                  let self,
                  let container,
                  self.state.isActive,
                  self.containerView === container
            else {
                return
            }
            container.overlayView.analysis = analysis
            self.state.fullText = analysis.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func updateFrame(_ frame: CGRect) {
        guard let container = containerView, container.frame != frame else { return }
        container.frame = frame
    }

    /// Handles shared Live Text key equivalents (`Esc` clears selection, `⌘C` copies active selection,
    /// `⌘A` selects all recognized text). Returns `true` when the event was consumed by Live Text.
    func handleKeyEquivalent(
        _ event: NSEvent,
        performDefaultSelectAll: (() -> Bool)? = nil
    ) -> Bool {
        if event.keyCode == 53, clearSelection() {
            return true
        }

        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard mods == .command,
              let chars = event.charactersIgnoringModifiers?.lowercased()
        else {
            return false
        }

        switch chars {
        case "c":
            return copySelected()
        case "a" where state.isActive && isInteractionEnabled && hasRecognizedText:
            if performDefaultSelectAll?() == true {
                return true
            }
            return selectAll()
        default:
            return false
        }
    }

    @discardableResult
    func copySelected() -> Bool {
        guard state.isActive, isInteractionEnabled,
              let overlay = containerView?.overlayView, overlay.hasActiveTextSelection
        else {
            return false
        }
        let text = overlay.selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        onCopyText?(text)
        return true
    }

    @discardableResult
    func copyAll() -> Bool {
        guard state.isActive, !state.fullText.isEmpty else { return false }
        onCopyText?(state.fullText)
        return true
    }

    @discardableResult
    func selectAll() -> Bool {
        guard state.isActive, isInteractionEnabled, hasRecognizedText, let overlay = containerView?.overlayView else {
            return false
        }
        if let responder = overlay.window?.firstResponder,
           responder.tryToPerform(#selector(NSResponder.selectAll(_:)), with: nil)
        {
            return true
        }
        return trySelectAll(in: overlay)
    }

    @discardableResult
    func clearSelection() -> Bool {
        guard state.isActive, let overlay = containerView?.overlayView, overlay.hasActiveTextSelection else {
            return false
        }
        overlay.resetSelection()
        let changed = state.hasSelection
        state.hasSelection = false
        state.selectedText = ""
        if changed {
            onSelectionChanged?(false)
        }
        return true
    }

    func deactivate() {
        analysisTask?.cancel()
        analysisTask = nil

        let owner = hostView
        if let container = containerView {
            let hadFirstResponder = (owner?.window?.firstResponder as? NSView)?.isDescendant(of: container) == true
            container.overlayView.delegate = nil
            container.overlayView.analysis = nil
            container.shouldPassThroughPoint = nil
            container.removeFromSuperview()
            containerView = nil
            if hadFirstResponder, let owner {
                owner.window?.makeFirstResponder(owner)
            }
        }
        hostView = nil

        let changed = state.hasSelection
        state.isActive = false
        state.hasSelection = false
        state.selectedText = ""
        state.fullText = ""
        if changed {
            onSelectionChanged?(false)
        }
    }

    // MARK: - ImageAnalysisOverlayViewDelegate

    func textSelectionDidChange(_ overlayView: ImageAnalysisOverlayView) {
        let selected = overlayView.selectedText
        let hasActive = overlayView.hasActiveTextSelection
            && !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let changed = state.hasSelection != hasActive
        state.hasSelection = hasActive
        state.selectedText = hasActive ? selected : ""
        if changed {
            onSelectionChanged?(hasActive)
        }
    }

    func overlayView(_ overlayView: ImageAnalysisOverlayView, shouldHandleKeyDownEvent event: NSEvent) -> Bool {
        if event.keyCode == 53 {
            if clearSelection() {
                return false
            }
            onEscape?()
            return false
        }

        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods == .command, chars == "c", copySelected() {
            return false
        }
        return true
    }

    func overlayView(
        _ overlayView: ImageAnalysisOverlayView,
        updatedMenuFor menu: NSMenu,
        for event: NSEvent,
        at point: CGPoint
    ) -> NSMenu {
        if !state.fullText.isEmpty {
            if !menu.items.isEmpty {
                menu.addItem(.separator())
            }
            let copyAllItem = NSMenuItem(
                title: L10n.tr("复制全部文字", "Copy All Text"),
                action: #selector(menuCopyAll),
                keyEquivalent: ""
            )
            copyAllItem.target = self
            menu.addItem(copyAllItem)
        }
        return menu
    }

    @objc private func menuCopyAll() {
        _ = copyAll()
    }

    private func trySelectAll(in view: NSView) -> Bool {
        if view.tryToPerform(#selector(NSResponder.selectAll(_:)), with: nil) {
            return true
        }
        for subview in view.subviews {
            if trySelectAll(in: subview) {
                return true
            }
        }
        return false
    }

    private func mount(_ container: ShotPassthroughLiveTextView, in hostView: NSView, below sibling: NSView?) {
        if let sibling, sibling.superview === hostView {
            hostView.addSubview(container, positioned: .below, relativeTo: sibling)
        } else {
            hostView.addSubview(container)
        }
    }
}
