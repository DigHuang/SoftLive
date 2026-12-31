import AppKit
import CoreGraphics
import QuartzCore
import SwiftUI

/// Liquid Glass status-bar Popover displaying live zero-copy thumbnail cards for every online virtual display.
/// Clicking a card pops out (or focuses) that virtual display's independent 60 fps desktop preview window.
struct VirtualDisplayPopoverView: View {
    private static let cardWidth: CGFloat = 356
    private static let innerPadding: CGFloat = 14
    /// Room around the card for the Liquid Glass rim and native shadow (matches `MonitorPopoverView`).
    static let margin: CGFloat = 14
    private static let maxCardHeight: CGFloat = 560
    private static let maxScrollListHeight: CGFloat = 468
    static let panelSize = NSSize(
        width: cardWidth + 2 * margin,
        height: maxCardHeight + 2 * margin
    )

    let monitor: VirtualDisplayMonitor
    var onPopOut: ((CGDirectDisplayID) -> Void)?
    var onOpenSettings: (() -> Void)?
    var onActiveHeightChange: ((CGFloat) -> Void)?

    @State private var isGearHovered = false
    @State private var isHideAllHovered = false

    private var previewWidth: CGFloat {
        Self.cardWidth - 2 * Self.innerPadding
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerBar
            SoftLiveTheme.hairlineDivider()
            cardsSection
        }
        .padding(Self.innerPadding)
        .frame(width: Self.cardWidth)
        .background {
            Color.clear
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { cardHeight in
            onActiveHeightChange?(cardHeight + 2 * Self.margin)
        }
        .padding(Self.margin)
        .frame(width: Self.panelSize.width, height: Self.panelSize.height, alignment: .top)
        .onChange(of: monitor.isPopoverOpen) { _, open in
            if !open {
                isGearHovered = false
                isHideAllHovered = false
            }
        }
        .focusEffectDisabled()
    }

    // MARK: - Header

    private var headerBar: some View {
        let count = monitor.virtualDisplays.count
        return HStack(spacing: 7) {
            Text(L10n.tr("虚拟屏", "Virtual Display"))
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Text(L10n.tr("\(count) 在线", "\(count) Online"))
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6.5)
                .padding(.vertical, 2)
                .background(SoftLiveTheme.insetWell, in: Capsule())
                .lineLimit(1)
                .fixedSize()

            Spacer(minLength: 4)

            if monitor.hasOpenPreviews {
                Text(L10n.tr("全部隐藏", "Hide All"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(isHideAllHovered ? .primary : .secondary)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(
                        isHideAllHovered ? SoftLiveTheme.controlHover : SoftLiveTheme.insetWell,
                        in: Capsule()
                    )
                    .contentShape(Capsule())
                    .onHover { hovering in
                        if isHideAllHovered != hovering { isHideAllHovered = hovering }
                    }
                    .onTapGesture {
                        monitor.closeAllPreviews()
                    }
            }

            if let onOpenSettings {
                Image(systemName: "gearshape")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isGearHovered ? .primary : .secondary)
                    .frame(width: 22, height: 22)
                    .background(
                        isGearHovered ? SoftLiveTheme.insetWell : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        if isGearHovered != hovering { isGearHovered = hovering }
                    }
                    .help(L10n.tr("打开虚拟屏配置中心", "Open Virtual Display Settings"))
                    .onTapGesture(perform: onOpenSettings)
            }
        }
    }

    // MARK: - Live Thumbnail Cards

    @ViewBuilder
    private var cardsSection: some View {
        let displays = monitor.virtualDisplays
        if displays.isEmpty {
            HStack(spacing: 10) {
                Image(systemName: "display")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
                Text(L10n.tr("当前暂无在线虚拟屏", "No Online Virtual Displays"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 12)
        } else if displays.count <= 2 {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(displays) { display in
                    popoverCard(for: display)
                }
            }
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(displays) { display in
                        popoverCard(for: display)
                    }
                }
            }
            .frame(maxHeight: Self.maxScrollListHeight)
        }
    }

    private func popoverCard(for display: VirtualDisplayInfo) -> some View {
        VirtualDisplayPopoverCard(
            display: display,
            monitor: monitor,
            cardWidth: previewWidth,
            onPopOut: {
                onPopOut?(display.id)
            }
        )
    }
}

private struct VirtualDisplayPopoverCard: View {
    let display: VirtualDisplayInfo
    let monitor: VirtualDisplayMonitor
    let cardWidth: CGFloat
    let onPopOut: () -> Void

