import Foundation

/// Basic tiers every platform understands; the NetEase-only effects map to Hi-Res.
private func basicQuality(_ quality: AudioQuality) -> AudioQuality {
    switch quality {
    case .standard, .higher, .exhigh, .lossless, .hires: return quality
    case .jyeffect, .sky, .jymaster: return .hires
    }
}

private func providerQuality(_ quality: AudioQuality) -> ProviderAudioQuality {
    ProviderAudioQuality(rawValue: basicQuality(quality).rawValue) ?? .hires
}

private func candidates(_ songs: [ProviderSong]) -> [UnblockCandidate<ProviderSong>] {
    songs.map {
        UnblockCandidate(title: $0.name, artist: $0.artists, album: $0.album,
                         durationMS: Int($0.duration * 1000), payload: $0)
    }
}

/// Asks a source for each tier and keeps the distinct tiers it actually serves.
private func probeTiers(_ source: any UnblockSource, _ query: UnblockQuery,
                        _ tiers: [AudioQuality]) async -> [AudioQualityOption] {
    var options: [AudioQualityOption] = []
    for tier in tiers {
        guard let stream = try? await source.resolve(query, quality: tier), let served = stream.quality,
              !options.contains(where: { $0.quality == served }) else { continue }
        options.append(.init(quality: served, title: stream.title ?? AudioQualityOption.unifiedTitle(quality: served)))
    }
    return options
}

/// The matched song per source, so playback, tier switches and the quality
/// menu search each platform once.
actor UnblockMatchCache {
    static let shared = UnblockMatchCache()
    private static let lifetime: TimeInterval = 10 * 60

    private struct Key: Hashable {
        let source: AudioSourceID
        let query: UnblockQuery
    }

    private var entries: [Key: (expiry: Date, song: ProviderSong?)] = [:]

    func song(_ source: AudioSourceID, _ query: UnblockQuery,
              search: @Sendable () async throws -> [ProviderSong]) async throws -> ProviderSong? {
        let key = Key(source: source, query: query)
        let now = Date()
        if let entry = entries[key], entry.expiry > now { return entry.song }
        let song = AudioSourceTrackMatcher.best(query, in: candidates(try await search()))
        if entries.count > 300 { entries = entries.filter { $0.value.expiry > now } }
        entries[key] = (now.addingTimeInterval(Self.lifetime), song)
        return song
    }
}

// MARK: - NetEase song lookup

/// Finds the NetEase song ID of a track from another platform. Shared by the
/// custom and NetEase sources so one gray track searches NetEase only once.
actor NeteaseSongLookup {
    static let shared = NeteaseSongLookup()
    private static let lifetime: TimeInterval = 10 * 60

    private var entries: [UnblockQuery: (expiry: Date, task: Task<Int?, Error>)] = [:]

    func songID(for query: UnblockQuery) async throws -> Int? {
        if let id = query.neteaseID { return id }
        let now = Date()
        entries = entries.filter { $0.value.expiry > now }
        let task: Task<Int?, Error>
        if let entry = entries[query] {
            task = entry.task
        } else {
            task = Task { try await Self.search(query) }
            entries[query] = (now.addingTimeInterval(Self.lifetime), task)
        }
        do {
            return try await task.value
        } catch {
            // Errors are transient; only a definite answer is remembered.
            entries[query] = nil
            throw error
        }
    }

    private static func search(_ query: UnblockQuery) async throws -> Int? {
        let client = await UnblockSessionPool.shared.neteaseClient()
        let data = try await client.eapi("/cloudsearch/pc", [
            "s": query.keyword, "type": NeteaseAPI.SearchType.songs.rawValue,
            "limit": 10, "offset": 0, "total": true,
        ])
        let songs = try client.decoded(NeteaseAPI.SearchResponse.self, from: data).result?.songs ?? []
        return AudioSourceTrackMatcher.best(query, in: songs.map {
            UnblockCandidate(title: $0.name, artist: $0.artistNames, album: $0.album.name,
                             durationMS: $0.durationMS, payload: $0.id)
        })
    }
}

// MARK: - NetEase

struct NeteaseUnblockSource: UnblockSource {
    let id = AudioSourceID.netease

    func qualityOptions(_ query: UnblockQuery) async throws -> [AudioQualityOption] {
        await probeTiers(self, query, [.standard, .higher, .exhigh, .lossless, .hires])
    }

    func isAvailable() async -> Bool { true }
    func isSignedIn() async -> Bool { await UnblockSessionPool.shared.hasAccount(.netease) }

