// SPDX-License-Identifier: AGPL-3.0-or-later
// 播放器皮肤设置。调颜色（主题色）设置已按要求去掉（2026-12-30），
// 播放页固定冷调配色，软件主色固定 Meowlody 蓝。

import SwiftUI

struct ThemeSettingsSection: View {
    @AppStorage(PlayerAppearanceKeys.playerSkin)
    private var skinRaw = PlayerSkin.classic.rawValue

    private var accent: Color { PlayerColorTheme.classicBlue.settingsAccent }

    var body: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                ForEach(PlayerSkin.allCases) { skin in
                    Button {
                        skinRaw = skin.rawValue
                    } label: {
                        VStack(spacing: 6) {
                            skinPreview(skin)
                                .frame(width: 64, height: 64)
                            Text(skin.title)
                                .font(.caption.weight(skinRaw == skin.rawValue ? .bold : .regular))
                                .foregroundStyle(skinRaw == skin.rawValue ? accent : .secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(skinRaw == skin.rawValue ? accent.opacity(0.12) : Color.primary.opacity(0.04))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(skinRaw == skin.rawValue ? accent : Color.primary.opacity(0.10),
                                        lineWidth: skinRaw == skin.rawValue ? 2 : 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(skin.title)
                    .frame(width: 76)
                }
            }
            }

            Picker("播放器皮肤", selection: $skinRaw) {
                ForEach(PlayerSkin.allCases) { skin in
                    VStack(alignment: .leading) {
                        Text(skin.title)
                        Text(skin.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .tag(skin.rawValue)
                }
            }
        } header: {
            Text("播放器皮肤")
        } footer: {
            Text("皮肤只换封面的装裱方式，官方动态封面照常工作。")
        }
    }

    @ViewBuilder
    private func skinPreview(_ skin: PlayerSkin) -> some View {
        let sample = RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(PlayerColorTheme.classicBlue.gradient)
            .overlay(Image(systemName: "music.note").foregroundStyle(.white))
            .frame(width: 56, height: 56)
        sample.playerSkin(skin, isPlaying: false, accent: accent, size: 56)
    }
}
