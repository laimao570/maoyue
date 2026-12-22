import Foundation

/// How the next song is joined to the current one.
enum AutoMixMode: String, CaseIterable, Identifiable {
    case smart
    case fixed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smart: return "智能混音"
        case .fixed: return "固定交叉淡化"
        }
    }

    var description: String {
        switch self {
        case .smart: return "在设备上分析整曲的节拍、段落变化、能量与频谱，联合选择前后两首的自然衔接位置。"
        case .fixed: return "不分析歌曲，按固定时长重叠播放前后两首歌曲。"
        }
    }
}

/// Overlap length of a smart transition, in bars.
enum AutoMixTransitionBars: Int, CaseIterable, Identifiable {
    case four = 4
    case eight = 8
    case sixteen = 16

    var id: Int { rawValue }

    var title: String { "\(rawValue) 小节" }
}

/// How much of the outgoing song's tail is cut, in bars.
enum AutoMixTailCutBars: Int, CaseIterable, Identifiable {
    case none = 0
    case two = 2
    case four = 4
    case eight = 8

    var id: Int { rawValue }

    var title: String {
        rawValue == 0 ? "播放到结尾" : "提前 \(rawValue) 小节"
    }
}

/// The crossfade curve used when two songs overlap.
enum AutoMixFadeCurve: String, CaseIterable, Identifiable {
    case equalPower
    case smooth
    case linear

    var id: String { rawValue }

    var title: String {
        switch self {
        case .equalPower: return "等功率"
        case .smooth: return "平滑"
        case .linear: return "线性"
        }
    }

    var description: String {
        switch self {
        case .equalPower: return "让交叉淡化中段保持较稳定的听感响度，适合大多数歌曲。"
        case .smooth: return "开头和结尾变化更缓和，适合舒缓歌曲。"
        case .linear: return "音量按固定速度变化，效果直接。"
        }
    }

    /// Outgoing gain at progress `t` (0...1) through the fade.
    func outgoingGain(at t: Double) -> Double {
        let clamped = min(max(t, 0), 1)
        switch self {
        case .equalPower: return cos(clamped * .pi / 2)
        case .smooth: return 1 - smoothstep(clamped)
        case .linear: return 1 - clamped
        }
    }

    /// Incoming gain at progress `t` (0...1) through the fade.
    func incomingGain(at t: Double) -> Double {
        let clamped = min(max(t, 0), 1)
        switch self {
        case .equalPower: return sin(clamped * .pi / 2)
        case .smooth: return smoothstep(clamped)
        case .linear: return clamped
        }
    }

    private func smoothstep(_ t: Double) -> Double {
        t * t * (3 - 2 * t)
    }
}

/// What happens when a smart transition cannot be planned.
enum AutoMixFallbackBehavior: String, CaseIterable, Identifiable {
    case crossfade
    case shortCrossfade
    case normal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .crossfade: return "固定交叉淡化"
        case .shortCrossfade: return "短交叉淡化"
        case .normal: return "普通切歌"
        }
    }

    var description: String {
        switch self {
        case .crossfade: return "分析失败或置信度不足时，仍按设定时长重叠播放，并遵守上一首的提前结束位置。"
        case .shortCrossfade: return "分析失败时只进行 3 秒重叠，并遵守上一首的提前结束位置。"
        case .normal: return "分析失败时等待当前歌曲结束，再开始下一首。"
        }
    }
}

/// The live auto-mix state handed to the player. Equatable so the player
/// can react to real changes only.
struct AutoMixConfiguration: Equatable {
    let isEnabled: Bool
    let mode: AutoMixMode
    let transitionBars: Int
    let tailCutBars: Int
    let fixedDuration: TimeInterval
    let preloadLeadTime: TimeInterval
    let fadeCurve: AutoMixFadeCurve
    let tempoMatchingEnabled: Bool
    let maximumTempoAdjustmentPercent: Double
    let skipsQuietOpening: Bool
    let minimumAnalysisConfidence: Double
    let analyzesStreamingTracks: Bool
    let fallbackBehavior: AutoMixFallbackBehavior
}

