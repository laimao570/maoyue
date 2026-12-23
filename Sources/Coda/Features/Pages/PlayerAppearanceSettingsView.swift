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
                    String(localized: "官方动态封面"),
                    isOn: $settings.motionCoverEnabled
                )

                Toggle(
                    String(localized: "官方 MV 完整播放"),
                    isOn: $settings.mvCoverEnabled
                )

                Toggle(
                    String(localized: "动态歌词封面"),
                    isOn: $settings.lyricCoverEnabled
                )

                Toggle(
                    String(localized: "封面外围彩虹进度环"),
                    isOn: $settings.rainbowMarqueeEnabled
                )

                Toggle(
                    String(localized: "灵动岛彩虹进度环"),
                    isOn: $settings.liveActivityRainbowEnabled
                )

                #if os(iOS)
                Toggle(
                    String(localized: "锁屏只显示黑卡"),
                    isOn: $settings.lockScreenBlackCardOnlyEnabled
                )

                Toggle(
                    String(localized: "封面唱片旋转"),
                    isOn: $settings.coverDiscSpinEnabled
                )
                #endif
            } header: {
                Text("背景与封面", comment: "Player appearance background section")
            } footer: {
                Text(backgroundFooter + String(localized: " 优先级：第一官方动态封面（Apple Music → 网易云 Live Cover → QQ音乐，严格匹配防串图）；第二官方 MV 完整播放（播放页静音完整播放、点按全屏可开声，锁屏只能用 MV 高光段）；第三动态歌词封面（封面虚化背景加当前歌词大字逐字亮起，锁屏渲染歌词动态视频）。就这三层，没有其他动态封面层。封面与灵动岛的彩虹环是播放进度环：已播放部分是彩虹弧、流光沿弧跑、端点头部光点，暂停停住、切歌重置。灵动岛外圈边缘由系统控制，进度环只能画在岛内展开/收起区域；系统不支持连续动画，靠定时更新接力，可能被节流，展开区的进度条由系统自己推进。「锁屏只显示黑卡」开启后锁屏只剩黑色卡片（带上一首/播放暂停/下一首按钮与当前歌词），但系统播放卡片随之消失：锁屏全屏动态封面、系统播放控制与拖动进度都没有了，耳机与车载的远程控制也可能不再响应；黑卡按钮点按会有延迟，歌词整句更新、可能晚一两秒。关闭即恢复系统卡片与全屏动态。「封面唱片旋转」让黑卡与灵动岛的圆形封面像唱片一样转（约 12 秒一圈，播放转、暂停停），外圈彩虹进度环不变；锁屏与岛上靠定时更新接力，旋转是步进的、不是逐帧流畅，系统节流时可能跳步。"))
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
