// Adapted from XIaodou0416/Beans-Music (MIT); see ThirdPartyNotices/Beans-Music.md.
import Foundation
import Combine
import CommonCrypto

final class KugouMusicAuth: ObservableObject {
    static let shared = KugouMusicAuth()

    @Published private(set) var isLoggedIn = false
    @Published private(set) var userId = ""
    @Published private(set) var nickname = ""
    @Published private(set) var avatarURL: URL?
    @Published private(set) var vipBadge: String?

    private let defaults = ProviderCredentialDefaults.shared
    private let key = "beans.kugou.auth.v2"
    /// Guards `authStorage` (and the DEBUG persistence flag): API callers read
    /// credentials from arbitrary executors while login/logout write them.
    /// Never held across `updatePublishedState` (which syncs to the main
    /// queue) or notification posts, whose observers may read credentials.
    private let stateLock = NSLock()
    private var authStorage: [String: String] = [:]
    /// Bumped by every write that publishes state, so a delayed publish from
    /// an older write cannot overwrite a newer login/logout on the main queue.
    private var publishSequence: UInt64 = 0

    private init() {
        if let saved = defaults.dictionary(forKey: key) as? [String: String] {
            authStorage = saved
            apply(saved, sequence: 0)
        }
    }

    private var authSnapshot: [String: String] {
        stateLock.lock(); defer { stateLock.unlock() }
        return authStorage
    }

    var exportedCredentials: [String: String] { authSnapshot }
    func restore(_ value: [String: String]) { save(value) }

    var token: String { authSnapshot["token"] ?? "" }
    var mid: String { let auth = authSnapshot; return auth["KUGOU_API_MID"] ?? auth["mid"] ?? Self.defaultMid }
    var dfid: String { let auth = authSnapshot; return auth["dfid"] ?? auth["DFID"] ?? "-" }
    var guid: String { authSnapshot["KUGOU_API_GUID"] ?? "" }
    var vipType: Int { let auth = authSnapshot; return Int(auth["vipType"] ?? auth["vip_type"] ?? "0") ?? 0 }

    var cookieHeader: String {
        // One snapshot for the whole header, so a concurrent login/logout
        // cannot mix one account's userid with another's token.
        let auth = authSnapshot
        let vip = Int(auth["vipType"] ?? auth["vip_type"] ?? "0") ?? 0
        var items = [
            ("userid", (auth["userid"] ?? auth["user_id"] ?? "").filter(\.isNumber)),
            ("token", auth["token"] ?? ""),
            ("KUGOU_API_MID", auth["KUGOU_API_MID"] ?? auth["mid"] ?? Self.defaultMid),
            ("dfid", auth["dfid"] ?? auth["DFID"] ?? "-"),
        ]
        if vip > 0 {
            items.append(("vipType", "\(vip)"))
            items.append(("viptype", "\(vip)"))
        }
        return items
            .filter { !$0.1.isEmpty }
            .map { "\($0.0)=\($0.1)" }
            .joined(separator: "; ")
    }

    func prepareDevice() {
        // Atomic read-modify-write: a concurrent token refresh must not be
        // lost by writing back a snapshot taken before it landed.
        commit { next in
            _ = Self.ensureDevice(&next)
            return true
        }
    }

    func saveDeviceDFID(_ dfid: String) {
        guard !dfid.isEmpty else { return }
        commit { next in
            guard next["dfid"] != dfid else { return false }
            next["dfid"] = dfid
            return true
        }
    }

    func logout() {
        stateLock.lock()
        authStorage = [:]
        publishSequence &+= 1
        let sequence = publishSequence
        defaults.removeObject(forKey: key)
        stateLock.unlock()
        updatePublishedState {
            guard self.isCurrentPublish(sequence) else { return }
            self.isLoggedIn = false
            self.userId = ""
            self.nickname = ""
            self.avatarURL = nil
            self.vipBadge = nil
            NotificationCenter.default.post(name: .kugouLoginDidUpdate, object: nil)
        }
    }

