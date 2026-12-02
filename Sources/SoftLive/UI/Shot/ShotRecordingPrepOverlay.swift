import AppKit
import AVFoundation
import CoreGraphics
import Observation
import SwiftUI

/// Manages full-screen frozen recording preparation windows across all connected displays.
final class ShotRecordingPrepSession {
    private weak var controller: ShotController?
    private var windows: [ShotFrozenDisplayPanel<ShotRecordingPrepCanvasView>] = []
    private var isActive = true
    private var isSuspendedForPermissionPrompt = false

    init(
        snapshots: [ShotDisplaySnapshot],
        controller: ShotController
    ) {
        self.controller = controller

        let initialOptions = controller.activeRecordingOptions
        let hasLastTarget = controller.lastRecordingTarget != nil
        let mouse = NSEvent.mouseLocation
        var primaryWindow: ShotFrozenDisplayPanel<ShotRecordingPrepCanvasView>?

        for snapshot in snapshots {
            let canvasView = ShotRecordingPrepCanvasView(
                snapshot: snapshot,
                initialOptions: initialOptions,
                hasLastTarget: hasLastTarget,
                hasAccessibilityPermission: controller.hasAccessibilityPermission
            )
            let window = ShotFrozenDisplayPanel(snapshot: snapshot, canvasView: canvasView) { [weak canvasView] event in
                canvasView?.handleSpaceKey(pressed: event.type == .keyDown) == true
            }
            window.canvasView.onCancel = { [weak self] in
                self?.controller?.cancelRecordingPreparation()
            }
            window.canvasView.onBeginRecording = { [weak self] target, options in
                self?.controller?.beginRecording(target: target, options: options)
            }
            window.canvasView.onOptionsChanged = { [weak self, weak window] options in
                guard let self else { return }
                self.controller?.rememberRecordingOptions(options)
                for other in self.windows where other !== window {
                    other.canvasView.syncOptions(options)
                }
            }
            window.canvasView.onRequestMicrophonePermission = { [weak self, weak window] in
                guard let self else { return false }
                return await self.requestMicrophonePermission(from: window)
            }
            window.canvasView.onRequestAccessibilityPermission = { [weak self] in
                guard let self, let controller = self.controller else { return false }
                controller.refreshAccessibilityStatus()
                if controller.hasAccessibilityPermission {
                    self.propagateAccessibilityPermission(true)
                    return true
                }
                // Dismiss `.screenSaver` backdrops before launching the Accessibility prompt & System Settings.
                controller.cancelRecordingPreparation()
                return controller.requestAccessibilityPermission()
            }
            window.canvasView.onSelectLastTarget = { [weak self] in
                self?.applyLastRecordingTarget()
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
        isSuspendedForPermissionPrompt = false
        for window in windows {
            window.canvasView.tearDown()
            window.orderOut(nil)
            window.contentView = nil
        }
        windows.removeAll()
        NSCursor.arrow.set()
    }

    private func requestMicrophonePermission(
        from activeWindow: ShotFrozenDisplayPanel<ShotRecordingPrepCanvasView>?
    ) async -> Bool {
        guard isActive, !isSuspendedForPermissionPrompt, let controller else { return false }
        if controller.checkMicrophonePermission() {
            return true
        }

        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            // Temporarily hide opaque `.screenSaver` backdrops so macOS's TCC Microphone alert appears in front.
            suspendWindowsForPermissionPrompt()
            let granted = await controller.requestMicrophonePermission(openSettingsIfDenied: false)
            guard isActive else { return false }
            restoreWindowsAfterPermissionPrompt(focusing: activeWindow)
            if !granted {
                Self.showMicrophonePermissionToast(on: controller)
            }
            return granted
        }

        // Denied/restricted opens System Settings — dismiss prep first so the user is never trapped behind backdrops.
        controller.cancelRecordingPreparation()
        _ = await controller.requestMicrophonePermission(openSettingsIfDenied: true)
        Self.showMicrophonePermissionToast(on: controller)
        return false
    }

    private func suspendWindowsForPermissionPrompt() {
        isSuspendedForPermissionPrompt = true
        for window in windows {
            window.orderOut(nil)
        }
        NSCursor.arrow.set()
    }

    private func restoreWindowsAfterPermissionPrompt(
        focusing preferredWindow: ShotFrozenDisplayPanel<ShotRecordingPrepCanvasView>?
    ) {
        isSuspendedForPermissionPrompt = false
        guard isActive else { return }
        NSApp.activate()
        for window in windows {
            window.orderFrontRegardless()
        }
        if let target = preferredWindow ?? windows.first {
            target.makeKeyAndOrderFront(nil)
            target.makeFirstResponder(target.canvasView)
            target.canvasView.refreshCursor()
        }
    }

    private func propagateAccessibilityPermission(_ granted: Bool) {
        for window in windows {
            window.canvasView.syncAccessibilityPermission(granted)
        }
    }

    private static func showMicrophonePermissionToast(on controller: ShotController) {
        controller.showToast(
            ShotToastMessage(
                symbolName: "mic.slash",
                title: L10n.tr("需要「麦克风」权限", "Microphone Permission Needed"),
                subtitle: L10n.tr("请在系统设置授权后重试", "Enable SoftLive in Privacy & Security, then retry")
            )
        )
    }

    private func applyLastRecordingTarget() {
        guard let target = controller?.lastRecordingTarget else { return }
        guard let destination = windows.first(where: { $0.canvasView.snapshot.displayID == target.displayID })
            ?? windows.first
        else { return }

        for other in windows where other !== destination {
            other.canvasView.clearSelectionFromOtherDisplay()
        }
        destination.makeKeyAndOrderFront(nil)
        destination.makeFirstResponder(destination.canvasView)
        destination.canvasView.applyTarget(target)
    }
}

// MARK: - Recording Preparation Dock State & SwiftUI View

@Observable
private final class ShotRecordingPrepDockState {
    var options: ShotRecordingOptions
    var isFullScreenSelected = false
    var hasLastTarget: Bool
    var isOptionsOpen = false
    var hasAccessibilityPermission: Bool
    var subPanelAboveMainRow = false
    var subBarCentered = false