    func resolve(_ query: UnblockQuery, quality: AudioQuality) async throws -> UnblockStream? {
        guard let songID = try await NeteaseSongLookup.shared.songID(for: query) else { return nil }
        let client = await UnblockSessionPool.shared.neteaseClient()
        let data = try await client.eapi("/song/enhance/player/url/v1", [
            "ids": "[\(songID)]", "level": basicQuality(quality).rawValue, "encodeType": "flac",
        ])
        let streams: [SongURLData]
        do {
            streams = try client.decoded(NeteaseAPI.SongURLResponse.self, from: data).data
        } catch {
            throw AudioSourceProviderError.invalidResponse
        }
        guard let stream = streams.first(where: { $0.id == songID }),
              stream.code == nil || stream.code == 200
        else { throw AudioSourceProviderError.invalidResponse }
        // Matched but trial-only is 无流, not 无此歌: it rests sixty
        // seconds in the failure memory, not ten minutes, so signing
        // in unblocks the retry almost immediately.
        guard stream.freeTrialInfo == nil else { throw AudioSourceProviderError.missingStreamURL }
        guard let address = stream.url else { throw AudioSourceProviderError.missingStreamURL }
        guard !address.isEmpty else { throw AudioSourceProviderError.missingStreamURL }
        let secureAddress = address.replacingOccurrences(of: "http://", with: "https://")
        guard let url = URL(string: secureAddress) else { throw AudioSourceProviderError.invalidURL }
        // NetEase sometimes labels CD-class FLAC as Hi-Res; the
        // resolver's Range probe measures the header and corrects
        // the tier before this candidate may win, so probing here
        // too would only add a serial round trip to first sound.
        let served = stream.resolvedAudioQuality
        let title = served.map {
            AudioQualityOption.unifiedTitle(quality: $0, reportedBitrate: Double(stream.br),
                                            byteCount: Double(stream.size), durationSeconds: Double(stream.time) / 1000)
        }
        return UnblockStream(url: url, quality: served, bitrate: stream.br > 0 ? stream.br : nil, title: title)
    }
}

// MARK: - QQ Music

struct QQUnblockSource: UnblockSource {
    let id = AudioSourceID.qq

    func isAvailable() async -> Bool { true }
    func isSignedIn() async -> Bool { await UnblockSessionPool.shared.hasAccount(.qq) }

    func resolve(_ query: UnblockQuery, quality: AudioQuality) async throws -> UnblockStream? {
        let api = await UnblockSessionPool.shared.qqAPI()
        guard let song = try await Self.match(query, api: api), let mid = song.qqMid else { return nil }
        guard let result = try await api.songURLResult(songmid: mid, mediaMid: song.qqMediaMid,
                                                       quality: providerQuality(quality))
        else { throw AudioSourceProviderError.missingStreamURL }
        guard !result.url.isEmpty else { throw AudioSourceProviderError.missingStreamURL }
        guard let url = URL(string: result.url.replacingOccurrences(of: "http://", with: "https://")) else { throw AudioSourceProviderError.invalidURL }
        // No averageBitrates call here: it is a second serial API
        // round trip spent only on a title estimate, and the
        // resolver's probe measures the real bitrate and retitles
        // the stream before it may win. The quality menu still
        // shows the estimated titles.
        let title = result.quality.map { AudioQualityOption.unifiedTitle(quality: $0) }
        return UnblockStream(url: url, quality: result.quality, title: title)
    }

    /// The same tiers and estimates as QQ's own quality menu.
    func qualityOptions(_ query: UnblockQuery) async throws -> [AudioQualityOption] {
        let api = await UnblockSessionPool.shared.qqAPI()
        guard let song = try await Self.match(query, api: api), let mid = song.qqMid else { return [] }
        let rates = (try? await api.averageBitrates(songmid: mid)) ?? [:]
        var options: [AudioQualityOption] = []
        for candidate: ProviderAudioQuality in [.standard, .exhigh, .lossless, .hires] {
            guard let result = try await api.songURLResult(songmid: mid, mediaMid: song.qqMediaMid, quality: candidate),
                  let served = result.quality, !options.contains(where: { $0.quality == served }) else { continue }
            options.append(.init(quality: served, title: AudioQualityOption.unifiedTitle(
                quality: served, bitrate: rates[result.br], estimated: true)))
        }
        return options
    }

    private static func match(_ query: UnblockQuery, api: QQMusicAPI) async throws -> ProviderSong? {
        try await UnblockMatchCache.shared.song(.qq, query) {
            try await api.searchSongs(keyword: query.keyword, limit: 10)
        }
    }
}

