import Foundation
import Testing
@testable import CodaCore

/// Android-borrowed playback batch: envelope transition tier,
/// quality-aware cache, source-chain order, cover hash re-check.
@Suite struct PlaybackBorrowingTests {

    /// 50 fps energy with a pulse every `periodFrames` (120 BPM = 25).
    private func pulsedEnergy(seconds: Int = 32, periodFrames: Int = 25) -> [Float] {
        (0..<(seconds * 50)).map { frame in
            frame % periodFrames == 0 ? 1.0 : 0.1
        }
    }

    @Test func envelopeEstimateFindsPulseTempo() throws {
        let estimate = try #require(
            AutoMixEnvelopeAnalyzer.estimate(energy: pulsedEnergy()))
        #expect(abs(estimate.bpm - 120) < 6)
        #expect(estimate.confidence >= AutoMixEnvelopeAnalyzer.minimumConfidence)
    }

    @Test func envelopeEstimateRejectsFlatEnergy() {
        let flat = [Float](repeating: 0.5, count: 32 * 50)
        let estimate = AutoMixEnvelopeAnalyzer.estimate(energy: flat)
        #expect(estimate == nil || estimate!.confidence < AutoMixEnvelopeAnalyzer.minimumConfidence)
    }

    @Test func quietestStartPicksTheQuietWindow() throws {
        var energy = [Float](repeating: 0.9, count: 50 * 20)
        for frame in (50 * 10)..<(50 * 12) { energy[frame] = 0.05 }
        let start = try #require(AutoMixEnvelopeAnalyzer.quietestStart(
            energy: energy, regionStart: 0, range: 5...15))
        #expect(start >= 10 && start <= 11)
    }

    private func analysis(
        bpm: Double, confidence: Double, source: AutoMixAnalysisSource
    ) -> AutoMixTrackAnalysis {
        AutoMixTrackAnalysis(
            bpm: bpm,
            confidence: confidence,
            beats: source == .beatNet ? stride(from: 0.0, to: 180, by: 60 / bpm).map { $0 } : [],
            downbeats: [],
            regionStart: 0,
            normalizedEnergy: pulsedEnergy(seconds: 180, periodFrames: Int((50 * 60 / bpm).rounded())),
            loudnessDecibels: [],
            lowFrequencyRatios: [],
            midFrequencyRatios: [],
            highFrequencyRatios: [],
            spectralNovelty: [],
            featureStatistics: BeatNetFeatureStatistics(values: []),
            finalAllZeroSegmentCount: 0,
            analyzedSegmentCount: 1,
            source: source
        )
    }

    private var configuration: AutoMixConfiguration {
        AutoMixConfiguration(
            isEnabled: true, mode: .smart, transitionBars: 8, tailCutBars: 4,
            fixedDuration: 8, preloadLeadTime: 90, fadeCurve: .equalPower,
            tempoMatchingEnabled: true, maximumTempoAdjustmentPercent: 6,
            skipsQuietOpening: true, minimumAnalysisConfidence: 0.35,
            analyzesStreamingTracks: true, fallbackBehavior: .crossfade
        )
    }

    @Test func lowBeatNetConfidenceDowngradesToEnvelope() throws {
        // BeatNet confidence 0.2 < 0.35: no smart plan, envelope tier.
        let plan = try #require(AutoMixTransitionPlanner.makePlan(
            configuration: configuration,
            outgoingDuration: 180, incomingDuration: 180,
            analysis: AutoMixPairAnalysis(
                outgoing: analysis(bpm: 120, confidence: 0.2, source: .beatNet),
                incoming: analysis(bpm: 124, confidence: 0.2, source: .beatNet)
            )))
        #expect(plan.kind == .envelope)
        // 120 vs 124 BPM is within ±6%: rate trim is allowed, capped.
        #expect(plan.incomingStartPlaybackRate > 0.94 && plan.incomingStartPlaybackRate < 1.0)
    }

    @Test func envelopeSourceNeverClaimsSmartPlan() throws {
        let plan = try #require(AutoMixTransitionPlanner.makePlan(
            configuration: configuration,
            outgoingDuration: 180, incomingDuration: 180,
            analysis: AutoMixPairAnalysis(
                outgoing: analysis(bpm: 120, confidence: 0.9, source: .envelope),
                incoming: analysis(bpm: 120, confidence: 0.9, source: .envelope)
            )))
        #expect(plan.kind == .envelope)
    }

    @Test func wideBPMGapGetsNoRateTrim() throws {
        // 120 vs 150 BPM: outside ±6% (and half/double does not help
        // enough), decks stay at rate 1.
        let plan = try #require(AutoMixTransitionPlanner.makePlan(
            configuration: configuration,
            outgoingDuration: 180, incomingDuration: 180,
            analysis: AutoMixPairAnalysis(
                outgoing: analysis(bpm: 120, confidence: 0.2, source: .beatNet),
                incoming: analysis(bpm: 150, confidence: 0.2, source: .beatNet)
            )))
        #expect(plan.kind == .envelope)
        #expect(plan.incomingStartPlaybackRate == 1)
        #expect(plan.outgoingEndPlaybackRate == 1)
    }

    @Test func downgradedCacheEntryRecheckSchedule() {
        let cachedAt = Date(timeIntervalSince1970: 1_000_000)
        var metadata = AudioCacheMetadata(
            trackID: 1, requestedQuality: "lossless", servedQuality: "standard",
            source: .unblock("custom"), contentType: nil, fileName: "1.mp3",
            byteCount: 100, completedAt: cachedAt, servedBitrate: 128_000
        )
        #expect(metadata.isDowngraded)
        #expect(metadata.actualQuality == "standard")
        #expect(!metadata.qualityRecheckDue(now: cachedAt.addingTimeInterval(86_400)))
        #expect(metadata.qualityRecheckDue(now: cachedAt.addingTimeInterval(8 * 86_400)))
        metadata.qualityCheckedAt = cachedAt.addingTimeInterval(8 * 86_400)
        #expect(!metadata.qualityRecheckDue(now: cachedAt.addingTimeInterval(9 * 86_400)))

        let full = AudioCacheMetadata(
            trackID: 2, requestedQuality: "lossless", servedQuality: "lossless",
            source: .netease, contentType: nil, fileName: "2.flac",
            byteCount: 100, completedAt: cachedAt
        )
        #expect(!full.isDowngraded)
        #expect(!full.qualityRecheckDue(now: cachedAt.addingTimeInterval(365 * 86_400)))
    }

    @Test func sourceChainOrderTiers() {
        #expect(AudioSourceChainOrder.default.tiers == [.official, .custom, .crossPlatform])
        #expect(AudioSourceChainOrder.default.officialFirst)
        #expect(AudioSourceChainOrder.default.customBeforeCross)
        #expect(!AudioSourceChainOrder.crossCustomOfficial.officialFirst)
        #expect(AudioSourceChainOrder.crossCustomOfficial.customBeforeCross == false)
        #expect(AudioSourceChainOrder.officialCrossCustom.officialFirst)
        #expect(!AudioSourceChainOrder.officialCrossCustom.customBeforeCross)
        #expect(AudioSourceChainOrder.allCases.count == 6)
    }

    @Test func coverRecheckRejectsUnverifiable() {
        // Both covers exist but hash missing: reject.
        #expect(!CoverFingerprint.recheckAgrees(
            ownCoverPresent: true, candidateCoverPresent: true,
            ownHash: 0b1010, candidateHash: nil))
        // No cover on one side: nothing to re-check, text stands.
        #expect(CoverFingerprint.recheckAgrees(
            ownCoverPresent: false, candidateCoverPresent: true,
            ownHash: nil, candidateHash: 0b1010))
        // Same hash agrees, far hash rejects.
        #expect(CoverFingerprint.recheckAgrees(
            ownCoverPresent: true, candidateCoverPresent: true,
            ownHash: 0xFFFF, candidateHash: 0xFFFE))
        #expect(!CoverFingerprint.recheckAgrees(
            ownCoverPresent: true, candidateCoverPresent: true,
            ownHash: 0, candidateHash: UInt64.max))
    }
}
