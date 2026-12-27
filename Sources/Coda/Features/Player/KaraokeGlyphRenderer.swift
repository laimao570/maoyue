import CoreText
import SwiftUI

/// Cached strips of the original Core Text layout preserve shaping, wrapping,
/// emoji and ruby. Only compositing changes at playback cadence; no retypesetting.
@MainActor
struct KaraokeGlyphRenderer {
    struct Tile {
        let image: CGImage
        let rect: CGRect
        let timings: [LyricTimingTextAttribute]
        /// Outside this span the glyph is wholly unsung or wholly settled.
        let begin: TimeInterval
        let finish: TimeInterval

        init(image: CGImage, rect: CGRect, timings: [LyricTimingTextAttribute]) {
            self.image = image
            self.rect = rect
            self.timings = timings
            begin = timings.map { min($0.startTime, $0.syllableStartTime, $0.wordStartTime) }.min() ?? 0
            finish = timings.map { timing in
                let span = max(timing.wordEndTime - timing.wordStartTime,
                               timing.syllableEndTime - timing.syllableStartTime, 0)
                return max(timing.endTime, timing.syllableEndTime, timing.wordEndTime) + span * 0.55 + 1
            }.max() ?? 0
        }

        func phase(at time: TimeInterval, reduced: Bool) -> KaraokeGlyphVisualState.State {
            if timings.isEmpty { return .init(reveal: 1, lift: 0, emphasis: 0, glow: 0) }
            if time < begin { return .init(reveal: 0, lift: 0, emphasis: 0, glow: 0) }
            if time > finish { return .init(reveal: 1, lift: reduced ? 0 : 1, emphasis: 0, glow: 0) }
            let states = timings.map { KaraokeGlyphVisualState.state(timing: $0, at: time) }
            return .init(
                reveal: states.map(\.reveal).reduce(0, +) / Double(states.count),
                lift: reduced ? 0 : (states.map(\.lift).max() ?? 0),
                emphasis: reduced ? 0 : (states.map(\.emphasis).max() ?? 0),
                glow: reduced ? 0 : (states.map(\.glow).max() ?? 0)
            )
        }
    }
    private var lastPhases: [SIMD4<Int16>] = []
    private var cachedScale: CGFloat = 0
    private var tiles: [Tile] = []
    private var cachedBounds: CGRect = .null
    private var attributed: NSAttributedString?
    private var timing: [LyricTimingTextAttribute] = []
    private var ranges: [NSRange] = []
    private var size: CGFloat = 0
    /// The line's own colour: the revealed glyphs' glow shadow uses it,
    /// so a coloured line glows in its own colour (MeloX) instead of
    /// white. Callers that pass white — portrait, landscape, desktop —
    /// keep exactly the white glow they had.
    private var glowColor: PlatformColor = .white

    mutating func update(line: LyricLine, words: [LyricWord], segments: [RubySegment],
                         style: RubyAttributedString.Style) {
        attributed = RubyAttributedString.make(segments, style: style)
        size = style.size
        glowColor = style.color
        cachedBounds = .null
        tiles = []
        let joined = words.map(\.text).joined()
        let source = TimedLyricTextBuilder.attributes(from: words.map {
            LyricSyllable(text: $0.text, startTime: $0.start, endTime: $0.end)
        })
        let leading = joined.count - joined.drop(while: \.isWhitespace).count
        if joined == line.text {
            timing = source
        } else if joined.trimmingCharacters(in: .whitespacesAndNewlines) == line.text {
            timing = Array(source.dropFirst(leading).prefix(line.text.count))
        } else {
            timing = [] // Unmatched source must never illuminate unrelated characters.
        }
        ranges = []
        var location = 0
        for segment in segments {
            // Keep a ruby annotation and its base together to avoid tearing readings.
            let pieces = segment.ruby == nil ? segment.text.map(String.init) : [segment.text]
            for piece in pieces {
                let length = (piece as NSString).length
                ranges.append(NSRange(location: location, length: length))
                location += length
            }
        }
    }

