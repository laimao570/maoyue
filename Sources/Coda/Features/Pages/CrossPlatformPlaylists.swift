import SwiftUI

/// 跨平台自建歌单（借鉴 Miulu 的 Miulu 歌单思路）：
/// 网易云 / QQ / 酷狗 / 汽水 / 波点的歌可以混进同一个自己建的歌单，
/// 存在本机、不绑某个平台账号；播放走已有的整队跨平台连续播放，
/// 播到哪首自动切到那个账号，不弹窗让手动换平台。
/// 存 UserDefaults，数据导出/导入会自动带上。
struct CrossPlaylist: Codable, Identifiable, Hashable {
    struct Entry: Codable, Identifiable, Hashable {
        let track: Track
        /// 加入时所属账号；没登录加入时为空，播放时按平台找已登录账号。
        let ownerID: String
        let providerRaw: String
        var id: String { track.playbackIdentityKey }
        var provider: MusicProvider { MusicProvider(rawValue: providerRaw) ?? .netease }
    }

    let id: UUID
    var name: String
    let createdAt: Date
    var entries: [Entry]

    var providers: [MusicProvider] {
        var seen: [MusicProvider] = []
        for entry in entries where !seen.contains(entry.provider) {
            seen.append(entry.provider)
        }
        return seen
    }

    var subtitle: String {
        if entries.isEmpty { return "空歌单 · 从任意平台加歌进来" }
        let names = providers.map(\.name).joined(separator: " + ")
        return "\(entries.count) 首 · \(names)"
    }
}

@MainActor
final class CrossPlaylistStore: ObservableObject {
    static let shared = CrossPlaylistStore()
    @Published private(set) var playlists: [CrossPlaylist] = []

    private static let defaultsKey = "meowlody.crossPlaylists.v1"

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([CrossPlaylist].self, from: data) {
            playlists = decoded
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(playlists) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    @discardableResult
    func create(name: String) -> CrossPlaylist {
        let playlist = CrossPlaylist(id: UUID(), name: name, createdAt: Date(), entries: [])
        playlists.insert(playlist, at: 0)
        persist()
        return playlist
    }

    func rename(_ id: UUID, to name: String) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[index].name = name
        persist()
    }

    func delete(_ id: UUID) {
        playlists.removeAll { $0.id == id }
        persist()
    }

    func contains(_ track: Track, in id: UUID) -> Bool {
        playlists.first(where: { $0.id == id })?
            .entries.contains { $0.id == track.playbackIdentityKey } ?? false
    }

    /// Returns how many were newly added (duplicates skipped).
    @discardableResult
    func add(tracks: [Track], ownerID: String, provider: MusicProvider, to id: UUID) -> Int {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return 0 }
        var added = 0
        for track in tracks {
            let entryProvider = track.platformSong.flatMap { MusicProvider(rawValue: $0.source.rawValue) } ?? provider
            let entry = CrossPlaylist.Entry(track: track, ownerID: ownerID,
                                            providerRaw: entryProvider.rawValue)
            if !playlists[index].entries.contains(where: { $0.id == entry.id }) {
                playlists[index].entries.append(entry)
                added += 1
            }
        }
        if added > 0 { persist() }
        return added
    }

    func removeEntries(_ id: UUID, at offsets: IndexSet) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[index].entries.remove(atOffsets: offsets)
        persist()
    }

    func removeEntry(_ entryID: String, in id: UUID) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[index].entries.removeAll { $0.id == entryID }
        persist()
    }

    func moveEntries(_ id: UUID, from source: IndexSet, to destination: Int) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[index].entries.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    func playlist(_ id: UUID) -> CrossPlaylist? {
        playlists.first { $0.id == id }
    }
}

/// 四宫格封面：取前四首的封面拼，空歌单用主题色渐变 + 音符。
struct CrossPlaylistCover: View {
    let playlist: CrossPlaylist
    var size: CGFloat = 56

    private var coverURLs: [URL] {
        playlist.entries.prefix(4).compactMap {
            CoverFallbackResolver.ownCoverURLString($0.track)?.resizedImageURL(256)
        }
    }

    var body: some View {
        Group {
            if coverURLs.isEmpty {
                ZStack {
                    Theme.accentGradient
                    Image(systemName: "music.note.list")
                        .font(.system(size: size * 0.36, weight: .semibold))
                        .foregroundStyle(.white)
                }
            } else if coverURLs.count < 4 {
                AsyncImage(url: coverURLs[0]) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Theme.accentGradient
                }
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 0) { cell(coverURLs[0]); cell(coverURLs[1]) }
                    HStack(spacing: 0) { cell(coverURLs[2]); cell(coverURLs[3]) }
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.18))
    }

    private func cell(_ url: URL) -> some View {
        AsyncImage(url: url) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            Theme.accent.opacity(0.25)
        }
        .frame(width: size / 2, height: size / 2)
        .clipped()
    }
}

