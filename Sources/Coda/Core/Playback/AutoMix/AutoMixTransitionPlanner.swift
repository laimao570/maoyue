// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
// Copied verbatim: plan kinds, tempo alignment (half/double BPM),
// bar-based transition length capped at 32 s, and the
// fixed/fallback plans. Reads Heartbeat's AutoMixConfiguration (13 fields)
// instead of MeloX's preferences type; no user-visible strings in this file.

import Foundation

enum AutoMixTransitionKind: String, Sendable {
    /// BeatNet beat-matched plan (top tier).
    case smart
    /// Energy-envelope plan (middle tier): no beat grid is claimed,
    /// only a quiet splice point and a ±6% rate trim.
    case envelope
    case fixed
    case fallback
}

struct AutoMixTransitionPlan: Equatable, Sendable {
    let kind: AutoMixTransitionKind
    let outgoingStartTime: TimeInterval
    let duration: TimeInterval
    let incomingStartTime: TimeInterval
    let outgoingEndPlaybackRate: Double
    let incomingStartPlaybackRate: Double
    let fadeCurve: AutoMixFadeCurve
    let confidence: Double?
}

enum AutoMixTransitionPlanner {
    private struct TempoRates {
        let alignedIncomingBPM: Double
        let outgoingEnd: Double
        let incomingStart: Double
    }

    static func makePlan(
        configuration: AutoMixConfiguration,
        outgoingDuration: TimeInterval,
        incomingDuration: TimeInterval,
        analysis: AutoMixPairAnalysis?
    ) -> AutoMixTransitionPlan? {
        let outgoingDuration =
            max(outgoingDuration, 0)
        let incomingDuration =
            max(incomingDuration, 0)
        guard outgoingDuration > 1,
              incomingDuration > 1 else {
            return nil
        }

        if configuration.mode == .fixed {
            return fixedPlan(
                kind: .fixed,
                duration:
                    configuration.fixedDuration,
                outgoingDuration:
                    outgoingDuration,
                incomingDuration:
                    incomingDuration,
                fadeCurve:
                    configuration.fadeCurve
            )
        }

        // Three-tier ladder: BeatNet smart plan, then the envelope
        // plan, then the configured fixed fallback. A tier is only
        // used when its own confidence clears 0.35.
        if let analysis {
            if let smartPlan = smartPlan(
                configuration: configuration,
                outgoingDuration:
                    outgoingDuration,
                incomingDuration:
                    incomingDuration,
                analysis: analysis
            ) {
                return smartPlan
            }
            if let envelopePlan = envelopePlan(
                configuration: configuration,
                outgoingDuration:
                    outgoingDuration,
                incomingDuration:
                    incomingDuration,
                analysis: analysis
            ) {
                return envelopePlan
            }
        }

        switch configuration.fallbackBehavior {
        case .crossfade:
            return fixedPlan(
                kind: .fallback,
                duration:
                    configuration.fixedDuration,
                outgoingDuration:
                    outgoingDuration,
                incomingDuration:
                    incomingDuration,
                fadeCurve:
                    configuration.fadeCurve,
                outgoingEndOffset:
                    estimatedTailCutDuration(
                        bars:
                            configuration.tailCutBars
                    )
            )
        case .shortCrossfade:
            return fixedPlan(
                kind: .fallback,
                duration: 3,
                outgoingDuration:
                    outgoingDuration,
                incomingDuration:
                    incomingDuration,
                fadeCurve:
                    configuration.fadeCurve,
                outgoingEndOffset:
                    estimatedTailCutDuration(
                        bars:
                            configuration.tailCutBars
                    )
            )
        case .normal:
            return nil
        }
    }

