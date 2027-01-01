import SwiftUI

/// Playlist health sheet (1.5.2 item 5), opened from the playlist
/// detail "…" menu — the least intrusive entry, no new page chrome.
///
/// Repair honesty rules:
/// - Only strict same-recording candidates (same title + primary
///   artist, duration within 2s, neither side live/instrumental, and
///   the candidate itself playable) can be swapped in one tap.
/// - No platform here offers in-place replacement or playlist
///   reordering, so a swapped-in song lands at the playlist end; the
///   confirmation says so instead of promising preserved order.
///   The song stays in the playlist / liked list throughout: the
///   replacement is added before the broken entry is removed, and a
///   failed removal rolls the addition back.
/// - Duplicates, live cuts, missing covers and ambiguous candidates
///   are 待确认 only — listed, never auto-changed.
struct PlaylistHealthView: View {
    let playlistID: Int
    let playlistName: String
    let tracks: [Track]
    let totalTrackCount: Int
    let privileges: [Int: TrackPrivilege]
    let isOwnPlaylist: Bool
    let isLikedPlaylist: Bool
    var onRepaired: () -> Void

    @ObservedObject private var account = AccountStore.shared
    @ObservedObject private var accountManager = MusicAccountManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var report: PlaylistHealth.Report?
    @State private var candidates: [String: [Track]] = [:]
    @State private var isSearchingCandidates = false
    @State private var repairingIDs: Set<String> = []
    @State private var repairedIDs: Set<String> = []
    @State private var confirmBatchRepair = false
    @State private var statusMessage: String?

    private var canRepair: Bool {
        isOwnPlaylist
            && (isLikedPlaylist
                ? account.provider.supports(.favoriteChanges)
                : account.provider.supports(.playlistChanges))
    }

    /// Issues eligible for a swap: broken/restricted entries with a
    /// unique closest strict candidate.
    private var autoRepairable: [(issue: PlaylistHealth.Issue, candidate: Track)] {
        guard let report else { return [] }
        return report.issues.compactMap { issue in
            guard issue.kind == .unplayable || issue.kind == .trialRestricted,
                  !repairedIDs.contains(issue.id),
                  let candidate = uniqueCandidate(for: issue) else { return nil }
            return (issue, candidate)
        }
    }

    var body: some View {
        NavigationStack {
            ScenePreservingScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                    if let report {
                        scoreHeader(report)
                        if !canRepair {
                            note(isOwnPlaylist
                                 ? "当前平台不支持在 Meowlody 内修改歌单，这里只做体检，不做修复。"
                                 : "这是别人的歌单，只做体检，不做修复。")
                        }
                        if tracks.count < totalTrackCount {
                            note("歌单共 \(totalTrackCount) 首，当前已载入 \(tracks.count) 首，本次只体检已载入部分。")
                        }
                        if isSearchingCandidates {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在为不可播/受限歌曲找严格匹配的替代版本…")
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if canRepair, !autoRepairable.isEmpty {
                            Button {
                                confirmBatchRepair = true
                            } label: {
                                Label("一键修复 \(autoRepairable.count) 首严格匹配项",
                                      systemImage: "wrench.and.screwdriver")
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .compatGlassButtonStyle()
                            .disabled(!repairingIDs.isEmpty)
                        }
                        if let statusMessage {
                            note(statusMessage)
                        }
                        if report.isHealthy {
                            EmptyStateView(icon: "checkmark.seal",
                                           title: "歌单很健康",
                                           subtitle: "没有发现重复、下架、受限、缺封面或现场版混入")
                                .frame(minHeight: 220)
                        } else {
                            ForEach(PlaylistHealth.IssueKind.allCases) { kind in
                                let issues = report.issues(of: kind)
                                if !issues.isEmpty {
                                    issueSection(kind: kind, issues: issues)
                                }
                            }
                        }
                        Text("健康分：100 分起，下架/不可播每首扣 4 分，可能只能试听与重复每首扣 2 分，其余每首扣 1 分，最低 0 分。试听判断来自平台付费标记，未逐首试播；缺封面指歌曲自带封面为空。")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 260)
                    }
                    PlayerClearanceSpacer()
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.vertical, Theme.Spacing.section)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("歌单体检")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .confirmationDialog("一键修复 \(autoRepairable.count) 首？",
                                isPresented: $confirmBatchRepair,
                                titleVisibility: .visible) {
                Button("开始修复") { repairAll() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("只换同名同歌手、时长差 2 秒内、非现场非伴奏的严格匹配版本。平台没有原位替换接口，换好的歌会到歌单末尾，其余歌曲顺序不变；收藏状态保留。")
            }
            .task { await scan() }
        }
    }

    private func scoreHeader(_ report: PlaylistHealth.Report) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            VStack(alignment: .leading, spacing: 2) {
                Text(playlistName)
                    .font(.headline)
                    .lineLimit(1)
                Text("共 \(report.trackCount) 首 · 发现 \(report.issues.count) 处问题")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let score = report.score {
                VStack(spacing: 0) {
                    Text("\(score)")
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .foregroundStyle(score >= 90 ? Color.green
                                         : score >= 70 ? Color.orange : Color.red)
                    Text("健康分")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("健康分 \(score) 分")
            }
        }
    }

    private func note(_ text: String) -> some View {
        Label(text, systemImage: "info.circle")
            .font(Theme.Typography.caption)
            .foregroundStyle(.secondary)
    }

    private func issueSection(kind: PlaylistHealth.IssueKind,
                              issues: [PlaylistHealth.Issue]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Label("\(kind.rawValue)（\(issues.count)）", systemImage: kind.symbol)
                .font(Theme.Typography.body.weight(.semibold))
            ForEach(issues) { issue in
                issueRow(issue)
            }
        }
    }

