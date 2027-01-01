import Combine
import Foundation

struct MusicAccount: Codable, Identifiable {
    let id: String
    let provider: MusicProvider
    let userID: String
    var nickname: String
    var credentials: [String: String]
    var membership: MusicMembershipSnapshot? = nil
    var avatarURL: String? = nil
    /// Last definitive login-validity answer ("有效"/"失效") and when it
    /// was verified (1.5.2 item 9). No platform here exposes a login
    /// expiry date, so none is stored or shown; staleness of this
    /// timestamp is the only honest "may have expired" signal.
    var lastValidity: String? = nil
    var lastVerifiedAt: Date? = nil
}

enum MusicAccountValidity: String {
    case checking = "验证中…"
    case valid = "有效"
    case invalid = "失效"
    case unknown = "暂无法验证"
}

@MainActor
final class MusicAccountManager: ObservableObject {
    static let shared = MusicAccountManager()
    @Published private(set) var accounts: [MusicAccount] = []
    @Published private(set) var isSwitching = false
    @Published private(set) var refreshingMembershipIDs: Set<String> = []
    @Published private(set) var failedMembershipIDs: Set<String> = []
    @Published private var validityResults: [String: (credentials: [String: String], status: MusicAccountValidity, verifiedAt: Date?)] = [:]
    /// Checks in flight, keyed by account. `.checking` is reported only while
    /// one runs: a stored `.checking` marker left by a cancelled check kept the
    /// sidebar badge's 30 Hz pulse (and a window layout per frame) running forever.
    @Published private var validityChecks: [String: UUID] = [:]

    func validity(for item: MusicAccount) -> MusicAccountValidity {
        if let result = validityResults[item.id], result.credentials == item.credentials { return result.status }
        if validityChecks[item.id] != nil { return .checking }
        // Before this session's first check lands, the persisted
        // answer from the last verification is the real last word.
        if let saved = item.lastValidity,
           let status = MusicAccountValidity(rawValue: saved),
           status == .valid || status == .invalid {
            return status
        }
        return .unknown
    }

    /// When this account's login was last definitively verified
    /// (valid or invalid). A failed/unknown check never refreshes it.
    func lastVerifiedAt(for item: MusicAccount) -> Date? {
        if let result = validityResults[item.id], result.credentials == item.credentials,
           let verifiedAt = result.verifiedAt {
            return verifiedAt
        }
        return item.lastVerifiedAt
    }

    /// Light, non-modal account notice for the 我的 page and account
    /// card (1.5.2 item 9): 已失效 is stated plainly; 快失效 is only
    /// ever phrased as 久未验证 because no expiry date is available.
    /// Nil means nothing worth interrupting the page for.
    func accountNotice(for item: MusicAccount, now: Date = Date()) -> String? {
        Self.accountNotice(validity: validity(for: item),
                           lastVerifiedAt: lastVerifiedAt(for: item), now: now)
    }

    static func accountNotice(validity: MusicAccountValidity,
                              lastVerifiedAt: Date?, now: Date = Date()) -> String? {
        switch validity {
        case .invalid:
            return "登录已失效，请重新登录该账号"
        case .checking:
            return nil
        case .valid, .unknown:
            guard let verifiedAt = lastVerifiedAt else {
                return validity == .unknown ? "登录状态暂无法验证" : nil
            }
            let staleDays = 7
            if now.timeIntervalSince(verifiedAt) > TimeInterval(staleDays * 24 * 3600) {
                return "已超过 \(staleDays) 天未验证登录，可能已失效"
            }
            return nil
        }
    }

