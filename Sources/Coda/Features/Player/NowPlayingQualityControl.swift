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
    @State private var showsPanel = false

    private var currentQuality: AudioQuality? {
        player.servedQuality.flatMap(AudioQuality.init(rawValue:))
    }

    private var title: String {
        // KuGou can resolve a playable stream without reporting its encoding.
        // Keep the badge available without presenting the preference as fact.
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
        Button {
            showsPanel.toggle()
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
            .foregroundStyle(Color(red: 0.957, green: 0.984, blue: 1.0)) // #F4FBFF
            .padding(.horizontal, 7)
            .frame(height: 21)
            // Translucent glass capsule: native Liquid Glass on
            // OS 26+, LegacyGlassBackground fallback below that.
            .compatGlass(interactive: true, in: Capsule())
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
        .qualityFloatingPanel(isPresented: showsPanel, rows: panelRows,
                              statusText: panelStatus,
                              retryTitle: failed && !playsExternalSource ? "重新获取音质列表" : nil,
                              retryAction: failed && !playsExternalSource
                                  ? { Task { await loadQualities() } } : nil,
                              ledgerLines: player.qualityLedgerLines)
        .onChange(of: player.currentTrack?.playbackIdentityKey) { _ in showsPanel = false }
    }

    /// 总是最高 first, then tiers high-to-low — same order the
    /// portrait panel shows.
    private var panelRows: [QualityPanelRow] {
        var rows = [QualityPanelRow(
            id: "always-highest", title: String(localized: "总是最高"),
            isSelected: settings.alwaysHighestAudioQuality) {
                showsPanel = false
                let newValue = !settings.alwaysHighestAudioQuality
                Task { await player.switchAudioQuality(to: newValue ? nil : settings.audioQuality, alwaysHighest: newValue) }
            }]
        if player.canRelayToFullVersion {
            rows.append(QualityPanelRow(
                id: "relay-full-version",
                title: String(localized: "喵的接力：同进度找完整版"),
                isSelected: false) {
                    showsPanel = false
                    player.relayToFullVersion()
                })
        }
        rows += options.reversed().map { option in
            QualityPanelRow(
                id: option.quality.rawValue, title: option.title,
                isSelected: currentQuality == option.quality) {
                    showsPanel = false
                    guard currentQuality != option.quality else { return }
                    Task { await player.switchAudioQuality(to: option.quality, alwaysHighest: false) }
                }
        }
        return rows
    }

    private var panelStatus: String? {
        if loading { return String(localized: "正在获取音质…") }
        if !failed, options.isEmpty { return String(localized: "当前音源暂无可切换音质") }
        return nil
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
