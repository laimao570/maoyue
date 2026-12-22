import Foundation

/// NetEase DJ radio (podcast) models, ported from MeloX's PodcastModels.
/// The djradio endpoints are NetEase-only, so the podcast card only shows
/// on the NetEase platform; other platforms never see these types.
struct PodcastHost: Codable, Hashable, Identifiable {
    let id: Int
    let nickname: String
    let avatarURLString: String?

    var artworkURL: URL? { avatarURLString?.resizedImageURL(320) }

    private enum CodingKeys: String, CodingKey {
        case id = "userId"
        case nickname
        case avatarURLString = "avatarUrl"
    }

    init(id: Int = 0, nickname: String = String(localized: "网易云音乐"), avatarURLString: String? = nil) {
        self.id = id
        self.nickname = nickname
        self.avatarURLString = avatarURLString
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(Int.self, forKey: .id)) ?? 0
        nickname = (try? c.decode(String.self, forKey: .nickname)) ?? String(localized: "网易云音乐")
        avatarURLString = try? c.decode(String.self, forKey: .avatarURLString)
    }
}

struct Podcast: Codable, Hashable, Identifiable {
    let id: Int
    let name: String
    let picURLString: String?
    let podcastDescription: String?
    let recommendationText: String?
    let categoryID: Int?
    let category: String?
    let secondCategory: String?
    let programCount: Int
    let subscriberCount: Int
    let playCount: Int
    let host: PodcastHost?
    var isSubscribed: Bool
    let feeType: Int?

    var artworkURL: URL? { picURLString?.resizedImageURL(320) }

    var subtitle: String? {
        recommendationText?.podcastNonempty
            ?? host?.nickname.podcastNonempty
            ?? category?.podcastNonempty
    }

    private enum CodingKeys: String, CodingKey {
        case id, name
        case picURLString = "picUrl"
        case podcastDescription = "desc"
        case recommendationText = "rcmdText"
        case legacyRecommendationText = "rcmdtext"
        case categoryID = "categoryId"
        case category, secondCategory, programCount
        case subscriberCount = "subCount"
        case playCount
        case host = "dj"
        case isSubscribed = "subed"
        case feeType = "radioFeeType"
    }

    init(id: Int, name: String, picURLString: String? = nil, podcastDescription: String? = nil,
         recommendationText: String? = nil, categoryID: Int? = nil, category: String? = nil,
         secondCategory: String? = nil, programCount: Int = 0, subscriberCount: Int = 0,
         playCount: Int = 0, host: PodcastHost? = nil, isSubscribed: Bool = false, feeType: Int? = nil) {
        self.id = id
        self.name = name
        self.picURLString = picURLString
        self.podcastDescription = podcastDescription
        self.recommendationText = recommendationText
        self.categoryID = categoryID
        self.category = category
        self.secondCategory = secondCategory
        self.programCount = programCount
        self.subscriberCount = subscriberCount
        self.playCount = playCount
        self.host = host
        self.isSubscribed = isSubscribed
        self.feeType = feeType
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(Int.self, forKey: .id)) ?? 0
        name = (try? c.decode(String.self, forKey: .name)) ?? String(localized: "未知播客")
        picURLString = try? c.decode(String.self, forKey: .picURLString)
        podcastDescription = try? c.decode(String.self, forKey: .podcastDescription)
        recommendationText = (try? c.decode(String.self, forKey: .recommendationText))
            ?? (try? c.decode(String.self, forKey: .legacyRecommendationText))
        categoryID = try? c.decode(Int.self, forKey: .categoryID)
        category = try? c.decode(String.self, forKey: .category)
        secondCategory = try? c.decode(String.self, forKey: .secondCategory)
        programCount = (try? c.decode(Int.self, forKey: .programCount)) ?? 0
        subscriberCount = (try? c.decode(Int.self, forKey: .subscriberCount)) ?? 0
        playCount = (try? c.decode(Int.self, forKey: .playCount)) ?? 0
        host = try? c.decode(PodcastHost.self, forKey: .host)
        isSubscribed = (try? c.decode(Bool.self, forKey: .isSubscribed)) ?? false
        feeType = try? c.decode(Int.self, forKey: .feeType)
    }

    // Custom encode: CodingKeys carries `legacyRecommendationText`, a
    // decode-only fallback with no stored property, so the compiler cannot
    // synthesize Encodable. Only the stored properties are encoded.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(picURLString, forKey: .picURLString)
        try c.encodeIfPresent(podcastDescription, forKey: .podcastDescription)
        try c.encodeIfPresent(recommendationText, forKey: .recommendationText)
        try c.encodeIfPresent(categoryID, forKey: .categoryID)
        try c.encodeIfPresent(category, forKey: .category)
        try c.encodeIfPresent(secondCategory, forKey: .secondCategory)
        try c.encode(programCount, forKey: .programCount)
        try c.encode(subscriberCount, forKey: .subscriberCount)
        try c.encode(playCount, forKey: .playCount)
        try c.encodeIfPresent(host, forKey: .host)
        try c.encode(isSubscribed, forKey: .isSubscribed)
        try c.encodeIfPresent(feeType, forKey: .feeType)
    }
}

