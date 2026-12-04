import AppKit
import ApplicationServices
import CoreFoundation
import CoreGraphics
import Foundation

/// Active hover target during screenshot or recording preparation:
/// either a visible local UI element frame inside a window or the full window itself.
nonisolated enum ShotHoverTarget: Equatable, Sendable {
    case element(frame: CGRect, ownerWindow: ShotWindowCandidate)
    case window(ShotWindowCandidate)

    var frame: CGRect {
        switch self {
        case .element(let frame, _): frame
        case .window(let window): window.frame
        }
    }

    var ownerWindow: ShotWindowCandidate {
        switch self {
        case .element(_, let ownerWindow): ownerWindow
        case .window(let window): window
        }
    }

    var isWindow: Bool {
        if case .window = self { return true }
        return false
    }
}

/// Ordered innermost-to-outermost hover hierarchy at a cursor position,
/// always ending with the owning `.window` candidate.
nonisolated struct ShotHoverHierarchy: Equatable, Sendable {
    let levels: [ShotHoverTarget]
    let selectedIndex: Int

    var activeTarget: ShotHoverTarget? {
        guard levels.indices.contains(selectedIndex) else { return nil }
        return levels[selectedIndex]
    }

    var levelCount: Int { levels.count }

    static func windowOnly(_ window: ShotWindowCandidate) -> ShotHoverHierarchy {
        ShotHoverHierarchy(levels: [.window(window)], selectedIndex: 0)
    }

    /// Returns a hierarchy stepped by `delta` (`+1` expands toward parent/window, `-1` shrinks toward child).
    func stepping(by delta: Int) -> ShotHoverHierarchy {
        guard !levels.isEmpty else { return self }
        let next = min(max(selectedIndex + delta, 0), levels.count - 1)
        return ShotHoverHierarchy(levels: levels, selectedIndex: next)
    }
}

/// Raw Accessibility node frame/role captured in AppKit global coordinates prior to normalization.
nonisolated struct ShotRawAXNode: Equatable, Sendable {
    let frame: CGRect
    let role: String
}

