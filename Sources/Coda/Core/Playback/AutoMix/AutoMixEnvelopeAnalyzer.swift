import Foundation

/// Envelope-only tempo estimate: the middle tier of the transition
/// ladder (BeatNet → envelope → fixed crossfade).
///
/// Architecture borrowed from Android players' fallback chains (see
/// ThirdPartyNotices): when the BeatNet model is unavailable or its
/// confidence is too low, the energy envelope still carries a usable
/// pulse. This is an independent implementation — onset envelope
/// (positive energy differences) plus autocorrelation over the
/// 60–180 BPM lag range. It never invents beat positions: it only
/// reports a tempo and how periodic the envelope actually is, and
/// the planner uses it for splice-point choice and a ±6% rate trim.
nonisolated enum AutoMixEnvelopeAnalyzer {
    struct Estimate: Equatable, Sendable {
        let bpm: Double
        /// 0...1 periodicity strength of the onset envelope.
        let confidence: Double
    }

    /// Confidence below this downgrades to the next tier.
    static let minimumConfidence = 0.35
    /// Rate trim is only allowed when the BPM gap fits in ±6%.
    static let maximumRateAdjustment = 0.06

    /// `energy` is the 50 fps normalized-energy series the feature
    /// extractor already produces, so this tier costs no extra decode.
    static func estimate(energy: [Float], framesPerSecond: Double = 50) -> Estimate? {
        guard energy.count > Int(framesPerSecond * 4) else { return nil }
        var onset = [Float](repeating: 0, count: energy.count)
        for index in 1..<energy.count {
            onset[index] = max(energy[index] - energy[index - 1], 0)
        }
        let mean = onset.reduce(0, +) / Float(onset.count)
        guard mean > 0 else { return nil }
        let centered = onset.map { $0 - mean }
        // 60...180 BPM at 50 fps is a lag of 17...50 frames.
        let lagRange = Int(framesPerSecond * 60 / 180)...Int(framesPerSecond)
        var bestLag = lagRange.lowerBound
        var bestScore: Float = -.infinity
        var scores: [Float] = []
        for lag in lagRange {
            let score = autocorrelation(centered, lag: lag)
            scores.append(score)
            if score > bestScore {
                bestScore = score
                bestLag = lag
            }
        }
        // A flat score curve means no real pulse; confidence is the
        // peak's margin over the median lag score.
        let sorted = scores.sorted()
        let median = sorted[sorted.count / 2]
        let confidence = min(max(Double(bestScore - median), 0), 1)
        return Estimate(
            bpm: framesPerSecond * 60 / Double(bestLag),
            confidence: confidence
        )
    }

    private static func autocorrelation(_ values: [Float], lag: Int) -> Float {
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
        return numerator / max(sqrt(leftEnergy * rightEnergy), .leastNonzeroMagnitude)
    }

    /// Quietest splice start: the 1-second window with the lowest mean
    /// energy whose start lies in `range` (seconds, 50 fps series).
    /// Returns nil when the series does not cover the range.
    static func quietestStart(
        energy: [Float],
        regionStart: TimeInterval,
        range: ClosedRange<TimeInterval>,
        framesPerSecond: Double = 50
    ) -> TimeInterval? {
        // Non-finite range/region (bogus duration metadata)
        // traps in Int(...); clamp frame math to the series.
        guard regionStart.isFinite, range.lowerBound.isFinite,
              range.upperBound.isFinite, framesPerSecond.isFinite,
              framesPerSecond > 0 else { return nil }
        let window = Int(framesPerSecond)
        func frame(at time: TimeInterval) -> Int {
            let raw = (time - regionStart) * framesPerSecond
            return Int(min(max(raw, 0), Double(energy.count)))
        }
        let firstFrame = frame(at: range.lowerBound)
        let lastFrame = min(frame(at: range.upperBound),
                            energy.count - window)
        guard lastFrame >= firstFrame, window > 0 else { return nil }
        var bestFrame = firstFrame
        var bestMean = Float.greatestFiniteMagnitude
        var sum = energy[firstFrame..<(firstFrame + window)].reduce(0, +)
        var frame = firstFrame
        while frame <= lastFrame {
            let mean = sum / Float(window)
            if mean < bestMean {
                bestMean = mean
                bestFrame = frame
            }
            if frame == lastFrame { break }
            sum -= energy[frame]
            sum += energy[frame + window]
            frame += 1
        }
        return regionStart + Double(bestFrame) / framesPerSecond
    }

    /// First moment the envelope rises above `threshold` within
    /// `limit` seconds — where a quiet intro actually starts.
    static func firstAudibleTime(
        energy: [Float],
        regionStart: TimeInterval,
        limit: TimeInterval = 15,
        threshold: Float = 0.15,
        framesPerSecond: Double = 50
    ) -> TimeInterval? {
        guard limit.isFinite, framesPerSecond.isFinite,
              framesPerSecond > 0 else { return nil }
        let frames = min(energy.count,
                         max(Int(min(limit * framesPerSecond, Double(energy.count))), 0))
        guard frames > 0 else { return nil }
        for frame in 0..<frames where energy[frame] >= threshold {
            return regionStart + Double(frame) / framesPerSecond
        }
        return nil
    }
}
