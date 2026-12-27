import AVFoundation
import CoreGraphics
import Foundation
import os

/// Turns a downloaded MV into a silent, seamless highlight loop:
/// the most active 8–12 seconds away from the intro/outro, at the
/// MV's own aspect fitted inside 720x960, with the head cross-faded
/// over the tail so the loop point has no visible cut. H.264 MP4,
/// a few megabytes.
///
/// The loop is deliberately NOT reframed to 3:4 here: the old
/// aspect-fill centre-crop to 720x960 baked a ~44% side crop of a
/// wide MV into the file, and the lock poster then showed faces
/// and staging clipped at both edges. NowPlayingManager's
/// conversion fits the complete frame over a blurred fill for
/// whichever animated-artwork key the poster switch selects.
enum MVCoverRenderer {
    private static let log = Logger(subsystem: "com.maoyue.app", category: "mv-cover")

    /// Bounding box the complete MV frame is fitted inside.
    private static let maximumRenderSize = CGSize(width: 720, height: 960)
    private static let framesPerSecond: Int32 = 30
    private static let fadeSeconds: Double = 0.5
    private static let maximumOutputBytes: Int64 = 15 * 1024 * 1024

    private enum Failure: Error {
        case unusableSource, exportFailed, tooLarge
    }

    /// Renders `source` onto `destination` (replacing it). False on
    /// any failure, leaving no partial file behind. Serialised
    /// through the heavy slot and cancelled by token — an MV export
    /// used to run on top of other renders, for every song skipped
    /// through.
    static func render(source: URL, to destination: URL,
                       token: CoverWorkToken) async -> Bool {
        guard await CoverWorkGate.acquireHeavy(token) else { return false }
        let rendered: Bool
        do {
            try await renderThrowing(source: source, to: destination, token: token)
            rendered = true
        } catch {
            if !token.isCancelled {
                log.warning("MV 高光渲染失败：\(String(describing: error), privacy: .public)")
            }
            rendered = false
        }
        await CoverWorkGate.releaseHeavy()
        return rendered
    }

    private static func renderThrowing(source: URL, to destination: URL,
                                       token: CoverWorkToken) async throws {
        let asset = AVURLAsset(url: source)
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        guard duration.isFinite, duration > 0,
              let track = try await asset.loadTracks(withMediaType: .video).first
        else { throw Failure.unusableSource }
        let naturalSize = try await track.load(.naturalSize)
        let preferredTransform = try await track.load(.preferredTransform)
        guard naturalSize.width > 0, naturalSize.height > 0 else {
            throw Failure.unusableSource
        }

        // Segment length including the cross-fade head; the loop itself is
        // half a second shorter. Kept inside the middle 80% of the MV.
        let clip = min(10.5, duration * 0.8)
        guard clip - fadeSeconds >= 8 else { throw Failure.unusableSource }
        let start = await highlightStart(asset: asset, duration: duration, clip: clip, token: token)
        if token.isCancelled { throw Failure.exportFailed }

        let renderSize = Self.outputSize(
            naturalSize: naturalSize, preferredTransform: preferredTransform)
        let composition = try makeComposition(
            track: track, start: start, clip: clip,
            naturalSize: naturalSize, preferredTransform: preferredTransform,
            renderSize: renderSize)
        try await export(composition, renderSize: renderSize,
                         to: destination, token: token)
    }

    // MARK: - Highlight selection

