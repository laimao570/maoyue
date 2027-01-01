import SwiftUI

/// Lightweight per-account caches for liked albums/artists, captured while
/// an account is active so every logged-in account can show grouped.
struct CachedAlbum: Codable, Identifiable {
    let id: Int; let name: String; let picUrl: String?; let artistName: String
}
struct CachedArtist: Codable, Identifiable {
    let id: Int; let name: String; let picUrl: String?
}
enum AccountCollectionCache {
    static func load<T: Decodable>(_ key: String) -> [String: [T]] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: [T]].self, from: data)
        else { return [:] }
        return decoded
    }
    static func save<T: Encodable>(_ value: [String: [T]], key: String) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// 我的收藏 — liked albums and followed artists.
struct CollectionsView: View {
    private enum Tab: String, CaseIterable, Identifiable {
        case albums = "专辑"
        case artists = "歌手"

        var id: String { rawValue }
    }

    var trackLayout = MusicLibraryTrackLayout()
    @State private var tab: Tab = .albums
    @State private var isLoading = true

    @EnvironmentObject private var account: AccountStore

    var body: some View {
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                if isLoading && account.likedAlbums.isEmpty && account.likedArtists.isEmpty {
                    MusicLibraryHeaderSkeleton(collectionHeader: true)
                } else {
                    MusicLibraryHeaderLayout(title: String(localized: "我的收藏"), icon: "heart.fill",
                                             coverURL: account.likedAlbums.first?.picUrl) {
                        Text("我的音乐")
                            .font(Theme.Typography.body.weight(.medium)).foregroundStyle(.secondary)
                    } metadata: {
                        Text("\(account.likedAlbums.count) 张专辑 · \(account.likedArtists.count) 位歌手")
                            .font(Theme.Typography.body).foregroundStyle(.secondary)
                    } actions: {
                        Picker("收藏类型", selection: $tab) {
                            ForEach(Tab.allCases.filter { account.provider.supports(.collectionAlbums) || $0 == .artists }) { tab in
                                Text(LocalizedStringKey(tab.rawValue)).tag(tab)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 240)
                    }

                }

                if isLoading, account.likedAlbums.isEmpty, account.likedArtists.isEmpty {
                    MusicLibraryCardLoadingView(circularCover: tab == .artists)
                } else if let error = account.sublistsError, account.likedAlbums.isEmpty, account.likedArtists.isEmpty {
                    ErrorStateView(message: error) { Task { await account.refreshSublists() } }
                } else {
                    switch tab {
                    case .albums:
                        if account.likedAlbums.isEmpty {
                            EmptyStateView(icon: "square.stack", title: "还没有收藏专辑")
                                .frame(minHeight: 300)
                        } else {
                            CardGrid {
                                ForEach(account.likedAlbums) { album in
                                    NavigationLink(value: Destination.album(album.id)) {
                                        CoverCardBody(
                                            coverURL: album.picUrl?.resizedImageURL(640),
                                            title: album.name,
                                            subtitle: album.artistName
                                        )
                                    }
                                    .buttonStyle(.interactiveCard)
                                    .accessibilityIdentifier("collectionAlbum-\(album.id)")
                                }
                            }
                            .padding(.horizontal, Theme.Layout.contentInset)
                        }
                    case .artists:
                        if account.likedArtists.isEmpty {
                            EmptyStateView(icon: "music.microphone", title: "还没有关注歌手")
                                .frame(minHeight: 300)
                        } else {
                            CardGrid(minWidth: 140, fixedColumnWidth: false) {
                                ForEach(account.likedArtists) { artist in
                                    NavigationLink(value: Destination.artist(artist.id)) {
                                        ProfileDetailArtistCardBody(artist: artist)
                                    }
                                    .buttonStyle(.interactiveCard)
                                    .accessibilityIdentifier("collectionArtist-\(artist.id)")
                                }
                            }
                            .padding(.horizontal, Theme.Layout.contentInset)
                        }
                    }
                }
                PlayerClearanceSpacer()
            }
        }
        .loadingCrossfade(isLoading && account.likedAlbums.isEmpty && account.likedArtists.isEmpty)
        .contentCrossfade(on: tab)
        .background(trackLayout.background)
        .musicLibraryNavigationTitle(String(localized: "我的收藏"), enabled: trackLayout.usesPanel)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear { if !account.provider.supports(.collectionAlbums) { tab = .artists } }
        .panelRefresh(key: "collections") { force in
            await account.refreshSublists(force: force)
            isLoading = false
        }
    }
}


