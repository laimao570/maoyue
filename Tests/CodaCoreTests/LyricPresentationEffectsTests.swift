import Foundation
import Testing
@testable import CodaCore

@Suite struct LyricPresentationEffectsTests {
    @Test func blurGrowsWithDistanceCapsAndBrowsingDisables() {
        func blur(_ distance: Int, browsing: Bool = false) -> CGFloat {
            LyricRowEffects.blurRadius(distance: distance, isActive: false,
                                       isBrowsing: browsing,
                                       increasedContrast: false, suppressed: false)
        }
        #expect(blur(0) == 0)
        #expect(blur(1) > 0)
        #expect(blur(3) > blur(1))
        #expect(blur(-3) == blur(3))
        #expect(blur(20) == 3.5)
        #expect(blur(5, browsing: true) == 0)
    }

    @Test func backgroundRevealWindowIsPlusMinus600ms() {
        let start = 10.0, end = 12.0
        #expect(LyricRowEffects.backgroundReveal(at: 9.3, start: start, end: end) == 0)
        let entering = LyricRowEffects.backgroundReveal(at: 9.7, start: start, end: end)
        #expect(entering > 0 && entering < 1)
        #expect(LyricRowEffects.backgroundReveal(at: 11, start: start, end: end) == 1)
        let leaving = LyricRowEffects.backgroundReveal(at: 12.3, start: start, end: end)
        #expect(leaving > 0 && leaving < 1)
        #expect(LyricRowEffects.backgroundReveal(at: 12.7, start: start, end: end) == 0)
    }

    @Test func interludeNeedsMoreThanFiveSeconds() {
        #expect(!LyricRowEffects.isInterlude(gap: 5))
        #expect(LyricRowEffects.isInterlude(gap: 5.1))
        #expect(!LyricRowEffects.isInterlude(gap: -1))
    }

    @Test func breathingDotsStayInRangeAndStagger() {
        let phases = (0..<3).map {
            LyricRowEffects.breathingDotPhase(at: 3.2, dotIndex: $0)
        }
        #expect(phases.allSatisfy { (0...1).contains($0) })
        #expect(Set(phases).count > 1)
    }

    @Test func duetLinesCapAt85Percent() {
        #expect(LyricRowEffects.duetMaxWidth(columnWidth: 400, side: .left,
                                             duetActive: true) == 340)
        #expect(LyricRowEffects.duetMaxWidth(columnWidth: 400, side: .right,
                                             duetActive: true) == 340)
        #expect(LyricRowEffects.duetMaxWidth(columnWidth: 400, side: .center,
                                             duetActive: true) == nil)
        #expect(LyricRowEffects.duetMaxWidth(columnWidth: 400, side: .left,
                                             duetActive: false) == nil)
    }

    @Test func staggerDelaySaturates() {
        #expect(LyricRowEffects.staggerDelay(order: 0, step: 0.05) == 0)
        #expect(LyricRowEffects.staggerDelay(order: 2, step: 0.05) == 0.05)
        #expect(LyricRowEffects.staggerDelay(order: 100, step: 0.05)
                == LyricRowEffects.staggerDelay(order: 13, step: 0.05))
    }
}
