// SPDX-License-Identifier: GPL-3.0-only
// Synchronization loop adapted from MeloX NowPlayingLyricSynchronizer.
// See ThirdPartyNotices/MeloX.md for source revision and integration changes.
import Combine
import Foundation

/// One lyric clock drives line focus, overlapping vocals and per-glyph progress.
/// Engine samples replace its anchor; neither SwiftUI nor the scrubber owns time.
@MainActor
final class LyricsCursor: ObservableObject {
    @Published var activeIndex: Int?
    @Published private(set) var activeIndices: Set<Int> = []
    @Published var seekRevision: UInt = 0 {
        didSet { restartTransitions(force: true) }
    }

    private var clock = LyricPlaybackClock()
    private var lyrics: ParsedLyrics?
    private var lyricsRevision: UInt = .max
    private var lines: [TimedLyricLine] = []
    private var indicesByID: [String: Int] = [:]
    private var rate: Double = 0
    private var duration: TimeInterval = 0
    private var advanceTime: TimeInterval = 0
    private var timeOffset: TimeInterval = 0
    private var transition: Task<Void, Never>?
    /// No authored transition remains (song tail / last line):
    /// stop respawning a task on every 20 ms synchronize.
    private var transitionsExhausted = false
    private var lastSample = Date.distantPast

    /// Larger differences are seeks or stalls and take effect at once.
    private static let slewLimit: TimeInterval = 0.12

    var playbackTime: TimeInterval { clock.position(duration: duration) + timeOffset }

    func timeUntilFocus(at lyricTime: TimeInterval) -> TimeInterval? {
        guard rate > 0 else { return nil }
        return (lyricTime - (playbackTime + advanceTime)) / rate
    }

    func synchronize(lyrics: ParsedLyrics?, revision: UInt = 0, at time: TimeInterval, playing: Bool,
                     rate: Double = 1, duration: TimeInterval = 0,
                     advanceTime: TimeInterval = 0, timeOffset: TimeInterval = 0, sampledAt date: Date = Date()) {
        guard time.isFinite, timeOffset.isFinite else { return }
        // Revision, not `self.lyrics != lyrics`: ParsedLyrics is a
        // value type holding every line, so equality walked the
        // whole song on every 20 ms tick (50 full compares/sec).
        let changed = revision != lyricsRevision
        if changed { lyricsRevision = revision }
        let nextRate = playing && rate.isFinite ? max(rate, 0) : 0
        let stateChanged = nextRate != self.rate || advanceTime != self.advanceTime || timeOffset != self.timeOffset
        let previous = LyricPlaybackTimeline.position(
            at: clock.position(at: date, duration: self.duration) + self.timeOffset + self.advanceTime, in: lines)
        if changed {
            self.lyrics = lyrics
            lines = lyrics?.synchronizedLines ?? []
            // uniquingKeysWith: a line id is time+text-derived
            // on some paths, so duplicate lines (same timestamp
            // and text — duet/background repeats) can collide;
            // uniqueKeysWithValues would crash playback on
            // such a lyric file. First occurrence wins, which
            // matches the timeline's highlighted-line lookup.
            indicesByID = Dictionary(
                lines.enumerated().map { ($0.element.id, $0.offset) },
                uniquingKeysWith: { first, _ in first })
        }
        // The engine reports whole render blocks, so samples jitter around the
        // true position. Snapping to each one stutters the wipe and can bounce
        // focus back across a line boundary; slew small errors, never reversing.
        var anchor = time
        if !changed, timeOffset == self.timeOffset, advanceTime == self.advanceTime,
           nextRate > 0, self.rate > 0 {
            let projected = clock.position(at: date, duration: self.duration)
            let drift = time - projected
            if abs(drift) < Self.slewLimit {
                let elapsed = max(date.timeIntervalSince(lastSample), 0)
                anchor = projected + max(drift * 0.08, -elapsed * self.rate * 0.5)
            }
        }
        lastSample = date
        self.duration = duration
        self.advanceTime = advanceTime
        self.timeOffset = timeOffset
        self.rate = nextRate
        clock.reanchor(to: anchor, rate: nextRate, at: date)
        let current = publishPosition(at: date)
        if changed || stateChanged {
            restartTransitions(force: true)
        } else if !transitionsExhausted,
                  transition == nil
                    || previous.nextTransitionTime != current.nextTransitionTime {
            restartTransitions()
        }
    }

    @discardableResult
    private func publishPosition(at date: Date = Date()) -> LyricPlaybackPosition {
        let position = LyricPlaybackTimeline.position(
            at: clock.position(at: date, duration: duration) + timeOffset + advanceTime, in: lines)
        let index = position.highlightedLyricID.flatMap { indicesByID[$0] }
        let active = Set(position.activeLyricIDs.compactMap { indicesByID[$0] })
        if activeIndex != index { activeIndex = index }
        if activeIndices != active { activeIndices = active }
        return position
    }

    private func nextTransitionDelay() -> TimeInterval? {
        let position = publishPosition()
        guard let next = position.nextTransitionTime else { return nil }
        return timeUntilFocus(at: next)
    }

    private func restartTransitions(force: Bool = false) {
        if force { transitionsExhausted = false }
        transition?.cancel()
        transition = nil
        guard rate > 0, !lines.isEmpty else { return }
        // Schedule the next authored transition, then consult the
        // projected engine clock again. A seek/pause/source change cancels it.
        transition = Task { [weak self] in
            while !Task.isCancelled {
                guard let remaining = self?.nextTransitionDelay() else {
                    self?.transitionsExhausted = true
                    return
                }
                guard remaining > 0 else {
                    await Task.yield()
                    continue
                }
                do { try await Task.sleep(for: .seconds(remaining)) }
                catch { return }
            }
        }
    }

    deinit { transition?.cancel() }
}
