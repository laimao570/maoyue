import Foundation

/// The user's imported custom sources, raced as one unblock source.
///
/// Every enabled script × every platform it declares is a job; jobs
/// run in rounds (each script's best platform first, then the next
/// platform, and so on) with bounded concurrency and one in-flight
/// job per script. Nothing is truncated: ranking — speed test,
/// learned success rate, last success — only decides launch order,
/// so a working script deep in the list is still reached when the
/// favourites fail (the 《一半一半》 failure mode, where only the
/// first few scripts were ever tried). A stream meeting the
/// requested tier stops the sweep at once; a below-tier stream
/// opens the catch-up window for a better tier, then the best
/// stream in hand wins. Every returned address is Range-probed
/// first, and trial fragments / fake low-bitrate files are refused
/// so the sweep moves on to the next script.
///
/// Platforms Coda can supply a song ID for: NetEase (wy), QQ (tx),
/// KuGou (kg), Kuwo (kw), Migu (mg) and Qishui (qs; scripts may
/// declare it as qsvip, normalised to qs), each searched once per
/// track and shared by every script. Qishui goes last: its search
/// needs a signed-in account unless the track itself is Qishui's,
/// and its streams are the ones most likely to come back encrypted.
struct CustomUnblockSource: UnblockSource {
    let id = AudioSourceID.custom

    /// Platforms Coda can supply a song ID for, in fallback order.
    static let searchablePlatforms = ["wy", "tx", "kg", "kw", "mg", "qs"]
    /// LX quality tokens from lowest to highest.
    static let tokenOrder = ["128k", "320k", "flac", "flac24bit"]
    /// Streams below this are previews or placeholders, not the track.
    static let minimumBitrate: Double = StreamProbe.minimumBitrate

    func isAvailable() async -> Bool {
        await CustomSourceStore.shared.hasEnabledSources
    }

    func isSignedIn() async -> Bool { false }

    func resolve(_ query: UnblockQuery, quality: AudioQuality) async throws -> UnblockStream? {
        try await resolve(query, quality: quality, purpose: .playback)
    }

    func resolve(_ query: UnblockQuery, quality: AudioQuality,
                 purpose: UnblockPurpose) async throws -> UnblockStream? {
        // All enabled scripts, ranked for launch order only.
        let ranked = await CustomSourceStore.shared.rankedEnabledSources
        guard !ranked.isEmpty else { return nil }
        let memory = UnblockRaceMemory.shared
        let remembered = await memory.rememberedSource(query: query)
        let statKeys = ranked.flatMap { source in
            [UnblockRaceMemory.scriptKey(source.id)]
                + Self.searchablePlatforms.map { UnblockRaceMemory.scriptKey(source.id, platform: $0) }
        }
        let stats = await memory.stats(for: statKeys)
        let scripts = Self.orderedScripts(ranked, stats: stats,
                                          rememberedScriptID: remembered?.scriptID,
                                          quality: quality)

        // Jobs in rounds: round r is every script's r-th platform,
        // scripts in ranked order inside the round. A script whose
        // capabilities were never loaded gets a placeholder job that
        // loads it and expands into its platform jobs.
        var jobsByRound: [[Job]] = []
        for (scriptIndex, source) in scripts.enumerated() {
            let platforms: [String?]
            if let capabilities = source.capabilities, !capabilities.isEmpty {
                platforms = Self.orderedPlatforms(for: query.origin, declared: capabilities,
                                                  scriptID: source.id, stats: stats,
                                                  rememberedPlatform: remembered?.scriptID == source.id
                                                      ? remembered?.platform : nil)
                    .map { Optional($0) }
            } else {
                platforms = [nil]
            }
            for (round, platform) in platforms.enumerated() {
                while jobsByRound.count <= round { jobsByRound.append([]) }
                jobsByRound[round].append(Job(scriptID: source.id, scriptIndex: scriptIndex,
                                              platform: platform))
            }
        }
        let pending = jobsByRound.flatMap { $0 }
        guard !pending.isEmpty else { return nil }
        return try await sweep(pending: pending, query: query, quality: quality, purpose: purpose)
    }

    func qualityOptions(_ query: UnblockQuery) async throws -> [AudioQualityOption] {
        // Tier probes in parallel: serially, the quality menu paid
        // four script sweeps back to back. Results keep tier order
        // and dedupe by the tier actually served, as before.
        let tiers: [AudioQuality] = [.standard, .exhigh, .lossless, .hires]
        let streams: [UnblockStream?] = await withTaskGroup(
            of: (Int, UnblockStream?).self
        ) { group in
            for (index, tier) in tiers.enumerated() {
                group.addTask {
                    (index, try? await resolve(query, quality: tier, purpose: .qualityOptions))
                }
            }
            var results = [UnblockStream?](repeating: nil, count: tiers.count)
            for await (index, stream) in group { results[index] = stream }
            return results
        }
        var options: [AudioQualityOption] = []
        for stream in streams {
            guard let stream, let served = stream.quality,
                  !options.contains(where: { $0.quality == served }) else { continue }
            options.append(.init(quality: served, title: stream.title ?? AudioQualityOption.unifiedTitle(quality: served)))
        }
        return options
    }

    // MARK: - Ranking (order only, never truncation)