    private static func smartPlan(
        configuration: AutoMixConfiguration,
        outgoingDuration: TimeInterval,
        incomingDuration: TimeInterval,
        analysis: AutoMixPairAnalysis
    ) -> AutoMixTransitionPlan? {
        let confidence = min(
            analysis.outgoing.confidence,
            analysis.incoming.confidence
        )
        guard confidence
                >= max(
                    configuration
                        .minimumAnalysisConfidence,
                    AutoMixEnvelopeAnalyzer
                        .minimumConfidence
                ),
              analysis.outgoing.bpm.isFinite,
              analysis.incoming.bpm.isFinite,
              analysis.outgoing.bpm > 0,
              analysis.incoming.bpm > 0,
              analysis.outgoing.source == .beatNet,
              analysis.incoming.source == .beatNet,
              !analysis.outgoing.beats.isEmpty,
              !analysis.incoming.beats.isEmpty else {
            return nil
        }

        let tempoRates = tempoRates(
            outgoingBPM:
                analysis.outgoing.bpm,
            incomingBPM:
                analysis.incoming.bpm,
            configuration: configuration
        )
        let outgoingSecondsPerBeat =
            60 / analysis.outgoing.bpm
        let incomingSecondsPerBeat =
            60
                / tempoRates
                    .alignedIncomingBPM
        let secondsPerBar =
            outgoingSecondsPerBeat * 4
        let desiredOutgoingEnd = min(
            max(
                outgoingDuration
                    - Double(
                        configuration.tailCutBars
                    ) * secondsPerBar,
                1
            ),
            outgoingDuration
        )
        let requestedDuration =
            Double(
                configuration.transitionBars * 4
            )
                * (
                    outgoingSecondsPerBeat
                        + incomingSecondsPerBeat
                ) / 2
        let averageOutgoingRate =
            (
                1
                    + tempoRates.outgoingEnd
            ) / 2
        let averageIncomingRate =
            (
                tempoRates.incomingStart
                    + 1
            ) / 2
        let maximumDuration = min(
            max(
                (desiredOutgoingEnd - 0.5)
                    / max(
                        averageOutgoingRate,
                        0.01
                    ),
                0
            ),
            max(
                (incomingDuration - 0.5)
                    / max(
                        averageIncomingRate,
                        0.01
                    ),
                0
            ),
            32
        )
        let transitionDuration = min(
            max(requestedDuration, 3),
            maximumDuration
        )
        guard transitionDuration >= 1 else {
            return nil
        }

        guard let candidate =
                AutoMixTransitionScorer
                    .bestCandidate(
                        outgoing:
                            analysis.outgoing,
                        incoming:
                            analysis.incoming,
                        outgoingDuration:
                            outgoingDuration,
                        incomingDuration:
                            incomingDuration,
                        desiredOutgoingEnd:
                            desiredOutgoingEnd,
                        transitionDuration:
                            transitionDuration,
                        outgoingEndRate:
                            tempoRates.outgoingEnd,
                        incomingStartRate:
                            tempoRates.incomingStart,
                        skipsQuietOpening:
                            configuration
                                .skipsQuietOpening
                    ) else {
            return nil
        }

        return AutoMixTransitionPlan(
            kind: .smart,
            outgoingStartTime:
                candidate.outgoingStartTime,
            duration: transitionDuration,
            incomingStartTime:
                candidate.incomingStartTime,
            outgoingEndPlaybackRate:
                tempoRates.outgoingEnd,
            incomingStartPlaybackRate:
                tempoRates.incomingStart,
            fadeCurve:
                configuration.fadeCurve,
            confidence: confidence
        )
    }

    /// Middle tier: splice at the outgoing tail's quietest second,
    /// start the incoming deck where its envelope first rises, and
    /// trim rates only when both envelope tempos are confident and
    /// within ±6% of each other. No beat positions are claimed.
    private static func envelopePlan(
        configuration: AutoMixConfiguration,
        outgoingDuration: TimeInterval,
        incomingDuration: TimeInterval,
        analysis: AutoMixPairAnalysis
    ) -> AutoMixTransitionPlan? {
        guard let outgoing = AutoMixEnvelopeAnalyzer.estimate(
                energy: analysis.outgoing.normalizedEnergy),
              let incoming = AutoMixEnvelopeAnalyzer.estimate(
                energy: analysis.incoming.normalizedEnergy),
              min(outgoing.confidence, incoming.confidence)
                >= AutoMixEnvelopeAnalyzer.minimumConfidence
        else { return nil }

        let duration = min(
            max(configuration.fixedDuration, 3),
            outgoingDuration - 0.5,
            incomingDuration - 0.5
        )
        guard duration >= 1 else { return nil }
        let latestStart = outgoingDuration - duration
        let searchLower = max(latestStart - 8, 0)
        let outgoingStart = AutoMixEnvelopeAnalyzer.quietestStart(
            energy: analysis.outgoing.normalizedEnergy,
            regionStart: analysis.outgoing.regionStart,
            range: searchLower...latestStart
        ) ?? latestStart
        var incomingStart: TimeInterval = 0
        if configuration.skipsQuietOpening,
           let audible = AutoMixEnvelopeAnalyzer.firstAudibleTime(
               energy: analysis.incoming.normalizedEnergy,
               regionStart: analysis.incoming.regionStart) {
            incomingStart = min(max(audible - 0.5, 0), max(incomingDuration - duration - 0.5, 0))
        }
        let rates = tempoRates(
            outgoingBPM: outgoing.bpm,
            incomingBPM: incoming.bpm,
            configuration: configuration
        )
        return AutoMixTransitionPlan(
            kind: .envelope,
            outgoingStartTime: outgoingStart,
            duration: duration,
            incomingStartTime: incomingStart,
            outgoingEndPlaybackRate: rates.outgoingEnd,
            incomingStartPlaybackRate: rates.incomingStart,
            fadeCurve: configuration.fadeCurve,
            confidence: min(outgoing.confidence, incoming.confidence)
        )
    }

