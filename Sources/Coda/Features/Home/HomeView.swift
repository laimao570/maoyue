import Combine
import SwiftUI

/// Shared rhythm for the recommendation page, including its nested song sections.
enum HomeLayout {
    static let sectionSpacing = Theme.Spacing.discoverySection
    static let headerSpacing = Theme.Spacing.component
    static let headerHeight: CGFloat = 44
    /// Every home cover shelf matches the radar cards in the first row, on all platforms.
    static let coverSize: CGFloat = Theme.Layout.cardSize
    /// Covers share the radar cards' continuous corner radius.
    static let coverCornerRadius: CGFloat = Theme.Radius.cover
}

@MainActor
final class HomeViewModel: ObservableObject {
    /// Shared so the loaded page survives sidebar switches (no skeleton flash).
    static let shared = HomeViewModel()
    static let qishui = HomeViewModel()

    enum State {
        case idle, loading, loaded
        case error(String)
    }

    typealias RadarPlaylist = NeteaseAPI.RadarPlaylist
    typealias ToplistPreview = (tracks: [Track], previousRanks: [Int: Int], growthRatios: [Int: Double])
    private let fetchRadarPlaylists: () async throws -> [RadarPlaylist]
    private let fetchToplistPreview: (Int) async throws -> ToplistPreview
    private let refreshGate = PanelRefreshGate()
    private var authentication: String?
    private var radarFetchedAt: Date?
    private var radarAuthentication: String?
    private var radarRequest: UUID?

    init(fetchRadarPlaylists: @escaping () async throws -> [RadarPlaylist] = { try await NeteaseAPI.radarPlaylists() },
         fetchToplistPreview: @escaping (Int) async throws -> ToplistPreview = { try await NeteaseAPI.toplistPreviewTracks(id: $0) }) {
        self.fetchRadarPlaylists = fetchRadarPlaylists
        self.fetchToplistPreview = fetchToplistPreview
    }

    enum Module: Hashable { case features, toplists, albums, artists }
    @Published private(set) var loadingModules: Set<Module> = [.features, .toplists, .albums, .artists]
    @Published var state: State = .idle
    @Published var radarPlaylists: [RadarPlaylist] = []
    @Published var toplists: [ToplistItem] = []
    @Published var toplistGrowthRatios: [Int: [Int: Double]] = [:]
    @Published var toplistPreviousRanks: [Int: [Int: Int]] = [:]
    @Published var toplistTracks: [Int: [Track]] = [:]
    @Published var failedToplistIDs: Set<Int> = []
    private var toplistRequests: [Int: UUID] = [:]
    private var toplistFetchedAt: [Int: Date] = [:]
    static let homeToplistIDs = [19_723_756, 3_778_678, 3_779_629]

    let albumPages = HorizontalPageSource<AlbumSummary>(pageSize: 20)
    @Published var newAlbums: [AlbumSummary] = []
    @Published var topArtists: [ArtistSummary] = []
    @Published var dailyFirstCover: String?
    @Published var refreshError: String?
    /// Modules whose last refresh failed, with diagnosable copy per module.
    /// Retry re-runs only these; successful shelves keep their content.
    @Published private(set) var failedModules: Set<Module> = []
    @Published private(set) var moduleErrors: [Module: String] = [:]
    /// 雷达歌单单独的失败原因：以前失败静默吞掉，架子直接消失。
    @Published private(set) var radarError: String?
    func load(loggedIn: Bool, force: Bool = false, only: Set<Module>? = nil) async {
        let binding = MusicProviderContext.shared.authenticationKey
        if binding != authentication {
            authentication = binding; refreshGate.invalidate()
            dailyFirstCover = nil
            toplists = []; newAlbums = []; topArtists = []
            albumPages.replace([], hasMore: false)
            state = .idle
            toplistRequests = [:]; toplistFetchedAt = [:]
            toplistTracks = [:]; toplistPreviousRanks = [:]; toplistGrowthRatios = [:]
            failedToplistIDs = []
            failedModules = []; moduleErrors = [:]; refreshError = nil
        }
        guard let ticket = refreshGate.begin(key: binding ?? "guest", lifetime: 1800, force: force) else {
            for chart in toplists.prefix(3) { await loadToplistTracks(id: chart.id) }
            await refreshRadarPlaylists(loggedIn: loggedIn, force: force)
            await refreshDailyCover(loggedIn: loggedIn, force: force)
            return
        }
        var success = false
        defer { refreshGate.finish(ticket, success: success) }
        if only == nil || only!.contains(.albums) { albumPages.invalidate() }
        loadingModules = only ?? [.features, .toplists, .albums, .artists]
        if toplists.isEmpty && newAlbums.isEmpty { state = .loading }

        let provider = MusicProviderContext.shared.current
        // Each module commits a complete batch and clears its own skeleton.
        // Slow modules never hold the rest of the page behind a loading state.
        @MainActor func acceptContent() -> Bool {
            !Task.isCancelled && refreshGate.accepts(ticket)
                && binding == MusicProviderContext.shared.authenticationKey
        }
        @MainActor @Sendable func loadCharts() async -> Bool {
            defer { if refreshGate.isCurrent(ticket) { loadingModules.remove(.toplists) } }
            if let only, !only.contains(.toplists) { return !failedModules.contains(.toplists) }
            // Platforms without a chart endpoint skip the module
            // like albums/artists do; firing it anyway failed every refresh
            // and left a permanent failure banner over a blank page.
            guard provider.supports(.toplists) else {
                moduleErrors[.toplists] = nil
                return true
            }
            let charts: [ToplistItem]
            do {
                charts = try await NeteaseAPI.toplists()
            } catch {
                if acceptContent() { moduleErrors[.toplists] = HomeShelfFailureText.message(for: error) }
                return false
            }
            guard acceptContent() else { return false }
            let leading = Self.homeToplistIDs.compactMap { id in charts.first { $0.id == id } }
            var seen = Set<Int>()
            let ordered = (leading + charts).filter { seen.insert($0.id).inserted }
            await withTaskGroup(of: Void.self) { group in
                for chart in ordered.prefix(3) {
                    group.addTask { await self.loadToplistTracks(id: chart.id, force: force) }
                }
            }
            guard acceptContent() else { return false }
            // 空结果保留上次成功架子，不整架消失。
            if !ordered.isEmpty || toplists.isEmpty { toplists = ordered }
            moduleErrors[.toplists] = nil
            state = .loaded
            return true
        }
        @MainActor @Sendable func loadAlbums() async -> Bool {
            defer { if refreshGate.isCurrent(ticket) { loadingModules.remove(.albums) } }
            if let only, !only.contains(.albums) { return !failedModules.contains(.albums) }
            guard provider.supports(.newAlbums) else {
                moduleErrors[.albums] = nil
                return true
            }
            let albums: [AlbumSummary]
            do {
                albums = try await NeteaseAPI.newAlbums(limit: 20)
            } catch {
                if acceptContent() { moduleErrors[.albums] = HomeShelfFailureText.message(for: error) }
                return false
            }
            guard acceptContent() else { return false }
            if !albums.isEmpty || newAlbums.isEmpty {
                newAlbums = albums
                albumPages.replace(albums, hasMore: albums.count == 20)
            }
            moduleErrors[.albums] = nil
            if !albums.isEmpty { state = .loaded }
            return true
        }
        @MainActor @Sendable func loadArtists() async -> Bool {
            defer { if refreshGate.isCurrent(ticket) { loadingModules.remove(.artists) } }
            if let only, !only.contains(.artists) { return !failedModules.contains(.artists) }
            guard provider.supports(.topArtists) else {
                moduleErrors[.artists] = nil
                return true
            }
            let artists: [ArtistSummary]
            do {
                artists = try await NeteaseAPI.topArtists()
            } catch {
                if acceptContent() { moduleErrors[.artists] = HomeShelfFailureText.message(for: error) }
                return false
            }
            guard acceptContent() else { return false }
            if !artists.isEmpty || topArtists.isEmpty { topArtists = artists.shuffled() }
            moduleErrors[.artists] = nil
            return true
        }
        @MainActor @Sendable func loadFeatures() async {
            defer { if refreshGate.isCurrent(ticket) { loadingModules.remove(.features) } }
            if let only, !only.contains(.features) { return }
            async let daily: Void = refreshDailyCover(loggedIn: loggedIn, force: force)
            async let radar: Void = refreshRadarPlaylists(loggedIn: loggedIn, force: force)
            _ = await (daily, radar)
        }
        async let chartsTask = loadCharts()
        async let albumsTask = loadAlbums()
        async let artistsTask = loadArtists()
        async let featuresTask: Void = loadFeatures()
        let (charts, albums, artists) = await (chartsTask, albumsTask, artistsTask)
        await featuresTask
        guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
        success = charts && albums && artists
        failedModules = Set([Module.toplists, .albums, .artists].filter { module in
            switch module {
            case .toplists: return !charts
            case .albums: return !albums
            case .artists: return !artists
            case .features: return false
            }
        })
        if success {
            refreshError = nil
        } else if let detail = [Module.toplists, .albums, .artists]
            .compactMap({ moduleErrors[$0] }).first {
            refreshError = String(localized: "部分推荐刷新失败：\(detail)")
        } else {
            refreshError = String(localized: "部分推荐刷新失败，请重试")
        }
        // One failed module never marks the whole page as an error while
        // other shelves (or last successful content) are on screen.
        state = toplists.isEmpty && newAlbums.isEmpty && topArtists.isEmpty && !success
            ? .error(refreshError ?? String(localized: "网络连接失败")) : .loaded
    }

