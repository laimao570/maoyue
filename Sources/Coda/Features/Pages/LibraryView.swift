import SwiftUI
#if os(iOS)
import PhotosUI
import UIKit
#endif

// The same library page is used by phone tabs and compact windows.

struct LibraryView: View {
    @Binding var showLogin: Bool
    @Environment(\.openDestination) private var openDestination
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var accountManager = MusicAccountManager.shared
    @ObservedObject private var listeningStore = ListeningHistoryStore.shared
    /// Playlists cached per saved account (real data captured while that
    /// account was active) so every logged-in platform's playlists can
    /// show on the home page at once, not just the current platform's.
    @State private var cachedPlaylists: [String: [PlaylistSummary]] = LibraryView.loadCachedPlaylists()
    @State private var showSettings = false
    @State private var showNewPlaylist = false
    @State private var newPlaylistName = ""
    @State private var nicknameDraft = ""
    @State private var showNicknameAlert = false
    @State private var isSavingNickname = false
    #if os(iOS)
    @State private var showAvatarLibrary = false
    @State private var avatarPickerItem: PhotosPickerItem?
    @State private var pickedAvatarImage: UIImage?
    @State private var showAvatarCrop = false
    @State private var pickedAvatarJPEG: Data?
    @State private var pickedAvatarSize = 0
    @State private var isUploadingAvatar = false
    @State private var avatarLoadTask: Task<Void, Never>?
    #endif
    @State private var followListKind: ProfileFollowListView.Kind?
    /// Follow/fan counts for the own profile on QQ / Qishui (from each
    /// platform's own profile API). NetEase reads them from `profileDetail`
    /// instead; Kugou / Bodian have no verified follow/fan API, so this
    /// stays nil and the header shows the playlist count only.
    @State private var socialStats: ProfileSocialStats?
    /// Continuous centre of the account arc carousel, in account
    /// index units (fractional while dragging). Nil until first
    /// layout, when it snaps to the selected account.
    @State private var carouselPosition: Double?
    @State private var carouselDragStart: Double?
    @State private var carouselDidDrag = false
    @State private var carouselHapticIndex: Int?
    @State private var carouselPreviewIndex: Int?
    @StateObject private var profileDetail = PanelResource<NeteaseAPI.UserDetailResponse?>(nil)

    var phoneLayout = PhonePageLayout()
    private var isPhone: Bool { phoneLayout.isEnabled }

    private var phoneCreatedPlaylists: [PlaylistSummary] {
        guard let liked = account.likedSongsPlaylist else { return account.createdPlaylists }
        return [liked] + account.createdPlaylists.filter { $0.id != liked.id }
    }

