import SwiftUI

private struct ExploreCategoryChip: Identifiable, Equatable {
    let id: String
    let title: String
    var qqCategoryID: Int? = nil
}

@MainActor
final class ExploreViewModel: ObservableObject {
    static let categories: [String] = [
        "全部", "推荐歌单", "精品歌单", "排行榜", "官方",
        "华语", "流行", "摇滚", "民谣", "电子", "轻音乐", "说唱", "爵士", "古典",
        "影视原声", "ACG", "古风", "怀旧", "治愈", "放松", "伤感", "快乐",
        "学习", "工作", "运动", "驾车", "夜晚",
    ]

    @Published var selectedCategory = "全部"
    @Published var playlists: [PlaylistSummary] = []
    @Published var toplists: [ToplistItem] = []
    @Published var isLoading = false
    @Published var hasMore = true
    @Published private var qqCategories: [ExploreCategoryChip] = []
    @Published private(set) var qqCategoriesFailed = false
    /// QQ's real category titles from the API, for the search browse cards.
    var qqCategoryTitles: [String] { qqCategories.map(\.title) }
    private let qqCategoryRefresh = PanelRefreshGate()
    private var offset = 0
    private var highQualityBefore = 0
    private var exposureIDs: [UInt64] = []
    private var loadTask: Task<Void, Never>?

    @Published var errorMessage: String?
    private struct Snapshot {
        var playlists: [PlaylistSummary]
        var toplists: [ToplistItem]
        var offset: Int
        var before: Int
        var exposureIDs: [UInt64]
        var hasMore: Bool
        var fetchedAt: Date
    }
    /// Shared across model instances: a category page whose model is recreated
    /// must restore its previous playlists synchronously instead of flashing
    /// skeletons and refetching. This is only a cache: in-flight requests
    /// stay per-instance (requestID/loadTask).
    private static var snapshots: [String: Snapshot] = [:]
    private var requestID = UUID()
    private var authentication: String?

    fileprivate func categoryChips(for provider: MusicProvider) -> [ExploreCategoryChip] {
        let builtIn = provider.exploreCategories.map { ExploreCategoryChip(id: $0, title: $0) }
        return provider == .qq ? builtIn + qqCategories : builtIn
    }

    func refreshQQCategories(force: Bool = false) async {
        guard MusicProviderContext.shared.current == .qq,
              let request = qqCategoryRefresh.begin(key: "qq", lifetime: 900, force: force) else { return }
        var success = false
        defer { qqCategoryRefresh.finish(request, success: success) }
        do {
            let categories = try await QQMusicAPI.shared.playlistCategories()
            guard qqCategoryRefresh.accepts(request), MusicProviderContext.shared.current == .qq else { return }
            qqCategories = categories.map {
                ExploreCategoryChip(id: "qq-category-\($0.id)", title: $0.name, qqCategoryID: $0.id)
            }
            if selectedCategory.hasPrefix("qq-category-"), !qqCategories.contains(where: { $0.id == selectedCategory }) {
                select("全部")
            }
            success = true
            qqCategoriesFailed = false
        } catch {
            guard qqCategoryRefresh.accepts(request), MusicProviderContext.shared.current == .qq else { return }
            qqCategoriesFailed = qqCategories.isEmpty
        }
    }

    func select(_ category: String) {
        guard category != selectedCategory else { return }
        loadTask?.cancel()
        requestID = UUID()
        isLoading = false
        selectedCategory = category
        restore(category)
        loadTask = Task { await refresh() }
    }

    private func restore(_ category: String) {
        let saved = Self.snapshots[category]
        playlists = saved?.playlists ?? []
        toplists = saved?.toplists ?? []
        offset = saved?.offset ?? 0
        highQualityBefore = saved?.before ?? 0
        exposureIDs = saved?.exposureIDs ?? []
        hasMore = saved?.hasMore ?? true
        errorMessage = nil
        prefetchCovers(playlists)
    }

