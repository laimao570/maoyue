// SPDX-License-Identifier: AGPL-3.0-or-later
// Player skin framing for the artwork view, designed in-house.

import SwiftUI

extension View {
    /// Re-frames the player artwork according to the chosen skin.
    ///
    /// The content is the existing artwork view (still cover plus any
    /// dynamic-cover / lyric overlay already composited inside
    /// it), so skins compose with every cover source instead of
    /// replacing it. `size` is the artwork's square side when the
    /// caller knows it (the phone player, whose artwork flies between
    /// the song and lyrics pages at a known rect); pass `nil` where
    /// the artwork fills its container and the size is measured.
    /// The classic skin is the identity: the original cover, untouched.
    func playerSkin(
        _ skin: PlayerSkin,
        isPlaying: Bool,
        accent: Color,
        size: CGFloat? = nil
    ) -> some View {
        modifier(PlayerSkinModifier(skin: skin, isPlaying: isPlaying, accent: accent, size: size))
    }
}

private struct PlayerSkinModifier: ViewModifier {
    let skin: PlayerSkin
    let isPlaying: Bool
    let accent: Color
    let size: CGFloat?

    @ViewBuilder
    func body(content: Content) -> some View {
        switch skin {
        case .classic:
            content
        case .vinyl, .card, .immersive, .cdJewel:
            if let size {
                decorated(content, side: size)
                    .frame(width: size, height: size)
            } else {
                GeometryReader { proxy in
                    decorated(content, side: min(proxy.size.width, proxy.size.height))
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
            }
        }
    }

    @ViewBuilder
    private func decorated(_ content: Content, side: CGFloat) -> some View {
        switch skin {
        case .classic:
            content
        case .vinyl:
            VinylSkinArtwork(side: side, isPlaying: isPlaying, accent: accent) { content }
        case .card:
            CardSkinArtwork(side: side, accent: accent) { content }
        case .immersive:
            ImmersiveSkinArtwork(side: side) { content }
        case .cdJewel:
            CDJewelSkinArtwork(side: side) { content }
        }
    }
}

// MARK: - Vinyl

/// A vinyl disc: grooved black platter, the cover clipped to a circle
/// as the label, a spindle hole, and a tonearm that swings in while
/// playing. The whole disc (label included, so a dynamic cover turns
/// with it) rotates at a steady 5 rpm while playing and holds its
/// angle when paused — no snap back to zero.
private struct VinylSkinArtwork<Content: View>: View {
    let side: CGFloat
    let isPlaying: Bool
    let accent: Color
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var baseAngle: Double = 0
    @State private var segmentStart: Date?
    /// Tonearm swing 0 = parked off the disc, 1 = needle in the groove.
    @State private var armSwing: CGFloat = 0

    private static var degreesPerSecond: Double { 360.0 / 12.0 }