    init(
        options: ShotRecordingOptions,
        hasLastTarget: Bool,
        hasAccessibilityPermission: Bool
    ) {
        self.options = options
        self.hasLastTarget = hasLastTarget
        self.hasAccessibilityPermission = hasAccessibilityPermission
    }

    func applyPlacement(_ placement: ShotInlineToolbarLayout.Placement) {
        if subPanelAboveMainRow != placement.subPanelAboveMainRow {
            subPanelAboveMainRow = placement.subPanelAboveMainRow
        }
        if subBarCentered != placement.mainRowCentered {
            subBarCentered = placement.mainRowCentered
        }
    }
}

/// Translucent dark-frost recording preparation dock anchored rigidly with `ShotInlineToolbarLayout`.
/// Deliberately avoids `.glassEffect` inside the opaque full-screen preparation overlay.
private struct ShotRecordingPrepDockView: View {
    @Bindable var state: ShotRecordingPrepDockState
    let onSelectFullScreen: () -> Void
    let onSelectLastArea: () -> Void
    let onSetFormat: (ShotRecordingFormat) -> Void
    let onToggleSystemAudio: () -> Void
    let onToggleMicrophone: () -> Void
    let onToggleOptions: () -> Void
    let onToggleClickHighlight: (Bool) -> Void
    let onToggleKeystrokes: (Bool) -> Void
    let onToggleHideDesktopIcons: (Bool) -> Void
    let onRecord: () -> Void
    let onCancel: () -> Void
    let onMainRowSizeChanged: (CGSize) -> Void
    let onSizeChanged: (CGSize) -> Void

    @State private var hoveredID: String?

    var body: some View {
        ShotAnchoredDockContainer(
            subPanelAboveMainRow: state.subPanelAboveMainRow,
            mainRowCentered: state.subBarCentered,
            onMainRowSizeChanged: onMainRowSizeChanged,
            onTotalSizeChanged: onSizeChanged
        ) {
            mainRow
        } subPanel: {
            if state.isOptionsOpen {
                optionsPopover
            }
        }
    }

    // MARK: - Tier 1: Primary Compact Capsule

    private var mainRow: some View {
        let isGIF = state.options.format == .gif
        let hasActiveOption = state.options.showClickHighlight
            || state.options.showKeystrokes
            || state.options.hideDesktopIcons

        return HStack(spacing: 4) {
            modePill(
                id: "fullscreen",
                symbol: "display",
                title: L10n.tr("全屏", "Full Screen"),
                isActive: state.isFullScreenSelected,
                action: onSelectFullScreen
            )

            if state.hasLastTarget {
                modePill(
                    id: "last",
                    symbol: "arrow.counterclockwise",
                    title: L10n.tr("上次区域", "Last Area"),
                    isActive: false,
                    action: onSelectLastArea
                )
            }

            ShotDarkFrostDivider(horizontalPadding: 2)

            formatToggle

            ShotDarkFrostDivider(horizontalPadding: 2)

            iconToggle(
                id: "sysAudio",
                symbol: state.options.includeSystemAudio ? "speaker.wave.2" : "speaker.slash",
                isActive: state.options.includeSystemAudio && !isGIF,
                isEnabled: !isGIF,
                help: isGIF
                    ? L10n.tr("GIF 格式不包含声音", "GIF format does not include audio")
                    : L10n.tr("录制系统声音", "Record System Audio"),
                action: onToggleSystemAudio
            )

            iconToggle(
                id: "mic",
                symbol: state.options.includeMicrophone ? "mic" : "mic.slash",
                isActive: state.options.includeMicrophone && !isGIF,
                isEnabled: !isGIF,
                help: isGIF
                    ? L10n.tr("GIF 格式不包含声音", "GIF format does not include audio")
                    : L10n.tr("录制麦克风", "Record Microphone"),
                action: onToggleMicrophone
            )

            iconToggle(
                id: "options",
                symbol: "gearshape",
                isActive: state.isOptionsOpen || hasActiveOption,
                isProminent: state.isOptionsOpen,
                isEnabled: true,
                help: L10n.tr("录制选项", "Recording Options"),
                action: onToggleOptions
            )

            ShotDarkFrostDivider(horizontalPadding: 2)

            recordButton

            iconToggle(
                id: "cancel",
                symbol: "xmark",
                isActive: false,
                isEnabled: true,
                help: L10n.tr("取消 (Esc)", "Cancel (Esc)"),
                action: onCancel
            )
        }
        .padding(4)
        .frame(height: 36)
        .shotDarkFrostChrome(in: Capsule(), shadowOpacity: 0.38, shadowRadius: 16, shadowY: 6)
    }

