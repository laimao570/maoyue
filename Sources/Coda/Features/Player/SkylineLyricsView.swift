// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
// MeloX layers its two lyric layers with an iOS 27.1 `ArrangementView`
// and shows errors with `ContentUnavailableView`; this version always
// uses the plain ZStack arrangement and a plain VStack for the empty
// state, so it works on the iOS 16 target. The preferences come from
// Heartbeat's `SettingsManager` instead of MeloX's `AppSettings`, and
// the exit button keeps its 12pt safe-area margin on iOS 17+ with a
// plain 12pt padding below that. Heartbeat lines carry no duration,
// so the ambient transition falls back to 0.82s for the last line.

// `keepsScreenAwake` is iOS-only, and the skyline is only presented
// from the iPhone landscape player.
#if os(iOS)
import SwiftUI

struct SkylineLyricsView: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var accessibilityVoiceOverEnabled
    @ObservedObject private var skyline = SettingsManager.shared.skylineLyrics

    let artworkURL: URL?
    let lyrics: [LyricLine]
    let errorMessage: String?
    let highlightedLyricID: LyricLine.ID?
    let onExit: () -> Void

    @State private var controlsAreVisible = true
    @State private var controlsGeneration = 0
    @State private var accentRGB = ArtworkAccentColorProvider.fallback

    var body: some View {
        ZStack {
            ambientLyrics
            focusedLyrics
        }
        .background {
            skylineBackground
                .ignoresSafeArea(.container)
        }
        .accessibilityAction(named: "返回普通歌词") {
            onExit()
        }
        .keepsScreenAwake(skyline.keepsScreenAwake)
        .onAppear {
            scheduleControlsToHide()
        }
        .task(id: artworkURL) {
            let sampledColor = await ArtworkAccentColorProvider.shared.accentColor(
                for: artworkURL
            )
            guard !Task.isCancelled else { return }
            withAnimation(accessibilityReduceMotion ? nil : .easeInOut(duration: 0.8)) {
                accentRGB = sampledColor
            }
        }
        .onChange(of: accessibilityVoiceOverEnabled) { voiceOverEnabled in
            if voiceOverEnabled {
                controlsGeneration += 1
                controlsAreVisible = true
            } else {
                scheduleControlsToHide()
            }
        }
        .task(id: controlsGeneration) {
            guard controlsAreVisible, !accessibilityVoiceOverEnabled else { return }
            do {
                try await Task.sleep(for: .seconds(3))
            } catch {
                return
            }
            withAnimation(accessibilityReduceMotion ? nil : .easeOut(duration: 0.3)) {
                controlsAreVisible = false
            }
        }
    }

    private var focusedLyrics: some View {
        ZStack {
            GeometryReader { proxy in
                Group {
                    if let activeIndex = activeLyricIndex {
                        currentLyrics(at: activeIndex, in: proxy.size)
                    } else {
                        unavailableContent
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                .contentShape(.rect)
                .clipped()
                .onTapGesture {
                    toggleControls()
                }
            }

            exitControl
        }
    }

    private var ambientLyrics: some View {
        GeometryReader { proxy in
            if let activeIndex = activeLyricIndex {
                SkylineAmbientLyricsView(
                    line: lyrics[activeIndex],
                    size: proxy.size,
                    accentColor: accentColor,
                    baseFontSize: CGFloat(skyline.ambientFontSize),
                    maximumCharacters: skyline.ambientMaximumCharacters,
                    maximumVisibleTexts: skyline.ambientMaximumVisibleTexts,
                    opacityScale: skyline.ambientOpacity,
                    blurScale: CGFloat(skyline.ambientBlur),
                    maximumTilt: skyline.ambientMaximumTilt,
                    driftScale: CGFloat(skyline.ambientDrift),
                    transitionDuration: ambientTransitionDuration(at: activeIndex)
                )
            }
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var skylineBackground: some View {
        ZStack {
            Color.black.opacity(0.88)

            RadialGradient(
                colors: [
                    accentColor.opacity(0.10),
                    .clear,
                ],
                center: UnitPoint(x: 0.5, y: 0.38),
                startRadius: 0,
                endRadius: 420
            )
            .blendMode(.plusLighter)

            LinearGradient(
                colors: [
                    .black.opacity(0.14),
                    .clear,
                    .black.opacity(0.56),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .accessibilityHidden(true)
    }

    private func currentLyrics(
        at activeIndex: Int,
        in size: CGSize
    ) -> some View {
        let currentLyricsSpacing = CGFloat(skyline.currentLyricsSpacing)
        let nextLyricFontSize = CGFloat(skyline.nextLyricFontSize)
        let currentLyricsWidth = CGFloat(skyline.currentLyricsWidth)

        return SkylineCentralLyricsView(
            lyrics: lyrics,
            activeIndex: activeIndex,
            currentLyricFontSize: CGFloat(skyline.currentLyricFontSize),
            nextLyricFontSize: nextLyricFontSize,
            nextLyricOpacity: skyline.nextLyricOpacity,
            spacing: currentLyricsSpacing,
            size: CGSize(width: size.width * currentLyricsWidth, height: size.height),
            accentRGB: accentRGB,
            maximumPlaybackScale: CGFloat(
                skyline.currentLyricMaximumScale
            )
        )
        .shadow(color: accentColor.opacity(0.28), radius: 10)
        .position(x: size.width * 0.5, y: size.height * 0.5)
    }

    private var accentColor: Color {
        Color(
            red: accentRGB.x,
            green: accentRGB.y,
            blue: accentRGB.z
        )
    }

    @ViewBuilder
    private var unavailableContent: some View {
        VStack(spacing: 12) {
            Image(systemName: "quote.bubble")
                .font(.title)
            if let errorMessage {
                Text("暂无歌词")
                    .font(.headline)
                Text(errorMessage)
                    .font(.subheadline)
            } else {
                ProgressView("正在载入歌词")
            }
        }
        .foregroundStyle(.white)
    }

    @ViewBuilder
    private var exitControl: some View {
        if controlsAreVisible {
            VStack {
                HStack {
                    Spacer()

                    Button(action: onExit) {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .font(.title3.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .liquidGlass(.clearInteractive, tint: .black.opacity(0.35), in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("返回普通歌词")
                }

                Spacer()
            }
            .modifier(SkylineExitPadding())
            .transition(.opacity)
        }
    }

    private var activeLyricIndex: Int? {
        if let highlightedLyricID,
           let index = lyrics.firstIndex(where: { $0.id == highlightedLyricID }) {
            return index
        }
        return lyrics.indices.first
    }

    private func ambientTransitionDuration(at activeIndex: Int) -> TimeInterval {
        let followingIndex = activeIndex + 1
        let availableDuration: TimeInterval? = lyrics.indices.contains(followingIndex)
            ? lyrics[followingIndex].time - lyrics[activeIndex].time
            : lyrics[activeIndex].words?.last.map { $0.end - lyrics[activeIndex].time }
        guard let availableDuration,
              availableDuration.isFinite,
              availableDuration > 0 else {
            return 0.82
        }
        return min(max(availableDuration * 0.65, 0.08), 0.82)
    }

    private func toggleControls() {
        withAnimation(accessibilityReduceMotion ? nil : .easeInOut(duration: 0.25)) {
            controlsAreVisible.toggle()
        }
        if controlsAreVisible {
            scheduleControlsToHide()
        } else {
            controlsGeneration += 1
        }
    }

    private func scheduleControlsToHide() {
        controlsGeneration += 1
    }

}

/// 12pt from the safe-area edges: `safeAreaPadding` on iOS 17+,
/// plain padding below that.
private struct SkylineExitPadding: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17, *) {
            content.safeAreaPadding(12)
        } else {
            content.padding(12)
        }
    }
}

#endif
