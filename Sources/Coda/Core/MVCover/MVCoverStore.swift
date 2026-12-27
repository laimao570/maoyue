import Foundation
import os

/// MV highlight loops on disk, one per song. Lookups run in the background;
/// until one succeeds the lyric/still cover shows. Everything here fails
/// silently: a song with no usable MV simply keeps its other covers.
@MainActor
final class MVCoverStore {
    static let shared = MVCoverStore()

    private static let log = Logger(subsystem: "com.maoyue.app", category: "mv-cover")

    struct Entry: Codable, Equatable {
        /// File name of the loop; nil when no MV could be used (`checkedAt`
        /// then bounds how long before another attempt is made).
        var file: String?
        var checkedAt: Date
    }

    nonisolated static let maximumBytes: Int64 = 300 * 1024 * 1024
    private static let failureLifetime: TimeInterval = 21_600 // 6h: a network hiccup must not hide MV for a day

    private let directory: URL
    private let now: () -> Date
    private var entries: [String: Entry]
    private var inflight: [String: Task<URL?, Never>] = [:]
    private var generation = 0

    init(directory: URL = MVCoverStore.defaultDirectory,
         now: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.now = now
        // The pre-v2 cache holds aspect-fill centre-cropped
        // 720x960 loops; drop it so no cropped loop is reused
        // (and its budget is not orphaned in Caches).
        if directory == Self.defaultDirectory {
            try? FileManager.default.removeItem(at: Self.legacyDirectory)
        }
        entries = (try? JSONDecoder().decode(
            [String: Entry].self,
            from: Data(contentsOf: Self.index(in: directory)))) ?? [:]
    }

    /// caches/com.maoyue.app/mv-covers-v2, next to the motion
    /// cache. v2 loops keep the complete MV frame at its own
    /// aspect; v1 loops were centre-cropped to 3:4.
    nonisolated static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.maoyue.app/mv-covers-v2", isDirectory: true)
    }

    private nonisolated static var legacyDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.maoyue.app/mv-covers", isDirectory: true)
    }

    private static func index(in directory: URL) -> URL {
        directory.appendingPathComponent("index.json")
    }

    /// Platform-independent key: the same song from any service shares a loop.
    nonisolated static func songKey(_ track: Track) -> String? {
        let title = MotionCoverMatcher.normalized(track.name)
        guard !title.isEmpty,
              let artist = track.artists.first.map({ MotionCoverMatcher.normalized($0.name) }),
              !artist.isEmpty else { return nil }
        return "\(artist)|\(title)|\(track.id)"
    }

    /// The saved loop, without waiting.
    func cached(for track: Track) -> URL? {
        guard let key = Self.songKey(track), let file = entries[key]?.file else { return nil }
        let url = directory.appendingPathComponent(file)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The highlight loop for the song, fetched and rendered when
    /// needed. The token cancels download + render on a skip; a
    /// cancelled attempt records no failure cooldown.
    func video(for track: Track, token: CoverWorkToken) async -> URL? {
        if token.isCancelled { return nil }
        guard let key = Self.songKey(track) else { return nil }
        if let url = cached(for: track) {
            try? FileManager.default.setAttributes(
                [.modificationDate: now()], ofItemAtPath: url.path)
            return url
        }
        if let entry = entries[key], entry.file == nil,
           now().timeIntervalSince(entry.checkedAt) < Self.failureLifetime {
            return nil
        }

        // Repeated calls for the same song share the one task, but
        // it is tied to the track token: a skip stops the download
        // and the render instead of finishing both for a song that
        // is no longer playing.
        let task = inflight[key] ?? Task { await self.load(track, key: key, token: token) }
        inflight[key] = task
        token.onCancel { task.cancel() }
        defer { if inflight[key] == task { inflight[key] = nil } }
        return await task.value
    }

    private func load(_ track: Track, key: String, token: CoverWorkToken) async -> URL? {
        let started = generation
        let query = MVCoverQuery(track: track)
        let qq = MVCoverQQCredentials.current()
        let name = "mv-\(Self.stableHash(key)).mp4"
        let destination = directory.appendingPathComponent(name)

        var rendered = false
        // Player page is downloading this MV right now: wait for
        // its file (bounded, token-cancelled on skip) rather than
        // pulling the same MV down twice at once.
        var waited = 0
        while FullMVStore.shared.cachedFull(for: track) == nil,
              FullMVStore.shared.isDownloadingFull(for: track),
              !token.isCancelled, waited < 120 {
            try? await Task.sleep(for: .milliseconds(500))
            waited += 1
        }
        // Reuse the player page's cached full MV when present:
        // the lock-screen highlight then needs no second download
        // of the same MV (the old ensureHighlight path downloaded
        // it twice, which is why it was switched off and the lock
        // loop never got made). The cached file is never deleted.
        if let full = FullMVStore.shared.cachedFull(for: track) {
            if !token.isCancelled {
                try? FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true)
                rendered = await MVCoverRenderer.render(source: full, to: destination,
                                                         token: token)
            }
        } else if let source = await MVCoverSource().downloadMV(for: query, qq: qq) {
            defer { try? FileManager.default.removeItem(at: source) }
            if !token.isCancelled {
                try? FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true)
                rendered = await MVCoverRenderer.render(source: source, to: destination,
                                                         token: token)
            }
        }
        // Skipped meanwhile: leave no failure record behind, or the
        // song would be locked out of MV covers for 6 hours.
        if token.isCancelled {
            if rendered { try? FileManager.default.removeItem(at: destination) }
            return nil
        }

        // Cleared meanwhile: leave nothing behind.
        guard generation == started else {
            if rendered { try? FileManager.default.removeItem(at: destination) }
            return nil
        }
        if rendered {
            entries[key] = Entry(file: name, checkedAt: now())
            trim(keeping: name)
            save()
            Self.log.info("已生成 MV 高光循环（\(track.name, privacy: .public)）")
            return destination
        }
        Self.log.warning("MV 高光未取到（\(track.name, privacy: .public)），6 小时后重试")
        entries[key] = Entry(file: nil, checkedAt: now())
        save()
        return nil
    }

    func clear() {
        generation += 1
        entries = [:]
        try? FileManager.default.removeItem(at: directory)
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

    /// Drops the loops unused for longest once the folder outgrows its limit.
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
        // FNV-1a; stable across launches, unlike Hasher.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }
}