struct PodcastCategory: Codable, Hashable, Identifiable {
    let id: Int
    let name: String
    let picURLString: String?

    var artworkURL: URL? { picURLString?.resizedImageURL(192) }

    private enum CodingKeys: String, CodingKey {
        case id, name
        case picURLString = "pic96x96Url"
        case fallbackPicURLString = "pic56x56Url"
    }

    init(id: Int, name: String, picURLString: String? = nil) {
        self.id = id
        self.name = name
        self.picURLString = picURLString
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(Int.self, forKey: .id)) ?? 0
        name = (try? c.decode(String.self, forKey: .name)) ?? String(localized: "播客")
        picURLString = (try? c.decode(String.self, forKey: .picURLString))
            ?? (try? c.decode(String.self, forKey: .fallbackPicURLString))
    }

    // Custom encode: CodingKeys carries `fallbackPicURLString`, a
    // decode-only fallback with no stored property, so the compiler cannot
    // synthesize Encodable. Only the stored properties are encoded.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(picURLString, forKey: .picURLString)
    }
}

struct PodcastProgramRadio: Codable, Hashable {
    let id: Int
    let name: String
    let picURLString: String?

    private enum CodingKeys: String, CodingKey {
        case id, name
        case picURLString = "picUrl"
    }

    init(id: Int, name: String, picURLString: String? = nil) {
        self.id = id
        self.name = name
        self.picURLString = picURLString
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(Int.self, forKey: .id)) ?? 0
        name = (try? c.decode(String.self, forKey: .name)) ?? String(localized: "未知播客")
        picURLString = try? c.decode(String.self, forKey: .picURLString)
    }
}

struct PodcastProgram: Codable, Hashable, Identifiable {
    let id: Int
    let name: String
    let coverURLString: String?
    let programDescription: String?
    let createTime: Int64?
    let durationMS: Int
    let listenerCount: Int
    let likedCount: Int
    let commentCount: Int
    let serialNumber: Int?
    let feeScope: Int?
    let radio: PodcastProgramRadio
    let host: PodcastHost?
    let mainSong: Track?

    var artworkURL: URL? { (coverURLString ?? radio.picURLString)?.resizedImageURL(320) }

    /// The radio this program belongs to, as a Podcast, for navigation.
    var podcastSummary: Podcast {
        Podcast(id: radio.id, name: radio.name, picURLString: radio.picURLString,
                programCount: 0, host: host)
    }

    private enum CodingKeys: String, CodingKey {
        case id, name
        case coverURLString = "coverUrl"
        case programDescription = "description"
        case createTime, listenerCount, likedCount, commentCount
        case durationMS = "duration"
        case serialNumber = "serialNum"
        case feeScope, radio
        case host = "dj"
        case mainSong
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(Int.self, forKey: .id)) ?? 0
        name = (try? c.decode(String.self, forKey: .name)) ?? String(localized: "未知节目")
        coverURLString = try? c.decode(String.self, forKey: .coverURLString)
        programDescription = try? c.decode(String.self, forKey: .programDescription)
        createTime = c.decodeFlexibleInt64IfPresent(forKey: .createTime)
        durationMS = (try? c.decode(Int.self, forKey: .durationMS)) ?? 0
        listenerCount = (try? c.decode(Int.self, forKey: .listenerCount)) ?? 0
        likedCount = (try? c.decode(Int.self, forKey: .likedCount)) ?? 0
        commentCount = (try? c.decode(Int.self, forKey: .commentCount)) ?? 0
        serialNumber = try? c.decode(Int.self, forKey: .serialNumber)
        feeScope = try? c.decode(Int.self, forKey: .feeScope)
        radio = (try? c.decode(PodcastProgramRadio.self, forKey: .radio))
            ?? PodcastProgramRadio(id: 0, name: String(localized: "未知播客"))
        host = try? c.decode(PodcastHost.self, forKey: .host)
        mainSong = try? c.decode(Track.self, forKey: .mainSong)
    }
}

