import CryptoKit
import Foundation
import os

/// What the MV lookup needs from a track, detached from the model.
struct MVCoverQuery: Sendable {
    let title: String
    let artists: [String]
    /// NetEase MV id when the track came from NetEase with one attached.
    let mvID: Int
    let duration: TimeInterval

    init(track: Track) {
        title = track.name
        artists = track.artists.map(\.name).filter { !$0.isEmpty }
        mvID = track.mvID
        duration = track.duration
    }
}

/// Snapshot of the QQ login, taken on the main actor so the lookup itself
/// can run anywhere.
struct MVCoverQQCredentials: Sendable {
    let uin: String
    let cookie: String
    let gtk: Int
    let isLoggedIn: Bool

    @MainActor
    static func current() -> MVCoverQQCredentials {
        let auth = QQMusicAuth.shared
        return MVCoverQQCredentials(
            uin: auth.isLoggedIn ? auth.uin : "0",
            cookie: auth.isLoggedIn ? auth.cookieHeader : "",
            gtk: auth.gtk,
            isLoggedIn: auth.isLoggedIn)
    }
}

/// Finds and downloads a song's MV across platforms: NetEase (attached MV
/// id, else MV search), then strictly matched QQ Music, then Kugou. Qishui
/// and Bodian expose no official-MV endpoint in their APIs, so they are not
/// searched. The download is a temporary file the caller deletes after
/// rendering; nil on any failure.
struct MVCoverSource: Sendable {
    private static let log = Logger(subsystem: "com.maoyue.app", category: "mv-cover")

    /// Hard cap on the source download; a 720p MV is normally well under it.
    static let maximumDownloadBytes: Int64 = 80 * 1024 * 1024

    private struct Candidate: Sendable {
        let url: URL
        let referer: String
        let cookie: String
    }

    private let session: URLSession

    init(session: URLSession = MVCoverSource.defaultSession) {
        self.session = session
    }

