import AppKit
@preconcurrency import AVFoundation
import Observation
import SwiftUI

@Observable
final class ShotTrimWindowState {
    var windowSize: NSSize = ShotTrimWindow.defaultSize
    var trimStart: TimeInterval
    var trimEnd: TimeInterval
    var format: ShotRecordingFormat {
        didSet {
            if oldValue != format { syncPlayerMute() }
        }
    }
    var gifFPS: ShotGIFFPS
    var gifScale: ShotGIFScale
    var currentTime: TimeInterval
    var isPlaying = false
    var isMuted = false
    var filmstrip: [NSImage] = []

    @ObservationIgnored private let loopPlayer = ShotTrimLoopPlayer()
    @ObservationIgnored private var filmstripTask: Task<Void, Never>?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored private var isScrubbing = false
    @ObservationIgnored private var resumePlaybackAfterScrub = false

    let duration: TimeInterval

    var player: AVPlayer? { loopPlayer.player }
    var selectedDuration: TimeInterval { max(0, trimEnd - trimStart) }
    var isTrimModified: Bool { trimStart > 0.05 || (duration - trimEnd) > 0.05 }
    private var effectiveMuted: Bool { isMuted || format == .gif }

    init(document: ShotRecordingDocument) {
        self.duration = max(0, document.duration)
        self.trimStart = document.trimStart
        self.trimEnd = document.trimEnd
        self.format = document.format
        self.gifFPS = document.gifFPS
        self.gifScale = document.gifScale
        self.currentTime = document.trimStart
        loopPlayer.updateTrimBounds(start: trimStart, end: trimEnd)
    }

    isolated deinit {
        tearDown()
    }

    func loadMedia(for document: ShotRecordingDocument) {
        let url = document.sourceVideoURL
        isPlaying = false
        _ = loopPlayer.load(
            url: url,
            trimStart: trimStart,
            trimEnd: trimEnd,
            muted: effectiveMuted,
            intervalSeconds: 1.0 / 30.0
        ) { [weak self] seconds in
            guard let self, self.currentTime != seconds else { return }
            self.currentTime = seconds
        }
        syncPlayerMute()

        filmstripTask?.cancel()
        filmstripTask = Task { [weak self] in
            let frames = await ShotMediaExporter.generateFilmstrip(for: url, count: 14, targetHeight: 92)
            guard !Task.isCancelled, let self else { return }
            self.filmstrip = frames.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            self.filmstripTask = nil
        }
    }

    func togglePlayPause() {
        if isPlaying { pause() } else { play() }
    }

    func play() {
        resumePlaybackAfterScrub = false
        isPlaying = loopPlayer.play()
    }

    func pause() {
        resumePlaybackAfterScrub = false
        isPlaying = false
        loopPlayer.pause()
    }

    func toggleMute() {
        isMuted.toggle()
        syncPlayerMute()
    }

    func seek(to seconds: TimeInterval) {
        let clamped = min(max(trimStart, seconds), trimEnd)
        if currentTime != clamped { currentTime = clamped }
        loopPlayer.seek(to: clamped)
    }

    func scrub(to seconds: TimeInterval) {
        if !isScrubbing {
            isScrubbing = true
            let wasPlaying = isPlaying
            if wasPlaying { pause() }
            resumePlaybackAfterScrub = wasPlaying
        }
        seek(to: seconds)
    }

    func endScrub() {
        guard isScrubbing else { return }
        let shouldResume = resumePlaybackAfterScrub
        isScrubbing = false
        resumePlaybackAfterScrub = false
        if shouldResume { play() }
    }

    func updateTrimStart(_ value: TimeInterval) {
        let minSpan = min(0.2, duration)
        let clamped = min(max(0, value), max(0, trimEnd - minSpan))
        applyTrim(start: clamped, end: trimEnd, seekTo: clamped)
    }

    func updateTrimEnd(_ value: TimeInterval) {
        let minSpan = min(0.2, duration)
        let clamped = min(max(trimStart + minSpan, value), duration)
        applyTrim(start: trimStart, end: clamped, seekTo: clamped)
    }

    func resetTrim() {
        applyTrim(start: 0, end: duration, seekTo: 0)
    }

