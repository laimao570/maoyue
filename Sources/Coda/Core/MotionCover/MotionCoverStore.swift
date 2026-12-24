import Foundation
import os

/// Motion covers on disk, and what is known about the albums that have none.
/// Lookups run in the background; until one succeeds the still cover shows.
@MainActor
final class MotionCoverStore {
    static let shared = MotionCoverStore()

    private static let log = Logger(subsystem: "com.maoyue.app", category: "motion-cover")

    struct Entry: Codable, Equatable {
        /// File name of the video; nil when the album has no motion artwork
        /// or was not found (`matched`).
        var file: String?
        var matched: Bool
        var checkedAt: Date
        /// Matcher revision that wrote a negative entry; older
        /// negatives are ignored so matching fixes take effect
        /// immediately instead of after the negative lifetime.
        var matcherVersion: Int? = nil
    }

    enum Failure: Error { case badResponse, unusablePlaylist, tooLarge }

    nonisolated static let maximumBytes: Int64 = 300 * 1024 * 1024
    nonisolated static let maximumFileBytes: Int64 = 30 * 1024 * 1024
    private static let noVideoLifetime: TimeInterval = 7 * 86_400
    private static let unmatchedLifetime: TimeInterval = 86_400
    private static let failureLifetime: TimeInterval = 5 * 60
    static let matcherVersion = 3

