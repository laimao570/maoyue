import Foundation
import os.log

/// Finds a full-length stream for a track its own platform will not
/// play, by racing every usable source at once instead of walking a
/// serial chain: the user's imported scripts, the other platforms
/// (signed-in first, Qishui staggered because it downloads the whole
/// file), all launched in preference order with a short stagger.
/// Ordering only decides who starts first and who wins ties — nobody
/// is truncated away. A stream that meets the requested tier stops
/// the race immediately; a below-tier stream starts a catch-up
/// window (2.5 s, 6.5 s for lossless requests) during which a
/// better tier can still arrive, then the best stream in hand wins.
///
/// The racing shape (staggered starts, quality-target stop, catch-up
/// window, probe-before-play) borrows the idea from 91vrvd/Coda's
/// source racing; the implementation here is independent.
enum UnblockResolver {
    typealias Purpose = UnblockPurpose

    struct Resolution: @unchecked Sendable {
        let source: ResolvedAudioSource?
        /// Sources that were tried and failed, plus the one returned.
        let attemptedSources: Set<AudioSourceID>
        /// The first third-party failure reason, if any source failed with one.
        let failureReason: Error?
    }

    /// Platform lookups are search + one URL call; nine seconds is
    /// already generous, and a source that has not answered by then
    /// should free its place instead of holding the race open.
    static let sourceTimeout: TimeInterval = 9
    /// Imported scripts sweep every enabled script × declared
    /// platform; the sweep needs longer than a single platform lookup.
    static let customTimeout: TimeInterval = 42
    /// Qishui downloads and decrypts the whole file before it can play.
    static let qishuiTimeout: TimeInterval = 20

    static func totalTimeout(_ purpose: Purpose) -> TimeInterval {
        switch purpose {
        case .playback: return 48
        case .prefetch: return 16
        case .qualityOptions: return 14
        }
    }

    private static let log = Logger(subsystem: "com.5suodiaowei.heartbeat", category: "audio-source")
    private static let parallelSources: [any UnblockSource] = [
        CustomUnblockSource(), NeteaseUnblockSource(), QQUnblockSource(), KugouUnblockSource(), KuwoUnblockSource(), MiguUnblockSource(), BilibiliUnblockSource(), AppleUnblockSource(),
    ]
    private static let qishuiSource: any UnblockSource = QishuiUnblockSource()

    /// Single-flight registry: a warm-up / deck-preload race for the
    /// next song and the formal race after the cut are the same work,
    /// so the cut joins the flight already in the air instead of
    /// launching a second sweep that competes with the first for the
    /// same scripts and sockets. Flights are shielded (detached):
    /// cancelling the warm-up task that started one does not kill
    /// the race a formal cut is about to join.
    private actor ResolveFlights {
        struct Flight {
            let id: UUID
            let purpose: Purpose
            let task: Task<Resolution, Never>
        }
        private var flights: [String: Flight] = [:]

        func flight(key: String, purpose: Purpose,
                    create: @escaping @Sendable () async -> Resolution) -> Flight {
            if let existing = flights[key] { return existing }
            let id = UUID()
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                let result = await create()
                await self?.finish(key: key, id: id)
                return result
            }
            let flight = Flight(id: id, purpose: purpose, task: task)
            flights[key] = flight
            return flight
        }

        private func finish(key: String, id: UUID) {
            if flights[key]?.id == id { flights[key] = nil }
        }

