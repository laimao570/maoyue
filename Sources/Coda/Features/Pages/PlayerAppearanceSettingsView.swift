// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
// MeloX's version reads `AppSettings` from the environment; this one
// reads Heartbeat's `SettingsManager`. The flowing-light style is Coda's
// fluid background, which follows the music's onsets.

import SwiftUI

struct PlayerAppearanceSettingsView: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        Form {
            Section {
                Picker(
                    String(localized: "背景样式"),
                    selection: $settings.playerBackgroundStyle
                ) {
                    ForEach(PlayerBackgroundStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }

                valueSlider(
                    title: String(localized: "背景色彩"),
                    value: $settings.playerBackgroundSaturation,
                    range: 0...2.0,
                    step: 0.05,
                    valueText: percentText(settings.playerBackgroundSaturation)
                )

                if settings.playerBackgroundStyle == .blurredArtwork {
                    valueSlider(
                        title: String(localized: "背景模糊"),
                        value: $settings.playerBackgroundBlur,
                        range: 0...140,
                        step: 5,
                        valueText: "\(Int(settings.playerBackgroundBlur))"
                    )
                }

                Toggle(
                    String(localized: "暂停时缩小封面"),
                    isOn: $settings.shrinksPausedArtwork
                )

                Toggle(
                    String(localized: "动态封面"),
                    isOn: $settings.motionCoverEnabled
                )

                Toggle(
                    String(localized: "MV 高光循环"),
                    isOn: $settings.mvCoverEnabled
                )

                Toggle(
                    String(localized: "空间场景封面"),
                    isOn: $settings.spatialCoverEnabled
                )

                Toggle(
                    String(localized: "封面元素动态"),
                    isOn: $settings.elementMotionCoverEnabled
                )
            } header: {
                Text("背景与封面", comment: "Player appearance background section")
            } footer: {
                Text(backgroundFooter + String(localized: " 优先级：真动态封面 > 封面元素动态（火焰摇曳、海浪涌动、云飘、光斑闪、眼睛眨动，其余画面清晰不动）> 空间场景（清晰封面+边缘模糊）> MV 高光循环 > 静态封面。真动态封面按歌名、歌手与专辑名匹配 Apple Music，在播放页与锁屏（iOS 26）全屏播放。"))
            }

            ThemeSettingsSection()

            Section {
                Picker(
                    String(localized: "屏幕常亮"),
                    selection: $settings.playerScreenAwakeMode
                ) {
                    ForEach(PlayerScreenAwakeMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
            } header: {
                Text("屏幕", comment: "Player appearance screen section")
            } footer: {
                Text("决定竖屏播放器何时阻止自动锁屏；横屏天际歌词使用独立设置。")
            }
        }
        .navigationTitle(String(localized: "播放器界面"))
#if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
#endif
    }

    private var backgroundFooter: String {
        switch settings.playerBackgroundStyle {
        case .flowingLight:
            String(localized: "流动光影是封面驱动的流体背景，随音乐节拍起伏；色彩滑杆实时生效。效果遵循系统的“减少动态效果”设置。")
        case .blurredArtwork:
            String(localized: "模糊封面保留原有背景效果。背景选项会实时生效。")
        }
    }

    private func percentText(_ value: Double) -> String {
        String(format: "%.0f%%", value * 100)
    }

    private func valueSlider(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        valueText: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent(title, value: valueText)
            Slider(value: value, in: range, step: step)
                .accessibilityLabel(title)
                .accessibilityValue(valueText)
        }
    }
}