/// Pure, unit-testable builder that clips, filters, and deduplicates raw AX ancestor chains
/// into a monotonically expanding innermost-to-outermost `ShotHoverHierarchy`.
nonisolated enum ShotElementHierarchyBuilder {
    static let minimumElementEdge: CGFloat = 10
    static let edgeDeduplicationTolerance: CGFloat = 4
    static let minimumAreaGrowthRatio: CGFloat = 1.06
    static let minimumSignificantEdgeDelta: CGFloat = 6

    private static let clippingRoles: Set<String> = [
        kAXWindowRole as String,
        kAXSheetRole as String,
        kAXDrawerRole as String,
        kAXScrollAreaRole as String,
        kAXSplitGroupRole as String,
        kAXTabGroupRole as String,
        kAXPopoverRole as String,
        "AXWebArea",
    ]

    /// Normalizes `rawChain` (ordered innermost -> outermost in AppKit global coordinates)
    /// into a clean hover hierarchy ending with `.window(window)`.
    static func build(
        rawChain: [ShotRawAXNode],
        window: ShotWindowCandidate,
        displayFrame: CGRect,
        cursorPoint: CGPoint
    ) -> ShotHoverHierarchy {
        let windowClipped = window.frame.intersection(displayFrame)
        guard !windowClipped.isNull,
              windowClipped.width >= minimumElementEdge,
              windowClipped.height >= minimumElementEdge
        else {
            return .windowOnly(window)
        }

        // Reject AX chains that resolved to a different window of the same application.
        if let axWindow = rawChain.first(where: { $0.role == (kAXWindowRole as String) }) {
            let overlap = axWindow.frame.intersection(window.frame)
            let minArea = min(
                max(1, axWindow.frame.width * axWindow.frame.height),
                max(1, window.frame.width * window.frame.height)
            )
            let overlapArea = overlap.isNull ? 0 : overlap.width * overlap.height
            guard overlapArea >= minArea * 0.5 else {
                return .windowOnly(window)
            }
        }

        guard !rawChain.isEmpty else {
            return .windowOnly(window)
        }

        // Top-down pass: tighten the visible clip rect through scroll/tab/split/web containers
        // so scrolled-off overflow content never protrudes past its visible viewport or window frame.
        var clippedFrames = [CGRect](repeating: .null, count: rawChain.count)
        var visibleClip = windowClipped
        for index in stride(from: rawChain.count - 1, through: 0, by: -1) {
            let node = rawChain[index]
            let clipped = node.frame.intersection(visibleClip)
            clippedFrames[index] = clipped
            if clippingRoles.contains(node.role),
               !clipped.isNull,
               clipped.width >= minimumElementEdge,
               clipped.height >= minimumElementEdge
            {
                visibleClip = clipped
            }
        }

        // Bottom-up pass: keep valid, cursor-containing, strictly distinct, monotonically growing levels.
        var levels: [ShotHoverTarget] = []
        var lastAcceptedRect: CGRect?

        for index in 0..<rawChain.count {
            let node = rawChain[index]
            if node.role == (kAXWindowRole as String) || node.role == (kAXApplicationRole as String) {
                continue
            }

            let clipped = clippedFrames[index]
            guard !clipped.isNull,
                  clipped.width >= minimumElementEdge,
                  clipped.height >= minimumElementEdge,
                  clipped.insetBy(dx: -1.5, dy: -1.5).contains(cursorPoint)
            else { continue }

            // Drop levels virtually indistinguishable from the full window; `.window` is appended at the end.
            if isNearlySameRect(clipped, windowClipped) {
                continue
            }

            if let prev = lastAcceptedRect {
                if isNearlySameRect(clipped, prev) {
                    continue
                }
                let prevArea = prev.width * prev.height
                let area = clipped.width * clipped.height
                let edgeDelta = maxEdgeDelta(clipped, prev)
                // Require monotonic growth so scrolling up to expand never jumps to a smaller malformed parent.
                let grewEnough = area >= prevArea * minimumAreaGrowthRatio
                    || (area >= prevArea && edgeDelta >= minimumSignificantEdgeDelta)
                guard grewEnough else { continue }
            }

            levels.append(.element(frame: clipped, ownerWindow: window))
            lastAcceptedRect = clipped
        }

        levels.append(.window(window))
        return ShotHoverHierarchy(levels: levels, selectedIndex: 0)
    }

    private static func maxEdgeDelta(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(
            max(abs(a.minX - b.minX), abs(a.maxX - b.maxX)),
            max(abs(a.minY - b.minY), abs(a.maxY - b.maxY))
        )
    }

    private static func isNearlySameRect(_ a: CGRect, _ b: CGRect) -> Bool {
        maxEdgeDelta(a, b) <= edgeDeduplicationTolerance
    }
}