        /// A new formal cut supersedes older formal races (rapid
        /// skipping must not pile up sweeps), but prefetch flights
        /// for the upcoming song are left alone: the cut to that
        /// song is exactly who joins them.
        func cancelPlaybackFlights(keeping key: String) {
            for (otherKey, flight) in flights
            where otherKey != key && flight.purpose == .playback {
                flight.task.cancel()
                flights[otherKey] = nil
            }
        }
    }

    private static let flights = ResolveFlights()

    static func resolve(
        _ track: Track,
        quality: AudioQuality,
        excluding excluded: Set<AudioSourceID> = [],
        purpose: Purpose = .playback,
        bypassFailureMemory: Bool = false
    ) async -> Resolution {
        // The quality menu probes tiers on its own budget; it neither
        // joins nor blocks a playback flight.
        if purpose == .qualityOptions {
            return await resolveCore(track, quality: quality,
                                     excluding: excluded, purpose: purpose,
                                     bypassFailureMemory: bypassFailureMemory)
        }
        let query = UnblockQuery(track: track)
        let excludedKey = excluded.map(\.rawValue).sorted().joined(separator: ",")
        let officialKey = SettingsManager.officialSourceEnabled ? "official" : "custom"
        let key = [query.raceKey, quality.rawValue, excludedKey, officialKey,
                   bypassFailureMemory ? "retry" : "normal"]
            .joined(separator: "|")
        if purpose == .playback {
            await flights.cancelPlaybackFlights(keeping: key)
        }
        let flight = await flights.flight(key: key, purpose: purpose) {
            await resolveCore(track, quality: quality,
                              excluding: excluded, purpose: purpose,
                              bypassFailureMemory: bypassFailureMemory)
        }
        let result = await flight.task.value
        // A formal cut that joined a prefetch-budget flight keeps
        // its result when it meets the tier. A miss or a below-tier
        // stream may just be the smaller budget (prefetch also skips
        // Qishui), so escalate to a full playback race; prefetch
        // failures are never remembered, so the escalation is not
        // poisoned by the flight it joined, and the joined stream
        // stays as the fallback if the escalation finds nothing.
        if purpose == .playback, flight.purpose == .prefetch {
            let joinedRank = result.source?.quality?.unblockRank ?? -1
            if result.source == nil || joinedRank < quality.unblockRank {
                let escalated = await resolve(track, quality: quality,
                                              excluding: excluded, purpose: .playback)
                if escalated.source != nil { return escalated }
            }
        }
        return result
    }

    /// The verified good address for a track, when it beats a known
    /// floor tier. Used by the always-highest ladder to check the
    /// address cache before probing the network tier by tier. Only
    /// a probe-verified address qualifies; an inconclusive probe
    /// leaves the address to the normal race as an unverified
    /// fallback instead of shortcutting to it.
    static func verifiedCachedSource(for track: Track,
                                     aboveRank floorRank: Int) async -> ResolvedAudioSource? {
        let query = UnblockQuery(track: track)
        guard let cached = await UnblockRaceMemory.shared.cachedAddress(query: query, quality: .hires),
              let cachedID = AudioSourceID(rawValue: cached.sourceID),
              cachedID.isImported || SettingsManager.officialSourceEnabled,
              let cachedQuality = cached.quality.flatMap(AudioQuality.init(rawValue:)),
              cachedQuality.unblockRank > floorRank,
              let url = URL(string: cached.url) else { return nil }
        let stream = UnblockStream(url: url, quality: cachedQuality,
                                   bitrate: cached.bitrate, title: cached.title)
        switch await StreamProbe.validate(stream, durationMS: query.durationMS, timeout: 1.2) {
        case .accepted(let verified) where !verified.unverified:
            await UnblockRaceMemory.shared.recordWin(query: query, sourceID: cachedID, stream: verified)
            return ResolvedAudioSource(id: cachedID, stream: verified)
        case .accepted:
            return nil
        case .rejected:
            await UnblockRaceMemory.shared.evictCache(query: query)
            return nil
        }
    }

    private static func resolveCore(
        _ track: Track,
        quality: AudioQuality,
        excluding excluded: Set<AudioSourceID> = [],
        purpose: Purpose = .playback,
        bypassFailureMemory: Bool = false
    ) async -> Resolution {
        let query = UnblockQuery(track: track)
        let origin = AudioSourceID(platform: query.origin)
        // The official-source switch: off means no platform API is tried
        // at all — only the user's imported custom sources.
        let allowOfficial = SettingsManager.officialSourceEnabled

        // A previously verified good address for this track beats
        // re-running the whole race. It is still probed: signed URLs
        // expire, and a dead cached address must fall back to racing,
        // not to a playback error. The probe now runs beside the
        // race instead of serially in front of it: a slow cached
        // address no longer delays every other source behind its
        // 1.2 s probe budget, and a probe that meets the tier still
        // cancels the race the moment it lands.
        var cachedCandidate: (stream: UnblockStream, sourceID: AudioSourceID)?
        if purpose != .qualityOptions,
           let cached = await UnblockRaceMemory.shared.cachedAddress(query: query, quality: quality),
           let cachedID = AudioSourceID(rawValue: cached.sourceID),
           cachedID != origin, !excluded.contains(cachedID),
           cachedID.isImported || allowOfficial,
           let url = URL(string: cached.url) {
            let stream = UnblockStream(url: url,
                                       quality: cached.quality.flatMap(AudioQuality.init(rawValue:)),
                                       bitrate: cached.bitrate, title: cached.title)
            cachedCandidate = (stream, cachedID)
        }

        // Availability checks in parallel: each is an actor hop or a
        // store read, and serially they stacked up in front of the
        // race on every cut. An unavailable source (e.g. no custom
        // script imported yet) must not be tried: its clean miss
        // would be remembered and block the source the user then
        // imports.
        let candidates = parallelSources.filter {
            ($0.id.isImported || allowOfficial)
                && $0.id != origin && !excluded.contains($0.id)
        }
        let availability: [Bool] = await withTaskGroup(of: (Int, Bool).self) { group in
            for (index, source) in candidates.enumerated() {
                group.addTask { (index, await source.isAvailable()) }
            }
            var flags = [Bool](repeating: false, count: candidates.count)
            for await (index, available) in group { flags[index] = available }
            return flags
        }
        var usable: [any UnblockSource] = candidates.enumerated()
            .filter { availability[$0.offset] }
            .map(\.element)
        // Qishui joins the race too, just staggered: waiting for
        // everyone else to fail first added its whole download time
        // on top of the sweep. Prefetch still skips it.
        if purpose == .playback, allowOfficial, qishuiSource.id != origin,
           !excluded.contains(qishuiSource.id), await qishuiSource.isAvailable() {
            usable.append(qishuiSource)
        }
        let ordered = await order(usable, query: query)

        guard !ordered.isEmpty || cachedCandidate != nil else {
            return Resolution(source: nil, attemptedSources: [],
                              failureReason: noSourceError(attempted: [], allowOfficial: allowOfficial))
        }
        if let cachedCandidate {
            return await raceCachedAgainstSources(
                cachedCandidate, ordered: ordered, query: query,
                quality: quality, purpose: purpose, allowOfficial: allowOfficial,
                bypassFailureMemory: bypassFailureMemory)
        }
        let (winner, attempted, raceError) = await race(
            ordered, query: query, quality: quality, purpose: purpose, initial: nil,
            bypassFailureMemory: bypassFailureMemory)
        if let winner {
            await UnblockRaceMemory.shared.recordWin(
                query: query, sourceID: winner.id,
                stream: UnblockStream(url: winner.url, quality: winner.quality,
                                      bitrate: winner.bitrate, title: winner.title,
                                      probed: true, unverified: winner.unverified))
            return Resolution(source: winner, attemptedSources: attempted, failureReason: nil)
        }
        return Resolution(source: nil, attemptedSources: attempted,
                          failureReason: raceError
                              ?? noSourceError(attempted: attempted, allowOfficial: allowOfficial))
    }


    /// Cached-address probe and source race, first satisfactory
    /// answer wins. A probe meeting the tier cancels the race; a
    /// below-tier probe becomes the fallback and arms the catch-up
    /// window (the race gets that long to beat it, exactly as when
    /// the probe seeded the race serially); a rejected probe evicts
    /// the address and leaves the race to finish on its own.
    private static func raceCachedAgainstSources(
        _ cached: (stream: UnblockStream, sourceID: AudioSourceID),
        ordered: [any UnblockSource],
        query: UnblockQuery,
        quality: AudioQuality,
        purpose: Purpose,
        allowOfficial: Bool,
        bypassFailureMemory: Bool = false
    ) async -> Resolution {
        enum Event {
            case probe(StreamProbe.Result)
            case race(ResolvedAudioSource?, Set<AudioSourceID>, Error?)
            case fallbackDeadline
        }
        let (events, continuation) = AsyncStream<Event>.makeStream()
        var tasks: [Task<Void, Never>] = []
        tasks.append(Task {
            let result = await StreamProbe.validate(
                cached.stream, durationMS: query.durationMS, timeout: 1.2)
            continuation.yield(.probe(result))
        })
        if !ordered.isEmpty {
            tasks.append(Task {
                let outcome = await race(ordered, query: query, quality: quality,
                                         purpose: purpose, initial: nil,
                                         bypassFailureMemory: bypassFailureMemory)
                continuation.yield(.race(outcome.0, outcome.1, outcome.2))
            })
        }
        defer {
            tasks.forEach { $0.cancel() }
            continuation.finish()
        }

        var fallback: UnblockStream?
        var probeDone = false
        var raceOutcome: (ResolvedAudioSource?, Set<AudioSourceID>, Error?)?
        var raceDone = ordered.isEmpty

        func finish(_ winner: ResolvedAudioSource?,
                    attempted: Set<AudioSourceID>,
                    error: Error?) async -> Resolution {
            if let winner {
                await UnblockRaceMemory.shared.recordWin(
                    query: query, sourceID: winner.id,
                    stream: UnblockStream(url: winner.url, quality: winner.quality,
                                          bitrate: winner.bitrate, title: winner.title,
                                          probed: true, unverified: winner.unverified))
                return Resolution(source: winner, attemptedSources: attempted,
                                  failureReason: nil)
            }
            return Resolution(source: nil, attemptedSources: attempted,
                              failureReason: error
                                  ?? noSourceError(attempted: attempted,
                                                   allowOfficial: allowOfficial))
        }
        // Both sides answered (or the fallback window expired):
        // the better of the race winner and the cached fallback,
        // verified before unverified, then higher tier.
        func settle() async -> Resolution {
            let attempted = (raceOutcome?.1 ?? []).union([cached.sourceID])
            if var fallback {
                // This path already spent the catch-up window.
                if !fallback.meetsTarget(quality) { fallback.catchUpExhausted = true }
                let cachedSource = ResolvedAudioSource(id: cached.sourceID, stream: fallback)
                guard let raceWinner = raceOutcome?.0 else {
                    return await finish(cachedSource, attempted: attempted, error: nil)
                }
                let raceStream = UnblockStream(url: raceWinner.url, quality: raceWinner.quality,
                                               bitrate: raceWinner.bitrate,
                                               unverified: raceWinner.unverified)
                if isBetter((Int.max - 1, fallback), than: (0, raceStream)) {
                    return await finish(cachedSource, attempted: attempted, error: nil)
                }
                return await finish(raceWinner, attempted: attempted, error: nil)
            }
            return await finish(raceOutcome?.0, attempted: attempted,
                                error: raceOutcome?.2)
        }

        for await event in events {
            switch event {
            case .probe(.accepted(let verified)) where verified.meetsTarget(quality):
                return await finish(ResolvedAudioSource(id: cached.sourceID, stream: verified),
                                    attempted: [cached.sourceID], error: nil)
            case .probe(.accepted(let verified)):
                probeDone = true
                fallback = verified
                if raceDone { return await settle() }
                let window = verified.unverified
                    && (verified.quality?.meetsUnblockTarget(quality) ?? false)
                    ? min(0.6, quality.unblockCatchUpWindow)
                    : quality.unblockCatchUpWindow
                tasks.append(Task {
                    try? await Task.sleep(nanoseconds: UInt64(window * 1_000_000_000))
                    continuation.yield(.fallbackDeadline)
                })
            case .probe(.rejected):
                probeDone = true
                await UnblockRaceMemory.shared.evictCache(query: query)
                if raceDone { return await settle() }
            case .race(let winner, let attempted, let error):
                raceDone = true
                raceOutcome = (winner, attempted, error)
                if let winner, !winner.unverified,
                   winner.quality?.meetsUnblockTarget(quality) == true {
                    return await finish(winner,
                                        attempted: attempted.union([cached.sourceID]),
                                        error: nil)
                }
                if probeDone { return await settle() }
            case .fallbackDeadline:
                if fallback != nil { return await settle() }
            }
        }
        return await settle()
    }

    struct NoSourceError: LocalizedError {
        let attempted: Set<AudioSourceID>
        let allowOfficial: Bool
        var errorDescription: String? {
            if attempted.isEmpty {
                return allowOfficial
                    ? "第三方音源没有可用的来源"
                    : "官方源已关闭且未导入自定义音源，请先导入音源脚本或开启官方源"
            }
            let names = AudioSourceID.allCases.filter(attempted.contains).map(\.displayName)
            return "已试第三方音源（\(names.joined(separator: "、"))），均无完整版"
        }
    }

    private static func noSourceError(attempted: Set<AudioSourceID>, allowOfficial: Bool) -> Error {
        NoSourceError(attempted: attempted, allowOfficial: allowOfficial)
    }

    /// The tiers the source serving a gray track offers, for the quality menu.
    static func qualityOptions(for track: Track, source id: AudioSourceID) async -> [AudioQualityOption] {
        // A source the official-source switch turns off offers no tiers.
        if !id.isImported, !SettingsManager.officialSourceEnabled { return [] }
        if let platform = id.platform, !SourcePriority.isPlatformEnabled(platform) { return [] }
        guard let source = (parallelSources + [qishuiSource]).first(where: { $0.id == id }) else { return [] }
        let options = (try? await source.qualityOptions(UnblockQuery(track: track))) ?? []
        return AudioQualityOption.unified(options)
    }

    /// Preference order for launch stagger and tie-breaking. The
    /// source that won this track last time goes first; then the
    /// user's chain order decides custom vs cross-platform, signed-in
    /// accounts before anonymous ones, Qishui last inside cross.
    private static func order(_ sources: [any UnblockSource], query: UnblockQuery) async -> [any UnblockSource] {
        // Signed-in checks in parallel, same reason as the
        // availability checks: serial actor hops in front of the
        // race are pure cut latency.
        let signInFlags: [Bool] = await withTaskGroup(of: (Int, Bool).self) { group in
            for (index, source) in sources.enumerated()
            where !source.id.isImported && source.id != .qishui {
                group.addTask { (index, await source.isSignedIn()) }
            }
            var flags = [Bool](repeating: false, count: sources.count)
            for await (index, signedIn) in group { flags[index] = signedIn }
            return flags
        }
        var signedIn: [any UnblockSource] = []
        var anonymous: [any UnblockSource] = []
        var qishui: [any UnblockSource] = []
        for (index, source) in sources.enumerated() {
            if source.id.isImported { continue }
            if source.id == .qishui { qishui.append(source) }
            else if signInFlags[index] { signedIn.append(source) }
            else { anonymous.append(source) }
        }
        // Inside each group the learned record decides: sources
        // that usually succeed, and succeed fast, start first.
        // Ordering only — nobody is dropped from the race.
        let stats = await UnblockRaceMemory.shared.stats(
            for: sources.map { UnblockRaceMemory.sourceKey($0.id) })
        func ranked(_ group: [any UnblockSource]) -> [any UnblockSource] {
            func score(_ source: any UnblockSource) -> Double {
                guard let entry = stats[UnblockRaceMemory.sourceKey(source.id)] else { return 0.5 }
                let latency = entry.averageLatencyMS.map { 1 / (1 + $0 / 3000) } ?? 0.5
                return 0.7 * entry.successRate + 0.3 * latency
            }
            return group.enumerated()
                .sorted { lhs, rhs in
                    let left = score(lhs.element), right = score(rhs.element)
                    return left == right ? lhs.offset < rhs.offset : left > right
                }
                .map(\.element)
        }
        let custom = sources.filter { $0.id.isImported }
        // 音源优先级页的开关与混排顺序真接竞速：关掉的平台不参加，
        // 跨平台按混排名次出发，自定义与跨平台谁先看混排第一个启用条目。
        let cross = (ranked(signedIn) + ranked(anonymous) + qishui)
            .filter { $0.id.platform.map(SourcePriority.isPlatformEnabled) ?? true }
            .sorted { SourcePriority.rank(of: "platform:\($0.id.rawValue)") < SourcePriority.rank(of: "platform:\($1.id.rawValue)") }
        let enabledCustomIDs = await MainActor.run { CustomSourceStore.shared.enabledSources.map(\.id) }
        var ordered = SourcePriority.customBeforeCross(enabledCustomIDs: enabledCustomIDs)
            ? custom + cross
            : cross + custom
        if let remembered = await UnblockRaceMemory.shared.rememberedSource(query: query),
           let index = ordered.firstIndex(where: { $0.id.rawValue == remembered.sourceID }) {
            ordered.insert(ordered.remove(at: index), at: 0)
        }
        return ordered
    }

    // MARK: - The race

    private struct AttemptOutcome {
        var stream: UnblockStream? = nil
        var error: Error? = nil
    }

    private enum RaceEvent {
        case finished(Int, AttemptOutcome)
        case catchUpExpired
        case deadline
    }

    /// Which candidate is better: verified before unverified, then
    /// higher tier, then earlier preference, then higher bitrate.
    private static func isBetter(_ lhs: (index: Int, stream: UnblockStream),
                                 than rhs: (index: Int, stream: UnblockStream)) -> Bool {
        if lhs.stream.unverified != rhs.stream.unverified { return !lhs.stream.unverified }
        let leftRank = lhs.stream.quality?.unblockRank ?? -1
        let rightRank = rhs.stream.quality?.unblockRank ?? -1
        if leftRank != rightRank { return leftRank > rightRank }
        if lhs.index != rhs.index { return lhs.index < rhs.index }
        return (lhs.stream.bitrate ?? 0) > (rhs.stream.bitrate ?? 0)
    }

    private static func race(
        _ sources: [any UnblockSource],
        query: UnblockQuery,
        quality: AudioQuality,
        purpose: Purpose,
        initial: (index: Int, stream: UnblockStream, sourceID: AudioSourceID)?,
        bypassFailureMemory: Bool = false
    ) async -> (ResolvedAudioSource?, Set<AudioSourceID>, Error?) {
        await withTaskGroup(of: RaceEvent.self) { group in
            for (index, source) in sources.enumerated() {
                // Stagger by preference so the favourite gets a head
                // start and a fast win cancels the rest before they
                // spend quota; Qishui waits longer because it
                // downloads the whole file. Nobody is dropped: every
                // source still launches if nobody has won by then.
                var delay = min(Double(index) * 0.06, 0.18)
                if source.id == .qishui, sources.count > 1 { delay = max(delay, 1.2) }
                group.addTask {
                    if delay > 0 {
                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        if Task.isCancelled { return .finished(index, AttemptOutcome()) }
                    }
                    let timeout: TimeInterval
                    switch source.id {
                    case .custom:
                        timeout = purpose == .playback ? customTimeout : (purpose == .prefetch ? 13 : 11)
                    case .qishui:
                        timeout = qishuiTimeout
                    default:
                        timeout = sourceTimeout
                    }
                    let outcome = await attempt(source, query: query, quality: quality,
                                                purpose: purpose, timeout: timeout,
                                                bypassFailureMemory: bypassFailureMemory)
                    return .finished(index, outcome)
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(totalTimeout(purpose) * 1_000_000_000))
                return .deadline
            }
            defer { group.cancelAll() }

            var best: (index: Int, stream: UnblockStream, sourceID: AudioSourceID)? = initial
            var attempted = Set<AudioSourceID>()
            if let initial { attempted.insert(initial.sourceID) }
            var errors = [Int: Error]()
            var finishedCount = 0
            var catchUpArmed = false
            if best != nil {
                catchUpArmed = true
                let window = quality.unblockCatchUpWindow
                group.addTask {
                    try? await Task.sleep(nanoseconds: UInt64(window * 1_000_000_000))
                    return .catchUpExpired
                }
            }

            func winner() -> ResolvedAudioSource? {
                guard var best else { return nil }
                // This race already spent its catch-up window (or
                // exhausted every source) below target.
                if !best.stream.meetsTarget(quality) { best.stream.catchUpExhausted = true }
                return ResolvedAudioSource(id: best.sourceID, stream: best.stream)
            }

            for await event in group {
                switch event {
                case .deadline, .catchUpExpired:
                    if best != nil {
                        return (winner(), attempted, nil)
                    }
                    if case .deadline = event {
                        let firstError = errors.sorted(by: { $0.key < $1.key }).first?.value
                        return (nil, attempted, firstError)
                    }
                case .finished(let index, let outcome):
                    finishedCount += 1
                    attempted.insert(sources[index].id)
                    if let error = outcome.error { errors[index] = error }
                    if let stream = outcome.stream {
                        if stream.meetsTarget(quality) {
                            // 达标即停: cancel everyone still running.
                            return (ResolvedAudioSource(id: sources[index].id, stream: stream),
                                    attempted, nil)
                        }
                        let candidate = (index: index, stream: stream, sourceID: sources[index].id)
                        if best == nil || isBetter((candidate.index, candidate.stream),
                                                   than: (best!.index, best!.stream)) {
                            best = candidate
                        }
                        if !catchUpArmed {
                            catchUpArmed = true
                            // A candidate whose own race already spent
                            // the catch-up window (the script sweep)
                            // only earns the other sources a short
                            // grace — they were racing in parallel
                            // the whole time.
                            // An unverified stream that already
                            // meets the tier only earns a short
                            // grace for a verified rival, not the
                            // full below-target window.
                            let window = stream.catchUpExhausted
                                || (stream.unverified
                                    && (stream.quality?.meetsUnblockTarget(quality) ?? false))
                                ? min(0.6, quality.unblockCatchUpWindow)
                                : quality.unblockCatchUpWindow
                            group.addTask {
                                try? await Task.sleep(nanoseconds: UInt64(window * 1_000_000_000))
                                return .catchUpExpired
                            }
                        }
                    }
                    if finishedCount >= sources.count {
                        let firstError = errors.sorted(by: { $0.key < $1.key }).first?.value
                        return (winner(), attempted, best == nil ? firstError : nil)
                    }
                }
            }
            let firstError = errors.sorted(by: { $0.key < $1.key }).first?.value
            return (winner(), attempted, best == nil ? firstError : nil)
        }
    }

    /// One source's answer, probed before it may win. Failures are
    /// classified for the short failure memory: 无此歌 (clean miss)
    /// rests ten minutes, 无流 (matched but no usable stream, dead
    /// or fake address, timeout) only sixty seconds, so signing in,
    /// importing a script or a network blip unblocks retries quickly.
    private static func attempt(
        _ source: any UnblockSource,
        query: UnblockQuery,
        quality: AudioQuality,
        purpose: Purpose,
        timeout: TimeInterval,
        bypassFailureMemory: Bool = false
    ) async -> AttemptOutcome {
        let memory = UnblockRaceMemory.shared
        // Official-refusal second chance: a remembered miss must not
        // veto the third-party race when the official side just
        // refused for membership/rights （偶现无会员无法播放）.
        if !bypassFailureMemory,
           await memory.failureRemembered(sourceID: source.id, query: query, quality: quality) {
            return AttemptOutcome()
        }
        let started = Date()
        do {
            let stream = try await withTimeout(timeout) {
                try await source.resolve(query, quality: quality, purpose: purpose)
            }
            guard !Task.isCancelled else { return AttemptOutcome() }
            guard let stream else {
                if purpose == .playback { await memory.rememberFailure(sourceID: source.id, query: query, quality: quality, kind: .noSong) }
                await memory.recordAttempt(key: UnblockRaceMemory.sourceKey(source.id), success: false,
                                           latencyMS: Date().timeIntervalSince(started) * 1000)
                return AttemptOutcome()
            }
            switch await StreamProbe.validate(stream, durationMS: query.durationMS) {
            case .accepted(let verified):
                // A probe cut short by cancellation reports an
                // unverified fallback; that is not a success to
                // learn from, and the race has already moved on.
                guard !Task.isCancelled else { return AttemptOutcome() }
                await memory.recordAttempt(key: UnblockRaceMemory.sourceKey(source.id), success: true,
                                           latencyMS: Date().timeIntervalSince(started) * 1000)
                return AttemptOutcome(stream: verified)
            case .rejected:
                // Trial fragment or fake/dead address: refuse it and
                // let the race move on to the next source.
                if purpose == .playback { await memory.rememberFailure(sourceID: source.id, query: query, quality: quality, kind: .noStream) }
                await memory.recordAttempt(key: UnblockRaceMemory.sourceKey(source.id), success: false,
                                           latencyMS: Date().timeIntervalSince(started) * 1000)
                return AttemptOutcome(error: AudioSourceProviderError.rejectedStream)
            }
        } catch {
            if Task.isCancelled { return AttemptOutcome() }
            log.error("source=\(source.id.rawValue, privacy: .public) operation=resolve error=\(error.localizedDescription, privacy: .public)")
            if purpose == .playback { await memory.rememberFailure(sourceID: source.id, query: query, quality: quality, kind: .noStream) }
            await memory.recordAttempt(key: UnblockRaceMemory.sourceKey(source.id), success: false,
                                       latencyMS: Date().timeIntervalSince(started) * 1000)
            // Provider errors carry a user-readable reason; script and
            // transport errors stay in the log.
            return AttemptOutcome(error: error is AudioSourceProviderError ? error : nil)
        }
    }

    struct TimeoutError: LocalizedError {
        var errorDescription: String? { "Audio-source lookup timed out" }
    }

    /// True race, not a task group: a group waits for every
    /// child before returning, so an operation that ignores
    /// cancellation (a script stuck in a synchronous JS loop, a
    /// stalled socket) made the "timeout" never fire — the race
    /// hung past its deadline and, on rapid skips, hung tasks
    /// piled up behind it. Here the deadline resumes the caller
    /// and cancels the operation without awaiting it; whichever
    /// side finishes first wins exactly once.
    static func withTimeout<T: Sendable>(
        _ seconds: TimeInterval,
        _ operation: @escaping @Sendable () async throws -> T?
    ) async throws -> T? {
        let state = TimeoutRaceState<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.install(continuation)
                let operationTask = Task {
                    do {
                        state.resume(.success(try await operation()))
                    } catch {
                        state.resume(.failure(error))
                    }
                }
                let deadlineTask = Task {
                    try? await Task.sleep(
                        nanoseconds: UInt64(max(seconds, 0) * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    operationTask.cancel()
                    state.resume(.failure(TimeoutError()))
                }
                state.install(tasks: [operationTask, deadlineTask])
            }
        } onCancel: {
            state.cancel()
        }
    }

    /// Resume-once box for `withTimeout`; all entry points are
    /// lock-guarded because the operation, the deadline and the
    /// caller's cancellation race on different executors.
    private final class TimeoutRaceState<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation:
            CheckedContinuation<T?, Error>?
        private var tasks: [Task<Void, Never>] = []
        private var resumed = false
        private var cancelled = false

        func install(_ continuation: CheckedContinuation<T?, Error>) {
            lock.lock()
            self.continuation = continuation
            let cancelled = self.cancelled
            lock.unlock()
            if cancelled { resume(.failure(CancellationError())) }
        }

        func install(tasks: [Task<Void, Never>]) {
            lock.lock()
            self.tasks = tasks
            let done = resumed || cancelled
            lock.unlock()
            if done { tasks.forEach { $0.cancel() } }
        }

        func resume(_ result: Result<T?, Error>) {
            lock.lock()
            guard !resumed, let continuation else {
                lock.unlock()
                return
            }
            resumed = true
            self.continuation = nil
            let tasks = self.tasks
            lock.unlock()
            tasks.forEach { $0.cancel() }
            continuation.resume(with: result)
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let tasks = self.tasks
            lock.unlock()
            tasks.forEach { $0.cancel() }
            resume(.failure(CancellationError()))
        }
    }

    // MARK: - Official vs third-party race

    struct OfficialRaceResult {
        /// The official answer, when the official side won or only a
        /// trial remains. Nil when a third-party stream won.
        var data: SongURLData? = nil
        var url: URL? = nil
        /// Tier the probe actually measured on the official address.
        var officialQuality: AudioQuality? = nil
        var unblock: ResolvedAudioSource? = nil
        var attemptedSources: Set<AudioSourceID> = []
        var failureReason: Error? = nil
        var officialError: Error? = nil
        var isTrial: Bool { data?.freeTrialInfo != nil }
    }

    private struct OfficialCandidate {
        var data: SongURLData
        var url: URL
        var quality: AudioQuality?
        var unverified: Bool
        var isTrial: Bool { data.freeTrialInfo != nil }
        func meetsTarget(_ target: AudioQuality) -> Bool {
            !isTrial && !unverified && (quality?.meetsUnblockTarget(target) ?? false)
        }
    }

    private enum OfficialRaceEvent {
        case official(OfficialCandidate?, Error?)
        case unblock(Resolution)
        case launchOtherSide
        case catchUpExpired
        case deadline
    }

    /// Races the track's own platform against the third-party race
    /// instead of trying them serially. The chain-order favourite
    /// starts first, the other side joins after a short stagger (or
    /// immediately when the favourite answers trial / nothing /
    /// below-tier). A full stream meeting the requested tier wins at
    /// once; a below-tier full stream opens the catch-up window;
    /// a trial fragment is only ever used when no full stream
    /// exists anywhere — 试听最后.
    static func raceWithOfficial(
        track: Track,
        quality: AudioQuality,
        excluding excluded: Set<AudioSourceID> = [],
        purpose: Purpose = .playback,
        fetchOfficial: @escaping @Sendable () async throws -> SongURLData?
    ) async -> OfficialRaceResult {
        let query = UnblockQuery(track: track)
        let remembered = await UnblockRaceMemory.shared.rememberedSource(query: query)
        let rememberedIsThirdParty = remembered.map { $0.sourceID == AudioSourceID.custom.rawValue
            || (AudioSourceID(rawValue: $0.sourceID).map { $0 != AudioSourceID(platform: query.origin) } ?? false) } ?? false
        let enabledCustomIDs = await MainActor.run { CustomSourceStore.shared.enabledSources.map(\.id) }
        let officialFirst = SourcePriority.officialFirst(enabledCustomIDs: enabledCustomIDs) && !rememberedIsThirdParty

        let result = await raceOfficialAgainstUnblock(
            track: track, query: query, quality: quality, excluding: excluded,
            purpose: purpose, officialFirst: officialFirst, fetchOfficial: fetchOfficial)
        // The official side won with a full stream: remember it for
        // this track (third-party wins are recorded inside resolve).
        if let data = result.data, data.freeTrialInfo == nil, result.unblock == nil,
           let url = result.url, let origin = AudioSourceID(platform: query.origin) {
            await UnblockRaceMemory.shared.recordWin(
                query: query, sourceID: origin,
                stream: UnblockStream(url: url, quality: result.officialQuality,
                                      bitrate: data.br > 0 ? data.br : nil, probed: true))
        }
        return result
    }

    private static func raceOfficialAgainstUnblock(
        track: Track,
        query: UnblockQuery,
        quality: AudioQuality,
        excluding excluded: Set<AudioSourceID>,
        purpose: Purpose,
        officialFirst: Bool,
        fetchOfficial: @escaping @Sendable () async throws -> SongURLData?
    ) async -> OfficialRaceResult {
        let (events, continuation) = AsyncStream<OfficialRaceEvent>.makeStream()
        var tasks: [Task<Void, Never>] = []
        var officialLaunched = false
        var unblockLaunched = false
        var officialDone = false
        var unblockDone = false
        var officialCandidate: OfficialCandidate?
        var unblockCandidate: ResolvedAudioSource?
        var resolution: Resolution?
        var officialError: Error?
        var catchUpArmed = false

        func launchOfficial() {
            guard !officialLaunched else { return }
            officialLaunched = true
            tasks.append(Task {
                do {
                    let data = try await fetchOfficial()
                    continuation.yield(.official(await makeOfficialCandidate(data, track: track, query: query), nil))
                } catch {
                    continuation.yield(.official(nil, error))
                }
            })
        }
        func launchUnblock() {
            guard !unblockLaunched else { return }
            unblockLaunched = true
            tasks.append(Task {
                continuation.yield(.unblock(await resolve(track, quality: quality,
                                                          excluding: excluded, purpose: purpose)))
            })
        }
        func armCatchUp(exhausted: Bool = false) {
            guard !catchUpArmed else { return }
            catchUpArmed = true
            let window = exhausted ? min(0.35, quality.unblockCatchUpWindow)
                : quality.unblockCatchUpWindow
            tasks.append(Task {
                try? await Task.sleep(nanoseconds: UInt64(window * 1_000_000_000))
                continuation.yield(.catchUpExpired)
            })
        }
        func bestResult() -> OfficialRaceResult {
            // Full streams only; the trial is used solely when
            // nothing full exists anywhere.
            let officialFull = officialCandidate.flatMap { $0.isTrial ? nil : $0 }
            if let officialFull, let unblockCandidate {
                let officialRank = officialFull.quality?.unblockRank ?? -1
                let unblockRank = unblockCandidate.quality?.unblockRank ?? -1
                let officialWins = officialRank != unblockRank
                    ? officialRank > unblockRank
                    : (officialFull.unverified == unblockCandidate.unverified
                        ? officialFirst
                        : !officialFull.unverified)
                if !officialWins {
                    return OfficialRaceResult(unblock: unblockCandidate,
                                              attemptedSources: resolution?.attemptedSources ?? [],
                                              failureReason: resolution?.failureReason,
                                              officialError: officialError)
                }
            }
            if let officialFull {
                return OfficialRaceResult(data: officialFull.data, url: officialFull.url,
                                          officialQuality: officialFull.quality,
                                          attemptedSources: resolution?.attemptedSources ?? [],
                                          failureReason: resolution?.failureReason,
                                          officialError: officialError)
            }
            if let unblockCandidate {
                return OfficialRaceResult(unblock: unblockCandidate,
                                          attemptedSources: resolution?.attemptedSources ?? [],
                                          failureReason: resolution?.failureReason,
                                          officialError: officialError)
            }
            if let trial = officialCandidate {
                return OfficialRaceResult(data: trial.data, url: trial.url,
                                          officialQuality: trial.quality,
                                          attemptedSources: resolution?.attemptedSources ?? [],
                                          failureReason: resolution?.failureReason,
                                          officialError: officialError)
            }
            return OfficialRaceResult(attemptedSources: resolution?.attemptedSources ?? [],
                                      failureReason: resolution?.failureReason,
                                      officialError: officialError)
        }
        func hasFullCandidate() -> Bool {
            (officialCandidate.map { !$0.isTrial } ?? false) || unblockCandidate != nil
        }

        if officialFirst { launchOfficial() } else { launchUnblock() }
        tasks.append(Task {
            try? await Task.sleep(nanoseconds: 120_000_000)
            continuation.yield(.launchOtherSide)
        })
        let deadline = purpose == .playback ? 50.0 : 18.0
        tasks.append(Task {
            try? await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000))
            continuation.yield(.deadline)
        })
        defer {
            tasks.forEach { $0.cancel() }
            continuation.finish()
        }

        for await event in events {
            switch event {
            case .launchOtherSide:
                launchOfficial()
                launchUnblock()
            case .catchUpExpired:
                if hasFullCandidate() { return bestResult() }
            case .deadline:
                return bestResult()
            case .official(let candidate, let error):
                officialDone = true
                officialCandidate = candidate
                officialError = error
                if let candidate, candidate.meetsTarget(quality) {
                    return OfficialRaceResult(data: candidate.data, url: candidate.url,
                                              officialQuality: candidate.quality,
                                              attemptedSources: resolution?.attemptedSources ?? [],
                                              officialError: officialError)
                }
                // Trial / nothing / below-tier: third parties join
                // now if they have not already, and a below-tier
                // full stream opens the catch-up window.
                launchUnblock()
                if let candidate, !candidate.isTrial {
                    armCatchUp(exhausted: candidate.unverified
                        && (candidate.quality?.meetsUnblockTarget(quality) ?? false))
                }
                if unblockDone { return bestResult() }
            case .unblock(let result):
                unblockDone = true
                resolution = result
                unblockCandidate = result.source
                if let source = result.source,
                   !source.unverified,
                   source.quality?.meetsUnblockTarget(quality) == true {
                    return OfficialRaceResult(unblock: source,
                                              attemptedSources: result.attemptedSources,
                                              officialError: officialError)
                }
                launchOfficial()
                if let source = result.source {
                    armCatchUp(exhausted: source.catchUpExhausted
                        || (source.unverified
                            && (source.quality?.meetsUnblockTarget(quality) ?? false)))
                }
                if officialDone { return bestResult() }
            }
        }
        return bestResult()
    }

    /// Probes the official answer before it may win: a dead or
    /// fake-low-bitrate official address must not beat a working
    /// third-party stream. Trial fragments skip the probe — they
    /// are already known to be fragments and only play last.
    private static func makeOfficialCandidate(_ data: SongURLData?, track: Track,
                                          query: UnblockQuery) async -> OfficialCandidate? {
        guard let data, let address = data.url, let url = track.playbackURL(address) else {
            if let origin = AudioSourceID(platform: query.origin) {
                await UnblockRaceMemory.shared.recordAttempt(
                    key: UnblockRaceMemory.sourceKey(origin), success: false, latencyMS: nil)
            }
            return nil
        }
        if data.freeTrialInfo != nil {
            return OfficialCandidate(data: data, url: url, quality: data.resolvedAudioQuality,
                                     unverified: false)
        }
        let stream = UnblockStream(url: url, quality: data.resolvedAudioQuality,
                                   bitrate: data.br > 0 ? data.br : nil)
        switch await StreamProbe.validate(stream, durationMS: query.durationMS) {
        case .accepted(let verified):
            if let origin = AudioSourceID(platform: query.origin) {
                await UnblockRaceMemory.shared.recordAttempt(
                    key: UnblockRaceMemory.sourceKey(origin), success: true, latencyMS: nil)
            }
            return OfficialCandidate(data: data, url: verified.url,
                                     quality: verified.quality ?? data.resolvedAudioQuality,
                                     unverified: verified.unverified)
        case .rejected:
            if let origin = AudioSourceID(platform: query.origin) {
                await UnblockRaceMemory.shared.recordAttempt(
                    key: UnblockRaceMemory.sourceKey(origin), success: false, latencyMS: nil)
            }
            return nil
        }
    }
}

