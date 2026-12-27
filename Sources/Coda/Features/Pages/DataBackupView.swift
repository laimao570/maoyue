import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

/// 全量数据备份：设置/布局（UserDefaults）+ 登录账号 + 自定义音源，
/// 导出为一个文件，换包名/换机导入恢复。文件含登录凭证，勿分享。
enum AppDataBackup {
    struct Payload: Codable {
        let format: String
        let version: Int
        let exportedAt: Date
        /// UserDefaults 值以 plist 归档 base64 保存，类型不丢。
        let defaults: [String: String]
        let loginData: String?
        let customSources: String?
    }

    @MainActor
    static func exportFile() throws -> URL {
        var defaults: [String: String] = [:]
        for (key, value) in UserDefaults.standard.dictionaryRepresentation() {
            if key.hasPrefix("com.apple.") || key.hasPrefix("WebKit") { continue }
            if let data = try? PropertyListSerialization.data(
                fromPropertyList: value, format: .binary, options: 0) {
                defaults[key] = data.base64EncodedString()
            }
        }
        let payload = Payload(
            format: "meowlody-backup", version: 1, exportedAt: Date(),
            defaults: defaults,
            loginData: try? MusicAccountManager.shared.exportLoginData(),
            customSources: try? CustomSourceStore.shared.exportData())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Meowlody-备份.meowlodybackup")
        try encoder.encode(payload).write(to: url, options: .atomic)
        return url
    }

    @MainActor
    static func importFile(_ url: URL) async throws -> String {
        let data = try Data(contentsOf: url)
        guard data.count <= 50_000_000 else { throw BackupError.invalid }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(Payload.self, from: data),
              payload.format == "meowlody-backup", payload.version == 1
        else { throw BackupError.invalid }
        for (key, encoded) in payload.defaults {
            guard let raw = Data(base64Encoded: encoded),
                  let value = try? PropertyListSerialization.propertyList(
                    from: raw, options: [], format: nil) else { continue }
            UserDefaults.standard.set(value, forKey: key)
        }
        var notes: [String] = ["设置与布局已恢复"]
        if let login = payload.loginData,
           let count = try? MusicAccountManager.shared.importLoginData(login) {
            notes.append("登录账号 \(count) 个")
        }
        if let sources = payload.customSources,
           let count = try? await CustomSourceStore.shared.importData(sources) {
            notes.append("自定义音源 \(count) 个")
        }
        return notes.joined(separator: "，") + "。请完全退出 App 再打开生效。"
    }

    enum BackupError: LocalizedError {
        case invalid
        var errorDescription: String? { "不是有效的 Meowlody 备份文件，或版本不受支持。" }
    }
}

struct DataBackupView: View {
    @State private var exportURL: URL?
    @State private var message: String?
    @State private var showsImporter = false

    var body: some View {
        Form {
            Section {
                Text("把设置、布局、登录账号、自定义音源导出成一个文件。以后换包名、换手机，在新 App 里导入这个文件就能恢复。")
                Text("⚠️ 备份文件包含登录凭证，拿到文件的人能登录你的账号。只存自己手里，不要发给任何人。")
                    .foregroundStyle(.orange)
            }
            Section {
                Button {
                    do { exportURL = try AppDataBackup.exportFile() }
                    catch { message = error.localizedDescription }
                } label: { Label("导出全部数据", systemImage: "square.and.arrow.up") }
                if let exportURL {
                    ShareLink(item: exportURL) {
                        Label("保存 / 分享备份文件", systemImage: "doc.badge.plus")
                    }
                }
                Button { showsImporter = true } label: {
                    Label("从备份文件导入", systemImage: "square.and.arrow.down")
                }
            }
            if let message { Section { Text(message) } }
        }
        .navigationTitle("数据导出与导入")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showsImporter,
                      allowedContentTypes: [.data, .json]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            Task {
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do { message = try await AppDataBackup.importFile(url) }
                catch { message = error.localizedDescription }
            }
        }
    }
}
