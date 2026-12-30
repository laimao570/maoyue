import SwiftUI

/// Uses the same right-hand viewport as comments and the playback queue.
struct NowPlayingAddToPlaylistColumn: View {
    let track: Track
    let onClose: () -> Void

    var body: some View {
        AddToPlaylistContent(track: track, isPlayerPanel: true, onClose: onClose)
            .accessibilityIdentifier("nowPlayingAddToPlaylist")
    }
}

/// Shared by detail-page sheets and the player's responsive side panel.
struct AddToPlaylistContent: View {
    let tracks: [Track]
    var isPlayerPanel = false
    let onClose: () -> Void

    init(track: Track, isPlayerPanel: Bool = false, onClose: @escaping () -> Void) {
        self.tracks = [track]
        self.isPlayerPanel = isPlayerPanel
        self.onClose = onClose
    }

    init(tracks: [Track], isPlayerPanel: Bool = false, onClose: @escaping () -> Void) {
        self.tracks = tracks
        self.isPlayerPanel = isPlayerPanel
        self.onClose = onClose
    }
    @EnvironmentObject private var account: AccountStore
    @Environment(\.nowPlayingFlushPanelEdges) private var flushPanelEdges
    @State private var query = ""
    @State private var newName = ""
    @State private var showsCreate = false
    @FocusState private var isNameFocused: Bool
    @State private var isSaving = false
    @State private var included: Set<Int> = []
    @ObservedObject private var crossStore = CrossPlaylistStore.shared
    @State private var crossNewName = ""
    @State private var showsCrossCreate = false

    private var foreground: Color { isPlayerPanel ? .white : .primary }
    private var secondaryForeground: Color { isPlayerPanel ? .white.opacity(0.6) : .secondary }
    private var separator: Color { isPlayerPanel ? .white.opacity(0.08) : .primary.opacity(0.08) }

    private var playlists: [PlaylistSummary] {
        account.createdPlaylists.filter {
            query.isEmpty || $0.name.localizedStandardContains(query)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("添加到歌单")
                        .font(Theme.Typography.sectionTitle.weight(.bold))
                    if tracks.count > 1 {
                        Text("已选择 \(tracks.count) 首")
                            .font(Theme.Typography.secondary)
                            .foregroundStyle(secondaryForeground)
                    }
                }
                Spacer()
                Button {
                    isNameFocused = false
                    onClose()
                } label: {
                    actionIcon("PlaylistClose", size: 22)
                        .frame(width: 36, height: 36)
                        .modifier(PlaylistControlSurface(isPlayerPanel: isPlayerPanel,
                            playerFill: .white.opacity(0.08), shape: Circle(), interactive: true))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlaylistCreationButtonStyle())
                .accessibilityLabel("关闭添加歌单")
                .disabled(isSaving)
            }

