import Foundation

// MARK: - NetEase audio matcher (MeloX's audio_match port)

struct AudioMatchResponse: Decodable {
    let code: Int
    let data: AudioMatchData?
}

struct AudioMatchData: Decodable {
    let result: [AudioMatchCandidate]?
}

/// One candidate from the matcher. The song decodes leniently: a candidate
/// whose song JSON doesn't parse as a Track is dropped instead of failing
/// the whole response.
struct AudioMatchCandidate: Decodable {
    let song: Track?
    let startTime: Int?

    private enum CodingKeys: String, CodingKey {
        case song, startTime
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        song = try? container.decode(Track.self, forKey: .song)
        startTime = try? container.decode(Int.self, forKey: .startTime)
    }
}

extension NeteaseAPI {
    private static let audioMatchQueryValueAllowed: CharacterSet = {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'()")
        return allowed
    }()

    /// NetEase's public audio matcher (mirrors @neteaseapireborn/api's
    /// audio_match.js exactly: this is NetEase's original public matcher,
    /// not a proxy route). It only ever returns songs that exist in
    /// NetEase's library — the fingerprint and the matcher are both
    /// NetEase's own. Works regardless of which platform tab is active.
    static func audioMatches(
        fingerprint: String,
        duration: Int
    ) async throws -> [AudioMatchCandidate] {
        guard !fingerprint.isEmpty,
              (1...15).contains(duration),
              let encodedFingerprint = fingerprint.addingPercentEncoding(
                withAllowedCharacters: Self.audioMatchQueryValueAllowed
              ) else {
            throw NeteaseAPIError.decoding("audio_match")
        }

        var components = URLComponents(
            string: "https://interface.music.163.com/api/music/audio/match"
        )
        components?.percentEncodedQuery = [
            "sessionId=0123456789abcdef",
            "algorithmCode=shazam_v2",
            "duration=\(duration)",
            "rawdata=\(encodedFingerprint)",
            "times=1",
            "decrypt=1",
        ].joined(separator: "&")
        guard let url = components?.url else {
            throw NeteaseAPIError.decoding("audio_match")
        }

        let data = try await client.get(url)
        let response = try client.decoded(AudioMatchResponse.self, from: data)
        return response.data?.result ?? []
    }
}

// MARK: - Cross-platform resolution
//
// The matcher only knows NetEase's library, so a matched song is mapped to
// the current platform's catalog by searching that platform for the same
// title + artist and scoring the candidates. This is the only viable way to
// make "switch platform → hear that platform's source": QQ/Kugou have no
// public fingerprint API (QQ's 2013 sound-print endpoint is dead and its
// audio format was never reverse-engineered; Kugou's fingerprint tech is
// proprietary), third-party services need API keys (ACRCloud/AudD) or an App
// ID entitlement a sideloaded app can't get (ShazamKit).

extension NeteaseAPI {
    /// Finds the same song in the current platform's catalog and returns
    /// that platform's track. Falls back to the NetEase track when the
    /// current platform has no convincing match — the caller shows which
    /// platform the track belongs to, and the player refuses to play a
    /// NetEase track while another platform is active (its usual
    /// "请先切换到歌曲所属的音乐平台" guard), so the fallback is only ever
    /// displayed, never silently played from the wrong platform.
    static func resolveToCurrentPlatform(
        _ neteaseTrack: Track
    ) async -> (track: Track, provider: MusicProvider) {
        let provider = MusicProviderContext.shared.current
        guard provider != .netease else { return (neteaseTrack, .netease) }
        let keyword = "\(neteaseTrack.name) \(neteaseTrack.artists.first?.name ?? "")"
            .trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return (neteaseTrack, .netease) }
        do {
            let result = try await search(keyword, type: .songs, limit: 5, offset: 0)
            let best = (result.songs ?? [])
                .map { ($0, matchScore(netease: neteaseTrack, candidate: $0)) }
                .filter { $0.1 >= 60 }
                .max(by: { $0.1 < $1.1 })
            if let best { return (best.0, provider) }
        } catch {
            // Search failed (network, or the platform has no search):
            // fall through to the NetEase version.
        }
        return (neteaseTrack, .netease)
    }

    /// 0–100. Title must match at least partially, otherwise the candidate
    /// is rejected outright; artist and duration confirm the match.
    /// Same title + same artist + close duration = 100.
    static func matchScore(netease: Track, candidate: Track) -> Int {
        let neteaseTitle = normalizedForMatch(netease.name)
        let candidateTitle = normalizedForMatch(candidate.name)
        guard !neteaseTitle.isEmpty, !candidateTitle.isEmpty else { return 0 }
        var score = 0
        if neteaseTitle == candidateTitle {
            score += 50
        } else if min(neteaseTitle.count, candidateTitle.count) >= 2,
                  candidateTitle.contains(neteaseTitle) || neteaseTitle.contains(candidateTitle) {
            score += 25
        } else {
            return 0
        }
        let neteaseArtists = Set(
            netease.artists.map { normalizedForMatch($0.name) }.filter { !$0.isEmpty }
        )
        let candidateArtists = Set(
            candidate.artists.map { normalizedForMatch($0.name) }.filter { !$0.isEmpty }
        )
        if !neteaseArtists.isEmpty, !candidateArtists.isEmpty {
            if !neteaseArtists.isDisjoint(with: candidateArtists) {
                score += 30
            } else if candidateArtists.contains(where: { candidate in
                neteaseArtists.contains(where: { $0.contains(candidate) || candidate.contains($0) })
            }) {
                score += 15
            }
        }
        let neteaseDuration = netease.durationMS
        let candidateDuration = candidate.durationMS
        if neteaseDuration > 0, candidateDuration > 0 {
            let difference = abs(neteaseDuration - candidateDuration)
            if difference < 3_000 {
                score += 20
            } else if difference < 10_000 {
                score += 10
            }
        }
        return score
    }

    /// Lowercase, parenthesized segments (Live / 现场版 / Remix) removed,
    /// then everything that isn't a letter or digit dropped, so
    /// "夜曲 (Live)" and "夜曲" compare equal. The full-width brackets
    /// are written as Unicode escapes so the pattern survives any
    /// encoding that mangles full-width characters.
    static func normalizedForMatch(_ text: String) -> String {
        let withoutParens = text.replacingOccurrences(
            of: "\\([^)]*\\)|\\[[^\\]]*\\]|\\\u{FF08}[^\u{FF09}]*\\\u{FF09}|\\\u{3010}[^\u{3011}]*\\\u{3011}",
            with: "",
            options: .regularExpression
        )
        return withoutParens.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }
}