    var body: some View {
        Group {
            if isPhone {
                phonePage
                    .alert("编辑用户名", isPresented: $showNicknameAlert) {
                        TextField("昵称", text: $nicknameDraft)
                            .onChange(of: nicknameDraft) { value in
                                if value.count > 30 { nicknameDraft = String(value.prefix(30)) }
                            }
                        Button("保存") { Task { await saveNickname() } }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("最多 30 个字符，保存后网易云上的名字也会同步更新。")
                    }
                #if os(iOS)
                    .photosPicker(isPresented: $showAvatarLibrary, selection: $avatarPickerItem, matching: .images)
                    .onChange(of: avatarPickerItem) { _ in
                        guard avatarPickerItem != nil else { return }
                        // Show the crop sheet at once (one runloop past the
                        // picker dismissal, same as the Menu→picker fix);
                        // the photo swaps in when its read finishes instead
                        // of holding the sheet back until the full-resolution
                        // load completes.
                        DispatchQueue.main.async { showAvatarCrop = true }
                        avatarLoadTask?.cancel()
                        avatarLoadTask = Task { await loadPickedAvatar() }
                    }
                    .fullScreenCover(isPresented: $showAvatarCrop) {
                        if let image = pickedAvatarImage {
                            ImageCropView(image: image) { cropped in
                                confirmCroppedAvatar(cropped)
                            } onCancel: {
                                avatarLoadTask?.cancel()
                                avatarLoadTask = nil
                                showAvatarCrop = false
                                pickedAvatarImage = nil
                            }
                        } else {
                            avatarLoadingView
                        }
                    }
                #endif
            } else {
                tabletPage
            }
        }
        .textCase(nil)
        .appRootNavigationTitle(String(localized: "我的"))
        .panelRefresh(key: "ios-library:\(account.sessionRevision):\(account.libraryRevision):\(SidebarResources.playbackRevision)") { force in
            guard account.provider.supports(.profileStatistics), let uid = account.authenticatedAccountID else {
                profileDetail.reset()
                socialStats = nil
                await account.refreshLibrary(force: force)
                if account.provider.supports(.collectionArtists) { await account.refreshSublists(force: force) }
                // Follow/fan counts for the platforms that expose them.
                // A failure (or no counts) leaves nil, and the header
                // falls back to the playlist count only.
                switch account.provider {
                case .qq: socialStats = try? await QQMusicAPI.shared.profileHomepageStats()
                case .qishui: socialStats = try? await QishuiMusicAPI.shared.socialStats()
                default: break
                }
                return
            }
            socialStats = nil
            await profileDetail.load(lifetime: 60,
                                     key: "\(account.libraryRevision):\(SidebarResources.playbackRevision)",
                                     force: force) {
                try await NeteaseAPI.userDetail(uid: uid)
            }
            if isPhone {
                await account.refreshSublists(force: force)
            }
        }
        .sheet(item: $followListKind) { kind in
            switch account.provider {
            case .netease:
                if let uid = account.authenticatedAccountID {
                    ProfileFollowListView(kind: kind, source: .netease(uid: uid))
                }
            case .qq:
                // QQ follow/fan list, keyed by the account id the QQ API
                // calls use (QQ uin, or wxuin for a WeChat login).
                ProfileFollowListView(kind: kind, source: .qq(uin: QQMusicAuth.shared.playlistUin))
            default:
                EmptyView()
            }
        }
        .toolbar {
            // Phone 我的 has no top-right actions （洋洋 2026-12-31):
            // 设置 is a tab now, 识曲 stays in 搜索， 最近 keeps its black
            // capsule in the page. Compact windows keep both buttons.
            #if os(iOS)
            if UIDevice.current.userInterfaceIdiom != .phone {
                if account.provider == .netease {
                    ToolbarItem(placement: .primaryAction) {
                        NavigationLink(value: Destination.songRecognition) {
                            Image(systemName: "waveform")
                        }
                        .accessibilityLabel("听歌识曲")
                        .accessibilityHint("识别正在播放的歌曲")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("设置")
                }
            }
            #else
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("设置")
            }
            #endif
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                SettingsView()
                    .navigationTitle("设置")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") {
                                showSettings = false
                            }
                        }
                    }
            }
            .environment(\.openDestination, { destination in
                showSettings = false
                openDestination(destination)
            })
        }
        .alert("新建歌单", isPresented: $showNewPlaylist) {
            TextField("歌单名称", text: $newPlaylistName)
            Button("创建") {
                let name = newPlaylistName.trimmingCharacters(in: .whitespaces)
                newPlaylistName = ""
                guard !name.isEmpty else { return }
                Task {
                    do {
                        try await NeteaseAPI.createPlaylist(name: name, isPrivate: false)
                        await account.refreshLibrary()
                        ToastCenter.shared.show(String(localized: "歌单已创建"))
                    } catch {
                        ToastCenter.shared.show(error.localizedDescription)
                    }
                }
            }
            Button("取消", role: .cancel) { newPlaylistName = "" }
        }
    }

    private var phonePage: some View {
        ProfileDetailPage() {
            if account.provider.supports(.accountSync) { SyncedLoginButtons() }
            if !accountManager.accounts.isEmpty {
                homeAccountHeader
            } else if let profile = account.profile {
                PlaylistDetailHero(
                    artworkURL: profile.avatarUrl,
                    title: profile.nickname,
                    subtitle: profileSubtitle,
                    avatarURL: nil,
                    metadataText: profileMetadata,
                    circularArtwork: true, showsAvatar: false,
                    artworkSize: 120,
                    onArtworkTap: avatarTapAction,
                    onTitleTap: { openNicknameEdit() },
                    artworkMenuAccessibilityLabel: String(localized: "编辑头像"),
                    metadataSegments: profileMetadataSegments
                ) {
                    profileActions
                }
            } else {
                PlaylistDetailHero(artworkURL: nil, title: String(localized: "我的"),
                                        subtitle: String(localized: "登录\(account.provider.name)"), avatarURL: nil,
                                        metadataText: String(localized: "同步我喜欢的音乐、歌单与收藏"),
                                        circularArtwork: true, showsAvatar: false) {
                    VStack(spacing: 16) {
                        Button("登录\(account.provider.name)") { showLogin = true }
                        profileActions
                    }
                }
            }
            // 跨平台自建歌单不绑账号，没登录也能建、也能加歌。
            CrossPlaylistsSection()
            if account.hasAuthCookie || !accountManager.accounts.isEmpty {
                // 我的歌单: level-1 entry styled exactly like 收藏的歌单
                // below; tapping the header opens the secondary page with
                // every account's playlists grouped by account. The shelf
                // previews the total card + first playlists. Browsing
                // never switches accounts or stops playback.
                HStack(spacing: 8) {
                    SectionHeader(title: "我的歌单", action: {
                        openDestination(.librarySection(.myPlaylists))
                    })
                    Spacer()
                    Button { showNewPlaylist = true } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("新建歌单")
                    .disabled(!account.provider.supports(.playlistCreation))
                }
                .padding(.horizontal, 16)
                if allPlaylistEntries.isEmpty {
                    emptyNote("暂无歌单，切换到该账号后自动同步").padding(.horizontal, 16)
                } else {
                    ProfileDetailCoverShelf(itemCount: allPlaylistEntries.count + 1,
                                            resetKey: stableTotalEntries.first?.playlist.id) { visibleCount in
                        Button {
                            openDestination(.allPlaylistsTotal(stableTotalEntries))
                        } label: {
                            CoverCardBody(coverURL: stableTotalEntries.first { $0.playlist.coverURL?.isEmpty == false }?.playlist.coverURL?.resizedImageURL(640),
                                          title: "全部歌单总和",
                                          subtitle: "\(stableTotalEntries.count) 个歌单合并去重",
                                          reservesTitleSpace: true)
                        }
                        .buttonStyle(.interactiveCard)
                        ForEach(Array(allPlaylistEntries.prefix(max(0, visibleCount - 1)).enumerated()),
                                id: \.offset) { _, entry in
                            Button {
                                if entry.ownerID == accountManager.currentID {
                                    openDestination(.playlist(entry.playlist.id))
                                } else {
                                    openDestination(.playlistBrowse(entry.playlist, ownerID: entry.ownerID))
                                }
                            } label: {
                                PlaylistCoverCard(playlist: entry.playlist,
                                                  subtitle: "\(entry.provider.name) · \(entry.playlist.trackCount) 首")
                            }
                            .buttonStyle(.interactiveCard)
                        }
                    }
                    .padding(.vertical, 8)
                }
                if account.provider.supports(.playlistSubscriptions) || !account.subscribedPlaylists.isEmpty {
                    SectionHeader(title: "收藏的歌单", action: {
                        openDestination(.librarySection(.subscribedPlaylists))
                    }).padding(.horizontal, 16)
                    if account.subscribedPlaylists.isEmpty {
                        emptyNote("暂无收藏歌单").padding(.horizontal, 16)
                    } else {
                    ProfileDetailCoverShelf(itemCount: account.subscribedPlaylists.count, resetKey: account.subscribedPlaylists.first?.id) { visibleCount in
                        ForEach(account.subscribedPlaylists.prefix(visibleCount)) { playlist in
                            NavigationLink(value: Destination.playlist(playlist.id)) {
                                PlaylistCoverCard(playlist: playlist, subtitle: "\(playlist.trackCount) 首")
                            }
                            .buttonStyle(.interactiveCard)
                        }
                    }
                    }
                }
                if account.provider.supports(.collectionAlbums) || !account.likedAlbums.isEmpty {
                    SectionHeader(title: "收藏的专辑", action: {
                        openDestination(.librarySection(.albums))
                    }).padding(.horizontal, 16)
                    if account.likedAlbums.isEmpty {
                        emptyNote(collectionEmptyMessage("还没有收藏专辑")).padding(.horizontal, 16)
                    } else {
                    ProfileDetailCoverShelf(itemCount: account.likedAlbums.count, resetKey: account.likedAlbums.first?.id) { visibleCount in
                        ForEach(account.likedAlbums.prefix(visibleCount)) { album in
                            NavigationLink(value: Destination.album(album.id)) {
                                CoverCardBody(coverURL: album.picUrl?.resizedImageURL(640),
                                              title: album.name, subtitle: album.artistName)
                            }
                            .buttonStyle(.interactiveCard)
                        }
                    }
                    }
                }
                if account.provider.supports(.collectionArtists) || !account.likedArtists.isEmpty {
                    SectionHeader(title: "收藏的歌手", action: {
                        openDestination(.librarySection(.artists))
                    }).padding(.horizontal, 16)
                    if account.likedArtists.isEmpty {
                        emptyNote(collectionEmptyMessage("还没有收藏歌手")).padding(.horizontal, 16)
                    } else {
                    ProfileDetailCoverShelf(itemCount: account.likedArtists.count, resetKey: account.likedArtists.first?.id) { visibleCount in
                        ForEach(account.likedArtists.prefix(visibleCount)) { artist in
                            NavigationLink(value: Destination.artist(artist.id)) {
                                ProfileDetailArtistCardBody(artist: artist)
                            }
                            .buttonStyle(.interactiveCard)
                        }
                    }
                    }
                }
            }
            maoyueFeatures
            PlayerClearanceSpacer()
        }
    }



    // MARK: - Home account header (avatar row + all-platform playlists)

    private var orderedHomeAccounts: [MusicAccount] {
        let current = accountManager.currentID
        return accountManager.accounts.sorted {
            ($0.id == current ? 0 : 1) < ($1.id == current ? 0 : 1)
        }
    }

    /// 全部歌单总和 snapshot: stable order/cover/count regardless of
    /// which account is selected, so switching accounts does not
    /// refresh the total card. Preview cards after it may follow
    /// the current account.
    private var stableTotalEntries: [AllPlaylistEntry] {
        AllPlaylistsTotalCache.stable(allPlaylistEntries)
    }

    /// Every logged-in account's playlists in one list, current first.
    private var allPlaylistEntries: [AllPlaylistEntry] {
        orderedHomeAccounts.flatMap { item in
            homePlaylists(for: item).map {
                AllPlaylistEntry(playlist: $0, ownerID: item.id, provider: item.provider)
            }
        }
    }

    /// Avatar-row order: selected in the middle, the rest
    /// alternating left/right (inner pair first, then outer),
    /// so five accounts read as two — main — two.
    private var centeredHomeAccounts: [MusicAccount] {
        let all = accountManager.accounts
        guard let main = all.first(where: { $0.id == accountManager.currentID })
                ?? all.first else { return all }
        let others = all.filter { $0.id != main.id }
        var left: [MusicAccount] = []
        var right: [MusicAccount] = []
        for (index, item) in others.enumerated() {
            if index % 2 == 0 { left.append(item) } else { right.append(item) }
        }
        return left.reversed() + [main] + right
    }

    /// Carousel entries: every logged-in account plus the three newer
    /// platforms （酷我 / 哔哩哔哩 / Apple Music） as guest entries
    /// when they have no saved account, so guest browsing stays on the
    /// home orbit exactly as before they gained logins (洋洋 2026-12-30).
    /// Guest entries are never persisted.
    private var carouselItems: [MusicAccount] {
        var items = accountManager.accounts
        for provider in MusicProvider.allCases
        where [.kuwo, .bilibili, .apple].contains(provider) {
            if !items.contains(where: { $0.provider == provider }) {
                items.append(MusicAccount(id: "guest:\(provider.rawValue)",
                                          provider: provider, userID: "",
                                          nickname: "游客", credentials: [:]))
            }
        }
        return items
    }

    private func isGuestItem(_ item: MusicAccount) -> Bool {
        item.id.hasPrefix("guest:")
    }

    private var selectedHomeAccount: MusicAccount? {
        if let guest = carouselItems.first(where: {
            isGuestItem($0) && accountManager.isBrowsingAsGuest($0.provider)
        }) { return guest }
        return accountManager.accounts.first { $0.id == accountManager.currentID }
            ?? carouselItems.first
    }

    private func homePlaylists(for item: MusicAccount) -> [PlaylistSummary] {
        if item.id == accountManager.currentID {
            var seen = Set<Int>()
            let live = (phoneCreatedPlaylists + account.subscribedPlaylists)
                .filter { seen.insert($0.id).inserted }
            // Right after switching, the new account's library is
            // still loading and live is empty; keep showing its
            // cached playlists instead of the total collapsing
            // and refreshing a moment later.
            if live.isEmpty, let cached = cachedPlaylists[item.id], !cached.isEmpty {
                return cached
            }
            return live
        }
        return cachedPlaylists[item.id] ?? []
    }

    private static let playlistCacheKey = "library.homePlaylists.v1"

    private static func loadCachedPlaylists() -> [String: [PlaylistSummary]] {
        guard let data = UserDefaults.standard.data(forKey: playlistCacheKey),
              let decoded = try? JSONDecoder().decode([String: [PlaylistSummary]].self, from: data)
        else { return [:] }
        return decoded
    }

    /// Capture the active account's real playlists so its section stays
    /// visible after switching to another platform.
    private func cacheCurrentPlaylists() {
        // Drop caches of removed accounts so their playlists cannot
        // resurface as ghosts if the same account is added back later.
        let knownIDs = Set(accountManager.accounts.map(\.id))
        var pruned = cachedPlaylists.filter { knownIDs.contains($0.key) }
        guard let id = accountManager.currentID, account.isLoggedIn else {
            if pruned != cachedPlaylists {
                cachedPlaylists = pruned
                if let data = try? JSONEncoder().encode(cachedPlaylists) {
                    UserDefaults.standard.set(data, forKey: Self.playlistCacheKey)
                }
            }
            return
        }
        var seen = Set<Int>()
        let playlists = (phoneCreatedPlaylists + account.subscribedPlaylists)
            .filter { seen.insert($0.id).inserted }
        // An empty list only clears the cache once bootstrap finished:
        // before that it just means "not loaded yet", but afterwards a
        // user who deleted every playlist must not keep ghost cards.
        if playlists.isEmpty && !account.isBootstrapped {
            if pruned != cachedPlaylists {
                cachedPlaylists = pruned
                if let data = try? JSONEncoder().encode(cachedPlaylists) {
                    UserDefaults.standard.set(data, forKey: Self.playlistCacheKey)
                }
            }
            return
        }
        pruned[id] = playlists
        guard pruned != cachedPlaylists else { return }
        cachedPlaylists = pruned
        if let data = try? JSONEncoder().encode(cachedPlaylists) {
            UserDefaults.standard.set(data, forKey: Self.playlistCacheKey)
        }
    }

    /// Same per-account album/artist cache the collections page reads.
    /// It used to be written only when the user opened that page while
    /// the account was active, so switching away first left the other
    /// account's grouped albums/artists empty.
    private func cacheCurrentCollections() {
        guard let id = accountManager.currentID, account.isLoggedIn,
              account.isBootstrapped, account.sublistsError == nil else { return }
        let knownIDs = Set(accountManager.accounts.map(\.id))
        var albums = AccountCollectionCache.load("library.homeAlbums.v1") as [String: [CachedAlbum]]
        var artists = AccountCollectionCache.load("library.homeArtists.v1") as [String: [CachedArtist]]
        albums = albums.filter { knownIDs.contains($0.key) }
        artists = artists.filter { knownIDs.contains($0.key) }
        albums[id] = account.likedAlbums.map {
            CachedAlbum(id: $0.id, name: $0.name, picUrl: $0.picUrl, artistName: $0.artistName)
        }
        artists[id] = account.likedArtists.map {
            CachedArtist(id: $0.id, name: $0.name, picUrl: $0.picUrl)
        }
        AccountCollectionCache.save(albums, key: "library.homeAlbums.v1")
        AccountCollectionCache.save(artists, key: "library.homeArtists.v1")
    }

    private func platformBadge(_ provider: MusicProvider, size: CGFloat) -> some View {
        let text: String = switch provider {
        case .netease: "云"
        case .qq: "Q"
        case .kugou: "K"
        case .qishui: "汽"
        case .bodian: "波"
        case .kuwo: "我"
        case .bilibili: "B"
        case .apple: "A"
        }
        let color = platformColor(provider)
        return Group {
            if provider == .apple {
                // Same Apple Music mark as the account card avatar:
                // MusicKit gives no avatar, so the note on the pink-red
                // gradient is the identity on every surface.
                Image(systemName: "music.note")
                    .font(.system(size: size * 0.52, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(LinearGradient(
                        colors: [color, Color(red: 0.99, green: 0.36, blue: 0.55)],
                        startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle())
            } else {
                Text(text)
                    .font(.system(size: size * 0.52, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(color, in: Circle())
            }
        }
        .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
    }

    private var homeAccountHeader: some View {
        VStack(spacing: 10) {
            // 3D elliptical orbit carousel: every logged-in account
            // rides one continuous rotation angle (see carouselArc).
            // Tapping or dragging rotates it; switching never stops
            // playback and never touches playlists.
            carouselArc
            if let selected = previewHomeAccount ?? selectedHomeAccount {
                HStack(spacing: 6) {
                    Circle()
                        .fill(platformColor(selected.provider))
                        .frame(width: 7, height: 7)
                    Text(selected.provider.name)
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1)
                    if carouselPreviewIndex != nil && selected.id != accountManager.currentID {
                        Text("预览")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(platformColor(selected.provider))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(platformColor(selected.provider).opacity(0.12), in: Capsule())
                    }
                }
                // Light glass info card.
                VStack(spacing: 3) {
                    HStack(spacing: 7) {
                        Text(selected.nickname)
                            .font(.title2.weight(.bold))
                            .lineLimit(1)
                        if !isGuestItem(selected) {
                            MembershipBadge(
                                title: accountManager.membershipTitle(for: selected),
                                provider: selected.provider,
                                isMember: selected.membership?.membership.isMember == true)
                        }
                    }
                    Text(isGuestItem(selected) ? "游客可用 · 搜索播放" : profileMetadata)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if !isGuestItem(selected) {
                        // 登录有效/会员类型/最近验证；失效或久未验证只轻提示，不弹窗。
                        Text(accountStatusLine(selected))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if let notice = accountManager.accountNotice(for: selected) {
                            Label(notice, systemImage: "exclamationmark.circle")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(accountManager.validity(for: selected) == .invalid
                                                 ? Color.red : Color.orange)
                                .lineLimit(1)
                        }
                    }
                    platformShareBar
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .padding(.horizontal, 14)
                .liquidGlass(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(platformColor(selected.provider).opacity(0.16), lineWidth: 1))
                .shadow(color: platformColor(selected.provider).opacity(0.13), radius: 14, y: 6)
                .padding(.horizontal, 16)
                .animation(.easeInOut(duration: 0.25), value: selected.id)
            }
            profileActions
                .padding(.horizontal, 16)
        }
        .padding(.top, 0)
        .task { await accountManager.refreshMemberships() }
        .onAppear { cacheCurrentPlaylists() }
        .onChange(of: account.libraryRevision) { _ in cacheCurrentPlaylists() }
        // NetEase library refreshes and playlist creation update
        // userPlaylists without bumping libraryRevision; without this
        // the per-account cache stayed at the launch snapshot.
        .onChange(of: account.userPlaylists) { _ in cacheCurrentPlaylists() }
        .onChange(of: account.likedAlbums) { _ in cacheCurrentCollections() }
        .onChange(of: account.likedArtists) { _ in cacheCurrentCollections() }
        .onChange(of: accountManager.currentID) { _ in cacheCurrentPlaylists() }
        .onChange(of: accountManager.accounts.map(\.id)) { _ in cacheCurrentPlaylists() }
    }


    /// 登录状态 · 最近验证时间。拿不到到期日就不编，只报真实验证时刻。
    private func accountStatusLine(_ item: MusicAccount) -> String {
        var parts = ["登录\(accountManager.validity(for: item).rawValue)"]
        if let verifiedAt = accountManager.lastVerifiedAt(for: item) {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "zh_CN")
            formatter.dateFormat = "M月d日 HH:mm"
            parts.append("最近验证 \(formatter.string(from: verifiedAt))")
        } else {
            parts.append("尚未验证")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - 3D elliptical orbit carousel

    /// Platform brand colours driving the badge,
    /// orbit arc and indicator.
    private func platformColor(_ provider: MusicProvider) -> Color {
        switch provider {
        case .netease: Color(red: 0.902, green: 0.000, blue: 0.149)   // #e60026
        case .qq: Color(red: 0.071, green: 0.718, blue: 0.420)        // #12b76a
        case .qishui: Color(red: 0.976, green: 0.451, blue: 0.086)    // #f97316
        case .kugou: Color(red: 0.055, green: 0.647, blue: 0.914)     // #0ea5e9
        case .bodian: Color(red: 0.545, green: 0.361, blue: 0.965)    // #8b5cf6
        case .kuwo: Color(red: 1.000, green: 0.478, blue: 0.094)      // #FF7A18
        case .bilibili: Color(red: 0.984, green: 0.447, blue: 0.600)  // #FB7299
        case .apple: Color(red: 0.98, green: 0.18, blue: 0.28)       // Apple Music pink-red
        }
    }

    private func platformShortName(_ provider: MusicProvider) -> String {
        switch provider {
        case .netease: "网易云"
        case .qq: "QQ"
        case .kugou: "酷狗"
        case .qishui: "汽水"
        case .bodian: "波点"
        case .kuwo: "酷我"
        case .bilibili: "哔哩"
        case .apple: "Apple"
        }
    }

    private func platformShareText(_ share: Double) -> String {
        let percent = Int((share * 100).rounded())
        return percent == 0 && share > 0 ? "<1%" : "\(percent)%"
    }

    /// Signed circular distance from `position` to account `index`,
    /// in account slots; the shortest arc, so taps never spin the
    /// long way round.
    private func carouselDelta(index: Int, position: Double, count: Int) -> Double {
        guard count > 0 else { return 0 }
        var delta = (Double(index) - position).truncatingRemainder(dividingBy: Double(count))
        if delta > Double(count) / 2 { delta -= Double(count) }
        if delta < -Double(count) / 2 { delta += Double(count) }
        return delta
    }

    private var carouselSelectedIndex: Int {
        if let index = carouselItems.firstIndex(where: {
            isGuestItem($0) && accountManager.isBrowsingAsGuest($0.provider)
        }) { return index }
        return carouselItems.firstIndex { $0.id == accountManager.currentID } ?? 0
    }

    private func carouselSelect(position target: Double) {
        let items = carouselItems
        let count = items.count
        guard count > 0 else { return }
        let index = ((Int(target.rounded()) % count) + count) % count
        let item = items[index]
        Task {
            do {
                if isGuestItem(item) {
                    try await accountManager.browseAsGuest(item.provider, preservePlayback: true)
                } else {
                    guard item.id != accountManager.currentID else { return }
                    try await accountManager.select(item, preservePlayback: true)
                }
            } catch { ToastCenter.shared.show(error.localizedDescription) }
        }
    }

    /// Rotates the orbit to `target` (nearest equivalent slot) with
    /// a lightly damped spring and switches account without
    /// stopping playback.
    private var previewHomeAccount: MusicAccount? {
        guard let idx = carouselPreviewIndex,
              carouselItems.indices.contains(idx) else { return nil }
        return carouselItems[idx]
    }

    /// Real 30-day listening share across logged-in platforms from local
    /// `ListeningHistoryStore`. Hidden automatically when no entries exist.
    private var platformShareStats: [(provider: MusicProvider, share: Double)] {
        let cutoff = Calendar.current.date(byAdding: .day, value: -30, to: Date()) ?? .distantPast
        var totals: [MusicProvider: TimeInterval] = [:]
        for entry in listeningStore.entries where entry.startedAt >= cutoff && entry.listenedSeconds > 0 {
            let key = entry.songKey
            let matched: MusicProvider?
            if key.hasPrefix("netease-") { matched = .netease }
            else if key.hasPrefix("qq-") { matched = .qq }
            else if key.hasPrefix("kugou-") { matched = .kugou }
            else if key.hasPrefix("qishui-") { matched = .qishui }
            else if key.hasPrefix("bodian-") { matched = .bodian }
            else if key.hasPrefix("kuwo-") { matched = .kuwo }
            else if key.hasPrefix("bilibili-") { matched = .bilibili }
            else if key.hasPrefix("apple-") { matched = .apple }
            else { matched = nil }
            if let provider = matched {
                totals[provider, default: 0] += entry.listenedSeconds
            }
        }
        let sum = totals.values.reduce(0, +)
        guard sum > 0 else { return [] }
        return MusicProvider.allCases.compactMap { provider in
            guard let seconds = totals[provider], seconds > 0 else { return nil }
            return (provider, seconds / sum)
        }
    }

    @ViewBuilder
    private var platformShareBar: some View {
        let stats = platformShareStats
        if !stats.isEmpty {
            VStack(spacing: 5) {
                Divider().opacity(0.45).padding(.top, 6)
                GeometryReader { geo in
                    HStack(spacing: 2) {
                        ForEach(stats, id: \.provider.id) { item in
                            Capsule()
                                .fill(platformColor(item.provider))
                                .frame(width: max(6, (geo.size.width - CGFloat(max(0, stats.count - 1)) * 2) * CGFloat(item.share)))
                                .onTapGesture {
                                    guard let idx = carouselItems.firstIndex(where: { $0.provider == item.provider }) else { return }
                                    let pos = carouselPosition ?? Double(carouselSelectedIndex)
                                    let delta = carouselDelta(index: idx, position: pos, count: carouselItems.count)
                                    guard abs(delta) > 0.01 else { return }
                                    carouselGlide(to: pos + delta)
                                }
                        }
                    }
                }
                .frame(height: 5)
                HStack {
                    Text("近 30 天各平台听歌占比")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                // Every platform gets its own label; previously only the
                // largest share was named, so the other coloured segments
                // had no percentage next to them.
                // Nine platforms in one row truncated (网易云… QQ9%);
                // wrap into rows so every label shows in full.
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 78), spacing: 8, alignment: .leading)],
                          alignment: .leading, spacing: 4) {
                    ForEach(stats, id: \.provider.id) { item in
                        HStack(spacing: 3) {
                            Circle()
                                .fill(platformColor(item.provider))
                                .frame(width: 6, height: 6)
                            Text("\(platformShortName(item.provider)) \(platformShareText(item.share))")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
            }
        }
    }

    private func carouselGlide(to target: Double) {
        if reduceMotion {
            carouselPosition = target
        } else {
            // Longer spins get a proportionally longer spring so a
            // full-circle flick rolls round instead of whipping to
            // a hard stop; damping stays high for a smooth settle.
            let distance = abs(target - (carouselPosition ?? target))
            let response = 0.45 + 0.14 * min(distance, 6)
            withAnimation(.spring(response: response, dampingFraction: 0.86)) {
                carouselPosition = target
            }
        }
        carouselPreviewIndex = nil
        carouselSelect(position: target)
    }

    /// True 3D elliptical orbit backed by `Animatable` (`AccountOrbitStage`)
    /// so every spring animation computes `sin`/`cos`, `zIndex`, and depth
    /// per frame along the real ellipse instead of interpolating straight lines.
    private var carouselArc: some View {
        let accounts = carouselItems
        let count = max(accounts.count, 1)
        let step = 2 * Double.pi / Double(count)
        let position = carouselPosition ?? Double(carouselSelectedIndex)
        let ry = 32.0
        return GeometryReader { geo in
            // Rx adapts to width so side avatars never clip.
            let rx = min(112.0, max(64.0, Double(geo.size.width) / 2 - 54))
            ZStack {
                // Perspective ellipse track + coloured glow arc.
                Ellipse()
                    .stroke(style: StrokeStyle(lineWidth: 1, dash: [3, 5]))
                    .foregroundStyle(.secondary.opacity(0.28))
                    .frame(width: 1.06 * rx * 2, height: 1.35 * ry * 2)
                    .offset(y: 34)
                if let selected = previewHomeAccount ?? selectedHomeAccount {
                    // Glow without a blur pass: a wide faint stroke under
                    // the crisp one reads the same at this size, and the
                    // arc no longer re-rasters an offscreen blur on every
                    // drag frame that rebuilds the carousel.
                    ZStack {
                        Ellipse()
                            .trim(from: 0.14, to: 0.36)
                            .stroke(platformColor(selected.provider).opacity(0.16),
                                    style: StrokeStyle(lineWidth: 6, lineCap: .round))
                        Ellipse()
                            .trim(from: 0.14, to: 0.36)
                            .stroke(platformColor(selected.provider).opacity(0.55),
                                    style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    }
                    .frame(width: 1.06 * rx * 2, height: 1.35 * ry * 2)
                    .offset(y: 34)
                    .animation(.easeInOut(duration: 0.35), value: selected.id)
                }

                AccountOrbitStage(
                    position: position,
                    accounts: accounts,
                    rx: rx,
                    ry: ry,
                    reduceMotion: reduceMotion,
                    colorFor: platformColor,
                    badgeFor: { provider, size in AnyView(platformBadge(provider, size: size)) },
                    onTap: { index in
                        guard !carouselDidDrag else { return }
                        let delta = carouselDelta(index: index, position: position, count: count)
                        guard abs(delta) > 0.01 else { return }
                        carouselGlide(to: position + delta)
                    }
                )

                // Indicator: active dot expands into a capsule.
                HStack(spacing: 6) {
                    ForEach(Array(accounts.enumerated()), id: \.element.id) { index, item in
                        let activeID = previewHomeAccount?.id ?? accountManager.currentID
                        let active = item.id == activeID
                        Capsule()
                            .fill(active ? platformColor(item.provider) : Color.secondary.opacity(0.35))
                            .frame(width: active ? 18 : 6, height: 6)
                            .animation(.spring(response: 0.4, dampingFraction: 0.8), value: activeID)
                            .onTapGesture {
                                let delta = carouselDelta(index: index, position: position, count: count)
                                guard abs(delta) > 0.01 else { return }
                                carouselGlide(to: position + delta)
                            }
                            .accessibilityLabel("切换到\(item.provider.name)")
                    }
                }
                .offset(y: 90)
                .zIndex(200)
            }
            .frame(width: geo.size.width, height: 196)
            .contentShape(Rectangle())
            .simultaneousGesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { value in
                        guard accounts.count > 1 else { return }
                        if carouselDragStart == nil {
                            // Wrap to the equivalent slot in [0, count):
                            // identical layout, no visual jump, and the
                            // position never grows without bound.
                            var wrapped = position.truncatingRemainder(dividingBy: Double(count))
                            if wrapped < 0 { wrapped += Double(count) }
                            carouselDragStart = wrapped
                            carouselHapticIndex = Int(wrapped.rounded())
                            var transaction = Transaction()
                            transaction.disablesAnimations = true
                            withTransaction(transaction) { carouselPosition = wrapped }
                        }
                        // Direction lock: mostly-vertical touches belong to page scroll.
                        guard abs(value.translation.width) >= abs(value.translation.height) * 0.7
                                || carouselDidDrag else { return }
                        carouselDidDrag = true
                        let start = carouselDragStart ?? position
                        let nextPos = start - Double(value.translation.width) / (rx * step)
                        carouselPosition = nextPos
                        let nearest = Int(nextPos.rounded())
                        // Only publish on a slot crossing: re-assigning the
                        // same preview every touch event invalidates the
                        // whole page (header, share stats, shelves) again.
                        let preview = ((nearest % count) + count) % count
                        if carouselPreviewIndex != preview {
                            carouselPreviewIndex = preview
                        }
                        #if os(iOS)
                        if nearest != carouselHapticIndex {
                            carouselHapticIndex = nearest
                            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.6)
                        }
                        #endif
                    }
                    .onEnded { value in
                        let start = carouselDragStart ?? position
                        let didDrag = carouselDidDrag
                        carouselDragStart = nil
                        carouselHapticIndex = nil
                        carouselDidDrag = false
                        guard didDrag else {
                            carouselPreviewIndex = nil
                            return
                        }
                        // No cap on momentum: a hard flick can spin
                        // the orbit a full circle (or more) and it
                        // wraps round; selection is modulo count.
                        let projected = start - Double(value.predictedEndTranslation.width) / (rx * step)
                        carouselGlide(to: projected.rounded())
                    }
            )
        }
        .frame(height: 196)
        .onAppear {
            if carouselPosition == nil {
                carouselPosition = Double(carouselSelectedIndex)
            }
        }
        .onChange(of: accountManager.currentID) { _ in carouselSyncToSelection() }
        .onChange(of: account.provider) { _ in carouselSyncToSelection() }
    }

    private func carouselSyncToSelection() {
            guard carouselDragStart == nil, let current = carouselPosition else { return }
            let delta = carouselDelta(index: carouselSelectedIndex,
                                      position: current, count: carouselItems.count)
            if abs(delta) > 0.01 {
                if reduceMotion {
                    carouselPosition = current + delta
                } else {
                    withAnimation(.spring(response: 0.5, dampingFraction: 0.72)) {
                        carouselPosition = current + delta
                    }
                }
            }
    }

    private struct AccountOrbitStage: View, Animatable {
        var position: Double
        let accounts: [MusicAccount]
        let rx: Double
        let ry: Double
        let reduceMotion: Bool
        let colorFor: (MusicProvider) -> Color
        let badgeFor: (MusicProvider, CGFloat) -> AnyView
        let onTap: (Int) -> Void

        var animatableData: Double {
            get { position }
            set { position = newValue }
        }

        var body: some View {
            let count = max(accounts.count, 1)
            let step = 2 * Double.pi / Double(count)
            let currentAngle = -position * step
            ZStack {
                ForEach(Array(accounts.enumerated()), id: \.element.id) { index, item in
                    let raw = Double(index) * step + currentAngle
                    let theta = atan2(sin(raw), cos(raw))          // [-π, π]
                    let depth = (cos(theta) + 1) / 2               // 1 front, 0 back
                    let x = rx * sin(theta)
                    let y = -ry * (1 - cos(theta)) * 0.85 + 10 * cos(theta)
                    let scale = 0.44 + 0.56 * pow(depth, 1.18)
                    let opacity = 0.34 + 0.66 * pow(depth, 1.25)
                    let badgeOpacity = 0.35 + 0.65 * depth
                    let focus = max(0, (depth - 0.92) / 0.08)      // foreground only
                    // Filter/shadow parameters are quantised: blur,
                    // saturation and shadow radius each force an
                    // offscreen re-raster when they change, so feeding
                    // them the continuous depth re-rendered every avatar
                    // on every animation frame. In 1/6 (depth) and 1/4
                    // (focus) steps they only re-raster a few times per
                    // slot crossing; everything that still moves every
                    // frame — offset, scale, opacity — is compositor-only.
                    // The settled values are unchanged at the front
                    // (depth 1) and the back (depth 0).
                    let depthStep = (depth * 6).rounded() / 6
                    let focusStep = (focus * 4).rounded() / 4

                    ZStack(alignment: .bottomTrailing) {
                        // Blur & desaturate ONLY the avatar image so the badge stays crisp.
                        CachedAsyncImage(url: item.avatarURL?.resizedImageURL(256), animated: false) {
                            AccountAvatarPlaceholder(provider: item.provider,
                                                     nickname: item.nickname, size: 92)
                        }
                        .frame(width: 92, height: 92)
                        .saturation(0.55 + 0.45 * depthStep)
                        .blur(radius: (1 - depthStep) * 2.2)
                        .clipShape(Circle())
                        .overlay(
                            Circle().stroke(Color.white.opacity(0.9), lineWidth: 1.8)
                                .opacity(focus))
                        .shadow(color: colorFor(item.provider).opacity(0.45 * focusStep),
                                radius: 14 * focusStep, y: 6 * focusStep)
                        .background(alignment: .bottom) {
                            // Elliptical contact shadow under the hero.
                            // Constant fill + blur, faded by opacity, so
                            // the blurred raster is cached and only the
                            // compositor alpha changes per frame.
                            Ellipse()
                                .fill(Color.black.opacity(0.18))
                                .frame(width: 64, height: 12)
                                .blur(radius: 4)
                                .opacity(focus)
                                .offset(y: 10)
                        }

                        badgeFor(item.provider, 24)
                            .scaleEffect(0.75 + 0.25 * depth)
                            .opacity(badgeOpacity)
                            .offset(x: 2, y: 2)
                    }
                    .opacity(opacity)
                    .scaleEffect(scale)
                    // No rotation3DEffect: the Y-axis tilt trapezoid-
                    // squashed side/rear avatars flat. Depth reads
                    // from scale, height, blur and fade only, so
                    // every avatar stays a perfect circle all the
                    // way round the back.
                    .offset(x: x, y: y + 14)
                    .zIndex(depth * 100)
                    .onTapGesture { onTap(index) }
                    .accessibilityLabel("\(item.provider.name) \(item.nickname)\(depth > 0.92 ? "，当前账号" : "，点按切换")")
                }
            }
        }
    }

    private func homePlaylistShelf(_ playlists: [PlaylistSummary], owner: MusicAccount) -> some View {
        ProfileDetailCoverShelf(itemCount: playlists.count, resetKey: playlists.first?.id) { visibleCount in
            ForEach(playlists.prefix(visibleCount)) { playlist in
                Button {
                    // Browsing another account's playlist must not switch
                    // accounts or stop the current song; the account only
                    // switches when a song in it is actually played.
                    if owner.id == accountManager.currentID {
                        openDestination(.playlist(playlist.id))
                    } else {
                        openDestination(.playlistBrowse(playlist, ownerID: owner.id))
                    }
                } label: {
                    PlaylistCoverCard(playlist: playlist, subtitle: "\(playlist.trackCount) 首")
                }
                .buttonStyle(.interactiveCard)
            }
        }
        .padding(.vertical, 8)
    }

    /// Meowlody功能入口：听歌报告 / 本地与服务器 / Cover Flow。
    private var maoyueFeatures: some View {
        HStack(spacing: 12) {
            maoyueFeatureButton("听歌报告", systemImage: "chart.bar.xaxis", destination: .listeningReport)
            maoyueFeatureButton("本地与服务器", systemImage: "externaldrive", destination: .localSources)
            maoyueFeatureButton("Cover Flow", systemImage: "rectangle.stack", destination: .coverFlow)
        }
        .padding(.horizontal, 16)
    }

    private func maoyueFeatureButton(_ title: String, systemImage: String,
                                     destination: Destination) -> some View {
        Button {
            openDestination(destination)
        } label: {
            VStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .liquidGlass(.clear, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var profileSubtitle: String {
        if account.provider.supports(.profileStatistics) {
            return "Lv.\(profileDetail.value?.level.map(String.init) ?? "—") · 累计听歌 \(profileDetail.value?.listenSongs?.formatted() ?? "—") 首"
        }
        return account.provider.name
    }

    private var profileMetadata: String {
        if account.provider.supports(.profileStatistics) {
            return "\(profileDetail.value?.profile?.follows?.formatted() ?? "—") 关注 · \(profileDetail.value?.profile?.followeds?.formatted() ?? "—") 粉丝 · \(profileDetail.value?.profile?.playlistCount?.formatted() ?? "—") 歌单"
        }
        if let stats = socialStats {
            var parts: [String] = []
            if let follows = stats.follows { parts.append("\(follows.formatted()) 关注") }
            if let followeds = stats.followeds { parts.append("\(followeds.formatted()) 粉丝") }
            parts.append("\(account.userPlaylists.count) 个歌单")
            return parts.joined(separator: " · ")
        }
        return String(localized: "\(account.userPlaylists.count) 个歌单")
    }

    /// Tappable 关注 / 粉丝 segments; 歌单 stays plain text.
    /// NetEase: from the user detail. QQ: from the profile homepage, and
    /// the counts open the QQ follow/fan list. Qishui: counts only (no
    /// verified list endpoint, so not tappable). Kugou / Bodian: no
    /// follow/fan API, so nil — the header keeps the plain playlist-count
    /// text from `profileMetadata`.
    private var profileMetadataSegments: [HeroMetadataSegment]? {
        if account.provider.supports(.profileStatistics),
           let detail = profileDetail.value?.profile {
            return [
                HeroMetadataSegment(text: "\(detail.follows?.formatted() ?? "—") 关注",
                                    action: { followListKind = .follows },
                                    accessibilityLabel: "查看关注列表"),
                HeroMetadataSegment(text: "\(detail.followeds?.formatted() ?? "—") 粉丝",
                                    action: { followListKind = .followeds },
                                    accessibilityLabel: "查看粉丝列表"),
                HeroMetadataSegment(text: "\(detail.playlistCount?.formatted() ?? "—") 歌单"),
            ]
        }
        guard let stats = socialStats else { return nil }
        var segments: [HeroMetadataSegment] = []
        if let follows = stats.follows {
            segments.append(HeroMetadataSegment(text: "\(follows.formatted()) 关注",
                                                action: account.provider == .qq ? { followListKind = .follows } : nil,
                                                accessibilityLabel: "查看关注列表"))
        }
        if let followeds = stats.followeds {
            segments.append(HeroMetadataSegment(text: "\(followeds.formatted()) 粉丝",
                                                action: account.provider == .qq ? { followListKind = .followeds } : nil,
                                                accessibilityLabel: "查看粉丝列表"))
        }
        segments.append(HeroMetadataSegment(text: "\(account.userPlaylists.count) 个歌单"))
        return segments
    }

    /// Opens the nickname editor as a native alert. Only NetEase exposes
    /// profile writes; other platforms keep their name in the parent account.
    private func openNicknameEdit() {
        guard account.provider.supports(.profileUpdate) else {
            ToastCenter.shared.show(String(localized: "当前平台不支持在 Meowlody 内修改头像和昵称，请在官方 App 内修改"))
            return
        }
        guard let profile = account.profile else { return }
        nicknameDraft = profile.nickname
        showNicknameAlert = true
    }

    private func saveNickname() async {
        guard !isSavingNickname, let profile = account.profile else { return }
        let name = nicknameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != profile.nickname else { return }
        isSavingNickname = true
        defer { isSavingNickname = false }
        do {
            try await NeteaseAPI.updateNickname(name)
            ToastCenter.shared.show(String(localized: "昵称已更新"))
            await account.refreshProfile()
        } catch {
            ToastCenter.shared.show(error.localizedDescription)
        }
    }

    /// Tap the avatar to open the photo library directly, no menu in
    /// between. Platforms without a profile-write API get the same
    /// toast the old editor showed; on macOS there is no picker, so
    /// supported platforms have no tap action.
    private var avatarTapAction: (() -> Void)? {
        #if os(iOS)
        if account.provider.supports(.profileUpdate) { return { showAvatarLibrary = true } }
        #else
        if account.provider.supports(.profileUpdate) { return nil }
        #endif
        return { ToastCenter.shared.show(String(localized: "当前平台不支持在 Meowlody 内修改头像和昵称，请在官方 App 内修改")) }
    }

    #if os(iOS)
    private func handlePickedAvatarImage(_ image: UIImage) {
        pickedAvatarImage = image
        showAvatarCrop = true
    }

    /// The crop view is the confirmation: using the cropped image uploads it.
    private func confirmCroppedAvatar(_ cropped: UIImage) {
        let (jpeg, size) = SquarePhotoJPEG.jpeg(cropped, maxEdge: 1024)
        guard let jpeg else {
            ToastCenter.shared.show(String(localized: "读取照片失败"))
            showAvatarCrop = false
            pickedAvatarImage = nil
            return
        }
        pickedAvatarJPEG = jpeg
        pickedAvatarSize = size
        showAvatarCrop = false
        pickedAvatarImage = nil
        Task { await saveAvatar() }
    }

    /// Placeholder while the picked photo is still being read: the crop
    /// sheet is already up, so the user sees something immediately
    /// instead of staring at the library page. Cancel sits below the
    /// spinner so it never lands under the Dynamic Island, and it
    /// cancels the read so a stalled download can't trap the sheet.
    private var avatarLoadingView: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 16) {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white)
                Text("正在读取照片…")
                    .foregroundStyle(.white.opacity(0.8))
                Button("取消") {
                    avatarLoadTask?.cancel()
                    avatarLoadTask = nil
                    showAvatarCrop = false
                    pickedAvatarImage = nil
                }
                .foregroundStyle(.white)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
        }
    }

    private func loadPickedAvatar() async {
        guard let item = avatarPickerItem else { return }
        // Clear the selection so picking the same photo again re-fires onChange.
        avatarPickerItem = nil
        do {
            guard let data = try await item.loadTransferable(type: Data.self),
                  let image = UIImage(data: data) else {
                showAvatarCrop = false
                ToastCenter.shared.show(String(localized: "读取照片失败"))
                return
            }
            guard !Task.isCancelled else { return }
            handlePickedAvatarImage(image)
        } catch {
            guard !Task.isCancelled else { return }
            showAvatarCrop = false
            ToastCenter.shared.show(error.localizedDescription)
        }
    }

    private func saveAvatar() async {
        guard let jpeg = pickedAvatarJPEG, pickedAvatarSize > 0, !isUploadingAvatar else { return }
        isUploadingAvatar = true
        defer { isUploadingAvatar = false }
        do {
            try await NeteaseAPI.uploadAvatar(imageData: jpeg, imgSize: pickedAvatarSize)
            ToastCenter.shared.show(String(localized: "头像已更新"))
            await account.refreshProfile()
        } catch {
            ToastCenter.shared.show(error.localizedDescription)
        }
    }
    #endif

    private var profileActions: some View {
        let hasHistory = account.provider.supports(.recentPlays)
        return PlaylistPrimaryActions(
            isSaved: false, canSave: account.provider.supports(.cloud),
            canPlay: hasHistory || account.likedSongsPlaylist != nil || !account.hasAuthCookie, isSaving: false,
            onToggleSaved: { openPhoneShortcut(.cloud) },
            onPlayAll: {
                if hasHistory { openPhoneShortcut(.recents) }
                else if let liked = account.likedSongsPlaylist { openPhoneShortcut(.playlist(liked.id)) }
                else { showLogin = true }
            },
            leadingIcon: "icloud.fill", primaryTitle: hasHistory ? "最近" : "我喜欢的音乐",
            primaryIcon: hasHistory ? "clock.fill" : "heart.fill",
            showsSaveButton: account.provider.supports(.cloud),
            saveAccessibilityLabel: String(localized: "云盘"),
            saveAccessibilityIdentifier: "profileCloud"
        ) {
            Menu { profileMoreActions } label: { PlaylistMoreLabel() }
                .accessibilityLabel("更多操作")
        }
    }

    private func openPhoneShortcut(_ destination: Destination, requiresLogin: Bool = true) {
        if requiresLogin && !account.hasAuthCookie {
            showLogin = true
        } else {
            openDestination(destination)
        }
    }

    private var tabletPage: some View {
        List {
            // Profile / Login header
            Section {
                if account.provider.supports(.accountSync) { SyncedLoginButtons() }
                if let profile = account.profile {
                    profileHeader(profile)
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 16, trailing: 0))
                        .listRowBackground(Color.clear)
                } else {
                    Button {
                        showLogin = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "person.crop.circle.badge.plus")
                                .font(.system(size: 32))
                                .foregroundStyle(Theme.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("登录\(account.provider.name)")
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                Text("同步我喜欢的音乐、歌单与收藏")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    guestProfileShortcuts
                        .font(.system(size: 16, weight: .semibold))
                        .buttonStyle(.pressable)
                        .listRowSeparator(.hidden)
                }
            }

            if account.hasAuthCookie {
                Section("我的音乐") {
                    if let liked = account.likedSongsPlaylist {
                        NavigationLink(value: Destination.playlist(liked.id)) {
                            Label("我喜欢的音乐", systemImage: "heart.fill")
                                .foregroundStyle(Theme.accent)
                        }
                    }
                }
            }

            if account.hasAuthCookie {
                if !account.createdPlaylists.isEmpty || account.provider.supports(.playlistCreation) {
                    Section {
                        if account.createdPlaylists.isEmpty {
                            Text("还没有创建歌单").foregroundStyle(.secondary)
                        } else {
                            playlistShelf(account.createdPlaylists)
                        }
                    } header: {
                        HStack {
                            SectionHeader(title: LocalizedStringKey(account.provider.playlistSectionTitle), action: {
                        openDestination(.librarySection(.createdPlaylists))
                    })
                            Spacer()
                            Button {
                                showNewPlaylist = true
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            .accessibilityLabel("新建歌单")
                            .disabled(!account.provider.supports(.playlistCreation))
                        }
                    }
                }

                if account.provider.supports(.playlistSubscriptions) || !account.subscribedPlaylists.isEmpty {
                    Section {
                        if account.subscribedPlaylists.isEmpty {
                            emptyNote("暂无收藏歌单")
                        } else {
                            playlistShelf(account.subscribedPlaylists)
                        }
                    } header: {
                        SectionHeader(title: "收藏的歌单", action: {
                        openDestination(.librarySection(.subscribedPlaylists))
                    })
                    }
                }

                if isPhone {
                    if account.provider.supports(.collectionAlbums) || !account.likedAlbums.isEmpty {
                        Section {
                            if account.likedAlbums.isEmpty {
                                emptyNote(collectionEmptyMessage("还没有收藏专辑"))
                            } else {
                            collectionShelf(count: account.likedAlbums.count) { visibleCount in
                                ForEach(account.likedAlbums.prefix(visibleCount)) { album in
                                    NavigationLink(value: Destination.album(album.id)) {
                                        CoverCardBody(coverURL: album.picUrl?.resizedImageURL(640),
                                                      title: album.name, subtitle: album.artistName)
                                    }
                                    .buttonStyle(.interactiveCard)
                                }
                            }
                            }
                        } header: {
                            SectionHeader(title: "收藏的专辑", action: {
                        openDestination(.librarySection(.albums))
                    })
                        }
                    }

                    if account.provider.supports(.collectionArtists) || !account.likedArtists.isEmpty {
                        Section {
                            if account.likedArtists.isEmpty {
                                emptyNote(collectionEmptyMessage("还没有收藏歌手"))
                            } else {
                            collectionShelf(count: account.likedArtists.count) { visibleCount in
                                ForEach(account.likedArtists.prefix(visibleCount)) { artist in
                                    NavigationLink(value: Destination.artist(artist.id)) {
                                        ProfileDetailArtistCardBody(artist: artist)
                                    }
                                    .buttonStyle(.interactiveCard)
                                }
                            }
                            }
                        } header: {
                            SectionHeader(title: "收藏的歌手", action: {
                        openDestination(.librarySection(.artists))
                    })
                        }
                    }
                }
            }

            Section("Meowlody") {
                NavigationLink(value: Destination.listeningReport) {
                    Label("听歌报告", systemImage: "chart.bar.xaxis")
                }
                NavigationLink(value: Destination.localSources) {
                    Label("本地与服务器", systemImage: "externaldrive")
                }
                NavigationLink(value: Destination.coverFlow) {
                    Label("Cover Flow", systemImage: "rectangle.stack")
                }
            }

            Section {
                PlayerClearanceSpacer()
                    .listRowBackground(Color.clear)
            }
        }
    }

    /// A load failure (such as an expired login) replaces the plain empty message.
    private func collectionEmptyMessage(_ empty: String.LocalizationValue) -> String {
        account.sublistsError ?? String(localized: empty)
    }

    private func emptyNote(_ text: String) -> some View {
        Text(text)
            .font(Theme.Typography.secondary)
            .foregroundStyle(.secondary)
            .padding(.vertical, Theme.Spacing.control)
    }

    private func emptyNote(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(Theme.Typography.secondary)
            .foregroundStyle(.secondary)
            .padding(.vertical, Theme.Spacing.control)
    }

    private func collectionShelf<Content: View>(count: Int, @ViewBuilder content: @escaping (Int) -> Content) -> some View {
        ProfileDetailCoverShelf(itemCount: count, content: content)
            .padding(.vertical, 8)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    private func playlistShelf(_ playlists: [PlaylistSummary]) -> some View {
        ProfileDetailCoverShelf(itemCount: playlists.count, resetKey: playlists.first?.id) { visibleCount in
            ForEach(playlists.prefix(visibleCount)) { playlist in
                NavigationLink(value: Destination.playlist(playlist.id)) {
                    PlaylistCoverCard(playlist: playlist, subtitle: "\(playlist.trackCount) 首")
                }
                .buttonStyle(.interactiveCard)
            }
        }
        .padding(.vertical, 8)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func profileHeader(_ profile: UserProfile) -> some View {
        MusicLibraryHeaderLayout(title: profile.nickname, icon: nil, coverURL: profile.avatarUrl,
                                 circularCover: true, usesPlaylistActions: true) {
            EmptyView()
        } metadata: {
            VStack(alignment: .leading, spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { listeningStatistics }
                    VStack(alignment: .leading, spacing: 4) { listeningStatistics }
                }
                Text("用户 ID \(account.displayUserID)")
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                Text(profileMetadata)
                    .fixedSize(horizontal: false, vertical: true)
                if profileDetail.error != nil {
                    Button("账户统计加载失败，点此重试") {
                        Task {
                            await profileDetail.load(lifetime: 1800, force: true) {
                                try await NeteaseAPI.userDetail(uid: profile.userId)
                            }
                        }
                    }
                    .font(.caption)
                }
            }
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
        } actions: {
            profileActions
        }
    }

    private var guestProfileShortcuts: some View {
        profileActions
    }

    @ViewBuilder
    private var profileMoreActions: some View {
        if (account.provider.supports(.collectionAlbums) || account.provider.supports(.collectionArtists)), !isPhone {
            Button { openPhoneShortcut(.collections) } label: {
                Label("我的收藏", systemImage: "star")
            }
        }
        if account.provider.supports(.playRanking), isPhone {
            Button { openPhoneShortcut(.playRanking) } label: {
                Label("播放排行", image: "ProfilePlayRanking")
            }
        }
        if account.provider.supports(.downloads) {
        Button { openPhoneShortcut(.downloaded, requiresLogin: false) } label: {
            if isPhone {
                Label("我的下载", image: "ProfileDownloads")
            } else {
                Label("下载", systemImage: "arrow.down.circle.fill")
            }
        }
        }
        if account.isLoggedIn {
            Button(role: .destructive) {
                Task {
                    do { try await account.logout() }
                    catch { ToastCenter.shared.show(error.localizedDescription) }
                }
            } label: {
                Label("退出登录", systemImage: "rectangle.portrait.and.arrow.right")
            }
        }
    }

    @ViewBuilder
    private var listeningStatistics: some View {
        if account.provider.supports(.profileStatistics) {
            Text("Lv.\(profileDetail.value?.level.map(String.init) ?? "—")")
            Text("累计听歌 \(profileDetail.value?.listenSongs?.formatted() ?? "—") 首")
        } else { Text(account.provider.name) }
    }

}
