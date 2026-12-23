#if os(iOS)
import AVFoundation
import CoreImage
import Foundation
import UIKit
import os

/// Shared per-character timing for the lyric cover, used by both the
/// live player view (`LyricCoverView`) and the rendered lock-screen
/// loop below, so the two surfaces light up identically.
///
/// Real syllable timings win when the line carries them; a line with
/// only line-level timing gets its characters spread evenly over the
/// line's sung span (its authored duration, else until the next line,
/// capped so a long instrumental gap does not stretch the wipe).
enum LyricCoverTiming {
    struct CharacterTiming: Hashable, Sendable {
        let text: String
        let start: TimeInterval
        let end: TimeInterval
    }

    /// When the line stops being sung. Never before it starts.
    static func lineEnd(_ line: TimedLyricLine, next: TimedLyricLine?) -> TimeInterval {
        var end = line.time
        if let duration = line.duration, duration > 0 {
            end = max(end, line.time + duration)
        }
        if let last = line.syllables.last {
            end = max(end, last.endTime)
        }
        if end <= line.time {
            end = next.map { max($0.time, line.time + 0.8) } ?? (line.time + 4)
        }
        return end
    }

    static func characters(for line: TimedLyricLine,
                           next: TimedLyricLine?) -> [CharacterTiming] {
        if !line.syllables.isEmpty {
            var result: [CharacterTiming] = []
            var previous: LyricSyllable?
            for syllable in line.syllables {
                // YRC syllables often drop the spaces between Latin
                // words; put one back so the cover reads as words,
                // not one long run. CJK syllables join directly.
                if let previous,
                   needsSpace(between: previous.text, and: syllable.text) {
                    result.append(CharacterTiming(
                        text: " ",
                        start: previous.endTime,
                        end: max(previous.endTime, syllable.startTime)))
                }
                result.append(contentsOf: split(
                    syllable.text,
                    from: syllable.startTime,
                    to: max(syllable.endTime, syllable.startTime + 0.05)))
                previous = syllable
            }
            if !result.isEmpty { return result }
        }

        let graphemes = Array(line.text)
        guard !graphemes.isEmpty else { return [] }
        // Even spread, but cap the per-character pace: a line followed
        // by a 20-second gap is sung in a few seconds, not twenty.
        let cap = line.time + max(1.2, Double(graphemes.count) * 0.45)
        let end = min(lineEnd(line, next: next), cap)
        let span = max(end - line.time, 0.4)
        return graphemes.enumerated().map { index, grapheme in
            let start = line.time + span * Double(index) / Double(graphemes.count)
            return CharacterTiming(
                text: String(grapheme),
                start: start,
                end: start + span / Double(graphemes.count))
        }
    }

    /// Alpha and frontier glow for one character at `time`.
    /// Unsung characters sit dim, sung ones are full white, and a
    /// soft brightness bump travels with the singing frontier
    /// (the 流光), peaking as each character is sung.
    static func emphasis(for character: CharacterTiming,
                         at time: TimeInterval) -> (alpha: Double, glow: Double) {
        let dim = 0.38
        let alpha: Double
        if time <= character.start {
            alpha = dim
        } else if time >= character.end {
            alpha = 1
        } else {
            let fraction = (time - character.start)
                / max(character.end - character.start, 0.01)
            let smooth = fraction * fraction * (3 - 2 * fraction)
            alpha = dim + (1 - dim) * smooth
        }
        let midpoint = (character.start + character.end) / 2
        let distance = (time - midpoint) / 0.22
        let glow = exp(-distance * distance)
        return (alpha, glow)
    }

    private static func split(_ text: String,
                              from start: TimeInterval,
                              to end: TimeInterval) -> [CharacterTiming] {
        let graphemes = Array(text)
        guard !graphemes.isEmpty else { return [] }
        let span = max(end - start, 0.01)
        return graphemes.enumerated().map { index, grapheme in
            let characterStart = start + span * Double(index) / Double(graphemes.count)
            return CharacterTiming(
                text: String(grapheme),
                start: characterStart,
                end: characterStart + span / Double(graphemes.count))
        }
    }

