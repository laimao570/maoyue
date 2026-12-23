import Foundation

/// One locally recorded listening session.
///
/// Privacy: entries live only in a JSON file inside the app's own
/// Application Support directory. Nothing here is uploaded, synced or
/// shared; the share card is rendered on-device and leaves the device
/// only when the user explicitly shares it.
struct ListeningEntry: Codable, Identifiable, Equatable {
    /// Stable per playback session, so an in-progress session can be
    /// upserted as it grows instead of appended again on finish.
    let id: UUID
    /// Cross-platform identity (`ProviderSong.identityKey`, or
    /// `netease-<id>` for plain NetEase tracks) so ids from different
    /// platforms never merge into one song.
    let songKey: String
    let title: String
    let artists: [String]
    let album: String
    let artworkURL: String?
    let startedAt: Date
    /// Real audible seconds, measured by `PlaybackListeningAccumulator`:
    /// paused, buffering and seeked-over time never counts.
    var listenedSeconds: TimeInterval
    var completed: Bool

    var artistNames: String { artists.joined(separator: " / ") }
}

enum ListeningPeriod: String, CaseIterable, Identifiable {
    case week, month, year

    var id: String { rawValue }

    var title: String {
        switch self {
        case .week: return String(localized: "本周")
        case .month: return String(localized: "本月")
        case .year: return String(localized: "今年")
        }
    }

    var reportTitle: String {
        switch self {
        case .week: return String(localized: "本周听歌报告")
        case .month: return String(localized: "本月听歌报告")
        case .year: return String(localized: "今年听歌报告")
        }
    }

    /// The calendar interval containing `now` (locale week start, so
    /// Monday for zh-Hans).
    func interval(now: Date = Date(), calendar: Calendar = .current) -> DateInterval {
        let component: Calendar.Component
        switch self {
        case .week: component = .weekOfYear
        case .month: component = .month
        case .year: component = .year
        }
        return calendar.dateInterval(of: component, for: now)
            ?? DateInterval(start: calendar.startOfDay(for: now), duration: 86_400)
    }

    func rangeTitle(now: Date = Date(), calendar: Calendar = .current) -> String {
        let interval = interval(now: now, calendar: calendar)
        let end = interval.end.addingTimeInterval(-1)
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = .current
        switch self {
        case .week:
            formatter.dateFormat = "M月d日"
            return "\(formatter.string(from: interval.start)) – \(formatter.string(from: end))"
        case .month:
            formatter.dateFormat = "yyyy年M月"
            return formatter.string(from: interval.start)
        case .year:
            formatter.dateFormat = "yyyy年"
            return formatter.string(from: interval.start)
        }
    }
}

/// Aggregates for one period. Pure value computation over entries so the
/// report page and the share card always show identical numbers.
struct ListeningReportSummary: Equatable {
    struct TopSong: Identifiable, Equatable {
        let songKey: String
        let title: String
        let artistNames: String
        let artworkURL: String?
        let plays: Int
        let seconds: TimeInterval
        var id: String { songKey }
    }

    struct TopArtist: Identifiable, Equatable {
        let name: String
        let plays: Int
        let seconds: TimeInterval
        var id: String { name }
    }

    let period: ListeningPeriod
    let interval: DateInterval
    let totalSeconds: TimeInterval
    let plays: Int
    let distinctSongs: Int
    let distinctArtists: Int
    let activeDays: Int
    let completedPlays: Int
    let topSongs: [TopSong]
    let topArtists: [TopArtist]
    /// Listened seconds per hour of day (24 buckets, by session start).
    let hourSeconds: [TimeInterval]
    /// Listened seconds per calendar day (start-of-day keys), for the heatmap.
    let daySeconds: [Date: TimeInterval]

    var isEmpty: Bool { plays == 0 }

    var peakHour: Int? {
        guard let best = hourSeconds.enumerated().max(by: { $0.element < $1.element }),
              best.element > 0 else { return nil }
        return best.offset
    }

