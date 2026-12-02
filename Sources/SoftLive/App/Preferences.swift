import CoreGraphics
import Foundation
import Observation

enum StageStyle: String, CaseIterable, Sendable {
    case luminous
    case inkTrace

    var displayName: String {
        switch self {
        case .luminous: L10n.tr("流光", "Luminous")
        case .inkTrace: L10n.tr("描金", "Ink Trace")
        }
    }

    var subtitle: String {
        switch self {
        case .luminous: L10n.tr("3D 飞散弹射 · 十字星芒与冲击环", "3D scatter bounce · Cross starbursts & shockwave rings")
        case .inkTrace: L10n.tr("霓虹笔画激光 · 残影重影与几何爆闪", "Neon stroke laser · Ghost echoes & geometric flash")
        }
    }
}

enum DesktopLyricsSize: String, CaseIterable, Sendable {
    case compact
    case standard
    case large

    var displayName: String {
        switch self {
        case .compact: "22 pt"
        case .standard: "26 pt"
        case .large: "30 pt"
        }
    }

    var mainFontSize: CGFloat {
        switch self {
        case .compact: 22
        case .standard: 26
        case .large: 30
        }
    }

    var sublineFontSize: CGFloat {
        switch self {
        case .compact: 13.5
        case .standard: 15
        case .large: 16.5
        }
    }
}

enum DesktopLyricsSublineMode: String, CaseIterable, Sendable {
    case translationThenNext
    case translationOnly
    case singleLine

    var displayName: String {
        switch self {
        case .translationThenNext: L10n.tr("翻译优先", "Translation First")
        case .translationOnly: L10n.tr("仅翻译", "Translation Only")
        case .singleLine: L10n.tr("单行", "Single Line")
        }
    }
}

enum StatusBarWidthPreset: String, CaseIterable, Sendable {
    case compact
    case standard
    case wide

    var displayName: String {
        switch self {
        case .compact: L10n.tr("紧凑 (180 pt)", "Compact (180 pt)")
        case .standard: L10n.tr("标准 (260 pt)", "Standard (260 pt)")
        case .wide: L10n.tr("宽幅 (340 pt)", "Wide (340 pt)")
        }
    }

    var maxWidth: CGFloat {
        switch self {
        case .compact: 180
        case .standard: 260
        case .wide: 340
        }
    }
}

enum MonitorStatusBarStyle: String, CaseIterable, Sendable {
    case rateAndBars
    case barsOnly

    var displayName: String {
        switch self {
        case .rateAndBars: L10n.tr("网速 + 柱状图", "Speed + Bars")
        case .barsOnly: L10n.tr("仅柱状图", "Bars Only")
        }
    }
}

enum MonitorSampleInterval: Double, CaseIterable, Sendable {
    case fast = 1.0
    case standard = 2.0
    case eco = 5.0

    var displayName: String {
        switch self {
        case .fast: L10n.tr("1 秒", "1s")
        case .standard: L10n.tr("2 秒", "2s")
        case .eco: L10n.tr("5 秒", "5s")
        }
    }
}

enum MonitorCPUAlertThreshold: Int, CaseIterable, Sendable {
    case low = 70
    case standard = 80
    case high = 90

    var displayName: String { "\(rawValue)%" }
    var fraction: Double { Double(rawValue) / 100.0 }
}

enum MonitorRAMAlertThreshold: Int, CaseIterable, Sendable {
    case low = 80
    case standard = 85
    case high = 90

    var displayName: String { "\(rawValue)%" }
    var fraction: Double { Double(rawValue) / 100.0 }
}

enum MonitorThermalAlertThreshold: Int, CaseIterable, Sendable {
    case cool = 65
    case standard = 72
    case warm = 80

    var displayName: String { "\(rawValue)°C" }
    var celsius: Double { Double(rawValue) }
}

