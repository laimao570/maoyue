// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
// MeloX's view reads its API, player, library and settings from the
// environment; this version uses Heartbeat's SettingsManager (for the
// recognition preferences) and PlayerService directly. Three more changes:
// - ContentUnavailableView and .symbolEffect are iOS 17+; this version
//   uses plain VStacks and a simple scale/opacity pulse for the iOS 16
//   target (same approach as the skyline lyrics empty state).
// - MeloX's duration picker lives in its settings page; here both the
//   source and duration pickers are on the ready view, so the feature is
//   self-contained and needs no settings-page section.
// - The swipe-to-favorite action is dropped (no equivalent one-liner in
//   Heartbeat's per-song menu); the row's job is to play the match.
// - Each result row shows which platform the track will play from, and
//   tapping a result whose platform isn't the current tab shows a toast
//   instead of the player's generic cross-platform message.

#if os(iOS)
import SwiftUI
import UIKit

struct SongRecognitionView: View {
    @StateObject private var recognition = SongRecognitionStore()
    @ObservedObject private var prefs = SettingsManager.shared.songRecognition
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion)
    private var accessibilityReduceMotion
    @State private var pulse = false

    var body: some View {
        Group {
            switch recognition.phase {
            case .ready:
                readyView
            case .requestingPermission:
                progressView(
                    title: recognition.audioSource.preparationTitle,
                    description: recognition.audioSource.permissionMessage
                )
            case .listening:
                if recognition.isContinuous {
                    continuousListeningView
                } else {
                    listeningView
                }
            case .matching:
                progressView(
                    title: String(localized: "正在匹配…"),
                    description: String(localized: "正在和网易云曲库比对")
                )
            case .results:
                resultsView
            case .noMatch:
                noMatchView
            case .failed(let failure):
                failureView(failure)
            }
        }
        .navigationTitle(String(localized: "听歌识曲"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsRestartButton {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        startRecognition()
                    } label: {
                        Label(String(localized: "重新识别"), systemImage: "arrow.clockwise")
                    }
                }
            }
        }
        .onDisappear {
            recognition.cancel()
        }
    }

    private var readyView: some View {
        VStack(spacing: 16) {
            Spacer()

            Image(systemName: "waveform")
                .font(.system(size: 56, weight: .medium))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)

            VStack(spacing: 8) {
                Text(String(localized: "听歌识曲"))
                    .font(.title2.bold())
                Text(readyDescription)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Picker(String(localized: "识别音源"), selection: $prefs.audioSource) {
                ForEach(SongRecognitionAudioSource.availableCases) { source in
                    Text(source.title).tag(source)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 360)

            Picker(String(localized: "识别时长"), selection: $prefs.duration) {
                ForEach(SongRecognitionDuration.allCases) { duration in
                    Text(duration.isContinuous ? duration.title : "\(duration.title) · \(duration.detail)").tag(duration)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 360)

            Button {
                startRecognition()
            } label: {
                Label(String(localized: "开始识别"), systemImage: prefs.audioSource.systemImage)
            }
            .compatGlassButtonStyle(prominent: true)

            Text(String(localized: "目前只能识别网易云曲库"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)

            Spacer()
        }
        .padding()
    }

    private var listeningView: some View {
        VStack(spacing: 22) {
            Spacer()

            listeningSymbol

            VStack(spacing: 8) {
                Text(String(localized: "正在聆听…"))
                    .font(.title2.bold())
                Text(
                    recognition.audioSource == .microphone ? String(
                        localized: "正在收听周围的声音，\(prefs.duration.title)就能识别"
                    ) : recognition.audioSource.detail
                )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Button(String(localized: "取消"), role: .cancel) {
                recognition.cancel()
            }
            .compatGlassButtonStyle()

            Spacer()
        }
        .padding()
    }

    private var continuousListeningView: some View {
        List {
            Section {
                VStack(spacing: 16) {
                    listeningSymbol

                    VStack(spacing: 6) {
                        Text(String(localized: "持续识别中"))
                            .font(.title3.bold())
                        Text(String(localized: "正在持续聆听，识别到的歌曲会依次出现"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    Button(String(localized: "停止识别"), role: .cancel) {
                        recognition.stopContinuousRecognition()
                    }
                    .compatGlassButtonStyle()
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .listRowSeparator(.hidden)
            }

            if !recognition.results.isEmpty {
                Section(String(localized: "识别结果")) {
                    ForEach(recognition.results) { result in
                        recognitionResultRow(result)
                    }
                }
            }
        }
        .listStyle(.plain)
    }

    private var resultsView: some View {
        List {
            Section(String(localized: "识别结果")) {
                ForEach(recognition.results) { result in
                    recognitionResultRow(result)
                }
            }
        }
        .listStyle(.plain)
    }

    private var listeningSymbol: some View {
        // Dynamic glass orb: clear Liquid Glass sphere, accent-tinted,
        // breathing with the listening pulse (still under Reduce Motion).
        Image(systemName: "waveform")
            .font(.system(size: 44, weight: .medium))
            .foregroundStyle(.tint)
            .frame(width: 112, height: 112)
            .liquidGlass(.clear, tint: Theme.accent.opacity(0.18), in: Circle())
            .scaleEffect(pulse ? 1.08 : 1.0)
            .opacity(pulse ? 0.8 : 1.0)
            .onAppear {
                guard !accessibilityReduceMotion else { return }
                withAnimation(
                    .easeInOut(duration: 0.9).repeatForever(autoreverses: true)
                ) {
                    pulse = true
                }
            }
            .accessibilityHidden(true)
    }

    private func recognitionResultRow(
        _ result: SongRecognitionResult
    ) -> some View {
        Button {
            play(result)
        } label: {
            HStack(spacing: 12) {
                CachedAsyncImage(
                    url: result.resolvedTrack.album.picUrl?.resizedImageURL(160),
                    animated: false
                )
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 6))

                VStack(alignment: .leading, spacing: 3) {
                    Text(result.resolvedTrack.name)
                        .font(.body)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Text(result.resolvedTrack.artistNames)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if result.playbackPosition > 0.5 {
                            Text(String(localized: "· 从 \(Formatters.duration(result.playbackPosition)) 开始"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 3) {
                    Text(shortProviderName(result.resolvedProvider))
                        .font(.caption.bold())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.quaternary.opacity(0.5), in: Capsule())
                    Text(Formatters.duration(result.resolvedTrack.duration))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint(String(localized: "从匹配到的位置开始播放"))
    }

    private var noMatchView: some View {
        VStack(spacing: 16) {
            Spacer()

            Image(systemName: "questionmark.circle")
                .font(.system(size: 56, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            VStack(spacing: 8) {
                Text(String(localized: "没有识别到歌曲"))
                    .font(.title2.bold())
                Text(String(localized: "这首歌可能不在网易云曲库里，或声音太小、太嘈杂，再试一次"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Button {
                startRecognition()
            } label: {
                Label(String(localized: "再试一次"), systemImage: "arrow.clockwise")
            }
            .compatGlassButtonStyle(prominent: true)

            Spacer()
        }
        .padding()
    }

    private func failureView(
        _ failure: SongRecognitionFailure
    ) -> some View {
        VStack(spacing: 16) {
            Spacer()

            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 56, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            VStack(spacing: 8) {
                Text(String(localized: "识别失败"))
                    .font(.title2.bold())
                Text(failure.message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            if failure.opensSystemSettings,
               let settingsURL = URL(
                   string: UIApplication.openSettingsURLString
               ) {
                Button {
                    openURL(settingsURL)
                } label: {
                    Label(String(localized: "打开系统设置"), systemImage: "gear")
                }
                .compatGlassButtonStyle(prominent: true)

                Button {
                    startRecognition()
                } label: {
                    Label(String(localized: "重试"), systemImage: "arrow.clockwise")
                }
                .compatGlassButtonStyle()
            } else {
                Button {
                    startRecognition()
                } label: {
                    Label(String(localized: "重试"), systemImage: "arrow.clockwise")
                }
                .compatGlassButtonStyle(prominent: true)
            }

            Spacer()
        }
        .padding()
    }

    private func progressView(
        title: String,
        description: String
    ) -> some View {
        VStack(spacing: 16) {
            ProgressView()
                .controlSize(.large)
            Text(title)
                .font(.headline)
            Text(description)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Button(String(localized: "取消"), role: .cancel) {
                recognition.cancel()
            }
            .compatGlassButtonStyle()
            .padding(.top, 4)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var showsRestartButton: Bool {
        switch recognition.phase {
        case .results, .noMatch, .failed:
            true
        case .ready,
             .requestingPermission,
             .listening,
             .matching:
            false
        }
    }

    private var readyDescription: String {
        let duration = prefs.duration
        if prefs.audioSource != .microphone {
            let timing = duration.isContinuous
                ? String(localized: "持续识别")
                : String(localized: "识别时长 \(duration.title)")
            return prefs.audioSource.detail + "\n" + timing
        }
        if duration.isContinuous {
            return String(localized: "持续聆听周围的音乐，识别到的歌曲会依次出现")
        }
        return String(localized: "请将手机靠近声源，\(duration.title)就能识别出来")
    }

    private func shortProviderName(_ provider: MusicProvider) -> String {
        switch provider {
        case .netease: return String(localized: "网易云")
        case .qq: return String(localized: "QQ")
        case .kugou: return String(localized: "酷狗")
        case .qishui: return String(localized: "汽水")
        case .bodian: return String(localized: "波点")
        case .kuwo: return String(localized: "酷我")
        case .migu: return String(localized: "咪咕")
        case .bilibili: return String(localized: "哔哩")
        case .apple: return "Apple"
        }
    }

    private func play(_ result: SongRecognitionResult) {
        let provider = MusicProviderContext.shared.current
        guard result.resolvedProvider == provider else {
            ToastCenter.shared.show(
                String(localized: "这首歌\(provider.name)没有，只有\(result.resolvedProvider.name)版，切到\(result.resolvedProvider.name)就能播")
            )
            return
        }
        // Same-provider queue, so the player's homogeneity guard holds.
        let queue = recognition.results
            .filter { $0.resolvedProvider == result.resolvedProvider }
            .map(\.resolvedTrack)
        PlayerService.shared.play(
            tracks: queue.isEmpty ? [result.resolvedTrack] : queue,
            source: .none,
            startAt: result.resolvedTrack,
            startPosition: result.playbackPosition
        )
    }

    private func startRecognition() {
        if prefs.audioSource == .microphone, PlayerService.shared.isPlaying {
            PlayerService.shared.pause()
        }
        if prefs.audioSource == .appAudio,
           !PlayerService.shared.isPlaying,
           PlayerService.shared.currentTrack != nil {
            // App-audio capture only hears this app's own output: if the
            // song is paused there is nothing to capture and recognition
            // would just time out, so resume playback first.
            PlayerService.shared.togglePlayPause()
        }
        recognition.start(duration: prefs.duration, source: prefs.audioSource)
    }
}
#endif
