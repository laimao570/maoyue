// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX NowPlayingPortraitArtwork.swift at
// 09713edb847a0f0a3515a34f779cc630d4fe5985. See ThirdPartyNotices/MeloX.md.
import Combine
import CoreMotion
import SwiftUI
import UIKit

#if os(iOS)
/// Portrait artwork backed by the already-loaded cover image.
///
/// Phase-3 micro-interactions (artwork page only, all inert at
/// header size and under Reduce Motion):
/// - left/right swipe to skip tracks, with rubber-band damping
///   and a light haptic when the drag crosses the commit
///   threshold;
/// - a slight CoreMotion parallax tilt (max ~4°, max ~6 pt
///   offset) so the cover feels like a physical card.
struct NowPlayingPortraitArtwork: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.imusicPullDownState) private var pullDownState
    /// Card is being pulled down: parallax tilt/highlight stop so the
    /// cover cannot drift against the card transform (ghost fix).
    @State private var isPullDownActive = false

    let image: PlatformImage?
    let isArtworkPage: Bool
    let isPlaying: Bool
    var track: Track? = nil
    /// Live position/duration feeding the cover progress ring.
    var position: () -> TimeInterval = { 0 }
    var duration: TimeInterval = 0
    /// Swipe-to-skip callbacks. Nil (the default) leaves the
    /// artwork non-interactive, exactly as before phase 3.
    var onSwipeNext: (() -> Void)? = nil
    var onSwipePrevious: (() -> Void)? = nil
    /// Tap on the large artwork (e.g. open the album). Only wired
    /// when the caller also enables hit testing on this view.
    var onTap: (() -> Void)? = nil

    @EnvironmentObject private var settings: SettingsManager
    @AppStorage(PlayerAppearanceKeys.colorTheme)
    private var themeRaw = PlayerColorTheme.classicBlue.rawValue
    @AppStorage(PlayerAppearanceKeys.playerSkin)
    private var skinRaw = PlayerSkin.classic.rawValue

    @State private var bounceScale: CGFloat = 1
    @State private var swipeOffset: CGFloat = 0
    @State private var swipeHapticArmed = true
    @StateObject private var parallax = ArtworkParallaxModel()

    private var pullDownPublisher: AnyPublisher<Bool, Never> {
        pullDownState?.$isActive.eraseToAnyPublisher()
            ?? Empty().eraseToAnyPublisher()
    }

    private var swipeEnabled: Bool {
        isArtworkPage && !reduceMotion
            && (onSwipeNext != nil || onSwipePrevious != nil)
    }

    var body: some View {
        // Gestures attach only when they can act, so a header-size
        // or callback-less artwork never claims touches meant for
        // the page's dismiss drag or the album link underneath.
        Group {
            if swipeEnabled || onTap != nil {
                card.gesture(swipeGesture)
                    .onTapGesture { onTap?() }
            } else {
                card
            }
        }
        .task(id: shouldBounce) { await animateBounce() }
        .onChange(of: reduceMotion) { reduced in
            if reduced {
                resetBounce()
                swipeOffset = 0
                parallax.stop()
            } else if isArtworkPage {
                parallax.start()
            }
        }
        .onChange(of: isArtworkPage) { expanded in
            if expanded, !reduceMotion {
                parallax.start()
            } else {
                parallax.stop()
                swipeOffset = 0
            }
        }
        .onReceive(pullDownPublisher) { active in
            isPullDownActive = active
            if active {
                parallax.stop(immediate: true)
            } else if isArtworkPage, !reduceMotion {
                parallax.start()
            }
        }
        .onAppear {
            if isArtworkPage, !reduceMotion { parallax.start() }
        }
        .onDisappear { parallax.stop() }
    }

    private var card: some View {
        ZStack {
            Rectangle().fill(.white.opacity(0.06))
                .overlay {
                    if image == nil {
                        Image(systemName: "music.note")
                            .font(.system(size: 48, weight: .light))
                            .foregroundStyle(.white.opacity(0.3))
                    }
                }
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            }
            if isArtworkPage {
                DynamicCoverArtworkView(
                    track: track,
                    cover: image,
                    isPlaying: isPlaying,
                    motionEnabled: settings.motionCoverEnabled && !isPullDownActive,
                        lyricEnabled: false
                )
            }
        }
        // No theme wash over the cover itself: the page backdrop
        // already carries backdropWash, and washing the artwork
        // too tinted the sharp cover (double wash).
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay { parallaxHighlight }
        .clipShape(RoundedRectangle(
            cornerRadius: isImmersiveSkin ? 0 : Theme.Radius.cover,
            style: .continuous))
        .playerSkin(PlayerSkin(rawValue: skinRaw) ?? .classic,
                    isPlaying: isPlaying,
                    accent: PlayerColorTheme.current.accent)
        .scaleEffect(bounceScale)
        // Cold diffuse shadow linked to play/pause (2026-12-30 spec):
        // playing y:18 radius:36 opacity:0.45, paused y:8 radius:20.
        .shadow(color: Color(red: 10 / 255, green: 18 / 255, blue: 28 / 255)
                    .opacity(shadowOpacity),
                radius: shadowRadius, y: shadowOffset)
        .shadow(color: Color(red: 126 / 255, green: 227 / 255, blue: 1)
                    .opacity(isArtworkPage ? 0.10 : 0),
                radius: 24, y: 8)
        .animation(reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.72),
                   value: isPlaying)
        // Swipe follow (damped) + parallax tilt. Both are pure
        // transforms on the finished card, so the dynamic cover
        // inside is never re-laid-out by them.
        .offset(x: swipeOffset + parallaxOffset.width,
                y: parallaxOffset.height)
        .rotation3DEffect(
            .degrees(parallaxTilt.height),
            axis: (x: 1, y: 0, z: 0), perspective: 0.4)
        .rotation3DEffect(
            .degrees(parallaxTilt.width
                     + Double(swipeOffset) / 40),
            axis: (x: 0, y: 1, z: 0), perspective: 0.4)
        .contentShape(RoundedRectangle(
            cornerRadius: Theme.Radius.cover, style: .continuous))
    }

    private var isImmersiveSkin: Bool {
        isArtworkPage && PlayerSkin(rawValue: skinRaw) == .immersive
    }

    /// Phase-4 highlight sweep riding the parallax tilt: one
    /// very faint diagonal sheen that slides across the cover
    /// as the device tilts. Artwork page only, gone under
    /// Reduce Motion (the tilt itself is zero then anyway).
    @ViewBuilder
    private var parallaxHighlight: some View {
        if isArtworkPage, !reduceMotion, !isPullDownActive {
            GeometryReader { proxy in
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.30),
                        .init(color: .white.opacity(0.10), location: 0.50),
                        .init(color: .clear, location: 0.70),
                    ],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
                .frame(width: proxy.size.width * 1.6,
                       height: proxy.size.height)
                .offset(x: -proxy.size.width * 0.3
                        + parallax.tilt.width * proxy.size.width * 0.35)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    // MARK: - Swipe to skip

    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 24)
            .onChanged { value in
                guard swipeEnabled else { return }
                let translation = value.translation
                // Horizontal intent only; vertical drags belong
                // to the page's collapse recognizer.
                guard abs(translation.width)
                        > abs(translation.height) * 1.5 else { return }
                swipeOffset = Self.dampedOffset(translation.width)
                if swipeHapticArmed, abs(translation.width) >= 64 {
                    swipeHapticArmed = false
                    UIImpactFeedbackGenerator(style: .light)
                        .impactOccurred()
                }
            }
            .onEnded { value in
                swipeHapticArmed = true
                guard swipeEnabled else {
                    swipeOffset = 0
                    return
                }
                let direction = IMusicTrackSwipePolicy.direction(
                    translation: value.translation,
                    predicted: value.predictedEndTranslation)
                if let direction {
                    if direction > 0 { onSwipeNext?() }
                    else { onSwipePrevious?() }
                }
                withAnimation(.spring(response: 0.42,
                                      dampingFraction: 0.82)) {
                    swipeOffset = 0
                }
            }
    }

    /// Rubber-band damping: 0.55× linear to 90 pt of travel,
    /// then progressively stiffer.
    private static func dampedOffset(_ translation: CGFloat) -> CGFloat {
        let magnitude = abs(translation)
        let linear = min(magnitude, 90) * 0.55
        let excess = max(magnitude - 90, 0)
        let damped = linear + 30 * CGFloat(1 - exp(-Double(excess) / 120))
        return translation < 0 ? -damped : damped
    }

    // MARK: - Parallax

    private var parallaxOffset: CGSize {
        guard isArtworkPage, !reduceMotion, !isPullDownActive else { return .zero }
        return CGSize(width: parallax.tilt.width * 6,
                      height: parallax.tilt.height * 6)
    }

    /// Tilt in degrees, max ~4° on each axis.
    private var parallaxTilt: CGSize {
        guard isArtworkPage, !reduceMotion, !isPullDownActive else { return .zero }
        return CGSize(width: parallax.tilt.width * 4,
                      height: -parallax.tilt.height * 4)
    }

    private var shouldBounce: Bool { isArtworkPage && isPlaying && !reduceMotion }
    private var shadowOpacity: Double { isArtworkPage ? (isPlaying ? 0.45 : 0.30) : 0 }
    private var shadowRadius: CGFloat { isArtworkPage ? (isPlaying ? 36 : 20) : 0 }
    private var shadowOffset: CGFloat { isArtworkPage ? (isPlaying ? 18 : 8) : 0 }

    private func resetBounce() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { bounceScale = 1 }
    }

    private func animateBounce() async {
        resetBounce()
        guard shouldBounce else { return }
        await Task.yield()
        guard !Task.isCancelled else { return }
        withAnimation(.easeOut(duration: 0.17)) { bounceScale = 1.055 }
        do { try await Task.sleep(for: .milliseconds(170)) }
        catch { return }
        guard !Task.isCancelled else { return }
        if #available(iOS 17, *) {
            withAnimation(.spring(duration: 0.42, bounce: 0.24)) { bounceScale = 1 }
        } else {
            // iOS 16 has no duration/bounce spring API.
            withAnimation(.spring(response: 0.42, dampingFraction: 0.76)) { bounceScale = 1 }
        }
    }
}