    /// Launch order from the speed test, the learned success rate
    /// and the last success; the script that won this track last
    /// time goes first. Every script stays in the sweep.
    static func orderedScripts(_ sources: [CustomSource],
                               stats: [String: UnblockRaceMemory.Stats],
                               rememberedScriptID: String?,
                               quality: AudioQuality) -> [CustomSource] {
        func score(_ source: CustomSource) -> Double {
            let entry = stats[UnblockRaceMemory.scriptKey(source.id)]
            let successRate = entry?.successRate ?? 0.5
            let speedScore: Double
            if let ms = source.speedMilliseconds {
                speedScore = 1 / (1 + Double(ms) / 600)
            } else if source.speedTestedAt != nil {
                speedScore = 0.05 // tested, every node unreachable
            } else {
                speedScore = 0.5 // untested: neutral, list order breaks ties
            }
            let recency: Double
            if let last = entry?.lastSuccessAt {
                let ageDays = Date().timeIntervalSince(last) / 86_400
                recency = ageDays <= 1 ? 1 : ageDays <= 7 ? 0.75 : ageDays <= 30 ? 0.5 : 0.3
            } else {
                recency = (entry?.attempts ?? 0) > 0 ? 0.15 : 0.4
            }
            var value = 0.55 * successRate + 0.25 * speedScore + 0.20 * recency
            // Declared-tier capability: a script that can only serve
            // 320k must not fill the first concurrency slots ahead
            // of FLAC-capable scripts when lossless was requested —
            // that ordering, not a lack of sources, is why fast
            // 320k kept winning. Unknown capabilities stay neutral.
            if let capabilities = source.capabilities, !capabilities.isEmpty {
                let declared = Set(capabilities.values.flatMap { $0 })
                let best = tokenOrder.last { declared.contains($0) }
                let wanted = token(for: quality, declared: Array(declared))
                if let best, let bestIndex = tokenOrder.firstIndex(of: best),
                   let wantedIndex = tokenOrder.firstIndex(of: wanted) {
                    value += bestIndex >= wantedIndex ? 0.6 : -0.6
                }
            }
            if source.id == rememberedScriptID { value += 10 }
            return value
        }
        return sources.enumerated()
            .sorted { lhs, rhs in
                let left = score(lhs.element), right = score(rhs.element)
                return left == right ? lhs.offset < rhs.offset : left > right
            }
            .map(\.element)
    }

    /// Platform order inside one script: the platform that won this
    /// track, then the track's own platform (its ID is exact), then
    /// by learned per-platform success rate, then canonical order.
    static func orderedPlatforms(for origin: MusicProvider,
                                 declared: LXScriptRuntime.Capabilities,
                                 scriptID: String,
                                 stats: [String: UnblockRaceMemory.Stats],
                                 rememberedPlatform: String?) -> [String] {
        let canonical = platforms(for: origin, declared: declared)
        let own = canonical.first
        return canonical.enumerated().sorted { lhs, rhs in
            func rank(_ item: (offset: Int, element: String)) -> (Int, Double, Int) {
                if item.element == rememberedPlatform { return (0, 0, item.offset) }
                if item.element == own { return (1, 0, item.offset) }
                let rate = stats[UnblockRaceMemory.scriptKey(scriptID, platform: item.element)]?.successRate ?? 0.5
                return (2, -rate, item.offset)
            }
            return rank(lhs) < rank(rhs)
        }.map(\.element)
    }

    // MARK: - Platforms and tiers

    static func platforms(for origin: MusicProvider, declared: LXScriptRuntime.Capabilities) -> [String] {
        let own: String? = switch origin {
        case .netease: "wy"
        case .qq: "tx"
        case .kugou: "kg"
        case .qishui: "qs"
        case .kuwo: "kw"
        case .migu: "mg"
        case .bilibili, .apple, .bodian: nil
        }
        // Stored capabilities from before the alias was normalised
        // may still say qsvip; it is the same platform as qs.
        let declaredPlatforms = Set(declared.keys.map { $0 == "qsvip" ? "qs" : $0 })
        let order = (own.map { [$0] } ?? []) + searchablePlatforms.filter { $0 != own }
        return order.filter { declaredPlatforms.contains($0) }
    }

    /// The highest declared token not above the wanted tier; the lowest when
    /// all are above it; the wanted token when the script lists none.
    static func token(for quality: AudioQuality, declared: [String]) -> String {
        let wanted: String
        switch quality {
        case .standard: wanted = "128k"
        case .higher, .exhigh: wanted = "320k"
        case .lossless: wanted = "flac"
        case .hires, .jyeffect, .sky, .jymaster: wanted = "flac24bit"
        }
        let known = tokenOrder.filter(declared.contains)
        guard !known.isEmpty, let limit = tokenOrder.firstIndex(of: wanted) else { return wanted }
        return known.last { tokenOrder.firstIndex(of: $0)! <= limit } ?? known[0]
    }

    // MARK: - Sweep scheduler

    private struct Job: Sendable {
        let scriptID: String
        let scriptIndex: Int
        /// Nil until the script is loaded and declares its platforms.
        let platform: String?
    }

    private struct JobOutcome: Sendable {
        var stream: UnblockStream? = nil
        var platform: String? = nil
        var expandedPlatforms: [String]? = nil
        var failureKind: UnblockFailureKind? = nil
        var errorMessage: String? = nil
        var ran = false
        var scriptBroken = false
    }