    /// Samples frames through the middle of the MV and scores each possible
    /// window by mean frame-to-frame difference, so the loop lands on the
    /// busiest stretch (usually the chorus performance) rather than a
    /// static intro shot. Per-step differences are capped so a single hard
    /// cut or strobe cannot dominate, and near-black frames count against
    /// a window.
    private static func highlightStart(asset: AVAsset, duration: Double,
                                       clip: Double, token: CoverWorkToken) async -> Double {
        let usableStart = duration * 0.1
        let latestStart = duration * 0.9 - clip
        guard latestStart > usableStart else { return max(0, usableStart) }
        let fallback = min(max(duration * 0.35, usableStart), latestStart)

        let step = max(1.0, (duration * 0.8) / 160)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 128, height: 128)
        let tolerance = CMTime(seconds: step * 0.4, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        var samples: [(time: Double, gray: [UInt8], luminance: Double)] = []
        var time = usableStart
        while time <= duration * 0.9 {
            // ~160 frame extractions: stop as soon as the song changes.
            if token.isCancelled { return fallback }
            let moment = CMTime(seconds: time, preferredTimescale: 600)
            if let image = try? await generator.image(at: moment).image,
               let gray = grayscale(image) {
                let luminance = gray.reduce(0.0) { $0 + Double($1) }
                    / Double(gray.count * 255)
                samples.append((time, gray, luminance))
            }
            time += step
        }
        guard samples.count >= 3 else { return fallback }

        // Motion between consecutive samples, attributed to its midpoint.
        var motions: [(midpoint: Double, amount: Double)] = []
        for index in 1..<samples.count {
            let previous = samples[index - 1]
            let current = samples[index]
            var total = 0
            for pixel in 0..<min(previous.gray.count, current.gray.count) {
                total += abs(Int(previous.gray[pixel]) - Int(current.gray[pixel]))
            }
            let mean = Double(total) / Double(min(previous.gray.count, current.gray.count) * 255)
            let brightness = min(1, max(0.25, min(previous.luminance, current.luminance) / 0.08))
            motions.append(((previous.time + current.time) / 2,
                            min(mean, 0.35) * brightness))
        }

        var bestStart = fallback
        var bestScore = -1.0
        var candidate = usableStart
        while candidate <= latestStart {
            let window = motions.filter {
                $0.midpoint >= candidate && $0.midpoint <= candidate + clip
            }
            if !window.isEmpty {
                let meanMotion = window.reduce(0) { $0 + $1.amount } / Double(window.count)
                let frames = samples.filter {
                    $0.time >= candidate && $0.time <= candidate + clip
                }
                let blackFraction = frames.isEmpty ? 0
                    : Double(frames.filter { $0.luminance < 0.02 }.count) / Double(frames.count)
                // A gentle pull toward the middle of the song.
                let centre = (candidate + clip / 2) / duration
                let prior = 1 - 0.1 * abs(centre - 0.5) * 2
                let score = meanMotion * (1 - 0.5 * blackFraction) * prior
                if score > bestScore {
                    bestScore = score
                    bestStart = candidate
                }
            }
            candidate += step
        }
        return bestStart
    }

    /// 64x36 grayscale thumbnail bytes for frame differencing.
    private static func grayscale(_ image: CGImage) -> [UInt8]? {
        let width = 64, height = 36
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: width * height)
        defer { buffer.deallocate() }
        buffer.initialize(repeating: 0, count: width * height)
        defer { buffer.deinitialize(count: width * height) }
        guard let context = CGContext(
            data: buffer, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return Array(UnsafeBufferPointer(start: buffer, count: width * height))
    }

    // MARK: - Composition

    /// Two tracks from the same MV: the body of the segment, and its first
    /// half-second laid over the tail fading in as the body fades out. The
    /// last frame therefore equals the first, and the loop is seamless.
    private static func makeComposition(
        track: AVAssetTrack, start: Double, clip: Double,
        naturalSize: CGSize, preferredTransform: CGAffineTransform,
        renderSize: CGSize
    ) throws -> (composition: AVMutableComposition,
                 videoComposition: AVMutableVideoComposition,
                 tracks: [AVCompositionTrack]) {
        let output = clip - fadeSeconds
        let composition = AVMutableComposition()
        guard let body = composition.addMutableTrack(
                withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let head = composition.addMutableTrack(
                withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Failure.unusableSource }

        let timescale: CMTimeScale = 600
        func seconds(_ value: Double) -> CMTime {
            CMTime(seconds: value, preferredTimescale: timescale)
        }
        do {
            try body.insertTimeRange(
                CMTimeRange(start: seconds(start + fadeSeconds),
                            duration: seconds(output)),
                of: track, at: .zero)
            try head.insertTimeRange(
                CMTimeRange(start: seconds(start), duration: seconds(fadeSeconds)),
                of: track, at: seconds(output - fadeSeconds))
        } catch {
            throw Failure.unusableSource
        }

        let transform = fitTransform(naturalSize: naturalSize,
                                     preferredTransform: preferredTransform,
                                     renderSize: renderSize)
        func layer(_ compositionTrack: AVCompositionTrack) -> AVMutableVideoCompositionLayerInstruction {
            let instruction = AVMutableVideoCompositionLayerInstruction(
                assetTrack: compositionTrack)
            instruction.setTransform(transform, at: .zero)
            return instruction
        }

        let fadeRange = CMTimeRange(start: seconds(output - fadeSeconds),
                                    duration: seconds(fadeSeconds))
        let bodyLayer = layer(body)
        bodyLayer.setOpacityRamp(fromStartOpacity: 1, toEndOpacity: 0,
                                 timeRange: fadeRange)
        let headLayer = layer(head)
        headLayer.setOpacityRamp(fromStartOpacity: 0, toEndOpacity: 1,
                                 timeRange: fadeRange)

        let plain = AVMutableVideoCompositionInstruction()
        plain.timeRange = CMTimeRange(start: .zero,
                                      duration: seconds(output - fadeSeconds))
        plain.layerInstructions = [layer(body)]

        let fading = AVMutableVideoCompositionInstruction()
        fading.timeRange = fadeRange
        fading.layerInstructions = [headLayer, bodyLayer]

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: framesPerSecond)
        videoComposition.instructions = [plain, fading]
        return (composition, videoComposition, [body, head])
    }

