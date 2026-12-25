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

/// Second lock-screen layer: the original cover, a lyric column on top.
///
/// Lock-screen animated artwork is a local video file the system
/// loops on its own clock — Apple documents no API to seek it or
/// sync it to playback elapsed (it prefers a short, under-30 s,
/// seamlessly looping clip; there is no technical file-size limit
/// and any AVPlayerLayer-playable local asset is accepted). The
/// observed behaviour is that a mounted video plays from frame
/// zero on the system's clock and loops at its end, so alignment
/// can only be chosen at mount time, by what frame zero shows.
///
/// Root-cause architecture: segments, sized to the system's
/// preferred <30 s loop. The whole-song-only design left the
/// static cover up for the entire first render, and a long
/// file the system silently refuses still reported as mounted
/// (1.2.0's whole-song upgrade cancelled the working segments
/// behind exactly such a file). Now: the first segment (8 s)
/// renders the moment lyrics arrive and mounts as soon as it
/// lands — a late segment is trimmed to the current position
/// instead of discarded, so it can never livelock — and later
/// segments run 20 s, so the artworkID changes (and the
/// system reloads the artwork) every 20 s, not every 8 s. A
/// whole-song file mounts only when its trimmed remainder
/// fits the <30 s preference (short songs); longer songs stay
/// on segments and no whole render burns CPU behind them.
/// Trims are validated (presented duration + frame-zero
/// decode) with a re-encode fallback, because a passthrough
/// edit list the artwork player ignores reads as mounted
/// while showing the static cover.
///
/// The original cover fills the 720x960 canvas moderately blurred
/// and darkened — its shapes and colours still read as atmosphere,
/// but the type stays legible — with an Apple Music-style lyric
/// column over it: the current line large in the middle, characters
/// lighting up karaoke-style along the real lyric timeline, the
/// lines before and after smaller and dimmer the further they sit
/// from the current one, each line's translation (when the
/// show-translation setting is on and the line carries one) small
/// underneath it. On a line change the whole column scrolls up
/// smoothly inside the rendered frames, the new current line
/// growing as it takes the middle. Long lines wrap and shrink to
/// fit whole — never truncated. With no lyrics nothing mounts and
/// the static pure cover stays.
enum LyricCoverRenderer {
    private static let log = Logger(subsystem: "com.maoyue.app", category: "lyric-cover")
    private static let ciContext = CIContext()
    /// First segment length on the song timeline: 8 s, so the
    /// lyric column appears as soon as possible after lyrics
    /// arrive.
    static let segmentSeconds: TimeInterval = 8
    /// Later segment length: 20 s, still inside the system's
    /// preferred <30 s animated-artwork loop, but a new
    /// artworkID — and a fresh system artwork load — every
    /// 20 s instead of every 8 s, with a wider window for the
    /// next segment to pre-render on a throttled phone.
    static let subsequentSegmentSeconds: TimeInterval = 20
    /// 12 fps, not 24: the render must finish inside one 8 s
    /// segment on a locked, throttled phone or the pipeline can
    /// never mount on boundary and the column falls behind the
    /// song. Karaoke lighting and the 0.5 s column scroll stay
    /// smooth enough at 12 fps on a lock screen.
    private static let framesPerSecond: Int32 = 12
    /// Cache growth guards: whole-song files are megabytes each,
    /// trims and fallback segments share the directory.
    private static let maximumCachedFiles = 16
    private static let maximumCachedBytes: Int64 = 180_000_000
    /// Songs longer than this use the segment fallback: a whole
    /// render would take minutes and tens of megabytes.
    static let maximumWholeSeconds: TimeInterval = 600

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
                              duration: TimeInterval,
                              showTranslation: Bool,
                              ambience: LyricAmbience? = nil,
                              duetSides: [String: LyricDuetSide] = [:]) -> URL? {
        let url = segmentURL(for: track, lyrics: lyrics,
                             start: start, duration: duration,
                             showTranslation: showTranslation,
                             ambience: ambience, duetSides: duetSides)
        return usable(url) ? url : nil
    }

    /// Cache-only lookup for the whole-song render, no render.
    static func cachedWhole(for track: Track,
                            lyrics: [TimedLyricLine],
                            duration: TimeInterval,
                            showTranslation: Bool,
                            ambience: LyricAmbience? = nil,
                            duetSides: [String: LyricDuetSide] = [:]) -> URL? {
        cachedSegment(for: track, lyrics: lyrics, start: 0,
                      duration: duration, showTranslation: showTranslation,
                      ambience: ambience, duetSides: duetSides)
    }

    /// Render/trim outcome with the failure reason attached:
    /// a bare nil left the settings diagnostic unable to tell a
    /// writer failure from a cancellation from an empty file,
    /// which is exactly the information a device-only bug needs.
    enum Outcome: Sendable {
        case success(URL)
        case failure(String)
        case cancelled

        var url: URL? {
            if case .success(let url) = self { return url }
            return nil
        }
    }

    /// Fingerprint of one lyrics version, so a whole-song render
    /// that finishes after the lyrics source changed mid-song is
    /// recognised as stale instead of upgrading over the
    /// segments that already show the new lyrics.
    static func lyricsFingerprint(_ lyrics: [TimedLyricLine]) -> String {
        lyricsHash(lyrics)
    }

    /// Renders (or reuses) the whole song from position zero at
    /// low priority: no heavy-work slot, utility QoS, and frame
    /// feeding pauses while any segment render is pending, so
    /// the visible segment layer is never starved by the upgrade
    /// rendering behind it. `duration` should run a few seconds
    /// past the song end so the system loop restart does not
    /// flash the first line before the next track's metadata
    /// replaces this one.
    static func renderWholeDetailed(for track: Track,
                                    cover: UIImage?,
                                    lyrics: [TimedLyricLine],
                                    token: CoverWorkToken,
                                    duration: TimeInterval,
                                    showTranslation: Bool,
                                    ambience: LyricAmbience? = nil,
                                    duetSides: [String: LyricDuetSide] = [:]) async -> Outcome {
        await renderSegmentDetailed(for: track, cover: cover, lyrics: lyrics,
                                    token: token, start: 0, duration: duration,
                                    showTranslation: showTranslation,
                                    ambience: ambience, duetSides: duetSides,
                                    lowPriority: true)
    }

    static func renderWhole(for track: Track,
                            cover: UIImage?,
                            lyrics: [TimedLyricLine],
                            token: CoverWorkToken,
                            duration: TimeInterval,
                            showTranslation: Bool,
                            ambience: LyricAmbience? = nil,
                            duetSides: [String: LyricDuetSide] = [:]) async -> URL? {
        await renderWholeDetailed(for: track, cover: cover, lyrics: lyrics,
                                  token: token, duration: duration,
                                  showTranslation: showTranslation,
                                  ambience: ambience, duetSides: duetSides).url
    }

    /// Passthrough trim of a rendered file (whole song, or one
    /// segment that landed late) from `start` seconds into the
    /// file to its end: mounting the result puts frame zero on
    /// the current lyric instead of discarding a late render.
    /// Sample copy only (no re-encode), so it lands in well
    /// under a second; cached per start position. Accuracy rests
    /// on the export's edit list presenting from the requested
    /// time (the artwork player is AVPlayerLayer based);
    /// keyframes every second bound any residual offset.
    static func trimmedRemainingDetailed(of whole: URL,
                                         from start: TimeInterval,
                                         token: CoverWorkToken) async -> Outcome {
        if start < 0.35 { return .success(whole) }
        guard !token.isCancelled else { return .cancelled }
        // NaN/infinite start (bogus position metadata) traps
        // in Int(...); refuse the trim instead.
        guard start.isFinite, start < 86_400 else {
            return .failure("裁剪位置无效")
        }
        let startMS = Int((start * 1000).rounded())
        let output = directory.appendingPathComponent(
            "lyric-trim-\(stableHash(whole.lastPathComponent))-\(startMS).mp4")
        let asset = AVURLAsset(url: whole)
        guard let duration = try? await asset.load(.duration) else {
            return .failure("读取渲染文件时长失败")
        }
        let expected = duration.seconds - start
        guard expected > 0.5 else {
            return .failure("裁剪后剩余不足 0.5 秒")
        }
        if usable(output) {
            if await trimIsValid(output, expectedDuration: expected) {
                return .success(output)
            }
            // A cached trim that no longer validates (bad edit
            // list from an older export) must not be reused.
            try? FileManager.default.removeItem(at: output)
        }
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        // Passthrough first (sample copy, fast). Its result is
        // validated, not trusted: a passthrough timeRange
        // export carries an edit list, and if the presented
        // duration is off or frame zero will not decode, the
        // animated-artwork player may ignore the file while we
        // report it mounted. Then re-encode the trim, which
        // writes clean timestamps from zero.
        var lastFailure = "裁剪导出失败"
        for preset in [AVAssetExportPresetPassthrough,
                       AVAssetExportPresetHighestQuality] {
            if token.isCancelled { return .cancelled }
            let temporary = directory.appendingPathComponent(
                ".\(output.lastPathComponent).tmp.mp4")
            try? FileManager.default.removeItem(at: temporary)
            guard let session = AVAssetExportSession(
                asset: asset, presetName: preset) else {
                lastFailure = "裁剪导出器初始化失败"
                continue
            }
            session.outputURL = temporary
            session.outputFileType = .mp4
            session.timeRange = CMTimeRange(
                start: CMTime(seconds: start, preferredTimescale: 600),
                duration: CMTime(seconds: expected,
                                 preferredTimescale: 600))
            token.onCancel { session.cancelExport() }
            let completed: Bool = await withCheckedContinuation { continuation in
                session.exportAsynchronously {
                    continuation.resume(returning: session.status == .completed)
                }
            }
            if token.isCancelled {
                try? FileManager.default.removeItem(at: temporary)
                return .cancelled
            }
            guard completed, usable(temporary) else {
                lastFailure = "裁剪导出失败："
                    + (session.error?.localizedDescription
                       ?? "状态 \(session.status.rawValue)")
                try? FileManager.default.removeItem(at: temporary)
                continue
            }
            guard await trimIsValid(temporary, expectedDuration: expected)
            else {
                lastFailure = preset == AVAssetExportPresetPassthrough
                    ? "透传裁剪校验失败（时长/首帧），改重编码"
                    : "重编码裁剪校验仍失败"
                try? FileManager.default.removeItem(at: temporary)
                continue
            }
            try? FileManager.default.removeItem(at: output)
            do {
                try FileManager.default.moveItem(at: temporary, to: output)
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                return .failure("裁剪文件落盘失败：\(error.localizedDescription)")
            }
            pruneCache(keeping: output)
            return .success(output)
        }
        return .failure(lastFailure)
    }

    /// A trimmed file is only mountable when its presented
    /// duration matches the requested remainder and frame zero
    /// actually decodes (the preview extraction and the
    /// system's artwork player both start there).
    private static func trimIsValid(_ url: URL,
                                    expectedDuration: TimeInterval) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration),
              abs(duration.seconds - expectedDuration) <= 1.0,
              let track = try? await asset.loadTracks(withMediaType: .video).first,
              let size = try? await track.load(.naturalSize),
              size.width > 0, size.height > 0 else { return false }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 360, height: 480)
        return (try? await generator.image(at: .zero).image) != nil
    }

    static func trimmedRemaining(of whole: URL,
                                 from start: TimeInterval,
                                 token: CoverWorkToken) async -> URL? {
        await trimmedRemainingDetailed(of: whole, from: start, token: token).url
    }

    private static func segmentURL(for track: Track,
                                   lyrics: [TimedLyricLine],
                                   start: TimeInterval,
                                   duration: TimeInterval,
                                   showTranslation: Bool,
                                   ambience: LyricAmbience?,
                                   duetSides: [String: LyricDuetSide]) -> URL {
        let key = MotionCoverStore.artworkKey(track) + "|" + lyricsHash(lyrics)
        // Clamp before Int(...): a NaN/infinite start or
        // duration from track metadata traps the conversion.
        // cachedSegment() reaches here before any duration
        // validation in the render entry point.
        func millis(_ value: TimeInterval) -> Int {
            value.isFinite ? Int((min(max(value, 0), 86_400) * 1000).rounded()) : 0
        }
        let startMS = millis(start)
        let durationMS = millis(duration)
        // Translation, ambience and duet layout are part of the
        // identity: toggling any of them must never reuse a file
        // rendered the other way. v10: whole-song render, sparse
        // frames, lower bitrate (v9 segment files are not reused
        // as whole-song cache).
        let ambienceTag: String
        if let ambience {
            let mood = switch ambience.mood {
            case .warm: "w"
            case .cool: "c"
            case .neutral: "n"
            }
            ambienceTag = "a\(mood)\(ambience.intensity.isFinite ? Int((min(max(ambience.intensity, 0), 10) * 10).rounded()) : 0)"
        } else {
            ambienceTag = "a0"
        }
        let duetTag = duetSides.values.contains { $0 != .center } ? "d1" : "d0"
        return directory.appendingPathComponent(
            "lyric-v10-\(stableHash(key))-\(startMS)-\(durationMS)-3x4-t\(showTranslation ? 1 : 0)-\(ambienceTag)-\(duetTag).mp4")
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
            material += "\(line.time.bitPattern),\(line.duration?.bitPattern ?? 0),\(line.text)=\(line.translation ?? "")@\(line.agent?.identifier ?? "")/\(String(describing: line.agent?.kind))/\(String(describing: line.agent?.alignment));"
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
    /// position is in sync; a segment that lands late is trimmed
    /// to the current position by the caller, never discarded.
    /// Foreground (segment) renders take the shared heavy-work
    /// slot (serial, cancellable per frame through `token`) and
    /// register as pending so a low-priority whole-song render
    /// pauses behind them; low-priority renders skip the slot
    /// entirely — holding it for a whole song is what queued
    /// every segment behind the upgrade and starved the layer
    /// the user was actually looking at.
    static func renderSegmentDetailed(for track: Track,
                                      cover: UIImage?,
                                      lyrics: [TimedLyricLine],
                                      token: CoverWorkToken,
                                      start: TimeInterval,
                                      duration: TimeInterval,
                                      showTranslation: Bool,
                                      ambience: LyricAmbience? = nil,
                                      duetSides: [String: LyricDuetSide] = [:],
                                      lowPriority: Bool = false) async -> Outcome {
        if let cached = cachedSegment(for: track, lyrics: lyrics,
                                      start: start, duration: duration,
                                      showTranslation: showTranslation,
                                      ambience: ambience, duetSides: duetSides) {
            return .success(cached)
        }
        guard !token.isCancelled else { return .cancelled }
        guard duration.isFinite, start.isFinite, duration > 0.5 else {
            return .failure("渲染时长过短")
        }
        let url = segmentURL(for: track, lyrics: lyrics,
                             start: start, duration: duration,
                             showTranslation: showTranslation,
                             ambience: ambience, duetSides: duetSides)
        let flightKey = url.lastPathComponent
        while true {
            inFlightLock.lock()
            if let existing = inFlight[flightKey] {
                let existingToken = inFlightTokens[flightKey]
                inFlightLock.unlock()
                let result = await existing.value
                if existingToken?.isCancelled == true, !token.isCancelled,
                   result.url == nil {
                    continue
                }
                return result
            }
            let task = Task(priority: lowPriority ? .utility : .userInitiated) {
                await renderSegmentImpl(for: track, cover: cover, lyrics: lyrics,
                                        token: token, start: start,
                                        duration: duration,
                                        showTranslation: showTranslation,
                                        ambience: ambience, duetSides: duetSides,
                                        url: url, lowPriority: lowPriority)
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

    static func renderSegment(for track: Track,
                              cover: UIImage?,
                              lyrics: [TimedLyricLine],
                              token: CoverWorkToken,
                              start: TimeInterval,
                              duration: TimeInterval,
                              showTranslation: Bool,
                              ambience: LyricAmbience? = nil,
                              duetSides: [String: LyricDuetSide] = [:]) async -> URL? {
        await renderSegmentDetailed(for: track, cover: cover, lyrics: lyrics,
                                    token: token, start: start,
                                    duration: duration,
                                    showTranslation: showTranslation,
                                    ambience: ambience,
                                    duetSides: duetSides).url
    }

    private static let inFlightLock = NSLock()
    private static var inFlight: [String: Task<Outcome, Never>] = [:]
    private static var inFlightTokens: [String: CoverWorkToken] = [:]

    /// Segment renders currently pending or running. A
    /// low-priority whole-song render polls this in its writer
    /// loop and stops feeding frames while it is non-zero, so
    /// the segment the lock screen is waiting for always gets
    /// the CPU first even though the whole render no longer
    /// queues through the heavy-work slot.
    private static let foregroundLock = NSLock()
    private static var foregroundRenderCount = 0

    private static var foregroundRenderPending: Bool {
        foregroundLock.lock(); defer { foregroundLock.unlock() }
        return foregroundRenderCount > 0
    }

    private static func renderSegmentImpl(for track: Track,
                                          cover: UIImage?,
                                          lyrics: [TimedLyricLine],
                                          token: CoverWorkToken,
                                          start: TimeInterval,
                                          duration: TimeInterval,
                                          showTranslation: Bool,
                                          ambience: LyricAmbience?,
                                          duetSides: [String: LyricDuetSide],
                                          url: URL,
                                          lowPriority: Bool) async -> Outcome {
        if !lowPriority {
            foregroundLock.lock()
            foregroundRenderCount += 1
            foregroundLock.unlock()
        }
        defer {
            if !lowPriority {
                foregroundLock.lock()
                foregroundRenderCount -= 1
                foregroundLock.unlock()
            }
        }
        let sung = lyrics
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.time < $1.time }
        guard !sung.isEmpty else { return .failure("无可用歌词行") }
        // Only foreground renders take the serial heavy slot.
        // The low-priority whole render yields through
        // `foregroundRenderPending` instead of queueing here.
        var holdsHeavySlot = false
        if !lowPriority {
            // Bounded wait: if another render (MV export, a hung
            // writer) holds the slot past 8 s, render anyway
            // without it. Queueing unboundedly meant the second
            // lyric segment never rendered while the first 8 s
            // segment looped on the lock screen (device diag
            // 2026-12-25: one lyric mount, then nothing).
            holdsHeavySlot = await CoverWorkGate.acquireHeavy(
                token, timeout: 8)
            if !holdsHeavySlot, token.isCancelled {
                if let cached = cachedSegment(
                    for: track, lyrics: lyrics, start: start,
                    duration: duration, showTranslation: showTranslation,
                    ambience: ambience, duetSides: duetSides) {
                    return .success(cached)
                }
                return .cancelled
            }
        }
        var segment = makeSegment(sung: sung, start: start, duration: duration)
        segment.showTranslation = showTranslation
        segment.ambience = ambience
        segment.duetSides = duetSides
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        var outcome: Outcome
        do {
            try await render(segment: segment, cover: cover,
                             size: CGSize(width: 720, height: 960),
                             to: url, token: token,
                             lowPriority: lowPriority)
            if usable(url) {
                outcome = .success(url)
            } else {
                try? FileManager.default.removeItem(at: url)
                outcome = .failure("渲染输出文件缺失或过小")
            }
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: url)
            outcome = .cancelled
        } catch {
            if !token.isCancelled {
                log.warning("歌词封面渲染失败：\(String(describing: error), privacy: .public)")
            }
            try? FileManager.default.removeItem(at: url)
            outcome = token.isCancelled
                ? .cancelled
                : .failure(error.localizedDescription)
        }
        if holdsHeavySlot { await CoverWorkGate.releaseHeavy() }
        if outcome.url != nil { pruneCache(keeping: url) }
        return outcome
    }

    private static func pruneCache(keeping current: URL) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys) else { return }
        // Never prune an in-progress render/trim temp file: with
        // segments and the background whole render writing into
        // the same directory, a segment's prune could otherwise
        // delete the whole render's temp file mid-write.
        let dated = files
            .filter { !$0.lastPathComponent.contains(".tmp.") }
            .map { url -> (URL, Date, Int64) in
                let values = try? url.resourceValues(forKeys: Set(keys))
                return (url,
                        values?.contentModificationDate ?? .distantPast,
                        Int64(values?.fileSize ?? 0))
            }.sorted { $0.1 > $1.1 }
        var kept = 0
        var keptBytes: Int64 = 0
        for (url, _, size) in dated {
            if url == current || (kept < maximumCachedFiles
                && keptBytes + size <= maximumCachedBytes) {
                kept += 1
                keptBytes += size
            } else {
                try? FileManager.default.removeItem(at: url)
            }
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
        var showTranslation = false
        var ambience: LyricAmbience?
        var duetSides: [String: LyricDuetSide] = [:]
    }

    /// The translation worth drawing: present, non-empty, and not
    /// just the original repeated (some providers echo it).
    private static func visibleTranslation(of line: TimedLyricLine,
                                           showTranslation: Bool) -> String? {
        guard showTranslation, let raw = line.translation else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let original = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && text != original ? text : nil
    }

    private static func makeSegment(sung: [TimedLyricLine],
                                    start: TimeInterval,
                                    duration: TimeInterval) -> Segment {
        let start = max(start, 0)
        var startIndex = sung.lastIndex { $0.time <= start } ?? 0
        // Before the first line, frame zero still shows that line
        // upcoming and dim rather than an empty card.
        if sung[startIndex].time > start { startIndex = 0 }
        var endIndex = startIndex
        while endIndex + 1 < sung.count,
              sung[endIndex + 1].time < start + duration {
            endIndex += 1
        }
        // The column shows neighbours too: carry three lines of
        // context on each side of the segment's own lines.
        let from = max(0, startIndex - 3)
        let to = min(sung.count - 1, endIndex + 3)
        var lines: [(line: TimedLyricLine, next: TimedLyricLine?)] = []
        for index in from...to {
            let next = index + 1 < sung.count ? sung[index + 1] : nil
            lines.append((sung[index], next))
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
        /// Glyph origins relative to the block's top-left, at base
        /// (inactive) size; the frame scales the block up when the
        /// line is current.
        let glyphs: [Glyph]
        let font: UIFont
        let translationGlyphs: [Glyph]
        let translationFont: UIFont
        /// Base-size block height including the gap under it.
        let blockHeight: CGFloat
        /// Widest row at base size, for duet right/centre placement.
        let contentWidth: CGFloat
    }

    /// How much larger the current line stands than its neighbours.
    private static let activeScale: CGFloat = 1.4

    /// Typesets a plain text block (a translation) left-aligned:
    /// shrink-to-fit whole, at most two rows preferred, never
    /// ellipsised. Glyph origins are relative to the block top-left.
    private static func layoutBlock(
        _ text: String, startSize: CGFloat, minSize: CGFloat,
        weight: UIFont.Weight, maxWidth: CGFloat, maxHeight: CGFloat
    ) -> (glyphs: [LaidOutLine.Glyph], font: UIFont, height: CGFloat) {
        let characters = Array(text).map {
            LyricCoverTiming.CharacterTiming(text: String($0), start: 0, end: 0)
        }
        var fontSize = startSize
        var font = UIFont.systemFont(ofSize: fontSize, weight: weight)
        var rows = wrap(characters, font: font, maxWidth: maxWidth)
        while fontSize > minSize,
              rows.count > 2 || CGFloat(rows.count) * font.lineHeight * 1.15 > maxHeight {
            fontSize -= 2
            font = UIFont.systemFont(ofSize: fontSize, weight: weight)
            rows = wrap(characters, font: font, maxWidth: maxWidth)
        }
        let rowHeight = font.lineHeight * 1.15
        var glyphs: [LaidOutLine.Glyph] = []
        for (rowIndex, row) in rows.enumerated() {
            var x: CGFloat = 0
            let y = CGFloat(rowIndex) * rowHeight
            for item in row {
                glyphs.append(.init(timing: item.timing,
                                    origin: CGPoint(x: x, y: y)))
                x += item.width
            }
        }
        return (glyphs, font, CGFloat(rows.count) * rowHeight)
    }

    private static func layout(segment: Segment, size: CGSize) -> [LaidOutLine] {
        // Left-aligned column like Apple Music's lyric page. Lines
        // typeset once at inactive size inside a column narrow
        // enough that scaling the current line up by `activeScale`
        // still fits the safe width.
        let maxWidth = size.width * 0.82 / activeScale
        let baseSize: CGFloat = 42

        return segment.lines.map { entry in
            let characters = LyricCoverTiming.characters(
                for: entry.line, next: entry.next)
            var chosen: (font: UIFont, rows: [[(timing: LyricCoverTiming.CharacterTiming, width: CGFloat)]])?
            var fontSize = baseSize
            while fontSize >= 20 {
                let font = UIFont.systemFont(ofSize: fontSize, weight: .bold)
                let rows = wrap(characters, font: font, maxWidth: maxWidth)
                if rows.count <= 3 {
                    chosen = (font, rows)
                    break
                }
                fontSize -= 2
            }
            let (font, rows) = chosen ?? {
                let font = UIFont.systemFont(ofSize: 20, weight: .bold)
                return (font, wrap(characters, font: font, maxWidth: maxWidth))
            }()
            let rowHeight = font.lineHeight * 1.18
            var glyphs: [LaidOutLine.Glyph] = []
            for (rowIndex, row) in rows.enumerated() {
                var x: CGFloat = 0
                let y = CGFloat(rowIndex) * rowHeight
                for item in row {
                    glyphs.append(.init(timing: item.timing,
                                        origin: CGPoint(x: x, y: y)))
                    x += item.width
                }
            }
            var height = CGFloat(rows.count) * rowHeight
            var translationGlyphs: [LaidOutLine.Glyph] = []
            var translationFont = UIFont.systemFont(ofSize: 26, weight: .semibold)
            if let translation = visibleTranslation(
                of: entry.line, showTranslation: segment.showTranslation) {
                let block = layoutBlock(
                    translation, startSize: 26, minSize: 15,
                    weight: .semibold, maxWidth: maxWidth,
                    maxHeight: size.height * 0.12)
                translationFont = block.font
                translationGlyphs = block.glyphs.map {
                    .init(timing: $0.timing,
                          origin: CGPoint(x: $0.origin.x,
                                          y: height + 6 + $0.origin.y))
                }
                height += 6 + block.height
            }
            let contentWidth = max(
                rows.map { $0.reduce(CGFloat(0)) { $0 + $1.width } }.max() ?? 0,
                translationGlyphs.map(\.origin.x).max() ?? 0)
            return LaidOutLine(line: entry.line, glyphs: glyphs, font: font,
                               translationGlyphs: translationGlyphs,
                               translationFont: translationFont,
                               blockHeight: height + 34,
                               contentWidth: contentWidth)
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

    /// The moderately blurred, darkened cover (or dark backdrop),
    /// rasterised once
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
            let scrim = [UIColor.black.withAlphaComponent(0.30).cgColor,
                         UIColor.black.withAlphaComponent(0.18).cgColor,
                         UIColor.black.withAlphaComponent(0.34).cgColor] as CFArray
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
            .applyingGaussianBlur(sigma: 22)
            .cropped(to: CGRect(origin: .zero, size: size))
            .applyingFilter("CIColorControls", parameters: [
                kCIInputBrightnessKey: -0.16,
                kCIInputSaturationKey: 1.05,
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

    private enum RenderError: LocalizedError {
        case writerSetup
        case backgroundFailed
        case appendFailed

        var errorDescription: String? {
            switch self {
            case .writerSetup: return "视频写入器初始化失败"
            case .backgroundFailed: return "封面背景生成失败"
            case .appendFailed: return "视频帧写入失败"
            }
        }
    }

    /// One render at a 12 fps timeline, H.264 high profile at
    /// 0.9 Mbps on a 720x960 canvas. The picture is mostly static
    /// (blurred cover, text steps), so 0.9 Mbps keeps type sharp
    /// while a whole song stays in the low tens of megabytes;
    /// keyframes every second bound trim offset. Renders longer
    /// than 30 s use sparse frames (see frameTimes), which is
    /// what makes a whole-song render finish in tens of seconds
    /// instead of minutes on a throttled phone.
    /// Frames are drawn with CoreGraphics into the writer's pixel
    /// buffers; the token is checked every frame because this loop
    /// runs on a dispatch queue where `Task.isCancelled` is false.
    private static func render(segment: Segment,
                               cover: UIImage?,
                               size: CGSize,
                               to url: URL,
                               token: CoverWorkToken,
                               lowPriority: Bool) async throws {
        if token.isCancelled { throw CancellationError() }
        let schedule = frameTimes(segment: segment)
        let total = schedule.count
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp.mp4")
        try? FileManager.default.removeItem(at: temporary)
        let writer = try AVAssetWriter(outputURL: temporary, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 900_000,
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
            throw token.isCancelled ? CancellationError() : RenderError.backgroundFailed
        }
        let laidOut = layout(segment: segment, size: size)
        // Segment renders are userInitiated: they are on the lock
        // screen's critical path, and at utility QoS a locked
        // phone throttled them past the segment boundary again
        // and again. The background whole-song render is utility
        // and additionally pauses below while a segment render
        // is pending, so the upgrade never starves the layer
        // already on screen.
        let queue = DispatchQueue(label: "com.maoyue.lyric-cover-render",
                                  qos: lowPriority ? .utility : .userInitiated)
        var index = 0
        var appendFailed = false
        var finished = false
        // Resume-once across the writer queue and token
        // cancellation: if the writer stalls (failed status,
        // never ready again) the ready-callback may never run
        // again, and checking the token only inside it left
        // this continuation — and with it the heavy-work slot,
        // the foreground-render count and the in-flight entry —
        // leaked forever. Cancellation now resumes directly.
        let resumeLock = NSLock()
        var resumed = false
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            func resumeOnce() {
                resumeLock.lock()
                let first = !resumed
                resumed = true
                resumeLock.unlock()
                if first { continuation.resume() }
            }
            token.onCancel {
                queue.async {
                    if !finished {
                        finished = true
                        input.markAsFinished()
                        writer.cancelWriting()
                    }
                    resumeOnce()
                }
            }
            input.requestMediaDataWhenReady(on: queue) {
                guard !finished else { return }
                while input.isReadyForMoreMediaData && index < total {
                    // Low-priority (whole-song) render yields the
                    // CPU to any pending segment render. Blocking
                    // this dedicated writer queue is safe: segment
                    // renders run on their own queue, presentation
                    // timestamps are song time not wall time, and
                    // the token check keeps timeout/track-change
                    // cancellation responsive while paused.
                    if lowPriority {
                        while foregroundRenderPending, !token.isCancelled {
                            Thread.sleep(forTimeInterval: 0.1)
                        }
                    }
                    if token.isCancelled {
                        finished = true
                        input.markAsFinished()
                        writer.cancelWriting()
                        resumeOnce()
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
                    let time = schedule[index]
                    drawFrame(into: buffer, size: size, background: background,
                              laidOut: laidOut, segment: segment, at: time)
                    let presentation = CMTime(
                        seconds: time - segment.start,
                        preferredTimescale: 600)
                    guard adaptor.append(buffer, withPresentationTime: presentation) else {
                        appendFailed = true
                        break
                    }
                    index += 1
                }
                if index >= total || appendFailed {
                    finished = true
                    input.markAsFinished()
                    writer.finishWriting { resumeOnce() }
                }
            }
        }
        if token.isCancelled {
            try? FileManager.default.removeItem(at: temporary)
            throw CancellationError()
        }
        guard !appendFailed, writer.status == .completed else {
            try? FileManager.default.removeItem(at: temporary)
            throw writer.error
                ?? (appendFailed ? RenderError.appendFailed
                                 : RenderError.writerSetup)
        }
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: temporary, to: url)
    }

    /// Frame timestamps on the song timeline. Short renders keep
    /// the uniform 12 fps grid. Long (whole-song) renders emit a
    /// frame only when the picture actually changes: a line
    /// change and its 0.5 s column scroll, each character's
    /// lighting start/midpoint/end, the ambience pulse in 0.5 s
    /// steps, plus a 2 s heartbeat so long instrumental gaps
    /// still hold a fresh frame. The player holds each frame
    /// until the next timestamp, so the visual result matches
    /// the uniform grid at a fraction of the frames — the
    /// difference between a whole-song render finishing and
    /// never catching up. Effective rate is capped near 6 fps by
    /// thinning, which lock-screen karaoke steps tolerate.
    private static func frameTimes(segment: Segment) -> [TimeInterval] {
        let start = segment.start
        let end = start + segment.duration
        let step = 1.0 / Double(framesPerSecond)
        // Sparse for segments too, not only whole songs: locked
        // and warm (thermal fair), the app is CPU-throttled in
        // the background and a uniform 12 fps 20 s segment
        // (240 frames) did not finish before its boundary —
        // the first segment looped and no later segment ever
        // mounted. Picture-change frames capped near 6 fps
        // roughly halve the work; karaoke steps tolerate it.
        var millis = Set<Int>()
        func add(_ time: TimeInterval) {
            guard time.isFinite, time >= start, time < end,
                  abs(time) < 86_400 else { return }
            millis.insert(Int((time * 1000).rounded()))
        }
        add(start)
        add(end - step)
        var heartbeat = start
        while heartbeat < end {
            add(heartbeat)
            heartbeat += 2
        }
        for entry in segment.lines {
            add(entry.line.time)
            var scroll = 0.0
            while scroll <= 0.5 {
                add(entry.line.time + scroll)
                scroll += step
            }
            for character in LyricCoverTiming.characters(
                for: entry.line, next: entry.next) {
                add(character.start)
                add((character.start + character.end) / 2)
                add(character.end)
            }
        }
        if segment.ambience != nil {
            var pulse = start
            while pulse < end {
                add(pulse)
                pulse += 0.5
            }
        }
        let sorted = millis.sorted().map { Double($0) / 1000 }
        let cap = segment.duration.isFinite
            ? Int(min(max(segment.duration, 0), 86_400) * 6) + 60
            : 60
        guard sorted.count > cap else { return sorted }
        var thinned: [TimeInterval] = []
        for time in sorted
        where thinned.last.map({ time - $0 >= 1.0 / 6 }) ?? true {
            thinned.append(time)
        }
        if let last = sorted.last, thinned.last != last {
            thinned.append(last)
        }
        return thinned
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
        if let ambience = segment.ambience {
            drawAmbienceGlow(context: context, size: size,
                             ambience: ambience, at: time)
        }

        guard !laidOut.isEmpty else { return }
        let activeIndex = laidOut.lastIndex { $0.line.time <= time } ?? 0

        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }

        // One arrangement of the column for a given current line:
        // it stands scaled-up with its centre in the middle of the
        // canvas, neighbours stack above and below at base size,
        // dimmer with distance. A line change interpolates between
        // the old and new arrangements over half a second, so the
        // column scrolls up and the new line grows into place —
        // baked into the segment frames on the song timeline.
        struct Placement {
            var top: CGFloat
            var scale: CGFloat
            var alpha: CGFloat
        }
        func arrangement(active: Int) -> [Int: Placement] {
            var result: [Int: Placement] = [:]
            let centerY = size.height * 0.50
            let activeBlock = laidOut[active]
            let activeHeight = activeBlock.blockHeight * activeScale
            result[active] = Placement(top: centerY - activeHeight / 2,
                                       scale: activeScale, alpha: 1)
            var y = centerY - activeHeight / 2
            for index in stride(from: active - 1, through: 0, by: -1) {
                y -= laidOut[index].blockHeight
                let distance = active - index
                result[index] = Placement(
                    top: y, scale: 1,
                    alpha: distance == 1 ? 0.55 : distance == 2 ? 0.34 : 0.20)
            }
            y = centerY + activeHeight / 2
            for index in (active + 1)..<laidOut.count {
                let distance = index - active
                result[index] = Placement(
                    top: y, scale: 1,
                    alpha: distance == 1 ? 0.55 : distance == 2 ? 0.34 : 0.20)
                y += laidOut[index].blockHeight
            }
            return result
        }
        let target = arrangement(active: activeIndex)
        var placements = target
        let lineAge = time - laidOut[activeIndex].line.time
        if activeIndex > 0, lineAge >= 0, lineAge < 0.5 {
            let raw = lineAge / 0.5
            let eased = raw * raw * (3 - 2 * raw)
            let previous = arrangement(active: activeIndex - 1)
            for (index, to) in target {
                guard let from = previous[index] else { continue }
                placements[index] = Placement(
                    top: from.top + (to.top - from.top) * CGFloat(eased),
                    scale: from.scale + (to.scale - from.scale) * CGFloat(eased),
                    alpha: from.alpha + (to.alpha - from.alpha) * CGFloat(eased))
            }
        }

        let duetActive = segment.duetSides.values.contains { $0 != .center }
        for (index, block) in laidOut.enumerated() {
            guard let placement = placements[index],
                  abs(index - activeIndex) <= 3 else { continue }
            let isActive = index == activeIndex
            let font = UIFont.systemFont(
                ofSize: block.font.pointSize * placement.scale, weight: .bold)
            let translationFont = UIFont.systemFont(
                ofSize: block.translationFont.pointSize * placement.scale,
                weight: .semibold)
            // Duet columns: first voice left, second voice right,
            // together centred. Non-duet songs keep the ordinary
            // left-aligned column untouched.
            let leftX: CGFloat
            if duetActive {
                switch segment.duetSides[block.line.id] ?? .center {
                case .left:
                    leftX = size.width * 0.07
                case .right:
                    leftX = size.width * 0.93
                        - block.contentWidth * placement.scale
                case .center:
                    leftX = (size.width
                        - block.contentWidth * placement.scale) / 2
                }
            } else {
                leftX = size.width * 0.09
            }
            // Per-line drawing state hoisted out of the glyph
            // loop: rebuilding the attributes dictionary and
            // resetting the shadow for every glyph of every one
            // of the 192 frames was a large share of the render
            // time that pushed segments past their boundary.
            // The active line's glow shadow is quantised to
            // quarter steps and only reset when the step changes;
            // visually indistinguishable at 24 fps.
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .strokeColor: UIColor.black
                    .withAlphaComponent(0.4 * placement.alpha),
                .strokeWidth: -2.2,
            ]
            if !isActive {
                context.setShadow(
                    offset: CGSize(width: 0, height: 1), blur: 5,
                    color: UIColor.black.withAlphaComponent(0.55).cgColor)
                attributes[.foregroundColor] =
                    UIColor.white.withAlphaComponent(placement.alpha)
            }
            var shadowStep = -1
            for glyph in block.glyphs {
                let point = CGPoint(
                    x: leftX + glyph.origin.x * placement.scale,
                    y: placement.top + glyph.origin.y * placement.scale)
                if isActive {
                    let emphasis = LyricCoverTiming.emphasis(
                        for: glyph.timing, at: time)
                    attributes[.foregroundColor] = UIColor(
                        red: 1,
                        green: 1 - 0.08 * emphasis.glow,
                        blue: 1 - 0.25 * emphasis.glow,
                        alpha: emphasis.alpha * placement.alpha)
                    let step = emphasis.glow > 0.25
                        ? Int((emphasis.glow * 4).rounded()) : 0
                    if step != shadowStep {
                        shadowStep = step
                        if step > 0 {
                            let glow = Double(step) / 4
                            context.setShadow(
                                offset: .zero, blur: 18 * glow,
                                color: UIColor.white
                                    .withAlphaComponent(0.85 * glow).cgColor)
                        } else {
                            context.setShadow(
                                offset: CGSize(width: 0, height: 2), blur: 8,
                                color: UIColor.black
                                    .withAlphaComponent(0.65).cgColor)
                        }
                    }
                }
                (glyph.timing.text as NSString).draw(
                    at: point, withAttributes: attributes)
            }
            context.setShadow(
                offset: CGSize(width: 0, height: 1), blur: 5,
                color: UIColor.black.withAlphaComponent(0.55).cgColor)
            for glyph in block.translationGlyphs {
                (glyph.timing.text as NSString).draw(
                    at: CGPoint(
                        x: leftX + glyph.origin.x * placement.scale,
                        y: placement.top + glyph.origin.y * placement.scale),
                    withAttributes: [
                        .font: translationFont,
                        .foregroundColor: UIColor.white
                            .withAlphaComponent(0.82 * placement.alpha),
                        .strokeColor: UIColor.black
                            .withAlphaComponent(0.35 * placement.alpha),
                        .strokeWidth: -1.8,
                    ])
            }
        }
        context.setShadow(offset: .zero, blur: 0, color: nil)

    }

    /// Ambient glow over the blurred cover, under the lyrics:
    /// two soft radial blobs whose alpha and radius breathe on
    /// the mood's period — warm songs pulse quicker and stronger,
    /// cool songs breathe slowly. Alpha is capped low so lyric
    /// contrast never suffers; the frame clock is the song
    /// timeline, so segments join without a phase jump.
    private static func drawAmbienceGlow(context: CGContext, size: CGSize,
                                         ambience: LyricAmbience,
                                         at time: TimeInterval) {
        let colors: (UIColor, UIColor) = switch ambience.mood {
        case .warm:
            (UIColor(red: 1.0, green: 0.45, blue: 0.20, alpha: 1),
             UIColor(red: 1.0, green: 0.25, blue: 0.45, alpha: 1))
        case .cool:
            (UIColor(red: 0.20, green: 0.45, blue: 1.0, alpha: 1),
             UIColor(red: 0.15, green: 0.75, blue: 0.85, alpha: 1))
        case .neutral:
            (UIColor(red: 0.55, green: 0.65, blue: 0.95, alpha: 1),
             UIColor(red: 0.75, green: 0.70, blue: 0.95, alpha: 1))
        }
        let phase = time / ambience.period * 2 * Double.pi
        let pulse = 0.5 + 0.5 * sin(phase)
        let depth = ambience.mood == .warm ? 0.55 : 0.35
        let strength = ambience.intensity * (1 - depth + depth * pulse)
        let blobs: [(CGPoint, CGFloat, UIColor, Double)] = [
            (CGPoint(x: size.width * 0.22, y: size.height * 0.30),
             size.width * (0.55 + 0.10 * pulse), colors.0, 0.30),
            (CGPoint(x: size.width * 0.82, y: size.height * 0.72),
             size.width * (0.50 + 0.10 * (1 - pulse)), colors.1, 0.24),
        ]
        for (center, radius, color, peak) in blobs {
            let alpha = peak * strength
            guard alpha > 0.01,
                  let gradient = CGGradient(
                    colorsSpace: CGColorSpaceCreateDeviceRGB(),
                    colors: [color.withAlphaComponent(alpha).cgColor,
                             color.withAlphaComponent(0).cgColor] as CFArray,
                    locations: [0, 1]) else { continue }
            context.drawRadialGradient(
                gradient, startCenter: center, startRadius: 0,
                endCenter: center, endRadius: radius, options: [])
        }
    }
}
#endif
