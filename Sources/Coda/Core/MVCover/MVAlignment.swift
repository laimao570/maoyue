import Foundation
#if os(iOS)
import AVFoundation
#endif

/// Per-song MV↔song alignment (2026-12-27).
///
/// An official MV is rarely the song file with pictures: it may
/// carry a story/title head before the music starts, silent
/// credits after it ends, or a trimmed intro. Playing the MV at
/// the song's raw position therefore puts its burned-in subtitles
/// seconds away from the sung lyric (reported on AGA《孤雏》at
/// 0:56). Every song is calibrated the same way, from measured
/// facts only:
///
/// - MV duration vs song duration (the total head+tail surplus),
/// - the MV audio track's own music onset/end (silent or
///   near-silent title head / credits tail measured from the
///   downloaded file, see `MVAlignmentAnalyzer`),
/// - the first lyric's timestamp (the vocal cannot start before
///   the MV does, and a shortened MV usually lost intro).
///
/// The result is one offset: `mvPosition = songPosition + offset`.
/// Anything implausible — missing durations, a wildly different
/// length, candidates that contradict the duration surplus —
/// falls back to offset 0, i.e. today's behaviour, never a guess.
struct MVAlignmentInput: Equatable, Sendable {
    var mvDuration: TimeInterval
    var songDuration: TimeInterval
    /// First sung line in song time; nil until lyrics load.
    var firstLyricTime: TimeInterval?
    /// First sustained music-level audio in the MV file.
    var audioOnset: TimeInterval?
    /// Last sustained music-level audio in the MV file.
    var audioEnd: TimeInterval?
}

enum MVAlignment {
    /// A head/tail shorter than this is encoding padding, not a
    /// title sequence or credits.
    private static let meaningfulSilence: TimeInterval = 0.8
    /// Beyond this the two files are not the same performance in
    /// any useful sense; do not try to align them.
    private static let maximumSurplus: TimeInterval = 120
    private static let offsetRange: ClosedRange<TimeInterval> = -60...90

    static func offset(for input: MVAlignmentInput) -> TimeInterval {
        let mv = input.mvDuration
        let song = input.songDuration
        guard mv.isFinite, song.isFinite, mv >= 20, song >= 20,
              (0.4...2.5).contains(mv / song) else { return 0 }
        let surplus = mv - song
        guard abs(surplus) <= maximumSurplus else { return 0 }

        let onset = valid(input.audioOnset, within: mv)
        let end = valid(input.audioEnd, within: mv)
        // A silent/title head: the music itself starts at `onset`,
        // the song's music starts at ~0, so the head is the offset.
        let headCandidate = onset.flatMap {
            $0 >= meaningfulSilence ? $0 : nil
        }
        // Silent credits: the music ends at `end`, which is the
        // song's end shifted by the offset.
        let tailCandidate = end.flatMap {
            mv - $0 >= meaningfulSilence ? $0 - song : nil
        }

        var candidate: TimeInterval?
        switch (headCandidate, tailCandidate) {
        case let (head?, tail?):
            if abs(head - tail) <= 2 {
                candidate = (head + tail) / 2
            } else if head <= surplus + 15 {
                // Disagreement means one end is polluted (dialogue
                // over the head, or a reprise under the credits).
                // The head is measured at music level and is the
                // direct quantity, so it wins while it stays
                // consistent with the total surplus.
                candidate = head
            } else {
                candidate = tail
            }
        case let (head?, nil):
            candidate = head
        case let (nil, tail?):
            candidate = tail
        case (nil, nil):
            candidate = durationOnlyOffset(surplus: surplus,
                                           firstLyricTime: input.firstLyricTime)
        }

        guard var offset = candidate, offset.isFinite,
              offsetRange.contains(offset) else { return 0 }
        // The offset cannot claim far more head than the surplus
        // plus a plausible trimmed outro, nor far less than the
        // surplus minus a plausible credits tail.
        guard offset <= surplus + 30, offset >= surplus - 90 else { return 0 }
        if let firstLyric = valid(input.firstLyricTime, within: song) {
            // The first vocal must land inside the MV.
            guard firstLyric + offset <= mv - 1 else { return 0 }
            offset = max(offset, -firstLyric)
        }
        // Sub-frame precision is noise; keep seeks stable.
        return (offset * 20).rounded() / 20
    }

    /// No measured silence at either end. Equal lengths need no
    /// offset. A shorter MV with a long song intro lost that
    /// intro (it starts near the vocal), so the whole deficit is
    /// the offset, bounded by the intro length. A longer MV with
    /// sound at both ends (dialogue head, music under credits)
    /// cannot be split from durations alone — offset 0 rather
    /// than a fabricated split.
    private static func durationOnlyOffset(surplus: TimeInterval,
                                           firstLyricTime: TimeInterval?)
        -> TimeInterval {
        if abs(surplus) <= 1.5 { return 0 }
        guard surplus < -1.5, let firstLyric = firstLyricTime,
              firstLyric.isFinite, firstLyric > 1.5 else { return 0 }
        return max(surplus, -firstLyric)
    }

