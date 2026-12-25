// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
// Heartbeat changes: the analysis input is a local audio file URL (the
// caller's AudioCache entry) instead of MeloX's PlaybackSource, so
// MeloX's AutoMixAnalysisRequest (songID/source/isDownloaded) is gone;
// the model is looked up in Bundle.module (CodaCore's SPM bundle) instead
// of Bundle.main; MeloX's remote-download staging (URLSession download to
// a temp dir, max 3 songs, LRU) is removed — network tracks must be
// downloaded to a local file by the caller before analysis; error strings
// use String(localized:) like the rest of Heartbeat instead of MeloX's
// L10n. The analyzer reads no settings: minimumAnalysisConfidence is a
// planner gate, not an analyzer input.

@preconcurrency import AVFoundation
import CoreML
import Foundation

nonisolated struct AutoMixSpectralProfile: Sendable {
    let low: Float
    let mid: Float
    let high: Float
}

/// Which tier produced an analysis. `.envelope` means the BeatNet
/// weights were unavailable or unusable and only the energy envelope
/// was measured — beats/downbeats are then empty, never fabricated.
nonisolated enum AutoMixAnalysisSource: String, Sendable {
    case beatNet
    case envelope
}

nonisolated struct AutoMixTrackAnalysis: Sendable {
    let bpm: Double
    let confidence: Double
    let beats: [TimeInterval]
    let downbeats: [TimeInterval]
    let regionStart: TimeInterval
    let normalizedEnergy: [Float]
    let loudnessDecibels: [Float]
    let lowFrequencyRatios: [Float]
    let midFrequencyRatios: [Float]
    let highFrequencyRatios: [Float]
    let spectralNovelty: [Float]
    let featureStatistics: BeatNetFeatureStatistics
    let finalAllZeroSegmentCount: Int
    let analyzedSegmentCount: Int
    var source: AutoMixAnalysisSource = .beatNet

    func energy(at absoluteTime: TimeInterval) -> Float {
        value(
            in: normalizedEnergy,
            at: absoluteTime
        )
    }

    func loudness(
        at absoluteTime: TimeInterval
    ) -> Float {
        value(
            in: loudnessDecibels,
            at: absoluteTime,
            fallback: -120
        )
    }

    func spectralProfile(
        at absoluteTime: TimeInterval
    ) -> AutoMixSpectralProfile {
        AutoMixSpectralProfile(
            low:
                value(
                    in: lowFrequencyRatios,
                    at: absoluteTime
                ),
            mid:
                value(
                    in: midFrequencyRatios,
                    at: absoluteTime
                ),
            high:
                value(
                    in: highFrequencyRatios,
                    at: absoluteTime
                )
        )
    }

    func novelty(
        at absoluteTime: TimeInterval
    ) -> Float {
        value(
            in: spectralNovelty,
            at: absoluteTime
        )
    }

    private func value(
        in values: [Float],
        at absoluteTime: TimeInterval,
        fallback: Float = 0
    ) -> Float {
        let relativeTime = absoluteTime - regionStart
        // A NaN/infinite/huge position (bogus stream metadata)
        // traps in Int(...) conversion; treat it as no data.
        guard relativeTime.isFinite,
              abs(relativeTime) < 86_400 else {
            return fallback
        }
        let frame = Int(
            (relativeTime * 50).rounded()
        )
        guard values.indices.contains(frame) else {
            return fallback
        }
        return values[frame]
    }
}

