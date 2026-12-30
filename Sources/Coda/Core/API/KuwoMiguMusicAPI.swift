import Foundation

// Kuwo (酷我音乐) and Migu (咪咕音乐) guest catalog access, first batch.
// Endpoint shapes learned from the public Coda plugin index descriptions
// (kuwo 1.20.6 / migu 0.9.7, GJY1026/coda-plugins); implementation here is
// independent. No account login yet: search, album/artist/playlist detail,
// lyrics and playback use the platforms' public guest endpoints only, and
// anything the guest tier cannot play surfaces as no-stream so the source
// race can fall through to other platforms. Nothing is faked.

struct KuwoTrackReference: Codable, Hashable, Sendable {
    let rid: String
    var albumID: String? = nil
    var artistID: String? = nil
}

struct MiguTrackReference: Codable, Hashable, Sendable {
    let contentID: String
    var copyrightID: String? = nil
    var albumID: String? = nil
    var lrcURL: String? = nil
    var artists: [ProviderArtist]? = nil
}

enum KuwoMiguError: LocalizedError {
    case invalidResponse, noStream(String)
    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "平台返回了无法识别的数据，请稍后重试"
        case .noStream(let message): return message
        }
    }
}

private func kmString(_ value: Any?) -> String {
    switch value {
    case let text as String: return text.trimmingCharacters(in: .whitespacesAndNewlines)
    case let number as NSNumber: return number.stringValue
    default: return ""
    }
}
private func kmClean(_ value: Any?) -> String {
    var text = kmString(value)
    text = text.replacingOccurrences(of: "\\u0026", with: "&")
    text = text.replacingOccurrences(of: "&nbsp;", with: " ")
    text = text.replacingOccurrences(of: "&amp;", with: "&")
    return text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}
private func kmHTTPS(_ value: String) -> URL? {
    var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return nil }
    if text.hasPrefix("//") { text = "https:" + text }
    if text.hasPrefix("http://") { text = "https://" + text.dropFirst(7) }
    return URL(string: text)
}
private func kmJSON(_ data: Data) throws -> Any {
    // Kuwo's songinfo endpoint prefixes the JSON with blank lines.
    let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else {
        throw KuwoMiguError.invalidResponse
    }
    return json
}
private func kmRequest(_ url: URL, userAgent: String, referer: String? = nil) -> URLRequest {
    var request = URLRequest(url: url)
    request.timeoutInterval = 15
    request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    if let referer { request.setValue(referer, forHTTPHeaderField: "Referer") }
    return request
}
private func kmURL(_ base: String, _ query: [String: String]) -> URL? {
    var components = URLComponents(string: base)
    components?.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
    return components?.url
}
private let kmMobileUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

// MARK: - Kuwo