    private static func needsSpace(between left: String, and right: String) -> Bool {
        guard let last = left.last, let first = right.first,
              !last.isWhitespace, !first.isWhitespace else { return false }
        return isLatinWordCharacter(last) && isLatinWordCharacter(first)
    }

    private static func isLatinWordCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII
        }
    }
}

/// Third dynamic-cover layer: the lyric itself is the moving cover.
///
/// Renders an 8-second seamless loop (720x960 for the lock screen,
/// 720x720 for the player, 24 fps, H.264 at 4.5 Mbps — the same
/// spec) from one sung segment: the
/// cover blurred and darkened behind, the current line large with
/// characters lighting up karaoke-style along the real lyric
/// timeline, the next line small underneath. With no cover image
/// the same layout renders on a black card.
///
/// The segment starts at a line boundary — the line being sung at
/// `startTime` (or at the live playback position when this track is
/// the one playing), otherwise the first sung line — so the loop
/// restart lands on a line start. The cache key carries the track's
/// artwork key plus a hash of the lyrics, so a corrected lyric or a
/// different cover re-renders instead of reusing a stale loop; the
/// first rendered segment for a key is the one that stays cached.
///
/// `renderLoop` takes the shared heavy-work slot itself (like the
/// render): callers must not already hold it, and
/// should mount `cached` first and pass the settle gate before
/// calling, exactly as with the other cover layers.
enum LyricCoverRenderer {
    private static let log = Logger(subsystem: "com.maoyue.app", category: "lyric-cover")
    private static let ciContext = CIContext()
    private static let loopSeconds: TimeInterval = 8
    private static let framesPerSecond: Int32 = 24
    /// Cache growth guard: one pair of files per track/lyric version.
    private static let maximumCachedFiles = 40

    // MARK: - Cache

    /// `caches/<namespace>/lyric-covers`, beside the other cover
    /// caches. Derived from the motion-cover directory so the
    /// namespace stays whatever `CodaPaths` says it is.
    private static var directory: URL {
        CodaPaths.motionCovers
            .deletingLastPathComponent()
            .appendingPathComponent("lyric-covers", isDirectory: true)
    }

    /// Cache-only lookup, no render and no settle wait: either cut
    /// may be missing; both nil when nothing usable is on disk.
    static func cached(for track: Track,
                       lyrics: [TimedLyricLine]) -> (tall: URL?, square: URL?) {
        let (tall, square) = loopURLs(for: track, lyrics: lyrics)
        return (usable(tall) ? tall : nil, usable(square) ? square : nil)
    }

    static func cached(for track: Track,
                       lyrics: ParsedLyrics) -> (tall: URL?, square: URL?) {
        cached(for: track, lyrics: lyrics.synchronizedLines)
    }

    private static func loopURLs(for track: Track,
                                 lyrics: [TimedLyricLine]) -> (tall: URL, square: URL) {
        let key = MotionCoverStore.artworkKey(track) + "|" + lyricsHash(lyrics)
        let stem = "lyric-v1-\(stableHash(key))"
        return (directory.appendingPathComponent("\(stem)-3x4.mp4"),
                directory.appendingPathComponent("\(stem)-1x1.mp4"))
    }

