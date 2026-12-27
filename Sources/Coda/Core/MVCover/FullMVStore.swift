#if os(iOS)
import AVFoundation
import Foundation
import os

/// Full-length official MVs on disk, one per song, for the player
/// page's cover slot (priority two, after real motion artwork; the
/// ordering itself is the integrator's). The file is the complete
/// download from `MVCoverSource.downloadMV` — full duration, never
/// trimmed or re-encoded. Resolution follows the source's existing
/// choice (NetEase 720 tier, QQ roughly-720p tier), not the highest
/// tier on offer.
///
/// Boundaries:
/// - A single MV over `maximumFileBytes` (the source's 80 MB cap)
///   aborts mid-download and `fullVideo` returns nil; the caller
///   then falls back to the highlight loop. The highlight render
///   shares the same 80 MB source cap, so an oversize MV with no
///   cached highlight yields neither and the caller falls through
///   to the next cover layer.
/// - The highlight loop is ensured in the background (see
///   `ensureHighlight`) so the lock screen keeps its animated
///   artwork; it never blocks the full MV's return.
/// - This cache's 500 MB LRU budget is independent of the highlight
///   cache's 300 MB and the other cover caches; the combined
///   footprint is the integrator's to budget.
/// - Cancellation follows `MVCoverStore`: a cancelled token
///   discards the result and records no failure cooldown. The
///   underlying download itself is not interrupted (same as the
///   highlight path), it just lands nowhere.
@MainActor
final class FullMVStore {
    static let shared = FullMVStore()

    private static let log = Logger(subsystem: "com.maoyue.app", category: "full-mv")

    struct Entry: Codable, Equatable {
        /// File name of the full MV; nil when no MV could be used
        /// (`checkedAt` then bounds how long before another attempt).
        var file: String?
        var checkedAt: Date
    }

    /// Whole-folder LRU budget. At the 80 MB per-file cap this
    /// holds at least six full MVs, typically far more at 720p.
    nonisolated static let maximumBytes: Int64 = 500 * 1024 * 1024
    /// Per-file cap, inherited from the source download.
    nonisolated static let maximumFileBytes: Int64 = MVCoverSource.maximumDownloadBytes
    private static let failureLifetime: TimeInterval = 21_600 // 6h, same as MVCoverStore

    private let directory: URL
    private let now: () -> Date
    private var entries: [String: Entry]
    private var inflight: [String: Task<URL?, Never>] = [:]
    /// HTTP headers for remote stream URLs (referer/cookie),
    /// keyed by absolute URL string; read by the MV player.
    private(set) var streamHeaders: [String: [String: String]] = [:]
    private var generation = 0

    init(directory: URL = FullMVStore.defaultDirectory,
         now: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.now = now
        entries = (try? JSONDecoder().decode(
            [String: Entry].self,
            from: Data(contentsOf: Self.index(in: directory)))) ?? [:]
    }

