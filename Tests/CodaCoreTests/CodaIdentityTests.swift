import Foundation
import Testing
@testable import CodaCore

@Suite("Coda product isolation")
struct CodaIdentityTests {
    @Test func releasesAndDevelopmentHaveSeparateNamespaces() {
        #expect(CodaIdentity.namespace(for: "com.5suodiaowei.heartbeat") == "com.5suodiaowei.heartbeat")
        #expect(CodaIdentity.namespace(for: "com.5suodiaowei.heartbeat.dev") == "com.5suodiaowei.heartbeat.dev")
        #expect(CodaIdentity.namespace(for: "sb.moe.kumone.dev") == "com.5suodiaowei.heartbeat")
        #expect(CodaIdentity.namespace(for: nil) == "com.5suodiaowei.heartbeat")
        #expect(CodaPaths.applicationSupport.lastPathComponent == CodaIdentity.namespace)
        #expect(CodaPaths.imageCache.path.contains(CodaIdentity.namespace + "/images"))
    }

    @Test func unreleasedRepositoryHasAnUnderstandableResponse() throws {
        let url = try #require(URL(string: "https://api.github.com/repos/5suodiaowei/Heartbeat/releases/latest"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
        #expect(throws: ReleaseChecker.UpdateError.self) {
            try ReleaseChecker.parseLatest(data: Data(), response: response)
        }
    }

    @Test func newReleaseUsesHeartbeatAsset() throws {
        let url = try #require(URL(string: "https://api.github.com/repos/5suodiaowei/Heartbeat/releases/latest"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        let payload = Data(#"{"tag_name":"v1.0.0-beta","html_url":"https://github.com/5suodiaowei/Heartbeat/releases/tag/v1.0.0-beta","assets":[{"name":"Heartbeat-iOS-1.0.0-beta.ipa","browser_download_url":"https://github.com/5suodiaowei/Heartbeat/releases/download/v1.0.0-beta/Heartbeat-iOS-1.0.0-beta.ipa"}]}"#.utf8)
        let release = try ReleaseChecker.parseLatest(data: payload, response: response)
        #expect(release.version == "1.0.0-beta")
        #expect(release.ipaURL?.lastPathComponent == "Heartbeat-iOS-1.0.0-beta.ipa")
    }
    @MainActor @Test func loginTransferRejectsOtherProductBeforeCredentialAccess() throws {
        let account = MusicAccount(id: "netease:42", provider: .netease, userID: "42",
                                   nickname: "Fixture", credentials: ["MUSIC_U": "synthetic"])
        let encoder = JSONEncoder()
        let old = MusicAccountManager.LoginTransfer(format: "kumone-login", version: 1, accounts: [account])
        let text = String(decoding: try encoder.encode(old), as: UTF8.self)
        #expect(throws: (any Error).self) { try MusicAccountManager.decodeLoginTransfer(text) }
        let current = MusicAccountManager.LoginTransfer(format: "coda-login", version: 1, accounts: [account])
        let accepted = try MusicAccountManager.decodeLoginTransfer(String(decoding: try encoder.encode(current), as: UTF8.self))
        #expect(accepted.accounts.first?.id == "netease:42")
    }
    @Test func requestEncryptionRetainsUpstreamProtocolConstants() {
        let result = NeteaseCrypto.weapi(payload: Data("{}".utf8))
        #expect(result["params"] == "5mw8zRQyOCBTOQT0PwAPQxLmYc/qef/kC0BeaiRwIKA=")
        #expect(result["encSecKey"]?.count == 256)
    }
}
