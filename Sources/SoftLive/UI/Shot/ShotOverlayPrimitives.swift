import AppKit
@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia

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
                let maxOriginX = max(bounds.minX, bounds.maxX - result.width)
                result.origin.x = min(max(bounds.minX, result.origin.x + deltaX), maxOriginX)
            }
            if deltaY != 0 {
                let maxOriginY = max(bounds.minY, bounds.maxY - result.height)
                result.origin.y = min(max(bounds.minY, result.origin.y + deltaY), maxOriginY)
            }
        }
        return result
    }

    static func drawHandles(around rect: CGRect, in ctx: CGContext, strokeColor: CGColor) {
        ctx.saveGState()
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.setStrokeColor(strokeColor)
        ctx.setLineWidth(1.5)
        for handle in allCases {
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

    /// Strokes a rounded accent hover border around a window candidate and draws its dimension badge pill.
    static func drawWindowHighlight(
        _ rect: CGRect,
        label: String,
        in bounds: CGRect,
        context ctx: CGContext
    ) {
        let insetRect = rect.insetBy(dx: 1, dy: 1)
        guard insetRect.width > 0, insetRect.height > 0 else { return }
        ctx.saveGState()
        let r = min(windowCornerRadius, min(insetRect.width, insetRect.height) / 2)
        let border = CGPath(roundedRect: insetRect, cornerWidth: r, cornerHeight: r, transform: nil)
        ctx.addPath(border)
        ctx.setStrokeColor(SoftLiveTheme.accentNSColor.cgColor)
        ctx.setLineWidth(2.5)
        ctx.strokePath()
        ctx.restoreGState()

        let text = "\(label)  ·  \(Int(rect.width.rounded())) × \(Int(rect.height.rounded()))"
        drawInfoPill(
            text,
            anchor: CGPoint(x: rect.minX + 10, y: min(bounds.height - 34, rect.maxY + 8)),
            in: bounds,
            context: ctx
        )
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
            hasBorder: false,
            in: bounds,
            context: ctx
        )
    }

    /// Draws a dark-frost pill with custom typography, origin resolver, and optional subtle hairline border.
    static func drawPill(
        _ text: String,
        attributes: [NSAttributedString.Key: Any],
        origin: (CGSize) -> CGPoint,
        horizontalPadding: CGFloat,
        height: CGFloat,
        cornerRadius: CGFloat,
        hasBorder: Bool,
        in bounds: CGRect,
        context ctx: CGContext
    ) {
        let textSize = (text as NSString).size(withAttributes: attributes)
        let pillWidth = min(bounds.width - 20, ceil(textSize.width) + horizontalPadding * 2)
        guard pillWidth > 0 else { return }
        let rawOrigin = origin(CGSize(width: pillWidth, height: height))
        let rect = CGRect(
            x: round(min(max(10, rawOrigin.x), bounds.width - pillWidth - 10)),
            y: round(min(max(10, rawOrigin.y), bounds.height - height - 10)),
            width: pillWidth,
            height: height
        )
        let clampedRadius = min(cornerRadius, min(rect.width, rect.height) / 2)
        let path = CGPath(roundedRect: rect, cornerWidth: clampedRadius, cornerHeight: clampedRadius, transform: nil)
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
    private var endObserver: NSObjectProtocol?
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
