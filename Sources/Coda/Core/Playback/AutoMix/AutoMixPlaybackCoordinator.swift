// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
// Heartbeat changes: MeloX's version called PlayerStore, AudioPlaybackEngine,
// NeteaseAPI and DownloadStore directly, and drove its own dual-deck
// executor. None of those exist in Heartbeat, so this coordinator is
// delegate-driven instead: the player (PlayerServiceIOS) supplies local
// file URLs, the incoming track's playback URL and the current position
// through AutoMixCoordinatorDelegate. The coordinator itself only decides
// when to analyze (smart mode: immediately; fixed mode: once the remaining
// time is inside preloadLeadTime), runs the analysis, calls
// AutoMixTransitionPlanner.makePlan, and hands the plan to the player
// through onTransitionPlanned — once per pair. The player executes the
// plan through its existing crossfade machinery (see smartCrossfadeTick);
// it does NOT use MeloX's deck controller, because that controller owns a
// second pair of decks that would fight the crossfade machinery's decks.
// MeloX's Song/PlaybackSource pair is replaced by plain track IDs and
// durations (AutoMixTrackRef); the analyzer only ever sees local file
// URLs, so network tracks must already be local or be downloaded on
// demand by the delegate (AudioCache, or a staged whole-song download
// when "分析网络歌曲" is on) — the coordinator never downloads anything
// itself. No user-visible strings in this file.

#if os(iOS) || CODA_STREAMING_TESTS
import Foundation

/// One side of a hand-over, by catalog ID and duration only. The
/// coordinator never needs the full Track — the delegate resolves
/// everything else from the ID.
nonisolated struct AutoMixTrackRef: Equatable, Sendable {
    let id: Int
    let duration: TimeInterval
}

/// A local audio file the delegate hands the coordinator for analysis.
/// `isDownloaded` is true when the file came from the local cache
/// (AudioCache); a file the delegate fetched on demand for analysis still
/// counts as streaming, which is what `analyzesStreamingTracks` gates on.
nonisolated struct AutoMixLocalAudio: Sendable {
    let fileURL: URL
    let isDownloaded: Bool
}

/// One prepared hand-over: the incoming track, the URL the standby deck
/// loads, and whether the incoming track was already local. The player
/// advances its queue to `incomingTrack` when the transition completes.
nonisolated struct PreparedAutoMixContext: Sendable {
    let outgoingTrackID: Int
    let incomingTrack: AutoMixTrackRef
    let playbackURL: URL
    let incomingIsDownloaded: Bool
}

@MainActor
protocol AutoMixCoordinatorDelegate: AnyObject {
    /// Local file URL for analysis, or nil when the track has no local
    /// file. The delegate may download a streaming track to a local file
    /// first (e.g. via the audio cache); when it does, `isDownloaded`
    /// stays false unless the file came from the local cache. Returning
    /// nil only skips analysis — the planner still falls back.
    func autoMixLocalAudio(
        forTrackID trackID: Int
    ) async -> AutoMixLocalAudio?

    /// Playable URL the standby deck loads for the incoming track
    /// (the delegate's resolveCrossfadeAsset ladder: cached file first,
    /// then the official/custom URL). Nil means no transition this time.
    func autoMixPlaybackURL(
        forTrackID trackID: Int
    ) async -> URL?

    /// Current playback position of the outgoing track, in seconds.
    /// Nil when unknown — the coordinator then waits instead of guessing.
    func autoMixCurrentPlaybackTime() -> TimeInterval?
}

@MainActor
final class AutoMixPlaybackCoordinator {
    /// Fired once per pair when the plan is ready AND the deck-preparation
    /// lead time is reached. The player arms its spare deck from the plan
    /// (see PlayerServiceIOS.smartCrossfadeTick); the coordinator never
    /// touches a deck itself. One-shot: after firing, `preparedContext`
    /// is set and nothing re-fires until the pair changes or `cancel()`
    /// runs.
    var onTransitionPlanned:
        ((PreparedAutoMixContext, AutoMixTransitionPlan) -> Void)?

    private struct Attempt: Equatable {
        let outgoingTrackID: Int
        let incomingTrackID: Int
    }

    private struct PlannedTransition {
        let attempt: Attempt
        let context: PreparedAutoMixContext
        let plan: AutoMixTransitionPlan
        let outgoingDuration: TimeInterval
    }

