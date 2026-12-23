// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
// MeloX's version reads `AppSettings` from the environment; this one
// reads Heartbeat's `SettingsManager`. The flowing-light style is Coda's
// fluid background, which follows the music's onsets.

import SwiftUI

struct PlayerAppearanceSettingsView: View {
    @EnvironmentObject private var settings: SettingsManager

    @State private var showsCoverNotes = false
    @State private var diagnostic = ""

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
                Toggle(String(localized: "暂停时缩小封面"),
                       isOn: $settings.shrinksPausedArtwork)
                Toggle(String(localized: "封面外围彩虹进度环"),
                       isOn: $settings.rainbowMarqueeEnabled)
            } header: {
                Label("播放器", systemImage: "play.circle")
            } footer: {
                Text(backgroundFooter)
            }

            Section {
                Toggle(String(localized: "第一层 · 官方动态封面"),
                       isOn: $settings.motionCoverEnabled)
                Toggle(String(localized: "第二层 · 官方 MV 完整播放"),
                       isOn: $settings.mvCoverEnabled)
                Toggle(String(localized: "第三层 · 动态歌词封面"),
                       isOn: $settings.lyricCoverEnabled)
                LabeledContent {
                    Text(diagnostic.isEmpty ? "暂无记录" : diagnostic)
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                } label: {
                    Label("最近查找结果", systemImage: "magnifyingglass")
                }
                DisclosureGroup("三层说明", isExpanded: $showsCoverNotes) {
                    Text(coverNotes).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Label("动态封面三层", systemImage: "photo.on.rectangle.angled")
            } footer: {
                Text("就这三层，没有其他动态封面层。官方迟到会替换已显示的 MV/歌词封面。")
            }

            #if os(iOS)
            Section {
                Toggle(String(localized: "锁屏只显示黑卡"),
                       isOn: $settings.lockScreenBlackCardOnlyEnabled)
                Toggle(String(localized: "封面唱片旋转"),
                       isOn: $settings.coverDiscSpinEnabled)
                Toggle(String(localized: "灵动岛彩虹进度环"),
                       isOn: $settings.liveActivityRainbowEnabled)
            } header: {
                Label("锁屏黑卡与灵动岛", systemImage: "lock.rectangle")
            } footer: {
                Text("默认全屏是系统播放卡片，系统不允许往上面加歌词行；要锁屏歌词就开黑卡：黑卡与灵动岛展开区显示当前歌词句并跟进度更新（整句、可能晚一两秒），紧凑态空间有限只显示封面与波形。黑卡开启后系统卡片消失：锁屏全屏动态、系统控制与拖动进度随之消失；关闭即恢复。唱片约 12 秒一圈，锁屏靠定时更新接力、旋转步进，系统节流时可能跳步。")
            }
            #endif

            Section {
                LabeledContent {
                    HStack(spacing: 12) {
                        Button("-0.5秒") { PlayerService.shared.adjustLyricsTiming(by: -5) }
                        Text(String(format: "%+.1f秒", PlayerService.shared.lyricsTimeOffset))
                            .monospacedDigit()
                        Button("+0.5秒") { PlayerService.shared.adjustLyricsTiming(by: 5) }
                    }
                } label: {
                    Label("当前歌曲歌词偏移", systemImage: "timer")
                }
                Button("重置偏移") { PlayerService.shared.setLyricsTiming(steps: 0) }
            } header: {
                Label("歌词对齐", systemImage: "text.quote")
            } footer: {
                Text("歌词慢了点 +、快了点 -，按当前歌曲保存，下次播放自动应用。歌词优先同平台版本并按时长校验选版。")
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
                Label("屏幕", systemImage: "iphone")
            } footer: {
                Text("决定竖屏播放器何时阻止自动锁屏；横屏天际歌词使用独立设置。")
            }
        }
        .tint(Color(red: 0x1A / 255, green: 0x6E / 255, blue: 0xE0 / 255))
        .navigationTitle(String(localized: "播放器界面"))
        .onAppear {
            let apple = MotionCoverStore.shared.lastDiagnostic
            let official = OfficialDynamicCoverStore.shared.lastDiagnostic
            diagnostic = [apple, official].filter { !$0.isEmpty && $0 != "暂无记录" }
                .joined(separator: "\n")
        }
#if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
#endif
    }

    private var coverNotes: String {
        String(localized: "优先级：第一官方动态封面（Apple Music → 网易云 Live Cover → QQ音乐，匹配防串图）；第二官方 MV 完整播放（播放页静音完整播放、点按全屏可开声，锁屏只能用 MV 高光段）；第三动态歌词封面（长句自动缩放换行完整显示，逐字跟播放进度，锁屏按进度分段渲染，系统节流时更新可能迟到）。彩虹环是一整圈平滑渐变弧、没有节点，呼吸只变亮度与光晕。")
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
