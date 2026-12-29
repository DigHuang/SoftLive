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
        scaleFactor: CGFloat = 1.0
    ) -> VirtualDisplayInfo {
        VirtualDisplayInfo(
            id: id,
            name: name,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            logicalWidth: CGFloat(pixelWidth) / max(1, scaleFactor),
            logicalHeight: CGFloat(pixelHeight) / max(1, scaleFactor),
            scaleFactor: scaleFactor,
            refreshRate: 60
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

        // AirPlay / Sidecar must be excluded.
        let airPlay = VirtualDisplayProbeMetadata(
            displayID: 9,
            isBuiltin: false,
            isOnline: true,
            isVirtualDeviceFlag: true,
            isAirPlayFlag: true,
            isDFRFlag: false
        )
        #expect(!VirtualDisplayClassifier.isSoftwareVirtualDisplay(airPlay))

        // Touch Bar / DFR must be excluded.
        let touchBar = VirtualDisplayProbeMetadata(
            displayID: 10,
            isBuiltin: false,
            isOnline: true,
            isVirtualDeviceFlag: true,
            isAirPlayFlag: false,
            isDFRFlag: true
        )
        #expect(!VirtualDisplayClassifier.isSoftwareVirtualDisplay(touchBar))

        // Offline and mirror-slave displays must be excluded.
        let offline = VirtualDisplayProbeMetadata(
            displayID: 18,
            isBuiltin: false,
            isOnline: false,
            isVirtualDeviceFlag: true
        )
        let mirrorSlave = VirtualDisplayProbeMetadata(
            displayID: 19,
            isBuiltin: false,
            isOnline: true,
            isMirrorSlave: true,
            isVirtualDeviceFlag: true
        )
        #expect(!VirtualDisplayClassifier.isSoftwareVirtualDisplay(offline))
        #expect(!VirtualDisplayClassifier.isSoftwareVirtualDisplay(mirrorSlave))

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

    // MARK: - State Machine, Auto-Pause & Teardown Error Filtering

    @Test func neverAutoOpensPreviewAndHandlesMultiDisplayAndTeardownCleanly() {
        let d1 = Self.makeDisplay(id: 101, name: "Virtual A", pixelWidth: 1440, pixelHeight: 900)
        let d2 = Self.makeDisplay(id: 102, name: "Virtual B", pixelWidth: 1920, pixelHeight: 1080)

        var state = VirtualDisplayStateTransition()

        // Appearance of virtual displays must NEVER auto-open the preview window.
        let appearEffect = state.syncDisplays([d1, d2], isEnabled: true)
        #expect(appearEffect == .none)
        #expect(state.hasVirtualDisplays)
        #expect(!state.isPreviewOpen)
        #expect(state.selectedDisplayID == 101)
        #expect(state.streamState == .idle)

        // Opening without Screen Recording permission enters `.needsPermission`.
        let deniedEffect = state.openPreview(hasPermission: false)
        #expect(deniedEffect == .stopStreamAndClearFrame)
        #expect(state.isPreviewOpen)
        #expect(state.streamState == .needsPermission)

        // Opening with permission starts streaming the selected virtual display.
        let openEffect = state.openPreview(hasPermission: true)
        #expect(openEffect == .startStream(101))
        #expect(state.isPreviewOpen)
        #expect(state.streamState == .starting)
        state.streamState = .streaming

        // Switching to the second virtual display retargets the stream.
        let switchEffect = state.selectDisplay(102, hasPermission: true)
        #expect(switchEffect == .startStream(102))
        #expect(state.selectedDisplayID == 102)
        state.streamState = .streaming

        // Removing the active display while another remains retargets to the remaining display.
        let dropSecondEffect = state.syncDisplays([d1], isEnabled: true)
        #expect(dropSecondEffect == .startStream(101))
        #expect(state.selectedDisplayID == 101)
        #expect(state.isPreviewOpen)

        // Removing all virtual displays closes preview and resets everything to idle.
        let dropAllEffect = state.syncDisplays([], isEnabled: true)
        #expect(dropAllEffect == .closePreviewAndClearAll)
        #expect(!state.hasVirtualDisplays)
        #expect(!state.isPreviewOpen)
        #expect(state.selectedDisplayID == nil)
        #expect(state.streamState == .idle)
    }

    @Test func handlesOcclusionPauseScreenLockAndTeardownErrorFiltering() {
        let d1 = Self.makeDisplay(id: 201, name: "Virtual A")
        var state = VirtualDisplayStateTransition()
        _ = state.syncDisplays([d1], isEnabled: true)
        _ = state.openPreview(hasPermission: true)
        state.streamState = .streaming

        // Occlusion timeout stops stream while keeping the last frame intact.
        state.isOccluded = true
        let pauseEffect = state.handleOcclusionTimeout()
        #expect(pauseEffect == .pauseStreamKeepFrame)
        #expect(state.streamState == .pausedForOcclusion)

        // Uncovering resumes the stream seamlessly.
        let resumeEffect = state.handleBecameVisible(hasPermission: true)
        #expect(resumeEffect == .startStream(201))
        #expect(state.streamState == .starting)
        state.streamState = .streaming

        // Screen lock pauses immediately; unlock resumes only when not occluded.
        let lockEffect = state.handleScreenLocked()
        #expect(lockEffect == .pauseStreamKeepFrame)
        #expect(state.streamState == .pausedForOcclusion)

        state.isOccluded = true
        #expect(state.handleScreenUnlocked(hasPermission: true) == .none)
        #expect(state.streamState == .pausedForOcclusion)

        #expect(state.handleBecameVisible(hasPermission: true) == .startStream(201))

        // didStopWithError filtering: suppress normal teardown stops, keep genuine mid-session errors.
        #expect(
            VirtualDisplayStateTransition.isExpectedTeardownStop(
                stoppedDisplayID: 201,
                remainingOnlineVirtualIDs: [],
                isPreviewOpen: true,
                isIntentionalStop: false
            )
        )
        #expect(
            VirtualDisplayStateTransition.isExpectedTeardownStop(
                stoppedDisplayID: 201,
                remainingOnlineVirtualIDs: [201],
                isPreviewOpen: false,
                isIntentionalStop: false
            )
        )
        #expect(
            VirtualDisplayStateTransition.isExpectedTeardownStop(
                stoppedDisplayID: 201,
                remainingOnlineVirtualIDs: [201],
                isPreviewOpen: true,
                isIntentionalStop: true
            )
        )
        #expect(
            !VirtualDisplayStateTransition.isExpectedTeardownStop(
                stoppedDisplayID: 201,
                remainingOnlineVirtualIDs: [201],
                isPreviewOpen: true,
                isIntentionalStop: false
            )
        )
    }

    // MARK: - 1:1 Pixel Sizing, Aspect Ratio & Anti-Hall-of-Mirrors Clamping

    @Test func computesExactOneToOnePhysicalPixelSizingAndPreservesAspectRatio() {
        let retinaHostFrame = CGRect(x: 0, y: 0, width: 1710, height: 1080)
        let virtual1440x900 = CGSize(width: 1440, height: 900)

        // On a 2x Retina host, 1440x900 virtual pixels map 1:1 to 720x450 points.
        let pixelExactRetina = VirtualDisplayPreviewLayout.previewSize(
            for: .pixelExact,
            virtualPixelSize: virtual1440x900,
            hostScaleFactor: 2.0,
            physicalVisibleFrame: retinaHostFrame
        )
        #expect(pixelExactRetina == CGSize(width: 720, height: 450))

        // On a 1x external monitor, 1440x900 virtual pixels map 1:1 to 1440x900 points when it fits.
        let nonRetinaHostFrame = CGRect(x: 0, y: 0, width: 1920, height: 1055)
        let pixelExactNonRetina = VirtualDisplayPreviewLayout.previewSize(
            for: .pixelExact,
            virtualPixelSize: virtual1440x900,
            hostScaleFactor: 1.0,
            physicalVisibleFrame: nonRetinaHostFrame
        )
        #expect(pixelExactNonRetina == CGSize(width: 1440, height: 900))

        // Oversized 4K virtual display on a smaller 1x host clamps proportionally while preserving 16:9.
        let clamped4K = VirtualDisplayPreviewLayout.previewSize(
            for: .pixelExact,
            virtualPixelSize: CGSize(width: 3840, height: 2160),
            hostScaleFactor: 1.0,
            physicalVisibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
        #expect(clamped4K.width <= 1440)
        #expect(clamped4K.height <= 900)
        #expect(abs((clamped4K.width / clamped4K.height) - (16.0 / 9.0)) < 0.02)

        // Compact preset is smaller than Standard preset, and both preserve aspect ratio.
        let compact = VirtualDisplayPreviewLayout.previewSize(
            for: .compact,
            virtualPixelSize: virtual1440x900,
            hostScaleFactor: 2.0,
            physicalVisibleFrame: retinaHostFrame
        )
        let standard = VirtualDisplayPreviewLayout.previewSize(
            for: .standard,
            virtualPixelSize: virtual1440x900,
            hostScaleFactor: 2.0,
            physicalVisibleFrame: retinaHostFrame
        )
        #expect(compact.width < standard.width)
        #expect(abs((compact.width / compact.height) - 1.6) < 0.02)
        #expect(abs((standard.width / standard.height) - 1.6) < 0.02)
    }

    @Test func clampsPreviewStrictlyToPhysicalScreensPreventingHallOfMirrors() {
        let physicalBuiltIn = VirtualDisplayPreviewLayout.ScreenDescriptor(
            displayID: 1,
            visibleFrame: CGRect(x: 0, y: 0, width: 1710, height: 1069),
            backingScaleFactor: 2.0
        )
        let virtualScreen = VirtualDisplayPreviewLayout.ScreenDescriptor(
            displayID: 17,
            visibleFrame: CGRect(x: -1440, y: 207, width: 1440, height: 900),
            backingScaleFactor: 1.0
        )

        let physicalOnly = VirtualDisplayPreviewLayout.physicalScreens(
            from: [physicalBuiltIn, virtualScreen],
            virtualDisplayIDs: [17]
        )
        #expect(physicalOnly.map(\.displayID) == [1])

        // Simulate user dragging the preview panel onto the virtual screen at x = -1100.
        let draggedOntoVirtual = CGRect(x: -1100, y: 400, width: 720, height: 450)
        let clamped = VirtualDisplayPreviewLayout.clampToPhysicalScreens(
            draggedOntoVirtual,
            physicalVisibleFrames: physicalOnly.map(\.visibleFrame)
        )
        #expect(physicalBuiltIn.visibleFrame.contains(clamped))
        #expect(!virtualScreen.visibleFrame.intersects(clamped))
    }

    // MARK: - Zero-Copy IOSurface & Fallback CGImage Frame Extraction

    @Test func extractsZeroCopyIOSurfaceAndFallbackCGImageFromPixelBuffers() throws {
        var ioSurfaceBuffer: CVPixelBuffer?
        let ioAttrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:],
        ]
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

        // Plain CPU pixel buffer without IOSurface triggers VTCreateCGImageFromCVPixelBuffer fallback.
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

    // MARK: - Monitor, Status Bar, AppMenu, Preferences & Control Center Integration

    @Test func dynamicStatusBarAndAppMenuFollowOnlineVirtualDisplaysWithoutPermissionPrompts() throws {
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

        // Virtual display appears -> status bar appears, preview stays closed, ZERO permission prompts.
        simulatedDisplays = [Self.makeDisplay(id: 501, name: "Lab Virtual", pixelWidth: 1440, pixelHeight: 900)]
        vdMonitor.refreshDisplaysImmediately()
        #expect(vdMonitor.hasVirtualDisplays)
        #expect(!vdMonitor.isPreviewOpen)
        #expect(permissionRequestCount == 0)

        appMenu.menuNeedsUpdate(appMenu.menu)
        #expect(appMenu.menu.items.count == baseItemCount + 2) // separator + virtual display preview item

        // User explicitly clicks to open preview -> requests permission on demand and enters needsPermission.
        vdMonitor.togglePreview()
        #expect(permissionRequestCount == 1)
        #expect(vdMonitor.isPreviewOpen)
        #expect(vdMonitor.streamState == .needsPermission)

        // Second virtual display arrives -> AppMenu upgrades to submenu.
        simulatedDisplays.append(Self.makeDisplay(id: 502, name: "Lab Virtual 2", pixelWidth: 1920, pixelHeight: 1080))
        vdMonitor.refreshDisplaysImmediately()
        appMenu.menuNeedsUpdate(appMenu.menu)
        let vdMenuItem = appMenu.menu.items.first { $0.submenu != nil && $0.submenu?.items.count == 4 }
        #expect(vdMenuItem != nil)

        // All virtual displays removed -> preview closes immediately and AppMenu returns to baseline.
        simulatedDisplays = []
        vdMonitor.refreshDisplaysImmediately()
        #expect(!vdMonitor.hasVirtualDisplays)
        #expect(!vdMonitor.isPreviewOpen)
        #expect(vdMonitor.streamState == .idle)
        appMenu.menuNeedsUpdate(appMenu.menu)
        #expect(appMenu.menu.items.count == baseItemCount)
    }

    @Test func persistsPreferencesAndBuildsStatusBarMenuAndRendersMonitorControlCenter() throws {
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

        // Status bar context menu builds cleanly for multi-display mode.
        let displays = [
            Self.makeDisplay(id: 301, name: "Desk A"),
            Self.makeDisplay(id: 302, name: "Desk B", pixelWidth: 1920, pixelHeight: 1080),
        ]
        let entries = VirtualDisplayStatusBar.menuEntries(
            displays: displays,
            selectedDisplayID: 302,
            isPreviewOpen: true,
            alwaysOnTop: true,
            previewPreset: .pixelExact,
            onTogglePreview: {},
            onSelectDisplay: { _ in },
            onToggleAlwaysOnTop: {},
            onSelectPreset: { _ in },
            onOpenSettings: {}
        )
        let builtMenu = FrostDropdownLayout.buildMenu(entries: entries, font: nil)
        #expect(builtMenu.items.contains { $0.title.contains("Desk B") && $0.state == .on })
        #expect(builtMenu.items.contains { $0.submenu?.items.count == VirtualDisplayPreviewPreset.allCases.count })

        // Verify top-level Control Center Virtual Display tab metadata, Window menu shortcuts (⌘1–6),
        // bilingual rendering across empty/online/disabled states, and Monitor tab purity.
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

        // Render Control Center Virtual Display tab (empty, online, disabled) and pure Monitor tab bilingually.
        reloaded.enablesVirtualDisplayMonitor = true
        let systemMonitor = SystemMonitor(preferences: reloaded)
        var simulatedOnline: [VirtualDisplayInfo] = []
        let vdMonitor = VirtualDisplayMonitor(
            preferences: reloaded,
            probeDisplays: { simulatedOnline },
            permissionChecker: { false }
        )
        let state = ControlCenterState()
        state.isOpen = true
        state.windowSize = ControlCenterWindow.minWindowSize

        // Confirm Monitor tab renders purely (identical bitmap regardless of virtual display state).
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

        // Render Virtual Display tab in both languages across empty, online, and disabled states.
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