enum LibrarySection: Hashable {
    case myPlaylists, createdPlaylists, subscribedPlaylists, albums, artists

    var title: String {
        switch self {
        case .myPlaylists: return String(localized: "我的歌单")
        case .createdPlaylists: return String(localized: "创建的歌单")
        case .subscribedPlaylists: return String(localized: "收藏的歌单")
        case .albums: return String(localized: "收藏的专辑")
        case .artists: return String(localized: "收藏的歌手")
        }
    }
}

struct LibrarySectionView: View {
    let section: LibrarySection
    @Environment(\.openDestination) private var openDestination
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var accountManager = MusicAccountManager.shared
    @State private var isLoading = true
    /// Same per-account playlist cache the home page writes, so this page
    /// can show every logged-in account's playlists grouped by account
    /// while keeping the existing two-column card layout untouched.
    @State private var cachedAlbums: [String: [CachedAlbum]] =
        AccountCollectionCache.load("library.homeAlbums.v1")
    @State private var cachedArtists: [String: [CachedArtist]] =
        AccountCollectionCache.load("library.homeArtists.v1")
    @State private var cachedPlaylists: [String: [PlaylistSummary]] = {
        guard let data = UserDefaults.standard.data(forKey: "library.homePlaylists.v1"),
              let decoded = try? JSONDecoder().decode([String: [PlaylistSummary]].self, from: data)
        else { return [:] }
        return decoded
    }()

    private var playlists: [PlaylistSummary] {
        if section == .myPlaylists {
            var seen = Set<Int>()
            let created: [PlaylistSummary]
            if let liked = account.likedSongsPlaylist {
                created = [liked] + account.createdPlaylists.filter { $0.id != liked.id }
            } else { created = account.createdPlaylists }
            return (created + account.subscribedPlaylists).filter { seen.insert($0.id).inserted }
        }
        if section == .subscribedPlaylists { return account.subscribedPlaylists }
        guard let liked = account.likedSongsPlaylist else { return account.createdPlaylists }
        return [liked] + account.createdPlaylists.filter { $0.id != liked.id }
    }

    private var isEmpty: Bool {
        // Only accounts that still exist count: caches of removed
        // accounts used to make this page render a blank grouped list
        // instead of the empty state.
        switch section {
        case .myPlaylists, .createdPlaylists, .subscribedPlaylists:
            return playlists.isEmpty && orderedAccounts.allSatisfy { groupedPlaylists(for: $0).isEmpty }
        case .albums:
            return account.likedAlbums.isEmpty && orderedAccounts.allSatisfy { groupedAlbums(for: $0).isEmpty }
        case .artists:
            return account.likedArtists.isEmpty && orderedAccounts.allSatisfy { groupedArtists(for: $0).isEmpty }
        }
    }

