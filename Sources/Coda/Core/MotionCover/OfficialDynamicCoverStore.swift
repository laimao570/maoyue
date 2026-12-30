import Foundation
import CryptoKit
import os

/// Official dynamic covers from NetEase Cloud Music and QQ Music, in that
/// order. Apple Music stays with `MotionCoverStore` and is tried before
/// this store by the caller; this store only covers the two Chinese
/// platforms, whose official artwork is otherwise unreachable.
///
/// NetEase artwork is per song (`/api/songplay/dynamic-cover`), QQ artwork
/// is per album (`dynamicCoverVid`, a 3:4 cut, else `headVideoVid`, 1:1).
/// A track from one platform is matched on the other by strict search:
/// title, main artist, album and duration must all agree, and an ambiguous
/// result is treated as no result. The wrong moving cover is worse than
/// the right still one, so every doubt resolves to nil and the caller
/// falls through to the next layer.
///
/// Downloads land in the shared motion-covers directory with a source
/// prefix (`ne-<songId>.mp4`, `qq-<albumMid>.mp4`) so they cannot collide
/// with Apple files (`<albumId>.mp4`); the index is a separate file for
/// the same reason. Signed play URLs expire quickly (NetEase about half
/// an hour), so a URL is always exchanged fresh and the file is what is
/// kept, never the URL.
@MainActor
final class OfficialDynamicCoverStore {
    static let shared = OfficialDynamicCoverStore()

    private static let log = Logger(subsystem: "com.maoyue.app", category: "official-dynamic-cover")

    struct Entry: Codable, Equatable {
        /// File name of the video; nil for a negative entry.
        var file: String?
        /// "netease" or "qq" for a positive entry.
        var source: String?
        /// "noVideo" (the exact release was checked and has none) or
        /// "unmatched" (strict search found no candidate) for a negative.
        var negativeKind: String?
        var checkedAt: Date
        /// Matcher revision that wrote a negative entry. Negatives
        /// from an older matcher are ignored, so a matching fix
        /// (artist aliases, symbol albums) is not buried for a week
        /// behind yesterday's "unmatched".
        var matcherVersion: Int? = nil
    }

    private enum SourceOutcome {
        case video(URL)
        /// The source answered definitively and has no cover. `exact` is
        /// true when the platform's own id was checked, false when strict
        /// search simply found nothing acceptable.
        case none(exact: Bool)
        /// Network, risk control, timeout or download failure. Says
        /// nothing about whether a cover exists.
        case failure
    }

    private enum LoadResult {
        case video(URL)
        case negative(exact: Bool)
        case failure
        case cancelled
    }

    private enum Failure: Error {
        case badResponse, timeout, tooLarge, invalidMP4
    }

    /// Whole-source budget: search, guest registration, stream exchange
    /// and download included.
    private static let sourceBudget: TimeInterval = 12
    private nonisolated static let maximumFileBytes = MotionCoverStore.maximumFileBytes
    /// Cap for this store's own files; the Apple store trims the shared
    /// directory separately and may evict these, which only costs a
    /// re-download (existence is always checked before use).
    private static let maximumOwnBytes: Int64 = 150 * 1024 * 1024
    private static let noVideoLifetime: TimeInterval = 7 * 86_400
    private static let unmatchedLifetime: TimeInterval = 3_600
    private static let failureLifetime: TimeInterval = 60
    /// Cross-platform duration tolerance, seconds. The same recording
    /// differs by a second or two between catalogs; a live take or an
    /// edit differs by more, and must not match.
    private static let durationTolerance: TimeInterval = 3
    static let matcherVersion = 4

    private static let neteaseUserAgent = "NeteaseMusic 9.0.90/5038 (iPhone; iOS 16.2; zh_CN)"
    private static let neteaseWebUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36"
    private static let qqUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 QQMusic/9.0.5"
    private static let qqWebUserAgent = "Mozilla/5.0 (compatible; MSIE 9.0; Windows NT 6.1; WOW64; Trident/5.0)"

    /// Guest identity only. A real account cookie is never read or stored
    /// here; `MUSIC_A` is the anonymous token NetEase issues to a fresh
    /// device id, and it is the only credential this store persists.
    private static let guestCookieKey = "officialDynamicCover.neteaseGuestMusicA"
    private static let guestDeviceKey = "officialDynamicCover.neteaseGuestDeviceID"

    private let directory: URL
    private let defaults: UserDefaults
    private let now: () -> Date
    private let session: URLSession
    private var entries: [String: Entry]
    /// Network failures are only held for a while, and never saved.
    private var failures: [String: Date] = [:]
    private var inflight: [String: Task<LoadResult, Error>] = [:]
    /// Last lookup outcome, shown in Settings so a missing official
    /// cover is diagnosable on device instead of silent.
    private(set) var lastDiagnostic: String {
        get { defaults.string(forKey: "officialDynamicCover.lastDiagnostic") ?? "暂无记录" }
        set { defaults.set(newValue, forKey: "officialDynamicCover.lastDiagnostic") }
    }
    private func diagnose(_ text: String) {
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm:ss"
        lastDiagnostic = "\(formatter.string(from: now())) \(text)"
    }
    private var generation = 0

    init(directory: URL = CodaPaths.motionCovers,
         defaults: UserDefaults = .standard,
         now: @escaping () -> Date = Date.init,
         session: URLSession = OfficialDynamicCoverStore.defaultSession) {
        self.directory = directory
        self.defaults = defaults
        self.now = now
        self.session = session
        entries = (try? JSONDecoder().decode([String: Entry].self,
                                             from: Data(contentsOf: Self.index(in: directory)))) ?? [:]
    }