    func needsExport(comparedTo document: ShotRecordingDocument) -> Bool {
        if abs(trimStart - document.trimStart) > 0.02 || abs(trimEnd - document.trimEnd) > 0.02 { return true }
        if format != document.format { return true }
        return format == .gif && (gifFPS != document.gifFPS || gifScale != document.gifScale)
    }

    func performCopy(document: ShotRecordingDocument, controller: ShotController) {
        runExportAction(document: document, controller: controller) { ok in
            if ok { controller.copyRecording(document) }
        }
    }

    func performSave(document: ShotRecordingDocument, controller: ShotController) {
        runExportAction(document: document, controller: controller) { ok in
            if ok { _ = controller.saveRecording(document) }
        }
    }

    fileprivate func runExportAction(
        document: ShotRecordingDocument,
        controller: ShotController,
        completion: @escaping (Bool) -> Void
    ) {
        guard !document.isExporting else { return }
        if !needsExport(comparedTo: document) {
            completion(true)
            return
        }
        pause()
        let (start, end, fmt, fps, scale) = (trimStart, trimEnd, format, gifFPS, gifScale)

        exportTask?.cancel()
        exportTask = Task { [weak self] in
            let url = await controller.applyTrimAndExport(
                document: document,
                trimStart: start,
                trimEnd: end,
                format: fmt,
                gifFPS: fps,
                gifScale: scale
            )
            guard !Task.isCancelled, let self else { return }
            self.exportTask = nil
            completion(url != nil)
        }
    }

    func tearDown() {
        isScrubbing = false
        resumePlaybackAfterScrub = false
        filmstripTask?.cancel()
        filmstripTask = nil
        exportTask?.cancel()
        exportTask = nil
        loopPlayer.tearDown()
        isPlaying = false
        filmstrip.removeAll()
    }

    private func applyTrim(start: TimeInterval, end: TimeInterval, seekTo target: TimeInterval) {
        if isPlaying { pause() }
        trimStart = start
        trimEnd = end
        loopPlayer.updateTrimBounds(start: start, end: end)
        seek(to: target)
    }

    private func syncPlayerMute() {
        loopPlayer.setMuted(effectiveMuted)
    }
}

/// Resizable native Frost Trim & Export window opened on demand from Recording Quick Access cards.
/// Unloads `AVPlayer`, filmstrip bitmaps, and the SwiftUI view tree immediately upon close.
final class ShotTrimWindow: NSWindow, NSWindowDelegate {
    fileprivate static let defaultSize = NSSize(width: 860, height: 600)
    fileprivate static let minWindowSize = NSSize(width: 760, height: 540)

    let document: ShotRecordingDocument
    private weak var controller: ShotController?
    private let windowState: ShotTrimWindowState

    override var minSize: NSSize {
        get { Self.minWindowSize }
        set { super.minSize = Self.minWindowSize }
    }

    override var contentMinSize: NSSize {
        get { Self.minWindowSize }
        set { super.contentMinSize = Self.minWindowSize }
    }

    init(document: ShotRecordingDocument, controller: ShotController) {
        self.document = document
        self.controller = controller
        self.windowState = ShotTrimWindowState(document: document)

        super.init(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        title = L10n.tr("SoftLive 录屏裁剪", "SoftLive Recording Trim")
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenNone]
        delegate = self

        windowState.loadMedia(for: document)

        let rootView = ShotTrimView(
            document: document,
            controller: controller,
            state: windowState,
            onClose: { [weak self] in self?.close() }
        )
        let host = NSHostingView(rootView: rootView)
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        host.frame = NSRect(origin: .zero, size: Self.defaultSize)
        contentView = host

        minSize = Self.minWindowSize
        contentMinSize = Self.minWindowSize

        if let visible = NSScreen.main?.visibleFrame {
            setFrameOrigin(NSPoint(
                x: round(visible.midX - Self.defaultSize.width / 2),
                y: round(visible.midY - Self.defaultSize.height / 2)
            ))
        }
        windowState.windowSize = frame.size
    }

    isolated deinit {
        tearDown()
        contentView = nil
    }

    func show() {
        windowState.windowSize = frame.size
        contentView?.frame = NSRect(origin: .zero, size: frame.size)
        NSApp.activate()
        makeKeyAndOrderFront(nil)
    }