/// Pure scroll-wheel and post-scroll jitter dead-zone filter for stepping through a `ShotHoverHierarchy`.
nonisolated struct ShotHoverScrollFilter: Equatable, Sendable {
    static let defaultPreciseStepThreshold: CGFloat = 24
    static let defaultScrollLockDeadZone: CGFloat = 8

    let preciseStepThreshold: CGFloat
    let scrollLockDeadZone: CGFloat
    private(set) var preciseAccumulator: CGFloat = 0
    private(set) var scrollAnchorPoint: CGPoint?

    init(
        preciseStepThreshold: CGFloat = Self.defaultPreciseStepThreshold,
        scrollLockDeadZone: CGFloat = Self.defaultScrollLockDeadZone
    ) {
        self.preciseStepThreshold = max(4, preciseStepThreshold)
        self.scrollLockDeadZone = max(0, scrollLockDeadZone)
    }

    /// Normalizes a scroll event into a discrete hierarchy step:
    /// physical scroll UP / two-finger push UP -> `+1` (expand to parent),
    /// physical scroll DOWN / two-finger pull DOWN -> `-1` (shrink to child),
    /// momentum coasting / sub-threshold deltas -> `0`.
    mutating func consumeScroll(
        scrollingDeltaY: CGFloat,
        hasPreciseScrollingDeltas: Bool,
        isDirectionInvertedFromDevice: Bool,
        isMomentum: Bool,
        isGestureEnded: Bool
    ) -> Int {
        if isGestureEnded {
            preciseAccumulator = 0
            return 0
        }
        guard !isMomentum else { return 0 }

        let physicalDelta = isDirectionInvertedFromDevice ? -scrollingDeltaY : scrollingDeltaY
        guard physicalDelta != 0 else { return 0 }

        if !hasPreciseScrollingDeltas {
            preciseAccumulator = 0
            return physicalDelta > 0 ? 1 : -1
        }

        // Immediately zero accumulator on direction reversal so shrinking right after expanding feels crisp.
        if (preciseAccumulator > 0 && physicalDelta < 0) || (preciseAccumulator < 0 && physicalDelta > 0) {
            preciseAccumulator = 0
        }

        preciseAccumulator += physicalDelta
        if abs(preciseAccumulator) >= preciseStepThreshold {
            let step = preciseAccumulator > 0 ? 1 : -1
            preciseAccumulator = 0
            return step
        }
        return 0
    }

    mutating func lockAnchor(at point: CGPoint?) {
        scrollAnchorPoint = point
    }

    /// Returns `true` while `point` remains within the post-scroll jitter dead zone.
    /// Automatically clears the anchor once the cursor intentionally moves outside the radius.
    mutating func shouldHoldScrollLock(at point: CGPoint) -> Bool {
        guard let anchor = scrollAnchorPoint else { return false }
        if hypot(point.x - anchor.x, point.y - anchor.y) < scrollLockDeadZone {
            return true
        }
        scrollAnchorPoint = nil
        return false
    }

    mutating func reset() {
        preciseAccumulator = 0
        scrollAnchorPoint = nil
    }
}

/// Pure frame-rate-independent exponential interpolator for smooth hover highlight rect and corner-radius transitions.
nonisolated struct ShotHoverRectAnimator: Equatable, Sendable {
    /// Exponential decay rate (s⁻¹): half-life ≈ 27 ms, settles within ~115 ms with seamless mid-flight retargeting.
    static let defaultSmoothingRate: Double = 26.0
    static let rectEpsilon: CGFloat = 0.4
    static let radiusEpsilon: CGFloat = 0.2

    private(set) var currentRect: CGRect?
    private(set) var currentCornerRadius: CGFloat = 0
    private(set) var targetRect: CGRect?
    private(set) var targetCornerRadius: CGFloat = 0

    var isAnimating: Bool {
        guard let current = currentRect, let target = targetRect else { return false }
        return !Self.isSettled(current: current, target: target)
            || abs(currentCornerRadius - targetCornerRadius) > Self.radiusEpsilon
    }

    /// Updates target bounds and corner radius, snapping immediately on the very first hover (`currentRect == nil`).
    mutating func setTarget(rect: CGRect?, cornerRadius: CGFloat) {
        guard let rect else {
            reset()
            return
        }
        targetRect = rect
        targetCornerRadius = cornerRadius
        if currentRect == nil {
            currentRect = rect
            currentCornerRadius = cornerRadius
        }
    }

    /// Advances the transition by `dt` seconds. Returns `true` while further frames are needed.
    @discardableResult
    mutating func step(dt: TimeInterval) -> Bool {
        guard let current = currentRect, let target = targetRect else { return false }
        let clampedDT = min(max(dt, 1.0 / 240.0), 1.0 / 15.0)
        let t = CGFloat(1.0 - exp(-clampedDT * Self.defaultSmoothingRate))

        let minX = current.minX + (target.minX - current.minX) * t
        let minY = current.minY + (target.minY - current.minY) * t
        let maxX = current.maxX + (target.maxX - current.maxX) * t
        let maxY = current.maxY + (target.maxY - current.maxY) * t
        let nextRect = CGRect(
            x: minX,
            y: minY,
            width: max(0, maxX - minX),
            height: max(0, maxY - minY)
        )
        let nextRadius = currentCornerRadius + (targetCornerRadius - currentCornerRadius) * t

        if Self.isSettled(current: nextRect, target: target),
           abs(nextRadius - targetCornerRadius) <= Self.radiusEpsilon
        {
            currentRect = target
            currentCornerRadius = targetCornerRadius
            return false
        }

        currentRect = nextRect
        currentCornerRadius = nextRadius
        return true
    }

    mutating func reset() {
        currentRect = nil
        currentCornerRadius = 0
        targetRect = nil
        targetCornerRadius = 0
    }

    private static func isSettled(current: CGRect, target: CGRect) -> Bool {
        abs(current.minX - target.minX) <= rectEpsilon
            && abs(current.minY - target.minY) <= rectEpsilon
            && abs(current.maxX - target.maxX) <= rectEpsilon
            && abs(current.maxY - target.maxY) <= rectEpsilon
    }
}

