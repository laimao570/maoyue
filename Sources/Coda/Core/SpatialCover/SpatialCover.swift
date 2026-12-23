#if os(iOS)
import AVFoundation
import CoreImage
import Foundation
import UIKit
import Vision
import os

/// Spatial-scene fallback for covers with no real motion artwork, in the
/// spirit of Apple's Spatial Scenes: the foreground subject is lifted from
/// the cover, the background behind it is blurred over, and the two layers
/// drift against each other — clearly visible depth, held back from
/// excess: the subject pops, the frame never lurches.
/// In the player the drift follows device tilt; on the lock screen a
/// rendered sweep loop stands in for the tilt.
struct SpatialCoverLayers {
    /// Subject cutout with transparency, same aspect as the cover.
    let foreground: UIImage
    /// The whole cover, sharp. This is the layer the eye reads: it fills
    /// the frame's subject area at full clarity, so the result can never
    /// degrade into a blurred blob when the cutout is small or soft.
    let sharp: UIImage
    /// The whole cover, blurred, visible only as edge fill around the
    /// sharp cover (letterbox bands / parallax headroom).
    let background: UIImage
    /// True when segmentation found no usable subject; the sharp cover
    /// alone carries the frame and the cutout layer is skipped.
    let isFallback: Bool
}

enum SpatialCoverEngine {
    private static let log = Logger(subsystem: "com.maoyue.app", category: "spatial-cover")
    private static let ciContext = CIContext()

    /// Cover pixels beyond this are wasted on segmentation and rendering.
    static let maximumCoverSide: CGFloat = 1024

    /// Segmented layers shared between the player and the lock-screen
    /// sweep render, keyed by cover key, so neither re-segments (or
    /// cancels the other's work) for the same album.
    private static let layersCacheLock = NSLock()
    private static var layersCache: [String: SpatialCoverLayers] = [:]

    static func cachedLayers(forKey key: String) -> SpatialCoverLayers? {
        layersCacheLock.lock(); defer { layersCacheLock.unlock() }
        return layersCache[key]
    }

    static func storeLayers(_ layers: SpatialCoverLayers, forKey key: String) {
        layersCacheLock.lock(); defer { layersCacheLock.unlock() }
        if layersCache.count > 24 { layersCache.removeAll() }
        layersCache[key] = layers
    }

    /// Layers for a cover, from the shared cache when possible.
    static func layers(forKey key: String, cover: UIImage) async -> SpatialCoverLayers? {
        if let cached = cachedLayers(forKey: key) { return cached }
        guard let layers = await layers(from: cover) else { return nil }
        storeLayers(layers, forKey: key)
        return layers
    }

    /// Last-resort layers when segmentation finds no subject (graphic or
    /// text covers): the whole cover in front of its own blurred copy.
    /// The sweep still reads as depth and, crucially, the lock screen
    /// always gets a valid animated video instead of nothing.
    static func fallbackLayers(from cover: UIImage) -> SpatialCoverLayers {
        let prepared = downscaled(cover)
        var background = prepared
        if let cgImage = prepared.cgImage {
            let source = CIImage(cgImage: cgImage)
            let blurred = source.clampedToExtent()
                .applyingGaussianBlur(sigma: 18)
                .cropped(to: source.extent)
            if let blurredCG = ciContext.createCGImage(blurred, from: source.extent) {
                background = UIImage(cgImage: blurredCG)
            }
        }
        return SpatialCoverLayers(foreground: prepared, sharp: prepared, background: background, isFallback: true)
    }

    // MARK: - Layers

    /// Segments the cover's foreground subject. Nil when there is no clear
    /// subject or the system is too old; callers fall back to the still cover.
    static func layers(from cover: UIImage) async -> SpatialCoverLayers? {
        guard #available(iOS 17, *) else { return nil }
        let prepared = downscaled(cover)
        guard let cgImage = prepared.cgImage else { return nil }
        return await Task.detached(priority: .userInitiated) {
            segment(cgImage: cgImage)
        }.value
    }

