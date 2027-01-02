import Foundation

/// Looks up the latest GitHub release. iOS has no Sparkle, so Settings
/// offers a manual check that links to the release page for re-sideloading.
enum ReleaseChecker {
    enum UpdateError: LocalizedError {
        case noRelease
        case rateLimited
        var errorDescription: String? {
            switch self {
            case .noRelease: return "Meowlody 暂无已发布版本，请稍后再检查更新。"
            case .rateLimited: return "检查更新太频繁了，请稍后再试。"
            }
        }
    }

    struct Release {
        let version: String
        /// The release page (fallback download link).
        let url: URL
        /// Direct download URL of the iOS IPA asset, when present.
        let ipaURL: URL?
        /// Release notes (GitHub release body), cleaned for display.
        let notes: String?
    }

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    static func latest() async throws -> Release {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(CodaIdentity.releaseRepository)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        // GitHub's API is unauthenticated here (public repo, no login
        // needed); it only asks for an identifying User-Agent.
        request.setValue("Meowlody/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        return try parseLatest(data: data, response: response)
    }

    static func parseLatest(data: Data, response: URLResponse) throws -> Release {
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 404 { throw UpdateError.noRelease }
        // Unauthenticated GitHub API allows 60 requests/hour/IP; surface
        // that as a plain retry message on a manual check. Automatic
        // checks stay silent either way (see IOSUpdater).
        if http.statusCode == 403 || http.statusCode == 429 { throw UpdateError.rateLimited }
        guard (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = obj["tag_name"] as? String,
              let html = obj["html_url"] as? String, let url = URL(string: html)
        else { throw NeteaseAPIError.decoding("release") }
        let assets = obj["assets"] as? [[String: Any]] ?? []
        let ipas = assets.filter { ($0["name"] as? String)?.lowercased().hasSuffix(".ipa") == true }
        // Single-version releases carry one unsigned IPA; prefer it if a
        // release ever carries more than one .ipa asset.
        let ipa = ipas.first { ($0["name"] as? String)?.lowercased().contains("unsigned") == true } ?? ipas.first
        let ipaURL = (ipa?["browser_download_url"] as? String).flatMap(URL.init)
        return Release(version: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag,
                       url: url, ipaURL: ipaURL,
                       notes: cleanedNotes(obj["body"] as? String))
    }

    /// Strips markdown scaffolding from a release body so the update sheet
    /// can show plain classified notes （修复 / 优化 / 新增 headings kept).
    static func cleanedNotes(_ body: String?) -> String? {
        guard let body else { return nil }
        var lines: [String] = []
        for raw in body.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("## ") || line.hasPrefix("# ") {
                // Keep the classified headings （修复 / 优化 / 新增） even
                // when a release body writes them as ## instead of ###;
                // drop the version title and other scaffolding.
                let heading = String(line.drop(while: { $0 == "#" })).trimmingCharacters(in: .whitespaces)
                if ["修复", "优化", "新增"].contains(heading) { lines.append(heading) }
                continue
            }
            if line.hasPrefix("###") {
                line = String(line.drop(while: { $0 == "#" })).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
                line = "· " + String(line.dropFirst(2))
            }
            if line == "---" || line == "***" || line.hasPrefix("|") { continue }
            line = line.replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "__", with: "")
                .replacingOccurrences(of: "`", with: "")
            // [text](url) -> text
            if let regex = try? NSRegularExpression(pattern: "\\[([^\\]]+)\\]\\([^)]*\\)") {
                line = regex.stringByReplacingMatches(
                    in: line, range: NSRange(line.startIndex..., in: line), withTemplate: "$1")
            }
            if !line.isEmpty { lines.append(line) }
        }
        let text = lines.joined(separator: "\n")
        return text.isEmpty ? nil : text
    }

    /// True when `remote` is newer than `local` (numeric dotted compare).
    /// A leading "v" and a "-beta" style suffix are understood: the old
    /// compare read "1.3.5-beta" as 1.3.0, so a beta release never
    /// counted as newer than 1.3.4, and the final 1.3.5 never counted
    /// as newer than its own beta.
    static func isNewer(_ remote: String, than local: String) -> Bool {
        func parse(_ version: String) -> (numbers: [Int], isPrerelease: Bool) {
            var text = version.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("v") || text.hasPrefix("V") { text = String(text.dropFirst()) }
            let isPrerelease = text.contains("-")
            let core = text.split(separator: "-", maxSplits: 1).first.map(String.init) ?? text
            let numbers = core.split(separator: ".").map { part in
                Int(part.prefix(while: { $0.isNumber })) ?? 0
            }
            return (numbers, isPrerelease)
        }
        let a = parse(remote), b = parse(local)
        for i in 0..<max(a.numbers.count, b.numbers.count) {
            let x = i < a.numbers.count ? a.numbers[i] : 0
            let y = i < b.numbers.count ? b.numbers[i] : 0
            if x != y { return x > y }
        }
        // Same numbers: the final release is newer than its prerelease.
        return b.isPrerelease && !a.isPrerelease
    }
}