/// Automatic mixing preferences: MeloX's smart auto-mix settings, with the
/// fixed crossfade kept alongside.
///
/// The smart mode analyses each song's beats, sections and energy on-device
/// to pick the splice point; the fixed mode just overlaps the two songs for
/// `fixedDuration` on `fadeCurve`. The settings live here; the smart engine
/// that reads them arrives in a later stage — until then the player still
/// performs the fixed crossfade.
///
/// 智能混音设置改编自 MeloX 的 AutoMixPreferences（GPL-3.0-only，见 ThirdPartyNotices/MeloX.md）。
@MainActor
final class AutoMixPreferences: ObservableObject {
    static let defaultMode: AutoMixMode = .fixed
    static let defaultTransitionBars: AutoMixTransitionBars = .eight
    static let defaultTailCutBars: AutoMixTailCutBars = .four
    static let defaultFixedDuration = 8.0
    static let fixedDurationRange = 3.0...20.0
    static let defaultPreloadLeadTime = 90.0
    static let preloadLeadTimeRange = 30.0...180.0
    static let defaultFadeCurve: AutoMixFadeCurve = .equalPower
    static let defaultTempoMatchingEnabled = true
    static let defaultMaximumTempoAdjustmentPercent = 5.0
    static let maximumTempoAdjustmentPercentRange = 1.0...8.0
    static let defaultSkipsQuietOpening = true
    static let defaultMinimumAnalysisConfidence = 0.42
    static let minimumAnalysisConfidenceRange = 0.2...0.8
    static let defaultAnalyzesStreamingTracks = true
    static let defaultFallbackBehavior: AutoMixFallbackBehavior = .crossfade

    private enum Key {
        static let enabled = "settings.autoMix.enabled"
        static let mode = "settings.autoMix.mode"
        static let transitionBars = "settings.autoMix.transitionBars"
        static let tailCutBars = "settings.autoMix.tailCutBars"
        static let fixedDuration = "settings.autoMix.fixedDuration"
        static let preloadLeadTime = "settings.autoMix.preloadLeadTime"
        static let fadeCurve = "settings.autoMix.fadeCurve"
        static let tempoMatchingEnabled = "settings.autoMix.tempoMatchingEnabled"
        static let maximumTempoAdjustmentPercent = "settings.autoMix.maximumTempoAdjustmentPercent"
        static let skipsQuietOpening = "settings.autoMix.skipsQuietOpening"
        static let minimumAnalysisConfidence = "settings.autoMix.minimumAnalysisConfidence"
        static let analyzesStreamingTracks = "settings.autoMix.analyzesStreamingTracks"
        static let fallbackBehavior = "settings.autoMix.fallbackBehavior"
    }

