#if os(iOS)
import AVFoundation
import CoreImage
import Foundation
import UIKit
import Vision
import os

/// Element motion: the cover's own elements move — flames flicker,
/// water swells, clouds drift, sparkles shimmer, eyes blink — while
/// everything else stays sharp and still. This is deliberately not a
/// whole-image sway or blur.
///
/// How it works, entirely on device:
/// 1. Analyse the cover: colour heuristics segment flame / water /
///    sky-cloud / glow regions into feathered masks; Vision face
///    landmarks locate human eyes; animal recognition plus a dark-blob
///    search makes a best effort at animal eyes.
/// 2. Render an 8-second seamless loop: each masked region gets its
///    own local displacement / drift / shimmer, particles rise from
///    flame and glow areas, eyes blink on a slow cycle. Pixels outside
///    every mask are the original sharp cover, untouched.
/// 3. The loop plays in the player and (iOS 26) on the lock screen.
///
/// Honest limits: colour heuristics can misread stylised artwork
/// (orange hair is not fire); coverage and saturation gates keep false
/// positives small, and when nothing convincing is found the engine
/// returns nil so the sharp spatial fallback takes over. Animal eyes
/// are best-effort only. An AI-pregenerated / third-party animated
/// cover, when available, still outranks this engine (see
/// `ExternalMotionCoverProvider`).
enum CoverElement: String, CaseIterable {
    case flame, water, cloud, glow, hair, vegetation, neon, smoke
}

struct ElementMotionAnalysis {
    /// Feathered mask per detected element, in cover pixel space.
    let masks: [CoverElement: CIImage]
    /// Fraction of the cover each element covers (0...1).
    let coverage: [CoverElement: Double]
    /// Eye rectangles, normalised to the cover (top-left origin).
    let eyeRects: [CGRect]
    /// Bounding box of flame/glow areas, for particles (normalised).
    let particleRegion: CGRect?
    /// Cover title text boxes (normalised, top-left origin): text moves
    /// too — a light sweep + breathing glow, never warped, stays legible.
    let textRects: [CGRect]
    /// Text reveal (1989-style): per-glyph boxes in reading order
    /// (normalised, top-left origin), the extracted glyph pixels for
    /// each box (transparent elsewhere), and the cover with the text
    /// area covered over. Empty/nil when extraction was not convincing;
    /// the light sweep above is the fallback then.
    let textGlyphRects: [CGRect]
    let textGlyphImages: [CGImage]
    let cleanCover: CGImage?

    var hasMotion: Bool {
        !masks.isEmpty || !eyeRects.isEmpty || !textRects.isEmpty
            || textGlyphRects.count >= 2
    }

    /// Strong = a real element visibly moves (flame/water/cloud/foliage/
    /// neon/smoke covering a meaningful area, blinking eyes, or title
    /// text/numbers revealing glyph by glyph). Weak = only glow
    /// shimmer / text sweep / hair: pretty, but it must not block the
    /// MV highlight loop from ever showing. A typography cover with a
    /// working text reveal is strong on its own — the reveal IS the
    /// motion, it no longer falls through to MV.
    var isStrong: Bool {
        if !eyeRects.isEmpty { return true }
        if textGlyphRects.count >= 2 { return true }
        let moving: [CoverElement] = [.flame, .water, .cloud, .vegetation, .neon, .smoke]
        return moving.reduce(0) { $0 + (coverage[$1] ?? 0) } >= 0.02
    }
}

/// Seam for AI-pregenerated or third-party animated covers. Nothing is
/// wired up yet; when a provider exists it slots in above element
/// motion in the priority chain without touching the renderers.
protocol ExternalMotionCoverProvider {
    func animatedCover(for track: Track) async -> URL?
}

enum ElementMotionEngine {
    private static let log = Logger(subsystem: "com.maoyue.app", category: "element-motion")
    private static let ciContext = CIContext()
    static let maximumCoverSide: CGFloat = 1024

    // MARK: - Analysis

    static func analyse(cover: UIImage) async -> ElementMotionAnalysis? {
        let prepared = downscaled(cover)
        guard let cgImage = prepared.cgImage else { return nil }
        return await Task.detached(priority: .utility) {
            analyse(cgImage: cgImage)
        }.value
    }