    /// Union of the glyphs whose visible state moved since the last call. Only
    /// these need repainting; nil when the frame would be identical.
    mutating func invalidatedRect(at time: TimeInterval) -> CGRect? {
        let reduced = Platform.isReduceMotionEnabled
        let phases = tiles.map { tile in
            let state = tile.phase(at: time, reduced: reduced)
            return SIMD4<Int16>([state.reveal, state.lift, state.emphasis, state.glow]
                .map { Int16(($0 * 128).rounded()) })
        }
        guard lastPhases.count == phases.count else {
            lastPhases = phases
            return tiles.isEmpty ? nil : cachedBounds.insetBy(dx: -size, dy: -size)
        }
        var dirty = CGRect.null
        for index in phases.indices where phases[index] != lastPhases[index] {
            dirty = dirty.union(paintedRect(tiles[index]))
        }
        lastPhases = phases
        return dirty.isNull ? nil : dirty.integral
    }

    /// Covers the glyph with its lift, swell, glow and the sweep
    /// band around the highlight front (which also lights glyphs
    /// whose own phase has not moved).
    private func paintedRect(_ tile: Tile) -> CGRect {
        tile.rect.insetBy(dx: -(size * 2.8 + tile.rect.width * 0.04 + 2),
                          dy: -(size * 0.37 + tile.rect.height * 0.04 + 2))
    }

