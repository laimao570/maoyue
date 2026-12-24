import Foundation
import os.log

/// Finds a full-length stream for a track its own platform will not play:
/// the user's imported sources first, then the other platforms
/// (signed-in ones first), with
/// Qishui last. Lookups run in parallel, but the earliest source in that
/// order that succeeds always wins, so the result does not depend on timing.
enum UnblockResolver {
    enum Purpose {
        case playback
        /// Prefetch skips Qishui, which downloads the whole file up front.
        case prefetch
    }

    struct Resolution {
        let source: ResolvedAudioSource?
        /// Sources that were tried and failed, plus the one returned.
        let attemptedSources: Set<AudioSourceID>
        /// The first third-party failure reason, if any source failed with one.
        let failureReason: Error?
    }

    static let sourceTimeout: TimeInterval = 12
    static let totalTimeout: TimeInterval = 20
    /// Qishui runs after the others and needs time to fetch and decrypt.
    static let qishuiTimeout: TimeInterval = 20

    private static let log = Logger(subsystem: "com.5suodiaowei.heartbeat", category: "audio-source")
    private static let parallelSources: [any UnblockSource] = [
        CustomUnblockSource(), NeteaseUnblockSource(), QQUnblockSource(), KugouUnblockSource(),
    ]
    private static let lastSource: any UnblockSource = QishuiUnblockSource()

    static func resolve(
        _ track: Track,
        quality: AudioQuality,
        excluding excluded: Set<AudioSourceID> = [],
        purpose: Purpose = .playback
    ) async -> Resolution {
        let query = UnblockQuery(track: track)
        let origin = AudioSourceID(platform: query.origin)
        // The official-source switch: off means no platform API is tried
        // at all — only the user's imported custom sources.
        let allowOfficial = SettingsManager.officialSourceEnabled
        var usable: [any UnblockSource] = []
        for source in parallelSources where (source.id.isImported || allowOfficial)
            && source.id != origin && !excluded.contains(source.id) {
            // An unavailable source (e.g. no custom script imported yet)
            // must not be tried: its clean miss would be remembered for
            // ten minutes and block the source the user then imports.
            if await source.isAvailable() { usable.append(source) }
        }
        let ordered = await order(usable)

        var attempted = Set<AudioSourceID>()
        var failureReason: Error?
        if !ordered.isEmpty {
            let (winner, failed, raceError) = await race(ordered, query: query, quality: quality)
            attempted.formUnion(failed)
            failureReason = raceError
            if let winner {
                attempted.insert(winner.id)
                return Resolution(source: winner, attemptedSources: attempted, failureReason: nil)
            }
        }

        guard purpose == .playback, allowOfficial, lastSource.id != origin, !excluded.contains(lastSource.id),
              !Task.isCancelled, await lastSource.isAvailable()
        else {
            return Resolution(source: nil, attemptedSources: attempted,
                              failureReason: failureReason ?? Self.noSourceError(attempted: attempted, allowOfficial: allowOfficial))
        }
        attempted.insert(lastSource.id)
        let (stream, lastError) = await attempt(lastSource, query: query, quality: quality, timeout: qishuiTimeout)
        if failureReason == nil { failureReason = lastError }
        return Resolution(source: stream.map { ResolvedAudioSource(id: lastSource.id, url: $0.url, quality: $0.quality, bitrate: $0.bitrate, title: $0.title) },
                          attemptedSources: attempted,
                          failureReason: stream == nil && failureReason == nil
                              ? Self.noSourceError(attempted: attempted, allowOfficial: allowOfficial)
                              : failureReason)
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
        guard let source = (parallelSources + [lastSource]).first(where: { $0.id == id }) else { return [] }
        let options = (try? await source.qualityOptions(UnblockQuery(track: track))) ?? []
        return AudioQualityOption.unified(options)
    }

    /// Custom vs cross-platform order follows the user's source
    /// chain setting; within cross-platform, signed-in accounts
    /// still go before anonymous ones.
    private static func order(_ sources: [any UnblockSource]) async -> [any UnblockSource] {
        var signedIn: [any UnblockSource] = []
        var anonymous: [any UnblockSource] = []
        for source in sources {
            if source.id.isImported { continue }
            if await source.isSignedIn() { signedIn.append(source) } else { anonymous.append(source) }
        }
        let custom = sources.filter { $0.id.isImported }
        let cross = signedIn + anonymous
        return SettingsManager.currentSourceChainOrder.customBeforeCross
            ? custom + cross
            : cross + custom
    }