    private static func usable(_ url: URL) -> Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]
            as? NSNumber)?.int64Value ?? 0
        return size > 10_000
    }

    private static func lyricsHash(_ lyrics: [TimedLyricLine]) -> String {
        var material = ""
        material.reserveCapacity(lyrics.count * 24)
        for line in lyrics {
            material += "\(line.time.bitPattern),\(line.duration?.bitPattern ?? 0),\(line.text);"
            for syllable in line.syllables {
                material += "\(syllable.startTime.bitPattern)-\(syllable.endTime.bitPattern)\(syllable.text),"
            }
            material += "|"
        }
        return stableHash(material)
    }

    private static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 { hash ^= UInt64(byte); hash = hash &* 0x0000_0100_0000_01b3 }
        return String(hash, radix: 16)
    }

    // MARK: - Render entry points

    /// Renders (or reuses) both cuts. Returns whatever is usable —
    /// a token cancelled between cuts still returns the finished
    /// one. Both nil when there are no sung lines to show or the
    /// render was cancelled before either cut finished.
    ///
    /// - Parameter cover: the still cover; nil renders the black
    ///   card. The cache key does not include the image itself (the
    ///   artwork key already carries the cover URL), so a nil-cover
    ///   render for a track whose cover arrives later would keep
    ///   serving the black card — pass the cover when it is known.
    /// - Parameter startTime: playback position whose line opens
    ///   the loop. Nil uses the live position when `track` is the
    ///   playing track, else the first sung line.
    static func renderLoop(for track: Track,
                           cover: UIImage?,
                           lyrics: [TimedLyricLine],
                           token: CoverWorkToken,
                           startTime: TimeInterval? = nil) async -> (tall: URL?, square: URL?) {
        let cachedPair = cached(for: track, lyrics: lyrics)
        if cachedPair.tall != nil, cachedPair.square != nil { return cachedPair }
        guard !token.isCancelled else { return cachedPair }

        let (tall, square) = loopURLs(for: track, lyrics: lyrics)
        let flightKey = tall.lastPathComponent
        while true {
            inFlightLock.lock()
            if let existing = inFlight[flightKey] {
                let existingToken = inFlightTokens[flightKey]
                inFlightLock.unlock()
                let result = await existing.value
                // Joined a render a track change already cancelled:
                // start fresh instead of reporting its empty result.
                if existingToken?.isCancelled == true, !token.isCancelled,
                   result.tall == nil, result.square == nil {
                    continue
                }
                return result
            }
            let task = Task {
                await renderLoopImpl(for: track, cover: cover, lyrics: lyrics,
                                     token: token, startTime: startTime,
                                     tall: tall, square: square)
            }
            inFlight[flightKey] = task
            inFlightTokens[flightKey] = token
            inFlightLock.unlock()
            token.onCancel { task.cancel() }
            let result = await task.value
            inFlightLock.lock()
            if inFlight[flightKey] == task {
                inFlight[flightKey] = nil
                inFlightTokens[flightKey] = nil
            }
            inFlightLock.unlock()
            return result
        }
    }

    static func renderLoop(for track: Track,
                           cover: UIImage?,
                           lyrics: ParsedLyrics,
                           token: CoverWorkToken,
                           startTime: TimeInterval? = nil) async -> (tall: URL?, square: URL?) {
        await renderLoop(for: track, cover: cover,
                         lyrics: lyrics.synchronizedLines,
                         token: token, startTime: startTime)
    }

    // The player page and the lock-screen path can ask for the same
    // loop at the same moment; without dedupe both would write the
    // same temporary file.
    private static let inFlightLock = NSLock()
    private static var inFlight: [String: Task<(tall: URL?, square: URL?), Never>] = [:]
    private static var inFlightTokens: [String: CoverWorkToken] = [:]

    private static func renderLoopImpl(for track: Track,
                                       cover: UIImage?,
                                       lyrics: [TimedLyricLine],
                                       token: CoverWorkToken,
                                       startTime: TimeInterval?,
                                       tall: URL,
                                       square: URL) async -> (tall: URL?, square: URL?) {
        let sung = lyrics
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.time < $1.time }
        guard !sung.isEmpty else { return (nil, nil) }

        // One heavy job at a time across every cover layer.
        guard await CoverWorkGate.acquireHeavy(token) else {
            return cached(for: track, lyrics: lyrics)
        }
        let result = await renderHeavy(track: track, cover: cover, sung: sung,
                                       token: token, startTime: startTime,
                                       tall: tall, square: square)
        await CoverWorkGate.releaseHeavy()
        return result
    }

    private static func renderHeavy(track: Track,
                                    cover: UIImage?,
                                    sung: [TimedLyricLine],
                                    token: CoverWorkToken,
                                    startTime: TimeInterval?,
                                    tall: URL,
                                    square: URL) async -> (tall: URL?, square: URL?) {
        let segment = await makeSegment(sung: sung, track: track, startTime: startTime)
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)

        var tallURL: URL? = usable(tall) ? tall : nil
        var squareURL: URL? = usable(square) ? square : nil
        // Square first: it is what the player page shows; the tall
        // cut only serves the lock screen.
        let cuts: [(size: CGSize, url: URL, isTall: Bool)] = [
            (CGSize(width: 720, height: 720), square, false),
            (CGSize(width: 720, height: 960), tall, true),
        ]
        for cut in cuts {
            if token.isCancelled { break }
            if cut.isTall ? tallURL != nil : squareURL != nil { continue }
            do {
                try await render(segment: segment, cover: cover,
                                 size: cut.size, to: cut.url, token: token)
                if usable(cut.url) {
                    if cut.isTall { tallURL = cut.url } else { squareURL = cut.url }
                }
            } catch {
                if !token.isCancelled {
                    log.warning("歌词封面渲染失败：\(String(describing: error), privacy: .public)")
                }
                try? FileManager.default.removeItem(at: cut.url)
            }
        }
        if tallURL != nil || squareURL != nil { pruneCache() }
        return (tallURL, squareURL)
    }

    private static func pruneCache() {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys),
              files.count > maximumCachedFiles else { return }
        let dated = files.map { url in
            (url, (try? url.resourceValues(forKeys: Set(keys)))?
                .contentModificationDate ?? .distantPast)
        }.sorted { $0.1 > $1.1 }
        for (url, _) in dated.dropFirst(maximumCachedFiles) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Segment selection

    /// One loop's worth of lyric: the lines overlapping the 8-second
    /// window, each with the line that follows it (for the small
    /// next-line text, which may sit past the window's end).
    private struct Segment {
        let start: TimeInterval
        let lines: [(line: TimedLyricLine, next: TimedLyricLine?)]
    }

    private static func makeSegment(sung: [TimedLyricLine],
                                    track: Track,
                                    startTime: TimeInterval?) async -> Segment {
        var anchor = startTime
        if anchor == nil {
            // The line being sung right now, when this is the
            // playing track; otherwise the loop opens on the first
            // sung line.
            anchor = await MainActor.run {
                PlayerService.shared.currentTrack?.id == track.id
                    ? PlayerService.shared.lyricsCursor.playbackTime
                    : nil
            }
        }
        var startIndex = 0
        if let anchor, anchor.isFinite {
            // Last line that has already started; before the first
            // line this stays 0.
            startIndex = sung.lastIndex { $0.time <= anchor } ?? 0
        }
        let start = sung[startIndex].time
        var lines: [(line: TimedLyricLine, next: TimedLyricLine?)] = []
        for index in startIndex..<sung.count {
            let line = sung[index]
            if line.time >= start + loopSeconds { break }
            let next = index + 1 < sung.count ? sung[index + 1] : nil
            lines.append((line, next))
        }
        return Segment(start: start, lines: lines)
    }

    // MARK: - Frame layout

    /// A line typeset for one canvas size: every character placed,
    /// so a frame is just a colour choice per character.
    private struct LaidOutLine {
        struct Glyph {
            let timing: LyricCoverTiming.CharacterTiming
            let origin: CGPoint
        }
        let line: TimedLyricLine
        let glyphs: [Glyph]
        let font: UIFont
        let nextText: String?
        let nextFont: UIFont
        let nextOrigin: CGPoint
    }

    private static func layout(segment: Segment, size: CGSize) -> [LaidOutLine] {
        let maxWidth = size.width * 0.82
        let centerY = size.height * (size.height > size.width ? 0.44 : 0.46)
        let baseSize: CGFloat = size.height > size.width ? 56 : 50
        let nextFont = UIFont.systemFont(
            ofSize: size.height > size.width ? 30 : 28, weight: .medium)

        return segment.lines.map { entry in
            let characters = LyricCoverTiming.characters(
                for: entry.line, next: entry.next)
            var fontSize = baseSize
            var rows: [[(timing: LyricCoverTiming.CharacterTiming, width: CGFloat)]] = []
            var font = UIFont.systemFont(ofSize: fontSize, weight: .bold)
            // Shrink until the wrapped block fits its band; a long
            // line gets smaller type instead of overflowing.
            while true {
                font = UIFont.systemFont(ofSize: fontSize, weight: .bold)
                rows = wrap(characters, font: font, maxWidth: maxWidth)
                let height = CGFloat(rows.count) * font.lineHeight * 1.18
                if (rows.count <= 4 && height <= size.height * 0.42)
                    || fontSize <= 30 {
                    break
                }
                fontSize -= 3
            }
            let rowHeight = font.lineHeight * 1.18
            let blockHeight = CGFloat(rows.count) * rowHeight
            var glyphs: [LaidOutLine.Glyph] = []
            for (rowIndex, row) in rows.enumerated() {
                let rowWidth = row.reduce(CGFloat(0)) { $0 + $1.width }
                var x = (size.width - rowWidth) / 2
                let y = centerY - blockHeight / 2 + CGFloat(rowIndex) * rowHeight
                for item in row {
                    glyphs.append(.init(timing: item.timing,
                                        origin: CGPoint(x: x, y: y)))
                    x += item.width
                }
            }
            let nextText = entry.next.map {
                truncated($0.text, font: nextFont, maxWidth: maxWidth)
            }
            let nextWidth = nextText.map {
                ($0 as NSString).size(withAttributes: [.font: nextFont]).width
            } ?? 0
            let nextOrigin = CGPoint(
                x: (size.width - nextWidth) / 2,
                y: centerY + blockHeight / 2 + 30)
            return LaidOutLine(line: entry.line, glyphs: glyphs, font: font,
                               nextText: nextText, nextFont: nextFont,
                               nextOrigin: nextOrigin)
        }
    }

    /// Greedy wrap that keeps Latin words whole and breaks CJK
    /// between characters.
    private static func wrap(
        _ characters: [LyricCoverTiming.CharacterTiming],
        font: UIFont,
        maxWidth: CGFloat
    ) -> [[(timing: LyricCoverTiming.CharacterTiming, width: CGFloat)]] {
        typealias Item = (timing: LyricCoverTiming.CharacterTiming, width: CGFloat)
        func width(of text: String) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: font]).width
        }
        // Tokenise: runs of Latin word characters stay together,
        // everything else (CJK, punctuation, spaces) is its own token.
        var tokens: [[Item]] = []
        var word: [Item] = []
        func flushWord() {
            if !word.isEmpty { tokens.append(word); word = [] }
        }
        for character in characters {
            let item: Item = (character, width(of: character.text))
            if character.text.count == 1,
               let scalar = character.text.unicodeScalars.first,
               scalar.isASCII,
               CharacterSet.alphanumerics.contains(scalar)
                || character.text == "'" || character.text == "’" {
                word.append(item)
            } else {
                flushWord()
                tokens.append([item])
            }
        }
        flushWord()

        var rows: [[Item]] = []
        var row: [Item] = []
        var rowWidth: CGFloat = 0
        for token in tokens {
            let tokenWidth = token.reduce(CGFloat(0)) { $0 + $1.width }
            let isSpace = token.count == 1 && token[0].timing.text == " "
            if isSpace, row.isEmpty { continue }
            if !row.isEmpty, rowWidth + tokenWidth > maxWidth {
                while row.last?.timing.text == " " { row.removeLast() }
                if !row.isEmpty { rows.append(row) }
                row = []
                rowWidth = 0
                if isSpace { continue }
            }
            row.append(contentsOf: token)
            rowWidth += tokenWidth
        }
        while row.last?.timing.text == " " { row.removeLast() }
        if !row.isEmpty { rows.append(row) }
        return rows.isEmpty ? [[]] : rows
    }

    private static func truncated(_ text: String, font: UIFont,
                                  maxWidth: CGFloat) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.count > 1,
              (result as NSString).size(withAttributes: [.font: font]).width > maxWidth {
            result = String(result.dropLast().dropLast()) + "…"
            if result.hasSuffix("……") { result = String(result.dropLast()) }
        }
        return result
    }

    // MARK: - Background

    /// The blurred, darkened cover (or black card), rasterised once
    /// per cut: re-running a full-frame Gaussian on every one of the
    /// 192 frames is what made earlier cover renders expensive.
    private static func backgroundImage(cover: UIImage?, size: CGSize) -> CGImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { context in
            let rect = CGRect(origin: .zero, size: size)
            if let cover, let blurred = blurredCover(cover, size: size) {
                // UIImage drawing, not CGContext.draw: this context
                // is UIKit-flipped, and a raw CGImage draw in it
                // would land upside down.
                UIImage(cgImage: blurred).draw(in: rect)
            } else {
                // Black card: a near-black diagonal, not flat black,
                // so the card still reads as artwork on the lock screen.
                let colors = [UIColor(red: 0.10, green: 0.11, blue: 0.14, alpha: 1).cgColor,
                              UIColor.black.cgColor] as CFArray
                if let gradient = CGGradient(
                    colorsSpace: CGColorSpaceCreateDeviceRGB(),
                    colors: colors, locations: [0, 1]) {
                    context.cgContext.drawLinearGradient(
                        gradient,
                        start: .zero,
                        end: CGPoint(x: size.width, y: size.height),
                        options: [])
                }
            }
            // Dark scrim, heavier at the edges, so white lyric type
            // stays readable over a bright cover.
            let scrim = [UIColor.black.withAlphaComponent(0.52).cgColor,
                         UIColor.black.withAlphaComponent(0.30).cgColor,
                         UIColor.black.withAlphaComponent(0.58).cgColor] as CFArray
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: scrim, locations: [0, 0.5, 1]) {
                context.cgContext.drawLinearGradient(
                    gradient,
                    start: .zero,
                    end: CGPoint(x: 0, y: size.height),
                    options: [])
            }
        }
        return rendered.cgImage
    }

    private static func blurredCover(_ cover: UIImage, size: CGSize) -> CGImage? {
        let prepared = downscaled(cover)
        guard let input = CIImage(image: prepared) else { return nil }
        let extent = input.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        let scale = max(size.width / extent.width, size.height / extent.height)
        let transform = CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(
                translationX: (size.width - extent.width * scale) / 2,
                y: (size.height - extent.height * scale) / 2))
        let filled = input.transformed(by: transform)
        let blurred = filled.clampedToExtent()
            .applyingGaussianBlur(sigma: 36)
            .cropped(to: CGRect(origin: .zero, size: size))
            .applyingFilter("CIColorControls", parameters: [
                kCIInputBrightnessKey: -0.10,
                kCIInputSaturationKey: 1.12,
            ])
        return ciContext.createCGImage(
            blurred, from: CGRect(origin: .zero, size: size))
    }

    private static func downscaled(_ image: UIImage) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > 1080 else { return image }
        let scale = 1080 / longest
        let size = CGSize(width: image.size.width * scale,
                          height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    // MARK: - Video writer

    private enum RenderError: Error { case writerSetup }

    /// 8 seconds, 24 fps (192 frames), H.264 high profile at
    /// 4.5 Mbps on a 720-wide canvas.
    /// Frames are drawn with CoreGraphics into the writer's pixel
    /// buffers; the token is checked every frame because this loop
    /// runs on a dispatch queue where `Task.isCancelled` is false.
    private static func render(segment: Segment,
                               cover: UIImage?,
                               size: CGSize,
                               to url: URL,
                               token: CoverWorkToken) async throws {
        if token.isCancelled { throw CancellationError() }
        let total = Int(loopSeconds) * Int(framesPerSecond)
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp.mp4")
        try? FileManager.default.removeItem(at: temporary)
        let writer = try AVAssetWriter(outputURL: temporary, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 4_500_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: framesPerSecond,
                AVVideoMaxKeyFrameIntervalKey: framesPerSecond,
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
        guard writer.canAdd(input) else {
            try? FileManager.default.removeItem(at: temporary)
            throw RenderError.writerSetup
        }
        writer.add(input)
        guard writer.startWriting() else {
            try? FileManager.default.removeItem(at: temporary)
            throw writer.error ?? RenderError.writerSetup
        }
        writer.startSession(atSourceTime: .zero)

        guard let background = backgroundImage(cover: cover, size: size),
              !token.isCancelled else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: temporary)
            throw token.isCancelled ? CancellationError() : RenderError.writerSetup
        }
        let laidOut = layout(segment: segment, size: size)
        let queue = DispatchQueue(label: "com.maoyue.lyric-cover-render", qos: .utility)
        var index = 0
        var appendFailed = false
        var finished = false
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            input.requestMediaDataWhenReady(on: queue) {
                guard !finished else { return }
                while input.isReadyForMoreMediaData && index < total {
                    if token.isCancelled {
                        finished = true
                        input.markAsFinished()
                        writer.cancelWriting()
                        continuation.resume()
                        return
                    }
                    var pixelBuffer: CVPixelBuffer?
                    if let pool = adaptor.pixelBufferPool {
                        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
                    }
                    guard let buffer = pixelBuffer else {
                        appendFailed = true
                        break
                    }
                    let time = segment.start
                        + Double(index) / Double(framesPerSecond)
                    drawFrame(into: buffer, size: size, background: background,
                              laidOut: laidOut, segment: segment, at: time)
                    let presentation = CMTime(value: CMTimeValue(index),
                                              timescale: framesPerSecond)
                    guard adaptor.append(buffer, withPresentationTime: presentation) else {
                        appendFailed = true
                        break
                    }
                    index += 1
                }
                if index >= total || appendFailed {
                    finished = true
                    input.markAsFinished()
                    writer.finishWriting { continuation.resume() }
                }
            }
        }
        if token.isCancelled {
            try? FileManager.default.removeItem(at: temporary)
            throw CancellationError()
        }
        guard !appendFailed, writer.status == .completed else {
            try? FileManager.default.removeItem(at: temporary)
            throw writer.error ?? RenderError.writerSetup
        }
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: temporary, to: url)
    }

    private static func drawFrame(into buffer: CVPixelBuffer,
                                  size: CGSize,
                                  background: CGImage,
                                  laidOut: [LaidOutLine],
                                  segment: Segment,
                                  at time: TimeInterval) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(
                data: base,
                width: Int(size.width),
                height: Int(size.height),
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }
        // Pixel buffers are bottom-up; flip once so image and text
        // drawing below use top-left coordinates.
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(background, in: CGRect(origin: .zero, size: size))

        guard let current = laidOut.last(where: { $0.line.time <= time })
                ?? laidOut.first else { return }

        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }

        // Line entrance: the new line rises a few points and fades
        // in over its first third of a second, mirroring the player
        // view's line-change transition.
        let lineAge = max(time - current.line.time, 0)
        let entrance = min(lineAge / 0.3, 1)
        let rise = CGFloat(1 - entrance) * 12
        let entranceAlpha = 0.35 + 0.65 * entrance

        for glyph in current.glyphs {
            let emphasis = LyricCoverTiming.emphasis(for: glyph.timing, at: time)
            // Warm tint at the singing frontier, plain white elsewhere.
            let color = UIColor(
                red: 1,
                green: 1 - 0.08 * emphasis.glow,
                blue: 1 - 0.25 * emphasis.glow,
                alpha: emphasis.alpha * entranceAlpha)
            if emphasis.glow > 0.25 {
                context.setShadow(
                    offset: .zero, blur: 18 * emphasis.glow,
                    color: UIColor.white
                        .withAlphaComponent(0.85 * emphasis.glow).cgColor)
            } else {
                context.setShadow(offset: .zero, blur: 0, color: nil)
            }
            (glyph.timing.text as NSString).draw(
                at: CGPoint(x: glyph.origin.x, y: glyph.origin.y + rise),
                withAttributes: [.font: current.font, .foregroundColor: color])
        }
        context.setShadow(offset: .zero, blur: 0, color: nil)

        if let nextText = current.nextText {
            (nextText as NSString).draw(
                at: current.nextOrigin,
                withAttributes: [
                    .font: current.nextFont,
                    .foregroundColor: UIColor.white.withAlphaComponent(0.5),
                ])
        }

        // Loop seam: dip toward the scrim at both ends so the
        // restart reads as a breath, not a hard cut mid-glow.
        let elapsed = time - segment.start
        let edge = min(elapsed / 0.25, (loopSeconds - elapsed) / 0.25, 1)
        if edge < 1 {
            context.setFillColor(
                UIColor.black.withAlphaComponent(0.35 * (1 - max(edge, 0))).cgColor)
            context.fill(CGRect(origin: .zero, size: size))
        }
    }
}
#endif