    @State private var isCardHovered = false
    @State private var isHideHovered = false
    @State private var isGrantHovered = false

    private var session: VirtualDisplayWindowSession? {
        monitor.windowSession(for: display.id)
    }

    private var isOpenOnDesktop: Bool {
        session != nil
    }

    private var isPaused: Bool {
        session?.isUserPaused == true || session?.streamState.isPaused == true
    }

    private var streamState: VirtualDisplayStreamState {
        monitor.streamState(for: display.id)
    }

    private var previewHeight: CGFloat {
        let clampedAspect = min(max(display.aspectRatio, 1.25), 2.2)
        return round(cardWidth / clampedAspect)
    }

    private var statusDotColor: Color {
        if isOpenOnDesktop {
            return isPaused ? SoftLiveTheme.warning : .green
        }
        return Color.secondary.opacity(0.45)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)

        VStack(spacing: 0) {
            previewCanvas
                .frame(width: cardWidth, height: previewHeight)
                .contentShape(Rectangle())
                .onTapGesture {
                    if monitor.hasScreenCapturePermission {
                        onPopOut()
                    }
                }

            SoftLiveTheme.hairlineDivider()

            infoBar
        }
        .background(SoftLiveTheme.insetWell, in: shape)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(
                isCardHovered ? SoftLiveTheme.accent.opacity(0.65) : SoftLiveTheme.hairline,
                lineWidth: isCardHovered ? 1.0 : 0.5
            )
        }
        .onHover { hovering in
            if isCardHovered != hovering { isCardHovered = hovering }
        }
    }

    @ViewBuilder
    private var previewCanvas: some View {
        ZStack {
            VirtualDisplayThumbnailSurfaceView(
                monitor: monitor,
                displayID: display.id,
                isActive: monitor.isPopoverOpen && monitor.hasScreenCapturePermission
            )

            if !monitor.hasScreenCapturePermission {
                permissionOverlay
            } else if isPaused {
                VStack {
                    HStack {
                        HStack(spacing: 4) {
                            Image(systemName: "pause.fill")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(SoftLiveTheme.warning)
                            Text(L10n.tr("已定格", "Frozen"))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color.white.opacity(0.92))
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(ShotSharedPalette.darkFrostPillSurface, in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(ShotSharedPalette.darkFrostBorder, lineWidth: 0.5)
                        }
                        Spacer()
                    }
                    Spacer()
                }
                .padding(8)
            } else if streamState == .starting && monitor.latestFrame(for: display.id) == nil {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                    Text(L10n.tr("正在连接…", "Connecting…"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.86))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(ShotSharedPalette.darkFrostPillSurface, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(ShotSharedPalette.darkFrostBorder, lineWidth: 0.5)
                }
            }

            if isCardHovered && monitor.hasScreenCapturePermission {
                HStack(spacing: 5) {
                    Image(systemName: isOpenOnDesktop ? "macwindow.on.rectangle" : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 10, weight: .semibold))
                    Text(
                        isOpenOnDesktop
                            ? L10n.tr("前置桌面预览窗", "Focus Preview Window")
                            : L10n.tr("弹出桌面预览窗", "Pop Out to Desktop")
                    )
                    .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(Color.white.opacity(0.96))
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(ShotSharedPalette.darkFrostPillSurface, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(ShotSharedPalette.darkFrostBorder, lineWidth: 0.5)
                }
                .allowsHitTesting(false)
            }
        }
    }

    private var permissionOverlay: some View {
        VStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SoftLiveTheme.warning)
                Text(L10n.tr("需要「屏幕录制」权限", "Screen Recording Permission Needed"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.94))
                    .lineLimit(1)
            }

            Text(L10n.tr("授权屏幕录制", "Grant Screen Recording"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .frame(height: 24)
                .background(
                    SoftLiveTheme.accent.opacity(isGrantHovered ? 0.85 : 1.0),
                    in: Capsule()
                )
                .contentShape(Capsule())
                .onHover { hovering in
                    if isGrantHovered != hovering { isGrantHovered = hovering }
                }
                .onTapGesture {
                    monitor.requestScreenCapturePermissionAndRefresh()
                }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(ShotSharedPalette.darkFrostPillSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(ShotSharedPalette.darkFrostBorder, lineWidth: 0.5)
        }
    }

    private var infoBar: some View {
        HStack(spacing: 7) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 6.5, height: 6.5)

                Text(display.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(display.resolutionLabel)
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if monitor.hasScreenCapturePermission {
                    onPopOut()
                } else {
                    monitor.requestScreenCapturePermissionAndRefresh()
                }
            }

            Spacer(minLength: 4)

            if isOpenOnDesktop {
                Text(isPaused ? L10n.tr("已暂停", "Paused") : L10n.tr("桌面预览中", "On Desktop"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isPaused ? SoftLiveTheme.warning : SoftLiveTheme.accent)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2)
                    .background(
                        (isPaused ? SoftLiveTheme.warning : SoftLiveTheme.accent).opacity(0.14),
                        in: Capsule()
                    )
                    .lineLimit(1)
                    .fixedSize()

                Text(L10n.tr("收起", "Hide"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isHideHovered ? .primary : .secondary)
                    .padding(.horizontal, 7)
                    .frame(height: 20)
                    .background(
                        Color.primary.opacity(isHideHovered ? 0.14 : 0.08),
                        in: Capsule()
                    )
                    .contentShape(Capsule())
                    .onHover { hovering in
                        if isHideHovered != hovering { isHideHovered = hovering }
                    }
                    .onTapGesture {
                        monitor.closePreview(for: display.id)
                    }
            } else {
                HStack(spacing: 3) {
                    Text(L10n.tr("点击弹出", "Pop Out"))
                        .font(.system(size: 10.5, weight: .medium))
                    Image(systemName: "arrow.up.forward.square")
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
                .onTapGesture {
                    if monitor.hasScreenCapturePermission {
                        onPopOut()
                    } else {
                        monitor.requestScreenCapturePermissionAndRefresh()
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
    }
}

/// Zero-copy `CALayer` thumbnail surface sharing `IOSurface` frames directly from `VirtualDisplayMonitor`.
private struct VirtualDisplayThumbnailSurfaceView: NSViewRepresentable {
    let monitor: VirtualDisplayMonitor
    let displayID: CGDirectDisplayID
    let isActive: Bool

    func makeNSView(context: Context) -> ThumbnailLayerNSView {
        let view = ThumbnailLayerNSView()
        view.attach(monitor: monitor, displayID: displayID, isActive: isActive)
        return view
    }

    func updateNSView(_ nsView: ThumbnailLayerNSView, context: Context) {
        nsView.attach(monitor: monitor, displayID: displayID, isActive: isActive)
    }

    static func dismantleNSView(_ nsView: ThumbnailLayerNSView, coordinator: ()) {
        nsView.detach()
    }
}

private final class ThumbnailLayerNSView: NSView {
    private let videoLayer = CALayer()
    private let sinkID = UUID()
    private weak var registeredMonitor: VirtualDisplayMonitor?
    private var registeredDisplayID: CGDirectDisplayID?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.06, green: 0.07, blue: 0.09, alpha: 1.0).cgColor

        videoLayer.contentsGravity = .resizeAspect
        videoLayer.minificationFilter = .trilinear
        videoLayer.magnificationFilter = .linear
        videoLayer.isOpaque = true
        videoLayer.backgroundColor = NSColor(srgbRed: 0.06, green: 0.07, blue: 0.09, alpha: 1.0).cgColor
        layer?.addSublayer(videoLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    isolated deinit {
        detach()
    }

    override func layout() {
        super.layout()
        CALayer.shotWithoutAnimation {
            videoLayer.frame = bounds
        }
    }

    func attach(monitor: VirtualDisplayMonitor, displayID: CGDirectDisplayID, isActive: Bool) {
        guard isActive else {
            detach()
            return
        }
        if registeredMonitor === monitor && registeredDisplayID == displayID {
            if videoLayer.contents == nil, let cached = monitor.latestFrame(for: displayID) {
                applyFrame(cached)
            }
            return
        }
        detach()
        registeredMonitor = monitor
        registeredDisplayID = displayID
        monitor.registerFrameSink(
            for: displayID,
            id: sinkID,
            onFrame: { [weak self] frame in
                self?.applyFrame(frame)
            },
            onClear: { [weak self] in
                self?.clearFrame()
            }
        )
    }

    func detach() {
        if let registeredMonitor, let registeredDisplayID {
            registeredMonitor.unregisterFrameSink(for: registeredDisplayID, id: sinkID)
        }
        registeredMonitor = nil
        registeredDisplayID = nil
        clearFrame()
    }

    private func applyFrame(_ frame: VirtualDisplayFrame) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.contents = frame.contents
        CATransaction.commit()
    }

    private func clearFrame() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.contents = nil
        CATransaction.commit()
    }
}