    private func checkValidity(_ item: MusicAccount) async {
        let check = UUID()
        validityChecks[item.id] = check
        defer { if validityChecks[item.id] == check { validityChecks[item.id] = nil } }
        let status: MusicAccountValidity
        do {
            switch item.provider {
            case .netease:
                let client = NeteaseClient(configuration: .ephemeral, persistsCookies: false)
                client.setCookies(item.credentials)
                let data = try await client.eapi("/nuser/account/get")
                let response = try client.decoded(NeteaseAPI.AccountResponse.self, from: data)
                if response.code == 200 {
                    status = response.profile.map { String($0.userId) == item.userID ? .valid : .invalid } ?? .invalid
                } else { status = .unknown }
            case .qq:
                let auth = QQMusicAuth(persistsSession: false)
                auth.importCookies(item.credentials, nickname: item.nickname)
                status = await QQMusicAPI.shared.sessionValidity(credential: auth.collectionCredential)
            case .qishui:
                let profile = try await QishuiMusicAPI.shared.profile(credentials: item.credentials)
                status = QishuiMusicAPI.string(profile["id"]) == item.userID ? .valid : .invalid
            case .kugou:
                status = try await KugouMusicAPI.shared.loginValidity(credentials: item.credentials)
            case .kuwo:
                status = await KuwoMusicAPI.shared.accountStatus(credentials: item.credentials).validity
            case .bilibili:
                let profile = try await BilibiliMusicAPI.shared.profile(credentials: item.credentials)
                status = profile.userID == item.userID ? .valid : .invalid
            case .apple:
                // System authorization is device-wide; a saved marker is
                // valid only while the grant still stands.
                status = AppleMusicAPI.validSession(item.credentials)
                    ? (AppleMusicAPI.shared.isAuthorized ? .valid : .invalid) : .invalid
            case .bodian:
                status = item.credentials["userid"] == item.userID
                    ? try await BodianMusicAPI.shared.validity(credentials: item.credentials) : .invalid
            }
        } catch QishuiError.expiredLogin { status = .invalid }
        catch BilibiliAppleError.authRequired { status = .invalid }
        catch NeteaseAPIError.needLogin { status = .invalid }
        catch is CancellationError { return }
        catch let error as URLError where error.code == .cancelled { return }
        catch { status = .unknown }
        // A finished answer stays valid for these credentials even if the
        // caller was cancelled meanwhile; only a changed account discards it.
        guard accounts.contains(where: { $0.id == item.id && $0.credentials == item.credentials }) else { return }
        let definitive = status == .valid || status == .invalid
        let previous = validityResults[item.id]
        let verifiedAt = definitive ? Date()
            : (previous?.credentials == item.credentials ? previous?.verifiedAt : item.lastVerifiedAt)
        validityResults[item.id] = (item.credentials, status, verifiedAt)
        // 只在结论变化时落盘发布 accounts；仅刷新验证时刻不
        // 发布，避免八个账号逐个完成时设置 Form 连环重渲染
        // 把点按堵住（1.5.2 真机设置点不开）。时刻仍记在
        // validityResults 里，本次会话展示不受影响。
        if definitive, let verifiedAt,
           let index = accounts.firstIndex(where: { $0.id == item.id && $0.credentials == item.credentials }),
           accounts[index].lastValidity != status.rawValue {
            var next = accounts
            next[index].lastValidity = status.rawValue
            next[index].lastVerifiedAt = verifiedAt
            try? persist(next)
        }
    }

    private let key = "music.savedAccounts.v1"
    private init() {
        if let data = ProviderCredentialDefaults.shared.data(forKey: key),
           let saved = try? JSONDecoder().decode([LossyMusicAccount].self, from: data) {
            accounts = saved.compactMap(\.account)
        }
    }
    var currentID: String? {
        let account = AccountStore.shared
        guard account.isLoggedIn else { return nil }
        let uid: String
        switch account.provider {
        case .netease: uid = String(account.profile?.userId ?? 0)
        case .qq: uid = QQMusicAuth.shared.uin
        case .qishui: uid = QishuiMusicAPI.shared.userID
        case .bodian: uid = BodianMusicAPI.shared.userID
        case .kuwo: uid = KuwoMusicAPI.shared.userID
        case .bilibili: uid = BilibiliMusicAPI.shared.userID
        case .apple: uid = AppleMusicAPI.shared.userID
        case .kugou: uid = KugouMusicAuth.shared.userId
        }
        return "\(account.provider.rawValue):\(uid)"
    }
    func rememberCurrent() throws {
        let account = AccountStore.shared
        guard let id = currentID, let profile = account.profile else { return }
        let credentials: [String: String]
        switch account.provider {
        case .netease: credentials = NeteaseClient.shared.authenticationCookies()
        case .qq: credentials = QQMusicAuth.shared.exportedCredentials
        case .qishui: credentials = QishuiMusicAPI.shared.credentials
        case .bodian: credentials = BodianMusicAPI.shared.credentials
        case .kuwo: credentials = KuwoMusicAPI.shared.credentials
        case .bilibili: credentials = BilibiliMusicAPI.shared.credentials
        case .apple: credentials = AppleMusicAPI.shared.credentials
        case .kugou: credentials = KugouMusicAuth.shared.exportedCredentials
        }
        var item = MusicAccount(id: id, provider: account.provider, userID: String(id.dropFirst(account.provider.rawValue.count + 1)), nickname: profile.nickname, credentials: credentials)
        let existing = accounts.first { $0.id == id }
        item.membership = existing?.membership
        // A validity answer belongs to the exact credentials checked;
        // fresh credentials start unverified.
        if existing?.credentials == credentials {
            item.lastValidity = existing?.lastValidity
            item.lastVerifiedAt = existing?.lastVerifiedAt
        }
        item.avatarURL = profile.avatarUrl.flatMap { $0.isEmpty ? nil : $0 } ?? existing?.avatarURL
        // 设置页每次挂载都会走到这里（1.5.2 真机设置点不开）：
        // 内容没变就绝不 persist——persist 会发布 accounts 触发
        // 整个设置 Form 重渲染，还把当前账号挪到数组末尾。
        if let existing, existing.credentials == item.credentials,
           existing.nickname == item.nickname,
           existing.avatarURL == item.avatarURL,
           existing.membership == item.membership,
           existing.lastValidity == item.lastValidity {
            return
        }
        var next = accounts.filter { $0.id != id }; next.append(item)
        try persist(next)
    }
    struct LoginTransfer: Codable {
        let format: String
        let version: Int
        let accounts: [MusicAccount]