    /// Thrown inside the planning task when the incoming track has
    /// nothing to load; the catch below keeps the attempt, as a failed
    /// pair is attempted once — the 20 ms tick would otherwise re-resolve
    /// the URL every tick until the song ends.
    private enum PlanningError: Error {
        case incomingPlaybackURLMissing
    }

    private let analyzer: AutoMixAudioAnalyzer
    weak var delegate: AutoMixCoordinatorDelegate?

    private var planningTask: Task<Void, Never>?
    private var preparationGeneration = 0
    private var attempt: Attempt?
    /// The pair that already spent its one planning retry (see the catch
    /// in prepareIfNeeded). Cleared when the pair changes.
    private var planningRetryUsedFor: Attempt?
    private var plannedTransition: PlannedTransition?
    private var preparedContext: PreparedAutoMixContext?
    private var latestRemainingTime =
        TimeInterval.infinity
    private var latestPreloadLeadTime: TimeInterval = 0

    init(
        analyzer: AutoMixAudioAnalyzer = AutoMixAudioAnalyzer(),
        delegate: AutoMixCoordinatorDelegate? = nil
    ) {
        self.analyzer = analyzer
        self.delegate = delegate
    }

    /// Called from the player's 20 ms tick. Decides whether this pair is
    /// worth planning yet (smart mode plans immediately; fixed mode waits
    /// until the remaining time is inside `preloadLeadTime`), kicks the
    /// planning task off once, and — while a plan is ready but the lead
    /// time is not reached yet — re-checks every tick whether to deliver
    /// it. A pair is attempted once: a failed plan is not retried until
    /// the pair changes, and a delivered plan is never re-delivered.
    func prepareIfNeeded(
        isEnabled: Bool,
        isPlaying: Bool,
        repeatsCurrentSong: Bool,
        outgoingTrackID: Int?,
        outgoingDuration: TimeInterval,
        incomingTrackID: Int?,
        incomingDuration: TimeInterval,
        configuration: AutoMixConfiguration
    ) {
        guard isEnabled,
              isPlaying,
              !repeatsCurrentSong,
              let outgoingTrackID,
              let incomingTrackID else {
            return
        }

        let nextAttempt = Attempt(
            outgoingTrackID: outgoingTrackID,
            incomingTrackID: incomingTrackID
        )

        let outgoingDuration = max(
            outgoingDuration,
            0
        )
        let remaining: TimeInterval
        if let position =
            delegate?.autoMixCurrentPlaybackTime() {
            remaining = max(
                outgoingDuration - position,
                0
            )
        } else {
            remaining = .infinity
        }

        if let attempt,
           attempt != nextAttempt {
            cancel()
        }
        latestRemainingTime = remaining
        latestPreloadLeadTime =
            configuration.preloadLeadTime

        if plannedTransition?.attempt
            == nextAttempt {
            deliverPlanIfReady()
            return
        }

        // Already delivered for this pair: the player owns it now.
        if preparedContext != nil {
            return
        }

        guard planningTask == nil,
              attempt != nextAttempt else {
            return
        }

        if configuration.mode != .smart,
           remaining > configuration.preloadLeadTime {
            return
        }

        attempt = nextAttempt
        preparationGeneration += 1
        let generation = preparationGeneration
        planningTask = Task {
            @MainActor [weak self] in
            guard let self else { return }
            defer {
                if generation == self.preparationGeneration {
                    self.planningTask = nil
                }
            }

            do {
                guard let playbackURL = await self.delegate?
                    .autoMixPlaybackURL(
                        forTrackID: incomingTrackID
                    ) else {
                    throw PlanningError
                        .incomingPlaybackURLMissing
                }
                try Task.checkCancellation()

                let analysis = await self.analysis(
                    configuration: configuration,
                    outgoingTrackID: outgoingTrackID,
                    outgoingDuration: outgoingDuration,
                    incomingTrackID: incomingTrackID,
                    incomingDuration: incomingDuration
                )
                try Task.checkCancellation()

                guard generation == self.preparationGeneration else {
                    return
                }
                guard let plan =
                        AutoMixTransitionPlanner.makePlan(
                            configuration: configuration,
                            outgoingDuration: outgoingDuration,
                            incomingDuration:
                                max(incomingDuration, 0),
                            analysis: analysis.pair
                        ) else {
                    return
                }

                let context = PreparedAutoMixContext(
                    outgoingTrackID: outgoingTrackID,
                    incomingTrack: AutoMixTrackRef(
                        id: incomingTrackID,
                        duration: incomingDuration
                    ),
                    playbackURL: playbackURL,
                    incomingIsDownloaded:
                        analysis.incomingIsDownloaded
                )
                self.plannedTransition =
                    PlannedTransition(
                        attempt: nextAttempt,
                        context: context,
                        plan: plan,
                        outgoingDuration:
                            outgoingDuration
                    )
                self.deliverPlanIfReady()
            } catch is CancellationError {
                return
            } catch {
                // A failed pair is attempted once more, not once: clearing
                // the attempt lets the next 20 ms tick re-plan (MeloX
                // clears the attempt when preparation fails), but only
                // once per pair — a persistently failing pair must not
                // re-resolve the URL and re-run the analysis every tick
                // until the song ends.
                if generation == self.preparationGeneration,
                   planningRetryUsedFor != nextAttempt {
                    planningRetryUsedFor = nextAttempt
                    attempt = nil
                }
                return
            }
        }
    }