final class KuwoMusicAPI: @unchecked Sendable {
    static let shared = KuwoMusicAPI()
    private let session: URLSession
    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
    }

    private func webJSON(_ path: String, _ query: [String: String], referer: String) async throws -> [String: Any] {
        guard let url = kmURL("https://www.kuwo.cn" + path, query) else { throw KuwoMiguError.invalidResponse }
        let (data, response) = try await session.data(for: kmRequest(url, userAgent: kmMobileUA, referer: referer))
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try kmJSON(data) as? [String: Any] else { throw KuwoMiguError.invalidResponse }
        return json
    }

    static func song(_ row: [String: Any]) -> ProviderSong? {
        var rid = kmString(row["MUSICRID"] ?? row["musicrid"] ?? row["rid"])
        rid = rid.replacingOccurrences(of: "MUSIC_", with: "", options: .caseInsensitive)
        if rid.isEmpty {
            let alt = kmString(row["DC_TARGETID"] ?? row["id"] ?? row["musicId"])
            if alt.allSatisfy(\.isNumber), !alt.isEmpty { rid = alt }
        }
        let name = kmClean(row["SONGNAME"] ?? row["NAME"] ?? row["name"] ?? row["songName"])
        guard !rid.isEmpty, !name.isEmpty, let numericID = Int(rid) else { return nil }
        let artists = kmClean(row["ARTIST"] ?? row["artist"]).replacingOccurrences(of: "&", with: " / ")
        let album = kmClean(row["ALBUM"] ?? row["album"])
        var cover = kmHTTPS(kmString(row["pic"] ?? row["albumpic"]))
        if cover == nil {
            let short = kmString(row["web_albumpic_short"])
            if !short.isEmpty { cover = kmHTTPS("https://img1.kuwo.cn/star/albumcover/" + short) }
        }
        let seconds = Double(kmString(row["DURATION"] ?? row["duration"])) ?? 0
        let albumID = kmString(row["ALBUMID"] ?? row["albumid"])
        let artistID = kmString(row["ARTISTID"] ?? row["artistid"])
        let pay = kmString(row["PAY"] ?? row["pay"])
        return ProviderSong(
            id: numericID, name: name, artists: artists, album: album, coverURL: cover,
            duration: seconds, source: .kuwo,
            kuwo: KuwoTrackReference(rid: rid,
                                     albumID: albumID.isEmpty || albumID == "0" ? nil : albumID,
                                     artistID: artistID.isEmpty || artistID == "0" ? nil : artistID),
            fee: pay.isEmpty || pay == "0" ? 0 : 1)
    }

    private func searchRows(keyword: String, ft: String, limit: Int, offset: Int) async throws -> [[String: Any]] {
        let size = max(1, min(limit, 50))
        let page = max(0, offset) / size
        let json = try await webJSON("/search/searchMusicBykeyWord/searchMusicBykeyWord", [
            "vipver": "1", "client": "kt", "ft": ft, "cluster": "0", "strategy": "2012",
            "encoding": "utf8", "rformat": "json", "mobi": "1", "issubtitle": "1",
            "show_copyright_off": "1", "all": keyword, "pn": String(page), "rn": String(size),
        ], referer: "https://www.kuwo.cn/search/list?key=" + (keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""))
        return json["abslist"] as? [[String: Any]] ?? []
    }

    func searchSongs(keyword: String, limit: Int = 30, offset: Int = 0) async throws -> [ProviderSong] {
        try await searchRows(keyword: keyword, ft: "music", limit: limit, offset: offset).compactMap(Self.song)
    }

    func searchArtists(keyword: String, limit: Int = 20, offset: Int = 0) async throws -> [ProviderArtist] {
        try await searchRows(keyword: keyword, ft: "artist", limit: limit, offset: offset).compactMap { row in
            let id = kmString(row["ARTISTID"] ?? row["DC_TARGETID"])
            let name = kmClean(row["ARTIST"])
            guard !id.isEmpty, !name.isEmpty else { return nil }
            var cover = kmHTTPS(kmString(row["PICPATH"]))
            if cover == nil {
                let path = kmString(row["PICPATH"])
                if !path.isEmpty { cover = kmHTTPS("https://img1.kuwo.cn/star/starheads/" + path) }
            }
            return ProviderArtist(id: id, name: name, coverURL: cover, source: .kuwo)
        }
    }

    func searchPlaylists(keyword: String, limit: Int = 20, offset: Int = 0) async throws -> [ProviderPlaylist] {
        try await searchRows(keyword: keyword, ft: "playlist", limit: limit, offset: offset).compactMap { row in
            let id = kmString(row["DC_TARGETID"] ?? row["id"])
            guard let numericID = Int(id) else { return nil }
            var playlist = ProviderPlaylist(id: numericID, name: kmClean(row["name"] ?? row["NAME"] ?? row["title"]),
                                            coverURL: kmHTTPS(kmString(row["hts_pic"] ?? row["pic"])),
                                            trackCount: Int(kmString(row["songnum"] ?? row["total"])) ?? 0,
                                            source: .kuwo)
            playlist.kuwoPlaylistID = id
            return playlist.name.isEmpty ? nil : playlist
        }
    }

    func playlistSongs(id: String) async throws -> (playlist: ProviderPlaylist, songs: [ProviderSong]) {
        var songs: [ProviderSong] = []
        var meta: [String: Any] = [:]
        var total = Int.max
        var page = 1
        while songs.count < total, page <= 16 {
            let json = try await webJSON("/api/www/playlist/playListInfo",
                                         ["pid": id, "pn": String(page), "rn": "50"],
                                         referer: "https://www.kuwo.cn/playlist_detail/" + id)
            let data = json["data"] as? [String: Any] ?? [:]
            if page == 1 { meta = data }
            let rows = data["musicList"] as? [[String: Any]] ?? []
            songs += rows.compactMap(Self.song)
            total = Int(kmString(data["total"])) ?? songs.count
            if rows.isEmpty { break }
            page += 1
        }
        var playlist = ProviderPlaylist(id: Int(id) ?? 0, name: kmClean(meta["name"]),
                                        coverURL: kmHTTPS(kmString(meta["img700"] ?? meta["img"] ?? meta["img500"])),
                                        trackCount: total == Int.max ? songs.count : total, source: .kuwo)
        playlist.kuwoPlaylistID = id
        return (playlist, songs)
    }

    func albumSongs(id: String) async throws -> (album: ProviderAlbum, songs: [ProviderSong]) {
        let json = try await webJSON("/api/www/album/albumInfo", ["albumId": id],
                                     referer: "https://www.kuwo.cn/album_detail/" + id)
        let data = json["data"] as? [String: Any] ?? [:]
        let songs = (data["musicList"] as? [[String: Any]] ?? []).compactMap(Self.song)
        let album = ProviderAlbum(id: kmString(data["albumid"]).isEmpty ? id : kmString(data["albumid"]),
                                  name: kmClean(data["album"]), artistName: kmClean(data["artist"]),
                                  coverURL: kmHTTPS(kmString(data["pic"])), source: .kuwo,
                                  trackCount: songs.count)
        return (album, songs)
    }

    func artistSongs(id: String, limit: Int = 50, offset: Int = 0) async throws -> [ProviderSong] {
        let size = max(1, min(limit, 100))
        let page = max(0, offset) / size + 1
        let json = try await webJSON("/api/www/artist/artistMusic",
                                     ["artistid": id, "pn": String(page), "rn": String(size)],
                                     referer: "https://www.kuwo.cn/artist_detail/" + id)
        let data = json["data"] as? [String: Any] ?? [:]
        return (data["list"] as? [[String: Any]] ?? []).compactMap(Self.song)
    }

    func artistAlbums(id: String, limit: Int = 30, offset: Int = 0) async throws -> [ProviderAlbum] {
        let size = max(1, min(limit, 100))
        let page = max(0, offset) / size + 1
        let json = try await webJSON("/api/www/artist/artistAlbum",
                                     ["artistid": id, "pn": String(page), "rn": String(size)],
                                     referer: "https://www.kuwo.cn/artist_detail/" + id)
        let data = json["data"] as? [String: Any] ?? [:]
        return (data["albumList"] as? [[String: Any]] ?? []).compactMap { row in
            let albumID = kmString(row["albumid"])
            guard !albumID.isEmpty else { return nil }
            return ProviderAlbum(id: albumID, name: kmClean(row["album"]),
                                 artistName: kmClean(row["artist"]),
                                 coverURL: kmHTTPS(kmString(row["pic"])), source: .kuwo)
        }
    }

    /// Guest playback: 128k is unrestricted; higher tiers are asked for and
    /// only claimed when the returned address really is that tier (flac
    /// tiers must come back as .flac), otherwise it falls back honestly.
    func playback(rid: String, quality: ProviderAudioQuality) async throws -> (url: String, quality: ProviderAudioQuality, bitrate: Int?) {
        let tiers: [(ProviderAudioQuality, String, String, Int)] = [
            (.standard, "128kmp3", "mp3", 128), (.higher, "192kmp3", "mp3", 192),
            (.exhigh, "320kmp3", "mp3", 320), (.lossless, "flac", "flac", 900),
            (.hires, "2000kflac", "flac", 2000),
        ]
        let order: [ProviderAudioQuality] = [.standard, .higher, .exhigh, .lossless, .hires]
        let wanted = order.firstIndex(of: quality) ?? 0
        // Try the requested tier first, then walk down to standard.
        for index in stride(from: wanted, through: 0, by: -1) {
            let (tier, br, format, bitrate) = tiers[index]
            guard let url = kmURL("https://antiserver.kuwo.cn/anti.s", [
                "type": "convert_url", "format": format, "response": "url",
                "rid": "MUSIC_" + rid, "br": br,
            ]) else { continue }
            guard let (data, response) = try? await session.data(for: kmRequest(url, userAgent: kmMobileUA)),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { continue }
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.hasPrefix("http"), let address = kmHTTPS(text) else { continue }
            let lower = address.absoluteString.lowercased()
            if tier == .lossless || tier == .hires {
                guard lower.contains(".flac") || lower.contains(".mflac") else { continue }
            }
            return (address.absoluteString, tier, bitrate)
        }
        throw KuwoMiguError.noStream("酷我当前没有这首歌的播放权限")
    }

    func lyric(rid: String) async throws -> String {
        for host in ["https://m.kuwo.cn", "https://www.kuwo.cn"] {
            guard let url = kmURL(host + "/newh5/singles/songinfoandlrc",
                                  ["musicId": rid, "httpsStatus": "1"]) else { continue }
            guard let (data, response) = try? await session.data(for: kmRequest(url, userAgent: kmMobileUA)),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? kmJSON(data) as? [String: Any],
                  let payload = json["data"] as? [String: Any],
                  let lines = payload["lrclist"] as? [[String: Any]], !lines.isEmpty else { continue }
            return lines.map { line in
                let seconds = Double(kmString(line["time"])) ?? 0
                let minutes = Int(seconds) / 60
                let rest = seconds - Double(minutes * 60)
                return String(format: "[%02d:%05.2f]%@", minutes, rest, kmClean(line["lineLyric"]))
            }.joined(separator: "\n")
        }
        return ""
    }
}