nonisolated struct BeatNetFeatureStatistics:
    Equatable,
    Sendable
{
    let maximum: Float
    let mean: Float
    let nonzeroValueCount: Int
    let finiteValueCount: Int
    let valueCount: Int

    init(values: [Float]) {
        var maximum: Float = 0
        var sum: Double = 0
        var nonzeroValueCount = 0
        var finiteValueCount = 0

        for value in values where value.isFinite {
            maximum = max(maximum, value)
            sum += Double(value)
            finiteValueCount += 1
            if abs(value) > 0.000_001 {
                nonzeroValueCount += 1
            }
        }

        self.maximum = maximum
        mean =
            finiteValueCount > 0
            ? Float(sum / Double(finiteValueCount))
            : 0
        self.nonzeroValueCount = nonzeroValueCount
        self.finiteValueCount = finiteValueCount
        valueCount = values.count
    }

    init(merging statistics: [Self]) {
        maximum =
            statistics
                .map(\.maximum)
                .max()
                ?? 0
        nonzeroValueCount =
            statistics.reduce(0) {
                $0 + $1.nonzeroValueCount
            }
        finiteValueCount =
            statistics.reduce(0) {
                $0 + $1.finiteValueCount
            }
        valueCount =
            statistics.reduce(0) {
                $0 + $1.valueCount
            }
        let weightedSum =
            statistics.reduce(0.0) {
                $0
                    + Double($1.mean)
                        * Double($1.finiteValueCount)
            }
        mean =
            finiteValueCount > 0
            ? Float(
                weightedSum
                    / Double(finiteValueCount)
            )
            : 0
    }
}

nonisolated struct AutoMixPairAnalysis: Sendable {
    let outgoing: AutoMixTrackAnalysis
    let incoming: AutoMixTrackAnalysis
}

nonisolated enum AutoMixAnalysisError: LocalizedError {
    case modelMissing
    case audioTrackMissing
    case readerCouldNotStart
    case readerFailed(Error?)
    case invalidAudioBuffer
    case invalidModelOutput

    var errorDescription: String? {
        switch self {
        case .modelMissing:
            String(localized: "混音模型缺失，无法分析")
        case .audioTrackMissing:
            String(localized: "找不到可分析的音频轨道")
        case .readerCouldNotStart:
            String(localized: "音频分析启动失败")
        case .readerFailed(let error):
            error?.localizedDescription
                ?? String(localized: "音频读取失败")
        case .invalidAudioBuffer:
            String(localized: "解码后的音频无效")
        case .invalidModelOutput:
            String(localized: "模型输出无效")
        }
    }
}

