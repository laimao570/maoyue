import SwiftUI

/// Show the last resolved stream quality until the next stream resolves.
struct NowPlayingQualityControl: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var settings = SettingsManager.shared
    @State private var qualities: [AudioQualityOption] = []
    @State private var externalQualities: [AudioQualityOption] = []
    @State private var loading = false
    @State private var failed = false

    private var currentQuality: AudioQuality? {
        player.servedQuality.flatMap(AudioQuality.init(rawValue:))
    }

    private var title: String {
        // KuGou can resolve a playable stream without reporting its encoding.
        // Keep the menu available without presenting the preference as fact.
        if player.audioQualityBadgeState == nil, player.currentTrack != nil {
            return String(localized: "音质")
        }
        switch player.audioQualityBadgeState {
        case .quality(let level):
            return AudioQuality(rawValue: level).map(qualityTitle) ?? String(localized: "音质")
        case .externalSource:
            return currentQuality.map(qualityTitle) ?? String(localized: "音质")
        case nil:
            return ""
        }
    }

    private func qualityTitle(_ quality: AudioQuality) -> String {
        account.provider == .qishui ? quality.displayName : AudioQualityOption.unifiedTitle(quality: quality)
    }

    /// The track plays from another source, so the platform's tiers do not apply.
    private var playsExternalSource: Bool { player.unblockSource != nil }

    /// The serving source's own tiers once loaded; until then the served tier
    /// alone. The served tier always shows the stream actually playing.
    private var externalOptions: [AudioQualityOption] {
        var options = externalQualities
        if let currentQuality {
            let served = AudioQualityOption(quality: currentQuality, title: player.externalQualityTitle
                ?? AudioQualityOption.unifiedTitle(quality: currentQuality))
            if let index = options.firstIndex(where: { $0.quality == currentQuality }) {
                if player.externalQualityTitle != nil { options[index] = served }
            } else {
                options.append(served)
            }
        }
        return AudioQualityOption.unified(options)
    }

    private var options: [AudioQualityOption] {
        if playsExternalSource { return externalOptions }
        if account.provider == .qishui {
            var options = qualities
            if let currentQuality {
                let servedOption = player.servedQishuiQualityOption.flatMap { $0.quality == currentQuality ? $0 : nil }
                if let index = options.firstIndex(where: { $0.quality == currentQuality }) {
                    if let servedOption, options[index].title == currentQuality.displayName {
                        options[index] = servedOption
                    }
                } else {
                    options.append(servedOption ?? .init(quality: currentQuality, title: currentQuality.displayName))
                }
            }
            return options.sorted { (AudioQuality.allCases.firstIndex(of: $0.quality) ?? 0) < (AudioQuality.allCases.firstIndex(of: $1.quality) ?? 0) }
        }
        return AudioQualityOption.unified(qualities)
    }

    var body: some View {
        Group {
            // Keep the trigger separate from the scrubber gesture.
            if !title.isEmpty { qualityMenu }
        }
        .task(id: "\(player.currentTrack?.id ?? 0):\(account.offlineScope):\(player.currentUnblockSourceID?.rawValue ?? "")") {
            await loadQualities()
        }
    }

    private var qualityMenu: some View {
        Menu {
            qualityOptions
        } label: {
            HStack(spacing: 5) {
                if player.isSwitchingAudioQuality {
                    ProgressView().controlSize(.mini).tint(.white)
                } else {
                    Image(systemName: "waveform")
                        .font(.system(size: 9, weight: .semibold))
                }
                Text(title)
                    .lineLimit(1)
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.70))
            .padding(.horizontal, 7)
            .frame(height: 21)
            .overlay {
                Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 0.75)
            }
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity, minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(title.isEmpty || player.currentTrack == nil || player.isSwitchingAudioQuality)
        .accessibilityLabel("当前音质")
        .accessibilityValue(title)
        .accessibilityHint("选择当前歌曲音质或总是最高")
        .accessibilityIdentifier("nowPlayingAudioQuality")
        .menuOrder(.fixed)
    }

    @ViewBuilder
    private var qualityOptions: some View {
        // Same on-screen order as the portrait menu: "总是最高" first,
        // then tiers high-to-low. The portrait menu renders its rows in
        // reverse of code order (observed on device: it declares tiers
        // low-to-high with "总是最高" last, yet shows "总是最高" first
        // with tiers high-to-low), while this menu renders in code
        // order, so it declares the on-screen order directly.
        // Buttons, not Toggles: a Toggle in a Menu neither dismisses
        // the Menu nor live-updates its checkmark, so a tap showed
        // nothing for 1-3s (until the probe rebuilt the rows) and the
        // repeats were dropped by the switching guard — the same
        // "tap many times" bug as the portrait menu. A Button
        // dismisses the Menu at once, so one tap switches and closes;
        // the checkmark is correct on reopen.
        Button {
            let newValue = !settings.alwaysHighestAudioQuality
            Task { await player.switchAudioQuality(to: newValue ? nil : settings.audioQuality, alwaysHighest: newValue) }
        } label: {
            Label {
                Text("总是最高")
            } icon: {
                // Menu ignores .opacity() on a Label's icon, so an
                // opacity-0 checkmark still shows — only draw it when on.
                if settings.alwaysHighestAudioQuality { Image(systemName: "checkmark") }
            }
        }
        ForEach(options.reversed()) { option in
            let isSelected = currentQuality == option.quality
            Button {
                // Tapping the tier already playing does nothing
                // (the Toggle's guard did the same).
                guard !isSelected else { return }
                Task { await player.switchAudioQuality(to: option.quality, alwaysHighest: false) }
            } label: {
                Label {
                    HStack(spacing: 5) {
                        Image(systemName: "waveform")
                            .font(.system(size: 9, weight: .semibold))
                        Text(option.title)
                    }
                } icon: {
                    // Menu ignores .opacity() on a Label's icon, so an
                    // opacity-0 checkmark still shows — only draw it
                    // when selected.
                    if isSelected { Image(systemName: "checkmark") }
                }
            }
        }
        if loading { Text("正在获取音质…") }
        if failed && !playsExternalSource {
            Button("重新获取音质列表") { Task { await loadQualities() } }
        } else if !loading && options.isEmpty {
            Text("当前音源暂无可切换音质")
        }
    }

    @MainActor
    private func loadQualities() async {
        guard let track = player.currentTrack else { qualities = []; externalQualities = []; return }
        let id = track.id
        if let source = player.currentUnblockSourceID {
            externalQualities = []
            loading = true
            failed = false
            let result = await UnblockResolver.qualityOptions(for: track, source: source)
            guard !Task.isCancelled, player.currentTrack?.id == id,
                  player.currentUnblockSourceID == source else { return }
            externalQualities = result
            loading = false
            return
        }
        let scope = account.offlineScope
        qualities = []
        loading = true
        failed = false
        do {
            let result = try await NeteaseAPI.songAudioQualityOptions(id: id)
            guard !Task.isCancelled, player.currentTrack?.id == id, account.offlineScope == scope else { return }
            qualities = result
            loading = false
        } catch {
            guard !Task.isCancelled, player.currentTrack?.id == id, account.offlineScope == scope else { return }
            loading = false
            failed = true
        }
    }
}