/// Result returned from a single asynchronous AX probe.
nonisolated struct ShotElementProbeResult: Equatable, Sendable {
    let hierarchy: ShotHoverHierarchy
    /// `true` when Chromium/Electron web accessibility was activated during this probe
    /// and rapid follow-up probes should check once the renderer populates its AX tree.
    let didActivateWebAccessibility: Bool
}

/// Controller-scoped record of Chromium/Electron PIDs whose web AX tree was warmed by Shot.
/// Retains only integer PIDs while idle (zero windows, streams, timers, or `AXUIElement` handles)
/// so consecutive captures highlight local elements immediately without rebuilding renderer DOM trees,
/// restoring all flipped attributes cleanly on app shutdown.
actor ShotWebAccessibilityWarmupStore {
    private static let manualAttrName = "AXManualAccessibility"
    private static let enhancedAttrName = "AXEnhancedUserInterface"
    private static let webFrameworkMarkers = [
        "Electron Framework",
        "Chromium",
        "Chrome Framework",
        "Edge Framework",
        "Brave Browser Framework",
        "Arc Framework",
        "Vivaldi Framework",
        "Opera Framework",
        "Lark Framework",
    ]

    private var attemptedManualPIDs: Set<pid_t> = []
    private var attemptedEnhancedPIDs: Set<pid_t> = []
    private var activatedManualPIDs: Set<pid_t> = []
    private var activatedEnhancedPIDs: Set<pid_t> = []
    private var webRuntimeByPID: [pid_t: Bool] = [:]

    /// Activates web content AX on an un-warmed Chromium/Electron process, preferring `AXManualAccessibility`
    /// and falling back to `AXEnhancedUserInterface` only for Chromium/web runtimes.
    func activateIfNeeded(
        pid: pid_t,
        sawWebArea: Bool
    ) -> Bool {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.08)

        if tryEnable(
            attributeName: Self.manualAttrName,
            on: appElement,
            pid: pid,
            attempted: &attemptedManualPIDs,
            activated: &activatedManualPIDs
        ) {
            return true
        }

        // Only enable `AXEnhancedUserInterface` on Chromium/web processes so unrelated native apps are never touched.
        guard sawWebArea || isWebRuntimeProcess(pid: pid) else {
            return false
        }

        return tryEnable(
            attributeName: Self.enhancedAttrName,
            on: appElement,
            pid: pid,
            attempted: &attemptedEnhancedPIDs,
            activated: &activatedEnhancedPIDs
        )
    }

    func restoreAll() {
        restore(pids: activatedEnhancedPIDs, attributeName: Self.enhancedAttrName)
        restore(pids: activatedManualPIDs, attributeName: Self.manualAttrName)
        activatedEnhancedPIDs.removeAll()
        activatedManualPIDs.removeAll()
        attemptedManualPIDs.removeAll()
        attemptedEnhancedPIDs.removeAll()
        webRuntimeByPID.removeAll()
    }

    private func tryEnable(
        attributeName: String,
        on appElement: AXUIElement,
        pid: pid_t,
        attempted: inout Set<pid_t>,
        activated: inout Set<pid_t>
    ) -> Bool {
        guard !attempted.contains(pid) else { return false }
        attempted.insert(pid)
        let attr = attributeName as CFString
        guard !Self.readBoolAttribute(attr, on: appElement),
              AXUIElementSetAttributeValue(appElement, attr, kCFBooleanTrue) == .success
        else { return false }
        activated.insert(pid)
        return true
    }

    private func restore(pids: Set<pid_t>, attributeName: String) {
        let attr = attributeName as CFString
        for pid in pids {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.05)
            _ = AXUIElementSetAttributeValue(app, attr, kCFBooleanFalse)
        }
    }

    private func isWebRuntimeProcess(pid: pid_t) -> Bool {
        if let cached = webRuntimeByPID[pid] {
            return cached
        }
        let detected = Self.detectWebRuntimeProcess(pid: pid)
        webRuntimeByPID[pid] = detected
        return detected
    }

    private static func detectWebRuntimeProcess(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        if let bundleID = app.bundleIdentifier?.lowercased(),
           bundleID.contains("electron") || bundleID.contains("chrome") || bundleID.contains("edgemac")
            || bundleID.contains("brave") || bundleID.contains("thebrowser") || bundleID.contains("vivaldi")
            || bundleID.contains("opera") || bundleID.contains("chromium")
        {
            return true
        }
        guard let frameworksURL = app.bundleURL?.appending(path: "Contents/Frameworks", directoryHint: .isDirectory),
              let entries = try? FileManager.default.contentsOfDirectory(atPath: frameworksURL.path(percentEncoded: false))
        else { return false }
        return entries.contains { name in
            webFrameworkMarkers.contains { name.localizedCaseInsensitiveContains($0) }
        }
    }

    private static func readBoolAttribute(_ attribute: CFString, on element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let value,
              CFGetTypeID(value) == CFBooleanGetTypeID()
        else { return false }
        return CFBooleanGetValue((value as! CFBoolean))
    }
}

