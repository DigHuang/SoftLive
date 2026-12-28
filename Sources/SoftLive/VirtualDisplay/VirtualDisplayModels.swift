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

    var pixelSize: CGSize {
        CGSize(width: max(1, pixelWidth), height: max(1, pixelHeight))
    }

    var aspectRatio: CGFloat {
        CGFloat(max(1, pixelWidth)) / CGFloat(max(1, pixelHeight))
    }

    var resolutionLabel: String {
        "\(pixelWidth)×\(pixelHeight)"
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

/// Window sizing presets for the floating virtual display preview window.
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

/// Lifecycle state of the virtual display preview capture stream.
nonisolated enum VirtualDisplayStreamState: Equatable, Sendable {
    case idle
    case needsPermission
    case starting
    case streaming
    case pausedForOcclusion
    case error(String)

    var isStreaming: Bool {
        self == .streaming
    }
}

/// Pure display-topology and window-placement math enforcing aspect-ratio locking,
/// 1:1 physical-pixel sizing, and strict physical-screen clamping (preventing hall-of-mirrors recursion).
nonisolated enum VirtualDisplayPreviewLayout {
    static let minimumWidth: CGFloat = 320
    static let defaultDockMargin: CGFloat = 24
    static let opacityOptions: [Int] = [100, 85, 70, 50]

    struct ScreenDescriptor: Equatable, Sendable {
        let displayID: CGDirectDisplayID
        let visibleFrame: CGRect
        let backingScaleFactor: CGFloat
    }

    /// Returns only physical screens' visible frames by excluding every known virtual display ID.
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

    /// Computes the default docked frame in the lower-right corner of the target physical display.
    static func defaultFrame(
        size: CGSize,
        in physicalVisibleFrame: CGRect,
        margin: CGFloat = defaultDockMargin
    ) -> CGRect {
        let width = min(size.width, max(1, physicalVisibleFrame.width))
        let height = min(size.height, max(1, physicalVisibleFrame.height))
        let x = max(physicalVisibleFrame.minX + margin, physicalVisibleFrame.maxX - width - margin)
        let y = max(physicalVisibleFrame.minY + margin, min(physicalVisibleFrame.minY + margin, physicalVisibleFrame.maxY - height))
        return CGRect(x: x.rounded(), y: y.rounded(), width: width.rounded(), height: height.rounded())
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

/// Pure state transitions for virtual display detection, selection, preview visibility,
/// and occlusion-based power saving.
nonisolated struct VirtualDisplayStateTransition: Equatable, Sendable {
    var displays: [VirtualDisplayInfo] = []
    var selectedDisplayID: CGDirectDisplayID?
    var isPreviewOpen = false
    var isOccluded = false
    var isScreenLocked = false
    var streamState: VirtualDisplayStreamState = .idle

    var hasVirtualDisplays: Bool { !displays.isEmpty }

    var selectedDisplay: VirtualDisplayInfo? {
        guard let selectedDisplayID else { return displays.first }
        return displays.first { $0.id == selectedDisplayID } ?? displays.first
    }

    /// Actions the runtime coordinator should perform after applying a transition.
    enum Effect: Equatable, Sendable {
        case none
        case startStream(CGDirectDisplayID)
        case stopStreamAndClearFrame
        case pauseStreamKeepFrame
        case closePreviewAndClearAll
    }

    /// Applies an updated list of online virtual displays.
    /// Never auto-opens the preview window when virtual displays appear.
    mutating func syncDisplays(_ updated: [VirtualDisplayInfo], isEnabled: Bool) -> Effect {
        guard isEnabled else {
            return disableAll()
        }

        let previousSelected = selectedDisplayID
        displays = updated

        guard !updated.isEmpty else {
            selectedDisplayID = nil
            isPreviewOpen = false
            isOccluded = false
            streamState = .idle
            return .closePreviewAndClearAll
        }

        if let current = selectedDisplayID, updated.contains(where: { $0.id == current }) {
            // Keep current selection.
        } else {
            selectedDisplayID = updated[0].id
        }

        guard isPreviewOpen, let activeID = selectedDisplayID else {
            return .none
        }

        // Retarget stream if the previously streamed virtual display disappeared or resolution changed.
        if previousSelected != activeID {
            if isScreenLocked || isOccluded {
                streamState = .pausedForOcclusion
                return .pauseStreamKeepFrame
            }
            streamState = .starting
            return .startStream(activeID)
        }
        return .none
    }

    mutating func disableAll() -> Effect {
        displays = []
        selectedDisplayID = nil
        isPreviewOpen = false
        isOccluded = false
        streamState = .idle
        return .closePreviewAndClearAll
    }

    mutating func openPreview(hasPermission: Bool) -> Effect {
        guard let target = selectedDisplay else { return .none }
        selectedDisplayID = target.id
        isPreviewOpen = true
        isOccluded = false
        if !hasPermission {
            streamState = .needsPermission
            return .stopStreamAndClearFrame
        }
        if isScreenLocked {
            streamState = .pausedForOcclusion
            return .pauseStreamKeepFrame
        }
        streamState = .starting
        return .startStream(target.id)
    }

    mutating func closePreview() -> Effect {
        isPreviewOpen = false
        isOccluded = false
        streamState = .idle
        return .stopStreamAndClearFrame
    }

    mutating func selectDisplay(_ id: CGDirectDisplayID, hasPermission: Bool) -> Effect {
        guard displays.contains(where: { $0.id == id }) else { return .none }
        let changed = selectedDisplayID != id
        selectedDisplayID = id
        guard isPreviewOpen, changed else { return .none }
        if !hasPermission {
            streamState = .needsPermission
            return .stopStreamAndClearFrame
        }
        if isScreenLocked || isOccluded {
            streamState = .pausedForOcclusion
            return .pauseStreamKeepFrame
        }
        streamState = .starting
        return .startStream(id)
    }

    mutating func handleOcclusionTimeout() -> Effect {
        guard isPreviewOpen, isOccluded else { return .none }
        guard streamState == .streaming || streamState == .starting else { return .none }
        streamState = .pausedForOcclusion
        return .pauseStreamKeepFrame
    }

    mutating func handleBecameVisible(hasPermission: Bool) -> Effect {
        isOccluded = false
        guard isPreviewOpen, !isScreenLocked, let target = selectedDisplay else { return .none }
        guard streamState == .pausedForOcclusion else { return .none }
        if !hasPermission {
            streamState = .needsPermission
            return .stopStreamAndClearFrame
        }
        streamState = .starting
        return .startStream(target.id)
    }

    mutating func handleScreenLocked() -> Effect {
        isScreenLocked = true
        guard isPreviewOpen else { return .none }
        if streamState == .streaming || streamState == .starting {
            streamState = .pausedForOcclusion
            return .pauseStreamKeepFrame
        }
        return .none
    }

    mutating func handleScreenUnlocked(hasPermission: Bool) -> Effect {
        isScreenLocked = false
        guard isPreviewOpen, !isOccluded, let target = selectedDisplay else { return .none }
        guard streamState == .pausedForOcclusion else { return .none }
        if !hasPermission {
            streamState = .needsPermission
            return .stopStreamAndClearFrame
        }
        streamState = .starting
        return .startStream(target.id)
    }

    /// Evaluates whether an `SCStreamDelegate.didStopWithError` callback represents an expected
    /// teardown (virtual display removed, user closed preview, or system stopped during removal)
    /// rather than a user-facing error.
    static func isExpectedTeardownStop(
        stoppedDisplayID: CGDirectDisplayID,
        remainingOnlineVirtualIDs: Set<CGDirectDisplayID>,
        isPreviewOpen: Bool,
        isIntentionalStop: Bool
    ) -> Bool {
        if isIntentionalStop || !isPreviewOpen {
            return true
        }
        return !remainingOnlineVirtualIDs.contains(stoppedDisplayID)
    }
}