    /// Warm the cover cache for the shelf window that is about to appear
    /// (plus the next one), so the cards show pixels instead of placeholders
    /// when the shelf scrolls into view — and still show them after the
    /// shelf is recreated on a tab re-entry.
    private func prefetchCovers(_ items: [PlaylistSummary]) {
        let urls = items.prefix(24).compactMap { $0.coverURL?.resizedImageURL(640) }
        guard !urls.isEmpty else { return }
        Task { await ImageCache.shared.prefetch(urls: urls) }
    }

    func refresh(force: Bool = false) async {
        let binding = MusicProviderContext.shared.authenticationKey
        if binding != authentication {
            authentication = binding
            Self.snapshots = [:]
            requestID = UUID(); isLoading = false
            restore(selectedCategory)
        }
        // 各平台分类不同（酷狗没有“全部”），当前分类不存在时回到该平台的第一个分类。
        // QQ 的真实分类来自接口：先拉一份再校验，否则刚点的 QQ 分类会被当成不存在而跳回“全部”。
        if MusicProviderContext.shared.current == .qq {
            await refreshQQCategories(force: force)
        }
        let chips = categoryChips(for: MusicProviderContext.shared.current)
        if !chips.contains(where: { $0.id == selectedCategory }) {
            selectedCategory = chips.first?.id ?? "全部"
            restore(selectedCategory)
        }
        if !force, let saved = Self.snapshots[selectedCategory], Date().timeIntervalSince(saved.fetchedAt) < 900 { return }
        await loadMore(reset: true)
    }

