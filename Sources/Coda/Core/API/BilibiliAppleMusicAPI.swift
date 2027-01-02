import Foundation
import os.log
#if canImport(MusicKit)
import MusicKit
#endif

// Bilibili （哔哩哔哩） and Apple Music catalog + account access.
// Endpoint shapes learned from the public Coda plugin index descriptions
// (bilibili 1.2.6 by FeoEarth / applemusic 5.9.0 by 锅小洋，
// GJY1026/coda-plugins); implementation here is independent.
// Bilibili account: web QR login (passport qrcode generate/poll), profile
// and 大会员 from x/web-interface/nav, favourite folders as playlists,
// followings, watch history, home feed, ranking and comments — all with
// the account's own SESSDATA/bili_jct/DedeUserID cookies, stored in the
// keychain via ProviderCredentialDefaults. Nothing faked: an endpoint
// that answers with an error surfaces that error.
//
// Bilibili: search uses the WBI-signed web endpoint with a buvid cookie;
// playback is the DASH audio track (about 128 kbps) and its CDN requires a
// bilibili.com Referer, applied by BilibiliStreamHeaders at every fetch
// site. Multi-part videos expand into one song per part.
//
// Apple Music: the public iTunes Search/Lookup API (multi-storefront
// fallback CN -> TW -> HK -> US, because the CN storefront often returns
// nothing for Chinese catalog). previewUrl is a 30-second trial and is
// NEVER used as playback: Apple tracks resolve to no-stream here so the
// source race matches the same recording (title + artist + duration) on
// another platform and the quality badge shows that platform's real tier.
// No lossless/master tier is ever claimed for Apple. The account side is
// MusicKit system authorization plus library playlists / recently played
// reads; playback stays cross-platform matched, as labelled in the UI.

struct BilibiliTrackReference: Codable, Hashable, Sendable {
    let bvid: String
    var cid: Int64? = nil
    var page: Int? = nil
    var artistID: String? = nil
}

struct AppleTrackReference: Codable, Hashable, Sendable {
    let trackID: String
    var collectionID: String? = nil
    var artistID: String? = nil
    var storefront: String = "CN"
}

enum BilibiliAppleError: LocalizedError {
    case invalidResponse, noStream(String), riskControl, authRequired, business(String)
    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "平台返回了无法识别的数据，请稍后重试"
        case .noStream(let message): return message
        case .riskControl: return "哔哩哔哩搜索被风控拦截（412），稍后再试"
        case .authRequired: return "哔哩哔哩登录已失效，请重新扫码登录"
        case .business(let message): return message
        }
    }
}

private func baString(_ value: Any?) -> String {
    switch value {
    case let text as String: return text.trimmingCharacters(in: .whitespacesAndNewlines)
    case let number as NSNumber: return number.stringValue
    default: return ""
    }
}
private func baClean(_ value: Any?) -> String {
    var text = baString(value)
    // Bilibili search highlights matches with <em class="keyword">…</em>.
    while let open = text.range(of: "<em"), let close = text.range(of: ">", range: open.lowerBound..<text.endIndex) {
        text.removeSubrange(open.lowerBound..<close.upperBound)
    }
    text = text.replacingOccurrences(of: "</em>", with: "")
    text = text.replacingOccurrences(of: "&amp;", with: "&")
    text = text.replacingOccurrences(of: "&quot;", with: "\"")
    text = text.replacingOccurrences(of: "&#39;", with: "'")
    return text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}
private func baHTTPS(_ value: String) -> URL? {
    var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return nil }
    if text.hasPrefix("//") { text = "https:" + text }
    if text.hasPrefix("http://") { text = "https://" + text.dropFirst(7) }
    return URL(string: text)
}
private func baURL(_ base: String, _ query: [String: String]) -> URL? {
    var components = URLComponents(string: base)
    components?.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
    return components?.url
}
private let baDesktopUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

/// Headers Bilibili's audio CDN demands; without the Referer it answers
/// 403. Applied to the AVURLAsset options, the streaming downloader, the
/// format probe and the race probe — every place a bilivideo URL is fetched.
enum BilibiliStreamHeaders {
    static let referer = "https://www.bilibili.com"
    static func isBilibiliCDN(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "bilivideo.com" || host.hasSuffix(".bilivideo.com")
            || host.hasSuffix(".bilivideo.cn") || host.contains("bilivideo")
    }
    static func apply(to request: inout URLRequest) {
        guard let url = request.url, isBilibiliCDN(url) else { return }
        request.setValue(referer, forHTTPHeaderField: "Referer")
        request.setValue(baDesktopUA, forHTTPHeaderField: "User-Agent")
    }
    /// AVURLAssetHTTPHeaderFieldsKey options, or nil for other hosts.
    static func assetOptions(for url: URL) -> [String: Any]? {
        guard isBilibiliCDN(url) else { return nil }
        return ["AVURLAssetHTTPHeaderFieldsKey": ["Referer": referer, "User-Agent": baDesktopUA]]
    }
}

// MARK: - Bilibili

final class BilibiliMusicAPI: @unchecked Sendable {
    static let shared = BilibiliMusicAPI()
    private static let credentialKey = "bilibili.session.v1"
    private let session: URLSession
    private let lock = NSLock()
    private var buvid3 = ""
    private var buvid4 = ""
    private var wbiKeys: (img: String, sub: String)?
    private var wbiFetchedAt = Date.distantPast
    /// SESSDATA / bili_jct / DedeUserID plus cached nickname/avatar/vip.
    /// Only the shared instance persists to the keychain; an instance built
    /// with explicit credentials browses that saved account in isolation.
    private var storedCredentials: [String: String] = [:]
    private let persistsSession: Bool