    @Published var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: Key.enabled) }
    }

    @Published var mode: AutoMixMode {
        didSet { defaults.set(mode.rawValue, forKey: Key.mode) }
    }

    @Published var transitionBars: AutoMixTransitionBars {
        didSet { defaults.set(transitionBars.rawValue, forKey: Key.transitionBars) }
    }

    @Published var tailCutBars: AutoMixTailCutBars {
        didSet { defaults.set(tailCutBars.rawValue, forKey: Key.tailCutBars) }
    }

    @Published var fixedDuration: Double {
        didSet {
            let clampedValue = Self.fixedDurationRange.clamped(fixedDuration)
            guard clampedValue == fixedDuration else {
                fixedDuration = clampedValue
                return
            }
            defaults.set(fixedDuration, forKey: Key.fixedDuration)
        }
    }

    @Published var preloadLeadTime: Double {
        didSet {
            let clampedValue = Self.preloadLeadTimeRange.clamped(preloadLeadTime)
            guard clampedValue == preloadLeadTime else {
                preloadLeadTime = clampedValue
                return
            }
            defaults.set(preloadLeadTime, forKey: Key.preloadLeadTime)
        }
    }

    @Published var fadeCurve: AutoMixFadeCurve {
        didSet { defaults.set(fadeCurve.rawValue, forKey: Key.fadeCurve) }
    }

    @Published var tempoMatchingEnabled: Bool {
        didSet { defaults.set(tempoMatchingEnabled, forKey: Key.tempoMatchingEnabled) }
    }

    @Published var maximumTempoAdjustmentPercent: Double {
        didSet {
            let clampedValue = Self.maximumTempoAdjustmentPercentRange.clamped(maximumTempoAdjustmentPercent)
            guard clampedValue == maximumTempoAdjustmentPercent else {
                maximumTempoAdjustmentPercent = clampedValue
                return
            }
            defaults.set(maximumTempoAdjustmentPercent, forKey: Key.maximumTempoAdjustmentPercent)
        }
    }

    @Published var skipsQuietOpening: Bool {
        didSet { defaults.set(skipsQuietOpening, forKey: Key.skipsQuietOpening) }
    }

    @Published var minimumAnalysisConfidence: Double {
        didSet {
            let clampedValue = Self.minimumAnalysisConfidenceRange.clamped(minimumAnalysisConfidence)
            guard clampedValue == minimumAnalysisConfidence else {
                minimumAnalysisConfidence = clampedValue
                return
            }
            defaults.set(minimumAnalysisConfidence, forKey: Key.minimumAnalysisConfidence)
        }
    }

    @Published var analyzesStreamingTracks: Bool {
        didSet { defaults.set(analyzesStreamingTracks, forKey: Key.analyzesStreamingTracks) }
    }

    @Published var fallbackBehavior: AutoMixFallbackBehavior {
        didSet { defaults.set(fallbackBehavior.rawValue, forKey: Key.fallbackBehavior) }
    }

    var configuration: AutoMixConfiguration {
        AutoMixConfiguration(
            isEnabled: isEnabled,
            mode: mode,
            transitionBars: transitionBars.rawValue,
            tailCutBars: tailCutBars.rawValue,
            fixedDuration: fixedDuration,
            preloadLeadTime: preloadLeadTime,
            fadeCurve: fadeCurve,
            tempoMatchingEnabled: tempoMatchingEnabled,
            maximumTempoAdjustmentPercent: maximumTempoAdjustmentPercent,
            skipsQuietOpening: skipsQuietOpening,
            minimumAnalysisConfidence: minimumAnalysisConfidence,
            analyzesStreamingTracks: analyzesStreamingTracks,
            fallbackBehavior: fallbackBehavior
        )
    }

    /// Shown on the "播放与音频" page's auto-mix row.
    var summary: String {
        guard isEnabled else { return "关闭" }
        switch mode {
        case .smart: return "智能混音"
        case .fixed: return "固定交叉淡化"
        }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isEnabled = defaults.object(forKey: Key.enabled) as? Bool ?? false
        mode = AutoMixMode(
            rawValue: defaults.string(forKey: Key.mode) ?? ""
        ) ?? Self.defaultMode
        transitionBars = AutoMixTransitionBars(
            rawValue: defaults.integer(forKey: Key.transitionBars)
        ) ?? Self.defaultTransitionBars
        if defaults.object(forKey: Key.tailCutBars) != nil {
            tailCutBars = AutoMixTailCutBars(
                rawValue: defaults.integer(forKey: Key.tailCutBars)
            ) ?? Self.defaultTailCutBars
        } else {
            tailCutBars = Self.defaultTailCutBars
        }
        fixedDuration = Self.fixedDurationRange.clamped(
            defaults.object(forKey: Key.fixedDuration) as? Double
                ?? Self.defaultFixedDuration
        )
        preloadLeadTime = Self.preloadLeadTimeRange.clamped(
            defaults.object(forKey: Key.preloadLeadTime) as? Double
                ?? Self.defaultPreloadLeadTime
        )
        fadeCurve = AutoMixFadeCurve(
            rawValue: defaults.string(forKey: Key.fadeCurve) ?? ""
        ) ?? Self.defaultFadeCurve
        tempoMatchingEnabled = defaults.object(
            forKey: Key.tempoMatchingEnabled
        ) as? Bool ?? Self.defaultTempoMatchingEnabled
        maximumTempoAdjustmentPercent =
            Self.maximumTempoAdjustmentPercentRange.clamped(
                defaults.object(
                    forKey: Key.maximumTempoAdjustmentPercent
                ) as? Double
                    ?? Self.defaultMaximumTempoAdjustmentPercent
            )
        skipsQuietOpening = defaults.object(
            forKey: Key.skipsQuietOpening
        ) as? Bool ?? Self.defaultSkipsQuietOpening
        minimumAnalysisConfidence =
            Self.minimumAnalysisConfidenceRange.clamped(
                defaults.object(
                    forKey: Key.minimumAnalysisConfidence
                ) as? Double
                    ?? Self.defaultMinimumAnalysisConfidence
            )
        analyzesStreamingTracks = defaults.object(
            forKey: Key.analyzesStreamingTracks
        ) as? Bool ?? Self.defaultAnalyzesStreamingTracks
        fallbackBehavior = AutoMixFallbackBehavior(
            rawValue: defaults.string(forKey: Key.fallbackBehavior) ?? ""
        ) ?? Self.defaultFallbackBehavior
    }

    func reset() {
        isEnabled = false
        mode = Self.defaultMode
        transitionBars = Self.defaultTransitionBars
        tailCutBars = Self.defaultTailCutBars
        fixedDuration = Self.defaultFixedDuration
        preloadLeadTime = Self.defaultPreloadLeadTime
        fadeCurve = Self.defaultFadeCurve
        tempoMatchingEnabled = Self.defaultTempoMatchingEnabled
        maximumTempoAdjustmentPercent = Self.defaultMaximumTempoAdjustmentPercent
        skipsQuietOpening = Self.defaultSkipsQuietOpening
        minimumAnalysisConfidence = Self.defaultMinimumAnalysisConfidence
        analyzesStreamingTracks = Self.defaultAnalyzesStreamingTracks
        fallbackBehavior = Self.defaultFallbackBehavior
    }
}

private extension ClosedRange where Bound == Double {
    func clamped(_ value: Double) -> Double {
        Swift.min(Swift.max(value, lowerBound), upperBound)
    }
}