/// User toggles and customization options, persisted in `UserDefaults`.
@Observable
final class Preferences {
    var showsStatusBarLyrics: Bool { didSet { defaults.set(showsStatusBarLyrics, forKey: Key.statusBar) } }
    var showsSystemMonitor: Bool { didSet { defaults.set(showsSystemMonitor, forKey: Key.monitor) } }
    var showsDesktopLyrics: Bool { didSet { defaults.set(showsDesktopLyrics, forKey: Key.desktop) } }
    /// Locked desktop lyrics ignore the mouse (click-through) and cannot be dragged.
    var desktopLyricsLocked: Bool { didSet { defaults.set(desktopLyricsLocked, forKey: Key.locked) } }
    var desktopLyricsSize: DesktopLyricsSize { didSet { defaults.set(desktopLyricsSize.rawValue, forKey: Key.desktopSize) } }
    var desktopLyricsSublineMode: DesktopLyricsSublineMode { didSet { defaults.set(desktopLyricsSublineMode.rawValue, forKey: Key.desktopSubline) } }
    var statusBarWidthPreset: StatusBarWidthPreset { didSet { defaults.set(statusBarWidthPreset.rawValue, forKey: Key.statusBarWidth) } }
    var showsDesktopWidget: Bool { didSet { defaults.set(showsDesktopWidget, forKey: Key.widget) } }
    var showsStageWindow: Bool { didSet { defaults.set(showsStageWindow, forKey: Key.stageWindow) } }
    var stageStyle: StageStyle { didSet { defaults.set(stageStyle.rawValue, forKey: Key.stageStyle) } }
    var stageSparks: Bool { didSet { defaults.set(stageSparks, forKey: Key.stageSparks) } }
    var preferredPlayer: PlayerKind { didSet { defaults.set(preferredPlayer.rawValue, forKey: Key.player) } }
    var monitorStatusBarStyle: MonitorStatusBarStyle { didSet { defaults.set(monitorStatusBarStyle.rawValue, forKey: Key.monitorStyle) } }
    var monitorColoredBars: Bool { didSet { defaults.set(monitorColoredBars, forKey: Key.monitorColoredBars) } }
    var monitorDefaultTab: MonitorTab { didSet { defaults.set(monitorDefaultTab.rawValue, forKey: Key.monitorDefaultTab) } }
    var monitorSampleInterval: MonitorSampleInterval { didSet { defaults.set(monitorSampleInterval.rawValue, forKey: Key.monitorInterval) } }
    var monitorCPUAlertThreshold: MonitorCPUAlertThreshold { didSet { defaults.set(monitorCPUAlertThreshold.rawValue, forKey: Key.monitorCPUAlert) } }
    var monitorRAMAlertThreshold: MonitorRAMAlertThreshold { didSet { defaults.set(monitorRAMAlertThreshold.rawValue, forKey: Key.monitorRAMAlert) } }
    var monitorThermalAlertThreshold: MonitorThermalAlertThreshold { didSet { defaults.set(monitorThermalAlertThreshold.rawValue, forKey: Key.monitorThermalAlert) } }
    var cleanStaleThreshold: CleanStaleThreshold { didSet { defaults.set(cleanStaleThreshold.rawValue, forKey: Key.cleanStaleDays) } }
    var shotImageFormat: ShotImageFormat { didSet { defaults.set(shotImageFormat.rawValue, forKey: Key.shotImageFormat) } }
    var shotAfterCaptureAction: ShotAfterCaptureAction { didSet { defaults.set(shotAfterCaptureAction.rawValue, forKey: Key.shotAfterCaptureAction) } }
    var shotIncludeWindowShadow: Bool { didSet { defaults.set(shotIncludeWindowShadow, forKey: Key.shotIncludeWindowShadow) } }
    var shotExcludeSoftLiveWindows: Bool { didSet { defaults.set(shotExcludeSoftLiveWindows, forKey: Key.shotExcludeSoftLiveWindows) } }
    var shotSaveDirectoryPath: String { didSet { defaults.set(shotSaveDirectoryPath, forKey: Key.shotSaveDirectoryPath) } }
    var shotDefaultBeautify: Bool { didSet { defaults.set(shotDefaultBeautify, forKey: Key.shotDefaultBeautify) } }
    var shotBeautifyPreset: ShotBackdropPreset { didSet { defaults.set(shotBeautifyPreset.rawValue, forKey: Key.shotBeautifyPreset) } }
    var shotBeautifyPadding: CGFloat { didSet { defaults.set(Double(shotBeautifyPadding), forKey: Key.shotBeautifyPadding) } }
    var shotBeautifyCornerRadius: CGFloat { didSet { defaults.set(Double(shotBeautifyCornerRadius), forKey: Key.shotBeautifyCornerRadius) } }
    var shotBeautifyShadowRadius: CGFloat { didSet { defaults.set(Double(shotBeautifyShadowRadius), forKey: Key.shotBeautifyShadowRadius) } }
    var shotInterceptSystemShortcuts: Bool { didSet { defaults.set(shotInterceptSystemShortcuts, forKey: Key.shotInterceptSystemShortcuts) } }
    var shotRecordFormat: ShotRecordingFormat { didSet { defaults.set(shotRecordFormat.rawValue, forKey: Key.shotRecordFormat) } }
    var shotRecordCodec: ShotVideoCodec { didSet { defaults.set(shotRecordCodec.rawValue, forKey: Key.shotRecordCodec) } }
    var shotRecordFPS: ShotRecordingFPS { didSet { defaults.set(shotRecordFPS.rawValue, forKey: Key.shotRecordFPS) } }
    var shotRecordGIFFPS: ShotGIFFPS { didSet { defaults.set(shotRecordGIFFPS.rawValue, forKey: Key.shotRecordGIFFPS) } }
    var shotRecordGIFScale: ShotGIFScale { didSet { defaults.set(shotRecordGIFScale.rawValue, forKey: Key.shotRecordGIFScale) } }
    var shotRecordSystemAudio: Bool { didSet { defaults.set(shotRecordSystemAudio, forKey: Key.shotRecordSystemAudio) } }
    var shotRecordMicrophone: Bool { didSet { defaults.set(shotRecordMicrophone, forKey: Key.shotRecordMicrophone) } }
    var shotRecordClickHighlight: Bool { didSet { defaults.set(shotRecordClickHighlight, forKey: Key.shotRecordClickHighlight) } }
    var shotRecordKeystrokes: Bool { didSet { defaults.set(shotRecordKeystrokes, forKey: Key.shotRecordKeystrokes) } }
    var shotRecordHideDesktopIcons: Bool { didSet { defaults.set(shotRecordHideDesktopIcons, forKey: Key.shotRecordHideDesktopIcons) } }
    var language: AppLanguage {
        didSet {
            defaults.set(language.rawValue, forKey: Key.language)
            L10n.language = language
        }
    }

