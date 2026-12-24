import Foundation

/// Where a gray track's replacement audio can come from: the user's imported
/// custom sources, or one of the app's own platforms other than the track's own.
enum AudioSourceID: String, CaseIterable, Hashable, Sendable {
    case custom
    case netease
    case qq
    case kugou
    case qishui

    /// Bodian has no unblock source of its own.
    init?(platform: MusicProvider) {
        switch platform {
        case .netease: self = .netease
        case .qq: self = .qq
        case .kugou: self = .kugou
        case .qishui: self = .qishui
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

/// A playable stream and the tier it actually serves, when known.
struct UnblockStream: Sendable, Equatable {
    let url: URL
    let quality: AudioQuality?
    /// Bits per second, when the source reports it.
    var bitrate: Int? = nil
    /// The unified quality title, with the reported or estimated bitrate.
    var title: String? = nil
}

struct ResolvedAudioSource: Sendable {
    let id: AudioSourceID
    let url: URL
    let quality: AudioQuality?
    /// Bits per second, when the source reports it.
    let bitrate: Int?
    /// The unified quality title, with the reported or estimated bitrate.
    let title: String?

    var displayName: String { id.displayName }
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
    /// Every tier this source serves for the recording, titled like the platform menus.
    func qualityOptions(_ query: UnblockQuery) async throws -> [AudioQualityOption]
}

enum AudioSourceProviderError: LocalizedError {
    case invalidResponse
    case invalidURL
    case missingBitrate
    case missingStreamURL

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "音源返回无效"
        case .invalidURL: return "音源链接无效"
        case .missingBitrate: return "音源没有返回码率"
        case .missingStreamURL: return "音源没有返回播放链接"
        }
    }
}