            HStack(spacing: Theme.Spacing.control) {
                Image(systemName: "magnifyingglass")
                TextField("搜索歌单", text: $query)
                    .textFieldStyle(.plain)
                    #if os(iOS)
                    .submitLabel(.search)
                    #endif
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("清除搜索")
                }
            }
            .foregroundStyle(secondaryForeground)
            .padding(Theme.Spacing.control)
            .modifier(PlaylistControlSurface(isPlayerPanel: isPlayerPanel,
                playerFill: .black.opacity(0.18), shape: Capsule()))

            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 0) {
                    crossPlaylistRows
                    creationRow
                    Divider().overlay(separator)
                    ForEach(playlists) { playlist in
                        playlistRow(playlist)
                        Divider().overlay(separator)
                    }
                    if playlists.isEmpty {
                        Text(query.isEmpty ? "还没有创建歌单" : "没有找到匹配的歌单")
                            .foregroundStyle(secondaryForeground)
                            .frame(maxWidth: .infinity, minHeight: 100)
                    }
                }
            }
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
        }
        .buttonStyle(.plain)
        .foregroundStyle(foreground)
        .padding(.horizontal, isPlayerPanel && flushPanelEdges ? 0 : Theme.Layout.contentInset)
        .padding(.top, isPlayerPanel && flushPanelEdges ? 0 : Theme.Spacing.component)
        .padding(.bottom, isPlayerPanel && flushPanelEdges ? 0 : Theme.Spacing.small)
        .disabled(isSaving)
        .overlay { if isSaving { ProgressView().tint(foreground) } }
        .task(id: account.authenticatedAccountID) { await loadMembership() }
        .onDisappear { isNameFocused = false }
    }

    /// 跨平台自建歌单（借鉴 Miulu）：任意平台的歌都能加，
    /// 不用登录、不用先切到那个平台。
    @ViewBuilder
    private var crossPlaylistRows: some View {
        HStack {
            Text("跨平台自建歌单")
                .font(Theme.Typography.secondary.weight(.semibold))
                .foregroundStyle(secondaryForeground)
            Spacer()
            Text("五平台混着加")
                .font(Theme.Typography.secondary)
                .foregroundStyle(secondaryForeground)
        }
        .padding(.vertical, Theme.Spacing.control)

        ForEach(crossStore.playlists) { playlist in
            let contains = tracks.allSatisfy { crossStore.contains($0, in: playlist.id) }
            Button {
                if contains {
                    ToastCenter.shared.show("歌单已包含这首歌")
                    onClose()
                } else {
                    saveCross(to: playlist)
                }
            } label: {
                HStack(spacing: Theme.Spacing.component) {
                    CrossPlaylistCover(playlist: playlist, size: 48)
                    VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                        Text(playlist.name).font(Theme.Typography.body.weight(.semibold))
                        Text(playlist.subtitle)
                            .font(Theme.Typography.secondary).foregroundStyle(secondaryForeground)
                    }
                    .lineLimit(1)
                    Spacer(minLength: 4)
                    if contains {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 25))
                            .foregroundStyle(Theme.accent)
                    }
                }
                .padding(.vertical, Theme.Spacing.control)
                .contentShape(Rectangle())
            }
            Divider().overlay(separator)
        }

        if showsCrossCreate {
            HStack(spacing: Theme.Spacing.component) {
                TextField("跨平台歌单名称", text: $crossNewName)
                    .foregroundStyle(foreground)
                    .tint(foreground)
                    .font(Theme.Typography.body.weight(.semibold))
                    .textFieldStyle(.plain)
                    .onSubmit { saveCrossNew() }
                Button("创建并加入") { saveCrossNew() }
                    .font(Theme.Typography.body.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .disabled(crossNewName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.vertical, Theme.Spacing.control)
        } else {
            Button {
                showsCrossCreate = true
            } label: {
                HStack(spacing: Theme.Spacing.component) {
                    Image(systemName: "plus.rectangle.on.rectangle")
                        .font(.system(size: 20, weight: .medium))
                        .frame(width: 48, height: 48)
                        .modifier(PlaylistControlSurface(isPlayerPanel: isPlayerPanel,
                            playerFill: Theme.accent.opacity(0.13),
                            shape: RoundedRectangle(cornerRadius: 10), interactive: true))
                    Text("新建跨平台歌单并加入")
                        .font(Theme.Typography.body.weight(.semibold))
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .foregroundStyle(Theme.accent)
            .padding(.vertical, Theme.Spacing.control)
        }
        Divider().overlay(separator)
    }

    private func saveCross(to playlist: CrossPlaylist) {
        let added = crossStore.add(
            tracks: tracks,
            ownerID: MusicAccountManager.shared.currentID ?? "",
            provider: account.provider,
            to: playlist.id)
        ToastCenter.shared.show(added > 0 ? "已加入「\(playlist.name)」" : "歌单已包含这首歌")
        onClose()
    }

    private func saveCrossNew() {
        let name = crossNewName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let playlist = crossStore.create(name: name)
        crossNewName = ""
        showsCrossCreate = false
        saveCross(to: playlist)
    }

    private var creationRow: some View {
        HStack(spacing: Theme.Spacing.component) {
            Button {
                if !showsCreate { newName = "" }
                showsCreate = true
                isNameFocused = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 25, weight: .medium))
                    .frame(width: 48, height: 48)
                    .modifier(PlaylistControlSurface(isPlayerPanel: isPlayerPanel,
                        playerFill: Theme.accent.opacity(0.13),
                        shape: RoundedRectangle(cornerRadius: 10), interactive: true))
            }
            .accessibilityLabel("新建歌单")
            if showsCreate {
                TextField("歌单名称", text: $newName)
                    .foregroundStyle(foreground)
                    .tint(foreground)
                    .font(Theme.Typography.body.weight(.semibold))
                    .textFieldStyle(.plain)
                    .focused($isNameFocused)
                    #if os(iOS)
                    .submitLabel(.done)
                    #endif
                    .onSubmit { save() }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("newPlaylistName")
                    .onAppear { isNameFocused = true }
                Button {
                    isNameFocused = false
                    showsCreate = false
                    newName = ""
                } label: {
                    actionIcon("PlaylistClose", size: 24)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("取消新建歌单")
                Button { save() } label: {
                    actionIcon("PlaylistConfirm", size: 24)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("创建并收藏")
                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else {
                Button {
                    newName = ""
                    showsCreate = true
                } label: {
                    Text("新建歌单并收藏")
                        .font(Theme.Typography.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                        .contentShape(Rectangle())
                }
            }
        }
        .foregroundStyle(Theme.accent)
        .buttonStyle(PlaylistCreationButtonStyle())
        .padding(.vertical, Theme.Spacing.control)
    }

    // PlainButtonStyle fades disabled labels on iPadOS 16. Keep all creation
    // actions on the same accent while the empty-name guard disables submission.
    private struct PlaylistCreationButtonStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .foregroundStyle(Theme.accent)
                .opacity(configuration.isPressed ? 0.65 : 1)
        }
    }

    private func actionIcon(_ name: String, size: CGFloat) -> some View {
        Image(name)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .foregroundStyle(foreground)
    }

    private func playlistRow(_ playlist: PlaylistSummary) -> some View {
        let contains = included.contains(playlist.id)
        return Button {
            if contains {
                ToastCenter.shared.show(tracks.count > 1 ? "歌单已包含所选歌曲" : "歌单已包含这首歌")
                onClose()
            } else {
                save(to: playlist)
            }
        } label: {
            HStack(spacing: Theme.Spacing.component) {
                PlaylistArtwork(playlist: playlist, pixelSize: 120, animated: false)
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text(playlist.name).font(Theme.Typography.body.weight(.semibold))
                    Text("\(playlist.trackCount) 首" + (contains ? (tracks.count > 1 ? " · 已包含所选歌曲" : " · 已包含这首歌") : ""))
                        .font(Theme.Typography.secondary).foregroundStyle(secondaryForeground)
                }
                .lineLimit(1)
                Spacer(minLength: 4)
                if contains {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 25, weight: .regular))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 44, height: 44)
                }
            }
            .padding(.vertical, Theme.Spacing.control)
            .contentShape(Rectangle())
        }
        .accessibilityValue(contains ? "已包含这首歌" : "未收藏")
    }

    private func loadMembership() async {
        included = []
        let scope = account.offlineScope
        let trackIDs = tracks.map(\.id)
        for playlist in account.createdPlaylists {
            guard !Task.isCancelled, account.offlineScope == scope else { return }
            if let scope, let snapshot = await PlaylistSnapshotStore.shared.load(id: playlist.id, scope: scope),
               trackIDs.allSatisfy({ id in snapshot.detail.trackIds.contains(where: { $0.id == id }) }) {
                included.insert(playlist.id)
            }
            if let detail = try? await NeteaseAPI.playlistDetail(id: playlist.id).playlist {
                guard !Task.isCancelled, account.offlineScope == scope else { return }
                if trackIDs.allSatisfy({ id in detail.trackIds.contains(where: { $0.id == id }) }) { included.insert(playlist.id) }
                else { included.remove(playlist.id) }
            }
        }
    }

    private func save(to playlist: PlaylistSummary? = nil) {
        guard !isSaving else { return }
        guard account.isLoggedIn else {
            ToastCenter.shared.show("登录后即可收藏歌曲")
            return
        }
        let name = playlist?.name ?? newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            ToastCenter.shared.show("请输入歌单名称")
            return
        }
        isNameFocused = false
        isSaving = true
        Task { @MainActor in
            defer { isSaving = false }
            do {
                let id: Int
                if let playlist { id = playlist.id }
                else {
                    guard let created = try await NeteaseAPI.createPlaylist(name: name, isPrivate: false) else {
                        ToastCenter.shared.show("收藏失败：未能创建歌单")
                        return
                    }
                    id = created
                }
                try await NeteaseAPI.playlistTracks(op: "add", playlistID: id, trackIDs: tracks.map(\.id))
                ToastCenter.shared.show(tracks.count > 1 ? "已收藏 \(tracks.count) 首到「\(name)」" : "已收藏到「\(name)」")
                onClose()
                await account.refreshLibrary()
            } catch {
                ToastCenter.shared.show("收藏失败：\(error.localizedDescription)")
                await account.refreshLibrary()
            }
        }
    }
}


/// Floating controls (close button, search capsule, create icon) use
/// Liquid Glass in both homes: interactive tier for tappable controls,
/// clear tier for the search field. Over the player's artwork backdrop the
/// original fill colour survives as the glass tint, so contrast against
/// bright covers is unchanged; standalone sheets stay untinted.
private struct PlaylistControlSurface<S: Shape>: ViewModifier {
    let isPlayerPanel: Bool
    let playerFill: Color
    let shape: S
    var interactive = false

    func body(content: Content) -> some View {
        content.liquidGlass(interactive ? .interactive : .clear,
                            tint: isPlayerPanel ? playerFill : nil,
                            in: shape)
    }
}