    /// Last Apple lookup outcome, shown in Settings next to the
    /// NetEase/QQ diagnostic.
    private(set) var lastDiagnostic: String {
        get { UserDefaults.standard.string(forKey: "motionCover.lastDiagnostic") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "motionCover.lastDiagnostic") }
    }
    private func diagnose(_ text: String) {
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm:ss"
        lastDiagnostic = "\(formatter.string(from: now())) \(text)"
    }

    private let directory: URL
    private let fetcher: MotionCoverFetcher
    private let now: () -> Date
    private var entries: [String: Entry]
    /// Network failures are only held for a while, and never saved.
    private var failures: [String: Date] = [:]
    private var inflight: [String: Task<URL?, Error>] = [:]
    private var generation = 0

    init(directory: URL = CodaPaths.motionCovers, fetcher: MotionCoverFetcher = .init(), now: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.fetcher = fetcher
        self.now = now
        entries = (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: Self.index(in: directory)))) ?? [:]
    }

    private static func index(in directory: URL) -> URL { directory.appendingPathComponent("index.json") }

    /// Identity for dynamic-cover purposes, never nil: album key when
    /// known, otherwise artist/title/track id (singles, some platforms).
    /// A nil album key must not skip MV/lock-screen layers.
    nonisolated static func coverKey(_ track: Track) -> String {
        if let album = albumKey(track) { return album }
        let artist = MotionCoverMatcher.normalized(track.artists.first?.name ?? "")
        let title = MotionCoverMatcher.normalized(track.name)
        return "track|\(artist)|\(title)|\(track.id)"
    }

    /// Per-track artwork identity: album key alone made same-album tracks
    /// share cover renders and made Now Playing treat a track
    /// switch as the same song, leaving the previous cover mounted.
    /// Includes track/album ids and the cover URL so different covers
    /// never collide in cache.
    nonisolated static func artworkKey(_ track: Track) -> String {
        "\(coverKey(track))|track:\(track.id)|album:\(track.album.id)|pic:\(track.album.picUrl ?? "")"
    }

    /// One key for every song of an album; nil when the album is unknown.
    nonisolated static func albumKey(_ track: Track) -> String? {
        let album = MotionCoverMatcher.normalized(track.album.name)
        guard !album.isEmpty,
              let artist = track.artists.first.map({ MotionCoverMatcher.normalized($0.name) }),
              !artist.isEmpty else { return nil }
        return "\(artist)|\(album)"
    }

    /// A song that was not found says nothing about the rest of its album.
    private static func songKey(_ track: Track, album: String) -> String {
        "\(album)|\(MotionCoverMatcher.normalized(track.name))"
    }

    /// The saved video, without waiting.
    func cached(for track: Track) -> URL? {
        // Positives written by an older matcher may be cross-version
        // matches (original song, re-recording's artwork); only
        // current-matcher positives are trusted.
        guard let key = Self.albumKey(track), let entry = entries[key],
              entry.matcherVersion == Self.matcherVersion,
              let file = entry.file else { return nil }
        let url = directory.appendingPathComponent(file)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The video for the song's album, matched and downloaded when
    /// needed. The token cancels the lookup when the song changes;
    /// a cancelled lookup records no failure cooldown.
    func video(for track: Track, token: CoverWorkToken) async -> URL? {
        if token.isCancelled { return nil }
        guard let album = Self.albumKey(track) else { return nil }
        if let url = cached(for: track) {
            try? FileManager.default.setAttributes([.modificationDate: now()], ofItemAtPath: url.path)
            return url
        }
        let song = Self.songKey(track, album: album)
        if isCurrent(entries[album]) || isCurrent(entries[song]) { return nil }
        if let failed = failures[song], now().timeIntervalSince(failed) < Self.failureLifetime { return nil }

        // Shared between the player page and the lock screen for
        // the same song, but tied to the track token: skipping
        // cancels the lookup instead of letting it run (and burn
        // network/CPU) for a song nobody is hearing.
        let task = inflight[song] ?? Task { try await self.load(track, album: album, song: song) }
        inflight[song] = task
        token.onCancel { task.cancel() }
        defer { if inflight[song] == task { inflight[song] = nil } }
        do {
            return try await task.value
        } catch {
            if token.isCancelled { return nil }
            failures[song] = now()
            Self.log.warning("动态封面查找失败：\(String(describing: error), privacy: .public)")
            return nil
        }
    }

    private func load(_ track: Track, album: String, song: String) async throws -> URL? {
        let started = generation
        switch try await fetcher.find(track) {
        case .video(let albumID, let playlist):
            let name = "\(albumID).mp4"
            let url = directory.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: url.path) {
                try await fetcher.download(playlist, to: url)
            }
            // Cleared meanwhile: leave nothing behind.
            guard generation == started else {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            entries[album] = Entry(file: name, matched: true, checkedAt: now(), matcherVersion: Self.matcherVersion)
            diagnose("《\(track.name)》Apple命中")
            trim(keeping: name)
            save()
            Self.log.info("已匹配动态封面（Apple Music 专辑 \(albumID, privacy: .public)）")
            return url
        case .noVideo:
            guard generation == started else { return nil }
            diagnose("《\(track.name)》Apple专辑命中无动态")
            entries[album] = Entry(file: nil, matched: true, checkedAt: now(), matcherVersion: Self.matcherVersion)
        case .unmatched:
            guard generation == started else { return nil }
            diagnose("《\(track.name)》Apple未匹配")
            entries[song] = Entry(file: nil, matched: false, checkedAt: now(), matcherVersion: Self.matcherVersion)
        }
        save()
        return nil
    }

    private func isCurrent(_ entry: Entry?) -> Bool {
        guard let entry, entry.file == nil,
              entry.matcherVersion == Self.matcherVersion else { return false }
        return now().timeIntervalSince(entry.checkedAt) < (entry.matched ? Self.noVideoLifetime : Self.unmatchedLifetime)
    }

    func clear() {
        generation += 1
        entries = [:]
        failures = [:]
        try? FileManager.default.removeItem(at: directory)
    }

    private func save() {
        entries = entries.filter { ($0.value.file != nil && $0.value.matcherVersion == Self.matcherVersion) || isCurrent($0.value) }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(entries).write(to: Self.index(in: directory), options: .atomic)
    }

    /// Drops the videos unused for longest once the folder outgrows its limit.
    private func trim(keeping current: String) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? [])
            .filter { $0.pathExtension == "mp4" }
            .compactMap { url in (try? url.resourceValues(forKeys: keys)).map {
                (url: url, size: Int64($0.fileSize ?? 0), used: $0.contentModificationDate ?? .distantPast)
            } }
        var total = files.reduce(0) { $0 + $1.size }
        for file in files.sorted(by: { $0.used < $1.used }) where total > Self.maximumBytes && file.url.lastPathComponent != current {
            try? FileManager.default.removeItem(at: file.url)
            entries = entries.filter { $0.value.file != file.url.lastPathComponent }
            total -= file.size
        }
    }
}

