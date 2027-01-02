import SwiftUI
#if os(iOS)
import PhotosUI
import UIKit
#endif

struct PlaylistSearchActionKey: LayoutValueKey {
    static let defaultValue = false
}

/// Fill one horizontal bar. Text controls share the available width while
/// icon-only actions retain a compact hit target; search participates in the row.
struct PlaylistActionLayout: Layout {
    var spacing: CGFloat

    private func frames(width: CGFloat, subviews: Subviews) -> [CGRect] {
        guard !subviews.isEmpty else { return [] }
        let gap = min(spacing, width / CGFloat(max(1, subviews.count * 4)))
        let icons = subviews.map { !$0[PlaylistSearchActionKey.self] && $0.sizeThatFits(.unspecified).width <= 44 }
        let iconCount = icons.filter { $0 }.count
        let flexibleCount = subviews.count - iconCount
        let usable = max(0, width - gap * CGFloat(subviews.count - 1))
        let iconWidth = min(44, usable / CGFloat(subviews.count))
        let flexibleWidth = flexibleCount > 0
            ? max(0, usable - CGFloat(iconCount) * iconWidth) / CGFloat(flexibleCount) : iconWidth
        var x: CGFloat = 0
        return icons.map { icon in
            let itemWidth = icon ? iconWidth : flexibleWidth
            defer { x += itemWidth + gap }
            return CGRect(x: x, y: 0, width: itemWidth, height: 44)
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let idealWidth = subviews.reduce(CGFloat.zero) { $0 + $1.sizeThatFits(.unspecified).width }
            + spacing * CGFloat(max(0, subviews.count - 1))
        return CGSize(width: max(1, proposal.width ?? idealWidth), height: subviews.isEmpty ? 0 : 44)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(width: bounds.width, subviews: subviews)) {
            view.place(at: CGPoint(x: bounds.minX + frame.midX, y: bounds.minY + frame.midY),
                       anchor: .center, proposal: ProposedViewSize(frame.size))
        }
    }
}


struct PlaylistDetailView: View {
    let playlistID: Int
    var isLikedList = false
    var recommendationContext: RecommendationContext?
    var onDeleted: (() -> Void)?
    /// Set when browsing another saved account's playlist: the page loads
    /// with that account's credentials in isolation and stays read-only
    /// until a song is played, which is the moment the account switches.
    /// Opening the page never switches accounts or stops playback.
    var browseSummary: PlaylistSummary?
    var browseOwnerID: String?