    init(credentials: [String: String]? = nil) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
        persistsSession = credentials == nil
        if let credentials {
            storedCredentials = credentials
        } else if let saved = ProviderCredentialDefaults.shared.dictionary(forKey: Self.credentialKey) as? [String: String],
                  Self.validSession(saved) {
            storedCredentials = saved
        }
    }

    var credentials: [String: String] { lock.withLock { storedCredentials } }
    var userID: String { credentials["DedeUserID"] ?? "" }
    var nickname: String { credentials["nickname"] ?? "" }
    var avatarURL: String? { credentials["avatar"].flatMap { $0.isEmpty ? nil : $0 } }
    /// 大会员 tier from nav: 0 none, 1 monthly, 2 annual (only when active).
    var vipType: Int { Int(credentials["vipType"] ?? "") ?? 0 }
    var isLoggedIn: Bool { Self.validSession(credentials) }

    static func validSession(_ value: [String: String]) -> Bool {
        let mid = value["DedeUserID"] ?? ""
        return !mid.isEmpty && mid.allSatisfy(\.isNumber)
            && ProviderCookieImport.validValue(value["SESSDATA"])
            && ProviderCookieImport.validValue(value["bili_jct"])
    }

    func restore(_ value: [String: String]) throws {
        guard Self.validSession(value) else { throw BilibiliAppleError.authRequired }
        if persistsSession, !ProviderCredentialDefaults.shared.set(value, forKey: Self.credentialKey) {
            throw MusicProviderError.storage(ProviderCredentialDefaults.shared.lastError ?? -1)
        }
        lock.withLock { storedCredentials = value }
    }

    func logout() throws {
        if persistsSession {
            ProviderCredentialDefaults.shared.removeObject(forKey: Self.credentialKey)
            if let error = ProviderCredentialDefaults.shared.lastError {
                throw MusicProviderError.storage(error)
            }
        }
        lock.withLock { storedCredentials = [:] }
    }

    private func cookieHeader(auth: [String: String]?) -> String {
        lock.lock()
        let parts = [buvid3.isEmpty ? nil : "buvid3=\(buvid3)",
                     buvid4.isEmpty ? nil : "buvid4=\(buvid4)"]
        let account = auth ?? storedCredentials
        lock.unlock()
        var cookies = parts.compactMap { $0 }
        for name in ["SESSDATA", "bili_jct", "DedeUserID"] {
            if let value = account[name], !value.isEmpty {
                // The QR redirect URL percent-decodes SESSDATA's %2C to a
                // literal comma; the cookie form the server issued uses %2C.
                let wire = name == "SESSDATA" && !value.contains("%2C")
                    ? value.replacingOccurrences(of: ",", with: "%2C") : value
                cookies.append("\(name)=\(wire)")
            }
        }
        return cookies.joined(separator: "; ")
    }

    private func request(_ url: URL, auth: [String: String]? = nil) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(baDesktopUA, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.bilibili.com", forHTTPHeaderField: "Referer")
        let cookie = cookieHeader(auth: auth)
        if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        return request
    }

    private func json(_ url: URL, auth: [String: String]? = nil) async throws -> [String: Any] {
        let (data, response) = try await session.data(for: request(url, auth: auth))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 412 { throw BilibiliAppleError.riskControl }
        guard status == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw BilibiliAppleError.invalidResponse }
        return object
    }

    /// Throws the platform's own message for a non-zero `code`; -101 is the
    /// signed-out answer on every account endpoint.
    private func checked(_ object: [String: Any]) throws -> [String: Any] {
        let code = (object["code"] as? NSNumber)?.intValue ?? Int(baString(object["code"])) ?? -1
        if code == 0 { return object["data"] as? [String: Any] ?? [:] }
        if code == -101 { throw BilibiliAppleError.authRequired }
        let message = baClean(object["message"] ?? object["msg"])
        throw BilibiliAppleError.business(message.isEmpty ? "哔哩哔哩请求被拒绝（\(code)）" : message)
    }

    private func accountJSON(_ base: String, _ query: [String: String],
                             auth: [String: String]? = nil) async throws -> [String: Any] {
        guard let url = baURL(base, query) else { throw BilibiliAppleError.invalidResponse }
        return try checked(try await json(url, auth: auth))
    }

    /// Form POST with the bili_jct CSRF token, as the web client sends it.
    @discardableResult
    private func postForm(_ base: String, _ params: [String: String]) async throws -> [String: Any] {
        guard isLoggedIn, let csrf = credentials["bili_jct"], let url = URL(string: base) else {
            throw BilibiliAppleError.authRequired
        }
        var form = params
        form["csrf"] = csrf
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = form.sorted { $0.key < $1.key }.map { pair in
            "\(pair.key)=\(pair.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? pair.value)"
        }.joined(separator: "&")
        var request = request(url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.utf8)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 412 { throw BilibiliAppleError.riskControl }
        guard status == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw BilibiliAppleError.invalidResponse }
        return try checked(object)
    }

    /// Guest fingerprint cookies; search is risk-controlled without them.
    private func ensureBuvid() async {
        lock.lock(); let ready = !buvid3.isEmpty; lock.unlock()
        guard !ready, let url = URL(string: "https://api.bilibili.com/x/frontend/finger/spi"),
              let object = try? await json(url),
              let data = object["data"] as? [String: Any] else { return }
        lock.lock()
        buvid3 = baString(data["b_3"]); buvid4 = baString(data["b_4"])
        lock.unlock()
    }

    // WBI signing: mixin key from the nav endpoint's wbi_img file names,
    // permuted by the fixed table; w_rid = md5(sortedQuery + mixin).
    private static let mixinTable = [46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35,
                                     27, 43, 5, 49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13,
                                     37, 48, 7, 16, 24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4,
                                     22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52]
    private func ensureWBIKeys() async throws -> (img: String, sub: String) {
        lock.lock()
        if let keys = wbiKeys, Date().timeIntervalSince(wbiFetchedAt) < 3600 {
            lock.unlock(); return keys
        }
        lock.unlock()
        guard let url = URL(string: "https://api.bilibili.com/x/web-interface/nav") else {
            throw BilibiliAppleError.invalidResponse
        }
        let object = try await json(url)
        let wbi = (object["data"] as? [String: Any])?["wbi_img"] as? [String: Any] ?? [:]
        func key(_ value: Any?) -> String {
            let name = baString(value).split(separator: "/").last.map(String.init) ?? ""
            return name.split(separator: ".").first.map(String.init) ?? ""
        }
        let keys = (img: key(wbi["img_url"]), sub: key(wbi["sub_url"]))
        guard !keys.img.isEmpty, !keys.sub.isEmpty else { throw BilibiliAppleError.invalidResponse }
        lock.lock(); wbiKeys = keys; wbiFetchedAt = Date(); lock.unlock()
        return keys
    }

    private func signedURL(_ base: String, _ params: [String: String]) async throws -> URL {
        await ensureBuvid()
        let keys = try await ensureWBIKeys()
        let raw = Array(keys.img + keys.sub)
        let mixin = String(Self.mixinTable.compactMap { $0 < raw.count ? raw[$0] : nil }.prefix(32))
        var signed = params
        signed["wts"] = String(Int(Date().timeIntervalSince1970))
        let filtered = signed.mapValues { $0.filter { !"!'()*".contains($0) } }
        let query = filtered.sorted { $0.key < $1.key }.map { pair in
            "\(pair.key)=\(pair.value.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? pair.value)"
        }.joined(separator: "&")
        signed["w_rid"] = Data((query + mixin).utf8).md5Hex()
        guard let url = baURL(base, signed) else { throw BilibiliAppleError.invalidResponse }
        return url
    }

    static func durationSeconds(_ value: Any?) -> TimeInterval {
        let parts = baString(value).split(separator: ":").compactMap { Double($0) }
        guard !parts.isEmpty else { return Double(baString(value)) ?? 0 }
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    static func song(_ row: [String: Any]) -> ProviderSong? {
        let bvid = baString(row["bvid"])
        let title = baClean(row["title"])
        guard !bvid.isEmpty, !title.isEmpty else { return nil }
        let author = baClean(row["author"] ?? row["owner_name"])
        let mid = baString(row["mid"])
        return ProviderSong(
            id: 0, name: title, artists: author, album: "",
            coverURL: baHTTPS(baString(row["pic"])),
            duration: durationSeconds(row["duration"] ?? row["length"]),
            source: .bilibili,
            bilibili: BilibiliTrackReference(bvid: bvid, artistID: mid.isEmpty ? nil : mid),
            fee: 0)
    }

    private func searchRows(keyword: String, type: String, limit: Int, offset: Int) async throws -> [[String: Any]] {
        let size = max(1, min(limit, 50))
        let page = max(0, offset) / size + 1
        let url = try await signedURL("https://api.bilibili.com/x/web-interface/wbi/search/type", [
            "search_type": type, "keyword": keyword,
            "page": String(page), "page_size": String(size),
        ])
        let object = try await json(url)
        guard baString(object["code"]) == "0" || (object["code"] as? NSNumber)?.intValue == 0 else {
            throw BilibiliAppleError.invalidResponse
        }
        let data = object["data"] as? [String: Any] ?? [:]
        // A v_voucher-only reply is the risk-control challenge (seen on
        // datacenter IPs): say so instead of showing an empty result.
        if data["result"] == nil, data["v_voucher"] != nil {
            throw BilibiliAppleError.riskControl
        }
        return data["result"] as? [[String: Any]] ?? []
    }

    func searchSongs(keyword: String, limit: Int = 30, offset: Int = 0) async throws -> [ProviderSong] {
        try await searchRows(keyword: keyword, type: "video", limit: limit, offset: offset)
            .compactMap(Self.song)
    }

    func searchArtists(keyword: String, limit: Int = 20, offset: Int = 0) async throws -> [ProviderArtist] {
        try await searchRows(keyword: keyword, type: "bili_user", limit: limit, offset: offset)
            .compactMap { row in
                let mid = baString(row["mid"])
                let name = baClean(row["uname"])
                guard !mid.isEmpty, !name.isEmpty else { return nil }
                return ProviderArtist(id: mid, name: name,
                                      coverURL: baHTTPS(baString(row["upic"])), source: .bilibili)
            }
    }

    /// A video as a collection: opening it expands every part (multi-P)
    /// into its own song, so search-albums lists videos, not fake albums.
    func searchAlbums(keyword: String, limit: Int = 20, offset: Int = 0) async throws -> [ProviderAlbum] {
        try await searchRows(keyword: keyword, type: "video", limit: limit, offset: offset)
            .compactMap { row in
                let bvid = baString(row["bvid"])
                let title = baClean(row["title"])
                guard !bvid.isEmpty, !title.isEmpty else { return nil }
                return ProviderAlbum(id: bvid, name: title, artistName: baClean(row["author"]),
                                     coverURL: baHTTPS(baString(row["pic"])), source: .bilibili)
            }
    }

    func suggestions(keyword: String) async throws -> [String] {
        guard let url = baURL("https://s.search.bilibili.com/main/suggest", ["term": keyword]) else { return [] }
        let object = try await json(url)
        let tags = (object["data"] as? [String: Any])?["tag"] as? [[String: Any]] ?? []
        return tags.compactMap { row in
            let value = baClean(row["value"])
            return value.isEmpty ? nil : value
        }
    }

    /// Every part of a video as its own song (multi-P expansion).
    func videoSongs(bvid: String) async throws -> (album: ProviderAlbum, songs: [ProviderSong]) {
        await ensureBuvid()
        guard let viewURL = baURL("https://api.bilibili.com/x/web-interface/view", ["bvid": bvid]) else {
            throw BilibiliAppleError.invalidResponse
        }
        let object = try await json(viewURL)
        let data = object["data"] as? [String: Any] ?? [:]
        let title = baClean(data["title"])
        let owner = data["owner"] as? [String: Any] ?? [:]
        let author = baClean(owner["name"])
        let mid = baString(owner["mid"])
        let cover = baHTTPS(baString(data["pic"]))
        var pages = data["pages"] as? [[String: Any]] ?? []
        if pages.isEmpty {
            guard let listURL = baURL("https://api.bilibili.com/x/player/pagelist", ["bvid": bvid]) else {
                throw BilibiliAppleError.invalidResponse
            }
            pages = (try await json(listURL))["data"] as? [[String: Any]] ?? []
        }
        let multi = pages.count > 1
        let songs: [ProviderSong] = pages.compactMap { page in
            let cid = (page["cid"] as? NSNumber)?.int64Value ?? Int64(baString(page["cid"]))
            let part = baClean(page["part"])
            let name = multi && !part.isEmpty ? part : title
            guard !name.isEmpty else { return nil }
            return ProviderSong(
                id: 0, name: name, artists: author, album: multi ? title : "",
                coverURL: cover, duration: Double(baString(page["duration"])) ?? 0,
                source: .bilibili,
                bilibili: BilibiliTrackReference(bvid: bvid, cid: cid,
                                                 page: (page["page"] as? NSNumber)?.intValue,
                                                 artistID: mid.isEmpty ? nil : mid),
                fee: 0)
        }
        let album = ProviderAlbum(id: bvid, name: title, artistName: author,
                                  coverURL: cover, source: .bilibili, trackCount: songs.count)
        return (album, songs)
    }

    func artistSongs(mid: String, limit: Int = 30) async throws -> [ProviderSong] {
        let url = try await signedURL("https://api.bilibili.com/x/space/wbi/arc/search", [
            "mid": mid, "pn": "1", "ps": String(max(1, min(limit, 50))), "order": "pubdate",
        ])
        let object = try await json(url)
        let list = (object["data"] as? [String: Any])?["list"] as? [String: Any] ?? [:]
        return (list["vlist"] as? [[String: Any]] ?? []).compactMap { row in
            var song = Self.song(row)
            if song != nil, song?.artists.isEmpty == true {
                song = ProviderSong(id: 0, name: song!.name, artists: baClean(row["author"]),
                                    album: "", coverURL: song!.coverURL, duration: song!.duration,
                                    source: .bilibili, bilibili: song!.bilibili, fee: 0)
            }
            return song
        }
    }

    // MARK: Account (QR login / profile / favourites / followings / history)

    enum QRState {
        case waiting, scanned, expired
        case confirmed([String: String])
    }

    /// Web QR login step 1: the scan URL to render plus its poll key.
    func qrCode() async throws -> (scanURL: String, key: String) {
        await ensureBuvid()
        guard let url = URL(string: "https://passport.bilibili.com/x/passport-login/web/qrcode/generate") else {
            throw BilibiliAppleError.invalidResponse
        }
        let data = try checked(try await json(url))
        let scanURL = baString(data["url"]), key = baString(data["qrcode_key"])
        guard !scanURL.isEmpty, !key.isEmpty else { throw BilibiliAppleError.invalidResponse }
        return (scanURL, key)
    }

    /// Web QR login step 2. On success the poll answer carries the session
    /// cookies both in its redirect URL query and in Set-Cookie headers;
    /// either source is accepted, then nav fills nickname/avatar/vip so the
    /// saved account is complete before it is stored.
    func pollQRCode(key: String) async throws -> QRState {
        guard let url = baURL("https://passport.bilibili.com/x/passport-login/web/qrcode/poll",
                              ["qrcode_key": key]) else { throw BilibiliAppleError.invalidResponse }
        let (data, response) = try await session.data(for: request(url))
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = object["data"] as? [String: Any] else {
            throw BilibiliAppleError.invalidResponse
        }
        switch (payload["code"] as? NSNumber)?.intValue ?? -1 {
        case 86101: return .waiting
        case 86090: return .scanned
        case 86038: return .expired
        case 0:
            var found: [String: String] = [:]
            if let redirect = URLComponents(string: baString(payload["url"])) {
                for item in redirect.queryItems ?? [] where ["SESSDATA", "bili_jct", "DedeUserID"].contains(item.name) {
                    if let value = item.value, !value.isEmpty { found[item.name] = value }
                }
            }
            if let http = response as? HTTPURLResponse,
               let header = http.value(forHTTPHeaderField: "Set-Cookie") {
                // URLSession joins multiple Set-Cookie headers with commas,
                // which a plain Cookie parser would mangle; pick the three
                // session cookies out by name instead.
                for name in ["SESSDATA", "bili_jct", "DedeUserID"] where found[name] == nil {
                    if let range = header.range(of: name + "=") {
                        let rest = header[range.upperBound...]
                        let value = rest.prefix { !$0.isWhitespace && $0 != ";" && $0 != "," }
                        if !value.isEmpty { found[name] = String(value) }
                    }
                }
            }
            guard Self.validSession(found) else { throw BilibiliAppleError.authRequired }
            let profile = try await profile(credentials: found)
            found["nickname"] = profile.nickname
            found["avatar"] = profile.avatar ?? ""
            found["vipType"] = String(profile.vipType)
            return .confirmed(found)
        default:
            let message = baClean(payload["message"])
            throw BilibiliAppleError.business(message.isEmpty ? "哔哩哔哩扫码登录失败，请刷新二维码" : message)
        }
    }

    struct AccountProfile {
        let userID: String
        let nickname: String
        let avatar: String?
        let vipType: Int
    }

    /// x/web-interface/nav with the given (or active) cookies. A signed-out
    /// answer is code -101 / isLogin false and throws authRequired.
    func profile(credentials account: [String: String]? = nil) async throws -> AccountProfile {
        guard let url = URL(string: "https://api.bilibili.com/x/web-interface/nav") else {
            throw BilibiliAppleError.invalidResponse
        }
        let data = try checked(try await json(url, auth: account))
        let mid = baString(data["mid"])
        guard (data["isLogin"] as? NSNumber)?.boolValue == true, !mid.isEmpty else {
            throw BilibiliAppleError.authRequired
        }
        let vipActive = (data["vipStatus"] as? NSNumber)?.intValue == 1
        let vip = vipActive ? ((data["vipType"] as? NSNumber)?.intValue ?? 1) : 0
        return AccountProfile(userID: mid, nickname: baClean(data["uname"]),
                              avatar: baHTTPS(baString(data["face"]))?.absoluteString,
                              vipType: vip)
    }

    /// Refreshes the cached nickname/avatar/vip on the active session.
    func refreshProfile() async {
        guard isLoggedIn, let fetched = try? await profile() else { return }
        var next = credentials
        next["nickname"] = fetched.nickname
        next["avatar"] = fetched.avatar ?? ""
        next["vipType"] = String(fetched.vipType)
        if next != credentials { try? restore(next) }
    }

    private static func folderPlaylist(_ row: [String: Any], ownerID: String, isDefault: Bool) -> ProviderPlaylist? {
        let mediaID = baString(row["id"])
        let title = baClean(row["title"])
        guard !mediaID.isEmpty, !title.isEmpty else { return nil }
        var playlist = ProviderPlaylist(
            id: Int(mediaID) ?? 0, name: title,
            coverURL: baHTTPS(baString(row["cover"])),
            trackCount: (row["media_count"] as? NSNumber)?.intValue ?? 0, source: .bilibili)
        playlist.bilibiliFavoriteID = mediaID
        playlist.ownerID = baString(row["mid"]).isEmpty ? ownerID : baString(row["mid"])
        playlist.isOwned = true
        playlist.isLikedList = isDefault
        return playlist
    }

    /// Cover for one favourite folder. `created/list-all` rows carry no
    /// `cover` field, so folder cards all fell back to the placeholder
    /// even though the detail page (resource/list `info.cover`) showed
    /// one. Ask resource/list for a single row: `info.cover` first, then
    /// the first video's own cover; `folder/info` is the last resort.
    /// nil keeps the placeholder — never a guessed image.
    private func favoriteFolderCover(mediaID: String) async -> URL? {
        if let data = try? await accountJSON(
            "https://api.bilibili.com/x/v3/fav/resource/list", [
                "media_id": mediaID, "pn": "1", "ps": "1",
                "keyword": "", "order": "mtime", "type": "0", "tid": "0", "platform": "web",
            ]) {
            let info = data["info"] as? [String: Any] ?? [:]
            let firstMedia = (data["medias"] as? [[String: Any]])?.first ?? [:]
            if let cover = baHTTPS(baString(info["cover"]))
                ?? baHTTPS(baString(firstMedia["cover"]))
                ?? baHTTPS(baString(firstMedia["pic"])) {
                return cover
            }
        }
        if let data = try? await accountJSON(
            "https://api.bilibili.com/x/v3/fav/folder/info", ["media_id": mediaID]) {
            return baHTTPS(baString(data["cover"]))
        }
        return nil
    }

    /// The account's created favourite folders; the first one Bilibili
    /// returns is the default folder, which is this platform's 我喜欢.
    func favoriteFolders() async throws -> [ProviderPlaylist] {
        guard isLoggedIn else { throw BilibiliAppleError.authRequired }
        let data = try await accountJSON(
            "https://api.bilibili.com/x/v3/fav/folder/created/list-all", ["up_mid": userID])
        let rows = data["list"] as? [[String: Any]] ?? []
        var folders = rows.enumerated().compactMap {
            Self.folderPlaylist($0.element, ownerID: userID, isDefault: $0.offset == 0)
        }
        // Backfill missing covers in parallel (4 at a time); folders
        // whose cover cannot be fetched keep nil and show the placeholder.
        let missing = folders.indices.filter {
            folders[$0].coverURL == nil && folders[$0].bilibiliFavoriteID != nil
        }
        var chunkStart = 0
        while chunkStart < missing.count {
            let chunk = Array(missing[chunkStart..<min(chunkStart + 4, missing.count)])
            chunkStart += chunk.count
            await withTaskGroup(of: (Int, URL?).self) { group in
                for position in chunk {
                    let mediaID = folders[position].bilibiliFavoriteID ?? ""
                    group.addTask { [self] in
                        (position, await self.favoriteFolderCover(mediaID: mediaID))
                    }
                }
                for await (position, cover) in group {
                    if let cover { folders[position].coverURL = cover }
                }
            }
        }
        return folders
    }

    private static func mediaSong(_ row: [String: Any]) -> ProviderSong? {
        let upper = row["upper"] as? [String: Any] ?? [:]
        return song([
            "bvid": baString(row["bvid"]), "title": baString(row["title"]),
            "pic": baString(row["cover"] ?? row["pic"]),
            "author": baClean(upper["name"] ?? row["author_name"] ?? row["author"]),
            "mid": baString(upper["mid"] ?? row["author_mid"] ?? row["mid"]),
            "duration": baString(row["duration"]),
        ])
    }

    /// Every video in a favourite folder, paged to the end (bounded).
    func favoriteSongs(mediaID: String) async throws -> (playlist: ProviderPlaylist, songs: [ProviderSong]) {
        var songs: [ProviderSong] = []
        var meta: [String: Any] = [:]
        var page = 1
        var hasMore = true
        while hasMore, page <= 40 {
            let data = try await accountJSON("https://api.bilibili.com/x/v3/fav/resource/list", [
                "media_id": mediaID, "pn": String(page), "ps": "20",
                "keyword": "", "order": "mtime", "type": "0", "tid": "0", "platform": "web",
            ])
            if page == 1 { meta = data["info"] as? [String: Any] ?? [:] }
            let medias = data["medias"] as? [[String: Any]] ?? []
            songs += medias.compactMap(Self.mediaSong)
            hasMore = (data["has_more"] as? NSNumber)?.boolValue == true && !medias.isEmpty
            page += 1
        }
        var playlist = ProviderPlaylist(
            id: Int(mediaID) ?? 0, name: baClean(meta["title"]),
            coverURL: baHTTPS(baString(meta["cover"])),
            trackCount: (meta["media_count"] as? NSNumber)?.intValue ?? songs.count,
            source: .bilibili)
        playlist.bilibiliFavoriteID = mediaID
        playlist.ownerID = baString((meta["upper"] as? [String: Any])?["mid"])
        playlist.isOwned = playlist.ownerID == userID
        return (playlist, songs)
    }

    func createFavoriteFolder(name: String, isPrivate: Bool) async throws -> ProviderPlaylist {
        let data = try await postForm("https://api.bilibili.com/x/v3/fav/folder/add", [
            "title": name, "intro": "", "privacy": isPrivate ? "1" : "0",
        ])
        guard let playlist = Self.folderPlaylist(data, ownerID: userID, isDefault: false) else {
            throw BilibiliAppleError.invalidResponse
        }
        return playlist
    }

    func renameFavoriteFolder(mediaID: String, name: String, cover: String?) async throws -> String {
        var params = ["media_id": mediaID, "title": name, "intro": "", "privacy": "0"]
        if let cover, !cover.isEmpty { params["cover"] = cover }
        _ = try await postForm("https://api.bilibili.com/x/v3/fav/folder/edit", params)
        return name
    }

    func deleteFavoriteFolder(mediaID: String) async throws {
        _ = try await postForm("https://api.bilibili.com/x/v3/fav/folder/del",
                               ["media_ids": mediaID])
    }

    /// Numeric aid for a bvid (favourite/comment endpoints key on aid).
    func aid(bvid: String) async throws -> String {
        await ensureBuvid()
        guard let url = baURL("https://api.bilibili.com/x/web-interface/view", ["bvid": bvid]) else {
            throw BilibiliAppleError.invalidResponse
        }
        let data = try checked(try await json(url))
        let aid = baString(data["aid"])
        guard !aid.isEmpty else { throw BilibiliAppleError.invalidResponse }
        return aid
    }

    /// Adds/removes videos in a folder via fav/resource/deal (type 2 = video).
    func dealFavorite(mediaID: String, bvids: [String], adding: Bool) async throws {
        for bvid in bvids {
            let rid = try await aid(bvid: bvid)
            _ = try await postForm("https://api.bilibili.com/x/v3/fav/resource/deal", [
                "rid": rid, "type": "2",
                "add_media_ids": adding ? mediaID : "",
                "del_media_ids": adding ? "" : mediaID,
            ])
        }
    }

    /// 星标收藏 = the default favourite folder.
    func setLiked(bvid: String, liked: Bool) async throws {
        guard let folder = try await favoriteFolders().first,
              let mediaID = folder.bilibiliFavoriteID else {
            throw BilibiliAppleError.business("未找到哔哩哔哩默认收藏夹，请刷新音乐库后重试")
        }
        try await dealFavorite(mediaID: mediaID, bvids: [bvid], adding: liked)
    }

    /// Followed UP主 (the 关注歌手 list on this platform).
    func followedArtists(limit: Int = 200) async throws -> [ProviderArtist] {
        guard isLoggedIn else { throw BilibiliAppleError.authRequired }
        var artists: [ProviderArtist] = []
        var page = 1
        while artists.count < limit, page <= 10 {
            let data = try await accountJSON("https://api.bilibili.com/x/relation/followings", [
                "vmid": userID, "pn": String(page), "ps": "50", "order": "desc",
            ])
            let rows = data["list"] as? [[String: Any]] ?? []
            artists += rows.compactMap { row in
                let mid = baString(row["mid"]), name = baClean(row["uname"])
                guard !mid.isEmpty, !name.isEmpty else { return nil }
                return ProviderArtist(id: mid, name: name,
                                      coverURL: baHTTPS(baString(row["face"])), source: .bilibili)
            }
            if rows.count < 50 { break }
            page += 1
        }
        return Array(artists.prefix(limit))
    }

    func setFollowed(mid: String, follow: Bool) async throws {
        _ = try await postForm("https://api.bilibili.com/x/relation/modify", [
            "fid": mid, "act": follow ? "1" : "2", "re_src": "11",
        ])
    }

    /// Watch history as 最近播放 (video entries only, real view_at times).
    func historySongs(limit: Int = 100) async throws -> [(song: ProviderSong, playedAt: Date)] {
        guard isLoggedIn else { throw BilibiliAppleError.authRequired }
        var entries: [(song: ProviderSong, playedAt: Date)] = []
        var cursor: [String: String] = ["max": "0", "view_at": "0", "business": "", "ps": "20"]
        var page = 0
        while entries.count < limit, page < 10 {
            let data = try await accountJSON(
                "https://api.bilibili.com/x/web-interface/history/cursor", cursor)
            let rows = data["list"] as? [[String: Any]] ?? []
            for row in rows {
                let history = row["history"] as? [String: Any] ?? [:]
                let bvid = baString(history["bvid"])
                guard !bvid.isEmpty, let song = Self.mediaSong([
                    "bvid": bvid, "title": baString(row["title"]),
                    "cover": baString(row["cover"]),
                    "upper": ["name": baString(row["author_name"]),
                              "mid": baString(row["author_mid"])],
                    "duration": baString(row["duration"]),
                ]) else { continue }
                let viewed = Double(baString(row["view_at"])) ?? 0
                entries.append((song, Date(timeIntervalSince1970: viewed)))
            }
            let next = data["cursor"] as? [String: Any] ?? [:]
            let maxID = baString(next["max"]), viewAt = baString(next["view_at"])
            if rows.isEmpty || maxID.isEmpty || maxID == "0" { break }
            cursor = ["max": maxID, "view_at": viewAt,
                      "business": baString(next["business"]), "ps": "20"]
            page += 1
        }
        return Array(entries.prefix(limit))
    }

    /// Home feed recommendations (WBI-signed, personalised when signed in).
    func recommendedSongs(limit: Int = 30) async throws -> [ProviderSong] {
        let url = try await signedURL(
            "https://api.bilibili.com/x/web-interface/wbi/index/top/feed/rcmd",
            ["fresh_type": "3", "version": "1", "ps": String(max(1, min(limit, 30)))])
        let data = try checked(try await json(url))
        let rows = data["item"] as? [[String: Any]] ?? []
        return rows.compactMap { row in
            let owner = row["owner"] as? [String: Any] ?? [:]
            return Self.mediaSong([
                "bvid": baString(row["bvid"]), "title": baString(row["title"]),
                "cover": baString(row["pic"]),
                "upper": ["name": baString(owner["name"]), "mid": baString(owner["mid"])],
                "duration": baString(row["duration"]),
            ])
        }
    }

    /// Zone ranking (rid 3 = 音乐， rid 0 = 全站）.
    func rankingSongs(rid: String, limit: Int = 100) async throws -> [ProviderSong] {
        let data = try await accountJSON(
            "https://api.bilibili.com/x/web-interface/ranking/v2",
            ["rid": rid, "type": "all"])
        let rows = data["list"] as? [[String: Any]] ?? []
        return Array(rows.compactMap { row in
            let owner = row["owner"] as? [String: Any] ?? [:]
            return Self.mediaSong([
                "bvid": baString(row["bvid"]), "title": baString(row["title"]),
                "cover": baString(row["pic"]),
                "upper": ["name": baString(owner["name"]), "mid": baString(owner["mid"])],
                "duration": baString(row["duration"]),
            ])
        }.prefix(limit))
    }

    /// Video comments (type 1, oid = aid); mode 3 = hot, mode 2 = latest.
    func comments(bvid: String, hot: Bool, offset: Int, limit: Int)
        async throws -> (comments: [ProviderSongComment], total: Int) {
        let oid = try await aid(bvid: bvid)
        let size = max(1, min(limit, 30))
        let data = try await accountJSON("https://api.bilibili.com/x/v2/reply/main", [
            "type": "1", "oid": oid, "mode": hot ? "3" : "2",
            "ps": String(size), "next": String(max(0, offset) / size),
        ])
        let cursor = data["cursor"] as? [String: Any] ?? [:]
        let total = (cursor["all_count"] as? NSNumber)?.intValue ?? 0
        let rows = data["replies"] as? [[String: Any]] ?? []
        let comments = rows.compactMap { row -> ProviderSongComment? in
            let member = row["member"] as? [String: Any] ?? [:]
            let content = baClean((row["content"] as? [String: Any])?["message"])
            guard !content.isEmpty else { return nil }
            return ProviderSongComment(
                id: (row["rpid"] as? NSNumber)?.intValue ?? Int(baString(row["rpid"])) ?? 0,
                content: content, nickname: baClean(member["uname"]),
                avatarURL: baHTTPS(baString(member["avatar"])),
                time: Date(timeIntervalSince1970: Double(baString(row["ctime"])) ?? 0),
                likedCount: (row["like"] as? NSNumber)?.intValue ?? 0, isHot: hot)
        }
        return (comments, total)
    }

    /// Guest DASH audio: the highest-bandwidth track wins and the tier is
    /// labelled from its real bandwidth (30232 ≈ 134 kbps reads as
    /// standard, 约128k) — never dressed up as a higher tier.
    func playback(reference: BilibiliTrackReference)
        async throws -> (url: String, quality: ProviderAudioQuality, bitrate: Int?) {
        await ensureBuvid()
        var cid = reference.cid
        if cid == nil {
            guard let listURL = baURL("https://api.bilibili.com/x/player/pagelist",
                                      ["bvid": reference.bvid]) else {
                throw BilibiliAppleError.invalidResponse
            }
            let pages = (try await json(listURL))["data"] as? [[String: Any]] ?? []
            let wanted = reference.page ?? 1
            let page = pages.first { ($0["page"] as? NSNumber)?.intValue == wanted } ?? pages.first
            cid = (page?["cid"] as? NSNumber)?.int64Value ?? Int64(baString(page?["cid"]))
        }
        guard let cid else { throw BilibiliAppleError.noStream("哔哩哔哩没有这条视频的分P信息") }
        guard let url = baURL("https://api.bilibili.com/x/player/playurl", [
            "bvid": reference.bvid, "cid": String(cid), "fnval": "16", "fnver": "0", "fourk": "1",
        ]) else { throw BilibiliAppleError.invalidResponse }
        let object = try await json(url)
        let data = object["data"] as? [String: Any] ?? [:]
        let audio = (data["dash"] as? [String: Any])?["audio"] as? [[String: Any]] ?? []
        let best = audio.max {
            ((($0["bandwidth"] as? NSNumber)?.intValue) ?? 0) < ((($1["bandwidth"] as? NSNumber)?.intValue) ?? 0)
        }
        if let best {
            let address = baString(best["baseUrl"] ?? best["base_url"])
            if let secure = baHTTPS(address) {
                let bandwidth = (best["bandwidth"] as? NSNumber)?.intValue ?? 0
                let kbps = bandwidth > 0 ? bandwidth / 1000 : nil
                let tier: ProviderAudioQuality
                switch kbps ?? 0 {
                case 900...: tier = .lossless
                case 280...: tier = .exhigh
                case 180...: tier = .higher
                default: tier = .standard
                }
                return (secure.absoluteString, tier, kbps)
            }
        }
        // Older videos may only offer a progressive (durl) stream.
        if let durl = (data["durl"] as? [[String: Any]])?.first,
           let secure = baHTTPS(baString(durl["url"])) {
            return (secure.absoluteString, .standard, nil)
        }
        throw BilibiliAppleError.noStream("哔哩哔哩当前没有这条视频的播放权限")
    }
}