    /// Hand a ready plan to the player once the deck-preparation lead
    /// time is reached (the spare deck must be loaded early enough to
    /// buffer, but not sit loaded for long). One-shot: after firing,
    /// `preparedContext` is set and nothing re-fires for this pair.
    private func deliverPlanIfReady() {
        guard let plannedTransition,
              plannedTransition.attempt
                == attempt else {
            return
        }
        let transitionLeadTime = max(
            plannedTransition
                .outgoingDuration
                - plannedTransition
                    .plan
                    .outgoingStartTime
                + 12,
            latestPreloadLeadTime
        )
        guard latestRemainingTime
                <= transitionLeadTime else {
            return
        }

        self.plannedTransition = nil
        preparedContext =
            plannedTransition.context
        onTransitionPlanned?(
            plannedTransition.context,
            plannedTransition.plan
        )
    }

    /// Drop any planned/delivered transition. The player calls this when
    /// the pair changes, the transition completes or is cancelled, the
    /// user pauses or seeks, or AutoMix is turned off. The next pair
    /// starts from scratch; the analyzer's cache makes re-analysis cheap.
    func cancel() {
        preparationGeneration += 1
        planningTask?.cancel()
        planningTask = nil
        attempt = nil
        planningRetryUsedFor = nil
        plannedTransition = nil
        preparedContext = nil
        latestRemainingTime = .infinity
        latestPreloadLeadTime = 0
    }

    /// Analyze both sides, concurrently, from local files only. Returns
    /// nil analysis (the planner then falls back) when the mode is fixed,
    /// when either side has no local file, when streaming tracks are not
    /// to be analyzed and either side is not downloaded, or when the
    /// analyzer throws (e.g. the model is missing).
    private func analysis(
        configuration: AutoMixConfiguration,
        outgoingTrackID: Int,
        outgoingDuration: TimeInterval,
        incomingTrackID: Int,
        incomingDuration: TimeInterval
    ) async -> (
        pair: AutoMixPairAnalysis?,
        incomingIsDownloaded: Bool
    ) {
        guard configuration.mode == .smart,
              let delegate else {
            return (nil, false)
        }
        async let outgoingLocal = delegate.autoMixLocalAudio(
            forTrackID: outgoingTrackID
        )
        async let incomingLocal = delegate.autoMixLocalAudio(
            forTrackID: incomingTrackID
        )
        let outgoing = await outgoingLocal
        let incoming = await incomingLocal
        let incomingIsDownloaded =
            incoming?.isDownloaded ?? false
        guard let outgoing,
              let incoming else {
            return (nil, incomingIsDownloaded)
        }
        guard configuration.analyzesStreamingTracks
                || (
                    outgoing.isDownloaded
                        && incoming.isDownloaded
                ) else {
            return (nil, incomingIsDownloaded)
        }
        let pair = try? await analyzer.analyzePair(
            outgoing: outgoing.fileURL,
            incoming: incoming.fileURL,
            outgoingDuration: outgoingDuration,
            incomingDuration: incomingDuration
        )
        return (pair, incomingIsDownloaded)
    }
}
#endif