    private enum SweepEvent {
        case finished(Job, JobOutcome)
        case catchUpExpired
        case deadline
    }

    private struct SweepError: LocalizedError {
        var errorDescription: String? { "自定义音源竞速超时或全部在失败记忆期内" }
    }

    private func sweep(pending initialPending: [Job], query: UnblockQuery,
                       quality: AudioQuality, purpose: UnblockPurpose) async throws -> UnblockStream? {
        let maxConcurrent = purpose == .playback ? 10 : 6
        let deadline: TimeInterval = purpose == .playback ? 40 : purpose == .prefetch ? 12 : 10
        // Playback jobs get the script call budget (20 s) plus
        // headroom for the song lookup and the address probe;
        // prefetch and quality-menu sweeps keep their shorter
        // purpose budgets and cut calls earlier on purpose.
        let jobTimeout: TimeInterval = purpose == .playback ? 25 : 11

        let (events, continuation) = AsyncStream<SweepEvent>.makeStream()
        var tasks: [Task<Void, Never>] = []
        var pending = initialPending
        var runningScripts = Set<String>()
        var runningCount = 0
        var runningPlaceholders = 0
        var best: (stream: UnblockStream, scriptID: String, platform: String)?
        var lastErrorMessage: String?
        var anyRan = false
        var catchUpArmed = false

        func launchAvailable() {
            // Script loading is serialised inside the store (batch
            // imports taught us parallel init just times out), so
            // placeholder load jobs are capped: they must not occupy
            // every slot waiting on the load queue while scripts
            // that are ready to race starve behind them.
            while runningCount < maxConcurrent,
                  let index = pending.firstIndex(where: {
                      !runningScripts.contains($0.scriptID)
                          && ($0.platform != nil || runningPlaceholders < 2)
                  }) {
                let job = pending.remove(at: index)
                runningScripts.insert(job.scriptID)
                runningCount += 1
                if job.platform == nil { runningPlaceholders += 1 }
                tasks.append(Task {
                    let outcome: JobOutcome
                    do {
                        // Tiered first-response budget: the
                        // top-ranked scripts keep the full call
                        // budget, deeper scripts must answer sooner
                        // or free their slot for the next one.
                        // Nobody is dropped from launching — a
                        // slow deep script is cut earlier, not
                        // skipped (the 《一半一半》 lesson).
                        let tieredTimeout: TimeInterval = purpose == .playback
                            ? (job.scriptIndex < 8 ? jobTimeout
                               : job.scriptIndex < 16 ? 18 : 14)
                            : jobTimeout
                        let timeout = job.platform == nil ? min(deadline, 25) : tieredTimeout
                        outcome = try await UnblockResolver.withTimeout(timeout) {
                            await Self.execute(job, query: query, quality: quality, purpose: purpose)
                        } ?? JobOutcome()
                    } catch {
                        // Outer cancellation (a winner elsewhere, a
                        // track skip) is not this job's failure.
                        if Task.isCancelled {
                            continuation.yield(.finished(job, JobOutcome(platform: job.platform)))
                            return
                        }
                        // Job timed out: free the slot, remember the
                        // failure briefly, keep sweeping the rest.
                        if let platform = job.platform {
                            await Self.recordFailure(scriptID: job.scriptID, platform: platform,
                                                     query: query, quality: quality, kind: .noStream,
                                                     purpose: purpose)
                        }
                        outcome = JobOutcome(platform: job.platform, failureKind: .noStream,
                                             errorMessage: error.localizedDescription, ran: true)
                    }
                    continuation.yield(.finished(job, outcome))
                })
            }
        }
        func armCatchUp(short: Bool = false) {
            guard !catchUpArmed else { return }
            catchUpArmed = true
            let window = short ? min(0.6, quality.unblockCatchUpWindow)
                : quality.unblockCatchUpWindow
            tasks.append(Task {
                try? await Task.sleep(nanoseconds: UInt64(window * 1_000_000_000))
                continuation.yield(.catchUpExpired)
            })
        }
        func finishBest() async -> UnblockStream? {
            guard var winner = best else { return nil }
            if !winner.stream.meetsTarget(quality) { winner.stream.catchUpExhausted = true }
            await UnblockRaceMemory.shared.recordWin(
                query: query, sourceID: .custom, stream: winner.stream,
                scriptID: winner.scriptID, platform: winner.platform)
            return winner.stream
        }

        launchAvailable()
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
            case .deadline:
                if best != nil { return await finishBest() }
                throw SweepError()
            case .catchUpExpired:
                if best != nil { return await finishBest() }
            case .finished(let job, let outcome):
                runningScripts.remove(job.scriptID)
                runningCount -= 1
                if job.platform == nil { runningPlaceholders -= 1 }
                if outcome.ran { anyRan = true }
                if let message = outcome.errorMessage { lastErrorMessage = message }
                if outcome.scriptBroken {
                    // A script that will not even load should not be
                    // retried once per platform inside this sweep.
                    pending.removeAll { $0.scriptID == job.scriptID }
                }
                if let expanded = outcome.expandedPlatforms {
                    let jobs = expanded.map {
                        Job(scriptID: job.scriptID, scriptIndex: job.scriptIndex, platform: $0)
                    }
                    pending.insert(contentsOf: jobs, at: 0)
                }
                if let stream = outcome.stream, let platform = outcome.platform {
                    if stream.meetsTarget(quality) {
                        best = (stream, job.scriptID, platform)
                        return await finishBest()
                    }
                    if best == nil || Self.isBetter(stream, than: best!.stream) {
                        best = (stream, job.scriptID, platform)
                    }
                    armCatchUp(short: stream.unverified
                        && (stream.quality?.meetsUnblockTarget(quality) ?? false))
                }
                if pending.isEmpty, runningCount == 0 {
                    if best != nil { return await finishBest() }
                    // Clean misses everywhere read as 无此歌; any real
                    // error makes the sweep 无流, retried in a minute.
                    if let lastErrorMessage {
                        throw LXScriptRuntime.RuntimeError.script(lastErrorMessage)
                    }
                    if anyRan { return nil }
                    throw SweepError()
                }
                launchAvailable()
            }
        }
        if best != nil { return await finishBest() }
        throw SweepError()
    }

    private static func isBetter(_ lhs: UnblockStream, than rhs: UnblockStream) -> Bool {
        if lhs.unverified != rhs.unverified { return !lhs.unverified }
        let leftRank = lhs.quality?.unblockRank ?? -1
        let rightRank = rhs.quality?.unblockRank ?? -1
        if leftRank != rightRank { return leftRank > rightRank }
        return (lhs.bitrate ?? 0) > (rhs.bitrate ?? 0)
    }

    // MARK: - One job: script × platform

    private static func execute(_ job: Job, query: UnblockQuery,
                                quality: AudioQuality,
                                purpose: UnblockPurpose) async -> JobOutcome {
        let memory = UnblockRaceMemory.shared
        guard let platform = job.platform else {
            // Placeholder: load the script, expand into platform jobs.
            if await memory.failureRemembered(scriptID: job.scriptID, platform: "",
                                              query: query, quality: quality) {
                return JobOutcome()
            }
            do {
                let (_, capabilities) = try await CustomSourceStore.shared.runtime(for: job.scriptID)
                let platforms = orderedPlatforms(for: query.origin, declared: capabilities,
                                                 scriptID: job.scriptID, stats: [:],
                                                 rememberedPlatform: nil)
                return JobOutcome(expandedPlatforms: platforms, ran: true)
            } catch {
                if Task.isCancelled { return JobOutcome() }
                await recordFailure(scriptID: job.scriptID, platform: "",
                                    query: query, quality: quality, kind: .noStream, purpose: purpose)
                return JobOutcome(failureKind: .noStream,
                                  errorMessage: error.localizedDescription,
                                  ran: true, scriptBroken: true)
            }
        }

        if await memory.failureRemembered(scriptID: job.scriptID, platform: platform,
                                          query: query, quality: quality) {
            return JobOutcome(platform: platform)
        }
        let started = Date()
        do {
            let (runtime, capabilities) = try await CustomSourceStore.shared.runtime(for: job.scriptID)
            guard let declared = capabilities[platform]
                    ?? (platform == "qs" ? capabilities["qsvip"] : nil) else {
                // Stored capabilities were stale; not this song's fault.
                return JobOutcome(platform: platform)
            }
            guard let song = try await PlatformSongLookup.shared.song(platform: platform, query: query) else {
                await recordFailure(scriptID: job.scriptID, platform: platform,
                                    query: query, quality: quality, kind: .noSong, purpose: purpose)
                return JobOutcome(platform: platform, failureKind: .noSong, ran: true)
            }
            var info = song.info
            // LX scripts read the declared tiers off musicInfo; an
            // empty types list makes some refuse outright, and a
            // types list the song does not actually have makes others
            // fail instead of falling back. Offer the intersection of
            // the song's own tiers (with sizes) and the script's.
            let songTokens = tokenOrder.filter { song.typeSizes[$0] != nil }
            let usable = songTokens.isEmpty
                ? declared
                : tokenOrder.filter { songTokens.contains($0) && declared.contains($0) }
            let offered = usable.isEmpty ? declared : usable
            info["types"] = offered.map { token -> [String: Any] in
                if let size = song.typeSizes[token] { return ["type": token, "size": size] }
                return ["type": token]
            }
            // uniquingKeysWith, not uniqueKeysWithValues: `offered`
            // can be the script's own declared token list, and a
            // script declaring a token twice must not crash the
            // race while building musicInfo.
            info["_types"] = Dictionary(offered.map { token in
                (token, song.typeSizes[token].map { ["size": $0] } ?? [String: String]())
            }, uniquingKeysWith: { first, _ in first })
            let token = token(for: quality, declared: offered)
            // The runtime's own call timeout governs; an outer cap
            // below it would silently cut slow-but-working scripts.
            let result = try await UnblockResolver.withTimeout(LXScriptRuntime.callTimeout) {
                try await runtime.musicURL(platform: platform, quality: token, musicInfo: info)
            }
            guard let result, !result.url.isEmpty, let url = URL(string: result.url) else {
                throw AudioSourceProviderError.missingStreamURL
            }
            if let marker = result.encryptionMarker {
                // The script returned an encrypted stream (QQ ekey /
                // Qishui spade_a). The custom chain has no decryption
                // layer for script streams — the official Qishui
                // decryptor is tied to its account session — so the
                // marker is passed through into this refusal instead
                // of the address being probed and played as if it
                // were plain audio. The sweep moves on to the next
                // script/platform.
                throw LXScriptRuntime.RuntimeError.script(
                    String(localized: "脚本返回加密流（\(marker)），自定义音源暂无解密层，未当作明文播放"))
            }
            let claimed = AudioQuality(lxType: token)
            let stream = UnblockStream(url: url, quality: claimed)
            switch await StreamProbe.validate(stream, durationMS: query.durationMS) {
            case .accepted(let verified):
                guard !Task.isCancelled else { return JobOutcome(platform: platform) }
                await recordSuccess(scriptID: job.scriptID, platform: platform,
                                    latencyMS: Date().timeIntervalSince(started) * 1000)
                return JobOutcome(stream: verified, platform: platform, ran: true)
            case .rejected:
                // Trial fragment or fake address: refuse and let the
                // sweep move on to the next script/platform.
                await recordFailure(scriptID: job.scriptID, platform: platform,
                                    query: query, quality: quality, kind: .noStream, purpose: purpose)
                return JobOutcome(platform: platform, failureKind: .noStream,
                                  errorMessage: AudioSourceProviderError.rejectedStream.localizedDescription,
                                  ran: true)
            }
        } catch {
            if Task.isCancelled { return JobOutcome(platform: platform) }
            await recordFailure(scriptID: job.scriptID, platform: platform,
                                query: query, quality: quality, kind: .noStream, purpose: purpose)
            return JobOutcome(platform: platform, failureKind: .noStream,
                              errorMessage: error.localizedDescription, ran: true)
        }
    }

    private static func recordSuccess(scriptID: String, platform: String, latencyMS: Double) async {
        let memory = UnblockRaceMemory.shared
        await memory.recordAttempt(key: UnblockRaceMemory.scriptKey(scriptID, platform: platform),
                                   success: true, latencyMS: latencyMS)
        await memory.recordAttempt(key: UnblockRaceMemory.scriptKey(scriptID),
                                   success: true, latencyMS: latencyMS)
    }

    private static func recordFailure(scriptID: String, platform: String, query: UnblockQuery,
                                      quality: AudioQuality, kind: UnblockFailureKind,
                                      purpose: UnblockPurpose) async {
        let memory = UnblockRaceMemory.shared
        // Prefetch runs on a smaller budget; its failures must not
        // poison the formal playback race for the next minute.
        if purpose == .playback {
            await memory.rememberFailure(scriptID: scriptID, platform: platform,
                                         query: query, quality: quality, kind: kind)
        }
        await memory.recordAttempt(key: UnblockRaceMemory.scriptKey(scriptID, platform: platform),
                                   success: false, latencyMS: nil)
        await memory.recordAttempt(key: UnblockRaceMemory.scriptKey(scriptID),
                                   success: false, latencyMS: nil)
    }

    static func interval(_ durationMS: Int) -> String {
        let seconds = max(0, durationMS / 1000)
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

// MARK: - Per-platform song lookup (shared by every script)

/// The LX `musicInfo` base for one platform, plus the tiers the
/// song itself offers there. Searched once per track per platform
/// and shared by all scripts in the sweep — twenty-eight scripts
/// asking for the Kuwo ID must not mean twenty-eight Kuwo searches.
actor PlatformSongLookup {
    static let shared = PlatformSongLookup()

    struct Song: Sendable {
        /// JSON-encoded musicInfo base (types/_types added per script).
        let infoJSON: Data
        /// LX token → file size string, for tiers the song offers.
        let typeSizes: [String: String]

        var info: [String: Any] {
            (try? JSONSerialization.jsonObject(with: infoJSON)) as? [String: Any] ?? [:]
        }
    }

    private struct Entry {
        var expiry: Date
        var song: Song?
        var failed: Bool
    }

    private var cache: [String: Entry] = [:]
    private var inFlight: [String: Task<Song?, Error>] = [:]

    func song(platform: String, query: UnblockQuery) async throws -> Song? {
        let key = "\(platform)|\(query.raceKey)"
        if let entry = cache[key], entry.expiry > Date() {
            if entry.failed { throw AudioSourceProviderError.invalidResponse }
            return entry.song
        }
        if let task = inFlight[key] {
            return try await task.value
        }
        let task = Task { try await Self.search(platform: platform, query: query) }
        inFlight[key] = task
        do {
            let song = try await task.value
            inFlight[key] = nil
            // 无此歌 rests ten minutes; a found song is reused for ten.
            cache[key] = Entry(expiry: Date().addingTimeInterval(10 * 60), song: song, failed: false)
            prune()
            return song
        } catch {
            inFlight[key] = nil
            // Search errors rest sixty seconds, not ten minutes.
            cache[key] = Entry(expiry: Date().addingTimeInterval(60), song: nil, failed: true)
            throw error
        }
    }

    private func prune() {
        guard cache.count > 300 else { return }
        let now = Date()
        cache = cache.filter { $0.value.expiry > now }
    }

    // MARK: Search per platform

    private static func search(platform: String, query: UnblockQuery) async throws -> Song? {
        switch platform {
        case "wy": return try await neteaseSong(query)
        case "tx": return try await qqSong(query)
        case "kg": return try await kugouSong(query)
        case "kw": return try await kuwoSong(query)
        case "mg": return try await miguSong(query)
        case "qs": return try await qishuiSong(query)
        default: return nil
        }
    }

    private static func baseInfo(platform: String, query: UnblockQuery,
                                 name: String? = nil, singer: String? = nil,
                                 albumName: String? = nil, albumID: String = "",
                                 durationMS: Int? = nil, img: String = "") -> [String: Any] {
        [
            "name": name ?? query.title,
            "singer": singer ?? query.artists.joined(separator: "、"),
            "albumName": albumName ?? query.album,
            "albumId": albumID,
            "interval": CustomUnblockSource.interval(durationMS ?? query.durationMS),
            "source": platform,
            "img": img,
            "types": [] as [Any],
            "_types": [:] as [String: Any],
            "typeUrl": [:] as [String: Any],
        ]
    }

    private static func makeSong(info: [String: Any], typeSizes: [String: String] = [:]) -> Song? {
        guard let data = try? JSONSerialization.data(withJSONObject: info) else { return nil }
        return Song(infoJSON: data, typeSizes: typeSizes)
    }

    private static func neteaseSong(_ query: UnblockQuery) async throws -> Song? {
        guard let id = try await NeteaseSongLookup.shared.songID(for: query) else { return nil }
        var info = baseInfo(platform: "wy", query: query)
        info["songmid"] = String(id)
        info["id"] = "wy_\(id)"
        return makeSong(info: info)
    }

    private static func qqSong(_ query: UnblockQuery) async throws -> Song? {
        var mid = query.origin == .qq ? query.qqMid : nil
        var mediaMid = query.origin == .qq ? query.qqMediaMid : nil
        var songID = query.origin == .qq ? query.platformSongID : nil
        var matched: ProviderSong?
        if mid == nil {
            let api = await UnblockSessionPool.shared.qqAPI()
            matched = try await UnblockMatchCache.shared.song(.qq, query) {
                try await api.searchSongs(keyword: query.keyword, limit: 10)
            }
            mid = matched?.qqMid
            mediaMid = matched?.qqMediaMid
            songID = matched?.id
        }
        guard let mid else { return nil }
        var info = baseInfo(platform: "tx", query: query,
                            name: matched?.name, singer: matched?.artists,
                            albumName: matched?.album, albumID: matched?.qqAlbumMID ?? "",
                            durationMS: matched.map { Int($0.duration * 1000) },
                            img: matched?.coverURL?.absoluteString ?? "")
        info["songmid"] = mid
        info["strMediaMid"] = mediaMid ?? mid
        info["songId"] = songID ?? 0
        info["albumMid"] = matched?.qqAlbumMID ?? ""
        info["id"] = "tx_\(mid)"
        return makeSong(info: info)
    }

    private static func kugouSong(_ query: UnblockQuery) async throws -> Song? {
        var hash = query.origin == .kugou ? query.kugouHash : nil
        var albumAudioID = query.origin == .kugou ? query.kugouAlbumAudioID : nil
        var matched: ProviderSong?
        if hash == nil {
            let api = await UnblockSessionPool.shared.kugouAPI()
            matched = try await UnblockMatchCache.shared.song(.kugou, query) {
                try await api.searchSongs(keyword: query.keyword, limit: 10)
            }
            hash = matched?.kugouHash
            albumAudioID = matched?.kugouAlbumAudioId
        }
        guard let hash else { return nil }
        var info = baseInfo(platform: "kg", query: query,
                            name: matched?.name, singer: matched?.artists,
                            albumName: matched?.album, albumID: matched?.kugouAlbumId ?? "",
                            durationMS: matched.map { Int($0.duration * 1000) },
                            img: matched?.coverURL?.absoluteString ?? "")
        info["hash"] = hash.uppercased()
        info["songmid"] = albumAudioID ?? hash.uppercased()
        info["albumAudioId"] = albumAudioID ?? ""
        info["id"] = "kg_\(albumAudioID ?? hash.uppercased())"
        let typeSizes = Dictionary(uniqueKeysWithValues:
            (matched?.kugouQualityHashes ?? [:]).keys
                .filter(CustomUnblockSource.tokenOrder.contains)
                .map { ($0, "") })
        return makeSong(info: info, typeSizes: typeSizes)
    }

    // MARK: Qishui (qs)

    private static func qishuiSong(_ query: UnblockQuery) async throws -> Song? {
        // The track's own Qishui ID is exact and needs no account:
        // a qs script can work even when Qishui itself is signed out.
        if let trackID = query.qishuiTrackID, !trackID.isEmpty {
            var info = baseInfo(platform: "qs", query: query)
            info["songmid"] = trackID
            info["trackId"] = trackID
            info["id"] = "qs_\(trackID)"
            return makeSong(info: info)
        }
        // Cross-platform matching reuses the signed-in Qishui search
        // and the shared match cache; without an account there is no
        // honest way to learn the track ID, so report no song.
        let matched: ProviderSong? = try await Task { @MainActor in
            guard let api = UnblockSessionPool.shared.qishuiAPI() else { return nil }
            return try await UnblockMatchCache.shared.song(.qishui, query) {
                try await api.search(keyword: query.keyword, type: .songs, limit: 10, offset: 0).songs
            }
        }.value
        guard let matched, let trackID = matched.qishui?.trackID, !trackID.isEmpty else { return nil }
        var info = baseInfo(platform: "qs", query: query,
                            name: matched.name, singer: matched.artists,
                            albumName: matched.album, albumID: matched.qishui?.albumID ?? "",
                            durationMS: Int(matched.duration * 1000),
                            img: matched.coverURL?.absoluteString ?? "")
        info["songmid"] = trackID
        info["trackId"] = trackID
        info["id"] = "qs_\(trackID)"
        return makeSong(info: info)
    }

    // MARK: Kuwo (kw)

    private static func kuwoSong(_ query: UnblockQuery) async throws -> Song? {
        var components = URLComponents(string: "https://search.kuwo.cn/r.s")
        components?.queryItems = [
            URLQueryItem(name: "client", value: "kt"),
            URLQueryItem(name: "all", value: query.keyword),
            URLQueryItem(name: "pn", value: "0"),
            URLQueryItem(name: "rn", value: "10"),
            URLQueryItem(name: "uid", value: "794762570"),
            URLQueryItem(name: "ver", value: "kwplayer_ar_9.2.2.1"),
            URLQueryItem(name: "vipver", value: "1"),
            URLQueryItem(name: "show_copyright_off", value: "1"),
            URLQueryItem(name: "newver", value: "1"),
            URLQueryItem(name: "ft", value: "music"),
            URLQueryItem(name: "cluster", value: "0"),
            URLQueryItem(name: "strategy", value: "2012"),
            URLQueryItem(name: "encoding", value: "utf8"),
            URLQueryItem(name: "rformat", value: "json"),
            URLQueryItem(name: "vermerge", value: "1"),
            URLQueryItem(name: "mobi", value: "1"),
            URLQueryItem(name: "issubtitle", value: "1"),
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw AudioSourceProviderError.invalidResponse
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = root["abslist"] as? [[String: Any]] else {
            throw AudioSourceProviderError.invalidResponse
        }
        struct Hit {
            var songmid: String
            var name: String
            var singer: String
            var album: String
            var albumID: String
            var durationMS: Int
            var img: String
            var typeSizes: [String: String]
        }
        let hits: [Hit] = list.compactMap { item in
            guard let rid = stringValue(item["MUSICRID"]) else { return nil }
            let songmid = rid.hasPrefix("MUSIC_") ? String(rid.dropFirst(6)) : rid
            guard !songmid.isEmpty else { return nil }
            let duration = intValue(item["DURATION"]) ?? 0
            var img = stringValue(item["web_albumpic_short"]) ?? ""
            if !img.isEmpty, !img.hasPrefix("http") {
                img = "https://img1.kuwo.cn/star/albumcover/\(img)"
            }
            return Hit(songmid: songmid,
                       name: decodeEntities(stringValue(item["SONGNAME"]) ?? ""),
                       singer: decodeEntities(stringValue(item["ARTIST"]) ?? ""),
                       album: decodeEntities(stringValue(item["ALBUM"]) ?? ""),
                       albumID: stringValue(item["ALBUMID"]) ?? "",
                       durationMS: duration * 1000,
                       img: img,
                       typeSizes: kuwoTypeSizes(stringValue(item["N_MINFO"]) ?? ""))
        }
        guard let hit = AudioSourceTrackMatcher.best(query, in: hits.map {
            UnblockCandidate(title: $0.name, artist: $0.singer, album: $0.album,
                             durationMS: $0.durationMS, payload: $0)
        }) else { return nil }
        var info = baseInfo(platform: "kw", query: query, name: hit.name, singer: hit.singer,
                            albumName: hit.album, albumID: hit.albumID,
                            durationMS: hit.durationMS, img: hit.img)
        info["songmid"] = hit.songmid
        info["id"] = "kw_\(hit.songmid)"
        return makeSong(info: info, typeSizes: hit.typeSizes)
    }

    /// Kuwo's N_MINFO tier list, e.g.
    /// `level:pp,bitrate:128,format:mp3,size:3.5Mb;level:zp,bitrate:2000,format:flac,size:25Mb`.
    private static func kuwoTypeSizes(_ minfo: String) -> [String: String] {
        var sizes: [String: String] = [:]
        for part in minfo.split(separator: ";") {
            var bitrate: Int?
            var size = ""
            for field in part.split(separator: ",") {
                let pair = field.split(separator: ":", maxSplits: 1)
                guard pair.count == 2 else { continue }
                if pair[0] == "bitrate" { bitrate = Int(pair[1]) }
                if pair[0] == "size" { size = String(pair[1]) }
            }
            guard let bitrate else { continue }
            let token: String
            switch bitrate {
            case ...128: token = "128k"
            case ...320: token = "320k"
            case ..<4000: token = "flac"
            default: token = "flac24bit"
            }
            if sizes[token] == nil { sizes[token] = size }
        }
        return sizes
    }

    // MARK: Migu (mg)

    private static func miguSong(_ query: UnblockQuery) async throws -> Song? {
        var components = URLComponents(string: "https://app.c.nf.migu.cn/MIGUM2.0/v1.0/content/search_all.do")
        components?.queryItems = [
            URLQueryItem(name: "isCopyright", value: "1"),
            URLQueryItem(name: "isCorrect", value: "1"),
            URLQueryItem(name: "ua", value: "Android_migu"),
            URLQueryItem(name: "version", value: "5.0.1"),
            URLQueryItem(name: "text", value: query.keyword),
            URLQueryItem(name: "pageNo", value: "1"),
            URLQueryItem(name: "pageSize", value: "10"),
            URLQueryItem(name: "searchSwitch",
                         value: #"{"song":1,"album":0,"singer":0,"tagSong":0,"mvSong":0,"songlist":0,"bestShow":1}"#),
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.setValue("Mozilla/5.0 (Linux; Android 10) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.migu.cn/", forHTTPHeaderField: "Referer")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw AudioSourceProviderError.invalidResponse
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let resultData = root["songResultData"] as? [String: Any],
              let list = resultData["result"] as? [[String: Any]] else {
            throw AudioSourceProviderError.invalidResponse
        }
        struct Hit {
            var songmid: String
            var copyrightID: String
            var contentID: String
            var name: String
            var singer: String
            var album: String
            var albumID: String
            var durationMS: Int
            var img: String
            var typeSizes: [String: String]
            var lrcURL: String
        }
        let hits: [Hit] = list.compactMap { item in
            guard let copyrightID = stringValue(item["copyrightId"]), !copyrightID.isEmpty else { return nil }
            let songID = stringValue(item["songId"]) ?? stringValue(item["id"]) ?? ""
            let singers = (item["singers"] as? [[String: Any]] ?? [])
                .compactMap { stringValue($0["name"]) }
            let albums = item["albums"] as? [[String: Any]] ?? []
            let images = item["imgItems"] as? [[String: Any]] ?? []
            var img = images.compactMap { stringValue($0["img"]) }.first ?? ""
            if img.hasPrefix("//") { img = "https:" + img }
            return Hit(songmid: songID.isEmpty ? copyrightID : songID,
                       copyrightID: copyrightID,
                       contentID: stringValue(item["contentId"]) ?? "",
                       name: stringValue(item["name"]) ?? stringValue(item["songName"]) ?? "",
                       singer: singers.joined(separator: "、"),
                       album: albums.compactMap { stringValue($0["name"]) }.first ?? "",
                       albumID: albums.compactMap { stringValue($0["id"]) }.first ?? "",
                       durationMS: miguDurationMS(item),
                       img: img,
                       typeSizes: miguTypeSizes(item),
                       lrcURL: stringValue(item["lrcUrl"]) ?? "")
        }
        // Migu search usually carries no duration; the matcher then
        // demands exact title/artist and no album conflict instead.
        guard let hit = AudioSourceTrackMatcher.bestAllowingUnknownDuration(query, in: hits.map {
            UnblockCandidate(title: $0.name, artist: $0.singer, album: $0.album,
                             durationMS: $0.durationMS, payload: $0)
        }) else { return nil }
        var info = baseInfo(platform: "mg", query: query, name: hit.name, singer: hit.singer,
                            albumName: hit.album, albumID: hit.albumID,
                            durationMS: hit.durationMS > 0 ? hit.durationMS : nil, img: hit.img)
        info["songmid"] = hit.songmid
        info["copyrightId"] = hit.copyrightID
        info["contentId"] = hit.contentID
        info["id"] = "mg_\(hit.songmid)"
        if !hit.lrcURL.isEmpty { info["lrcUrl"] = hit.lrcURL }
        return makeSong(info: info, typeSizes: hit.typeSizes)
    }

    private static func miguDurationMS(_ item: [String: Any]) -> Int {
        if let seconds = intValue(item["duration"]), seconds > 0 {
            return seconds > 10_000 ? seconds : seconds * 1000
        }
        if let text = stringValue(item["length"]) {
            let parts = text.split(separator: ":").compactMap { Int($0) }
            if parts.count == 2 { return (parts[0] * 60 + parts[1]) * 1000 }
            if parts.count == 3 { return (parts[0] * 3600 + parts[1] * 60 + parts[2]) * 1000 }
        }
        return 0
    }

    /// Migu rate formats: PQ 128k, HQ 320k, SQ FLAC, ZQ hi-res FLAC.
    private static func miguTypeSizes(_ item: [String: Any]) -> [String: String] {
        let formats = (item["newRateFormats"] as? [[String: Any]])
            ?? (item["rateFormats"] as? [[String: Any]]) ?? []
        var sizes: [String: String] = [:]
        for format in formats {
            guard let type = stringValue(format["formatType"])?.uppercased() else { continue }
            let token: String
            switch type {
            case "LQ", "PQ": token = "128k"
            case "HQ": token = "320k"
            case "SQ": token = "flac"
            case "ZQ": token = "flac24bit"
            default: continue
            }
            let size = stringValue(format["size"]) ?? stringValue(format["androidSize"]) ?? ""
            if sizes[token] == nil { sizes[token] = size }
        }
        return sizes
    }

    // MARK: JSON helpers

    private static func stringValue(_ value: Any?) -> String? {
        switch value {
        case let text as String: return text.isEmpty ? nil : text
        case let number as NSNumber: return number.stringValue
        default: return nil
        }
    }

    private static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber: return number.intValue
        case let text as String: return Int(text) ?? Double(text).map(Int.init)
        default: return nil
        }
    }

    private static func decodeEntities(_ text: String) -> String {
        var result = text
        for (entity, replacement) in [("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"),
                                      ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"),
                                      ("&apos;", "'")] {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        return result.trimmingCharacters(in: .whitespaces)
    }
}