        private enum CodingKeys: String, CodingKey { case format, version, accounts }

        init(format: String, version: Int, accounts: [MusicAccount]) {
            self.format = format
            self.version = version
            self.accounts = accounts
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            format = try container.decode(String.self, forKey: .format)
            version = try container.decode(Int.self, forKey: .version)
            // Accounts from a platform the app no longer carries are
            // skipped, not fatal to the whole import.
            accounts = try container.decode([LossyMusicAccount].self, forKey: .accounts)
                .compactMap(\.account)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(format, forKey: .format)
            try container.encode(version, forKey: .version)
            try container.encode(accounts, forKey: .accounts)
        }
    }

    private enum TransferError: LocalizedError {
        case empty, invalid
        var errorDescription: String? {
            switch self {
            case .empty: return "没有可导出的登录数据，请先登录账号。"
            case .invalid: return "剪贴板中没有有效的 Meowlody 登录数据，或数据版本不受支持。"
            }
        }
    }

    func exportLoginData() throws -> String {
        try rememberCurrent()
        guard !accounts.isEmpty else { throw TransferError.empty }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(LoginTransfer(format: "coda-login", version: 1, accounts: accounts))
        return String(decoding: data, as: UTF8.self)
    }

    /// Product/version validation happens before accessing or writing credentials.
    static func decodeLoginTransfer(_ text: String) throws -> LoginTransfer {
        guard text.utf8.count <= 5_000_000,
              let transfer = try? JSONDecoder().decode(LoginTransfer.self, from: Data(text.utf8)),
              transfer.format == "coda-login", transfer.version == 1,
              !transfer.accounts.isEmpty, transfer.accounts.count <= 100 else { throw TransferError.invalid }
        return transfer
    }

