import CryptoKit
import Foundation
import os

/// AI dynamic covers, two routes:
/// 1. Prebuilt library — an index hosted with the user's software source
///    (proposed: laimao570/yixia-source, `ai-covers/index.json` + video
///    files beside it). Matched by normalized artist|album (or album id),
///    downloaded once and cached like real motion artwork.
/// 2. On-device generation through a third-party image-to-video API with
///    the user's own key (see AIGenerationService). Off by default.
///
/// Priority (lock screen + player): real motion artwork > AI prebuilt
/// library > AI generation (cached; in-flight generation upgrades when it
/// lands) > MV highlight > element distortion > spatial fallback > still.
@MainActor
final class AICoverStore {
    static let shared = AICoverStore()

    private static let log = Logger(subsystem: "com.maoyue.app", category: "ai-cover")

    /// Proposed hosting: same repo as the software source, new folder.
    /// Nothing is uploaded until the user approves; a 404 here is silent.
    nonisolated static let libraryIndexURL = URL(
        string: "https://raw.githubusercontent.com/laimao570/yixia-source/main/ai-covers/index.json")!

    /// Posted (albumKey in userInfo) when a generated cover lands in cache,
    /// so the lock screen / player can upgrade from the placeholder.
    nonisolated static let didCacheNotification = Notification.Name("maoyue.aiCover.didCache")

    // MARK: Index format (v1)

    struct LibraryIndex: Codable {
        var version: Int
        var entries: [LibraryEntry]
    }

    struct LibraryEntry: Codable {
        /// Normalized "artist|album" match key (MotionCoverMatcher.normalized).
        var key: String
        var artist: String
        var album: String
        /// Platform album id when known; 0 = match by key only.
        var albumID: Int
        /// Direct link to the loop video (3:4 preferred, 1:1 accepted).
        var videoURL: String
        /// "3:4" or "1:1".
        var aspect: String
        var durationSeconds: Double
        /// SHA-256 of the video file; download is rejected on mismatch.
        var sha256: String
        /// SHA-256 of the still cover the video was generated from, so a
        /// same-name different-cover album never gets the wrong motion.
        var coverSHA256: String?
        /// Sample entries demonstrate the format; never matched in release.
        var sample: Bool?
    }

    private let directory: URL
    private var index: LibraryIndex?
    private var indexFetchedAt: Date?
    private var inflight: [String: Task<URL?, Never>] = [:]
    private var failures: [String: Date] = [:]
    private static let failureLifetime: TimeInterval = 6 * 3600
    private static let indexLifetime: TimeInterval = 6 * 3600

    init(directory: URL = CodaPaths.aiCovers) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    // MARK: Cache identity

    nonisolated static func cacheName(albumKey: String, route: String) -> String {
        let digest = SHA256.hash(data: Data(albumKey.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(route)-\(hex.prefix(24)).mp4"
    }

    private func cachedFile(albumKey: String, route: String) -> URL? {
        let url = directory.appendingPathComponent(Self.cacheName(albumKey: albumKey, route: route))
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Instant cache check, either route (prebuilt first).
    func cached(for track: Track) -> URL? {
        guard let album = MotionCoverStore.albumKey(track) else { return nil }
        return cachedFile(albumKey: album, route: "library")
            ?? cachedFile(albumKey: album, route: "generated")
    }

    // MARK: Route 1 — prebuilt library

    /// Matched + downloaded library video, or nil (no entry / offline /
    /// index not published yet). Failures are silent and retried after 6h.
    func libraryVideo(for track: Track) async -> URL? {
        guard let album = MotionCoverStore.albumKey(track) else { return nil }
        if let url = cachedFile(albumKey: album, route: "library") { return url }
        if let failed = failures["library|\(album)"],
           Date().timeIntervalSince(failed) < Self.failureLifetime { return nil }
        let task = inflight["library|\(album)"] ?? Task { await self.loadLibrary(track, album: album) }
        inflight["library|\(album)"] = task
        defer { if inflight["library|\(album)"] == task { inflight["library|\(album)"] = nil } }
        let url = await task.value
        if url == nil { failures["library|\(album)"] = Date() }
        return url
    }

    private func loadLibrary(_ track: Track, album: String) async -> URL? {
        guard let entry = await match(track, album: album),
              let remote = URL(string: entry.videoURL) else { return nil }
        let destination = directory.appendingPathComponent(
            Self.cacheName(albumKey: album, route: "library"))
        do {
            let (temp, response) = try await URLSession.shared.download(from: remote)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            let data = try Data(contentsOf: temp)
            guard Int64(data.count) <= MotionCoverStore.maximumFileBytes else { return nil }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard digest == entry.sha256.lowercased() else {
                Self.log.warning("AI 预生成库视频校验不通过，已丢弃")
                return nil
            }
            try data.write(to: destination, options: .atomic)
            return destination
        } catch {
            return nil
        }
    }

    private func match(_ track: Track, album: String) async -> LibraryEntry? {
        if index == nil || indexFetchedAt.map({ Date().timeIntervalSince($0) > Self.indexLifetime }) == true {
            var request = URLRequest(url: Self.libraryIndexURL)
            request.timeoutInterval = 10
            if let (data, response) = try? await URLSession.shared.data(for: request),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let decoded = try? JSONDecoder().decode(LibraryIndex.self, from: data) {
                index = decoded
                indexFetchedAt = Date()
            }
        }
        guard let entries = index?.entries else { return nil }
        return entries.first { entry in
            entry.sample != true
                && (entry.key == album
                    || (entry.albumID != 0 && entry.albumID == track.album.id))
        }
    }

    // MARK: Route 2 — generation (user's own key, off by default)

    /// Cached generated video, or nil. Never starts a paid generation by
    /// itself — call `requestGeneration` only when the user enabled it.
    func generatedCached(for track: Track) -> URL? {
        guard let album = MotionCoverStore.albumKey(track) else { return nil }
        return cachedFile(albumKey: album, route: "generated")
    }

    /// Starts (or joins) one generation for this album in the background.
    /// The caller keeps showing MV / distortion meanwhile; on success the
    /// cache + notification upgrade the cover. One paid generation per
    /// album, ever (cached); failures cool down 6h and stay silent.
    func requestGeneration(for track: Track, coverURL: String?, prompt: String) {
        guard let album = MotionCoverStore.albumKey(track) else { return }
        guard cachedFile(albumKey: album, route: "generated") == nil,
              inflight["generated|\(album)"] == nil else { return }
        if let failed = failures["generated|\(album)"],
           Date().timeIntervalSince(failed) < Self.failureLifetime { return }
        let destination = directory.appendingPathComponent(
            Self.cacheName(albumKey: album, route: "generated"))
        let task = Task { () -> URL? in
            let url = await AIGenerationService.shared.generate(
                albumKey: album, coverURL: coverURL, prompt: prompt, destination: destination)
            if url != nil {
                NotificationCenter.default.post(
                    name: Self.didCacheNotification, object: nil,
                    userInfo: ["albumKey": album])
            }
            return url
        }
        inflight["generated|\(album)"] = task
        Task {
            let url = await task.value
            if url == nil { self.failures["generated|\(album)"] = Date() }
            if self.inflight["generated|\(album)"] == task {
                self.inflight["generated|\(album)"] = nil
            }
        }
    }
}