/// 我的页「跨平台自建歌单」分区。
struct CrossPlaylistsSection: View {
    @ObservedObject private var store = CrossPlaylistStore.shared
    @State private var showCreate = false
    @State private var newName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                SectionHeader(title: "跨平台自建歌单")
                Spacer()
                Button { showCreate = true } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("新建跨平台歌单")
            }
            .padding(.horizontal, 16)

            if store.playlists.isEmpty {
                Button { showCreate = true } label: {
                    HStack(spacing: 12) {
                        CrossPlaylistCover(
                            playlist: CrossPlaylist(id: UUID(), name: "", createdAt: Date(), entries: []),
                            size: 52)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("建一个自己的歌单")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text("网易云、QQ、酷狗、汽水、波点的歌混在一起听")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(store.playlists) { playlist in
                            NavigationLink {
                                CrossPlaylistDetailView(playlistID: playlist.id)
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    CrossPlaylistCover(playlist: playlist, size: 120)
                                    Text(playlist.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(playlist.subtitle)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .frame(width: 120, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
        .alert("新建跨平台歌单", isPresented: $showCreate) {
            TextField("歌单名称", text: $newName)
            Button("创建") {
                let name = newName.trimmingCharacters(in: .whitespaces)
                newName = ""
                guard !name.isEmpty else { return }
                store.create(name: name)
                ToastCenter.shared.show("已创建「\(name)」，去任意一首歌里添加到歌单")
            }
            Button("取消", role: .cancel) { newName = "" }
        } message: {
            Text("五个平台的歌都能加进来，存在本机，不绑账号。")
        }
    }
}

struct CrossPlaylistDetailView: View {
    let playlistID: UUID
    @ObservedObject private var store = CrossPlaylistStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var showRename = false
    @State private var renameDraft = ""
    @State private var showDelete = false
    @State private var filter = ""
    @State private var searchFocused = false
    @ObservedObject private var accountManager = MusicAccountManager.shared

    private var playlist: CrossPlaylist? { store.playlist(playlistID) }

    var body: some View {
        Group {
            if let playlist {
                List {
                    Section {
                        // Same full-bleed poster header as every playlist
                        // detail: first track's cover is the poster (its
                        // official dynamic cover may play), search +
                        // rename/delete live in the poster "…" menu.
                        PlaylistHeader(
                            artworkURL: playlist.entries.first.flatMap {
                                CoverFallbackResolver.ownCoverURLString($0.track)
                            },
                            title: playlist.name,
                            subtitle: accountManager.accounts
                                .first { $0.id == accountManager.currentID }?.nickname
                                ?? String(localized: "我的音乐"),
                            avatarURL: accountManager.accounts
                                .first { $0.id == accountManager.currentID }?.avatarURL,
                            metadataText: playlist.subtitle,
                            filter: $filter, searchFocused: $searchFocused,
                            dynamicTrack: playlist.entries.first?.track,
                            posterMoreMenu: { AnyView(Group {
                                Button {
                                    renameDraft = playlist.name
                                    showRename = true
                                } label: {
                                    Label("重命名", systemImage: "pencil")
                                }
                                Button(role: .destructive) {
                                    showDelete = true
                                } label: {
                                    Label("删除歌单", systemImage: "trash")
                                }
                            }) }
                        ) {
                            PlaylistPrimaryActions(
                                isSaved: false, canSave: false,
                                canPlay: !playlist.entries.isEmpty,
                                isSaving: false, onToggleSaved: {},
                                onPlayAll: {
                                    if let first = playlist.entries.first {
                                        play(first, in: playlist)
                                    }
                                },
                                showsSaveButton: false, showsMoreButton: false
                            ) { EmptyView() }
                        }
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                    }

                    Section {
                        if playlist.entries.isEmpty {
                            Text("还没有歌。去搜索、歌单或播放页，点「添加到歌单」就能把任意平台的歌加进来。")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        ForEach(Array(displayedEntries(playlist).enumerated()), id: \.element.id) { index, entry in
                            Button {
                                play(entry, in: playlist)
                            } label: {
                                HStack(spacing: 12) {
                                    Text("\(index + 1)")
                                        .font(.subheadline).foregroundStyle(.secondary)
                                        .frame(width: 26)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.track.name)
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(.primary).lineLimit(1)
                                        Text(entry.track.artistNames)
                                            .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    Text(entry.provider.name)
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .onDelete { offsets in
                            // Offsets are into the displayed (maybe
                            // filtered) list; delete by entry id so a
                            // search filter can never delete wrong songs.
                            let displayed = displayedEntries(playlist)
                            for offset in offsets where displayed.indices.contains(offset) {
                                store.removeEntry(displayed[offset].id, in: playlistID)
                            }
                        }
                        .onMove { source, destination in
                            // Reordering a filtered subset would scramble
                            // the real order; only move unfiltered.
                            guard filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            else { return }
                            store.moveEntries(playlistID, from: source, to: destination)
                        }
                    }
                }
                .listStyle(.plain)
                .modifier(DetailArtworkBackground(
                    artworkURL: playlist.entries.first.flatMap {
                        CoverFallbackResolver.ownCoverURLString($0.track)
                    }))
                .navigationTitle(playlist.name)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) { EditButton() }
                }
                .alert("重命名歌单", isPresented: $showRename) {
                    TextField("歌单名称", text: $renameDraft)
                    Button("保存") {
                        let name = renameDraft.trimmingCharacters(in: .whitespaces)
                        if !name.isEmpty { store.rename(playlistID, to: name) }
                    }
                    Button("取消", role: .cancel) {}
                }
                .confirmationDialog("删除这个歌单？里面的歌不会从各平台消失。",
                                    isPresented: $showDelete, titleVisibility: .visible) {
                    Button("删除", role: .destructive) {
                        store.delete(playlistID)
                        dismiss()
                    }
                    Button("取消", role: .cancel) {}
                }
            } else {
                Text("歌单已删除").foregroundStyle(.secondary)
            }
        }
    }

    private func displayedEntries(_ playlist: CrossPlaylist) -> [CrossPlaylist.Entry] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return playlist.entries }
        return playlist.entries.filter {
            $0.track.name.localizedCaseInsensitiveContains(query)
                || $0.track.artistNames.localizedCaseInsensitiveContains(query)
                || $0.track.album.name.localizedCaseInsensitiveContains(query)
        }
    }

    private func play(_ entry: CrossPlaylist.Entry, in playlist: CrossPlaylist) {
        PlayerService.shared.playUniversal(
            playlist.entries.map { (track: $0.track, ownerID: $0.ownerID) },
            startAt: entry.track)
    }
}