// MARK: - Migu

private final class MiguRedirectCapture: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class MiguMusicAPI: @unchecked Sendable {
    static let shared = MiguMusicAPI()
    private let session: URLSession
    private let redirectSession: URLSession
    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
        redirectSession = URLSession(configuration: configuration, delegate: MiguRedirectCapture(), delegateQueue: nil)
    }

    private static let webUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    private func pcJSON(_ path: String, _ query: [String: String]) async throws -> Any {
        guard let url = kmURL("https://app.u.nf.migu.cn" + path, query) else { throw KuwoMiguError.invalidResponse }
        let (data, response) = try await session.data(for: kmRequest(url, userAgent: Self.webUA, referer: "https://music.migu.cn/"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw KuwoMiguError.invalidResponse }
        return try kmJSON(data)
    }

    static func cover(_ value: String) -> URL? {
        if value.hasPrefix("/") { return kmHTTPS("https://d.musicapp.migu.cn" + value) }
        return kmHTTPS(value)
    }

    static func song(_ row: [String: Any]) -> ProviderSong? {
        let contentID = kmString(row["contentId"])
        let name = kmClean(row["songName"] ?? row["name"] ?? row["title"])
        guard !contentID.isEmpty, !name.isEmpty else { return nil }
        var artists: [ProviderArtist] = []
        for singer in row["singerList"] as? [[String: Any]] ?? [] {
            let artistName = kmClean(singer["name"])
            guard !artistName.isEmpty else { continue }
            artists.append(ProviderArtist(id: kmString(singer["id"]).isEmpty ? artistName : kmString(singer["id"]),
                                          name: artistName, coverURL: cover(kmString(singer["img"])), source: .migu))
        }
        if artists.isEmpty {
            for part in kmClean(row["singer"] ?? row["singerName"]).split(separator: "/") {
                let artistName = part.trimmingCharacters(in: .whitespaces)
                if !artistName.isEmpty { artists.append(ProviderArtist(id: artistName, name: artistName, coverURL: nil, source: .migu)) }
            }
        }
        let durationRaw = Double(kmString(row["duration"])) ?? 0
        let seconds = durationRaw > 1000 ? durationRaw / 1000 : durationRaw
        let tags = row["showTags"] as? [String] ?? []
        let albumID = kmString(row["albumId"])
        return ProviderSong(
            id: Int(kmString(row["songId"])) ?? 0, name: name,
            artists: artists.map(\.name).joined(separator: " / "),
            album: kmClean(row["album"]),
            coverURL: cover(kmString(row["img1"] ?? row["img2"] ?? row["img3"])),
            duration: seconds, source: .migu,
            migu: MiguTrackReference(contentID: contentID,
                                     copyrightID: kmString(row["copyrightId"]).isEmpty ? nil : kmString(row["copyrightId"]),
                                     albumID: albumID.isEmpty ? nil : albumID,
                                     lrcURL: kmString(row["lrcUrl"]).isEmpty ? nil : kmString(row["lrcUrl"]),
                                     artists: artists.isEmpty ? nil : artists),
            fee: tags.contains("vip") ? 1 : 0)
    }

    func searchSongs(keyword: String, limit: Int = 30, offset: Int = 0) async throws -> [ProviderSong] {
        let json = try await pcJSON("/pc/resource/song/item/search/v1.0", ["text": keyword])
        let rows: [[String: Any]]
        if let list = json as? [[String: Any]] { rows = list }
        else if let dict = json as? [String: Any], let data = dict["data"] as? [[String: Any]] { rows = data }
        else if let dict = json as? [String: Any], let data = dict["data"] as? [String: Any],
                let result = data["result"] as? [[String: Any]] { rows = result }
        else { rows = [] }
        return Array(rows.compactMap(Self.song).dropFirst(max(0, offset)).prefix(max(1, limit)))
    }

    func searchArtists(keyword: String, limit: Int = 20, offset: Int = 0) async throws -> [ProviderArtist] {
        let json = try await pcJSON("/pc/resource/search/singer/v1.0", ["text": keyword])
        let rows = (json as? [String: Any])?["data"] as? [[String: Any]] ?? []
        return Array(rows.compactMap { row -> ProviderArtist? in
            let id = kmString(row["singerId"])
            let name = kmClean(row["singer"])
            guard !id.isEmpty, !name.isEmpty else { return nil }
            let image = (row["imgs"] as? [[String: Any]])?.first.map { kmString($0["img"]) } ?? ""
            return ProviderArtist(id: id, name: name, coverURL: Self.cover(image), source: .migu)
        }.dropFirst(max(0, offset)).prefix(max(1, limit)))
    }

    func searchAlbums(keyword: String, limit: Int = 20, offset: Int = 0) async throws -> [ProviderAlbum] {
        let json = try await pcJSON("/pc/bmw/album/search/v1.0", ["text": keyword])
        let data = (json as? [String: Any])?["data"] as? [String: Any]
        let rows = data?["result"] as? [[String: Any]] ?? []
        return Array(rows.compactMap { row -> ProviderAlbum? in
            let id = kmString(row["id"])
            let name = kmClean(row["name"])
            guard !id.isEmpty, !name.isEmpty else { return nil }
            let image = (row["imgItems"] as? [[String: Any]])?.first.map { kmString($0["img"]) } ?? ""
            return ProviderAlbum(id: id, name: name, artistName: kmClean(row["singer"]),
                                 coverURL: Self.cover(image), source: .migu)
        }.dropFirst(max(0, offset)).prefix(max(1, limit)))
    }

    func suggestions(keyword: String) async throws -> [String] {
        let json = try await pcJSON("/pc/resource/content/tone_search_suggest/v1.0", ["text": keyword])
        let data = (json as? [String: Any])?["data"] as? [String: Any] ?? [:]
        var out: [String] = []
        for row in data["songList"] as? [[String: Any]] ?? [] {
            let name = kmClean(row["songName"] ?? row["name"])
            if !name.isEmpty, !out.contains(name) { out.append(name) }
        }
        for row in data["singerList"] as? [[String: Any]] ?? [] {
            let name = kmClean(row["singerName"] ?? row["singer"] ?? row["name"])
            if !name.isEmpty, !out.contains(name) { out.append(name) }
        }
        return Array(out.prefix(10))
    }

    func albumSongs(id: String) async throws -> (album: ProviderAlbum, songs: [ProviderSong]) {
        var songs: [ProviderSong] = []
        var page = 1
        var total = Int.max
        while songs.count < total, page <= 20 {
            let json = try await pcJSON("/pc/resource/album/song/v2.0",
                                        ["albumId": id, "pageNo": String(page), "pageSize": "50"])
            let data = (json as? [String: Any])?["data"] as? [String: Any] ?? [:]
            let rows = data["songList"] as? [[String: Any]] ?? []
            songs += rows.compactMap(Self.song)
            total = Int(kmString(data["totalCount"])) ?? songs.count
            if rows.isEmpty { break }
            page += 1
        }
        var album = ProviderAlbum(id: id, name: songs.first?.album ?? "", artistName: songs.first?.artists ?? "",
                                  coverURL: songs.first?.coverURL, source: .migu, trackCount: songs.count)
        if let json = try? await pcJSON("/pc/resource/album/v2.0", ["albumId": id]),
           let raw = (json as? [String: Any])?["data"] as? [String: Any] {
            let image = (raw["imgItems"] as? [[String: Any]])?.first.map { kmString($0["img"]) } ?? ""
            album = ProviderAlbum(id: id, name: kmClean(raw["title"] ?? raw["albumName"]).isEmpty ? album.name : kmClean(raw["title"] ?? raw["albumName"]),
                                  artistName: kmClean(raw["singer"]).isEmpty ? album.artistName : kmClean(raw["singer"]),
                                  coverURL: Self.cover(image) ?? album.coverURL, source: .migu,
                                  trackCount: Int(kmString(raw["totalCount"] ?? raw["songNum"])) ?? songs.count)
        }
        return (album, songs)
    }

    /// Guest playback via listenSong.do: a 302 Location is the audio
    /// address; a JSON body means no guest rights for this track. The
    /// served tier is verified by file size over duration so a downgraded
    /// trial stream is never labelled lossless.
    func playback(reference: MiguTrackReference, duration: TimeInterval,
                  quality: ProviderAudioQuality) async throws -> (url: String, quality: ProviderAudioQuality, bitrate: Int?) {
        let tone: String
        switch quality {
        case .standard: tone = "PQ"
        case .higher, .exhigh: tone = "HQ"
        case .lossless: tone = "SQ"
        case .hires: tone = "ZQ"
        }
        guard let url = kmURL("https://app.c.nf.migu.cn/MIGUM2.0/v1.0/content/sub/listenSong.do", [
            "toneFlag": tone, "netType": "00", "userId": "", "ua": "Android_migu",
            "version": "5.1", "channel": "0146951",
            "copyrightId": reference.copyrightID ?? "", "contentId": reference.contentID,
            "resourceType": "2",
        ]) else { throw KuwoMiguError.invalidResponse }
        let (data, response) = try await redirectSession.data(for: kmRequest(url, userAgent: "Android_migu", referer: "https://music.migu.cn/"))
        if let http = response as? HTTPURLResponse, (300...399).contains(http.statusCode),
           let location = http.value(forHTTPHeaderField: "Location"), let address = kmHTTPS(location) {
            var served = quality
            var bitrate: Int?
            if duration > 3, let bytes = await audioBytes(address) {
                let kbps = Int((Double(bytes) * 8 / duration / 1000).rounded())
                bitrate = kbps
                // Only correct a clear two-tier exaggeration, like the
                // plugin: below 520kbps the stream is lossy for sure.
                if kbps < 160 { served = .standard }
                else if kbps < 260, quality == .lossless || quality == .hires { served = .higher }
                else if kbps < 520, quality == .lossless || quality == .hires { served = .exhigh }
            }
            return (address.absoluteString, served, bitrate)
        }
        if let json = try? kmJSON(data) as? [String: Any] {
            let info = kmClean(json["info"])
            throw KuwoMiguError.noStream(info.isEmpty ? "咪咕当前没有这首歌的播放权限" : info)
        }
        throw KuwoMiguError.noStream("咪咕没有返回播放地址")
    }

    private func audioBytes(_ url: URL) async -> Int64? {
        var request = kmRequest(url, userAgent: "Android_migu")
        request.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        if let range = http.value(forHTTPHeaderField: "Content-Range"),
           let total = range.split(separator: "/").last, let bytes = Int64(total) { return bytes }
        let length = http.expectedContentLength
        return length > 2 ? length : nil
    }

    func lyric(reference: MiguTrackReference, title: String, artists: String) async throws -> String {
        var candidates: [String] = []
        if let lrc = reference.lrcURL, !lrc.isEmpty { candidates.append(lrc) }
        if candidates.isEmpty, !title.isEmpty {
            if let hit = try? await searchSongs(keyword: title + " " + artists, limit: 1).first,
               let lrc = hit.migu?.lrcURL, !lrc.isEmpty { candidates.append(lrc) }
        }
        for candidate in candidates {
            guard let url = Self.cover(candidate) ?? URL(string: candidate),
                  let (data, response) = try? await session.data(for: kmRequest(url, userAgent: Self.webUA, referer: "https://music.migu.cn/")),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { continue }
            let text = String(decoding: data, as: UTF8.self)
            if text.contains("[") { return text }
        }
        return ""
    }
}
