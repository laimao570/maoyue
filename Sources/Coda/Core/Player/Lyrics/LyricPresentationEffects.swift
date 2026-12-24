import CoreGraphics
import Foundation

/// Presentation rules for the lyric column, kept as pure functions so the
/// visual behaviour can be checked without a running player.
///
/// Behaviour studied from accompanist-lyrics-ui (Apache-2.0) and
/// NeriPlayer (GPL; behaviour only, independently implemented here) —
/// see ThirdPartyNotices. No code was copied from either.
enum LyricRowEffects {
    // MARK: - Distance blur

    /// Blur grows with the row's distance from the active line and is
    /// capped, so far rows plateau instead of dissolving. Manual
    /// browsing disables it outright: a reader scrolling by hand gets
    /// sharp text everywhere.
    static func blurRadius(distance: Int, isActive: Bool, isBrowsing: Bool,
                           increasedContrast: Bool, suppressed: Bool) -> CGFloat {
        guard !isActive, !isBrowsing, !increasedContrast, !suppressed else { return 0 }
        return min(3.5, CGFloat(abs(distance)) * 0.65)
    }

    // MARK: - Background-vocal reveal window

    /// How revealed a background-vocal (伴唱) line is at `time`:
    /// it materialises over the 600 ms before it starts, stays fully
    /// present while sung, and settles back over the 600 ms after it
    /// ends. 0 = resting (dim, slightly shrunk), 1 = fully present.
    static let backgroundRevealWindow: TimeInterval = 0.6

    static func backgroundReveal(at time: TimeInterval,
                                 start: TimeInterval,
                                 end: TimeInterval) -> Double {
        let window = backgroundRevealWindow
        guard time.isFinite, start.isFinite, end.isFinite, end >= start else { return 0 }
        if time < start - window || time > end + window { return 0 }
        if time < start { return smoothstep((time - (start - window)) / window) }
        if time <= end { return 1 }
        return 1 - smoothstep((time - end) / window)
    }

    private static func smoothstep(_ value: Double) -> Double {
        let progress = min(max(value, 0), 1)
        return progress * progress * (3 - 2 * progress)
    }

    // MARK: - Interlude breathing dots

    /// A gap longer than this between the end of one line and the
    /// start of the next is an interlude and earns breathing dots.
    static let interludeThreshold: TimeInterval = 5

    static func isInterlude(gap: TimeInterval) -> Bool {
        gap.isFinite && gap > interludeThreshold
    }

    /// Breath phase for one dot: dots swell in sequence while the
    /// interlude plays. Returns 0...1.
    static func breathingDotPhase(at time: TimeInterval, dotIndex: Int,
                                  dotCount: Int = 3) -> Double {
        guard time.isFinite, dotCount > 0 else { return 0 }
        let cycle: TimeInterval = 1.8
        let offset = Double(dotIndex) / Double(dotCount)
        let phase = (time / cycle + offset).truncatingRemainder(dividingBy: 1)
        let wrapped = phase < 0 ? phase + 1 : phase
        // Sine breath, sharpened a little so each dot clearly pulses.
        return pow(0.5 + 0.5 * sin((wrapped - 0.25) * 2 * .pi), 1.5)
    }

    // MARK: - Duet width

    /// Duet lines stand on their own side at most 85% of the column
    /// wide, so the two voices read as a conversation instead of two
    /// full-width columns. Together/centre lines keep full width.
    static func duetMaxWidth(columnWidth: CGFloat, side: LyricDuetSide,
                             duetActive: Bool) -> CGFloat? {
        guard duetActive, side != .center, columnWidth > 0 else { return nil }
        return columnWidth * 0.85
    }

    // MARK: - Staggered scroll

    /// Per-row stagger delay for the line-change spring scroll. The
    /// stagger saturates after a dozen rows: rows further away move
    /// with the last staggered row instead of trailing ever later.
    static let maximumStaggerSlots = 12

    static func staggerDelay(order: Int, step: TimeInterval) -> TimeInterval {
        Double(min(max(order - 1, 0), maximumStaggerSlots)) * step
    }
}