    @State private var refreshGate = PanelRefreshGate()
    @StateObject private var model: PlaylistContent
    @ObservedObject private var downloads = DownloadManager.shared
    // This page only sends playback commands; individual rows observe playback.
    private let player = PlayerService.shared
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var accountManager = MusicAccountManager.shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.colorScheme) private var colorScheme
    @State private var showFullDescription = false
    @State private var isSubscribing = false
    @State private var isDeleting = false
    @State private var confirmDelete = false
    @State private var showRename = false
    @State private var isRenaming = false
    @State private var playlistName = ""
    #if os(iOS)
    @State private var showCoverLibrary = false
    @State private var coverPickerItem: PhotosPickerItem?
    @State private var pickedCoverImage: UIImage?
    @State private var showCoverCrop = false
    @State private var pickedCoverJPEG: Data?
    @State private var pickedCoverSize = 0
    @State private var isUploadingCover = false
    @State private var coverLoadTask: Task<Void, Never>?
    #endif
    @Environment(\.dismiss) private var dismiss
    @State private var searchFocused = false
    #if os(iOS)
    @State private var showSearch = false
    #endif
    @State private var isSelecting = false
    /// First-track cover resolved for a coverless playlist hero
    /// （洋洋 2027-01-02: 「拿首歌做封面不就好了」). Keyed by
    /// playlist id so a reused page never paints another list's art.
    @State private var resolvedHeroCover: (playlistID: Int, url: String)?
    @State private var selectedIDs: Set<Int> = []
    @State private var showBatchAddToPlaylist = false
    @State private var showPlaylistHealth = false
    @State private var confirmBatchDelete = false
    @State private var isBatchDeleting = false
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.openLogin) private var openLogin

    init(playlistID: Int, isLikedList: Bool = false, recommendationContext: RecommendationContext? = nil, onDeleted: (() -> Void)? = nil,
         browseSummary: PlaylistSummary? = nil, browseOwnerID: String? = nil) {
        self.playlistID = playlistID
        self.isLikedList = isLikedList
        self.recommendationContext = recommendationContext
        self.onDeleted = onDeleted
        self.browseSummary = browseSummary
        self.browseOwnerID = browseOwnerID
        if let browseOwnerID {
            // Browse scope is stable across the play-time account switch,
            // so the loaded list is not wiped when the owner becomes active.
            _model = StateObject(wrappedValue: PlaylistContent(
                playlistID: playlistID,
                snapshots: nil,
                accountScope: { "browse:\(browseOwnerID)" },
                detailLoader: { id in
                    try await MusicAccountManager.shared.browsePlaylistDetail(
                        id: id, ownerID: browseOwnerID, summary: browseSummary)
                },
                tracksLoader: { ids in
                    try await MusicAccountManager.shared.browseSongDetails(ids: ids, ownerID: browseOwnerID)
                }))
        } else {
            _model = StateObject(wrappedValue: PlaylistContent(playlistID: playlistID))
        }
    }

    private var browseOwner: MusicAccount? {
        browseOwnerID.flatMap { id in accountManager.accounts.first { $0.id == id } }
    }

    /// True while the playlist's owner is not the active account. Once a
    /// song is played the owner becomes active and the page is a normal
    /// own-account playlist page again.
    private var isBrowsingOtherAccount: Bool {
        guard let browseOwnerID else { return false }
        return browseOwnerID != accountManager.currentID
    }

    private var modelScope: String? {
        browseOwnerID.map { "browse:\($0)" } ?? account.offlineScope
    }

    /// Account metadata is already available when the sidebar opens liked songs.
    /// Keep its real header mounted while the async snapshot/network load fills
    /// in the tracks, rather than swapping a skeleton for a different hierarchy.
    private var displayedDetail: PlaylistDetail? {
        if model.loadedScope == modelScope, var detail = model.detail {
            if !isBrowsingOtherAccount, account.provider == .qq,
               let summary = account.createdPlaylists.first(where: { $0.id == playlistID }) {
                detail.name = summary.name
            }
            return detail
        }
        if let browseSummary { return PlaylistDetail(summary: browseSummary) }
        guard account.authenticatedAccountID != nil,
              let summary = account.userPlaylists.first(where: { $0.id == playlistID }),
              isLikedList || summary.isLikedSongsList else { return nil }
        return PlaylistDetail(summary: summary)
    }

    private var isOwnPlaylist: Bool {
        // Another account's playlist is never "own" here, even if creator
        // ids happen to collide across platforms; rename/delete/remove
        // stay hidden until that account is actually active.
        guard !isBrowsingOtherAccount, let userID = account.profile?.userId else { return false }
        return displayedDetail?.creator?.userId == userID
    }

    private var isLikedPlaylist: Bool {
        isLikedList || (displayedDetail?.specialType == 5 && isOwnPlaylist)
    }

    private var isCompact: Bool { phoneLayout.isEnabled }
    private var isOffline: Bool { downloads.network.isKnown && !downloads.network.connected }

    var phoneLayout = PhonePageLayout()
    private var usesPhoneHeader: Bool { phoneLayout.isEnabled }

    private var supportsPlaylistSearch: Bool {
        #if os(iOS)
        return true
        #else
        return false
        #endif
    }

    private var isSearchActive: Bool {
        #if os(iOS)
        return supportsPlaylistSearch && showSearch
        #else
        return false
        #endif
    }

    var body: some View {
        ScrollViewReader { proxy in
            onlineContent
                .panelRefresh(key: "playlist:\(playlistID):\(browseOwnerID ?? "active"):\(account.libraryRevision):\(downloads.network.isKnown):\(downloads.network.connected)") {
                    await loadPlaylist(force: $0)
                }

        }
        .confirmationDialog("删除歌单？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除歌单", role: .destructive) { deletePlaylist() }
            Button("取消", role: .cancel) {}
        } message: { Text("歌单将从当前音乐账户中删除。") }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isSelecting && !selectedIDs.isEmpty {
                batchToolbar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(AppAnimation.spring, value: isSelecting)
        .animation(AppAnimation.spring, value: selectedIDs.isEmpty)
        .sheet(isPresented: $showBatchAddToPlaylist) {
            AddToPlaylistSheet(tracks: selectedTracks)
        }
        .sheet(isPresented: $showPlaylistHealth) {
            PlaylistHealthView(
                playlistID: playlistID,
                playlistName: displayedDetail?.name ?? String(localized: "歌单"),
                tracks: model.tracks,
                totalTrackCount: displayedDetail?.trackCount ?? model.tracks.count,
                privileges: model.privileges,
                isOwnPlaylist: isOwnPlaylist,
                isLikedPlaylist: isLikedPlaylist,
                onRepaired: { Task { await loadPlaylist() } })
        }
        .confirmationDialog("从歌单中删除所选的 \(selectedIDs.count) 首？", isPresented: $confirmBatchDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) { deleteSelectedTracks() }
            Button("取消", role: .cancel) {}
        } message: { Text("所选歌曲将从当前歌单中删除。") }
        .onChange(of: model.tracks.map(\.id)) { ids in
            selectedIDs.formIntersection(ids)
            if ids.isEmpty { isSelecting = false }
        }
        .onChange(of: account.offlineScope) { _ in
            selectedIDs = []
            isSelecting = false
        }
        .alert("改歌单名", isPresented: $showRename) {
            TextField("歌单名称", text: $playlistName)
            Button("保存") { renamePlaylist() }
            Button("取消", role: .cancel) {}
        }
        #if os(iOS)
        .photosPicker(isPresented: $showCoverLibrary, selection: $coverPickerItem, matching: .images)
        .onChange(of: coverPickerItem) { _ in
            guard coverPickerItem != nil else { return }
            // Show the crop sheet at once (one runloop past the picker
            // dismissal, same as the Menu→picker fix); the photo swaps
            // in when its read finishes instead of holding the sheet
            // back until the full-resolution load completes.
            DispatchQueue.main.async { showCoverCrop = true }
            coverLoadTask?.cancel()
            coverLoadTask = Task { await loadPickedCover() }
        }
        .fullScreenCover(isPresented: $showCoverCrop) {
            if let image = pickedCoverImage {
                ImageCropView(image: image) { cropped in
                    confirmCroppedCover(cropped)
                } onCancel: {
                    coverLoadTask?.cancel()
                    coverLoadTask = nil
                    showCoverCrop = false
                    pickedCoverImage = nil
                }
            } else {
                coverLoadingView
            }
        }
        #endif
    }

    private func renamePlaylist() {
        guard !isRenaming, !isDeleting, isOwnPlaylist, !isLikedPlaylist else { return }
        let name = playlistName
        isRenaming = true
        Task {
            defer { isRenaming = false }
            do {
                let verified = try await PlatformMusicAPI.shared.renamePlaylist(id: playlistID, name: name)
                model.detail?.name = verified
                ToastCenter.shared.show("歌单已重命名")
            } catch { ToastCenter.shared.show(error.localizedDescription) }
        }
    }

    /// Tap the cover to open the photo library directly, no menu in
    /// between. Only the owner's own NetEase playlists (the only ones
    /// with a cover-change API) open the picker; unsupported platforms
    /// get the same toast the old tap handler showed; other people's
    /// playlists, favorites and "我喜欢" are not tappable at all.
    /// On macOS there is no picker, so supported platforms have no
    /// tap action.
    private var coverTapAction: (() -> Void)? {
        guard !isBrowsingOtherAccount, isOwnPlaylist, !isLikedPlaylist else { return nil }
        #if os(iOS)
        if account.provider.supportsPlaylistCoverUpdate { return { showCoverLibrary = true } }
        #else
        if account.provider.supportsPlaylistCoverUpdate { return nil }
        #endif
        return { ToastCenter.shared.show(String(localized: "当前平台不支持在 Meowlody 内更换封面，请在官方 App 内修改")) }
    }

    #if os(iOS)
    private func handlePickedCoverImage(_ image: UIImage) {
        pickedCoverImage = image
        showCoverCrop = true
    }

    /// The crop view is the confirmation: using the cropped image uploads it.
    private func confirmCroppedCover(_ cropped: UIImage) {
        let (jpeg, size) = SquarePhotoJPEG.jpeg(cropped, maxEdge: 1024)
        guard let jpeg else {
            ToastCenter.shared.show(String(localized: "读取照片失败"))
            showCoverCrop = false
            pickedCoverImage = nil
            return
        }
        pickedCoverJPEG = jpeg
        pickedCoverSize = size
        showCoverCrop = false
        pickedCoverImage = nil
        Task { await saveCover() }
    }

    /// Placeholder while the picked photo is still being read: the crop
    /// sheet is already up, so the user sees something immediately
    /// instead of staring at the playlist page. Cancel sits below the
    /// spinner so it never lands under the Dynamic Island, and it
    /// cancels the read so a stalled download can't trap the sheet.
    private var coverLoadingView: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 16) {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white)
                Text("正在读取照片…")
                    .foregroundStyle(.white.opacity(0.8))
                Button("取消") {
                    coverLoadTask?.cancel()
                    coverLoadTask = nil
                    showCoverCrop = false
                    pickedCoverImage = nil
                }
                .foregroundStyle(.white)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
        }
    }

    private func loadPickedCover() async {
        guard let item = coverPickerItem else { return }
        // Clear the selection so picking the same photo again re-fires onChange.
        coverPickerItem = nil
        do {
            guard let data = try await item.loadTransferable(type: Data.self),
                  let image = UIImage(data: data) else {
                showCoverCrop = false
                ToastCenter.shared.show(String(localized: "读取照片失败"))
                return
            }
            guard !Task.isCancelled else { return }
            handlePickedCoverImage(image)
        } catch {
            guard !Task.isCancelled else { return }
            showCoverCrop = false
            ToastCenter.shared.show(error.localizedDescription)
        }
    }

    private func saveCover() async {
        guard let jpeg = pickedCoverJPEG, pickedCoverSize > 0, !isUploadingCover else { return }
        isUploadingCover = true
        defer { isUploadingCover = false }
        do {
            let newCoverURL = try await NeteaseAPI.updatePlaylistCover(id: playlistID, imageData: jpeg, imgSize: pickedCoverSize)
            model.detail?.coverImgUrl = newCoverURL
            ToastCenter.shared.show(String(localized: "封面已更新"))
        } catch {
            ToastCenter.shared.show(error.localizedDescription)
        }
    }
    #endif

    private func deletePlaylist() {
        guard !isDeleting, isOwnPlaylist, !isLikedPlaylist else { return }
        isDeleting = true
        Task {
            defer { isDeleting = false }
            do {
                try await NeteaseAPI.deletePlaylist(id: playlistID)
                await account.refreshLibrary()
                ToastCenter.shared.show("歌单已删除")
                if let onDeleted { onDeleted() } else { dismiss() }
            } catch { ToastCenter.shared.show("删除失败：\(error.localizedDescription)") }
        }
    }

    private func loadPlaylist(force: Bool = true) async {
        let key = "\(playlistID):\(account.offlineScope ?? "pending"):\(account.libraryRevision):\(isOffline)"
        guard let ticket = refreshGate.begin(key: key, lifetime: 300, force: force) else { return }
        let allowNetwork = !isOffline
        await model.load(allowNetwork: allowNetwork,
                         summary: browseSummary ?? account.userPlaylists.first { $0.id == playlistID })
        refreshGate.finish(ticket, success: allowNetwork && model.errorMessage == nil && model.detail != nil)
    }

    private var heroCoverTaskKey: String {
        let detail = displayedDetail
        return "\(playlistID)|\(detail?.coverURL ?? "")|\(model.tracks.first?.id ?? 0)|\(model.tracks.count)"
    }

    @ViewBuilder
    private var onlineContent: some View {
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                playlistContents
            }
            .id("playlistTop")
        }
        .loadingCrossfade(model.isLoading)
        .task(id: heroCoverTaskKey) {
            guard let detail = displayedDetail, detail.coverURL == nil else { return }
            let tracks = detail.tracks.isEmpty ? model.tracks : detail.tracks
            guard !tracks.isEmpty else { return }
            let cover = await CoverFallbackResolver.firstPlaylistCoverURLString(tracks: tracks)
            guard !Task.isCancelled, let cover else { return }
            resolvedHeroCover = (detail.id, cover)
        }
        .modifier(DetailArtworkBackground(artworkURL: displayedDetail.flatMap { heroCoverURL($0) }))
        .musicLibraryNavigationTitle(displayedDetail?.name ?? String(localized: "歌单"), enabled: true)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        #endif
    }

    @ViewBuilder
    private var playlistContents: some View {
        if let detail = displayedDetail {
            let filteredTracks = model.loadedScope == modelScope ? model.filteredTracks : []
            collectionHeader(detail)

            #if os(iOS)
            if isSearchActive && !usesPhoneHeader {
                HStack(spacing: Theme.Spacing.tight) {
                    PlaylistSearchField(text: $model.filter, isFocused: $searchFocused)
                    Button("取消") {
                        model.filter = ""
                        searchFocused = false
                        withAnimation(AppAnimation.standard) { showSearch = false }
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, Theme.Spacing.small)
                }
                .frame(height: 52)
                .padding(.horizontal, isCompact ? 8 : Theme.Layout.contentInset - 8)
                .padding(.top, Theme.Spacing.small)
                .transition(.opacity)
            }

            if supportsPlaylistSearch && !model.filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                HStack {
                    Text("找到 \(filteredTracks.count) 首匹配歌曲")
                    if !isSearchActive {
                        Spacer()
                        Button("清空搜索") { model.filter = "" }
                    }
                }
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
                .padding(.horizontal, Theme.Layout.contentInset)

                if filteredTracks.isEmpty && !model.isLoading && !model.isLoadingMore && model.errorMessage == nil {
                    EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲",
                                   subtitle: "试试其他歌名、歌手或专辑")
                        .frame(minHeight: 180)
                }
            }
            #endif

            if !filteredTracks.isEmpty {
                if isSelecting {
                    selectionHeader(tracks: filteredTracks)
                }
                MusicTrackPanel(
                    tracks: filteredTracks,
                    source: detail.playSource,
                    context: .playlist(id: playlistID, name: detail.name),
                    showsLikeButton: !isLikedPlaylist && !isBrowsingOtherAccount,
                    selection: isSelecting ? $selectedIDs : nil,
                    removableFromPlaylistID: isOwnPlaylist ? playlistID : nil,
                    onRemoved: { track in Task { await model.remove(track) } },
                    recommendationContext: recommendationContext,
                    onRecommendationReduced: { model.replaceRecommendation($0, with: $1) },
                    onPlayTrack: isBrowsingOtherAccount ? { track in
                        playFromBrowse(tracks: filteredTracks, startAt: track, detail: detail)
                    } : nil,
                    isBrowseOnly: isBrowsingOtherAccount
                )
            }

            playlistStatus(detail)
        } else if model.isLoading {
            loadingHeader
            MusicLibraryLoadingView()
        } else if isOffline {
            EmptyStateView(icon: "music.note.list", title: "联网后载入歌曲")
                .frame(minHeight: 400)
        } else {
            ErrorStateView(message: model.errorMessage ?? String(localized: "无法加载歌单，请重试")) {
                Task { await loadPlaylist() }
            }
            .frame(minHeight: 400)
        }
        PlayerClearanceSpacer()
    }

    @ViewBuilder
    private func playlistStatus(_ detail: PlaylistDetail) -> some View {
        if model.isLoading || model.isLoadingMore {
            MusicLibraryLoadingView(rowsPerColumn: model.tracks.isEmpty ? 6 : 2)
        } else if model.tracks.isEmpty {
            if let message = model.errorMessage {
                ErrorStateView(message: message) { Task { await loadPlaylist() } }
            } else if detail.trackCount > 0, !isOffline {
                ErrorStateView(message: String(localized: "歌单数据不完整，请重试")) { Task { await loadPlaylist() } }
            } else {
                Text(detail.trackCount == 0 ? String(localized: "歌单暂无歌曲") : String(localized: "联网后载入歌曲"))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Theme.Spacing.largeSection)
            }
        } else if model.tracks.count < detail.trackCount {
            Text("已载入 \(model.tracks.count)/\(detail.trackCount) 首")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, Theme.Layout.contentInset)
        }

        if !model.tracks.isEmpty {
            PanelRefreshFailure(message: model.errorMessage) { Task { await loadPlaylist() } }
                .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    /// 画圈处头像：创建者本人头像。平台歌单转模型时 creator 常只带
    /// 昵称不带头像（灰色占位根因），依次兜底：creator 头像 → 自己的
    /// 歌单用当前账号头像 → 浏览他人账号用那个账号的头像。都拿不到
    /// 才占位，不拿歌手图冒充创建者。
    private func creatorAvatarURL(_ detail: PlaylistDetail) -> String? {
        if let avatar = detail.creator?.avatarUrl, !avatar.isEmpty { return avatar }
        if isOwnPlaylist || isLikedPlaylist, let avatar = account.profile?.avatarUrl,
           !avatar.isEmpty { return avatar }
        if let avatar = browseOwner?.avatarURL, !avatar.isEmpty { return avatar }
        return nil
    }

    /// Dynamic poster only when the poster artwork is the first
    /// track's album cover (no custom playlist cover of its own);
    /// a custom cover keeps its static poster, signature and all.
    /// The poster plays the official dynamic cover of whichever
    /// track's cover is actually displayed (洋洋 2027-01-03: 首歌
    /// 封面大海报已显示但官方动态不生效). The old check compared
    /// the raw coverImgUrl string with the first track's cover, so
    /// a playlist whose stored cover is the first song's cover in a
    /// different size/template form (Apple library playlists) never
    /// matched and stayed static. Match the displayed hero cover
    /// against every loaded track, size-insensitively; a genuinely
    /// custom playlist cover matches no track and stays static.
    private func posterDynamicTrack(_ detail: PlaylistDetail) -> Track? {
        guard let first = detail.firstTrack else { return nil }
        guard let displayed = heroCoverURL(detail) else { return first }
        let target = Self.coverIdentity(displayed)
        let ordered = detail.trackIds.isEmpty ? detail.tracks
            : detail.trackIds.compactMap { ref in detail.tracks.first { $0.id == ref.id } }
        for track in ordered {
            for candidate in [track.album.picUrl,
                              track.platformSong?.coverURL?.absoluteString] {
                if let candidate, Self.coverIdentity(candidate) == target {
                    return track
                }
            }
        }
        // Displayed cover came from the fallback resolver (first
        // resolving track) or the playlist has no cover of its own:
        // the first track's dynamic cover is the poster's.
        if PlaylistCoverSource.firstValid([detail.coverImgUrl]) == nil
            || (resolvedHeroCover?.playlistID == detail.id
                && resolvedHeroCover?.url == displayed) {
            return first
        }
        return nil
    }

    /// Size/template-insensitive cover identity: same image at
    /// 300x300, {w}x{h} or 3000x3000bb is the same cover.
    private static func coverIdentity(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let query = value.firstIndex(of: "?") { value = String(value[..<query]) }
        value = value.replacingOccurrences(of: "{w}x{h}", with: "")
        value = value.replacingOccurrences(of: "{size}", with: "")
        // Apple mzstatic …/3000x3000bb.jpg, NetEase …/123.jpg sizes.
        if let range = value.range(of: #"/[0-9]+x[0-9]+(bb)?\.(jpg|jpeg|png)$"#,
                                   options: .regularExpression) {
            value.removeSubrange(range)
        }
        return value
    }

    /// Own cover first; a coverless playlist （喜爱歌曲/赖猫 detail
    /// hero stayed grey while its rows showed covers) takes the
    /// first track cover that resolves, same completion as the rows.
    private func heroCoverURL(_ detail: PlaylistDetail) -> String? {
        if let cover = detail.coverURL { return cover }
        return resolvedHeroCover?.playlistID == detail.id ? resolvedHeroCover?.url : nil
    }

    private func collectionHeader(_ detail: PlaylistDetail) -> some View {
        PlaylistHeader(
            artworkURL: heroCoverURL(detail),
            title: detail.name,
            subtitle: detail.creator?.nickname ?? browseOwner?.provider.name ?? account.provider.name,
            avatarURL: creatorAvatarURL(detail),
            metadataText: "\(detail.trackCount) 首歌曲 · \(Formatters.playCount(detail.playCount)) 次播放",
            filter: $model.filter, searchFocused: $searchFocused,
            onArtworkTap: coverTapAction,
            artworkMenuAccessibilityLabel: String(localized: "更换封面"),
            dynamicTrack: posterDynamicTrack(detail),
            posterMoreMenu: { AnyView(playlistMoreMenuItems(detail)) }
        ) {
            detailActions(detail)
        }
    }

    private func detailActions(_ detail: PlaylistDetail, horizontalPadding: CGFloat? = nil) -> some View {
        PlaylistPrimaryActions(
            // A playlist in the browsed account's library is saved there by definition.
            isSaved: detail.subscribed || isOwnPlaylist || isBrowsingOtherAccount,
            canSave: canSubscribe(detail),
            canPlay: !playable.isEmpty,
            isSaving: isSubscribing,
            onToggleSaved: { toggleSubscribe(detail) },
            onPlayAll: {
                if isBrowsingOtherAccount {
                    playFromBrowse(tracks: playable, startAt: nil, detail: detail)
                } else {
                    player.play(tracks: playable, source: detail.playSource,
                                context: .playlist(id: playlistID, name: detail.name))
                }
            },
            showsMoreButton: !usesPhoneHeader,
            horizontalPadding: horizontalPadding
        ) {
            playlistMoreMenu(detail)
        }
    }
    /// Menu items shared by the poster "…" (phone) and the action-row
    /// "…" (wide header). The sheet stays on the wrapper below; on the
    /// phone the wrapper is still mounted (hidden more button) so the
    /// 简介 sheet presentation keeps working from the poster menu.
    @ViewBuilder
    private func playlistMoreMenuItems(_ detail: PlaylistDetail) -> some View {
                if let description = detail.description, !description.isEmpty {
                    Button { showFullDescription = true } label: {
                        Label("歌单简介", systemImage: "text.alignleft")
                    }
                }
                if isLikedPlaylist, !isBrowsingOtherAccount {
                    Button(action: startHeartbeat) { Label("心动", image: "HeartPulse") }
                        .disabled(playable.isEmpty)
                }
            if isOwnPlaylist, !isLikedPlaylist, account.provider.supportsPlaylistRename {
                Button {
                    playlistName = detail.name
                    showRename = true
                } label: {
                    Label("改歌单名", systemImage: "pencil")
                }
                .disabled(isRenaming || isDeleting)
            }
            if isOwnPlaylist, !isLikedPlaylist, account.provider.supports(.playlistDeletion) {
                Button(role: .destructive) { confirmDelete = true } label: {
                    Label("删除歌单", systemImage: "trash")
                }
                .disabled(isDeleting)
            }
            if !isBrowsingOtherAccount {
            Button {
                withAnimation(AppAnimation.spring) {
                    selectedIDs = []
                    isSelecting = true
                }
            } label: {
                Label("选择歌曲", systemImage: "checkmark.circle")
            }
            .disabled(playable.isEmpty)
            }
            Menu {
                Picker("排序方式", selection: $model.sortOrder) {
                    ForEach(PlaylistTrackSort.allCases, id: \.self) { order in
                        Text(LocalizedStringKey(order.rawValue)).tag(order)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: { Label("排序方式", systemImage: "arrow.up.arrow.down") }
            if !isBrowsingOtherAccount {
            DownloadCollectionButton(tracks: model.tracks, owner: "playlist:\(playlistID)", name: detail.name,
                                     enabled: model.canDownloadAll, menuPresentation: true)
            }
            if !isBrowsingOtherAccount {
                Button {
                    showPlaylistHealth = true
                } label: {
                    Label("歌单体检", systemImage: "stethoscope")
                }
                .disabled(model.tracks.isEmpty || model.isLoading)
            }
    }

    private func playlistMoreMenu(_ detail: PlaylistDetail) -> some View {
        Menu {
            playlistMoreMenuItems(detail)
        } label: {
            PlaylistMoreLabel()
        }
        .sheet(isPresented: $showFullDescription) {
            ScenePreservingScrollView {
                Text(detail.description ?? "")
                    .padding(Theme.Spacing.page)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            #if os(iOS)
            .presentationDetents([.medium, .large])
            #endif
        }
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("playlistMoreActions")
    }

    /// Gray tracks resolve from other sources, so every track is playable.
    private var playable: [Track] { model.orderedTracks }

    /// Selected tracks in list order (the Set itself has no order).
    private var selectedTracks: [Track] {
        let ids = selectedIDs
        let tracks = model.loadedScope == modelScope ? model.filteredTracks : []
        return tracks.filter { ids.contains($0.id) }
    }

    private var canBatchDownload: Bool {
        account.provider.supportsDownloads
            && !selectedTracks.contains(where: { $0.platformSong?.kugouCloud != nil })
    }

    /// "全选" row at the top of the song list while selecting, with a red
    /// "完成" button to leave selection mode.
    private func selectionHeader(tracks: [Track]) -> some View {
        let ids = Set(tracks.map(\.id))
        let allSelected = !ids.isEmpty && ids.isSubset(of: selectedIDs)
        return HStack(spacing: Theme.Spacing.control) {
            Button {
                withAnimation(AppAnimation.spring) {
                    selectedIDs = allSelected ? [] : ids
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: allSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 20))
                        .foregroundStyle(allSelected ? Theme.accent : Color.secondary)
                    Text(allSelected ? String(localized: "取消全选") : String(localized: "全选"))
                        .font(Theme.Typography.body.weight(.medium))
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("select-all-playlist")
            Text("已选择 \(selectedIDs.count) 首")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button(String(localized: "完成")) {
                withAnimation(AppAnimation.spring) {
                    selectedIDs = []
                    isSelecting = false
                }
            }
            .buttonStyle(.plain)
            .font(Theme.Typography.body.weight(.semibold))
            .foregroundStyle(.red)
            .accessibilityIdentifier("finish-selecting-playlist")
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    /// Bottom batch-action bar. It slides in with a spring once at least one
    /// song is selected, and slides back out when the selection empties.
    private var batchToolbar: some View {
        HStack(spacing: 0) {
            batchToolbarButton("下一首播放", systemImage: "text.badge.plus") {
                player.addToPlayNext(selectedTracks)
            }
            if account.provider.supports(.playlistTrackAddition) {
                batchToolbarButton("收藏到歌单", systemImage: "folder.badge.plus") {
                    showBatchAddToPlaylist = true
                }
            }
            if canBatchDownload {
                batchToolbarButton("下载", systemImage: "arrow.down.circle") {
                    downloadSelectedTracks()
                }
            }
            if isOwnPlaylist {
                batchToolbarButton("删除", systemImage: "trash", destructive: true) {
                    confirmBatchDelete = true
                }
            }
        }
        .padding(.vertical, 10)
        .modifier(FloatingGlassSurface(shape: RoundedRectangle(cornerRadius: 18, style: .continuous)))
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.bottom, 8)
    }

    private func batchToolbarButton(_ title: LocalizedStringKey, systemImage: String,
                                    destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 20))
                Text(title)
                    .font(.system(size: 12))
            }
            .frame(maxWidth: .infinity)
            .foregroundStyle(destructive ? .red : .primary)
        }
        .buttonStyle(.plain)
        .disabled(selectedIDs.isEmpty)
    }

    private func downloadSelectedTracks() {
        let tracks = selectedTracks
        guard !tracks.isEmpty else { return }
        guard account.isLoggedIn else { openLogin(); return }
        MeteredDownloadCenter.shared.request(bulk: true, count: tracks.count, network: downloads.network) { metered in
            Task { [scope = downloads.accountScope] in
                guard downloads.accountScope == scope else { return }
                await downloads.enqueue(tracks: tracks, owner: "playlist:\(playlistID)",
                                        name: displayedDetail?.name,
                                        quality: settings.audioQuality.rawValue, allowsMetered: metered)
            }
        }
    }

    private func deleteSelectedTracks() {
        let tracks = selectedTracks
        guard !tracks.isEmpty, !isBatchDeleting, isOwnPlaylist else { return }
        isBatchDeleting = true
        Task {
            defer { isBatchDeleting = false }
            do {
                try await NeteaseAPI.playlistTracks(op: "del", playlistID: playlistID, trackIDs: tracks.map(\.id))
                for track in tracks { await model.remove(track) }
                selectedIDs = []
                withAnimation(AppAnimation.spring) { isSelecting = false }
                ToastCenter.shared.show("已删除 \(tracks.count) 首")
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    /// The one moment browsing switches accounts: a song is actually
    /// played. The switch replaces the current track synchronously, so
    /// the mini player goes straight to the new song and never empties.
    private func playFromBrowse(tracks: [Track], startAt track: Track?, detail: PlaylistDetail) {
        guard !tracks.isEmpty else { return }
        let source = detail.playSource
        let context = PlayContext.playlist(id: playlistID, name: detail.name)
        // Owner gone: the player still switches to the song's platform
        // automatically (saved account there, else guest) instead of
        // asking the user to switch or log in first.
        guard let owner = browseOwner else {
            player.play(tracks: tracks, source: source, startAt: track, context: context)
            return
        }
        Task {
            do {
                try await accountManager.select(owner) {
                    player.play(tracks: tracks, source: source, startAt: track, context: context)
                }
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func startHeartbeat() {
        Task {
            guard let seed = playable.randomElement() else { return }
            do {
                let tracks = try await NeteaseAPI.intelligenceList(songID: seed.id, playlistID: playlistID)
                guard !tracks.isEmpty else {
                    ToastCenter.shared.show(String(localized: "心动模式暂时不可用"))
                    return
                }
                player.play(tracks: tracks, source: .playlist(playlistID), context: .heartbeat)
                ToastCenter.shared.show(String(localized: "已开启心动模式"))
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func canSubscribe(_ detail: PlaylistDetail) -> Bool {
        !isBrowsingOtherAccount &&
        account.provider.supports(.playlistSubscriptions) && account.isLoggedIn && !isOwnPlaylist && !PlatformMusicAPI.shared.isQQRadio(detail.id) &&
            (account.provider != .qishui || (detail.qishuiFeed == nil && detail.specialType != 5 &&
                !PlatformMusicAPI.shared.isQishuiChart(detail.id))) &&
            (account.provider != .bodian || PlatformMusicAPI.shared.isBodianCollectible(detail.id))
    }

    private func toggleSubscribe(_ detail: PlaylistDetail) {
        guard !isSubscribing, canSubscribe(detail) else { return }
        let binding = MusicProviderContext.shared.authenticationKey
        let target = !detail.subscribed
        isSubscribing = true
        Task {
            defer { isSubscribing = false }
            do {
                try await NeteaseAPI.subscribePlaylist(id: detail.id, subscribe: target)
                guard binding == MusicProviderContext.shared.authenticationKey else { return }
                model.detail?.subscribed = target
                await account.refreshLibrary()
            } catch {
                guard binding == MusicProviderContext.shared.authenticationKey else { return }
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private var loadingHeader: some View {
        MusicLibraryHeaderSkeleton()
    }
}
