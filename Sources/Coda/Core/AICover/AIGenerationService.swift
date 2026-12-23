import Foundation
import os
import Security

/// Third-party image-to-video generation with the user's own API key.
/// The key lives in the Keychain only: never uploaded anywhere except the
/// chosen provider, never written to logs or the repo.
///
/// Providers implemented (researched 2026-12-23, prices change — the
/// settings page tells the user to check the provider console):
/// - 万相 Wanxiang via Alibaba Cloud Model Studio (DashScope):
///   wan2.2-i2v-flash, 720P about ¥0.2/second (official model page).
/// - 海螺 Hailuo via MiniMax: MiniMax-Hailuo-02, 768P 6s about
///   $0.28/video (official pricing overview).
/// 可灵 Kling was researched too (about ¥1/second at 720P) and left for
/// later: priciest of the three and its auth is JWT-based.
enum AIProvider: String, CaseIterable, Identifiable {
    case wanxiang
    case hailuo

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wanxiang: return "万相（阿里云百炼）"
        case .hailuo: return "海螺（MiniMax）"
        }
    }

    var priceNote: String {
        switch self {
        case .wanxiang:
            return "参考价：720P 约 ¥0.2/秒，一张封面生成 5 秒约 ¥1（2026-12-23 查官方模型页，以控制台为准）"
        case .hailuo:
            return "参考价：768P 6 秒约 $0.28/条（2026-12-23 查官方定价页，以控制台为准）"
        }
    }

    var keychainAccount: String { "ai-cover-\(rawValue)" }
}

/// Keychain storage for provider keys. Generic-password items, this
/// device only, accessible after first unlock.
enum AIKeychain {
    private static let service = "com.maoyue.app.ai-cover"

