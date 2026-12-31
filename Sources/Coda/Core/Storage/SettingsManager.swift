import SwiftUI

enum AudioQuality: String, CaseIterable, Identifiable {
    case standard
    case higher
    case exhigh
    case lossless
    case hires
    case jyeffect
    case sky
    case jymaster

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .standard: return String(localized: "标准")
        case .higher: return String(localized: "较高")
        case .exhigh: return String(localized: "极高")
        case .lossless: return String(localized: "无损")
        case .hires: return "Hi-Res"
        case .jyeffect: return String(localized: "高清臻音")
        case .sky: return String(localized: "沉浸环绕声")
        case .jymaster: return String(localized: "超清母带")
        }
    }

    var badge: String {
        switch self {
        case .standard: return String(localized: "标准")
        case .higher: return String(localized: "较高")
        case .exhigh: return String(localized: "极高")
        case .lossless: return String(localized: "无损")
        case .hires: return String(localized: "高解析")
        case .jyeffect: return String(localized: "高清臻音")
        case .sky: return String(localized: "沉浸环绕声")
        case .jymaster: return String(localized: "超清母带")
        }
    }

    /// LX-style tier identifier, matching the third-party source protocol.
    /// Used by the player quality picker and the scrubber quality badge.
    var lxType: String {
        switch self {
        case .standard: return "128k"
        case .higher, .exhigh: return "320k"
        case .lossless: return "flac"
        case .hires: return "flac24bit"
        case .jyeffect: return "jyeffect"
        case .sky: return "sky"
        case .jymaster: return "jymaster"
        }
    }

    /// Full label for the scrubber badge fallback ("请求 …") and the quality
    /// button's accessibility label, e.g. "标准 · 128 kbps".
    var sourceDisplayName: String {
        switch self {
        case .standard: return String(localized: "标准 · 128 kbps")
        case .higher: return String(localized: "高品质 · 320 kbps")
        case .exhigh: return String(localized: "极高 · 320 kbps")
        case .lossless: return String(localized: "无损")
        case .hires: return String(localized: "Hi-Res")
        case .jyeffect: return String(localized: "高清臻音")
        case .sky: return String(localized: "沉浸环绕声")
        case .jymaster: return String(localized: "超清母带")
        }
    }

    /// Short format tag for the scrubber quality badge, like the system
    /// "Lossless" badge. Use `sourceDisplayName` wherever a full
    /// description fits.
    var badgeName: String {
        switch self {
        case .standard: return "128K"
        case .higher, .exhigh: return "320K"
        case .lossless: return String(localized: "无损")
        case .hires: return String(localized: "Hi-Res 无损")
        case .jyeffect: return String(localized: "高清臻音")
        case .sky: return String(localized: "沉浸环绕声")
        case .jymaster: return String(localized: "超清母带")
        }
    }

    /// Platform-exclusive tiers (spatial / master), shown with a note that
    /// they are probed live from the current playback source.
    var isPlatformSpecific: Bool {
        switch self {
        case .jyeffect, .sky, .jymaster: return true
        default: return false
        }
    }

    init?(lxType: String) {
        switch lxType.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
        case "128", "128k", "m4a", "mp3", "standard": self = .standard
        case "higher": self = .higher
        case "320", "320k", "exhigh": self = .exhigh
        case "flac", "lossless", "ape": self = .lossless
        case "flac24bit", "flac24", "hires", "highres": self = .hires
        case "jyeffect", "atmos", "immersive": self = .jyeffect
        case "sky", "surround", "spatial", "spatial-audio": self = .sky
        case "jymaster", "master", "master_quality", "master-quality": self = .jymaster
        default: return nil
        }
    }
}

enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return String(localized: "跟随系统")
        case .light: return String(localized: "浅色")
        case .dark: return String(localized: "深色")
        }
    }

    var systemImage: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// What to show above Japanese lyrics.
enum LyricsAnnotation: String, CaseIterable, Identifiable {
    case off
    case romaji
    case furigana

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return String(localized: "关闭")
        case .romaji: return String(localized: "罗马音")
        case .furigana: return String(localized: "汉字读音")
        }
    }
}

/// Player progress-bar style （进度条样式）, switchable in
/// 设置 › 外观、歌词与交互. All styles keep the dancing waveform,
/// the chorus marker and drag-to-seek; only the drawing differs.
enum ProgressBarStyle: String, CaseIterable, Identifiable {
    /// 版本五：鎏金一线——香槟金细柱加金线贯穿，克制高级。
    case gildedLine
    /// 版本十一：日月星辰——太阳是进度头，月亮在右端随
    /// 进度由弯月渐盈至满月，黄道细线与星野融入背景。
    case sunMoonStars
    case fluidCapsule
    case acousticWaveform
    case harmonicWave
    case chorusSegments
    case auroraGlow
    /// 借鉴 huami1314/Awe 玻璃胶囊条：整条胶囊填充即进度，
    /// 左旋转封面、歌名歌词、时间、收藏。原七种不变。
    case aweCapsule

