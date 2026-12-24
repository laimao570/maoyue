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
/// Lock-screen animated artwork is a local video file the system
/// loops on its own clock — there is no API to seek it or sync it
/// to playback. A fixed loop therefore drifts away from the song
/// within seconds. Instead this renders short segments aligned to
/// the real playback timeline (720x720 square, 24 fps, H.264): each
/// segment starts at an exact song position, the caller pre-renders
/// the next segment while the current one plays and mounts it at
/// the boundary, and a seek/pause/resume renders a fresh segment
/// from the new position. If a refresh is ever missed the system
/// loops the last segment until the next mount lands — that is the
/// platform limit, stated plainly rather than hidden.
///
/// The cover sits blurred and darkened behind, the current line
/// large with characters lighting up karaoke-style along the real
/// lyric timeline, the next line small underneath. Long lines wrap
/// and shrink to fit whole — never truncated.
enum LyricCoverRenderer {
    private static let log = Logger(subsystem: "com.maoyue.app", category: "lyric-cover")
    private static let ciContext = CIContext()
    /// Segment length on the song timeline: 8 s (was 16 s). The
    /// next segment pre-renders inside the current one, and a
    /// shorter segment bounds how far a missed/late mount can
    /// drift from the song before the next exact boundary.
    static let segmentSeconds: TimeInterval = 8
    private static let framesPerSecond: Int32 = 24
    /// Cache growth guard: segments are per-position files.
    private static let maximumCachedFiles = 24

    // MARK: - Cache

    private static var directory: URL {
        CodaPaths.motionCovers
            .deletingLastPathComponent()
            .appendingPathComponent("lyric-covers", isDirectory: true)
    }

    /// Cache-only lookup for one exact segment, no render.
    static func cachedSegment(for track: Track,
                              lyrics: [TimedLyricLine],
                              start: TimeInterval,
                              duration: TimeInterval) -> URL? {
        let url = segmentURL(for: track, lyrics: lyrics,
                             start: start, duration: duration)
        return usable(url) ? url : nil
    }