    /// Validate the entire payload before writing; importing never replaces the active session.
    func importLoginData(_ text: String) throws -> Int {
        guard !isSwitching else { throw MusicProviderError.unsupported }
        let transfer = try Self.decodeLoginTransfer(text)
        var seen = Set<String>()
        for item in transfer.accounts {
            guard !item.userID.isEmpty, item.userID != "0",
                  item.id == "\(item.provider.rawValue):\(item.userID)",
                  seen.insert(item.id).inserted else { throw TransferError.invalid }
            switch item.provider {
            case .netease:
                guard Int(item.userID).map({ $0 > 0 }) == true,
                      item.credentials["MUSIC_U"]?.isEmpty == false else { throw TransferError.invalid }
            case .qq:
                let candidate = QQMusicAuth(persistsSession: false)
                candidate.importCookies(item.credentials, nickname: item.nickname)
                guard candidate.uin == item.userID, !item.credentials.isEmpty else { throw TransferError.invalid }
            case .qishui:
                guard item.credentials["userid"] == item.userID, QishuiMusicAPI.validSessionID(item.credentials["sessionid"] ?? "") else { throw TransferError.invalid }
            case .kuwo:
                guard item.credentials["userid"] == item.userID,
                      KuwoMusicAPI.validSession(item.credentials) else { throw TransferError.invalid }
            case .bilibili:
                guard item.credentials["DedeUserID"] == item.userID,
                      BilibiliMusicAPI.validSession(item.credentials) else { throw TransferError.invalid }
            case .apple:
                guard item.userID == AppleMusicAPI.libraryUserID,
                      AppleMusicAPI.validSession(item.credentials) else { throw TransferError.invalid }
            case .bodian:
                guard item.credentials["userid"] == item.userID, BodianMusicAPI.validSession(item.credentials) else { throw TransferError.invalid }
            case .kugou:
                let uid = (item.credentials["userid"] ?? item.credentials["user_id"] ?? "").filter(\.isNumber)
                guard uid == item.userID, item.credentials["token"]?.isEmpty == false else { throw TransferError.invalid }
            }
        }
        // Capture current credentials in the same write so a storage failure is atomic.
        let activeID = currentID
        // Imported validity claims are unverified on this device.
        let imported = transfer.accounts.filter { $0.id != activeID }.map { item in
            var item = item
            item.lastValidity = nil
            item.lastVerifiedAt = nil
            return item
        }
        let importedIDs = Set(imported.map(\.id))
        try persist(accounts.filter { !importedIDs.contains($0.id) } + imported)
        return imported.count
    }

    private func persist(_ next: [MusicAccount]) throws {
        let data = try JSONEncoder().encode(next)
        guard ProviderCredentialDefaults.shared.set(data, forKey: key) else { throw MusicProviderError.storage(ProviderCredentialDefaults.shared.lastError ?? -1) }
        accounts = next
    }

    func refreshMemberships() async {
        // Accounts are independent; serial refresh made the last
        // account's VIP line wait for every earlier account's two
        // network round-trips. Persisting inside refreshStatus is
        // synchronous on the main actor, so parallel finishes cannot
        // overwrite each other's snapshot.
        let items = accounts
        await withTaskGroup(of: Void.self) { group in
            for item in items {
                group.addTask { await self.refreshStatus(of: item) }
            }
        }
    }

    /// Refreshes one saved account's login validity and membership.
    func refreshStatus(of item: MusicAccount) async {
        guard refreshingMembershipIDs.insert(item.id).inserted else { return }
        defer { refreshingMembershipIDs.remove(item.id) }
        await checkValidity(item)
        guard !Task.isCancelled else { return }
        do {
            let membership: MusicMembership
            switch item.provider {
            case .netease:
                let client = NeteaseClient(configuration: .ephemeral, persistsCookies: false)
                client.setCookies(item.credentials)
                let data = try await client.eapi("/music-vip-membership/client/vip/info", ["userId": item.userID])
                let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
                membership = MusicMembership.netease(json)
            case .qq:
                let auth = QQMusicAuth(persistsSession: false)
                auth.importCookies(item.credentials, nickname: item.nickname)
                membership = try await auth.membershipStatus()
            case .qishui:
                membership = try await QishuiMusicAPI.shared.membership(credentials: item.credentials)
            case .kugou:
                membership = try await KugouMusicAPI.shared.membershipStatus(credentials: item.credentials)
            case .kuwo:
                let status = await KuwoMusicAPI.shared.accountStatus(credentials: item.credentials)
                membership = status.membership
                if status.nickname != nil || status.avatar != nil,
                   let index = accounts.firstIndex(where: { $0.id == item.id && $0.credentials == item.credentials }) {
                    var next = accounts
                    if let nickname = status.nickname, !nickname.isEmpty {
                        next[index].nickname = nickname
                    }
                    if let avatar = status.avatar, !avatar.isEmpty {
                        next[index].avatarURL = avatar
                    }
                    try? persist(next)
                }
            case .bilibili:
                let profile = try await BilibiliMusicAPI.shared.profile(credentials: item.credentials)
                membership = profile.vipType >= 2 ? .bilibiliAnnualVIP
                    : profile.vipType == 1 ? .bilibiliVIP : .none
            case .apple:
                membership = await AppleMusicAPI.shared.subscriptionMembership() ?? .unknown
            case .bodian:
                membership = try await BodianMusicAPI.shared.membership(credentials: item.credentials)
            }
            guard !Task.isCancelled,
                  let index = accounts.firstIndex(where: { $0.id == item.id && $0.credentials == item.credentials }) else { return }
            guard membership != .unknown else { failedMembershipIDs.insert(item.id); return }
            var next = accounts
            next[index].membership = .init(membership: membership, checkedAt: Date())
            try persist(next)
            failedMembershipIDs.remove(item.id)
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled else { return }
            if accounts.contains(where: { $0.id == item.id && $0.credentials == item.credentials }) {
                failedMembershipIDs.insert(item.id)
            }
        }
    }