    static func save(_ key: String, for provider: AIProvider) {
        delete(for: provider)
        guard !key.isEmpty else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.keychainAccount,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: Data(key.utf8),
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func load(for provider: AIProvider) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(for provider: AIProvider) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.keychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Prompt templates: describe only the cover's own elements moving,
/// everything else still — the same rule as the official motion covers.
enum AICoverPrompt {
    static let defaultTemplate =
        "让封面里的元素自然动起来：火焰摇曳、海浪涌动、云缓缓飘、光斑与星光闪烁、"
        + "植物轻摆、头发衣摆轻飘、眼睛眨动、热气袅袅上升；其余画面保持清晰稳定不动，"
        + "首帧与原封面一致，文字保持原样不变，无镜头移动，无缝循环。"

    static let templates: [(title: String, prompt: String)] = [
        ("通用元素动态", defaultTemplate),
        ("火焰与海浪", "封面中的火焰真实摇曳、火舌摆动，海浪涌动翻卷、浪花飞溅；其余保持清晰稳定，首帧与原封面一致，文字不变，无镜头移动，无缝循环。"),
        ("人物与动物", "封面中人物或动物的眼睛自然眨动，头发与衣摆随微风轻飘，表情保持不变；背景保持清晰稳定，首帧与原封面一致，文字不变，无镜头移动，无缝循环。"),
        ("夜空与灯光", "封面中的烟花绽放、星光闪烁、霓虹灯呼吸闪烁、月光与云缓缓流动；其余保持清晰稳定，首帧与原封面一致，文字不变，无镜头移动，无缝循环。"),
        ("植物与热气", "封面中的花草植物随微风摇曳，热气袅袅上升，茶汤或水面泛起微波；其余保持清晰稳定，首帧与原封面一致，文字不变，无镜头移动，无缝循环。"),
    ]
}

/// Generation progress for the settings page ("生成中…已等待 42 秒").
@MainActor
final class AIGenerationState: ObservableObject {
    static let shared = AIGenerationState()
    @Published private(set) var statusText: String?
    private init() {}
    func set(_ text: String?) { statusText = text }
}

@MainActor
final class AIGenerationService {
    static let shared = AIGenerationService()
    private static let log = Logger(subsystem: "com.maoyue.app", category: "ai-generation")
    private init() {}

    /// One album, one paid generation. Returns the cached file on success,
    /// nil on any failure (caller silently falls to the next layer).
    /// Generation takes tens of seconds to minutes; poll every 10s, cap 8min.
    func generate(albumKey: String, coverURL: String?, prompt: String,
                  destination: URL) async -> URL? {
        let settings = SettingsManager.shared
        guard settings.aiGenerateEnabled,
              let provider = AIProvider(rawValue: settings.aiProvider),
              let key = AIKeychain.load(for: provider), !key.isEmpty,
              let coverURL, !coverURL.isEmpty else { return nil }
        let started = Date()
        AIGenerationState.shared.set("AI 动态封面生成中…")
        defer { AIGenerationState.shared.set(nil) }
        do {
            let remote: URL
            switch provider {
            case .wanxiang:
                remote = try await wanxiang(key: key, coverURL: coverURL,
                                            prompt: prompt, started: started)
            case .hailuo:
                remote = try await hailuo(key: key, coverURL: coverURL,
                                          prompt: prompt, started: started)
            }
            let (temp, response) = try await URLSession.shared.download(from: remote)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            let data = try Data(contentsOf: temp)
            guard Int64(data.count) <= MotionCoverStore.maximumFileBytes, data.count > 10_000 else {
                return nil
            }
            try data.write(to: destination, options: .atomic)
            return destination
        } catch {
            Self.log.warning("AI 动态封面生成失败，已落下一层")
            return nil
        }
    }

    private func tick(_ started: Date) {
        let seconds = Int(Date().timeIntervalSince(started))
        AIGenerationState.shared.set("AI 动态封面生成中…已等待 \(seconds) 秒（通常几十秒到几分钟）")
    }

    private func postJSON(_ url: URL, key: String, body: [String: Any],
                          extraHeaders: [String: String] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (field, value) in extraHeaders { request.setValue(value, forHTTPHeaderField: field) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.badServerResponse)
        }
        return json
    }

    private func getJSON(_ url: URL, key: String) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.badServerResponse)
        }
        return json
    }

    // MARK: 万相 (DashScope async video synthesis)

    private func wanxiang(key: String, coverURL: String, prompt: String,
                          started: Date) async throws -> URL {
        let create = URL(string:
            "https://dashscope.aliyuncs.com/api/v1/services/aigc/video-generation/video-synthesis")!
        let body: [String: Any] = [
            "model": "wan2.2-i2v-flash",
            "input": ["prompt": prompt, "img_url": coverURL],
            "parameters": ["resolution": "720P", "duration": 5, "prompt_extend": false],
        ]
        let created = try await postJSON(create, key: key, body: body,
                                         extraHeaders: ["X-DashScope-Async": "enable"])
        guard let output = created["output"] as? [String: Any],
              let taskID = output["task_id"] as? String else {
            throw URLError(.badServerResponse)
        }
        let poll = URL(string: "https://dashscope.aliyuncs.com/api/v1/tasks/\(taskID)")!
        for _ in 0..<48 {
            try await Task.sleep(for: .seconds(10))
            tick(started)
            let result = try await getJSON(poll, key: key)
            guard let out = result["output"] as? [String: Any],
                  let status = out["task_status"] as? String else { continue }
            switch status {
            case "SUCCEEDED":
                guard let video = out["video_url"] as? String,
                      let url = URL(string: video) else { throw URLError(.badServerResponse) }
                return url
            case "FAILED", "CANCELED":
                throw URLError(.badServerResponse)
            default:
                continue
            }
        }
        throw URLError(.timedOut)
    }

    // MARK: 海螺 (MiniMax video generation)

    private func hailuo(key: String, coverURL: String, prompt: String,
                        started: Date) async throws -> URL {
        let create = URL(string: "https://api.minimaxi.com/v1/video_generation")!
        let body: [String: Any] = [
            "model": "MiniMax-Hailuo-02",
            "prompt": prompt,
            "first_frame_image": coverURL,
            "duration": 6,
            "resolution": "768P",
        ]
        let created = try await postJSON(create, key: key, body: body)
        guard let taskID = created["task_id"] as? String else {
            throw URLError(.badServerResponse)
        }
        for _ in 0..<48 {
            try await Task.sleep(for: .seconds(10))
            tick(started)
            let poll = URL(string:
                "https://api.minimaxi.com/v1/query/video_generation?task_id=\(taskID)")!
            let result = try await getJSON(poll, key: key)
            switch result["status"] as? String {
            case "Success":
                guard let fileID = result["file_id"] as? String else {
                    throw URLError(.badServerResponse)
                }
                let retrieve = URL(string:
                    "https://api.minimaxi.com/v1/files/retrieve?file_id=\(fileID)")!
                let file = try await getJSON(retrieve, key: key)
                guard let info = file["file"] as? [String: Any],
                      let download = info["download_url"] as? String,
                      let url = URL(string: download) else {
                    throw URLError(.badServerResponse)
                }
                return url
            case "Fail":
                throw URLError(.badServerResponse)
            default:
                continue
            }
        }
        throw URLError(.timedOut)
    }
}
