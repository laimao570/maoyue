// SPDX-License-Identifier: AGPL-3.0-or-later
// Rainbow progress ring around the player-page cover, in the visual
// language of a floating-button progress ring: a faint full track, the
// played portion as a rainbow-gradient arc, marquee light dots running
// along the played arc, and a soft head dot at the progress tip.
// Style B (chosen): low-saturation pastel rainbow, thin ring, no
// breathing/pulse, slow marquee dots.
// Progress = live playback position / duration, read every frame from
// the position closure, so it advances while playing, freezes on
// pause, follows seeks, and resets on track change. Two weights for
// comparison — thin (default) and thickGlow (bolder, blurred halo).

import SwiftUI

enum RainbowMarqueeStyle {
    case thin
    case thickGlow

    var lineWidth: CGFloat {
        switch self {
        case .thin: return 2.5
        case .thickGlow: return 5
        }
    }

    var glowRadius: CGFloat {
        switch self {
        case .thin: return 3
        case .thickGlow: return 8
        }
    }
}

struct RainbowMarqueeBorder: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let isPlaying: Bool
    var style: RainbowMarqueeStyle = .thin
    var cornerRadius: CGFloat = 16
    /// Live playback position in seconds, sampled per frame.
    var position: () -> TimeInterval = { 0 }
    /// Total track duration in seconds; 0 shows the empty track only.
    var duration: TimeInterval = 0
    /// Seconds per full hue-wheel turn.
    var period: Double = 18

    private var animating: Bool { isPlaying && !reduceMotion }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animating)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            let phase = time.truncatingRemainder(dividingBy: period) / period
            ring(fraction: progressFraction, phase: phase, time: time)
        }
    }

    private var progressFraction: Double {
        guard duration > 0 else { return 0 }
        return min(max(position() / duration, 0), 1)
    }

    private func ring(fraction: Double, phase: Double, time: Double) -> some View {
        GeometryReader { geometry in
            let size = geometry.size
            let gradient = AngularGradient(
                colors: Self.rainbowColors,
                center: .center,
                angle: .degrees(phase * 360)
            )
            ZStack {
                // Faint full track: the unplayed remainder.
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(Color.white.opacity(0.16), lineWidth: style.lineWidth)
                if fraction > 0 {
                    let arc = progressPath(fraction: fraction, size: size)
                    arc.stroke(
                        gradient,
                        style: StrokeStyle(lineWidth: style.lineWidth, lineCap: .round)
                    )
                    .shadow(color: .pink.opacity(0.22), radius: style.glowRadius)
                    if animating {
                        // Marquee light dots running along the played arc.
                        arc.stroke(
                            Color.white.opacity(0.75),
                            style: StrokeStyle(
                                lineWidth: style.lineWidth + 1,
                                lineCap: .round,
                                dash: [0.1, 26],
                                dashPhase: -time * 14
                            )
                        )
                    }
                    headDot(fraction: fraction, size: size, time: time)
                }
            }
        }
    }

    private func headDot(fraction: Double, size: CGSize, time: Double) -> some View {
        let point = perimeterPoint(fraction: fraction, size: size)
        // No breathing pulse (style B): fixed-size head dot.
        let diameter = style.lineWidth + 4
        return Circle()
            .fill(Color.white)
            .frame(width: diameter, height: diameter)
            .shadow(color: .pink.opacity(0.35), radius: style.glowRadius)
            .position(point)
    }

    /// Played-arc path sampled along the rounded-rect perimeter,
    /// starting at top center and running clockwise, so the arc tip
    /// and the head dot always agree.
    private func progressPath(fraction: Double, size: CGSize) -> Path {
        var path = Path()
        let steps = max(2, Int(fraction * 96))
        for step in 0...steps {
            let point = perimeterPoint(
                fraction: fraction * Double(step) / Double(steps), size: size)
            if step == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        return path
    }

    /// Point at `fraction` (0...1) along the rounded-rect perimeter,
    /// starting at top center, clockwise.
    private func perimeterPoint(fraction: Double, size: CGSize) -> CGPoint {
        let width = size.width
        let height = size.height
        let radius = min(cornerRadius, min(width, height) / 2)
        let straightX = max(width - 2 * radius, 0)
        let straightY = max(height - 2 * radius, 0)
        let cornerArc = Double.pi * Double(radius) / 2
        let perimeter = 2 * Double(straightX) + 2 * Double(straightY) + 4 * cornerArc
        guard perimeter > 0 else { return CGPoint(x: width / 2, y: 0) }
        var distance = min(max(fraction, 0), 1) * perimeter

        // Segment lengths in order from top center, clockwise:
        // half top edge, TR corner, right edge, BR corner, bottom edge,
        // BL corner, left edge, TL corner, half top edge.
        let segments: [Double] = [
            Double(straightX) / 2, cornerArc, Double(straightY), cornerArc,
            Double(straightX), cornerArc, Double(straightY), cornerArc,
            Double(straightX) / 2,
        ]
        var index = 0
        while index < segments.count - 1, distance > segments[index] {
            distance -= segments[index]
            index += 1
        }
        let t = segments[index] > 0 ? distance / segments[index] : 0
        let r = Double(radius)
        switch index {
        case 0: // top edge, center to right
            return CGPoint(x: width / 2 + CGFloat(t * Double(straightX) / 2), y: 0)
        case 1: // top-right corner
            return cornerPoint(centerX: width - radius, centerY: radius,
                               radius: r, startAngle: -Double.pi / 2, t: t)
        case 2: // right edge
            return CGPoint(x: width, y: radius + CGFloat(t * Double(straightY)))
        case 3: // bottom-right corner
            return cornerPoint(centerX: width - radius, centerY: height - radius,
                               radius: r, startAngle: 0, t: t)
        case 4: // bottom edge, right to left
            return CGPoint(x: width - radius - CGFloat(t * Double(straightX)), y: height)
        case 5: // bottom-left corner
            return cornerPoint(centerX: radius, centerY: height - radius,
                               radius: r, startAngle: Double.pi / 2, t: t)
        case 6: // left edge, bottom to top
            return CGPoint(x: 0, y: height - radius - CGFloat(t * Double(straightY)))
        case 7: // top-left corner
            return cornerPoint(centerX: radius, centerY: radius,
                               radius: r, startAngle: Double.pi, t: t)
        default: // top edge, left to center
            return CGPoint(x: radius + CGFloat(t * Double(straightX) / 2), y: 0)
        }
    }

    private func cornerPoint(
        centerX: CGFloat, centerY: CGFloat, radius: Double,
        startAngle: Double, t: Double
    ) -> CGPoint {
        let angle = startAngle + t * Double.pi / 2
        return CGPoint(
            x: centerX + CGFloat(cos(angle) * radius),
            y: centerY + CGFloat(sin(angle) * radius)
        )
    }

    /// Low-saturation pastel rainbow (saturation ~0.38).
    static let rainbowColors: [Color] = (0...8).map { step in
        Color(hue: Double(step) / 8, saturation: 0.38, brightness: 0.96)
    }
}
