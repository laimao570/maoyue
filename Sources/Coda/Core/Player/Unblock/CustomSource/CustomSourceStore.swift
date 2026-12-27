import Foundation
import os.log

/// One imported LX Music custom-source script.
struct CustomSource: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var summary: String
    var version: String
    var author: String
    var homepage: String
    var script: String
    /// Where an online import came from, for re-downloading.
    var sourceURL: String?
    var isEnabled: Bool
    var importedAt: Date
    /// Platforms and tiers from the last successful load, shown before loading again.
    var capabilities: [String: [String]]?
    /// Fastest node latency from the last speed test; nil with a
    /// `speedTestedAt` means every node was unreachable. Persisted so
    /// playback can try scripts fastest-first without re-testing.
    var speedMilliseconds: Int? = nil
    var speedTestedAt: Date? = nil

    var info: [String: String] {
        ["name": name, "description": summary, "version": version, "author": author,
         "homepage": homepage, "rawScript": script]
    }
}

/// One line of the import log shown in Settings → 自定义音源 → 最近导入诊断:
/// every picked file (and link/clipboard import) leaves a visible
/// success/failure entry with the reason, so a failed import can never
/// again look like "nothing happened". Only the file name, the source's
/// declared name and our own message are kept — never script content or
/// other header fields (some scripts carry keys in their header).
struct CustomSourceImportDiagnostic: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var date: Date
    var fileName: String
    var sourceName: String?
    var succeeded: Bool
    var message: String
}

/// The user's imported audio sources: stored in Application Support, tried in
/// list order before the built-in platforms. Scripts are evaluated only when a
/// track needs them or the settings page is open.
@MainActor
final class CustomSourceStore: ObservableObject {
    static let shared = CustomSourceStore()

    enum Status: Equatable {
        case idle
        case loading
        case ready
        case failed(String)
    }

    enum ImportError: LocalizedError {
        case empty, tooLarge, notScript, undecodable, invalidURL, download(Int), saveFailed(String)

        var errorDescription: String? {
            switch self {
            case .empty: return String(localized: "文件为空")
            case .tooLarge: return String(localized: "脚本超过 5 MB")
            case .notScript: return String(localized: "不是落雪音源脚本（没找到 lx 接口），请确认选的是 .js 音源文件")
            case .undecodable: return String(localized: "文件编码无法识别（不是 UTF-8/UTF-16/GBK 文本），请确认选的是 .js 音源文件")
            case .invalidURL: return String(localized: "请输入 http 或 https 链接")
            case .download(let status): return String(localized: "下载失败（HTTP \(status)）")
            case .saveFailed(let reason): return String(localized: "保存音源失败：\(reason)")
            }
        }
    }

    static let maximumScriptSize = 5 * 1024 * 1024
    private static let log = Logger(subsystem: "com.5suodiaowei.heartbeat", category: "custom-source")

    @Published private(set) var sources: [CustomSource] = []
    @Published private(set) var statuses: [String: Status] = [:]
    @Published private(set) var updateNotices: [String: LXScriptRuntime.UpdateNotice] = [:]
    /// Newest first, capped; persisted next to `sources.json`.
    @Published private(set) var importDiagnostics: [CustomSourceImportDiagnostic] = []

    private var runtimes: [String: LXScriptRuntime] = [:]
    private var loading: [String: Task<LXScriptRuntime.Capabilities, Error>] = [:]
    /// Per-script load generation: an unload/reload while a load
    /// is in flight must not let the stale load clear the new
    /// load's entry or overwrite its runtime (two JS contexts
    /// for one script, the loser never closed).
    private var loadGenerations: [String: Int] = [:]
    /// Tail of the load queue: scripts initialise one at a time.
    /// LX Music (desktop and mobile) only ever runs one custom
    /// source at once; loading every enabled script concurrently
    /// after a batch import spun up dozens of JS contexts doing
    /// network init at once, so most hit the init timeout and
    /// showed as failed imports. Serialised, each gets its full
    /// timeout budget on an idle machine.
    private var loadTail: Task<Void, Never>?
    private let fileURL: URL
    private var diagnosticsURL: URL {
        fileURL.deletingPathExtension().appendingPathExtension("import-diagnostics.json")
    }

