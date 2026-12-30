import SwiftUI

/// One playlist in the "全部歌单" total, tagged with its owning account so
/// browsing never switches accounts or stops playback; the account only
/// becomes active when a song from it is actually played.
struct AllPlaylistEntry: Codable, Hashable {
    let playlist: PlaylistSummary
    let ownerID: String
    let provider: MusicProvider
}

/// Stable snapshot/cache for 全部歌单总和. Switching the browsing
/// account must not reorder, re-cover or re-merge the total: entries
/// are sorted independently of the current account, and the merged
/// rows are cached on disk keyed by the playlist set signature.
/// The cache only misses when a playlist is added/removed or its
/// track count/update time changes (or the user taps 重新合并).
enum AllPlaylistsTotalCache {
    static func stable(_ entries: [AllPlaylistEntry]) -> [AllPlaylistEntry] {
        let order = Dictionary(uniqueKeysWithValues:
            MusicProvider.allCases.enumerated().map { ($1, $0) })
        var seen = Set<String>()
        return entries
            .filter { seen.insert("\($0.ownerID)|\($0.playlist.id)").inserted }
            .sorted {
                let a = order[$0.provider] ?? 99, b = order[$1.provider] ?? 99
                if a != b { return a < b }
                if $0.ownerID != $1.ownerID { return $0.ownerID < $1.ownerID }
                return $0.playlist.id < $1.playlist.id
            }
    }

    static func signature(_ entries: [AllPlaylistEntry]) -> String {
        stable(entries).map {
            "\($0.ownerID)|\($0.playlist.id)|\($0.playlist.trackCount)|\($0.playlist.updateTime ?? 0)"
        }.joined(separator: ";")
    }

    struct CachedRow: Codable {
        let track: Track
        let ownerID: String
        let provider: MusicProvider
        let playlistName: String
    }
    private struct Payload: Codable {
        let signature: String
        let rows: [CachedRow]
    }
    private static var fileURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("all-playlists-total-cache.json")
    }
    static func loadRows(signature: String) -> [CachedRow]? {
        guard let url = fileURL, let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.signature == signature, !payload.rows.isEmpty
        else { return nil }
        return payload.rows
    }
    static func saveRows(_ rows: [CachedRow], signature: String) {
        guard let url = fileURL, !rows.isEmpty,
              let data = try? JSONEncoder().encode(Payload(signature: signature, rows: rows))
        else { return }
        try? data.write(to: url, options: .atomic)
    }
}

/// 全部歌单总和: every logged-in platform's playlists merged into one list.
/// Songs are loaded per playlist with each owner's own credentials in
/// isolation (real data only), then de-duplicated by title + artist +
/// duration so the same song collected on several platforms shows once.
/// Playlists are universal, not platform-limited: the merged list is
/// one cross-platform queue. Tapping any song plays the whole list
/// through, switching accounts silently per song — no prompt.
struct AllPlaylistsTotalView: View {
    let entries: [AllPlaylistEntry]

    init(entries: [AllPlaylistEntry]) {
        // Normalise once: account switching never reorders the total.
        self.entries = AllPlaylistsTotalCache.stable(entries)
        let signature = AllPlaylistsTotalCache.signature(self.entries)
        if let cached = AllPlaylistsTotalCache.loadRows(signature: signature) {
            _rows = State(initialValue: cached.map {
                Row(track: $0.track, ownerID: $0.ownerID,
                    provider: $0.provider, playlistName: $0.playlistName)
            })
            _didLoad = State(initialValue: true)
        }
    }

    private struct Row: Identifiable {
        let track: Track
        let ownerID: String
        let provider: MusicProvider
        let playlistName: String
        var id: String { "\(ownerID)|\(track.id)" }
    }

    @State private var rows: [Row] = []
    @State private var filter = ""
    @State private var searchFocused = false
    @State private var loadedCount = 0
    @State private var failedCount = 0
    @State private var isLoading = false
    @State private var didLoad = false
    @ObservedObject private var accountManager = MusicAccountManager.shared
    private let player = PlayerService.shared

    private var totalTrackCount: Int { entries.reduce(0) { $0 + $1.playlist.trackCount } }