/// Session-scoped asynchronous macOS Accessibility UI element detector.
/// Created only while an interactive Shot overlay is active and torn down immediately on exit.
final class ShotElementDetector {
    let isAccessibilityEnabled: Bool
    private let worker: ShotAXProbeWorker
    private var prewarmTask: Task<Void, Never>?
    private var isTornDown = false

    init(
        isAccessibilityEnabled: Bool = AXIsProcessTrusted(),
        warmupStore: ShotWebAccessibilityWarmupStore = ShotWebAccessibilityWarmupStore()
    ) {
        self.isAccessibilityEnabled = isAccessibilityEnabled
        self.worker = ShotAXProbeWorker(
            isAccessibilityEnabled: isAccessibilityEnabled,
            warmupStore: warmupStore
        )
    }

    isolated deinit {
        tearDown()
    }

    /// Pre-warms AX for the window currently under the mouse cursor in parallel with `ScreenCaptureKit` capture
    /// so Chromium/Electron DOM trees are already populated when the frozen overlay appears.
    func prewarmUnderCursor(excludingOwnWindows: Bool) {
        guard !isTornDown, isAccessibilityEnabled else { return }
        let screens = NSScreen.screens
        let primaryHeight = ShotCoordinateMath.primaryScreenHeight(from: screens)
        let mouse = NSEvent.mouseLocation
        guard let displayFrame = screens.first(where: { $0.frame.contains(mouse) })?.frame else { return }
        let quartzCursor = ShotCoordinateMath.appKitToQuartz(point: mouse, primaryScreenHeight: primaryHeight)
        let ownPID = ProcessInfo.processInfo.processIdentifier

        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return
        }