    private static func tempoRates(
        outgoingBPM: Double,
        incomingBPM: Double,
        configuration: AutoMixConfiguration
    ) -> TempoRates {
        let alignedIncomingBPM = [
            incomingBPM / 2,
            incomingBPM,
            incomingBPM * 2,
        ].min {
            abs($0 - outgoingBPM)
                < abs($1 - outgoingBPM)
        } ?? incomingBPM
        guard configuration.tempoMatchingEnabled else {
            return TempoRates(
                alignedIncomingBPM:
                    alignedIncomingBPM,
                outgoingEnd: 1,
                incomingStart: 1
            )
        }

        let incomingStartRate =
            outgoingBPM / alignedIncomingBPM
        let adjustmentPercent =
            abs(incomingStartRate - 1) * 100
        // Hard ±6% gate, whatever the setting says: beyond that the
        // rate trim is audible as a pitch/tempo artefact, so the
        // decks simply play at rate 1.
        guard adjustmentPercent
                <= min(
                    configuration
                        .maximumTempoAdjustmentPercent,
                    AutoMixEnvelopeAnalyzer
                        .maximumRateAdjustment * 100
                ) else {
            return TempoRates(
                alignedIncomingBPM:
                    alignedIncomingBPM,
                outgoingEnd: 1,
                incomingStart: 1
            )
        }

        return TempoRates(
            alignedIncomingBPM:
                alignedIncomingBPM,
            outgoingEnd:
                min(
                    max(
                        alignedIncomingBPM
                            / outgoingBPM,
                        1 - AutoMixEnvelopeAnalyzer
                            .maximumRateAdjustment
                    ),
                    1 + AutoMixEnvelopeAnalyzer
                        .maximumRateAdjustment
                ),
            incomingStart:
                min(
                    max(
                        incomingStartRate,
                        1 - AutoMixEnvelopeAnalyzer
                            .maximumRateAdjustment
                    ),
                    1 + AutoMixEnvelopeAnalyzer
                        .maximumRateAdjustment
                )
        )
    }

    private static func fixedPlan(
        kind: AutoMixTransitionKind,
        duration requestedDuration:
            TimeInterval,
        outgoingDuration: TimeInterval,
        incomingDuration: TimeInterval,
        fadeCurve: AutoMixFadeCurve,
        outgoingEndOffset:
            TimeInterval = 0
    ) -> AutoMixTransitionPlan? {
        let outgoingEndTime = min(
            max(
                outgoingDuration
                    - max(
                        outgoingEndOffset,
                        0
                    ),
                1
            ),
            outgoingDuration
        )
        let duration = min(
            max(requestedDuration, 1),
            outgoingEndTime,
            max(incomingDuration - 1, 1)
        )
        guard duration >= 1 else {
            return nil
        }
        return AutoMixTransitionPlan(
            kind: kind,
            outgoingStartTime:
                max(
                    outgoingEndTime - duration,
                    0
                ),
            duration: duration,
            incomingStartTime: 0,
            outgoingEndPlaybackRate: 1,
            incomingStartPlaybackRate: 1,
            fadeCurve: fadeCurve,
            confidence: nil
        )
    }

    private static func estimatedTailCutDuration(
        bars: Int
    ) -> TimeInterval {
        Double(max(bars, 0))
            * 4
            * 0.5
    }
}