    private var formatToggle: some View {
        HStack(spacing: 2) {
            ForEach(ShotRecordingFormat.allCases) { format in
                let selected = state.options.format == format
                let id = "fmt.\(format.rawValue)"
                let hovered = hoveredID == id && !selected
                Text(format.displayName)
                    .font(.system(size: 11, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Color.white : Color.white.opacity(0.74))
                    .lineLimit(1)
                    .frame(width: 38, height: 24)
                    .background {
                        if selected {
                            Capsule().fill(SoftLiveTheme.accent)
                        } else if hovered {
                            Capsule().fill(Color.white.opacity(0.12))
                        }
                    }
                    .contentShape(Capsule())
                    .shotTrackHover(id, in: $hoveredID)
                    .onTapGesture { onSetFormat(format) }
            }
        }
        .padding(2)
        .background(Color.white.opacity(0.08), in: Capsule())
    }

    private var recordButton: some View {
        let hovered = hoveredID == "record"
        return HStack(spacing: 6) {
            Circle()
                .fill(Color.white)
                .frame(width: 7, height: 7)
            Text(L10n.tr("录制", "Record"))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 11)
        .frame(height: 26)
        .background(
            ShotSharedPalette.recordCrimson.opacity(hovered ? 0.92 : 1.0),
            in: Capsule()
        )
        .contentShape(Capsule())
        .shotTrackHover("record", in: $hoveredID)
        .onTapGesture(perform: onRecord)
        .help(L10n.tr("开始录制 (Return)", "Start Recording (Return)"))
    }

    private func modePill(
        id: String,
        symbol: String,
        title: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let hovered = hoveredID == id
        return HStack(spacing: 5) {
            ShotSymbolIcon(symbol, baseSize: 11.5)
                .frame(width: 14, height: 14, alignment: .center)
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(isActive ? Color.white : Color.white.opacity(0.86))
        .padding(.horizontal, 9)
        .frame(height: 26)
        .background {
            if isActive {
                Capsule().fill(SoftLiveTheme.accent)
            } else if hovered {
                Capsule().fill(Color.white.opacity(0.14))
            } else {
                Capsule().fill(Color.white.opacity(0.08))
            }
        }
        .contentShape(Capsule())
        .shotTrackHover(id, in: $hoveredID)
        .onTapGesture(perform: action)
    }

    private func iconToggle(
        id: String,
        symbol: String,
        isActive: Bool,
        isProminent: Bool = false,
        isEnabled: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        let hovered = hoveredID == id && isEnabled
        return ShotSymbolIcon(symbol, baseSize: 12.5)
            .foregroundStyle(
                !isEnabled
                    ? Color.white.opacity(0.32)
                    : (isActive || isProminent ? Color.white : Color.white.opacity(0.84))
            )
            .frame(width: 26, height: 26)
            .background {
                if isProminent {
                    Circle().fill(SoftLiveTheme.accent)
                } else if isActive {
                    Circle().fill(SoftLiveTheme.accent.opacity(0.45))
                } else if hovered {
                    Circle().fill(Color.white.opacity(0.12))
                }
            }
            .contentShape(Circle())
            .shotTrackHover(id, in: $hoveredID, isEnabled: isEnabled)
            .onTapGesture {
                if isEnabled { action() }
            }
            .help(help)
    }

    // MARK: - Tier 2: Compact Options Popover

    private var optionsPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            optionRow(
                symbol: "cursorarrow.click.2",
                title: L10n.tr("点击波纹", "Click Highlight"),
                isOn: Binding(
                    get: { state.options.showClickHighlight },
                    set: { onToggleClickHighlight($0) }
                )
            )

            optionRow(
                symbol: "keyboard",
                title: L10n.tr("按键提示", "Keystroke HUD"),
                subtitle: (!state.hasAccessibilityPermission && state.options.showKeystrokes)
                    ? L10n.tr("需辅助功能权限", "Needs Accessibility")
                    : nil,
                isOn: Binding(
                    get: { state.options.showKeystrokes },
                    set: { onToggleKeystrokes($0) }
                )
            )

            optionRow(
                symbol: "desktopcomputer",
                title: L10n.tr("隐藏桌面图标", "Hide Desktop Icons"),
                isOn: Binding(
                    get: { state.options.hideDesktopIcons },
                    set: { onToggleHideDesktopIcons($0) }
                )
            )
        }
        .padding(12)
        .frame(width: 244, alignment: .leading)
        .shotDarkFrostChrome(
            in: RoundedRectangle(cornerRadius: 14, style: .continuous),
            shadowOpacity: 0.40,
            shadowRadius: 18,
            shadowY: 6
        )
    }