// MARK: - Address probe

/// Range-probes a stream address before it may win a race: the
/// address must answer, must not be an HTML/JSON error page in
/// disguise, and its size over the track duration must not read as
/// a trial fragment or fake file (< 96 kbps). Definitive failures
/// reject the address so the race moves to the next source;
/// inconclusive probes (timeout, Range refused) keep the stream as
/// an unverified fallback instead of discarding a possibly-good
/// address outright.
enum StreamProbe {
    enum Result: Sendable {
        case accepted(UnblockStream)
        case rejected
    }

    static let minimumBitrate: Double = 96_000

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 6
        return URLSession(configuration: configuration)
    }()

    /// Tiered probe budget: the probe only needs headers and the
    /// first bytes, so a candidate that cannot show them within
    /// the budget is kept as an unverified fallback rather than
    /// holding its race slot (or, for a cached address, the whole
    /// race) hostage. Callers pass a shorter budget when the probe
    /// sits serially in front of other work.
    static func validate(_ stream: UnblockStream, durationMS: Int,
                         timeout: TimeInterval = 1.5) async -> Result {
        if stream.probed { return .accepted(stream) }
        if stream.url.isFileURL {
            var accepted = stream
            accepted.probed = true
            return .accepted(accepted)
        }
        do {
            return try await UnblockResolver.withTimeout(timeout) {
                await probe(stream, durationMS: durationMS, timeout: timeout)
            } ?? .accepted(unverified(stream))
        } catch {
            return .accepted(unverified(stream))
        }
    }

    private static func probe(_ stream: UnblockStream, durationMS: Int,
                              timeout: TimeInterval) async -> Result {
        let url = stream.url
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            return .rejected
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        // Bilibili CDN 403s without its Referer; probe like playback.
        BilibiliStreamHeaders.apply(to: &request)
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            return .accepted(unverified(stream))
        }
        guard let http = response as? HTTPURLResponse else {
            return .accepted(unverified(stream))
        }
        switch http.statusCode {
        case 200...299:
            break
        case 401, 403, 404, 410, 416, 500...599:
            return .rejected
        default:
            // 405/501 and friends: Range refused, the player itself
            // may still stream it fine.
            return .accepted(unverified(stream))
        }
        let mime = http.mimeType?.lowercased() ?? ""
        if mime.hasPrefix("text/html") || mime.hasPrefix("application/json") {
            return .rejected
        }
        var header = Data()
        do {
            for try await byte in bytes {
                header.append(byte)
                if header.count >= 1024 { break }
            }
        } catch {
            return header.isEmpty ? .accepted(unverified(stream)) : finish(stream, header: header,
                                                                           http: http, mime: mime,
                                                                           durationMS: durationMS)
        }
        guard !header.isEmpty else { return .rejected }
        return finish(stream, header: header, http: http, mime: mime, durationMS: durationMS)
    }

    private static func unverified(_ stream: UnblockStream) -> UnblockStream {
        var copy = stream
        copy.probed = true
        copy.unverified = true
        return copy
    }

    private static func finish(_ stream: UnblockStream, header: Data, http: HTTPURLResponse,
                               mime: String, durationMS: Int) -> Result {
        // An error page wearing an audio content type.
        let head = header.prefix(64).drop(while: { $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 })
        if head.first == UInt8(ascii: "{") || head.first == UInt8(ascii: "<") {
            return .rejected
        }
        let total: Double?
        if http.statusCode == 206,
           let range = http.value(forHTTPHeaderField: "Content-Range"),
           let size = range.split(separator: "/").last.flatMap({ Double($0) }) {
            total = size
        } else if http.statusCode == 200, http.expectedContentLength > 0 {
            total = Double(http.expectedContentLength)
        } else {
            total = nil
        }
        let seconds = Double(durationMS) / 1000
        let bitrate = AudioQualityOption.estimatedBitrate(byteCount: total, durationSeconds: seconds)
        // A short file over a full-length track is a trial fragment
        // or a placeholder, whatever the source claimed.
        if let bitrate, bitrate < minimumBitrate { return .rejected }

        var accepted = stream
        accepted.probed = true
        // A very high measured bitrate backs a lossless claim even
        // when the header is not FLAC (WAV, ALAC in MP4).
        let losslessClaim = (stream.quality?.unblockRank ?? -1) >= AudioQuality.lossless.unblockRank
            && (bitrate ?? 0) > 500_000
        let measured = AudioQualityCheck.flacTier(header: header)
            ?? (losslessClaim ? stream.quality : nil)
            ?? AudioQualityCheck.tier(header: header, mimeType: mime, bitrate: bitrate.map { $0 * 0.95 })
            ?? AudioQualityCheck.lossyTier(bitrate: bitrate.map { $0 * 0.95 })
        if let measured {
            // The bytes decide the tier, not the claim: a "FLAC"
            // address serving 128k MP3 is standard, and races as such.
            accepted.quality = measured
            accepted.title = AudioQualityOption.unifiedTitle(
                quality: measured, reportedBitrate: nil,
                byteCount: total, durationSeconds: seconds > 0 ? seconds : nil)
        } else if bitrate == nil, !hasAudioMagic(header) {
            // Nothing confirmed this is audio at all.
            accepted.unverified = true
        }
        if let bitrate { accepted.bitrate = Int(bitrate) }
        return .accepted(accepted)
    }

    private static func hasAudioMagic(_ header: Data) -> Bool {
        let bytes = [UInt8](header.prefix(12))
        guard bytes.count >= 4 else { return false }
        if bytes.starts(with: [0x66, 0x4C, 0x61, 0x43]) { return true } // fLaC
        if bytes.starts(with: [0x49, 0x44, 0x33]) { return true } // ID3
        if bytes.starts(with: [0x4F, 0x67, 0x67, 0x53]) { return true } // OggS
        if bytes.starts(with: [0x52, 0x49, 0x46, 0x46]) { return true } // RIFF
        if bytes.count >= 8, Array(bytes[4..<8]) == [0x66, 0x74, 0x79, 0x70] { return true } // ftyp
        if bytes[0] == 0xFF, bytes[1] & 0xE0 == 0xE0 { return true } // MP3/ADTS sync
        return false
    }
}