    var id: String { rawValue }



    var title: String {
        switch self {
        case .gildedLine: return String(localized: "鎏金一线")
        case .sunMoonStars: return String(localized: "日月星辰")
        case .fluidCapsule: return String(localized: "流体胶囊")
        case .acousticWaveform: return String(localized: "动态声波")
        case .harmonicWave: return String(localized: "律动波浪")
        case .chorusSegments: return String(localized: "高潮分段")
        case .auroraGlow: return String(localized: "光晕极光条")
        case .aweCapsule: return String(localized: "胶囊唱片")
        }
    }
}

/// Capsule transition style （胶囊过渡）, switchable in
/// 设置 › 外观、歌词与交互 (洋洋 2026-12-31: 三种手感都做、放设置里).
/// All three keep the shared-element capsule flight (cover/title/
/// lyric/heart correspond 1:1), follow-finger pull-down and the
/// Reduce Motion fade; only spring, card travel and fade differ.
enum CapsuleTransitionStyle: String, CaseIterable, Identifiable {
    /// 液态绽放 (default): glass shell blooms from the capsule,
    /// slight spring rebound, shared elements lead, card follows.
    case liquidBloom
    /// 丝滑飞入: longer travel, near-critically damped, no bounce.
    case smoothFly
    /// 轻盈淡入: short, small travel, gentle cross-fade.
    case lightFade

    var id: String { rawValue }

    var title: String {
        switch self {
        case .liquidBloom: return String(localized: "液态绽放")
        case .smoothFly: return String(localized: "丝滑飞入")
        case .lightFade: return String(localized: "轻盈淡入")
        }
    }

    var subtitle: String {
        switch self {
        case .liquidBloom: return String(localized: "胶囊像液态玻璃绽放成播放页，带一点回弹（默认）。")
        case .smoothFly: return String(localized: "行程更长、落点稳，不回弹。")
        case .lightFade: return String(localized: "行程最短，轻轻淡入淡出。")
        }
    }

    var expandDuration: Double {
        switch self {
        case .liquidBloom: return 0.58
        case .smoothFly: return 0.66
        case .lightFade: return 0.42
        }
    }
    var dismissDuration: Double {
        switch self {
        case .liquidBloom: return 0.48
        case .smoothFly: return 0.56
        case .lightFade: return 0.36
        }
    }
    /// Spring damping: bloom rebounds a touch, fly lands flat,
    /// fade is critically damped.
    var springDamping: Double {
        switch self {
        case .liquidBloom: return 0.86
        case .smoothFly: return 0.94
        case .lightFade: return 1.0
        }
    }
    /// Card start offset as a fraction of page height (opening).
    var cardTravelFactor: Double {
        switch self {
        case .liquidBloom: return 0.10
        case .smoothFly: return 0.22
        case .lightFade: return 0.04
        }
    }
    var cardStartScale: Double {
        switch self {
        case .liquidBloom: return 0.97
        case .smoothFly: return 0.94
        case .lightFade: return 0.985
        }
    }
    /// Corner radius the card morphs from/to (capsule-like shell).
    var cardCornerRadius: Double {
        switch self {
        case .liquidBloom: return 36
        case .smoothFly: return 28
        case .lightFade: return 20
        }
    }
    /// Card follow delay: shared elements lead in bloom, move
    /// together in fly/fade (emil-design-eng choreography).
    var cardDelayFactor: Double {
        switch self {
        case .liquidBloom: return 0.06
        case .smoothFly, .lightFade: return 0
        }
    }
    /// Opening card alpha: only lightFade cross-fades; the other
    /// two stay opaque so homepage text never ghosts through.
    var cardStartAlpha: Double {
        switch self {
        case .liquidBloom, .smoothFly: return 1
        case .lightFade: return 0.35
        }
    }
}

@MainActor
final class SettingsManager: ObservableObject {
    static let shared = SettingsManager()