    private func issueRow(_ issue: PlaylistHealth.Issue) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("\(issue.index + 1). \(issue.track.name)")
                    .font(Theme.Typography.body.weight(.medium))
                    .lineLimit(1)
                if repairedIDs.contains(issue.id) {
                    Text("已修复")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.green)
                }
            }
            Text("\(issue.track.artistNames) · \(issue.detail)")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
            if canRepair, !repairedIDs.contains(issue.id) {
                repairControls(issue)
            } else if issue.kind == .unplayable || issue.kind == .trialRestricted {
                Text("待确认：未自动处理")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func repairControls(_ issue: PlaylistHealth.Issue) -> some View {
        switch issue.kind {
        case .unplayable, .trialRestricted:
            if let candidate = uniqueCandidate(for: issue) {
                HStack(spacing: 8) {
                    Text("严格匹配：\(candidate.name) · \(candidate.artistNames) · \(Formatters.duration(candidate.duration))")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Button(repairingIDs.contains(issue.id) ? "修复中…" : "换源修复") {
                        repair(issue, with: candidate)
                    }
                    .font(Theme.Typography.caption.weight(.semibold))
                    .disabled(!repairingIDs.isEmpty)
                }
            } else if let options = candidates[issue.id], !options.isEmpty {
                // Ambiguous strict matches: the user picks, nothing auto-swaps.
                Text("待确认：有 \(options.count) 个严格匹配版本，请选一个")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.orange)
                ForEach(options, id: \.playbackIdentityKey) { option in
                    Button {
                        repair(issue, with: option)
                    } label: {
                        Text("换为 \(option.album.name.isEmpty ? option.name : option.album.name) · \(Formatters.duration(option.duration))")
                            .font(Theme.Typography.caption)
                            .lineLimit(1)
                    }
                    .disabled(!repairingIDs.isEmpty)
                }
            } else if !isSearchingCandidates {
                Text("待确认：没找到严格匹配的替代版本，未乱换")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.orange)
            }
        case .duplicateExact, .duplicateRecording, .liveMixed, .missingCover:
            Text("待确认：这类问题不自动改动歌单")
                .font(Theme.Typography.caption)
                .foregroundStyle(.orange)
        }
    }

    /// The single closest strict candidate, or nil when the closest
    /// duration is tied (ambiguous) or nothing strict was found.
    private func uniqueCandidate(for issue: PlaylistHealth.Issue) -> Track? {
        guard let options = candidates[issue.id], !options.isEmpty else { return nil }
        let ranked = options.sorted {
            abs($0.durationMS - issue.track.durationMS)
                < abs($1.durationMS - issue.track.durationMS)
        }
        guard ranked.count == 1
                || abs(ranked[0].durationMS - issue.track.durationMS)
                    < abs(ranked[1].durationMS - issue.track.durationMS)
        else { return nil }
        return ranked[0]
    }

    private func scan() async {
        let membership: Bool? = accountManager.accounts
            .first { $0.id == accountManager.currentID }?
            .membership.map { $0.membership.isMember }
        let scanned = PlaylistHealth.scan(
            tracks: tracks, privileges: privileges,
            isLoggedIn: account.isLoggedIn, vipType: account.vipType,
            membershipIsMember: membership)
        report = scanned
        guard canRepair else { return }
        let allTargets = scanned.issues.filter {
            $0.kind == .unplayable || $0.kind == .trialRestricted
        }
        guard !allTargets.isEmpty else { return }
        // One search per broken song; cap a single scan so a huge
        // playlist cannot turn into a search storm.
        let targets = Array(allTargets.prefix(30))
        if allTargets.count > targets.count {
            statusMessage = "不可播/受限共 \(allTargets.count) 首，本次先为前 \(targets.count) 首找替代版本，修完可再体检一次。"
        }
        isSearchingCandidates = true
        defer { isSearchingCandidates = false }
        let existingIDs = Set(tracks.map(\.playbackIdentityKey))
        for issue in targets {
            if Task.isCancelled { return }
            candidates[issue.id] = await strictCandidates(for: issue.track,
                                                         excluding: existingIDs)
        }
    }

    /// Same-platform strict candidates via the existing search entry.
    /// The candidate must itself be playable for this account.
    private func strictCandidates(for track: Track,
                                  excluding existingIDs: Set<String>) async -> [Track] {
        let keyword = LyricsTitle.searchKeyword(for: track)
        guard !keyword.isEmpty,
              let result = try? await NeteaseAPI.search(keyword, type: .songs,
                                                        limit: 20, offset: 0),
              let songs = result.songs else { return [] }
        return songs.filter { candidate in
            RecordingIdentity.isStrictReplacement(original: track, candidate: candidate)
                && !existingIDs.contains(candidate.playbackIdentityKey)
                && candidate.playability(privilege: candidate.embeddedPrivilege,
                                         isLoggedIn: account.isLoggedIn,
                                         vipType: account.vipType) == .playable
        }
    }

    private func repairAll() {
        let jobs = autoRepairable
        guard !jobs.isEmpty else { return }
        Task {
            var fixed = 0
            for job in jobs {
                if await performRepair(job.issue, with: job.candidate) { fixed += 1 }
            }
            statusMessage = fixed == jobs.count
                ? "已修复 \(fixed) 首，换好的歌在歌单末尾。"
                : "修复了 \(fixed)/\(jobs.count) 首，其余未成功，已保持原样。"
            if fixed > 0 { onRepaired() }
        }
    }

    private func repair(_ issue: PlaylistHealth.Issue, with candidate: Track) {
        Task {
            if await performRepair(issue, with: candidate) {
                statusMessage = "已换源修复《\(issue.track.name)》，新歌在歌单末尾。"
                onRepaired()
            } else {
                statusMessage = "《\(issue.track.name)》修复失败，已保持原样。"
            }
        }
    }

    /// Add the replacement first, then remove the broken entry, so
    /// the song never leaves the playlist / liked list mid-repair.
    /// A failed removal rolls the addition back.
    private func performRepair(_ issue: PlaylistHealth.Issue,
                               with candidate: Track) async -> Bool {
        guard repairingIDs.insert(issue.id).inserted else { return false }
        defer { repairingIDs.remove(issue.id) }
        do {
            if isLikedPlaylist {
                try await NeteaseAPI.likeTrack(id: candidate.id, like: true)
                do {
                    try await NeteaseAPI.likeTrack(id: issue.track.id, like: false)
                } catch {
                    try? await NeteaseAPI.likeTrack(id: candidate.id, like: false)
                    throw error
                }
            } else {
                try await NeteaseAPI.playlistTracks(op: "add", playlistID: playlistID,
                                                    trackIDs: [candidate.id])
                do {
                    try await NeteaseAPI.playlistTracks(op: "del", playlistID: playlistID,
                                                        trackIDs: [issue.track.id])
                } catch {
                    try? await NeteaseAPI.playlistTracks(op: "del", playlistID: playlistID,
                                                         trackIDs: [candidate.id])
                    throw error
                }
            }
            repairedIDs.insert(issue.id)
            return true
        } catch {
            return false
        }
    }
}
