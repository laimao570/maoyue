// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
// Heartbeat changes: MeloX's version ran its own envelope task every
// 20 ms; Heartbeat's player already has a 20 ms crossfadeTick, so there
// is no second clock here — the player drives one envelope step per tick
// through tick(wantsPlayback:). Everything else is MeloX's math verbatim:
// progress from the two decks' actual media times (pause/buffering does
// not advance it), gains from AutoMixFadeEnvelope (equalPower smoothsteps
// first, then cos/sin — NOT AutoMixFadeCurve.outgoingGain/incomingGain),
// tempo ramps from AutoMixTempoEnvelope, bass swap from
// AutoMixEqualizerEnvelope, and progress published only in steps of at
// least max(0.004, 0.08 / duration). Decks load from a plain URL (Heartbeat's
// AudioPlaybackDeck.load) instead of MeloX's PlaybackSource, and the decks
// are built with AudioPlaybackDeck() — Heartbeat's deck reads its
// equalizer configuration from SettingsManager instead of taking one in
// its initializer. The error string uses String(localized:) like the rest
// of Heartbeat instead of MeloX's L10n. No user-visible strings otherwise.
//
// NOTE — NOT wired into PlayerServiceIOS: this is MeloX's executor, kept
// as a faithful port for a future migration, but the player does not use
// it. It owns its own pair of decks, and the outgoing song plays on the
// player's `engine` deck, not on this controller's active deck — so a
// smart transition driven by this controller would never start. Instead
// the player executes smart plans through its existing crossfade
// machinery (PlayerServiceIOS.smartCrossfadeTick), which already does the
// preload, the envelope ramp and the swap, integrated with the cache
// leases, EQ refresh, scrobble settlement and manual-skip paths. The
// coordinator (AutoMixPlaybackCoordinator) plans and hands the plan to
// the player; this controller stays unused until the deck ownership is
// migrated. Do not wire it in alongside the crossfade machinery — the
// two executors would fight over the same seam.

#if os(iOS) || CODA_STREAMING_TESTS
import Foundation

enum AutoMixPreparationError: LocalizedError {
    case itemFailed(Error?)

    var errorDescription: String? {
        switch self {
        case .itemFailed(let error):
            error?.localizedDescription
                ?? String(localized: "智能混音预加载失败")
        }
    }
}

@MainActor
final class AutoMixDeckTransitionController {
    var onTransitionBegan:
        ((Int, AutoMixTransitionPlan) -> Void)?
    var onTransitionProgress: ((Double) -> Void)?
    var onTransitionCompleted: ((Int) -> Void)?
    var onPreparationFailed:
        ((Int, Error) -> Void)?
    var onActiveDeckChanged: (() -> Void)?

    let decks: [AudioPlaybackDeck]
    private(set) var activeDeckIndex = 0

    private struct PreparedTransition {
        let identifier: Int
        let deckIndex: Int
        let itemID: UUID
        let plan: AutoMixTransitionPlan
    }

    private final class ActiveTransition {
        let identifier: Int
        let outgoingDeckIndex: Int
        let incomingDeckIndex: Int
        let plan: AutoMixTransitionPlan
        let outgoingStartPosition:
            TimeInterval
        let incomingStartPosition:
            TimeInterval
        var lastProgress = 0.0
        var lastPublishedProgress = 0.0

        init(
            identifier: Int,
            outgoingDeckIndex: Int,
            incomingDeckIndex: Int,
            plan: AutoMixTransitionPlan,
            outgoingStartPosition:
                TimeInterval,
            incomingStartPosition:
                TimeInterval
        ) {
            self.identifier = identifier
            self.outgoingDeckIndex =
                outgoingDeckIndex
            self.incomingDeckIndex =
                incomingDeckIndex
            self.plan = plan
            self.outgoingStartPosition =
                outgoingStartPosition
            self.incomingStartPosition =
                incomingStartPosition
        }
    }

    private var preparationGeneration = 0
    private var baseVolume: Float = 1
    private var deckGains: [Float] = [1, 0]
    private var preparedTransition:
        PreparedTransition?
    private var activeTransition:
        ActiveTransition?
    private var wantsPlayback = false

