import Foundation
import Testing
@testable import CodaCore

@Suite struct MVAlignmentTests {
    private func offset(mv: TimeInterval, song: TimeInterval,
                        firstLyric: TimeInterval? = nil,
                        onset: TimeInterval? = nil,
                        end: TimeInterval? = nil) -> TimeInterval {
        MVAlignment.offset(for: MVAlignmentInput(
            mvDuration: mv, songDuration: song,
            firstLyricTime: firstLyric, audioOnset: onset, audioEnd: end))
    }

    @Test func storyHeadAndSilentCreditsAgree() {
        // AGA《孤雏》shape: 4:54 song, MV carries ~21s of head
        // before the music and silent credits after it. At song
        // 0:56 the MV must sit at 1:17, not 0:56.
        let value = offset(mv: 336, song: 294, firstLyric: 17,
                           onset: 21, end: 315)
        #expect(value == 21)
        #expect(MVAlignment.mvPosition(songPosition: 56, offset: value) == 77)
        #expect(MVAlignment.songPosition(mvPosition: 77, offset: value) == 56)
    }

    @Test func silentHeadOnly() {
        #expect(offset(mv: 260, song: 240, firstLyric: 12,
                       onset: 8, end: 259.5) == 8)
    }

    @Test func silentCreditsOnly() {
        // Music starts immediately, credits run silent after.
        #expect(offset(mv: 270, song: 240, firstLyric: 10,
                       onset: 0.1, end: 242) == 2)
    }

    @Test func equalLengthsNeedNoOffset() {
        #expect(offset(mv: 240.4, song: 240, firstLyric: 9,
                       onset: 0.2, end: 240.1) == 0)
        #expect(offset(mv: 240, song: 240) == 0)
    }

    @Test func trimmedIntroUsesFirstLyricBound() {
        // MV is 14s shorter, song intro is 16s: intro was cut.
        #expect(offset(mv: 226, song: 240, firstLyric: 16,
                       onset: 0.1, end: 225.8) == -14)
        // Deficit larger than the intro: only the intro part is
        // claimed as head trim, the rest is outro.
        #expect(offset(mv: 210, song: 240, firstLyric: 16,
                       onset: 0.1, end: 209.8) == -16)
    }

    @Test func longerMVWithSoundAtBothEndsFallsBackToZero() {
        // Dialogue head + music under credits: durations alone
        // cannot split the surplus, so no fabricated offset.
        #expect(offset(mv: 280, song: 240, firstLyric: 12,
                       onset: 0.1, end: 279.6) == 0)
    }

    @Test func disagreeingEndsTrustMeasuredHead() {
        // Credits reprise pushes the audio end out; the measured
        // silent head is the direct quantity.
        #expect(offset(mv: 300, song: 240, firstLyric: 12,
                       onset: 10, end: 295) == 10)
    }

    @Test func abnormalInputsFallBackToZero() {
        #expect(offset(mv: 0, song: 240) == 0)
        #expect(offset(mv: 240, song: 0) == 0)
        #expect(offset(mv: .nan, song: 240) == 0)
        // Not the same performance at all.
        #expect(offset(mv: 600, song: 240, onset: 30, end: 570) == 0)
        // Head claim far beyond the total surplus.
        #expect(offset(mv: 250, song: 240, firstLyric: 12,
                       onset: 80, end: 249.5) == 0)
    }

    @Test func firstLyricCannotLandOutsideMV() {
        // Offset would put the first vocal past the MV's end.
        #expect(offset(mv: 260, song: 240, firstLyric: 235,
                       onset: 25, end: 259.5) == 0)
    }
}