    private func refreshDailyCover(loggedIn: Bool, force: Bool) async {
        guard loggedIn, MusicProviderContext.shared.current.supports(.dailySongs) else { dailyFirstCover = nil; return }
        let binding = MusicProviderContext.shared.authenticationKey
        await SidebarResources.daily.load(lifetime: 86_400, key: SidebarResources.dailyPeriod(), force: force) {
            try await NeteaseAPI.dailyRecommendSongs()
        }
        guard !Task.isCancelled, binding == MusicProviderContext.shared.authenticationKey else { return }
        dailyFirstCover = SidebarResources.daily.value.first?.album.picUrl
    }

    /// Banner retry re-runs only the failed modules, not the whole page.
    func reload(loggedIn: Bool) async {
        await load(loggedIn: loggedIn, force: true,
                   only: failedModules.isEmpty ? nil : failedModules)
    }

    /// Cache previews and request additional charts only as they become visible.
    func loadToplistTracks(id: Int, force: Bool = false, now: Date = Date()) async {
        if !force {
            guard toplistRequests[id] == nil else { return }
            if let fetchedAt = toplistFetchedAt[id], now.timeIntervalSince(fetchedAt) >= 0,
               now.timeIntervalSince(fetchedAt) < 1800 { return }
        }
        let request = UUID()
        let binding = MusicProviderContext.shared.authenticationKey
        toplistRequests[id] = request
        defer { if toplistRequests[id] == request { toplistRequests[id] = nil } }
        do {
            let tracks = try await fetchToplistPreview(id)
            try Task.checkCancellation()
            guard toplistRequests[id] == request, binding == MusicProviderContext.shared.authenticationKey else { return }
            toplistGrowthRatios[id] = tracks.growthRatios
            toplistPreviousRanks[id] = tracks.previousRanks
            toplistTracks[id] = tracks.tracks
            toplistFetchedAt[id] = now
            failedToplistIDs.remove(id)
        } catch {
            if !Task.isCancelled, toplistRequests[id] == request,
               binding == MusicProviderContext.shared.authenticationKey { failedToplistIDs.insert(id) }
        }
    }

    func retryToplistTracks(id: Int) async {
        failedToplistIDs.remove(id)
        await loadToplistTracks(id: id, force: true)
    }

