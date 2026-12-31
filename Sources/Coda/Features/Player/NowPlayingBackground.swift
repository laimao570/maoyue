// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
// MeloX's version reads `AppSettings` from the environment; this one
// reads Heartbeat's `SettingsManager`. The flowing-light style is Coda's
// Metal fluid background (see NowPlayingFluidBackground.swift), with the
// colour slider wired into its shader saturation; the motion clock runs
// at Coda's fixed speed; the blurred-artwork style is unchanged.

import QuartzCore
import SwiftUI

/// Player background, switching on the `playerBackgroundStyle` setting:
/// flowing light (Coda's fluid background) or blurred artwork.
struct NowPlayingBackground: View {
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.accessibilityReduceMotion)
    private var accessibilityReduceMotion

    let artworkURL: URL?
    let isPlaying: Bool
    /// Freeze the animation on its last frame (a Menu is open over it).
    var frozen: Bool = false
    /// Phase 4 AutoMix seep: the incoming cover whose blurred
    /// colour eases in over the backdrop during the 8–10 s
    /// approach, and how far that seep has progressed (0...1).
    var incomingArtworkURL: URL? = nil
    var incomingSeep: Double = 0

    /// Phase 4 night dimming: 00:00–05:00 the flowing light
    /// drops in brightness/saturation and flows slower.
    @State private var isNight = false

    /// Artwork image and extracted colours for the fluid background,
    /// loaded from the artwork URL. The palette transition interpolates
    /// the colours over 0.8s on a song change instead of jumping.
    @State private var fluidArtwork: PlatformImage?
    @State private var paletteTransition = ArtworkPaletteTransition()

    init(
        artworkURL: URL?,
        isPlaying: Bool,
        frozen: Bool = false,
        incomingArtworkURL: URL? = nil,
        incomingSeep: Double = 0
    ) {
        self.artworkURL = artworkURL
        self.isPlaying = isPlaying
        self.frozen = frozen
        self.incomingArtworkURL = incomingArtworkURL
        self.incomingSeep = incomingSeep
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black

                backgroundContent(in: proxy.size)
                    .transition(.opacity)
                incomingSeepLayer(in: proxy.size)
                if isNight {
                    Color.black.opacity(0.16)
                        .allowsHitTesting(false)
                }
            }
            .frame(
                width: proxy.size.width,
                height: proxy.size.height
            )
            .clipped()
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
        .animation(
            accessibilityReduceMotion
                ? nil
                : .easeInOut(duration: 0.55),
            value: settings.playerBackgroundStyle
        )
        .task(id: fluidArtworkTaskID) {
            await loadFluidArtwork()
        }
        .task {
            // Re-check the hour each minute so crossing 00:00 or
            // 05:00 while the player is up eases in/out live.
            while !Task.isCancelled {
                let hour = Calendar.current.component(.hour, from: Date())
                // Only publish on the 00:00/05:00 crossing; setting the
                // same value every minute still invalidated the whole
                // background (and restarted its animations) for nothing.
                if isNight != (hour < 5) {
                    withAnimation(accessibilityReduceMotion ? nil : .easeInOut(duration: 1.2)) {
                        isNight = hour < 5
                    }
                }
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .animation(accessibilityReduceMotion ? nil : .easeInOut(duration: 0.8),
                   value: incomingSeep)
    }

    @ViewBuilder
    private func backgroundContent(
        in size: CGSize
    ) -> some View {
        switch settings.playerBackgroundStyle {
        case .flowingLight:
            NowPlayingFluidBackground(
                artwork: fluidArtwork,
                artworkKey: artworkURL?.absoluteString,
                paletteTransition: paletteTransition,
                playing: isPlaying && !frozen,
                saturation: effectiveSaturation * (isNight ? 0.8 : 1),
                flowSpeedScale: isNight ? 0.55 : 1
            )
            .frame(
                width: size.width,
                height: size.height
            )

        case .blurredArtwork:
            blurredArtworkBackground(in: size)
        }
    }

    @ViewBuilder
    private func blurredArtworkBackground(
        in size: CGSize
    ) -> some View {
        // Downsample to what the blur can actually show: at the
        // default radius 20 a 384px decode is indistinguishable
        // full-screen, while the old code decoded the original
        // cover (often 1200px+) and blurred it at full resolution.
        // Low/zero blur keeps a larger tier so the slider's sharp
        // end stays sharp.
        let blur = settings.playerBackgroundBlur
        let pixels = blur >= 20 ? 384 : (blur >= 8 ? 768 : 1200)
        AsyncImage(url: artworkURL?.absoluteString.resizedImageURL(pixels) ?? artworkURL) { phase in
            if case .success(let image) = phase {
                image
                    .resizable()
                    .scaledToFill()
                    .frame(
                        width: size.width,
                        height: size.height
                    )
                    .clipped()
                    .scaleEffect(1.35)
                    .blur(
                        radius:
                            CGFloat(
                                settings
                                    .playerBackgroundBlur
                            )
                    )
                    .saturation(
                        effectiveSaturation * (isNight ? 0.8 : 1)
                    )
                    .overlay(Color.black.opacity(0.22))
                    // Rasterise blur+saturation once; style/night/seep
                    // opacity changes above it then composite the
                    // cached raster instead of re-blurring full-screen.
                    .drawingGroup()
            }
        }
    }

    /// Blurred incoming cover seeping over the backdrop as the
    /// AutoMix handover approaches; opacity follows the real
    /// countdown progress the caller passes in.
    @ViewBuilder
    private func incomingSeepLayer(in size: CGSize) -> some View {
        if let incomingArtworkURL, incomingSeep > 0.01 {
            AsyncImage(url: incomingArtworkURL.absoluteString
                .resizedImageURL(384)) { phase in
                if case .success(let image) = phase {
                    image
                        .resizable()
                        .scaledToFill()
                        .frame(width: size.width, height: size.height)
                        .clipped()
                        .scaleEffect(1.35)
                        .blur(radius: 48)
                        .saturation(isNight ? 0.8 : 1)
                        // Cache the radius-48 blur as one raster; the
                        // seep then animates opacity only (compositor)
                        // instead of re-blurring on every progress tick.
                        .drawingGroup()
                }
            }
            .opacity(min(incomingSeep, 1) * 0.55)
            .allowsHitTesting(false)
        }
    }

    /// Slider value (0...2.0) remapped so the direction reads
    /// clearly: the raw value is too narrow on dark artwork — the
    /// low end still looks coloured and the high end barely more
    /// vivid, which reads as the slider working backwards. Squaring
    /// keeps 100% at 1.0, pulls the low end to grey (0) and pushes
    /// the high end to clearly vivid (4.0). Bigger slider =
    /// more colour, smaller = greyer.
    private var effectiveSaturation: Double {
        let value = settings.playerBackgroundSaturation
        return value * value
    }

    private var fluidArtworkTaskID: FluidArtworkTaskID {
        FluidArtworkTaskID(
            artworkURL: artworkURL,
            usesFlowingLight:
                settings.playerBackgroundStyle
                    == .flowingLight
        )
    }

    private func loadFluidArtwork() async {
        guard settings.playerBackgroundStyle
            == .flowingLight else {
            return
        }
        guard let artworkURL else {
            fluidArtwork = nil
            paletteTransition.transition(to: .fallback, at: CACurrentMediaTime(), allowsAnimation: !accessibilityReduceMotion)
            return
        }
        // Bound the decode: the fluid shader caps at 960px and the palette
        // samples 10x10, so the original-size cover was decoded in full
        // on page open for nothing. 768 matches the artwork decode and
        // usually hits the same cache entry.
        let boundedURL = artworkURL.absoluteString.resizedImageURL(768) ?? artworkURL
        guard let image = await ImageCache.shared.image(for: boundedURL),
              !Task.isCancelled
        else {
            fluidArtwork = nil
            paletteTransition.transition(to: .fallback, at: CACurrentMediaTime(), allowsAnimation: !accessibilityReduceMotion)
            return
        }
        fluidArtwork = image
        paletteTransition.transition(
            to: ArtworkPalette.extract(
                from: image,
                cacheKey: artworkURL.absoluteString
            ),
            at: CACurrentMediaTime(),
            allowsAnimation: !accessibilityReduceMotion
        )
    }
}

private struct FluidArtworkTaskID: Equatable {
    let artworkURL: URL?
    let usesFlowingLight: Bool
}