    private func optionRow(
        symbol: String,
        title: String,
        subtitle: String? = nil,
        isOn: Binding<Bool>
    ) -> some View {
        HStack(spacing: 8) {
            ShotSymbolIcon(symbol, baseSize: 12.0)
                .foregroundStyle(isOn.wrappedValue ? SoftLiveTheme.accent : Color.white.opacity(0.75))
                .frame(width: 16, height: 16, alignment: .center)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 10, weight: .regular))
                        .foregroundStyle(SoftLiveTheme.warning)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

/// Top quick-pick bar displayed while hovering before a recording target is selected.
private struct ShotRecordingPrepTopBarView: View {
    let hasLastTarget: Bool
    let onSelectFullScreen: () -> Void
    let onSelectLastArea: () -> Void
    let onCancel: () -> Void

    @State private var hoveredID: String?

    var body: some View {
        HStack(spacing: 8) {
            Text(L10n.tr("拖拽框选或单击窗口", "Drag area or click window"))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.92))
                .lineLimit(1)

            ShotDarkFrostDivider(height: 14, horizontalPadding: 0)

            topPill(id: "full", symbol: "display", title: L10n.tr("全屏", "Full Screen"), action: onSelectFullScreen)

            if hasLastTarget {
                topPill(id: "last", symbol: "arrow.counterclockwise", title: L10n.tr("上次区域", "Last Area"), action: onSelectLastArea)
            }

            ShotSymbolIcon("xmark", baseSize: 11.5)
                .foregroundStyle(Color.white.opacity(0.84))
                .frame(width: 22, height: 22)
                .background {
                    if hoveredID == "close" {
                        Circle().fill(Color.white.opacity(0.14))
                    }
                }
                .contentShape(Circle())
                .shotTrackHover("close", in: $hoveredID)
                .onTapGesture(perform: onCancel)
                .help(L10n.tr("取消 (Esc)", "Cancel (Esc)"))
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .shotDarkFrostChrome(in: Capsule(), shadowOpacity: 0.36, shadowRadius: 14, shadowY: 5)
        .environment(\.colorScheme, .dark)
    }

    private func topPill(id: String, symbol: String, title: String, action: @escaping () -> Void) -> some View {
        let hovered = hoveredID == id
        return HStack(spacing: 5) {
            ShotSymbolIcon(symbol, baseSize: 11.5)
                .frame(width: 14, height: 14, alignment: .center)
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(Color.white.opacity(0.94))
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(
            hovered ? SoftLiveTheme.accent : Color.white.opacity(0.12),
            in: Capsule()
        )
        .contentShape(Capsule())
        .shotTrackHover(id, in: $hoveredID)
        .onTapGesture(perform: action)
    }
}

// MARK: - Interactive Prep Canvas

private final class ShotRecordingPrepCanvasView: NSView {
    private enum SelectionKind {
        case region
        case window(ShotWindowCandidate)
        case fullDisplay
    }

    private enum Phase {
        case hovering
        case draggingNew(start: CGPoint, current: CGPoint)
        case ready
        case movingSelection(lastPoint: CGPoint, didMove: Bool)
        case resizingSelection(handle: ShotSelectionHandle, anchorRect: CGRect, startPoint: CGPoint, didResize: Bool)
    }

    let snapshot: ShotDisplaySnapshot

    var onCancel: (() -> Void)?
    var onBeginRecording: ((ShotRecordingTarget, ShotRecordingOptions) -> Void)?
    var onOptionsChanged: ((ShotRecordingOptions) -> Void)?
    var onRequestMicrophonePermission: (() async -> Bool)?
    var onRequestAccessibilityPermission: (() -> Bool)?
    var onSelectLastTarget: (() -> Void)?
    var onSelectionStarted: (() -> Void)?

    private var phase: Phase = .hovering
    private var selectionKind: SelectionKind = .region
    private var selectionLocalRect: CGRect?
    private var cursorLocalPoint: CGPoint?
    private var hoveredWindow: ShotWindowCandidate?
    private var spacePressed = false
    private var isTornDown = false
    private var trackingArea: NSTrackingArea?
    private var micPermissionTask: Task<Void, Never>?

    private let dockState: ShotRecordingPrepDockState
    private let dockHost: ShotAnchoredOverlayHost<ShotRecordingPrepDockView>
    private var topBarHost: ShotFirstMouseHostingView<ShotRecordingPrepTopBarView>?