    /// Membership line shown under an account in settings and the sidebar.
    /// Apple Music gets its own wording: MusicKit only answers whether the
    /// subscription can play catalog content (no nickname, avatar or expiry
    /// date is exposed), so the states are 订阅会员 / 未订阅 / 订阅核验失败
    /// instead of the generic 会员状态未知.
    func membershipTitle(for item: MusicAccount) -> String {
        let failed = failedMembershipIDs.contains(item.id)
        if refreshingMembershipIDs.contains(item.id), item.membership == nil {
            return item.provider == .apple ? "订阅核验中…" : "查询中…"
        }
        guard let membership = item.membership?.membership else {
            if item.provider == .apple {
                return failed ? "订阅核验失败" : "订阅状态未知"
            }
            return MusicMembership.unknown.rawValue
        }
        let title: String
        if item.provider == .apple {
            switch membership {
            case .appleMusic: title = membership.displayTitle
            case .none: title = "未订阅"
            default: title = "订阅状态未知"
            }
        } else {
            title = membership.displayTitle
        }
        return failed ? title + "（待更新）" : title
    }
    /// Whether the active platform is already being browsed without an account.
    func isBrowsingAsGuest(_ provider: MusicProvider) -> Bool {
        AccountStore.shared.provider == provider && !AccountStore.shared.isLoggedIn
    }

    /// Browses a platform signed out. Accounts stay in the saved list and can be
    /// switched back to; only this device's local session for the platform is
    /// cleared, and nothing is revoked on the server.
    func browseAsGuest(_ provider: MusicProvider, preservePlayback: Bool = false) async throws {
        guard !isSwitching, !isBrowsingAsGuest(provider) else { return }
        try rememberCurrent()
        try preserveInactiveSession(of: provider)
        isSwitching = true
        defer { isSwitching = false }
        switch provider {
        case .netease:
            try NeteaseClient.shared.clearAuthCookies()
            AccountSnapshotStorage.shared.clear()
        case .qq: QQMusicAuth.shared.logout()
        case .qishui: try QishuiMusicAPI.shared.logout()
        case .bodian: try BodianMusicAPI.shared.logout()
        case .kuwo: try KuwoMusicAPI.shared.logout()
        case .bilibili: try BilibiliMusicAPI.shared.logout()
        case .apple: try AppleMusicAPI.shared.logout()
        case .kugou: KugouMusicAuth.shared.logout()
        }
        await activate(provider, preservePlayback: preservePlayback)
    }

    /// A platform that is not active may still hold a session; keep it switchable
    /// before clearing it. NetEase sessions are always saved when leaving the platform.
    private func preserveInactiveSession(of provider: MusicProvider) throws {
        guard provider != AccountStore.shared.provider else { return }
        let session: (userID: String, nickname: String, credentials: [String: String])?
        switch provider {
        case .netease: session = nil
        case .qq:
            let auth = QQMusicAuth.shared
            session = auth.isLoggedIn ? (auth.uin, auth.nickname, auth.exportedCredentials) : nil
        case .qishui:
            let api = QishuiMusicAPI.shared
            session = api.isLoggedIn ? (api.userID, api.nickname, api.credentials) : nil
        case .kugou:
            let auth = KugouMusicAuth.shared
            session = auth.isLoggedIn ? (auth.userId, auth.nickname, auth.exportedCredentials) : nil
        case .kuwo:
            let api = KuwoMusicAPI.shared
            session = api.isLoggedIn ? (api.userID, api.nickname, api.credentials) : nil
        case .bilibili:
            let api = BilibiliMusicAPI.shared
            session = api.isLoggedIn ? (api.userID, api.nickname, api.credentials) : nil
        case .apple:
            let api = AppleMusicAPI.shared
            session = api.isLoggedIn ? (api.userID, api.nickname, api.credentials) : nil
        case .bodian:
            let api = BodianMusicAPI.shared
            session = api.isLoggedIn ? (api.userID, api.nickname, api.credentials) : nil
        }
        guard let session, !session.userID.isEmpty else { return }
        let id = "\(provider.rawValue):\(session.userID)"
        guard !accounts.contains(where: { $0.id == id }) else { return }
        let item = MusicAccount(id: id, provider: provider, userID: session.userID,
                                nickname: session.nickname.isEmpty ? provider.name : session.nickname,
                                credentials: session.credentials)
        try persist(accounts + [item])
    }

