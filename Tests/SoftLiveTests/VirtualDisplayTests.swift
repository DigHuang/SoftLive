import AppKit
import CoreGraphics
import CoreVideo
import IOSurface
import SwiftUI
import Testing
@testable import SoftLive

@Suite struct VirtualDisplayTests {
    private static func makeDisplay(
        id: CGDirectDisplayID,
        name: String = "Virtual Display",
        pixelWidth: Int = 1440,
        pixelHeight: Int = 900,
        scaleFactor: CGFloat = 1.0,
        frame: CGRect = .zero
    ) -> VirtualDisplayInfo {
        let logicalW = CGFloat(pixelWidth) / max(1, scaleFactor)
        let logicalH = CGFloat(pixelHeight) / max(1, scaleFactor)
        let resolvedFrame = frame == .zero
            ? CGRect(x: 1710, y: 0, width: logicalW, height: logicalH)
            : frame
        return VirtualDisplayInfo(
            id: id,
            name: name,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            logicalWidth: logicalW,
            logicalHeight: logicalH,
            scaleFactor: scaleFactor,
            refreshRate: 60,
            frame: resolvedFrame
        )
    }

    // MARK: - Native Virtual Display Classification

    @Test func classifiesNativeHardwareAndSoftwareVirtualDisplaysAccurately() {
        // Real macOS 26 Apple Silicon Built-in Retina Display ("Color LCD") sample.
        let builtInColorLCD = VirtualDisplayProbeMetadata(
            displayID: 1,
            isBuiltin: true,
            isOnline: true,
            isMirrorSlave: false,
            isVirtualDeviceFlag: false,
            isAirPlayFlag: false,
            isDFRFlag: false,
            caDeviceName: "primary",
            ioDisplayLocation: "IOService:/AppleARMPE/arm-io@10F00000/AppleH16GFamilyIO/disp0@8000000/IOMobileFramebufferShim",
            hasIOGFlags: true,
            vendorNumber: 0x0610,
            modelNumber: 0xA064,
            modeIOFlags: 0x7
        )
        #expect(!VirtualDisplayClassifier.isSoftwareVirtualDisplay(builtInColorLCD))

        // Real macOS 26 CGVirtualDisplay sample (arbitrary user name, no cua-specific heuristics).
        let softwareVirtual = VirtualDisplayProbeMetadata(
            displayID: 17,
            isBuiltin: false,
            isOnline: true,
            isMirrorSlave: false,
            isVirtualDeviceFlag: true,
            isAirPlayFlag: false,
            isDFRFlag: false,
            caDeviceName: "Virtual-13",
            ioDisplayLocation: nil,
            hasIOGFlags: false,
            vendorNumber: 0x0505,
            modelNumber: 0x5678,
            modeIOFlags: 0x0200_0007
        )
        #expect(VirtualDisplayClassifier.isSoftwareVirtualDisplay(softwareVirtual))

        // Physical external monitor (HDMI / DisplayPort / USB-C).
        let externalMonitor = VirtualDisplayProbeMetadata(
            displayID: 2,
            isBuiltin: false,
            isOnline: true,
            isMirrorSlave: false,
            isVirtualDeviceFlag: false,
            isAirPlayFlag: false,
            isDFRFlag: false,
            caDeviceName: "external-0",
            ioDisplayLocation: "IOService:/AppleARMPE/arm-io@10F00000/AppleH16GFamilyIO/dispext0@9000000/IOMobileFramebufferShim",
            hasIOGFlags: true,
            vendorNumber: 0x10AC,
            modelNumber: 0xD0F1,
            modeIOFlags: 0x7
        )
        #expect(!VirtualDisplayClassifier.isSoftwareVirtualDisplay(externalMonitor))

        // AirPlay / Sidecar and Touch Bar DFR must be excluded.
        let airPlay = VirtualDisplayProbeMetadata(
            displayID: 9,
            isBuiltin: false,
            isOnline: true,
            isVirtualDeviceFlag: true,
            isAirPlayFlag: true,
            isDFRFlag: false
        )
        let touchBar = VirtualDisplayProbeMetadata(
            displayID: 10,
            isBuiltin: false,
            isOnline: true,
            isVirtualDeviceFlag: true,
            isAirPlayFlag: false,
            isDFRFlag: true
        )
        #expect(!VirtualDisplayClassifier.isSoftwareVirtualDisplay(airPlay))
        #expect(!VirtualDisplayClassifier.isSoftwareVirtualDisplay(touchBar))

        // Offline and mirror-slave displays must be excluded.
        #expect(!VirtualDisplayClassifier.isSoftwareVirtualDisplay(
            VirtualDisplayProbeMetadata(displayID: 18, isBuiltin: false, isOnline: false, isVirtualDeviceFlag: true)
        ))
        #expect(!VirtualDisplayClassifier.isSoftwareVirtualDisplay(
            VirtualDisplayProbeMetadata(displayID: 19, isBuiltin: false, isOnline: true, isMirrorSlave: true, isVirtualDeviceFlag: true)
        ))

        // Fallback when CoreDisplay_DisplayCreateInfoDictionary is unavailable (`isVirtualDeviceFlag == nil`).
        let fallbackVirtualByMode = VirtualDisplayProbeMetadata(
            displayID: 21,
            isBuiltin: false,
            isOnline: true,
            isVirtualDeviceFlag: nil,
            caDeviceName: nil,
            ioDisplayLocation: nil,
            hasIOGFlags: false,
            modeIOFlags: VirtualDisplayClassifier.virtualModeIOFlagBit | 0x7
        )
        let fallbackPhysical = VirtualDisplayProbeMetadata(
            displayID: 22,
            isBuiltin: false,
            isOnline: true,
            isVirtualDeviceFlag: nil,
            caDeviceName: "external-1",
            ioDisplayLocation: "IOService:/AppleARMPE/dispext1/IOMobileFramebufferShim",
            hasIOGFlags: true,
            modeIOFlags: 0x7
        )
        #expect(VirtualDisplayClassifier.isSoftwareVirtualDisplay(fallbackVirtualByMode))
        #expect(!VirtualDisplayClassifier.isSoftwareVirtualDisplay(fallbackPhysical))
    }

    @Test func resolvesLocalizedProductNamesFromCoreDisplayDictionary() {
        let dict = [
            "en_US": "Workspace Display",
            "zh_CN": "工作区虚拟屏",
        ]
        #expect(VirtualDisplayClassifier.resolveProductName(from: dict, preferredLanguages: ["zh-Hans-CN"]) == "工作区虚拟屏")
        #expect(VirtualDisplayClassifier.resolveProductName(from: dict, preferredLanguages: ["en-US"]) == "Workspace Display")
        #expect(VirtualDisplayClassifier.resolveProductName(from: ["en_US": "Fallback"], preferredLanguages: ["ja-JP"]) == "Fallback")
        #expect(VirtualDisplayClassifier.resolveProductName(from: [:]) == nil)
    }

    // MARK: - Multi-Window Parallel State Machine & Independent Freeze/Teardown

    @Test func managesIndependentParallelWindowsFreezeFrameAndPartialTeardown() {
        let d1 = Self.makeDisplay(id: 101, name: "AgentOne", pixelWidth: 1440, pixelHeight: 900)
        let d2 = Self.makeDisplay(id: 102, name: "AgentTwo", pixelWidth: 1920, pixelHeight: 1080)

        var machine = VirtualDisplayMultiStateMachine()

        // Appearance of virtual displays must NEVER auto-open any desktop window or start streams.
        let removedOnAppear = machine.syncDisplays([d1, d2], isEnabled: true)
        #expect(removedOnAppear.isEmpty)
        #expect(machine.hasVirtualDisplays)
        #expect(!machine.hasOpenWindows)
        #expect(machine.desiredStreams(hasPermission: true).isEmpty)

        // Open both virtual displays concurrently on the desktop.
        let wasOpen1 = machine.openWindow(for: 101, defaultAlwaysOnTop: true, defaultPreset: .standard, defaultOpacity: 1.0, hasPermission: true)
        let wasOpen2 = machine.openWindow(for: 102, defaultAlwaysOnTop: false, defaultPreset: .compact, defaultOpacity: 0.85, hasPermission: true)
        #expect(!wasOpen1)
        #expect(!wasOpen2)
        #expect(machine.openWindows.count == 2)
        #expect(machine.openWindows[101]?.alwaysOnTop == true)
        #expect(machine.openWindows[102]?.alwaysOnTop == false)
        #expect(machine.desiredStreams(hasPermission: true) == [101: .desktopFull, 102: .desktopFull])

        // Re-opening an already-open window returns true (focus/bring-to-front) without disturbing the other window.
        let reopen1 = machine.openWindow(for: 101, defaultAlwaysOnTop: true, defaultPreset: .standard, defaultOpacity: 1.0, hasPermission: true)
        #expect(reopen1)
        #expect(machine.openWindows.count == 2)

        // Freeze Frame (Space) on display 101 stops ONLY display 101's stream; 102 continues 60 fps streaming.
        machine.markStreaming(for: 101)
        machine.markStreaming(for: 102)
        machine.toggleUserPause(for: 101, hasPermission: true)
        #expect(machine.openWindows[101]?.isUserPaused == true)
        #expect(machine.openWindows[101]?.streamState == .pausedByUser)
        #expect(machine.openWindows[102]?.streamState == .streaming)
        #expect(machine.desiredStreams(hasPermission: true) == [102: .desktopFull])

        // Unfreezing display 101 restores its 60 fps stream.
        machine.toggleUserPause(for: 101, hasPermission: true)
        #expect(machine.openWindows[101]?.isUserPaused == false)
        #expect(machine.openWindows[101]?.streamState == .starting)
        #expect(machine.desiredStreams(hasPermission: true) == [101: .desktopFull, 102: .desktopFull])

        // Destroying display 101 removes ONLY 101 and leaves 102 open & streaming undisturbed.
        let removed1 = machine.syncDisplays([d2], isEnabled: true)
        #expect(removed1 == [101])
        #expect(machine.openWindows[101] == nil)
        #expect(machine.openWindows[102]?.streamState == .streaming)
        #expect(machine.desiredStreams(hasPermission: true) == [102: .desktopFull])

        // Destroying all remaining displays resets state completely to zero.
        let removed2 = machine.syncDisplays([], isEnabled: true)
        #expect(removed2 == [102])
        #expect(!machine.hasVirtualDisplays)
        #expect(!machine.hasOpenWindows)
        #expect(!machine.isPopoverOpen)
        #expect(machine.desiredStreams(hasPermission: true).isEmpty)
    }

    // MARK: - Popover Thumbnail Stream Sharing & Automatic Recycling

    @Test func sharesDesktopStreamsWithPopoverAndRecyclesThumbnailStreamsOnDismiss() {
        let d1 = Self.makeDisplay(id: 201, name: "AgentOne", pixelWidth: 1440, pixelHeight: 900)
        let d2 = Self.makeDisplay(id: 202, name: "AgentTwo", pixelWidth: 1920, pixelHeight: 1080)

        // Verify thumbnail profile downscales cleanly while desktop profile stays 1:1 native.
        let thumbDims1 = VirtualDisplayStreamProfile.popoverThumbnail.captureDimensions(for: d1)
        let fullDims1 = VirtualDisplayStreamProfile.desktopFull.captureDimensions(for: d1)
        #expect(thumbDims1 == (640, 400))
        #expect(fullDims1 == (1440, 900))
        #expect(VirtualDisplayStreamProfile.popoverThumbnail.fps == 18)
        #expect(VirtualDisplayStreamProfile.popoverThumbnail.queueDepth == 2)
        #expect(VirtualDisplayStreamProfile.desktopFull.fps == 60)
        #expect(VirtualDisplayStreamProfile.desktopFull.queueDepth == 3)

        var machine = VirtualDisplayMultiStateMachine()
        machine.syncDisplays([d1, d2], isEnabled: true)

        // Opening Popover with no desktop windows starts lightweight thumbnails for both displays.
        machine.setPopoverOpen(true, hasPermission: true)
        #expect(machine.desiredStreams(hasPermission: true) == [201: .popoverThumbnail, 202: .popoverThumbnail])

        // Closing Popover immediately drops all thumbnail-only streams -> 0 streams.
        machine.setPopoverOpen(false, hasPermission: true)
        #expect(machine.desiredStreams(hasPermission: true).isEmpty)

        // Open display 201 on desktop, then open Popover:
        // 201 MUST share its single `.desktopFull` stream (no duplicate stream), while 202 runs `.popoverThumbnail`.
        machine.openWindow(for: 201, defaultAlwaysOnTop: true, defaultPreset: .standard, defaultOpacity: 1.0, hasPermission: true)
        machine.setPopoverOpen(true, hasPermission: true)
        #expect(machine.desiredStreams(hasPermission: true) == [201: .desktopFull, 202: .popoverThumbnail])

        // Closing Popover recycles 202's thumbnail stream while keeping 201's desktop stream intact.
        machine.setPopoverOpen(false, hasPermission: true)
        #expect(machine.desiredStreams(hasPermission: true) == [201: .desktopFull])

        // Without Screen Recording permission, no streams are started.
        machine.setPopoverOpen(true, hasPermission: false)
        #expect(machine.desiredStreams(hasPermission: false).isEmpty)

        // Occlusion & screen lock pause streams while keeping windows open; unlock resumes.
        machine.setPopoverOpen(false, hasPermission: true)
        machine.markStreaming(for: 201)
        machine.openWindows[201]?.isOccluded = true
        machine.handleOcclusionTimeout(for: 201)
        #expect(machine.openWindows[201]?.streamState == .pausedForOcclusion)
        #expect(machine.desiredStreams(hasPermission: true).isEmpty)

        machine.handleWindowBecameVisible(for: 201, hasPermission: true)
        #expect(machine.desiredStreams(hasPermission: true) == [201: .desktopFull])

        machine.handleScreenLocked()
        #expect(machine.desiredStreams(hasPermission: true).isEmpty)
        machine.handleScreenUnlocked(hasPermission: true)
        #expect(machine.desiredStreams(hasPermission: true) == [201: .desktopFull])

        // Expected teardown stop filter suppresses normal display removal and intentional stop.
        #expect(
            VirtualDisplayMultiStateMachine.isExpectedTeardownStop(
                stoppedDisplayID: 201,
                remainingOnlineVirtualIDs: [202],
                desiredStreamIDs: [201],
                isIntentionalStop: false
            )
        )
        #expect(
            VirtualDisplayMultiStateMachine.isExpectedTeardownStop(
                stoppedDisplayID: 201,
                remainingOnlineVirtualIDs: [201],
                desiredStreamIDs: [],
                isIntentionalStop: false
            )
        )
        #expect(
            !VirtualDisplayMultiStateMachine.isExpectedTeardownStop(
                stoppedDisplayID: 201,
                remainingOnlineVirtualIDs: [201],
                desiredStreamIDs: [201],
                isIntentionalStop: false
            )
        )
    }

    // MARK: - DeskPad Cursor-in-Virtual-Display Geometric Hit Testing

    @Test func hitTestsGlobalCursorAcrossPhysicalAndMultipleVirtualDisplays() {
        let physicalMain = CGRect(x: 0, y: 0, width: 1710, height: 1107)
        let virtualRight = Self.makeDisplay(
            id: 301,
            name: "RightVirtual",
            pixelWidth: 1440,
            pixelHeight: 900,
            frame: CGRect(x: 1710, y: 100, width: 1440, height: 900)
        )
        let virtualLeft = Self.makeDisplay(
            id: 302,
            name: "LeftVirtual",
            pixelWidth: 1920,
            pixelHeight: 1080,
            frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        )

        let virtuals = [virtualRight, virtualLeft]
        let physicals = [physicalMain]

        // Cursor on physical main display -> nil.
        #expect(VirtualDisplayCursorHitTest.displayID(containing: CGPoint(x: 850, y: 500), virtualDisplays: virtuals, physicalFrames: physicals) == nil)
        #expect(VirtualDisplayCursorHitTest.displayID(containing: CGPoint(x: 1709.5, y: 400), virtualDisplays: virtuals, physicalFrames: physicals) == nil)

        // Cursor crossing into right virtual display -> 301.
        #expect(VirtualDisplayCursorHitTest.displayID(containing: CGPoint(x: 1710, y: 100), virtualDisplays: virtuals, physicalFrames: physicals) == 301)
        #expect(VirtualDisplayCursorHitTest.displayID(containing: CGPoint(x: 2400, y: 500), virtualDisplays: virtuals, physicalFrames: physicals) == 301)

        // Cursor crossing into left virtual display -> 302.
        #expect(VirtualDisplayCursorHitTest.displayID(containing: CGPoint(x: -10, y: 540), virtualDisplays: virtuals, physicalFrames: physicals) == 302)
        #expect(VirtualDisplayCursorHitTest.displayID(containing: CGPoint(x: -1920, y: 0), virtualDisplays: virtuals, physicalFrames: physicals) == 302)

        // Cursor in dead space outside all displays -> nil.
        #expect(VirtualDisplayCursorHitTest.displayID(containing: CGPoint(x: 2000, y: 50), virtualDisplays: virtuals, physicalFrames: physicals) == nil)
        #expect(VirtualDisplayCursorHitTest.displayID(containing: CGPoint(x: 5000, y: 5000), virtualDisplays: virtuals, physicalFrames: physicals) == nil)
    }

    // MARK: - 1:1 Sizing, Multi-Window Cascade, Frame Persistence & Physical Clamping

    @Test func computesExactOneToOneSizingCascadeLayoutSavedFramesAndPhysicalClamping() throws {
        let suiteName = "dev.softlive.vd.frames.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let retinaHostFrame = CGRect(x: 0, y: 0, width: 1710, height: 1080)
        let virtual1440x900 = CGSize(width: 1440, height: 900)

        // 1:1 physical pixel sizing on 2x Retina and 1x external host.
        let pixelExactRetina = VirtualDisplayPreviewLayout.previewSize(
            for: .pixelExact,
            virtualPixelSize: virtual1440x900,
            hostScaleFactor: 2.0,
            physicalVisibleFrame: retinaHostFrame
        )
        #expect(pixelExactRetina == CGSize(width: 720, height: 450))

        let pixelExactNonRetina = VirtualDisplayPreviewLayout.previewSize(
            for: .pixelExact,
            virtualPixelSize: virtual1440x900,
            hostScaleFactor: 1.0,
            physicalVisibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1055)
        )
        #expect(pixelExactNonRetina == CGSize(width: 1440, height: 900))

        // Multi-window initial cascade staggers simultaneous windows cleanly inside physical screen.
        let f0 = VirtualDisplayPreviewLayout.defaultFrame(size: pixelExactRetina, in: retinaHostFrame, cascadeIndex: 0)
        let f1 = VirtualDisplayPreviewLayout.defaultFrame(size: pixelExactRetina, in: retinaHostFrame, cascadeIndex: 1)
        let f2 = VirtualDisplayPreviewLayout.defaultFrame(size: pixelExactRetina, in: retinaHostFrame, cascadeIndex: 2)
        #expect(f0.origin != f1.origin)
        #expect(f1.origin != f2.origin)
        #expect(f1.minX < f0.minX && f1.minY > f0.minY)
        #expect(retinaHostFrame.contains(f0))
        #expect(retinaHostFrame.contains(f1))
        #expect(retinaHostFrame.contains(f2))

        // Per-display remembered frame persistence + anti-hall-of-mirrors physical screen clamping.
        let store = VirtualDisplayFrameStore(defaults: defaults)
        let d1 = Self.makeDisplay(id: 401, name: "AgentOne", pixelWidth: 1440, pixelHeight: 900)
        let remembered = CGRect(x: 120, y: 240, width: 640, height: 400)
        store.saveFrame(remembered, forKey: d1.storageKey)

        let reloaded = VirtualDisplayFrameStore(defaults: defaults).savedFrame(forKey: d1.storageKey)
        #expect(reloaded?.cgRect == remembered)

        let restored = VirtualDisplayPreviewLayout.resolvedInitialFrame(
            for: d1,
            savedFrame: reloaded,
            preset: .standard,
            hostScaleFactor: 2.0,
            physicalVisibleFrames: [retinaHostFrame],
            preferredPhysicalFrame: retinaHostFrame
        )
        #expect(restored == remembered)

        // Saved frame that ended up on a virtual display is strictly clamped back onto physical screens.
        let badSaved = VirtualDisplaySavedFrame(rect: CGRect(x: -1100, y: 300, width: 640, height: 400))
        let clampedRestored = VirtualDisplayPreviewLayout.resolvedInitialFrame(
            for: d1,
            savedFrame: badSaved,
            preset: .standard,
            hostScaleFactor: 2.0,
            physicalVisibleFrames: [retinaHostFrame],
            preferredPhysicalFrame: retinaHostFrame
        )
        #expect(retinaHostFrame.contains(clampedRestored))

        // Physical screen filter strictly strips virtual display IDs.
        let physicalOnly = VirtualDisplayPreviewLayout.physicalScreens(
            from: [
                .init(displayID: 1, visibleFrame: retinaHostFrame, backingScaleFactor: 2.0),
                .init(displayID: 401, visibleFrame: CGRect(x: -1440, y: 0, width: 1440, height: 900), backingScaleFactor: 1.0),
            ],
            virtualDisplayIDs: [401]
        )
        #expect(physicalOnly.map(\.displayID) == [1])
    }

    // MARK: - Zero-Copy IOSurface & Fallback CGImage Frame Extraction

    @Test func extractsZeroCopyIOSurfaceAndFallbackCGImageFromPixelBuffers() throws {
        var ioSurfaceBuffer: CVPixelBuffer?
        let ioAttrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:]]
        let ioStatus = CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            36,
            kCVPixelFormatType_32BGRA,
            ioAttrs as CFDictionary,
            &ioSurfaceBuffer
        )
        #expect(ioStatus == kCVReturnSuccess)
        let surfacePB = try #require(ioSurfaceBuffer)
        let surfaceFrame = try #require(VirtualDisplayFrame.make(from: surfacePB))
        #expect(surfaceFrame.pixelWidth == 64)
        #expect(surfaceFrame.pixelHeight == 36)
        #expect(surfaceFrame.contents is IOSurface)

        var cpuBuffer: CVPixelBuffer?
        let cpuStatus = CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            36,
            kCVPixelFormatType_32BGRA,
            nil,
            &cpuBuffer
        )
        #expect(cpuStatus == kCVReturnSuccess)
        let plainPB = try #require(cpuBuffer)
        let fallbackFrame = try #require(VirtualDisplayFrame.make(from: plainPB))
        #expect(fallbackFrame.pixelWidth == 64)
        #expect(fallbackFrame.pixelHeight == 36)
        #expect(CFGetTypeID(fallbackFrame.contents) == CGImage.typeID)
    }

    // MARK: - Status Bar Popover, AppMenu, Preferences & Control Center Integration

    @Test func statusBarPopoverAppMenuAndZeroPermissionPromptOnDetectionWorkCleanly() throws {
        let suiteName = "dev.softlive.vd.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            L10n.language = .system
        }

        let prefs = Preferences(defaults: defaults)
        var simulatedDisplays: [VirtualDisplayInfo] = []
        let permissionGranted = false
        var permissionRequestCount = 0

        let vdMonitor = VirtualDisplayMonitor(
            preferences: prefs,
            frameStore: VirtualDisplayFrameStore(defaults: defaults),
            probeDisplays: { simulatedDisplays },
            permissionChecker: { permissionGranted },
            permissionRequester: {
                permissionRequestCount += 1
                return permissionGranted
            }
        )
        let statusBar = VirtualDisplayStatusBar(monitor: vdMonitor, preferences: prefs)
        let playback = PlaybackModel()
        let appMenu = AppMenu(model: playback, preferences: prefs, virtualDisplayMonitor: vdMonitor)

        // Initially: 0 virtual displays -> status bar removed, AppMenu has no virtual display item.
        #expect(!statusBar.isStatusItemVisible)
        #expect(permissionRequestCount == 0)
        appMenu.menuNeedsUpdate(appMenu.menu)
        let baseItemCount = appMenu.menu.items.count

        // Virtual display appears -> preview stays closed, ZERO permission prompts.
        let d1 = Self.makeDisplay(id: 501, name: "AgentOne", pixelWidth: 1440, pixelHeight: 900)
        let d2 = Self.makeDisplay(id: 502, name: "AgentTwo", pixelWidth: 1920, pixelHeight: 1080)
        simulatedDisplays = [d1]
        vdMonitor.refreshDisplaysImmediately()
        #expect(vdMonitor.hasVirtualDisplays)
        #expect(!vdMonitor.hasOpenPreviews)
        #expect(permissionRequestCount == 0)

        // Opening Popover does NOT trigger a TCC permission prompt either.
        vdMonitor.setPopoverOpen(true)
        #expect(vdMonitor.isPopoverOpen)
        #expect(permissionRequestCount == 0)
        vdMonitor.setPopoverOpen(false)
        #expect(!vdMonitor.isPopoverOpen)

        appMenu.menuNeedsUpdate(appMenu.menu)
        #expect(appMenu.menu.items.count == baseItemCount + 2) // separator + virtual display preview item

        // Explicitly popping out a desktop window requests permission on demand.
        vdMonitor.openPreview(for: 501)
        #expect(permissionRequestCount == 1)
        #expect(vdMonitor.isPreviewOpen(for: 501))
        #expect(vdMonitor.streamState(for: 501) == .needsPermission)

        // Second virtual display arrives -> AppMenu upgrades to submenu with Hide All when any open.
        simulatedDisplays.append(d2)
        vdMonitor.refreshDisplaysImmediately()
        appMenu.menuNeedsUpdate(appMenu.menu)
        let vdSubmenuItem = appMenu.menu.items.first { $0.submenu != nil && $0.submenu?.items.count == 4 }
        #expect(vdSubmenuItem != nil)

        // Render VirtualDisplayPopoverView bilingually in both permission states.
        vdMonitor.setPopoverOpen(true)
        for lang in [AppLanguage.zhHans, .en] {
            prefs.language = lang
            let popoverHost = NSHostingView(
                rootView: VirtualDisplayPopoverView(
                    monitor: vdMonitor,
                    onPopOut: { _ in },
                    onOpenSettings: {}
                )
            )
            popoverHost.frame = NSRect(origin: .zero, size: VirtualDisplayPopoverView.panelSize)
            popoverHost.layoutSubtreeIfNeeded()
            let rep = try #require(popoverHost.bitmapImageRepForCachingDisplay(in: popoverHost.bounds))
            popoverHost.cacheDisplay(in: popoverHost.bounds, to: rep)
            #expect(rep.pixelsWide >= Int(VirtualDisplayPopoverView.panelSize.width))
        }
        vdMonitor.setPopoverOpen(false)

        // All virtual displays removed -> all windows close and AppMenu returns to baseline.
        simulatedDisplays = []
        vdMonitor.refreshDisplaysImmediately()
        #expect(!vdMonitor.hasVirtualDisplays)
        #expect(!vdMonitor.hasOpenPreviews)
        #expect(!vdMonitor.isPopoverOpen)
        appMenu.menuNeedsUpdate(appMenu.menu)
        #expect(appMenu.menu.items.count == baseItemCount)
    }

    @Test func persistsPreferencesVerifiesControlCenterTabShortcutsAndPureMonitorTab() throws {
        let suiteName = "dev.softlive.vd.prefs.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            L10n.language = .system
        }

        let prefs = Preferences(defaults: defaults)
        #expect(prefs.enablesVirtualDisplayMonitor)
        #expect(prefs.virtualDisplayAlwaysOnTop)
        #expect(prefs.virtualDisplayPreviewPreset == .standard)
        #expect(prefs.virtualDisplayPreviewOpacity == 1.0)

        prefs.enablesVirtualDisplayMonitor = false
        prefs.virtualDisplayAlwaysOnTop = false
        prefs.virtualDisplayPreviewPreset = .pixelExact
        prefs.virtualDisplayPreviewOpacity = 0.7

        let reloaded = Preferences(defaults: defaults)
        #expect(!reloaded.enablesVirtualDisplayMonitor)
        #expect(!reloaded.virtualDisplayAlwaysOnTop)
        #expect(reloaded.virtualDisplayPreviewPreset == .pixelExact)
        #expect(abs(reloaded.virtualDisplayPreviewOpacity - 0.7) < 0.001)

        let displays = [
            Self.makeDisplay(id: 301, name: "Desk A"),
            Self.makeDisplay(id: 302, name: "Desk B", pixelWidth: 1920, pixelHeight: 1080),
        ]
        let entries = VirtualDisplayStatusBar.menuEntries(
            displays: displays,
            openDisplayIDs: [302],
            onShowPopover: {},
            onToggleDisplay: { _ in },
            onHideAll: {},
            onOpenSettings: {}
        )
        let builtMenu = FrostDropdownLayout.buildMenu(entries: entries, font: nil)
        #expect(builtMenu.items.contains { $0.title.contains("Desk B") && $0.state == .on })

        // Verify top-level Control Center Virtual Display tab metadata and Window menu shortcuts (⌘1–6).
        #expect(ControlCenterSection.navigationTabs == [.player, .monitor, .cleaner, .shot, .virtualDisplay])
        #expect(ControlCenterSection.allCases == [.player, .monitor, .cleaner, .shot, .virtualDisplay, .about])
        #expect(ControlCenterSection.virtualDisplay.icon == "display")

        L10n.language = .zhHans
        #expect(ControlCenterSection.virtualDisplay.title == "虚拟屏")
        L10n.language = .en
        #expect(ControlCenterSection.virtualDisplay.title == "Virtual Display")

        var shortcutOpenedSection: ControlCenterSection?
        let mainMenuOwner = AppMenu(model: PlaybackModel(), preferences: reloaded) { section in
            shortcutOpenedSection = section
        }
        let mainMenu = mainMenuOwner.makeMainMenu()
        let windowSubmenu = try #require(mainMenu.items.last?.submenu)
        let sectionShortcutItems = windowSubmenu.items.filter { ["1", "2", "3", "4", "5", "6"].contains($0.keyEquivalent) }
        #expect(sectionShortcutItems.count == 6)
        let vdShortcutItem = try #require(sectionShortcutItems.first { $0.keyEquivalent == "5" })
        #expect(vdShortcutItem.title == "Virtual Display")
        let aboutShortcutItem = try #require(sectionShortcutItems.first { $0.keyEquivalent == "6" })
        #expect(aboutShortcutItem.title == "About")
        _ = vdShortcutItem.target?.perform(vdShortcutItem.action, with: vdShortcutItem)
        #expect(shortcutOpenedSection == .virtualDisplay)

        // Confirm Monitor tab remains pure regardless of virtual display state.
        reloaded.enablesVirtualDisplayMonitor = true
        let systemMonitor = SystemMonitor(preferences: reloaded)
        var simulatedOnline: [VirtualDisplayInfo] = []
        let vdMonitor = VirtualDisplayMonitor(
            preferences: reloaded,
            frameStore: VirtualDisplayFrameStore(defaults: defaults),
            probeDisplays: { simulatedOnline },
            permissionChecker: { false }
        )
        let state = ControlCenterState()
        state.isOpen = true
        state.windowSize = ControlCenterWindow.minWindowSize

        state.selectedSection = .monitor
        reloaded.language = .zhHans
        let monitorHostA = NSHostingView(
            rootView: ControlCenterView(
                model: PlaybackModel(),
                monitor: systemMonitor,
                virtualDisplayMonitor: vdMonitor,
                preferences: reloaded,
                state: state
            )
        )
        monitorHostA.frame = NSRect(origin: .zero, size: ControlCenterWindow.minWindowSize)
        monitorHostA.layoutSubtreeIfNeeded()
        let monitorRepA = try #require(monitorHostA.bitmapImageRepForCachingDisplay(in: monitorHostA.bounds))
        monitorHostA.cacheDisplay(in: monitorHostA.bounds, to: monitorRepA)

        simulatedOnline = displays
        vdMonitor.refreshDisplaysImmediately()
        let monitorHostB = NSHostingView(
            rootView: ControlCenterView(
                model: PlaybackModel(),
                monitor: systemMonitor,
                virtualDisplayMonitor: vdMonitor,
                preferences: reloaded,
                state: state
            )
        )
        monitorHostB.frame = NSRect(origin: .zero, size: ControlCenterWindow.minWindowSize)
        monitorHostB.layoutSubtreeIfNeeded()
        let monitorRepB = try #require(monitorHostB.bitmapImageRepForCachingDisplay(in: monitorHostB.bounds))
        monitorHostB.cacheDisplay(in: monitorHostB.bounds, to: monitorRepB)
        #expect(monitorRepA.tiffRepresentation == monitorRepB.tiffRepresentation)

        // Render Virtual Display tab in both languages across empty, online (with one open/paused), and disabled states.
        state.selectedSection = .virtualDisplay
        for lang in [AppLanguage.zhHans, .en] {
            reloaded.language = lang
            for scenario in 0..<3 {
                switch scenario {
                case 0:
                    reloaded.enablesVirtualDisplayMonitor = true
                    simulatedOnline = []
                case 1:
                    reloaded.enablesVirtualDisplayMonitor = true
                    simulatedOnline = displays
                default:
                    reloaded.enablesVirtualDisplayMonitor = false
                    simulatedOnline = []
                }
                vdMonitor.refreshDisplaysImmediately()
                let host = NSHostingView(
                    rootView: ControlCenterView(
                        model: PlaybackModel(),
                        monitor: systemMonitor,
                        virtualDisplayMonitor: vdMonitor,
                        preferences: reloaded,
                        state: state
                    )
                )
                host.frame = NSRect(origin: .zero, size: ControlCenterWindow.minWindowSize)
                host.layoutSubtreeIfNeeded()
                let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                #expect(rep.pixelsWide >= Int(ControlCenterWindow.minWindowSize.width))
            }
        }
    }

    @Test func nativeProbeExcludesBuiltInDisplayAndMatchesRequestedLiveVirtualDisplay() {
        let mainID = CGMainDisplayID()
        let detected = VirtualDisplayMonitor.probeOnlineVirtualDisplays()
        if CGDisplayIsBuiltin(mainID) != 0 {
            #expect(!detected.contains { $0.id == mainID })
        }
        if let expectedName = ProcessInfo.processInfo.environment["SOFTLIVE_EXPECT_VIRTUAL_DISPLAY_NAME"] {
            #expect(detected.contains { $0.name == expectedName && $0.pixelWidth == 1440 && $0.pixelHeight == 900 })
        }
    }
}
