import SwiftUI

/// One playlist in the "全部歌单" total, tagged with its owning account so
/// browsing never switches accounts or stops playback; the account only
/// becomes active when a song from it is actually played.
struct AllPlaylistEntry: Hashable {
    let playlist: PlaylistSummary
    let ownerID: String
    let provider: MusicProvider
}

/// 全部歌单总和: every logged-in platform's playlists merged into one list.
/// Songs are loaded per playlist with each owner's own credentials in
/// isolation (real data only), then de-duplicated by title + artist +
/// duration so the same song collected on several platforms shows once.
/// Playback queues stay within one platform (the player requires it):
/// tapping a song switches to its account and queues that platform's
/// merged songs from there.
struct AllPlaylistsTotalView: View {
    let entries: [AllPlaylistEntry]

    private struct Row: Identifiable {
        let track: Track
        let ownerID: String
        let provider: MusicProvider
        let playlistName: String
        var id: String { "\(ownerID)|\(track.id)" }
    }

    @State private var rows: [Row] = []
    @State private var loadedCount = 0
    @State private var failedCount = 0
    @State private var isLoading = false
    @State private var didLoad = false
    @ObservedObject private var accountManager = MusicAccountManager.shared
    private let player = PlayerService.shared

    private var totalTrackCount: Int { entries.reduce(0) { $0 + $1.playlist.trackCount } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("全部歌单总和")
                        .font(.title2.weight(.bold))
                    Text(headerSubtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)

                if !rows.isEmpty {
                    Button {
                        if let first = rows.first { play(first) }
                    } label: {
                        Label("播放全部", systemImage: "play.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color(red: 0.10, green: 0.43, blue: 0.88), in: Capsule())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16)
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
                        Button("重新合并") { Task { await load() } }
                    }
                    .padding(.horizontal, 16)
                }

                LazyVStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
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
        .navigationTitle("全部歌单总和")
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
        parts.append("点哪首就切到哪个平台播")
        return parts.joined(separator: " · ")
    }

    private func load() async {
        guard !isLoading else { return }
        isLoading = true
        loadedCount = 0
        failedCount = 0
        var seen = Set<String>()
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
                    guard seen.insert(key).inserted else { continue }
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
        let queue = rows.filter { $0.ownerID == row.ownerID }.map(\.track)
        guard !queue.isEmpty else { return }
        if row.ownerID == accountManager.currentID {
            player.play(tracks: queue, source: .none, startAt: row.track)
            return
        }
        guard let owner = accountManager.accounts.first(where: { $0.id == row.ownerID }) else {
            ToastCenter.shared.show(String(localized: "账号已不存在，请重新登录"))
            return
        }
        Task {
            do {
                try await accountManager.select(owner) {
                    player.play(tracks: queue, source: .none, startAt: row.track)
                }
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }
}
