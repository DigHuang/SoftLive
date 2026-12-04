import AppKit
@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import QuartzCore

// MARK: - Shared AppKit & Screen Helpers

extension NSScreen {
    /// Active screen currently under the mouse cursor, falling back to `.main` or the first connected display.
    static var shotActiveScreen: NSScreen? {
        let mouse = NSEvent.mouseLocation
        return screens.first { $0.frame.contains(mouse) } ?? main ?? screens.first
    }

    /// Visible frame of `shotActiveScreen`, falling back to a 1440×900 desktop rectangle when headless.
    static var shotActiveVisibleFrame: NSRect {
        shotActiveScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    /// Returns the connected screen matching `displayID`, or `nil` if disconnected.
    static func shotScreen(for displayID: CGDirectDisplayID) -> NSScreen? {
        screens.first { ShotCoordinateMath.screenDisplayID(for: $0) == displayID }
    }
}

extension NSWindow {
    /// Positive `CGWindowID` backing this window when registered with WindowServer, or `nil`.
    var shotWindowID: CGWindowID? {
        windowNumber > 0 ? CGWindowID(windowNumber) : nil
    }
}

/// Shared screen-clamped placement math for floating dark-frost Shot HUD control bars (recording & scrolling).
nonisolated enum ShotFloatingControlBarLayout {
    static func clampedOrigin(
        desiredX: CGFloat,
        desiredY: CGFloat,
        size: CGSize,
        visibleFrame: CGRect,
        shadowInset: CGFloat = 18
    ) -> CGPoint {
        let minX = visibleFrame.minX + 8 - shadowInset
        let maxX = max(minX, visibleFrame.maxX - size.width - 8 + shadowInset)
        let clampedX = min(max(minX, desiredX), maxX)

        let minY = visibleFrame.minY - shadowInset + 4
        let maxY = max(minY, visibleFrame.maxY - size.height + shadowInset - 4)
        let clampedY = min(max(minY, desiredY), maxY)
        return CGPoint(x: round(clampedX), y: round(clampedY))
    }

    static func origin(
        size: CGSize,
        targetRect: CGRect,
        visibleFrame: CGRect,
        forceBottomDock: Bool = false,
        shadowInset: CGFloat = 18,
        margin: CGFloat = 12
    ) -> CGPoint {
        let visibleHeight = size.height - shadowInset * 2
        let desiredX = targetRect.midX - size.width / 2
        let desiredY: CGFloat
        if forceBottomDock {
            desiredY = visibleFrame.minY + 18 - shadowInset
        } else if targetRect.minY - margin - visibleHeight >= visibleFrame.minY + 8 {
            desiredY = targetRect.minY - margin - visibleHeight - shadowInset
        } else if targetRect.maxY + margin + visibleHeight <= visibleFrame.maxY - 8 {
            desiredY = targetRect.maxY + margin - shadowInset
        } else {
            desiredY = visibleFrame.minY + 18 - shadowInset
        }
        return clampedOrigin(
            desiredX: desiredX,
            desiredY: desiredY,
            size: size,
            visibleFrame: visibleFrame,
            shadowInset: shadowInset
        )
    }
}

extension NSPanel {
    /// Configures common non-activating floating panel behavior across Shot HUD, toast, pin, and card panels.
    func configureShotFloatingPanel(
        level: NSWindow.Level,
        collectionBehavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle],
        hasShadow: Bool = false,
        ignoresMouseEvents: Bool = false
    ) {
        self.level = level
        self.collectionBehavior = collectionBehavior
        isOpaque = false
        backgroundColor = .clear
        self.hasShadow = hasShadow
        self.ignoresMouseEvents = ignoresMouseEvents
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
    }
}

extension NSView {
    /// Ensures the full-screen overlay window becomes key and first responder while hovering across displays.
    func focusShotOverlayIfNeeded() {
        if window?.isKeyWindow == false {
            window?.makeKey()
            window?.makeFirstResponder(self)
        }
    }

    /// Replaces any prior tracking area with a full-bounds active mouse/cursor tracking region.
    func installShotOverlayTrackingArea(_ trackingArea: inout NSTrackingArea?) {
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }
}

extension ShotDisplaySnapshot {
    /// Computes the initial display-local pointer position when the overlay opens on this display.
    func initialCursorLocalPoint() -> CGPoint? {
        let mouse = NSEvent.mouseLocation
        guard frame.contains(mouse) else { return nil }
        return CGPoint(x: mouse.x - frame.minX, y: mouse.y - frame.minY)
    }
}

/// Animated display-local presentation state for the active hover highlight.
struct ShotHoverHighlightPresentation: Equatable {
    /// Smoothly interpolated rect in display-local coordinates for the scrim cutout, border, and pill anchor.
    let animatedRect: CGRect
    /// Exact target rect in display-local coordinates for stable dimension readout.
    let targetRect: CGRect
    /// Smoothly interpolated corner radius (`0 pt` local element <-> `windowCornerRadius` full window).
    let cornerRadius: CGFloat
    let target: ShotHoverTarget
}

/// Shared hover-state controller coordinating asynchronous local UI element probing,
/// latest-wins cursor coalescing, scroll-wheel hierarchy expansion/contraction, and display-synced transitions.
final class ShotHoverHierarchyController {
    private static let minimumProbeMoveDistance: CGFloat = 3
    private static let webAccessibilityRetryDelays: [Duration] = [
        .milliseconds(50),
        .milliseconds(100),
        .milliseconds(180),
    ]

    /// Weak proxy breaking any retain cycle between `CADisplayLink` and `ShotHoverHierarchyController`.
    private final class DisplayLinkProxy: NSObject {
        weak var owner: ShotHoverHierarchyController?

