import Foundation

// Kuwo (酷我音乐) and Migu (咪咕音乐) catalog access.
// Endpoint shapes learned from the public Coda plugin index descriptions
// (kuwo 1.20.6 / migu 0.9.7, GJY1026/coda-plugins); implementation here is
// independent. Search, album/artist/playlist detail, lyrics and playback
// use the platforms' public guest endpoints, and anything the guest tier
// cannot play surfaces as no-stream so the source race can fall through
// to other platforms. Nothing is faked.
//
// Account side: Kuwo logs in by App QR scan (official i.kuwo.cn/qrlogin,
// mechanism learned from rhine-kuwo-plugin, independent implementation)
// yielding uid/sid, which also reads 我的歌单 / 我喜欢 via the cloud-sync
// pl.svc endpoints; Migu logs in by App QR scan (passport.migu.cn qrcWeb,
// mechanism learned from MiguWave, independent implementation) yielding a
// pacmtoken. Web-cookie import stays as a fallback on both. Migu account
// playlists / 关注 / 会员 still have no verified endpoint and are not
// registered; nothing is invented for them.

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
    case invalidResponse, noStream(String), authRequired(String)
    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "平台返回了无法识别的数据，请稍后重试"
        case .noStream(let message): return message
        case .authRequired(let message): return message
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
    private static let credentialKey = "kuwo.session.v1"
    private let session: URLSession
    private let lock = NSLock()
    private var storedCredentials: [String: String] = [:]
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

    // MARK: Account (web cookie import; account playlists 待真机抓包）

    var credentials: [String: String] { lock.withLock { storedCredentials } }
    var userID: String { credentials["userid"] ?? "" }
    var nickname: String { credentials["nickname"] ?? "" }
    var avatarURL: String? { credentials["avatar"].flatMap { $0.isEmpty ? nil : $0 } }
    var isLoggedIn: Bool { Self.validSession(credentials) }

    /// A usable Kuwo web session carries a numeric userid plus at least one
    /// session cookie (websid / kw_token). Anything else is rejected at
    /// import instead of being stored as a pretend login.
    static func validSession(_ value: [String: String]) -> Bool {
        let uid = value["userid"] ?? ""
        guard !uid.isEmpty, uid.allSatisfy(\.isNumber) else { return false }
        return ProviderCookieImport.validValue(value["websid"])
            || ProviderCookieImport.validValue(value["kw_token"])
            || ProviderCookieImport.validValue(value["sid"])
    }

    /// Parses a pasted kuwo.cn Cookie header into a credential record.
    static func parseImport(_ text: String) throws -> [String: String] {
        let cookies = ProviderCookieImport.parse(text)
        var record: [String: String] = [:]
        for name in ["userid", "websid", "kw_token", "sid", "Hm_lvt_26863f11915b455db9c39f3f8c8d7c87"] {
            if let value = cookies[name] { record[name] = value }
        }
        if record["userid"] == nil, let uid = cookies["uid"] { record["userid"] = uid }
        guard validSession(record) else {
            throw KuwoMiguError.authRequired("没有识别到酷我登录 Cookie，请粘贴 kuwo.cn 登录后的完整 Cookie（需含 userid 与 websid/kw_token）")
        }
        return record
    }

    func restore(_ value: [String: String]) throws {
        guard Self.validSession(value) else {
            throw KuwoMiguError.authRequired("酷我登录 Cookie 无效，请重新导入")
        }
        guard ProviderCredentialDefaults.shared.set(value, forKey: Self.credentialKey) else {
            throw MusicProviderError.storage(ProviderCredentialDefaults.shared.lastError ?? -1)
        }
        lock.withLock { storedCredentials = value }
    }

    func logout() throws {
        ProviderCredentialDefaults.shared.removeObject(forKey: Self.credentialKey)
        if let error = ProviderCredentialDefaults.shared.lastError {
            throw MusicProviderError.storage(error)
        }
        lock.withLock { storedCredentials = [:] }
    }

    static func validity(credentials: [String: String]) -> MusicAccountValidity {
        validSession(credentials) ? .unknown : .invalid
    }

    struct AccountStatus {
        var validity: MusicAccountValidity
        var nickname: String?
        var avatar: String?
        var membership: MusicMembership
    }

    /// Real login check with the saved uid/sid: the cloud-sync
    /// playlist endpoint answers USER_INVALID for a dead sid and the
    /// account's own lists for a live one, so a QR login reads 有效
    /// instead of the old structural 暂无法验证. Nickname/avatar/VIP
    /// flags are harvested from whichever payload carries them
    /// (playlist sync, then the vip endpoint); absent VIP flags stay
    /// unknown rather than being guessed.
    func accountStatus(credentials account: [String: String]) async -> AccountStatus {
        guard Self.validSession(account) else {
            return AccountStatus(validity: .invalid, nickname: nil, avatar: nil, membership: .unknown)
        }
        var nickname = account["nickname"].flatMap { $0.isEmpty || $0 == "酷我用户" ? nil : $0 }
        var avatar = account["avatar"].flatMap { $0.isEmpty ? nil : $0 }
        var membership = MusicMembership.unknown
        if ProviderCookieImport.validValue(account["sid"]) {
            do {
                let json = try await plJSON(
                    nativeQuery(op: "pl3_getuserlists", extra: ["recommend": "1"], account: account),
                    account: account)
                let harvested = Self.harvestProfile(json)
                nickname = harvested.nickname ?? nickname
                avatar = harvested.avatar ?? avatar
                membership = MusicMembership.kuwo(json)
                if membership == .unknown {
                    membership = await vipMembership(account: account)
                }
                return AccountStatus(validity: .valid, nickname: nickname,
                                     avatar: avatar, membership: membership)
            } catch KuwoMiguError.authRequired {
                return AccountStatus(validity: .invalid, nickname: nickname,
                                     avatar: avatar, membership: .unknown)
            } catch {
                return AccountStatus(validity: .unknown, nickname: nickname,
                                     avatar: avatar, membership: .unknown)
            }
        }
        // Web-cookie-only session: no sid to prove against the sync
        // endpoint; keep structural unknown, still try VIP flags.
        membership = await vipMembership(account: account)
        return AccountStatus(validity: .unknown, nickname: nickname,
                             avatar: avatar, membership: membership)
    }

    private func vipMembership(account: [String: String]) async -> MusicMembership {
        guard let url = kmURL("https://vip1.kuwo.cn/vip/v2/user/vip", [
            "uid": account["userid"] ?? "", "sid": account["sid"] ?? "",
        ]) else { return .unknown }
        var request = kmRequest(url, userAgent: Self.qrUA, referer: "https://www.kuwo.cn/")
        authHeaders(&request, account: account)
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? kmJSON(data) else { return .unknown }
        return MusicMembership.kuwo(json)
    }

    private static func harvestProfile(_ value: Any) -> (nickname: String?, avatar: String?) {
        var nickname: String?
        var avatar: String?
        func walk(_ item: Any, depth: Int) {
            guard depth < 4 else { return }
            if let dict = item as? [String: Any] {
                for (key, child) in dict {
                    let k = key.lowercased()
                    if nickname == nil, ["nickname","nick_name","uname","username","name"].contains(k) {
                        let text = kmClean(child)
                        // Playlist titles also use name/title; only
                        // accept beside a user-ish sibling marker.
                        if ["nickname","nick_name","uname","username"].contains(k), !text.isEmpty {
                            nickname = text
                        }
                    }
                    if avatar == nil, ["avatar","pic","headpic","head_pic","userpic","icon"].contains(k) {
                        let text = kmString(child)
                        if text.hasPrefix("http") { avatar = text }
                    }
                    walk(child, depth: depth + 1)
                }
            } else if let list = item as? [Any] {
                for child in list.prefix(3) { walk(child, depth: depth + 1) }
            }
        }
        walk(value, depth: 0)
        return (nickname, avatar)
    }

    private func authHeaders(_ request: inout URLRequest) {
        authHeaders(&request, account: credentials)
    }

    private func authHeaders(_ request: inout URLRequest, account: [String: String]) {
        guard Self.validSession(account) else { return }
        let cookie = ["userid", "websid", "kw_token", "sid", "loginSid"].compactMap { name in
            let value = name == "loginSid" ? account["sid"] : account[name]
            return value.map { "\(name)=\($0)" }
        }.joined(separator: "; ")

        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        // The web client mirrors kw_token into a csrf header.
        if let token = account["kw_token"] { request.setValue(token, forHTTPHeaderField: "csrf") }
    }

    // MARK: QR login (i.kuwo.cn/qrlogin) + account playlists

    enum QRState {
        case waiting, scanned, expired
        case confirmed([String: String])
    }

    private static let qrUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    /// Step 1: poll token plus the QR image bytes to render.
    func qrCode() async throws -> (image: Data, token: String) {
        guard let url = kmURL("https://i.kuwo.cn/qrlogin/token", [
            "devId": "0", "devName": "PC", "src": "mbox", "from": "pc",
            "devType": "PC", "devResolution": "1024*768",
        ]) else { throw KuwoMiguError.invalidResponse }
        let request = kmRequest(url, userAgent: Self.qrUA, referer: "https://h5app.kuwo.cn/")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try kmJSON(data) as? [String: Any],
              Int(kmString(json["ret"])) == 0 else {
            throw KuwoMiguError.authRequired("酷我扫码初始化失败，请稍后重试或改用 Cookie 登录")
        }
        let token = kmString(json["token"])
        guard !token.isEmpty,
              let imageURL = URL(string: "https://i.kuwo.cn/qrlogin/qrcode/unionPC/"
                                 + (token.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? token))
        else { throw KuwoMiguError.invalidResponse }
        let imageRequest = kmRequest(imageURL, userAgent: Self.qrUA, referer: "https://h5app.kuwo.cn/")
        let (image, imageResponse) = try await session.data(for: imageRequest)
        guard (imageResponse as? HTTPURLResponse)?.statusCode == 200, image.count > 100 else {
            throw KuwoMiguError.authRequired("酷我二维码图片获取失败，请刷新重试")
        }
        return (image, token)
    }

    /// Step 2: ret 1001 waiting / 1002 scanned / 0 confirmed (uid+sid) /
    /// 1003, 1004, -1 expired.
    func pollQRCode(token: String) async throws -> QRState {
        guard let url = URL(string: "https://i.kuwo.cn/qrlogin/check/"
                            + (token.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? token))
        else { throw KuwoMiguError.invalidResponse }
        let request = kmRequest(url, userAgent: Self.qrUA, referer: "https://h5app.kuwo.cn/")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? kmJSON(data) as? [String: Any] else { return .waiting }
        let ret = Int(kmString(json["ret"])) ?? 1001
        switch ret {
        case 1002: return .scanned
        case 1003, 1004, -1: return .expired
        case 0:
            let payload = json["data"] as? [String: Any] ?? json
            let uid = kmString(payload["uid"] ?? payload["userid"])
            let sid = kmString(payload["sid"])
            guard !uid.isEmpty, uid != "0", !sid.isEmpty else { return .waiting }
            let info = json["userInfo"] as? [String: Any] ?? [:]
            var credentials = ["userid": uid, "sid": sid]
            let nickname = kmClean(info["nickName"] ?? info["name"] ?? payload["nickname"] ?? payload["uname"])
            credentials["nickname"] = nickname.isEmpty ? "酷我用户" : nickname
            let avatar = kmString(info["pic"] ?? info["avatar"] ?? payload["pic"])
            if !avatar.isEmpty { credentials["avatar"] = avatar }
            return .confirmed(credentials)
        default: return .waiting
        }
    }

    private func nativeQuery(op: String, extra: [String: String],
                             account: [String: String]? = nil) -> [String: String] {
        let account = account ?? credentials
        var query = [
            "op": op, "uid": account["userid"] ?? "", "sid": account["sid"] ?? "", "encode": "utf-8",
            "plat": "ar", "devid": "0", "user": "0", "imei": "0",
            "prod": "kwplayer_ar_12.2.2.0", "source": "kwplayer_ar_12.2.2.0_newpcguanwangmobile.apk",
            "corp": "kuwo", "locationid": "1", "approval": "false", "city": "", "province": "",
            "ttime": String(Int(Date().timeIntervalSince1970 * 1000)), "devicetype": "android",
            "allpay": "0", "notrace": "1", "oaid": "", "vipMode": "0",
        ]
        for (key, value) in extra { query[key] = value }
        return query
    }

    private func plJSON(_ query: [String: String],
                        account: [String: String]? = nil) async throws -> [String: Any] {
        let account = account ?? credentials
        let uid = account["userid"] ?? ""
        guard let url = kmURL("https://nplserver.kuwo.cn/pl.svc", query)
        else { throw KuwoMiguError.invalidResponse }
        var request = kmRequest(url, userAgent: Self.qrUA, referer: "https://www.kuwo.cn/")
        let sid = account["sid"] ?? ""
        request.setValue("uid=\(uid); sid=\(sid); appuid=0; apiversion=52", forHTTPHeaderField: "Cookie")
        request.setValue("user=0,ct=11,cv=12220,chid=newpcguanwangmobile,tmeAppID=kwplayer,loginUid=\(uid),loginSid=\(sid),appUid=0,rom=android",
                         forHTTPHeaderField: "Cookies")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try kmJSON(data) as? [String: Any] else { throw KuwoMiguError.invalidResponse }
        if kmString(json["errcode"]) == "1000" || kmString(json["reason"]) == "USER_INVALID" {
            throw KuwoMiguError.authRequired("酷我登录已失效，请重新扫码登录")
        }
        return json
    }

    /// Raw account playlist rows (GENERAL + MYFAVORITE), cloud-sync first,
    /// web getlistbyuid as fallback. Requires a QR sid session.
    private func accountPlaylistRows() async throws -> [[String: Any]] {
        guard ProviderCookieImport.validValue(credentials["sid"]) else {
            throw KuwoMiguError.authRequired("请先使用酷我 App 扫码登录")
        }
        if let json = try? await plJSON(nativeQuery(op: "pl3_getuserlists", extra: ["recommend": "1"])),
           let plist = json["plist"] as? [[String: Any]] {
            let rows = plist.filter {
                let kind = kmString($0["type"])
                return (kind == "GENERAL" || kind == "MYFAVORITE")
                    && kmString($0["hidden"]) != "1"
                    && !kmString($0["id"] ?? $0["pid"]).isEmpty
                    && kmString($0["id"] ?? $0["pid"]) != "0"
            }
            if !rows.isEmpty { return rows }
        }
        let json = try await plJSON([
            "op": "getlistbyuid", "bigid": "1", "uid": userID, "encode": "utf8",
            "pn": "0", "rn": "1000", "loginUid": userID,
            "loginSid": credentials["sid"] ?? "", "plat": "ar", "prod": "kwplayer_ar", "newver": "3",
        ])
        guard let plist = json["plist"] as? [[String: Any]] else {
            throw KuwoMiguError.authRequired("酷我歌单列表获取失败，请稍后重试")
        }
        return plist
    }

    /// 我的歌单 plus 我喜欢 (MYFAVORITE, flagged isLikedList).
    func userPlaylists() async throws -> [ProviderPlaylist] {
        let rows = try await accountPlaylistRows()
        return rows.compactMap { row in
            let id = kmString(row["id"] ?? row["pid"])
            guard let numericID = Int(id) else { return nil }
            let isFavorite = kmString(row["type"]) == "MYFAVORITE"
            var playlist = ProviderPlaylist(
                id: numericID,
                name: isFavorite ? "我喜欢" : kmClean(row["title"] ?? row["name"] ?? row["listname"]),
                coverURL: kmHTTPS(kmString(row["pic"] ?? row["picurl"] ?? row["img"])),
                trackCount: Int(kmString(row["songnum"] ?? row["total"] ?? row["musicnum"])) ?? 0,
                source: .kuwo,
                creatorName: kmClean(row["uname"] ?? row["username"]))
            if playlist.name.isEmpty { playlist.name = "酷我歌单" }
            playlist.kuwoPlaylistID = id
            playlist.ownerID = userID
            playlist.isOwned = true
            playlist.isLikedList = isFavorite
            return playlist
        }
    }

    /// Songs of an account playlist via pl3_getlist; nil when the native
    /// endpoint declines so callers can fall back to the web detail.
    func accountPlaylistSongs(id: String) async throws -> [ProviderSong]? {
        guard ProviderCookieImport.validValue(credentials["sid"]) else { return nil }
        let json = try await plJSON(nativeQuery(op: "pl3_getlist", extra: ["pid": id, "sig": "0"]))
        if let errcode = json["errcode"], Int(kmString(errcode)) != 0 { return nil }
        let data = json["data"] as? [String: Any] ?? json
        let info = data["info"] as? [String: Any] ?? data
        let rows = info["musiclist"] as? [[String: Any]]
            ?? data["musiclist"] as? [[String: Any]]
            ?? json["musiclist"] as? [[String: Any]] ?? []
        return rows.compactMap(Self.song)
    }

    private func webJSON(_ path: String, _ query: [String: String], referer: String) async throws -> [String: Any] {
        guard let url = kmURL("https://www.kuwo.cn" + path, query) else { throw KuwoMiguError.invalidResponse }
        var request = kmRequest(url, userAgent: kmMobileUA, referer: referer)
        authHeaders(&request)
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try kmJSON(data) as? [String: Any] else { throw KuwoMiguError.invalidResponse }
        return json
    }

    /// Home recommended playlists; guest-readable, personalised by cookie
    /// when signed in. Response nesting varies, so list rows are read from
    /// whichever of the known containers the platform actually sent.
    func recommendedPlaylists(limit: Int = 30) async throws -> [ProviderPlaylist] {
        let json = try await webJSON("/api/www/rcm/index/playlist", [
            "pn": "1", "rn": String(max(1, min(limit, 50))), "httpsStatus": "1",
        ], referer: "https://www.kuwo.cn/")
        let data = json["data"]
        let rows: [[String: Any]]
        if let list = data as? [[String: Any]] { rows = list }
        else if let dict = data as? [String: Any] {
            rows = dict["list"] as? [[String: Any]]
                ?? dict["playList"] as? [[String: Any]]
                ?? dict["data"] as? [[String: Any]] ?? []
        } else { rows = [] }
        return rows.compactMap { row in
            let id = kmString(row["id"] ?? row["pid"])
            let name = kmClean(row["name"] ?? row["title"])
            guard !id.isEmpty, !name.isEmpty else { return nil }
            var playlist = ProviderPlaylist(
                id: Int(id) ?? 0, name: name,
                coverURL: kmHTTPS([row["img700"], row["img"], row["pic"]].map(kmString).first { !$0.isEmpty } ?? ""),
                trackCount: Int(kmString(row["total"] ?? row["songnum"])) ?? 0, source: .kuwo)
            playlist.kuwoPlaylistID = id
            return playlist
        }
    }

    /// Song comments from the public comment service (digest 15 = song).
    func comments(rid: String, offset: Int, limit: Int)
        async throws -> (comments: [ProviderSongComment], total: Int) {
        guard let url = kmURL("https://comment.kuwo.cn/com.s", [
            "f": "web", "type": "get_rec_comment", "digest": "15", "sid": rid,
            "start": String(max(0, offset)), "rows": String(max(1, min(limit, 50))),
            "uid": userID.isEmpty ? "0" : userID, "prod": "newWeb",
            "httpsStatus": "1", "format": "json", "encoding": "utf8",
        ]) else { throw KuwoMiguError.invalidResponse }
        var request = kmRequest(url, userAgent: kmMobileUA,
                                referer: "https://www.kuwo.cn/play_detail/" + rid)
        authHeaders(&request)
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw KuwoMiguError.invalidResponse
        }
        let json = try kmJSON(data)
        let dict = json as? [String: Any] ?? [:]
        let rows = dict["rows"] as? [[String: Any]]
            ?? (dict["data"] as? [String: Any])?["rows"] as? [[String: Any]]
            ?? (json as? [[String: Any]]) ?? []
        let total = Int(kmString(dict["total"] ?? (dict["data"] as? [String: Any])?["total"])) ?? rows.count
        let comments = rows.compactMap { row -> ProviderSongComment? in
            let content = kmClean(row["msg"] ?? row["content"] ?? row["comment"])
            guard !content.isEmpty else { return nil }
            return ProviderSongComment(
                id: Int(kmString(row["id"] ?? row["comment_id"])) ?? 0,
                content: content,
                nickname: kmClean(row["u_name"] ?? row["nickname"] ?? row["user_name"]),
                avatarURL: kmHTTPS(kmString(row["u_pic"] ?? row["avatar"])),
                time: Self.commentDate(row["time"] ?? row["create_time"]),
                likedCount: Int(kmString(row["like_num"] ?? row["likeCount"])) ?? 0)
        }
        return (comments, total)
    }

    private static func commentDate(_ value: Any?) -> Date {
        let text = kmString(value)
        if let epoch = Double(text), epoch > 0 {
            return Date(timeIntervalSince1970: epoch > 10_000_000_000 ? epoch / 1000 : epoch)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return Date(timeIntervalSince1970: 0)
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
            var playbackRequest = kmRequest(url, userAgent: kmMobileUA)
            authHeaders(&playbackRequest)
            guard let (data, response) = try? await session.data(for: playbackRequest),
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
    private static let credentialKey = "migu.session.v1"
    private let session: URLSession
    private let redirectSession: URLSession
    private let lock = NSLock()
    private var storedCredentials: [String: String] = [:]
    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
        redirectSession = URLSession(configuration: configuration, delegate: MiguRedirectCapture(), delegateQueue: nil)
        if let saved = ProviderCredentialDefaults.shared.dictionary(forKey: Self.credentialKey) as? [String: String],
           Self.validSession(saved) {
            storedCredentials = saved
        }
    }

    // MARK: Account (pacmtoken cookie import; account playlists 待真机抓包）

    var credentials: [String: String] { lock.withLock { storedCredentials } }
    var userID: String { credentials["userid"] ?? "" }
    var nickname: String { credentials["nickname"] ?? "" }
    var avatarURL: String? { credentials["avatar"].flatMap { $0.isEmpty ? nil : $0 } }
    var isLoggedIn: Bool { Self.validSession(credentials) }

    static func validSession(_ value: [String: String]) -> Bool {
        ProviderCookieImport.validValue(value["pacmtoken"])
            && !(value["userid"] ?? "").isEmpty
    }

    /// Parses a pasted music.migu.cn Cookie header (or a bare pacmtoken
    /// value). When the cookie carries no userid, the account id is a
    /// local placeholder derived from the token — labelled as such in the
    /// record, never presented as the real Migu uid （待真机抓包确认）.
    static func parseImport(_ text: String) throws -> [String: String] {
        var cookies = ProviderCookieImport.parse(text)
        if cookies["pacmtoken"] == nil {
            let bare = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if ProviderCookieImport.validValue(bare), !bare.contains("=") {
                cookies["pacmtoken"] = bare
            }
        }
        guard let token = cookies["pacmtoken"], ProviderCookieImport.validValue(token) else {
            throw KuwoMiguError.authRequired("没有识别到咪咕 pacmtoken，请粘贴 music.migu.cn 登录后的 Cookie（需含 pacmtoken）")
        }
        var record = ["pacmtoken": token]
        if let uid = cookies["userid"] ?? cookies["uid"], !uid.isEmpty {
            record["userid"] = uid
        } else {
            record["userid"] = "pacm-" + String(Data(token.utf8).md5Hex().prefix(12))
            record["useridIsPlaceholder"] = "1"
        }
        guard validSession(record) else {
            throw KuwoMiguError.authRequired("咪咕 pacmtoken 无效，请重新导入")
        }
        return record
    }

    func restore(_ value: [String: String]) throws {
        guard Self.validSession(value) else {
            throw KuwoMiguError.authRequired("咪咕 pacmtoken 无效，请重新导入")
        }
        guard ProviderCredentialDefaults.shared.set(value, forKey: Self.credentialKey) else {
            throw MusicProviderError.storage(ProviderCredentialDefaults.shared.lastError ?? -1)
        }
        lock.withLock { storedCredentials = value }
    }

    func logout() throws {
        ProviderCredentialDefaults.shared.removeObject(forKey: Self.credentialKey)
        if let error = ProviderCredentialDefaults.shared.lastError {
            throw MusicProviderError.storage(error)
        }
        lock.withLock { storedCredentials = [:] }
    }

    /// No verified Migu profile endpoint yet （待真机抓包）: structural
    /// validation only, well-formed reads unknown rather than 有效.
    static func validity(credentials: [String: String]) -> MusicAccountValidity {
        validSession(credentials) ? .unknown : .invalid
    }

    // MARK: QR login (passport.migu.cn qrcWeb -> pacmtoken)

    enum QRState {
        case waiting, scanned, expired
        case confirmed([String: String])
    }

    /// One QR attempt keeps its own cookie jar: passport sets session
    /// cookies on create that poll/exchange must present back.
    private var qrSession: URLSession?
    private static let loginPage = "https://passport.migu.cn/login?sourceid=204040&apptype=2&forceAuthn=true&isPassive=false&display=wap&relayState=&logintype=3"

    private func passportRequest(_ url: URL, accept: String) -> URLRequest {
        var request = kmRequest(url, userAgent: Self.webUA, referer: Self.loginPage)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        return request
    }

    /// Step 1: warm the login page (session cookies), then create the QR.
    /// Returns the QR image bytes plus the poll session id.
    func qrCode() async throws -> (image: Data, sessionID: String) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = HTTPCookieStorage()
        configuration.httpShouldSetCookies = true
        configuration.urlCache = nil
        let qr = URLSession(configuration: configuration)
        qrSession = qr
        if let page = URL(string: Self.loginPage) {
            _ = try? await qr.data(for: passportRequest(page, accept: "text/html,application/xhtml+xml"))
        }
        guard let url = URL(string: "https://passport.migu.cn/api/qrcWeb/qrcLogin?sourceid=204040")
        else { throw KuwoMiguError.invalidResponse }
        let (data, response) = try await qr.data(for: passportRequest(url, accept: "application/json, text/plain, */*"))
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try kmJSON(data) as? [String: Any],
              Int(kmString(json["status"])) == 2000,
              let result = json["result"] as? [String: Any] else {
            let message = ((try? kmJSON(data)) as? [String: Any]).map { kmClean($0["message"]) } ?? ""
            throw KuwoMiguError.authRequired(message.isEmpty ? "咪咕没有返回二维码，请刷新重试或改用 pacmtoken 导入" : message)
        }
        let sessionID = kmString(result["qrc_sessionid"])
        let imageText = kmString(result["qrcUrl"])
        guard !sessionID.isEmpty else { throw KuwoMiguError.invalidResponse }
        let image: Data
        if imageText.hasPrefix("data:"), let comma = imageText.firstIndex(of: ","),
           let decoded = Data(base64Encoded: String(imageText[imageText.index(after: comma)...])) {
            image = decoded
        } else if let imageURL = kmHTTPS(imageText) {
            let (bytes, imageResponse) = try await qr.data(for: passportRequest(imageURL, accept: "image/*"))
            guard (imageResponse as? HTTPURLResponse)?.statusCode == 200, bytes.count > 100
            else { throw KuwoMiguError.authRequired("咪咕二维码图片获取失败，请刷新重试") }
            image = bytes
        } else {
            throw KuwoMiguError.invalidResponse
        }
        return (image, sessionID)
    }

    /// Step 2: status 4074 waiting / 4073 scanned / 4072 expired /
    /// 2000 confirmed; the short-lived token is exchanged for pacmtoken
    /// via token-validate, exactly like the music web SDK.
    func pollQRCode(sessionID: String) async throws -> QRState {
        guard let qr = qrSession,
              let url = kmURL("https://passport.migu.cn/api/qrcWeb/qrcquery",
                              ["qrc_sessionid": sessionID])
        else { throw KuwoMiguError.invalidResponse }
        let (data, response) = try await qr.data(for: passportRequest(url, accept: "application/json, text/plain, */*"))
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try kmJSON(data) as? [String: Any] else { return .waiting }
        switch Int(kmString(json["status"])) ?? 4074 {
        case 4073: return .scanned
        case 4072: return .expired
        case 2000:
            let result = json["result"] as? [String: Any] ?? [:]
            let loginToken = kmString(result["token"])
            guard !loginToken.isEmpty else {
                throw KuwoMiguError.authRequired("咪咕登录成功但没有返回令牌，请改用 pacmtoken 导入")
            }
            let pacm = try await exchangeToken(loginToken, session: qr)
            var credentials = try Self.parseImport(pacm)
            credentials["nickname"] = "咪咕用户"
            return .confirmed(credentials)
        case 4074: return .waiting
        default:
            let message = kmClean(json["message"])
            throw KuwoMiguError.authRequired(message.isEmpty ? "咪咕扫码状态异常，请刷新二维码" : message)
        }
    }

    private func exchangeToken(_ loginToken: String, session qr: URLSession) async throws -> String {
        guard let url = kmURL("https://c.musicapp.migu.cn/user/h5/token-validate/v3.0", [
            "token": loginToken, "type": "2", "sourceId": "220029",
        ]) else { throw KuwoMiguError.invalidResponse }
        var request = kmRequest(url, userAgent: Self.webUA, referer: "https://music.migu.cn/")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("https://music.migu.cn", forHTTPHeaderField: "Origin")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "deviceId")
        let (data, response) = try await qr.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode)
        else { throw KuwoMiguError.authRequired("咪咕令牌校验失败，请改用 pacmtoken 导入") }
        if let header = http.value(forHTTPHeaderField: "pacmtoken"),
           ProviderCookieImport.validValue(header) { return header }
        if let cookies = qr.configuration.httpCookieStorage?.cookies,
           let cookie = cookies.first(where: { $0.name == "pacmtoken" }),
           ProviderCookieImport.validValue(cookie.value) { return cookie.value }
        if let json = try? kmJSON(data) as? [String: Any],
           let body = json["data"] as? [String: Any] {
            let token = kmString(body["pacmtoken"] ?? body["pacToken"])
            if ProviderCookieImport.validValue(token) { return token }
        }
        throw KuwoMiguError.authRequired("咪咕登录成功，但没有换取到 pacmtoken，请改用 pacmtoken 导入")
    }

    private func authHeaders(_ request: inout URLRequest) {
        let account = credentials
        guard Self.validSession(account), let token = account["pacmtoken"] else { return }
        var cookie = "pacmtoken=\(token)"
        if account["useridIsPlaceholder"] != "1", let uid = account["userid"] {
            cookie += "; userid=\(uid)"
        }
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
    }

    private static let webUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    private func pcJSON(_ path: String, _ query: [String: String]) async throws -> Any {
        guard let url = kmURL("https://app.u.nf.migu.cn" + path, query) else { throw KuwoMiguError.invalidResponse }
        var request = kmRequest(url, userAgent: Self.webUA, referer: "https://music.migu.cn/")
        authHeaders(&request)
        let (data, response) = try await session.data(for: request)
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
            coverURL: cover([row["img1"], row["img2"], row["img3"]].map(kmString).first { !$0.isEmpty } ?? ""),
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
        // A real imported userid rides along; the placeholder id never does.
        let accountUserID = credentials["useridIsPlaceholder"] == "1" ? "" : userID
        guard let url = kmURL("https://app.c.nf.migu.cn/MIGUM2.0/v1.0/content/sub/listenSong.do", [
            "toneFlag": tone, "netType": "00", "userId": accountUserID, "ua": "Android_migu",
            "version": "5.1", "channel": "0146951",
            "copyrightId": reference.copyrightID ?? "", "contentId": reference.contentID,
            "resourceType": "2",
        ]) else { throw KuwoMiguError.invalidResponse }
        var playbackRequest = kmRequest(url, userAgent: "Android_migu", referer: "https://music.migu.cn/")
        authHeaders(&playbackRequest)
        let (data, response) = try await redirectSession.data(for: playbackRequest)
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