/// The network side of motion covers.
struct MotionCoverFetcher: Sendable {
    /// Apple answers a desktop browser with the full page.
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    private static let storefront = Storefront()

    /// Apple redirects other regions' pages to the visitor's own storefront,
    /// dropping the search; the redirect tells which one to ask instead.
    actor Storefront {
        private(set) var code = "cn"
        func learn(_ code: String) { self.code = code }
    }

    let session: URLSession

    init(session: URLSession = MotionCoverFetcher.defaultSession) { self.session = session }

    static let defaultSession: URLSession = {
        // Pages are parsed once and the result is kept, so nothing is cached
        // here; no cookies either, the pages are public.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 120
        configuration.allowsConstrainedNetworkAccess = false
        configuration.httpAdditionalHeaders = ["User-Agent": userAgent]
        return URLSession(configuration: configuration)
    }()

    func find(_ track: Track) async throws -> MotionCoverMatcher.Outcome {
        try await MotionCoverMatcher(
            searchPage: { term in
                try await page("search", query: [URLQueryItem(name: "term", value: term)])
            },
            albumPage: { id in try await page("album/\(id)") },
            coverData: { url in
                // Small copy is plenty for a 9x8 fingerprint.
                let target = url.absoluteString.resizedImageURL(300) ?? url
                guard let (data, response) = try? await session.data(from: target),
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      data.count <= 5 * 1024 * 1024 else { return nil }
                return data
            }
        ).find(track)
    }

    private func page(_ path: String, query: [URLQueryItem] = []) async throws -> String {
        for _ in 0..<2 {
            let code = await Self.storefront.code
            var address = URLComponents(string: "https://music.apple.com/\(code)/\(path)")!
            if !query.isEmpty { address.queryItems = query }
            let (data, response) = try await session.data(from: address.url!)
            guard let http = response as? HTTPURLResponse else { throw MotionCoverStore.Failure.badResponse }
            if http.statusCode == 404 { return "" }
            guard (200..<300).contains(http.statusCode) else { throw MotionCoverStore.Failure.badResponse }
            if let landed = Self.storefrontCode(in: http.url), landed != code {
                await Self.storefront.learn(landed)
                continue
            }
            return String(decoding: data, as: UTF8.self)
        }
        throw MotionCoverStore.Failure.badResponse
    }

    static func storefrontCode(in url: URL?) -> String? {
        guard let code = url?.pathComponents.dropFirst().first, code.count == 2,
              code.allSatisfy({ $0.isASCII && $0.isLowercase }) else { return nil }
        return code
    }

    func download(_ master: URL, to destination: URL) async throws {
        guard let variant = MotionCoverPlaylist.variant(in: try await text(master), at: master),
              let media = MotionCoverPlaylist.mediaFile(in: try await text(variant), at: variant) else {
            throw MotionCoverStore.Failure.unusablePlaylist
        }
        guard media.length <= MotionCoverStore.maximumFileBytes else { throw MotionCoverStore.Failure.tooLarge }
        let (file, response) = try await session.download(from: media.url)
        defer { try? FileManager.default.removeItem(at: file) }
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value
        guard (response as? HTTPURLResponse)?.statusCode == 200, size == media.length else { throw MotionCoverStore.Failure.badResponse }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: file, to: destination)
    }

    private func text(_ url: URL) async throws -> String {
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw MotionCoverStore.Failure.badResponse }
        return String(decoding: data, as: UTF8.self)
    }
}
