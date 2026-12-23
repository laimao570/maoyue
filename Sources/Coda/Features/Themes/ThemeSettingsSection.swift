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
                                            .foregroundStyle(.white)
                                    }
                                }
                                .overlay {
                                    Circle().strokeBorder(
                                        item == theme ? item.accent : Color.primary.opacity(0.12),
                                        lineWidth: item == theme ? 2.5 : 1)
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(item.title)
                    }
                }
                Text("当前：\(theme.title)。主题色会染播放页的进度与控件，并给封面背景罩一层淡淡的主题光。")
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
            Text("皮肤只换封面的装裱方式，官方动态封面、官方 MV 与动态歌词封面照常工作。桌面图标图案不变，只换底色；猫乐蓝是默认图标。")
        }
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
