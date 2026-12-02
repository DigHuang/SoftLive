import AppKit
import CoreGraphics

/// Manages full-screen frozen capture overlay windows across all connected displays.
final class ShotSelectionOverlaySession {
    private weak var controller: ShotController?
    private var windows: [ShotSelectionWindow] = []
    private var isActive = true

    init(
        snapshots: [ShotDisplaySnapshot],
        controller: ShotController
    ) {
        self.controller = controller

        let initialBeautify = controller.makeDefaultBeautifyConfig()
        let defaultIncludeShadow = controller.defaultIncludeWindowShadow
        let mouse = NSEvent.mouseLocation
        var primaryWindow: ShotSelectionWindow?

        for snapshot in snapshots {
            let window = ShotSelectionWindow(
                snapshot: snapshot,
                initialBeautify: initialBeautify,
                defaultIncludeWindowShadow: defaultIncludeShadow
            )
            window.canvasView.onCancel = { [weak self] in
                self?.controller?.cancelCapture()
            }
            window.canvasView.onFetchWindowCapturePair = { [weak self] windowID in
                await self?.controller?.fetchWindowCapturePair(windowID: windowID) ?? (nil, nil)
            }
            window.canvasView.onInteractiveCompleted = { [weak self] image, scale, selection, annotations, beautify, action in
                self?.controller?.completeInteractiveCapture(
                    image: image,
                    scaleFactor: scale,
                    selection: selection,
                    annotations: annotations,
                    beautify: beautify,
                    immediateAction: action
                )
            }
            window.canvasView.onCopyRecognizedText = { [weak self] text in
                self?.controller?.copyRecognizedText(text)
            }
            window.canvasView.onColorCopied = { [weak self] color, asRGB in
                self?.controller?.copyColorSample(color, asRGB: asRGB)
            }
            window.canvasView.onRememberBeautifyStyle = { [weak self] config in
                self?.controller?.rememberBeautifyStyle(config)
            }
            window.canvasView.onSelectionStarted = { [weak self, weak window] in
                guard let self, let activeWindow = window else { return }
                for other in self.windows where other !== activeWindow {
                    other.canvasView.clearSelectionFromOtherDisplay()
                }
            }
            windows.append(window)
            if snapshot.frame.contains(mouse) {
                primaryWindow = window
            }
        }

        NSApp.activate()
        for window in windows {
            window.orderFrontRegardless()
        }
        if let primary = primaryWindow ?? windows.first {
            primary.makeKeyAndOrderFront(nil)
            primary.makeFirstResponder(primary.canvasView)
        }
        NSCursor.crosshair.set()
    }

    isolated deinit {
        tearDown()
    }

    func tearDown() {
        guard isActive else { return }
        isActive = false
        for window in windows {
            window.canvasView.tearDown()
            window.orderOut(nil)
            window.contentView = nil
        }
        windows.removeAll()
        NSCursor.arrow.set()
    }
}

/// GPU-backed static backdrop view hosting the frozen display `CGImage` once without per-frame CPU blitting.
private final class ShotBackdropView: NSView {
    private let image: CGImage
    private let scaleFactor: CGFloat

    init(frame: NSRect, image: CGImage, scaleFactor: CGFloat) {
        self.image = image
        self.scaleFactor = scaleFactor
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        needsDisplay = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isOpaque: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        layer.contents = image
        layer.contentsScale = scaleFactor
        layer.contentsGravity = .resize
        layer.magnificationFilter = .nearest
        layer.minificationFilter = .nearest
        layer.isOpaque = true
    }
}

private final class ShotSelectionWindow: NSPanel {
    let canvasView: ShotSelectionCanvasView

    init(
        snapshot: ShotDisplaySnapshot,
        initialBeautify: ShotBeautifyConfig,
        defaultIncludeWindowShadow: Bool
    ) {
        self.canvasView = ShotSelectionCanvasView(
            snapshot: snapshot,
            initialBeautify: initialBeautify,
            defaultIncludeWindowShadow: defaultIncludeWindowShadow
        )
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
        // Track Space reliably even while VisionKit's text selection view holds first responder,
        // and consume it outside inline text input so Space-pan never triggers a system beep.
        if (event.type == .keyDown || event.type == .keyUp),
           event.keyCode == 49,
           !canvasView.isEditingInlineText,
           canvasView.handleSpaceKey(pressed: event.type == .keyDown)
        {
            return
        }
        super.sendEvent(event)
    }
}

/// High-frequency AppKit selection, window-lock, pixel magnifier, live beautify preview, and inline annotation canvas.
private final class ShotSelectionCanvasView: NSView {
    /// macOS 26 (Tahoe) standard window corner radius for hover highlight, scrim cutout, and window-locked clip.
    private static let windowCornerRadius: CGFloat = 16
    private static let arrowReanalysisDelay: Duration = .milliseconds(180)