        init(owner: ShotHoverHierarchyController) {
            self.owner = owner
        }

        @objc func tick(_ link: CADisplayLink) {
            guard let owner else {
                link.invalidate()
                return
            }
            owner.handleDisplayLinkTick(link)
        }
    }

    private let snapshot: ShotDisplaySnapshot
    private let detector: ShotElementDetector
    private weak var hostView: NSView?

    private var hierarchy: ShotHoverHierarchy?
    var onUpdate: (() -> Void)?

    var activeTarget: ShotHoverTarget? { hierarchy?.activeTarget }

    var presentation: ShotHoverHighlightPresentation? {
        guard let target = hierarchy?.activeTarget,
              let animatedRect = rectAnimator.currentRect,
              let targetRect = rectAnimator.targetRect,
              animatedRect.width >= 2,
              animatedRect.height >= 2
        else { return nil }
        return ShotHoverHighlightPresentation(
            animatedRect: animatedRect,
            targetRect: targetRect,
            cornerRadius: rectAnimator.currentCornerRadius,
            target: target
        )
    }

    private var scrollFilter = ShotHoverScrollFilter()
    private var rectAnimator = ShotHoverRectAnimator()
    private var displayLink: CADisplayLink?
    private var lastDisplayLinkTimestamp: CFTimeInterval?
    private var latestCursorLocalPoint: CGPoint?
    private var pendingCursorLocalPoint: CGPoint?
    private var lastProbedLocalPoint: CGPoint?
    private var lastProbedWindowID: CGWindowID?
    private var webRetryStageByWindow: [CGWindowID: Int] = [:]
    private var probeTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var probeGeneration: UInt64 = 0
    private var isSuspended = false

    init(snapshot: ShotDisplaySnapshot, detector: ShotElementDetector) {
        self.snapshot = snapshot
        self.detector = detector
    }

    isolated deinit {
        tearDown()
    }

    func attach(to view: NSView) {
        hostView = view
    }

    func startInitialHoverIfCursorInside() -> CGPoint? {
        guard let local = snapshot.initialCursorLocalPoint() else { return nil }
        handleMouseMoved(to: local)
        return local
    }

    func handleMouseMoved(to localPoint: CGPoint) {
        isSuspended = false
        latestCursorLocalPoint = localPoint

        if hierarchy != nil, scrollFilter.shouldHoldScrollLock(at: localPoint) {
            return
        }

        let screenPoint = snapshot.localToScreen(localPoint)
        guard let window = ShotCoordinateMath.hitTestWindow(at: screenPoint, windows: snapshot.windows) else {
            cancelProbes()
            lastProbedLocalPoint = nil
            lastProbedWindowID = nil
            setHierarchy(nil)
            return
        }

        // Only apply immediate window-only fallback when nothing is highlighted yet or AX is unavailable;
        // when crossing between windows with AX active, let the fast async probe glide directly to the new element.
        if !detector.isAccessibilityEnabled || hierarchy == nil {
            if hierarchy?.activeTarget?.ownerWindow.windowID != window.windowID {
                setHierarchy(.windowOnly(window))
            }
        }

        guard detector.isAccessibilityEnabled else {
            return
        }

        if lastProbedWindowID == window.windowID,
           let lastPoint = lastProbedLocalPoint,
           hypot(localPoint.x - lastPoint.x, localPoint.y - lastPoint.y) < Self.minimumProbeMoveDistance
        {
            return
        }

        if probeTask != nil {
            pendingCursorLocalPoint = localPoint
            return
        }

        launchProbe(at: localPoint, window: window)
    }

    func handleMouseExited() {
        cancelProbes()
        scrollFilter.reset()
        latestCursorLocalPoint = nil
        lastProbedLocalPoint = nil
        lastProbedWindowID = nil
        setHierarchy(nil)
    }

    @discardableResult
    func handleScrollWheel(with event: NSEvent, at localPoint: CGPoint?) -> Bool {
        let step = scrollFilter.consumeScroll(
            scrollingDeltaY: event.scrollingDeltaY,
            hasPreciseScrollingDeltas: event.hasPreciseScrollingDeltas,
            isDirectionInvertedFromDevice: event.isDirectionInvertedFromDevice,
            isMomentum: !event.momentumPhase.isEmpty,
            isGestureEnded: event.phase == .ended || event.phase == .cancelled
        )
        guard step != 0, let current = hierarchy, current.levelCount > 1 else {
            return false
        }

        cancelProbes()
        lastProbedLocalPoint = nil
        scrollFilter.lockAnchor(at: localPoint ?? latestCursorLocalPoint)

        let next = current.stepping(by: step)
        if next != current {
            setHierarchy(next)
        }
        return true
    }

    /// Freezes the currently displayed hierarchy while distinguishing a click from a drag so
    /// an in-flight async probe cannot swap the target between `mouseDown` and `mouseUp`.
    func freezeForClickOrDrag(at localPoint: CGPoint) {
        isSuspended = true
        cancelProbes()
        stopDisplayLink()

        let screenPoint = snapshot.localToScreen(localPoint)
        let windowAtCursor = ShotCoordinateMath.hitTestWindow(at: screenPoint, windows: snapshot.windows)
        if let windowAtCursor,
           hierarchy?.activeTarget?.ownerWindow.windowID != windowAtCursor.windowID
        {
            hierarchy = .windowOnly(windowAtCursor)
        } else if windowAtCursor == nil {
            hierarchy = nil
        }
    }

    /// Cancels in-flight probes and clears hover state when leaving the `.hovering` phase.
    func suspend() {
        isSuspended = true
        clearHoverTracking(resetHierarchy: true)
    }