    static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 60
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration)
    }()

    func downloadMV(for query: MVCoverQuery, qq: MVCoverQQCredentials) async -> URL? {
        if query.mvID > 0, let candidate = await neteaseCandidate(mvID: query.mvID),
           let file = await download(candidate) {
            return file
        }
        if let candidate = await neteaseSearchCandidate(for: query),
           let file = await download(candidate) {
            return file
        }
        if let candidate = await qqCandidate(for: query, qq: qq),
           let file = await download(candidate) {
            return file
        }
        if let candidate = await kugouCandidate(for: query),
           let file = await download(candidate) {
            return file
        }
        return nil
    }

    // MARK: - NetEase

    /// weapi `/song/enhance/play/mv/url` (the endpoint behind the public
    /// `/mv/url?id=&r=` shape), through the app's own client so the login
    /// cookies and weapi signing are the ones playback already uses.
    /// `r` is the requested resolution tier; 720 is plenty for a 720x960 crop.
    private func neteaseCandidate(mvID: Int) async -> Candidate? {
        for resolution in [720, 480] {
            guard let data = try? await NeteaseClient.shared.weapi(
                    "/song/enhance/play/mv/url",
                    ["id": mvID, "r": resolution]),
                  let json = Self.jsonObject(data),
                  Self.int(json["code"]) == 200,
                  let body = Self.dictionary(json["data"]),
                  let address = Self.string(body["url"]),
                  let url = Self.webURL(address) else { continue }
            return Candidate(url: url, referer: "https://music.163.com/", cookie: "")
        }
        return nil
    }

    /// NetEase MV search (cloudsearch type 1004) for tracks that carry no
    /// MV id — e.g. the song came from another platform's account.
    private func neteaseSearchCandidate(for query: MVCoverQuery) async -> Candidate? {
        guard let artist = query.artists.first,
              let data = try? await NeteaseClient.shared.eapi(
                "/cloudsearch/pc",
                ["s": "\(query.title) \(artist)", "type": 1004,
                 "limit": 20, "offset": 0, "total": true]),
              let json = Self.jsonObject(data),
              let mvs = Self.array(Self.dictionary(json["result"])?["mvs"])
        else { return nil }
        for mv in mvs.prefix(8) {
            guard let id = Self.int(mv["id"]), id > 0,
                  let name = Self.string(mv["name"]),
                  !Self.isRejectedVariant(name, query: query) else { continue }
            let singers = (mv["artists"] as? [[String: Any]])?
                .compactMap { Self.string($0["name"]) } ?? []
            guard Self.matches(title: name, singers: singers, query: query),
                  let candidate = await neteaseCandidate(mvID: id)
            else { continue }
            return candidate
        }
        return nil
    }

    // MARK: - Kugou

    /// Kugou MV search (`mvsearch.kugou.com/mv_search`), then the tracker
    /// endpoint resolves the MvHash to per-quality MP4 URLs. Only official,
    /// non-UGC hits with exact title+singer match are accepted; the remark
    /// field carries variant tags (伴奏版/TV版/现场…) and is rejected the
    /// same way as title variants.
    private func kugouCandidate(for query: MVCoverQuery) async -> Candidate? {
        guard let artist = query.artists.first else { return nil }
        var components = URLComponents(string: "https://mvsearch.kugou.com/mv_search")!
        components.queryItems = [
            URLQueryItem(name: "keyword", value: "\(query.title) \(artist)"),
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "pagesize", value: "30"),
        ]
        guard let url = components.url,
              let json = await getJSON(url),
              let lists = Self.array(Self.dictionary(json["data"])?["lists"])
        else { return nil }
        // Official first, then the rest; UGC uploads are never the MV.
        let ordered = lists.sorted {
            (Self.int($0["IsOfficial"]) ?? 0) > (Self.int($1["IsOfficial"]) ?? 0)
        }
        for hit in ordered.prefix(12) {
            guard (Self.int(hit["IsUgc"]) ?? 0) == 0,
                  let name = Self.string(hit["MvName"]),
                  let hash = Self.string(hit["MvHash"]),
                  !Self.isRejectedVariant(name, query: query),
                  !Self.isRejectedVariant(Self.string(hit["Remark"]) ?? "", query: query)
            else { continue }
            let singers = (hit["Singers"] as? [[String: Any]])?
                .compactMap { Self.string($0["name"]) }
                ?? [Self.string(hit["SingerName"])].compactMap { $0 }
            guard Self.matches(title: name, singers: singers, query: query),
                  let candidate = await kugouStreamURL(mvHash: hash)
            else { continue }
            return candidate
        }
        return nil
    }

    private func kugouStreamURL(mvHash: String) async -> Candidate? {
        let hash = mvHash.uppercased()
        let key = Insecure.MD5.hash(data: Data((hash + "kugoumvcloud").utf8))
            .map { String(format: "%02x", $0) }.joined()
        var components = URLComponents(
            string: "https://trackermv.kugou.com/interface/index/cmd=100")!
        components.queryItems = [
            URLQueryItem(name: "hash", value: hash),
            URLQueryItem(name: "key", value: key),
            URLQueryItem(name: "ext", value: "mp4"),
        ]
        guard let url = components.url,
              let json = await getJSON(url),
              Self.int(json["status"]) == 1,
              let mvdata = Self.dictionary(json["mvdata"]) else { return nil }
        // hd ≈ 720p tier; sd below it, sq above. Stay at hd or lower and
        // under the download cap.
        for tier in ["hd", "sd", "rq"] {
            guard let entry = Self.dictionary(mvdata[tier]),
                  let address = Self.string(entry["downurl"]),
                  let stream = Self.webURL(address) else { continue }
            let size = Int64(Self.int(entry["filesize"]) ?? 0)
            if size == 0 || size <= Self.maximumDownloadBytes {
                return Candidate(url: stream, referer: "https://www.kugou.com/", cookie: "")
            }
        }
        return nil
    }

    private func getJSON(_ url: URL) async -> [String: Any]? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
                + "(KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return Self.jsonObject(data)
    }

    // MARK: - QQ Music

    private struct QQMVCandidate {
        let vid: String
        let title: String
        let singers: [String]
        let duration: TimeInterval
    }

    /// musicu MV search (search_type 4, same gateway and payload shape as
    /// QQMusicAPI's artist/album search), then each hit is verified against
    /// the MV's own metadata before its stream is resolved. A wrong MV is
    /// worse than none, so title and singer must both match exactly after
    /// normalisation, and live/cover/teaser variants are rejected outright.
    private func qqCandidate(for query: MVCoverQuery,
                             qq: MVCoverQQCredentials) async -> Candidate? {
        guard let artist = query.artists.first else { return nil }
        let payload: [String: Any] = [
            "comm": ["ct": 19, "cv": 1859, "uin": qq.uin, "format": "json"],
            "req_1": [
                "module": "music.search.SearchCgiService",
                "method": "DoSearchForQQMusicDesktop",
                "param": [
                    "query": "\(query.title) \(artist)",
                    "num_per_page": 20,
                    "page_num": 1,
                    "search_type": 4,
                    "grp": 1,
                ],
            ],
        ]
        guard let json = await musicu(payload, qq: qq) else { return nil }
        let hits = Self.qqSearchHits(json)
        for hit in hits.prefix(8) {
            guard !Self.isRejectedVariant(hit.title, query: query) else { continue }
            let searchMatches = Self.matches(title: hit.title, singers: hit.singers, query: query)
            var duration = hit.duration
            if let info = await qqMVInfo(vid: hit.vid, qq: qq) {
                // The MV's own name/singers are authoritative when present.
                guard !Self.isRejectedVariant(info.title, query: query),
                      Self.matches(title: info.title, singers: info.singers, query: query)
                else { continue }
                if info.duration > 0 { duration = info.duration }
            } else {
                guard searchMatches else { continue }
            }
            // Some responses report duration in milliseconds.
            if duration > 3600 { duration /= 1000 }
            if let url = await qqStreamURL(vid: hit.vid, duration: duration, qq: qq) {
                return Candidate(url: url, referer: "https://y.qq.com/",
                                 cookie: qq.isLoggedIn ? qq.cookie : "")
            }
        }
        return nil
    }

    private static func qqSearchHits(_ json: [String: Any]) -> [QQMVCandidate] {
        let request = dictionary(json["req_1"]) ?? [:]
        let data = dictionary(request["data"]) ?? [:]
        let body = dictionary(data["body"]) ?? data
        let list = array(dictionary(body["mv"])?["list"])
            ?? array(dictionary(body["mv_list"])?["list"])
            ?? array(body["list"])
            ?? []
        return list.compactMap { item in
            guard let vid = string(item["vid"]) ?? string(item["mv_vid"])
                    ?? string(item["mvVid"]),
                  !vid.isEmpty else { return nil }
            let title = string(item["title"]) ?? string(item["name"])
                ?? string(item["mv_name"]) ?? string(item["mvName"])
                ?? string(item["songname"]) ?? ""
            return QQMVCandidate(
                vid: vid,
                title: title,
                singers: singerNames(item),
                duration: TimeInterval(int(item["duration"]) ?? int(item["interval"]) ?? 0))
        }
    }

    /// `video.VideoDataServer/get_video_info_batch`: the MV's own name and
    /// singers, used to confirm a search hit really is this song's MV.
    private func qqMVInfo(vid: String, qq: MVCoverQQCredentials) async -> QQMVCandidate? {
        let payload: [String: Any] = [
            "comm": ["ct": 24, "cv": 4747474, "uin": qq.uin, "g_tk": qq.gtk],
            "mvinfo": [
                "module": "video.VideoDataServer",
                "method": "get_video_info_batch",
                "param": [
                    "vidlist": [vid],
                    "required": ["vid", "type", "sid", "cover_pic", "duration",
                                 "singers", "video_switch", "msg", "name",
                                 "desc", "playcnt", "pubdate", "isfav", "gmid"],
                ],
            ],
        ]
        guard let json = await musicu(payload, qq: qq),
              let byVID = Self.dictionary(Self.dictionary(json["mvinfo"])?["data"]),
              let info = Self.dictionary(byVID[vid]),
              let title = Self.string(info["name"]) else { return nil }
        return QQMVCandidate(
            vid: vid,
            title: title,
            singers: Self.singerNames(info),
            duration: TimeInterval(Self.int(info["duration"]) ?? 0))
    }

    /// `gosrf.Stream.MvUrlProxy/GetMvUrls`: one entry per quality tier, each
    /// with `filetype` (higher is better), `fileSize` and `freeflow_url`.
    /// Picks the largest tier that stays at roughly 720p bitrates and under
    /// the download cap; never the biggest file on offer.
    private func qqStreamURL(vid: String, duration: TimeInterval,
                             qq: MVCoverQQCredentials) async -> URL? {
        let payload: [String: Any] = [
            "comm": ["ct": 24, "cv": 4747474, "uin": qq.uin, "g_tk": qq.gtk],
            "getMvUrl": [
                "module": "gosrf.Stream.MvUrlProxy",
                "method": "GetMvUrls",
                "param": ["vids": [vid], "request_typet": 10001],
            ],
        ]
        guard let json = await musicu(payload, qq: qq),
              let entry = Self.dictionary(
                  Self.dictionary(Self.dictionary(json["getMvUrl"])?["data"])?[vid]),
              let tiers = Self.array(entry["mp4"]) else { return nil }

        struct Tier { let url: URL; let filetype: Int; let size: Int64 }
        let usable: [Tier] = tiers.compactMap { tier in
            let addresses = (tier["freeflow_url"] as? [Any])?
                .compactMap { Self.string($0) } ?? []
            guard let address = addresses.last,
                  let url = Self.webURL(address) else { return nil }
            return Tier(url: url,
                        filetype: Self.int(tier["filetype"]) ?? 0,
                        size: Int64(Self.int(tier["fileSize"])
                            ?? Self.int(tier["file_size"])
                            ?? Self.int(tier["size"]) ?? 0))
        }
        // Tiers of unknown size stay eligible; the download cap aborts
        // them mid-flight if they turn out to be huge.
        let withinCap = usable.filter {
            $0.size == 0 || $0.size <= Self.maximumDownloadBytes
        }
        guard !withinCap.isEmpty else { return nil }

        let sized = withinCap.filter { $0.size > 0 }
        if duration > 0, !sized.isEmpty {
            // ~4 Mbps ceiling keeps this at the 720p tier or below.
            let ceiling = Int64(4_000_000 * duration / 8)
            if let best = sized.filter({ $0.size <= ceiling })
                .max(by: { $0.size < $1.size }) {
                return best.url
            }
            return sized.min(by: { $0.size < $1.size })?.url
        }
        // No duration/sizes to judge by: take the second-highest tier when
        // there is one (the top tier is the 1080p+ file we do not want).
        let ordered = withinCap.sorted { $0.filetype < $1.filetype }
        return ordered.count >= 2 ? ordered[ordered.count - 2].url : ordered[0].url
    }

    /// POST to the musicu gateway, mirroring QQMusicAPI's private transport
    /// (which cannot be reused from here) with the app's QQ login attached.
    private func musicu(_ payload: [String: Any],
                        qq: MVCoverQQCredentials) async -> [String: Any]? {
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(
            "Mozilla/5.0 (compatible; MSIE 9.0; Windows NT 6.1; WOW64; Trident/5.0)",
            forHTTPHeaderField: "User-Agent")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        if qq.isLoggedIn, !qq.cookie.isEmpty {
            request.setValue(qq.cookie, forHTTPHeaderField: "Cookie")
        }
        request.httpBody = body
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return Self.jsonObject(data)
    }

    // MARK: - Matching

    private static func matches(title: String, singers: [String],
                                query: MVCoverQuery) -> Bool {
        guard MotionCoverMatcher.titleMatches(title, query.title) else { return false }
        let wanted = Set(query.artists.map(MotionCoverMatcher.normalized))
            .subtracting([""])
        guard !wanted.isEmpty else { return false }
        return singers.contains { wanted.contains(MotionCoverMatcher.normalized($0)) }
    }

    /// Live takes, covers, teasers and the like share the song title but are
    /// not the MV; `titleMatches` alone would wave them through because it
    /// ignores bracketed suffixes. Rejected unless the track itself is that
    /// variant.
    private static func isRejectedVariant(_ title: String, query: MVCoverQuery) -> Bool {
        let markers = ["live", "现场", "演唱会", "翻唱", "cover", "伴奏",
                       "纯音乐", "karaoke", "预告", "teaser", "花絮", "练习室",
                       "dancepractice", "remix", "混音"]
        let candidate = MotionCoverMatcher.normalized(title)
        let own = MotionCoverMatcher.normalized(query.title)
        return markers.contains { candidate.contains($0) && !own.contains($0) }
    }

    private static func singerNames(_ item: [String: Any]) -> [String] {
        for key in ["singers", "singer"] {
            if let list = item[key] as? [Any] {
                let names = list.compactMap { entry -> String? in
                    if let name = string(entry) { return name }
                    guard let singer = dictionary(entry) else { return nil }
                    return string(singer["name"]) ?? string(singer["singer_name"])
                        ?? string(singer["singerName"])
                }
                if !names.isEmpty { return names }
            }
        }
        for key in ["singer_name", "singerName", "singer"] {
            if let joined = string(item[key]), !joined.isEmpty {
                return joined
                    .components(separatedBy: CharacterSet(charactersIn: "/、&"))
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            }
        }
        return []
    }

    // MARK: - Download

    /// Downloads to a temporary file, aborting as soon as the cap is passed
    /// rather than after the whole file has landed.
    private func download(_ candidate: Candidate) async -> URL? {
        var request = URLRequest(url: candidate.url)
        request.timeoutInterval = 60
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
                + "(KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent")
        request.setValue(candidate.referer, forHTTPHeaderField: "Referer")
        if !candidate.cookie.isEmpty {
            request.setValue(candidate.cookie, forHTTPHeaderField: "Cookie")
        }
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("mv-cover-\(UUID().uuidString).mp4")
        let delegate = MVCoverDownloadDelegate(
            destination: destination, maximumBytes: Self.maximumDownloadBytes)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 300
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        let downloadSession = URLSession(
            configuration: configuration, delegate: delegate, delegateQueue: nil)
        downloadSession.downloadTask(with: request).resume()
        let succeeded = await delegate.wait()
        downloadSession.finishTasksAndInvalidate()
        guard succeeded else {
            try? FileManager.default.removeItem(at: destination)
            Self.log.info("MV 下载失败或超过上限，已放弃")
            return nil
        }
        return destination
    }

    // MARK: - JSON helpers

    private static func jsonObject(_ data: Data) -> [String: Any]? {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return object
        }
        // QQ's older endpoints may wrap JSON in JSONP or a `while(1);` guard.
        guard var text = String(data: data, encoding: .utf8) else { return nil }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("while(1);") { text = String(text.dropFirst(9)) }
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}") else { return nil }
        return try? JSONSerialization.jsonObject(
            with: Data(text[start...end].utf8)) as? [String: Any]
    }

    private static func dictionary(_ value: Any?) -> [String: Any]? {
        value as? [String: Any]
    }

    private static func array(_ value: Any?) -> [[String: Any]]? {
        value as? [[String: Any]]
    }

    private static func string(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }

    private static func webURL(_ address: String) -> URL? {
        var value = address.replacingOccurrences(of: "\\/", with: "/")
        if value.hasPrefix("//") { value = "https:" + value }
        if value.hasPrefix("http://") { value = "https://" + String(value.dropFirst(7)) }
        guard let url = URL(string: value),
              url.scheme == "https", url.host != nil else { return nil }
        return url
    }
}

/// Caps a download mid-flight and moves the finished file into place.
private final class MVCoverDownloadDelegate: NSObject, URLSessionDownloadDelegate,
    @unchecked Sendable {
    private let destination: URL
    private let maximumBytes: Int64
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var outcome: Bool?

    init(destination: URL, maximumBytes: Int64) {
        self.destination = destination
        self.maximumBytes = maximumBytes
    }

    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let outcome {
                lock.unlock()
                continuation.resume(returning: outcome)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    private func finish(_ succeeded: Bool) {
        lock.lock()
        guard outcome == nil else { lock.unlock(); return }
        outcome = succeeded
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(returning: succeeded)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > maximumBytes
            || totalBytesExpectedToWrite > maximumBytes {
            downloadTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode
        let size = (try? FileManager.default.attributesOfItem(
            atPath: location.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard status == 200, size > 0, size <= maximumBytes else {
            finish(false)
            return
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            finish(true)
        } catch {
            finish(false)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if error != nil { finish(false) }
    }
}
