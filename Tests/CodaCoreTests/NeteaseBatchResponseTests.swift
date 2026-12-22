import Foundation
import Testing
@testable import CodaCore

/// Regression test for the 2026-11-29 playlist-rename failure: the batch
/// endpoint returns the inner result as a JSON object, not a JSON string.
/// Decoding it as a `String` threw a type mismatch, so every rename surfaced
/// as "数据加载失败" even though the server had already applied the rename.
@Suite struct NeteaseBatchResponseTests {
    private func decode(_ json: String) throws -> NeteaseAPI.BatchResponse {
        try JSONDecoder().decode(NeteaseAPI.BatchResponse.self, from: Data(json.utf8))
    }

    @Test("inner result as an object decodes (current server shape)")
    func objectShape() throws {
        // Exact shape of the anonymous probe response on 2026-11-29.
        let response = try decode("""
            {"/api/playlist/update/name": {"code": 301, "message": "系统错误", "debugInfo": null, "data": null, "failData": null, "msg": "系统错误"}, "code": 200}
            """)
        #expect(response.code == 200)
        #expect(response.playlistRenameResult?.code == 301)
        #expect(response.playlistRenameResult?.message == "系统错误")
    }

    @Test("inner result as an object with code 200 decodes")
    func objectSuccessShape() throws {
        let response = try decode("""
            {"/api/playlist/update/name": {"code": 200}, "code": 200}
            """)
        #expect(response.playlistRenameResult?.code == 200)
    }

    @Test("inner result as a JSON string still decodes (legacy shape)")
    func stringShape() throws {
        let response = try decode("""
            {"/api/playlist/update/name": "{\\"code\\": 200}", "code": 200}
            """)
        #expect(response.playlistRenameResult?.code == 200)
    }

    @Test("missing inner result decodes as nil")
    func missingInnerResult() throws {
        let response = try decode("""{"code": 200}""")
        #expect(response.playlistRenameResult == nil)
    }
}
