import CryptoKit
import Foundation
import Security

/// Where a user-owned track comes from: a file copied into the app, or a
/// file on a WebDAV server the user added. Neither is a platform catalog
/// song, so these tracks carry no `platformSong` and are resolved by
/// `LocalSourceStore` before any platform request is made.
enum LocalTrackKind: String, Codable, Sendable {
    case importedFile
    case webDAV
}

/// One track in the local / server library. For imported files `locator`
/// is the file name inside the store's media folder; for WebDAV it is the
/// absolute file URL *without* credentials (the password lives only in the
/// Keychain and is injected at playback time).
struct LocalTrackRecord: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var kind: LocalTrackKind
    var title: String
    var artist: String
    var album: String
    var duration: TimeInterval
    var locator: String
    /// WebDAV server this track belongs to; nil for imported files.
    var serverID: String?
    /// Extracted cover art file name inside the store's artwork folder.
    var artworkFileName: String?
    var fileSize: Int64
    var addedAt: Date

    /// Stable negative id, in the same spirit as `PlatformMusicAPI`'s
    /// negative ids: queues, caches and history never collide with a
    /// platform song id, and the same record always maps to the same id.
    var trackID: Int { LocalSourceIdentity.trackID(forRecordID: id) }

    var track: Track {
        Track(localID: trackID, name: title,
              artists: artist.isEmpty ? [] : [ArtistRef(id: 0, name: artist)],
              album: AlbumRef(id: 0, name: album, picUrl: nil),
              durationMS: Int(duration * 1000))
    }

    var sourceLabel: String {
        switch kind {
        case .importedFile: return String(localized: "本地文件")
        case .webDAV: return String(localized: "服务器")
        }
    }
}

/// A WebDAV server the user added. The password is never part of this
/// value: it is stored in the Keychain under the server's id.
struct WebDAVServer: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    /// Base URL without credentials, e.g. `https://nas.example.com:5006/music`.
    var baseURLString: String
    var username: String
    var addedAt: Date

    var baseURL: URL? { URL(string: baseURLString) }

    var hostLabel: String {
        guard let url = baseURL, let host = url.host else { return baseURLString }
        return url.port.map { "\(host):\($0)" } ?? host
    }
}

enum LocalSourceIdentity {
    static func trackID(forRecordID id: String) -> Int {
        let digest = SHA256.hash(data: Data("maoyue-local-track:\(id)".utf8))
        let number = digest.prefix(7).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return -Int(number + 1)
    }

    /// Record id for a WebDAV file: the same server file always reuses the
    /// same record (and therefore the same queue identity).
    static func webDAVRecordID(serverID: String, fileURL: URL) -> String {
        let digest = SHA256.hash(data: Data("maoyue-webdav:\(serverID):\(fileURL.absoluteString)".utf8))
        return "webdav-" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

enum LocalAudioFiles {
    /// Extensions the playback engines can open. Deliberately the common
    /// music formats only; anything else is skipped at import/browse time
    /// instead of failing later inside the player.
    static let extensions: Set<String> = [
        "mp3", "m4a", "aac", "flac", "wav", "aiff", "aif", "caf",
        "ogg", "opus", "wma", "ape", "dsf", "dff", "mka", "mp4",
    ]

    static func isAudio(fileName: String) -> Bool {
        extensions.contains((fileName as NSString).pathExtension.lowercased())
    }

    static func isAudio(url: URL) -> Bool { isAudio(fileName: url.lastPathComponent) }
}

/// Keychain storage for WebDAV passwords, scoped like the music-account
/// credentials (`CodaIdentity.keychainService`). Passwords are never
/// written to the library JSON, UserDefaults or logs.
enum WebDAVCredentialStore {
    private static var service: String { CodaIdentity.keychainService("webdav-servers") }

    private static func query(serverID: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: serverID]
    }

    static func password(serverID: String) -> String? {
        var q = query(serverID: serverID)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func setPassword(_ password: String, serverID: String) -> Bool {
        if password.isEmpty {
            removePassword(serverID: serverID)
            return true
        }
        let data = Data(password.utf8)
        var q = query(serverID: serverID)
        var status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(q as CFDictionary, nil)
        }
        return status == errSecSuccess
    }

    static func removePassword(serverID: String) {
        SecItemDelete(query(serverID: serverID) as CFDictionary)
    }
}

extension URL {
    /// The same URL with any userinfo removed, safe to persist or display.
    var strippingCredentials: URL {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else { return self }
        components.user = nil
        components.password = nil
        return components.url ?? self
    }

    /// The same URL with Basic credentials embedded as userinfo. The
    /// playback engines take a bare URL (no header channel), and
    /// URLSession/CFNetwork turns userinfo into an `Authorization: Basic`
    /// header. This form is built only at playback time and never stored.
    func embeddingCredentials(username: String, password: String) -> URL {
        guard !username.isEmpty,
              var components = URLComponents(url: strippingCredentials, resolvingAgainstBaseURL: false)
        else { return strippingCredentials }
        components.user = username
        components.password = password.isEmpty ? nil : password
        return components.url ?? self
    }
}