    var body: some View {
        ScenePreservingScrollView {
            VStack(spacing: Theme.Spacing.section) {
                if isLoading && isEmpty {
                    MusicLibraryCardLoadingView(circularCover: section == .artists)
                } else if let error = account.sublistsError, isEmpty,
                          section == .albums || section == .artists {
                    ErrorStateView(message: error) { Task { await refresh(force: true) } }
                } else if isEmpty {
                    EmptyStateView(icon: "square.stack", title: "暂无内容")
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else if section == .myPlaylists || section == .createdPlaylists || section == .subscribedPlaylists {
                    // All accounts' playlists, grouped by account; the
                    // two-column large-card layout itself is unchanged.
                    if section == .myPlaylists, !stableTotalEntries.isEmpty {
                        CardGrid {
                            Button { openDestination(.allPlaylistsTotal(stableTotalEntries)) } label: {
                                CoverCardBody(coverURL: stableTotalEntries.first { $0.playlist.coverURL?.isEmpty == false }?.playlist.coverURL?.resizedImageURL(640),
                                              title: "全部歌单总和",
                                              subtitle: "\(stableTotalEntries.count) 个歌单合并去重",
                                              reservesTitleSpace: true)
                            }.buttonStyle(.interactiveCard)
                        }
                        .padding(.horizontal, Theme.Layout.contentInset)
                    }
                    ForEach(orderedAccounts) { item in
                        let items = groupedPlaylists(for: item)
                        if !items.isEmpty {
                            HStack(spacing: 8) {
                                Text(item.provider.name)
                                    .font(.headline)
                                Text(item.nickname)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(items.count) 个")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, Theme.Layout.contentInset)
                            CardGrid {
                                ForEach(items) { playlist in
                                    Button { openPlaylist(playlist, owner: item) } label: {
                                        PlaylistCoverCard(playlist: playlist, subtitle: "\(playlist.trackCount) 首")
                                    }.buttonStyle(.interactiveCard)
                                }
                            }
                            .padding(.horizontal, Theme.Layout.contentInset)
                        }
                    }
                } else {
                    // Albums/artists: all accounts grouped, layout unchanged.
                    ForEach(orderedAccounts) { item in
                        if section == .albums {
                            let items = groupedAlbums(for: item)
                            if !items.isEmpty {
                                accountSectionHeader(item, count: items.count)
                                CardGrid {
                                    ForEach(items) { album in
                                        Button { openAlbum(album, owner: item) } label: {
                                            CoverCardBody(coverURL: album.picUrl?.resizedImageURL(640),
                                                          title: album.name, subtitle: album.artistName)
                                        }.buttonStyle(.interactiveCard)
                                    }
                                }
                                .padding(.horizontal, Theme.Layout.contentInset)
                            }
                        } else if section == .artists {
                            let items = groupedArtists(for: item)
                            if !items.isEmpty {
                                accountSectionHeader(item, count: items.count)
                                CardGrid(minWidth: 140, fixedColumnWidth: false) {
                                    ForEach(items) { artist in
                                        Button { openArtist(artist, owner: item) } label: {
                                            CoverCardBody(coverURL: artist.picUrl?.resizedImageURL(640),
                                                          title: artist.name, subtitle: "")
                                        }.buttonStyle(.interactiveCard)
                                    }
                                }
                                .padding(.horizontal, Theme.Layout.contentInset)
                            }
                        }
                    }
                }
                PlayerClearanceSpacer()
            }.padding(.top, Theme.Spacing.component)
        }
        .loadingCrossfade(isLoading && isEmpty)
        .navigationTitle(section == .createdPlaylists ? account.provider.playlistSectionTitle : section.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .panelRefresh(key: "library-section:\(section):\(account.authenticatedAccountID.map(String.init) ?? "guest")") {
            await refresh(force: $0)
        }
    }

    private var orderedAccounts: [MusicAccount] {
        let current = accountManager.currentID
        return accountManager.accounts.sorted {
            ($0.id == current ? 0 : 1) < ($1.id == current ? 0 : 1)
        }
    }

    private func groupedPlaylists(for item: MusicAccount) -> [PlaylistSummary] {
        if item.id == accountManager.currentID {
            // Switching accounts: live list is briefly empty while
            // loading; fall back to this account's cache so the
            // total (and this group) does not collapse/refresh.
            if playlists.isEmpty, let cached = cachedPlaylists[item.id], !cached.isEmpty {
                if section == .myPlaylists { return cached }
                return section == .subscribedPlaylists
                    ? cached.filter(\.subscribed)
                    : cached.filter { !$0.subscribed }
            }
            return playlists
        }
        let cached = cachedPlaylists[item.id] ?? []
        if section == .myPlaylists { return cached }
        return section == .subscribedPlaylists
            ? cached.filter(\.subscribed)
            : cached.filter { !$0.subscribed }
    }

    /// Stable total snapshot, independent of the selected account.
    private var stableTotalEntries: [AllPlaylistEntry] {
        AllPlaylistsTotalCache.stable(allEntries)
    }

    private var allEntries: [AllPlaylistEntry] {
        orderedAccounts.flatMap { item in
            groupedPlaylists(for: item).map {
                AllPlaylistEntry(playlist: $0, ownerID: item.id, provider: item.provider)
            }
        }
    }

    private func openPlaylist(_ playlist: PlaylistSummary, owner: MusicAccount) {
        // Browse without switching: opening another account's playlist
        // must not stop the current song. Playing a song switches.
        if owner.id == accountManager.currentID {
            openDestination(.playlist(playlist.id))
        } else {
            openDestination(.playlistBrowse(playlist, ownerID: owner.id))
        }
    }


    private func accountSectionHeader(_ item: MusicAccount, count: Int) -> some View {
        HStack(spacing: 8) {
            Text(item.provider.name).font(.headline)
            Text(item.nickname).font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            Text("\(count) 个").font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private func groupedAlbums(for item: MusicAccount) -> [CachedAlbum] {
        if item.id == accountManager.currentID {
            return account.likedAlbums.map {
                CachedAlbum(id: $0.id, name: $0.name, picUrl: $0.picUrl, artistName: $0.artistName)
            }
        }
        return cachedAlbums[item.id] ?? []
    }

    private func groupedArtists(for item: MusicAccount) -> [CachedArtist] {
        if item.id == accountManager.currentID {
            return account.likedArtists.map {
                CachedArtist(id: $0.id, name: $0.name, picUrl: $0.picUrl)
            }
        }
        return cachedArtists[item.id] ?? []
    }

    private func openAlbum(_ album: CachedAlbum, owner: MusicAccount) {
        openGrouped(owner) { openDestination(.album(album.id)) }
    }

    private func openArtist(_ artist: CachedArtist, owner: MusicAccount) {
        openGrouped(owner) { openDestination(.artist(artist.id)) }
    }

    private func openGrouped(_ owner: MusicAccount, action: @escaping () -> Void) {
        if owner.id == accountManager.currentID {
            action()
        } else {
            Task {
                // Browsing another account's album/artist must not stop
                // the song, same as browsing its playlists.
                do { try await accountManager.select(owner, preservePlayback: true); action() }
                catch { ToastCenter.shared.show(error.localizedDescription) }
            }
        }
    }

    /// Capture the active account's albums/artists for grouped display.
    private func cacheCurrentCollections() {
        guard let id = accountManager.currentID else { return }
        // A successful refresh that returns nothing clears the cache
        // (un-collected everything must not leave ghost cards); a
        // failed refresh keeps the previous cache instead.
        guard account.sublistsError == nil else { return }
        let knownIDs = Set(accountManager.accounts.map(\.id))
        cachedAlbums = cachedAlbums.filter { knownIDs.contains($0.key) }
        cachedArtists = cachedArtists.filter { knownIDs.contains($0.key) }
        if section == .albums || section == .artists {
            cachedAlbums[id] = groupedAlbums(for: MusicAccount(
                id: id, provider: account.provider, userID: "", nickname: "", credentials: [:]))
            AccountCollectionCache.save(cachedAlbums, key: "library.homeAlbums.v1")
            cachedArtists[id] = groupedArtists(for: MusicAccount(
                id: id, provider: account.provider, userID: "", nickname: "", credentials: [:]))
            AccountCollectionCache.save(cachedArtists, key: "library.homeArtists.v1")
        }
    }

    private func refresh(force: Bool) async {
        isLoading = true
        defer { isLoading = false }
        switch section {
        case .myPlaylists, .createdPlaylists, .subscribedPlaylists: await account.refreshLibrary(force: force)
        case .albums, .artists: await account.refreshSublists(force: force)
        }
        cacheCurrentCollections()
    }
}