// MARK: - Apple Music (iTunes Search catalog + MusicKit library account)

final class AppleMusicAPI: @unchecked Sendable {
    static let shared = AppleMusicAPI()
    private let session: URLSession
    /// The CN storefront is often empty for Chinese catalog; TW/HK/US
    /// carry it (verified 2026-12-30: 周杰伦《晴天》TW collection 535824731).
    static let storefronts = ["CN", "TW", "HK", "US"]
    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
        if let saved = ProviderCredentialDefaults.shared.dictionary(forKey: Self.credentialKey) as? [String: String],
           Self.validSession(saved) {
            storedCredentials = saved
        }
    }

    private func rows(_ base: String, _ query: [String: String]) async throws -> [[String: Any]] {
        guard let url = baURL(base, query) else { throw BilibiliAppleError.invalidResponse }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(baDesktopUA, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw BilibiliAppleError.invalidResponse }
        return object["results"] as? [[String: Any]] ?? []
    }

    /// First storefront that actually has results wins; its code rides
    /// along so detail lookups stay in the same storefront.
    private func searchRows(term: String, entity: String, limit: Int, offset: Int)
        async throws -> (storefront: String, rows: [[String: Any]]) {
        var lastError: Error?
        for storefront in Self.storefronts {
            do {
                let found = try await rows("https://itunes.apple.com/search", [
                    "term": term, "media": "music", "entity": entity,
                    "limit": String(max(1, min(limit, 200))), "offset": String(max(0, offset)),
                    "country": storefront,
                ])
                if !found.isEmpty { return (storefront, found) }
            } catch { lastError = error }
        }
        if let lastError { throw lastError }
        return ("CN", [])
    }

    private func lookupRows(id: String, entity: String?, preferred: String?)
        async throws -> (storefront: String, rows: [[String: Any]]) {
        var order = Self.storefronts
        if let preferred, let index = order.firstIndex(of: preferred) {
            order.remove(at: index); order.insert(preferred, at: 0)
        }
        var lastError: Error?
        for storefront in order {
            var query = ["id": id, "country": storefront, "limit": "200"]
            if let entity { query["entity"] = entity }
            do {
                let found = try await rows("https://itunes.apple.com/lookup", query)
                if !found.isEmpty { return (storefront, found) }
            } catch { lastError = error }
        }
        if let lastError { throw lastError }
        return (preferred ?? "CN", [])
    }

    static func artwork(_ value: Any?) -> URL? {
        // artworkUrl100 is 100x100; the same mzstatic CDN serves up to
        // 3000x3000. Store the highest tier; resizedImageURL tiers it
        // back down for list rows, poster gets the full 3000.
        baHTTPS(baString(value).replacingOccurrences(of: "100x100", with: "1200x1200"))
    }

    static func song(_ row: [String: Any], storefront: String) -> ProviderSong? {
        let trackID = baString(row["trackId"])
        let name = baClean(row["trackName"])
        guard !trackID.isEmpty, !name.isEmpty else { return nil }
        let collectionID = baString(row["collectionId"])
        let artistID = baString(row["artistId"])
        return ProviderSong(
            id: Int(trackID) ?? 0, name: name, artists: baClean(row["artistName"]),
            album: baClean(row["collectionName"]),
            coverURL: artwork(row["artworkUrl100"]),
            duration: (Double(baString(row["trackTimeMillis"])) ?? 0) / 1000,
            source: .apple,
            apple: AppleTrackReference(trackID: trackID,
                                       collectionID: collectionID.isEmpty ? nil : collectionID,
                                       artistID: artistID.isEmpty ? nil : artistID,
                                       storefront: storefront),
            fee: 0)
    }

    func searchSongs(keyword: String, limit: Int = 30, offset: Int = 0) async throws -> [ProviderSong] {
        let (storefront, found) = try await searchRows(term: keyword, entity: "song",
                                                       limit: limit, offset: offset)
        return found.compactMap { Self.song($0, storefront: storefront) }
    }

    func searchArtists(keyword: String, limit: Int = 20, offset: Int = 0) async throws -> [ProviderArtist] {
        let (storefront, found) = try await searchRows(term: keyword, entity: "musicArtist",
                                                       limit: limit, offset: offset)
        return found.compactMap { row in
            let artistID = baString(row["artistId"])
            let name = baClean(row["artistName"])
            guard !artistID.isEmpty, !name.isEmpty else { return nil }
            // Storefront rides in the id so detail lookups hit the same one.
            // iTunes `musicArtist` rows normally carry no artwork field at
            // all (only artistId/artistName/artistLinkUrl/genre), so this
            // is usually nil and the row shows the placeholder; use the
            // field when a storefront does send it, never an album cover
            // dressed up as the artist's own.
            return ProviderArtist(id: "\(storefront):\(artistID)", name: name,
                                  coverURL: Self.artwork(row["artworkUrl100"]),
                                  source: .apple)
        }
    }

    func searchAlbums(keyword: String, limit: Int = 20, offset: Int = 0) async throws -> [ProviderAlbum] {
        let (storefront, found) = try await searchRows(term: keyword, entity: "album",
                                                       limit: limit, offset: offset)
        return found.compactMap { row in
            let collectionID = baString(row["collectionId"])
            let name = baClean(row["collectionName"])
            guard !collectionID.isEmpty, !name.isEmpty else { return nil }
            return ProviderAlbum(id: "\(storefront):\(collectionID)", name: name,
                                 artistName: baClean(row["artistName"]),
                                 coverURL: Self.artwork(row["artworkUrl100"]), source: .apple,
                                 trackCount: (row["trackCount"] as? NSNumber)?.intValue)
        }
    }

    private static func splitID(_ value: String) -> (storefront: String?, id: String) {
        let parts = value.split(separator: ":", maxSplits: 1).map(String.init)
        return parts.count == 2 ? (parts[0], parts[1]) : (nil, value)
    }

    func albumSongs(id: String) async throws -> (album: ProviderAlbum, songs: [ProviderSong]) {
        let (preferred, collectionID) = Self.splitID(id)
        let (storefront, found) = try await lookupRows(id: collectionID, entity: "song",
                                                       preferred: preferred)
        let songs = found.filter { baString($0["wrapperType"]) == "track" }
            .compactMap { Self.song($0, storefront: storefront) }
        let header = found.first { baString($0["wrapperType"]) == "collection" }
        let album = ProviderAlbum(
            id: "\(storefront):\(collectionID)",
            name: baClean(header?["collectionName"]).isEmpty ? (songs.first?.album ?? "") : baClean(header?["collectionName"]),
            artistName: baClean(header?["artistName"]).isEmpty ? (songs.first?.artists ?? "") : baClean(header?["artistName"]),
            coverURL: Self.artwork(header?["artworkUrl100"]) ?? songs.first?.coverURL,
            source: .apple, trackCount: songs.count)
        return (album, songs)
    }

    func artistSongs(id: String) async throws -> [ProviderSong] {
        let (preferred, artistID) = Self.splitID(id)
        let (storefront, found) = try await lookupRows(id: artistID, entity: "song",
                                                       preferred: preferred)
        return found.filter { baString($0["wrapperType"]) == "track" }
            .compactMap { Self.song($0, storefront: storefront) }
    }

    func artistAlbums(id: String, limit: Int = 30, offset: Int = 0) async throws -> [ProviderAlbum] {
        let (preferred, artistID) = Self.splitID(id)
        let (storefront, found) = try await lookupRows(id: artistID, entity: "album",
                                                       preferred: preferred)
        let albums = found.filter { baString($0["wrapperType"]) == "collection" }.compactMap { row -> ProviderAlbum? in
            let collectionID = baString(row["collectionId"])
            let name = baClean(row["collectionName"])
            guard !collectionID.isEmpty, !name.isEmpty else { return nil }
            return ProviderAlbum(id: "\(storefront):\(collectionID)", name: name,
                                 artistName: baClean(row["artistName"]),
                                 coverURL: Self.artwork(row["artworkUrl100"]), source: .apple,
                                 trackCount: (row["trackCount"] as? NSNumber)?.intValue)
        }
        return Array(albums.dropFirst(max(0, offset)).prefix(max(1, limit)))
    }

    // MARK: Account (MusicKit system authorization + library reads)
    //
    // There is no Apple ID password/cookie login here and none is faked:
    // the system MusicAuthorization prompt is the login, and the library
    // reads below only run after the user grants it. MusicKit exposes no
    // nickname/avatar, so the account shows as 「Apple Music 资料库」.
    // Playback is unchanged: FairPlay streams are not ours to play, so
    // tracks still resolve through cross-platform matching (see playback()).

    private static let credentialKey = "apple.session.v1"
    /// Stable local account id; MusicKit has no user id to report.
    static let libraryUserID = "apple-music-library"
    private var storedCredentials: [String: String] = [:]
    private let credentialLock = NSLock()

    var credentials: [String: String] { credentialLock.withLock { storedCredentials } }
    var userID: String { Self.libraryUserID }
    var nickname: String {
        let custom = credentials["nickname"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return custom.isEmpty || custom == "Apple Music 资料库" ? "Apple Music 资料库" : custom
    }
    /// Manually chosen avatar (MusicKit/StoreKit expose no Apple
    /// account name or avatar to third parties — verified against
    /// Apple docs 2026-12-31; the account page avatar stays Apple's).
    /// Stored as a local file; every surface reads this one URL.
    var avatarURL: String? {
        guard let path = credentials["avatarPath"], !path.isEmpty,
              FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path).absoluteString
    }
    func saveCustomProfile(nickname: String?, avatarJPEG: Data?) throws {
        var next = credentials
        if let nickname {
            let trimmed = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
            next["nickname"] = trimmed.isEmpty ? "Apple Music 资料库" : trimmed
        }
        if let avatarJPEG {
            let directory = CodaPaths.applicationSupport
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("apple-music-avatar.jpg")
            try avatarJPEG.write(to: file, options: .atomic)
            next["avatarPath"] = file.path
        }
        guard ProviderCredentialDefaults.shared.set(next, forKey: Self.credentialKey) else {
            throw MusicProviderError.storage(ProviderCredentialDefaults.shared.lastError ?? -1)
        }
        credentialLock.withLock { storedCredentials = next }
    }

    var isAuthorized: Bool {
        #if canImport(MusicKit)
        if #available(iOS 16.0, macOS 13.0, *) {
            return MusicAuthorization.currentStatus == .authorized
        }
        #endif
        return false
    }

    /// Signed in only when this device both granted authorization and the
    /// user kept the account (logout forgets the marker; the system grant
    /// itself can only be revoked in Settings, which the UI copy says).
    var isLoggedIn: Bool { Self.validSession(credentials) && isAuthorized }

    static func validSession(_ value: [String: String]) -> Bool {
        value["userid"] == libraryUserID && value["authorized"] == "1"
    }

    func restore(_ value: [String: String]) throws {
        guard Self.validSession(value) else {
            throw BilibiliAppleError.business("Apple Music 授权记录无效，请重新授权")
        }
        guard ProviderCredentialDefaults.shared.set(value, forKey: Self.credentialKey) else {
            throw MusicProviderError.storage(ProviderCredentialDefaults.shared.lastError ?? -1)
        }
        credentialLock.withLock { storedCredentials = value }
    }

    func logout() throws {
        ProviderCredentialDefaults.shared.removeObject(forKey: Self.credentialKey)
        if let error = ProviderCredentialDefaults.shared.lastError {
            throw MusicProviderError.storage(error)
        }
        credentialLock.withLock { storedCredentials = [:] }
    }

    /// Runs the system authorization prompt; returns the credential record
    /// to save on success. Denied/restricted answers throw with the reason.
    func requestAuthorization() async throws -> [String: String] {
        #if canImport(MusicKit)
        if #available(iOS 16.0, macOS 13.0, *) {
            switch await MusicAuthorization.request() {
            case .authorized:
                var record = credentials
                record["userid"] = Self.libraryUserID
                record["authorized"] = "1"
                if record["nickname"]?.isEmpty != false {
                    record["nickname"] = "Apple Music 资料库"
                }
                return record
            case .denied:
                throw BilibiliAppleError.business("未获得 Apple Music 授权，可在系统设置中允许后重试")
            case .restricted:
                throw BilibiliAppleError.business("此设备限制了 Apple Music 访问，无法授权")
            case .notDetermined:
                throw BilibiliAppleError.business("Apple Music 授权未完成，请重试")
            @unknown default:
                throw BilibiliAppleError.business("Apple Music 授权状态未知，请重试")
            }
        }
        #endif
        throw BilibiliAppleError.business("当前系统版本不支持 Apple Music 授权")
    }

    /// What MusicKit can actually tell us about the subscription.
    /// `MusicSubscription` exposes exactly three capabilities —
    /// `canPlayCatalogContent` (an active subscription, trial and family
    /// included), `canBecomeSubscriber` (offer eligibility) and
    /// `hasCloudLibraryEnabled` (iCloud Music Library writes). There is
    /// no nickname, avatar or expiry date to read, so none is shown;
    /// only `canPlayCatalogContent` proves 订阅会员, the other two must
    /// not be read as membership (an iTunes Match user has cloud
    /// library without an Apple Music subscription).
    enum SubscriptionState {
        case subscribed
        case notSubscribed
        case unauthorized
        case unsupported
        case failed
    }

    func subscriptionState() async -> SubscriptionState {
        #if canImport(MusicKit)
        if #available(iOS 16.0, macOS 13.0, *) {
            guard isAuthorized else { return .unauthorized }
            do {
                let subscription = try await MusicSubscription.current
                if subscription.canPlayCatalogContent {
                    rememberSubscription(true)
                    return .subscribed
                }
                return .notSubscribed
            } catch {
                // Same token failure as the home shelves: a sideload
                // signing without the MusicKit App Service cannot get
                // a developer token, so MusicSubscription throws even
                // for a paying subscriber. Never report 未订阅 on a
                // thrown check: last known subscribed state wins, else
                // real library signal — catalog songs with play
                // parameters in the library only exist with an active
                // subscription / cloud library. Plan name and expiry
                // are not exposed; none is invented.
                if credentials["subscribedKnown"] == "1" { return .subscribed }
                var request = MusicLibraryRequest<Song>()
                request.limit = 25
                if let response = try? await request.response(),
                   response.items.contains(where: { $0.playParameters != nil }) {
                    rememberSubscription(true)
                    return .subscribed
                }
                return .failed
            }
        }
        #endif
        return .unsupported
    }

    private func rememberSubscription(_ subscribed: Bool) {
        var next = credentials
        next["subscribedKnown"] = subscribed ? "1" : "0"
        if ProviderCredentialDefaults.shared.set(next, forKey: Self.credentialKey) {
            credentialLock.withLock { storedCredentials = next }
        }
    }

    /// Subscription state for the membership line; nil = cannot tell
    /// (unauthorized, unsupported system, or the check itself failed).
    func subscriptionMembership() async -> MusicMembership? {
        switch await subscriptionState() {
        case .subscribed: return .appleMusic
        case .notSubscribed: return .none
        case .unauthorized, .unsupported, .failed: return nil
        }
    }

    #if canImport(MusicKit)
    /// Artwork URL at a usable size, or nil when the item has no artwork.
    /// `Artwork.url(width:height:)` returns nil when the requested size
    /// exceeds the artwork's maximum, and library (user/system) playlist
    /// artwork is often smaller than catalog song artwork — asking every
    /// playlist for 600x600 silently produced no cover at all while the
    /// song rows (large catalog artwork) looked fine. Clamp to the
    /// artwork's own maximum and step down before giving up.
    @available(iOS 16.0, macOS 13.0, *)
    private static func artworkURL(_ artwork: Artwork?, preferred: Int = 1200) -> URL? {
        guard let artwork else { return nil }
        for tier in [preferred, 1200, 600, 300, 160] {
            // Library artwork sometimes reports a 0 maximum; clamping to
            // it produced no URL at all (grey home-shelf covers, 1.4.6).
            let width = artwork.maximumWidth > 0 ? min(tier, artwork.maximumWidth) : tier
            let height = artwork.maximumHeight > 0 ? min(tier, artwork.maximumHeight) : tier
            if let url = artwork.url(width: width, height: height) { return url }
            // Non-square maxima can reject the clamped rectangle while
            // accepting the largest square inside it.
            let square = min(width, height)
            if square > 0, let url = artwork.url(width: square, height: square) {
                return url
            }
        }
        return nil
    }

    @available(iOS 16.0, macOS 13.0, *)
    private static func librarySong(_ song: Song) -> ProviderSong {
        ProviderSong(
            id: Int(song.id.rawValue) ?? 0, name: song.title, artists: song.artistName,
            album: song.albumTitle ?? "",
            coverURL: artworkURL(song.artwork),
            duration: song.duration ?? 0, source: .apple,
            apple: AppleTrackReference(trackID: song.id.rawValue,
                                       artistID: nil, storefront: "CN"),
            fee: 0)
    }

    /// Library playlist/recent tracks arrive sparse: `Song.artwork` is
    /// nil for most of them even though the Music app shows covers, so
    /// every row, capsule and player surface went grey （洋洋 2026-12-31).
    /// Complete missing covers at the source, in order: the song's own
    /// artwork, its album's artwork (loaded on demand), then the Apple
    /// catalog cover of the strictly same song (title + artist +
    /// variant + duration). Order is preserved; only missing covers
    /// cost a load, six at a time.
    @available(iOS 16.0, macOS 13.0, *)
    func enrichedLibrarySongs(_ songs: [Song]) async -> [ProviderSong] {
        var result = songs.map(Self.librarySong)
        let missing = result.indices.filter { result[$0].coverURL == nil }
        guard !missing.isEmpty else { return result }
        var index = 0
        while index < missing.count {
            let batch = Array(missing[index..<min(index + 6, missing.count)])
            index += batch.count
            await withTaskGroup(of: (Int, URL?).self) { group in
                for position in batch {
                    let song = songs[position]
                    let providerSong = result[position]
                    group.addTask {
                        (position, await self.completedCover(for: song, providerSong: providerSong))
                    }
                }
                for await (position, cover) in group {
                    if let cover { result[position] = result[position].withCoverURL(cover) }
                }
            }
        }
        return result
    }

    @available(iOS 16.0, macOS 13.0, *)
    private func completedCover(for song: Song, providerSong: ProviderSong) async -> URL? {
        // Fetching a fuller representation fills in the artwork that
        // sparse library tracks omit (known MusicKit behaviour).
        if let detailed = try? await song.with([.albums]),
           let cover = Self.artworkURL(detailed.artwork)
               ?? Self.artworkURL(detailed.albums?.first?.artwork) {
            return cover
        }
        let query = "\(providerSong.name) \(providerSong.artists)"
        guard let candidates = try? await searchSongs(keyword: query, limit: 10)
        else { return nil }
        let accepted = candidates.compactMap { candidate -> (score: Int, cover: URL)? in
            guard let cover = candidate.coverURL,
                  CoverFallbackResolver.accepts(
                    title: candidate.name, artists: candidate.artists,
                    album: candidate.album, duration: candidate.duration,
                    ownTitle: providerSong.name, ownArtist: providerSong.artists,
                    ownAlbum: providerSong.album, ownDuration: providerSong.duration)
            else { return nil }
            let sameAlbum = MotionCoverMatcher.sameRelease(candidate.album, providerSong.album)
            return (sameAlbum ? 2 : 1, cover)
        }
        return accepted.max(by: { $0.score < $1.score })?.cover
    }
    #endif

    /// The user's library playlists (real MusicKit reads, no catalog fake).
    func libraryPlaylists() async throws -> [ProviderPlaylist] {
        guard isLoggedIn else {
            throw BilibiliAppleError.business("Apple Music 未授权，请先在账号管理中授权")
        }
        #if canImport(MusicKit)
        if #available(iOS 16.0, macOS 13.0, *) {
            let response: MusicLibraryResponse<Playlist>
            do {
                response = try await MusicLibraryRequest<Playlist>().response()
            } catch {
                throw homeError("我的歌单", error)
            }
            // Parallel cards (4 at a time): serial track loads per
            // playlist were a global-lag source on Apple home/library.
            let items = Array(response.items)
            var slots: [ProviderPlaylist?] = Array(repeating: nil, count: items.count)
            var chunkStart = 0
            while chunkStart < items.count {
                let chunk = Array(items[chunkStart..<min(chunkStart + 4, items.count)])
                let base = chunkStart
                chunkStart += chunk.count
                await withTaskGroup(of: (Int, ProviderPlaylist).self) { group in
                    for (offset, item) in chunk.enumerated() {
                        group.addTask { [self] in
                            (base + offset, await self.libraryPlaylistCard(item))
                        }
                    }
                    for await (position, card) in group { slots[position] = card }
                }
            }
            return slots.compactMap { $0 }
        }
        #endif
        throw BilibiliAppleError.business("当前系统版本不支持读取 Apple Music 资料库")
    }

    #if canImport(MusicKit)
    @available(iOS 16.0, macOS 13.0, *)
    private func libraryPlaylistCard(_ item: Playlist) async -> ProviderPlaylist {
                // Track count only when the playlist actually loads its
                // tracks; an unloadable one reports 0 rather than a guess.
                let detailed = try? await item.with([.tracks])
                // Own artwork first (clamped to its maximum size). Library
                // playlists — 「喜爱歌曲」 and other user/system lists —
                // often carry no artwork of their own (the Music app's
                // mosaic is not exposed), so fall back to the first track
                // cover from the tracks already loaded for the count.
                // Without this the list card and the detail hero both
                // showed the grey music-note placeholder.
                var coverURL = Self.artworkURL(detailed?.artwork ?? item.artwork)
                if coverURL == nil {
                    var firstSongs: [Song] = []
                    for track in detailed?.tracks ?? [] {
                        if case .song(let song) = track {
                            if let cover = Self.artworkURL(song.artwork) {
                                coverURL = cover
                                break
                            }
                            if firstSongs.count < 12 { firstSongs.append(song) }
                        }
                    }
                    // Enrichment is the expensive path (album load, then a
                    // catalog search per song), so try in batches of 3 and
                    // stop at the first cover found — up to 12 songs, not
                    // just the first 3, whose sparse rows often all miss.
                    // Playlist tracks arrive sparse (artwork nil) and
                    // catalog search needs a token sideloads lack, so
                    // enrichment alone left 喜爱歌曲/赖猫 grey while
                    // 最近播放 showed covers. The library song rows
                    // themselves carry artwork: match by id, then
                    // title+artist, before enrichment.
                    if coverURL == nil, !firstSongs.isEmpty,
                       let library = try? await MusicLibraryRequest<Song>().response() {
                        let byID = Dictionary(library.items.map { ($0.id.rawValue, $0) },
                                              uniquingKeysWith: { first, _ in first })
                        for song in firstSongs {
                            if let match = byID[song.id.rawValue],
                               let cover = Self.artworkURL(match.artwork) {
                                coverURL = cover; break
                            }
                        }
                        if coverURL == nil {
                            for song in firstSongs {
                                if let match = library.items.first(where: {
                                    $0.title == song.title && $0.artistName == song.artistName
                                }), let cover = Self.artworkURL(match.artwork) {
                                    coverURL = cover; break
                                }
                            }
                        }
                    }
                    var batchStart = 0
                    while coverURL == nil, batchStart < firstSongs.count {
                        let batch = Array(
                            firstSongs[batchStart..<min(batchStart + 3, firstSongs.count)])
                        batchStart += batch.count
                        coverURL = await enrichedLibrarySongs(batch)
                            .compactMap(\.coverURL).first
                    }
                }
                var playlist = ProviderPlaylist(
                    id: 0, name: item.name,
                    coverURL: coverURL,
                    trackCount: detailed?.tracks?.count ?? 0, source: .apple,
                    creatorName: nickname)
                playlist.applePlaylistID = item.id.rawValue
                playlist.ownerID = Self.libraryUserID
                playlist.isOwned = true
                playlist.creatorAvatarURL = avatarURL
                return playlist
    }
    #endif

    func libraryPlaylistSongs(id: String) async throws -> (playlist: ProviderPlaylist, songs: [ProviderSong]) {
        guard isLoggedIn else {
            throw BilibiliAppleError.business("Apple Music 未授权，请先在账号管理中授权")
        }
        #if canImport(MusicKit)
        if #available(iOS 16.0, macOS 13.0, *) {
            let response = try await MusicLibraryRequest<Playlist>().response()
            guard let item = response.items.first(where: { $0.id.rawValue == id }) else {
                throw MusicProviderError.missingTrack
            }
            let detailed = try await item.with([.tracks])
            var librarySongs: [Song] = []
            for track in detailed.tracks ?? [] {
                if case .song(let song) = track { librarySongs.append(song) }
            }
            let songs = await enrichedLibrarySongs(librarySongs)
            var playlist = ProviderPlaylist(
                id: 0, name: item.name,
                // Own artwork first, else the first track cover (same
                // fallback as the playlist list, so card and hero agree).
                coverURL: Self.artworkURL(detailed.artwork ?? item.artwork)
                    ?? songs.compactMap(\.coverURL).first,
                trackCount: songs.count, source: .apple, creatorName: nickname)
            playlist.applePlaylistID = id
            playlist.ownerID = Self.libraryUserID
            playlist.isOwned = true
            playlist.creatorAvatarURL = avatarURL
            return (playlist, songs)
        }
        #endif
        throw BilibiliAppleError.business("当前系统版本不支持读取 Apple Music 资料库")
    }

    /// Recently played library songs. MusicKit gives order, not per-play
    /// timestamps, so times step back one second per row (same convention
    /// as Bodian history) instead of inventing real play times.
    func recentSongs(limit: Int = 100) async throws -> [(song: ProviderSong, playedAt: Date)] {
        guard isLoggedIn else {
            throw BilibiliAppleError.business("Apple Music 未授权，请先在账号管理中授权")
        }
        #if canImport(MusicKit)
        if #available(iOS 16.0, macOS 13.0, *) {
            do {
                var request = MusicRecentlyPlayedRequest<Song>()
                request.limit = max(1, min(limit, 100))
                let response = try await request.response()
                let now = Date()
                let songs = await enrichedLibrarySongs(Array(response.items))
                return songs.enumerated().map { index, song in
                    (song, now.addingTimeInterval(-Double(index)))
                }
            } catch {
                // Tokenless sideload: MusicRecentlyPlayedRequest needs a
                // user token. Fall back to this device's own listening
                // history (real plays, newest first) instead of a blank
                // shelf; when the token works again this path is unused.
                let local = await MainActor.run { ListeningHistoryStore.shared.entries }
                var seen = Set<String>()
                let entries: [(song: ProviderSong, playedAt: Date)] = local
                    .sorted { $0.startedAt > $1.startedAt }
                    .filter { seen.insert($0.songKey).inserted }
                    .prefix(max(1, min(limit, 100)))
                    .map { entry in
                        (ProviderSong(id: 0, name: entry.title,
                                      artists: entry.artistNames, album: entry.album,
                                      coverURL: entry.artworkURL.flatMap { URL(string: $0) },
                                      duration: 0, source: .apple,
                                      apple: AppleTrackReference(trackID: "", storefront: "CN"),
                                      fee: 0), entry.startedAt)
                    }
                if !entries.isEmpty { return entries }
                throw homeError("最近播放", error)
            }
        }
        #endif
        throw BilibiliAppleError.business("当前系统版本不支持读取 Apple Music 最近播放")
    }

    // MARK: Home recommendations (MusicKit personal + catalog charts)
    //
    // The home page used to have no Apple shelf at all: no slot was
    // registered and homeDiscovery returned empty, while the toplists
    // module still fired and failed on every refresh — a blank page
    // behind a permanent 「部分推荐刷新失败」 banner (2026-12-31 真机）.
    // Personal recommendations and catalog charts are the real MusicKit
    // equivalents of the other platforms' 推荐歌单 / 热门歌曲 / 排行榜；
    // each is fetched independently so one failure never blanks the rest.

    private static let homeLog = Logger(subsystem: "com.maoyue.app", category: "apple-home")

    enum AuthorizationState { case authorized, notDetermined, denied, restricted, unsupported }

    var authorizationState: AuthorizationState {
        #if canImport(MusicKit)
        if #available(iOS 16.0, macOS 13.0, *) {
            switch MusicAuthorization.currentStatus {
            case .authorized: return .authorized
            case .denied: return .denied
            case .restricted: return .restricted
            case .notDetermined: return .notDetermined
            @unknown default: return .notDetermined
            }
        }
        #endif
        return .unsupported
    }

    /// Home reads need the system grant (catalog included); say which
    /// state blocks them instead of surfacing a raw MusicKit error.
    private func requireAuthorized() throws {
        switch authorizationState {
        case .authorized: return
        case .denied:
            throw BilibiliAppleError.business("Apple Music 授权已被拒绝，请在系统设置中允许后重试")
        case .restricted:
            throw BilibiliAppleError.business("此设备限制了 Apple Music 访问，无法读取推荐")
        case .notDetermined:
            throw BilibiliAppleError.business("Apple Music 未授权，授权后可查看推荐、我的歌单与最近播放")
        case .unsupported:
            throw BilibiliAppleError.business("当前系统版本不支持 Apple Music 授权")
        }
    }

    /// Plain-language failure for the shelf, with the error domain/code
    /// kept in the message and the full type in the diagnostic log.
    private func homeError(_ operation: String, _ error: Error) -> Error {
        if error is CancellationError { return error }
        let nsError = error as NSError
        Self.homeLog.error("Apple home \(operation, privacy: .public) failed: \(String(describing: type(of: error)), privacy: .public) \(nsError.domain, privacy: .public) \(nsError.code) \(error.localizedDescription, privacy: .public)")
        if authorizationState != .authorized {
            return BilibiliAppleError.business("Apple Music 未授权，授权后可查看推荐、我的歌单与最近播放")
        }
        return BilibiliAppleError.business("Apple Music \(operation)暂时加载不出来，请稍后重试")
    }

    #if canImport(MusicKit)
    /// Catalog playlist card. Some catalog playlists arrive with no
    /// artwork of their own and the shelf card went grey while the
    /// detail page (which backfills from its songs) showed a cover;
    /// load the tracks and fall back to the first track cover found.
    @available(iOS 16.0, macOS 13.0, *)
    private static func catalogPlaylist(_ item: Playlist) async -> ProviderPlaylist {
        var coverURL = artworkURL(item.artwork)
        if coverURL == nil, let detailed = try? await item.with([.tracks]) {
            coverURL = artworkURL(detailed.artwork)
            if coverURL == nil {
                for track in detailed.tracks ?? [] {
                    if case .song(let song) = track,
                       let cover = artworkURL(song.artwork) {
                        coverURL = cover
                        break
                    }
                }
            }
        }
        var playlist = ProviderPlaylist(
            id: 0, name: item.name,
            coverURL: coverURL,
            trackCount: 0, source: .apple)
        playlist.applePlaylistID = item.id.rawValue
        playlist.isOwned = false
        return playlist
    }
    #endif

    /// 为你推荐歌单：MusicKit 个性化推荐里的歌单组（去重、保序）。
    func personalRecommendationPlaylists(limit: Int = 30) async throws -> [ProviderPlaylist] {
        try requireAuthorized()
        #if canImport(MusicKit)
        if #available(iOS 16.0, macOS 13.0, *) {
            do {
                var request = MusicPersonalRecommendationsRequest()
                request.limit = max(1, min(limit, 30))
                let response = try await request.response()
                var seen = Set<String>()
                var playlists: [ProviderPlaylist] = []
                for recommendation in response.recommendations {
                    for item in recommendation.items {
                        switch item {
                        case .playlist(let playlist):
                            guard seen.insert(playlist.id.rawValue).inserted else { continue }
                            playlists.append(await Self.catalogPlaylist(playlist))
                        case .album(let album):
                            // Recommendation groups often hold albums;
                            // dropping them left the shelf empty on tap.
                            guard seen.insert("album:" + album.id.rawValue).inserted else { continue }
                            var card = ProviderPlaylist(id: 0, name: album.title,
                                coverURL: Self.artworkURL(album.artwork), trackCount: 0,
                                source: .apple, creatorName: album.artistName)
                            card.applePlaylistID = "rss-album:CN:\(album.id.rawValue)"
                            playlists.append(card)
                        default: continue
                        }
                    }
                }
                return Array(playlists.prefix(max(1, limit)))
            } catch {
                // No developer/user token (sideload signing without the
                // MusicKit App Service): public chart albums keep the
                // shelf filled with real Apple data.
                if let fallback = try? await publicChartPlaylists(limit: limit), !fallback.isEmpty {
                    return fallback
                }
                throw homeError("推荐歌单", error)
            }
        }
        #endif
        throw BilibiliAppleError.business("当前系统版本不支持 Apple Music 推荐")
    }

    /// 热门歌曲：当前 storefront 的目录歌曲榜（most-played）。
    func catalogChartSongs(limit: Int = 30) async throws -> [ProviderSong] {
        try requireAuthorized()
        #if canImport(MusicKit)
        if #available(iOS 16.0, macOS 13.0, *) {
            do {
                var request = MusicCatalogChartsRequest(kinds: [.mostPlayed], types: [Song.self])
                request.limit = max(1, min(limit, 100))
                let response = try await request.response()
                guard let chart = response.songCharts.first else { return [] }
                return await enrichedLibrarySongs(Array(chart.items.prefix(max(1, limit))))
            } catch {
                if let fallback = try? await publicChartSongs(limit: limit), !fallback.isEmpty {
                    return fallback
                }
                throw homeError("热门歌曲", error)
            }
        }
        #endif
        throw BilibiliAppleError.business("当前系统版本不支持 Apple Music 榜单")
    }

    /// 排行榜歌单：当前 storefront 的目录歌单榜，作排行榜与推荐兜底。
    func catalogChartPlaylists(limit: Int = 30) async throws -> [ProviderPlaylist] {
        try requireAuthorized()
        #if canImport(MusicKit)
        if #available(iOS 16.0, macOS 13.0, *) {
            do {
                var request = MusicCatalogChartsRequest(kinds: [.mostPlayed], types: [Playlist.self])
                request.limit = max(1, min(limit, 100))
                let response = try await request.response()
                guard let chart = response.playlistCharts.first, !chart.items.isEmpty else {
                    return try await publicChartPlaylists(limit: limit)
                }
                // Cards are async now (missing artwork backfills from the
                // first track); build them 4 at a time, order preserved.
                let items = Array(chart.items.prefix(max(1, limit)))
                var slots: [ProviderPlaylist?] = Array(repeating: nil, count: items.count)
                var chunkStart = 0
                while chunkStart < items.count {
                    let chunk = Array(items[chunkStart..<min(chunkStart + 4, items.count)])
                    let base = chunkStart
                    chunkStart += chunk.count
                    await withTaskGroup(of: (Int, ProviderPlaylist).self) { group in
                        for (offset, item) in chunk.enumerated() {
                            group.addTask {
                                (base + offset, await Self.catalogPlaylist(item))
                            }
                        }
                        for await (position, card) in group { slots[position] = card }
                    }
                }
                return slots.compactMap { $0 }
            } catch {
                if let fallback = try? await publicChartPlaylists(limit: limit), !fallback.isEmpty {
                    return fallback
                }
                throw homeError("排行榜", error)
            }
        }
        #endif
        throw BilibiliAppleError.business("当前系统版本不支持 Apple Music 榜单")
    }


    // MARK: Public chart fallback (no MusicKit token)
    //
    // Learned from open MusicKit clients (MusadoraKit/Euphonic use
    // MusicCatalogChartsRequest + personal recommendations, which need
    // the automatic developer token) and Apple's public RSS feeds:
    // when the token cannot be issued — sideload re-signing under an
    // App ID without the MusicKit App Service — the same most-played
    // charts are published token-free at rss.marketingtools.apple.com.
    // Real Apple chart data, labelled as chart content, never faked
    // personalization. Token recovery automatically restores the
    // personalized shelves because these only run on failure.

    private func publicFeed(kind: String, limit: Int) async throws -> (storefront: String, results: [[String: Any]]) {
        var lastError: Error?
        for storefront in ["cn", "tw", "hk", "us"] {
            let url = "https://rss.marketingtools.apple.com/api/v2/\(storefront)/music/most-played/\(max(1, min(limit, 100)))/\(kind).json"
            do {
                guard let endpoint = URL(string: url) else { continue }
                var request = URLRequest(url: endpoint)
                request.timeoutInterval = 15
                request.setValue(baDesktopUA, forHTTPHeaderField: "User-Agent")
                let (data, response) = try await session.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let feed = object["feed"] as? [String: Any],
                      let results = feed["results"] as? [[String: Any]], !results.isEmpty
                else { continue }
                return (storefront.uppercased(), results)
            } catch { lastError = error }
        }
        if let lastError { throw lastError }
        return ("CN", [])
    }

    func publicChartSongs(limit: Int = 30) async throws -> [ProviderSong] {
        let (storefront, results) = try await publicFeed(kind: "songs", limit: limit)
        return results.compactMap { row in
            let trackID = baString(row["id"])
            let name = baClean(row["name"])
            guard !trackID.isEmpty, !name.isEmpty else { return nil }
            return ProviderSong(
                id: Int(trackID) ?? 0, name: name, artists: baClean(row["artistName"]),
                album: "", coverURL: Self.artwork(row["artworkUrl100"]),
                duration: 0, source: .apple,
                apple: AppleTrackReference(trackID: trackID, storefront: storefront),
                fee: 0)
        }
    }

    /// Chart albums as shelf cards (the public feed has no playlists);
    /// creator line carries the artist so the card never pretends to be
    /// a personal playlist. Opens via the rss-album: route above.
    func publicChartPlaylists(limit: Int = 30) async throws -> [ProviderPlaylist] {
        let (storefront, results) = try await publicFeed(kind: "albums", limit: limit)
        return results.compactMap { row in
            let albumID = baString(row["id"])
            let name = baClean(row["name"])
            guard !albumID.isEmpty, !name.isEmpty else { return nil }
            var playlist = ProviderPlaylist(
                id: 0, name: name, coverURL: Self.artwork(row["artworkUrl100"]),
                trackCount: 0, source: .apple, creatorName: baClean(row["artistName"]))
            playlist.applePlaylistID = "rss-album:\(storefront):\(albumID)"
            return playlist
        }
    }

    /// 目录歌单详情（个性化推荐 / 榜单歌单不在资料库里，走目录请求）。
    func catalogPlaylistSongs(id: String) async throws -> (playlist: ProviderPlaylist, songs: [ProviderSong]) {
        // Public-feed fallback cards carry their own routing prefixes so
        // they open without a MusicKit token.
        if id.hasPrefix("rss-album:") {
            let albumID = String(id.dropFirst("rss-album:".count))
            let response = try await albumSongs(id: albumID)
            var playlist = ProviderPlaylist(id: 0, name: response.album.name,
                                            coverURL: response.album.coverURL,
                                            trackCount: response.songs.count, source: .apple)
            playlist.applePlaylistID = id
            return (playlist, response.songs)
        }
        if id.hasPrefix("rss-chart:") {
            let songs = try await publicChartSongs(limit: 100)
            var playlist = ProviderPlaylist(id: 0, name: "Apple Music 热门歌曲",
                                            coverURL: songs.first?.coverURL,
                                            trackCount: songs.count, source: .apple)
            playlist.applePlaylistID = id
            return (playlist, songs)
        }
        try requireAuthorized()
        #if canImport(MusicKit)
        if #available(iOS 16.0, macOS 13.0, *) {
            do {
                var request = MusicCatalogResourceRequest<Playlist>(matching: \.id, equalTo: MusicItemID(id))
                request.properties = [.tracks]
                let response = try await request.response()
                guard let item = response.items.first else {
                    throw MusicProviderError.missingTrack
                }
                let detailed = try await item.with([.tracks])
                var librarySongs: [Song] = []
                for track in detailed.tracks ?? [] {
                    if case .song(let song) = track { librarySongs.append(song) }
                }
                let songs = await enrichedLibrarySongs(librarySongs)
                var playlist = await Self.catalogPlaylist(item)
                if playlist.coverURL == nil {
                    playlist.coverURL = Self.artworkURL(detailed.artwork)
                        ?? songs.compactMap(\.coverURL).first
                }
                return (playlist, songs)
            } catch let error as MusicProviderError {
                throw error
            } catch {
                // Tokenless sideload: catalog playlist cannot load via
                // MusicKit. Real public chart songs keep the page filled
                // instead of an empty/error detail.
                if let songs = try? await publicChartSongs(limit: 100), !songs.isEmpty {
                    var playlist = ProviderPlaylist(id: 0, name: "Apple Music 热门歌曲",
                        coverURL: songs.first?.coverURL, trackCount: songs.count, source: .apple)
                    playlist.applePlaylistID = id
                    return (playlist, songs)
                }
                throw homeError("歌单", error)
            }
        }
        #endif
        throw BilibiliAppleError.business("当前系统版本不支持 Apple Music 歌单")
    }

    /// Apple guest playback is FairPlay-locked and previewUrl is only a
    /// 30-second trial; returning no-stream lets the race match the same
    /// recording elsewhere instead of faking a full play.
    func playback() throws -> (url: String, quality: ProviderAudioQuality, bitrate: Int?) {
        throw BilibiliAppleError.noStream("Apple Music 游客没有完整播放权限，已按同名同歌手同时长匹配其他平台")
    }
}