    /// The MV's displayed size fitted inside the bounding box,
    /// even dimensions for H.264. A 16:9 MV renders 720x404; a
    /// vertical MV renders at most 720x960. Never upscaled past
    /// the source.
    private static func outputSize(
        naturalSize: CGSize, preferredTransform: CGAffineTransform
    ) -> CGSize {
        let displayed = CGRect(origin: .zero, size: naturalSize)
            .applying(preferredTransform)
        guard displayed.width > 0, displayed.height > 0 else {
            return maximumRenderSize
        }
        let scale = min(maximumRenderSize.width / displayed.width,
                        maximumRenderSize.height / displayed.height, 1)
        func even(_ value: CGFloat) -> CGFloat {
            max(2, (value / 2).rounded(.down) * 2)
        }
        return CGSize(width: even(displayed.width * scale),
                      height: even(displayed.height * scale))
    }

    /// Aspect-fit into the render size, centred: the complete
    /// frame survives, nothing cropped, nothing stretched.
    private static func fitTransform(
        naturalSize: CGSize, preferredTransform: CGAffineTransform,
        renderSize: CGSize
    ) -> CGAffineTransform {
        let displayed = CGRect(origin: .zero, size: naturalSize)
            .applying(preferredTransform)
        guard displayed.width > 0, displayed.height > 0 else {
            return preferredTransform
        }
        let scale = min(renderSize.width / displayed.width,
                        renderSize.height / displayed.height)
        let placement = CGAffineTransform(
            a: scale, b: 0, c: 0, d: scale,
            tx: renderSize.width / 2 - scale * displayed.midX,
            ty: renderSize.height / 2 - scale * displayed.midY)
        return preferredTransform.concatenating(placement)
    }

    // MARK: - Export

    /// Reader/writer rather than an export preset, so the codec, size and
    /// bitrate are exactly H.264 at the fitted size, a few megabytes, silent.
    private static func export(
        _ built: (composition: AVMutableComposition,
                  videoComposition: AVMutableVideoComposition,
                  tracks: [AVCompositionTrack]),
        renderSize: CGSize,
        to destination: URL, token: CoverWorkToken
    ) async throws {
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".mv-cover-\(UUID().uuidString).tmp.mp4")
        defer { try? FileManager.default.removeItem(at: temporary) }

        let reader = try AVAssetReader(asset: built.composition)
        let output = AVAssetReaderVideoCompositionOutput(
            videoTracks: built.tracks,
            videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            ])
        output.videoComposition = built.videoComposition
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure.exportFailed }
        reader.add(output)

        let writer = try AVAssetWriter(outputURL: temporary, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(renderSize.width),
            AVVideoHeightKey: Int(renderSize.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 3_500_000,
                AVVideoExpectedSourceFrameRateKey: framesPerSecond,
                AVVideoMaxKeyFrameIntervalKey: framesPerSecond,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw Failure.exportFailed }
        writer.add(input)
        guard reader.startReading(), writer.startWriting() else {
            throw writer.error ?? reader.error ?? Failure.exportFailed
        }
        writer.startSession(atSourceTime: .zero)

        let queue = DispatchQueue(label: "com.maoyue.mv-cover-render", qos: .utility)
        var finished = false
        var appendFailed = false
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            input.requestMediaDataWhenReady(on: queue) {
                guard !finished else { return }
                while input.isReadyForMoreMediaData {
                    // Per-sample token check (dispatch-queue closure:
                    // Task.isCancelled is always false here).
                    if token.isCancelled {
                        finished = true
                        reader.cancelReading()
                        input.markAsFinished()
                        writer.cancelWriting()
                        continuation.resume()
                        return
                    }
                    guard let sample = output.copyNextSampleBuffer() else {
                        finished = true
                        input.markAsFinished()
                        writer.finishWriting { continuation.resume() }
                        return
                    }
                    if !input.append(sample) {
                        appendFailed = true
                        finished = true
                        input.markAsFinished()
                        writer.finishWriting { continuation.resume() }
                        return
                    }
                }
            }
        }
        guard !token.isCancelled, !appendFailed, reader.status != .failed,
              writer.status == .completed else {
            throw writer.error ?? reader.error ?? Failure.exportFailed
        }
        let size = (try? FileManager.default.attributesOfItem(
            atPath: temporary.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { throw Failure.exportFailed }
        guard size <= maximumOutputBytes else { throw Failure.tooLarge }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temporary, to: destination)
    }
}