// MARK: - Race memory

enum UnblockFailureKind {
    /// The source has no copy of this song at all.
    case noSong
    /// The song exists there but no usable stream came back.
    case noStream

    var lifetime: TimeInterval {
        switch self {
        case .noSong: return 10 * 60
        case .noStream: return 60
        }
    }
}

/// What the races learn: per-source and per-script success rates
/// with last-success times (ordering only, never truncation), the
/// last verified good address per track, the source that won each
/// track last time, and short failure memory so skipping back and
/// forth does not re-run every search. Stats, cache and remembered
/// winners persist across launches; failures are session-only.
actor UnblockRaceMemory {
    static let shared = UnblockRaceMemory()

    struct Stats: Codable {
        var attempts = 0
        var successes = 0
        var lastSuccessAt: Date?
        var lastFailureAt: Date?
        var averageLatencyMS: Double?

        /// Bayesian-smoothed success rate: untested sits at 0.5,
        /// proven-good rises, proven-bad sinks, nobody is excluded.
        var successRate: Double {
            Double(successes + 1) / Double(attempts + 2)
        }
    }

    struct CachedAddress: Codable {
        var sourceID: String
        var url: String
        var quality: String?
        var bitrate: Int?
        var title: String?
        var storedAt: Date
    }

    struct RememberedSource: Codable {
        var sourceID: String
        var scriptID: String?
        var platform: String?
        var updatedAt: Date
    }

    private var stats: [String: Stats] = [:]
    private var cache: [String: CachedAddress] = [:]
    private var remembered: [String: RememberedSource] = [:]
    private var failures: [String: Date] = [:]
    private var lastSave = Date.distantPast

    private static let statsKey = "unblock.raceMemory.stats.v1"
    private static let cacheKey = "unblock.raceMemory.cache.v1"
    private static let rememberedKey = "unblock.raceMemory.remembered.v1"
    /// Signed stream URLs expire, but every reuse is
    /// probe-verified and a dead address is evicted on the spot,
    /// so keeping the last good address for twelve hours only
    /// trades a short probe for a whole re-run race.
    private static let cacheLifetime: TimeInterval = 12 * 60 * 60

    init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.statsKey),
           let decoded = try? JSONDecoder().decode([String: Stats].self, from: data) {
            stats = decoded
        }
        if let data = defaults.data(forKey: Self.cacheKey),
           let decoded = try? JSONDecoder().decode([String: CachedAddress].self, from: data) {
            cache = decoded
        }
        if let data = defaults.data(forKey: Self.rememberedKey),
           let decoded = try? JSONDecoder().decode([String: RememberedSource].self, from: data) {
            remembered = decoded
        }
    }

    static func sourceKey(_ id: AudioSourceID) -> String { "source:\(id.rawValue)" }
    static func scriptKey(_ scriptID: String, platform: String) -> String {
        "script:\(scriptID)|\(platform)"
    }
    static func scriptKey(_ scriptID: String) -> String { "script:\(scriptID)" }

    // MARK: Stats

    func stats(for keys: [String]) -> [String: Stats] {
        Dictionary(uniqueKeysWithValues: keys.compactMap { key in stats[key].map { (key, $0) } })
    }

    func recordAttempt(key: String, success: Bool, latencyMS: Double?) {
        var entry = stats[key] ?? Stats()
        entry.attempts += 1
        if success {
            entry.successes += 1
            entry.lastSuccessAt = Date()
        } else {
            entry.lastFailureAt = Date()
        }
        if let latencyMS, latencyMS > 0 {
            entry.averageLatencyMS = entry.averageLatencyMS.map { $0 * 0.7 + latencyMS * 0.3 } ?? latencyMS
        }
        stats[key] = entry
        if stats.count > 2000 {
            // Keep the most recently active entries.
            let sorted = stats.sorted {
                ($0.value.lastSuccessAt ?? $0.value.lastFailureAt ?? .distantPast)
                    > ($1.value.lastSuccessAt ?? $1.value.lastFailureAt ?? .distantPast)
            }
            stats = Dictionary(uniqueKeysWithValues: sorted.prefix(1500).map { ($0.key, $0.value) })
        }
        saveIfDue()
    }

    // MARK: Good-address cache and remembered winner

    func cachedAddress(query: UnblockQuery, quality: AudioQuality) -> CachedAddress? {
        guard let entry = cache[query.raceKey],
              Date().timeIntervalSince(entry.storedAt) < Self.cacheLifetime else {
            if cache[query.raceKey] != nil { cache[query.raceKey] = nil }
            return nil
        }
        // Do not serve a much higher tier than asked (a lossless
        // address cached on Wi-Fi must not answer a cellular
        // standard request); a lower tier may seed the race as the
        // below-target candidate while better tiers are chased.
        if let cachedQuality = entry.quality.flatMap(AudioQuality.init(rawValue:)) {
            if cachedQuality.unblockRank > quality.unblockRank,
               quality.unblockRank < AudioQuality.lossless.unblockRank {
                return nil
            }
            if cachedQuality.unblockRank < AudioQuality.exhigh.unblockRank,
               quality.unblockRank >= AudioQuality.lossless.unblockRank {
                return nil
            }
        }
        return entry
    }

    func evictCache(query: UnblockQuery) {
        cache[query.raceKey] = nil
        saveIfDue(force: true)
    }

    func rememberedSource(query: UnblockQuery) -> RememberedSource? {
        remembered[query.raceKey]
    }

    func rememberWinner(query: UnblockQuery, sourceID: AudioSourceID,
                        scriptID: String?, platform: String?) {
        remembered[query.raceKey] = RememberedSource(
            sourceID: sourceID.rawValue, scriptID: scriptID, platform: platform, updatedAt: Date())
        pruneRemembered()
        saveIfDue()
    }

    /// A stream that actually won: cache its address and remember
    /// its source for this track.
    func recordWin(query: UnblockQuery, sourceID: AudioSourceID, stream: UnblockStream,
                   scriptID: String? = nil, platform: String? = nil) {
        // An unverified address is not a known-good address.
        if !stream.unverified, !stream.url.isFileURL {
            cache[query.raceKey] = CachedAddress(
                sourceID: sourceID.rawValue, url: stream.url.absoluteString,
                quality: stream.quality?.rawValue, bitrate: stream.bitrate,
                title: stream.title, storedAt: Date())
            if cache.count > 300 {
                let sorted = cache.sorted { $0.value.storedAt > $1.value.storedAt }
                cache = Dictionary(uniqueKeysWithValues: sorted.prefix(250).map { ($0.key, $0.value) })
            }
        }
        let existing = remembered[query.raceKey]
        remembered[query.raceKey] = RememberedSource(
            sourceID: sourceID.rawValue,
            scriptID: scriptID ?? (existing?.sourceID == sourceID.rawValue ? existing?.scriptID : nil),
            platform: platform ?? (existing?.sourceID == sourceID.rawValue ? existing?.platform : nil),
            updatedAt: Date())
        pruneRemembered()
        saveIfDue(force: true)
    }

    private func pruneRemembered() {
        guard remembered.count > 500 else { return }
        let sorted = remembered.sorted { $0.value.updatedAt > $1.value.updatedAt }
        remembered = Dictionary(uniqueKeysWithValues: sorted.prefix(400).map { ($0.key, $0.value) })
    }

    // MARK: Short failure memory

    private func noSongKey(_ scope: String, _ query: UnblockQuery) -> String {
        "\(scope)|\(query.raceKey)|noSong"
    }

    private func noStreamKey(_ scope: String, _ query: UnblockQuery, _ quality: AudioQuality) -> String {
        "\(scope)|\(query.raceKey)|noStream|\(quality.rawValue)"
    }

    func failureRemembered(sourceID: AudioSourceID, query: UnblockQuery, quality: AudioQuality) -> Bool {
        failureRemembered(scope: Self.sourceKey(sourceID), query: query, quality: quality)
    }

    func failureRemembered(scriptID: String, platform: String, query: UnblockQuery,
                           quality: AudioQuality) -> Bool {
        failureRemembered(scope: Self.scriptKey(scriptID, platform: platform), query: query, quality: quality)
    }

    private func failureRemembered(scope: String, query: UnblockQuery, quality: AudioQuality) -> Bool {
        let now = Date()
        for key in [noSongKey(scope, query), noStreamKey(scope, query, quality)] {
            if let expiry = failures[key] {
                if expiry > now { return true }
                failures[key] = nil
            }
        }
        return false
    }

    func rememberFailure(sourceID: AudioSourceID, query: UnblockQuery,
                         quality: AudioQuality, kind: UnblockFailureKind) {
        rememberFailure(scope: Self.sourceKey(sourceID), query: query, quality: quality, kind: kind)
    }

    func rememberFailure(scriptID: String, platform: String, query: UnblockQuery,
                         quality: AudioQuality, kind: UnblockFailureKind) {
        rememberFailure(scope: Self.scriptKey(scriptID, platform: platform),
                        query: query, quality: quality, kind: kind)
    }

    private func rememberFailure(scope: String, query: UnblockQuery,
                                 quality: AudioQuality, kind: UnblockFailureKind) {
        let now = Date()
        if failures.count > 1000 { failures = failures.filter { $0.value > now } }
        let key = kind == .noSong ? noSongKey(scope, query) : noStreamKey(scope, query, quality)
        failures[key] = now.addingTimeInterval(kind.lifetime)
    }

    /// Importing, toggling or re-ranking sources invalidates every
    /// remembered miss: the landscape just changed.
    func clearFailures() {
        failures.removeAll()
    }

    private func saveIfDue(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastSave) > 5 else { return }
        lastSave = now
        let defaults = UserDefaults.standard
        if let data = try? JSONEncoder().encode(stats) { defaults.set(data, forKey: Self.statsKey) }
        if let data = try? JSONEncoder().encode(cache) { defaults.set(data, forKey: Self.cacheKey) }
        if let data = try? JSONEncoder().encode(remembered) { defaults.set(data, forKey: Self.rememberedKey) }
    }
}

/// Compatibility facade: source management clears remembered misses
/// when scripts are imported, toggled or re-ranked.
actor UnblockFailureMemory {
    static let shared = UnblockFailureMemory()

    func removeAll() async {
        await UnblockRaceMemory.shared.clearFailures()
    }
}