// MARK: - KuGou

struct KugouUnblockSource: UnblockSource {
    let id = AudioSourceID.kugou

    func isAvailable() async -> Bool { true }
    func isSignedIn() async -> Bool { await UnblockSessionPool.shared.hasAccount(.kugou) }

    func resolve(_ query: UnblockQuery, quality: AudioQuality) async throws -> UnblockStream? {
        let api = await UnblockSessionPool.shared.kugouAPI()
        guard let song = try await Self.match(query, api: api) else { return nil }
        guard let result = try await api.songURLResult(song: song, quality: providerQuality(quality))
        else { throw AudioSourceProviderError.missingStreamURL }
        // KuGou signs some CDN URLs over HTTP; keep the scheme it gave.
        guard !result.url.isEmpty else { throw AudioSourceProviderError.missingStreamURL }
        guard let url = URL(string: result.url) else { throw AudioSourceProviderError.invalidURL }
        let served = result.quality.flatMap { AudioQuality(rawValue: $0.rawValue) }
        return UnblockStream(url: url, quality: served,
                             title: result.title ?? served.map { AudioQualityOption.unifiedTitle(quality: $0) })
    }

    /// KuGou's own quality menu, unchanged.
    func qualityOptions(_ query: UnblockQuery) async throws -> [AudioQualityOption] {
        let api = await UnblockSessionPool.shared.kugouAPI()
        guard let song = try await Self.match(query, api: api) else { return [] }
        return try await api.qualityOptions(song: song)
    }

    private static func match(_ query: UnblockQuery, api: KugouMusicAPI) async throws -> ProviderSong? {
        try await UnblockMatchCache.shared.song(.kugou, query) {
            try await api.searchSongs(keyword: query.keyword, limit: 10)
        }
    }
}

// MARK: - Qishui

/// Qishui downloads and decrypts the whole file before it can play, so it is
/// the slowest source and always tried last.
struct QishuiUnblockSource: UnblockSource {
    let id = AudioSourceID.qishui

    func isAvailable() async -> Bool { await UnblockSessionPool.shared.hasAccount(.qishui) }
    func isSignedIn() async -> Bool { await isAvailable() }

    func resolve(_ query: UnblockQuery, quality: AudioQuality) async throws -> UnblockStream? {
        try await Self.resolve(query, quality: quality)
    }

    @MainActor
    private static func resolve(_ query: UnblockQuery, quality: AudioQuality) async throws -> UnblockStream? {
        guard let api = UnblockSessionPool.shared.qishuiAPI(),
              let trackID = try await match(query, api: api)?.qishui?.trackID
        else { return nil }
        let resource: QishuiMusicAPI.PlaybackResource
        do {
            resource = try await api.playback(trackID: trackID, quality: basicQuality(quality))
        } catch QishuiError.previewOnly {
            throw AudioSourceProviderError.missingStreamURL
        } catch QishuiError.unavailable {
            return nil
        }
        guard !resource.url.isEmpty else { throw AudioSourceProviderError.missingStreamURL }
        guard let url = URL(string: resource.url) else { throw AudioSourceProviderError.invalidURL }
        let title = AudioQualityOption.unifiedTitle(
            quality: resource.level, reportedBitrate: resource.bitrate.map(Double.init),
            byteCount: Double(resource.size), durationSeconds: Double(resource.durationMS) / 1000)
        return UnblockStream(url: url, quality: resource.level, bitrate: resource.bitrate, title: title)
    }

    /// Qishui's stream list, titled like the other platforms.
    func qualityOptions(_ query: UnblockQuery) async throws -> [AudioQualityOption] {
        try await Self.qualityOptions(query)
    }

    @MainActor
    private static func qualityOptions(_ query: UnblockQuery) async throws -> [AudioQualityOption] {
        guard let api = UnblockSessionPool.shared.qishuiAPI(),
              let trackID = try await match(query, api: api)?.qishui?.trackID
        else { return [] }
        return try await api.playbackQualityOptions(trackID: trackID, unifiedNames: true)
    }

    @MainActor
    private static func match(_ query: UnblockQuery, api: QishuiMusicAPI) async throws -> ProviderSong? {
        try await UnblockMatchCache.shared.song(.qishui, query) {
            try await api.search(keyword: query.keyword, type: .songs, limit: 10, offset: 0).songs
        }
    }
}

// MARK: - Kuwo / Migu (guest)

