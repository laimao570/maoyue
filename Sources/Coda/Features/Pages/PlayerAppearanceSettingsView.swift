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
    @State private var ownershipDiagnostic = ""

    var body: some View {
        Form {
            Section {
                // Two tappable preview cards instead of a plain picker:
                // both styles derive from the cover, so names alone
                // read as "no effect" — the cards show the difference
                // (moving light blobs vs the cover itself, blurred)
                // and the player page behind this sheet switches live.
                HStack(spacing: 12) {
                    ForEach(PlayerBackgroundStyle.allCases) { style in
                        backgroundStyleCard(style)
                    }
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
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
            } header: {
                Label("播放器", systemImage: "play.circle")
            } footer: {
                Text(backgroundFooter)
            }

            Section {
                Toggle(String(localized: "第一层 · 官方动态封面"),
                       isOn: $settings.motionCoverEnabled)
                Toggle(String(localized: "播放页 · 官方 MV 完整播放"),
                       isOn: $settings.mvCoverEnabled)
                Toggle(String(localized: "第三层 · 动态歌词封面"),
                       isOn: $settings.lyricCoverEnabled)
                Toggle(String(localized: "合唱左右分列"),
                       isOn: $settings.duetLyricsEnabled)
                LabeledContent {
                    Text(diagnostic.isEmpty ? "暂无记录" : diagnostic)
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                } label: {
                    Label("最近查找结果", systemImage: "magnifyingglass")
                }
                DisclosureGroup("封面说明", isExpanded: $showsCoverNotes) {
                    Text(coverNotes).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Label("动态封面", systemImage: "photo.on.rectangle.angled")
            } footer: {
                Text("锁屏保留官方动态封面；方形低清官方动态（低码率或低分辨率）不用，改完整封面加虚化背景显示，不裁切不放大；没有官方动态时同样这样显示，当前歌词走系统卡歌手行。MV 只在播放页。合唱分列让双人对唱左右分开、合唱居中；判定不了的歌保持普通排版。")
            }

            #if os(iOS)
            Section {
                Toggle(String(localized: "系统卡歌手行显示歌词"),
                       isOn: $settings.lockScreenLyricArtistEnabled)
                LabeledContent {
                    Text(ownershipDiagnostic.isEmpty
                         ? "暂无记录" : ownershipDiagnostic)
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                } label: {
                    Label("灵动岛归属诊断", systemImage: "capsule")
                }
            } header: {
                Label("锁屏系统卡", systemImage: "lock.rectangle")
            } footer: {
                Text("锁屏是系统播放卡片，点按封面展开全屏动态封面。开启后播放时歌手行逐句显示当前歌词，歌名行不变；没歌词或暂停时恢复显示歌手。灵动岛点按去哪个软件由系统按正在播放归属决定；若岛跳到别的软件，看这里的诊断：混音开启时系统不会把岛给Meowlody。")
            }
            #endif

            Section {
                Picker(
                    String(localized: "歌词注音"),
                    selection: $settings.lyricsAnnotation
                ) {
                    ForEach(LyricsAnnotation.allCases) { annotation in
                        Text(annotation.displayName).tag(annotation)
                    }
                }
            } header: {
                Label("歌词注音", systemImage: "textformat")
            } footer: {
                Text("日语歌可在每句上方显示罗马音副行，或在汉字上方标注假名读音；没有注音数据的歌保持原样。")
            }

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
                Button("重置偏移") { PlayerService.shared.resetLyricsTiming() }
            } header: {
                Label("歌词对齐", systemImage: "text.quote")
            } footer: {
                Text("歌词慢了点 +、快了点 -。网易云歌词默认提前 1.0 秒、QQ 音乐提前 0.5 秒显示；调整按歌曲和来源平台缓存，同平台下一首自动沿用，重置回到来源默认。歌词优先同平台版本并按时长校验选版。")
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
            let lock = NowPlayingManager.lastLockDiagnostic
            diagnostic = [apple, official, lock,
                          NowPlayingManager.lockArtworkSnapshot()]
                .filter { !$0.isEmpty && $0 != "暂无记录" }
                .joined(separator: "\n")
            let ownership = NowPlayingManager.lastOwnershipDiagnostic
            let snapshot = NowPlayingManager.ownershipSnapshot()
            ownershipDiagnostic = [ownership, snapshot.isEmpty ? "" : "当前：\(snapshot)"]
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
        }
#if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
#endif
    }

    private var coverNotes: String {
        String(localized: "锁屏优先级：官方动态封面（Apple Music → 网易云 Live Cover → QQ音乐，匹配防串图）；没有官方动态就显示完整封面加虚化背景（不裁切不放大），官方查找期间也先这样显示，当前歌词显示在系统卡歌手行。官方 MV 完整播放只在播放页（静音完整播放、点按全屏可开声），锁屏不挂 MV。锁屏动态封面点按封面展开全屏，方形官方动态会完整画面加虚化背景填充成竖版，不裁切不拉伸；方形低清官方动态（码率低于约 700kbps 或边长低于 600px）直接不用，改显示完整封面。")
    }

    private func backgroundStyleCard(_ style: PlayerBackgroundStyle) -> some View {
        let selected = settings.playerBackgroundStyle == style
        return Button {
            withAnimation(.easeInOut(duration: 0.25)) {
                settings.playerBackgroundStyle = style
            }
        } label: {
            VStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(LinearGradient(colors: [.indigo, .blue, .cyan],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                    if style == .flowingLight {
                        Circle().fill(.white.opacity(0.55)).frame(width: 44, height: 44)
                            .blur(radius: 12).offset(x: -22, y: -10)
                        Circle().fill(.pink.opacity(0.65)).frame(width: 36, height: 36)
                            .blur(radius: 10).offset(x: 24, y: 14)
                        Circle().fill(.yellow.opacity(0.5)).frame(width: 26, height: 26)
                            .blur(radius: 8).offset(x: 6, y: -20)
                    } else {
                        Image(systemName: "music.note")
                            .font(.system(size: 34, weight: .light))
                            .foregroundStyle(.white.opacity(0.85))
                            .blur(radius: 2.5)
                    }
                }
                .frame(height: 76)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                HStack(spacing: 4) {
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color(red: 0x1A / 255, green: 0x6E / 255, blue: 0xE0 / 255))
                    }
                    Text(style.title).font(.subheadline.weight(selected ? .semibold : .regular))
                }
                Text(style == .flowingLight ? "封面颜色流动，随音乐起伏" : "封面放大虚化铺满背景")
                    .font(.caption2).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(8)
            .frame(maxWidth: .infinity)
            .background(selected ? Color(red: 0x1A / 255, green: 0x6E / 255, blue: 0xE0 / 255).opacity(0.12) : Color.secondary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(selected ? Color(red: 0x1A / 255, green: 0x6E / 255, blue: 0xE0 / 255) : .clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("背景样式：\(style.title)")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private var backgroundFooter: String {
        switch settings.playerBackgroundStyle {
        case .flowingLight:
            String(localized: "播放页背景：流动光影是封面颜色化成的光团在背景里流动、随音乐起伏；点上面卡片立刻切换，返回播放页就能看到。色彩滑杆实时生效。")
        case .blurredArtwork:
            String(localized: "播放页背景：模糊封面是把当前封面放大虚化铺满整个播放页背景；点上面卡片立刻切换，返回播放页就能看到。模糊程度可调。")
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