    static let defaultSession: URLSession = {
        // Cookies are handled by hand (the NetEase guest token only), so
        // nothing is accepted or stored by the session itself.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = sourceBudget
        configuration.timeoutIntervalForResource = sourceBudget
        configuration.allowsConstrainedNetworkAccess = false
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration)
    }()

    private static func index(in directory: URL) -> URL {
        directory.appendingPathComponent("official-index.json")
    }

    // MARK: - Identity

    /// Per-track key for the index and the negative/failure caches.
    /// NetEase artwork is per song, so an album key would hand one song's
    /// cover to its album siblings.
    private static func trackKey(_ track: Track) -> String {
        if let song = track.platformSong { return song.identityKey }
        if track.id > 0 { return "netease-\(track.id)" }
        let artist = MotionCoverMatcher.normalized(track.artists.first?.name ?? "")
        let title = MotionCoverMatcher.normalized(track.name)
        return "local-\(track.id)|\(artist)|\(title)"
    }

    private static func neteaseSongKey(_ songID: Int) -> String { "netease-song-\(songID)" }
    private static func qqAlbumKey(_ albumMID: String) -> String { "qq-album-\(albumMID)" }

    /// The NetEase song id when the track is NetEase's own: no platform
    /// song and a positive id is NetEase throughout the app, and a
    /// NetEase platform song carries its song id directly.
    private static func neteaseSongID(_ track: Track) -> Int? {
        if let song = track.platformSong {
            return song.source == .netease && song.id > 0 ? song.id : nil
        }
        return track.id > 0 ? track.id : nil
    }

    private static func qqAlbumMID(_ track: Track) -> String? {
        guard let song = track.platformSong, song.source == .qq,
              let mid = song.qqAlbumMID, !mid.isEmpty else { return nil }
        return mid
    }

    private struct TrackInfo {
        let title: String
        let artists: [String]
        let album: String
        let duration: TimeInterval
        /// The playing track's own cover, for fingerprint gating.
        let coverURL: URL?

        init(_ track: Track) {
            title = track.name.isEmpty ? (track.platformSong?.name ?? "") : track.name
            var names = track.artists.map(\.name).filter { !$0.isEmpty }
            if names.isEmpty, let joined = track.platformSong?.artists {
                names = joined.split(separator: "/")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            }
            artists = names
            album = track.album.name.isEmpty ? (track.platformSong?.album ?? "") : track.album.name
            duration = track.duration > 0 ? track.duration : (track.platformSong?.duration ?? 0)
            coverURL = MotionCoverMatcher.ownCoverURL(track)
        }
    }

    // MARK: - Public API

    /// The saved video for this exact track, without waiting. A QQ album
    /// file downloaded for a sibling track is deliberately not returned
    /// here: NetEase has not been tried for this song yet, and it outranks
    /// QQ. `video(for:token:)` reuses the sibling file after the NetEase
    /// attempt, so nothing is downloaded twice.
    func cached(for track: Track) -> URL? {
        // Positives from an older matcher may be cross-version
        // matches; only current-matcher positives are trusted. The
        // own-id NetEase file below is exact identity, not a match.
        if let entry = entries[Self.trackKey(track)],
           entry.matcherVersion == Self.matcherVersion,
           let file = entry.file,
           let url = existingFile(file) {
            return url
        }
        if let songID = Self.neteaseSongID(track) {
            return existingFile(Self.neteaseFileName(songID))
        }
        return nil
    }

    /// The official dynamic cover, NetEase first and QQ second, matched
    /// and downloaded when needed. The token cancels the lookup when the
    /// song changes; a cancelled lookup records no cooldown and no
    /// negative entry.
    func video(for track: Track, token: CoverWorkToken) async -> URL? {
        if token.isCancelled { return nil }
        if let url = cached(for: track),
           !(await MotionCoverQuality.isLowQualitySquare(url)) {
            try? FileManager.default.setAttributes([.modificationDate: now()], ofItemAtPath: url.path)
            return url
        }
        // A cached low-quality square (usually NetEase's) falls
        // through to the full lookup below, where the load
        // orchestration rejects it again and tries QQ instead
        // of letting it block a sharper cover forever.
        let key = Self.trackKey(track)
        let coolingDown = failures[key].map {
            now().timeIntervalSince($0) < Self.failureLifetime
        } ?? false
        if isCurrentNegative(entries[key]) || coolingDown {
            diagnose(coolingDown ? "失败冷却中（60 秒）" : "负缓存中，未重新查找")
            // NetEase was already tried for this track and answered no,
            // or failed moments ago. A QQ album file that arrived via a
            // sibling track in the meantime still counts; otherwise the
            // negative entry or the cooldown stands. Without either, the
            // lookup below runs NetEase first, as priority requires.
            if let albumMID = Self.qqAlbumMID(track),
               let url = existingFile(Self.qqFileName(albumMID)),
               !(await MotionCoverQuality.isLowQualitySquare(url)) {
                return url
            }
            return nil
        }

        // Shared between surfaces for the same song, but tied to the
        // track token: skipping cancels the lookup instead of letting it
        // run for a song nobody is hearing.
        let task = inflight[key] ?? Task { try await self.load(track, key: key) }
        inflight[key] = task
        token.onCancel { task.cancel() }
        defer { if inflight[key] == task { inflight[key] = nil } }
        do {
            switch try await task.value {
            case .video(let url):
                diagnose("命中官方动态封面 \(url.lastPathComponent)")
                return url
            case .negative(let exact):
                diagnose(exact ? "官方确认无动态封面" : "跨平台未匹配到同一首歌")
                return nil
            case .cancelled:
                return nil
            case .failure:
                diagnose("查找失败（网络/游客注册），60 秒后可重试")
                if !token.isCancelled { failures[key] = now() }
                return nil
            }
        } catch {
            if token.isCancelled || error is CancellationError { return nil }
            failures[key] = now()
            Self.log.warning("官方动态封面查找失败：\(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Drops this store's files and index. Apple files in the shared
    /// directory and the NetEase guest identity are left alone.
    func clear() {
        generation += 1
        entries = [:]
        failures = [:]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory,
                                                                  includingPropertiesForKeys: nil)) ?? []
        for file in files where Self.isOwnFile(file.lastPathComponent)
            || file.lastPathComponent.hasPrefix(".tmp-") {
            try? FileManager.default.removeItem(at: file)
        }
        try? FileManager.default.removeItem(at: Self.index(in: directory))
    }

    private static func isOwnFile(_ name: String) -> Bool {
        name == "official-index.json"
            || ((name.hasPrefix("ne-") || name.hasPrefix("qq-")) && name.hasSuffix(".mp4"))
    }

    // MARK: - Load orchestration

    private func load(_ track: Track, key: String) async throws -> LoadResult {
        let started = generation
        let info = TrackInfo(track)

        var netease = try await neteaseCover(track, info: info)
        if case .video(let url) = netease {
            if await MotionCoverQuality.isLowQualitySquare(url) {
                // Rejected, not shown: QQ may hold a sharp cut
                // of the same release. Counted as a definitive
                // "no usable cover" from NetEase so the negative
                // bookkeeping below stays honest.
                diagnose("《\(info.title)》网易方形低清已拒绝，转QQ")
                netease = .none(exact: true)
            } else {
                return finish(url, source: "netease", key: key, started: started)
            }
        }
        try Task.checkCancellation()

        var qq = try await qqCover(track, info: info)
        if case .video(let url) = qq {
            if await MotionCoverQuality.isLowQualitySquare(url) {
                diagnose("《\(info.title)》QQ方形低清已拒绝")
                qq = .none(exact: true)
            } else {
                return finish(url, source: "qq", key: key, started: started)
            }
        }

        guard generation == started else { return .cancelled }
        diagnose("《\(info.title)》网易\(Self.describe(netease)) QQ\(Self.describe(qq))")
        switch (netease, qq) {
        case (.none(let neteaseExact), .none(let qqExact)):
            // Both sources answered definitively. Only an exact-id check
            // on both sides earns the long negative lifetime; a search
            // that found nothing may succeed later as catalogs change.
            let exact = neteaseExact && qqExact
            entries[key] = Entry(file: nil, source: nil,
                                 negativeKind: exact ? "noVideo" : "unmatched",
                                 checkedAt: now(), matcherVersion: Self.matcherVersion)
            save()
            return .negative(exact: exact)
        default:
            // At least one source failed rather than answering. Writing a
            // negative here would bury a cover that may well exist behind
            // a transient error, so this is a short in-memory cooldown.
            return .failure
        }
    }

    private static func describe(_ outcome: SourceOutcome) -> String {
        switch outcome {
        case .video: return "命中"
        case .none(let exact): return exact ? "官方确认无" : "未匹配"
        case .failure: return "查找失败"
        }
    }

    private func finish(_ url: URL, source: String, key: String, started: Int) -> LoadResult {
        // Cleared meanwhile: leave nothing behind.
        guard generation == started else {
            try? FileManager.default.removeItem(at: url)
            return .cancelled
        }
        entries[key] = Entry(file: url.lastPathComponent, source: source,
                             negativeKind: nil, checkedAt: now(),
                             matcherVersion: Self.matcherVersion)
        trim(keeping: url.lastPathComponent)
        save()
        Self.log.info("已匹配官方动态封面（\(source, privacy: .public) \(url.lastPathComponent, privacy: .public)）")
        return .video(url)
    }

    // MARK: - NetEase

    private func neteaseCover(_ track: Track, info: TrackInfo) async throws -> SourceOutcome {
        let deadline = now().addingTimeInterval(Self.sourceBudget)
        let songID: Int
        let exact: Bool
        if let own = Self.neteaseSongID(track) {
            songID = own
            exact = true
        } else {
            switch try await neteaseSearch(info, deadline: deadline) {
            case .matched(let id):
                songID = id
                exact = false
            case .unmatched:
                return .none(exact: false)
            case .failure:
                return .failure
            }
        }

        let fileName = Self.neteaseFileName(songID)
        if let url = existingFile(fileName) {
            entries[Self.neteaseSongKey(songID)] = Entry(file: fileName, source: "netease",
                                                         negativeKind: nil, checkedAt: now(),
                                                         matcherVersion: Self.matcherVersion)
            return .video(url)
        }
        if isCurrentNegative(entries[Self.neteaseSongKey(songID)]) {
            return .none(exact: exact)
        }

        switch try await neteaseDynamicURL(songID: songID, deadline: deadline) {
        case .url(let remote):
            do {
                let url = try await download(remote,
                                             headers: ["User-Agent": Self.neteaseUserAgent,
                                                       "Referer": "https://music.163.com/"],
                                             fileName: fileName, expectedSize: 0,
                                             deadline: deadline)
                entries[Self.neteaseSongKey(songID)] = Entry(file: fileName, source: "netease",
                                                             negativeKind: nil, checkedAt: now(),
                                                             matcherVersion: Self.matcherVersion)
                return .video(url)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Self.log.warning("网易云动态封面下载失败：\(String(describing: error), privacy: .public)")
                return .failure
            }
        case .none:
            entries[Self.neteaseSongKey(songID)] = Entry(file: nil, source: nil,
                                                         negativeKind: "noVideo", checkedAt: now(), matcherVersion: Self.matcherVersion)
            save()
            return .none(exact: exact)
        case .failure:
            return .failure
        }
    }

    private enum SearchOutcome {
        case matched(Int)
        case unmatched
        case failure
    }

    /// Plain cloudsearch, no login: the same catalog the web player
    /// searches. Only a unique strict candidate is accepted.
    private func neteaseSearch(_ info: TrackInfo, deadline: Date) async throws -> SearchOutcome {
        guard Self.canSearch(info) else { return .unmatched }
        var components = URLComponents(string: "https://music.163.com/api/cloudsearch/pc")!
        components.queryItems = [
            URLQueryItem(name: "s", value: "\(info.title) \(info.artists[0])"),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "limit", value: "20"),
            URLQueryItem(name: "offset", value: "0"),
        ]
        let json: [String: Any]
        do {
            json = try await getJSON(components.url!,
                                     headers: ["User-Agent": Self.neteaseWebUserAgent,
                                               "Referer": "https://music.163.com/"],
                                     deadline: deadline)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .failure
        }
        guard Self.int(json["code"]) == 200,
              let songs = Self.array(Self.dictionary(json["result"])?["songs"]) else {
            return .failure
        }
        let candidates = songs.compactMap { song -> Candidate? in
            guard let id = Self.int(song["id"]), id > 0 else { return nil }
            return Candidate(id: String(id),
                             title: Self.string(song["name"]) ?? "",
                             artists: Self.array(song["ar"])?.compactMap { Self.string($0["name"]) } ?? [],
                             album: Self.string(Self.dictionary(song["al"])?["name"]) ?? "",
                             duration: TimeInterval(Self.int(song["dt"]) ?? 0) / 1000,
                             coverURL: Self.string(Self.dictionary(song["al"])?["picUrl"])
                                .flatMap(URL.init(string:)))
        }
        let strict = await coverGate(Self.strictCandidates(candidates, info: info),
                                     info: info, deadline: deadline)
        guard strict.count == 1, let id = Int(strict[0].id) else { return .unmatched }
        return .matched(id)
    }

    private enum DynamicOutcome {
        case url(URL)
        case none
        case failure
    }

    /// `GET /api/songplay/dynamic-cover?songId=` with the guest cookie.
    /// Without one the endpoint answers code 301; with a stale one it
    /// does the same, which is the signal to register a fresh guest and
    /// retry once. Code 200 with an empty `data` means the song simply
    /// has no dynamic cover.
    private func neteaseDynamicURL(songID: Int, deadline: Date) async throws -> DynamicOutcome {
        var guest = defaults.string(forKey: Self.guestCookieKey)
        if guest == nil {
            guest = try await registerGuest(deadline: deadline)
            guard guest != nil else { return .failure }
        }
        for attempt in 0..<2 {
            guard let cookie = guest else { return .failure }
            var components = URLComponents(string: "https://music.163.com/api/songplay/dynamic-cover")!
            components.queryItems = [URLQueryItem(name: "songId", value: String(songID))]
            let json: [String: Any]
            do {
                json = try await getJSON(components.url!,
                                         headers: ["User-Agent": Self.neteaseUserAgent,
                                                   "Referer": "https://music.163.com/",
                                                   "Cookie": "MUSIC_A=\(cookie)"],
                                         deadline: deadline)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return .failure
            }
            switch Self.int(json["code"]) {
            case 200:
                guard let address = Self.string(Self.dictionary(json["data"])?["videoPlayUrl"]),
                      !address.isEmpty else {
                    return .none
                }
                guard let url = Self.webURL(address) else { return .failure }
                return .url(url)
            case 301 where attempt == 0:
                // The persisted guest expired or was revoked. Drop it and
                // register a new one; a fresh guest answering 301 is a
                // plain failure, not a reason to loop.
                defaults.removeObject(forKey: Self.guestCookieKey)
                defaults.removeObject(forKey: Self.guestDeviceKey)
                guest = try await registerGuest(deadline: deadline)
                if guest == nil { return .failure }
            default:
                return .failure
            }
        }
        return .failure
    }

    /// Anonymous registration: a device id encoded the way the desktop
    /// client encodes it (`base64(device + " " + base64(md5(xor(device))))`)
    /// posted as `username`. The server rejects a share of fresh device
    /// ids with code 400, so a few attempts with new ids are normal; the
    /// first success is persisted and reused from then on.
    private func registerGuest(deadline: Date) async throws -> String? {
        for attempt in 0..<10 {
            try Task.checkCancellation()
            guard now() < deadline else { return nil }
            let device = String((UUID().uuidString + UUID().uuidString)
                .replacingOccurrences(of: "-", with: "").prefix(52)).uppercased()
            let username = Self.guestUsername(deviceID: device)
            var request = URLRequest(url: URL(string: "https://music.163.com/api/register/anonimous")!)
            request.httpMethod = "POST"
            request.setValue(Self.neteaseWebUserAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("https://music.163.com", forHTTPHeaderField: "Referer")
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
            let encoded = username.addingPercentEncoding(withAllowedCharacters: allowed) ?? username
            request.httpBody = Data("username=\(encoded)".utf8)
            do {
                let (data, response) = try await perform(request, deadline: deadline)
                let json = Self.jsonObject(data)
                if Self.int(json?["code"]) == 200,
                   let cookie = Self.guestCookie(from: response) {
                    defaults.set(cookie, forKey: Self.guestCookieKey)
                    defaults.set(device, forKey: Self.guestDeviceKey)
                    return cookie
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Fall through to the next device id.
            }
            if attempt < 9 {
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        return nil
    }

    private static func guestUsername(deviceID: String) -> String {
        let key = Array("3go8&$8*3*3h0k(2)2".utf8)
        let xored = Data(deviceID.utf8.enumerated().map { index, byte in
            byte ^ key[index % key.count]
        })
        let digest = Data(Insecure.MD5.hash(data: xored)).base64EncodedString()
        return Data("\(deviceID) \(digest)".utf8).base64EncodedString()
    }

    /// The `MUSIC_A` value out of a registration response. Only that one
    /// cookie is kept; the response also carries tracking cookies that
    /// this store has no use for.
    private static func guestCookie(from response: HTTPURLResponse) -> String? {
        // Registration sets ~25 cookies; allHeaderFields collapses them
        // into one comma-joined string and HTTPCookie parsing of that
        // merged header can drop MUSIC_A (it is not first). The token
        // itself is a long hex string, so extract it directly first.
        if let header = response.value(forHTTPHeaderField: "Set-Cookie"),
           let range = header.range(of: #"(?:^|[,;]\s*)MUSIC_A=([0-9A-Fa-f]{100,})"#,
                                    options: .regularExpression) {
            let pair = header[range]
            if let equals = pair.firstIndex(of: "=") {
                return String(pair[pair.index(after: equals)...])
            }
        }
        if let fields = response.allHeaderFields as? [String: String],
           let url = response.url {
            for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
            where cookie.name == "MUSIC_A" && cookie.value.count >= 100 {
                return cookie.value
            }
        }
        return nil
    }

    // MARK: - QQ Music

    private func qqCover(_ track: Track, info: TrackInfo) async throws -> SourceOutcome {
        let deadline = now().addingTimeInterval(Self.sourceBudget)
        let albumMID: String
        let exact: Bool
        if let own = Self.qqAlbumMID(track) {
            albumMID = own
            exact = true
        } else if let song = track.platformSong, song.source == .qq,
                  let songMID = song.qqMid, !songMID.isEmpty {
            // QQ search results do not always carry the album mid; the
            // song detail resolves it from the song mid, which is still
            // an exact identity, verified against title and singer.
            switch try await qqSongDetail(songMID: songMID, deadline: deadline) {
            case .some(let detail) where Self.detailMatches(detail, info: info):
                albumMID = detail.albumMID
                exact = true
            case .some:
                return .none(exact: false)
            case .none:
                return .failure
            }
        } else {
            switch try await qqSearch(info, deadline: deadline) {
            case .matched(let mid):
                albumMID = mid
                exact = false
            case .unmatched:
                return .none(exact: false)
            case .failure:
                return .failure
            }
        }

        let fileName = Self.qqFileName(albumMID)
        if let url = existingFile(fileName) {
            entries[Self.qqAlbumKey(albumMID)] = Entry(file: fileName, source: "qq",
                                                       negativeKind: nil, checkedAt: now(),
                                                       matcherVersion: Self.matcherVersion)
            return .video(url)
        }
        if isCurrentNegative(entries[Self.qqAlbumKey(albumMID)]) {
            return .none(exact: exact)
        }

        guard let vids = try await qqAlbumVideoIDs(albumMID: albumMID, deadline: deadline) else {
            return .failure
        }
        // The 3:4 dynamic cover outranks the 1:1 head video; the head
        // video is still tried when the dynamic one's stream fails.
        let ordered = [vids.dynamic, vids.head].compactMap { $0 }.filter { !$0.isEmpty }
        guard !ordered.isEmpty else {
            entries[Self.qqAlbumKey(albumMID)] = Entry(file: nil, source: nil,
                                                       negativeKind: "noVideo", checkedAt: now(), matcherVersion: Self.matcherVersion)
            save()
            return .none(exact: exact)
        }
        for vid in ordered {
            try Task.checkCancellation()
            guard let stream = try await qqStreamURL(vid: vid, deadline: deadline) else { continue }
            do {
                let url = try await download(stream.url,
                                             headers: ["User-Agent": Self.qqUserAgent,
                                                       "Referer": "https://y.qq.com/"],
                                             fileName: fileName, expectedSize: stream.size,
                                             deadline: deadline)
                entries[Self.qqAlbumKey(albumMID)] = Entry(file: fileName, source: "qq",
                                                           negativeKind: nil, checkedAt: now(),
                                                           matcherVersion: Self.matcherVersion)
                return .video(url)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Self.log.warning("QQ 动态封面下载失败：\(String(describing: error), privacy: .public)")
                continue
            }
        }
        return .failure
    }

    private enum QQSearchOutcome {
        case matched(String)
        case unmatched
        case failure
    }

    /// The search the app itself uses for QQ songs, then the smartbox as
    /// a fallback for networks where the search endpoint is refused: the
    /// smartbox names one song, and its detail carries the album and
    /// duration the strict match needs.
    private func qqSearch(_ info: TrackInfo, deadline: Date) async throws -> QQSearchOutcome {
        guard Self.canSearch(info) else { return .unmatched }
        var components = URLComponents(string: "https://c.y.qq.com/soso/fcgi-bin/search_for_qq_cp")!
        components.queryItems = [
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "w", value: "\(info.title) \(info.artists[0])"),
            URLQueryItem(name: "n", value: "20"),
            URLQueryItem(name: "p", value: "1"),
            URLQueryItem(name: "t", value: "0"),
        ]
        if let json = try await qqGET(components.url!,
                                      referer: "https://y.qq.com/portal/player.html",
                                      deadline: deadline),
           let list = Self.array(Self.dictionary(Self.dictionary(json["data"])?["song"])?["list"]),
           !list.isEmpty {
            let candidates = list.compactMap { item -> Candidate? in
                guard let mid = Self.string(item["albummid"]) ?? Self.string(item["albumMID"]),
                      !mid.isEmpty else { return nil }
                return Candidate(id: mid,
                                 title: Self.string(item["songname"]) ?? "",
                                 artists: Self.array(item["singer"])?.compactMap { Self.string($0["name"]) } ?? [],
                                 album: Self.string(item["albumname"]) ?? Self.string(item["albumName"]) ?? "",
                                 duration: TimeInterval(Self.int(item["interval"]) ?? 0),
                                 coverURL: Self.qqAlbumCoverURL(mid))
            }
            let strict = await coverGate(Self.strictCandidates(candidates, info: info),
                                         info: info, deadline: deadline)
            guard strict.count == 1 else { return .unmatched }
            return .matched(strict[0].id)
        }

        // Search refused or empty (the endpoint answers 500 for many
        // networks now): smartbox hits, each verified in full. The
        // title-plus-artist key often returns nothing where the bare
        // title works ("切歌 徐佳莹" empty, "切歌" hits), and the
        // first hit is not always the right song, so several keys
        // and several hits are tried before giving up.
        var triedMIDs = Set<String>()
        for key in ["\(info.title) \(info.artists[0])", info.title] {
            var smartbox = URLComponents(string: "https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg")!
            smartbox.queryItems = [
                URLQueryItem(name: "format", value: "json"),
                URLQueryItem(name: "s_from", value: "pc_header"),
                URLQueryItem(name: "type", value: "1"),
                URLQueryItem(name: "key", value: key),
            ]
            guard let json = try await qqGET(smartbox.url!, referer: "https://y.qq.com/", deadline: deadline) else {
                continue
            }
            let songs = Self.array(Self.dictionary(Self.dictionary(json["data"])?["song"])?["itemlist"]) ?? []
            for song in songs.prefix(5) {
                try Task.checkCancellation()
                guard let songMID = Self.string(song["mid"]), !songMID.isEmpty,
                      triedMIDs.insert(songMID).inserted,
                      let detail = try await qqSongDetail(songMID: songMID, deadline: deadline) else {
                    continue
                }
                let candidate = Candidate(id: detail.albumMID, title: detail.title,
                                          artists: detail.artists, album: detail.album,
                                          duration: detail.duration,
                                          coverURL: Self.qqAlbumCoverURL(detail.albumMID))
                if await coverGate(Self.strictCandidates([candidate], info: info),
                                   info: info, deadline: deadline).count == 1 {
                    return .matched(detail.albumMID)
                }
            }
            // Album hits: a distinctive album name plus the artist is
            // enough identity for an album-level cover.
            let albums = Self.array(Self.dictionary(Self.dictionary(json["data"])?["album"])?["itemlist"]) ?? []
            let albumHits = albums.compactMap { album -> String? in
                guard let mid = Self.string(album["mid"]), !mid.isEmpty,
                      let name = Self.string(album["name"]),
                      MotionCoverMatcher.sameRelease(name, info.album),
                      !MotionCoverMatcher.variantMismatch(
                          candidateTitle: name, candidateAlbum: name,
                          ownTitle: info.title, ownAlbum: info.album),
                      let singer = Self.string(album["singer"]),
                      MotionCoverMatcher.artistMatches(singer, info.artists[0]) else { return nil }
                return mid
            }
            if albumHits.count == 1,
               await coverAgrees(candidateCover: Self.qqAlbumCoverURL(albumHits[0]),
                                 info: info, deadline: deadline) {
                return .matched(albumHits[0])
            }
        }
        return .unmatched
    }

    private struct QQSongDetail {
        let title: String
        let artists: [String]
        let album: String
        let albumMID: String
        let duration: TimeInterval
    }

    private func qqSongDetail(songMID: String, deadline: Date) async throws -> QQSongDetail? {
        var components = URLComponents(string: "https://c.y.qq.com/v8/fcg-bin/fcg_play_single_song.fcg")!
        components.queryItems = [
            URLQueryItem(name: "songmid", value: songMID),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "platform", value: "yqq"),
        ]
        guard let json = try await qqGET(components.url!, referer: "https://y.qq.com/", deadline: deadline),
              let song = Self.array(json["data"])?.first,
              let album = Self.dictionary(song["album"]),
              let albumMID = Self.string(album["mid"]), !albumMID.isEmpty else {
            return nil
        }
        return QQSongDetail(
            title: Self.string(song["name"]) ?? "",
            artists: Self.array(song["singer"])?.compactMap { Self.string($0["name"]) } ?? [],
            album: Self.string(album["name"]) ?? "",
            albumMID: albumMID,
            duration: TimeInterval(Self.int(song["interval"]) ?? 0))
    }

    /// Sanity check for an exact song-mid resolution: the detail must be
    /// the same song, not whatever a stale mid now points at.
    private static func detailMatches(_ detail: QQSongDetail, info: TrackInfo) -> Bool {
        guard MotionCoverMatcher.titleMatches(detail.title, info.title),
              !MotionCoverMatcher.variantMismatch(
                  candidateTitle: detail.title, candidateAlbum: detail.album,
                  ownTitle: info.title, ownAlbum: info.album) else { return false }
        guard let main = info.artists.first else { return true }
        return detail.artists.contains { MotionCoverMatcher.artistMatches($0, main) }
    }

    /// Album detail through the musicu gateway, no login. `basicInfo`
    /// carries both video ids; either may be empty on its own.
    private func qqAlbumVideoIDs(albumMID: String,
                                 deadline: Date) async throws -> (dynamic: String?, head: String?)? {
        let payload: [String: Any] = [
            "comm": ["ct": 24, "cv": 0, "uin": 0, "platform": "yqq"],
            "req_1": [
                "module": "music.musichallAlbum.AlbumInfoServer",
                "method": "GetAlbumDetail",
                "param": ["albumMid": albumMID],
            ],
        ]
        guard let json = try await musicu(payload, deadline: deadline),
              let basic = Self.dictionary(Self.dictionary(Self.dictionary(json["req_1"])?["data"])?["basicInfo"]) else {
            return nil
        }
        if let echoed = Self.string(basic["albumMid"]), !echoed.isEmpty, echoed != albumMID {
            return nil
        }
        return (Self.string(basic["dynamicCoverVid"]), Self.string(basic["headVideoVid"]))
    }

    /// `gosrf.Stream.MvUrlProxy/GetMvUrls`, the same exchange MV covers
    /// use, without login. Tiers are filetypes: 40 is the 1080-wide cut
    /// (1080x1440 dynamic, 1080x1080 head); higher tiers are 2160 wide
    /// and heavier to decode than a cover needs, so 40 wins when present,
    /// else the best tier under it, else the smallest above it.
    private func qqStreamURL(vid: String, deadline: Date) async throws -> (url: URL, size: Int64)? {
        let payload: [String: Any] = [
            "comm": ["ct": 24, "cv": 4747474, "uin": "0", "g_tk": 5381],
            "getMvUrl": [
                "module": "gosrf.Stream.MvUrlProxy",
                "method": "GetMvUrls",
                "param": ["vids": [vid], "request_typet": 10001],
            ],
        ]
        guard let json = try await musicu(payload, deadline: deadline),
              let tiers = Self.array(Self.dictionary(Self.dictionary(Self.dictionary(json["getMvUrl"])?["data"])?[vid])?["mp4"]) else {
            return nil
        }
        struct Tier { let url: URL; let filetype: Int; let size: Int64 }
        let usable: [Tier] = tiers.compactMap { tier in
            let addresses = (tier["freeflow_url"] as? [Any])?.compactMap { Self.string($0) } ?? []
            guard let address = addresses.last, let url = Self.webURL(address) else { return nil }
            let size = Int64(Self.int(tier["fileSize"]) ?? 0)
            guard size == 0 || size <= Self.maximumFileBytes else { return nil }
            return Tier(url: url, filetype: Self.int(tier["filetype"]) ?? 0, size: size)
        }
        guard !usable.isEmpty else { return nil }
        let chosen = usable.first { $0.filetype == 40 }
            ?? usable.filter { $0.filetype < 40 }.max { $0.filetype < $1.filetype }
            ?? usable.min { $0.filetype < $1.filetype }
        guard let chosen else { return nil }
        return (chosen.url, chosen.size)
    }

    private func qqGET(_ url: URL, referer: String, deadline: Date) async throws -> [String: Any]? {
        do {
            return try await getJSON(url,
                                     headers: ["User-Agent": Self.qqUserAgent,
                                               "Referer": referer,
                                               "Cookie": "uin=0; qqmusic_fromtag=66"],
                                     deadline: deadline)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    private func musicu(_ payload: [String: Any], deadline: Date) async throws -> [String: Any]? {
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        var request = URLRequest(url: URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.qqWebUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        do {
            let (data, _) = try await perform(request, deadline: deadline)
            return Self.jsonObject(data)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    // MARK: - Strict matching

    private struct Candidate {
        /// NetEase song id or QQ album mid, depending on the source.
        let id: String
        let title: String
        let artists: [String]
        let album: String
        let duration: TimeInterval
        /// Candidate album cover, for fingerprint gating against the
        /// playing track's own cover.
        let coverURL: URL?
    }

    private static func canSearch(_ info: TrackInfo) -> Bool {
        !info.title.isEmpty && !info.artists.isEmpty
    }

    /// Title, main artist, album and duration must all agree. Bracketed
    /// variant tags (live, cover, remix...) reject a candidate even
    /// though title matching ignores brackets, unless the track itself
    /// carries the same tag. Duplicates of one release collapse to one;
    /// two different releases passing is ambiguity, handled by the
    /// caller as no match.
    private static func strictCandidates(_ candidates: [Candidate], info: TrackInfo) -> [Candidate] {
        guard let main = info.artists.first else { return [] }
        let mainKeys = MotionCoverMatcher.artistKeys(main)
        guard !mainKeys.isEmpty else { return [] }
        var seen = Set<String>()
        let passing = candidates.filter { candidate in
            guard seen.insert(candidate.id).inserted,
                  MotionCoverMatcher.titleMatches(candidate.title, info.title),
                  !MotionCoverMatcher.variantMismatch(
                      candidateTitle: candidate.title, candidateAlbum: candidate.album,
                      ownTitle: info.title, ownAlbum: info.album),
                  candidate.artists.contains(where: { !MotionCoverMatcher.artistKeys($0).isDisjoint(with: mainKeys) })
            else { return false }
            let albumAgrees = !info.album.isEmpty && !candidate.album.isEmpty
                && MotionCoverMatcher.sameRelease(candidate.album, info.album)
            let albumUnknown = info.album.isEmpty || candidate.album.isEmpty
            let durationAgrees = candidate.duration > 0 && info.duration > 0
                && abs(candidate.duration - info.duration) <= durationTolerance
            // Album may be missing on either side when title, artist
            // and duration all agree; with no duration to check, the
            // album must agree. A present-but-different album only
            // passes with duration agreement and is scored lower.
            if durationAgrees { return true }
            return albumAgrees && (info.duration <= 0 || candidate.duration <= 0)
                || (albumUnknown && info.duration <= 0)
        }
        guard passing.count > 1 else { return passing }
        // Ambiguity: keep only the best score (exact title + album).
        func score(_ candidate: Candidate) -> Int {
            var value = 0
            if MotionCoverMatcher.normalized(candidate.title)
                == MotionCoverMatcher.normalized(info.title) { value += 2 }
            if MotionCoverMatcher.sameRelease(candidate.album, info.album) { value += 2 }
            if candidate.artists.contains(where: {
                MotionCoverMatcher.normalized($0) == MotionCoverMatcher.normalized(main)
            }) { value += 1 }
            return value
        }
        let best = passing.map(score).max() ?? 0
        return passing.filter { score($0) == best }
    }

    // MARK: - Cover gate

    static func qqAlbumCoverURL(_ albumMID: String) -> URL? {
        URL(string: "https://y.gtimg.cn/music/photo_new/T002R300x300M000\(albumMID).jpg")
    }

    /// Cover-first gate: a candidate whose album cover is a
    /// different picture from the playing track's cover is a
    /// different release (original vs re-recording share title and
    /// duration; the cover does not lie) and is dropped whatever
    /// the text match said. A cover that cannot be fetched or
    /// compared after one retry is unverifiable and also rejects.
    private func coverGate(_ candidates: [Candidate], info: TrackInfo,
                           deadline: Date) async -> [Candidate] {
        guard !candidates.isEmpty else { return candidates }
        var kept: [Candidate] = []
        for candidate in candidates {
            if await coverAgrees(candidateCover: candidate.coverURL,
                                 info: info, deadline: deadline) {
                kept.append(candidate)
            }
        }
        return kept
    }

    private func coverAgrees(candidateCover: URL?, info: TrackInfo,
                             deadline: Date) async -> Bool {
        guard let candidateCover, let ownCover = info.coverURL else { return true }
        if CoverFingerprint.sameImageAddress(candidateCover, ownCover) { return true }
        // Text matched; the hash must now agree. Each fetch retries
        // once, then unverifiable rejects instead of trusting text.
        func fingerprint(of url: URL) async -> UInt64? {
            for _ in 0..<2 {
                if let data = await coverImageData(url, deadline: deadline),
                   let hash = CoverFingerprint.hash(imageData: data) {
                    return hash
                }
            }
            return nil
        }
        return CoverFingerprint.recheckAgrees(
            ownCoverPresent: true,
            candidateCoverPresent: true,
            ownHash: await fingerprint(of: ownCover),
            candidateHash: await fingerprint(of: candidateCover)
        )
    }

    private func coverImageData(_ url: URL, deadline: Date) async -> Data? {
        let target = url.absoluteString.resizedImageURL(300) ?? url
        var request = URLRequest(url: target)
        request.timeoutInterval = (try? remaining(deadline)) ?? 5
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              data.count <= 5 * 1024 * 1024 else { return nil }
        return data
    }

    // MARK: - Transport

    private func getJSON(_ url: URL, headers: [String: String], deadline: Date) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        let (data, _) = try await perform(request, deadline: deadline)
        guard let json = Self.jsonObject(data) else { throw Failure.badResponse }
        return json
    }

    private func perform(_ request: URLRequest, deadline: Date) async throws -> (Data, HTTPURLResponse) {
        var request = request
        request.timeoutInterval = try remaining(deadline)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw Failure.badResponse
        }
        return (data, http)
    }

    private func remaining(_ deadline: Date) throws -> TimeInterval {
        try Task.checkCancellation()
        let left = deadline.timeIntervalSince(now())
        guard left > 0.5 else { throw Failure.timeout }
        return min(left, Self.sourceBudget)
    }

    private nonisolated static func remainingTime(_ deadline: Date) throws -> TimeInterval {
        try Task.checkCancellation()
        let left = deadline.timeIntervalSinceNow
        guard left > 0.5 else { throw Failure.timeout }
        return min(left, sourceBudget)
    }

    /// Streams the file to disk under the size cap, verifying it really
    /// is an MP4 (ftyp box, known brand) before it takes its final name.
    /// A partial or wrong-format download never reaches the cache.
    /// Nonisolated: the byte loop must not run on the main actor.
    private nonisolated func download(_ remote: URL, headers: [String: String], fileName: String,
                          expectedSize: Int64, deadline: Date) async throws -> URL {
        if let existing = existingFile(fileName) { return existing }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var request = URLRequest(url: remote)
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        request.timeoutInterval = try Self.remainingTime(deadline)

        let temporary = directory.appendingPathComponent(".tmp-\(UUID().uuidString).mp4")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw Failure.badResponse
            }
            if http.expectedContentLength > Self.maximumFileBytes {
                throw Failure.tooLarge
            }
            FileManager.default.createFile(atPath: temporary.path, contents: nil)
            let handle = try FileHandle(forWritingTo: temporary)
            defer { try? handle.close() }
            var buffer = Data()
            buffer.reserveCapacity(64 * 1024)
            var head = Data()
            var total: Int64 = 0
            for try await byte in bytes {
                buffer.append(byte)
                if head.count < 12 { head.append(byte) }
                if buffer.count >= 64 * 1024 {
                    total += Int64(buffer.count)
                    guard total <= Self.maximumFileBytes else { throw Failure.tooLarge }
                    _ = try Self.remainingTime(deadline)
                    try handle.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            total += Int64(buffer.count)
            guard total <= Self.maximumFileBytes else { throw Failure.tooLarge }
            if !buffer.isEmpty { try handle.write(contentsOf: buffer) }
            try handle.close()
            guard total >= 10_240,
                  expectedSize == 0 || total == expectedSize,
                  Self.isMP4(head: head) else {
                throw Failure.invalidMP4
            }
            let destination = directory.appendingPathComponent(fileName)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporary, to: destination)
            return destination
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    private nonisolated static func isMP4(head: Data) -> Bool {
        guard head.count >= 12 else { return false }
        let bytes = [UInt8](head.prefix(12))
        guard String(decoding: bytes[4..<8], as: UTF8.self) == "ftyp" else { return false }
        let brand = String(decoding: bytes[8..<12], as: UTF8.self)
        return ["isom", "iso2", "iso5", "iso6", "avc1", "mp41", "mp42", "M4V ", "dash"].contains(brand)
    }

    /// http play URLs upgrade to https on both CDNs; anything else is
    /// refused rather than followed.
    private static func webURL(_ address: String) -> URL? {
        var value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("http://") {
            value = "https://" + String(value.dropFirst("http://".count))
        }
        guard let url = URL(string: value), url.scheme == "https", url.host != nil else { return nil }
        return url
    }

    // MARK: - Cache bookkeeping

    private static func neteaseFileName(_ songID: Int) -> String { "ne-\(songID).mp4" }

    private static func qqFileName(_ albumMID: String) -> String {
        let safe = albumMID.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        }
        // Album mids are alphanumeric in practice; anything else gets a
        // digest name rather than a path traversal.
        let stem = safe && !albumMID.isEmpty
            ? albumMID
            : SHA256.hash(data: Data(albumMID.utf8)).map { String(format: "%02x", $0) }.joined()
        return "qq-\(stem).mp4"
    }

    private nonisolated func existingFile(_ fileName: String) -> URL? {
        let url = directory.appendingPathComponent(fileName)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        return (size ?? 0) > 0 ? url : nil
    }

    private func isCurrentNegative(_ entry: Entry?) -> Bool {
        guard let entry, entry.file == nil, let kind = entry.negativeKind,
              entry.matcherVersion == Self.matcherVersion else { return false }
        let lifetime = kind == "noVideo" ? Self.noVideoLifetime : Self.unmatchedLifetime
        return now().timeIntervalSince(entry.checkedAt) < lifetime
    }

    private func save() {
        entries = entries.filter { ($0.value.file != nil && $0.value.matcherVersion == Self.matcherVersion) || isCurrentNegative($0.value) }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(entries).write(to: Self.index(in: directory), options: .atomic)
    }

    /// Drops this store's least recently used videos once they outgrow
    /// their share of the shared directory.
    private func trim(keeping current: String) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory,
                                                                   includingPropertiesForKeys: Array(keys))) ?? [])
            .filter { Self.isOwnFile($0.lastPathComponent) && $0.pathExtension == "mp4" }
            .compactMap { url in (try? url.resourceValues(forKeys: keys)).map {
                (url: url, size: Int64($0.fileSize ?? 0), used: $0.contentModificationDate ?? .distantPast)
            } }
        var total = files.reduce(0) { $0 + $1.size }
        for file in files.sorted(by: { $0.used < $1.used })
        where total > Self.maximumOwnBytes && file.url.lastPathComponent != current {
            try? FileManager.default.removeItem(at: file.url)
            entries = entries.filter { $0.value.file != file.url.lastPathComponent }
            total -= file.size
        }
    }

    // MARK: - JSON helpers

    private static func jsonObject(_ data: Data) -> [String: Any]? {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return object
        }
        // QQ's older endpoints may wrap JSON in JSONP or a guard prefix.
        guard var text = String(data: data, encoding: .utf8) else { return nil }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("while(1);") { text = String(text.dropFirst("while(1);".count)) }
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}") else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8)) as? [String: Any]
    }

    private static func dictionary(_ value: Any?) -> [String: Any]? { value as? [String: Any] }
    private static func array(_ value: Any?) -> [[String: Any]]? { value as? [[String: Any]] }
    private static func string(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        return (value as? NSNumber)?.stringValue
    }
    private static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        return (value as? String).flatMap(Int.init)
    }
}