    mutating func draw(in bounds: CGRect, context: CGContext, at time: TimeInterval, scale tileScale: CGFloat = 2) {
        guard let attributed, bounds.width > 0, bounds.height > 0 else { return }
        if cachedBounds != bounds || cachedScale != tileScale {
            cachedBounds = bounds
            cachedScale = tileScale
            lastPhases = []
            tiles = makeTiles(attributed, bounds: bounds, scale: tileScale)
        }
        guard !tiles.isEmpty else {
            RubyAttributedString.draw(attributed, in: bounds, context: context)
            return
        }
        let reduced = Platform.isReduceMotionEnabled
        let clip = context.boundingBoxOfClipPath
        // Whole-line sweep mask: one gradient front per visual row,
        // shared by every glyph in that row, with a feathered edge.
        // The front sits inside the first not-yet-sung glyph; glyphs
        // behind it are fully lit, glyphs ahead stay dim, and a soft
        // sweep band rides the front itself. (Behaviour studied from
        // accompanist-lyrics-ui, Apache-2.0; independently drawn.)
        let states = tiles.map { $0.phase(at: time, reduced: reduced) }
        var rowFront: [Int: CGFloat] = [:]
        var rowFeather: [Int: CGFloat] = [:]
        if !reduced {
            var rows: [Int: [Int]] = [:]
            for index in tiles.indices {
                let key = Int((tiles[index].rect.minY / max(size, 1)).rounded())
                rows[key, default: []].append(index)
            }
            for (_, indices) in rows {
                let ordered = indices.sorted { tiles[$0].rect.minX < tiles[$1].rect.minX }
                guard let first = ordered.first, let last = ordered.last else { continue }
                let rowWidth = tiles[last].rect.maxX - tiles[first].rect.minX
                let feather = min(max(size * 0.9, rowWidth * 0.06), size * 1.6)
                var front = tiles[last].rect.maxX + feather * 2
                for index in ordered where states[index].reveal < 1 {
                    front = tiles[index].rect.minX
                        + tiles[index].rect.width * CGFloat(states[index].reveal)
                    break
                }
                if ordered.allSatisfy({ states[$0].reveal <= 0 }) {
                    front = tiles[first].rect.minX - feather
                }
                for index in ordered {
                    rowFront[index] = front
                    rowFeather[index] = feather
                }
            }
        }
        for index in tiles.indices where paintedRect(tiles[index]).intersects(clip) {
            let tile = tiles[index]
            let state = states[index]
            let front = rowFront[index]
            let feather = rowFeather[index] ?? 0
            // The feathered front pre-lights the next glyph's edge
            // even before its own reveal starts.
            let frontReaches = front.map { tile.rect.minX < $0 + feather } ?? false
            context.saveGState()
            let scale = 1 + CGFloat(state.emphasis) * 0.075
            context.translateBy(x: tile.rect.midX, y: tile.rect.midY + CGFloat(state.lift) * size * 0.065)
            context.scaleBy(x: scale, y: scale)
            let rect = CGRect(x: -tile.rect.width / 2, y: -tile.rect.height / 2,
                              width: tile.rect.width, height: tile.rect.height)
            context.setAlpha(0.28)
            context.draw(tile.image, in: rect)
            if state.reveal > 0 || frontReaches {
                context.setAlpha(1)
                // Shadow is applied to the revealed layer, so unsung ink cannot glow.
                if state.glow > 0.004 {
                    context.setShadow(offset: .zero, blur: size * 0.24,
                                      color: glowColor.withAlphaComponent(state.glow * 0.65).cgColor)
                }
                if let front, feather > 0 {
                    // Mask this glyph by the row's gradient: opaque
                    // behind the front, feathering to clear ahead of
                    // it. Bounded layer: an open-ended one covers the
                    // whole line per glyph.
                    let localFront = (front - tile.rect.midX) / scale
                    let localFeather = feather / scale
                    context.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
                    context.draw(tile.image, in: rect)
                    context.setBlendMode(.destinationIn)
                    context.drawLinearGradient(Self.wipeGradient,
                        start: CGPoint(x: localFront - localFeather, y: 0),
                        end: CGPoint(x: localFront + localFeather, y: 0),
                        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                    context.endTransparencyLayer()
                    // Sweep band: a second, brighter pass peaked at
                    // the front, so the light visibly travels.
                    let bandDistance = abs(tile.rect.midX - front)
                    if bandDistance < feather * 1.6 {
                        context.setShadow(offset: .zero, blur: size * 0.3,
                                          color: glowColor.withAlphaComponent(0.5).cgColor)
                        context.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
                        context.draw(tile.image, in: rect)
                        context.setBlendMode(.destinationIn)
                        context.drawLinearGradient(Self.sweepGradient,
                            start: CGPoint(x: localFront - localFeather * 1.6, y: 0),
                            end: CGPoint(x: localFront + localFeather * 1.6, y: 0),
                            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                        context.endTransparencyLayer()
                    }
                } else if state.reveal >= 1 {
                    context.draw(tile.image, in: rect)
                } else {
                    context.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
                    context.draw(tile.image, in: rect)
                    context.setBlendMode(.destinationIn)
                    let glyphFeather = min(rect.width * 0.45, size * 0.22)
                    let glyphFront = rect.minX - glyphFeather
                        + (rect.width + 2 * glyphFeather) * CGFloat(state.reveal)
                    context.drawLinearGradient(Self.wipeGradient,
                        start: CGPoint(x: glyphFront - glyphFeather, y: 0),
                        end: CGPoint(x: glyphFront + glyphFeather, y: 0),
                        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                    context.endTransparencyLayer()
                }
            }
            context.restoreGState()
        }
    }

    private static let wipeGradient = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceGray(),
        colors: [CGColor(gray: 1, alpha: 1),
                 CGColor(gray: 1, alpha: 0.85),
                 CGColor(gray: 1, alpha: 0)] as CFArray,
        locations: [0, 0.55, 1])!

    /// Alpha peaks at the sweep front and falls away both sides.
    private static let sweepGradient = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceGray(),
        colors: [CGColor(gray: 1, alpha: 0),
                 CGColor(gray: 1, alpha: 0.55),
                 CGColor(gray: 1, alpha: 0)] as CFArray,
        locations: [0, 0.5, 1])!

    private func makeTiles(_ string: NSAttributedString, bounds: CGRect, scale: CGFloat) -> [Tile] {
        let fitted = RubyAttributedString.fittedSize(string, width: bounds.width)
        let height = max(bounds.height, ceil(fitted.height))
        let width = bounds.width
        guard width.isFinite, height.isFinite, width < 8192, height < 16384,
              let bitmap = CGContext(data: nil, width: Int(ceil(width * scale)), height: Int(ceil(height * scale)),
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        bitmap.scaleBy(x: scale, y: scale)
        bitmap.textMatrix = .identity
        let framesetter = CTFramesetterCreateWithAttributedString(string)
        let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(0, 0),
            CGPath(rect: CGRect(x: 0, y: 0, width: width, height: height), transform: nil), nil)
        CTFrameDraw(frame, bitmap)
        guard let image = bitmap.makeImage() else { return [] }
        let lines = CTFrameGetLines(frame) as! [CTLine]
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRangeMake(0, 0), &origins)
        var characterRanges: [NSRange] = []
        var offset = 0
        for character in string.string {
            let length = String(character).utf16.count
            characterRanges.append(NSRange(location: offset, length: length))
            offset += length
        }
        var result: [Tile] = []
        var top = height
        for (index, line) in lines.enumerated() {
            let origin = origins[index]
            var descent: CGFloat = 0
            CTLineGetTypographicBounds(line, nil, &descent, nil)
            let bottom = index == lines.count - 1 ? 0 : max(0, origin.y - descent - 1)
            let lineRange = CTLineGetStringRange(line)
            let nsLine = NSRange(location: lineRange.location, length: lineRange.length)
            for range in ranges {
                let intersection = NSIntersectionRange(range, nsLine)
                guard intersection.length > 0,
                      !(string.string as NSString).substring(with: intersection).allSatisfy(\.isWhitespace) else { continue }
                let first = CTLineGetOffsetForStringIndex(line, intersection.location, nil) + origin.x
                let last = CTLineGetOffsetForStringIndex(line, NSMaxRange(intersection), nil) + origin.x
                // Pad the crop past the advance box: bold glyph
                // ink overhangs its advance (first character
                // especially), and cropping exactly to the
                // advance sliced the left stroke off on device
                // （「和光也同尘」和字被切）. Neighbouring tiles
                // overlap in transparent margins only.
                let pad = size * 0.10 * scale
                let left = max(0, floor(min(first, last) * scale - pad))
                let right = min(CGFloat(image.width),
                                ceil(max(first, last) * scale + pad))
                let crop = CGRect(x: left, y: floor((height - top) * scale),
                                  width: right - left, height: ceil((top - bottom) * scale))
                guard crop.width > 0, crop.height > 0, let piece = image.cropping(to: crop) else { continue }
                let indices = characterRanges.indices.filter {
                    NSIntersectionRange(characterRanges[$0], intersection).length > 0
                }
                let times = indices.compactMap { $0 < timing.count ? timing[$0] : nil }
                result.append(Tile(image: piece,
                    rect: CGRect(x: bounds.minX + crop.minX / scale, y: bounds.maxY - crop.maxY / scale,
                                 width: crop.width / scale, height: crop.height / scale), timings: times))
            }
            top = bottom
        }
        return result
    }
}

