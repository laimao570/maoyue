import Foundation

/// Where a gray track's replacement audio can come from: the user's imported
/// custom sources, or one of the app's own platforms other than the track's own.
enum AudioSourceID: String, CaseIterable, Hashable, Sendable {
    case custom
    case netease
    case qq
    case kugou
    case qishui
    case kuwo
    case bilibili
    case apple

    /// Bodian has no unblock source of its own.
    init?(platform: MusicProvider) {
        switch platform {
        case .netease: self = .netease
        case .qq: self = .qq
        case .kugou: self = .kugou
        case .qishui: self = .qishui
        case .kuwo: self = .kuwo
        case .bilibili: self = .bilibili
        case .apple: self = .apple
        case .bodian: return nil
        }
    }

    var platform: MusicProvider? {
        switch self {
        case .custom: return nil
        case .netease: return .netease
        case .qq: return .qq
        case .kugou: return .kugou
        case .qishui: return .qishui
        case .kuwo: return .kuwo
        case .bilibili: return .bilibili
        case .apple: return .apple
        }
    }

    var displayName: String {
        switch self {
        case .custom: return "自定义音源"
        default: return platform?.name ?? rawValue
        }
    }

    /// Imported sources: no account, tried before the platforms.
    var isImported: Bool { platform == nil }
}

/// One tier of the playback source chain.
enum AudioSourceTier: String, CaseIterable, Sendable {
    /// The track's own platform official endpoint.
    case official
    /// The user's imported custom sources.
    case custom
    /// Other platforms (cross-platform matching).
    case crossPlatform

    var displayName: String {
        switch self {
        case .official: return "官方"
        case .custom: return "自定义"
        case .crossPlatform: return "跨平台"
        }
    }
}

/// User-adjustable order of the three source tiers. Architecture
/// borrowed from Android players' source-chain settings (see
/// ThirdPartyNotices); independent implementation. The official
/// on/off switch still gates platform APIs as before — this only
/// decides which tier is tried first. Qishui stays last inside the
/// cross-platform tier because it downloads the whole file up front.
enum AudioSourceChainOrder: String, CaseIterable, Identifiable, Sendable {
    case officialCustomCross = "official,custom,crossPlatform"
    case officialCrossCustom = "official,crossPlatform,custom"
    case customOfficialCross = "custom,official,crossPlatform"
    case customCrossOfficial = "custom,crossPlatform,official"
    case crossOfficialCustom = "crossPlatform,official,custom"
    case crossCustomOfficial = "crossPlatform,custom,official"

    var id: String { rawValue }

    /// 只列真正不同的四种：官方在中间/最后在竞速里等价，
    /// 六种里有两对选了没区别，设置里不再摆出来骗人。
    static var allCases: [AudioSourceChainOrder] {
        [.officialCustomCross, .officialCrossCustom,
         .customCrossOfficial, .crossCustomOfficial]
    }

    var tiers: [AudioSourceTier] {
        rawValue.split(separator: ",").compactMap { AudioSourceTier(rawValue: String($0)) }
    }

    var title: String {
        tiers.map(\.displayName).joined(separator: " → ")
    }

    /// Whether the official tier is attempted before the unblock
    /// tiers (custom + cross-platform, ordered between themselves
    /// by `customBeforeCross`).
    var officialFirst: Bool { tiers.first == .official }

    var customBeforeCross: Bool {
        (tiers.firstIndex(of: .custom) ?? 0) < (tiers.firstIndex(of: .crossPlatform) ?? 0)
    }

    static let `default`: AudioSourceChainOrder = .officialCustomCross
}

/// Why a stream is being resolved; budgets differ (a prefetch must not
/// hold the next track hostage, a quality-menu probe must not sweep
/// every script at full playback budget four times over).
enum UnblockPurpose: Sendable {
    case playback
    /// Prefetch skips Qishui, which downloads the whole file up front.
    case prefetch
    case qualityOptions
}