actor AutoMixAudioAnalyzer {
    private enum Region: Hashable {
        case head
        case tail(durationMilliseconds: Int)
        case window(startMilliseconds: Int)
    }

    private struct CacheKey: Hashable {
        let fileURL: URL
        let region: Region
    }

    private struct FullTrackCacheKey: Hashable {
        let fileURL: URL
        let durationMilliseconds: Int
    }

    private var cachedAnalyses: [CacheKey: AutoMixTrackAnalysis] = [:]
    private var cachedFullTrackAnalyses:
        [FullTrackCacheKey: AutoMixTrackAnalysis] = [:]
    /// FIFO eviction order for the two caches. They were
    /// unbounded and clearCache() has no caller: every song
    /// ever analyzed kept its segment + merged arrays
    /// (~0.6 MB per song) for the whole session — a slow
    /// memory climb across a long queue. The transition only
    /// ever needs the current pair.
    private var cachedOrder: [CacheKey] = []
    private var cachedFullTrackOrder: [FullTrackCacheKey] = []
    private var model: MLModel?
    private let featureExtractor: BeatNetFeatureExtractor?

    init() {
        // FFT setup failure must degrade to the fixed-crossfade
        // fallback (the coordinator treats a thrown analysis as
        // no analysis), never crash playback via try!.
        featureExtractor = try? BeatNetFeatureExtractor()
    }

    /// Analyze one local audio file end to end: 32-second segments in
    /// sequence, merged into a single 50 fps analysis.
    ///
    /// - Parameters:
    ///   - fileURL: the cached whole-song file
    ///     (`AudioCacheEntry.fileURL`). Network tracks must be downloaded
    ///     to a local file first — this analyzer never fetches remote URLs.
    ///   - duration: the track's duration in seconds.
    func analyze(
        fileURL: URL,
        duration: TimeInterval
    ) async throws -> AutoMixTrackAnalysis {
        // Metadata durations can be NaN/infinite (live streams,
        // bogus packet counts): Int(duration * 1000) below traps
        // on those. Cap at one hour — beyond that the segment
        // sweep and merged arrays are a memory/CPU peak for a
        // transition plan that only needs the seam regions.
        let duration = duration.isFinite
            ? min(max(duration, 0), 3_600)
            : 0
        let cacheKey = FullTrackCacheKey(
            fileURL: fileURL,
            durationMilliseconds: Int(
                (duration * 1_000).rounded()
            )
        )
        if let cached =
            cachedFullTrackAnalyses[cacheKey] {
            return cached
        }

        let windowDuration =
            BeatNetFeatureExtractor.windowDuration
        let segmentCount = max(
            Int(
                ceil(
                    max(duration, 0.1)
                        / windowDuration
                )
            ),
            1
        )
        var segments: [AutoMixTrackAnalysis] = []
        segments.reserveCapacity(segmentCount)

        for segmentIndex in 0..<segmentCount {
            try Task.checkCancellation()
            let startTime =
                Double(segmentIndex)
                    * windowDuration
            let region: Region =
                segmentIndex == 0
                ? .head
                : .window(
                    startMilliseconds: Int(
                        (startTime * 1_000)
                            .rounded()
                    )
                )
            segments.append(
                try await analyze(
                    fileURL: fileURL,
                    duration: duration,
                    region: region
                )
            )
        }

        let analysis = mergeFullTrackSegments(
            segments,
            duration: duration
        )
        cachedFullTrackAnalyses[cacheKey] =
            analysis
        cachedFullTrackOrder.append(cacheKey)
        while cachedFullTrackOrder.count > 6 {
            cachedFullTrackAnalyses[
                cachedFullTrackOrder.removeFirst()] = nil
        }
        return analysis
    }

    /// Analyze both sides of a hand-over concurrently.
    func analyzePair(
        outgoing: URL,
        incoming: URL,
        outgoingDuration: TimeInterval,
        incomingDuration: TimeInterval
    ) async throws -> AutoMixPairAnalysis {
        async let outgoingAnalysis = analyze(
            fileURL: outgoing,
            duration: outgoingDuration
        )
        async let incomingAnalysis = analyze(
            fileURL: incoming,
            duration: incomingDuration
        )
        return AutoMixPairAnalysis(
            outgoing: try await outgoingAnalysis,
            incoming: try await incomingAnalysis
        )
    }

    func clearCache() {
        cachedAnalyses.removeAll()
        cachedFullTrackAnalyses.removeAll()
        cachedOrder.removeAll()
        cachedFullTrackOrder.removeAll()
    }

    private func analyze(
        fileURL: URL,
        duration: TimeInterval,
        region: Region
    ) async throws -> AutoMixTrackAnalysis {
        let cacheKey = CacheKey(
            fileURL: fileURL,
            region: region
        )
        if let cached = cachedAnalyses[cacheKey] {
            return cached
        }

        let regionStart: TimeInterval
        switch region {
        case .head:
            regionStart = 0
        case .tail:
            regionStart = max(
                duration
                    - BeatNetFeatureExtractor.windowDuration,
                0
            )
        case .window(let startMilliseconds):
            regionStart =
                TimeInterval(startMilliseconds)
                    / 1_000
        }
        let samples = try await decodeSamples(
            from: fileURL,
            startTime: regionStart,
            duration: min(
                BeatNetFeatureExtractor.windowDuration,
                max(duration - regionStart, 0)
            )
        )
        try Task.checkCancellation()
        guard let featureExtractor else {
            throw AutoMixAnalysisError.invalidAudioBuffer
        }
        let features = featureExtractor.extract(from: samples)
        // No weights / unusable model output: fall back to the
        // envelope tier instead of failing the whole analysis. The
        // envelope estimate is measured from the same features; no
        // beat grid is invented.
        guard let activations = try? predict(features.values) else {
            let estimate = AutoMixEnvelopeAnalyzer.estimate(
                energy: features.normalizedEnergy)
            let analysis = AutoMixTrackAnalysis(
                bpm: estimate?.bpm ?? 0,
                confidence: estimate?.confidence ?? 0,
                beats: [],
                downbeats: [],
                regionStart: regionStart,
                normalizedEnergy: features.normalizedEnergy,
                loudnessDecibels: features.loudnessDecibels,
                lowFrequencyRatios: features.lowFrequencyRatios,
                midFrequencyRatios: features.midFrequencyRatios,
                highFrequencyRatios: features.highFrequencyRatios,
                spectralNovelty: features.spectralNovelty,
                featureStatistics: BeatNetFeatureStatistics(values: features.values),
                finalAllZeroSegmentCount: 0,
                analyzedSegmentCount: 1,
                source: .envelope
            )
            storeSegment(analysis, for: cacheKey)
            return analysis
        }
        let analysis = BeatNetTemporalDecoder.decode(
            activations: activations,
            energy: features.normalizedEnergy,
            loudnessDecibels:
                features.loudnessDecibels,
            lowFrequencyRatios:
                features.lowFrequencyRatios,
            midFrequencyRatios:
                features.midFrequencyRatios,
            highFrequencyRatios:
                features.highFrequencyRatios,
            spectralNovelty:
                features.spectralNovelty,
            featureStatistics:
                BeatNetFeatureStatistics(
                    values: features.values
                ),
            finalAllZeroSegmentCount:
                outputIsAllZero(activations)
                    ? 1
                    : 0,
            analyzedSegmentCount: 1,
            regionStart: regionStart
        )
        storeSegment(analysis, for: cacheKey)
        return analysis
    }

    private func storeSegment(
        _ analysis: AutoMixTrackAnalysis,
        for cacheKey: CacheKey
    ) {
        if cachedAnalyses[cacheKey] == nil {
            cachedOrder.append(cacheKey)
        }
        cachedAnalyses[cacheKey] = analysis
        while cachedOrder.count > 24 {
            cachedAnalyses[cachedOrder.removeFirst()] = nil
        }
    }

    private func mergeFullTrackSegments(
        _ segments: [AutoMixTrackAnalysis],
        duration: TimeInterval
    ) -> AutoMixTrackAnalysis {
        let framesPerSecond = 50.0
        let frameCount = max(
            Int(
                ceil(
                    max(duration, 0.02)
                        * framesPerSecond
                )
            ),
            1
        )
        var energy = Array(
            repeating: Float.zero,
            count: frameCount
        )
        var loudnessDecibels = Array(
            repeating: Float(-120),
            count: frameCount
        )
        var lowFrequencyRatios = energy
        var midFrequencyRatios = energy
        var highFrequencyRatios = energy
        var spectralNovelty = energy
        var beats: [TimeInterval] = []
        var downbeats: [TimeInterval] = []
        var bpmWeightedSum = 0.0
        var bpmWeight = 0.0
        var confidenceWeightedSum = 0.0
        var confidenceWeight = 0.0

        for segment in segments {
            let startFrame = Int(
                (
                    segment.regionStart
                        * framesPerSecond
                ).rounded()
            )
            copy(
                segment.normalizedEnergy,
                into: &energy,
                at: startFrame
            )
            copy(
                segment.loudnessDecibels,
                into: &loudnessDecibels,
                at: startFrame
            )
            copy(
                segment.lowFrequencyRatios,
                into: &lowFrequencyRatios,
                at: startFrame
            )
            copy(
                segment.midFrequencyRatios,
                into: &midFrequencyRatios,
                at: startFrame
            )
            copy(
                segment.highFrequencyRatios,
                into: &highFrequencyRatios,
                at: startFrame
            )
            copy(
                segment.spectralNovelty,
                into: &spectralNovelty,
                at: startFrame
            )
            let segmentEnd = min(
                segment.regionStart
                    + BeatNetFeatureExtractor
                        .windowDuration,
                duration
            )
            beats.append(
                contentsOf:
                    segment.beats.filter {
                        $0 >= segment.regionStart
                            && $0 < segmentEnd
                    }
            )
            downbeats.append(
                contentsOf:
                    segment.downbeats.filter {
                        $0 >= segment.regionStart
                            && $0 < segmentEnd
                    }
            )

            let coveredDuration = max(
                segmentEnd - segment.regionStart,
                0
            )
            let confidence =
                min(max(segment.confidence, 0), 1)
            let localBPMWeight =
                coveredDuration
                    * (0.25 + confidence * 0.75)
            bpmWeightedSum +=
                segment.bpm * localBPMWeight
            bpmWeight += localBPMWeight
            confidenceWeightedSum +=
                confidence * coveredDuration
            confidenceWeight += coveredDuration
        }

        return AutoMixTrackAnalysis(
            bpm:
                bpmWeight > 0
                ? bpmWeightedSum / bpmWeight
                : segments.first?.bpm ?? 120,
            confidence:
                confidenceWeight > 0
                ? confidenceWeightedSum
                    / confidenceWeight
                : segments.first?.confidence ?? 0,
            beats: beats.sorted(),
            downbeats: downbeats.sorted(),
            regionStart: 0,
            normalizedEnergy: energy,
            loudnessDecibels:
                loudnessDecibels,
            lowFrequencyRatios:
                lowFrequencyRatios,
            midFrequencyRatios:
                midFrequencyRatios,
            highFrequencyRatios:
                highFrequencyRatios,
            spectralNovelty:
                spectralNovelty,
            featureStatistics:
                BeatNetFeatureStatistics(
                    merging:
                        segments.map(
                            \.featureStatistics
                        )
                ),
            finalAllZeroSegmentCount:
                segments.reduce(0) {
                    $0
                        + $1
                            .finalAllZeroSegmentCount
                },
            analyzedSegmentCount:
                segments.reduce(0) {
                    $0 + $1.analyzedSegmentCount
                },
            source: segments.allSatisfy { $0.source == .beatNet }
                ? .beatNet : .envelope
        )
    }

    private func copy(
        _ source: [Float],
        into destination: inout [Float],
        at startIndex: Int
    ) {
        guard startIndex >= 0,
              startIndex < destination.count else {
            return
        }
        let count = min(
            source.count,
            destination.count - startIndex
        )
        guard count > 0 else {
            return
        }
        destination.replaceSubrange(
            startIndex..<(startIndex + count),
            with: source.prefix(count)
        )
    }

    private func loadModel() throws -> MLModel {
        if let model {
            return model
        }
        guard let modelURL = Bundle.module.url(
            forResource: "BeatNetBDA",
            withExtension: "mlmodelc"
        ) else {
            throw AutoMixAnalysisError.modelMissing
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let loadedModel = try MLModel(
            contentsOf: modelURL,
            configuration: configuration
        )
        model = loadedModel
        return loadedModel
    }

    private func predict(
        _ features: [Float]
    ) throws -> [
        (beat: Float, downbeat: Float)
    ] {
        let expectedCount =
            BeatNetFeatureExtractor.frameCount
                * BeatNetFeatureExtractor.featureCount
        guard features.count == expectedCount else {
            throw AutoMixAnalysisError.invalidModelOutput
        }
        let input = try MLMultiArray(
            shape: [
                1,
                NSNumber(value: BeatNetFeatureExtractor.frameCount),
                NSNumber(value: BeatNetFeatureExtractor.featureCount),
            ],
            dataType: .float32
        )
        let inputPointer = input.dataPointer.bindMemory(
            to: Float.self,
            capacity: expectedCount
        )
        features.withUnsafeBufferPointer { featuresPointer in
            guard let baseAddress = featuresPointer.baseAddress else {
                return
            }
            inputPointer.update(
                from: baseAddress,
                count: expectedCount
            )
        }
        let provider = try MLDictionaryFeatureProvider(
            dictionary: ["features": input]
        )
        return try activations(
            from: loadModel(),
            provider: provider
        )
    }

    private func activations(
        from model: MLModel,
        provider: MLFeatureProvider
    ) throws -> [
        (beat: Float, downbeat: Float)
    ] {
        let prediction = try model.prediction(
            from: provider
        )
        guard let output = prediction.featureValue(
            for: "activations"
        )?.multiArrayValue,
              output.shape.map(\.intValue)
                == [
                    1,
                    BeatNetFeatureExtractor
                        .frameCount,
                    2,
                ] else {
            throw AutoMixAnalysisError.invalidModelOutput
        }
        var activations: [(Float, Float)] = []
        activations.reserveCapacity(
            BeatNetFeatureExtractor.frameCount
        )
        for frame in 0..<BeatNetFeatureExtractor.frameCount {
            let beat = output[
                [
                    0,
                    NSNumber(value: frame),
                    0,
                ]
            ].floatValue
            let downbeat = output[
                [
                    0,
                    NSNumber(value: frame),
                    1,
                ]
            ].floatValue
            activations.append((beat, downbeat))
        }
        return activations
    }

    private func outputIsAllZero(
        _ activations: [
            (beat: Float, downbeat: Float)
        ]
    ) -> Bool {
        !activations.contains { activation in
            (
                activation.beat.isFinite
                    && activation.beat > 0
            )
                || (
                    activation.downbeat.isFinite
                        && activation.downbeat > 0
                )
        }
    }

    private func decodeSamples(
        from url: URL,
        startTime: TimeInterval,
        duration: TimeInterval
    ) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(
            withMediaType: .audio
        )
        guard let track = tracks.first else {
            throw AutoMixAnalysisError.audioTrackMissing
        }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: CMTime(
                seconds: max(startTime, 0),
                preferredTimescale: 600
            ),
            duration: CMTime(
                seconds: max(duration, 0.1),
                preferredTimescale: 600
            )
        )
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey:
                    Double(BeatNetFeatureExtractor.sampleRate),
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
        )
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw AutoMixAnalysisError.invalidAudioBuffer
        }
        reader.add(output)
        guard reader.startReading() else {
            throw AutoMixAnalysisError.readerCouldNotStart
        }
        defer {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }

        let maximumSampleCount =
            BeatNetFeatureExtractor.sampleRate
                * Int(BeatNetFeatureExtractor.windowDuration)
        var samples: [Float] = []
        samples.reserveCapacity(maximumSampleCount)
        while reader.status == .reading,
              samples.count < maximumSampleCount {
            try Task.checkCancellation()
            guard let sampleBuffer =
                output.copyNextSampleBuffer() else {
                break
            }
            // Invalidate per iteration, not via defer: defer in a
            // loop body runs at function exit, so every sample
            // buffer of the 32 s window stayed alive (and the
            // reader's buffer pool stayed checked out) until the
            // whole decode finished.
            guard let blockBuffer =
                CMSampleBufferGetDataBuffer(sampleBuffer) else {
                CMSampleBufferInvalidate(sampleBuffer)
                continue
            }
            var lengthAtOffset = 0
            var totalLength = 0
            var dataPointer: UnsafeMutablePointer<Int8>?
            let status = CMBlockBufferGetDataPointer(
                blockBuffer,
                atOffset: 0,
                lengthAtOffsetOut: &lengthAtOffset,
                totalLengthOut: &totalLength,
                dataPointerOut: &dataPointer
            )
            guard status == kCMBlockBufferNoErr,
                  let dataPointer else {
                CMSampleBufferInvalidate(sampleBuffer)
                throw AutoMixAnalysisError.invalidAudioBuffer
            }
            // lengthAtOffset is the contiguous run at dataPointer;
            // totalLength can exceed it for a non-contiguous
            // block buffer, and reading totalLength floats from
            // dataPointer walks off the end of the chunk.
            let availableCount =
                min(lengthAtOffset, totalLength)
                / MemoryLayout<Float>.stride
            let remainingCount =
                maximumSampleCount - samples.count
            let count = min(availableCount, remainingCount)
            let floats = UnsafeRawPointer(dataPointer)
                .assumingMemoryBound(to: Float.self)
            samples.append(
                contentsOf: UnsafeBufferPointer(
                    start: floats,
                    count: count
                )
            )
            CMSampleBufferInvalidate(sampleBuffer)
        }
        try Task.checkCancellation()
        if reader.status == .cancelled {
            throw CancellationError()
        }
        if reader.status == .failed {
            throw AutoMixAnalysisError.readerFailed(
                reader.error
            )
        }
        guard !samples.isEmpty else {
            throw AutoMixAnalysisError.invalidAudioBuffer
        }
        return samples
    }
}