    func refreshRadarPlaylists(loggedIn: Bool, force: Bool = false, now: Date = Date()) async {
        let authentication = MusicProviderContext.shared.authenticationKey
        if !loggedIn || radarAuthentication != authentication {
            radarPlaylists = []
            radarFetchedAt = nil
            radarRequest = nil
            radarError = nil
            radarAuthentication = authentication
        }
        guard loggedIn, MusicProviderContext.shared.current.supports(.radarPlaylists) else {
            radarPlaylists = []; radarError = nil; return
        }
        if !force {
            guard radarRequest == nil else { return }
            if let fetchedAt = radarFetchedAt,
               now.timeIntervalSince(fetchedAt) < 300,
               Calendar.current.isDate(fetchedAt, inSameDayAs: now) { return }
        }
        let request = UUID()
        radarRequest = request
        defer { if radarRequest == request { radarRequest = nil } }
        do {
            let fresh = try await fetchRadarPlaylists()
            guard !Task.isCancelled, radarRequest == request,
                  authentication == MusicProviderContext.shared.authenticationKey else { return }
            // Replace the whole successful snapshot: removals and reordering are source updates too.
            // 空结果不覆盖上次成功架子，避免整架消失。
            if !fresh.isEmpty || radarPlaylists.isEmpty {
                radarPlaylists = fresh
            }
            radarError = nil
            radarFetchedAt = now
        } catch {
            // Keep the previous snapshot; show the plain reason on
            // that shelf only, with its own retry.
            if !Task.isCancelled, radarRequest == request,
               authentication == MusicProviderContext.shared.authenticationKey {
                radarError = HomeShelfFailureText.message(for: error)
            }
        }
    }

    /// 单架子重试：只重拉失败的那个模块，其它架子不动。
    func retry(module: Module, loggedIn: Bool) async {
        await load(loggedIn: loggedIn, force: true, only: [module])
    }

    func retryRadar(loggedIn: Bool) async {
        await refreshRadarPlaylists(loggedIn: loggedIn, force: true)
    }


}

struct HomeView: View {
    @EnvironmentObject private var account: AccountStore

    var body: some View {
        if account.provider == .qishui {
            QishuiHomeView()
                .id(account.offlineScope)
        } else {
            StandardHomeView()
        }
    }
}

private struct StandardHomeView: View {
    var phoneLayout = PhonePageLayout()
    @ObservedObject private var albumPages = HomeViewModel.shared.albumPages
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var account: AccountStore
    /// NOT observed: observing the whole player re-evaluated this
    /// entire page on every progress/buffering publish (卡顿).
    /// Only the track identity is mirrored below.
    private let player = PlayerService.shared
    @State private var currentTrackID: Track.ID?
    @Environment(\.openDestination) private var openDestination
    @StateObject private var model = HomeViewModel.shared
    @StateObject private var suggestions = HomeSongSuggestionsModel.shared
    @StateObject private var discovery = HomeDiscoveryModel.shared
    @ObservedObject private var dailySongs = SidebarResources.daily
    @ObservedObject private var recents = SidebarResources.recents
    @State private var showSettings = false