    private static func analyse(cgImage: CGImage) -> ElementMotionAnalysis? {
        let side = 256
        guard let pixels = rgbaPixels(of: cgImage, side: side) else { return nil }
        var counts: [CoverElement: Int] = [:]
        var maskBytes: [CoverElement: [UInt8]] = [:]
        for kind in CoverElement.allCases {
            maskBytes[kind] = [UInt8](repeating: 0, count: side * side)
        }
        var particleMinX = 1.0, particleMinY = 1.0, particleMaxX = 0.0, particleMaxY = 0.0
        // Foam gate for muted grey seas: bright, pale pixels in the
        // lower half (whitecaps / surf). Without foam, grey lower-half
        // pixels are just as likely clothing or rock, so muted-water
        // detection stays off; saturated blue-teal water always counts.
        var foamCount = 0
        for y in (side / 2)..<side {
            for x in 0..<side {
                let i = (y * side + x) * 4
                let r = Double(pixels[i]) / 255, g = Double(pixels[i + 1]) / 255
                let b = Double(pixels[i + 2]) / 255
                let mx = max(r, g, b), mn = min(r, g, b)
                if mx > 0.55, mx == 0 || (mx - mn) / mx < 0.30 { foamCount += 1 }
            }
        }
        let hasFoam = Double(foamCount) / Double(side * side) > 0.005
        // Flame core pre-pass: white-hot / pink tongues only count when
        // a real saturated-orange core exists nearby in the artwork.
        // Without this, skin, wood, sand and snow all read as fire
        // (measured up to 55% of a desert cover under the old rule).
        var flameCoreCount = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Double(pixels[i]) / 255, g = Double(pixels[i + 1]) / 255
            let b = Double(pixels[i + 2]) / 255
            let mx = max(r, g, b), mn = min(r, g, b)
            let saturation = mx == 0 ? 0 : (mx - mn) / mx
            if r > 0.5, r >= g * 1.15, r - b > 0.22, saturation > 0.38, mx > 0.55 {
                flameCoreCount += 1
            }
        }
        let hasFlameCore = Double(flameCoreCount) / Double(side * side) >= 0.003
        for y in 0..<side {
            for x in 0..<side {
                let i = (y * side + x) * 4
                let r = Double(pixels[i]) / 255, g = Double(pixels[i + 1]) / 255
                let b = Double(pixels[i + 2]) / 255
                let mx = max(r, g, b), mn = min(r, g, b)
                let saturation = mx == 0 ? 0 : (mx - mn) / mx
                let vBand = Double(y) / Double(side) // 0 top
                var kind: CoverElement?
                // Neon first when very saturated pink/cyan/green:
                // signage must not be swallowed by flame/water rules
                // (measured: neon street was only 2.8% neon, rest
                // misread as water; now ~12.5%).
                if saturation > 0.5, mx > 0.4,
                   (r > 0.45 && b > 0.4 && g < r * 0.8)
                    || (g > 0.45 && b > 0.35 && r < g * 0.7)
                    || (b > 0.5 && r > g * 1.4) {
                    kind = .neon
                } else if r > 0.5, r >= g * 1.15, r - b > 0.22,
                          saturation > 0.38, mx > 0.55 {
                    kind = .flame // saturated orange/yellow core
                } else if hasFlameCore, mx > 0.82, r >= g, g >= b,
                          r - b > 0.06, saturation > 0.08 {
                    kind = .flame // white-hot tongue, core-gated
                } else if hasFlameCore, r > 0.55, r >= g, b > g,
                          saturation > 0.18, mx > 0.55 {
                    kind = .flame // pink tongue, core-gated
                } else if vBand > 0.48, b > 0.30, b >= g, g > r * 1.18,
                          saturation > 0.28 {
                    kind = .water // saturated blue-teal water
                } else if hasFoam, vBand > 0.50, saturation < 0.32,
                          mx > 0.12, mx < 0.68, b >= r * 0.88, g >= r * 0.88 {
                    // Muted warm-grey sea, foam-gated (see above).
                    kind = .water
                } else if vBand < 0.55, mx > 0.55, saturation < 0.28, b > r * 1.03 {
                    kind = .cloud // bright, pale, blue-leaning sky area
                } else if g > r * 1.25, g > b * 1.15, saturation > 0.25, mx > 0.15 {
                    kind = .vegetation // green foliage: gentle sway
                } else if mx > 0.80, saturation < 0.40 {
                    kind = .glow // sparkle / stars / snow glints / light spots
                } else if saturation < 0.14, mx > 0.35, mx < 0.75, vBand < 0.60 {
                    kind = .smoke // pale grey haze / steam: slow drift
                }
                guard let kind else { continue }
                counts[kind, default: 0] += 1
                maskBytes[kind]?[y * side + x] = 255
                if kind == .flame {
                    particleMinX = min(particleMinX, Double(x) / Double(side))
                    particleMaxX = max(particleMaxX, Double(x) / Double(side))
                    particleMinY = min(particleMinY, vBand)
                    particleMaxY = max(particleMaxY, vBand)
                }
            }
        }
        var masks: [CoverElement: CIImage] = [:]
        var coverage: [CoverElement: Double] = [:]
        for kind in CoverElement.allCases {
            let fraction = Double(counts[kind] ?? 0) / Double(side * side)
            // Too little is noise; too much means the heuristic swallowed
            // the whole artwork (e.g. an all-blue cover is not all water).
            let range: ClosedRange<Double>
            switch kind {
            case .glow: range = 0.002...0.25
            case .neon: range = 0.005...0.65
            case .flame, .water: range = 0.003...0.70 // small tongues / grey seas count
            case .smoke, .cloud: range = 0.015...0.45 // never swallow the artwork
            default: range = 0.01...0.65
            }
            guard range.contains(fraction), let bytes = maskBytes[kind],
                  let mask = maskImage(bytes: bytes, side: side,
                                       target: CGSize(width: cgImage.width, height: cgImage.height))
            else { continue }
            masks[kind] = mask
            coverage[kind] = fraction
        }
        let eyes = eyeRects(cgImage: cgImage, pixels: pixels, side: side)
        // Hair micro-motion: a feathered ring around the eye line
        // (where hair/buns sit), displaced by only a few points.
        // No face/eyes -> no hair mask, nothing invented.
        if !eyes.isEmpty, masks[.hair] == nil,
           let hair = hairMask(eyeRects: eyes,
                               target: CGSize(width: cgImage.width, height: cgImage.height)) {
            masks[.hair] = hair
            coverage[.hair] = 0.05
        }
        let region: CGRect? = particleMaxX > particleMinX
            ? CGRect(x: particleMinX, y: particleMinY,
                     width: particleMaxX - particleMinX, height: particleMaxY - particleMinY)
            : nil
        let textLayout = textLayout(cgImage: cgImage)
        let textBoxes = textLayout.lines
        // Typography covers: large text area means the grey/white
        // glyphs were misread as smoke/cloud/water and would warp.
        // Drop those masks; the text reveal below is the motion.
        let textArea = textBoxes.reduce(0) { $0 + $1.width * $1.height }
        if textArea > 0.15 {
            for kind in [CoverElement.smoke, .cloud, .water, .glow] {
                masks[kind] = nil
                coverage[kind] = nil
            }
        }
        let reveal = textReveal(cgImage: cgImage, glyphRects: textLayout.glyphs)
        let analysis = ElementMotionAnalysis(
            masks: masks, coverage: coverage, eyeRects: eyes, particleRegion: region,
            textRects: textBoxes,
            textGlyphRects: reveal?.rects ?? [],
            textGlyphImages: reveal?.images ?? [],
            cleanCover: reveal?.cleanCover)
        guard analysis.hasMotion else { return nil }
        log.info("元素动态识别：\(String(describing: coverage), privacy: .public) 眼睛 \(eyes.count) 文字逐字 \(analysis.textGlyphRects.count)")
        return analysis
    }

    /// Title text layout via Vision OCR: line boxes plus per-glyph
    /// boxes in reading order (lines top to bottom, glyphs left to
    /// right), normalised with top-left origin. Glyph boxes come from
    /// `VNRecognizedText.boundingBox(for:)` per character; when Vision
    /// cannot place a character the line box is split evenly as an
    /// approximation. Content itself is never used or stored.
    private static func textLayout(cgImage: CGImage)
        -> (lines: [CGRect], glyphs: [CGRect]) {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        guard (try? handler.perform([request])) != nil,
              let results = request.results else { return ([], []) }
        func topLeft(_ b: CGRect) -> CGRect {
            CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
        }
        let observations = results.compactMap { obs -> (line: CGRect, glyphs: [CGRect])? in
            guard let candidate = obs.topCandidates(1).first,
                  candidate.confidence > 0.3 else { return nil }
            let b = obs.boundingBox // normalised, bottom-left origin
            guard b.width > 0.05, b.height > 0.015, b.height < 0.35 else { return nil }
            let text = candidate.string
            let characters = Array(text)
            guard characters.count >= 2, characters.count <= 40 else {
                return (topLeft(b), [])
            }
            var glyphs: [CGRect] = []
            var placed = true
            for index in characters.indices {
                let range = NSRange(location: index, length: 1)
                if let box = try? candidate.boundingBox(for: range) {
                    glyphs.append(topLeft(box.boundingBox))
                } else {
                    placed = false
                    break
                }
            }
            if !placed || glyphs.count != characters.count {
                // Even split approximation across the line box.
                let step = b.width / CGFloat(characters.count)
                glyphs = characters.indices.map { index in
                    topLeft(CGRect(x: b.minX + step * CGFloat(index), y: b.minY,
                                   width: step, height: b.height))
                }
            }
            // Spaces and punctuation reveal with their neighbours: keep
            // only boxes with real area, order preserved.
            glyphs = glyphs.filter { $0.width > 0.004 && $0.height > 0.01 }
            return (topLeft(b), glyphs)
        }
        .sorted { $0.line.minY < $1.line.minY }
        .prefix(6)
        let lines = observations.map { $0.line }
        var glyphs = observations.flatMap { $0.glyphs }
        if glyphs.count > 64 { glyphs = Array(glyphs.prefix(64)) }
        return (lines, glyphs)
    }

    /// Extracts the glyph layer and a text-free base cover.
    ///
    /// For each glyph box (slightly expanded) the border ring's median
    /// colour is taken as the local background; pixels far from it are
    /// glyph pixels and keep their original colour with alpha scaled
    /// by distance, so anti-aliased edges stay soft. The base cover
    /// removes the glyphs morphologically (feathered), which hides
    /// the original text without inventing detail. Returns nil when
    /// extraction looks
    /// unconvincing (too few/many glyph pixels) — the caller then
    /// keeps the light-sweep fallback and MV can still take over.
    private static func textReveal(cgImage: CGImage, glyphRects: [CGRect])
        -> (rects: [CGRect], images: [CGImage], cleanCover: CGImage)? {
        guard glyphRects.count >= 2 else { return nil }
        let width = cgImage.width, height = cgImage.height
        guard width >= 128, height >= 128,
              let pixels = rgbaPixels(of: cgImage, width: width, height: height)
        else { return nil }
        var layer = [UInt8](repeating: 0, count: width * height * 4)
        var glyphPixels = 0
        var boxPixels = 0
        var lightGlyphPixels = 0
        var darkGlyphPixels = 0
        for rect in glyphRects {
            let expanded = rect.insetBy(dx: -rect.width * 0.08,
                                        dy: -rect.height * 0.08)
            let x0 = max(0, Int(expanded.minX * CGFloat(width)))
            let x1 = min(width, Int(expanded.maxX * CGFloat(width)))
            let y0 = max(0, Int(expanded.minY * CGFloat(height)))
            let y1 = min(height, Int(expanded.maxY * CGFloat(height)))
            guard x1 - x0 >= 4, y1 - y0 >= 4 else { continue }
            // Border ring median = local background colour.
            var ring: [(Int, Int, Int)] = []
            for x in x0..<x1 {
                for y in [y0, y1 - 1] {
                    let i = (y * width + x) * 4
                    ring.append((Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2])))
                }
            }
            for y in y0..<y1 {
                for x in [x0, x1 - 1] {
                    let i = (y * width + x) * 4
                    ring.append((Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2])))
                }
            }
            guard !ring.isEmpty else { continue }
            func median(_ values: [Int]) -> Int {
                let sorted = values.sorted()
                return sorted[sorted.count / 2]
            }
            let bgR = median(ring.map { $0.0 })
            let bgG = median(ring.map { $0.1 })
            let bgB = median(ring.map { $0.2 })
            for y in y0..<y1 {
                for x in x0..<x1 {
                    let i = (y * width + x) * 4
                    let dr = Int(pixels[i]) - bgR
                    let dg = Int(pixels[i + 1]) - bgG
                    let db = Int(pixels[i + 2]) - bgB
                    let distance = Double(dr * dr + dg * dg + db * db).squareRoot()
                    boxPixels += 1
                    // Below 36: background. Above 110: solid glyph.
                    // Between: anti-aliased edge, partial alpha.
                    guard distance > 36 else { continue }
                    let alpha = min(1.0, (distance - 36) / 74)
                    if alpha > 0.5 {
                        glyphPixels += 1
                        let glyphLuminance = Int(pixels[i]) + Int(pixels[i + 1]) + Int(pixels[i + 2])
                        if glyphLuminance > bgR + bgG + bgB {
                            lightGlyphPixels += 1
                        } else {
                            darkGlyphPixels += 1
                        }
                    }
                    let existing = Double(layer[i + 3]) / 255
                    if alpha > existing {
                        layer[i] = pixels[i]
                        layer[i + 1] = pixels[i + 1]
                        layer[i + 2] = pixels[i + 2]
                        layer[i + 3] = UInt8(alpha * 255)
                    }
                }
            }
        }
        guard boxPixels > 0 else { return nil }
        let fill = Double(glyphPixels) / Double(boxPixels)
        guard fill > 0.03, fill < 0.65 else { return nil }
        guard let provider = CGDataProvider(data: Data(layer) as CFData),
              let layerImage = CGImage(
                width: width, height: height, bitsPerComponent: 8,
                bitsPerPixel: 32, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue:
                    CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil,
                shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        // Per-glyph crops for the renderer (reading order preserved).
        var rects: [CGRect] = []
        var images: [CGImage] = []
        for rect in glyphRects {
            let expanded = rect.insetBy(dx: -rect.width * 0.08,
                                        dy: -rect.height * 0.08)
            let crop = CGRect(
                x: max(0, expanded.minX * CGFloat(width)),
                y: max(0, expanded.minY * CGFloat(height)),
                width: min(CGFloat(width), expanded.width * CGFloat(width)),
                height: min(CGFloat(height), expanded.height * CGFloat(height)))
            guard crop.width >= 4, crop.height >= 4,
                  let image = layerImage.cropping(to: crop) else { continue }
            rects.append(expanded)
            images.append(image)
        }
        guard rects.count >= 2,
              let clean = cleanCover(cgImage: cgImage, glyphRects: rects,
                                     glyphsAreLight: lightGlyphPixels >= darkGlyphPixels)
        else { return nil }
        return (rects, images, clean)
    }

    /// Cover with the glyphs removed morphologically: light glyphs on
    /// a darker ground are erased by a minimum filter, dark glyphs by
    /// a maximum filter (radius wider than a typical stroke), then a
    /// light blur, composited only inside the feathered glyph boxes.
    /// A pixellate/blur fill was tried first and left grey ghosts of
    /// large display type — morphology actually removes the strokes.
    /// Over busy artwork a soft patch can still remain; extraction
    /// quality is device-verified, and the reveal only runs when the
    /// fill gate above passed.
    private static func cleanCover(cgImage: CGImage, glyphRects: [CGRect],
                                   glyphsAreLight: Bool) -> CGImage? {
        let size = CGSize(width: cgImage.width, height: cgImage.height)
        let cover = CIImage(cgImage: cgImage)
        let side = max(size.width, size.height)
        let filled = cover.clampedToExtent()
            .applyingFilter(glyphsAreLight ? "CIMorphologyMinimum" : "CIMorphologyMaximum",
                            parameters: ["inputRadius": max(10, side * 0.035)])
            .clampedToExtent()
            .applyingGaussianBlur(sigma: side * 0.008)
            .cropped(to: cover.extent)
        // Feathered mask over the glyph boxes (CIImage bottom-left).
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let maskImage = UIGraphicsImageRenderer(size: size, format: format).image { context in
            let cg = context.cgContext
            cg.setFillColor(UIColor.white.cgColor)
            for rect in glyphRects {
                let box = CGRect(
                    x: rect.minX * size.width, y: rect.minY * size.height,
                    width: rect.width * size.width, height: rect.height * size.height)
                    .insetBy(dx: -size.width * 0.01, dy: -size.height * 0.01)
                cg.fill(box)
            }
        }
        guard let maskCI = CIImage(image: maskImage) else { return nil }
        // Same construction as hairMask: UIKit-drawn mask and the cover
        // share CIImage space, no manual flip.
        let featheredMask = maskCI.clampedToExtent()
            .applyingGaussianBlur(sigma: side * 0.006)
            .cropped(to: cover.extent)
        let composited = filled.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: cover,
            kCIInputMaskImageKey: featheredMask,
        ]).cropped(to: cover.extent)
        return ciContext.createCGImage(composited, from: cover.extent)
    }

    private static func rgbaPixels(of cgImage: CGImage, width: Int, height: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        // Bitmap memory row 0 is the image top, matching the
        // normalised top-left glyph rects (same as rgbaPixels side:).
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixels
    }

    private static func rgbaPixels(of cgImage: CGImage, side: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &pixels, width: side, height: side, bitsPerComponent: 8,
            bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
        return pixels
    }

    private static func maskImage(bytes: [UInt8], side: Int, target: CGSize) -> CIImage? {
        var copy = bytes
        guard let provider = CGDataProvider(data: Data(copy) as CFData),
              let cg = CGImage(width: side, height: side, bitsPerComponent: 8,
                               bitsPerPixel: 8, bytesPerRow: side,
                               space: CGColorSpaceCreateDeviceGray(),
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                               provider: provider, decode: nil,
                               shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        copy.removeAll()
        let image = CIImage(cgImage: cg)
        let scaled = image.transformed(by: CGAffineTransform(
            scaleX: target.width / CGFloat(side), y: target.height / CGFloat(side)))
        // Dilate so the whole element (not just its hottest pixels)
        // moves, feather the edge, then boost contrast: a faint mask
        // blends the moving layer at partial alpha and looks static.
        let side = max(target.width, target.height)
        let dilated = scaled.clampedToExtent().applyingFilter(
            "CIMorphologyMaximum", parameters: ["inputRadius": side * 0.014])
        let feathered = dilated.clampedToExtent()
            .applyingGaussianBlur(sigma: side * 0.008)
            .cropped(to: CGRect(origin: .zero, size: target))
        return feathered.applyingFilter("CIColorControls", parameters: [
            kCIInputContrastKey: 2.2, kCIInputBrightnessKey: 0.12])
            .cropped(to: CGRect(origin: .zero, size: target))
    }

    /// Human eyes from Vision face landmarks; animal eyes best-effort:
    /// animal bounding box, then two symmetric dark blobs in its upper
    /// half. Returns normalised top-left-origin rects.
    private static func eyeRects(cgImage: CGImage, pixels: [UInt8], side: Int) -> [CGRect] {
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        let faceRequest = VNDetectFaceLandmarksRequest()
        try? handler.perform([faceRequest])
        var rects: [CGRect] = []
        for face in faceRequest.results ?? [] {
            guard let landmarks = face.landmarks else { continue }
            for eye in [landmarks.leftEye, landmarks.rightEye] {
                guard let eye, !eye.normalizedPoints.isEmpty else { continue }
                let xs = eye.normalizedPoints.map { Double($0.x) }
                let ys = eye.normalizedPoints.map { Double($0.y) }
                // Landmark points are normalised to the face box,
                // bottom-left origin.
                let box = face.boundingBox
                let minX = box.minX + (xs.min() ?? 0) * box.width
                let maxX = box.minX + (xs.max() ?? 0) * box.width
                let minY = box.minY + (ys.min() ?? 0) * box.height
                let maxY = box.minY + (ys.max() ?? 0) * box.height
                rects.append(CGRect(x: minX, y: 1 - maxY,
                                    width: max(maxX - minX, 0.02),
                                    height: max(maxY - minY, 0.012)))
            }
        }
        if !rects.isEmpty { return rects }
        // Animal fallback (best effort, may find nothing).
        if #available(iOS 17, *) {
            let animalRequest = VNRecognizeAnimalsRequest()
            try? handler.perform([animalRequest])
            for animal in animalRequest.results ?? [] {
                let box = animal.boundingBox // bottom-left origin
                let topLeft = CGRect(x: box.minX, y: 1 - box.maxY,
                                     width: box.width, height: box.height)
                rects += darkBlobEyes(pixels: pixels, side: side, in: topLeft)
                if !rects.isEmpty { break }
            }
        }
        return rects
    }

    /// Two dark clusters, roughly symmetric, in the upper half of the
    /// animal box. Deliberately strict: a wrong blink is worse than none.
    private static func darkBlobEyes(pixels: [UInt8], side: Int, in box: CGRect) -> [CGRect] {
        let x0 = Int(box.minX * CGFloat(side)), x1 = Int(box.maxX * CGFloat(side))
        let y0 = Int(box.minY * CGFloat(side)), y1 = Int((box.minY + box.height * 0.55) * CGFloat(side))
        guard x1 - x0 > 24, y1 - y0 > 12 else { return [] }
        var columns: [Int: (count: Int, minY: Int, maxY: Int)] = [:]
        for y in y0..<min(y1, side) {
            for x in x0..<min(x1, side) {
                let i = (y * side + x) * 4
                let luminance = (Int(pixels[i]) + Int(pixels[i + 1]) + Int(pixels[i + 2])) / 3
                if luminance < 45 {
                    var entry = columns[x] ?? (0, y, y)
                    entry.count += 1; entry.minY = min(entry.minY, y); entry.maxY = max(entry.maxY, y)
                    columns[x] = entry
                }
            }
        }
        // Cluster adjacent dark columns.
        var clusters: [(minX: Int, maxX: Int, minY: Int, maxY: Int)] = []
        for x in columns.keys.sorted() {
            if var last = clusters.last, x - last.maxX <= 2 {
                last.maxX = x
                last.minY = min(last.minY, columns[x]!.minY)
                last.maxY = max(last.maxY, columns[x]!.maxY)
                clusters[clusters.count - 1] = last
            } else if let entry = columns[x] {
                clusters.append((x, x, entry.minY, entry.maxY))
            }
        }
        let plausible = clusters.filter {
            let w = $0.maxX - $0.minX, h = $0.maxY - $0.minY
            return w >= 3 && w <= side / 8 && h >= 3 && h <= side / 8
        }
        guard plausible.count >= 2 else { return [] }
        let centre = Double(x0 + x1) / 2
        let left = plausible.filter { Double($0.maxX) < centre }.max { $0.maxX < $1.maxX }
        let right = plausible.filter { Double($0.minX) > centre }.min { $0.minX < $1.minX }
        guard let left, let right else { return [] }
        let sideValue = CGFloat(side)
        func normalizedRect(_ cluster: (minX: Int, maxX: Int, minY: Int, maxY: Int)) -> CGRect {
            let x = CGFloat(cluster.minX) / sideValue
            let y = CGFloat(cluster.minY) / sideValue
            let width = CGFloat(cluster.maxX - cluster.minX) / sideValue
            let height = CGFloat(cluster.maxY - cluster.minY) / sideValue
            return CGRect(x: x, y: y, width: width, height: height)
        }
        let leftRect: CGRect = normalizedRect(left)
        let rightRect: CGRect = normalizedRect(right)
        return [leftRect, rightRect]
    }

    /// Feathered ring above/around the eyes where hair sits.
    private static func hairMask(eyeRects: [CGRect], target: CGSize) -> CIImage? {
        guard let first = eyeRects.first else { return nil }
        let union = eyeRects.dropFirst().reduce(first) { $0.union($1) }
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let image = UIGraphicsImageRenderer(size: target, format: format).image { context in
            let cg = context.cgContext
            cg.setFillColor(UIColor.white.cgColor)
            // Outer ellipse around the head, inner ellipse (face) cut out.
            let outer = CGRect(
                x: (union.minX - union.width * 1.1) * target.width,
                y: (union.minY - union.height * 6) * target.height,
                width: union.width * 3.2 * target.width,
                height: union.height * 11 * target.height)
            cg.fillEllipse(in: outer)
            cg.setBlendMode(.clear)
            let inner = CGRect(
                x: (union.minX - union.width * 0.35) * target.width,
                y: (union.minY - union.height * 1.2) * target.height,
                width: union.width * 1.7 * target.width,
                height: union.height * 5.5 * target.height)
            cg.fillEllipse(in: inner)
        }
        guard let ci = CIImage(image: image) else { return nil }
        return ci.clampedToExtent()
            .applyingGaussianBlur(sigma: max(target.width, target.height) * 0.02)
            .cropped(to: CGRect(origin: .zero, size: target))
    }

    private static func downscaled(_ image: UIImage) -> UIImage {
        let side = max(image.size.width, image.size.height)
        guard side > maximumCoverSide else { return image }
        let scale = maximumCoverSide / side
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    // MARK: - Loop videos (player + lock screen)

    /// Renders (or reuses) element-motion loops: 720x960 for the lock
    /// screen, 720x720 for the player. Nil when analysis found nothing
    /// convincing — callers fall through to the sharp spatial layer.
    // In-flight dedupe: the player page and the lock-screen path ask
    // for the same track at the same moment; without this both analyse
    // and render both cuts concurrently (double CPU, same tmp file).
    private static let inFlightLock = NSLock()
    private static var inFlight: [String: Task<(tall: URL?, square: URL?, strong: Bool)?, Never>] = [:]
    private static var strongCache: [String: Bool] = [:]
    /// Tall cuts currently rendering in the background, by file name, so a
    /// later call for the same song doesn't start a second writer on the
    /// same temporary file.
    private static var tallRendering: Set<String> = []

    /// Posted (userInfo["key"] = artworkKey) when a background tall cut
    /// finishes, so the lock-screen path can mount the 3:4 artwork it
    /// was missing. Without this the square-only placeholder stayed
    /// mounted forever and the lock screen never went fullscreen.
    nonisolated static let didRenderTallNotification =
        Notification.Name("maoyue.elementMotion.didRenderTall")

    private static func renderTallInBackground(analysis: ElementMotionAnalysis,
                                               cover: UIImage, to url: URL, key: String) {
        inFlightLock.lock()
        guard !tallRendering.contains(url.lastPathComponent) else {
            inFlightLock.unlock()
            return
        }
        tallRendering.insert(url.lastPathComponent)
        inFlightLock.unlock()
        Task(priority: .utility) {
            do {
                try await render(analysis: analysis, cover: cover,
                                 size: CGSize(width: 720, height: 960), to: url)
                NotificationCenter.default.post(
                    name: Self.didRenderTallNotification, object: nil,
                    userInfo: ["key": key])
            } catch {
                log.warning("元素动态 3:4 后台渲染失败：\(String(describing: error), privacy: .public)")
                try? FileManager.default.removeItem(at: url)
            }
            inFlightLock.lock()
            tallRendering.remove(url.lastPathComponent)
            inFlightLock.unlock()
        }
    }

    static func loopVideos(for track: Track, cover: UIImage)
        async -> (tall: URL?, square: URL?, strong: Bool)? {
        let key = MotionCoverStore.artworkKey(track)
        inFlightLock.lock()
        if let existing = inFlight[key] {
            inFlightLock.unlock()
            return await existing.value
        }
        let task = Task { await loopVideosImpl(for: track, cover: cover) }
        inFlight[key] = task
        inFlightLock.unlock()
        let result = await task.value
        inFlightLock.lock()
        if inFlight[key] == task { inFlight[key] = nil }
        if let result {
            if strongCache.count > 64 { strongCache.removeAll() }
            strongCache[key] = result.strong
        }
        inFlightLock.unlock()
        return result
    }

    private static func loopVideosImpl(for track: Track, cover: UIImage)
        async -> (tall: URL?, square: URL?, strong: Bool)? {
        let key = MotionCoverStore.artworkKey(track)
        let directory = CodaPaths.elementMotionCovers
        // v8: text reveal layer; older cached loops lack it.
        let stem = "element-v8-\(stableHash(key))"
        let tall = directory.appendingPathComponent("\(stem)-3x4.mp4")
        let square = directory.appendingPathComponent("\(stem)-1x1.mp4")
        func usable(_ url: URL) -> Bool {
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]
                as? NSNumber)?.int64Value ?? 0
            return size > 10_000
        }
        // Cache hit with a known strength verdict skips analysis
        // entirely (256x256 scan + Vision OCR/face/animal per song).
        if usable(tall), usable(square) {
            inFlightLock.lock()
            let known = strongCache[key]
            inFlightLock.unlock()
            if let known { return (tall, square, known) }
        }
        guard let analysis = await analyse(cover: cover) else { return nil }
        if usable(tall), usable(square) { return (tall, square, analysis.isStrong) }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var tallURL: URL? = usable(tall) ? tall : nil
        var squareURL: URL? = usable(square) ? square : nil
        // Square first: it is what the player page shows. The tall cut is
        // only for the lock screen, so rendering it first made the detail
        // page wait for two 240-frame renders before anything appeared.
        if squareURL == nil {
            do {
                try await render(analysis: analysis, cover: cover,
                                 size: CGSize(width: 720, height: 720), to: square)
                if usable(square) { squareURL = square }
            } catch {
                log.warning("元素动态 1:1 渲染失败：\(String(describing: error), privacy: .public)")
                try? FileManager.default.removeItem(at: square)
            }
        }
        if tallURL == nil, squareURL != nil {
            // Player can show the square cut now; render tall in the
            // background for the lock screen instead of blocking on it.
            renderTallInBackground(analysis: analysis, cover: cover, to: tall, key: key)
        } else if tallURL == nil {
            do {
                try await render(analysis: analysis, cover: cover,
                                 size: CGSize(width: 720, height: 960), to: tall)
                if usable(tall) { tallURL = tall }
            } catch {
                log.warning("元素动态 3:4 渲染失败：\(String(describing: error), privacy: .public)")
                try? FileManager.default.removeItem(at: tall)
            }
        }
        guard tallURL != nil || squareURL != nil else { return nil }
        return (tallURL, squareURL, analysis.isStrong)
    }

    private static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 { hash ^= UInt64(byte); hash = hash &* 0x0000_0100_0000_01b3 }
        return String(hash, radix: 16)
    }

    /// 8 seconds, 30fps, H.264 high profile at 6 Mbps — the same
    /// clarity bar as the spatial sweep, since most of the frame is
    /// the sharp original cover.
    private static func render(analysis: ElementMotionAnalysis, cover: UIImage,
                               size: CGSize, to url: URL) async throws {
        let fps: Int32 = 30, total = 240
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp.mp4")
        try? FileManager.default.removeItem(at: temporary)
        let writer = try AVAssetWriter(outputURL: temporary, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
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
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
            ])
        guard writer.canAdd(input) else { throw ElementMotionError.writerSetup }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? ElementMotionError.writerSetup }
        writer.startSession(atSourceTime: .zero)

        let prepared = downscaled(cover)
        guard let coverCI = CIImage(image: prepared) else { throw ElementMotionError.writerSetup }
        let noise = noiseImage(side: 512)
        let base = composeBase(analysis: analysis, cover: coverCI, size: size)
        let queue = DispatchQueue(label: "com.maoyue.element-motion-render", qos: .utility)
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
                    let frame = compose(analysis: analysis, cover: coverCI, noise: noise,
                                        size: size, phase: phase, base: base)
                    ciContext.render(frame, to: buffer,
                                     bounds: CGRect(origin: .zero, size: size),
                                     colorSpace: CGColorSpaceCreateDeviceRGB())
                    let time = CMTime(value: CMTimeValue(index), timescale: fps)
                    guard adaptor.append(buffer, withPresentationTime: time) else {
                        appendFailed = true; break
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
            throw writer.error ?? ElementMotionError.writerSetup
        }
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: temporary, to: url)
    }

    private static func noiseImage(side: CGFloat) -> CIImage {
        let random = CIFilter(name: "CIRandomGenerator")?.outputImage ?? CIImage(color: .gray)
        return random.cropped(to: CGRect(x: 0, y: 0, width: side, height: side))
            .clampedToExtent()
            .applyingGaussianBlur(sigma: 3)
            .applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.8])
            .cropped(to: CGRect(x: 0, y: 0, width: side, height: side))
    }

    /// One frame. Base = blurred edge fill + sharp cover (same clarity
    /// contract as the spatial layer); each element then moves only
    /// inside its feathered mask.
    /// Frame-invariant parts of compose(), built once per render instead
    /// of per frame: the blurred edge-fill base (a sigma-18 Gaussian over
    /// the whole cover, 240x per cut before) and the placed masks.
    private struct ComposeBase {
        let frame: CIImage
        let coverRect: CGRect
        let placedMasks: [CoverElement: CIImage]
    }

    private static func composeBase(analysis: ElementMotionAnalysis, cover: CIImage,
                                    size: CGSize) -> ComposeBase {
        let coverRect = fitRect(of: cover.extent.size, into: size)
        // Text reveal: the base is the text-free cover; glyphs are
        // drawn back per frame in reading order. Element layers still
        // displace the original cover inside their masks, so flame /
        // water etc. stack with the reveal instead of replacing it.
        let baseCover = analysis.cleanCover.map { CIImage(cgImage: $0) } ?? cover
        let blurred = baseCover.clampedToExtent()
            .applyingGaussianBlur(sigma: 18)
            .cropped(to: baseCover.extent)
        var frame = place(blurred, in: CGRect(origin: .zero, size: size), fill: true)
            .applyingFilter("CIColorControls", parameters: [
                kCIInputBrightnessKey: -0.06, kCIInputSaturationKey: 1.05])
        frame = place(baseCover, in: coverRect, fill: false).composited(over: frame)
        // Rasterise the static base once; otherwise the blur re-runs on
        // every one of the 240 frames.
        if let cg = ciContext.createCGImage(frame, from: CGRect(origin: .zero, size: size)) {
            frame = CIImage(cgImage: cg)
        }
        var placedMasks: [CoverElement: CIImage] = [:]
        for (kind, mask) in analysis.masks {
            placedMasks[kind] = place(mask, in: coverRect, fill: false)
        }
        return ComposeBase(frame: frame, coverRect: coverRect, placedMasks: placedMasks)
    }

    private static func compose(analysis: ElementMotionAnalysis, cover: CIImage,
                                noise: CIImage, size: CGSize, phase: Double,
                                base: ComposeBase) -> CIImage {
        let coverRect = base.coverRect
        var frame = base.frame

        let t = phase * 2 * .pi
        for (kind, _) in analysis.masks {
            guard let placedMask = base.placedMasks[kind] else { continue }
            let layer: CIImage
            switch kind {
            case .flame:
                // Tongues visibly lick and sway: strong displacement on
                // a seamless circular noise path + brightness breathing.
                // (Old: scale 26 through a faint mask = invisible.)
                let flicker: Double = 0.05 + 0.07 * (0.5 + 0.5 * sin(t * 6))
                // A huge warm area is sand/wood/skin, not fire:
                // damp displacement so it only heat-shimmers.
                let flameScale: CGFloat = (analysis.coverage[.flame] ?? 0) > 0.15 ? 28 : 64
                layer = displaced(cover, noise: noise, dx: cos(t * 2) * 55,
                                  dy: sin(t * 3) * 55, scale: flameScale)
                    .applyingFilter("CIColorControls", parameters: [
                        kCIInputBrightnessKey: flicker, kCIInputSaturationKey: 1.18])
            case .water:
                // Waves visibly swell and roll across the surface.
                let swell: Double = 0.02 + 0.03 * (0.5 + 0.5 * sin(t * 2))
                let waterScale: CGFloat = (analysis.coverage[.water] ?? 0) > 0.25 ? 26 : 48
                layer = displaced(cover, noise: noise, dx: cos(t) * 70,
                                  dy: sin(t * 2) * 34, scale: waterScale)
                    .applyingFilter("CIColorControls", parameters: [
                        kCIInputBrightnessKey: swell, kCIInputSaturationKey: 1.08])
            case .cloud:
                layer = displaced(cover, noise: noise, dx: cos(t) * 60,
                                  dy: sin(t) * 16, scale: 26)
            case .hair:
                layer = displaced(cover, noise: noise, dx: cos(t * 2) * 22,
                                  dy: sin(t * 2) * 12, scale: 16)
            case .vegetation:
                layer = displaced(cover, noise: noise, dx: cos(t * 2) * 34,
                                  dy: sin(t) * 14, scale: 26)
            case .neon:
                let flicker = 0.06 + 0.10 * abs(sin(t * 6)) * (0.5 + 0.5 * sin(t))
                layer = cover.applyingFilter("CIColorControls", parameters: [
                    kCIInputBrightnessKey: flicker, kCIInputSaturationKey: 1.25])
            case .smoke:
                layer = displaced(cover, noise: noise, dx: cos(t) * 55,
                                  dy: sin(t) * 30, scale: 30)
            case .glow:
                // Shimmer: brighten inside the mask, pulsing.
                let pulse = 0.14 + 0.16 * (0.5 + 0.5 * sin(t * 4))
                layer = cover.applyingFilter("CIColorControls", parameters: [
                    kCIInputBrightnessKey: pulse, kCIInputSaturationKey: 1.1])
            }
            let placed = place(layer, in: coverRect, fill: false)
            frame = placed.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: frame,
                kCIInputMaskImageKey: placedMask,
            ])
        }
        frame = frame.cropped(to: CGRect(origin: .zero, size: size))
        return drawEyesAndParticles(frame: frame, analysis: analysis,
                                    coverRect: coverRect, size: size, phase: phase)
    }

    private static func displaced(_ image: CIImage, noise: CIImage,
                                  dx: CGFloat, dy: CGFloat, scale: CGFloat) -> CIImage {
        let extent = image.extent
        let noiseScaled = noise.transformed(by: CGAffineTransform(
            scaleX: extent.width / 512, y: extent.height / 512))
        let shifted = noiseScaled
            .transformed(by: CGAffineTransform(translationX: dx, y: dy))
            .clampedToExtent()
            .cropped(to: extent)
        return image.applyingFilter("CIDisplacementDistortion", parameters: [
            "inputDisplacementImage": shifted,
            kCIInputScaleKey: scale,
        ]).cropped(to: extent)
    }

    /// Blink (eye patch squeezes shut briefly every ~4s) and rising
    /// ember/sparkle particles, drawn over the composited frame.
    private static func drawEyesAndParticles(frame: CIImage, analysis: ElementMotionAnalysis,
                                             coverRect: CGRect, size: CGSize,
                                             phase: Double) -> CIImage {
        let blink = blinkAmount(phase: phase)
        let needsEyes = blink > 0.02 && !analysis.eyeRects.isEmpty
        let needsParticles = analysis.particleRegion != nil
        let needsReveal = analysis.textGlyphRects.count >= 2
            && analysis.textGlyphImages.count == analysis.textGlyphRects.count
        // Light sweep only when extraction failed; with a reveal the
        // glyphs themselves move and a sweep on top would double up.
        let needsText = !needsReveal && !analysis.textRects.isEmpty
        guard needsEyes || needsParticles || needsText || needsReveal,
              let cgFrame = ciContext.createCGImage(frame, from: CGRect(origin: .zero, size: size))
        else { return frame }
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { context in
            // CIImage origin is bottom-left; flip into UIKit space.
            context.cgContext.translateBy(x: 0, y: size.height)
            context.cgContext.scaleBy(x: 1, y: -1)
            context.cgContext.draw(cgFrame, in: CGRect(origin: .zero, size: size))
            context.cgContext.translateBy(x: 0, y: size.height)
            context.cgContext.scaleBy(x: 1, y: -1)
            let ui = context.cgContext
            if needsEyes {
                for rect in analysis.eyeRects {
                    let eye = CGRect(
                        x: coverRect.minX + rect.minX * coverRect.width,
                        y: coverRect.minY + rect.minY * coverRect.height,
                        width: max(rect.width * coverRect.width, 10),
                        height: max(rect.height * coverRect.height, 6))
                    // Eyelid: cover the eye with a soft skin-ish patch
                    // sampled as translucent warm tone, scaled by blink.
                    let lidHeight = eye.height * 1.6 * blink
                    ui.setFillColor(UIColor(red: 0.92, green: 0.78, blue: 0.66,
                                            alpha: 0.92 * blink).cgColor)
                    ui.fillEllipse(in: CGRect(x: eye.minX - eye.width * 0.15,
                                              y: eye.midY - lidHeight / 2,
                                              width: eye.width * 1.3, height: lidHeight))
                }
            }
            if needsReveal {
                // 1989-style reveal over the 8s loop. Phase 0 shows the
                // full text, so the first frame matches the static
                // cover (lock-screen preview consistency); glyphs then
                // fade out in reading order, rest briefly, reveal one
                // by one (fade + slight rise + left-to-right wipe, a
                // stroke-writing approximation — true stroke order is
                // not recoverable from a raster cover), hold, and loop
                // seamlessly back to the full-text first frame.
                let count = analysis.textGlyphRects.count
                for index in 0..<count {
                    let order = count > 1 ? Double(index) / Double(count - 1) : 0
                    let fadeOutStart = 0.05 + order * 0.07
                    let revealStart = 0.26 + order * 0.30
                    let progress: Double
                    if phase < fadeOutStart {
                        progress = 1
                    } else if phase < fadeOutStart + 0.05 {
                        progress = 1 - (phase - fadeOutStart) / 0.05
                    } else if phase < revealStart {
                        progress = 0
                    } else if phase < revealStart + 0.07 {
                        progress = (phase - revealStart) / 0.07
                    } else {
                        progress = 1
                    }
                    guard progress > 0.01 else { continue }
                    let eased = progress * progress * (3 - 2 * progress)
                    let rect = analysis.textGlyphRects[index]
                    var box = CGRect(
                        x: coverRect.minX + rect.minX * coverRect.width,
                        y: coverRect.minY + rect.minY * coverRect.height,
                        width: rect.width * coverRect.width,
                        height: rect.height * coverRect.height)
                    box.origin.y += (1 - eased) * min(10, box.height * 0.12)
                    ui.saveGState()
                    // Wipe: reveal left to right like a stroke being
                    // written, combined with the fade.
                    ui.clip(to: CGRect(x: box.minX, y: box.minY,
                                       width: box.width * (0.25 + 0.75 * eased),
                                       height: box.height))
                    UIImage(cgImage: analysis.textGlyphImages[index])
                        .draw(in: box, blendMode: .normal, alpha: eased)
                    ui.restoreGState()
                }
            }
            if needsText {
                // Text shimmer: a soft light band sweeps across the title
                // boxes plus a slow breathing glow. No displacement, so
                // glyphs never distort and stay readable.
                let breathe = 0.05 + 0.05 * (0.5 + 0.5 * sin(phase * 2 * .pi * 2))
                for rect in analysis.textRects {
                    let box = CGRect(
                        x: coverRect.minX + rect.minX * coverRect.width,
                        y: coverRect.minY + rect.minY * coverRect.height,
                        width: rect.width * coverRect.width,
                        height: rect.height * coverRect.height)
                        .insetBy(dx: -6, dy: -4)
                    ui.saveGState()
                    ui.clip(to: box)
                    ui.setFillColor(UIColor(white: 1, alpha: breathe).cgColor)
                    ui.fill(box)
                    let sweepX = box.minX - box.width * 0.4
                        + CGFloat(phase) * box.width * 1.8
                    let colors = [UIColor(white: 1, alpha: 0).cgColor,
                                  UIColor(white: 1, alpha: 0.28).cgColor,
                                  UIColor(white: 1, alpha: 0).cgColor] as CFArray
                    if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                                 colors: colors, locations: [0, 0.5, 1]) {
                        ui.drawLinearGradient(gradient,
                                              start: CGPoint(x: sweepX, y: box.minY),
                                              end: CGPoint(x: sweepX + box.width * 0.4, y: box.maxY),
                                              options: [])
                    }
                    ui.restoreGState()
                }
            }
            if let region = analysis.particleRegion {
                // Deterministic embers rising inside the flame/glow area.
                for i in 0..<14 {
                    let seed = Double((i * 2654435761) % 10000) / 10000
                    let seed2 = Double((i * 40503) % 10000) / 10000
                    let life = (phase + seed).truncatingRemainder(dividingBy: 1)
                    let x = coverRect.minX + (region.minX + seed2 * region.width) * coverRect.width
                        + sin((phase * 4 + seed) * 2 * .pi) * 6
                    let y = coverRect.minY + (region.maxY - life * (region.height + 0.12)) * coverRect.height
                    let radius = 1.0 + seed * 1.6
                    let alpha = sin(life * .pi) * 0.45
                    ui.setFillColor(UIColor(red: 1, green: 0.72, blue: 0.35,
                                            alpha: alpha).cgColor)
                    ui.fillEllipse(in: CGRect(x: x - radius, y: y - radius,
                                              width: radius * 2, height: radius * 2))
                }
            }
        }
        return CIImage(image: rendered) ?? frame
    }

    /// 0 = open, 1 = shut. Two blinks per 8s loop, each ~140ms.
    private static func blinkAmount(phase: Double) -> Double {
        for centre in [0.22, 0.68] {
            let distance = abs(phase - centre)
            if distance < 0.018 {
                return 0.5 + 0.5 * cos(distance / 0.018 * .pi)
            }
        }
        return 0
    }

    private static func fitRect(of imageSize: CGSize, into size: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else {
            return CGRect(origin: .zero, size: size)
        }
        let scale = min(size.width / imageSize.width, size.height / imageSize.height)
        let fitted = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(x: (size.width - fitted.width) / 2,
                      y: (size.height - fitted.height) / 2,
                      width: fitted.width, height: fitted.height)
    }

    /// Places an image into a rect (aspect-fit, or fill when asked),
    /// in canvas coordinates with CIImage's bottom-left origin handled
    /// by extent maths.
    private static func place(_ image: CIImage, in rect: CGRect, fill: Bool) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return image }
        let scale = fill
            ? max(rect.width / extent.width, rect.height / extent.height)
            : min(rect.width / extent.width, rect.height / extent.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let dx = rect.minX + (rect.width - scaled.extent.width) / 2 - scaled.extent.minX
        let dy = rect.minY + (rect.height - scaled.extent.height) / 2 - scaled.extent.minY
        return scaled.transformed(by: CGAffineTransform(translationX: dx, y: dy))
    }
}

enum ElementMotionError: Error {
    case writerSetup
}
#endif
