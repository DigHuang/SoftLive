import AppKit
import SwiftUI
import Testing
@testable import SoftLive

struct KaraokeLayerViewTests {
    @Test func splitAdvancesAcrossWordsAndHoldsAcrossGaps() {
        let words = [
            LyricWord(start: 10, duration: 1, text: "我的"),
            LyricWord(start: 12, duration: 1, text: "世界"),
        ]
        let view = KaraokeLayerView(frame: NSRect(x: 0, y: 0, width: 300, height: 32))
        view.configure(
            line: LyricLine(time: 10, text: "我的世界", words: words),
            playback: nil,
            offset: 0,
            fontSize: 20,
            weight: .bold,
            color: .white,
            centered: false,
            hasShadow: false
        )
        let before = view.splitX(at: 9.5, words: words)
        let midFirst = view.splitX(at: 10.5, words: words)
        let gapStart = view.splitX(at: 11.0, words: words)
        let gapEnd = view.splitX(at: 11.9, words: words)
        let midSecond = view.splitX(at: 12.5, words: words)
        let after = view.splitX(at: 13.0, words: words)

        #expect(before < midFirst)
        #expect(midFirst < gapStart)
        #expect(gapStart == gapEnd)
        #expect(gapEnd < midSecond)
        #expect(midSecond < after)
        #expect(after == 300)
    }

    @Test func leadingSpaceWordDoesNotShiftSubsequentWordRanges() throws {
        let line = try #require(YRCParser.lines("[1000,2000](1000,200,0) (1200,800,0)我的(2000,1000,0)世界").first)
        let words = try #require(line.words)
        let view = KaraokeLayerView(frame: NSRect(x: 0, y: 0, width: 300, height: 32))
        view.configure(
            line: line,
            playback: nil,
            offset: 0,
            fontSize: 20,
            weight: .bold,
            color: .white,
            centered: false,
            hasShadow: false
        )
        let afterLeadingSpace = view.splitX(at: 1.2, words: words)
        let afterFirstWord = view.splitX(at: 2.0, words: words)
        let midLastWord = view.splitX(at: 2.5, words: words)

        #expect(afterLeadingSpace < afterFirstWord)
        #expect(afterFirstWord < midLastWord)
    }

    @Test func defersRenderingWhileHiddenAndSyncsOnUnhide() {
        let words = [
            LyricWord(start: 10, duration: 1, text: "我的"),
            LyricWord(start: 12, duration: 1, text: "世界"),
        ]
        let view = KaraokeLayerView(frame: NSRect(x: 0, y: 0, width: 300, height: 32))
        view.isHidden = true
        view.configure(
            line: LyricLine(time: 10, text: "我的世界", words: words),
            playback: nil,
            offset: 0,
            fontSize: 20,
            weight: .bold,
            color: .white,
            centered: false,
            hasShadow: false
        )
        // While hidden, no word ranges are rasterized.
        #expect(view.splitX(at: 10.5, words: words) == 300)

        view.isHidden = false
        #expect(view.splitX(at: 10.5, words: words) < view.splitX(at: 12.5, words: words))
    }

    @Test func preservesRunningAnimationWhenReconfiguredWithUnchangedTiming() throws {
        let words = [
            LyricWord(start: 10, duration: 1, text: "我的"),
            LyricWord(start: 12, duration: 1, text: "世界"),
        ]
        let line = LyricLine(time: 10, text: "我的世界", words: words)
        let track = Track(id: "1", title: "Song", artist: "Artist", duration: 180, source: .netEase)
        let playback = PlaybackState(track: track, isPlaying: true, position: 10, at: .now)

        let view = KaraokeLayerView(frame: NSRect(x: 0, y: 0, width: 300, height: 32))
        view.configure(
            line: line,
            playback: playback,
            offset: 0,
            fontSize: 20,
            weight: .bold,
            color: .white,
            centered: false,
            hasShadow: false
        )
        let clipLayer = try #require(view.layer?.sublayers?.first)
        let initialAnim = try #require(clipLayer.animation(forKey: "karaoke"))

        // Re-configuring with identical line, playback and offset (e.g. hover/wake state change) must keep the animation.
        view.configure(
            line: line,
            playback: playback,
            offset: 0,
            fontSize: 20,
            weight: .bold,
            color: .white,
            centered: false,
            hasShadow: false
        )
        let unchangedAnim = try #require(clipLayer.animation(forKey: "karaoke"))
        #expect(initialAnim === unchangedAnim)

        // Changing offset must rebuild the animation.
        view.configure(
            line: line,
            playback: playback,
            offset: 0.5,
            fontSize: 20,
            weight: .bold,
            color: .white,
            centered: false,
            hasShadow: false
        )
        let updatedAnim = try #require(clipLayer.animation(forKey: "karaoke"))
        #expect(initialAnim !== updatedAnim)
    }