    /// Internal rather than private: `AudioCache` reads its own limit straight
    /// from `UserDefaults` before any settings object exists, and must spell
    /// the key the same way.
    enum Keys {
        static let quality = "settings.audioQuality"
        /// Playback tier on a metered (cellular) connection.
        static let cellularQuality = "settings.cellularAudioQuality"
        /// Player background style (flowing light / blurred artwork).
        static let playerBackgroundStyle = "settings.playerBackgroundStyle"
        /// Blur radius of the blurred-artwork background.
        static let playerBackgroundBlur = "settings.playerBackgroundBlur"
        /// Colour saturation of the player background, 0...2.0.
        static let playerBackgroundSaturation = "settings.playerBackgroundSaturation"
        /// Whether the cover shrinks while the song is paused.
        static let shrinksPausedArtwork = "settings.shrinksPausedArtwork"
        /// When the player page keeps the screen awake.
        static let playerScreenAwakeMode = "settings.playerScreenAwakeMode"
        /// Whether the player page volume slider drives the system volume,
        /// an independent app volume, or is hidden.
        static let volumeControlMode = "settings.volumeControlMode"
        static let highestQuality = "settings.alwaysHighestAudioQuality"
        /// Whether playback may use the platforms' official audio sources.
        static let enableOfficialSource = "settings.enableOfficialSource"
        static let sourceChainOrder = "settings.sourceChainOrder"
        /// Whether playback keeps playing alongside other apps' audio.
        static let allowMixWithOtherApps = "settings.allowMixWithOtherApps"
        static let appearance = "settings.appearance"
        static let showTranslation = "settings.showLyricsTranslation"
        static let showRomaji = "settings.showLyricsRomaji"  // migrated to `annotation`
        static let annotation = "settings.lyricsAnnotation"
        static let verbatimLyrics = "settings.verbatimLyrics"
        /// Whether the active lyric line jumps word by word as it is sung.
        static let lyricsWordJump = "settings.lyricsWordJump"
        static let volume = "settings.volume"
        static let fmMode = "settings.fmMode"
        /// Gray-track unblocking is always on; these settings were removed.
        static let legacyUnblock = ["settings.enableUnblock", "settings.enabledUnblockSources"]
        static let autoCheckUpdates = "settings.autoCheckUpdates"
        static let desktopLyrics = "settings.showDesktopLyrics"
        #if os(macOS)
        static let automix = "settings.automixEnabled"
        static let automixTransitions = "settings.automixTransitions"
        static let automixOrder = "settings.automixOrder"
        static let loudnessCompensation = "settings.loudnessCompensation"
        static let audioCacheLimit = "settings.audioCacheLimit"
        static let outputDevice = "settings.outputDeviceUID"
        #endif
        static let desktopLyricsCentered = "settings.desktopLyricsCentered"
        static let mainWindowAmbientBackground = "settings.showMainWindowAmbientBackground"
        static let mainWindowAmbientBackgroundIntensity = "settings.mainWindowAmbientBackgroundIntensity"
        static let enableAudioCache = "settings.enableAudioCache"
        /// Whether matched Apple Music motion artwork replaces the still cover.
        static let motionCover = "settings.motionCoverEnabled"
        static let lockScreenLyricArtist = "settings.lockScreenLyricArtistEnabled"
        /// Lock-screen fullscreen poster for songs without official motion.
        static let lockPoster = "settings.lockPosterEnabled"
        static let lyricAmbience = "settings.lyricAmbienceEnabled"
        static let duetLyrics = "settings.duetLyricsEnabled"
        static let loudnessNormalization = "settings.loudnessNormalizationEnabled"
        static let skipSilence = "settings.skipSilenceEnabled"
        static let audioCacheSizeMB = "settings.audioCacheSizeMB"
        static let audioCacheAutomatic = "settings.audioCacheAutomatic"
        /// Phone bottom bar (Safari-style capsule bar) preferences.
        static let bottomBarScrollShrink = "settings.bottomBarScrollShrinkEnabled"
        static let bottomBarSyncedLyrics = "settings.bottomBarSyncedLyricsEnabled"
        static let twoFingerLongPressQuickPanel = "settings.twoFingerLongPressQuickPanelEnabled"
        /// Player progress-bar style (five switchable drawings).
        static let progressBarStyle = "settings.progressBarStyle"
        /// Capsule open/close transition style (three feelings).
        static let capsuleTransitionStyle = "settings.capsuleTransitionStyle"
        static let preloadCount = "settings.preloadCount"
        static let preloadWiFiOnly = "settings.preloadWiFiOnly"
    }

    @Published var audioQuality: AudioQuality {
        didSet { UserDefaults.standard.set(audioQuality.rawValue, forKey: Keys.quality) }
    }

    /// Playback tier on a metered (cellular) connection. Defaults to the same
    /// tier as Wi-Fi, so existing behaviour is unchanged until the user picks
    /// a lower one to save data.
    @Published var cellularQuality: AudioQuality {
        didSet { UserDefaults.standard.set(cellularQuality.rawValue, forKey: Keys.cellularQuality) }
    }

    /// Player background style, from the player-appearance settings page.
    @Published var playerBackgroundStyle: PlayerBackgroundStyle {
        didSet { UserDefaults.standard.set(playerBackgroundStyle.rawValue, forKey: Keys.playerBackgroundStyle) }
    }

    /// Blur radius of the blurred-artwork background.
    @Published var playerBackgroundBlur: Double {
        didSet { UserDefaults.standard.set(playerBackgroundBlur, forKey: Keys.playerBackgroundBlur) }
    }