    /// Mean listened seconds per elapsed day of the period so far.
    var dailyAverageSeconds: TimeInterval {
        let elapsed = max(1, Date().timeIntervalSince(interval.start))
        return totalSeconds / (elapsed / 86_400)
    }

    static func make(entries: [ListeningEntry], period: ListeningPeriod,
                     now: Date = Date(), calendar: Calendar = .current) -> ListeningReportSummary {
        let interval = period.interval(now: now, calendar: calendar)
        let scoped = entries.filter {
            $0.listenedSeconds > 0 && $0.startedAt >= interval.start && $0.startedAt < interval.end
        }

        var songPlays: [String: Int] = [:]
        var songSeconds: [String: TimeInterval] = [:]
        var songSample: [String: ListeningEntry] = [:]
        var artistPlays: [String: Int] = [:]
        var artistSeconds: [String: TimeInterval] = [:]
        var hourSeconds = [TimeInterval](repeating: 0, count: 24)
        var daySeconds: [Date: TimeInterval] = [:]

        for entry in scoped {
            songPlays[entry.songKey, default: 0] += 1
            songSeconds[entry.songKey, default: 0] += entry.listenedSeconds
            // Keep the most recent metadata/artwork for the song.
            if let existing = songSample[entry.songKey] {
                if entry.startedAt > existing.startedAt { songSample[entry.songKey] = entry }
            } else {
                songSample[entry.songKey] = entry
            }
            // Full credit per named artist, matching how 听歌排行 counts.
            for artist in entry.artists where !artist.isEmpty {
                artistPlays[artist, default: 0] += 1
                artistSeconds[artist, default: 0] += entry.listenedSeconds
            }
            let hour = calendar.component(.hour, from: entry.startedAt)
            if hourSeconds.indices.contains(hour) { hourSeconds[hour] += entry.listenedSeconds }
            daySeconds[calendar.startOfDay(for: entry.startedAt), default: 0] += entry.listenedSeconds
        }

        let topSongs = songPlays.keys.compactMap { key -> TopSong? in
            guard let sample = songSample[key] else { return nil }
            return TopSong(songKey: key, title: sample.title, artistNames: sample.artistNames,
                           artworkURL: sample.artworkURL, plays: songPlays[key] ?? 0,
                           seconds: songSeconds[key] ?? 0)
        }.sorted { ($0.plays, $0.seconds) > ($1.plays, $1.seconds) }

        let topArtists = artistPlays.keys.map { name in
            TopArtist(name: name, plays: artistPlays[name] ?? 0, seconds: artistSeconds[name] ?? 0)
        }.sorted { ($0.seconds, $0.plays) > ($1.seconds, $1.plays) }

        return ListeningReportSummary(
            period: period,
            interval: interval,
            totalSeconds: scoped.reduce(0) { $0 + $1.listenedSeconds },
            plays: scoped.count,
            distinctSongs: songPlays.count,
            distinctArtists: artistPlays.count,
            activeDays: daySeconds.count,
            completedPlays: scoped.filter(\.completed).count,
            topSongs: Array(topSongs.prefix(10)),
            topArtists: Array(topArtists.prefix(10)),
            hourSeconds: hourSeconds,
            daySeconds: daySeconds
        )
    }
}

/// Records listening sessions locally and serves them to the report page.
///
/// Hooked from the same points the platform reporters use
/// (`scrobbleStartIfNeeded` / `samplePlaybackReporting` /
/// `scrobbleIfNeeded`), but unlike those it is platform- and
/// login-independent: every audible play on this device counts.
@MainActor
final class ListeningHistoryStore: ObservableObject {
    static let shared = ListeningHistoryStore()

    /// Sessions shorter than this are treated as skips and not recorded.
    static let minimumRecordedSeconds: TimeInterval = 3
    /// Retention: enough for year reports with headroom, bounded on disk.
    private static let retentionYears = 3
    private static let maximumEntries = 30_000

    @Published private(set) var entries: [ListeningEntry] = []