    /// `afterSwitch` runs synchronously once the new session is in place
    /// and the old playback has been reset, before the new account's
    /// library bootstrap is awaited. Playing a song there replaces the
    /// current track in the same runloop, so the mini player never
    /// disappears while switching accounts to play.
    func select(_ item: MusicAccount, preservePlayback: Bool = false, afterSwitch: (() -> Void)? = nil) async throws {
        guard !isSwitching else { return }
        if item.id == currentID {
            // The account is active but the provider context points elsewhere
            // (e.g. guest browsing): activate its platform so playback of its
            // songs can proceed instead of bouncing off a mismatch guard.
            if MusicProviderContext.shared.current != item.provider {
                await activate(item.provider, preservePlayback: preservePlayback, afterSwitch: afterSwitch)
            }
            return
        }
        try rememberCurrent()
        isSwitching = true
        defer { isSwitching = false }
        // Persist before replacing a session; keychain failure leaves the current login intact.
        switch item.provider {
        case .netease: try NeteaseClient.shared.replaceAuthentication(with: item.credentials)
        case .qq: QQMusicAuth.shared.importCookies(item.credentials, nickname: item.nickname)
        case .qishui: try QishuiMusicAPI.shared.restore(item.credentials)
        case .bodian: try BodianMusicAPI.shared.restore(item.credentials)
        case .kuwo: try KuwoMusicAPI.shared.restore(item.credentials)
        case .bilibili: try BilibiliMusicAPI.shared.restore(item.credentials)
        case .apple: try AppleMusicAPI.shared.restore(item.credentials)
        case .kugou: KugouMusicAuth.shared.restore(item.credentials)
        }
        await activate(item.provider, preservePlayback: preservePlayback, afterSwitch: afterSwitch)
    }
    func saveAndActivate(provider: MusicProvider, credentials: [String: String], nickname: String) async throws {
        guard provider != .netease, !isSwitching else { throw MusicProviderError.unsupported }
        isSwitching = true
        defer { isSwitching = false }
        if provider == .qishui {
            let verified = try await QishuiMusicAPI.shared.profile(credentials: credentials)
            guard QishuiMusicAPI.string(verified["id"]) == credentials["userid"] else { throw QishuiError.expiredLogin }
        } else if provider == .bodian {
            guard try await BodianMusicAPI.shared.validity(credentials: credentials) == .valid else { throw BodianError.authRequired }
        } else if provider == .bilibili {
            let verified = try await BilibiliMusicAPI.shared.profile(credentials: credentials)
            guard verified.userID == credentials["DedeUserID"] else { throw BilibiliAppleError.authRequired }
        } else if provider == .kuwo {
            guard KuwoMusicAPI.validSession(credentials) else {
                throw KuwoError.authRequired("酷我登录 Cookie 无效，请重新导入")
            }
        } else if provider == .apple {
            guard AppleMusicAPI.validSession(credentials), AppleMusicAPI.shared.isAuthorized else {
                throw BilibiliAppleError.business("Apple Music 未授权，请先完成系统授权")
            }
        }
        try Task.checkCancellation()
        try rememberCurrent()
        let userID: String
        if provider == .qq {
            let candidate = QQMusicAuth(persistsSession: false)
            candidate.importCookies(credentials, nickname: nickname)
            userID = candidate.uin
        } else if provider == .bilibili {
            userID = credentials["DedeUserID"] ?? ""
        } else { userID = credentials["userid"] ?? "" }
        guard !userID.isEmpty else { throw MusicProviderError.missingTrack }
        let id = "\(provider.rawValue):\(userID)"
        var item = MusicAccount(id: id, provider: provider, userID: userID, nickname: nickname, credentials: credentials)
        item.avatarURL = credentials["avatar"].flatMap { $0.isEmpty ? nil : $0 }
        var next = accounts.filter { $0.id != id }; next.append(item)
        try persist(next)
        if provider == .qq { QQMusicAuth.shared.importCookies(credentials, nickname: nickname) }
        else if provider == .qishui { try QishuiMusicAPI.shared.restore(credentials) }
        else if provider == .bodian { try BodianMusicAPI.shared.restore(credentials) }
        else if provider == .kuwo { try KuwoMusicAPI.shared.restore(credentials) }
        else if provider == .bilibili { try BilibiliMusicAPI.shared.restore(credentials) }
        else if provider == .apple { try AppleMusicAPI.shared.restore(credentials) }
        else { KugouMusicAuth.shared.restore(credentials) }
        await activate(provider)
    }