    /// Colour saturation of the player background, 0...2.0.
    @Published var playerBackgroundSaturation: Double {
        didSet { UserDefaults.standard.set(playerBackgroundSaturation, forKey: Keys.playerBackgroundSaturation) }
    }

    /// Whether the cover shrinks while the song is paused.
    @Published var shrinksPausedArtwork: Bool {
        didSet { UserDefaults.standard.set(shrinksPausedArtwork, forKey: Keys.shrinksPausedArtwork) }
    }

    /// Real motion artwork matched from Apple Music, in the player and
    /// (iOS 26+) on the lock screen. On by default: it is the point of
    /// this app.
    @Published var motionCoverEnabled: Bool {
        didSet { UserDefaults.standard.set(motionCoverEnabled, forKey: Keys.motionCover) }
    }






    /// System lock-screen card shows the current lyric line in the
    /// artist row while playing (title row untouched); no lyric or
    /// paused restores the artist name. On by default.
    @Published var lockScreenLyricArtistEnabled: Bool {
        didSet { UserDefaults.standard.set(lockScreenLyricArtistEnabled, forKey: Keys.lockScreenLyricArtist) }
    }

    /// 锁屏大海报 (洋洋 2026-12-27, 定版 2026-12-30): owns
    /// only the framed-still poster layer. On: with no
    /// official dynamic cover, the framed complete cover
    /// mounts on the tall 3:4 key and iOS presents the
    /// auto-fullscreen poster, complete frame over a blurred
    /// fill, never cropped. Off (default): no framed layer;
    /// the lock screen keeps the small-cover presentation.
    /// The official dynamic cover is unaffected either way:
    /// it double-mounts 3:4 (primary) + 1:1, because the
    /// iPhone lock screen ignores square-only mounts.
    @Published var lockPosterEnabled: Bool {
        didSet { UserDefaults.standard.set(lockPosterEnabled, forKey: Keys.lockPoster) }
    }

    /// Ambient glow behind the lock-screen lyric column, coloured
    /// by the song's mood (warm pulse / cool breath / neutral).
    /// On by default: it only tints the blurred cover, lyrics and
    /// layout are untouched, and it is the visible point of the
    /// feature. Off restores the plain blurred cover.
    @Published var lyricAmbienceEnabled: Bool {
        didSet { UserDefaults.standard.set(lyricAmbienceEnabled, forKey: Keys.lyricAmbience) }
    }

    /// Duet layout: two-voice songs split left/right (together in
    /// the middle) in the player and on the lock-screen lyric
    /// cover. On by default; songs without duet evidence render
    /// exactly as before either way.
    @Published var duetLyricsEnabled: Bool {
        didSet { UserDefaults.standard.set(duetLyricsEnabled, forKey: Keys.duetLyrics) }
    }

    /// Loudness normalization (借鉴 Spotube): per-track gain trim
    /// measured from the cached audio file's RMS level. Off by
    /// default; tracks without a cached file play at unity gain —
    /// nothing is estimated.
    @Published var loudnessNormalizationEnabled: Bool {
        didSet { UserDefaults.standard.set(loudnessNormalizationEnabled, forKey: Keys.loudnessNormalization) }
    }

    /// Skip head/tail silence measured from the cached audio
    /// file. Off by default; no cached file, no skipping.
    @Published var skipSilenceEnabled: Bool {
        didSet { UserDefaults.standard.set(skipSilenceEnabled, forKey: Keys.skipSilence) }
    }

    /// When the player page keeps the screen awake.
    @Published var playerScreenAwakeMode: PlayerScreenAwakeMode {
        didSet { UserDefaults.standard.set(playerScreenAwakeMode.rawValue, forKey: Keys.playerScreenAwakeMode) }
    }

    @Published var volumeControlMode: PlaybackVolumeControlMode {
        didSet { UserDefaults.standard.set(volumeControlMode.rawValue, forKey: Keys.volumeControlMode) }
    }

    /// Whether the current connection is metered (cellular). Written by the
    /// player service, which already observes the network; the setting is
    /// read here so `preferredPlaybackQuality` can follow the network.
    @Published var isCellularData = false

    /// The graphic equalizer and the fixed crossfade. Owned here so the
    /// settings pages and the player read the same objects.
    let equalizer = AudioEqualizerPreferences()
    let autoMix = AutoMixPreferences()
    /// Fullscreen skyline lyrics preferences.
    let skylineLyrics = SkylineLyricsPreferences()
    /// Song-recognition preferences (source and duration).
    let songRecognition = SongRecognitionPreferences()

    @Published var alwaysHighestAudioQuality: Bool {
        didSet { UserDefaults.standard.set(alwaysHighestAudioQuality, forKey: Keys.highestQuality) }
    }

