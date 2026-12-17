import AppKit
import CoreGraphics

/// Manages full-screen frozen capture overlay windows across all connected displays.
final class ShotSelectionOverlaySession {
    private weak let controller: ShotController?
    private let elementDetector: ShotElementDetector
    private var windows: [ShotFrozenDisplayPanel<ShotSelectionCanvasView>] = []
    private var isActive = true

    init(
        snapshots: [ShotDisplaySnapshot],
        intent: ShotCaptureIntent = .standard,
        controller: ShotController
    ) {
        self.controller = controller
        self.elementDetector = controller.takeElementDetector()

        let initialBeautify = controller.makeDefaultBeautifyConfig()
        let defaultIncludeShadow = controller.defaultIncludeWindowShadow

        for snapshot in snapshots {
            let canvasView = ShotSelectionCanvasView(
                snapshot: snapshot,
                intent: intent,
                initialBeautify: initialBeautify,
                defaultIncludeWindowShadow: defaultIncludeShadow,
                elementDetector: elementDetector
            )
            let window = ShotFrozenDisplayPanel(snapshot: snapshot, canvasView: canvasView) { [weak canvasView] event in
                // Track Space reliably even while VisionKit's text selection view holds first responder,
                // and consume it outside inline text input so Space-pan never triggers a system beep.
                guard let canvasView, !canvasView.isEditingInlineText else { return false }
                return canvasView.handleSpaceKey(pressed: event.type == .keyDown)
            }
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
            window.canvasView.onBeginScrollCapture = { [weak self] target in
                self?.controller?.beginScrollCapture(target: target)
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
                guard let self else { return }
                ShotFrozenDisplayPanel.forEachOther(in: self.windows, except: window) {
                    $0.clearSelectionFromOtherDisplay()
                }
            }
            windows.append(window)
        }

        ShotFrozenDisplayPanel.presentAll(windows)
    }

    isolated deinit {
        tearDown()
    }

    func tearDown() {
        guard isActive else { return }
        isActive = false
        ShotFrozenDisplayPanel.tearDownAll(&windows) { $0.tearDown() }
        elementDetector.tearDown()
    }
}

