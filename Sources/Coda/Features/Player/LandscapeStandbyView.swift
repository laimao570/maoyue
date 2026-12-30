// SPDX-License-Identifier: AGPL-3.0-or-later
// Landscape standby (phase 4), designed in-house.

#if os(iOS)
import SwiftUI

/// Landscape standby face: small cover, big clock and the
/// current lyric line, shown after the landscape player sits
/// untouched while playing. Any tap exits. The screen stays
/// awake through the existing `keepsScreenAwake` request
/// (ScreenAwakeCoordinator), so standby never fights the
/// system idle timer on its own.
struct LandscapeStandbyView: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let artwork: PlatformImage?
    let onExit: () -> Void

    private var currentLyric: String? {
        guard let lyrics = player.lyrics, !lyrics.isEmpty,
              let index = lyricsCursor.activeIndex,
              lyrics.lines.indices.contains(index) else { return nil }
        let text = lyrics.lines[index].text
        return text.isEmpty ? nil : text
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.72)
                .ignoresSafeArea()
            HStack(spacing: 36) {
                cover
                VStack(alignment: .leading, spacing: 10) {
                    clock
                    Text(player.currentTrack?.name ?? "")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                    if let currentLyric {
                        Text(currentLyric)
                            .font(.title2.weight(.medium))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .contentTransition(.opacity)
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.35),
                                       value: currentLyric)
                    } else {
                        Text(player.currentTrack?.artistNames ?? "")
                            .font(.title3)
                            .foregroundStyle(.white.opacity(0.62))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 48)
        }
        .contentShape(Rectangle())
        .onTapGesture { onExit() }
        .keepsScreenAwake(true)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("待机模式，点按退出")
        .accessibilityAddTraits(.isButton)
    }

    @ViewBuilder
    private var cover: some View {
        if let artwork {
            Image(platformImage: artwork)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 150, height: 150)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.cover,
                                            style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.cover,
                                          style: .continuous)
                    .strokeBorder(.white.opacity(0.22), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.45), radius: 24, y: 12)
        } else {
            RoundedRectangle(cornerRadius: Theme.Radius.cover, style: .continuous)
                .fill(.white.opacity(0.08))
                .frame(width: 150, height: 150)
                .overlay(Image(systemName: "music.note")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(.white.opacity(0.35)))
        }
    }

    private var clock: some View {
        TimelineView(.periodic(from: .now, by: 20)) { context in
            Text(context.date, format: .dateTime.hour().minute())
                .font(.system(size: 76, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
        }
    }
}
#endif