    /// Playback may use the platforms' own official audio sources: each
    /// platform's playback endpoint. Off means the imported custom
    /// sources (LX scripts and MusicFree plugins) go first, and the
    /// logged-in account's platform is the fallback when they have
    /// nothing for a track.
    @Published var enableOfficialSource: Bool {
        didSet {
            UserDefaults.standard.set(enableOfficialSource, forKey: Keys.enableOfficialSource)
            // The source landscape changed: remembered misses from the
            // previous setting must not block the newly allowed tiers.
            if oldValue != enableOfficialSource {
                Task { await UnblockFailureMemory.shared.removeAll() }
            }
        }
    }

    /// `enableOfficialSource` readable off the main actor: the unblock
    /// resolver runs on background tasks, and `UserDefaults` is the source
    /// of truth the published property mirrors.
    nonisolated static var officialSourceEnabled: Bool {
        UserDefaults.standard.object(forKey: Keys.enableOfficialSource) as? Bool ?? true
    }

    /// Order of the official / custom / cross-platform source tiers.
    @Published var sourceChainOrder: AudioSourceChainOrder {
        didSet {
            UserDefaults.standard.set(sourceChainOrder.rawValue, forKey: Keys.sourceChainOrder)
            if oldValue != sourceChainOrder {
                Task { await UnblockFailureMemory.shared.removeAll() }
            }
        }
    }

    nonisolated static var currentSourceChainOrder: AudioSourceChainOrder {
        UserDefaults.standard.string(forKey: Keys.sourceChainOrder)
            .flatMap(AudioSourceChainOrder.init(rawValue:)) ?? .default
    }

    /// Play alongside other apps' audio instead of being interrupted by
    /// it. Off by default.
    @Published var allowMixWithOtherApps: Bool {
        didSet { UserDefaults.standard.set(allowMixWithOtherApps, forKey: Keys.allowMixWithOtherApps) }
    }

    /// `allowMixWithOtherApps` readable off the main actor: the audio
    /// engine configures its session off the main actor, and `UserDefaults`
    /// is the source of truth the published property mirrors.
    nonisolated static var mixWithOtherAppsEnabled: Bool {
        UserDefaults.standard.object(forKey: Keys.allowMixWithOtherApps) as? Bool ?? false
    }

    /// Karaoke words jump one by one as they are sung. Off means the active
    /// line lights up as a whole, with no per-word jump. On by default.
    @Published var lyricsWordJumpEnabled: Bool {
        didSet { UserDefaults.standard.set(lyricsWordJumpEnabled, forKey: Keys.lyricsWordJump) }
    }

    /// The tier a new stream resolves at: always the top tier when "总是最高"
    /// is on, otherwise the Wi-Fi tier on Wi-Fi and the cellular tier on a
    /// metered connection.
    var preferredPlaybackQuality: AudioQuality {
        alwaysHighestAudioQuality ? .jymaster : (isCellularData ? cellularQuality : audioQuality)
    }

    static let audioCacheSizeRangeMB = 100...10_000
    static let audioCacheSizeStepMB = 100

    /// Use locally stored audio files before resolving a remote source and
    /// retain completed remote playback for future requests.
    @Published var enableAudioCache: Bool {
        didSet { UserDefaults.standard.set(enableAudioCache, forKey: Keys.enableAudioCache) }
    }

    /// Size the song cache from the device's free space instead of
    /// `audioCacheSizeMB`; see `AutomaticCacheLimit`.
    @Published var audioCacheAutomatic: Bool {
        didSet { UserDefaults.standard.set(audioCacheAutomatic, forKey: Keys.audioCacheAutomatic) }
    }

    static func normalizedAudioCacheSizeMB(_ value: Int) -> Int {
        let boundedValue = min(
            max(value, audioCacheSizeRangeMB.lowerBound),
            audioCacheSizeRangeMB.upperBound
        )
        let distanceFromLowerBound = boundedValue - audioCacheSizeRangeMB.lowerBound
        return audioCacheSizeRangeMB.lowerBound
            + Int((Double(distanceFromLowerBound) / Double(audioCacheSizeStepMB)).rounded())
                * audioCacheSizeStepMB
    }

    @Published var audioCacheSizeMB: Int {
        didSet {
            let normalizedValue = Self.normalizedAudioCacheSizeMB(audioCacheSizeMB)
            guard normalizedValue == audioCacheSizeMB else {
                audioCacheSizeMB = normalizedValue
                return
            }
            UserDefaults.standard.set(audioCacheSizeMB, forKey: Keys.audioCacheSizeMB)
        }
    }