    func tearDown() {
        windowState.tearDown()
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        NSSize(
            width: max(frameSize.width, Self.minWindowSize.width),
            height: max(frameSize.height, Self.minWindowSize.height)
        )
    }

    func windowDidResize(_ notification: Notification) {
        windowState.windowSize = frame.size
        contentView?.frame = NSRect(origin: .zero, size: frame.size)
    }

    func windowWillClose(_ notification: Notification) {
        windowState.tearDown()
        contentView = nil
        controller?.closeTrim()
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 49, mods.isEmpty {
            if !event.isARepeat { windowState.togglePlayPause() }
            return
        }
        if event.keyCode == 53, mods.isEmpty {
            close()
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods == .command, let controller {
            switch chars {
            case "c":
                windowState.performCopy(document: document, controller: controller)
                return true
            case "s":
                windowState.performSave(document: document, controller: controller)
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Trim & Export SwiftUI View

private struct ShotTrimView: View {
    let document: ShotRecordingDocument
    let controller: ShotController
    @Bindable var state: ShotTrimWindowState
    let onClose: () -> Void

    @State private var isPreviewHovered = false

    var body: some View {
        let winWidth = max(state.windowSize.width, ShotTrimWindow.minWindowSize.width)
        let winHeight = max(state.windowSize.height, ShotTrimWindow.minWindowSize.height)

        VStack(spacing: 0) {
            headerBar(logicalSize: document.logicalSize)
                .padding(.leading, 78)
                .padding(.trailing, 16)
                .frame(height: 52)
                .background(SoftLiveTheme.surface)

            Rectangle().fill(SoftLiveTheme.hairline).frame(height: 0.5)

            videoStage
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(SoftLiveTheme.windowBackdrop)

            Rectangle().fill(SoftLiveTheme.hairline).frame(height: 0.5)

            ShotTrimTimelineView(state: state)
                .frame(height: 54)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(SoftLiveTheme.surface)

            Rectangle().fill(SoftLiveTheme.hairline).frame(height: 0.5)

            exportBar
                .padding(.horizontal, 16)
                .frame(height: 52)
                .background(SoftLiveTheme.surface)
        }
        .frame(width: winWidth, height: winHeight, alignment: .topLeading)
        .ignoresSafeArea()
    }

    private func headerBar(logicalSize: CGSize) -> some View {
        let sizeText = "\(Int(logicalSize.width.rounded())) × \(Int(logicalSize.height.rounded()))"
        let metadataText = state.format == .gif ? sizeText : "\(sizeText) · \(document.codec.displayName)"

        return HStack(spacing: 10) {
            Text(L10n.tr("录屏裁剪与导出", "Trim & Export"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Text(metadataText)
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 8)

            if state.isTrimModified {
                Button(L10n.tr("还原范围", "Reset Trim")) {
                    state.resetTrim()
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            }

            HStack(spacing: 5) {
                Text(L10n.tr("已选时长", "Selected"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(ShotRecordingFormatters.formatDuration(state.selectedDuration, includeTenths: true))
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(SoftLiveTheme.insetWell, in: Capsule())
            .overlay { Capsule().strokeBorder(SoftLiveTheme.hairline, lineWidth: 0.5) }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var videoStage: some View {
        VStack(spacing: 10) {
            ZStack {
                ShotTrimPlayerLayerView(
                    player: state.player,
                    fallbackThumbnail: document.thumbnail
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(SoftLiveTheme.hairline, lineWidth: 0.5)
                }
                .shadow(color: Color.black.opacity(0.18), radius: 14, y: 6)
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .onHover { isPreviewHovered = $0 }
                .onTapGesture { state.togglePlayPause() }

                if !state.isPlaying || isPreviewHovered {
                    ShotPlayBadgeOverlay(isPlaying: state.isPlaying)
                }
            }
            .padding(.top, 16)
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            transportStrip
                .padding(.horizontal, 20)
                .padding(.bottom, 10)
        }
    }

    private var transportStrip: some View {
        let isGIF = state.format == .gif

        return HStack(spacing: 10) {
            Button { state.togglePlayPause() } label: {
                ShotSymbolIcon(state.isPlaying ? "pause.fill" : "play.fill", baseSize: 12.0)
                    .offset(x: state.isPlaying ? 0 : 1)
                    .frame(width: 24, height: 22, alignment: .center)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(state.isPlaying ? L10n.tr("暂停 (Space)", "Pause (Space)") : L10n.tr("播放 (Space)", "Play (Space)"))

            Button { state.toggleMute() } label: {
                ShotSymbolIcon(state.isMuted || isGIF ? "speaker.slash" : "speaker.wave.2", baseSize: 12.0)
                    .frame(width: 24, height: 22, alignment: .center)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isGIF)
            .opacity(isGIF ? 0.45 : 1.0)
            .help(
                isGIF
                    ? L10n.tr("GIF 格式不包含声音", "GIF format does not include audio")
                    : L10n.tr("静音 / 取消静音", "Mute / Unmute")
            )

            ShotTrimTimeReadout(state: state)

            Spacer(minLength: 8)

            Text(
                "\(ShotRecordingFormatters.formatDuration(state.trimStart, includeTenths: true)) – \(ShotRecordingFormatters.formatDuration(state.trimEnd, includeTenths: true))"
            )
            .font(.system(size: 11, weight: .regular).monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
    }

    private var exportBar: some View {
        let isExporting = document.isExporting

        return HStack(spacing: 10) {
            ControlCenterForm.segmentedPicker(
                options: ShotRecordingFormat.allCases,
                selection: $state.format,
                label: { $0.displayName }
            )
            .disabled(isExporting)

            if state.format == .gif {
                gifDropdown(
                    title: L10n.tr("帧率", "FPS"),
                    options: ShotGIFFPS.allCases,
                    selection: $state.gifFPS,
                    label: { $0.displayName }
                )
                .disabled(isExporting)
                .opacity(isExporting ? 0.48 : 1.0)

                gifDropdown(
                    title: L10n.tr("尺寸", "Size"),
                    options: ShotGIFScale.allCases,
                    selection: $state.gifScale,
                    label: { $0.displayName }
                )
                .disabled(isExporting)
                .opacity(isExporting ? 0.48 : 1.0)
            }

            Spacer(minLength: 8)

            if isExporting {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(L10n.tr("导出中…", "Exporting…"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
            }

            Button {
                state.performCopy(document: document, controller: controller)
            } label: {
                ShotActionButtonLabel(L10n.tr("复制", "Copy"), symbol: "doc.on.doc")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isExporting)
            .fixedSize(horizontal: true, vertical: false)

            Button {
                state.performSave(document: document, controller: controller)
            } label: {
                ShotActionButtonLabel(L10n.tr("保存", "Save"), symbol: "square.and.arrow.down")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isExporting)
            .fixedSize(horizontal: true, vertical: false)

            Button(L10n.tr("完成", "Done")) {
                state.runExportAction(document: document, controller: controller) { ok in
                    if ok { onClose() }
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isExporting)
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func gifDropdown<Option: Hashable>(
        title: String,
        options: [Option],
        selection: Binding<Option>,
        label: @escaping (Option) -> String
    ) -> some View {
        let current = selection.wrappedValue
        let entries: [FrostMenuEntry] = options.map { option in
            .item(title: label(option), isSelected: option == current) {
                selection.wrappedValue = option
            }
        }
        return FrostDropdown(
            entries: entries,
            chrome: .controlCenter,
            alignment: .leading,
            indicator: .picker,
            accessibilityLabel: title,
            accessibilityValue: label(current)
        ) {
            Text(label(current))
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
    }
}

// MARK: - Isolated 30 Hz Playback Observers

/// Leaf view isolating 30 Hz `state.currentTime` observation so playback ticks redraw only this readout.
private struct ShotTrimTimeReadout: View {
    let state: ShotTrimWindowState

    var body: some View {
        let relativeCurrent = max(0, state.currentTime - state.trimStart)
        Text(
            "\(ShotRecordingFormatters.formatDuration(relativeCurrent, includeTenths: true)) / \(ShotRecordingFormatters.formatDuration(state.selectedDuration, includeTenths: true))"
        )
        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
        .foregroundStyle(.primary)
        .lineLimit(1)
    }
}

/// Leaf view isolating 30 Hz `state.currentTime` observation for the timeline playhead needle.
private struct ShotTrimPlayheadOverlay: View {
    let state: ShotTrimWindowState
    let handleWidth: CGFloat
    let trackWidth: CGFloat
    let height: CGFloat

    var body: some View {
        let safeDuration = max(0.01, state.duration)
        let startFraction = min(max(0, state.trimStart / safeDuration), 1)
        let endFraction = min(max(startFraction, state.trimEnd / safeDuration), 1)
        let playFraction = min(max(startFraction, state.currentTime / safeDuration), endFraction)
        let playX = handleWidth + CGFloat(playFraction) * trackWidth

        VStack(spacing: 0) {
            Circle()
                .fill(Color.white)
                .frame(width: 7, height: 7)
                .shadow(color: Color.black.opacity(0.45), radius: 2, y: 1)
            Rectangle()
                .fill(Color.white)
                .frame(width: 2, height: max(10, height - 10))
                .shadow(color: Color.black.opacity(0.45), radius: 2)
        }
        .offset(x: playX - 3.5)
        .allowsHitTesting(false)
    }
}

// MARK: - Filmstrip Timeline with Draggable Trim Handles & Playhead

private struct ShotTrimTimelineView: View {
    private static let handleWidth: CGFloat = 14

    let state: ShotTrimWindowState

    @GestureState private var handleDragBase: TimeInterval?
    @GestureState private var isScrubbing = false

    var body: some View {
        let duration = max(0.01, state.duration)
        let trimStart = state.trimStart
        let trimEnd = state.trimEnd
        let filmstrip = state.filmstrip

        GeometryReader { proxy in
            let totalWidth = max(proxy.size.width, Self.handleWidth * 2 + 20)
            let trackWidth = max(1, totalWidth - Self.handleWidth * 2)
            let height = proxy.size.height

            let startFraction = min(max(0, trimStart / duration), 1)
            let endFraction = min(max(startFraction, trimEnd / duration), 1)
            let startX = Self.handleWidth + CGFloat(startFraction) * trackWidth
            let endX = Self.handleWidth + CGFloat(endFraction) * trackWidth

            ZStack(alignment: .leading) {
                Group {
                    if filmstrip.isEmpty {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(SoftLiveTheme.insetWell)
                    } else {
                        HStack(spacing: 0) {
                            ForEach(Array(filmstrip.enumerated()), id: \.offset) { _, frameImage in
                                Image(nsImage: frameImage)
                                    .resizable()
                                    .interpolation(.medium)
                                    .aspectRatio(contentMode: .fill)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .clipped()
                            }
                        }
                    }
                }
                .frame(width: trackWidth, height: height - 8)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .offset(x: Self.handleWidth)

                dimmedRegion(width: startX - Self.handleWidth, height: height - 8, isLeading: true, offsetX: Self.handleWidth)
                dimmedRegion(width: (Self.handleWidth + trackWidth) - endX, height: height - 8, isLeading: false, offsetX: endX)

                // Active trim selection top & bottom accent borders.
                VStack(spacing: 0) {
                    Rectangle().fill(SoftLiveTheme.accent).frame(height: 2.5)
                    Spacer(minLength: 0)
                    Rectangle().fill(SoftLiveTheme.accent).frame(height: 2.5)
                }
                .frame(width: max(0, endX - startX), height: height - 4)
                .offset(x: startX)
                .allowsHitTesting(false)

                // Interactive playhead scrub target over the active trim span.
                Color.clear
                    .frame(width: max(1, endX - startX), height: height)
                    .contentShape(Rectangle())
                    .offset(x: startX)
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .named("ShotTrimTimeline"))
                            .updating($isScrubbing) { _, active, _ in active = true }
                            .onChanged { value in
                                let fraction = (value.location.x - Self.handleWidth) / trackWidth
                                state.scrub(to: Double(fraction) * duration)
                            }
                            .onEnded { _ in state.endScrub() }
                    )

                ShotTrimPlayheadOverlay(
                    state: state,
                    handleWidth: Self.handleWidth,
                    trackWidth: trackWidth,
                    height: height
                )

                trimHandle(
                    isLeading: true,
                    height: height - 4,
                    offsetX: startX - Self.handleWidth,
                    currentValue: trimStart,
                    trackWidth: trackWidth,
                    duration: duration,
                    onChanged: state.updateTrimStart
                )

                trimHandle(
                    isLeading: false,
                    height: height - 4,
                    offsetX: endX,
                    currentValue: trimEnd,
                    trackWidth: trackWidth,
                    duration: duration,
                    onChanged: state.updateTrimEnd
                )
            }
            .coordinateSpace(name: "ShotTrimTimeline")
            .frame(width: totalWidth, height: height, alignment: .leading)
        }
        .onChange(of: isScrubbing) { _, active in
            if !active { state.endScrub() }
        }
    }

    private static func capShape(isLeading: Bool) -> UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: isLeading ? 6 : 0,
            bottomLeadingRadius: isLeading ? 6 : 0,
            bottomTrailingRadius: isLeading ? 0 : 6,
            topTrailingRadius: isLeading ? 0 : 6,
            style: .continuous
        )
    }

    @ViewBuilder
    private func dimmedRegion(width: CGFloat, height: CGFloat, isLeading: Bool, offsetX: CGFloat) -> some View {
        if width > 0 {
            Rectangle()
                .fill(Color.black.opacity(0.62))
                .frame(width: width, height: height)
                .clipShape(Self.capShape(isLeading: isLeading))
                .offset(x: offsetX)
        }
    }

    private func trimHandle(
        isLeading: Bool,
        height: CGFloat,
        offsetX: CGFloat,
        currentValue: TimeInterval,
        trackWidth: CGFloat,
        duration: TimeInterval,
        onChanged: @escaping (TimeInterval) -> Void
    ) -> some View {
        ZStack {
            Self.capShape(isLeading: isLeading).fill(SoftLiveTheme.accent)
            Capsule()
                .fill(Color.white.opacity(0.92))
                .frame(width: 2.5, height: 16)
        }
        .frame(width: Self.handleWidth, height: height)
        .contentShape(Rectangle())
        .offset(x: offsetX)
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named("ShotTrimTimeline"))
                .updating($handleDragBase) { _, base, _ in
                    if base == nil { base = currentValue }
                }
                .onChanged { value in
                    let base = handleDragBase ?? currentValue
                    let deltaTime = Double(value.translation.width / trackWidth) * duration
                    onChanged(base + deltaTime)
                }
        )
    }
}

// MARK: - AppKit AVPlayerLayer Wrapper

private struct ShotTrimPlayerLayerView: NSViewRepresentable {
    let player: AVPlayer?
    let fallbackThumbnail: NSImage?

    func makeNSView(context: Context) -> ShotTrimPlayerNSView {
        let view = ShotTrimPlayerNSView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: ShotTrimPlayerNSView, context: Context) {
        view.update(player: player, fallbackThumbnail: fallbackThumbnail)
    }

    static func dismantleNSView(_ nsView: ShotTrimPlayerNSView, coordinator: ()) {
        nsView.detachPlayer()
    }
}

private final class ShotTrimPlayerNSView: NSView {
    private let playerLayer = AVPlayerLayer()
    private var fallbackThumbnail: NSImage?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.07, green: 0.08, blue: 0.11, alpha: 1.0).cgColor
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = nil
        layer?.addSublayer(playerLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }

    func update(player: AVPlayer?, fallbackThumbnail: NSImage?) {
        if playerLayer.player !== player { playerLayer.player = player }
        playerLayer.isHidden = (player == nil)
        if self.fallbackThumbnail !== fallbackThumbnail {
            self.fallbackThumbnail = fallbackThumbnail
            needsDisplay = true
        }
    }

    func detachPlayer() {
        playerLayer.player = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(srgbRed: 0.07, green: 0.08, blue: 0.11, alpha: 1.0).setFill()
        bounds.fill()
        guard let fallbackThumbnail else { return }
        let target = ShotCoordinateMath.aspectFitRect(size: fallbackThumbnail.size, in: bounds)
        NSGraphicsContext.current?.imageInterpolation = .high
        fallbackThumbnail.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1.0)
    }
}
