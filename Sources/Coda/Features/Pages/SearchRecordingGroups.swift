import SwiftUI

/// Unified search de-duplication (1.5.2 item 7), result layer only:
/// the current platform's song results are grouped by conservative
/// same-recording identity (see RecordingIdentity), one row per
/// recording. Expanding a row lists the versions already in the
/// results and lazily checks the other seven platforms for the same
/// recording — on demand per row, never eight searches per keystroke.
/// Live / instrumental / cover cuts never merge into the studio row;
/// they keep their own row with a variant badge.
struct SearchRecordingList: View {
    let tracks: [Track]
    var onLastGroupAppear: (() -> Void)?

    @State private var expandedIDs: Set<String> = []
    @State private var fetchedVersions: [String: [Track]] = [:]
    @State private var failedProviders: [String: [MusicProvider]] = [:]
    @State private var loadingIDs: Set<String> = []

    private var groupedTracks: [RecordingIdentity.Group] { RecordingIdentity.group(tracks) }

    var body: some View {
        let groups = groupedTracks
        let representatives = groups.map(\.representative)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                groupRow(group, representatives: representatives)
                    .onAppear {
                        if index == groups.count - 1 { onLastGroupAppear?() }
                    }
                if expandedIDs.contains(group.id) {
                    versionRows(group, representatives: representatives)
                }
                if index < groups.count - 1 {
                    Divider().padding(.leading, 72)
                }
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private func groupRow(_ group: RecordingIdentity.Group,
                          representatives: [Track]) -> some View {
        let track = group.representative
        let expanded = expandedIDs.contains(group.id)
        return HStack(spacing: Theme.Spacing.control) {
            Button {
                PlayerService.shared.play(tracks: representatives, source: .none,
                                          startAt: track)
            } label: {
                HStack(spacing: Theme.Spacing.control) {
                    CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(160),
                                     animated: false) {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.secondary.opacity(0.15))
                            .overlay {
                                Image(systemName: "music.note")
                                    .foregroundStyle(.secondary)
                            }
                    }
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(track.name)
                                .font(Theme.Typography.body.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if let variant = RecordingIdentity.variantLabel(of: track) {
                                badge(variant, color: .orange)
                            }
                            if group.versions.count > 1 {
                                badge("\(group.versions.count) 个版本", color: Theme.accent)
                            }
                        }
                        Text(subtitle(for: track))
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Text(Formatters.duration(track.duration))
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(track.name)，\(track.artistNames)")
            .accessibilityHint("播放")
            Button {
                toggle(group)
            } label: {
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(expanded ? "收起各平台版本" : "展开各平台版本")
        }
        .frame(minHeight: 60)
    }

    @ViewBuilder
    private func versionRows(_ group: RecordingIdentity.Group,
                             representatives: [Track]) -> some View {
        let versions = mergedVersions(group)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(versions, id: \.playbackIdentityKey) { version in
                Button {
                    // Queue stays the search results, with this version
                    // swapped into its recording's slot.
                    var queue = representatives
                    if let index = queue.firstIndex(where: {
                        $0.playbackIdentityKey == group.representative.playbackIdentityKey
                    }) {
                        queue[index] = version
                    } else {
                        queue = [version]
                    }
                    PlayerService.shared.play(tracks: queue, source: .none,
                                              startAt: version)
                } label: {
                    HStack(spacing: Theme.Spacing.control) {
                        badge(RecordingIdentity.provider(of: version)?.name ?? "本地",
                              color: Theme.accent)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(version.album.name.isEmpty ? version.name : version.album.name)
                                .font(Theme.Typography.caption.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(version.artistNames)
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if version.fee != 0 {
                            badge("VIP", color: .orange)
                        }
                        Text(Formatters.duration(version.duration))
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                        Image(systemName: "play.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(RecordingIdentity.provider(of: version)?.name ?? "")版本，\(version.name)")
                .accessibilityHint("播放此版本")
            }
            if loadingIDs.contains(group.id) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在查其他平台的同一录音…")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            } else if let failed = failedProviders[group.id], !failed.isEmpty {
                Text("\(failed.map(\.name).joined(separator: "、")) 暂未查到或查询失败，不代表没有此歌")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            }
        }
        .padding(.leading, 60)
        .padding(.trailing, 4)
    }

    private func mergedVersions(_ group: RecordingIdentity.Group) -> [Track] {
        var seen = Set<String>()
        return (group.versions + (fetchedVersions[group.id] ?? []))
            .filter { seen.insert($0.playbackIdentityKey).inserted }
    }

    private func toggle(_ group: RecordingIdentity.Group) {
        if expandedIDs.contains(group.id) {
            expandedIDs.remove(group.id)
            return
        }
        expandedIDs.insert(group.id)
        guard fetchedVersions[group.id] == nil, !loadingIDs.contains(group.id) else { return }
        loadingIDs.insert(group.id)
        Task {
            let result = await CrossPlatformVersionSearch.versions(
                for: group.representative,
                excluding: Set(group.versions.compactMap { RecordingIdentity.provider(of: $0) }))
            loadingIDs.remove(group.id)
            fetchedVersions[group.id] = result.versions
            failedProviders[group.id] = result.unresolvedProviders
        }
    }

    private func subtitle(for track: Track) -> String {
        var parts = [track.artistNames]
        if !track.album.name.isEmpty { parts.append(track.album.name) }
        if let provider = RecordingIdentity.provider(of: track) {
            parts.append(provider.name)
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
            .lineLimit(1)
    }
}

/// On-demand same-recording lookup across the eight platforms, using
/// each platform's existing search entry only (no interface changes,
/// no global provider switch: NetEase/QQ/Kugou/Qishui go through the
/// isolated UnblockSessionPool clients). A platform that errors or
/// returns no strict match is reported unresolved, never as absent.
@MainActor
enum CrossPlatformVersionSearch {
    struct Result {
        var versions: [Track] = []
        var unresolvedProviders: [MusicProvider] = []
    }

    static func versions(for representative: Track,
                         excluding present: Set<MusicProvider>) async -> Result {
        let keyword = LyricsTitle.searchKeyword(for: representative)
        guard !keyword.isEmpty else { return Result() }
        let targets = MusicProvider.allCases.filter { !present.contains($0) }
        var result = Result()
        await withTaskGroup(of: (MusicProvider, Track?).self) { group in
            for provider in targets {
                group.addTask {
                    (provider, await bestVersion(provider: provider,
                                                 keyword: keyword,
                                                 representative: representative))
                }
            }
            for await (provider, version) in group {
                if let version {
                    result.versions.append(version)
                } else {
                    result.unresolvedProviders.append(provider)
                }
            }
        }
        let order = MusicProvider.allCases
        result.versions.sort {
            (order.firstIndex(of: RecordingIdentity.provider(of: $0) ?? .netease) ?? 99)
                < (order.firstIndex(of: RecordingIdentity.provider(of: $1) ?? .netease) ?? 99)
        }
        result.unresolvedProviders.sort {
            (order.firstIndex(of: $0) ?? 99) < (order.firstIndex(of: $1) ?? 99)
        }
        return result
    }

    private static func bestVersion(provider: MusicProvider, keyword: String,
                                    representative: Track) async -> Track? {
        let candidates: [Track]
        do {
            switch provider {
            case .netease:
                let client = UnblockSessionPool.shared.neteaseClient()
                let data = try await client.eapi("/cloudsearch/pc", [
                    "s": keyword, "type": NeteaseAPI.SearchType.songs.rawValue,
                    "limit": 10, "offset": 0, "total": true,
                ])
                candidates = try client.decoded(NeteaseAPI.SearchResponse.self, from: data)
                    .result?.songs ?? []
            case .qq:
                candidates = try await PlatformMusicAPI.shared.tracks(
                    UnblockSessionPool.shared.qqAPI().searchSongs(keyword: keyword, limit: 10))
            case .kugou:
                candidates = try await PlatformMusicAPI.shared.tracks(
                    UnblockSessionPool.shared.kugouAPI().searchSongs(keyword: keyword, limit: 10))
            case .qishui:
                guard let api = UnblockSessionPool.shared.qishuiAPI() else { return nil }
                candidates = try await PlatformMusicAPI.shared.tracks(
                    api.search(keyword: keyword, type: .songs, limit: 10, offset: 0).songs)
            case .bodian:
                candidates = try await PlatformMusicAPI.shared.tracks(
                    BodianMusicAPI.shared.searchSongs(keyword: keyword, limit: 10, offset: 0).songs)
            case .kuwo:
                candidates = try await PlatformMusicAPI.shared.tracks(
                    KuwoMusicAPI.shared.searchSongs(keyword: keyword, limit: 10))
            case .bilibili:
                candidates = try await PlatformMusicAPI.shared.tracks(
                    BilibiliMusicAPI.shared.searchSongs(keyword: keyword, limit: 10))
            case .apple:
                candidates = try await PlatformMusicAPI.shared.tracks(
                    AppleMusicAPI.shared.searchSongs(keyword: keyword, limit: 10))
            }
        } catch {
            return nil
        }
        // Closest duration among strict matches; ties keep search order.
        return candidates
            .filter { RecordingIdentity.isSameRecording(representative, $0) }
            .enumerated()
            .min {
                let left = abs($0.element.durationMS - representative.durationMS)
                let right = abs($1.element.durationMS - representative.durationMS)
                return left == right ? $0.offset < $1.offset : left < right
            }?.element
    }
}