    var activeDeck: AudioPlaybackDeck {
        decks[activeDeckIndex]
    }

    var hasPreparedTransition: Bool {
        preparedTransition != nil
            || activeTransition != nil
    }

    private var standbyDeckIndex: Int {
        activeDeckIndex == 0 ? 1 : 0
    }

    init() {
        decks = [
            AudioPlaybackDeck(),
            AudioPlaybackDeck(),
        ]
        applyOutputVolumes()
    }

    /// Preload the incoming track into the standby deck, muted, starting
    /// at the plan's incoming start time. Reports failure through
    /// onPreparationFailed; a newer prepare/cancel silently drops an
    /// older one via the generation guard.
    func prepare(
        _ url: URL,
        identifier: Int,
        plan: AutoMixTransitionPlan
    ) async {
        guard plan.duration > 0 else { return }
        preparationGeneration += 1
        let generation = preparationGeneration
        clearStandbyDeck()
        let deckIndex = standbyDeckIndex
        let deck = decks[deckIndex]
        deckGains[deckIndex] = 0
        applyOutputVolumes()
        let ready = await deck.load(
            url, identifier: identifier, startAt: plan.incomingStartTime
        )
        guard generation == preparationGeneration,
              !Task.isCancelled, activeTransition == nil else { return }
        guard ready, let itemID = deck.itemID else {
            onPreparationFailed?(identifier, AutoMixPreparationError.itemFailed(deck.error))
            return
        }
        preparedTransition = PreparedTransition(
            identifier: identifier, deckIndex: deckIndex, itemID: itemID, plan: plan
        )
        startIfNeeded(wantsPlayback: wantsPlayback)
    }

    func cancel(wantsPlayback: Bool) {
        self.wantsPlayback = wantsPlayback
        preparationGeneration += 1

        if let activeTransition {
            decks[
                activeTransition
                    .incomingDeckIndex
            ].clear()
            activeDeckIndex =
                activeTransition
                    .outgoingDeckIndex
        } else if let preparedTransition {
            decks[
                preparedTransition.deckIndex
            ].clear()
        } else {
            clearStandbyDeck()
        }

        preparedTransition = nil
        activeTransition = nil
        resetAutoMixEqualizers()
        deckGains = activeDeckIndex == 0
            ? [1, 0]
            : [0, 1]
        activeDeck.rate =
            wantsPlayback ? 1 : 0
        applyOutputVolumes()
        onTransitionProgress?(0)
    }

    func reset() {
        cancel(wantsPlayback: false)
        for deck in decks {
            deck.clear()
        }
        activeDeckIndex = 0
        deckGains = [1, 0]
        applyOutputVolumes()
    }

    func setVolume(_ volume: Double) {
        baseVolume = Float(
            min(max(volume, 0), 1)
        )
        applyOutputVolumes()
    }

    func pauseAll() {
        wantsPlayback = false
        for deck in decks {
            deck.pause()
        }
    }

    func resumeIncomingIfNeeded() {
        wantsPlayback = true
        guard let activeTransition else {
            return
        }
        let progress = currentProgress(
            for: activeTransition
        )
        decks[
            activeTransition.outgoingDeckIndex
        ].rate = outgoingRate(
            for: activeTransition,
            progress: progress
        )
        decks[
            activeTransition.incomingDeckIndex
        ].play(
            atRate:
                incomingRate(
                    for: activeTransition,
                    progress: progress
                )
        )
    }

    /// Start the prepared transition once the active deck has reached the
    /// plan's outgoing start time. The player calls this on every 20 ms
    /// tick (MeloX's engine did the same on every clock sample); it is a
    /// no-op until the deck is ready and the position is reached.
    func startIfNeeded(wantsPlayback: Bool) {
        self.wantsPlayback = wantsPlayback
        guard activeTransition == nil, let preparedTransition, wantsPlayback,
              decks[preparedTransition.deckIndex].isReady,
              decks[preparedTransition.deckIndex].itemID == preparedTransition.itemID,
              let seconds = activeDeck.currentPlaybackTime,
              seconds >= preparedTransition.plan.outgoingStartTime else { return }
        start(preparedTransition)
    }