    private enum Key {
        static let statusBar = "showsStatusBarLyrics"
        static let monitor = "showsSystemMonitor"
        static let desktop = "showsDesktopLyrics"
        static let locked = "desktopLyricsLocked"
        static let desktopSize = "desktopLyricsSize"
        static let desktopSubline = "desktopLyricsSublineMode"
        static let statusBarWidth = "statusBarWidthPreset"
        static let widget = "showsDesktopWidget"
        static let stageWindow = "showsStageWindow"
        static let stageStyle = "stageStyle"
        static let stageSparks = "stageSparks"
        static let player = "preferredPlayer"
        static let monitorStyle = "monitorStatusBarStyle"
        static let monitorColoredBars = "monitorColoredBars"
        static let monitorDefaultTab = "monitorDefaultTab"
        static let monitorInterval = "monitorSampleInterval"
        static let monitorCPUAlert = "monitorCPUAlertThreshold"
        static let monitorRAMAlert = "monitorRAMAlertThreshold"
        static let monitorThermalAlert = "monitorThermalAlertThreshold"
        static let cleanStaleDays = "cleanStaleDaysThreshold"
        static let shotImageFormat = "shotImageFormat"
        static let shotAfterCaptureAction = "shotAfterCaptureAction"
        static let shotIncludeWindowShadow = "shotIncludeWindowShadow"
        static let shotExcludeSoftLiveWindows = "shotExcludeSoftLiveWindows"
        static let shotSaveDirectoryPath = "shotSaveDirectoryPath"
        static let shotDefaultBeautify = "shotDefaultBeautify"
        static let shotBeautifyPreset = "shotBeautifyPreset"
        static let shotBeautifyPadding = "shotBeautifyPadding"
        static let shotBeautifyCornerRadius = "shotBeautifyCornerRadius"
        static let shotBeautifyShadowRadius = "shotBeautifyShadowRadius"
        static let shotInterceptSystemShortcuts = "shotInterceptSystemShortcuts"
        static let shotRecordFormat = "shotRecordFormat"
        static let shotRecordCodec = "shotRecordCodec"
        static let shotRecordFPS = "shotRecordFPS"
        static let shotRecordGIFFPS = "shotRecordGIFFPS"
        static let shotRecordGIFScale = "shotRecordGIFScale"
        static let shotRecordSystemAudio = "shotRecordSystemAudio"
        static let shotRecordMicrophone = "shotRecordMicrophone"
        static let shotRecordClickHighlight = "shotRecordClickHighlight"
        static let shotRecordKeystrokes = "shotRecordKeystrokes"
        static let shotRecordHideDesktopIcons = "shotRecordHideDesktopIcons"
        static let language = "appLanguage"
    }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Key.statusBar: true,
            Key.monitor: true,
            Key.desktop: true,
            Key.locked: true,
            Key.desktopSize: DesktopLyricsSize.standard.rawValue,
            Key.desktopSubline: DesktopLyricsSublineMode.translationThenNext.rawValue,
            Key.statusBarWidth: StatusBarWidthPreset.standard.rawValue,
            Key.widget: false,
            Key.stageWindow: false,
            Key.stageStyle: StageStyle.luminous.rawValue,
            Key.stageSparks: true,
            Key.player: PlayerKind.netEase.rawValue,
            Key.monitorStyle: MonitorStatusBarStyle.rateAndBars.rawValue,
            Key.monitorColoredBars: false,
            Key.monitorDefaultTab: MonitorTab.cpu.rawValue,
            Key.monitorInterval: MonitorSampleInterval.standard.rawValue,
            Key.monitorCPUAlert: MonitorCPUAlertThreshold.standard.rawValue,
            Key.monitorRAMAlert: MonitorRAMAlertThreshold.standard.rawValue,
            Key.monitorThermalAlert: MonitorThermalAlertThreshold.standard.rawValue,
            Key.cleanStaleDays: CleanStaleThreshold.sevenDays.rawValue,
            Key.shotImageFormat: ShotImageFormat.png.rawValue,
            Key.shotAfterCaptureAction: ShotAfterCaptureAction.overlay.rawValue,
            Key.shotIncludeWindowShadow: true,
            Key.shotExcludeSoftLiveWindows: true,
            Key.shotSaveDirectoryPath: "",
            Key.shotDefaultBeautify: false,
            Key.shotBeautifyPreset: ShotBackdropPreset.frost.rawValue,
            Key.shotBeautifyPadding: Double(ShotBeautifyConfig.defaultPadding),
            Key.shotBeautifyCornerRadius: Double(ShotBeautifyConfig.defaultCornerRadius),
            Key.shotBeautifyShadowRadius: Double(ShotBeautifyConfig.defaultShadowRadius),
            Key.shotInterceptSystemShortcuts: false,
            Key.shotRecordFormat: ShotRecordingFormat.mp4.rawValue,
            Key.shotRecordCodec: ShotVideoCodec.h264.rawValue,
            Key.shotRecordFPS: ShotRecordingFPS.fps30.rawValue,
            Key.shotRecordGIFFPS: ShotGIFFPS.fps15.rawValue,
            Key.shotRecordGIFScale: ShotGIFScale.standard720.rawValue,
            Key.shotRecordSystemAudio: true,
            Key.shotRecordMicrophone: false,
            Key.shotRecordClickHighlight: false,
            Key.shotRecordKeystrokes: false,
            Key.shotRecordHideDesktopIcons: false,
            Key.language: AppLanguage.system.rawValue,
        ])
        showsStatusBarLyrics = defaults.bool(forKey: Key.statusBar)
        showsSystemMonitor = defaults.bool(forKey: Key.monitor)
        showsDesktopLyrics = defaults.bool(forKey: Key.desktop)
        desktopLyricsLocked = defaults.bool(forKey: Key.locked)
        desktopLyricsSize = defaults.string(forKey: Key.desktopSize).flatMap(DesktopLyricsSize.init(rawValue:)) ?? .standard
        desktopLyricsSublineMode = defaults.string(forKey: Key.desktopSubline).flatMap(DesktopLyricsSublineMode.init(rawValue:)) ?? .translationThenNext
        statusBarWidthPreset = defaults.string(forKey: Key.statusBarWidth).flatMap(StatusBarWidthPreset.init(rawValue:)) ?? .standard
        showsDesktopWidget = defaults.bool(forKey: Key.widget)
        showsStageWindow = defaults.bool(forKey: Key.stageWindow)
        stageStyle = defaults.string(forKey: Key.stageStyle).flatMap(StageStyle.init(rawValue:)) ?? .luminous
        stageSparks = defaults.bool(forKey: Key.stageSparks)
        preferredPlayer = defaults.string(forKey: Key.player).flatMap(PlayerKind.init(rawValue:)) ?? .netEase
        monitorStatusBarStyle = defaults.string(forKey: Key.monitorStyle).flatMap(MonitorStatusBarStyle.init(rawValue:)) ?? .rateAndBars
        monitorColoredBars = defaults.bool(forKey: Key.monitorColoredBars)
        monitorDefaultTab = defaults.string(forKey: Key.monitorDefaultTab).flatMap(MonitorTab.init(rawValue:)) ?? .cpu
        let rawInterval = defaults.double(forKey: Key.monitorInterval)
        monitorSampleInterval = MonitorSampleInterval(rawValue: rawInterval) ?? .standard
        monitorCPUAlertThreshold = MonitorCPUAlertThreshold(rawValue: defaults.integer(forKey: Key.monitorCPUAlert)) ?? .standard
        monitorRAMAlertThreshold = MonitorRAMAlertThreshold(rawValue: defaults.integer(forKey: Key.monitorRAMAlert)) ?? .standard
        monitorThermalAlertThreshold = MonitorThermalAlertThreshold(rawValue: defaults.integer(forKey: Key.monitorThermalAlert)) ?? .standard
        cleanStaleThreshold = CleanStaleThreshold(rawValue: defaults.integer(forKey: Key.cleanStaleDays)) ?? .sevenDays
        shotImageFormat = defaults.string(forKey: Key.shotImageFormat).flatMap(ShotImageFormat.init(rawValue:)) ?? .png
        shotAfterCaptureAction = defaults.string(forKey: Key.shotAfterCaptureAction).flatMap(ShotAfterCaptureAction.init(rawValue:)) ?? .overlay
        shotIncludeWindowShadow = defaults.bool(forKey: Key.shotIncludeWindowShadow)
        shotExcludeSoftLiveWindows = defaults.bool(forKey: Key.shotExcludeSoftLiveWindows)
        shotSaveDirectoryPath = defaults.string(forKey: Key.shotSaveDirectoryPath) ?? ""
        shotDefaultBeautify = defaults.bool(forKey: Key.shotDefaultBeautify)
        shotBeautifyPreset = defaults.string(forKey: Key.shotBeautifyPreset).flatMap(ShotBackdropPreset.init(rawValue:)) ?? .frost
        shotBeautifyPadding = min(max(CGFloat(defaults.double(forKey: Key.shotBeautifyPadding)), 0), 120)
        shotBeautifyCornerRadius = min(max(CGFloat(defaults.double(forKey: Key.shotBeautifyCornerRadius)), 0), 32)
        shotBeautifyShadowRadius = min(max(CGFloat(defaults.double(forKey: Key.shotBeautifyShadowRadius)), 0), 48)
        shotInterceptSystemShortcuts = defaults.bool(forKey: Key.shotInterceptSystemShortcuts)
        shotRecordFormat = defaults.string(forKey: Key.shotRecordFormat).flatMap(ShotRecordingFormat.init(rawValue:)) ?? .mp4
        shotRecordCodec = defaults.string(forKey: Key.shotRecordCodec).flatMap(ShotVideoCodec.init(rawValue:)) ?? .h264
        shotRecordFPS = ShotRecordingFPS(rawValue: defaults.integer(forKey: Key.shotRecordFPS)) ?? .fps30
        shotRecordGIFFPS = ShotGIFFPS(rawValue: defaults.integer(forKey: Key.shotRecordGIFFPS)) ?? .fps15
        shotRecordGIFScale = defaults.string(forKey: Key.shotRecordGIFScale).flatMap(ShotGIFScale.init(rawValue:)) ?? .standard720
        shotRecordSystemAudio = defaults.bool(forKey: Key.shotRecordSystemAudio)
        shotRecordMicrophone = defaults.bool(forKey: Key.shotRecordMicrophone)
        shotRecordClickHighlight = defaults.bool(forKey: Key.shotRecordClickHighlight)
        shotRecordKeystrokes = defaults.bool(forKey: Key.shotRecordKeystrokes)
        shotRecordHideDesktopIcons = defaults.bool(forKey: Key.shotRecordHideDesktopIcons)
        let resolvedLanguage = defaults.string(forKey: Key.language).flatMap(AppLanguage.init(rawValue:)) ?? .system
        language = resolvedLanguage
        L10n.language = resolvedLanguage
    }
}