    @Test func lyricsInteractionIgnoresHiddenPanelAndDismissesAfterMouseUpOutside() {
        let panel = NSPanel(
            contentRect: NSRect(x: 100, y: 100, width: 664, height: 136),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let interaction = LyricsInteraction()
        interaction.attach(to: panel)

        let insidePoint = NSPoint(x: 200, y: 150)
        let outsidePoint = NSPoint(x: 20, y: 20)

        // While the panel is hidden, pressing Command inside its frame does not wake it.
        interaction.reevaluate(command: true, buttonsPressed: false, mouseLocation: insidePoint)
        #expect(interaction.isCommandHeld == false)
        #expect(interaction.isAwake == false)

        // Once visible, pressing Command inside the card wakes it up.
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        interaction.reevaluate(command: true, buttonsPressed: false, mouseLocation: insidePoint)
        #expect(interaction.isCommandHeld == true)
        #expect(interaction.isAwake == true)

        // Releasing Command while the cursor remains inside keeps the card awake.
        interaction.reevaluate(command: false, buttonsPressed: false, mouseLocation: insidePoint)
        #expect(interaction.isCommandHeld == false)
        #expect(interaction.isAwake == true)

        // Moving outside while a mouse button is held keeps it awake until the button is released.
        interaction.reevaluate(command: false, buttonsPressed: true, mouseLocation: outsidePoint)
        #expect(interaction.isAwake == true)
        interaction.reevaluate(command: false, buttonsPressed: false, mouseLocation: outsidePoint)
        #expect(interaction.isAwake == false)
    }

    @Test func rendersThreeDotInterludeAndAdvancesAcrossThirds() throws {
        let interlude = Interlude(start: 10, end: 25)
        let interludeWords = KaraokeLayerView.interludeWords(for: interlude)
        let track = Track(id: "1", title: "Song", artist: "Artist", duration: 180, source: .netEase)
        let playing = PlaybackState(track: track, isPlaying: true, position: 10, at: .now)

        let view = KaraokeLayerView(frame: NSRect(x: 0, y: 0, width: 300, height: 32))
        view.configure(
            line: LyricLine(time: 0, text: ""),
            playback: playing,
            offset: 0,
            interlude: interlude,
            fontSize: 24,
            weight: .semibold,
            color: .white,
            centered: true,
            hasShadow: true
        )

        #expect(view.layer?.animation(forKey: "interludeBreath") != nil)
        let dot1Mid = view.splitX(at: 12.5, words: interludeWords)
        let dot2Mid = view.splitX(at: 17.5, words: interludeWords)
        let dot3Mid = view.splitX(at: 22.5, words: interludeWords)
        let done = view.splitX(at: 25.0, words: interludeWords)
        #expect(dot1Mid < dot2Mid)
        #expect(dot2Mid < dot3Mid)
        #expect(dot3Mid < done)
        #expect(done == 300)

        // Exiting the interlude removes the breathing animation.
        view.configure(
            line: LyricLine(time: 25, text: "下一句"),
            playback: playing,
            offset: 0,
            interlude: nil,
            fontSize: 24,
            weight: .semibold,
            color: .white,
            centered: true,
            hasShadow: true
        )
        #expect(view.layer?.animation(forKey: "interludeBreath") == nil)
    }

    @Test func rendersDesktopWidgetLyricsAndControlCenterViewsAcrossStates() throws {
        let suiteName = "SoftLiveComponentRenderTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let preferences = Preferences(defaults: defaults)
        preferences.showsDesktopWidget = true
        preferences.showsDesktopLyrics = true

        let model = PlaybackModel(sources: [])
        let interaction = LyricsInteraction()
        interaction.isAwake = true

        let widgetHost = NSHostingView(
            rootView: DesktopWidgetView(model: model, preferences: preferences)
        )
        widgetHost.frame = NSRect(origin: .zero, size: DesktopWidgetView.panelSize)
        widgetHost.layoutSubtreeIfNeeded()
        let widgetRep = try #require(widgetHost.bitmapImageRepForCachingDisplay(in: widgetHost.bounds))
        widgetHost.cacheDisplay(in: widgetHost.bounds, to: widgetRep)
        #expect(widgetRep.pixelsWide >= Int(DesktopWidgetView.panelSize.width))

        let lyricsHost = NSHostingView(
            rootView: DesktopLyricsView(model: model, preferences: preferences, interaction: interaction)
        )
        lyricsHost.frame = NSRect(origin: .zero, size: DesktopLyricsView.panelSize)
        lyricsHost.layoutSubtreeIfNeeded()
        let lyricsRep = try #require(lyricsHost.bitmapImageRepForCachingDisplay(in: lyricsHost.bounds))
        lyricsHost.cacheDisplay(in: lyricsHost.bounds, to: lyricsRep)
        #expect(lyricsRep.pixelsWide >= Int(DesktopLyricsView.panelSize.width))

        let monitor = SystemMonitor(preferences: preferences)
        let centerState = ControlCenterState()
        centerState.isOpen = true
        for lang in [AppLanguage.zhHans, .en] {
            preferences.language = lang
            var firstCardTopRows: [ControlCenterSection: Int] = [:]
            for section in ControlCenterSection.allCases {
                centerState.selectedSection = section
                let centerHost = NSHostingView(
                    rootView: ControlCenterView(
                        model: model,
                        monitor: monitor,
                        preferences: preferences,
                        state: centerState
                    )
                )
                centerHost.frame = NSRect(origin: .zero, size: ControlCenterWindow.defaultSize)
                centerHost.layoutSubtreeIfNeeded()
                #expect(centerHost.fittingSize == ControlCenterWindow.defaultSize)
                let centerRep = try #require(centerHost.bitmapImageRepForCachingDisplay(in: centerHost.bounds))
                centerHost.cacheDisplay(in: centerHost.bounds, to: centerRep)
                #expect(centerRep.pixelsWide >= Int(ControlCenterWindow.defaultSize.width))

                let probeX = Int( CGFloat(centerRep.pixelsWide) * 0.55 )
                let bgColor = try #require(centerRep.colorAt(x: probeX, y: 4))
                let firstCardRow = try #require((0..<centerRep.pixelsHigh).first { y in
                    guard let c = centerRep.colorAt(x: probeX, y: y) else { return false }
                    return abs(c.redComponent - bgColor.redComponent) > 0.015
                        || abs(c.greenComponent - bgColor.greenComponent) > 0.015
                        || abs(c.blueComponent - bgColor.blueComponent) > 0.015
                })
                firstCardTopRows[section] = firstCardRow
            }
            #expect(firstCardTopRows[.player] == firstCardTopRows[.monitor])
            #expect(firstCardTopRows[.player] == firstCardTopRows[.cleaner])
            #expect(firstCardTopRows[.player] == firstCardTopRows[.shot])
            #expect(firstCardTopRows[.player] == firstCardTopRows[.virtualDisplay])
            #expect(firstCardTopRows[.player] == firstCardTopRows[.about])
        }
    }

    @Test func switchesLanguageAcrossPreferencesMenuAndModelsWithoutRestart() throws {
        let suiteName = "SoftLiveL10nTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            L10n.language = .system
        }

        #expect(AppLanguage.system.resolved(preferredLanguages: ["zh-Hans-CN", "en-US"]) == .zhHans)
        #expect(AppLanguage.system.resolved(preferredLanguages: ["en-US", "zh-Hans-CN"]) == .en)
        #expect(AppLanguage.system.resolved(preferredLanguages: ["ja-JP", "en-US"]) == .en)
        #expect(AppLanguage.system.resolved(preferredLanguages: ["fr-FR"]) == .zhHans)

        let preferences = Preferences(defaults: defaults)
        #expect(preferences.language == .system)

        preferences.language = .en
        #expect(defaults.string(forKey: "appLanguage") == "en")
        #expect(L10n.isEnglish)
        #expect(PlayerKind.netEase.displayName == "NetEase Music")
        #expect(ControlCenterSection.player.title == "Player")

        let model = PlaybackModel(sources: [])
        var openedControlCenter = false
        var quitTriggered = false
        let appMenu = AppMenu(model: model, preferences: preferences) { _ in
            openedControlCenter = true
        }
        appMenu.onQuit = { quitTriggered = true }

        appMenu.menuNeedsUpdate(appMenu.menu)
        let enTitles = appMenu.menu.items.filter { !$0.isSeparatorItem }.map(\.title)
        #expect(enTitles == [
            "Not Playing",
            "Desktop Lyrics",
            "Lock Desktop Lyrics",
            "Desktop Widget",
            "Lyrics Offset",
            "Control Center…",
            "Quit SoftLive"
        ])
        #expect(enTitles.allSatisfy { $0.count <= 24 })

        preferences.language = .zhHans
        #expect(defaults.string(forKey: "appLanguage") == "zh-Hans")
        #expect(!L10n.isEnglish)
        #expect(PlayerKind.netEase.displayName == "网易云音乐")
        #expect(ControlCenterSection.player.title == "播放器")

        appMenu.menuNeedsUpdate(appMenu.menu)
        let zhTitles = appMenu.menu.items.filter { !$0.isSeparatorItem }.map(\.title)
        #expect(zhTitles == [
            "暂未播放",
            "桌面歌词",
            "锁定桌面歌词",
            "桌面组件",
            "歌词偏移",
            "配置中心…",
            "退出 SoftLive"
        ])

        let mainMenu = appMenu.makeMainMenu()
        let settingsEvent = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: ",",
                charactersIgnoringModifiers: ",",
                isARepeat: false,
                keyCode: 43
            )
        )
        #expect(mainMenu.performKeyEquivalent(with: settingsEvent))
        #expect(openedControlCenter)

        let quitEvent = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "q",
                charactersIgnoringModifiers: "q",
                isARepeat: false,
                keyCode: 12
            )
        )
        #expect(mainMenu.performKeyEquivalent(with: quitEvent))
        #expect(quitTriggered)
    }

    @Test func viewDidHideStripsAnimationsAndLongCenteredLineClampsSplitXWithinBounds() throws {
        let longText = String(repeating: "超长测试歌词文字", count: 16)
        let words = [
            LyricWord(start: 10, duration: 0.6, text: String(longText.prefix(20))),
            LyricWord(start: 10.4, duration: 0.8, text: String(longText.dropFirst(20))),
        ]
        let line = LyricLine(time: 10, text: longText, words: words)
        let track = Track(id: "1", title: "Song", artist: "Artist", duration: 180, source: .netEase)
        let playing = PlaybackState(track: track, isPlaying: true, position: 10, at: .now)

        let view = KaraokeLayerView(frame: NSRect(x: 0, y: 0, width: 300, height: 42))
        view.configure(
            line: line,
            playback: playing,
            offset: 0,
            fontSize: 30,
            weight: .semibold,
            color: .white,
            centered: true,
            hasShadow: true
        )

        for t in stride(from: 9.5, through: 11.5, by: 0.1) {
            let x = view.splitX(at: t, words: words)
            #expect(x >= 0)
            #expect(x <= 300)
        }

        let clipLayer = try #require(view.layer?.sublayers?.first)
        let anim = try #require(clipLayer.animation(forKey: "karaoke") as? CAKeyframeAnimation)
        let keyTimes = try #require(anim.keyTimes).map(\.doubleValue)
        for i in 1..<keyTimes.count {
            #expect(keyTimes[i] >= keyTimes[i - 1])
        }

        // Entering interlude and hiding the view removes running CAAnimations.
        view.configure(
            line: LyricLine(time: 0, text: ""),
            playback: playing,
            offset: 0,
            interlude: Interlude(start: 12, end: 24),
            fontSize: 24,
            weight: .semibold,
            color: .white,
            centered: true,
            hasShadow: true
        )
        #expect(view.layer?.animation(forKey: "interludeBreath") != nil)
        view.isHidden = true
        #expect(view.layer?.animation(forKey: "interludeBreath") == nil)
        #expect(clipLayer.animation(forKey: "karaoke") == nil)

        view.isHidden = false
        #expect(view.layer?.animation(forKey: "interludeBreath") != nil)
    }

    @Test func clampsOffscreenRestoredFramesToConnectedVisibleScreen() {
        let screens = [
            NSRect(x: 0, y: 0, width: 1440, height: 900),
            NSRect(x: 1440, y: 0, width: 1920, height: 1080),
        ]
        // Completely off-screen frame resets via defaultOrigin when provided.
        let offscreen = NSRect(x: 4200, y: 200, width: 664, height: 146)
        let reset = NSWindow.clampedFrame(offscreen, visibleFrames: screens) { visible, size in
            NSPoint(x: visible.midX - size.width / 2, y: visible.minY + 48)
        }
        #expect(screens[0].contains(reset))
        #expect(reset.minY == 48)

        // Partially off-screen frame clamps cleanly inside visible screen without resizing.
        let partial = NSRect(x: 1300, y: 800, width: 396, height: 182)
        let clamped = NSWindow.clampedFrame(partial, visibleFrames: [screens[0]])
        #expect(clamped.size == partial.size)
        #expect(screens[0].contains(clamped))
    }

    @Test func extractsArtworkPaletteCachesByIdentityAndKeepsMonochromeNeutral() {
        #expect(ArtworkPalette.cached(for: nil) == .fallback)

        let white = NSImage(size: NSSize(width: 24, height: 24))
        white.lockFocus()
        NSColor(deviceWhite: 0.96, alpha: 1).setFill()
        NSBezierPath.fill(NSRect(x: 0, y: 0, width: 24, height: 24))
        white.unlockFocus()

        let crimson = NSImage(size: NSSize(width: 24, height: 24))
        crimson.lockFocus()
        NSColor(deviceRed: 0.92, green: 0.22, blue: 0.35, alpha: 1).setFill()
        NSBezierPath.fill(NSRect(x: 0, y: 0, width: 24, height: 24))
        crimson.unlockFocus()

        let crimsonExtracted = ArtworkPalette.extract(from: crimson)
        #expect(crimsonExtracted != .fallback)

        let whitePalette = ArtworkPalette.cached(for: white)
        let accentRGB = whitePalette.accent.usingColorSpace(.deviceRGB)
        #expect((accentRGB?.saturationComponent ?? 1) < 0.12)

        // Two distinct images must stay cached simultaneously without thrashing.
        let crimsonPalette = ArtworkPalette.cached(for: crimson)
        #expect(crimsonPalette == crimsonExtracted)
        #expect(ArtworkPalette.cached(for: white) == whitePalette)
        #expect(ArtworkPalette.cached(for: crimson) == crimsonPalette)
        #expect(whitePalette != crimsonPalette)
    }

    @Test func resolvesOverlaySystemSymbolsAndRendersActiveOffsetsAcrossAppearances() async throws {
        final class PreviewSource: PlayerSource {
            let kind: PlayerKind = .netEase
            var state: PlaybackState?
            var onChange: (() -> Void)?
            func start() { onChange?() }
            func artwork(for track: Track) async -> NSImage? { nil }
        }

        let requiredSymbols = [
            "cursorarrow.motionlines",
            "cursorarrow",
            "eye.slash",
            "stop.fill",
            "play.fill",
            "pause.fill",
        ]
        for name in requiredSymbols {
            #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil)
        }

        let suiteName = "SoftLiveOverlayAppearanceTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let preferences = Preferences(defaults: defaults)
        preferences.showsDesktopWidget = true
        preferences.showsDesktopLyrics = true

        let track = Track(id: "preview-1", title: "测试曲目", artist: "歌手", duration: 215, source: .netEase)
        let source = PreviewSource()
        source.state = PlaybackState(track: track, isPlaying: false, position: 42, at: .now)
        let lyrics = Lyrics(lines: [
            LyricLine(time: 40, text: "第一句测试歌词", translation: "First test line"),
        ])
        let lyricsService = LyricsService(
            cacheDirectory: nil,
            provider: .init(
                netEaseByID: { _ in lyrics },
                netEaseMatch: { _ in lyrics },
                lrcLibMatch: { _ in nil }
            )
        )
        let model = PlaybackModel(sources: [source], lyricsService: lyricsService)
        model.start()
        for _ in 0..<20 where model.lyrics == nil {
            await Task.yield()
        }
        #expect(model.lyrics != nil)
        model.offset = 0.5

        let interaction = LyricsInteraction()
        interaction.isAwake = true

        for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = NSAppearance(named: appearanceName)

            preferences.desktopLyricsLocked = false
            let lyricsHost = NSHostingView(
                rootView: DesktopLyricsView(model: model, preferences: preferences, interaction: interaction)
            )
            lyricsHost.appearance = appearance
            lyricsHost.frame = NSRect(origin: .zero, size: DesktopLyricsView.panelSize)
            lyricsHost.layoutSubtreeIfNeeded()
            let lyricsRep = try #require(lyricsHost.bitmapImageRepForCachingDisplay(in: lyricsHost.bounds))
            lyricsHost.cacheDisplay(in: lyricsHost.bounds, to: lyricsRep)
            #expect(lyricsRep.pixelsWide >= Int(DesktopLyricsView.panelSize.width))

            preferences.preferredPlayer = .appleMusic
            let widgetHost = NSHostingView(
                rootView: DesktopWidgetView(model: model, preferences: preferences)
            )
            widgetHost.appearance = appearance
            widgetHost.frame = NSRect(origin: .zero, size: DesktopWidgetView.panelSize)
            widgetHost.layoutSubtreeIfNeeded()
            let widgetRep = try #require(widgetHost.bitmapImageRepForCachingDisplay(in: widgetHost.bounds))
            widgetHost.cacheDisplay(in: widgetHost.bounds, to: widgetRep)
            #expect(widgetRep.pixelsWide >= Int(DesktopWidgetView.panelSize.width))
        }
    }
}