        var targetWindow: ShotWindowCandidate?
        for info in list {
            let layer = (info[kCGWindowLayer as String] as? Int) ?? -1
            guard layer == 0 else { continue }
            let pid = (info[kCGWindowOwnerPID as String] as? pid_t) ?? 0
            if excludingOwnWindows, pid == ownPID { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let quartzRect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  quartzRect.width >= 24, quartzRect.height >= 24,
                  quartzRect.contains(quartzCursor)
            else { continue }

            let windowID = (info[kCGWindowNumber as String] as? CGWindowID) ?? 0
            let appKitRect = ShotCoordinateMath.quartzToAppKit(rect: quartzRect, primaryScreenHeight: primaryHeight)
            targetWindow = ShotWindowCandidate(
                windowID: windowID,
                frame: appKitRect,
                ownerPID: pid,
                windowLayer: layer
            )
            break
        }

        guard let targetWindow else { return }
        let worker = self.worker
        prewarmTask?.cancel()
        prewarmTask = Task {
            _ = await worker.probe(
                screenPoint: mouse,
                window: targetWindow,
                displayFrame: displayFrame,
                primaryScreenHeight: primaryHeight
            )
        }
    }

    func probe(
        screenPoint: CGPoint,
        window: ShotWindowCandidate,
        displayFrame: CGRect,
        primaryScreenHeight: CGFloat
    ) async -> ShotElementProbeResult {
        guard !isTornDown, isAccessibilityEnabled else {
            return ShotElementProbeResult(hierarchy: .windowOnly(window), didActivateWebAccessibility: false)
        }
        return await worker.probe(
            screenPoint: screenPoint,
            window: window,
            displayFrame: displayFrame,
            primaryScreenHeight: primaryScreenHeight
        )
    }

    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        prewarmTask?.cancel()
        prewarmTask = nil
        let worker = self.worker
        Task {
            await worker.clearCache()
        }
    }
}