extension AudioQuality {
    /// Ladder position for race decisions: a candidate at or above the
    /// requested tier is 达标 and stops the race at once; below it, the
    /// race keeps going for the catch-up window hoping a better tier
    /// is still on its way.
    var unblockRank: Int {
        switch self {
        case .standard: return 0
        case .higher: return 1
        case .exhigh: return 2
        case .lossless: return 3
        case .hires: return 4
        case .jyeffect: return 5
        case .sky: return 6
        case .jymaster: return 7
        }
    }

    func meetsUnblockTarget(_ target: AudioQuality) -> Bool {
        unblockRank >= target.unblockRank
    }

    /// Catch-up window after the first acceptable-but-below-target
    /// stream: lossless requests wait longer, because the scripts
    /// that can serve FLAC are usually the slower ones. Kept short:
    /// every second here is silence after a tap, and a 320k stream
    /// already in hand beats six seconds of nothing.
    var unblockCatchUpWindow: TimeInterval {
        // FLAC-capable scripts are the slow ones: 2.5 s routinely
        // expired before they answered, so a fast 320k stream won
        // even with dozens of sources racing. Prefetch/address
        // warm-up absorbs most of this wait before a manual cut.
        if unblockRank >= AudioQuality.hires.unblockRank { return 4.0 }
        if unblockRank >= AudioQuality.lossless.unblockRank { return 3.5 }
        return 1.2
    }
}

/// A playable stream and the tier it actually serves, when known.
struct UnblockStream: Sendable, Equatable {
    let url: URL
    var quality: AudioQuality?
    /// Bits per second, when the source reports it.
    var bitrate: Int? = nil
    /// The unified quality title, with the reported or estimated bitrate.
    var title: String? = nil
    /// The address already passed the Range probe (live, not a trial
    /// fragment or a fake low-bitrate file), so the resolver need not
    /// probe it again.
    var probed: Bool = false
    /// The probe could not confirm the address (timeout, a server
    /// that refuses Range) but nothing proved it dead either: usable
    /// as a fallback, never a reason to stop the race early.
    var unverified: Bool = false
    /// The producing race already spent its catch-up window looking
    /// for a better tier, so an outer race should only grant a short
    /// grace instead of a second full window.
    var catchUpExhausted: Bool = false
    /// The matched recording's own duration / title / album, when the
    /// source found it by search. The relay gate compares these
    /// against the playing track before switching mid-song; nil for
    /// custom scripts, which answer by song identity instead.
    var matchedDurationMS: Int? = nil
    var matchedTitle: String? = nil
    var matchedAlbum: String? = nil

    func meetsTarget(_ target: AudioQuality) -> Bool {
        !unverified && (quality?.meetsUnblockTarget(target) ?? false)
    }
}

struct ResolvedAudioSource: Sendable {
    let id: AudioSourceID
    let url: URL
    let quality: AudioQuality?
    /// Bits per second, when the source reports it.
    let bitrate: Int?
    /// The unified quality title, with the reported or estimated bitrate.
    let title: String?
    /// Probe-inconclusive address kept as a fallback (see UnblockStream).
    var unverified: Bool = false
    var catchUpExhausted: Bool = false
    /// Matched recording identity for the relay gate (see UnblockStream).
    var matchedDurationMS: Int? = nil
    var matchedTitle: String? = nil
    var matchedAlbum: String? = nil

    var displayName: String { id.displayName }

    init(id: AudioSourceID, stream: UnblockStream) {
        self.id = id
        url = stream.url
        quality = stream.quality
        bitrate = stream.bitrate
        title = stream.title
        unverified = stream.unverified
        catchUpExhausted = stream.catchUpExhausted
        matchedDurationMS = stream.matchedDurationMS
        matchedTitle = stream.matchedTitle
        matchedAlbum = stream.matchedAlbum
    }

    init(id: AudioSourceID, url: URL, quality: AudioQuality?, bitrate: Int?, title: String?) {
        self.id = id
        self.url = url
        self.quality = quality
        self.bitrate = bitrate
        self.title = title
    }
}