    private static func segmentURL(for track: Track,
                                   lyrics: [TimedLyricLine],
                                   start: TimeInterval,
                                   duration: TimeInterval) -> URL {
        let key = MotionCoverStore.artworkKey(track) + "|" + lyricsHash(lyrics)
        let startMS = Int((max(start, 0) * 1000).rounded())
        let durationMS = Int((max(duration, 0) * 1000).rounded())
        return directory.appendingPathComponent(
            "lyric-v3-\(stableHash(key))-\(startMS)-\(durationMS)-1x1.mp4")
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

    // MARK: - Render entry point

    /// Renders (or reuses) the tall segment covering exactly
    /// `[start, start + duration)` on the song timeline. Frame zero
    /// is the lyric state at `start`, so mounting it at that
    /// position is in sync; mounting it late is late by that much,
    /// which is why the caller pre-renders and mounts on boundary.
    /// Takes the shared heavy-work slot itself (serial, cancellable
    /// per frame through `token`).
    static func renderSegment(for track: Track,
                              cover: UIImage?,
                              lyrics: [TimedLyricLine],
                              token: CoverWorkToken,
                              start: TimeInterval,
                              duration: TimeInterval) async -> URL? {
        if let cached = cachedSegment(for: track, lyrics: lyrics,
                                      start: start, duration: duration) {
            return cached
        }
        guard !token.isCancelled, duration > 0.5 else { return nil }
        let url = segmentURL(for: track, lyrics: lyrics,
                             start: start, duration: duration)
        let flightKey = url.lastPathComponent
        while true {
            inFlightLock.lock()
            if let existing = inFlight[flightKey] {
                let existingToken = inFlightTokens[flightKey]
                inFlightLock.unlock()
                let result = await existing.value
                if existingToken?.isCancelled == true, !token.isCancelled,
                   result == nil {
                    continue
                }
                return result
            }
            let task = Task {
                await renderSegmentImpl(for: track, cover: cover, lyrics: lyrics,
                                        token: token, start: start,
                                        duration: duration, url: url)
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

    private static let inFlightLock = NSLock()
    private static var inFlight: [String: Task<URL?, Never>] = [:]
    private static var inFlightTokens: [String: CoverWorkToken] = [:]

    private static func renderSegmentImpl(for track: Track,
                                          cover: UIImage?,
                                          lyrics: [TimedLyricLine],
                                          token: CoverWorkToken,
                                          start: TimeInterval,
                                          duration: TimeInterval,
                                          url: URL) async -> URL? {
        let sung = lyrics
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.time < $1.time }
        guard !sung.isEmpty else { return nil }
        guard await CoverWorkGate.acquireHeavy(token) else {
            return cachedSegment(for: track, lyrics: lyrics,
                                 start: start, duration: duration)
        }
        let segment = makeSegment(sung: sung, start: start, duration: duration)
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        var result: URL?
        do {
            try await render(segment: segment, cover: cover,
                             size: CGSize(width: 720, height: 720),
                             to: url, token: token)
            if usable(url) { result = url }
        } catch {
            if !token.isCancelled {
                log.warning("歌词封面渲染失败：\(String(describing: error), privacy: .public)")
            }
            try? FileManager.default.removeItem(at: url)
        }
        await CoverWorkGate.releaseHeavy()
        if result != nil { pruneCache(keeping: url) }
        return result
    }

    private static func pruneCache(keeping current: URL) {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys),
              files.count > maximumCachedFiles else { return }
        let dated = files
            .filter { $0 != current }
            .map { url in
                (url, (try? url.resourceValues(forKeys: Set(keys)))?
                    .contentModificationDate ?? .distantPast)
            }.sorted { $0.1 > $1.1 }
        for (url, _) in dated.dropFirst(maximumCachedFiles - 1) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Segment selection

    /// The lines overlapping `[start, start + duration)`, including
    /// the line already being sung at `start` (its characters light
    /// from their real timings, so a mid-line start is exact), each
    /// with the line that follows it for the small next-line text.
    private struct Segment {
        let start: TimeInterval
        let duration: TimeInterval
        let lines: [(line: TimedLyricLine, next: TimedLyricLine?)]
    }

    private static func makeSegment(sung: [TimedLyricLine],
                                    start: TimeInterval,
                                    duration: TimeInterval) -> Segment {
        let start = max(start, 0)
        var startIndex = sung.lastIndex { $0.time <= start } ?? 0
        // Before the first line, frame zero still shows that line
        // upcoming and dim rather than an empty card.
        if sung[startIndex].time > start { startIndex = 0 }
        var lines: [(line: TimedLyricLine, next: TimedLyricLine?)] = []
        for index in startIndex..<sung.count {
            let line = sung[index]
            if line.time >= start + duration, !lines.isEmpty { break }
            let next = index + 1 < sung.count ? sung[index + 1] : nil
            lines.append((line, next))
            if line.time >= start + duration { break }
        }
        return Segment(start: start, duration: duration, lines: lines)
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
        let nextGlyphs: [Glyph]
        let nextFont: UIFont
    }

    private static func layout(segment: Segment, size: CGSize) -> [LaidOutLine] {
        // Safe area: 8% each side, current line in the middle band,
        // next line below it — both measured to fit whole.
        let maxWidth = size.width * 0.84
        let centerY = size.height * 0.43
        let baseSize: CGFloat = 58

        return segment.lines.map { entry in
            let characters = LyricCoverTiming.characters(
                for: entry.line, next: entry.next)
            // Largest size that wraps to at most two rows inside the
            // band. Extremely long lines keep shrinking (and may
            // take a third row) rather than losing characters.
            var chosen: (font: UIFont, rows: [[(timing: LyricCoverTiming.CharacterTiming, width: CGFloat)]])?
            var fallback: (font: UIFont, rows: [[(timing: LyricCoverTiming.CharacterTiming, width: CGFloat)]])?
            var fontSize = baseSize
            while fontSize >= 14 {
                let font = UIFont.systemFont(ofSize: fontSize, weight: .bold)
                let rows = wrap(characters, font: font, maxWidth: maxWidth)
                let height = CGFloat(rows.count) * font.lineHeight * 1.18
                if rows.count <= 2, height <= size.height * 0.34 {
                    chosen = (font, rows)
                    break
                }
                if height <= size.height * 0.46, fallback == nil {
                    fallback = (font, rows)
                }
                fontSize -= 2
            }
            let (font, rows) = chosen ?? fallback ?? {
                let font = UIFont.systemFont(ofSize: 14, weight: .bold)
                return (font, wrap(characters, font: font, maxWidth: maxWidth))
            }()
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
            // Next line: same completeness rule, smaller, up to two
            // rows, shrinking instead of ellipsising.
            var nextGlyphs: [LaidOutLine.Glyph] = []
            var nextFont = UIFont.systemFont(ofSize: 30, weight: .medium)
            if let next = entry.next {
                let nextCharacters = Array(next.text).map {
                    LyricCoverTiming.CharacterTiming(
                        text: String($0), start: next.time, end: next.time)
                }
                var nextSize: CGFloat = 30
                var nextRows: [[(timing: LyricCoverTiming.CharacterTiming, width: CGFloat)]] = []
                while true {
                    nextFont = UIFont.systemFont(ofSize: nextSize, weight: .medium)
                    nextRows = wrap(nextCharacters, font: nextFont, maxWidth: maxWidth)
                    let height = CGFloat(nextRows.count) * nextFont.lineHeight * 1.15
                    if (nextRows.count <= 2 && height <= size.height * 0.16)
                        || nextSize <= 14 {
                        break
                    }
                    nextSize -= 2
                }
                let nextRowHeight = nextFont.lineHeight * 1.15
                for (rowIndex, row) in nextRows.enumerated() {
                    let rowWidth = row.reduce(CGFloat(0)) { $0 + $1.width }
                    var x = (size.width - rowWidth) / 2
                    let y = centerY + blockHeight / 2 + 34
                        + CGFloat(rowIndex) * nextRowHeight
                    for item in row {
                        nextGlyphs.append(.init(timing: item.timing,
                                                origin: CGPoint(x: x, y: y)))
                        x += item.width
                    }
                }
            }
            return LaidOutLine(line: entry.line, glyphs: glyphs, font: font,
                               nextGlyphs: nextGlyphs, nextFont: nextFont)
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
        // A single token wider than the safe area (a very long
        // Latin word) breaks between characters instead of
        // overflowing the frame.
        let fittedTokens: [[Item]] = tokens.flatMap { token in
            token.reduce(CGFloat(0)) { $0 + $1.width } > maxWidth && token.count > 1
                ? token.map { [$0] } : [token]
        }
        for token in fittedTokens {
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

    // MARK: - Background

    /// The blurred, darkened cover (or dark backdrop), rasterised once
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
                // Dark backdrop: a near-black diagonal, not flat black,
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

    /// One segment at 24 fps, H.264 high profile at 3.5 Mbps on a
    /// 720x720 canvas (8 s = 192 frames for a full segment).
    /// Frames are drawn with CoreGraphics into the writer's pixel
    /// buffers; the token is checked every frame because this loop
    /// runs on a dispatch queue where `Task.isCancelled` is false.
    private static func render(segment: Segment,
                               cover: UIImage?,
                               size: CGSize,
                               to url: URL,
                               token: CoverWorkToken) async throws {
        if token.isCancelled { throw CancellationError() }
        let total = max(1, Int((segment.duration * Double(framesPerSecond)).rounded()))
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp.mp4")
        try? FileManager.default.removeItem(at: temporary)
        let writer = try AVAssetWriter(outputURL: temporary, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 3_500_000,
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

        for glyph in current.nextGlyphs {
            (glyph.timing.text as NSString).draw(
                at: glyph.origin,
                withAttributes: [
                    .font: current.nextFont,
                    .foregroundColor: UIColor.white.withAlphaComponent(0.5),
                ])
        }

    }
}
#endif