    private static func valid(_ value: TimeInterval?,
                              within duration: TimeInterval) -> TimeInterval? {
        guard let value, value.isFinite, value >= 0, value <= duration
        else { return nil }
        return value
    }

    static func mvPosition(songPosition: TimeInterval,
                           offset: TimeInterval) -> TimeInterval {
        songPosition + offset
    }

    static func songPosition(mvPosition: TimeInterval,
                             offset: TimeInterval) -> TimeInterval {
        max(0, mvPosition - offset)
    }
}

#if os(iOS)
/// Measures where the music actually starts and ends inside a
/// downloaded MV file, from its audio track: RMS level in 0.1s
/// windows, music-level threshold relative to the file's own
/// peak, sustained so a door slam or a word of dialogue over a
/// silent title does not count as the song starting. Results are
/// cached per file (name + size) so a song is analysed once;
/// analysis runs off the main actor and never blocks playback —
/// the offset simply refines (and the MV re-seeks) when it lands.
enum MVAlignmentAnalyzer {
    struct Bounds: Equatable, Sendable {
        var onset: TimeInterval
        var end: TimeInterval
    }

    private static let cachePrefix = "mvAlignment.bounds."
    private static let lock = NSLock()
    private static var inflight: [String: Task<Bounds?, Never>] = [:]

    private static func cacheKey(for url: URL) -> String {
        let size = (try? FileManager.default.attributesOfItem(
            atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        return cachePrefix + url.lastPathComponent + "." + String(size)
    }

    /// Synchronous cache hit, so a returning song is aligned from
    /// the first frame instead of jumping once analysis lands.
    static func cachedBounds(for url: URL) -> Bounds? {
        guard let values = UserDefaults.standard
            .array(forKey: cacheKey(for: url)) as? [Double],
              values.count == 2 else { return nil }
        return Bounds(onset: values[0], end: values[1])
    }

    static func bounds(for url: URL) async -> Bounds? {
        if let cached = cachedBounds(for: url) { return cached }
        let key = cacheKey(for: url)
        let task: Task<Bounds?, Never> = {
            lock.lock()
            defer { lock.unlock() }
            if let existing = inflight[key] { return existing }
            let created = Task.detached(priority: .utility) {
                await measure(url: url)
            }
            inflight[key] = created
            return created
        }()
        let result = await task.value
        lock.lock()
        inflight[key] = nil
        lock.unlock()
        if let result {
            UserDefaults.standard.set([result.onset, result.end], forKey: key)
        }
        return result
    }

    private static func measure(url: URL) async -> Bounds? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderAudioMixOutput(
            audioTracks: [track],
            audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 8_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        defer { reader.cancelReading() }

        // RMS per 0.1s window (800 samples at 8kHz mono).
        let windowSamples = 800
        var windows: [Float] = []
        var sumSquares = 0.0
        var inWindow = 0
        while let sample = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            guard length >= 2 else { continue }
            var bytes = [UInt8](repeating: 0, count: length)
            guard CMBlockBufferCopyDataBytes(
                block, atOffset: 0, dataLength: length,
                destination: &bytes) == kCMBlockBufferNoErr else { continue }
            var index = 0
            while index + 1 < length {
                let value = Int16(bitPattern: UInt16(bytes[index])
                    | UInt16(bytes[index + 1]) << 8)
                let normalised = Double(value) / 32_768
                sumSquares += normalised * normalised
                inWindow += 1
                if inWindow == windowSamples {
                    windows.append(Float((sumSquares / Double(windowSamples))
                        .squareRoot()))
                    sumSquares = 0
                    inWindow = 0
                }
                index += 2
            }
        }
        guard reader.status == .completed || !windows.isEmpty,
              let peak = windows.max(), peak > 0.02 else { return nil }
        // Music level: well above title-card silence/ambient, low
        // enough to catch a quiet piano intro near its start.
        let threshold = max(0.008, peak * 0.06)
        func sustained(from start: Int, step: Int) -> Bool {
            var hits = 0
            for offset in 0..<8 {
                let index = start + offset * step
                guard windows.indices.contains(index) else { break }
                if windows[index] >= threshold { hits += 1 }
            }
            return hits >= 5
        }
        guard let first = windows.indices.first(where: {
                  windows[$0] >= threshold && sustained(from: $0, step: 1)
              }),
              let last = windows.indices.reversed().first(where: {
                  windows[$0] >= threshold && sustained(from: $0, step: -1)
              }),
              last > first else { return nil }
        return Bounds(onset: TimeInterval(first) * 0.1,
                      end: TimeInterval(last + 1) * 0.1)
    }
}
#endif