    private var displayedRows: [Row] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return rows }
        return rows.filter {
            $0.track.name.localizedCaseInsensitiveContains(query)
                || $0.track.artistNames.localizedCaseInsensitiveContains(query)
                || $0.track.album.name.localizedCaseInsensitiveContains(query)
                || $0.playlistName.localizedCaseInsensitiveContains(query)
        }
    }

    private var currentAccount: MusicAccount? {
        accountManager.accounts.first { $0.id == accountManager.currentID }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Same full-bleed poster header as every playlist detail:
                // first merged track's cover is the poster (its official
                // dynamic cover may play), search lives in the poster
                // "…" menu, 重新合并 rides along in that menu too.
                PlaylistHeader(
                    artworkURL: rows.first.flatMap { CoverFallbackResolver.ownCoverURLString($0.track) },
                    title: String(localized: "全部歌单总和"),
                    subtitle: currentAccount?.nickname ?? String(localized: "我的音乐"),
                    avatarURL: currentAccount?.avatarURL,
                    metadataText: headerSubtitle,
                    filter: $filter, searchFocused: $searchFocused,
                    dynamicTrack: rows.first?.track,
                    posterMoreMenu: { AnyView(
                        Button {
                            Task { await load(force: true) }
                        } label: {
                            Label("重新合并", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(isLoading)
                    ) }
                ) {
                    PlaylistPrimaryActions(
                        isSaved: false, canSave: false, canPlay: !rows.isEmpty,
                        isSaving: false, onToggleSaved: {},
                        onPlayAll: { if let first = rows.first { play(first) } },
                        showsSaveButton: false, showsMoreButton: false
                    ) { EmptyView() }
                }

                if isLoading {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在合并歌单 \(loadedCount)/\(entries.count)…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                } else if rows.isEmpty || failedCount > 0 {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(rows.isEmpty
                             ? (didLoad ? "没有合并到歌曲，歌单可能还没同步，切换到对应账号后再试。" : "还没有加载。")
                             : "有 \(failedCount) 个歌单没加载成功，可以重新合并。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Button("重新合并") { Task { await load(force: true) } }
                    }
                    .padding(.horizontal, 16)
                }

                if !filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("找到 \(displayedRows.count) 首匹配歌曲")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                }

                LazyVStack(spacing: 0) {
                    ForEach(Array(displayedRows.enumerated()), id: \.element.id) { index, row in
                        TrackRow(track: row.track, index: index + 1,
                                 trailingText: row.provider.name,
                                 isBrowseOnly: true) {
                            play(row)
                        }
                        .padding(.horizontal, 16)
                    }
                }
                PlayerClearanceSpacer()
            }
        }
        .modifier(DetailArtworkBackground(
            artworkURL: rows.first.flatMap { CoverFallbackResolver.ownCoverURLString($0.track) }))
        .musicLibraryNavigationTitle(String(localized: "全部歌单总和"), enabled: true)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        #endif
        .task { if !didLoad { await load() } }
    }

    private var headerSubtitle: String {
        var parts = ["\(entries.count) 个歌单"]
        if !rows.isEmpty {
            parts.append("合并去重后 \(rows.count) 首")
        } else if totalTrackCount > 0 {
            parts.append("共约 \(totalTrackCount) 首")
        }
        if failedCount > 0 { parts.append("\(failedCount) 个歌单没加载成功") }
        parts.append("整队跨平台连续播放")
        return parts.joined(separator: " · ")
    }

    private func load(force: Bool = false) async {
        guard !isLoading else { return }
        // Cached total: reopening / switching accounts shows the
        // merged list at once with no re-fetch.
        if !force, didLoad, !rows.isEmpty { return }
        isLoading = true
        loadedCount = 0
        failedCount = 0
        var seen: [String: Int] = [:]
        var merged: [Row] = []
        for entry in entries {
            // Leaving the page cancels the merge: without this the loop
            // kept fetching every remaining playlist in the background
            // and counted the cancellation as a failed playlist.
            if Task.isCancelled { break }
            do {
                let detail = try await MusicAccountManager.shared.browsePlaylistDetail(
                    id: entry.playlist.id, ownerID: entry.ownerID, summary: entry.playlist)
                var tracks = detail.playlist.tracks
                if tracks.isEmpty, !detail.playlist.trackIds.isEmpty {
                    let ids = detail.playlist.trackIds.map(\.id)
                    var fetched: [Track] = []
                    for start in stride(from: 0, to: ids.count, by: 500) {
                        let chunk = Array(ids[start..<min(start + 500, ids.count)])
                        let response = try await MusicAccountManager.shared.browseSongDetails(
                            ids: chunk, ownerID: entry.ownerID)
                        fetched += response.songs
                    }
                    let byID = Dictionary(fetched.map { ($0.id, $0) },
                                          uniquingKeysWith: { first, _ in first })
                    tracks = ids.compactMap { byID[$0] }
                }
                for track in tracks {
                    let key = Self.dedupKey(track)
                    if let index = seen[key] {
                        // Same song on another platform may carry the cover
                        // the kept copy lacks — merge it instead of dropping.
                        if CoverFallbackResolver.ownCoverURLString(merged[index].track) == nil,
                           let cover = CoverFallbackResolver.ownCoverURLString(track) {
                            let row = merged[index]
                            merged[index] = Row(track: row.track.withCoverURLString(cover),
                                                ownerID: row.ownerID, provider: row.provider,
                                                playlistName: row.playlistName)
                        }
                        continue
                    }
                    seen[key] = merged.count
                    merged.append(Row(track: track, ownerID: entry.ownerID,
                                      provider: entry.provider,
                                      playlistName: entry.playlist.name))
                }
            } catch is CancellationError {
                break
            } catch {
                failedCount += 1
            }
            loadedCount += 1
            rows = merged
        }
        rows = merged
        isLoading = false
        didLoad = true
        if failedCount == 0 {
            AllPlaylistsTotalCache.saveRows(
                merged.map { .init(track: $0.track, ownerID: $0.ownerID,
                                   provider: $0.provider, playlistName: $0.playlistName) },
                signature: AllPlaylistsTotalCache.signature(entries))
        }
    }

    private static func dedupKey(_ track: Track) -> String {
        func norm(_ text: String) -> String {
            text.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
        }
        // Bucket durations to 2 s: the same song often differs by a
        // second between platforms and used to survive de-duplication.
        return "\(norm(track.name))|\(norm(track.artistNames))|\((track.durationMS + 1000) / 2000)"
    }

    private func play(_ row: Row) {
        // Whole merged list is one queue, whichever song is tapped.
        player.playUniversal(rows.map { (track: $0.track, ownerID: $0.ownerID) },
                             startAt: row.track)
    }
}