/// The platform-neutral description of the song being looked for.
struct UnblockQuery: Sendable, Hashable {
    let origin: MusicProvider
    let title: String
    let artists: [String]
    let album: String
    let durationMS: Int
    /// The NetEase song ID when the track itself comes from NetEase.
    let neteaseID: Int?
    /// The track's own IDs on QQ Music or KuGou, for sources that take them directly.
    var platformSongID: Int? = nil
    var qqMid: String? = nil
    var qqMediaMid: String? = nil
    var kugouHash: String? = nil
    var kugouAlbumAudioID: String? = nil
    /// The track's own Qishui track ID (platformSongID is a hashed
    /// identifier, not this), for custom scripts declaring qs.
    var qishuiTrackID: String? = nil

    init(track: Track) {
        let platform = track.platformSong.map { MusicProvider(rawValue: $0.source.rawValue) ?? .netease } ?? .netease
        origin = platform
        title = track.name
        artists = track.artists.map(\.name).filter { !$0.isEmpty }
        album = track.album.name
        durationMS = track.durationMS
        neteaseID = platform == .netease && track.id > 0 ? track.id : nil
        if let song = track.platformSong {
            platformSongID = song.id
            qqMid = song.qqMid
            qqMediaMid = song.qqMediaMid
            kugouHash = song.kugouHash
            kugouAlbumAudioID = song.kugouAlbumAudioId
            qishuiTrackID = song.qishui?.trackID
        }
    }

    init(origin: MusicProvider, title: String, artists: [String], album: String, durationMS: Int, neteaseID: Int? = nil) {
        self.origin = origin
        self.title = title
        self.artists = artists
        self.album = album
        self.durationMS = durationMS
        self.neteaseID = neteaseID
    }

    var keyword: String {
        "\(title) \(artists.first ?? "")".trimmingCharacters(in: .whitespaces)
    }

    /// Stable per-track key for the race memory (good-address cache,
    /// remembered winning source, short failure memory). Platform IDs
    /// when the track carries them, else title/artist/duration.
    var raceKey: String {
        let identity: String
        if let neteaseID { identity = "wy:\(neteaseID)" }
        else if let qqMid { identity = "tx:\(qqMid)" }
        else if let kugouHash { identity = "kg:\(kugouHash.lowercased())" }
        else if let platformSongID { identity = "\(origin.rawValue):\(platformSongID)" }
        else {
            identity = "\(origin.rawValue):\(AudioSourceTrackMatcher.normalized(title))"
                + "|\(AudioSourceTrackMatcher.normalized(artists.first ?? ""))|\(durationMS / 1000)"
        }
        return identity
    }
}

/// One search hit on another platform, reduced to what matching needs.
struct UnblockCandidate<Payload> {
    let title: String
    let artist: String
    let album: String
    let durationMS: Int
    let payload: Payload
}

protocol UnblockSource: Sendable {
    var id: AudioSourceID { get }
    /// Whether the source can be tried at all right now (e.g. has an account).
    func isAvailable() async -> Bool
    /// Whether a signed-in account backs this source; signed-in sources go first.
    func isSignedIn() async -> Bool
    /// A full-length stream of the same recording, or nil when there is none.
    func resolve(_ query: UnblockQuery, quality: AudioQuality) async throws -> UnblockStream?
    /// Purpose-aware resolve; sources with a sweep budget override this.
    func resolve(_ query: UnblockQuery, quality: AudioQuality, purpose: UnblockPurpose) async throws -> UnblockStream?
    /// Every tier this source serves for the recording, titled like the platform menus.
    func qualityOptions(_ query: UnblockQuery) async throws -> [AudioQualityOption]
}

extension UnblockSource {
    func resolve(_ query: UnblockQuery, quality: AudioQuality, purpose: UnblockPurpose) async throws -> UnblockStream? {
        try await resolve(query, quality: quality)
    }
}

enum AudioSourceProviderError: LocalizedError {
    case invalidResponse
    case invalidURL
    case missingBitrate
    case missingStreamURL
    /// The address was probed and turned out dead, a trial fragment,
    /// or a fake low-bitrate file; the race moves to the next source.
    case rejectedStream

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "音源返回无效"
        case .invalidURL: return "音源链接无效"
        case .missingBitrate: return "音源没有返回码率"
        case .missingStreamURL: return "音源没有返回播放链接"
        case .rejectedStream: return "音源地址探活未通过（试听或失效地址）"
        }
    }
}