    /// caches/com.maoyue.app/full-mv, next to the mv-covers-v2 folder.
    nonisolated static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.maoyue.app/full-mv", isDirectory: true)
    }

    private static func index(in directory: URL) -> URL {
        directory.appendingPathComponent("index.json")
    }

    /// The saved full MV, without waiting. Touches the file's date
    /// at most once a day so LRU order tracks real use without a
    /// filesystem write on every view render.
    func cachedFull(for track: Track) -> URL? {
        guard let key = MVCoverStore.songKey(track),
              let file = entries[key]?.file else { return nil }
        let url = directory.appendingPathComponent(file)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        touchIfStale(url)
        return url
    }

    /// True while this song's full MV is downloading for the
    /// player page; the lock-screen highlight waits for that file
    /// instead of downloading the same MV a second time.
    func isDownloadingFull(for track: Track) -> Bool {
        guard let key = MVCoverStore.songKey(track) else { return false }
        return inflight[key] != nil
    }

    /// The saved highlight loop, without waiting. The lock screen's
    /// animated artwork keeps using this, never the full MV.
    func cachedHighlight(for track: Track) -> URL? {
        MVCoverStore.shared.cached(for: track)
    }

    /// The highlight loop, fetched and rendered when needed.
    /// Straight reuse of `MVCoverStore.video`; callers that must
    /// wait for the lock-screen loop use this instead of relying on
    /// the background ensure in `fullVideo`.
    func highlightVideo(for track: Track, token: CoverWorkToken) async -> URL? {
        await MVCoverStore.shared.video(for: track, token: token)
    }

    /// The complete MV for the song, downloaded when needed. Nil
    /// when there is no strictly matched MV, the file exceeds the
    /// 80 MB source cap, or the token was cancelled — the caller
    /// then falls back to the highlight loop / next cover layer.
    ///
    /// With `ensureHighlight` (the default) a missing highlight
    /// loop is fetched and rendered in the background through
    /// `MVCoverStore.video`, token-bound, so the lock screen has
    /// its loop even while the player page shows the full MV. That
    /// path downloads the source a second time when the highlight
    /// is not yet cached; afterwards both files are cached
    /// independently. Pass false when the lock-screen loop is
    /// handled elsewhere or the extra download is unwanted.
    func fullVideo(for track: Track, token: CoverWorkToken,
                   ensureHighlight: Bool = true) async -> URL? {
        if token.isCancelled { return nil }
        guard let key = MVCoverStore.songKey(track) else { return nil }
        if let url = cachedFull(for: track) {
            if ensureHighlight { ensureHighlightInBackground(track, token: token) }
            return url
        }
        if let entry = entries[key], entry.file == nil,
           now().timeIntervalSince(entry.checkedAt) < Self.failureLifetime {
            if ensureHighlight { ensureHighlightInBackground(track, token: token) }
            return nil
        }

        // Repeated calls for the same song share the one task, tied
        // to the track token like MVCoverStore: a skip discards the
        // result instead of caching for a song no longer playing.
        let task = inflight[key] ?? Task { await self.load(track, key: key, token: token) }
        inflight[key] = task
        token.onCancel { task.cancel() }
        defer { if inflight[key] == task { inflight[key] = nil } }
        let url = await task.value
        // Success or failure, the highlight is the lock screen's
        // loop and the cover's fallback; ensure it either way, but
        // not for a track already skipped past.
        if ensureHighlight, !token.isCancelled {
            ensureHighlightInBackground(track, token: token)
        }
        return url
    }

    /// Fastest MV URL: cached file instantly, otherwise the
    /// resolved remote URL for online streaming right away —
    /// never wait for the whole download, never cache-only.
    /// The cache download races in the background so the next
    /// play is local. Nil only when nothing strictly matches.
    func fastestVideo(for track: Track, token: CoverWorkToken) async -> URL? {
        if let cached = cachedFull(for: track) { return cached }
        let query = MVCoverQuery(track: track)
        let qq = MVCoverQQCredentials.current()
        guard let candidate = await MVCoverSource()
            .resolveCandidate(for: query, qq: qq),
              !token.isCancelled else {
            // Resolution found nothing streamable; fall back to
            // the download path (it re-checks every source).
            return await fullVideo(for: track, token: token,
                                   ensureHighlight: false)
        }
        streamHeaders[candidate.url.absoluteString] = candidate.headers
        // Cache race in background; streaming does not wait.
        Task { _ = await self.fullVideo(for: track, token: token,
                                        ensureHighlight: false) }
        return candidate.url
    }

    /// Drops every full MV. The highlight cache is separate;
    /// `MVCoverStore.shared.clear()` owns that side.
    func clear() {
        generation += 1
        entries = [:]
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Loading

    private func ensureHighlightInBackground(_ track: Track, token: CoverWorkToken) {
        guard cachedHighlight(for: track) == nil else { return }
        // Fire and forget: MVCoverStore dedupes inflight work,
        // honours its own failure cooldown, and registers the
        // token's cancel handler itself.
        Task { _ = await MVCoverStore.shared.video(for: track, token: token) }
    }

    private func load(_ track: Track, key: String, token: CoverWorkToken) async -> URL? {
        let started = generation
        let query = MVCoverQuery(track: track)
        let qq = MVCoverQQCredentials.current()
        let name = "full-\(Self.stableHash(key)).mp4"
        let destination = directory.appendingPathComponent(name)

        var stored = false
        if let source = await MVCoverSource().downloadMV(for: query, qq: qq) {
            // The whole file moves into the cache as downloaded:
            // no trimming, no re-encode. Validation only rejects
            // what could never play (an error page saved as .mp4
            // would otherwise poison the cache until LRU eviction).
            if !token.isCancelled, await Self.isPlayableVideo(source),
               !token.isCancelled {
                try? FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: destination)
                do {
                    try FileManager.default.moveItem(at: source, to: destination)
                    stored = true
                } catch {
                    // Same container, so a move should not fail; a
                    // copy keeps the download from being wasted.
                    do {
                        try FileManager.default.copyItem(
                            at: source, to: destination)
                        stored = true
                    } catch {
                        stored = false
                    }
                    try? FileManager.default.removeItem(at: source)
                }
            } else {
                try? FileManager.default.removeItem(at: source)
            }
        }
        // Skipped meanwhile: leave no failure record behind, or the
        // song would be locked out of full MVs for 6 hours.
        if token.isCancelled {
            if stored { try? FileManager.default.removeItem(at: destination) }
            return nil
        }
        // Cleared meanwhile: leave nothing behind.
        guard generation == started else {
            if stored { try? FileManager.default.removeItem(at: destination) }
            return nil
        }
        if stored {
            entries[key] = Entry(file: name, checkedAt: now())
            trim(keeping: name)
            save()
            Self.log.info("已缓存完整 MV（\(track.name, privacy: .public)）")
            return destination
        }
        Self.log.warning("完整 MV 未取到（\(track.name, privacy: .public)），6 小时后重试")
        entries[key] = Entry(file: nil, checkedAt: now())
        save()
        return nil
    }

    private nonisolated static func isPlayableVideo(_ url: URL) async -> Bool {
        let size = (try? FileManager.default.attributesOfItem(
            atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0, size <= maximumFileBytes else { return false }
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration),
              duration.isNumeric, duration.seconds > 0,
              let tracks = try? await asset.loadTracks(withMediaType: .video),
              !tracks.isEmpty else { return false }
        return true
    }

    // MARK: - Index and LRU

    private func touchIfStale(_ url: URL) {
        let modified = (try? url.resourceValues(
            forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard let modified, now().timeIntervalSince(modified) > 86_400 else { return }
        try? FileManager.default.setAttributes(
            [.modificationDate: now()], ofItemAtPath: url.path)
    }

    private func save() {
        entries = entries.filter {
            $0.value.file != nil
                || now().timeIntervalSince($0.value.checkedAt) < Self.failureLifetime
        }
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(entries).write(
            to: Self.index(in: directory), options: .atomic)
    }

    /// Drops the MVs unused for longest once the folder outgrows
    /// its limit. The just-stored file is always kept, even if it
    /// alone exceeds the budget (it cannot: the per-file cap is
    /// well under it).
    private func trim(keeping current: String) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys))) ?? [])
            .filter { $0.pathExtension == "mp4" }
            .compactMap { url in
                (try? url.resourceValues(forKeys: keys)).map {
                    (url: url,
                     size: Int64($0.fileSize ?? 0),
                     used: $0.contentModificationDate ?? .distantPast)
                }
            }
        var total = files.reduce(0) { $0 + $1.size }
        for file in files.sorted(by: { $0.used < $1.used })
        where total > Self.maximumBytes && file.url.lastPathComponent != current {
            try? FileManager.default.removeItem(at: file.url)
            entries = entries.filter { $0.value.file != file.url.lastPathComponent }
            total -= file.size
        }
    }

    private static func stableHash(_ text: String) -> String {
        // FNV-1a; stable across launches, unlike Hasher. Same
        // scheme as MVCoverStore, different file-name prefix.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }
}
#endif