/// High-frequency AppKit selection, window-lock, pixel magnifier, live beautify preview, and inline annotation canvas.
private final class ShotSelectionCanvasView: NSView {
    private static let arrowReanalysisDelay: Duration = .milliseconds(180)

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
        case resizingSelection(handle: ShotSelectionHandle, anchorRect: CGRect, startPoint: CGPoint, didResize: Bool)
        case drawingAnnotation(tool: ShotAnnotationTool, start: CGPoint, current: CGPoint, points: [CGPoint], mosaicSeed: UInt64)
    }

    private struct PreviewCacheKey: Equatable {
        let selectionRect: CGRect
        let annotationRevision: Int
        let beautify: ShotBeautifyConfig
        let usesShadowlessWindow: Bool
        let shadowlessImageID: ObjectIdentifier?
    }

    let snapshot: ShotDisplaySnapshot
    private let intent: ShotCaptureIntent
    private let defaultIncludeWindowShadow: Bool

    var onCancel: (() -> Void)?
    var onFetchWindowCapturePair: ((CGWindowID) async -> (withShadow: CGImage?, withoutShadow: CGImage?))?
    var onInteractiveCompleted: ((CGImage, CGFloat, ShotSelection, [ShotAnnotation], ShotBeautifyConfig, ShotImmediateAction) -> Void)?
    var onBeginScrollCapture: ((ShotScrollTarget) -> Void)?
    var onCopyRecognizedText: ((String) -> Void)?
    var onColorCopied: ((ShotColor, Bool) -> Void)?
    var onRememberBeautifyStyle: ((ShotBeautifyConfig) -> Void)?
    var onSelectionStarted: (() -> Void)?

    private var phase: Phase = .hovering
    private var lockedWindow: LockedWindowState?
    private var cursorLocalPoint: CGPoint?
    private var selectionLocalRect: CGRect?
    private let hoverController: ShotHoverHierarchyController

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

    private let toolbarState: ShotInlineToolbarState
    private let toolbarHost: ShotAnchoredOverlayHost<ShotInlineToolbarView>
    private let textSession = ShotInlineTextSession()
    private let liveTextOverlay = ShotLiveTextOverlay()
    private var liveTextNeedsReanalysis = false

    init(
        snapshot: ShotDisplaySnapshot,
        intent: ShotCaptureIntent,
        initialBeautify: ShotBeautifyConfig,
        defaultIncludeWindowShadow: Bool,
        elementDetector: ShotElementDetector
    ) {
        self.snapshot = snapshot
        self.intent = intent
        self.defaultIncludeWindowShadow = defaultIncludeWindowShadow
        self.hoverController = ShotHoverHierarchyController(snapshot: snapshot, detector: elementDetector)
        self.toolbarState = ShotInlineToolbarState(
            beautify: initialBeautify,
            includeWindowShadow: defaultIncludeWindowShadow,
            liveText: liveTextOverlay.state
        )
        self.toolbarHost = ShotAnchoredOverlayHost(fallbackMainRowSize: CGSize(width: 610, height: 34))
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
            self?.toolbarHost.reposition()
        }
        liveTextOverlay.shouldPassThroughPoint = { [weak self] point in
            self?.shouldPassThroughLiveText(at: point) == true
        }

        hoverController.attach(to: self)
        hoverController.onUpdate = { [weak self] in
            self?.needsDisplay = true
        }
        cursorLocalPoint = hoverController.startInitialHoverIfCursorInside()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func tearDown() {
        isTornDown = true
        spacePressed = false
        hoverController.tearDown()
        windowCaptureTask?.cancel()
        windowCaptureTask = nil
        finishTask?.cancel()
        finishTask = nil
        liveTextDebounceTask?.cancel()
        liveTextDebounceTask = nil
        liveTextOverlay.deactivate()
        textSession.commit(save: false)
        toolbarHost.tearDown()
    }

    func clearSelectionFromOtherDisplay() {
        if case .hovering = phase { return }
        resetSelectionToHovering(clearAnnotations: true)
        toolbarHost.invalidateMainRowSize()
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

        guard intent != .scrollCapture, let sel = selectionLocalRect else {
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
        installShotOverlayTrackingArea(&trackingArea)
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
            focusShotOverlayIfNeeded()
            hoverController.handleMouseMoved(to: local)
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
            hoverController.handleMouseExited()
            needsDisplay = true
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard !isFinishing, case .hovering = phase else {
            super.scrollWheel(with: event)
            return
        }
        let local = snapshot.clampedLocalPoint(convert(event.locationInWindow, from: nil), in: bounds)
        cursorLocalPoint = local
        _ = hoverController.handleScrollWheel(with: event, at: local)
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
            hoverController.freezeForClickOrDrag(at: local)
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
                    toolbarHost.reposition()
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
                phase = .drawingAnnotation(
                    tool: tool,
                    start: local,
                    current: local,
                    points: [local],
                    mosaicSeed: UInt64.random(in: .min ... .max)
                )
                updateCursorForCurrentState()
                needsDisplay = true
                return
            }

            if toolbarState.activeTool == nil, let handle = ShotSelectionHandle.hitTest(at: local, in: layout.cardRect) {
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
                    toolbarHost.reposition()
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
            hoverController.freezeForClickOrDrag(at: local)
            phase = .draggingNew(start: local, current: local)
            updateCursorForCurrentState()

        default:
            break
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isFinishing else { return }
        let local = snapshot.clampedLocalPoint(convert(event.locationInWindow, from: nil), in: bounds)
        cursorLocalPoint = local

        switch phase {
        case .draggingNew(var start, let previous):
            selectionLocalRect = ShotSelectionHandle.draggedRect(
                anchor: &start,
                current: local,
                previous: previous,
                spacePressed: spacePressed,
                in: bounds
            )
            phase = .draggingNew(start: start, current: local)
            needsDisplay = true

        case .movingSelection(let last, let didMove):
            guard let sel = selectionLocalRect else { return }
            let previewScale = max(0.1, beautifyPreviewLayout(for: sel).scale)
            let dx = (local.x - last.x) / previewScale
            let dy = (local.y - last.y) / previewScale
            let moved = didMove || hypot(local.x - last.x, local.y - last.y) >= 2
            guard moved else { return }
            if !didMove {
                toolbarHost.hide()
                liveTextOverlay.isInteractionEnabled = false
                downgradeWindowToRegionIfNeeded()
            }
            selectionLocalRect = ShotSelectionHandle.movedRect(sel, dx: dx, dy: dy, in: bounds)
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
                toolbarHost.hide()
                downgradeWindowToRegionIfNeeded()
            }
            selectionLocalRect = handle.resizedRect(from: anchor, dx: dx, dy: dy, minSize: 8, in: bounds)
            phase = .resizingSelection(handle: handle, anchorRect: anchor, startPoint: start, didResize: true)
            invalidateSelectionSlices()
            needsDisplay = true

        case .drawingAnnotation(let tool, let start, _, var points, let mosaicSeed):
            if tool == .freehand, let last = points.last, hypot(local.x - last.x, local.y - last.y) >= 2 {
                points.append(local)
            }
            phase = .drawingAnnotation(tool: tool, start: start, current: local, points: points, mosaicSeed: mosaicSeed)
            needsDisplay = true

        default:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard !isFinishing else { return }
        let local = snapshot.clampedLocalPoint(convert(event.locationInWindow, from: nil), in: bounds)
        cursorLocalPoint = local

        switch phase {
        case .draggingNew(let start, _):
            let dragDist = hypot(local.x - start.x, local.y - start.y)
            if dragDist < 4 {
                if let target = hoverController.activeTarget {
                    selectHoveredTarget(target)
                    return
                }
                cancelPendingSelectionToHovering()
                return
            }

            let rect = ShotCoordinateMath.clampedRect(
                ShotCoordinateMath.normalizedRect(from: start, to: local),
                within: bounds
            )
            if intent == .scrollCapture {
                startScrollCaptureIfValid(for: rect)
                return
            }
            guard rect.width >= 4, rect.height >= 4 else {
                cancelPendingSelectionToHovering()
                return
            }

            hoverController.suspend()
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

        case .drawingAnnotation(let tool, let start, let current, let points, let mosaicSeed):
            if let sel = selectionLocalRect,
               let built = buildDisplayAnnotation(
                   tool: tool,
                   start: start,
                   end: current,
                   points: points,
                   mosaicSeed: mosaicSeed,
                   selection: sel
               )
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
                if intent == .scrollCapture {
                    startScrollCaptureIfValid(for: sel)
                } else {
                    finish(selection: sel, action: .followPreference)
                }
                return
            }
            if case .hovering = phase, let target = hoverController.activeTarget {
                selectHoveredTarget(target)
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
        if case .adjusting = phase,
           let oldSel = selectionLocalRect,
           !textSession.isActive,
           let sel = ShotSelectionHandle.nudgedRect(oldSel, for: event, minSize: 8, in: bounds)
        {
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
        toolbarHost.reposition()
        syncLiveTextForCurrentStage(reanalyze: false)
        updateCursorForCurrentState()
        needsDisplay = true
        return true
    }

    private func cancelPendingSelectionToHovering() {
        phase = .hovering
        selectionLocalRect = nil
        hoverController.resume(at: cursorLocalPoint)
        updateCursorForCurrentState()
        needsDisplay = true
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
        invalidateSelectionSlices()
        toolbarHost.hide(resetAnchor: true)
        phase = .hovering
        hoverController.resume(at: cursorLocalPoint)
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
            if toolbarHost.contains(local) {
                NSCursor.arrow.set()
                return
            }
            if toolbarState.activeTool == nil,
               let sel = selectionLocalRect,
               let handle = ShotSelectionHandle.hitTest(at: local, in: beautifyPreviewLayout(for: sel).cardRect)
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

    // MARK: - Target Lock & Window Fetch

    private func selectHoveredTarget(_ target: ShotHoverTarget) {
        if intent == .scrollCapture {
            let clamped = ShotCoordinateMath.clampedRect(snapshot.screenRectToLocal(target.frame), within: bounds)
            startScrollCaptureIfValid(for: clamped)
            return
        }
        switch target {
        case .window(let candidate):
            selectHoveredWindow(candidate)
        case .element(let frame, _):
            selectHoveredElement(frame: frame)
        }
    }

    private func selectHoveredElement(frame: CGRect) {
        let clamped = ShotCoordinateMath.clampedRect(snapshot.screenRectToLocal(frame), within: bounds)
        guard clamped.width >= 4, clamped.height >= 4 else {
            cancelPendingSelectionToHovering()
            return
        }

        hoverController.suspend()
        downgradeWindowToRegionIfNeeded()
        selectionLocalRect = clamped
        invalidateSelectionSlices()
        phase = .adjusting
        showToolbar(for: clamped, reanchor: true)
        syncLiveTextForCurrentStage(reanalyze: true)
        updateCursorForCurrentState()
        needsDisplay = true
    }

    private func selectHoveredWindow(_ candidate: ShotWindowCandidate) {
        let clamped = ShotCoordinateMath.clampedRect(snapshot.screenRectToLocal(candidate.frame), within: bounds)
        guard clamped.width >= 4, clamped.height >= 4 else {
            cancelPendingSelectionToHovering()
            return
        }

        hoverController.suspend()
        selectionLocalRect = clamped
        invalidateSelectionSlices()

        let includeShadow = defaultIncludeWindowShadow
        lockedWindow = LockedWindowState(
            candidate: candidate,
            includeShadow: includeShadow
        )
        if !toolbarState.isWindowLocked {
            toolbarHost.invalidateMainRowSize()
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
        toolbarHost.invalidateMainRowSize()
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
        return ShotSelectionHandle.hitTest(at: localCanvasPoint, in: cardRect) != nil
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
            liveTextOverlay.activate(in: self, for: ocrImage, frame: cardRect, below: toolbarHost.view)
        } else {
            liveTextOverlay.updateFrame(cardRect)
        }
    }

    // MARK: - Inline Toolbar

    private func showToolbar(for selection: CGRect, reanchor: Bool) {
        syncHistoryState()
        toolbarState.canStartScrollCapture = selection.width >= 24 && selection.height >= 24
        let hasSubPanel = toolbarState.isBeautifyOpen
            || toolbarState.liveText.hasSelection
            || (toolbarState.activeTool?.hasStyleOptions == true)
        toolbarHost.show(in: self, for: selection, hasSubPanel: hasSubPanel, reanchor: reanchor) { placement, onMainRowSizeChanged, onTotalSizeChanged in
            ShotInlineToolbarView(
                state: toolbarState,
                placement: placement,
                onSelectTool: { [weak self] tool in
                    guard let self else { return }
                    self.textSession.commit(save: true)
                    self.toolbarState.isBeautifyOpen = false
                    self.toolbarState.activeTool = (self.toolbarState.activeTool == tool) ? nil : tool
                    self.syncLiveTextForCurrentStage(reanalyze: false)
                    self.toolbarHost.reposition()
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
                    self.toolbarHost.reposition()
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
                onStartScrollCapture: { [weak self] in
                    guard let self, let sel = self.selectionLocalRect, sel.width >= 24, sel.height >= 24 else { return }
                    self.beginScrollCapture(for: sel)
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
                onMainRowSizeChanged: onMainRowSizeChanged,
                onSizeChanged: onTotalSizeChanged
            )
        }
    }

    // MARK: - Commit & Delivery

    private func startScrollCaptureIfValid(for rect: CGRect) {
        guard rect.width >= 24, rect.height >= 24 else {
            cancelPendingSelectionToHovering()
            return
        }
        beginScrollCapture(for: rect)
    }

    private func prepareToCommit(saveText: Bool) -> ShotBeautifyConfig? {
        guard !isFinishing, !isTornDown else { return nil }
        textSession.commit(save: saveText)
        liveTextDebounceTask?.cancel()
        liveTextDebounceTask = nil
        liveTextOverlay.deactivate()
        isFinishing = true

        let currentBeautify = toolbarState.beautify
        if currentBeautify.isEnabled {
            onRememberBeautifyStyle?(currentBeautify)
        }
        return currentBeautify
    }

    private func beginScrollCapture(for selection: CGRect) {
        guard let currentBeautify = prepareToCommit(saveText: false) else { return }
        let target = ShotScrollTarget(
            rect: snapshot.localRectToScreen(selection),
            displayID: snapshot.displayID,
            beautify: currentBeautify
        )
        onBeginScrollCapture?(target)
        if !isTornDown {
            isFinishing = false
        }
    }

    private func finish(selection: CGRect, action: ShotImmediateAction) {
        guard let currentBeautify = prepareToCommit(saveText: true) else { return }

        let screenRect = snapshot.localRectToScreen(selection)
        let shotSelection = ShotSelection(rect: screenRect, displayID: snapshot.displayID)
        let currentAnnotations = annotations

        let deliverRegion: () -> Void = { [weak self] in
            guard let self else { return }
            self.deliverRegionCapture(
                selection: selection,
                shotSelection: shotSelection,
                annotations: currentAnnotations,
                beautify: currentBeautify,
                action: action
            )
        }
        let deliverWindow: (ShotWindowCandidate, CGImage, Bool) -> Void = { [weak self] candidate, image, includeShadow in
            self?.deliverWindowCapture(
                candidate: candidate,
                image: image,
                includeShadow: includeShadow,
                selection: shotSelection,
                annotations: currentAnnotations,
                beautify: currentBeautify,
                action: action
            )
        }

        guard let locked = lockedWindow else {
            deliverRegion()
            return
        }

        // Use the true alpha-transparent shadowless window capture whenever Beautify is ON (zero dark corner triangles
        // and zero double shadow) or when Shadow is OFF; otherwise use the native shadowed window capture.
        let wantShadowless = currentBeautify.isEnabled || !locked.includeShadow
        if let readyImage = wantShadowless ? locked.shadowlessImage : locked.shadowedImage {
            deliverWindow(locked.candidate, readyImage, !wantShadowless)
            return
        }

        // Ensure fetch is running and await briefly so rapid click + Return still gets native macOS 26 corners.
        ensureWindowCapturePairFetched()
        guard let pending = windowCaptureTask else {
            deliverRegion()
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
                deliverWindow(current.candidate, readyImage, !wantShadowless)
                return
            }

            deliverRegion()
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
        let selectionLayout = selectionLocalRect.flatMap {
            $0.width >= 2 && $0.height >= 2 ? beautifyPreviewLayout(for: $0) : nil
        }
        let activeHoverPresentation: ShotHoverHighlightPresentation? = if selectionLayout == nil, case .hovering = phase {
            hoverController.presentation
        } else {
            nil
        }

        // 2. Dimmed scrim outside the cutout + smoothly animated hover highlight.
        ShotOverlayDrawing.drawOverlayBackdrop(
            in: bounds,
            selectionCutout: selectionLayout?.canvasRect,
            isSelectionRoundedWindow: lockedWindow != nil && !toolbarState.beautify.isEnabled,
            hoverPresentation: activeHoverPresentation,
            context: ctx
        )

        // 3. Annotated + live WYSIWYG beautify preview inside selection.
        if let sel = selectionLocalRect, let layout = selectionLayout {
            drawSelectionPreview(in: sel, ctx: ctx)
            drawSelectionChrome(sel, layout: layout, in: ctx)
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

        // 5. Mode guidance pill when entered directly in Scrolling Capture selection intent.
        if intent == .scrollCapture, case .hovering = phase {
            let hint = L10n.tr(
                "滚动长截图 · 单击可滚动区域或框选范围 · 滚轮调整层级 · Esc 取消",
                "Scrolling Capture · Click scrollable area or drag · Scroll to resize · Esc to cancel"
            )
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.95),
            ]
            let topBarInset = NSScreen.shotScreen(for: snapshot.displayID).map {
                max(0, $0.frame.maxY - $0.visibleFrame.maxY)
            } ?? 0
            let pillY = ShotScrollHUDLayout.guidancePillOriginY(
                boundsHeight: bounds.height,
                topBarInset: topBarInset,
                pillHeight: 30
            )
            ShotOverlayDrawing.drawPill(
                hint,
                attributes: attrs,
                origin: { size in
                    CGPoint(x: round((bounds.width - size.width) / 2), y: pillY)
                },
                horizontalPadding: 14,
                height: 30,
                cornerRadius: 15,
                in: bounds,
                context: ctx
            )
        }
    }

    private func drawSelectionPreview(in sel: CGRect, ctx: CGContext) {
        let beautifyEnabled = toolbarState.beautify.isEnabled
        let liveStrokeAnnotation: ShotAnnotation?
        if case .drawingAnnotation(let tool, let start, let current, let points, let mosaicSeed) = phase {
            liveStrokeAnnotation = buildDisplayAnnotation(
                tool: tool,
                start: start,
                end: current,
                points: points,
                mosaicSeed: mosaicSeed,
                selection: sel
            )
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
        let cornerRadius: CGFloat = isWindowLocked ? ShotOverlayDrawing.windowCornerRadius : 0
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
        ShotOverlayDrawing.clip(to: sel, cornerRadius: cornerRadius, in: ctx)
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
        case .redact:
            !annotations.contains(where: \.rendersAboveRedaction)
        case .spotlight:
            // Multiple spotlights merge into a single even-odd veil; re-render via ShotRenderer when one already exists.
            !annotations.contains {
                if case .spotlight = $0.kind { return true }
                return false
            }
        case .mosaic, .text, .step:
            false
        }
    }

    /// Draws an in-flight vector, direct solid redact, or first spotlight annotation over the cached preview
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
        ShotOverlayDrawing.clip(to: cardRect, cornerRadius: cornerRadius, in: ctx)

        let baseH = CGFloat(snapshot.image.height)
        let scale = max(snapshot.scaleFactor, 1)
        let cropQuartzMinY = baseH - cropPixels.maxY
        ctx.translateBy(x: cardRect.minX, y: cardRect.minY)
        ctx.scaleBy(x: cardRect.width / cropPixels.width, y: cardRect.height / cropPixels.height)
        ctx.translateBy(x: -cropPixels.minX, y: -cropQuartzMinY)

        switch annotation.kind {
        case .spotlight(let rect, let dimAlpha):
            ShotRenderer.drawSpotlightVeil(
                topLeftRects: [(rect, dimAlpha)],
                imageHeight: baseH,
                canvasBounds: CGRect(x: cropPixels.minX, y: cropQuartzMinY, width: cropPixels.width, height: cropPixels.height),
                scaleFactor: scale,
                in: ctx
            )
        case .redact(let rect, let color):
            ShotRenderer.drawSolidRedact(
                topLeftRect: rect,
                color: color,
                imageHeight: baseH,
                canvasBounds: CGRect(x: 0, y: 0, width: snapshot.image.width, height: snapshot.image.height),
                in: ctx
            )
        default:
            ShotRenderer.drawVectorAnnotation(annotation, imageHeight: baseH, scaleFactor: scale, in: ctx)
        }

        ctx.restoreGState()
    }

    private func drawSelectionChrome(_ rect: CGRect, layout: ShotBeautifyPreviewLayout, in ctx: CGContext) {
        let frameRect = layout.canvasRect
        let handleRect = layout.cardRect

        let border: ShotOverlayDrawing.SelectionChromeBorder = if toolbarState.beautify.isEnabled {
            .solid(color: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.78), lineWidth: 1.0, inset: 0.5)
        } else if lockedWindow != nil {
            .roundedWindow(color: SoftLiveTheme.accentNSColor.cgColor, lineWidth: 2.0, inset: 0.75)
        } else {
            .dashed(
                baseColor: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95),
                baseWidth: 1.5,
                dashColor: SoftLiveTheme.accentNSColor.withAlphaComponent(0.9).cgColor,
                dashWidth: 1.0,
                dashPattern: [4, 4]
            )
        }
        let showHandles: Bool = if case .adjusting = phase, toolbarState.activeTool == nil { true } else { false }

        let outputSize: CGSize
        if toolbarState.beautify.isEnabled {
            let pad = max(0, toolbarState.beautify.padding)
            outputSize = CGSize(width: rect.width + pad * 2, height: rect.height + pad * 2)
        } else {
            outputSize = rect.size
        }
        let pillText = "\(Int(outputSize.width.rounded())) × \(Int(outputSize.height.rounded()))"

        ShotOverlayDrawing.drawSelectionChrome(
            frameRect: frameRect,
            handleRect: handleRect,
            border: border,
            showHandles: showHandles,
            handleStrokeColor: SoftLiveTheme.accentNSColor.cgColor,
            pillText: pillText,
            in: bounds,
            context: ctx
        )
    }

    private func drawMagnifier(near cursor: CGPoint, in ctx: CGContext) {
        let global = snapshot.localToScreen(cursor)
        guard let pixel = ShotCoordinateMath.screenPointToImagePixel(
            screenPoint: global,
            displayFrame: snapshot.frame,
            imageSize: CGSize(width: snapshot.image.width, height: snapshot.image.height)
        ),
              let patch = ShotCoordinateMath.samplePixelPatch(from: snapshot.image, centerX: pixel.x, centerY: pixel.y, radius: 5),
              let centerColor = ShotCoordinateMath.samplePixelColor(from: patch, x: patch.width / 2, y: patch.height / 2)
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

    // MARK: - Coordinate & Preview Helpers

    private func selectionCropPixelRect(for selection: CGRect) -> CGRect {
        ShotCoordinateMath.screenRectToImagePixelRect(
            screenRect: snapshot.localRectToScreen(selection),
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
        mosaicSeed: UInt64,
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
            color: toolbarState.color(for: tool),
            lineWidth: toolbarState.lineWidth,
            mosaicSeed: mosaicSeed
        )
    }

    private func currentCursorColor() -> ShotColor? {
        guard let cursor = cursorLocalPoint,
              let pixel = ShotCoordinateMath.screenPointToImagePixel(
                  screenPoint: snapshot.localToScreen(cursor),
                  displayFrame: snapshot.frame,
                  imageSize: CGSize(width: snapshot.image.width, height: snapshot.image.height)
              )
        else { return nil }
        return ShotCoordinateMath.samplePixelColor(from: snapshot.image, x: pixel.x, y: pixel.y)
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
        let sourceImage: CGImage
        let rebased: [ShotAnnotation]
        if let windowPair {
            sourceImage = windowPair.image
            rebased = rebaseAnnotationsForWindow(
                displayAnnotations,
                candidate: windowPair.candidate,
                windowImage: windowPair.image,
                includeShadow: false
            )
        } else {
            guard let slice = baseSelectionSlice(for: selection) else { return nil }
            sourceImage = slice
            let cropPixels = selectionCropPixelRect(for: selection)
            rebased = ShotCoordinateMath.rebaseAnnotations(displayAnnotations, cropOrigin: cropPixels.origin)
        }
        return ShotRenderer.render(
            baseImage: sourceImage,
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
}