    /// Saves a QR-scanned account to the list without switching platform or replacing the active session.
    /// When nobody is signed in, the new account becomes active and its platform is selected.
    @discardableResult
    func addAccount(provider: MusicProvider, credentials: [String: String], nickname: String) async throws -> MusicAccount {
        guard !isSwitching else { throw MusicProviderError.unsupported }
        var name = nickname
        var avatar: String?
        let userID: String
        switch provider {
        case .netease:
            let client = NeteaseClient(configuration: .ephemeral, persistsCookies: false)
            client.setCookies(credentials)
            let data = try await client.eapi("/nuser/account/get")
            guard let profile = try client.decoded(NeteaseAPI.AccountResponse.self, from: data).profile else { throw NeteaseAPIError.needLogin }
            userID = String(profile.userId)
            if !profile.nickname.isEmpty { name = profile.nickname }
            avatar = profile.avatarUrl
        case .qq:
            let candidate = QQMusicAuth(persistsSession: false)
            candidate.importCookies(credentials, nickname: nickname)
            userID = candidate.uin
        case .qishui:
            let verified = try await QishuiMusicAPI.shared.profile(credentials: credentials)
            guard QishuiMusicAPI.string(verified["id"]) == credentials["userid"] else { throw QishuiError.expiredLogin }
            userID = credentials["userid"] ?? ""
        case .kugou:
            userID = credentials["userid"] ?? ""
        case .kuwo:
            guard KuwoMusicAPI.validSession(credentials) else {
                throw KuwoError.authRequired("酷我登录 Cookie 无效，请重新导入")
            }
            userID = credentials["userid"] ?? ""
            avatar = credentials["avatar"]
        case .bilibili:
            let verified = try await BilibiliMusicAPI.shared.profile(credentials: credentials)
            guard verified.userID == credentials["DedeUserID"] else { throw BilibiliAppleError.authRequired }
            userID = verified.userID
            if !verified.nickname.isEmpty { name = verified.nickname }
            avatar = verified.avatar
        case .apple:
            guard AppleMusicAPI.validSession(credentials), AppleMusicAPI.shared.isAuthorized else {
                throw BilibiliAppleError.business("Apple Music 未授权，请先完成系统授权")
            }
            userID = AppleMusicAPI.libraryUserID
        case .bodian:
            guard try await BodianMusicAPI.shared.validity(credentials: credentials) == .valid else { throw BodianError.authRequired }
            userID = credentials["userid"] ?? ""
            avatar = credentials["avatar"]
        }
        try Task.checkCancellation()
        guard !userID.isEmpty, userID != "0" else { throw MusicProviderError.missingTrack }
        try rememberCurrent()
        let id = "\(provider.rawValue):\(userID)"
        var item = MusicAccount(id: id, provider: provider, userID: userID, nickname: name, credentials: credentials)
        let existing = accounts.first { $0.id == id }
        item.membership = existing?.membership
        if existing?.credentials == credentials {
            item.lastValidity = existing?.lastValidity
            item.lastVerifiedAt = existing?.lastVerifiedAt
        }
        item.avatarURL = avatar.flatMap { $0.isEmpty ? nil : $0 } ?? existing?.avatarURL
        var next = accounts.filter { $0.id != id }; next.append(item)
        try persist(next)
        let account = AccountStore.shared
        // With no active session (e.g. first launch), the new account becomes active on its own platform.
        if !account.isLoggedIn { try await select(item) }
        return item
    }

    func addedMessage(for item: MusicAccount) -> String {
        currentID == item.id ? "已登录\(item.nickname)" : "已添加\(item.nickname)，可在账号列表中切换"
    }