/// Timing is absolute: pause and seek never leave an independent animation running.
enum KaraokeGlyphVisualState {
    struct State {
        let reveal: Double
        let lift: Double
        let emphasis: Double
        let glow: Double
    }

    static func state(timing: LyricTimingTextAttribute, at time: TimeInterval) -> State {
        guard !timing.isWhitespace else { return State(reveal: time >= timing.startTime ? 1 : 0, lift: 0, emphasis: 0, glow: 0) }
        // CJK long tones qualify a little earlier: a held Chinese
        // word is usually shorter than a held Latin syllable, and
        // its characters lift/glow in stagger on the word's span.
        let threshold: TimeInterval = timing.isCJK ? 0.8 : 0.95
        let reveal = LyricHighlightRevealProgress.progress(playbackTime: time, timing: timing,
            detectionMode: .character, durationThreshold: threshold)
        let progress = min(1, max(0, (time - timing.startTime) / max(0.001, timing.endTime - timing.startTime + 0.32)))
        let baseLift = progress * progress * (3 - 2 * progress)
        let emphasis = LyricLongToneEmphasis.state(playbackTime: time, timing: timing,
            detectionMode: .character, durationThreshold: threshold)
        let lift = timing.isCJK && emphasis.isLongTone
            ? max(baseLift, emphasis.envelope * 0.9)
            : baseLift
        let attack = min(1, max(0, (time - timing.startTime) / 0.12))
        let tail = min(1, max(0, 1 - (time - timing.endTime) / 0.55))
        return State(reveal: reveal, lift: lift,
                     emphasis: emphasis.envelope * emphasis.expansionAmount,
                     glow: max(emphasis.envelope * emphasis.glowAmount, attack * tail * 0.48))
    }
}