struct KuwoUnblockSource: UnblockSource {
    let id = AudioSourceID.kuwo
    func isAvailable() async -> Bool { true }
    func isSignedIn() async -> Bool { false }
    func resolve(_ query: UnblockQuery, quality: AudioQuality) async throws -> UnblockStream? {
        let song = try await UnblockMatchCache.shared.song(.kuwo, query) {
            try await KuwoMusicAPI.shared.searchSongs(keyword: query.keyword, limit: 10)
        }
        guard let song, let rid = song.kuwo?.rid else { return nil }
        guard let served = try? await KuwoMusicAPI.shared.playback(rid: rid, quality: providerQuality(quality)),
              let url = URL(string: served.url) else { throw AudioSourceProviderError.missingStreamURL }
        let tier = AudioQuality(rawValue: served.quality.rawValue)
        return UnblockStream(url: url, quality: tier, bitrate: served.bitrate.map { $0 * 1000 },
                             title: tier.map { AudioQualityOption.unifiedTitle(quality: $0) })
    }
    func qualityOptions(_ query: UnblockQuery) async throws -> [AudioQualityOption] {
        await probeTiers(self, query, [.standard, .higher, .exhigh, .lossless, .hires])
    }
}

struct MiguUnblockSource: UnblockSource {
    let id = AudioSourceID.migu
    func isAvailable() async -> Bool { true }
    func isSignedIn() async -> Bool { false }
    func resolve(_ query: UnblockQuery, quality: AudioQuality) async throws -> UnblockStream? {
        let song = try await UnblockMatchCache.shared.song(.migu, query) {
            try await MiguMusicAPI.shared.searchSongs(keyword: query.keyword, limit: 10)
        }
        guard let song, let reference = song.migu else { return nil }
        guard let served = try? await MiguMusicAPI.shared.playback(reference: reference, duration: song.duration, quality: providerQuality(quality)),
              let url = URL(string: served.url) else { throw AudioSourceProviderError.missingStreamURL }
        let tier = AudioQuality(rawValue: served.quality.rawValue)
        return UnblockStream(url: url, quality: tier, bitrate: served.bitrate.map { $0 * 1000 },
                             title: tier.map { AudioQualityOption.unifiedTitle(quality: $0) })
    }
    func qualityOptions(_ query: UnblockQuery) async throws -> [AudioQualityOption] {
        await probeTiers(self, query, [.standard, .exhigh, .lossless, .hires])
    }
}

// MARK: - Bilibili / Apple Music (guest)

struct BilibiliUnblockSource: UnblockSource {
    let id = AudioSourceID.bilibili
    func isAvailable() async -> Bool { true }
    func isSignedIn() async -> Bool { false }
    func resolve(_ query: UnblockQuery, quality: AudioQuality) async throws -> UnblockStream? {
        // Strict same-recording matching: a Bilibili hit only wins when
        // title, uploader-as-artist and duration all line up (official
        // artist channels); loose MV uploads never substitute a song.
        let song = try await UnblockMatchCache.shared.song(.bilibili, query) {
            try await BilibiliMusicAPI.shared.searchSongs(keyword: query.keyword, limit: 10)
        }
        guard let song, let reference = song.bilibili else { return nil }
        guard let served = try? await BilibiliMusicAPI.shared.playback(reference: reference),
              let url = URL(string: served.url) else { throw AudioSourceProviderError.missingStreamURL }
        let tier = AudioQuality(rawValue: served.quality.rawValue)
        return UnblockStream(url: url, quality: tier, bitrate: served.bitrate.map { $0 * 1000 },
                             title: tier.map { AudioQualityOption.unifiedTitle(
                                quality: $0, reportedBitrate: served.bitrate.map { Double($0 * 1000) }) })
    }
    func qualityOptions(_ query: UnblockQuery) async throws -> [AudioQualityOption] {
        await probeTiers(self, query, [.standard])
    }
}

/// Apple Music is catalog-only as a guest: FairPlay tracks and the
/// 30-second preview are never a stream, so this source is unavailable
/// to the race and Apple-origin tracks match the same recording on the
/// other platforms instead. It stays listed so priority/identity work.
struct AppleUnblockSource: UnblockSource {
    let id = AudioSourceID.apple
    func isAvailable() async -> Bool { false }
    func isSignedIn() async -> Bool { false }
    func resolve(_ query: UnblockQuery, quality: AudioQuality) async throws -> UnblockStream? { nil }
    func qualityOptions(_ query: UnblockQuery) async throws -> [AudioQualityOption] { [] }
}