    init(
        snapshot: ShotDisplaySnapshot,
        initialOptions: ShotRecordingOptions,
        hasLastTarget: Bool,
        hasAccessibilityPermission: Bool
    ) {
        self.snapshot = snapshot
        let dockState = ShotRecordingPrepDockState(
            options: initialOptions,
            hasLastTarget: hasLastTarget,
            hasAccessibilityPermission: hasAccessibilityPermission
        )
        self.dockState = dockState
        self.dockHost = ShotAnchoredOverlayHost(fallbackMainRowSize: CGSize(width: 460, height: 36)) { [weak dockState] placement in
            dockState?.applyPlacement(placement)
        }
        super.init(frame: NSRect(origin: .zero, size: snapshot.frame.size))
        wantsLayer = true

        let mouse = NSEvent.mouseLocation
        if snapshot.frame.contains(mouse) {
            cursorLocalPoint = CGPoint(x: mouse.x - snapshot.frame.minX, y: mouse.y - snapshot.frame.minY)
            hoveredWindow = ShotCoordinateMath.hitTestWindow(at: mouse, windows: snapshot.windows)
        }

        mountTopBar()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func tearDown() {
        isTornDown = true
        spacePressed = false
        micPermissionTask?.cancel()
        micPermissionTask = nil
        dockHost.tearDown()
        topBarHost?.removeFromSuperview()
        topBarHost = nil
    }

    func syncOptions(_ options: ShotRecordingOptions) {
        if dockState.options != options {
            dockState.options = options
        }
    }

    func syncAccessibilityPermission(_ granted: Bool) {
        if dockState.hasAccessibilityPermission != granted {
            dockState.hasAccessibilityPermission = granted
        }
    }

    func refreshCursor() {
        updateCursorForCurrentState()
    }

    func clearSelectionFromOtherDisplay() {
        if case .hovering = phase { return }
        resetToHovering()
    }

    func applyTarget(_ target: ShotRecordingTarget) {
        switch target {
        case .display:
            selectFullDisplay()
        case .window(let candidate, _):
            if let fresh = snapshot.windows.first(where: { $0.windowID == candidate.windowID }) {
                selectWindow(fresh)
            } else {
                let local = ShotCoordinateMath.clampedRect(snapshot.screenRectToLocal(candidate.frame), within: bounds)
                if local.width >= 8, local.height >= 8 {
                    selectRegion(local)
                } else {
                    selectFullDisplay()
                }
            }
        case .region(let rect, _):
            let local = ShotCoordinateMath.clampedRect(snapshot.screenRectToLocal(rect), within: bounds)
            if local.width >= 8, local.height >= 8 {
                selectRegion(local)
            } else {
                selectFullDisplay()
            }
        }
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func handleSpaceKey(pressed: Bool) -> Bool {
        spacePressed = pressed
        if case .draggingNew = phase {
            return true
        }
        return false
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

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        cursorLocalPoint = local
        switch phase {
        case .hovering:
            let global = snapshot.localToScreen(local)
            hoveredWindow = ShotCoordinateMath.hitTestWindow(at: global, windows: snapshot.windows)
            if window?.isKeyWindow == false {
                window?.makeKey()
                window?.makeFirstResponder(self)
            }
            updateCursorForCurrentState()
            needsDisplay = true
        case .ready:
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
        if window?.isKeyWindow == false {
            window?.makeKey()
        }
        window?.makeFirstResponder(self)
        let local = convert(event.locationInWindow, from: nil)
        cursorLocalPoint = local

        switch phase {
        case .hovering:
            onSelectionStarted?()
            topBarHost?.isHidden = true
            phase = .draggingNew(start: local, current: local)
            updateCursorForCurrentState()
            needsDisplay = true

        case .ready:
            guard let sel = selectionLocalRect else {
                phase = .draggingNew(start: local, current: local)
                updateCursorForCurrentState()
                needsDisplay = true
                return
            }

            if let handle = hitTestHandle(at: local, in: sel) {
                dockState.isOptionsOpen = false
                phase = .resizingSelection(handle: handle, anchorRect: sel, startPoint: local, didResize: false)
                updateCursorForCurrentState()
                needsDisplay = true
                return
            }

            if sel.contains(local) {
                if dockState.isOptionsOpen {
                    dockState.isOptionsOpen = false
                    dockHost.reposition()
                    return
                }
                if case .fullDisplay = selectionKind {
                    // Dragging inside full-screen mode lets the user carve out a custom region seamlessly.
                    phase = .draggingNew(start: local, current: local)
                    dockHost.hide()
                    selectionKind = .region
                    dockState.isFullScreenSelected = false
                    updateCursorForCurrentState()
                    needsDisplay = true
                } else {
                    phase = .movingSelection(lastPoint: local, didMove: false)
                    updateCursorForCurrentState()
                    needsDisplay = true
                }
                return
            }

            if dockState.isOptionsOpen {
                dockState.isOptionsOpen = false
                dockHost.reposition()
                return
            }

            resetToHovering()
            topBarHost?.isHidden = true
            phase = .draggingNew(start: local, current: local)
            updateCursorForCurrentState()

        default:
            break
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let local = snapshot.clampedLocalPoint(convert(event.locationInWindow, from: nil), in: bounds)
        cursorLocalPoint = local

        switch phase {
        case .draggingNew(var start, let previous):
            if spacePressed {
                start = CGPoint(x: start.x + local.x - previous.x, y: start.y + local.y - previous.y)
            }
            phase = .draggingNew(start: start, current: local)
            selectionKind = .region
            dockState.isFullScreenSelected = false
            selectionLocalRect = ShotCoordinateMath.clampedRect(
                ShotCoordinateMath.normalizedRect(from: start, to: local),
                within: bounds
            )
            needsDisplay = true

        case .movingSelection(let last, let didMove):
            guard var sel = selectionLocalRect else { return }
            let moved = didMove || hypot(local.x - last.x, local.y - last.y) >= 2
            guard moved else { return }
            if !didMove {
                dockHost.hide()
                selectionKind = .region
                dockState.isFullScreenSelected = false
            }
            sel.origin.x = min(max(0, sel.origin.x + local.x - last.x), bounds.width - sel.width)
            sel.origin.y = min(max(0, sel.origin.y + local.y - last.y), bounds.height - sel.height)
            selectionLocalRect = sel
            phase = .movingSelection(lastPoint: local, didMove: true)
            needsDisplay = true

        case .resizingSelection(let handle, let anchor, let start, let didResize):
            let resized = didResize || hypot(local.x - start.x, local.y - start.y) >= 2
            guard resized else { return }
            if !didResize {
                dockHost.hide()
                selectionKind = .region
                dockState.isFullScreenSelected = false
            }
            selectionLocalRect = handle.resizedRect(from: anchor, dx: local.x - start.x, dy: local.y - start.y, minSize: 16, in: bounds)
            phase = .resizingSelection(handle: handle, anchorRect: anchor, startPoint: start, didResize: true)
            needsDisplay = true

        default:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        let local = snapshot.clampedLocalPoint(convert(event.locationInWindow, from: nil), in: bounds)
        cursorLocalPoint = local

        switch phase {
        case .draggingNew(let start, _):
            let dragDist = hypot(local.x - start.x, local.y - start.y)
            if dragDist < 4 {
                if let candidate = hoveredWindow {
                    selectWindow(candidate)
                    return
                }
                resetToHovering()
                return
            }

            let rect = ShotCoordinateMath.clampedRect(
                ShotCoordinateMath.normalizedRect(from: start, to: local),
                within: bounds
            )
            guard rect.width >= 8, rect.height >= 8 else {
                resetToHovering()
                return
            }
            selectRegion(rect)

        case .movingSelection(_, let changed), .resizingSelection(_, _, _, let changed):
            phase = .ready
            if let sel = selectionLocalRect {
                showDock(for: sel, reanchor: changed)
            }
            updateCursorForCurrentState()
            needsDisplay = true

        default:
            break
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        if case .ready = phase {
            if dockState.isOptionsOpen {
                dockState.isOptionsOpen = false
                dockHost.reposition()
                return
            }
            resetToHovering()
        } else {
            onCancel?()
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            if dockState.isOptionsOpen {
                dockState.isOptionsOpen = false
                dockHost.reposition()
                return
            }
            onCancel?()
            return
        }

        if event.keyCode == 36 || event.keyCode == 76 {
            if case .ready = phase {
                commitRecording()
                return
            }
            if case .hovering = phase, let hovered = hoveredWindow {
                selectWindow(hovered)
                return
            }
        }

        if case .ready = phase, let oldSel = selectionLocalRect {
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let delta: CGFloat = mods.contains(.shift) ? 10 : 1
            guard let (dx, dy) = ShotSelectionHandle.arrowDelta(for: event.keyCode, step: delta) else { return }
            let sel = ShotSelectionHandle.nudgedRect(
                oldSel,
                deltaX: dx,
                deltaY: dy,
                resize: mods.contains(.option),
                minSize: 16,
                in: bounds
            )
            guard sel != oldSel else { return }
            selectionKind = .region
            dockState.isFullScreenSelected = false
            selectionLocalRect = sel
            showDock(for: sel, reanchor: true)
            needsDisplay = true
        }
    }

    // MARK: - Selection Transitions

    private func selectRegion(_ rect: CGRect) {
        topBarHost?.isHidden = true
        selectionKind = .region
        dockState.isFullScreenSelected = false
        selectionLocalRect = rect
        phase = .ready
        showDock(for: rect, reanchor: true)
        updateCursorForCurrentState()
        needsDisplay = true
    }

    private func selectWindow(_ candidate: ShotWindowCandidate) {
        let clamped = ShotCoordinateMath.clampedRect(snapshot.screenRectToLocal(candidate.frame), within: bounds)
        guard clamped.width >= 8, clamped.height >= 8 else {
            resetToHovering()
            return
        }
        topBarHost?.isHidden = true
        selectionKind = .window(candidate)
        dockState.isFullScreenSelected = false
        selectionLocalRect = clamped
        phase = .ready
        showDock(for: clamped, reanchor: true)
        updateCursorForCurrentState()
        needsDisplay = true
    }

    private func selectFullDisplay() {
        onSelectionStarted?()
        topBarHost?.isHidden = true
        selectionKind = .fullDisplay
        dockState.isFullScreenSelected = true
        selectionLocalRect = bounds
        phase = .ready
        showDock(for: bounds, reanchor: true)
        updateCursorForCurrentState()
        needsDisplay = true
    }

    private func resetToHovering() {
        spacePressed = false
        selectionLocalRect = nil
        selectionKind = .region
        dockState.isFullScreenSelected = false
        dockState.isOptionsOpen = false
        dockHost.hide(resetAnchor: true)
        topBarHost?.isHidden = false
        phase = .hovering
        updateCursorForCurrentState()
        needsDisplay = true
    }

    private func commitRecording() {
        guard !isTornDown, let sel = selectionLocalRect, sel.width >= 8, sel.height >= 8 else { return }
        let target: ShotRecordingTarget = switch selectionKind {
        case .fullDisplay:
            .display(displayID: snapshot.displayID, frame: snapshot.frame)
        case .window(let candidate):
            .window(candidate: candidate, displayID: snapshot.displayID)
        case .region:
            .region(rect: snapshot.localRectToScreen(sel), displayID: snapshot.displayID)
        }
        onBeginRecording?(target, dockState.options)
    }

    // MARK: - Top Bar & Rigidly Anchored Control Dock

    private func mountTopBar() {
        let view = ShotRecordingPrepTopBarView(
            hasLastTarget: dockState.hasLastTarget,
            onSelectFullScreen: { [weak self] in self?.selectFullDisplay() },
            onSelectLastArea: { [weak self] in self?.onSelectLastTarget?() },
            onCancel: { [weak self] in self?.onCancel?() }
        )
        let host = ShotFirstMouseHostingView(rootView: view, sizingOptions: [.intrinsicContentSize])
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.layer?.masksToBounds = false
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        host.frame = NSRect(
            x: round(bounds.midX - size.width / 2),
            y: round(bounds.height - size.height - 26),
            width: ceil(size.width),
            height: ceil(size.height)
        )
        addSubview(host)
        topBarHost = host
    }

    private func showDock(for selection: CGRect, reanchor: Bool) {
        dockHost.show(in: self, for: selection, hasSubPanel: dockState.isOptionsOpen, reanchor: reanchor) { onMainRowSizeChanged, onTotalSizeChanged in
            ShotRecordingPrepDockView(
                state: dockState,
                onSelectFullScreen: { [weak self] in self?.selectFullDisplay() },
                onSelectLastArea: { [weak self] in self?.onSelectLastTarget?() },
                onSetFormat: { [weak self] format in
                    guard let self else { return }
                    self.dockState.options.format = format
                    self.onOptionsChanged?(self.dockState.options)
                },
                onToggleSystemAudio: { [weak self] in
                    guard let self else { return }
                    self.dockState.options.includeSystemAudio.toggle()
                    self.onOptionsChanged?(self.dockState.options)
                },
                onToggleMicrophone: { [weak self] in
                    self?.handleMicrophoneToggle()
                },
                onToggleOptions: { [weak self] in
                    guard let self else { return }
                    self.dockState.isOptionsOpen.toggle()
                    self.dockHost.reposition()
                },
                onToggleClickHighlight: { [weak self] enabled in
                    guard let self else { return }
                    self.dockState.options.showClickHighlight = enabled
                    self.onOptionsChanged?(self.dockState.options)
                },
                onToggleKeystrokes: { [weak self] enabled in
                    guard let self else { return }
                    self.dockState.options.showKeystrokes = enabled
                    self.onOptionsChanged?(self.dockState.options)
                    if enabled, let check = self.onRequestAccessibilityPermission {
                        let granted = check()
                        guard !self.isTornDown else { return }
                        self.dockState.hasAccessibilityPermission = granted
                    }
                },
                onToggleHideDesktopIcons: { [weak self] enabled in
                    guard let self else { return }
                    self.dockState.options.hideDesktopIcons = enabled
                    self.onOptionsChanged?(self.dockState.options)
                },
                onRecord: { [weak self] in self?.commitRecording() },
                onCancel: { [weak self] in self?.onCancel?() },
                onMainRowSizeChanged: onMainRowSizeChanged,
                onSizeChanged: onTotalSizeChanged
            )
        }
    }

    private func handleMicrophoneToggle() {
        if dockState.options.includeMicrophone {
            dockState.options.includeMicrophone = false
            onOptionsChanged?(dockState.options)
            return
        }
        micPermissionTask?.cancel()
        micPermissionTask = Task { [weak self] in
            guard let self, let request = self.onRequestMicrophonePermission else { return }
            let granted = await request()
            guard !Task.isCancelled, !self.isTornDown else { return }
            self.dockState.options.includeMicrophone = granted
            self.onOptionsChanged?(self.dockState.options)
            self.micPermissionTask = nil
        }
    }

    // MARK: - Cursor & Rendering

    private func updateCursorForCurrentState() {
        guard !isTornDown else { return }
        switch phase {
        case .hovering, .draggingNew:
            if let local = cursorLocalPoint, topBarHost?.isHidden == false, topBarHost?.frame.contains(local) == true {
                NSCursor.arrow.set()
            } else {
                NSCursor.crosshair.set()
            }
        case .movingSelection:
            NSCursor.closedHand.set()
        case .resizingSelection(let handle, _, _, _):
            handle.cursor.set()
        case .ready:
            guard let local = cursorLocalPoint else {
                NSCursor.arrow.set()
                return
            }
            if dockHost.contains(local) {
                NSCursor.arrow.set()
                return
            }
            if let sel = selectionLocalRect, let handle = hitTestHandle(at: local, in: sel) {
                handle.cursor.set()
                return
            }
            if let sel = selectionLocalRect, sel.contains(local) {
                if case .fullDisplay = selectionKind {
                    NSCursor.crosshair.set()
                } else {
                    NSCursor.openHand.set()
                }
                return
            }
            NSCursor.arrow.set()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let activeCutout: CGRect?
        let isRoundedWindow: Bool
        let isHoverHighlight: Bool
        if let sel = selectionLocalRect, sel.width >= 2, sel.height >= 2 {
            activeCutout = sel
            if case .window = selectionKind {
                isRoundedWindow = true
            } else {
                isRoundedWindow = false
            }
            isHoverHighlight = false
        } else if case .hovering = phase, let hovered = hoveredWindow {
            activeCutout = ShotCoordinateMath.clampedRect(snapshot.screenRectToLocal(hovered.frame), within: bounds)
            isRoundedWindow = true
            isHoverHighlight = true
        } else {
            activeCutout = nil
            isRoundedWindow = false
            isHoverHighlight = false
        }

        // Dimmed scrim outside the selected target.
        ShotOverlayDrawing.drawDimmedScrim(
            in: bounds,
            cutout: activeCutout,
            cornerRadius: isRoundedWindow ? ShotOverlayDrawing.windowCornerRadius : 0,
            alpha: isHoverHighlight ? 0.24 : 0.36,
            context: ctx
        )

        if let sel = selectionLocalRect, sel.width >= 2, sel.height >= 2 {
            drawSelectionChrome(sel, in: ctx)
        } else if isHoverHighlight, let cutout = activeCutout, let hovered = hoveredWindow {
            ShotOverlayDrawing.drawWindowHighlight(cutout, label: hovered.displayLabel, in: bounds, context: ctx)
        }
    }

    private func drawSelectionChrome(_ rect: CGRect, in ctx: CGContext) {
        ctx.saveGState()
        switch selectionKind {
        case .window:
            let r = min(ShotOverlayDrawing.windowCornerRadius, min(rect.width, rect.height) / 2)
            let rounded = CGPath(roundedRect: rect.insetBy(dx: 1, dy: 1), cornerWidth: r, cornerHeight: r, transform: nil)
            ctx.addPath(rounded)
            ctx.setStrokeColor(ShotSharedPalette.recordCrimsonNSColor.cgColor)
            ctx.setLineWidth(2.0)
            ctx.strokePath()
        case .fullDisplay:
            ctx.setStrokeColor(ShotSharedPalette.recordCrimsonNSColor.withAlphaComponent(0.92).cgColor)
            ctx.setLineWidth(3.0)
            ctx.stroke(rect.insetBy(dx: 1.5, dy: 1.5))
        case .region:
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.94))
            ctx.setLineWidth(1.5)
            ctx.stroke(rect.insetBy(dx: 0.5, dy: 0.5))

            ctx.setStrokeColor(ShotSharedPalette.recordCrimsonNSColor.withAlphaComponent(0.95).cgColor)
            ctx.setLineWidth(1.25)
            ctx.setLineDash(phase: 0, lengths: [5, 4])
            ctx.stroke(rect.insetBy(dx: 0.5, dy: 0.5))
        }
        ctx.restoreGState()

        if case .ready = phase {
            let showHandles: Bool = switch selectionKind {
            case .fullDisplay: false
            case .region, .window: true
            }
            if showHandles {
                ShotSelectionHandle.drawHandles(around: rect, in: ctx, strokeColor: ShotSharedPalette.recordCrimsonNSColor.cgColor)
            }
        }

        let sizePart = "\(Int(rect.width.rounded())) × \(Int(rect.height.rounded()))"
        let pillText: String = switch selectionKind {
        case .fullDisplay:
            "\(L10n.tr("全屏", "Full Screen"))  ·  \(sizePart)"
        case .window(let candidate):
            "\(candidate.displayLabel)  ·  \(sizePart)"
        case .region:
            sizePart
        }
        let pillY = rect.maxY + 8 <= bounds.height - 30 ? rect.maxY + 8 : max(10, rect.maxY - 30)
        ShotOverlayDrawing.drawInfoPill(pillText, anchor: CGPoint(x: max(10, rect.minX), y: pillY), in: bounds, context: ctx)
    }

    private func hitTestHandle(at point: CGPoint, in rect: CGRect) -> ShotSelectionHandle? {
        if case .fullDisplay = selectionKind { return nil }
        return ShotSelectionHandle.hitTest(at: point, in: rect)
    }
}
