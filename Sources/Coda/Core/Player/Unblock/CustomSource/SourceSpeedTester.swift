// SPDX-License-Identifier: AGPL-3.0-or-later
// 音源节点测速：提取脚本里引用的服务地址，逐个真实请求计时。
// 测的是脚本声明的节点连通性与延迟，不保证歌曲一定能播。

import Foundation

struct SourceNodeSpeed: Identifiable, Equatable {
    let host: String
    /// Round-trip milliseconds; nil = unreachable / timed out.
    let milliseconds: Int?
    var id: String { host }
    var label: String {
        milliseconds.map { "\($0) ms" } ?? String(localized: "不可达")
    }
}

enum SourceSpeedTester {
    /// Hosts referenced by a custom-source script, in first-seen order.
    static func nodes(in script: String) -> [URL] {
        let pattern = #"https?://[A-Za-z0-9.\-]+(?::\d+)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = script as NSString
        var seen = Set<String>()
        var urls: [URL] = []
        for match in regex.matches(in: script, range: NSRange(location: 0, length: ns.length)) {
            let text = ns.substring(with: match.range)
            guard let url = URL(string: text), let host = url.host,
                  seen.insert(url.port.map { "\(host):\($0)" } ?? host).inserted else { continue }
            urls.append(url)
            if urls.count >= 12 { break }
        }
        return urls
    }

    /// Times one lightweight request per node (HEAD, falling back to a
    /// ranged GET for servers that reject HEAD). 6s timeout per node,
    /// nodes measured concurrently.
    static func test(script: String) async -> [SourceNodeSpeed] {
        let nodes = nodes(in: script)
        return await withTaskGroup(of: SourceNodeSpeed.self) { group in
            for url in nodes {
                group.addTask { await measure(url) }
            }
            var results: [SourceNodeSpeed] = []
            for await result in group { results.append(result) }
            return results.sorted {
                ($0.milliseconds ?? .max) < ($1.milliseconds ?? .max)
            }
        }
    }

    private static func measure(_ url: URL) async -> SourceNodeSpeed {
        let host = url.host.map { base in url.port.map { "\(base):\($0)" } ?? base }
            ?? url.absoluteString
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 6
        configuration.timeoutIntervalForResource = 6
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let start = ContinuousClock.now
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        do {
            let (_, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse,
               http.statusCode == 405 || http.statusCode == 501 {
                var get = URLRequest(url: url)
                get.setValue("bytes=0-0", forHTTPHeaderField: "Range")
                _ = try await session.data(for: get)
            }
            let elapsed = ContinuousClock.now - start
            let ms = Int(elapsed.components.seconds * 1000
                + elapsed.components.attoseconds / 1_000_000_000_000_000)
            return SourceNodeSpeed(host: host, milliseconds: max(ms, 1))
        } catch {
            return SourceNodeSpeed(host: host, milliseconds: nil)
        }
    }
}
