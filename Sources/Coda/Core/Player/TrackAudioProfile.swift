import AVFoundation
import Foundation

/// Measured facts about one track's audio, read from the cached
/// file on disk: waveform peaks for the scrubber, integrated RMS
/// loudness for gain trim, and head/tail silence bounds for
/// skip-silence. Everything here is measured, never estimated —
/// when there is no cached file there is no profile, and callers
/// fall back to the plain progress bar / unity gain / no skip.
struct TrackAudioProfile: Sendable {
    /// Normalised peak per bucket (0...1), evenly spaced.
    let peaks: [Float]
    /// Integrated RMS level in dBFS over the whole track.
    let rmsDecibels: Double
    /// End of leading silence (seconds); 0 when the track starts loud.
    let headSilenceEnd: TimeInterval
    /// Start of trailing silence (seconds); nil when it ends loud.
    let tailSilenceStart: TimeInterval?
    let duration: TimeInterval

    /// Gain multiplier that moves this track toward the house
    /// loudness target. Attenuate freely, boost at most +3 dB —
    /// the same guard rails as the macOS loudness compensation.
    var loudnessTrim: Float {
        let target = -14.0
        let trimDB = min(max(target - rmsDecibels, -12), 3)
        return Float(pow(10, trimDB / 20))
    }
}

/// Computes and caches `TrackAudioProfile`s from cached audio
/// files. One analysis at a time; results keyed by track id.
actor TrackAudioProfiler {
    static let shared = TrackAudioProfiler()

    private var cache: [Int: TrackAudioProfile] = [:]
    private var inFlight: [Int: Task<TrackAudioProfile?, Never>] = [:]

    func profile(trackID: Int) async -> TrackAudioProfile? {
        if let cached = cache[trackID] { return cached }
        if let task = inFlight[trackID] { return await task.value }
        guard let entry = try? await AudioCache.shared
            .fallbackEntry(for: trackID) else { return nil }
        let fileURL = entry.fileURL
        let task = Task<TrackAudioProfile?, Never> {
            await Self.analyze(fileURL: fileURL)
        }
        inFlight[trackID] = task
        let result = await task.value
        inFlight[trackID] = nil
        if let result {
            if cache.count >= 24 { cache.removeAll() }
            cache[trackID] = result
        }
        return result
    }

    /// Decodes the file once, bucketing peaks (120 buckets),
    /// accumulating RMS, and tracking 0.1 s windows under the
    /// silence threshold at both ends.
    private static func analyze(fileURL: URL) async -> TrackAudioProfile? {
        let asset = AVURLAsset(url: fileURL)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let durationValue = try? await asset.load(.duration) else {
            return nil
        }
        let duration = CMTimeGetSeconds(durationValue)
        guard duration.isFinite, duration > 1 else { return nil }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
        ]
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        let bucketCount = 120
        var peaks = [Float](repeating: 0, count: bucketCount)
        var sumSquares = 0.0
        var sampleCount = 0
        // Silence windows: 0.1 s of frames; threshold -45 dBFS RMS.
        let silenceThreshold: Float = 0.0056
        var windowPeak: Float = 0
        var windowFrames = 0
        var windows: [Float] = []
        var sampleRate = 44_100.0
        var channels = 2

        while reader.status == .reading {
            guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
            if let format = CMSampleBufferGetFormatDescription(sampleBuffer),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format) {
                sampleRate = asbd.pointee.mSampleRate
                channels = max(Int(asbd.pointee.mChannelsPerFrame), 1)
            }
            let presentation = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let startTime = CMTimeGetSeconds(presentation)
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                continue
            }
            var length = 0
            var dataPointer: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(
                blockBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                totalLengthOut: &length, dataPointerOut: &dataPointer) == noErr,
                  let dataPointer, length >= MemoryLayout<Float>.size else {
                continue
            }
            let floatCount = length / MemoryLayout<Float>.size
            let samples = UnsafeRawPointer(dataPointer)
                .bindMemory(to: Float.self, capacity: floatCount)
            let frames = floatCount / channels
            let windowSize = max(Int(sampleRate * 0.1), 1)
            for frame in 0..<frames {
                var peak: Float = 0
                for channel in 0..<channels {
                    let value = abs(samples[frame * channels + channel])
                    peak = max(peak, value)
                    sumSquares += Double(value * value)
                    sampleCount += 1
                }
                let time = startTime + Double(frame) / sampleRate
                let bucket = min(max(Int(time / duration * Double(bucketCount)), 0),
                                 bucketCount - 1)
                peaks[bucket] = max(peaks[bucket], peak)
                windowPeak = max(windowPeak, peak)
                windowFrames += 1
                if windowFrames >= windowSize {
                    windows.append(windowPeak)
                    windowPeak = 0
                    windowFrames = 0
                }
            }
        }
        guard reader.status == .completed, sampleCount > 0 else { return nil }
        if windowFrames > 0 { windows.append(windowPeak) }

        let maxPeak = peaks.max() ?? 0
        guard maxPeak > 0 else { return nil }
        let normalized = peaks.map { $0 / maxPeak }
        let rms = sqrt(sumSquares / Double(sampleCount))
        let rmsDB = rms > 0 ? 20 * log10(rms) : -60

        var headEnd: TimeInterval = 0
        for (index, peak) in windows.enumerated() {
            if peak >= silenceThreshold { break }
            headEnd = Double(index + 1) * 0.1
        }
        // Only call it head silence when it is a real intro gap,
        // not the first quiet note of the song. A "gap" covering
        // half the track means the whole file is near-silent
        // (or mismeasured) — never skip half a song on that.
        if headEnd < 1.5 || headEnd >= duration / 2 { headEnd = 0 }
        var tailStart: TimeInterval?
        var tailWindows = 0
        for peak in windows.reversed() {
            if peak >= silenceThreshold { break }
            tailWindows += 1
        }
        if tailWindows >= 15 {
            let start = max(duration - Double(tailWindows) * 0.1, 0)
            // Same half-track guard as the head: an all-quiet
            // file must not advance to the next song at 0:00.
            if start > duration / 2 { tailStart = start }
        }

        return TrackAudioProfile(
            peaks: normalized,
            rmsDecibels: rmsDB,
            headSilenceEnd: headEnd,
            tailSilenceStart: tailStart,
            duration: duration)
    }
}
