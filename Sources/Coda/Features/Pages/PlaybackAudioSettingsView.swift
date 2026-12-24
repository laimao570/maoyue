import SwiftUI

#if os(iOS)
/// "播放与音频" settings page, following MeloX's `PlaybackSettingsView`.
///
/// Two sections only: 播放 (Wi-Fi / cellular quality, volume control) and
/// 音频处理 (equalizer, auto mix). MeloX's third section, 播放行为 (start in
/// heart mode / remember the player page / previous restarts the song), is
/// deliberately not copied.
struct PlaybackAudioSettingsView: View {
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var equalizer = SettingsManager.shared.equalizer
    @ObservedObject private var autoMix = SettingsManager.shared.autoMix

    var body: some View {
        Form {
            Section {
                Picker("无线网络播放音质", selection: qualityBinding(forCellular: false)) {
                    ForEach(AudioQuality.allCases) { quality in
                        Label {
                            Text(quality.displayName)
                        } icon: {
                            Image(systemName: "waveform")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .tag(quality)
                    }
                }

                Picker("蜂窝网络播放音质", selection: qualityBinding(forCellular: true)) {
                    ForEach(AudioQuality.allCases) { quality in
                        Label {
                            Text(quality.displayName)
                        } icon: {
                            Image(systemName: "waveform")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .tag(quality)
                    }
                }

                Picker("音量控制", selection: $settings.volumeControlMode) {
                    ForEach(PlaybackVolumeControlMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
            } header: {
                Text("播放")
            } footer: {
                Text("音质受歌曲版权和账号权限限制；Hi-Res、环绕声与超清母带仅在曲目支持时可用，不支持时会自动降级。\(settings.volumeControlMode.description)")
            }

            Section {
                NavigationLink {
                    EqualizerSettingsView()
                } label: {
                    LabeledContent("均衡器", value: equalizer.summary)
                }

                NavigationLink {
                    AutoMixSettingsView()
                } label: {
                    LabeledContent("自动混音", value: autoMix.summary)
                }

                Toggle("响度均衡", isOn: $settings.loudnessNormalizationEnabled)
                Toggle("跳过头尾静音", isOn: $settings.skipSilenceEnabled)
            } header: {
                Text("音频处理")
            } footer: {
                Text("均衡器和自动混音会同时作用于网络播放和已下载歌曲。交叉淡化在「自动混音」里设置（固定交叉淡化或智能混音）。响度均衡与跳过头尾静音按已缓存音频的实测数据调整，没有缓存的歌不做调整、不估算。")
            }
        }
        .navigationTitle("播放与音频")
        .tint(Theme.accent)
        .navigationBarTitleDisplayMode(.inline)
    }

    /// The stored tier always changes; the current song only reloads when
    /// the changed tier is the one in use right now (MeloX's behaviour).
    private func qualityBinding(forCellular isCellular: Bool) -> Binding<AudioQuality> {
        Binding(
            get: { isCellular ? settings.cellularQuality : settings.audioQuality },
            set: { PlayerService.shared.setPlaybackQuality($0, forCellular: isCellular) }
        )
    }
}
#endif