    /// Resumes probing immediately upon returning to `.hovering` (e.g. after right-click reset).
    func resume(at localPoint: CGPoint?) {
        isSuspended = false
        clearHoverTracking(resetHierarchy: false)
        if let localPoint {
            handleMouseMoved(to: localPoint)
        }
    }

    func tearDown() {
        isSuspended = true
        clearHoverTracking(resetHierarchy: true)
        webRetryStageByWindow.removeAll()
        onUpdate = nil
        hostView = nil
    }

    private func clearHoverTracking(resetHierarchy: Bool) {
        cancelProbes()
        stopDisplayLink()
        scrollFilter.reset()
        rectAnimator.reset()
        lastProbedLocalPoint = nil
        lastProbedWindowID = nil
        if resetHierarchy {
            hierarchy = nil
        }
    }

    private func setHierarchy(_ next: ShotHoverHierarchy?) {
        guard hierarchy != next else { return }
        hierarchy = next

        guard let target = next?.activeTarget else {
            stopDisplayLink()
            rectAnimator.reset()
            onUpdate?()
            return
        }

        let displayBounds = CGRect(origin: .zero, size: snapshot.frame.size)
        let clamped = ShotCoordinateMath.clampedRect(snapshot.screenRectToLocal(target.frame), within: displayBounds)
        guard clamped.width >= 2, clamped.height >= 2 else {
            stopDisplayLink()
            rectAnimator.reset()
            onUpdate?()
            return
        }

        let targetRadius: CGFloat = target.isWindow ? ShotOverlayDrawing.windowCornerRadius : 0
        rectAnimator.setTarget(rect: clamped, cornerRadius: targetRadius)

        if rectAnimator.isAnimating, hostView != nil {
            startDisplayLinkIfNeeded()
        } else {
            stopDisplayLink()
        }
        onUpdate?()
    }

    private func startDisplayLinkIfNeeded() {
        guard displayLink == nil, let hostView else { return }
        let proxy = DisplayLinkProxy(owner: self)
        let link = hostView.displayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
        lastDisplayLinkTimestamp = nil
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastDisplayLinkTimestamp = nil
    }

    private func handleDisplayLinkTick(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt: TimeInterval
        if let last = lastDisplayLinkTimestamp {
            dt = now - last
        } else {
            let frameDuration = link.targetTimestamp - link.timestamp
            dt = frameDuration > 0 ? frameDuration : (1.0 / 60.0)
        }
        lastDisplayLinkTimestamp = now

        let keepGoing = rectAnimator.step(dt: dt)
        if !keepGoing {
            stopDisplayLink()
        }
        onUpdate?()
    }

    private func cancelProbes() {
        probeGeneration &+= 1
        probeTask?.cancel()
        probeTask = nil
        retryTask?.cancel()
        retryTask = nil
        pendingCursorLocalPoint = nil
    }

    private func launchProbe(at localPoint: CGPoint, window: ShotWindowCandidate) {
        retryTask?.cancel()
        retryTask = nil

        let generation = probeGeneration
        lastProbedLocalPoint = localPoint
        lastProbedWindowID = window.windowID

        let screenPoint = snapshot.localToScreen(localPoint)
        let displayFrame = snapshot.frame
        let primaryHeight = snapshot.primaryScreenHeight

        probeTask = Task { [weak self] in
            guard let self else { return }
            let result = await self.detector.probe(
                screenPoint: screenPoint,
                window: window,
                displayFrame: displayFrame,
                primaryScreenHeight: primaryHeight
            )
            guard !Task.isCancelled,
                  !self.isSuspended,
                  self.probeGeneration == generation
            else { return }

            self.probeTask = nil

            if result.hierarchy.levelCount > 1 {
                self.webRetryStageByWindow.removeValue(forKey: window.windowID)
            } else if result.didActivateWebAccessibility {
                self.webRetryStageByWindow[window.windowID] = 0
            }

            if self.scrollFilter.scrollAnchorPoint == nil {
                self.setHierarchy(result.hierarchy)
            }

            if let pending = self.pendingCursorLocalPoint {
                self.pendingCursorLocalPoint = nil
                self.handleMouseMoved(to: pending)
                return
            }

            if result.hierarchy.levelCount <= 1,
               self.scrollFilter.scrollAnchorPoint == nil,
               let stage = self.webRetryStageByWindow[window.windowID]
            {
                if stage < Self.webAccessibilityRetryDelays.count {
                    let delay = Self.webAccessibilityRetryDelays[stage]
                    self.webRetryStageByWindow[window.windowID] = stage + 1
                    self.scheduleWebAccessibilityRetry(
                        expectedWindowID: window.windowID,
                        generation: generation,
                        delay: delay
                    )
                } else {
                    self.webRetryStageByWindow.removeValue(forKey: window.windowID)
                }
            }
        }
    }

    private func scheduleWebAccessibilityRetry(
        expectedWindowID: CGWindowID,
        generation: UInt64,
        delay: Duration
    ) {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self,
                  !Task.isCancelled,
                  !self.isSuspended,
                  self.probeGeneration == generation,
                  self.scrollFilter.scrollAnchorPoint == nil,
                  self.probeTask == nil,
                  let localPoint = self.latestCursorLocalPoint
            else { return }

            self.retryTask = nil
            let screenPoint = self.snapshot.localToScreen(localPoint)
            guard let currentWindow = ShotCoordinateMath.hitTestWindow(
                at: screenPoint,
                windows: self.snapshot.windows
            ),
                  currentWindow.windowID == expectedWindowID
            else { return }

            self.launchProbe(at: localPoint, window: currentWindow)
        }
    }
}

extension CALayer {
    /// Performs layer geometry updates without Core Animation's implicit 0.25 s interpolation.
    static func shotWithoutAnimation(_ updates: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updates()
        CATransaction.commit()
    }
}