    private enum State { case pending, failed, found(UnblockStream) }
    private enum Event { case finished(Int, UnblockStream?, Error?), deadline }

    private static func race(
        _ sources: [any UnblockSource],
        query: UnblockQuery,
        quality: AudioQuality
    ) async -> (ResolvedAudioSource?, Set<AudioSourceID>, Error?) {
        await withTaskGroup(of: Event.self) { group in
            for (index, source) in sources.enumerated() {
                group.addTask {
                    let (stream, error) = await attempt(source, query: query, quality: quality, timeout: sourceTimeout)
                    return .finished(index, stream, error)
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(totalTimeout * 1_000_000_000))
                return .deadline
            }
            defer { group.cancelAll() }

            var states = Array(repeating: State.pending, count: sources.count)
            var failed = Set<AudioSourceID>()
            var errors = [Int: Error]()
            for await event in group {
                guard case .finished(let index, let stream, let error) = event else {
                    // Deadline: keep the best stream already found instead
                    // of discarding it because a slower source is pending.
                    for (position, state) in states.enumerated() {
                        if case .found(let stream) = state {
                            return (ResolvedAudioSource(id: sources[position].id, url: stream.url,
                                                        quality: stream.quality, bitrate: stream.bitrate,
                                                        title: stream.title), failed, nil)
                        }
                    }
                    break
                }
                if let stream { states[index] = .found(stream) } else {
                    states[index] = .failed
                    failed.insert(sources[index].id)
                    if let error { errors[index] = error }
                }
                // The first source in order decides once everything before it failed.
                for (position, state) in states.enumerated() {
                    if case .found(let stream) = state {
                        return (ResolvedAudioSource(id: sources[position].id, url: stream.url,
                                                    quality: stream.quality, bitrate: stream.bitrate,
                                                    title: stream.title), failed, nil)
                    }
                    if case .pending = state { break }
                }
                if !states.contains(where: { if case .pending = $0 { return true }; return false }) { break }
            }
            let firstError = errors.sorted(by: { $0.key < $1.key }).first?.value
            return (nil, failed, firstError)
        }
    }

    /// One source's answer; failures are logged and read as "no stream".
    private static func attempt(
        _ source: any UnblockSource,
        query: UnblockQuery,
        quality: AudioQuality,
        timeout: TimeInterval
    ) async -> (stream: UnblockStream?, error: Error?) {
        if await UnblockFailureMemory.shared.remembersMiss(source.id, query) { return (nil, nil) }
        do {
            let stream = try await withTimeout(timeout) { try await source.resolve(query, quality: quality) }
            if stream == nil, !Task.isCancelled {
                await UnblockFailureMemory.shared.rememberMiss(source.id, query)
            }
            return (stream, nil)
        } catch {
            if Task.isCancelled { return (nil, nil) }
            log.error("source=\(source.id.rawValue, privacy: .public) operation=resolve error=\(error.localizedDescription, privacy: .public)")
            // A provider error is a definitive miss (no copy / broken reply):
            // remember it like a clean miss, and carry it as the failure reason.
            // Anything else (network, timeout) means "try again later".
            if error is AudioSourceProviderError {
                await UnblockFailureMemory.shared.rememberMiss(source.id, query)
                return (nil, error)
            }
            return (nil, nil)
        }
    }

    private struct TimeoutError: LocalizedError {
        var errorDescription: String? { "Audio-source lookup timed out" }
    }

    private static func withTimeout<T>(
        _ seconds: TimeInterval,
        _ operation: @escaping @Sendable () async throws -> T?
    ) async throws -> T? {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw TimeoutError()
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { return nil }
            return result
        }
    }
}

/// Remembers, for a while, that a source has no copy of a song, so skipping
/// back and forth does not search every platform again.
actor UnblockFailureMemory {
    static let shared = UnblockFailureMemory()
    static let lifetime: TimeInterval = 10 * 60

    private struct Key: Hashable {
        let source: AudioSourceID
        let query: UnblockQuery
    }

    private var misses: [Key: Date] = [:]

    func remembersMiss(_ source: AudioSourceID, _ query: UnblockQuery) -> Bool {
        let key = Key(source: source, query: query)
        guard let expiry = misses[key] else { return false }
        if expiry > Date() { return true }
        misses[key] = nil
        return false
    }

    func rememberMiss(_ source: AudioSourceID, _ query: UnblockQuery) {
        let now = Date()
        if misses.count > 500 { misses = misses.filter { $0.value > now } }
        misses[Key(source: source, query: query)] = now.addingTimeInterval(Self.lifetime)
    }

    func removeAll() {
        misses.removeAll()
    }
}
