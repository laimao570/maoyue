import Foundation
import Testing
@testable import CodaCore

@Suite("Android-borrowed interaction policies")
struct BorrowedInteractionPolicyTests {
    // MARK: Bottom-bar shrink

    @Test func shrinkNeedsScrollableRangeAndDisplacement() {
        var policy = BottomBarShrinkPolicy()
        // Barely scrollable page: never shrinks, no hint.
        policy.consume(deltaY: 200, offsetY: 200, minimumOffsetY: 0,
                       scrollableRange: 95, isUserDriven: true)
        #expect(!policy.isShrunk)
        #expect(policy.collapseFraction == 0)
        // Scrollable enough but displacement not yet accumulated.
        policy.consume(deltaY: 32, offsetY: 32, minimumOffsetY: 0,
                       scrollableRange: 96, isUserDriven: true)
        #expect(!policy.isShrunk)
        // 5% hint at half the threshold.
        #expect(abs(policy.collapseFraction - 0.025) < 0.0001)
        policy.consume(deltaY: 32, offsetY: 64, minimumOffsetY: 0,
                       scrollableRange: 96, isUserDriven: true)
        #expect(policy.isShrunk)
        #expect(policy.collapseFraction == 1)
    }

    @Test func programmaticScrollNeverTriggers() {
        var policy = BottomBarShrinkPolicy()
        policy.consume(deltaY: 500, offsetY: 500, minimumOffsetY: 0,
                       scrollableRange: 1000, isUserDriven: false)
        #expect(!policy.isShrunk)
        #expect(policy.collapseFraction == 0)
        // Shrink for real, then a programmatic jump must not expand either.
        policy.consume(deltaY: 64, offsetY: 564, minimumOffsetY: 0,
                       scrollableRange: 1000, isUserDriven: true)
        #expect(policy.isShrunk)
        policy.consume(deltaY: -400, offsetY: 164, minimumOffsetY: 0,
                       scrollableRange: 1000, isUserDriven: false)
        #expect(policy.isShrunk)
    }

    @Test func reverseAccumulationExpandsAndDirectionChangeResets() {
        var policy = BottomBarShrinkPolicy()
        policy.consume(deltaY: 64, offsetY: 300, minimumOffsetY: 0,
                       scrollableRange: 1000, isUserDriven: true)
        #expect(policy.isShrunk)
        policy.consume(deltaY: -40, offsetY: 260, minimumOffsetY: 0,
                       scrollableRange: 1000, isUserDriven: true)
        #expect(policy.isShrunk)
        // Direction change discards the reverse accumulation.
        policy.consume(deltaY: 10, offsetY: 270, minimumOffsetY: 0,
                       scrollableRange: 1000, isUserDriven: true)
        policy.consume(deltaY: -40, offsetY: 230, minimumOffsetY: 0,
                       scrollableRange: 1000, isUserDriven: true)
        #expect(policy.isShrunk)
        policy.consume(deltaY: -24, offsetY: 206, minimumOffsetY: 0,
                       scrollableRange: 1000, isUserDriven: true)
        #expect(!policy.isShrunk)
    }

    @Test func returningToTopExpands() {
        var policy = BottomBarShrinkPolicy()
        policy.consume(deltaY: 64, offsetY: 300, minimumOffsetY: -44,
                       scrollableRange: 1000, isUserDriven: true)
        #expect(policy.isShrunk)
        policy.consume(deltaY: -344, offsetY: -44, minimumOffsetY: -44,
                       scrollableRange: 1000, isUserDriven: true)
        #expect(!policy.isShrunk)
        #expect(policy.collapseFraction == 0)
    }

    // MARK: Cover peek

    @Test func coverPeekScales() {
        #expect(CoverPeekPolicy.toggledRestingScale(current: 1) == 2.5)
        #expect(CoverPeekPolicy.toggledRestingScale(current: 2.5) == 1)
        #expect(CoverPeekPolicy.displayScale(resting: 1, pinch: 3) == 3)
        #expect(CoverPeekPolicy.displayScale(resting: 2.5, pinch: 3) == 5)
        #expect(CoverPeekPolicy.displayScale(resting: 1, pinch: 0.5)
                == CoverPeekPolicy.minimumDisplayScale)
        let pan = CoverPeekPolicy.clampedPan(
            CGSize(width: 999, height: -999), scale: 2.5, size: 300)
        #expect(pan == CGSize(width: 225, height: -225))
        #expect(CoverPeekPolicy.clampedPan(
            CGSize(width: 50, height: 50), scale: 1, size: 300) == .zero)
    }

    // MARK: Queue reorder

    @Test func queueCentreLineSwap() {
        // Stride 48: crossing half a stride crosses the centre line.
        #expect(QueueReorderPolicy.targetIndex(
            startIndex: 2, translationY: 23, stride: 48, count: 10) == 2)
        #expect(QueueReorderPolicy.targetIndex(
            startIndex: 2, translationY: 24, stride: 48, count: 10) == 3)
        #expect(QueueReorderPolicy.targetIndex(
            startIndex: 2, translationY: -24, stride: 48, count: 10) == 1)
        #expect(QueueReorderPolicy.targetIndex(
            startIndex: 2, translationY: 9999, stride: 48, count: 10) == 9)
        #expect(QueueReorderPolicy.targetIndex(
            startIndex: 2, translationY: -9999, stride: 48, count: 10) == 0)
        // Displaced neighbours open the gap.
        #expect(QueueReorderPolicy.displacedOffset(
            rowIndex: 3, startIndex: 2, targetIndex: 4, stride: 48) == -48)
        #expect(QueueReorderPolicy.displacedOffset(
            rowIndex: 5, startIndex: 2, targetIndex: 4, stride: 48) == 0)
        #expect(QueueReorderPolicy.displacedOffset(
            rowIndex: 1, startIndex: 2, targetIndex: 0, stride: 48) == 48)
        // Move destination lands at the target index.
        #expect(QueueReorderPolicy.moveDestination(startIndex: 2, targetIndex: 4) == 5)
        #expect(QueueReorderPolicy.moveDestination(startIndex: 4, targetIndex: 2) == 2)
    }

    @Test func queueEdgeAutoScrollVelocity() {
        #expect(QueueReorderPolicy.autoScrollVelocity(
            fingerY: 300, viewportHeight: 600) == 0)
        #expect(QueueReorderPolicy.autoScrollVelocity(
            fingerY: 0, viewportHeight: 600)
                == -QueueReorderPolicy.maximumAutoScrollSpeed)
        #expect(QueueReorderPolicy.autoScrollVelocity(
            fingerY: 600, viewportHeight: 600)
                == QueueReorderPolicy.maximumAutoScrollSpeed)
        let nearBottom = QueueReorderPolicy.autoScrollVelocity(
            fingerY: 580, viewportHeight: 600)
        #expect(nearBottom > 0 && nearBottom < QueueReorderPolicy.maximumAutoScrollSpeed)
    }
}