    /// Phone home follows Apple Music （洋洋 2026-12-31): large title,
    /// account avatar top-right, featured cards first. Wider windows
    /// keep the previous toolbar and shelf order.
    private var isPhoneHome: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }

    @ViewBuilder
    var body: some View {
        #if os(iOS)
        if isPhoneHome {
            // 最近 / 识曲 / 设置 top-right buttons are gone on the phone:
            // 最近 lives in 我的， 设置 is a tab, 识曲 stays in 搜索 / 我的.
            // No top-right buttons on phone （洋洋 2026-12-31):
            // page sits up against the large title.
            pageContent
        } else {
            pageContent
                .toolbar {
                    // 三个按钮同属 .primaryAction，按声明顺序从左到右排：时钟 → 识曲 → 设置。
                    // 不要把时钟放回 .topBarTrailing：不同 placement 之间的相对顺序不由声明顺序决定。
                    ToolbarItem(placement: .primaryAction) {
                        NavigationLink(value: Destination.recents) {
                            Image(systemName: "clock")
                        }
                        .tint(.primary)
                        .accessibilityLabel("最近播放")
                        .accessibilityHint("打开最近播放的歌曲列表")
                    }
                    if account.provider == .netease {
                        ToolbarItem(placement: .primaryAction) {
                            NavigationLink(value: Destination.songRecognition) {
                                Image(systemName: "waveform")
                            }
                            .tint(.primary)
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
                        .tint(.primary)
                        .accessibilityLabel("设置")
                    }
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
        }
        #else
        pageContent
        #endif
    }

    private var pageContent: some View {
        ScenePreservingScrollView {
            homeBody
        }
        .loadingCrossfade(model.loadingModules)
        .background(Theme.LikedMusic.background(colorScheme))
        .appRootNavigationTitle(String(localized: "主页"))
        .task(id: suggestionReadiness) {
            // The liked library arrives after the profile when switching platforms.
            await refreshRecommendations()
        }
        .onReceive(player.$currentTrack.map { $0?.id }.removeDuplicates()) { currentTrackID = $0 }
        .task(id: currentTrackID) {
            // The "based on this song" list follows the playing track in real time:
            // the title switches the moment the track changes, the list follows
            // once the new fetch returns. The liked list keeps its own cache.
            await suggestions.refreshSong(for: player.currentTrack)
        }
        .panelRefresh(key: "home") { force in
            async let home: Void = model.load(loggedIn: account.isLoggedIn, force: force)
            async let shelves: Void = discovery.load(loggedIn: account.isLoggedIn, force: force)
            async let recentsLoad: Void = loadRecents(force: force)
            await refreshRecommendations(force: force)
            await home
            await shelves
            await recentsLoad
        }
        .safeAreaInset(edge: .top) {
            PanelRefreshFailure(message: model.refreshError) { Task { await model.reload(loggedIn: account.isLoggedIn) } }
        }
    }

    private var homeBody: some View {
        VStack(alignment: .leading, spacing: isPhoneHome ? 28 : 30) {
            if isPhoneHome {
                // Apple Music order: 专属精选推荐大卡 → 最近播放 → 其余架子。
                if !recommendedPlaylists.isEmpty {
                    featuredShelf
                } else if account.isLoggedIn,
                          discovery.failedSlots.contains(.playlists) {
                    shelfFailure(title: "专属精选推荐",
                                 message: discovery.slotErrors[.playlists] ?? String(localized: "推荐加载失败，请重试")) {
                        Task { await discovery.retry(slot: .playlists, loggedIn: account.isLoggedIn) }
                    }
                }
                if !recents.value.isEmpty {
                    recentTracksShelf
                } else if account.isLoggedIn, let message = recents.error {
                    shelfFailure(title: "最近播放", message: message) {
                        Task { await loadRecents(force: true) }
                    }
                }
            }
            if showsDailySongRows {
                dailySongRows
            }
            loadedBody
        }
        // Phone content sits right under the large title, Apple Music
        // style; wider windows keep the previous breathing room.
        .pageHeaderTopPadding(isPhoneHome ? 0 : phoneLayout.contentInset - 8)
        .padding(.bottom, phoneLayout.contentInset - 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 专属精选推荐 (phone): square cover cards. The earlier 250x320pt
    /// portrait cards cropped square covers and dwarfed every other
    /// shelf on a phone （洋洋 2026-12-31).
    private var featuredShelf: some View {
        Shelf(title: "专属精选推荐", spacing: 12, rowHeight: 176,
              itemCount: recommendedPlaylists.count,
              resetKey: recommendedPlaylists.first?.id,
              cardWidth: 176) { visibleCount in
            ForEach(recommendedPlaylists.prefix(visibleCount)) { playlist in
                NavigationLink(value: Destination.playlist(playlist.id)) {
                    featuredCard(playlist)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("推荐歌单：\(playlist.name)")
            }
        }
    }

    private func featuredCard(_ playlist: PlaylistSummary) -> some View {
        ZStack(alignment: .bottomLeading) {
            PlaylistArtwork(coverURL: playlist.coverURL?.resizedImageURL(640), playlistID: playlist.id)
                .frame(width: 176, height: 176)
                .background(.quaternary.opacity(0.45))
            LinearGradient(colors: [.clear, .black.opacity(0.62)],
                           startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 4) {
                Text(playlist.name)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if let copywriter = playlist.copywriter, !copywriter.isEmpty {
                    Text(copywriter)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 176, height: 176)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
        )
        .overlay(alignment: .topTrailing) {
            if playlist.playCount > 0 {
                PlayCountBadge(count: playlist.playCount)
                    .padding(Theme.Spacing.small)
            }
        }
        .shadow(color: .black.opacity(0.16), radius: 14, y: 7)
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// Changes only when the account or the presence of liked songs changes,
    /// so liking a single song does not replace the current batch.
    private var suggestionReadiness: String {
        let accountKey = account.provider == .netease
            ? account.authenticatedAccountID.map { "netease:\($0)" }
            : account.isLoggedIn ? "\(account.provider.rawValue):\(account.displayUserID)" : nil
        return "\(accountKey ?? "guest"):\(account.likedTrackIDs.isEmpty)"
    }

    private func refreshRecommendations(force: Bool = false) async {
        guard account.provider.supports(.personalizedSuggestions) else { return }
        let context = HomeSongSuggestionsModel.Context.current(account)
        if force {
            await suggestions.load(context: context, currentTrack: player.currentTrack)
        } else {
            await suggestions.loadIfNeeded(context: context, currentTrack: player.currentTrack)
        }
    }

    /// 推荐歌单：按歌单型栏位优先级取当前平台的数据。网易/QQ/酷狗直接用 .playlists；
    /// 波点没有 .playlists，用个性化歌单、宝藏歌单库、主题歌单补上（电台是最后的兜底）。
    private var recommendedPlaylists: [PlaylistSummary] {
        for slot in [HomeDiscoverySlot.playlists, .personalPlaylists, .treasurePlaylists, .themePlaylists, .radios] {
            if case .playlists(let lists) = discovery.contents[slot], !lists.isEmpty { return lists }
        }
        return []
    }

    /// Why Apple home content is gated, in plain words per grant state.
    private var appleAuthorizationMessage: String {
        switch AppleMusicAPI.shared.authorizationState {
        case .denied:
            return String(localized: "Apple Music 授权已被拒绝，请在系统设置中允许后，再点下方按钮重试")
        case .restricted:
            return String(localized: "此设备限制了 Apple Music 访问，暂时无法读取推荐与资料库")
        case .authorized, .notDetermined, .unsupported:
            return String(localized: "授权后可查看 Apple Music 推荐、我的歌单与最近播放")
        }
    }

    /// Apple library playlists for the home shelf, deduped by id.
    private var myPlaylists: [PlaylistSummary] {
        var seen = Set<Int>()
        return account.userPlaylists.filter { seen.insert($0.id).inserted }
    }

    /// One shelf's failure: title, diagnosable reason, retry for that
    /// shelf only. Same section rhythm as the shelves it stands in for.
    private func shelfFailure(title: LocalizedStringKey, message: String,
                              retry: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: title)
                .padding(.horizontal, Theme.Layout.contentInset)
            HStack(spacing: Theme.Spacing.control) {
                Text(message)
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Theme.Spacing.small)
                Button("重试", action: retry)
                    .frame(minHeight: 44)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
        .accessibilityElement(children: .contain)
    }

    /// 架子保留上次内容、这次刷新失败时的小提示行：原因加
    /// 单独重试，不重复架子标题，内容照常能用。
    private func shelfFailureNotice(message: String,
                                    retry: @escaping () -> Void) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            Text(message)
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Theme.Spacing.small)
            Button("重试", action: retry)
                .frame(minHeight: 44)
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .accessibilityElement(children: .contain)
    }

    /// 热门歌曲：先取 .trending；没有时用当前平台的歌曲型栏位补上
    ///（酷狗专属好歌/小众宝藏/新歌速递，波点偶遇心动单曲/相似推荐）。
    private var trendingSongs: [Track] {
        if case .songs(let songs) = discovery.contents[.trending], !songs.isEmpty { return songs }
        for slot in [HomeDiscoverySlot.forYou, .hiddenGems, .newSongs, .encounterSongs, .similarSongs] {
            if case .songs(let songs) = discovery.contents[slot], !songs.isEmpty { return songs }
        }
        return []
    }

    /// Cover size for the lower home shelves: compact on phone,
    /// shared 178pt on wider windows.
    private var shelfCoverSize: CGFloat { isPhoneHome ? 140 : Theme.Layout.cardSize }
    private var shelfRowHeight: CGFloat { isPhoneHome ? 140 + 84 : Theme.Layout.coverShelfHeight }

    private var loadedBody: some View {
        // Home order: 每日推荐 (top) → 最近播放 → 根据你喜爱的歌曲推荐 → 根据「X」为你推荐 → 推荐歌单 → 热门歌曲 → 雷达歌单 → 排行榜 → 新碟上架 → 推荐歌手.
        // Sections render only when their data is present.
        LazyVStack(alignment: .leading, spacing: 30) {
            // Apple MusicKit content needs the system grant: show the
            // authorization entry instead of a blank page.
            if account.provider == .apple, !account.isLoggedIn {
                HomeLoginPrompt(message: appleAuthorizationMessage)
                    .padding(.horizontal, Theme.Layout.contentInset)
            }

            if !isPhoneHome, !recents.value.isEmpty {
                recentTracksShelf
            } else if !isPhoneHome, account.isLoggedIn, let message = recents.error {
                shelfFailure(title: "最近播放", message: message) {
                    Task { await loadRecents(force: true) }
                }
            }

            if account.provider.supports(.personalizedSuggestions) { HomeSongRecommendationLists(model: suggestions) }

            if !isPhoneHome, !recommendedPlaylists.isEmpty {
                Shelf(title: "推荐歌单", rowHeight: shelfRowHeight,
                      itemCount: recommendedPlaylists.count, resetKey: recommendedPlaylists.first?.id, cardWidth: shelfCoverSize) { visibleCount in
                    ForEach(recommendedPlaylists.prefix(visibleCount)) { playlist in
                        NavigationLink(value: Destination.playlist(playlist.id)) {
                            CoverCardBody(coverURL: playlist.coverURL?.resizedImageURL(640),
                                          playlistID: playlist.id,
                                          title: playlist.name, subtitle: playlist.copywriter,
                                          playCount: playlist.playCount, size: shelfCoverSize) {
                                playPlaylist(playlist.id)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // A failed shelf explains itself and retries alone; it never
            // hides the shelves around it.
            if !isPhoneHome, recommendedPlaylists.isEmpty, account.isLoggedIn,
               discovery.failedSlots.contains(.playlists) {
                shelfFailure(title: "推荐歌单",
                             message: discovery.slotErrors[.playlists] ?? String(localized: "推荐加载失败，请重试")) {
                    Task { await discovery.retry(slot: .playlists, loggedIn: account.isLoggedIn) }
                }
            }

            // Apple 我的歌单（资料库歌单）与推荐同架式；数据来自账号资料库，
            // 刷新失败时保留上次列表（AccountStore 不清空）。
            if account.provider == .apple, account.isLoggedIn, !myPlaylists.isEmpty {
                Shelf(title: "我的歌单", rowHeight: shelfRowHeight,
                      itemCount: myPlaylists.count, resetKey: myPlaylists.first?.id, cardWidth: shelfCoverSize) { visibleCount in
                    ForEach(myPlaylists.prefix(visibleCount)) { playlist in
                        NavigationLink(value: Destination.playlist(playlist.id)) {
                            CoverCardBody(coverURL: playlist.coverURL?.resizedImageURL(640),
                                          playlistID: playlist.id,
                                          title: playlist.name, subtitle: playlist.copywriter,
                                          playCount: playlist.playCount, size: shelfCoverSize) {
                                playPlaylist(playlist.id)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !trendingSongs.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    SectionHeader(title: "热门歌曲")
                        .padding(.horizontal, Theme.Layout.contentInset)
                    TrackListView(tracks: Array(trendingSongs.prefix(30)))
                        .padding(.horizontal, Theme.Layout.contentInset - 10)
                }
            } else if account.isLoggedIn, discovery.failedSlots.contains(.trending) {
                shelfFailure(title: "热门歌曲",
                             message: discovery.slotErrors[.trending] ?? String(localized: "推荐加载失败，请重试")) {
                    Task { await discovery.retry(slot: .trending, loggedIn: account.isLoggedIn) }
                }
            }

            if !model.radarPlaylists.isEmpty {
                Shelf(title: "雷达歌单", rowHeight: shelfRowHeight,
                      itemCount: model.radarPlaylists.count, resetKey: model.radarPlaylists.first?.id, cardWidth: shelfCoverSize) { visibleCount in
                    ForEach(model.radarPlaylists.prefix(visibleCount)) { radar in
                        NavigationLink(value: Destination.radarPlaylist(radar.id)) {
                            CoverCardBody(coverURL: radar.coverURL?.resizedImageURL(640),
                                          playlistID: radar.id,
                                          title: radar.title, subtitle: radar.subtitle,
                                          size: shelfCoverSize) {
                                playPlaylist(radar.id)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                if let message = model.radarError {
                    shelfFailureNotice(message: message) {
                        Task { await model.retryRadar(loggedIn: account.isLoggedIn) }
                    }
                }
            } else if account.isLoggedIn, let message = model.radarError {
                shelfFailure(title: "雷达歌单", message: message) {
                    Task { await model.retryRadar(loggedIn: account.isLoggedIn) }
                }
            }

            if !model.toplists.isEmpty {
                Shelf(title: "排行榜", rowHeight: shelfRowHeight,
                      itemCount: model.toplists.count, resetKey: model.toplists.first?.id, cardWidth: shelfCoverSize) { visibleCount in
                    ForEach(model.toplists.prefix(visibleCount)) { toplist in
                        NavigationLink(value: Destination.playlist(toplist.id)) {
                            toplistCard(toplist, size: shelfCoverSize)
                        }
                        .buttonStyle(.plain)
                    }
                }
                if model.failedModules.contains(.toplists) {
                    shelfFailureNotice(message: model.moduleErrors[.toplists]
                                       ?? String(localized: "这个架子没加载出来，点重试")) {
                        Task { await model.retry(module: .toplists, loggedIn: account.isLoggedIn) }
                    }
                }
            } else if model.failedModules.contains(.toplists) {
                shelfFailure(title: "排行榜",
                             message: model.moduleErrors[.toplists]
                                ?? String(localized: "这个架子没加载出来，点重试")) {
                    Task { await model.retry(module: .toplists, loggedIn: account.isLoggedIn) }
                }
            }

            if !model.newAlbums.isEmpty {
                Shelf(title: "新碟上架", rowHeight: shelfRowHeight,
                      itemCount: albumPages.items.count, resetKey: albumPages.items.first?.id,
                      loading: albumPages.loading { limit, offset in
                          let items = try await NeteaseAPI.newAlbums(limit: limit, offset: offset)
                          return .init(items: items, hasMore: items.count == limit)
                      }, cardWidth: shelfCoverSize) { visibleCount in
                    ForEach(albumPages.items.prefix(visibleCount)) { album in
                        albumCard(album, size: shelfCoverSize)
                    }
                }
                if model.failedModules.contains(.albums) {
                    shelfFailureNotice(message: model.moduleErrors[.albums]
                                       ?? String(localized: "这个架子没加载出来，点重试")) {
                        Task { await model.retry(module: .albums, loggedIn: account.isLoggedIn) }
                    }
                }
            } else if model.failedModules.contains(.albums) {
                shelfFailure(title: "新碟上架",
                             message: model.moduleErrors[.albums]
                                ?? String(localized: "这个架子没加载出来，点重试")) {
                    Task { await model.retry(module: .albums, loggedIn: account.isLoggedIn) }
                }
            }

            if !model.topArtists.isEmpty {
                Shelf(title: "推荐歌手", itemCount: model.topArtists.count,
                      resetKey: model.topArtists.first?.id) { visibleCount in
                    ForEach(model.topArtists.prefix(visibleCount)) { artist in
                        artistCard(artist)
                    }
                }
                if model.failedModules.contains(.artists) {
                    shelfFailureNotice(message: model.moduleErrors[.artists]
                                       ?? String(localized: "这个架子没加载出来，点重试")) {
                        Task { await model.retry(module: .artists, loggedIn: account.isLoggedIn) }
                    }
                }
            } else if model.failedModules.contains(.artists) {
                shelfFailure(title: "推荐歌手",
                             message: model.moduleErrors[.artists]
                                ?? String(localized: "这个架子没加载出来，点重试")) {
                    Task { await model.retry(module: .artists, loggedIn: account.isLoggedIn) }
                }
            }

            PlayerClearanceSpacer()
        }
    }

    // MARK: - Daily song rows

    /// QQ, Kugou and Bodian have no radar playlists, so two lone feature cards would leave
    /// the row mostly empty; show the daily songs themselves instead.
    /// NetEase shows the daily row too: its 私人漫游 lives there as a pill now,
    /// next to where 猜你喜欢 sits for QQ.
    private var showsDailySongRows: Bool {
        account.isLoggedIn && [.qq, .kugou, .bodian, .netease].contains(account.provider)
            && account.provider.supports(.dailySongs)
    }

    private var dailySongRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                SectionHeader(title: LocalizedStringKey(account.provider.dailySongsTitle),
                              action: { openDestination(.daily) })
                Spacer(minLength: Theme.Spacing.small)
                if account.provider == .qq {
                    Button { player.startFM(qqScene: .guessYouLike) } label: {
                        Label("猜你喜欢", systemImage: "music.note")
                            .font(Theme.Typography.secondary.weight(.medium))
                    }
                    .compatGlassButtonStyle()
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                }
                if account.provider.supports(.personalFM) {
                    Button { player.startFM() } label: {
                        Label("私人漫游", systemImage: "wave.3.right")
                            .font(Theme.Typography.secondary.weight(.medium))
                    }
                    .compatGlassButtonStyle()
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, minHeight: HomeLayout.headerHeight, alignment: .leading)
            .padding(.bottom, HomeLayout.headerSpacing)
            .padding(.horizontal, phoneLayout.contentInset)
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 0.5)
                .padding(.bottom, Theme.Spacing.control)
                .padding(.horizontal, phoneLayout.contentInset)
            if dailySongs.value.isEmpty, model.loadingModules.contains(.features) {
                MusicLibraryLoadingView(rowsPerColumn: 3, scrollsHorizontally: true,
                                        showsHorizontalPanel: false,
                                        horizontalInset: Theme.Layout.trackListInset,
                                        fixedColumnWidth: Theme.Layout.homeSongColumnWidth)
            } else if dailySongs.value.isEmpty {
                Text("暂无每日推荐")
                    .font(Theme.Typography.secondary).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                MusicTrackPanel(tracks: dailySongs.value, scrollsHorizontally: true,
                                horizontalRowLimit: 3, horizontalInset: Theme.Layout.trackListInset, fixedColumnWidth: Theme.Layout.homeSongColumnWidth,
                                showsHorizontalPanel: false, source: .daily, context: .daily,
                                showsRowSeparators: false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("homeDailySongRows")
    }

    // MARK: - 最近播放

    /// iMusic 主页的最近播放架：标题＋横向封面卡，取服务端最近播放的前 12 首。
    /// 数据就是最近播放页那一份（SidebarResources.recents，60 秒缓存）；
    /// Heartbeat 没有 iMusic 那种本机播放历史，所以没登录时这个区不显示。
    private var recentTracksShelf: some View {
        let records = Array(recents.value.prefix(12))
        // Phone cards stay compact so covers do not dominate the
        // page; wider windows keep the shared 178pt cover size.
        let cardSize: CGFloat = isPhoneHome ? 132 : Theme.Layout.cardSize
        return Shelf(title: "最近播放", seeAll: { openDestination(.recents) },
                     rowHeight: isPhoneHome ? 132 + 52 : Theme.Layout.coverShelfHeight,
                     itemCount: records.count, resetKey: records.first?.id,
                     cardWidth: cardSize) { visibleCount in
            ForEach(records.prefix(visibleCount)) { record in
                Button {
                    player.play(tracks: records.map(\.song), source: .none,
                                startAt: record.song, context: .recents)
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        TrackArtworkImage(track: record.song, size: 512)
                            .frame(width: cardSize, height: cardSize)
                            .background(.quaternary.opacity(0.45))
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                            )
                        Text(record.song.name)
                            .font(Theme.Typography.cardTitle)
                            .lineLimit(1)
                        Text(record.song.artistNames)
                            .font(Theme.Typography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(width: cardSize, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("播放最近听过的歌曲：\(record.song.name)，\(record.song.artistNames)")
            }
        }
    }

    /// 和最近播放页同一份 60 秒缓存、同一个登录守卫；没登录时抛错，区保持隐藏。
    private func loadRecents(force: Bool = false) async {
        await recents.load(lifetime: 60, force: force) {
            guard account.isLoggedIn else { throw NeteaseAPIError.needLogin }
            return try await NeteaseAPI.recentSongs(limit: account.provider == .kugou ? 500 : 100)
        }
    }

    // MARK: - Cards

    /// iMusic's toplist card: square cover with the update frequency overlaid at the bottom.
    private func toplistCard(_ toplist: ToplistItem, size: CGFloat = Theme.Layout.cardSize) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottomLeading) {
                PlaylistArtwork(coverURL: toplist.coverImgUrl?.resizedImageURL(640), playlistID: toplist.id)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                Text(toplist.updateFrequency ?? "")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(8)
            }
            .frame(width: size, height: size)
            Text(toplist.name)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(width: size, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func albumCard(_ album: AlbumSummary, size: CGFloat) -> some View {
        NavigationLink(value: Destination.album(album.id)) {
            CoverCardBody(
                coverURL: album.picUrl?.resizedImageURL(640),
                title: album.name,
                subtitle: album.artistName,
                size: size,
                cornerRadius: HomeLayout.coverCornerRadius
            ) {
                Task {
                    if let detail = try? await NeteaseAPI.album(id: album.id) {
                        player.play(tracks: detail.songs, source: .album(album.id),
                                    context: .album(id: album.id, name: album.name))
                    }
                }
            }
        }
        .buttonStyle(.interactiveCard)
    }

    private func artistCard(_ artist: ArtistSummary) -> some View {
        NavigationLink(value: Destination.artist(artist.id)) {
            VStack(spacing: Theme.Spacing.small) {
                CachedAsyncImage(url: artist.picUrl?.resizedImageURL(384), animated: false)
                    .frame(width: 128, height: 128)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                Text(artist.name)
                    .font(Theme.Typography.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .frame(width: 140)
        }
        .buttonStyle(.interactiveCard)
    }

    private func playPlaylist(_ id: Int) {
        Task {
            guard let detail = try? await NeteaseAPI.playlistDetail(id: id) else { return }
            var tracks = detail.playlist.tracks
            if tracks.isEmpty {
                let ids = detail.playlist.trackIds.map(\.id)
                tracks = (try? await NeteaseAPI.songDetails(ids: Array(ids.prefix(500))))?.songs ?? []
            }
            player.play(tracks: tracks, source: .playlist(id),
                        context: .playlist(id: id, name: detail.playlist.name))
        }
    }
}

/// Apple Music-style account avatar at the phone home's top right
/// (36pt): the current account's avatar (including a custom-picked
/// one, which is what `profile.avatarUrl` carries), tapping opens 我的.
struct HomeAvatarButton: View {
    @EnvironmentObject private var account: AccountStore
    @Environment(\.selectPhoneTab) private var selectPhoneTab

    private var avatarURL: URL? {
        guard let avatarUrl = account.profile?.avatarUrl else { return nil }
        return avatarUrl.resizedImageURL(128)
    }

    var body: some View {
        Button {
            selectPhoneTab(.library)
        } label: {
            ZStack {
                Circle().fill(.quaternary.opacity(0.45))
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(.secondary)
                CachedAsyncImage(
                    url: avatarURL,
                    animated: false)
                    .frame(width: 36, height: 36)
                    .clipShape(Circle())
            }
            .frame(width: 36, height: 36)
            .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
            .contentShape(Circle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel("我的")
        .accessibilityHint("打开我的页面")
    }
}

/// Card body without its own Button wrapper (for use inside NavigationLink).
struct CoverCardBody: View {
    let coverURL: URL?
    var playlistID: Int?
    let title: String
    var subtitle: String?
    var playCount: Int = 0
    var size: CGFloat = Theme.Layout.cardSize
    var cornerRadius: CGFloat = Theme.Radius.cover
    var reservesTitleSpace = false
    var onPlay: (() -> Void)?

    @State private var isHovering = false
    @Environment(\.flexibleCardWidth) private var flexibleWidth

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            artwork
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(
                            LinearGradient(colors: [.white.opacity(0.35), .primary.opacity(0.10)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing),
                            lineWidth: 0.8)
                )
                .shadow(color: .black.opacity(0.16), radius: 14, y: 7)
                .overlay(alignment: .topTrailing) {
                    if playCount > 0 {
                        PlayCountBadge(count: playCount)
                            .padding(Theme.Spacing.small)
                    }
                }
                // No .drawingGroup(): flattening would re-rasterize the
                // whole card bitmap every time a cover arrives mid-scroll;
                // iMusic's cards use this same layer stack without it.
                .overlay(alignment: .bottomLeading) {
                    if let onPlay {
                        PlayOverlayButton(visible: isHovering, action: onPlay)
                            .padding(Theme.Spacing.small)
                    }
                }

            Text(title)
                .font(Theme.Typography.body.weight(.medium))
                .lineLimit(2, reservesSpace: reservesTitleSpace)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)
                .frame(maxWidth: flexibleWidth ? .infinity : size, alignment: .leading)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(Theme.Typography.caption)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: flexibleWidth ? .infinity : size, alignment: .leading)
            }
        }
        .frame(maxWidth: flexibleWidth ? .infinity : size, alignment: .leading)
        .contentShape(Rectangle())
        #if os(macOS)
        .scrollAwareHover { isHovering = $0 }
        #endif
    }

    @ViewBuilder
    private var artwork: some View {
        if flexibleWidth {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    PlaylistArtwork(coverURL: coverURL, playlistID: playlistID,
                                    displayPoints: size)
                }
        } else {
            PlaylistArtwork(coverURL: coverURL, playlistID: playlistID,
                            displayPoints: size)
                .frame(width: size, height: size)
        }
    }
}


/// Playlist rows with chart position in the trailing duration slot.
struct HomeToplistsSection: View {
    @ObservedObject var model: HomeViewModel
    let contentInset: CGFloat
    @Environment(\.openDestination) private var openDestination
    // Read, not observed: playback updates must not rebuild every chart row.
    private let player = PlayerService.shared
    var phoneLayout = PhonePageLayout()

    init(model: HomeViewModel, contentInset: CGFloat) {
        self.model = model
        self.contentInset = contentInset
    }

    @ScaledMetric(relativeTo: .body) private var chartRowHeight: CGFloat = Theme.Layout.trackRowHeight

    /// Chart header row, its divider block, then ten song rows 1pt apart like the song shelves.
    private var toplistHeight: CGFloat {
        chartRowHeight + HomeToplistPreview.dividerBlockHeight + chartRowHeight * 10 + 9
    }

    var body: some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            NavigationLink(value: Destination.toplists) {
                HStack(spacing: Theme.Spacing.small) {
                    Text("排行榜").font(Theme.Typography.sectionTitle.bold())
                    DisclosureChevron()
                }
                .foregroundStyle(.primary)
                .frame(minHeight: HomeLayout.headerHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("查看全部排行榜")
            .padding(.horizontal, contentInset)

            if model.loadingModules.contains(.toplists) {
                MusicLibraryLoadingView(rowsPerColumn: 10, scrollsHorizontally: true,
                                        showsHorizontalPanel: false,
                                        horizontalInset: Theme.Layout.trackListInset,
                                        fixedColumnWidth: Theme.Layout.homeSongColumnWidth)
            } else {
                GeometryReader { geometry in
                    // Same column geometry as the home song shelves.
                    let available = geometry.size.width - 2 * Theme.Layout.trackListInset
                    let peek: CGFloat = phoneLayout.isEnabled && model.toplists.count > 1 ? 20 : 0
                    let width = max(1, min(Theme.Layout.homeSongColumnWidth, available - peek))
                    HorizontalPagingScrollView(itemCount: model.toplists.count,
                                               resetKey: model.toplists.first?.id, pageSize: 3,
                                               horizontalInset: Theme.Layout.trackListInset,
                                               spacing: Theme.Spacing.group) { visibleCount in
                        LazyHStack(alignment: .top, spacing: Theme.Spacing.group) {
                            ForEach(model.toplists.prefix(visibleCount)) { chart in
                                HomeToplistPreview(
                                    chart: chart,
                                    reservedHeight: toplistHeight,
                                    tracks: model.toplistTracks[chart.id],
                                    previousRanks: model.toplistPreviousRanks[chart.id] ?? [:],
                                    growthRatios: model.toplistGrowthRatios[chart.id] ?? [:],
                                    failed: model.failedToplistIDs.contains(chart.id),
                                    onRetry: { Task { await model.retryToplistTracks(id: chart.id) } },
                                    onOpen: { openDestination(.playlist(chart.id)) },
                                    onPlay: { track, tracks in
                                        player.play(tracks: tracks, source: .playlist(chart.id), startAt: track,
                                                    context: .playlist(id: chart.id, name: chart.name))
                                    }
                                )
                                .equatable()
                                .frame(width: width)
                                .task { await model.loadToplistTracks(id: chart.id) }
                            }
                        }
                    } placeholder: {
                        EmptyView()
                    }
                }
                .frame(height: model.toplists.isEmpty ? 0 : toplistHeight)
            }
        }
    }
}

/// Equatable on its data only: one chart finishing its load must not rebuild
/// the ten rows of every other chart. The closures act on the same chart id.
private struct HomeToplistPreview: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.chart.id == rhs.chart.id && lhs.chart.name == rhs.chart.name
            && lhs.chart.coverImgUrl == rhs.chart.coverImgUrl
            && lhs.chart.updateFrequency == rhs.chart.updateFrequency
            && lhs.reservedHeight == rhs.reservedHeight && lhs.failed == rhs.failed
            && lhs.tracks?.map(\.id) == rhs.tracks?.map(\.id)
            && lhs.previousRanks == rhs.previousRanks && lhs.growthRatios == rhs.growthRatios
    }

    let chart: ToplistItem
    let reservedHeight: CGFloat
    let tracks: [Track]?
    let previousRanks: [Int: Int]
    let growthRatios: [Int: Double]
    let failed: Bool
    let onRetry: () -> Void
    let onOpen: () -> Void
    let onPlay: (Track, [Track]) -> Void

    /// Divider plus the space above and below it.
    static let dividerBlockHeight: CGFloat = Theme.Spacing.small * 2 + 0.5

    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = Theme.Layout.trackRowHeight
    @ScaledMetric(relativeTo: .body) private var artworkSize: CGFloat = Theme.Layout.trackArtworkSize

    private var contentMinHeight: CGFloat { reservedHeight - rowHeight - Self.dividerBlockHeight }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The chart header is laid out exactly like a song row.
            Button(action: onOpen) {
                HStack(spacing: Theme.Spacing.control) {
                    PlaylistArtwork(coverURL: chart.coverImgUrl?.resizedImageURL(160), playlistID: chart.id)
                        .frame(width: artworkSize, height: artworkSize)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                        Text(chart.name)
                            .font(Theme.Typography.trackTitle)
                            .lineLimit(1)
                        if let frequency = chart.updateFrequency, !frequency.isEmpty {
                            Text(frequency)
                                .font(Theme.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    DisclosureChevron()
                        .frame(width: TrackRow.chartRankColumnWidth)
                }
                .padding(.horizontal, Theme.Layout.trackRowHorizontalInset)
                .foregroundStyle(.primary)
                .frame(height: rowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.bottom, Theme.Spacing.small)
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 0.5)
                .padding(.horizontal, Theme.Layout.trackRowHorizontalInset)
                .padding(.bottom, Theme.Spacing.small)
            if let tracks, !tracks.isEmpty {
                LazyVStack(spacing: 1) {
                    ForEach(Array(tracks.prefix(10).enumerated()), id: \.element.id) { index, track in
                        TrackRow(track: track, index: index + 1, style: .likedMusic,
                                 showsLikeButton: false,
                                 showsAlbumSubtitle: true,
                                 chartRank: index + 1, previousChartRank: previousRanks[track.id],
                                 chartGrowthRatio: growthRatios[track.id]) {
                            onPlay(track, tracks)
                        }
                        .accessibilityLabel("第 \(index + 1) 名，\(track.name)，\(track.artistNames)")
                    }
                }
            } else if failed {
                VStack(spacing: Theme.Spacing.control) {
                    Text("榜单歌曲加载失败").foregroundStyle(.secondary)
                    Button("重试", action: onRetry).frame(minHeight: 44)
                }
                .frame(maxWidth: .infinity, minHeight: contentMinHeight)
            } else if tracks != nil {
                Text("暂无榜单歌曲")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: contentMinHeight)
            } else {
                ProgressView("正在加载榜单")
                    .frame(maxWidth: .infinity, minHeight: contentMinHeight)
            }
        }
        .frame(maxWidth: .infinity, minHeight: reservedHeight, alignment: .topLeading)
    }
}
