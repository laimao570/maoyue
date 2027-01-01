import Foundation

/// 音质透明账本 (1.5.2): what the last source resolution for the
/// current track actually measured — requested tier, the official
/// answer, the third-party (script / cross-platform) answer, the
/// tier and bitrate that ended up playing, who won the race and how
/// long it took. Every field is optional and only filled from real
/// resolution data; a field nobody recorded stays nil and the UI
/// prints 未记录 instead of inventing a number.
struct QualityLedger: Equatable {
    /// playbackIdentityKey of the track this entry belongs to, so a
    /// stale entry from the previous song is never shown as current.
    var trackIdentity: String = ""
    /// Tier the user asked for (总是最高 counts as 超清母带).
    var requestedTier: String?
    var alwaysHighest: Bool = false
    /// Tier / bitrate the official endpoint actually returned.
    var officialTier: String?
    var officialBitrateKbps: Int?
    /// The official answer was only a trial fragment.
    var officialTrialOnly: Bool = false
    /// Tier the winning third-party source declared / probed at,
    /// and which source that was （自定义音源 / QQ音乐 / …).
    var scriptTier: String?
    var scriptSource: String?
    /// What is actually playing now.
    var actualTier: String?
    var actualBitrateKbps: Int?
    var isTrial: Bool = false
    /// Who won: 官方 / a source display name / 本地缓存 / 已下载.
    var winner: String?
    /// Wall time of the race / resolve that produced the winner.
    var raceElapsedSeconds: Double?
    /// Sources that were tried, in chain order, when recorded.
    var attemptedSources: [String] = []
    /// Last relay （喵的接力） outcome, e.g. 已接力到QQ音乐 / 时长对不上未切.
    var relayNote: String?

    private func tierName(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "未记录" }
        return AudioQuality(rawValue: raw)?.displayName
            ?? AudioQuality(lxType: raw)?.displayName
            ?? raw.uppercased()
    }

    private func bitrateText(_ kbps: Int?) -> String {
        guard let kbps, kbps > 0 else { return "未记录" }
        return "\(kbps) kbps"
    }

    /// Why the master tier （超清母带） was not obtained, derived only
    /// from recorded facts. Nil when it was obtained or was never
    /// asked for; "未记录" when the resolution left no evidence.
    var masterNote: String? {
        if actualTier == AudioQuality.jymaster.rawValue {
            return "已拿到超清母带"
        }
        let wantedMaster = alwaysHighest
            || requestedTier == AudioQuality.jymaster.rawValue
        guard wantedMaster else { return nil }
        if officialTrialOnly || isTrial {
            return "官方只给试听片段，第三方也没有完整版"
        }
        if let officialTier, officialTier != AudioQuality.jymaster.rawValue {
            if let scriptSource {
                return "官方最高只给\(tierName(officialTier))，已接力到\(scriptSource)的\(tierName(scriptTier))"
            }
            return "官方最高只给\(tierName(officialTier))"
        }
        if let scriptSource {
            return "官方未给出更高档，已用\(scriptSource)的\(tierName(scriptTier))"
        }
        return "未记录"
    }

    /// Display rows for the quality badge panel. Real data only.
    var lines: [String] {
        var rows: [String] = []
        rows.append("音质账本")
        rows.append("请求档位：\(alwaysHighest ? "总是最高" : tierName(requestedTier))")
        rows.append("官方档位：\(officialTrialOnly ? "仅试听" : tierName(officialTier))"
            + " · \(bitrateText(officialBitrateKbps))")
        if let scriptSource {
            rows.append("第三方档位：\(tierName(scriptTier))（\(scriptSource)）")
        } else {
            rows.append("第三方档位：未记录")
        }
        rows.append("实际播放：\(isTrial ? "试听片段" : tierName(actualTier))"
            + " · \(bitrateText(actualBitrateKbps))")
        if let masterNote {
            rows.append("母带：\(masterNote)")
        }
        if let winner {
            let elapsed = raceElapsedSeconds.map {
                String(format: " · 用时 %.1f 秒", $0)
            } ?? " · 用时未记录"
            rows.append("竞速赢家：\(winner)\(elapsed)")
        } else {
            rows.append("竞速赢家：未记录")
        }
        if !attemptedSources.isEmpty {
            rows.append("试过的来源：\(attemptedSources.joined(separator: "、"))")
        }
        if let relayNote {
            rows.append("喵的接力：\(relayNote)")
        }
        return rows
    }
}

/// 喵的接力 gate: a relay candidate may only take over mid-song
/// when it is demonstrably the same recording. The search matcher
/// already enforces title/artist/version markers and a 5 s duration
/// window before a candidate can win a race at all; relaying is
/// stricter — a known duration more than 2 s off, or a version
/// marker （现场/伴奏/翻唱…) present on only one side, refuses the
/// switch and playback stays where it is. Unknown duration/title
/// (custom scripts answer by song identity, not by search) falls
/// back to the matcher + probe evidence that produced the stream.
enum RelayValidation {
    static let maximumDurationDifferenceSeconds: TimeInterval = 2

    /// Nil accepts; otherwise the human-readable refusal reason.
    static func refusalReason(track: Track, source: ResolvedAudioSource) -> String? {
        if let matchedMS = source.matchedDurationMS, matchedMS > 0,
           track.durationMS > 0 {
            let difference = abs(Double(matchedMS - track.durationMS)) / 1000
            if difference > maximumDurationDifferenceSeconds {
                return String(format: "时长差 %.1f 秒，未接力", difference)
            }
        }
        if let matchedTitle = source.matchedTitle, !matchedTitle.isEmpty {
            let original = track.name + track.album.name
            let candidate = matchedTitle + (source.matchedAlbum ?? "")
            if AudioSourceTrackMatcher.hasVersionConflict(
                original: original, candidate: candidate) {
                return "版本标记不一致（现场/伴奏等），未接力"
            }
        }
        return nil
    }
}
