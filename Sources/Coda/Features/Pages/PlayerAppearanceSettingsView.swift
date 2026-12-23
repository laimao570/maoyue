// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
// MeloX's version reads `AppSettings` from the environment; this one
// reads Heartbeat's `SettingsManager`. The flowing-light style is Coda's
// fluid background, which follows the music's onsets.

import SwiftUI

struct PlayerAppearanceSettingsView: View {
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var aiState = AIGenerationState.shared
    @State private var aiKeyText = ""
    @State private var aiKeySaved = false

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

                Toggle(
                    String(localized: "封面外围彩虹进度环"),
                    isOn: $settings.rainbowMarqueeEnabled
                )

                Toggle(
                    String(localized: "灵动岛彩虹进度环"),
                    isOn: $settings.liveActivityRainbowEnabled
                )
            } header: {
                Text("背景与封面", comment: "Player appearance background section")
            } footer: {
                Text(backgroundFooter + String(localized: " 优先级：真动态封面 > AI 预生成库 > AI 现生成 > MV 高光循环 > 封面元素扭曲（端侧局部扭曲，保留兜底）> 空间场景（清晰封面+边缘模糊）> 静态封面。真动态封面按歌名、歌手与专辑名匹配 Apple Music，在播放页与锁屏（iOS 26）全屏播放。封面与灵动岛的彩虹环是播放进度环：已播放部分是彩虹弧、流光沿弧跑、端点头部光点，暂停停住、切歌重置。灵动岛外圈边缘由系统控制，进度环只能画在岛内展开/收起区域；系统不支持连续动画，靠定时更新接力，可能被节流，展开区的进度条由系统自己推进。"))
            }

            aiCoverSection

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

    /// AI dynamic covers: prebuilt library (free) + generation with the
    /// user's own provider key (paid, off by default).
    private var aiCoverSection: some View {
        Section {
            Toggle(
                String(localized: "AI 预生成动态库"),
                isOn: $settings.aiLibraryCoverEnabled
            )
            Toggle(
                String(localized: "AI 现生成（用自己的 Key）"),
                isOn: $settings.aiGenerateEnabled
            )
            if settings.aiGenerateEnabled {
                Picker(
                    String(localized: "服务商"),
                    selection: $settings.aiProvider
                ) {
                    ForEach(AIProvider.allCases) { provider in
                        Text(provider.title).tag(provider.rawValue)
                    }
                }
                SecureField(
                    String(localized: "粘贴 API Key（只存本机钥匙串）"),
                    text: $aiKeyText
                )
                Button(aiKeySaved ? "已保存到钥匙串" : "保存 Key") {
                    if let provider = AIProvider(rawValue: settings.aiProvider) {
                        AIKeychain.save(aiKeyText.trimmingCharacters(in: .whitespacesAndNewlines),
                                        for: provider)
                        aiKeyText = ""
                        aiKeySaved = true
                    }
                }
                .disabled(aiKeyText.isEmpty)
                Menu(String(localized: "提示词模板")) {
                    ForEach(AICoverPrompt.templates, id: \.title) { template in
                        Button(template.title) { settings.aiCoverPrompt = template.prompt }
                    }
                }
                TextEditor(text: $settings.aiCoverPrompt)
                    .frame(minHeight: 72)
                    .overlay(alignment: .topLeading) {
                        if settings.aiCoverPrompt.isEmpty {
                            Text(AICoverPrompt.defaultTemplate)
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8)
                                .padding(.leading, 4)
                                .allowsHitTesting(false)
                        }
                    }
                if let status = aiState.statusText {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(status).font(.footnote)
                    }
                }
            }
        } header: {
            Text("AI 动态封面", comment: "AI dynamic cover section")
        } footer: {
            Text(aiCoverFooter)
        }
    }

    private var aiCoverFooter: String {
        var text = String(localized: "优先级：真动态封面 > AI 预生成库 > AI 现生成 > MV 高光循环 > 封面元素扭曲 > 空间场景 > 静态封面。预生成库是提前用 AI 生成好的热门专辑动态封面，免费下载、按歌手与专辑匹配。现生成用你自己的服务商 Key，每张专辑只生成一次并缓存，生成要等几十秒到几分钟，生成中先显示 MV 或扭曲效果，好了自动换上。Key 只存在本机钥匙串，不上传、不进日志，请自己保管，费用从你的服务商账户扣除。")
        if settings.aiGenerateEnabled,
           let provider = AIProvider(rawValue: settings.aiProvider) {
            text += " " + provider.priceNote + "。"
        }
        return text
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