    /// App theme: follow the system, or force light / dark. The app root
    /// applies it via `.preferredColorScheme` on every platform; the player
    /// page keeps its own dark design.
    @Published var appearance: AppAppearance {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: Keys.appearance) }
    }


    @Published var showLyricsTranslation: Bool {
        didSet { UserDefaults.standard.set(showLyricsTranslation, forKey: Keys.showTranslation) }
    }

    /// Check for updates on launch. When off, no update sheet appears
    /// automatically; the user can still check manually (#42).
    @Published var autoCheckUpdates: Bool {
        didSet {
            UserDefaults.standard.set(autoCheckUpdates, forKey: Keys.autoCheckUpdates)
            #if os(macOS)
            UpdaterManager.shared.setAutomaticChecks(autoCheckUpdates)
            #endif
        }
    }

    /// Reading shown for Japanese lyrics: a romaji line above, furigana over
    /// the kanji, or nothing.
    @Published var lyricsAnnotation: LyricsAnnotation {
        didSet { UserDefaults.standard.set(lyricsAnnotation.rawValue, forKey: Keys.annotation) }
    }

    /// Karaoke-style word-by-word highlighting when the song has verbatim
    /// (yrc) lyrics; falls back to line highlighting when it doesn't.
    @Published private(set) var verbatimLyrics = true

    /// Floating desktop lyrics window (LyricsX-style).
    @Published var showDesktopLyrics: Bool {
        didSet { UserDefaults.standard.set(showDesktopLyrics, forKey: Keys.desktopLyrics) }
    }
    #if os(macOS)

    /// The AutoMix master switch. Off means no per-track analysis at all, and
    /// every sub-setting below is inert. Opt-in: AutoMix costs CPU (analysis),
    /// sometimes network (the order's candidates),
    /// so it does not turn itself on. macOS-only for now (spec §7).
    @Published var automixEnabled: Bool {
        didSet { UserDefaults.standard.set(automixEnabled, forKey: Keys.automix) }
    }

    /// Beat-matched / crossfaded hand-overs between queue tracks. Off still
    /// gives gapless playback, and off is *only* a statement about the seam:
    /// analysis still runs when another sub-setting below wants it.
    @Published var automixTransitionsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(automixTransitionsEnabled,
                                      forKey: Keys.automixTransitions)
        }
    }

    /// The `.autoMix` queue order — reorder the queue by how well the seams
    /// come out. It scores candidates, which means downloading tracks the
    /// listener has not asked for yet, so it is off by default even under an
    /// AutoMix that is on.
    @Published var automixOrderEnabled: Bool {
        didSet { UserDefaults.standard.set(automixOrderEnabled, forKey: Keys.automixOrder) }
    }

    /// Even out mastering loudness differences between songs, so the next
    /// track does not arrive several dB louder. Needs AutoMix's per-track
    /// analysis, so it is inert while AutoMix is off.
    @Published var loudnessCompensationEnabled: Bool {
        didSet {
            UserDefaults.standard.set(loudnessCompensationEnabled,
                                      forKey: Keys.loudnessCompensation)
        }
    }

    /// Audio cache LRU limit in bytes; 0 = unlimited. AudioCache reads the
    /// same defaults key at startup and receives changes from here.
    @Published var audioCacheLimit: Int64 {
        didSet {
            UserDefaults.standard.set(audioCacheLimit, forKey: Keys.audioCacheLimit)
            Task { await EngineAudioCache.shared.setLimitBytes(audioCacheLimit) }
        }
    }

    /// CoreAudio UID of the chosen output device; "" follows the system
    /// default. UID rather than the numeric AudioDeviceID, which is not
    /// stable across launches. Written by `AudioOutputController`.
    @Published var outputDeviceUID: String {
        didSet { UserDefaults.standard.set(outputDeviceUID, forKey: Keys.outputDevice) }
    }
    #endif

    /// Lock the desktop-lyrics capsule to the horizontal centre of the screen
    /// instead of the free-drag position (#48).
    @Published var desktopLyricsCentered: Bool {
        didSet { UserDefaults.standard.set(desktopLyricsCentered, forKey: Keys.desktopLyricsCentered) }
    }

    static let mainWindowAmbientBackgroundIntensityRange = 0.5...1.5

    #if os(macOS)
    /// Default song-cache ceiling, shared with `AudioCache` so the two cannot
    /// disagree about what "unset" means.
    nonisolated static let defaultAudioCacheLimit: Int64 = 2_147_483_648  // 2 GB
    #endif

    /// Show the current artwork's colours as a soft tint behind the main interface.
    @Published var showMainWindowAmbientBackground: Bool {
        didSet {
            UserDefaults.standard.set(
                showMainWindowAmbientBackground,
                forKey: Keys.mainWindowAmbientBackground
            )
        }
    }

    /// Multiplier applied to the main interface's artwork tint.
    @Published var mainWindowAmbientBackgroundIntensity: Double {
        didSet {
            UserDefaults.standard.set(
                mainWindowAmbientBackgroundIntensity,
                forKey: Keys.mainWindowAmbientBackgroundIntensity
            )
        }
    }

    /// Phone bottom bar shrinks while scrolling down and expands again
    /// scrolling up / back at the top (Safari-style). On by default.
    /// Manual shrink/expand by swiping the centre capsule works either way.
    @Published var bottomBarScrollShrinkEnabled: Bool {
        didSet { UserDefaults.standard.set(bottomBarScrollShrinkEnabled, forKey: Keys.bottomBarScrollShrink) }
    }

    /// Centre mini-player capsule's second line shows the realtime synced
    /// lyric instead of the artist. Off by default.
    @Published var bottomBarSyncedLyricsEnabled: Bool {
        didSet { UserDefaults.standard.set(bottomBarSyncedLyricsEnabled, forKey: Keys.bottomBarSyncedLyrics) }
    }

    /// Two-finger long press on the bottom bar opens the quick-plugin
    /// panel. On by default; the settings top-left entry stays either way.
    @Published var twoFingerLongPressQuickPanelEnabled: Bool {
        didSet {
            UserDefaults.standard.set(twoFingerLongPressQuickPanelEnabled,
                                      forKey: Keys.twoFingerLongPressQuickPanel)
        }
    }
    /// Player progress-bar style. Defaults to 鎏金一线; a stored style that no longer exists falls back
    /// to it too.
    /// 借鉴 Antunes: how many upcoming tracks to preload ahead (1...10).
    @Published var preloadCount: Int {
        didSet { UserDefaults.standard.set(min(max(preloadCount,1),10), forKey: Keys.preloadCount) }
    }
    /// Only preload on Wi-Fi (default on, saves cellular data).
    @Published var preloadWiFiOnly: Bool {
        didSet { UserDefaults.standard.set(preloadWiFiOnly, forKey: Keys.preloadWiFiOnly) }
    }
    @Published var progressBarStyle: ProgressBarStyle {
        didSet { UserDefaults.standard.set(progressBarStyle.rawValue, forKey: Keys.progressBarStyle) }
    }
    @Published var capsuleTransitionStyle: CapsuleTransitionStyle {
        didSet { UserDefaults.standard.set(capsuleTransitionStyle.rawValue, forKey: Keys.capsuleTransitionStyle) }
    }
    private init() {
        let defaults = UserDefaults.standard
        audioQuality = defaults.string(forKey: Keys.quality).flatMap(AudioQuality.init(rawValue:)) ?? .exhigh
        cellularQuality = defaults.string(forKey: Keys.cellularQuality).flatMap(AudioQuality.init(rawValue:)) ?? .exhigh
        playerBackgroundStyle = defaults.string(forKey: Keys.playerBackgroundStyle).flatMap(PlayerBackgroundStyle.init(rawValue:)) ?? .flowingLight
        playerBackgroundBlur = defaults.object(forKey: Keys.playerBackgroundBlur) as? Double ?? 20
        let storedSaturation = defaults.object(forKey: Keys.playerBackgroundSaturation) as? Double ?? 1.0
        playerBackgroundSaturation = min(max(storedSaturation, 0), 2.0)
        shrinksPausedArtwork = defaults.object(forKey: Keys.shrinksPausedArtwork) as? Bool ?? true
        motionCoverEnabled = defaults.object(forKey: Keys.motionCover) as? Bool ?? true
        lockScreenLyricArtistEnabled = defaults.object(forKey: Keys.lockScreenLyricArtist) as? Bool ?? true
        lockPosterEnabled = defaults.object(forKey: Keys.lockPoster) as? Bool ?? false
        lyricAmbienceEnabled = defaults.object(forKey: Keys.lyricAmbience) as? Bool ?? true
        duetLyricsEnabled = defaults.object(forKey: Keys.duetLyrics) as? Bool ?? true
        loudnessNormalizationEnabled = defaults.object(forKey: Keys.loudnessNormalization) as? Bool ?? false
        skipSilenceEnabled = defaults.object(forKey: Keys.skipSilence) as? Bool ?? false
        playerScreenAwakeMode = defaults.string(forKey: Keys.playerScreenAwakeMode).flatMap(PlayerScreenAwakeMode.init(rawValue:)) ?? .lyrics
        volumeControlMode = defaults.string(forKey: Keys.volumeControlMode).flatMap(PlaybackVolumeControlMode.init(rawValue:)) ?? .system
        alwaysHighestAudioQuality = defaults.bool(forKey: Keys.highestQuality)
        enableOfficialSource = defaults.object(forKey: Keys.enableOfficialSource) as? Bool ?? true
        sourceChainOrder = defaults.string(forKey: Keys.sourceChainOrder)
            .flatMap(AudioSourceChainOrder.init(rawValue:)) ?? .default
        allowMixWithOtherApps = defaults.object(forKey: Keys.allowMixWithOtherApps) as? Bool ?? false
        lyricsWordJumpEnabled = defaults.object(forKey: Keys.lyricsWordJump) as? Bool ?? true
        enableAudioCache = defaults.object(forKey: Keys.enableAudioCache) as? Bool ?? true
        // A size somebody chose stays chosen; the untouched default becomes automatic.
        audioCacheAutomatic = defaults.object(forKey: Keys.audioCacheAutomatic) as? Bool
            ?? (defaults.object(forKey: Keys.audioCacheSizeMB) as? Int).map { $0 == AudioCache.defaultMaximumSizeMB } ?? true
        let storedAudioCacheSizeMB = defaults.object(forKey: Keys.audioCacheSizeMB) as? Int
            ?? AudioCache.defaultMaximumSizeMB
        let normalizedAudioCacheSizeMB = Self.normalizedAudioCacheSizeMB(storedAudioCacheSizeMB)
        audioCacheSizeMB = normalizedAudioCacheSizeMB
        defaults.set(normalizedAudioCacheSizeMB, forKey: Keys.audioCacheSizeMB)
        appearance = defaults.string(forKey: Keys.appearance).flatMap(AppAppearance.init(rawValue:)) ?? .dark
        defaults.removeObject(forKey: "settings.nowPlayingMode")
        showLyricsTranslation = defaults.object(forKey: Keys.showTranslation) as? Bool ?? true
        // Carry over the old on/off romaji toggle for anyone who had it on.
        let storedAnnotation = defaults.string(forKey: Keys.annotation).flatMap(LyricsAnnotation.init)
            ?? (defaults.bool(forKey: Keys.showRomaji) ? .romaji : .off)
        // 1.1.7: furigana （汉字读音） is a first-class annotation
        // again alongside romaji; keep whichever was stored.
        let annotation = storedAnnotation
        lyricsAnnotation = annotation
        defaults.set(annotation.rawValue, forKey: Keys.annotation)
        defaults.set(true, forKey: Keys.verbatimLyrics)
        Keys.legacyUnblock.forEach(defaults.removeObject(forKey:))
        autoCheckUpdates = defaults.object(forKey: Keys.autoCheckUpdates) as? Bool ?? true
        showDesktopLyrics = defaults.object(forKey: Keys.desktopLyrics) as? Bool ?? false
        #if os(macOS)
        automixEnabled = defaults.object(forKey: Keys.automix) as? Bool ?? false
        automixTransitionsEnabled =
            defaults.object(forKey: Keys.automixTransitions) as? Bool ?? true
        automixOrderEnabled = defaults.object(forKey: Keys.automixOrder) as? Bool ?? false
        loudnessCompensationEnabled =
            defaults.object(forKey: Keys.loudnessCompensation) as? Bool ?? true
        audioCacheLimit = (defaults.object(forKey: Keys.audioCacheLimit) as? Int64)
            ?? Self.defaultAudioCacheLimit
        outputDeviceUID = defaults.string(forKey: Keys.outputDevice) ?? ""
        #endif
        desktopLyricsCentered = defaults.object(forKey: Keys.desktopLyricsCentered) as? Bool ?? false
        showMainWindowAmbientBackground =
            defaults.object(forKey: Keys.mainWindowAmbientBackground) as? Bool ?? false
        let storedAmbientBackgroundIntensity = defaults.object(
            forKey: Keys.mainWindowAmbientBackgroundIntensity
        ) as? Double ?? 1
        mainWindowAmbientBackgroundIntensity = min(
            max(storedAmbientBackgroundIntensity, Self.mainWindowAmbientBackgroundIntensityRange.lowerBound),
            Self.mainWindowAmbientBackgroundIntensityRange.upperBound
        )
        bottomBarScrollShrinkEnabled =
            defaults.object(forKey: Keys.bottomBarScrollShrink) as? Bool ?? true
        bottomBarSyncedLyricsEnabled =
            defaults.object(forKey: Keys.bottomBarSyncedLyrics) as? Bool ?? false
        twoFingerLongPressQuickPanelEnabled =
            defaults.object(forKey: Keys.twoFingerLongPressQuickPanel) as? Bool ?? true
        preloadCount = min(max(defaults.object(forKey: Keys.preloadCount) as? Int ?? 3, 1), 10)
        preloadWiFiOnly = defaults.object(forKey: Keys.preloadWiFiOnly) as? Bool ?? true
        progressBarStyle = defaults.string(forKey: Keys.progressBarStyle)
            .flatMap(ProgressBarStyle.init(rawValue:)) ?? .gildedLine
        capsuleTransitionStyle = defaults.string(forKey: Keys.capsuleTransitionStyle)
            .flatMap(CapsuleTransitionStyle.init(rawValue:)) ?? .liquidBloom
    }
}