    /// One envelope step, driven by the player's 20 ms clock while a
    /// transition is active; a no-op otherwise. Advances gains, the 3-band
    /// EQ swap and both decks' tempo ramps from the decks' actual media
    /// times, and finishes the transition once progress reaches 1.
    /// Replaces MeloX's 20 ms envelope task — same math, external clock.
    func tick(wantsPlayback: Bool) {
        self.wantsPlayback = wantsPlayback
        guard let transition = activeTransition else { return }
        let progress = currentProgress(
            for: transition
        )
        let gains =
            AutoMixFadeEnvelope.gains(
                at: progress,
                curve:
                    transition.plan.fadeCurve
            )
        deckGains[
            transition.outgoingDeckIndex
        ] = gains.outgoing
        deckGains[
            transition.incomingDeckIndex
        ] = gains.incoming
        applyAutoMixEqualizer(
            progress: progress,
            transition: transition
        )
        applyOutputVolumes()

        let outgoingPlayer =
            decks[
                transition.outgoingDeckIndex
            ]
        let incomingPlayer =
            decks[
                transition.incomingDeckIndex
            ]
        if wantsPlayback {
            outgoingPlayer.rate =
                outgoingRate(
                    for: transition,
                    progress: progress
                )
            incomingPlayer.rate =
                incomingRate(
                    for: transition,
                    progress: progress
                )
        } else {
            if outgoingPlayer.rate != 0 {
                outgoingPlayer.pause()
            }
            if incomingPlayer.rate != 0 {
                incomingPlayer.pause()
            }
        }
        publishProgressIfNeeded(
            progress,
            transition: transition
        )
        if progress >= 1 {
            finish(
                transition,
                wantsPlayback: wantsPlayback
            )
        }
    }

    func finishIfOutgoingEnded(at deckIndex: Int, wantsPlayback: Bool) -> Bool {
        self.wantsPlayback = wantsPlayback
        guard let activeTransition, activeTransition.outgoingDeckIndex == deckIndex else { return false }
        finish(activeTransition, wantsPlayback: wantsPlayback)
        return true
    }

    private func start(
        _ prepared: PreparedTransition
    ) {
        guard prepared.deckIndex
                == standbyDeckIndex,
              decks[prepared.deckIndex]
                .itemID
                == prepared.itemID else {
            return
        }
        let outgoingPosition =
            activeDeck.currentPlaybackTime
        let incomingPosition =
            decks[prepared.deckIndex]
                .currentPlaybackTime
        let transition = ActiveTransition(
            identifier: prepared.identifier,
            outgoingDeckIndex:
                activeDeckIndex,
            incomingDeckIndex:
                prepared.deckIndex,
            plan: prepared.plan,
            outgoingStartPosition:
                outgoingPosition
                    ?? prepared.plan
                        .outgoingStartTime,
            incomingStartPosition:
                incomingPosition
                    ?? prepared.plan
                        .incomingStartTime
        )
        preparedTransition = nil
        activeTransition = transition
        deckGains[
            transition.outgoingDeckIndex
        ] = 1
        deckGains[
            transition.incomingDeckIndex
        ] = 0
        applyAutoMixEqualizer(
            progress: 0,
            transition: transition
        )
        applyOutputVolumes()
        decks[transition.incomingDeckIndex].play(
                atRate:
                    incomingRate(
                        for: transition,
                        progress: 0
                    )
            )
        onTransitionBegan?(
            transition.identifier,
            transition.plan
        )
        // No envelope task here (unlike MeloX): the player's 20 ms clock
        // drives tick(wantsPlayback:) from now on.
    }