    private let fileURL: URL
    private var active: (entry: ListeningEntry, accumulator: PlaybackListeningAccumulator)?

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? CodaPaths.applicationSupport
            .appendingPathComponent("listening-history.json")
        entries = Self.load(from: self.fileURL)
    }

    // MARK: - Recording hooks

    /// Playback of `track` actually began (or resumed). Idempotent for the
    /// track already being recorded; a different track finalizes the old
    /// session first, so a missed finish never merges two songs.
    func begin(track: Track, position: TimeInterval) {
        let songKey = track.platformSong?.identityKey ?? "netease-\(track.id)"
        if let active {
            if active.entry.songKey == songKey { return }
            finish(completed: false)
        }
        var accumulator = PlaybackListeningAccumulator()
        accumulator.sample(position: position, advancing: true,
                           uptime: ProcessInfo.processInfo.systemUptime)
        let entry = ListeningEntry(
            id: UUID(),
            songKey: songKey,
            title: track.name,
            artists: track.artists.map(\.name).filter { !$0.isEmpty },
            album: track.album.name,
            artworkURL: track.album.picUrl ?? track.platformSong?.coverURL?.absoluteString,
            startedAt: Date(),
            listenedSeconds: 0,
            completed: false
        )
        active = (entry, accumulator)
    }

    func sample(position: TimeInterval, advancing: Bool) {
        guard var session = active else { return }
        session.accumulator.sample(position: position, advancing: advancing,
                                   uptime: ProcessInfo.processInfo.systemUptime)
        active = session
        // Persist growth as it happens (samples are sparse: play/pause,
        // buffering and checkpoint), so killing the app mid-song does not
        // lose the session.
        upsertActive(completed: false)
    }

    /// A seek is about to happen: the accumulator must not count the jump.
    func discontinuity() {
        active?.accumulator.discontinuity()
    }

    /// Track ended, was skipped, or playback was torn down. Idempotent.
    func finish(position: TimeInterval? = nil, completed: Bool) {
        guard var session = active else { return }
        if let position {
            session.accumulator.sample(position: position, advancing: false,
                                       uptime: ProcessInfo.processInfo.systemUptime)
        }
        active = nil
        session.entry.listenedSeconds = session.accumulator.seconds
        session.entry.completed = completed
        guard session.entry.listenedSeconds >= Self.minimumRecordedSeconds else {
            // Below the skip threshold: drop any provisional upsert too.
            removeEntry(id: session.entry.id)
            return
        }
        upsert(session.entry)
    }

    func clearAll() {
        active = nil
        entries = []
        try? FileManager.default.removeItem(at: fileURL)
    }

    // MARK: - Persistence

    private func upsertActive(completed: Bool) {
        guard var session = active else { return }
        session.entry.listenedSeconds = session.accumulator.seconds
        session.entry.completed = completed
        guard session.entry.listenedSeconds >= Self.minimumRecordedSeconds else { return }
        upsert(session.entry)
    }

    private func upsert(_ entry: ListeningEntry) {
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            guard entries[index] != entry else { return }
            entries[index] = entry
        } else {
            entries.append(entry)
            prune()
        }
        save()
    }

    private func removeEntry(id: UUID) {
        guard entries.contains(where: { $0.id == id }) else { return }
        entries.removeAll { $0.id == id }
        save()
    }

    private func prune() {
        let cutoff = Calendar.current.date(byAdding: .year, value: -Self.retentionYears, to: Date())
        if let cutoff {
            entries.removeAll { $0.startedAt < cutoff && $0.id != active?.entry.id }
        }
        if entries.count > Self.maximumEntries {
            entries.sort { $0.startedAt < $1.startedAt }
            entries.removeFirst(entries.count - Self.maximumEntries)
        }
    }

    private static func load(from url: URL) -> [ListeningEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([ListeningEntry].self, from: data)) ?? []
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(entries) else { return }
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Atomic replace: a crash mid-write keeps the previous file.
        try? data.write(to: fileURL, options: [.atomic])
    }
}
