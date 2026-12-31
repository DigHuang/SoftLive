import CoreGraphics
import Foundation

/// Metadata describing an online software virtual display detected via native macOS APIs.
nonisolated struct VirtualDisplayInfo: Identifiable, Equatable, Sendable {
    let id: CGDirectDisplayID
    let name: String
    let pixelWidth: Int
    let pixelHeight: Int
    let logicalWidth: CGFloat
    let logicalHeight: CGFloat
    let scaleFactor: CGFloat
    let refreshRate: Double
    /// Global AppKit screen frame (bottom-left origin of primary display) used for cursor-in-display detection.
    let frame: CGRect

    init(
        id: CGDirectDisplayID,
        name: String,
        pixelWidth: Int,
        pixelHeight: Int,
        logicalWidth: CGFloat,
        logicalHeight: CGFloat,
        scaleFactor: CGFloat,
        refreshRate: Double,
        frame: CGRect = .zero
    ) {
        self.id = id
        self.name = name
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.logicalWidth = logicalWidth
        self.logicalHeight = logicalHeight
        self.scaleFactor = scaleFactor
        self.refreshRate = refreshRate
        self.frame = frame
    }

    var pixelSize: CGSize {
        CGSize(width: max(1, pixelWidth), height: max(1, pixelHeight))
    }

    var aspectRatio: CGFloat {
        CGFloat(max(1, pixelWidth)) / CGFloat(max(1, pixelHeight))
    }

    var resolutionLabel: String {
        "\(pixelWidth)×\(pixelHeight)"
    }

    /// Stable persistence key for remembering per-display window position and size.
    var storageKey: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "display-\(id)" : trimmed
    }
}

/// Pure snapshot of native CoreGraphics and CoreDisplay attributes used to classify whether
/// a connected display is a software virtual display (e.g. `CGVirtualDisplay`) vs physical hardware.
nonisolated struct VirtualDisplayProbeMetadata: Equatable, Sendable {
    let displayID: CGDirectDisplayID
    let isBuiltin: Bool
    let isOnline: Bool
    let isMirrorSlave: Bool
    let isVirtualDeviceFlag: Bool?
    let isAirPlayFlag: Bool?
    let isDFRFlag: Bool?
    let caDeviceName: String?
    let ioDisplayLocation: String?
    let hasIOGFlags: Bool
    let vendorNumber: UInt32
    let modelNumber: UInt32
    let modeIOFlags: UInt32

    init(
        displayID: CGDirectDisplayID,
        isBuiltin: Bool,
        isOnline: Bool,
        isMirrorSlave: Bool = false,
        isVirtualDeviceFlag: Bool? = nil,
        isAirPlayFlag: Bool? = nil,
        isDFRFlag: Bool? = nil,
        caDeviceName: String? = nil,
        ioDisplayLocation: String? = nil,
        hasIOGFlags: Bool = false,
        vendorNumber: UInt32 = 0,
        modelNumber: UInt32 = 0,
        modeIOFlags: UInt32 = 0
    ) {
        self.displayID = displayID
        self.isBuiltin = isBuiltin
        self.isOnline = isOnline
        self.isMirrorSlave = isMirrorSlave
        self.isVirtualDeviceFlag = isVirtualDeviceFlag
        self.isAirPlayFlag = isAirPlayFlag
        self.isDFRFlag = isDFRFlag
        self.caDeviceName = caDeviceName
        self.ioDisplayLocation = ioDisplayLocation
        self.hasIOGFlags = hasIOGFlags
        self.vendorNumber = vendorNumber
        self.modelNumber = modelNumber
        self.modeIOFlags = modeIOFlags
    }
}