/// CoreMotion parallax source: publishes a smoothed tilt in
/// −1…1 on each axis, relative to the attitude when it started
/// (so however the phone is held, the cover starts level).
/// Updates at 30 Hz with a low-pass filter; stops cleanly and
/// eases back to level.
@MainActor
private final class ArtworkParallaxModel: ObservableObject {
    @Published private(set) var tilt: CGSize = .zero

    private let manager = CMMotionManager()
    private var reference: (roll: Double, pitch: Double)?

    func start() {
        guard manager.isDeviceMotionAvailable,
              !manager.isDeviceMotionActive else { return }
        reference = nil
        manager.deviceMotionUpdateInterval = 1.0 / 30
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let motion else { return }
            let roll = motion.attitude.roll
            let pitch = motion.attitude.pitch
            Task { @MainActor [weak self] in
                self?.applyAttitude(roll: roll, pitch: pitch)
            }
        }
    }

    private func applyAttitude(roll: Double, pitch: Double) {
        if reference == nil {
            reference = (roll, pitch)
            return
        }
        guard let reference else { return }
        // ~0.35 rad (≈20°) of device tilt maps to full cover
        // tilt; clamp so a pocketed phone can't spin the card.
        let targetX = min(max((roll - reference.roll) / 0.35, -1), 1)
        let targetY = min(max((pitch - reference.pitch) / 0.35, -1), 1)
        // Low-pass: the cover glides, never jitters.
        tilt = CGSize(
            width: tilt.width + (targetX - tilt.width) * 0.12,
            height: tilt.height + (targetY - tilt.height) * 0.12)
    }

    func stop(immediate: Bool = false) {
        if manager.isDeviceMotionActive {
            manager.stopDeviceMotionUpdates()
        }
        reference = nil
        if tilt != .zero {
            if immediate {
                // Pull-down: level the cover now, no spring drift
                // against the card transform.
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { tilt = .zero }
            } else {
                withAnimation(.spring(response: 0.5, dampingFraction: 0.9)) {
                    tilt = .zero
                }
            }
        }
    }
}

struct PortraitArtworkFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > 0, next.height > 0 { value = next }
    }
}

struct PortraitLyricsEntranceID: Equatable {
    let expanded: Bool
    let trackID: Int?
    let prepared: Bool
}
#endif