    private func currentProgress(
        for transition: ActiveTransition
    ) -> Double {
        guard let outgoingPosition = decks[
                  transition.outgoingDeckIndex
              ].currentPlaybackTime,
              let incomingPosition = decks[
                  transition.incomingDeckIndex
              ].currentPlaybackTime else {
            return transition.lastProgress
        }

        let outgoingProgress =
            AutoMixTempoEnvelope.progress(
                forContentDuration:
                    max(
                        outgoingPosition
                            - transition
                                .outgoingStartPosition,
                        0
                    ),
                wallClockDuration:
                    transition.plan.duration,
                startRate: 1,
                endRate:
                    transition.plan
                        .outgoingEndPlaybackRate
            )
        let incomingProgress =
            AutoMixTempoEnvelope.progress(
                forContentDuration:
                    max(
                        incomingPosition
                            - transition
                                .incomingStartPosition,
                        0
                    ),
                wallClockDuration:
                    transition.plan.duration,
                startRate:
                    transition.plan
                        .incomingStartPlaybackRate,
                endRate: 1
            )
        transition.lastProgress = max(
            transition.lastProgress,
            min(
                max(
                    min(
                        outgoingProgress,
                        incomingProgress
                    ),
                    0
                ),
                1
            )
        )
        return transition.lastProgress
    }

    private func outgoingRate(
        for transition: ActiveTransition,
        progress: Double
    ) -> Float {
        AutoMixTempoEnvelope.playbackRate(
            at: progress,
            startRate: 1,
            endRate:
                transition.plan
                    .outgoingEndPlaybackRate
        )
    }

    private func incomingRate(
        for transition: ActiveTransition,
        progress: Double
    ) -> Float {
        AutoMixTempoEnvelope.playbackRate(
            at: progress,
            startRate:
                transition.plan
                    .incomingStartPlaybackRate,
            endRate: 1
        )
    }

    private func finish(
        _ transition: ActiveTransition,
        wantsPlayback: Bool
    ) {
        guard activeTransition?.identifier
                == transition.identifier else {
            return
        }
        decks[
            transition.outgoingDeckIndex
        ].clear()
        activeDeckIndex =
            transition.incomingDeckIndex
        resetAutoMixEqualizers()
        activeDeck.rate =
            wantsPlayback ? 1 : 0
        deckGains = activeDeckIndex == 0
            ? [1, 0]
            : [0, 1]
        activeTransition = nil
        applyOutputVolumes()
        onActiveDeckChanged?()
        onTransitionProgress?(1)
        onTransitionCompleted?(
            transition.identifier
        )
    }

    func failPrepared(
        on deckIndex: Int,
        error: Error?
    ) {
        guard let preparedTransition,
              preparedTransition.deckIndex
                == deckIndex else {
            return
        }
        let identifier =
            preparedTransition.identifier
        decks[deckIndex].clear()
        self.preparedTransition = nil
        deckGains[deckIndex] = 0
        applyOutputVolumes()
        onPreparationFailed?(
            identifier,
            AutoMixPreparationError
                .itemFailed(error)
        )
    }

    private func clearStandbyDeck() {
        guard activeTransition == nil else {
            return
        }
        let index = standbyDeckIndex
        decks[index].clear()
        deckGains[index] = 0
        preparedTransition = nil
    }

    private func applyOutputVolumes() {
        for index in decks.indices {
            decks[index].volume =
                baseVolume * deckGains[index]
        }
    }

    private func applyAutoMixEqualizer(
        progress: Double,
        transition: ActiveTransition
    ) {
        let adjustments =
            AutoMixEqualizerEnvelope
                .adjustments(at: progress)
        decks[
            transition.outgoingDeckIndex
        ].setAutoMixEqualizer(
            lowGain:
                adjustments.outgoing.low,
            midGain:
                adjustments.outgoing.mid,
            highGain:
                adjustments.outgoing.high
        )
        decks[
            transition.incomingDeckIndex
        ].setAutoMixEqualizer(
            lowGain:
                adjustments.incoming.low,
            midGain:
                adjustments.incoming.mid,
            highGain:
                adjustments.incoming.high
        )
    }

    private func resetAutoMixEqualizers() {
        for deck in decks {
            deck.resetAutoMixEqualizer()
        }
    }

    private func publishProgressIfNeeded(
        _ progress: Double,
        transition: ActiveTransition
    ) {
        let minimumStep = max(
            0.004,
            0.08
                / max(
                    transition.plan.duration,
                    0.1
                )
        )
        guard progress >= 1
                || progress
                    - transition
                        .lastPublishedProgress
                    >= minimumStep else {
            return
        }
        transition.lastPublishedProgress =
            progress
        onTransitionProgress?(progress)
    }
}
#endif