/// Off-MainActor Accessibility worker isolating per-session `AXUIElement` handles and timeouts.
private actor ShotAXProbeWorker {
    private static let messagingTimeoutSeconds: Float = 0.08
    private static let maxParentHops = 64

    private static var nodeAttributeNames: CFArray {
        [
            kAXPositionAttribute as CFString,
            kAXSizeAttribute as CFString,
            kAXRoleAttribute as CFString,
            kAXParentAttribute as CFString,
        ] as CFArray
    }

    private let isAccessibilityEnabled: Bool
    private let warmupStore: ShotWebAccessibilityWarmupStore
    private var appElements: [pid_t: AXUIElement] = [:]

    init(isAccessibilityEnabled: Bool, warmupStore: ShotWebAccessibilityWarmupStore) {
        self.isAccessibilityEnabled = isAccessibilityEnabled
        self.warmupStore = warmupStore
    }

    func probe(
        screenPoint: CGPoint,
        window: ShotWindowCandidate,
        displayFrame: CGRect,
        primaryScreenHeight: CGFloat
    ) async -> ShotElementProbeResult {
        guard isAccessibilityEnabled, window.ownerPID > 0 else {
            return ShotElementProbeResult(hierarchy: .windowOnly(window), didActivateWebAccessibility: false)
        }

        let appElement = cachedApplicationElement(for: window.ownerPID)
        let axPoint = ShotCoordinateMath.appKitToQuartz(
            point: screenPoint,
            primaryScreenHeight: primaryScreenHeight
        )

        var hitElement: AXUIElement?
        let hitStatus = AXUIElementCopyElementAtPosition(
            appElement,
            Float(axPoint.x),
            Float(axPoint.y),
            &hitElement
        )

        var rawChain: [ShotRawAXNode] = []
        var hierarchy = ShotHoverHierarchy.windowOnly(window)
        if hitStatus == .success, let hitElement {
            rawChain = Self.collectAncestorChain(
                from: hitElement,
                primaryScreenHeight: primaryScreenHeight
            )
            hierarchy = ShotElementHierarchyBuilder.build(
                rawChain: rawChain,
                window: window,
                displayFrame: displayFrame,
                cursorPoint: screenPoint
            )
        }

        var didActivate = false
        if hierarchy.levelCount <= 1 {
            let sawWebArea = rawChain.contains { $0.role == "AXWebArea" }
            didActivate = await warmupStore.activateIfNeeded(
                pid: window.ownerPID,
                sawWebArea: sawWebArea
            )
        }

        return ShotElementProbeResult(
            hierarchy: hierarchy,
            didActivateWebAccessibility: didActivate
        )
    }

    func clearCache() {
        appElements.removeAll()
    }

    private func cachedApplicationElement(for pid: pid_t) -> AXUIElement {
        if let existing = appElements[pid] {
            return existing
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, Self.messagingTimeoutSeconds)
        appElements[pid] = app
        return app
    }

    private static func collectAncestorChain(
        from start: AXUIElement,
        primaryScreenHeight: CGFloat
    ) -> [ShotRawAXNode] {
        var chain: [ShotRawAXNode] = []
        chain.reserveCapacity(16)
        var current: AXUIElement? = start

        for _ in 0..<maxParentHops {
            guard let element = current else { break }
            let info = readNodeInfo(for: element, primaryScreenHeight: primaryScreenHeight)
            if let frame = info.frame {
                chain.append(ShotRawAXNode(frame: frame, role: info.role))
            }
            if info.role == (kAXWindowRole as String) || info.role == (kAXApplicationRole as String) {
                break
            }
            guard let parent = info.parent, !CFEqual(parent, element) else {
                break
            }
            current = parent
        }

        return chain
    }

    private static func readNodeInfo(
        for element: AXUIElement,
        primaryScreenHeight: CGFloat
    ) -> (frame: CGRect?, role: String, parent: AXUIElement?) {
        var valuesRef: CFArray?
        if AXUIElementCopyMultipleAttributeValues(element, nodeAttributeNames, [], &valuesRef) == .success,
           let values = valuesRef as? [Any],
           values.count == 4
        {
            let frame = makeAppKitFrame(
                point: extractCGPoint(from: values[0] as CFTypeRef),
                size: extractCGSize(from: values[1] as CFTypeRef),
                primaryScreenHeight: primaryScreenHeight
            )
            return (frame, (values[2] as? String) ?? "", extractAXElement(from: values[3] as CFTypeRef))
        }

        // Fallback for apps that reject batched attribute queries.
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        var roleRef: CFTypeRef?
        var parentRef: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef)
        _ = AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef)
        _ = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
        _ = AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parentRef)

        let frame = makeAppKitFrame(
            point: posRef.flatMap(extractCGPoint(from:)),
            size: sizeRef.flatMap(extractCGSize(from:)),
            primaryScreenHeight: primaryScreenHeight
        )
        return (frame, (roleRef as? String) ?? "", parentRef.flatMap(extractAXElement(from:)))
    }

    private static func makeAppKitFrame(
        point: CGPoint?,
        size: CGSize?,
        primaryScreenHeight: CGFloat
    ) -> CGRect? {
        guard let point, let size,
              point.x.isFinite, point.y.isFinite,
              size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0
        else { return nil }
        return ShotCoordinateMath.quartzToAppKit(
            rect: CGRect(origin: point, size: size),
            primaryScreenHeight: primaryScreenHeight
        )
    }

    private static func extractCGPoint(from ref: CFTypeRef) -> CGPoint? {
        guard CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        let axValue = ref as! AXValue
        guard AXValueGetType(axValue) == .cgPoint else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(axValue, .cgPoint, &point) ? point : nil
    }

    private static func extractCGSize(from ref: CFTypeRef) -> CGSize? {
        guard CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        let axValue = ref as! AXValue
        guard AXValueGetType(axValue) == .cgSize else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(axValue, .cgSize, &size) ? size : nil
    }

    private static func extractAXElement(from ref: CFTypeRef) -> AXUIElement? {
        guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }
}