extension Track {
    /// Build the playable track for a DJ program: the program's mainSong id
    /// carries the audio, while the name / host / radio are the program's own,
    /// so the player shows the episode (not the raw song record).
    /// Mirrors MeloX's `PodcastProgram.playbackSong`.
    static func podcastPlaybackTrack(for program: PodcastProgram) -> Track? {
        guard let song = program.mainSong, song.id > 0 else { return nil }
        let hostName = program.host?.nickname.podcastNonempty ?? program.radio.name
        return Track(
            id: song.id,
            name: program.name,
            platformSong: nil,
            artists: [ArtistRef(id: 0, name: hostName)],
            album: AlbumRef(id: 0, name: program.radio.name,
                            picUrl: program.coverURLString ?? program.radio.picURLString),
            durationMS: program.durationMS > 0 ? program.durationMS : song.durationMS,
            alias: [],
            transNames: [],
            fee: song.fee,
            mvID: 0,
            trackNo: program.serialNumber ?? 0,
            disc: nil,
            noCopyright: false,
            isCloud: false,
            embeddedPrivilege: nil
        )
    }
}

private extension Track {
    init(id: Int, name: String, platformSong: ProviderSong?, artists: [ArtistRef], album: AlbumRef,
         durationMS: Int, alias: [String], transNames: [String], fee: Int, mvID: Int,
         trackNo: Int, disc: String?, noCopyright: Bool, isCloud: Bool, embeddedPrivilege: TrackPrivilege?) {
        self.id = id
        self.name = name
        self.platformSong = platformSong
        self.artists = artists
        self.album = album
        self.durationMS = durationMS
        self.alias = alias
        self.transNames = transNames
        self.fee = fee
        self.mvID = mvID
        self.trackNo = trackNo
        self.disc = disc
        self.noCopyright = noCopyright
        self.isCloud = isCloud
        self.embeddedPrivilege = embeddedPrivilege
    }
}

struct PodcastPage {
    let podcasts: [Podcast]
    let hasMore: Bool
    let totalCount: Int?
}

struct PodcastProgramPage {
    let programs: [PodcastProgram]
    let hasMore: Bool
    let totalCount: Int
}

enum PodcastProgramOrder: String, CaseIterable, Identifiable {
    case newest
    case oldest

    var id: String { rawValue }

    var title: String {
        switch self {
        case .newest: return String(localized: "最新")
        case .oldest: return String(localized: "最早")
        }
    }

    var ascending: Bool { self == .oldest }
}

private extension KeyedDecodingContainer {
    func decodeFlexibleInt64IfPresent(forKey key: Key) -> Int64? {
        if let value = try? decode(Int64.self, forKey: key) { return value }
        if let value = try? decode(Double.self, forKey: key) { return Int64(value) }
        if let value = try? decode(String.self, forKey: key) { return Int64(value) }
        return nil
    }
}

extension String {
    var podcastNonempty: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

extension Int {
    /// Compact count ("1.2万") for play / subscriber counts.
    var podcastCountText: String {
        formatted(.number.notation(.compactName))
    }

    /// Duration in ms as "12:34" or "1:02:03".
    var podcastDurationText: String {
        let totalSeconds = Swift.max(self, 0) / 1_000
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, seconds) }
        return String(format: "%d:%02d", minutes, seconds)
    }
}

extension Int64 {
    var podcastDateText: String {
        Date(timeIntervalSince1970: Double(self) / 1_000)
            .formatted(.dateTime.year().month(.abbreviated).day())
    }
}