/// Pure classifier separating macOS software virtual displays from built-in panels,
/// physical external monitors, AirPlay/Sidecar displays, and Touch Bar DFR surfaces.
nonisolated enum VirtualDisplayClassifier {
    /// Mode flag bit 25 (`0x0200_0000`) observed on macOS virtual display modes when CoreDisplay info is absent.
    static let virtualModeIOFlagBit: UInt32 = 0x0200_0000

    static func isSoftwareVirtualDisplay(_ meta: VirtualDisplayProbeMetadata) -> Bool {
        guard meta.isOnline,
              !meta.isBuiltin,
              !meta.isMirrorSlave,
              meta.isAirPlayFlag != true,
              meta.isDFRFlag != true
        else {
            return false
        }

        // Authoritative macOS CoreDisplay signal (`kCGDisplayIsVirtualDevice`).
        if let isVirtualDevice = meta.isVirtualDeviceFlag {
            if isVirtualDevice {
                return true
            }
            // Reject physical monitors unless a virtual framebuffer device lacks an IOService hardware path.
            return meta.ioDisplayLocation == nil && isVirtualCADeviceName(meta.caDeviceName)
        }

        // Fallback when CoreDisplay_DisplayCreateInfoDictionary is unavailable:
        // physical monitors carry an IODisplayLocation hardware service path.
        if meta.ioDisplayLocation != nil {
            return false
        }
        if isVirtualCADeviceName(meta.caDeviceName) {
            return true
        }
        return !meta.hasIOGFlags && (meta.modeIOFlags & virtualModeIOFlagBit) != 0
    }

    private static func isVirtualCADeviceName(_ name: String?) -> Bool {
        guard let name else { return false }
        return name.lowercased().hasPrefix("virtual")
    }

    /// Resolves a human-readable product name from a CoreDisplay `DisplayProductName` dictionary.
    static func resolveProductName(
        from localizedNames: [String: String]?,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> String? {
        guard let localizedNames, !localizedNames.isEmpty else { return nil }
        for language in preferredLanguages {
            let normalized = language.replacingOccurrences(of: "-", with: "_")
            if let exact = nonEmpty(localizedNames[normalized]) ?? nonEmpty(localizedNames[language]) {
                return exact
            }
            if let prefix = normalized.split(separator: "_").first {
                let prefixString = String(prefix)
                if let match = localizedNames.first(where: { key, value in
                    key.hasPrefix(prefixString) && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                })?.value {
                    return match.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        if let enUS = nonEmpty(localizedNames["en_US"]) ?? nonEmpty(localizedNames["en"]) {
            return enUS
        }
        return localizedNames
            .sorted { $0.key < $1.key }
            .compactMap { nonEmpty($0.value) }
            .first
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Window sizing presets for floating virtual display preview windows.
enum VirtualDisplayPreviewPreset: String, CaseIterable, Sendable {
    case compact
    case standard
    case pixelExact

    var displayName: String {
        switch self {
        case .compact: L10n.tr("紧凑", "Compact")
        case .standard: L10n.tr("标准", "Standard")
        case .pixelExact: L10n.tr("1:1 物理像素", "1:1 Physical Pixels")
        }
    }
}

/// Capture profile distinguishing full-resolution 60 fps desktop windows from lightweight Popover thumbnails.
nonisolated enum VirtualDisplayStreamProfile: Equatable, Sendable {
    case desktopFull
    case popoverThumbnail

    static let thumbnailMaxWidth = 640

    var fps: Int {
        switch self {
        case .desktopFull: 60
        case .popoverThumbnail: 18
        }
    }

    var queueDepth: Int {
        switch self {
        case .desktopFull: 3
        case .popoverThumbnail: 2
        }
    }

    func captureDimensions(for display: VirtualDisplayInfo) -> (width: Int, height: Int) {
        let nativeW = max(2, display.pixelWidth)
        let nativeH = max(2, display.pixelHeight)
        switch self {
        case .desktopFull:
            return (nativeW, nativeH)
        case .popoverThumbnail:
            let targetW = min(nativeW, Self.thumbnailMaxWidth)
            let scale = Double(targetW) / Double(nativeW)
            let rawH = max(2, Int((Double(nativeH) * scale).rounded()))
            let evenW = max(2, targetW - (targetW % 2))
            let evenH = max(2, rawH - (rawH % 2))
            return (evenW, evenH)
        }
    }
}

/// Lifecycle state of an individual virtual display capture stream.
nonisolated enum VirtualDisplayStreamState: Equatable, Sendable {
    case idle
    case needsPermission
    case starting
    case streaming
    case pausedByUser
    case pausedForOcclusion
    case error(String)

    var isStreaming: Bool {
        self == .streaming
    }

    var isPaused: Bool {
        self == .pausedByUser || self == .pausedForOcclusion
    }
}

/// Independent desktop preview window session state for a single virtual display.
nonisolated struct VirtualDisplayWindowSession: Identifiable, Equatable, Sendable {
    var id: CGDirectDisplayID { displayID }
    let displayID: CGDirectDisplayID
    var isUserPaused: Bool
    var isOccluded: Bool
    var streamState: VirtualDisplayStreamState
    var alwaysOnTop: Bool
    var preset: VirtualDisplayPreviewPreset
    var opacity: Double

    init(
        displayID: CGDirectDisplayID,
        isUserPaused: Bool = false,
        isOccluded: Bool = false,
        streamState: VirtualDisplayStreamState = .idle,
        alwaysOnTop: Bool = true,
        preset: VirtualDisplayPreviewPreset = .standard,
        opacity: Double = 1.0
    ) {
        self.displayID = displayID
        self.isUserPaused = isUserPaused
        self.isOccluded = isOccluded
        self.streamState = streamState
        self.alwaysOnTop = alwaysOnTop
        self.preset = preset
        self.opacity = min(max(opacity, 0.4), 1.0)
    }
}

/// Persisted per-display window frame in global AppKit coordinates.
nonisolated struct VirtualDisplaySavedFrame: Codable, Equatable, Sendable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init(rect: CGRect) {
        self.x = Double(rect.origin.x)
        self.y = Double(rect.origin.y)
        self.width = Double(rect.size.width)
        self.height = Double(rect.size.height)
    }

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

/// Lightweight `UserDefaults` persistence store for per-virtual-display preview window frames.
final class VirtualDisplayFrameStore {
    private static let defaultsKey = "virtualDisplaySavedFrames"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func savedFrame(forKey key: String) -> VirtualDisplaySavedFrame? {
        loadAll()[key]
    }

    func saveFrame(_ rect: CGRect, forKey key: String) {
        guard rect.width >= 100, rect.height >= 60 else { return }
        var map = loadAll()
        map[key] = VirtualDisplaySavedFrame(rect: rect)
        persist(map)
    }

    func removeFrame(forKey key: String) {
        var map = loadAll()
        guard map.removeValue(forKey: key) != nil else { return }
        persist(map)
    }

    private func loadAll() -> [String: VirtualDisplaySavedFrame] {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let decoded = try? JSONDecoder().decode([String: VirtualDisplaySavedFrame].self, from: data)
        else { return [:] }
        return decoded
    }

    private func persist(_ map: [String: VirtualDisplaySavedFrame]) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}

/// Pure geometric cursor hit-testing determining which online virtual display (if any)
/// currently contains the global AppKit cursor point.
nonisolated enum VirtualDisplayCursorHitTest {
    static func displayID(
        containing point: CGPoint,
        virtualDisplays: [VirtualDisplayInfo],
        physicalFrames: [CGRect] = []
    ) -> CGDirectDisplayID? {
        if physicalFrames.contains(where: { $0.width > 0 && $0.height > 0 && $0.contains(point) }) {
            return nil
        }
        return virtualDisplays.first { display in
            display.frame.width > 0 && display.frame.height > 0 && display.frame.contains(point)
        }?.id
    }
}

/// Pure display-topology and window-placement math enforcing aspect-ratio locking,
/// 1:1 physical-pixel sizing, multi-window cascade offsets, saved-frame restoration,
/// and strict physical-screen clamping (preventing hall-of-mirrors recursion).
nonisolated enum VirtualDisplayPreviewLayout {
    static let minimumWidth: CGFloat = 320
    static let defaultDockMargin: CGFloat = 24
    static let cascadeStepX: CGFloat = 44
    static let cascadeStepY: CGFloat = 44
    static let opacityOptions: [Int] = [100, 85, 70, 50]

    struct ScreenDescriptor: Equatable, Sendable {
        let displayID: CGDirectDisplayID
        let visibleFrame: CGRect
        let backingScaleFactor: CGFloat
    }

    /// Returns only physical screens by excluding every known virtual display ID.
    static func physicalScreens(
        from screens: [ScreenDescriptor],
        virtualDisplayIDs: Set<CGDirectDisplayID>
    ) -> [ScreenDescriptor] {
        screens.filter { !virtualDisplayIDs.contains($0.displayID) }
    }

    /// Computes the preview window content size in points for `preset`, preserving `virtualPixelSize`'s aspect ratio
    /// and ensuring the window fits within `physicalVisibleFrame`.
    static func previewSize(
        for preset: VirtualDisplayPreviewPreset,
        virtualPixelSize: CGSize,
        hostScaleFactor: CGFloat,
        physicalVisibleFrame: CGRect,
        margin: CGFloat = 24
    ) -> CGSize {
        let safeW = max(1, virtualPixelSize.width)
        let safeH = max(1, virtualPixelSize.height)
        let aspect = safeW / safeH
        let scale = max(1, hostScaleFactor)

        let maxW = max(minimumWidth, physicalVisibleFrame.width - margin * 2)
        let maxH = max(180, physicalVisibleFrame.height - margin * 2)

        let desiredWidth: CGFloat

        switch preset {
        case .compact:
            let capW = min(maxW, max(minimumWidth, min(480, physicalVisibleFrame.width * 0.36)))
            let capH = min(maxH, max(180, physicalVisibleFrame.height * 0.40))
            desiredWidth = fitAspect(aspect: aspect, maxWidth: capW, maxHeight: capH).width

        case .standard:
            let capW = min(maxW, max(minimumWidth, min(860, physicalVisibleFrame.width * 0.56)))
            let capH = min(maxH, max(220, physicalVisibleFrame.height * 0.60))
            desiredWidth = fitAspect(aspect: aspect, maxWidth: capW, maxHeight: capH).width

        case .pixelExact:
            let exactW = safeW / scale
            let exactH = safeH / scale
            if exactW <= maxW && exactH <= maxH {
                return CGSize(width: max(1, exactW.rounded()), height: max(1, exactH.rounded()))
            }
            desiredWidth = fitAspect(aspect: aspect, maxWidth: maxW, maxHeight: maxH).width
        }

        let clampedW = max(min(minimumWidth, maxW), desiredWidth)
        let clampedH = clampedW / aspect
        if clampedH <= maxH {
            return CGSize(width: clampedW.rounded(), height: max(1, clampedH.rounded()))
        }
        let fittedH = maxH
        let fittedW = fittedH * aspect
        return CGSize(width: max(1, fittedW.rounded()), height: max(1, fittedH.rounded()))
    }

    /// Computes the minimum window size in points honoring `aspectRatio`.
    static func minimumSize(forAspectRatio aspectRatio: CGFloat) -> CGSize {
        let safeAspect = max(0.2, min(aspectRatio, 5.0))
        let width = minimumWidth
        let height = max(120, (width / safeAspect).rounded())
        return CGSize(width: width, height: height)
    }

    /// Computes the default docked frame in the lower-right corner of the target physical display,
    /// staggering additional simultaneous windows diagonally so they do not completely overlap.
    static func defaultFrame(
        size: CGSize,
        in physicalVisibleFrame: CGRect,
        cascadeIndex: Int = 0,
        margin: CGFloat = defaultDockMargin
    ) -> CGRect {
        let width = min(size.width, max(1, physicalVisibleFrame.width))
        let height = min(size.height, max(1, physicalVisibleFrame.height))
        let step = max(0, cascadeIndex)
        let baseX = physicalVisibleFrame.maxX - width - margin
        let baseY = physicalVisibleFrame.minY + margin
        let offsetX = baseX - CGFloat(step) * cascadeStepX
        let offsetY = baseY + CGFloat(step) * cascadeStepY
        let minX = physicalVisibleFrame.minX + margin
        let maxX = max(minX, physicalVisibleFrame.maxX - width - margin)
        let minY = physicalVisibleFrame.minY + margin
        let maxY = max(minY, physicalVisibleFrame.maxY - height - margin)
        let clampedX = min(max(offsetX, minX), maxX)
        let clampedY = min(max(offsetY, minY), maxY)
        return CGRect(x: clampedX.rounded(), y: clampedY.rounded(), width: width.rounded(), height: height.rounded())
    }

    /// Resolves the initial frame for a preview window: restores a remembered per-display frame
    /// (re-locked to `display.aspectRatio` and strictly clamped to physical screens) or computes
    /// a cascaded default frame on `preferredPhysicalFrame`.
    static func resolvedInitialFrame(
        for display: VirtualDisplayInfo,
        savedFrame: VirtualDisplaySavedFrame?,
        preset: VirtualDisplayPreviewPreset,
        hostScaleFactor: CGFloat,
        physicalVisibleFrames: [CGRect],
        preferredPhysicalFrame: CGRect,
        cascadeIndex: Int = 0
    ) -> CGRect {
        let frames = physicalVisibleFrames.isEmpty ? [preferredPhysicalFrame] : physicalVisibleFrames
        if let saved = savedFrame?.cgRect, saved.width >= 100, saved.height >= 60 {
            let minSize = minimumSize(forAspectRatio: display.aspectRatio)
            let width = max(minSize.width, saved.width)
            let height = max(minSize.height, (width / max(0.2, display.aspectRatio)).rounded())
            let restored = CGRect(x: saved.origin.x, y: saved.origin.y, width: width.rounded(), height: height)
            return clampToPhysicalScreens(restored, physicalVisibleFrames: frames)
        }
        let size = previewSize(
            for: preset,
            virtualPixelSize: display.pixelSize,
            hostScaleFactor: hostScaleFactor,
            physicalVisibleFrame: preferredPhysicalFrame
        )
        let docked = defaultFrame(size: size, in: preferredPhysicalFrame, cascadeIndex: cascadeIndex)
        return clampToPhysicalScreens(docked, physicalVisibleFrames: frames)
    }

    /// Clamps `frame` strictly onto the best-matching physical display's `visibleFrame`,
    /// never allowing the preview window to land on a virtual display (anti-hall-of-mirrors).
    static func clampToPhysicalScreens(
        _ frame: CGRect,
        physicalVisibleFrames: [CGRect],
        margin: CGFloat = 12
    ) -> CGRect {
        guard !physicalVisibleFrames.isEmpty else { return frame }

        // Prefer the physical screen with the largest overlap; if completely off physical screens
        // (e.g. dragged onto a virtual display), snap to the nearest physical screen center.
        let targetScreen: CGRect
        if let overlapping = physicalVisibleFrames.max(by: { a, b in
            let ia = frame.intersection(a)
            let ib = frame.intersection(b)
            let areaA = ia.isNull ? 0 : ia.width * ia.height
            let areaB = ib.isNull ? 0 : ib.width * ib.height
            return areaA < areaB
        }), !frame.intersection(overlapping).isNull {
            targetScreen = overlapping
        } else {
            let center = CGPoint(x: frame.midX, y: frame.midY)
            targetScreen = physicalVisibleFrames.min { a, b in
                let da = hypot(center.x - a.midX, center.y - a.midY)
                let db = hypot(center.x - b.midX, center.y - b.midY)
                return da < db
            } ?? physicalVisibleFrames[0]
        }

        let insetMargin = min(margin, min(targetScreen.width, targetScreen.height) * 0.1)
        let usable = targetScreen.insetBy(dx: insetMargin, dy: insetMargin)
        let bounds = (usable.width >= frame.width && usable.height >= frame.height) ? usable : targetScreen

        var width = frame.width
        var height = frame.height
        if width > bounds.width || height > bounds.height {
            let aspect = max(0.2, width / max(1, height))
            let fitted = fitAspect(aspect: aspect, maxWidth: bounds.width, maxHeight: bounds.height)
            width = fitted.width
            height = fitted.height
        }

        let maxX = max(bounds.minX, bounds.maxX - width)
        let maxY = max(bounds.minY, bounds.maxY - height)
        let clampedX = min(max(frame.minX, bounds.minX), maxX)
        let clampedY = min(max(frame.minY, bounds.minY), maxY)
        return CGRect(x: clampedX.rounded(), y: clampedY.rounded(), width: width.rounded(), height: height.rounded())
    }

    private static func fitAspect(
        aspect: CGFloat,
        maxWidth: CGFloat,
        maxHeight: CGFloat
    ) -> (width: CGFloat, height: CGFloat) {
        let safeAspect = max(0.1, aspect)
        if maxWidth / safeAspect <= maxHeight {
            return (maxWidth.rounded(), max(1, (maxWidth / safeAspect).rounded()))
        }
        return (max(1, (maxHeight * safeAspect).rounded()), maxHeight.rounded())
    }
}

/// Pure multi-display state machine coordinating parallel desktop preview windows,
/// per-window Freeze Frame pause, occlusion auto-pause, and Popover thumbnail stream sharing.
nonisolated struct VirtualDisplayMultiStateMachine: Equatable, Sendable {
    var displays: [VirtualDisplayInfo] = []
    var openWindows: [CGDirectDisplayID: VirtualDisplayWindowSession] = [:]
    var popoverStreamStates: [CGDirectDisplayID: VirtualDisplayStreamState] = [:]
    var isPopoverOpen = false
    var isScreenLocked = false

    var hasVirtualDisplays: Bool { !displays.isEmpty }
    var hasOpenWindows: Bool { !openWindows.isEmpty }

    /// Declaratively computes the exact set of `SCStream` sessions needed right now.
    /// Guarantees at most ONE stream per virtual display: when a desktop window is active,
    /// the Popover shares its `.desktopFull` `IOSurface` frames instead of opening a second stream;
    /// closing the Popover immediately drops all thumbnail-only streams.
    func desiredStreams(hasPermission: Bool) -> [CGDirectDisplayID: VirtualDisplayStreamProfile] {
        guard hasPermission, !isScreenLocked else { return [:] }
        var result: [CGDirectDisplayID: VirtualDisplayStreamProfile] = [:]
        for display in displays {
            if let window = openWindows[display.id] {
                if window.isUserPaused {
                    continue
                }
                if window.isOccluded {
                    if isPopoverOpen {
                        result[display.id] = .popoverThumbnail
                    }
                    continue
                }
                result[display.id] = .desktopFull
            } else if isPopoverOpen {
                result[display.id] = .popoverThumbnail
            }
        }
        return result
    }

    /// Synchronizes online virtual displays; never auto-opens desktop preview windows.
    /// Returns display IDs that were removed so runtime can immediately drop their streams and frames.
    @discardableResult
    mutating func syncDisplays(_ updated: [VirtualDisplayInfo], isEnabled: Bool) -> Set<CGDirectDisplayID> {
        guard isEnabled else {
            return disableAll()
        }

        let oldIDs = Set(displays.map(\.id))
        let newIDs = Set(updated.map(\.id))
        let removed = oldIDs.subtracting(newIDs)
        displays = updated

        for id in removed {
            openWindows.removeValue(forKey: id)
            popoverStreamStates.removeValue(forKey: id)
        }
        if updated.isEmpty {
            isPopoverOpen = false
            openWindows.removeAll()
            popoverStreamStates.removeAll()
        }
        return removed
    }

    @discardableResult
    mutating func disableAll() -> Set<CGDirectDisplayID> {
        let removed = Set(displays.map(\.id)).union(openWindows.keys).union(popoverStreamStates.keys)
        displays = []
        openWindows.removeAll()
        popoverStreamStates.removeAll()
        isPopoverOpen = false
        return removed
    }

    /// Opens an independent desktop preview window for `displayID` (preserving all other open windows).
    /// Returns `true` if the window was already open (caller should bring it to front).
    @discardableResult
    mutating func openWindow(
        for displayID: CGDirectDisplayID,
        defaultAlwaysOnTop: Bool,
        defaultPreset: VirtualDisplayPreviewPreset,
        defaultOpacity: Double,
        hasPermission: Bool
    ) -> Bool {
        guard displays.contains(where: { $0.id == displayID }) else { return false }
        if var existing = openWindows[displayID] {
            existing.isOccluded = false
            if !existing.isUserPaused {
                if !hasPermission {
                    existing.streamState = .needsPermission
                } else if isScreenLocked {
                    existing.streamState = .pausedForOcclusion
                } else if existing.streamState != .streaming {
                    existing.streamState = .starting
                }
            }
            openWindows[displayID] = existing
            return true
        }

        let initialState: VirtualDisplayStreamState
        if !hasPermission {
            initialState = .needsPermission
        } else if isScreenLocked {
            initialState = .pausedForOcclusion
        } else {
            initialState = .starting
        }
        openWindows[displayID] = VirtualDisplayWindowSession(
            displayID: displayID,
            isUserPaused: false,
            isOccluded: false,
            streamState: initialState,
            alwaysOnTop: defaultAlwaysOnTop,
            preset: defaultPreset,
            opacity: defaultOpacity
        )
        return false
    }

    mutating func closeWindow(for displayID: CGDirectDisplayID) {
        openWindows.removeValue(forKey: displayID)
    }

    mutating func closeAllWindows() {
        openWindows.removeAll()
    }

    mutating func toggleUserPause(for displayID: CGDirectDisplayID, hasPermission: Bool) {
        guard var session = openWindows[displayID] else { return }
        session.isUserPaused.toggle()
        if session.isUserPaused {
            session.streamState = .pausedByUser
        } else if !hasPermission {
            session.streamState = .needsPermission
        } else if isScreenLocked || session.isOccluded {
            session.streamState = .pausedForOcclusion
        } else {
            session.streamState = .starting
        }
        openWindows[displayID] = session
    }

    mutating func setAlwaysOnTop(_ alwaysOnTop: Bool, for displayID: CGDirectDisplayID) {
        guard var session = openWindows[displayID] else { return }
        session.alwaysOnTop = alwaysOnTop
        openWindows[displayID] = session
    }

    mutating func setPreset(_ preset: VirtualDisplayPreviewPreset, for displayID: CGDirectDisplayID) {
        guard var session = openWindows[displayID] else { return }
        session.preset = preset
        openWindows[displayID] = session
    }

    mutating func setOpacity(_ opacity: Double, for displayID: CGDirectDisplayID) {
        guard var session = openWindows[displayID] else { return }
        session.opacity = min(max(opacity, 0.4), 1.0)
        openWindows[displayID] = session
    }

    mutating func handleOcclusionTimeout(for displayID: CGDirectDisplayID) {
        guard var session = openWindows[displayID], session.isOccluded, !session.isUserPaused else { return }
        if session.streamState == .streaming || session.streamState == .starting {
            session.streamState = .pausedForOcclusion
            openWindows[displayID] = session
        }
    }

    mutating func handleWindowBecameVisible(for displayID: CGDirectDisplayID, hasPermission: Bool) {
        guard var session = openWindows[displayID] else { return }
        session.isOccluded = false
        guard !session.isUserPaused, !isScreenLocked else {
            openWindows[displayID] = session
            return
        }
        if session.streamState == .pausedForOcclusion || session.streamState == .idle {
            session.streamState = hasPermission ? .starting : .needsPermission
        }
        openWindows[displayID] = session
    }

    mutating func setPopoverOpen(_ open: Bool, hasPermission: Bool) {
        isPopoverOpen = open
        if !open {
            popoverStreamStates.removeAll()
            return
        }
        for display in displays where openWindows[display.id] == nil {
            if !hasPermission {
                popoverStreamStates[display.id] = .needsPermission
            } else if isScreenLocked {
                popoverStreamStates[display.id] = .pausedForOcclusion
            } else if popoverStreamStates[display.id] != .streaming {
                popoverStreamStates[display.id] = .starting
            }
        }
    }

    mutating func handleScreenLocked() {
        isScreenLocked = true
        for id in openWindows.keys {
            guard var session = openWindows[id], !session.isUserPaused else { continue }
            if session.streamState == .streaming || session.streamState == .starting {
                session.streamState = .pausedForOcclusion
                openWindows[id] = session
            }
        }
        for id in popoverStreamStates.keys {
            if popoverStreamStates[id] == .streaming || popoverStreamStates[id] == .starting {
                popoverStreamStates[id] = .pausedForOcclusion
            }
        }
    }

    mutating func handleScreenUnlocked(hasPermission: Bool) {
        isScreenLocked = false
        for id in openWindows.keys {
            guard var session = openWindows[id], !session.isUserPaused, !session.isOccluded else { continue }
            if session.streamState == .pausedForOcclusion {
                session.streamState = hasPermission ? .starting : .needsPermission
                openWindows[id] = session
            }
        }
        if isPopoverOpen {
            for display in displays where openWindows[display.id] == nil {
                popoverStreamStates[display.id] = hasPermission ? .starting : .needsPermission
            }
        }
    }

    mutating func markStreaming(for displayID: CGDirectDisplayID) {
        if var session = openWindows[displayID], !session.isUserPaused {
            session.streamState = .streaming
            openWindows[displayID] = session
        }
        if isPopoverOpen {
            popoverStreamStates[displayID] = .streaming
        }
    }

    mutating func markStreamError(_ message: String, for displayID: CGDirectDisplayID) {
        if var session = openWindows[displayID] {
            session.streamState = .error(message)
            openWindows[displayID] = session
        }
        if isPopoverOpen {
            popoverStreamStates[displayID] = .error(message)
        }
    }

    mutating func markNeedsPermission(for displayID: CGDirectDisplayID) {
        if var session = openWindows[displayID] {
            session.streamState = .needsPermission
            openWindows[displayID] = session
        }
        if isPopoverOpen {
            popoverStreamStates[displayID] = .needsPermission
        }
    }

    /// Evaluates whether an `SCStreamDelegate.didStopWithError` callback represents an expected
    /// teardown (virtual display removed, stream no longer desired, or intentional stop)
    /// rather than a user-facing error.
    static func isExpectedTeardownStop(
        stoppedDisplayID: CGDirectDisplayID,
        remainingOnlineVirtualIDs: Set<CGDirectDisplayID>,
        desiredStreamIDs: Set<CGDirectDisplayID>,
        isIntentionalStop: Bool
    ) -> Bool {
        if isIntentionalStop || !desiredStreamIDs.contains(stoppedDisplayID) {
            return true
        }
        return !remainingOnlineVirtualIDs.contains(stoppedDisplayID)
    }
}