    @available(iOS 17, *)
    private static func segment(cgImage: CGImage) -> SpatialCoverLayers? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            guard let observation = request.results?.first,
                  !observation.allInstances.isEmpty else { return nil }
            let cutoutBuffer = try observation.generateMaskedImage(
                ofInstances: observation.allInstances,
                from: handler,
                croppedToInstancesExtent: false
            )
            let cutout = CIImage(cvPixelBuffer: cutoutBuffer)
            guard let foregroundCG = ciContext.createCGImage(cutout, from: cutout.extent) else {
                return nil
            }
            let source = CIImage(cgImage: cgImage)
            let blurred = source
                .clampedToExtent()
                .applyingGaussianBlur(sigma: 18)
                .cropped(to: source.extent)
            guard let backgroundCG = ciContext.createCGImage(blurred, from: source.extent) else {
                return nil
            }
            let foreground = UIImage(cgImage: foregroundCG)
            // A cutout covering almost nothing (illustrated / text covers
            // often segment a tiny motif) or almost everything, or one
            // whose alpha is mostly feather, leaves the blurred layer
            // dominant — the lock screen reads as a blurred blob. Reject
            // those and let the sharp whole cover carry the frame.
            let coverage = alphaCoverage(of: foregroundCG)
            guard coverage > 0.16, coverage < 0.94 else { return nil }
            return SpatialCoverLayers(
                foreground: foreground,
                sharp: UIImage(cgImage: cgImage),
                background: UIImage(cgImage: backgroundCG),
                isFallback: false
            )
        } catch {
            log.warning("空间场景分割失败：\(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Fraction of pixels whose alpha is meaningfully opaque, sampled on
    /// a 64x64 thumbnail. Used to reject degenerate cutouts.
    private static func alphaCoverage(of cgImage: CGImage) -> Double {
        let side = 64
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &pixels, width: side, height: side, bitsPerComponent: 8,
            bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return 0 }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
        var opaque = 0
        for index in stride(from: 3, to: pixels.count, by: 4) where pixels[index] > 160 {
            opaque += 1
        }
        return Double(opaque) / Double(side * side)
    }

    private static func downscaled(_ image: UIImage) -> UIImage {
        let side = max(image.size.width, image.size.height)
        guard side > maximumCoverSide else { return image }
        let scale = maximumCoverSide / side
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    // MARK: - Lock-screen sweep videos

    /// Renders (or reuses) the gentle sweep loops for one album: a 3:4 cut
    /// for the phone lock screen and a 1:1 cut. Segmentation failure falls
    /// back to whole-cover layers, and each cut is rendered independently,
    /// so this only returns nil when rendering itself fails — the caller
    /// then drops to the MV layer. Files are H.264, 720x960 / 720x720,
    /// 8 seconds, in the app sandbox.
    static func sweepVideos(for track: Track, cover: UIImage) async -> (tall: URL?, square: URL?)? {
        let key = MotionCoverStore.artworkKey(track)
        let directory = CodaPaths.spatialCovers
        let stem = "spatial-v4-\(stableHash(key))"
        let tall = directory.appendingPathComponent("\(stem)-3x4.mp4")
        let square = directory.appendingPathComponent("\(stem)-1x1.mp4")
        func usable(_ url: URL) -> Bool {
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            return size > 10_000
        }
        if usable(tall), usable(square) { return (tall, square) }
        let layers = await layers(forKey: key, cover: cover) ?? fallbackLayers(from: cover)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var tallURL: URL? = usable(tall) ? tall : nil
        var squareURL: URL? = usable(square) ? square : nil
        if tallURL == nil {
            do {
                try await renderSweep(layers: layers, size: CGSize(width: 720, height: 960), to: tall)
                if usable(tall) { tallURL = tall }
            } catch {
                log.warning("空间场景 3:4 渲染失败：\(String(describing: error), privacy: .public)")
                try? FileManager.default.removeItem(at: tall)
            }
        }
        if squareURL == nil {
            do {
                try await renderSweep(layers: layers, size: CGSize(width: 720, height: 720), to: square)
                if usable(square) { squareURL = square }
            } catch {
                log.warning("空间场景 1:1 渲染失败：\(String(describing: error), privacy: .public)")
                try? FileManager.default.removeItem(at: square)
            }
        }
        guard tallURL != nil || squareURL != nil else { return nil }
        return (tallURL, squareURL)
    }

    private static func stableHash(_ text: String) -> String {
        // FNV-1a; stable across launches, unlike Hasher.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    /// Eight seconds at 30fps. The sweep phase is sin(2πt), so the loop
    /// point is seamless; amplitude is clear but not overdone.
    private static func renderSweep(layers: SpatialCoverLayers, size: CGSize, to url: URL) async throws {
        let fps: Int32 = 30
        let seconds = 8
        let total = Int(fps) * seconds
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp.mp4")
        try? FileManager.default.removeItem(at: temporary)

        let writer = try AVAssetWriter(outputURL: temporary, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 6_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
            ]
        )
        guard writer.canAdd(input) else { throw SpatialCoverError.writerSetup }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? SpatialCoverError.writerSetup }
        writer.startSession(atSourceTime: .zero)

        let background = CIImage(image: layers.background)
        let sharp = CIImage(image: layers.sharp)
        let foreground = layers.isFallback ? nil : CIImage(image: layers.foreground)
        guard let background, let sharp else { throw SpatialCoverError.writerSetup }

        let queue = DispatchQueue(label: "com.maoyue.spatial-render")
        var index = 0
        var appendFailed = false
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData && index < total {
                    var pixelBuffer: CVPixelBuffer?
                    if let pool = adaptor.pixelBufferPool {
                        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
                    }
                    guard let buffer = pixelBuffer else { appendFailed = true; break }
                    let phase = Double(index) / Double(total)
                    let frame = compose(background: background, sharp: sharp, foreground: foreground,
                                        size: size, phase: phase)
                    ciContext.render(frame, to: buffer,
                                     bounds: CGRect(origin: .zero, size: size),
                                     colorSpace: CGColorSpaceCreateDeviceRGB())
                    let time = CMTime(value: CMTimeValue(index), timescale: fps)
                    guard adaptor.append(buffer, withPresentationTime: time) else {
                        appendFailed = true
                        break
                    }
                    index += 1
                }
                if index >= total || appendFailed {
                    input.markAsFinished()
                    writer.finishWriting { continuation.resume() }
                }
            }
        }
        guard !appendFailed, writer.status == .completed else {
            try? FileManager.default.removeItem(at: temporary)
            throw writer.error ?? SpatialCoverError.writerSetup
        }
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: temporary, to: url)
    }

    /// One frame. Hard rules from device feedback (a cover whose
    /// subject was cut and blurred):
    /// - The whole cover is aspect-FIT into the canvas: subject, hair
    ///   buns and text are never cropped, on 3:4 or 1:1.
    /// - The sharp cover does not move at all. Whole-cover sway is
    ///   gone; motion belongs to the element layer above this one.
    /// - No segmented-subject layer: an incomplete cutout can slice
    ///   off parts of the subject, so it is not composited here.
    /// - Only the fill bands around the fitted cover are blurred
    ///   (same image, extended); the subject is never blurred.
    private static func compose(background: CIImage, sharp: CIImage,
                                foreground: CIImage?,
                                size: CGSize, phase: Double) -> CIImage {
        _ = foreground; _ = phase // deliberately unused: static, complete
        var frame = fill(background, into: size, extraScale: 1.02)
        frame = frame.applyingFilter("CIColorControls", parameters: [
            kCIInputBrightnessKey: -0.06, kCIInputSaturationKey: 1.05,
        ])
        let sharpLayer = fit(sharp, into: size, extraScale: 1.0)
        frame = sharpLayer.composited(over: frame)
        return frame.cropped(to: CGRect(origin: .zero, size: size))
    }

    /// Aspect-fit an image inside the canvas, centred: the whole cover
    /// stays visible and sharp; only the remaining bands show the
    /// blurred layer behind it.
    private static func fit(_ image: CIImage, into size: CGSize, extraScale: CGFloat) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return image }
        let scale = min(size.width / extent.width, size.height / extent.height) * extraScale
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let dx = (size.width - scaled.extent.width) / 2 - scaled.extent.minX
        let dy = (size.height - scaled.extent.height) / 2 - scaled.extent.minY
        return scaled.transformed(by: CGAffineTransform(translationX: dx, y: dy))
    }

    /// Aspect-fill an image into the canvas, centred, with headroom so the
    /// sweep never exposes an edge.
    private static func fill(_ image: CIImage, into size: CGSize, extraScale: CGFloat) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return image }
        let scale = max(size.width / extent.width, size.height / extent.height) * extraScale
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let dx = (size.width - scaled.extent.width) / 2 - scaled.extent.minX
        let dy = (size.height - scaled.extent.height) / 2 - scaled.extent.minY
        return scaled.transformed(by: CGAffineTransform(translationX: dx, y: dy))
    }
}

enum SpatialCoverError: Error {
    case writerSetup
}
#endif
