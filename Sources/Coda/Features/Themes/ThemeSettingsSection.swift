// SPDX-License-Identifier: AGPL-3.0-or-later
// 皮肤与主题设置：播放器皮肤、主题色、跟随主题的桌面图标。

import SwiftUI
#if os(iOS)
import UIKit
#endif

struct ThemeSettingsSection: View {
    @AppStorage(PlayerAppearanceKeys.colorTheme)
    private var themeRaw = PlayerColorTheme.classicBlue.rawValue
    @AppStorage(PlayerAppearanceKeys.playerSkin)
    private var skinRaw = PlayerSkin.classic.rawValue
    @State private var iconError: String?

    private var theme: PlayerColorTheme {
        PlayerColorTheme(rawValue: themeRaw) ?? .classicBlue
    }

    var body: some View {
        Section {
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
                                .foregroundStyle(skinRaw == skin.rawValue ? theme.settingsAccent : .secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(skinRaw == skin.rawValue ? theme.settingsAccent.opacity(0.12) : Color.primary.opacity(0.04))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(skinRaw == skin.rawValue ? theme.settingsAccent : Color.primary.opacity(0.10),
                                        lineWidth: skinRaw == skin.rawValue ? 2 : 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(skin.title)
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

            VStack(alignment: .leading, spacing: 10) {
                Text("主题色")
                HStack(spacing: 12) {
                    ForEach(PlayerColorTheme.allCases) { item in
                        Button {
                            themeRaw = item.rawValue
                        } label: {
                            Circle()
                                .fill(item.gradient)
                                .frame(width: 34, height: 34)
                                .overlay {
                                    if item == theme {
                                        Image(systemName: "checkmark")
                                            .font(.caption.bold())
                                            .foregroundStyle(item == .monochrome ? Color.black : Color.white)
                                    }
                                }
                                .overlay {
                                    Circle().strokeBorder(
                                        item == theme ? item.settingsAccent : Color.primary.opacity(0.12),
                                        lineWidth: item == theme ? 2.5 : 1)
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(item.title)
                    }
                }
                Text("当前：\(theme.title)。主题色是全软件主色：按钮、链接、选中态、设置图标、底栏和播放页一起变，切换立刻可见。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            #if os(iOS)
            Button {
                applyIcon()
            } label: {
                Label("把桌面图标换成\(theme.title)", systemImage: "app.badge")
            }
            if let iconError {
                Text(iconError)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            #endif
        } header: {
            Text("皮肤与主题")
        } footer: {
            Text("皮肤只换封面的装裱方式，官方动态封面照常工作。桌面图标图案不变，只换底色；Meowlody 蓝是默认图标。")
        }
    }

    @ViewBuilder
    private func skinPreview(_ skin: PlayerSkin) -> some View {
        let sample = RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(theme.gradient)
            .overlay(Image(systemName: "music.note").foregroundStyle(.white))
            .frame(width: 56, height: 56)
        sample.playerSkin(skin, isPlaying: false, accent: theme.settingsAccent, size: 56)
    }

    #if os(iOS)
    private func applyIcon() {
        guard UIApplication.shared.supportsAlternateIcons else {
            iconError = "当前安装方式不支持更换桌面图标（重签工具可能移除了备用图标）。"
            return
        }
        UIApplication.shared.setAlternateIconName(theme.alternateIconName) { error in
            Task { @MainActor in
                iconError = error.map { "更换图标失败：\($0.localizedDescription)" }
            }
        }
    }
    #endif
}