    init(fileURL: URL = CodaDirectories.applicationSupport("CustomSources").appendingPathComponent("sources.json")) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: diagnosticsURL),
           let stored = try? JSONDecoder().decode([CustomSourceImportDiagnostic].self, from: data) {
            importDiagnostics = stored
        }
        if let data = try? Data(contentsOf: fileURL) {
            if let stored = try? JSONDecoder().decode([CustomSource].self, from: data) {
                sources = stored
            } else if !data.isEmpty {
                // Never silently start from an empty list: the saved file
                // is left untouched until the next successful import, and
                // the reason is visible in the import diagnostics.
                recordDiagnostic(fileName: "sources.json", sourceName: nil, succeeded: false,
                                 message: String(localized: "已保存的音源列表读取失败（文件损坏或格式不兼容），列表暂时为空；重新导入即可，旧文件未被删除"))
            }
        }
    }

    // MARK: - Import diagnostics

    /// Appends one visible import-log entry (newest first, capped at 80)
    /// and persists it. Messages are truncated; script content and header
    /// fields other than the declared name are never recorded.
    func recordDiagnostic(fileName: String, sourceName: String?, succeeded: Bool, message: String) {
        let entry = CustomSourceImportDiagnostic(
            id: UUID().uuidString, date: Date(),
            fileName: String(fileName.prefix(120)),
            sourceName: sourceName.map { String($0.prefix(48)) },
            succeeded: succeeded,
            message: String(message.prefix(300)))
        importDiagnostics.insert(entry, at: 0)
        if importDiagnostics.count > 80 { importDiagnostics.removeLast(importDiagnostics.count - 80) }
        if let data = try? JSONEncoder().encode(importDiagnostics) {
            try? FileManager.default.createDirectory(at: diagnosticsURL.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? data.write(to: diagnosticsURL, options: .atomic)
        }
        if succeeded {
            Self.log.info("import ok file=\(entry.fileName, privacy: .public)")
        } else {
            Self.log.error("import failed file=\(entry.fileName, privacy: .public) reason=\(entry.message, privacy: .public)")
        }
    }

    func clearImportDiagnostics() {
        importDiagnostics = []
        try? FileManager.default.removeItem(at: diagnosticsURL)
    }

    var enabledSources: [CustomSource] { sources.filter(\.isEnabled) }
    var hasEnabledSources: Bool { sources.contains(where: \.isEnabled) }

    /// Enabled sources in playback trial order: speed-tested reachable
    /// first (fastest node first), then untested in list order (import
    /// order, or the user's manual / speed-sorted list order), then
    /// tested-but-unreachable last.
    var rankedEnabledSources: [CustomSource] { Self.ranked(enabledSources) }

    nonisolated static func ranked(_ sources: [CustomSource]) -> [CustomSource] {
        func rank(_ source: CustomSource) -> (Int, Int) {
            if let ms = source.speedMilliseconds { return (0, ms) }
            return source.speedTestedAt == nil ? (1, 0) : (2, 0)
        }
        return sources.enumerated().sorted { lhs, rhs in
            let left = rank(lhs.element), right = rank(rhs.element)
            return left == right ? lhs.offset < rhs.offset : left < right
        }.map(\.element)
    }

    /// Persists a speed-test outcome (fastest reachable node, or nil
    /// when every node was unreachable) for playback ordering.
    func recordSpeed(id: String, milliseconds: Int?) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[index].speedMilliseconds = milliseconds
        sources[index].speedTestedAt = Date()
        save()
        // Ranking changed: a remembered custom-source miss was
        // earned by the old top scripts and must not block retries.
        Task { await UnblockFailureMemory.shared.removeAll() }
    }

    // MARK: - Import

    /// Imports a script file; an existing source with the same name is replaced.
    @discardableResult
    func importScript(_ data: Data, fileName: String, sourceURL: String? = nil) async throws -> CustomSource {
        do {
            guard !data.isEmpty else { throw ImportError.empty }
            guard data.count <= Self.maximumScriptSize else { throw ImportError.tooLarge }
            guard let text = Self.decodeScript(data) else {
                throw ImportError.undecodable
            }
            let source = try upsert(script: text, fallbackName: (fileName as NSString).deletingPathExtension, sourceURL: sourceURL)
            recordDiagnostic(fileName: fileName, sourceName: source.name, succeeded: true,
                             message: String(localized: "已导入并保存「\(source.name)」（\(data.count) 字节），正在后台加载验证"))
            // Importing must not wait for the script to initialise: init can do
            // network requests and take up to the 12 s timeout per file, so a
            // batch import looked stuck and a slow script read as "cannot
            // import" even though the source was already saved. Load in the
            // background; the row shows 加载中/可用/失败 as it settles, and
            // the load outcome is appended to the import diagnostics.
            Task { _ = try? await capabilities(of: source.id, recordLoadDiagnostic: true) }
            return source
        } catch {
            recordDiagnostic(fileName: fileName, sourceName: nil, succeeded: false,
                             message: error.localizedDescription)
            throw error
        }
    }

    /// Decodes a script file. Scripts saved on Windows or passed through
    /// chat apps arrive as UTF-8 with BOM, UTF-16, or GBK/GB18030; the old
    /// UTF-8/UTF-16-only decode rejected GBK scripts as "not a script".
    nonisolated static func decodeScript(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(3))
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(data: data.dropFirst(3), encoding: .utf8)
        }
        if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        // UTF-16 without a BOM (some Windows editors): ASCII bytes
        // interleaved with NULs are also "valid" UTF-8, so without this
        // check the script decoded with NULs throughout, its header was
        // never found and the JS parser choked — a valid file that
        // simply would not import.
        if data.count >= 4, data.count % 2 == 0 {
            let sample = [UInt8](data.prefix(512))
            let pairs = sample.count / 2
            let nulHigh = (0..<pairs).filter { sample[$0 * 2 + 1] == 0 && sample[$0 * 2] != 0 }.count
            let nulLow = (0..<pairs).filter { sample[$0 * 2] == 0 && sample[$0 * 2 + 1] != 0 }.count
            if nulHigh > pairs * 3 / 4 {
                return String(data: data, encoding: .utf16LittleEndian)
            }
            if nulLow > pairs * 3 / 4 {
                return String(data: data, encoding: .utf16BigEndian)
            }
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let text = String(data: data, encoding: gb18030) { return text }
        return String(data: data, encoding: .utf16)
    }

    /// Adds or replaces (by name) a source without loading it.
    @discardableResult
    private func upsert(script rawText: String, fallbackName: String, sourceURL: String?, isEnabled: Bool? = nil) throws -> CustomSource {
        // A leading BOM breaks the header-comment check and the JS parser.
        let text = rawText.hasPrefix("\u{FEFF}") ? String(rawText.dropFirst()) : rawText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ImportError.empty }
        guard text.utf8.count <= Self.maximumScriptSize else { throw ImportError.tooLarge }
        guard text.contains("lx") || text.contains("LX") || text.contains("musicUrl")
                || text.contains("EVENT_NAMES") || text.contains("inited") else {
            throw ImportError.notScript
        }
        let header = Self.header(of: text)
        let name = header["name"].flatMap { $0.isEmpty ? nil : $0 } ?? (fallbackName.isEmpty ? String(localized: "未命名音源") : fallbackName)
        let existing = sources.firstIndex { $0.name == String(name.prefix(48)) }
        let source = CustomSource(
            id: existing.map { sources[$0].id } ?? UUID().uuidString,
            name: String(name.prefix(48)),
            summary: String((header["description"] ?? "").prefix(200)),
            version: String((header["version"] ?? "").prefix(24)),
            author: String((header["author"] ?? "").prefix(48)),
            homepage: String((header["homepage"] ?? "").prefix(200)),
            script: text,
            sourceURL: sourceURL,
            isEnabled: isEnabled ?? existing.map { sources[$0].isEnabled } ?? true,
            importedAt: Date(),
            capabilities: nil)
        let previous = sources
        if let existing {
            sources[existing] = source
        } else {
            sources.append(source)
        }
        unload(source.id)
        do {
            try saveOrThrow()
            // A new or replaced script must not inherit the old
            // script's remembered misses (same name keeps the same id).
            Task { await UnblockFailureMemory.shared.removeAll() }
        } catch {
            // Never report success for a source that did not reach disk:
            // it would vanish on relaunch and look like a failed import.
            sources = previous
            throw ImportError.saveFailed(error.localizedDescription)
        }
        return source
    }

    // MARK: - Clipboard

    private struct Export: Codable {
        struct Item: Codable {
            let name: String?
            let script: String
            let sourceURL: String?
            let isEnabled: Bool
        }
        var format = Self.formatName
        var version = 1
        let sources: [Item]
        static let formatName = "coda.custom-sources"
    }

    /// Every source, in order, with its script and on/off state.
    func exportData() throws -> String {
        let export = Export(sources: sources.map { .init(name: $0.name, script: $0.script, sourceURL: $0.sourceURL, isEnabled: $0.isEnabled) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(export), as: UTF8.self)
    }

    /// Imports an export from `exportData`, a single script, or download links
    /// (one per line). Returns how many sources were added or replaced.
    func importData(_ text: String) async throws -> Int {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ImportError.empty }
        if let data = trimmed.data(using: .utf8),
           let export = try? JSONDecoder().decode(Export.self, from: data), export.format == Export.formatName {
            var count = 0
            for item in export.sources {
                do {
                    let source = try upsert(script: item.script, fallbackName: item.name ?? "", sourceURL: item.sourceURL, isEnabled: item.isEnabled)
                    recordDiagnostic(fileName: String(localized: "剪贴板"), sourceName: source.name,
                                     succeeded: true, message: String(localized: "已导入并保存「\(source.name)」"))
                    count += 1
                } catch {
                    // Per-item reasons used to be swallowed by `try?`:
                    // a clipboard batch could half-import with no trace.
                    recordDiagnostic(fileName: item.name ?? String(localized: "剪贴板"), sourceName: nil,
                                     succeeded: false, message: error.localizedDescription)
                }
            }
            guard count > 0 else { throw ImportError.notScript }
            Task { await loadEnabled() }
            return count
        }
        let lines = trimmed.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if lines.allSatisfy({ $0.lowercased().hasPrefix("http://") || $0.lowercased().hasPrefix("https://") }) {
            var count = 0
            var lastError: Error?
            for line in lines {
                do { _ = try await importOnline(line); count += 1 } catch { lastError = error }
            }
            if count == 0, let lastError { throw lastError }
            return count
        }
        do {
            let source = try upsert(script: trimmed, fallbackName: "", sourceURL: nil)
            recordDiagnostic(fileName: String(localized: "剪贴板"), sourceName: source.name,
                             succeeded: true, message: String(localized: "已导入并保存「\(source.name)」，正在后台加载验证"))
            Task { _ = try? await capabilities(of: source.id, recordLoadDiagnostic: true) }
            return 1
        } catch {
            recordDiagnostic(fileName: String(localized: "剪贴板"), sourceName: nil,
                             succeeded: false, message: error.localizedDescription)
            throw error
        }
    }

    func importOnline(_ address: String) async throws -> CustomSource {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            recordDiagnostic(fileName: String(localized: "链接导入"), sourceName: nil,
                             succeeded: false, message: ImportError.invalidURL.localizedDescription)
            throw ImportError.invalidURL
        }
        // Diagnostics keep only the file name, never the full link
        // (query strings can carry tokens).
        let fileName = url.lastPathComponent.isEmpty ? (url.host ?? String(localized: "链接导入")) : url.lastPathComponent
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw ImportError.download(http.statusCode)
            }
            return try await importScript(data, fileName: fileName, sourceURL: url.absoluteString)
        } catch let error as ImportError {
            // importScript already recorded its own failures.
            if case .download = error {
                recordDiagnostic(fileName: fileName, sourceName: nil,
                                 succeeded: false, message: error.localizedDescription)
            }
            throw error
        } catch {
            recordDiagnostic(fileName: fileName, sourceName: nil, succeeded: false,
                             message: String(localized: "下载失败：\(error.localizedDescription)"))
            throw error
        }
    }

    /// Reads `@name`, `@version` and similar tags from the leading
    /// comments. Scripts in the wild spell the header several ways —
    /// one `/** … */` block, several blocks, `// @name …` line
    /// comments, a shebang or `'use strict'` before it, `@name: …`
    /// with a colon — and the old single-block-at-offset-0 rule missed
    /// the name for all of those (the source then imported under the
    /// file name, or collided with another unnamed import and replaced
    /// it). Only comments before the first real code are read, so a
    /// `@name` mentioned later in the script is never picked up.
    nonisolated static func header(of script: String) -> [String: String] {
        var fields: [String: String] = [:]
        func collect(_ line: Substring) {
            let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: "* \t!/"))
            guard trimmed.hasPrefix("@") else { return }
            let body = trimmed.dropFirst()
            let key = body.prefix { !$0.isWhitespace && $0 != ":" }
            guard !key.isEmpty, fields[String(key)] == nil else { return }
            let value = body.dropFirst(key.count)
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t:"))
            fields[String(key)] = value
        }
        var rest = Substring(script.hasPrefix("\u{FEFF}") ? String(script.dropFirst()) : script)
        // Bound the scan: headers live at the top, never megabytes in.
        if rest.count > 16_384 { rest = rest.prefix(16_384) }
        while true {
            rest = rest.drop { $0.isWhitespace }
            if rest.hasPrefix("#!") || rest.hasPrefix("//") {
                guard let newline = rest.firstIndex(where: \.isNewline) else {
                    collect(rest)
                    return fields
                }
                collect(rest[..<newline])
                rest = rest[newline...]
            } else if rest.hasPrefix("/*") {
                guard let end = rest.range(of: "*/") else { return fields }
                for line in rest[rest.index(rest.startIndex, offsetBy: 2)..<end.lowerBound]
                    .split(whereSeparator: \.isNewline) {
                    collect(line)
                }
                rest = rest[end.upperBound...]
            } else if rest.hasPrefix("'use strict'") || rest.hasPrefix("\"use strict\"") {
                rest = rest.dropFirst(12)
                if rest.hasPrefix(";") { rest = rest.dropFirst() }
            } else {
                return fields
            }
        }
    }

    // MARK: - Editing

    func setEnabled(_ id: String, _ enabled: Bool) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[index].isEnabled = enabled
        if !enabled { unload(id) }
        save()
        Task { await UnblockFailureMemory.shared.removeAll() }
    }

    func move(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        sources.move(fromOffsets: offsets, toOffset: destination)
        save()
        Task { await UnblockFailureMemory.shared.removeAll() }
    }

    /// Reorders sources to the given id sequence (ids not named
    /// keep their relative order at the end) and persists it.
    /// Playback tries enabled sources top to bottom, so this is
    /// also the playback selection order.
    func reorder(ids: [String]) {
        let rank = Dictionary(uniqueKeysWithValues:
            ids.enumerated().map { ($0.element, $0.offset) })
        sources = sources.enumerated().sorted { lhs, rhs in
            let left = rank[lhs.element.id] ?? Int.max
            let right = rank[rhs.element.id] ?? Int.max
            return left == right ? lhs.offset < rhs.offset : left < right
        }.map(\.element)
        save()
        Task { await UnblockFailureMemory.shared.removeAll() }
    }

    func remove(_ id: String) {
        unload(id)
        sources.removeAll { $0.id == id }
        statuses[id] = nil
        updateNotices[id] = nil
        save()
        Task { await UnblockFailureMemory.shared.removeAll() }
    }

    func reload(_ id: String) async {
        unload(id)
        _ = try? await capabilities(of: id)
    }

    /// Loads every enabled script so the settings page can show what each offers.
    func loadEnabled() async {
        for source in enabledSources where runtimes[source.id] == nil && loading[source.id] == nil {
            _ = try? await capabilities(of: source.id)
        }
    }

    // MARK: - Runtimes

    /// The loaded runtime and its declared platforms, loading the script on first use.
    func runtime(for id: String) async throws -> (LXScriptRuntime, LXScriptRuntime.Capabilities) {
        let capabilities = try await capabilities(of: id)
        guard let runtime = runtimes[id] else { throw LXScriptRuntime.RuntimeError.notLoaded }
        return (runtime, capabilities)
    }

    @discardableResult
    private func capabilities(of id: String, recordLoadDiagnostic: Bool = false) async throws -> LXScriptRuntime.Capabilities {
        guard recordLoadDiagnostic else { return try await loadCapabilities(of: id) }
        // Only import-triggered loads are logged (page-open loads would
        // flood the diagnostics); the outcome settles whenever the
        // serial load queue reaches this script.
        let name = sources.first(where: { $0.id == id })?.name ?? id
        do {
            let capabilities = try await loadCapabilities(of: id)
            if capabilities.isEmpty {
                recordDiagnostic(fileName: name, sourceName: name, succeeded: false,
                                 message: String(localized: "已保存，但加载后没有声明可用的平台（脚本可能已失效）"))
            } else {
                let platforms = capabilities.keys.sorted().joined(separator: "、")
                recordDiagnostic(fileName: name, sourceName: name, succeeded: true,
                                 message: String(localized: "加载成功，可用平台：\(platforms)"))
            }
            return capabilities
        } catch {
            if !(error is CancellationError), sources.contains(where: { $0.id == id }) {
                recordDiagnostic(fileName: name, sourceName: name, succeeded: false,
                                 message: String(localized: "已保存，但加载失败：\(error.localizedDescription)"))
            }
            throw error
        }
    }

    @discardableResult
    private func loadCapabilities(of id: String) async throws -> LXScriptRuntime.Capabilities {
        if let task = loading[id] { return try await task.value }
        guard let source = sources.first(where: { $0.id == id }) else { throw LXScriptRuntime.RuntimeError.notLoaded }
        // A poisoned runtime's queue is stuck in a synchronous
        // script loop and will never answer again. Evict it and
        // load a fresh context below instead of handing the dead
        // runtime to every later track (and, through the serial
        // load chain, delaying every other script behind it).
        if let existing = runtimes[id], existing.isPoisoned {
            runtimes.removeValue(forKey: id)
            existing.close()
            statuses[id] = .idle
        }
        if runtimes[id] != nil { return source.capabilities ?? [:] }

        let runtime = LXScriptRuntime(name: source.name)
        runtime.onUpdateNotice = { [weak self] notice in
            Task { @MainActor in self?.updateNotices[id] = notice }
        }
        let generation = (loadGenerations[id] ?? 0) + 1
        loadGenerations[id] = generation
        let previous = loadTail
        let task = Task { () async throws -> LXScriptRuntime.Capabilities in
            await previous?.value
            try Task.checkCancellation()
            statuses[id] = .loading
            return try await runtime.load(script: source.script, info: source.info)
        }
        loading[id] = task
        loadTail = Task { _ = try? await task.value }
        defer { if loadGenerations[id] == generation { loading[id] = nil } }
        do {
            let capabilities = try await task.value
            // A newer import, removal or reload replaced this
            // load while it ran.
            guard loadGenerations[id] == generation,
                  sources.first(where: { $0.id == id })?.script == source.script else {
                runtime.close()
                throw LXScriptRuntime.RuntimeError.notLoaded
            }
            runtimes[id] = runtime
            statuses[id] = capabilities.isEmpty ? .failed(String(localized: "脚本没有声明可用的平台")) : .ready
            if let index = sources.firstIndex(where: { $0.id == id }), sources[index].capabilities != capabilities {
                sources[index].capabilities = capabilities
                save()
            }
            return capabilities
        } catch {
            runtime.close()
            if loadGenerations[id] == generation,
               sources.contains(where: { $0.id == id }), !(error is CancellationError) {
                statuses[id] = .failed(error.localizedDescription)
            }
            Self.log.error("load script=\(source.name, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    private func unload(_ id: String) {
        loadGenerations[id] = (loadGenerations[id] ?? 0) + 1
        loading[id]?.cancel()
        loading[id] = nil
        runtimes.removeValue(forKey: id)?.close()
        statuses[id] = .idle
        updateNotices[id] = nil
    }

    private func save() {
        do {
            try saveOrThrow()
        } catch {
            Self.log.error("save error=\(error.localizedDescription, privacy: .public)")
        }
    }

    private func saveOrThrow() throws {
        let data = try JSONEncoder().encode(sources)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
    }
}