    #if DEBUG
    private var persistenceDisabled = false
    /// 仅供联网测试：在内存中使用给定账号，之后的任何更新都不写入钥匙串。
    func useInMemoryForTesting(_ value: [String: String]) {
        stateLock.lock()
        persistenceDisabled = true
        authStorage = value
        publishSequence &+= 1
        let sequence = publishSequence
        stateLock.unlock()
        apply(value, sequence: sequence)
    }
    #endif

    private func save(_ value: [String: String]) {
        commit { next in
            next = value
            return true
        }
    }

    /// One serialized write transaction: mutate the dictionary and persist
    /// the result under `stateLock` (so disk order matches dictionary order),
    /// then publish outside the lock. `mutate` returns false to abort with
    /// no write at all.
    private func commit(_ mutate: (inout [String: String]) -> Bool) {
        stateLock.lock()
        let original = authStorage
        var next = original
        guard mutate(&next), next != original else {
            stateLock.unlock()
            return
        }
        authStorage = next
        publishSequence &+= 1
        let sequence = publishSequence
        #if DEBUG
        if !persistenceDisabled { defaults.set(next, forKey: key) }
        #else
        defaults.set(next, forKey: key)
        #endif
        stateLock.unlock()
        apply(next, sequence: sequence)
        updatePublishedState {
            guard self.isCurrentPublish(sequence) else { return }
            NotificationCenter.default.post(name: .kugouLoginDidUpdate, object: nil)
        }
    }

    private func isCurrentPublish(_ sequence: UInt64) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return publishSequence == sequence
    }

    private func apply(_ value: [String: String], sequence: UInt64) {
        let nextUserId = (value["userid"] ?? value["user_id"] ?? "").filter(\.isNumber)
        let token = value["token"] ?? ""
        let nextIsLoggedIn = !nextUserId.isEmpty && !token.isEmpty
        let nextNickname = value["nickname"]?.removingPercentEncoding ?? value["nickname"] ?? ""
        let nextAvatarURL = URL(string: value["avatar"] ?? "")
        let vip = Int(value["vipType"] ?? value["vip_type"] ?? "0") ?? 0

        // URLSession completion handlers may resume on a non-main executor. SwiftUI
        // observes these properties, so publish the complete auth snapshot on the
        // main thread as one transaction instead of mutating @Published directly.
        updatePublishedState {
            guard self.isCurrentPublish(sequence) else { return }
            if self.userId != nextUserId { self.userId = nextUserId }
            if self.isLoggedIn != nextIsLoggedIn { self.isLoggedIn = nextIsLoggedIn }
            if self.nickname != nextNickname { self.nickname = nextNickname }
            if self.avatarURL != nextAvatarURL { self.avatarURL = nextAvatarURL }
            let nextBadge = vip > 0 ? "VIP" : nil
            if self.vipBadge != nextBadge { self.vipBadge = nextBadge }
        }
    }

    /// Keep authentication/network code synchronous while making every observable
    /// state change main-thread-only. `sync` is intentional here: callers such as
    /// `pollQR` must see the new login state before they build the next request.
    private func updatePublishedState(_ update: @escaping () -> Void) {
        if Thread.isMainThread {
            update()
        } else {
            DispatchQueue.main.sync(execute: update)
        }
    }

    @discardableResult
    static func ensureDevice(_ obj: inout [String: String]) -> [String: String] {
        let guid = obj["KUGOU_API_GUID"] ?? UUID().uuidString
        obj["KUGOU_API_GUID"] = guid
        obj["KUGOU_API_MID"] = obj["KUGOU_API_MID"] ?? calculateMid(seed: guid)
        obj["KUGOU_API_MAC"] = obj["KUGOU_API_MAC"] ?? randomString(12)
        obj["KUGOU_API_DEV"] = obj["KUGOU_API_DEV"] ?? randomString(16)
        return obj
    }

    private static var defaultMid: String {
        calculateMid(seed: "coda-kugou")
    }

    private static func calculateMid(seed: String) -> String {
        let hex = Data(seed.utf8).md5Hex()
        let prefix = String(hex.prefix(15))
        if let value = UInt64(prefix, radix: 16) { return "\(value)" }
        return hex
    }

    private static func randomString(_ length: Int) -> String {
        let chars = Array("1234567890ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        return String((0..<length).map { _ in chars[Int.random(in: 0..<chars.count)] })
    }
}
