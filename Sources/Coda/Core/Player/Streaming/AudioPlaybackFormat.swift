// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX a41ea0e1 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
#if os(iOS) || CODA_STREAMING_TESTS
@preconcurrency import AVFoundation

enum AudioPlaybackFormat {
    /// Same address probed again (preload deck, then the cut):
    /// the format cannot have changed, skip the second fetch.
    private static let cacheLock = NSLock()
    private static var cache: [String: AVAudioFormat] = [:]

    private static func cached(_ url: URL) -> AVAudioFormat? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cache[url.absoluteString]
    }

    private static func store(_ format: AVAudioFormat?, for url: URL) {
        guard let format else { return }
        cacheLock.lock()
        if cache.count > 64 { cache.removeAll() }
        cache[url.absoluteString] = format
        cacheLock.unlock()
    }

    /// Resume-once box for the format-load timeout race.
    private final class RaceState: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<AVAudioFormat?, Never>?
        private var finished = false

        func install(_ continuation: CheckedContinuation<AVAudioFormat?, Never>) {
            lock.lock()
            if finished {
                lock.unlock()
                continuation.resume(returning: nil)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func resume(_ format: AVAudioFormat?) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(returning: format)
        }
    }

    static func load(from url: URL) async -> AVAudioFormat? {
        if url.isFileURL {
            guard let file = try? AVAudioFile(forReading: url) else { return nil }
            return converted(file.processingFormat)
        }
        // The remote format probe is a second network fetch of the
        // same address, serially in front of the deck's own
        // buffering, and AVURLAsset gives it no timeout: a slow CDN
        // could hold the cut hostage before buffering even starts.
        // Cap it — past the cap the deck starts on its default
        // output format and sound wins over sample-rate matching.
        if let hit = cached(url) { return hit }
        let state = RaceState()
        let format = await withCheckedContinuation { continuation in
            state.install(continuation)
            Task {
                state.resume(await loadRemote(from: url))
            }
            Task {
                try? await Task.sleep(nanoseconds: 400_000_000)
                state.resume(nil)
            }
        }
        store(format, for: url)
        return format
    }

    private static func loadRemote(from url: URL) async -> AVAudioFormat? {
        let asset = AVURLAsset(url: url, options: BilibiliStreamHeaders.assetOptions(for: url))
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let description = try? await track.load(.formatDescriptions).first else { return nil }
        return converted(AVAudioFormat(cmAudioFormatDescription: description))
    }

    private static func converted(_ format: AVAudioFormat) -> AVAudioFormat? {
        if let layout = format.channelLayout {
            return AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: format.sampleRate,
                interleaved: true,
                channelLayout: layout
            )
        }
        return AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: format.sampleRate,
            channels: format.channelCount,
            interleaved: true
        )
    }
}

#endif