    func loadMore(reset: Bool = false) async {
        guard reset || (!isLoading && hasMore) else { return }
        let request = UUID()
        requestID = request
        let category = selectedCategory
        let binding = MusicProviderContext.shared.authenticationKey
        let provider = MusicProviderContext.shared.current
        // 浏览卡片按标题导航（"qq-category-123" 只是内部 id），所以按标题也能找到对应的 QQ 分类。
        let qqCategoryID = provider == .qq ? qqCategories.first { $0.id == category || $0.title == category }?.qqCategoryID : nil
        let bodianCategory = provider == .bodian ? BodianMusicAPI.playlistCategories.first { $0.name == category }?.id : nil
        let kugouSort = provider == .kugou ? KugouMusicAPI.PlaylistSort.allCases.first { $0.title == category } : nil
        let requestedOffset = reset ? 0 : offset
        let requestedBefore = reset ? 0 : highQualityBefore
        let requestedExposure = reset ? [] : exposureIDs
        isLoading = true
        defer { if requestID == request { isLoading = false } }
        do {
            var fresh: [PlaylistSummary] = []
            var charts: [ToplistItem] = []
            var more = false
            var before = 0
            var nextExposure = requestedExposure
            switch (provider, category, qqCategoryID) {
            case (.qq, _, let id?):
                let page = try await PlatformMusicAPI.shared.qqCategoryPlaylists(id: id, page: requestedOffset)
                fresh = page.items
                more = page.more
            case (.qishui, "全部", _), (.qishui, "推荐歌单", _):
                let page = try await PlatformMusicAPI.shared.qishuiFeaturedPlaylists(excluding: requestedExposure)
                fresh = page.playlists
                var seen = Set(requestedExposure)
                nextExposure += page.exposureIDs.filter { seen.insert($0).inserted }
                more = page.hasMore && nextExposure.count > requestedExposure.count
            case (.bodian, _, _) where bodianCategory != nil:
                let page = try await PlatformMusicAPI.shared.bodianCategoryPlaylists(id: bodianCategory!, limit: 50, offset: requestedOffset)
                fresh = page.playlists
                more = page.hasMore
            case (.kugou, _, _) where kugouSort != nil:
                // 酷狗分类每次固定返回 40 个，没有下一页。
                fresh = try await PlatformMusicAPI.shared.kugouSortedPlaylists(kugouSort!)
            case (_, "排行榜", _): charts = try await NeteaseAPI.toplists()
            case (_, "推荐歌单", _): fresh = try await NeteaseAPI.personalizedPlaylists(limit: 100)
            case (_, "精品歌单", _):
                let result = try await NeteaseAPI.highQualityPlaylists(before: requestedBefore)
                fresh = result.playlists; before = result.lasttime ?? 0; more = result.more ?? false
            default:
                let result = try await NeteaseAPI.topPlaylists(category: category, offset: requestedOffset)
                fresh = result.playlists; more = (result.more ?? false) && requestedOffset + 50 < 500
            }
            guard !Task.isCancelled, requestID == request, selectedCategory == category,
                  binding == MusicProviderContext.shared.authenticationKey else { return }
            let existing = reset ? Set<Int>() : Set(playlists.map(\.id))
            let additions = fresh.filter { !existing.contains($0.id) }
            playlists = (reset ? [] : playlists) + additions
            toplists = charts
            offset = requestedOffset + (qqCategoryID == nil ? 50 : 1); highQualityBefore = before
            exposureIDs = nextExposure
            hasMore = more && ((provider != .qishui && qqCategoryID == nil) || !additions.isEmpty)
            errorMessage = nil
            Self.snapshots[category] = Snapshot(playlists: playlists, toplists: toplists, offset: offset,
                                           before: before, exposureIDs: exposureIDs, hasMore: hasMore,
                                           fetchedAt: reset ? Date() : Self.snapshots[category]?.fetchedAt ?? Date())
            prefetchCovers(additions)
        } catch {
            guard !Task.isCancelled, requestID == request else { return }
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Toplist page (MeloX style)

/// MeloX's ToplistsView: 官方榜 / 全球榜 sections (a single 全部 section
/// when nothing is official — which is also the case on other platforms,
/// whose charts carry no ToplistType), each a grid of square cover cards
/// with title + update frequency. Data still comes from
/// NeteaseAPI.toplists(), which dispatches to the current platform.
struct ToplistsView: View {
    @State private var toplists: [ToplistItem] = []
    @State private var errorMessage: String?
    @State private var reloadToken = 0

    private var officialToplists: [ToplistItem] { toplists.filter(\.isOfficialToplist) }
    private var globalToplists: [ToplistItem] { toplists.filter { !$0.isOfficialToplist } }

    var body: some View {
        Group {
            if toplists.isEmpty, let errorMessage {
                ErrorStateView(message: errorMessage) { reloadToken += 1 }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if toplists.isEmpty {
                ProgressView("正在加载排行榜…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                content
            }
        }
        .navigationTitle("排行榜")
        .task(id: reloadToken) {
            guard toplists.isEmpty else { return }
            await load()
        }
    }

    private var content: some View {
        ScenePreservingScrollView {
            LazyVStack(alignment: .leading, spacing: 30) {
                if officialToplists.isEmpty {
                    toplistSection(title: "全部", items: toplists)
                } else {
                    toplistSection(title: "官方榜", items: officialToplists)
                    if !globalToplists.isEmpty {
                        toplistSection(title: "全球榜", items: globalToplists)
                    }
                }
                PlayerClearanceSpacer()
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 28)
        }
        .refreshable {
            toplists = []
            await load()
        }
    }

    private func toplistSection(title: String, items: [ToplistItem]) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.title2.bold())
                Spacer()
                Text("共\(items.count)个榜单")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            CardGrid {
                ForEach(items) { toplist in
                    NavigationLink(value: Destination.playlist(toplist.id)) {
                        CoverCardBody(coverURL: toplist.coverImgUrl?.resizedImageURL(640),
                                      playlistID: toplist.id,
                                      title: toplist.name, subtitle: toplist.updateFrequency)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func load() async {
        do {
            let loaded = try await NeteaseAPI.toplists()
            guard !Task.isCancelled else { return }
            toplists = loaded
            errorMessage = nil
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }
}


extension MusicProvider {
    var exploreCategories: [String] {
        switch self {
        case .netease: return ExploreViewModel.categories
        case .qishui: return ["全部", "推荐歌单"]
        case .bodian: return ["全部", "推荐歌单"] + BodianMusicAPI.playlistCategories.map(\.name) + ["排行榜"]
        case .kugou: return KugouMusicAPI.PlaylistSort.allCases.map(\.title) + ["排行榜"]
        default: return ["全部", "推荐歌单", "排行榜"]
        }
    }
}