// MARK: - 8-Handle Selection Geometry & Drawing

/// Unified 8-handle resize, arrow-nudge, cursor, and CoreGraphics chrome helper shared by
/// `ShotSelectionOverlay` and `ShotRecordingPrepOverlay`.
enum ShotSelectionHandle: CaseIterable, Equatable, Sendable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

    var cursor: NSCursor {
        switch self {
        case .topLeft: .frameResize(position: .topLeft, directions: .all)
        case .top: .frameResize(position: .top, directions: .all)
        case .topRight: .frameResize(position: .topRight, directions: .all)
        case .right: .frameResize(position: .right, directions: .all)
        case .bottomRight: .frameResize(position: .bottomRight, directions: .all)
        case .bottom: .frameResize(position: .bottom, directions: .all)
        case .bottomLeft: .frameResize(position: .bottomLeft, directions: .all)
        case .left: .frameResize(position: .left, directions: .all)
        }
    }

    func point(in rect: CGRect) -> CGPoint {
        switch self {
        case .topLeft: CGPoint(x: rect.minX, y: rect.maxY)
        case .top: CGPoint(x: rect.midX, y: rect.maxY)
        case .topRight: CGPoint(x: rect.maxX, y: rect.maxY)
        case .right: CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: CGPoint(x: rect.maxX, y: rect.minY)
        case .bottom: CGPoint(x: rect.midX, y: rect.minY)
        case .bottomLeft: CGPoint(x: rect.minX, y: rect.minY)
        case .left: CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    static func hitTest(at point: CGPoint, in rect: CGRect, radius: CGFloat = 9) -> ShotSelectionHandle? {
        for handle in allCases {
            let hp = handle.point(in: rect)
            if hypot(point.x - hp.x, point.y - hp.y) <= radius {
                return handle
            }
        }
        return nil
    }

    func resizedRect(
        from anchor: CGRect,
        dx: CGFloat,
        dy: CGFloat,
        minSize: CGFloat,
        in bounds: CGRect
    ) -> CGRect {
        var minX = anchor.minX
        var maxX = anchor.maxX
        var minY = anchor.minY
        var maxY = anchor.maxY

        switch self {
        case .topLeft: minX += dx; maxY += dy
        case .top: maxY += dy
        case .topRight: maxX += dx; maxY += dy
        case .right: maxX += dx
        case .bottomRight: maxX += dx; minY += dy
        case .bottom: minY += dy
        case .bottomLeft: minX += dx; minY += dy
        case .left: minX += dx
        }

        let normalized = CGRect(
            x: min(minX, maxX),
            y: min(minY, maxY),
            width: max(minSize, abs(maxX - minX)),
            height: max(minSize, abs(maxY - minY))
        )
        return ShotCoordinateMath.clampedRect(normalized, within: bounds)
    }

    /// Maps macOS arrow key codes (`123`–`126`) to `(dx, dy)` in AppKit coordinates, or `nil` for other keys.
    static func arrowDelta(for keyCode: UInt16, step: CGFloat) -> (dx: CGFloat, dy: CGFloat)? {
        switch keyCode {
        case 123: (-step, 0)
        case 124: (step, 0)
        case 125: (0, -step)
        case 126: (0, step)
        default: nil
        }
    }

    static let corners: [ShotSelectionHandle] = [.bottomLeft, .bottomRight, .topLeft, .topRight]

    /// Updates a drag-creation `anchor` (shifting on Space-pan) and returns the clamped selection rect.
    static func draggedRect(
        anchor start: inout CGPoint,
        current: CGPoint,
        previous: CGPoint,
        spacePressed: Bool,
        in bounds: CGRect
    ) -> CGRect {
        if spacePressed {
            start = CGPoint(x: start.x + current.x - previous.x, y: start.y + current.y - previous.y)
        }
        return ShotCoordinateMath.clampedRect(
            ShotCoordinateMath.normalizedRect(from: start, to: current),
            within: bounds
        )
    }

    /// Translates `rect` by `(dx, dy)` while keeping it wholly within `bounds`.
    static func movedRect(_ rect: CGRect, dx: CGFloat, dy: CGFloat, in bounds: CGRect) -> CGRect {
        var result = rect
        let maxOriginX = max(bounds.minX, bounds.maxX - result.width)
        let maxOriginY = max(bounds.minY, bounds.maxY - result.height)
        result.origin.x = min(max(bounds.minX, result.origin.x + dx), maxOriginX)
        result.origin.y = min(max(bounds.minY, result.origin.y + dy), maxOriginY)
        return result
    }

    /// Moves or resizes `rect` by `(deltaX, deltaY)` clamped to `bounds` with minimum edge `minSize`.
    static func nudgedRect(
        _ rect: CGRect,
        deltaX: CGFloat,
        deltaY: CGFloat,
        resize: Bool,
        minSize: CGFloat,
        in bounds: CGRect
    ) -> CGRect {
        var result = rect
        if resize {
            if deltaX < 0 {
                result.size.width = max(minSize, result.width + deltaX)
            } else if deltaX > 0 {
                result.size.width = min(bounds.maxX - result.origin.x, result.width + deltaX)
            }
            if deltaY < 0 {
                result.size.height = max(minSize, result.height + deltaY)
            } else if deltaY > 0 {
                result.size.height = min(bounds.maxY - result.origin.y, result.height + deltaY)
            }
        } else {
            if deltaX != 0 {
                result.origin.x = movedRect(result, dx: deltaX, dy: 0, in: bounds).origin.x
            }
            if deltaY != 0 {
                result.origin.y = movedRect(result, dx: 0, dy: deltaY, in: bounds).origin.y
            }
        }
        return result
    }

    /// Returns an updated selection rect when `event` is an arrow key (`⇧` 10 pt, `⌥` resize) and changes `rect`.
    static func nudgedRect(_ rect: CGRect, for event: NSEvent, minSize: CGFloat, in bounds: CGRect) -> CGRect? {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let delta: CGFloat = mods.contains(.shift) ? 10 : 1
        guard let (dx, dy) = arrowDelta(for: event.keyCode, step: delta) else { return nil }
        let next = nudgedRect(
            rect,
            deltaX: dx,
            deltaY: dy,
            resize: mods.contains(.option),
            minSize: minSize,
            in: bounds
        )
        return next == rect ? nil : next
    }

    static func drawHandles(
        around rect: CGRect,
        handles: [ShotSelectionHandle] = allCases,
        in ctx: CGContext,
        strokeColor: CGColor
    ) {
        ctx.saveGState()
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.setStrokeColor(strokeColor)
        ctx.setLineWidth(1.5)
        for handle in handles {
            let pt = handle.point(in: rect)
            let dot = CGRect(x: pt.x - 4, y: pt.y - 4, width: 8, height: 8)
            ctx.fillEllipse(in: dot)
            ctx.strokeEllipse(in: dot)
        }
        ctx.restoreGState()
    }
}

// MARK: - Full-Screen Frozen Display Panel

/// Borderless `.screenSaver` full-screen display panel hosting a GPU-backed `ShotBackdropView`
/// underneath an interactive `Canvas` view, with an optional Space-key `sendEvent` hook.
final class ShotFrozenDisplayPanel<Canvas: NSView>: NSPanel {
    let canvasView: Canvas
    private let onSpaceKey: ((NSEvent) -> Bool)?

    init(
        snapshot: ShotDisplaySnapshot,
        canvasView: Canvas,
        onSpaceKey: ((NSEvent) -> Bool)? = nil
    ) {
        self.canvasView = canvasView
        self.onSpaceKey = onSpaceKey
        super.init(
            contentRect: snapshot.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = true
        backgroundColor = .black
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        ignoresMouseEvents = false

        let backdropView = ShotBackdropView(
            frame: NSRect(origin: .zero, size: snapshot.frame.size),
            image: snapshot.image,
            scaleFactor: snapshot.scaleFactor
        )
        canvasView.frame = backdropView.bounds
        canvasView.autoresizingMask = [.width, .height]
        backdropView.addSubview(canvasView)
        contentView = backdropView
        initialFirstResponder = canvasView
        setFrame(snapshot.frame, display: true)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if (event.type == .keyDown || event.type == .keyUp),
           event.keyCode == 49,
           onSpaceKey?(event) == true
        {
            return
        }
        super.sendEvent(event)
    }

    /// Presents all display panels and activates/focuses the display containing the cursor.
    static func presentAll(_ panels: [ShotFrozenDisplayPanel<Canvas>]) {
        let mouse = NSEvent.mouseLocation
        let primary = panels.first { $0.frame.contains(mouse) } ?? panels.first
        NSApp.activate()
        for panel in panels {
            panel.orderFrontRegardless()
        }
        if let primary {
            primary.makeKeyAndOrderFront(nil)
            primary.makeFirstResponder(primary.canvasView)
        }
        NSCursor.crosshair.set()
    }

    /// Tears down all display panels, clears their canvas views, and restores the arrow cursor.
    static func tearDownAll(
        _ panels: inout [ShotFrozenDisplayPanel<Canvas>],
        tearDownCanvas: (Canvas) -> Void
    ) {
        for panel in panels {
            tearDownCanvas(panel.canvasView)
            panel.orderOut(nil)
            panel.contentView = nil
        }
        panels.removeAll()
        NSCursor.arrow.set()
    }

    /// Runs `action` on every display panel's canvas view except `excludedPanel`.
    static func forEachOther(
        in panels: [ShotFrozenDisplayPanel<Canvas>],
        except excludedPanel: ShotFrozenDisplayPanel<Canvas>?,
        perform action: (Canvas) -> Void
    ) {
        for panel in panels where panel !== excludedPanel {
            action(panel.canvasView)
        }
    }
}

// MARK: - Shared Overlay CoreGraphics Drawing

/// Shared CoreGraphics chrome helpers for full-screen screenshot and recording preparation overlays.
enum ShotOverlayDrawing {
    /// macOS 26 (Tahoe) standard window corner radius for hover highlight, scrim cutout, and window-locked clip.
    static let windowCornerRadius: CGFloat = 16

    private static let infoPillTextAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
        .foregroundColor: NSColor.white,
    ]

    /// Fills a dimmed scrim across `bounds` with an optional rectangular or rounded cutout.
    static func drawDimmedScrim(
        in bounds: CGRect,
        cutout: CGRect?,
        cornerRadius: CGFloat = 0,
        alpha: CGFloat,
        context ctx: CGContext
    ) {
        ctx.saveGState()
        let scrimPath = CGMutablePath()
        scrimPath.addRect(bounds)
        if let cutout, cutout.width > 0, cutout.height > 0 {
            let r = min(cornerRadius, min(cutout.width, cutout.height) / 2)
            if r > 0 {
                scrimPath.addRoundedRect(in: cutout, cornerWidth: r, cornerHeight: r)
            } else {
                scrimPath.addRect(cutout)
            }
        }
        ctx.addPath(scrimPath)
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: alpha))
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()
    }

    /// Clips `ctx` to `rect`, optionally rounding corners when `cornerRadius > 0`.
    static func clip(to rect: CGRect, cornerRadius: CGFloat, in ctx: CGContext) {
        if cornerRadius > 0 {
            let r = min(cornerRadius, min(rect.width, rect.height) / 2)
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil))
            ctx.clip()
        } else {
            ctx.clip(to: rect)
        }
    }

    /// Strokes an inset rounded rectangle clamped to half the shorter edge.
    static func drawRoundedStroke(
        in rect: CGRect,
        inset: CGFloat,
        cornerRadius: CGFloat,
        color: CGColor,
        lineWidth: CGFloat,
        in ctx: CGContext
    ) {
        let insetRect = rect.insetBy(dx: inset, dy: inset)
        guard insetRect.width > 0, insetRect.height > 0 else { return }
        ctx.saveGState()
        let r = min(cornerRadius, min(insetRect.width, insetRect.height) / 2)
        ctx.addPath(CGPath(roundedRect: insetRect, cornerWidth: r, cornerHeight: r, transform: nil))
        ctx.setStrokeColor(color)
        ctx.setLineWidth(lineWidth)
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// Strokes a crisp two-pass selection/recording border: solid under-stroke topped by a dashed accent stroke.
    static func drawDashedRectBorder(
        in rect: CGRect,
        inset: CGFloat,
        baseColor: CGColor,
        baseWidth: CGFloat,
        dashColor: CGColor,
        dashWidth: CGFloat,
        dashPattern: [CGFloat],
        in ctx: CGContext
    ) {
        let strokeRect = rect.insetBy(dx: inset, dy: inset)
        guard strokeRect.width > 0, strokeRect.height > 0 else { return }
        ctx.saveGState()
        ctx.setStrokeColor(baseColor)
        ctx.setLineWidth(baseWidth)
        ctx.stroke(strokeRect)

        ctx.setStrokeColor(dashColor)
        ctx.setLineWidth(dashWidth)
        ctx.setLineDash(phase: 0, lengths: dashPattern)
        ctx.stroke(strokeRect)
        ctx.restoreGState()
    }

    /// Border stroke variants for active selection/recording chrome.
    enum SelectionChromeBorder {
        case solid(color: CGColor, lineWidth: CGFloat, inset: CGFloat)
        case roundedWindow(color: CGColor, lineWidth: CGFloat, inset: CGFloat)
        case dashed(
            baseColor: CGColor,
            baseWidth: CGFloat,
            dashColor: CGColor,
            dashWidth: CGFloat,
            dashPattern: [CGFloat]
        )
    }

    /// Draws the dimmed full-screen backdrop scrim and, when hovering a target with no active selection,
    /// renders its smoothly interpolated hover highlight border and concise dimension pill.
    static func drawOverlayBackdrop(
        in bounds: CGRect,
        selectionCutout: CGRect?,
        isSelectionRoundedWindow: Bool,
        hoverPresentation: ShotHoverHighlightPresentation?,
        context ctx: CGContext
    ) {
        let activeCutout: CGRect?
        let cornerRadius: CGFloat
        let activeHover: ShotHoverHighlightPresentation?

        if let selectionCutout, selectionCutout.width >= 2, selectionCutout.height >= 2 {
            activeCutout = selectionCutout
            cornerRadius = isSelectionRoundedWindow ? windowCornerRadius : 0
            activeHover = nil
        } else if let hoverPresentation,
                  hoverPresentation.animatedRect.width >= 2,
                  hoverPresentation.animatedRect.height >= 2
        {
            activeCutout = hoverPresentation.animatedRect
            cornerRadius = hoverPresentation.cornerRadius
            activeHover = hoverPresentation
        } else {
            activeCutout = nil
            cornerRadius = 0
            activeHover = nil
        }

        let isHoverHighlight = activeHover != nil
        drawDimmedScrim(
            in: bounds,
            cutout: activeCutout,
            cornerRadius: cornerRadius,
            alpha: isHoverHighlight ? 0.24 : 0.36,
            context: ctx
        )

        if let activeHover {
            drawHoverHighlight(activeHover, in: bounds, context: ctx)
        }
    }

    /// Draws the selection/recording border, optional 8 resize handles, and top/inside dimension info pill.
    static func drawSelectionChrome(
        frameRect: CGRect,
        handleRect: CGRect,
        border: SelectionChromeBorder,
        showHandles: Bool,
        handleStrokeColor: CGColor,
        pillText: String,
        in bounds: CGRect,
        context ctx: CGContext
    ) {
        switch border {
        case .solid(let color, let lineWidth, let inset):
            ctx.saveGState()
            ctx.setStrokeColor(color)
            ctx.setLineWidth(lineWidth)
            ctx.stroke(frameRect.insetBy(dx: inset, dy: inset))
            ctx.restoreGState()
        case .roundedWindow(let color, let lineWidth, let inset):
            drawRoundedStroke(
                in: frameRect,
                inset: inset,
                cornerRadius: windowCornerRadius,
                color: color,
                lineWidth: lineWidth,
                in: ctx
            )
        case .dashed(let baseColor, let baseWidth, let dashColor, let dashWidth, let dashPattern):
            drawDashedRectBorder(
                in: frameRect,
                inset: 0.5,
                baseColor: baseColor,
                baseWidth: baseWidth,
                dashColor: dashColor,
                dashWidth: dashWidth,
                dashPattern: dashPattern,
                in: ctx
            )
        }

        if showHandles {
            ShotSelectionHandle.drawHandles(around: handleRect, in: ctx, strokeColor: handleStrokeColor)
        }
        drawAnchoredInfoPill(pillText, around: frameRect, preferBelowFallback: false, in: bounds, context: ctx)
    }

    /// Draws the animated hover highlight border and concise dimension pill (`W × H`).
    private static func drawHoverHighlight(
        _ hover: ShotHoverHighlightPresentation,
        in bounds: CGRect,
        context ctx: CGContext
    ) {
        let rect = hover.animatedRect
        let radius = hover.cornerRadius
        let radiusProgress = min(max(radius / max(windowCornerRadius, 1), 0), 1)
        let lineWidth = 2.0 + 0.5 * radiusProgress

        if radius >= 0.5 {
            drawRoundedStroke(
                in: rect,
                inset: 1,
                cornerRadius: radius,
                color: SoftLiveTheme.accentNSColor.cgColor,
                lineWidth: lineWidth,
                in: ctx
            )
        } else {
            ctx.saveGState()
            ctx.setStrokeColor(SoftLiveTheme.accentNSColor.cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.stroke(rect.insetBy(dx: 1, dy: 1))
            ctx.restoreGState()
        }

        let targetRect = hover.targetRect
        let sizeText = "\(Int(targetRect.width.rounded())) × \(Int(targetRect.height.rounded()))"
        drawAnchoredInfoPill(
            sizeText,
            around: rect,
            preferBelowFallback: !hover.target.isWindow,
            in: bounds,
            context: ctx
        )
    }

    /// Draws an info pill above `rect`, falling back below small top-edge elements or inside the top edge otherwise.
    private static func drawAnchoredInfoPill(
        _ text: String,
        around rect: CGRect,
        preferBelowFallback: Bool,
        in bounds: CGRect,
        context ctx: CGContext
    ) {
        let pillY: CGFloat
        if rect.maxY + 8 <= bounds.height - 30 {
            pillY = rect.maxY + 8
        } else if preferBelowFallback, rect.minY - 30 >= 10 {
            pillY = rect.minY - 30
        } else {
            pillY = max(10, rect.maxY - 30)
        }
        drawInfoPill(text, anchor: CGPoint(x: max(10, rect.minX), y: pillY), in: bounds, context: ctx)
    }

    /// Fills a dark video stage backdrop and draws an optional aspect-fitted poster thumbnail.
    static func drawVideoPoster(_ image: NSImage?, in bounds: CGRect, backgroundColor: NSColor) {
        backgroundColor.setFill()
        bounds.fill()
        guard let image else { return }
        let target = ShotCoordinateMath.aspectFitRect(size: image.size, in: bounds)
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1.0)
    }

    /// Draws a compact dark-frost info pill clamped within `bounds`.
    static func drawInfoPill(
        _ text: String,
        anchor: CGPoint,
        in bounds: CGRect,
        context ctx: CGContext
    ) {
        drawPill(
            text,
            attributes: infoPillTextAttributes,
            origin: { _ in anchor },
            horizontalPadding: 8,
            height: 22,
            cornerRadius: 6,
            in: bounds,
            context: ctx
        )
    }

    /// Draws a dark-frost pill with custom typography and origin resolver, clamped within `bounds`.
    static func drawPill(
        _ text: String,
        attributes: [NSAttributedString.Key: Any],
        origin: (CGSize) -> CGPoint,
        horizontalPadding: CGFloat,
        height: CGFloat,
        cornerRadius: CGFloat,
        in bounds: CGRect,
        context ctx: CGContext
    ) {
        let textSize = (text as NSString).size(withAttributes: attributes)
        let maxWidth = max(0, bounds.width - 20)
        let pillWidth = min(maxWidth, ceil(textSize.width) + horizontalPadding * 2)
        guard pillWidth > 0 else { return }

        let rawOrigin = origin(CGSize(width: pillWidth, height: height))
        let minMarginX = min(10, max(0, (bounds.width - pillWidth) / 2))
        let maxOriginX = max(minMarginX, bounds.width - pillWidth - minMarginX)
        let minMarginY = min(10, max(0, (bounds.height - height) / 2))
        let maxOriginY = max(minMarginY, bounds.height - height - minMarginY)
        let rect = CGRect(
            x: round(min(max(minMarginX, rawOrigin.x), maxOriginX)),
            y: round(min(max(minMarginY, rawOrigin.y), maxOriginY)),
            width: pillWidth,
            height: height
        )
        let clampedRadius = min(cornerRadius, min(rect.width, rect.height) / 2)
        let path = CGPath(roundedRect: rect, cornerWidth: clampedRadius, cornerHeight: clampedRadius, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(ShotSharedPalette.darkFrostPillNSColor.cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        let insetX = min(horizontalPadding, rect.width / 2)
        let availableWidth = max(0, rect.width - insetX * 2)
        guard availableWidth > 0 else { return }

        let textOrigin = NSPoint(
            x: rect.minX + insetX,
            y: rect.minY + round((height - textSize.height) / 2)
        )
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        if ceil(textSize.width) <= availableWidth {
            (text as NSString).draw(at: textOrigin, withAttributes: attributes)
        } else {
            var truncatedAttributes = attributes
            let paragraphStyle = (attributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
                ?? NSMutableParagraphStyle()
            paragraphStyle.lineBreakMode = .byTruncatingTail
            truncatedAttributes[.paragraphStyle] = paragraphStyle
            let textRect = NSRect(
                x: textOrigin.x,
                y: textOrigin.y,
                width: availableWidth,
                height: ceil(textSize.height)
            )
            (text as NSString).draw(in: textRect, withAttributes: truncatedAttributes)
        }
        ctx.restoreGState()
    }
}

// MARK: - Shared Trim-Loop AVPlayer Helper

/// Race-free trim-loop `AVPlayer` controller shared by `ShotTrimWindow` and `ShotQuickAccessOverlay`.
/// Guards short/zero-duration clips against seek storms and gates loop restarts on async seek completion.
final class ShotTrimLoopPlayer {
    private static let minimumPlayableDuration: TimeInterval = 0.05
    private static let loopThreshold: TimeInterval = 0.025

    private(set) var player: AVPlayer?
    private var isPlaying = false
    private var trimStart: TimeInterval = 0
    private var trimEnd: TimeInterval = 0

    private var intervalSeconds: TimeInterval = 1.0 / 30.0
    private var onTimeUpdate: ((TimeInterval) -> Void)?
    private var timeObserver: Any?
    private var endObserver: (any NSObjectProtocol)?
    private var isLoopSeeking = false
    private var seekGeneration: UInt64 = 0
    private var logicalTime: TimeInterval = 0

    private var selectedDuration: TimeInterval {
        max(0, trimEnd - trimStart)
    }

    isolated deinit {
        tearDown()
    }

    /// Loads `url` if the backing file exists on disk and seeks to `trimStart`.
    /// Returns `false` (leaving `player == nil`) when the file is missing.
    @discardableResult
    func load(
        url: URL,
        trimStart: TimeInterval,
        trimEnd: TimeInterval,
        muted: Bool,
        intervalSeconds: TimeInterval = 1.0 / 30.0,
        onTimeUpdate: ((TimeInterval) -> Void)? = nil
    ) -> Bool {
        tearDown()

        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            return false
        }

        let clampedStart = max(0, trimStart)
        let clampedEnd = max(clampedStart, trimEnd)
        self.trimStart = clampedStart
        self.trimEnd = clampedEnd
        self.intervalSeconds = max(1.0 / 60.0, intervalSeconds)
        self.onTimeUpdate = onTimeUpdate
        self.logicalTime = clampedStart

        let item = AVPlayerItem(url: url)
        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.actionAtItemEnd = .none
        avPlayer.isMuted = muted
        if clampedStart > 0 {
            let startCM = Self.cmTime(clampedStart)
            avPlayer.seek(to: startCM, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        self.player = avPlayer

        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleReachedTrimEnd()
            }
        }
        return true
    }

    func updateTrimBounds(start: TimeInterval, end: TimeInterval) {
        let clampedStart = max(0, start)
        let clampedEnd = max(clampedStart, end)
        trimStart = clampedStart
        trimEnd = clampedEnd

        if isPlaying {
            guard selectedDuration > Self.minimumPlayableDuration else {
                pause()
                return
            }
            if logicalTime < trimStart - 0.01 || logicalTime >= trimEnd - Self.loopThreshold {
                loopToStart()
            }
        }
    }

    func setMuted(_ muted: Bool) {
        player?.isMuted = muted
    }

    /// Starts looped playback within `[trimStart, trimEnd]`.
    /// Returns `false` if no player is loaded or the selected span is too short (`<= 0.05 s`).
    @discardableResult
    func play() -> Bool {
        guard let player, selectedDuration > Self.minimumPlayableDuration else {
            isPlaying = false
            return false
        }

        isPlaying = true
        attachTimeObserver(to: player)

        let needsRewind = logicalTime < trimStart - 0.01
            || logicalTime >= trimEnd - Self.loopThreshold
        if needsRewind {
            loopToStart()
        } else if !isLoopSeeking {
            player.play()
        }
        return true
    }

    func pause() {
        if isPlaying, !isLoopSeeking,
           let secs = player?.currentTime().seconds,
           secs.isFinite
        {
            logicalTime = clampedTime(secs)
        }
        seekGeneration &+= 1
        isLoopSeeking = false
        isPlaying = false
        detachTimeObserver()
        player?.pause()
    }

    func seek(to seconds: TimeInterval, exact: Bool = true) {
        let clamped = clampedTime(seconds)
        logicalTime = clamped
        seekGeneration &+= 1
        isLoopSeeking = false
        onTimeUpdate?(clamped)
        guard let player else { return }
        let target = Self.cmTime(clamped)
        if exact {
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        } else {
            player.seek(to: target)
        }
    }

    func tearDown() {
        seekGeneration &+= 1
        isLoopSeeking = false
        isPlaying = false
        detachTimeObserver()
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        onTimeUpdate = nil
    }

    private func attachTimeObserver(to player: AVPlayer) {
        detachTimeObserver()
        let interval = CMTime(seconds: intervalSeconds, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying, !self.isLoopSeeking else { return }
                let secs = time.seconds
                guard secs.isFinite else { return }
                guard self.selectedDuration > Self.minimumPlayableDuration else {
                    self.pause()
                    return
                }
                if secs >= self.trimEnd - Self.loopThreshold {
                    self.handleReachedTrimEnd()
                } else {
                    let clamped = self.clampedTime(secs)
                    self.logicalTime = clamped
                    self.onTimeUpdate?(clamped)
                }
            }
        }
    }

    private func detachTimeObserver() {
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
    }

    private func handleReachedTrimEnd() {
        guard isPlaying, !isLoopSeeking, selectedDuration > Self.minimumPlayableDuration else { return }
        loopToStart()
    }

    private func loopToStart() {
        guard let player else { return }
        player.pause()
        isLoopSeeking = true
        seekGeneration &+= 1
        let gen = seekGeneration
        logicalTime = trimStart
        onTimeUpdate?(trimStart)

        let startCM = Self.cmTime(trimStart)
        player.seek(to: startCM, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.seekGeneration == gen else { return }
                self.isLoopSeeking = false
                guard finished, self.isPlaying, let activePlayer = self.player else { return }
                activePlayer.play()
            }
        }
    }

    private func clampedTime(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite else { return trimStart }
        return min(max(trimStart, seconds), trimEnd)
    }

    private static func cmTime(_ seconds: TimeInterval) -> CMTime {
        CMTime(seconds: max(0, seconds), preferredTimescale: 600)
    }
}