    var body: some View {
        ZStack {
            Ellipse()
                .fill(Color.black.opacity(0.35))
                .frame(width: side * 0.86, height: side * 0.10)
                .blur(radius: side * 0.03)
                .offset(y: side * 0.47)
            disc
            sheen
            tonearm
        }
        .frame(width: side, height: side)
        .onAppear {
            if isPlaying { segmentStart = Date() }
            armSwing = isPlaying ? 1 : 0
        }
        .onChange(of: isPlaying) { playing in
            if playing {
                segmentStart = Date()
            } else {
                baseAngle = angle(at: Date())
                segmentStart = nil
            }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.7)) {
                armSwing = playing ? 1 : 0
            }
        }
    }

    private func angle(at date: Date) -> Double {
        guard !reduceMotion, let segmentStart else { return baseAngle }
        return baseAngle + date.timeIntervalSince(segmentStart) * Self.degreesPerSecond
    }

    private var disc: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !isPlaying || reduceMotion)) { context in
            ZStack {
                // Platter body: near-black with a warm centre falloff,
                // not the flat grey donut of the first version.
                Circle()
                    .fill(RadialGradient(
                        colors: [Color(red: 0.13, green: 0.12, blue: 0.12),
                                 Color(red: 0.05, green: 0.05, blue: 0.055),
                                 Color(red: 0.09, green: 0.09, blue: 0.10)],
                        center: .center,
                        startRadius: side * 0.10,
                        endRadius: side * 0.50))
                // Dense grooves with three wider track bands.
                ForEach(Array(stride(from: 0.965, through: 0.675, by: -0.021)), id: \.self) { fraction in
                    Circle()
                        .stroke(Color.white.opacity(0.055), lineWidth: max(0.6, side * 0.0022))
                        .frame(width: side * fraction, height: side * fraction)
                }
                ForEach([0.90, 0.80, 0.70], id: \.self) { fraction in
                    Circle()
                        .stroke(Color.black.opacity(0.55), lineWidth: max(2, side * 0.010))
                        .frame(width: side * fraction, height: side * fraction)
                    Circle()
                        .stroke(Color.white.opacity(0.10), lineWidth: max(0.8, side * 0.003))
                        .frame(width: side * (fraction - 0.018), height: side * (fraction - 0.018))
                }
                // Dead-wax ring before the label.
                Circle()
                    .stroke(Color.white.opacity(0.14), lineWidth: max(1, side * 0.004))
                    .frame(width: side * 0.655, height: side * 0.655)
                // Label: cover enlarged to 0.60 of the disc diameter
                // (Kai 2026-12-31: 0.405 poster was too small to read);
                // grooves, track bands and tonearm stay visible outside.
                Circle()
                    .fill(Color(red: 0.96, green: 0.94, blue: 0.90))
                    .frame(width: side * 0.625, height: side * 0.625)
                content()
                    .clipShape(Circle())
                    .scaleEffect(0.60)
                Circle()
                    .stroke(accent.opacity(0.55), lineWidth: max(1, side * 0.004))
                    .frame(width: side * 0.625, height: side * 0.625)
                // Metal spindle.
                Circle()
                    .fill(LinearGradient(colors: [Color(white: 0.92), Color(white: 0.45)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(Circle().stroke(Color.black.opacity(0.35), lineWidth: 0.8))
                    .frame(width: max(9, side * 0.042), height: max(9, side * 0.042))
            }
            .frame(width: side, height: side)
            .rotationEffect(.degrees(angle(at: context.date)))
            .shadow(color: .black.opacity(0.45), radius: side * 0.055, y: side * 0.03)
        }
    }

    /// Fixed light reflection: two soft wedges that stay put while the
    /// disc turns under them, the way a real record catches a window.
    private var sheen: some View {
        Circle()
            .fill(AngularGradient(
                stops: [
                    .init(color: .clear, location: 0.00),
                    .init(color: .white.opacity(0.16), location: 0.10),
                    .init(color: .clear, location: 0.24),
                    .init(color: .clear, location: 0.50),
                    .init(color: .white.opacity(0.10), location: 0.60),
                    .init(color: .clear, location: 0.74),
                    .init(color: .clear, location: 1.00),
                ],
                center: .center))
            .frame(width: side * 0.985, height: side * 0.985)
            .blendMode(.screen)
            .overlay(
                Circle().strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.38), .white.opacity(0.05),
                                            .black.opacity(0.45)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: max(1, side * 0.005)))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    /// Real tonearm geometry: pivot base with counterweight stub, a
    /// tapered tube, and an angled headshell whose needle lands in the
    /// outer groove — not a thin stick pointing at the label centre.
    @ViewBuilder
    private var tonearm: some View {
        if side >= 120 {
            let pivot = CGPoint(x: side * 0.865, y: side * 0.115)
            let parked = CGPoint(x: side * 0.945, y: side * 0.42)
            let groove = CGPoint(x: side * 0.675, y: side * 0.285)
            let needle = CGPoint(
                x: parked.x + (groove.x - parked.x) * armSwing,
                y: parked.y + (groove.y - parked.y) * armSwing)
            let dx = needle.x - pivot.x, dy = needle.y - pivot.y
            let length = max(hypot(dx, dy), 1)
            let ux = dx / length, uy = dy / length
            let counter = CGPoint(x: pivot.x - ux * side * 0.085,
                                  y: pivot.y - uy * side * 0.085)
            let shellAngle = atan2(dy, dx) * 180 / .pi + 22
            ZStack {
                // Counterweight stub + weight.
                Path { path in
                    path.move(to: pivot); path.addLine(to: counter)
                }
                .stroke(Color(white: 0.55), style: StrokeStyle(lineWidth: max(3, side * 0.014), lineCap: .round))
                Circle()
                    .fill(LinearGradient(colors: [Color(white: 0.38), Color(white: 0.14)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: side * 0.062, height: side * 0.062)
                    .position(counter)
                // Arm tube with a soft shadow so it floats over the disc.
                Path { path in
                    path.move(to: pivot); path.addLine(to: needle)
                }
                .stroke(LinearGradient(colors: [Color(white: 0.92), Color(white: 0.58)],
                                       startPoint: .top, endPoint: .bottom),
                        style: StrokeStyle(lineWidth: max(3.5, side * 0.015), lineCap: .round))
                .shadow(color: .black.opacity(0.45), radius: 3, y: 3)
                // Headshell + cartridge at the needle.
                RoundedRectangle(cornerRadius: side * 0.008, style: .continuous)
                    .fill(LinearGradient(colors: [Color(white: 0.30), Color(white: 0.12)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: side * 0.085, height: side * 0.034)
                    .rotationEffect(.degrees(shellAngle))
                    .position(needle)
                    .shadow(color: .black.opacity(0.4), radius: 2, y: 2)
                // Pivot base: stepped metal plinth.
                Circle()
                    .fill(LinearGradient(colors: [Color(white: 0.42), Color(white: 0.16)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(Circle().stroke(Color.white.opacity(0.35), lineWidth: 1))
                    .frame(width: side * 0.105, height: side * 0.105)
                    .position(pivot)
                    .shadow(color: .black.opacity(0.4), radius: 4, y: 3)
                Circle()
                    .fill(LinearGradient(colors: [Color(white: 0.95), Color(white: 0.55)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: side * 0.040, height: side * 0.040)
                    .position(pivot)
            }
            .frame(width: side, height: side)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

// MARK: - Card

/// The cover mounted on a raised card: theme-tinted surface and
/// border, the cover inset with a deeper bottom margin like a
/// printed photo card, and a small accent rule along the foot.
private struct CardSkinArtwork<Content: View>: View {
    let side: CGFloat
    let accent: Color
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack {
            // Opaque photo-card stock: unmistakably different from the
            // bare classic cover even on a light backdrop.
            RoundedRectangle(cornerRadius: side * 0.045, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(red: 1.0, green: 0.99, blue: 0.96),
                                 Color(red: 0.94, green: 0.93, blue: 0.90)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: side * 0.045, style: .continuous)
                        .stroke(accent.opacity(0.65), lineWidth: max(1.5, side * 0.007))
                )
                .shadow(color: .black.opacity(0.42), radius: side * 0.06, y: side * 0.04)
            content()
                .scaleEffect(0.80)
                .offset(y: -side * 0.065)
                .overlay(
                    RoundedRectangle(cornerRadius: side * 0.03, style: .continuous)
                        .stroke(Color.black.opacity(0.14), lineWidth: 1)
                        .scaleEffect(0.80)
                        .offset(y: -side * 0.065)
                )
            HStack(spacing: side * 0.035) {
                Capsule()
                    .fill(accent)
                    .frame(width: side * 0.22, height: max(4, side * 0.016))
                ForEach(0..<3, id: \.self) { _ in
                    Circle()
                        .fill(accent.opacity(0.45))
                        .frame(width: max(4, side * 0.016), height: max(4, side * 0.016))
                }
            }
            .offset(y: side * 0.435)
        }
        .frame(width: side, height: side)
        .rotationEffect(.degrees(-1.6))
    }
}


// MARK: - Immersive poster (phase 4)

/// Borderless poster: the cover is scaled a touch past its frame
/// and masked so the bottom fifth dissolves into the backdrop
/// instead of ending on a hard edge. Callers drop the corner
/// radius and the side margins for this skin, so the artwork
/// truly bleeds to the screen edges at the top.
private struct ImmersiveSkinArtwork<Content: View>: View {
    let side: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .scaleEffect(1.06)
            .offset(y: -side * 0.02)
            .frame(width: side, height: side)
            .clipped()
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.78),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom)
            )
            .accessibilityHidden(true)
    }
}

// MARK: - CD jewel case (phase 4)

/// Transparent acrylic jewel case: the cover sits inside a clear
/// shell with a spine strip on the left, a bevelled rim, corner
/// highlights and one diagonal reflection sweeping the plastic.
/// Purely a frame — the cover source (dynamic cover included)
/// is untouched underneath.
private struct CDJewelSkinArtwork<Content: View>: View {
    let side: CGFloat
    @ViewBuilder let content: () -> Content

    private var corner: CGFloat { max(4, side * 0.018) }

    var body: some View {
        ZStack {
            // Acrylic shell.
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(Color.white.opacity(0.08))
            content()
                .scaleEffect(0.94)
                .offset(x: side * 0.018)
                .clipShape(RoundedRectangle(cornerRadius: corner * 0.6,
                                            style: .continuous))
            // Spine strip with its hinge ticks.
            HStack(spacing: 0) {
                ZStack {
                    Rectangle()
                        .fill(LinearGradient(
                            colors: [.white.opacity(0.28), .white.opacity(0.06),
                                     .black.opacity(0.12)],
                            startPoint: .leading, endPoint: .trailing))
                    VStack {
                        ForEach(0..<3, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: 1)
                                .fill(Color.white.opacity(0.35))
                                .frame(width: max(2, side * 0.012),
                                       height: side * 0.05)
                            Spacer()
                        }
                    }
                    .padding(.vertical, side * 0.08)
                }
                .frame(width: side * 0.055)
                Spacer(minLength: 0)
            }
            // Diagonal reflection across the plastic.
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.18),
                    .init(color: .white.opacity(0.16), location: 0.38),
                    .init(color: .white.opacity(0.03), location: 0.52),
                    .init(color: .clear, location: 0.72),
                ],
                startPoint: .topLeading, endPoint: .bottomTrailing)
            // Bevelled rim: bright top/left, dimmer bottom/right.
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.55), .white.opacity(0.18),
                                 .black.opacity(0.25)],
                        startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: max(1, side * 0.006))
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14),
                              lineWidth: max(1, side * 0.014))
                .padding(side * 0.012)
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .shadow(color: .black.opacity(0.38), radius: side * 0.05, y: side * 0.03)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