    private func activate(_ provider: MusicProvider, preservePlayback: Bool = false, afterSwitch: (() -> Void)? = nil) async {
        // A different account may hold the VIP entitlement the previous
        // one lacked: remembered source misses are not account-scoped,
        // so they must not carry over the switch.
        Task { await UnblockFailureMemory.shared.removeAll() }
        // Tapping an account avatar/card only switches the browsing
        // account: the playing song, queue and mini player stay put.
        // Resetting here paused and cleared the current track, so the
        // song vanished on every account tap.
        if !preservePlayback { PlayerService.shared.resetForMusicAccountChange() }
        MusicProviderContext.shared.activate(provider)
        AccountStore.shared.prepareProviderChange(provider)
        afterSwitch?()
        await AccountStore.shared.bootstrap()
    }

    // MARK: - Browsing another account's playlist (no switch, no stop)

    /// Loads a saved account's playlist with that account's own credentials
    /// in isolation. The active account, its session and whatever is
    /// playing are untouched; the account only becomes active when the
    /// user actually plays a song from the playlist.
    func browsePlaylistDetail(id: Int, ownerID: String, summary: PlaylistSummary?) async throws -> NeteaseAPI.PlaylistDetailResponse {
        guard let owner = accounts.first(where: { $0.id == ownerID }) else {
            throw MusicProviderError.missingTrack
        }
        if owner.id == currentID { return try await NeteaseAPI.playlistDetail(id: id) }
        if owner.provider == .netease {
            let client = NeteaseClient(configuration: .ephemeral, persistsCookies: false)
            client.setCookies(owner.credentials)
            let data = try await client.eapi("/v6/playlist/detail", ["id": id, "n": 100_000, "s": 8])
            return try client.decoded(NeteaseAPI.PlaylistDetailResponse.self, from: data)
        }
        return try await PlatformMusicAPI.shared.playlistDetail(id: id, browseOwner: owner, summary: summary)
    }

    func browseSongDetails(ids: [Int], ownerID: String) async throws -> NeteaseAPI.SongDetailResponse {
        guard let owner = accounts.first(where: { $0.id == ownerID }) else {
            throw MusicProviderError.missingTrack
        }
        if owner.id == currentID { return try await NeteaseAPI.songDetails(ids: ids) }
        guard owner.provider == .netease else {
            // Platform playlists return every track in the detail response,
            // so this only resolves tracks already registered in the catalog.
            return .init(songs: try ids.map { try PlatformMusicAPI.shared.registeredTrack(id: $0) },
                         privileges: nil)
        }
        guard !ids.isEmpty else { return .init(songs: [], privileges: []) }
        let client = NeteaseClient(configuration: .ephemeral, persistsCookies: false)
        client.setCookies(owner.credentials)
        let c = "[" + ids.map { "{\"id\":\($0)}" }.joined(separator: ",") + "]"
        let data = try await client.eapi("/v3/song/detail", ["c": c])
        return try client.decoded(NeteaseAPI.SongDetailResponse.self, from: data)
    }
    func forgetCurrent() throws {
        guard let id = currentID else { return }
        try persist(accounts.filter { $0.id != id })
    }
    func remove(_ item: MusicAccount) async throws {
        guard !isSwitching else { return }
        isSwitching = true
        defer { isSwitching = false }
        if currentID == item.id {
            try await AccountStore.shared.logout()
        } else {
            try persist(accounts.filter { $0.id != item.id })
            validityResults[item.id] = nil
            failedMembershipIDs.remove(item.id)
        }
    }
}

/// One saved account, decoded lossily: an entry whose provider the
/// app no longer knows (a removed platform) yields nil instead of
/// failing the whole account list / login transfer.
private struct LossyMusicAccount: Decodable {
    let account: MusicAccount?

    init(from decoder: Decoder) throws {
        account = try? MusicAccount(from: decoder)
        if account == nil {
            // Consume the entry so the surrounding array can continue.
            _ = try? DiscardedJSONValue(from: decoder)
        }
    }
}

private enum DiscardedJSONValue: Decodable {
    case value

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .value; return }
        if (try? container.decode(Bool.self)) != nil { self = .value; return }
        if (try? container.decode(Double.self)) != nil { self = .value; return }
        if (try? container.decode(String.self)) != nil { self = .value; return }
        if (try? container.decode([DiscardedJSONValue].self)) != nil { self = .value; return }
        _ = try container.decode([String: DiscardedJSONValue].self)
        self = .value
    }
}