    private static let topHintTextAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 12, weight: .medium),
        .foregroundColor: NSColor.white.withAlphaComponent(0.95),
    ]
    private static let infoPillTextAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
        .foregroundColor: NSColor.white,
    ]
    private static let magnifierHexAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .semibold),
        .foregroundColor: NSColor.white,
    ]
    private static let magnifierSubAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 9.5, weight: .medium),
        .foregroundColor: NSColor.white.withAlphaComponent(0.68),
    ]

    private struct LockedWindowState {
        let candidate: ShotWindowCandidate
        var shadowedImage: CGImage?
        var shadowlessImage: CGImage?
        var includeShadow: Bool
        var hasFetched = false
    }

    private enum Phase {
        case hovering
        case draggingNew(start: CGPoint, current: CGPoint)
        case adjusting
        case movingSelection(lastPoint: CGPoint, didMove: Bool)
        case resizingSelection(handle: Handle, anchorRect: CGRect, startPoint: CGPoint, didResize: Bool)
        case drawingAnnotation(tool: ShotAnnotationTool, start: CGPoint, current: CGPoint, points: [CGPoint])
    }

    private enum Handle: CaseIterable {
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
    }

    private struct PreviewCacheKey: Equatable {
        let selectionRect: CGRect
        let annotationRevision: Int
        let beautify: ShotBeautifyConfig
        let usesShadowlessWindow: Bool
        let shadowlessImageID: ObjectIdentifier?
    }

    let snapshot: ShotDisplaySnapshot
    private let defaultIncludeWindowShadow: Bool

    var onCancel: (() -> Void)?
    var onFetchWindowCapturePair: ((CGWindowID) async -> (withShadow: CGImage?, withoutShadow: CGImage?))?
    var onInteractiveCompleted: ((CGImage, CGFloat, ShotSelection, [ShotAnnotation], ShotBeautifyConfig, ShotImmediateAction) -> Void)?
    var onCopyRecognizedText: ((String) -> Void)?
    var onColorCopied: ((ShotColor, Bool) -> Void)?
    var onRememberBeautifyStyle: ((ShotBeautifyConfig) -> Void)?
    var onSelectionStarted: (() -> Void)?

    private var phase: Phase = .hovering
    private var lockedWindow: LockedWindowState?
    private var cursorLocalPoint: CGPoint?
    private var hoveredWindow: ShotWindowCandidate?
    private var selectionLocalRect: CGRect?

    /// Stored in display-snapshot top-left pixel coordinates so moving/resizing selection never drifts annotations.
    private var annotations: [ShotAnnotation] = []
    private var undoStack: [[ShotAnnotation]] = []
    private var redoStack: [[ShotAnnotation]] = []
    private var annotationRevision = 0

    private var spacePressed = false
    private var isTornDown = false
    private var isFinishing = false
    private var trackingArea: NSTrackingArea?
    private var windowCaptureTask: Task<Void, Never>?
    private var finishTask: Task<Void, Never>?
    private var liveTextDebounceTask: Task<Void, Never>?

    private var cachedSelectionImage: CGImage?
    private var cachedSelectionRect: CGRect = .zero
    private var cachedPreviewImage: CGImage?
    private var cachedPreviewKey: PreviewCacheKey?
    private var cachedMainRowSize: CGSize = .zero
    private var cachedToolbarSize: CGSize = .zero
    private var lockedMainRowFrame: CGRect?
    private var lockedMainRowCentered = false

    private let toolbarState: ShotInlineToolbarState
    private var toolbarHost: ShotFirstMouseHostingView<ShotInlineToolbarView>?
    private let textSession = ShotInlineTextSession()
    private let liveTextOverlay = ShotLiveTextOverlay()
    private var liveTextNeedsReanalysis = false

    init(
        snapshot: ShotDisplaySnapshot,
        initialBeautify: ShotBeautifyConfig,
        defaultIncludeWindowShadow: Bool
    ) {
        self.snapshot = snapshot
        self.defaultIncludeWindowShadow = defaultIncludeWindowShadow
        self.toolbarState = ShotInlineToolbarState(
            beautify: initialBeautify,
            includeWindowShadow: defaultIncludeWindowShadow,
            liveText: liveTextOverlay.state
        )
        super.init(frame: NSRect(origin: .zero, size: snapshot.frame.size))
        wantsLayer = true

        liveTextOverlay.hitMode = .fullInterior
        liveTextOverlay.onCopyText = { [weak self] text in
            self?.onCopyRecognizedText?(text)
        }
        liveTextOverlay.onEscape = { [weak self] in
            self?.handleStepwiseEscape()
        }
        liveTextOverlay.onSelectionChanged = { [weak self] _ in
            self?.repositionToolbar()
        }
        liveTextOverlay.shouldPassThroughPoint = { [weak self] point in
            self?.shouldPassThroughLiveText(at: point) == true
        }

        let mouse = NSEvent.mouseLocation
        if snapshot.frame.contains(mouse) {
            let local = CGPoint(x: mouse.x - snapshot.frame.minX, y: mouse.y - snapshot.frame.minY)
            cursorLocalPoint = local
            hoveredWindow = ShotCoordinateMath.hitTestWindow(at: mouse, windows: snapshot.windows)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func tearDown() {
        isTornDown = true
        spacePressed = false
        windowCaptureTask?.cancel()
        windowCaptureTask = nil
        finishTask?.cancel()
        finishTask = nil
        liveTextDebounceTask?.cancel()
        liveTextDebounceTask = nil
        liveTextOverlay.deactivate()
        textSession.commit(save: false)
        toolbarHost?.removeFromSuperview()
        toolbarHost = nil
    }

    func clearSelectionFromOtherDisplay() {
        if case .hovering = phase { return }
        resetSelectionToHovering(clearAnnotations: true)
        cachedMainRowSize = .zero
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var isEditingInlineText: Bool { textSession.isActive }

    func handleSpaceKey(pressed: Bool) -> Bool {
        guard !isFinishing else { return false }
        spacePressed = pressed
        switch phase {
        case .draggingNew:
            return true
        case .movingSelection, .adjusting:
            updateCursorForCurrentState()
            return true
        default:
            return false
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isFinishing, !textSession.isActive else {
            return super.performKeyEquivalent(with: event)
        }

        if liveTextOverlay.handleKeyEquivalent(
            event,
            performDefaultSelectAll: { super.performKeyEquivalent(with: event) }
        ) {
            return true
        }

        guard let sel = selectionLocalRect else {
            return super.performKeyEquivalent(with: event)
        }

        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods == .command {
            switch chars {
            case "c":
                finish(selection: sel, action: .copy)
                return true
            case "s":
                finish(selection: sel, action: .save)
                return true
            case "p":
                finish(selection: sel, action: .pin)
                return true
            case "z":
                undoAnnotation()
                return true
            default:
                break
            }
        } else if mods == [.command, .shift], chars == "z" {
            redoAnnotation()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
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

    override func cursorUpdate(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        guard bounds.contains(local) else { return }
        cursorLocalPoint = local
        updateCursorForCurrentState()
    }

    // MARK: - Mouse & Keyboard Events

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        cursorLocalPoint = local
        switch phase {
        case .hovering:
            let global = localToScreen(local)
            hoveredWindow = ShotCoordinateMath.hitTestWindow(at: global, windows: snapshot.windows)
            if window?.isKeyWindow == false {
                window?.makeKey()
                window?.makeFirstResponder(self)
            }
            updateCursorForCurrentState()
            needsDisplay = true
        case .adjusting:
            updateCursorForCurrentState()
        default:
            break
        }
    }

    override func mouseExited(with event: NSEvent) {
        if case .hovering = phase {
            cursorLocalPoint = nil
            hoveredWindow = nil
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard !isFinishing else { return }
        if window?.isKeyWindow == false {
            window?.makeKey()
        }
        window?.makeFirstResponder(self)
        let local = convert(event.locationInWindow, from: nil)
        cursorLocalPoint = local

        if textSession.isActive, !textSession.contains(local) {
            textSession.commit(save: true)
        }

        switch phase {
        case .hovering:
            onSelectionStarted?()
            phase = .draggingNew(start: local, current: local)
            updateCursorForCurrentState()
            needsDisplay = true

        case .adjusting:
            guard let sel = selectionLocalRect else {
                phase = .draggingNew(start: local, current: local)
                updateCursorForCurrentState()
                needsDisplay = true
                return
            }

            let clearedLiveTextSelection = liveTextOverlay.clearSelection()
            let layout = beautifyPreviewLayout(for: sel)

            if let tool = toolbarState.activeTool, layout.canvasRect.contains(local) {
                if toolbarState.isBeautifyOpen {
                    toolbarState.isBeautifyOpen = false
                    repositionToolbar()
                }
                if tool == .step {
                    let displayPt = localPointToDisplayPixel(local, selection: sel)
                    pushAnnotation(
                        ShotAnnotation(
                            kind: .step(
                                center: displayPt,
                                number: annotations.nextStepNumber,
                                color: toolbarState.activeColor,
                                radius: ShotAnnotationTool.defaultStepRadius
                            )
                        )
                    )
                    return
                }
                if tool == .text {
                    let displayPt = localPointToDisplayPixel(local, selection: sel)
                    let color = toolbarState.activeColor
                    let fontSize = ShotAnnotationTool.textFontSize(for: toolbarState.lineWidth)
                    textSession.begin(
                        in: self,
                        at: local,
                        payload: displayPt,
                        color: color,
                        fontSize: fontSize
                    ) { [weak self] text, origin in
                        self?.pushAnnotation(
                            ShotAnnotation(
                                kind: .text(origin: origin, text: text, color: color, fontSize: fontSize)
                            )
                        )
                    }
                    return
                }
                phase = .drawingAnnotation(tool: tool, start: local, current: local, points: [local])
                updateCursorForCurrentState()
                needsDisplay = true
                return
            }

            if toolbarState.activeTool == nil, let handle = hitTestHandle(at: local, in: layout.cardRect) {
                toolbarState.isBeautifyOpen = false
                liveTextOverlay.isInteractionEnabled = false
                phase = .resizingSelection(handle: handle, anchorRect: sel, startPoint: local, didResize: false)
                updateCursorForCurrentState()
                needsDisplay = true
                return
            }

            // Selection interior belongs to Live Text; only Space + drag pans the selection box.
            if layout.canvasRect.contains(local) {
                if toolbarState.isBeautifyOpen {
                    toolbarState.isBeautifyOpen = false
                    repositionToolbar()
                    syncLiveTextForCurrentStage(reanalyze: false)
                }
                if spacePressed {
                    phase = .movingSelection(lastPoint: local, didMove: false)
                    updateCursorForCurrentState()
                    needsDisplay = true
                }
                return
            }

            // Clicking outside clears text selection / closes open popover / tool first; never silently wipes existing annotations.
            if clearedLiveTextSelection || dismissActivePopoverOrTool() {
                return
            }

            guard annotations.isEmpty else { return }

            resetSelectionToHovering()
            phase = .draggingNew(start: local, current: local)
            updateCursorForCurrentState()

        default:
            break
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isFinishing else { return }
        let local = clampedLocalPoint(convert(event.locationInWindow, from: nil))
        cursorLocalPoint = local

        switch phase {
        case .draggingNew(var start, let previous):
            if spacePressed {
                start = CGPoint(x: start.x + local.x - previous.x, y: start.y + local.y - previous.y)
            }
            phase = .draggingNew(start: start, current: local)
            selectionLocalRect = ShotCoordinateMath.clampedRect(
                ShotCoordinateMath.normalizedRect(from: start, to: local),
                within: bounds
            )
            needsDisplay = true

        case .movingSelection(let last, let didMove):
            guard var sel = selectionLocalRect else { return }
            let previewScale = max(0.1, beautifyPreviewLayout(for: sel).scale)
            let dx = (local.x - last.x) / previewScale
            let dy = (local.y - last.y) / previewScale
            let moved = didMove || hypot(local.x - last.x, local.y - last.y) >= 2
            guard moved else { return }
            if !didMove {
                hideToolbar()
                liveTextOverlay.isInteractionEnabled = false
                downgradeWindowToRegionIfNeeded()
            }
            sel.origin.x = min(max(0, sel.origin.x + dx), bounds.width - sel.width)
            sel.origin.y = min(max(0, sel.origin.y + dy), bounds.height - sel.height)
            selectionLocalRect = sel
            phase = .movingSelection(lastPoint: local, didMove: true)
            invalidateSelectionSlices()
            needsDisplay = true

        case .resizingSelection(let handle, let anchor, let start, let didResize):
            let previewScale = max(0.1, beautifyPreviewLayout(for: anchor).scale)
            let dx = (local.x - start.x) / previewScale
            let dy = (local.y - start.y) / previewScale
            let resized = didResize || hypot(local.x - start.x, local.y - start.y) >= 2
            guard resized else { return }
            if !didResize {
                hideToolbar()
                downgradeWindowToRegionIfNeeded()
            }
            selectionLocalRect = resizedRect(anchor, handle: handle, dx: dx, dy: dy)
            phase = .resizingSelection(handle: handle, anchorRect: anchor, startPoint: start, didResize: true)
            invalidateSelectionSlices()
            needsDisplay = true

        case .drawingAnnotation(let tool, let start, _, var points):
            if tool == .freehand, let last = points.last, hypot(local.x - last.x, local.y - last.y) >= 2 {
                points.append(local)
            }
            phase = .drawingAnnotation(tool: tool, start: start, current: local, points: points)
            needsDisplay = true

        default:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard !isFinishing else { return }
        let local = clampedLocalPoint(convert(event.locationInWindow, from: nil))
        cursorLocalPoint = local

        switch phase {
        case .draggingNew(let start, _):
            let dragDist = hypot(local.x - start.x, local.y - start.y)
            if dragDist < 4 {
                if let candidate = hoveredWindow {
                    selectHoveredWindow(candidate)
                    return
                }
                phase = .hovering
                selectionLocalRect = nil
                updateCursorForCurrentState()
                needsDisplay = true
                return
            }

            let rect = ShotCoordinateMath.clampedRect(
                ShotCoordinateMath.normalizedRect(from: start, to: local),
                within: bounds
            )
            guard rect.width >= 4, rect.height >= 4 else {
                phase = .hovering
                selectionLocalRect = nil
                updateCursorForCurrentState()
                needsDisplay = true
                return
            }

            downgradeWindowToRegionIfNeeded()
            selectionLocalRect = rect
            invalidateSelectionSlices()

            phase = .adjusting
            showToolbar(for: rect, reanchor: true)
            syncLiveTextForCurrentStage(reanalyze: true)
            updateCursorForCurrentState()
            needsDisplay = true

        case .movingSelection(_, let changed), .resizingSelection(_, _, _, let changed):
            phase = .adjusting
            if let sel = selectionLocalRect {
                showToolbar(for: sel, reanchor: changed)
                syncLiveTextForCurrentStage(reanalyze: changed)
            }
            updateCursorForCurrentState()
            needsDisplay = true

        case .drawingAnnotation(let tool, let start, let current, let points):
            if let sel = selectionLocalRect,
               let built = buildDisplayAnnotation(tool: tool, start: start, end: current, points: points, selection: sel)
            {
                pushAnnotation(built)
            }
            phase = .adjusting
            updateCursorForCurrentState()
            needsDisplay = true

        default:
            break
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard !isFinishing else { return }
        if textSession.isActive {
            textSession.commit(save: false)
            return
        }
        if case .adjusting = phase {
            if liveTextOverlay.clearSelection() || dismissActivePopoverOrTool() {
                return
            }
            if annotations.isEmpty {
                resetSelectionToHovering()
                updateCursorForCurrentState()
            }
        } else {
            onCancel?()
        }
    }

    override func keyDown(with event: NSEvent) {
        guard !isFinishing else { return }

        // Stepwise Escape: active inline text -> text selection -> beautify popover / active tool -> cancel capture.
        if event.keyCode == 53 {
            handleStepwiseEscape()
            return
        }

        // Return confirms inline text, commits active selection to Quick Access, or locks hovered window.
        if event.keyCode == 36 || event.keyCode == 76 {
            if textSession.isActive {
                textSession.commit(save: true)
                return
            }
            if let sel = selectionLocalRect {
                finish(selection: sel, action: .followPreference)
                return
            }
            if case .hovering = phase, let hovered = hoveredWindow {
                selectHoveredWindow(hovered)
                return
            }
        }

        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // Color picker shortcut (`C` = HEX, `⇧C` = RGB) while hovering/magnifier is active.
        if (mods.isEmpty || mods == .shift), chars == "c", !textSession.isActive {
            if case .hovering = phase, let color = currentCursorColor() {
                onColorCopied?(color, mods == .shift)
                return
            }
        }

        // Arrow keys: 1 pt nudge (`⇧+Arrow` 10 pt nudge; `⌥+Arrow` resize).
        if case .adjusting = phase, var sel = selectionLocalRect, !textSession.isActive {
            let delta: CGFloat = mods.contains(.shift) ? 10 : 1
            if mods.contains(.option) {
                switch event.keyCode {
                case 123: sel.size.width = max(8, sel.width - delta)
                case 124: sel.size.width = min(bounds.width - sel.origin.x, sel.width + delta)
                case 125: sel.size.height = max(8, sel.height - delta)
                case 126: sel.size.height = min(bounds.height - sel.origin.y, sel.height + delta)
                default: return
                }
            } else {
                switch event.keyCode {
                case 123: sel.origin.x = max(0, sel.origin.x - delta)
                case 124: sel.origin.x = min(bounds.width - sel.width, sel.origin.x + delta)
                case 125: sel.origin.y = max(0, sel.origin.y - delta)
                case 126: sel.origin.y = min(bounds.height - sel.height, sel.origin.y + delta)
                default: return
                }
            }
            downgradeWindowToRegionIfNeeded()
            selectionLocalRect = sel
            invalidateSelectionSlices()
            showToolbar(for: sel, reanchor: true)
            scheduleDebouncedLiveTextReanalysis()
            needsDisplay = true
        }
    }

    // MARK: - Stage Transitions & Cursor

    private func handleStepwiseEscape() {
        guard !isFinishing else { return }
        if textSession.isActive {
            textSession.commit(save: false)
            return
        }
        if liveTextOverlay.clearSelection() || dismissActivePopoverOrTool() {
            return
        }
        onCancel?()
    }

    @discardableResult
    private func dismissActivePopoverOrTool() -> Bool {
        guard toolbarState.isBeautifyOpen || toolbarState.activeTool != nil else {
            return false
        }
        toolbarState.isBeautifyOpen = false
        toolbarState.activeTool = nil
        repositionToolbar()
        syncLiveTextForCurrentStage(reanalyze: false)
        updateCursorForCurrentState()
        needsDisplay = true
        return true
    }

    private func resetSelectionToHovering(clearAnnotations: Bool = false) {
        spacePressed = false
        liveTextDebounceTask?.cancel()
        liveTextDebounceTask = nil
        liveTextOverlay.deactivate()
        liveTextNeedsReanalysis = false
        textSession.commit(save: false)
        downgradeWindowToRegionIfNeeded()
        selectionLocalRect = nil
        if clearAnnotations {
            resetAnnotations()
        }
        toolbarState.activeTool = nil
        toolbarState.isBeautifyOpen = false
        lockedMainRowFrame = nil
        invalidateSelectionSlices()
        hideToolbar()
        phase = .hovering
        needsDisplay = true
    }

    private func updateCursorForCurrentState() {
        guard !isTornDown, !isFinishing, !textSession.isActive else { return }

        switch phase {
        case .hovering, .draggingNew, .drawingAnnotation:
            NSCursor.crosshair.set()
        case .movingSelection:
            (spacePressed ? NSCursor.closedHand : NSCursor.arrow).set()
        case .resizingSelection(let handle, _, _, _):
            handle.cursor.set()
        case .adjusting:
            if spacePressed {
                NSCursor.openHand.set()
                return
            }
            guard let local = cursorLocalPoint else {
                NSCursor.arrow.set()
                return
            }
            if toolbarHost?.isHidden == false, toolbarHost?.frame.contains(local) == true {
                NSCursor.arrow.set()
                return
            }
            if toolbarState.activeTool == nil,
               let sel = selectionLocalRect,
               let handle = hitTestHandle(at: local, in: beautifyPreviewLayout(for: sel).cardRect)
            {
                handle.cursor.set()
                return
            }
            if liveTextOverlay.containsHit(hitTest(local)) {
                // Let VisionKit manage its native cursor inside the Live Text interior.
                return
            }
            if toolbarState.activeTool != nil,
               let sel = selectionLocalRect,
               beautifyPreviewLayout(for: sel).canvasRect.contains(local)
            {
                NSCursor.crosshair.set()
            } else {
                NSCursor.arrow.set()
            }
        }
    }

    // MARK: - Window Lock & Fetch

    private func selectHoveredWindow(_ candidate: ShotWindowCandidate) {
        let clamped = ShotCoordinateMath.clampedRect(screenRectToLocal(candidate.frame), within: bounds)
        guard clamped.width >= 4, clamped.height >= 4 else {
            phase = .hovering
            selectionLocalRect = nil
            updateCursorForCurrentState()
            needsDisplay = true
            return
        }

        selectionLocalRect = clamped
        invalidateSelectionSlices()

        let includeShadow = defaultIncludeWindowShadow
        lockedWindow = LockedWindowState(
            candidate: candidate,
            includeShadow: includeShadow
        )
        if !toolbarState.isWindowLocked {
            cachedMainRowSize = .zero
        }
        toolbarState.isWindowLocked = true
        toolbarState.includeWindowShadow = includeShadow
        phase = .adjusting
        showToolbar(for: clamped, reanchor: true)
        syncLiveTextForCurrentStage(reanalyze: true)
        updateCursorForCurrentState()
        needsDisplay = true
        startWindowCaptureFetch(for: candidate)
    }

    private func toggleWindowShadow() {
        guard lockedWindow != nil else { return }
        lockedWindow?.includeShadow.toggle()
        toolbarState.includeWindowShadow = lockedWindow?.includeShadow ?? defaultIncludeWindowShadow
        ensureWindowCapturePairFetched()
        needsDisplay = true
    }

    /// Fetches both shadowed and shadowless window images in a single `SCShareableContent` query.
    private func startWindowCaptureFetch(for candidate: ShotWindowCandidate) {
        windowCaptureTask?.cancel()
        let targetID = candidate.windowID
        windowCaptureTask = Task { [weak self] in
            guard let self, let fetch = self.onFetchWindowCapturePair else { return }
            defer {
                if !Task.isCancelled {
                    self.windowCaptureTask = nil
                }
            }

            let pair = await fetch(targetID)
            guard !Task.isCancelled, !self.isTornDown,
                  self.lockedWindow?.candidate.windowID == targetID
            else { return }

            self.lockedWindow?.hasFetched = true
            if let shadowed = pair.withShadow {
                self.lockedWindow?.shadowedImage = shadowed
            }
            if let shadowless = pair.withoutShadow {
                self.lockedWindow?.shadowlessImage = shadowless
                self.invalidatePreviewCache()
            }
            self.needsDisplay = true
        }
    }

    private func ensureWindowCapturePairFetched() {
        guard windowCaptureTask == nil,
              let locked = lockedWindow,
              !locked.hasFetched
        else { return }
        startWindowCaptureFetch(for: locked.candidate)
    }

    private func downgradeWindowToRegionIfNeeded() {
        guard lockedWindow != nil else { return }
        windowCaptureTask?.cancel()
        windowCaptureTask = nil
        lockedWindow = nil
        toolbarState.isWindowLocked = false
        cachedMainRowSize = .zero
    }

    // MARK: - History & Annotations

    private func pushAnnotation(_ annotation: ShotAnnotation) {
        undoStack.append(annotations)
        if undoStack.count > 40 {
            undoStack.removeFirst(undoStack.count - 40)
        }
        redoStack.removeAll()
        annotations.append(annotation)
        didMutateAnnotations()
    }

    private func undoAnnotation() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(annotations)
        annotations = previous
        didMutateAnnotations()
    }

    private func redoAnnotation() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(annotations)
        annotations = next
        didMutateAnnotations()
    }

    private func resetAnnotations() {
        annotations.removeAll()
        undoStack.removeAll()
        redoStack.removeAll()
        didMutateAnnotations(reanalyzeLiveText: false)
    }

    private func didMutateAnnotations(reanalyzeLiveText: Bool = true) {
        annotationRevision &+= 1
        syncHistoryState()
        invalidatePreviewCache()
        if reanalyzeLiveText {
            syncLiveTextForCurrentStage(reanalyze: true)
            needsDisplay = true
        }
    }

    private func syncHistoryState() {
        toolbarState.canUndo = !undoStack.isEmpty
        toolbarState.canRedo = !redoStack.isEmpty
    }

    // MARK: - Automatic Passthrough Live Text

    private func shouldPassThroughLiveText(at localCanvasPoint: CGPoint) -> Bool {
        if spacePressed {
            return true
        }
        guard case .adjusting = phase,
              let sel = selectionLocalRect,
              toolbarState.activeTool == nil,
              !toolbarState.isBeautifyOpen
        else { return true }
        let cardRect = beautifyPreviewLayout(for: sel).cardRect
        return hitTestHandle(at: localCanvasPoint, in: cardRect) != nil
    }

    private func scheduleDebouncedLiveTextReanalysis() {
        liveTextDebounceTask?.cancel()
        liveTextOverlay.isInteractionEnabled = false
        liveTextNeedsReanalysis = true
        liveTextDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: Self.arrowReanalysisDelay)
            guard !Task.isCancelled, let self, !self.isTornDown else { return }
            self.liveTextDebounceTask = nil
            self.syncLiveTextForCurrentStage(reanalyze: true)
        }
    }

    private func syncLiveTextForCurrentStage(reanalyze: Bool) {
        if reanalyze {
            liveTextDebounceTask?.cancel()
            liveTextDebounceTask = nil
        }

        guard case .adjusting = phase, let sel = selectionLocalRect else {
            liveTextDebounceTask?.cancel()
            liveTextDebounceTask = nil
            if reanalyze {
                liveTextOverlay.deactivate()
                liveTextNeedsReanalysis = false
            } else {
                liveTextOverlay.isInteractionEnabled = false
            }
            return
        }

        let canInteract = toolbarState.activeTool == nil && !toolbarState.isBeautifyOpen && !textSession.isActive
        guard canInteract else {
            liveTextOverlay.isInteractionEnabled = false
            if reanalyze {
                liveTextNeedsReanalysis = true
            }
            return
        }

        let cardRect = beautifyPreviewLayout(for: sel).cardRect
        liveTextOverlay.isInteractionEnabled = true
        if reanalyze || liveTextNeedsReanalysis || !liveTextOverlay.state.isActive {
            liveTextNeedsReanalysis = false
            guard let ocrImage = renderedStageImage(
                for: sel,
                extraAnnotation: nil,
                beautify: ShotBeautifyConfig(isEnabled: false),
                preferShadowlessWindow: false
            ) else { return }
            liveTextOverlay.activate(in: self, for: ocrImage, frame: cardRect, below: toolbarHost)
        } else {
            liveTextOverlay.updateFrame(cardRect)
        }
    }

    // MARK: - Inline Toolbar

    private func showToolbar(for selection: CGRect, reanchor: Bool) {
        syncHistoryState()

        if toolbarHost == nil {
            let view = ShotInlineToolbarView(
                state: toolbarState,
                onSelectTool: { [weak self] tool in
                    guard let self else { return }
                    self.textSession.commit(save: true)
                    self.toolbarState.isBeautifyOpen = false
                    self.toolbarState.activeTool = (self.toolbarState.activeTool == tool) ? nil : tool
                    self.syncLiveTextForCurrentStage(reanalyze: false)
                    self.repositionToolbar()
                    self.updateCursorForCurrentState()
                    self.needsDisplay = true
                },
                onUndo: { [weak self] in self?.undoAnnotation() },
                onRedo: { [weak self] in self?.redoAnnotation() },
                onToggleBeautify: { [weak self] in
                    guard let self else { return }
                    self.textSession.commit(save: true)
                    let nextOpen = !self.toolbarState.isBeautifyOpen
                    self.toolbarState.isBeautifyOpen = nextOpen
                    if nextOpen {
                        self.toolbarState.activeTool = nil
                    }
                    self.syncLiveTextForCurrentStage(reanalyze: false)
                    self.repositionToolbar()
                    self.updateCursorForCurrentState()
                    self.needsDisplay = true
                },
                onBeautifyChanged: { [weak self] in
                    guard let self else { return }
                    self.ensureWindowCapturePairFetched()
                    self.invalidatePreviewCache()
                    self.needsDisplay = true
                },
                onBeautifyStyleCommitted: { [weak self] in
                    guard let self else { return }
                    self.onRememberBeautifyStyle?(self.toolbarState.beautify)
                },
                onToggleWindowShadow: { [weak self] in
                    self?.toggleWindowShadow()
                },
                onCopySelectedText: { [weak self] in
                    self?.liveTextOverlay.copySelected()
                },
                onCopyAllText: { [weak self] in
                    self?.liveTextOverlay.copyAll()
                },
                onAction: { [weak self] action in
                    guard let self, let sel = self.selectionLocalRect else { return }
                    self.finish(selection: sel, action: action)
                },
                onCancel: { [weak self] in self?.onCancel?() },
                onMainRowSizeChanged: { [weak self] mainSize in
                    guard let self, mainSize.width > 1, mainSize.height > 1 else { return }
                    self.cachedMainRowSize = mainSize
                },
                onSizeChanged: { [weak self] newSize in
                    guard let self, newSize.width > 1, newSize.height > 1 else { return }
                    self.cachedToolbarSize = newSize
                    if self.toolbarHost?.isHidden == false {
                        self.applyLockedToolbarLayout(totalSize: newSize)
                    }
                }
            )
            let host = ShotFirstMouseHostingView(rootView: view, sizingOptions: [.intrinsicContentSize])
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.clear.cgColor
            host.layer?.masksToBounds = false
            addSubview(host)
            toolbarHost = host
        }

        guard let host = toolbarHost else { return }
        host.isHidden = false
        host.invalidateIntrinsicContentSize()
        host.layoutSubtreeIfNeeded()
        let totalSize = host.fittingSize.width > 1 ? host.fittingSize : cachedToolbarSize
        if totalSize.width > 1, totalSize.height > 1 {
            cachedToolbarSize = totalSize
        }

        if reanchor || lockedMainRowFrame == nil {
            let hasSubPanel = toolbarState.isBeautifyOpen
                || toolbarState.liveText.hasSelection
                || (toolbarState.activeTool?.hasStyleOptions == true)
            let mainSize: CGSize
            if !hasSubPanel, totalSize.width > 1, totalSize.height > 1 {
                mainSize = totalSize
                cachedMainRowSize = totalSize
            } else if cachedMainRowSize.width > 1, cachedMainRowSize.height > 1 {
                mainSize = cachedMainRowSize
            } else {
                mainSize = CGSize(width: max(totalSize.width, 580), height: 34)
            }

            let anchored = ShotInlineToolbarLayout.anchorMainRowFrame(
                for: selection,
                mainRowSize: mainSize,
                in: bounds
            )
            lockedMainRowFrame = anchored.frame
            lockedMainRowCentered = anchored.centered
        }

        if cachedToolbarSize.width > 1, cachedToolbarSize.height > 1 {
            applyLockedToolbarLayout(totalSize: cachedToolbarSize)
        }
    }

    /// Updates sub-panel framing around `lockedMainRowFrame` without ever moving `mainRow`.
    private func repositionToolbar() {
        guard let host = toolbarHost, !host.isHidden else { return }
        host.invalidateIntrinsicContentSize()
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize.width > 1 ? host.fittingSize : cachedToolbarSize
        if size.width > 1, size.height > 1 {
            cachedToolbarSize = size
            applyLockedToolbarLayout(totalSize: size)
        }
    }

    private func applyLockedToolbarLayout(totalSize: CGSize) {
        guard let host = toolbarHost, let lockedFrame = lockedMainRowFrame else { return }
        let placement = ShotInlineToolbarLayout.resolvePlacement(
            lockedMainRowFrame: lockedFrame,
            mainRowCentered: lockedMainRowCentered,
            totalSize: totalSize,
            in: bounds
        )
        if toolbarState.subPanelAboveMainRow != placement.subPanelAboveMainRow {
            toolbarState.subPanelAboveMainRow = placement.subPanelAboveMainRow
        }
        if toolbarState.subBarCentered != placement.mainRowCentered {
            toolbarState.subBarCentered = placement.mainRowCentered
        }
        if host.frame != placement.hostFrame {
            host.frame = placement.hostFrame
        }
    }

    private func hideToolbar() {
        toolbarHost?.isHidden = true
    }

    // MARK: - Commit & Delivery

    private func finish(selection: CGRect, action: ShotImmediateAction) {
        guard !isFinishing, !isTornDown else { return }
        textSession.commit(save: true)
        liveTextDebounceTask?.cancel()
        liveTextDebounceTask = nil
        liveTextOverlay.deactivate()
        isFinishing = true

        let screenRect = localRectToScreen(selection)
        let shotSelection = ShotSelection(rect: screenRect, displayID: snapshot.displayID)
        let currentAnnotations = annotations
        let currentBeautify = toolbarState.beautify
        if currentBeautify.isEnabled {
            onRememberBeautifyStyle?(currentBeautify)
        }

        guard let locked = lockedWindow else {
            deliverRegionCapture(
                selection: selection,
                shotSelection: shotSelection,
                annotations: currentAnnotations,
                beautify: currentBeautify,
                action: action
            )
            return
        }

        // Use the true alpha-transparent shadowless window capture whenever Beautify is ON (zero dark corner triangles
        // and zero double shadow) or when Shadow is OFF; otherwise use the native shadowed window capture.
        let wantShadowless = currentBeautify.isEnabled || !locked.includeShadow
        if let readyImage = wantShadowless ? locked.shadowlessImage : locked.shadowedImage {
            deliverWindowCapture(
                candidate: locked.candidate,
                image: readyImage,
                includeShadow: !wantShadowless,
                selection: shotSelection,
                annotations: currentAnnotations,
                beautify: currentBeautify,
                action: action
            )
            return
        }

        // Ensure fetch is running and await briefly so rapid click + Return still gets native macOS 26 corners.
        ensureWindowCapturePairFetched()
        guard let pending = windowCaptureTask else {
            deliverRegionCapture(
                selection: selection,
                shotSelection: shotSelection,
                annotations: currentAnnotations,
                beautify: currentBeautify,
                action: action
            )
            return
        }
        finishTask = Task { [weak self] in
            defer {
                if !Task.isCancelled {
                    self?.finishTask = nil
                }
            }
            _ = await pending.value
            guard let self, !self.isTornDown, !Task.isCancelled else { return }
            if let current = self.lockedWindow,
               let readyImage = wantShadowless ? current.shadowlessImage : current.shadowedImage
            {
                self.deliverWindowCapture(
                    candidate: current.candidate,
                    image: readyImage,
                    includeShadow: !wantShadowless,
                    selection: shotSelection,
                    annotations: currentAnnotations,
                    beautify: currentBeautify,
                    action: action
                )
                return
            }

            self.deliverRegionCapture(
                selection: selection,
                shotSelection: shotSelection,
                annotations: currentAnnotations,
                beautify: currentBeautify,
                action: action
            )
        }
    }

    private func deliverRegionCapture(
        selection: CGRect,
        shotSelection: ShotSelection,
        annotations: [ShotAnnotation],
        beautify: ShotBeautifyConfig,
        action: ShotImmediateAction
    ) {
        guard let slice = baseSelectionSlice(for: selection) else {
            isFinishing = false
            return
        }
        let cropPixels = selectionCropPixelRect(for: selection)
        let rebased = ShotCoordinateMath.rebaseAnnotations(annotations, cropOrigin: cropPixels.origin)
        onInteractiveCompleted?(slice, snapshot.scaleFactor, shotSelection, rebased, beautify, action)
    }

    private func deliverWindowCapture(
        candidate: ShotWindowCandidate,
        image: CGImage,
        includeShadow: Bool,
        selection: ShotSelection,
        annotations: [ShotAnnotation],
        beautify: ShotBeautifyConfig,
        action: ShotImmediateAction
    ) {
        let rebased = rebaseAnnotationsForWindow(
            annotations,
            candidate: candidate,
            windowImage: image,
            includeShadow: includeShadow
        )
        onInteractiveCompleted?(image, snapshot.scaleFactor, selection, rebased, beautify, action)
    }

    // MARK: - Rendering

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // 1. Determine cutout rect (active expanded Beautify canvas / selection or hovered window).
        // The static frozen display snapshot lives in `ShotBackdropView` below us, avoiding 120 Hz CPU blits.
        let activeCutout: CGRect?
        let isWindowHighlight: Bool
        let isWindowLockedSelection: Bool
        if let sel = selectionLocalRect, sel.width >= 2, sel.height >= 2 {
            activeCutout = beautifyPreviewLayout(for: sel).canvasRect
            isWindowHighlight = false
            isWindowLockedSelection = lockedWindow != nil
        } else if case .hovering = phase, let hovered = hoveredWindow {
            activeCutout = ShotCoordinateMath.clampedRect(screenRectToLocal(hovered.frame), within: bounds)
            isWindowHighlight = true
            isWindowLockedSelection = false
        } else {
            activeCutout = nil
            isWindowHighlight = false
            isWindowLockedSelection = false
        }

        // 2. Dimmed scrim outside the cutout.
        ctx.saveGState()
        let scrimPath = CGMutablePath()
        scrimPath.addRect(bounds)
        if let cutout = activeCutout {
            if isWindowHighlight || (isWindowLockedSelection && !toolbarState.beautify.isEnabled) {
                let r = min(Self.windowCornerRadius, min(cutout.width, cutout.height) / 2)
                scrimPath.addRoundedRect(in: cutout, cornerWidth: r, cornerHeight: r)
            } else {
                scrimPath.addRect(cutout)
            }
        }
        ctx.addPath(scrimPath)
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: isWindowHighlight ? 0.24 : 0.36))
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()

        // 3. Annotated + live WYSIWYG beautify preview inside selection.
        if let sel = selectionLocalRect, sel.width >= 2, sel.height >= 2 {
            drawSelectionPreview(in: sel, ctx: ctx)
            drawSelectionChrome(sel, in: ctx)
        } else if isWindowHighlight, let cutout = activeCutout, let hovered = hoveredWindow {
            drawWindowHighlightChrome(cutout, label: hovered.displayLabel, in: ctx)
        }

        // 4. Pixel magnifier + live color picker during hover, region drag, or resize.
        if let cursor = cursorLocalPoint {
            switch phase {
            case .hovering, .draggingNew, .resizingSelection:
                drawMagnifier(near: cursor, in: ctx)
            default:
                break
            }
        }

        // 5. Subtle top mode hint pill when hovering before drag.
        if case .hovering = phase {
            drawTopHintPill(in: ctx)
        }
    }

    private func drawSelectionPreview(in sel: CGRect, ctx: CGContext) {
        let beautifyEnabled = toolbarState.beautify.isEnabled
        let liveStrokeAnnotation: ShotAnnotation?
        if case .drawingAnnotation(let tool, let start, let current, let points) = phase {
            liveStrokeAnnotation = buildDisplayAnnotation(tool: tool, start: start, end: current, points: points, selection: sel)
        } else {
            liveStrokeAnnotation = nil
        }

        guard beautifyEnabled || !annotations.isEmpty || liveStrokeAnnotation != nil else { return }

        let compositeLiveDirectly = liveStrokeAnnotation.map(canCompositeLiveStrokeDirectly) ?? false
        let bitmapExtra = compositeLiveDirectly ? nil : liveStrokeAnnotation

        if beautifyEnabled {
            let layout = beautifyPreviewLayout(for: sel)
            guard let beautifiedImage = renderedStageImage(
                for: sel,
                extraAnnotation: bitmapExtra,
                beautify: toolbarState.beautify,
                preferShadowlessWindow: true
            ) else { return }

            ctx.saveGState()
            ctx.clip(to: layout.canvasRect)
            if toolbarState.beautify.preset == .transparent {
                ShotCheckerboardPattern.drawCheckerboard(
                    in: layout.canvasRect,
                    context: ctx,
                    appearance: effectiveAppearance,
                    tileSize: 10
                )
            }
            ctx.interpolationQuality = .high
            ctx.draw(beautifiedImage, in: layout.canvasRect)
            if compositeLiveDirectly, let stroke = liveStrokeAnnotation {
                let corner = min(
                    max(0, toolbarState.beautify.cornerRadius * layout.scale),
                    min(layout.cardRect.width, layout.cardRect.height) / 2
                )
                drawLiveStrokeOverlay(stroke, selection: sel, layout: layout, cornerRadius: corner, in: ctx)
            }
            ctx.restoreGState()
            return
        }

        let isWindowLocked = lockedWindow != nil
        let cornerRadius = isWindowLocked ? min(Self.windowCornerRadius, min(sel.width, sel.height) / 2) : 0
        let identityLayout = ShotBeautifyPreviewLayout(canvasRect: sel, cardRect: sel, scale: 1.0)

        // When un-beautified with no prior annotations and a directly-composited live stroke,
        // the static backdrop already displays the raw pixels underneath — draw only the live stroke.
        if annotations.isEmpty, compositeLiveDirectly, let stroke = liveStrokeAnnotation {
            drawLiveStrokeOverlay(stroke, selection: sel, layout: identityLayout, cornerRadius: cornerRadius, in: ctx)
            return
        }

        guard let previewImage = renderedStageImage(
            for: sel,
            extraAnnotation: bitmapExtra,
            beautify: ShotBeautifyConfig(isEnabled: false),
            preferShadowlessWindow: false
        ) else { return }

        ctx.saveGState()
        if cornerRadius > 0 {
            ctx.addPath(CGPath(roundedRect: sel, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil))
            ctx.clip()
        } else {
            ctx.clip(to: sel)
        }
        ctx.draw(previewImage, in: sel)
        if compositeLiveDirectly, let stroke = liveStrokeAnnotation {
            drawLiveStrokeOverlay(stroke, selection: sel, layout: identityLayout, cornerRadius: 0, in: ctx)
        }
        ctx.restoreGState()
    }

    private func canCompositeLiveStrokeDirectly(_ annotation: ShotAnnotation) -> Bool {
        switch annotation.kind {
        case .rectangle, .ellipse, .line, .arrow, .freehand:
            true
        case .spotlight:
            // Multiple spotlights merge into a single even-odd veil; re-render via ShotRenderer when one already exists.
            !annotations.contains {
                if case .spotlight = $0.kind { return true }
                return false
            }
        case .mosaic, .blur, .text, .step:
            false
        }
    }

    /// Draws an in-flight vector or first spotlight annotation directly over the cached preview
    /// by mapping `snapshot.image` Quartz pixel coordinates onto `layout.cardRect` and reusing `ShotRenderer` 1:1.
    private func drawLiveStrokeOverlay(
        _ annotation: ShotAnnotation,
        selection: CGRect,
        layout: ShotBeautifyPreviewLayout,
        cornerRadius: CGFloat,
        in ctx: CGContext
    ) {
        let cardRect = layout.cardRect
        let cropPixels = selectionCropPixelRect(for: selection)
        guard cardRect.width > 0, cardRect.height > 0, cropPixels.width > 0, cropPixels.height > 0 else { return }

        ctx.saveGState()
        if cornerRadius > 0 {
            ctx.addPath(CGPath(roundedRect: cardRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil))
            ctx.clip()
        } else {
            ctx.clip(to: cardRect)
        }

        let baseH = CGFloat(snapshot.image.height)
        let scale = max(snapshot.scaleFactor, 1)
        let cropQuartzMinY = baseH - cropPixels.maxY
        ctx.translateBy(x: cardRect.minX, y: cardRect.minY)
        ctx.scaleBy(x: cardRect.width / cropPixels.width, y: cardRect.height / cropPixels.height)
        ctx.translateBy(x: -cropPixels.minX, y: -cropQuartzMinY)

        if case .spotlight(let rect, let dimAlpha) = annotation.kind {
            ShotRenderer.drawSpotlightVeil(
                topLeftRects: [(rect, dimAlpha)],
                imageHeight: baseH,
                canvasBounds: CGRect(x: cropPixels.minX, y: cropQuartzMinY, width: cropPixels.width, height: cropPixels.height),
                scaleFactor: scale,
                in: ctx
            )
        } else {
            ShotRenderer.drawVectorAnnotation(annotation, imageHeight: baseH, scaleFactor: scale, in: ctx)
        }

        ctx.restoreGState()
    }

    private func drawWindowHighlightChrome(_ rect: CGRect, label: String, in ctx: CGContext) {
        ctx.saveGState()
        let r = min(Self.windowCornerRadius, min(rect.width, rect.height) / 2)
        let border = CGPath(roundedRect: rect.insetBy(dx: 1, dy: 1), cornerWidth: r, cornerHeight: r, transform: nil)
        ctx.addPath(border)
        ctx.setStrokeColor(SoftLiveTheme.accentNSColor.cgColor)
        ctx.setLineWidth(2.5)
        ctx.strokePath()
        ctx.restoreGState()

        let text = "\(label)  ·  \(Int(rect.width.rounded())) × \(Int(rect.height.rounded()))"
        drawInfoPill(
            text,
            anchor: CGPoint(x: rect.minX + 10, y: min(bounds.height - 34, rect.maxY + 8)),
            in: ctx
        )
    }

    private func drawSelectionChrome(_ rect: CGRect, in ctx: CGContext) {
        let layout = beautifyPreviewLayout(for: rect)
        let frameRect = layout.canvasRect
        let handleRect = layout.cardRect

        ctx.saveGState()
        if toolbarState.beautify.isEnabled {
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.78))
            ctx.setLineWidth(1.0)
            ctx.stroke(frameRect.insetBy(dx: 0.5, dy: 0.5))
        } else if lockedWindow != nil {
            let r = min(Self.windowCornerRadius, min(frameRect.width, frameRect.height) / 2)
            let rounded = CGPath(roundedRect: frameRect.insetBy(dx: 0.75, dy: 0.75), cornerWidth: r, cornerHeight: r, transform: nil)
            ctx.addPath(rounded)
            ctx.setStrokeColor(SoftLiveTheme.accentNSColor.cgColor)
            ctx.setLineWidth(2.0)
            ctx.strokePath()
        } else {
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95))
            ctx.setLineWidth(1.5)
            ctx.stroke(frameRect.insetBy(dx: 0.5, dy: 0.5))

            ctx.setStrokeColor(SoftLiveTheme.accentNSColor.withAlphaComponent(0.9).cgColor)
            ctx.setLineWidth(1.0)
            ctx.setLineDash(phase: 0, lengths: [4, 4])
            ctx.stroke(frameRect.insetBy(dx: 0.5, dy: 0.5))
        }
        ctx.restoreGState()

        if case .adjusting = phase, toolbarState.activeTool == nil {
            for handle in Handle.allCases {
                let pt = handlePoint(handle, in: handleRect)
                let dot = CGRect(x: pt.x - 4, y: pt.y - 4, width: 8, height: 8)
                ctx.saveGState()
                ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
                ctx.fillEllipse(in: dot)
                ctx.setStrokeColor(SoftLiveTheme.accentNSColor.cgColor)
                ctx.setLineWidth(1.5)
                ctx.strokeEllipse(in: dot)
                ctx.restoreGState()
            }
        }

        let outputSize: CGSize
        if toolbarState.beautify.isEnabled {
            let pad = max(0, toolbarState.beautify.padding)
            outputSize = CGSize(width: rect.width + pad * 2, height: rect.height + pad * 2)
        } else {
            outputSize = rect.size
        }
        let sizePart = "\(Int(outputSize.width.rounded())) × \(Int(outputSize.height.rounded()))"
        let pillText: String
        if let locked = lockedWindow {
            if toolbarState.beautify.isEnabled {
                pillText = "\(locked.candidate.displayLabel)  ·  \(sizePart)"
            } else {
                let shadowLabel = locked.includeShadow
                    ? L10n.tr("含阴影", "Shadow On")
                    : L10n.tr("无阴影", "No Shadow")
                pillText = "\(locked.candidate.displayLabel)  ·  \(sizePart)  ·  \(shadowLabel)"
            }
        } else {
            pillText = sizePart
        }

        let pillY = frameRect.maxY + 8 <= bounds.height - 30 ? frameRect.maxY + 8 : max(10, frameRect.maxY - 30)
        drawInfoPill(pillText, anchor: CGPoint(x: max(10, frameRect.minX), y: pillY), in: ctx)
    }

    private func drawMagnifier(near cursor: CGPoint, in ctx: CGContext) {
        let global = localToScreen(cursor)
        guard let pixel = ShotCoordinateMath.screenPointToImagePixel(
            screenPoint: global,
            displayFrame: snapshot.frame,
            imageSize: CGSize(width: snapshot.image.width, height: snapshot.image.height)
        ),
              let patch = ShotCoordinateMath.samplePixelPatch(from: snapshot.image, centerX: pixel.x, centerY: pixel.y, radius: 5),
              let centerColor = Self.centerPixelColor(from: patch)
                ?? ShotCoordinateMath.samplePixelColor(from: snapshot.image, x: pixel.x, y: pixel.y)
        else { return }

        let loupeW: CGFloat = 148
        let gridH: CGFloat = 110
        let infoH: CGFloat = 52
        let loupeH = gridH + infoH
        let offset: CGFloat = 20

        var originX = cursor.x + offset
        if originX + loupeW > bounds.width - 12 {
            originX = cursor.x - loupeW - offset
        }
        var originY = cursor.y - loupeH - offset
        if originY < 12 {
            originY = cursor.y + offset
        }
        let cardRect = CGRect(x: round(originX), y: round(originY), width: loupeW, height: loupeH)
        let cardPath = CGPath(roundedRect: cardRect, cornerWidth: 12, cornerHeight: 12, transform: nil)

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 18, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45))
        ctx.addPath(cardPath)
        ctx.setFillColor(CGColor(srgbRed: 0.09, green: 0.10, blue: 0.13, alpha: 0.94))
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(cardPath)
        ctx.clip()

        let gridRect = CGRect(x: cardRect.minX, y: cardRect.minY + infoH, width: loupeW, height: gridH)
        ctx.interpolationQuality = .none
        ctx.draw(patch, in: gridRect)

        // Subtle pixel grid + highlighted center pixel reticle.
        let cells = 11
        let cellW = gridRect.width / CGFloat(cells)
        let cellH = gridRect.height / CGFloat(cells)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.10))
        ctx.setLineWidth(0.5)
        for i in 1..<cells {
            let x = gridRect.minX + CGFloat(i) * cellW
            ctx.move(to: CGPoint(x: x, y: gridRect.minY))
            ctx.addLine(to: CGPoint(x: x, y: gridRect.maxY))
            let y = gridRect.minY + CGFloat(i) * cellH
            ctx.move(to: CGPoint(x: gridRect.minX, y: y))
            ctx.addLine(to: CGPoint(x: gridRect.maxX, y: y))
        }
        ctx.strokePath()

        let centerCell = CGRect(
            x: gridRect.minX + 5 * cellW,
            y: gridRect.minY + 5 * cellH,
            width: cellW,
            height: cellH
        )
        ctx.setStrokeColor(SoftLiveTheme.accentNSColor.cgColor)
        ctx.setLineWidth(2.0)
        ctx.stroke(centerCell.insetBy(dx: 0.5, dy: 0.5))

        // Info footer: color swatch + HEX + coordinates + copy hint.
        let swatchRect = CGRect(x: cardRect.minX + 10, y: cardRect.minY + 26, width: 16, height: 16)
        ctx.setFillColor(centerColor.cgColor)
        ctx.fillEllipse(in: swatchRect)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.7))
        ctx.setLineWidth(1)
        ctx.strokeEllipse(in: swatchRect)

        (centerColor.hexString as NSString).draw(
            at: NSPoint(x: cardRect.minX + 32, y: cardRect.minY + 27),
            withAttributes: Self.magnifierHexAttributes
        )

        let subText: String
        if case .hovering = phase {
            subText = L10n.tr("C 复制 HEX · ⇧C RGB", "C Copy HEX · ⇧C RGB")
        } else {
            subText = "X:\(Int(cursor.x.rounded())) Y:\(Int((bounds.height - cursor.y).rounded()))"
        }
        (subText as NSString).draw(
            at: NSPoint(x: cardRect.minX + 10, y: cardRect.minY + 8),
            withAttributes: Self.magnifierSubAttributes
        )
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(cardPath)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22))
        ctx.setLineWidth(1)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawTopHintPill(in ctx: CGContext) {
        let hint = L10n.tr(
            "拖拽框选或单击窗口 · 拖选文字直接复制 · 空格拖动选区 · ⌘C 复制 · C 取色 · Esc 退出",
            "Drag area or click window · Drag text to copy · Space+drag pan · ⌘C copy · C color · Esc cancel"
        )
        drawPill(
            hint,
            attributes: Self.topHintTextAttributes,
            origin: { size in CGPoint(x: bounds.midX - size.width / 2, y: bounds.height - 56) },
            horizontalPadding: 14,
            height: 30,
            cornerRadius: 15,
            hasBorder: true,
            in: ctx
        )
    }

    private func drawInfoPill(_ text: String, anchor: CGPoint, in ctx: CGContext) {
        drawPill(
            text,
            attributes: Self.infoPillTextAttributes,
            origin: { _ in anchor },
            horizontalPadding: 8,
            height: 22,
            cornerRadius: 6,
            hasBorder: false,
            in: ctx
        )
    }

    private func drawPill(
        _ text: String,
        attributes: [NSAttributedString.Key: Any],
        origin: (CGSize) -> CGPoint,
        horizontalPadding: CGFloat,
        height: CGFloat,
        cornerRadius: CGFloat,
        hasBorder: Bool,
        in ctx: CGContext
    ) {
        let textSize = (text as NSString).size(withAttributes: attributes)
        let pillWidth = min(bounds.width - 20, ceil(textSize.width) + horizontalPadding * 2)
        let rawOrigin = origin(CGSize(width: pillWidth, height: height))
        let rect = CGRect(
            x: round(min(max(10, rawOrigin.x), bounds.width - pillWidth - 10)),
            y: round(min(max(10, rawOrigin.y), bounds.height - height - 10)),
            width: pillWidth,
            height: height
        )
        let path = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(ShotSharedPalette.darkFrostPillNSColor.cgColor)
        ctx.fillPath()
        if hasBorder {
            ctx.addPath(path)
            ctx.setStrokeColor(ShotSharedPalette.darkFrostBorderCGColor)
            ctx.setLineWidth(0.75)
            ctx.strokePath()
        }
        ctx.restoreGState()

        (text as NSString).draw(
            at: NSPoint(x: rect.minX + horizontalPadding, y: rect.minY + round((height - textSize.height) / 2)),
            withAttributes: attributes
        )
    }

    // MARK: - Coordinate & Preview Helpers

    private func localToScreen(_ point: CGPoint) -> CGPoint {
        CGPoint(x: snapshot.frame.minX + point.x, y: snapshot.frame.minY + point.y)
    }

    private func localRectToScreen(_ rect: CGRect) -> CGRect {
        rect.offsetBy(dx: snapshot.frame.minX, dy: snapshot.frame.minY)
    }

    private func screenRectToLocal(_ rect: CGRect) -> CGRect {
        rect.offsetBy(dx: -snapshot.frame.minX, dy: -snapshot.frame.minY)
    }

    private func clampedLocalPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: min(max(point.x, 0), bounds.width),
            y: min(max(point.y, 0), bounds.height)
        )
    }

    private func selectionCropPixelRect(for selection: CGRect) -> CGRect {
        ShotCoordinateMath.screenRectToImagePixelRect(
            screenRect: localRectToScreen(selection),
            displayFrame: snapshot.frame,
            imageSize: CGSize(width: snapshot.image.width, height: snapshot.image.height)
        )
    }

    /// Computes the exact 1:1 WYSIWYG Beautify canvas & card layout inside `bounds` (identity when Beautify is OFF).
    private func beautifyPreviewLayout(for selection: CGRect) -> ShotBeautifyPreviewLayout {
        guard toolbarState.beautify.isEnabled else {
            return ShotBeautifyPreviewLayout(canvasRect: selection, cardRect: selection, scale: 1.0)
        }
        return ShotCoordinateMath.beautifyPreviewLayout(
            selectionRect: selection,
            padding: toolbarState.beautify.padding,
            in: bounds
        )
    }

    /// Maps an AppKit view point inside `selection` / `layout.canvasRect` into top-left display-snapshot pixel coordinates.
    /// Clamps `(u, v)` to `0...1` so drags starting in Beautify padding margins stay inside image bounds.
    private func localPointToDisplayPixel(_ local: CGPoint, selection: CGRect) -> CGPoint {
        let cropPixels = selectionCropPixelRect(for: selection)
        let contentRect = beautifyPreviewLayout(for: selection).cardRect
        guard contentRect.width > 0, contentRect.height > 0 else {
            return cropPixels.origin
        }
        let u = min(max((local.x - contentRect.minX) / contentRect.width, 0), 1)
        let v = min(max((contentRect.maxY - local.y) / contentRect.height, 0), 1)
        return CGPoint(
            x: cropPixels.minX + u * cropPixels.width,
            y: cropPixels.minY + v * cropPixels.height
        )
    }

    private func rebaseAnnotationsForWindow(
        _ displayAnnotations: [ShotAnnotation],
        candidate: ShotWindowCandidate,
        windowImage: CGImage,
        includeShadow: Bool
    ) -> [ShotAnnotation] {
        let scaleX = CGFloat(snapshot.image.width) / max(snapshot.frame.width, 1)
        let scaleY = CGFloat(snapshot.image.height) / max(snapshot.frame.height, 1)
        let windowPixelRect = CGRect(
            x: (candidate.frame.minX - snapshot.frame.minX) * scaleX,
            y: (snapshot.frame.maxY - candidate.frame.maxY) * scaleY,
            width: candidate.frame.width * scaleX,
            height: candidate.frame.height * scaleY
        )
        return ShotCoordinateMath.rebaseAnnotationsForWindow(
            displayAnnotations,
            cropRect: windowPixelRect,
            windowImageSize: CGSize(width: windowImage.width, height: windowImage.height),
            scaleFactor: snapshot.scaleFactor,
            includeShadow: includeShadow
        )
    }

    private func buildDisplayAnnotation(
        tool: ShotAnnotationTool,
        start: CGPoint,
        end: CGPoint,
        points: [CGPoint],
        selection: CGRect
    ) -> ShotAnnotation? {
        let pStart = localPointToDisplayPixel(start, selection: selection)
        let pEnd = localPointToDisplayPixel(end, selection: selection)
        let mappedPoints = tool == .freehand
            ? points.map { localPointToDisplayPixel($0, selection: selection) }
            : []
        return ShotAnnotation.make(
            tool: tool,
            start: pStart,
            end: pEnd,
            points: mappedPoints,
            color: toolbarState.activeColor,
            lineWidth: toolbarState.lineWidth
        )
    }

    private func currentCursorColor() -> ShotColor? {
        guard let cursor = cursorLocalPoint,
              let pixel = ShotCoordinateMath.screenPointToImagePixel(
                  screenPoint: localToScreen(cursor),
                  displayFrame: snapshot.frame,
                  imageSize: CGSize(width: snapshot.image.width, height: snapshot.image.height)
              )
        else { return nil }
        return ShotCoordinateMath.samplePixelColor(from: snapshot.image, x: pixel.x, y: pixel.y)
    }

    /// Reads the center pixel directly from an 8-bpc sRGB `premultipliedLast` magnifier patch,
    /// avoiding a second `CGContext` allocation on every mouse move.
    private static func centerPixelColor(from patch: CGImage) -> ShotColor? {
        let cx = patch.width / 2
        let cy = patch.height / 2
        guard patch.bitsPerComponent == 8,
              patch.bitsPerPixel == 32,
              let data = patch.dataProvider?.data,
              let ptr = CFDataGetBytePtr(data)
        else { return nil }
        let offset = cy * patch.bytesPerRow + cx * 4
        guard offset + 3 < CFDataGetLength(data) else { return nil }
        let alpha = Double(ptr[offset + 3]) / 255.0
        guard alpha > 0 else {
            return ShotColor(red: 0, green: 0, blue: 0, alpha: 0)
        }
        return ShotColor(
            red: min(Double(ptr[offset]) / 255.0 / alpha, 1.0),
            green: min(Double(ptr[offset + 1]) / 255.0 / alpha, 1.0),
            blue: min(Double(ptr[offset + 2]) / 255.0 / alpha, 1.0),
            alpha: alpha
        )
    }

    private func baseSelectionSlice(for selection: CGRect) -> CGImage? {
        if let cachedSelectionImage, cachedSelectionRect == selection {
            return cachedSelectionImage
        }
        let cropPixels = selectionCropPixelRect(for: selection)
        guard cropPixels.width >= 1, cropPixels.height >= 1,
              let slice = snapshot.image.cropping(to: cropPixels)
        else { return nil }
        cachedSelectionImage = slice
        cachedSelectionRect = selection
        cachedPreviewImage = nil
        cachedPreviewKey = nil
        return slice
    }

    /// Renders the exact stage image through `ShotRenderer.render` (1:1 identical to final export).
    /// Uses the shadowless transparent-corner window capture when available and requested, caching when not mid-drag.
    private func renderedStageImage(
        for selection: CGRect,
        extraAnnotation: ShotAnnotation?,
        beautify: ShotBeautifyConfig,
        preferShadowlessWindow: Bool
    ) -> CGImage? {
        let windowPair: (candidate: ShotWindowCandidate, image: CGImage)?
        if preferShadowlessWindow,
           let locked = lockedWindow,
           let shadowlessImage = locked.shadowlessImage
        {
            windowPair = (locked.candidate, shadowlessImage)
        } else {
            windowPair = nil
        }

        if let extraAnnotation {
            return renderStageBitmap(
                for: selection,
                windowPair: windowPair,
                displayAnnotations: annotations + [extraAnnotation],
                beautify: beautify
            )
        }

        if !beautify.isEnabled, annotations.isEmpty {
            return windowPair?.image ?? baseSelectionSlice(for: selection)
        }

        let key = PreviewCacheKey(
            selectionRect: selection,
            annotationRevision: annotationRevision,
            beautify: beautify,
            usesShadowlessWindow: windowPair != nil,
            shadowlessImageID: windowPair.map { ObjectIdentifier($0.image) }
        )
        if let cachedPreviewImage, cachedPreviewKey == key {
            return cachedPreviewImage
        }

        guard let rendered = renderStageBitmap(
            for: selection,
            windowPair: windowPair,
            displayAnnotations: annotations,
            beautify: beautify
        ) else { return nil }

        // Avoid evicting the active beautified preview cache when generating a temporary un-beautified OCR bitmap.
        if beautify.isEnabled == toolbarState.beautify.isEnabled {
            cachedPreviewImage = rendered
            cachedPreviewKey = key
        }
        return rendered
    }

    private func renderStageBitmap(
        for selection: CGRect,
        windowPair: (candidate: ShotWindowCandidate, image: CGImage)?,
        displayAnnotations: [ShotAnnotation],
        beautify: ShotBeautifyConfig
    ) -> CGImage? {
        if let windowPair {
            let rebased = rebaseAnnotationsForWindow(
                displayAnnotations,
                candidate: windowPair.candidate,
                windowImage: windowPair.image,
                includeShadow: false
            )
            return ShotRenderer.render(
                baseImage: windowPair.image,
                scaleFactor: snapshot.scaleFactor,
                annotations: rebased,
                beautify: beautify
            )
        }
        guard let slice = baseSelectionSlice(for: selection) else { return nil }
        let cropPixels = selectionCropPixelRect(for: selection)
        let rebased = ShotCoordinateMath.rebaseAnnotations(displayAnnotations, cropOrigin: cropPixels.origin)
        return ShotRenderer.render(
            baseImage: slice,
            scaleFactor: snapshot.scaleFactor,
            annotations: rebased,
            beautify: beautify
        )
    }

    private func invalidateSelectionSlices() {
        cachedSelectionImage = nil
        invalidatePreviewCache()
    }

    private func invalidatePreviewCache() {
        cachedPreviewImage = nil
        cachedPreviewKey = nil
    }

    private func handlePoint(_ handle: Handle, in rect: CGRect) -> CGPoint {
        switch handle {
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

    private func hitTestHandle(at point: CGPoint, in rect: CGRect) -> Handle? {
        for handle in Handle.allCases {
            let hp = handlePoint(handle, in: rect)
            if hypot(point.x - hp.x, point.y - hp.y) <= 9 {
                return handle
            }
        }
        return nil
    }

    private func resizedRect(_ anchor: CGRect, handle: Handle, dx: CGFloat, dy: CGFloat) -> CGRect {
        var minX = anchor.minX
        var maxX = anchor.maxX
        var minY = anchor.minY
        var maxY = anchor.maxY

        switch handle {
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
            width: max(8, abs(maxX - minX)),
            height: max(8, abs(maxY - minY))
        )
        return ShotCoordinateMath.clampedRect(normalized, within: bounds)
    }
}