nonisolated private enum BeatNetTemporalDecoder {
    private static let framesPerSecond = 50.0

    static func decode(
        activations: [(beat: Float, downbeat: Float)],
        energy: [Float],
        loudnessDecibels: [Float],
        lowFrequencyRatios: [Float],
        midFrequencyRatios: [Float],
        highFrequencyRatios: [Float],
        spectralNovelty: [Float],
        featureStatistics: BeatNetFeatureStatistics,
        finalAllZeroSegmentCount: Int,
        analyzedSegmentCount: Int,
        regionStart: TimeInterval
    ) -> AutoMixTrackAnalysis {
        let beatActivations = activations.map(\.beat)
        let downbeatActivations = activations.map(\.downbeat)
        let lagRange = 12...55
        let correlationScores = lagRange.map { lag in
            autocorrelation(
                values: beatActivations,
                lag: lag
            )
        }
        var bestLag = lagRange.lowerBound
        var bestScore: Float = -.infinity
        for (offset, score) in correlationScores.enumerated()
        where score > bestScore {
            bestScore = score
            bestLag = lagRange.lowerBound + offset
        }
        bestLag = correctedLag(
            bestLag,
            scores: correlationScores,
            lagRange: lagRange
        )

        let phase = strongestPhase(
            values: beatActivations,
            period: bestLag
        )
        let beatFrames = refinedBeatFrames(
            values: beatActivations,
            phase: phase,
            period: bestLag
        )
        let downbeatPhase = strongestDownbeatPhase(
            values: downbeatActivations,
            beatFrames: beatFrames
        )
        let downbeatFrames = beatFrames.enumerated()
            .compactMap { index, frame in
                index % 4 == downbeatPhase ? frame : nil
            }
        let confidence = confidence(
            beatActivations: beatActivations,
            downbeatActivations: downbeatActivations,
            beatFrames: beatFrames,
            downbeatFrames: downbeatFrames,
            correlationScore: bestScore
        )
        return AutoMixTrackAnalysis(
            bpm: framesPerSecond * 60 / Double(bestLag),
            confidence: confidence,
            beats: beatFrames.map {
                regionStart + Double($0) / framesPerSecond
            },
            downbeats: downbeatFrames.map {
                regionStart + Double($0) / framesPerSecond
            },
            regionStart: regionStart,
            normalizedEnergy: energy,
            loudnessDecibels:
                loudnessDecibels,
            lowFrequencyRatios:
                lowFrequencyRatios,
            midFrequencyRatios:
                midFrequencyRatios,
            highFrequencyRatios:
                highFrequencyRatios,
            spectralNovelty:
                spectralNovelty,
            featureStatistics:
                featureStatistics,
            finalAllZeroSegmentCount:
                finalAllZeroSegmentCount,
            analyzedSegmentCount:
                analyzedSegmentCount
        )
    }

    private static func autocorrelation(
        values: [Float],
        lag: Int
    ) -> Float {
        guard values.count > lag else { return 0 }
        var numerator: Float = 0
        var leftEnergy: Float = 0
        var rightEnergy: Float = 0
        for index in lag..<values.count {
            let left = values[index]
            let right = values[index - lag]
            numerator += left * right
            leftEnergy += left * left
            rightEnergy += right * right
        }
        return numerator
            / max(
                sqrt(leftEnergy * rightEnergy),
                .leastNonzeroMagnitude
            )
    }

    private static func correctedLag(
        _ lag: Int,
        scores: [Float],
        lagRange: ClosedRange<Int>
    ) -> Int {
        let bpm = framesPerSecond * 60 / Double(lag)
        if bpm > 180 {
            let slowerLag = lag * 2
            if lagRange.contains(slowerLag),
               score(
                   for: slowerLag,
                   scores: scores,
                   lagRange: lagRange
               ) >= score(
                   for: lag,
                   scores: scores,
                   lagRange: lagRange
               ) * 0.86 {
                return slowerLag
            }
        } else if bpm < 75 {
            let fasterLag = lag / 2
            if lagRange.contains(fasterLag),
               score(
                   for: fasterLag,
                   scores: scores,
                   lagRange: lagRange
               ) >= score(
                   for: lag,
                   scores: scores,
                   lagRange: lagRange
               ) * 0.9 {
                return fasterLag
            }
        }
        return lag
    }

    private static func score(
        for lag: Int,
        scores: [Float],
        lagRange: ClosedRange<Int>
    ) -> Float {
        scores[lag - lagRange.lowerBound]
    }

    private static func strongestPhase(
        values: [Float],
        period: Int
    ) -> Int {
        var bestPhase = 0
        var bestScore: Float = -.infinity
        for phase in 0..<period {
            var score: Float = 0
            var frame = phase
            while frame < values.count {
                score += values[frame]
                frame += period
            }
            if score > bestScore {
                bestScore = score
                bestPhase = phase
            }
        }
        return bestPhase
    }

    private static func refinedBeatFrames(
        values: [Float],
        phase: Int,
        period: Int
    ) -> [Int] {
        var frames: [Int] = []
        var nominalFrame = phase
        while nominalFrame < values.count {
            let lowerBound = max(nominalFrame - 2, 0)
            let upperBound = min(
                nominalFrame + 2,
                values.count - 1
            )
            let range = lowerBound...upperBound
            if let frame = range.max(
                by: { values[$0] < values[$1] }
            ), frames.last != frame {
                frames.append(frame)
            }
            nominalFrame += period
        }
        return frames
    }

    private static func strongestDownbeatPhase(
        values: [Float],
        beatFrames: [Int]
    ) -> Int {
        guard !beatFrames.isEmpty else { return 0 }
        return (0..<4).max { left, right in
            let leftScore = stride(
                from: left,
                to: beatFrames.count,
                by: 4
            ).reduce(Float.zero) {
                $0 + values[beatFrames[$1]]
            }
            let rightScore = stride(
                from: right,
                to: beatFrames.count,
                by: 4
            ).reduce(Float.zero) {
                $0 + values[beatFrames[$1]]
            }
            return leftScore < rightScore
        } ?? 0
    }

    private static func confidence(
        beatActivations: [Float],
        downbeatActivations: [Float],
        beatFrames: [Int],
        downbeatFrames: [Int],
        correlationScore: Float
    ) -> Double {
        let background = beatActivations.reduce(0, +)
            / Float(max(beatActivations.count, 1))
        let beatMean = beatFrames.reduce(Float.zero) {
            $0 + beatActivations[$1]
        } / Float(max(beatFrames.count, 1))
        let downbeatMean = downbeatFrames.reduce(Float.zero) {
            $0 + downbeatActivations[$1]
        } / Float(max(downbeatFrames.count, 1))
        let contrast = max(
            (beatMean - background)
                / max(1 - background, 0.01),
            0
        )
        let value =
            contrast * 0.5
            + max(correlationScore, 0) * 0.35
            + downbeatMean * 0.15
        return Double(min(max(value, 0), 1))
    }
}
