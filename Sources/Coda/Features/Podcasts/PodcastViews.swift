import SwiftUI

/// Podcast pages, ported from MeloX's Features/Podcasts (PodcastHomeView,
/// PodcastDetailView, PodcastCategoryView, PodcastProgramDetailView and
/// PodcastComponents), adapted to Heartbeat's components, navigation and
/// player. Data comes from NeteaseAPI's djradio endpoints (NetEase-only).

@MainActor
enum PodcastPlayback {
    /// Play one program, queued with the whole episode list so next / previous
    /// keep walking the episodes. Mirrors MeloX's `player.play(song, in:)`.
    static func play(_ program: PodcastProgram, in programs: [PodcastProgram]) {
        guard let track = Track.podcastPlaybackTrack(for: program) else { return }
        let player = PlayerService.shared
        if player.currentTrack?.id == track.id {
            player.togglePlayPause()
            return
        }
        let tracks = programs.compactMap { Track.podcastPlaybackTrack(for: $0) }
        guard !tracks.isEmpty else { return }
        player.play(tracks: tracks, source: .none, startAt: track)
    }

    static func playFirst(_ programs: [PodcastProgram]) {
        let tracks = programs.compactMap { Track.podcastPlaybackTrack(for: $0) }
        guard let first = tracks.first else { return }
        PlayerService.shared.play(tracks: tracks, source: .none, startAt: first)
    }
}

/// Loading state for the podcast pages (MeloX's LoadingPhase equivalent).
enum PodcastLoadingPhase {
    case loading
    case loaded
    case failed(String)
}

// MARK: - Shared rows and cards

struct PodcastCardView: View {
    let podcast: Podcast
    var size: CGFloat = Theme.Layout.cardSize

    var body: some View {
        CoverCardBody(coverURL: podcast.artworkURL, title: podcast.name,
                      subtitle: podcast.subtitle, size: size)
    }
}

struct PodcastListRow: View {
    let podcast: Podcast

    var body: some View {
        HStack(spacing: 13) {
            CachedAsyncImage(url: podcast.artworkURL, animated: false)
                .frame(width: 66, height: 66)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 5) {
                Text(podcast.name)
                    .font(.headline)
                    .lineLimit(2)
                if let subtitle = podcast.subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                HStack(spacing: 8) {
                    if podcast.programCount > 0 {
                        Text("\(podcast.programCount)期")
                    }
                    if podcast.subscriberCount > 0 {
                        Label(podcast.subscriberCount.podcastCountText, systemImage: "person.2")
                    }
                }
                .font(.caption)
                .foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
    }
}

struct PodcastProgramRowLabel: View {
    let program: PodcastProgram

    var body: some View {
        HStack(alignment: .top, spacing: 13) {
            CachedAsyncImage(url: program.artworkURL, animated: false)
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 6) {
                Text(program.name)
                    .font(.body.weight(.medium))
                    .lineLimit(2)
                HStack(spacing: 7) {
                    if let dateText = program.createTime?.podcastDateText {
                        Text(dateText)
                    }
                    if program.durationMS > 0 {
                        Text(program.durationMS.podcastDurationText)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if program.listenerCount > 0 {
                    Label("播放 \(program.listenerCount.podcastCountText)次", systemImage: "headphones")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .contentShape(Rectangle())
    }
}

struct PodcastProgramListRow: View {
    let program: PodcastProgram
    let isCurrent: Bool
    let isPlaying: Bool
    let play: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            NavigationLink(value: Destination.podcastProgram(program)) {
                PodcastProgramRowLabel(program: program)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: play) {
                Image(systemName: isCurrent && isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.title2)
                    .modifier(PlayerSymbolTransition(symbol: isCurrent && isPlaying ? "pause.circle.fill" : "play.circle.fill"))
                    .frame(width: 36, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(Track.podcastPlaybackTrack(for: program) == nil)
            .accessibilityLabel(isCurrent && isPlaying ? "暂停节目" : "播放节目")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct PodcastCategoryTile: View {
    let category: PodcastCategory

    var body: some View {
        HStack(spacing: 12) {
            CachedAsyncImage(url: category.artworkURL, animated: false)
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            Text(category.name)
                .font(.headline)
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(Rectangle())
    }
}

struct FeaturedPodcastView: View {
    let podcast: Podcast

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            CachedAsyncImage(url: podcast.artworkURL, animated: false)
                .aspectRatio(1.55, contentMode: .fill)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))

            LinearGradient(colors: [.clear, .black.opacity(0.82)],
                           startPoint: .center, endPoint: .bottom)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))

            VStack(alignment: .leading, spacing: 6) {
                Text("编辑推荐")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white.opacity(0.78))
                Text(podcast.name)
                    .font(.title2.bold())
                    .foregroundStyle(.white)
                    .lineLimit(2)
                if let subtitle = podcast.subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.76))
                        .lineLimit(1)
                }
            }
            .padding(20)
            .padding(.trailing, 20)
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Podcast home

struct PodcastHomeView: View {
    @EnvironmentObject private var account: AccountStore

    @State private var recommended: [Podcast] = []
    @State private var categories: [PodcastCategory] = []
    @State private var subscriptions: [Podcast] = []
    @State private var phase: PodcastLoadingPhase = .loading
    @State private var reloadToken = 0

    private let categoryColumns = [GridItem(.adaptive(minimum: 154), spacing: 12)]

    var body: some View {
        Group {
            if hasLoadedContent {
                content
            } else {
                initialState
            }
        }
        .navigationTitle("播客")
        .task(id: PodcastHomeLoadRequest(reloadToken: reloadToken, isLoggedIn: account.isLoggedIn)) {
            await load()
        }
        .onChange(of: account.isLoggedIn) { _ in
            reloadToken += 1
        }
    }

    private var hasLoadedContent: Bool {
        !recommended.isEmpty || !categories.isEmpty || !subscriptions.isEmpty
    }

    @ViewBuilder
    private var initialState: some View {
        switch phase {
        case .loading:
            ProgressView("正在发现播客…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ErrorStateView(message: message) { reloadToken += 1 }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded:
            EmptyStateView(icon: "mic", title: "暂无推荐播客")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var content: some View {
        ScenePreservingScrollView {
            LazyVStack(alignment: .leading, spacing: 32) {
                if !subscriptions.isEmpty {
                    podcastStrip(title: "我的订阅", podcasts: subscriptions)
                }

                if let featured = recommended.first {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("精选")
                            .font(.title2.bold())
                        NavigationLink(value: Destination.podcast(featured)) {
                            FeaturedPodcastView(podcast: featured)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                }

                if recommended.count > 1 {
                    podcastStrip(title: "为你推荐", podcasts: Array(recommended.dropFirst()))
                }

                if !categories.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("浏览分类")
                            .font(.title2.bold())
                        LazyVGrid(columns: categoryColumns, spacing: 12) {
                            ForEach(categories) { category in
                                NavigationLink(value: Destination.podcastCategory(category)) {
                                    PodcastCategoryTile(category: category)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }

                PlayerClearanceSpacer()
            }
            .padding(.vertical, 8)
            .padding(.bottom, 24)
        }
        .refreshable {
            await load()
        }
    }

    private func podcastStrip(title: String, podcasts: [Podcast]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.title2.bold())
                .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(podcasts) { podcast in
                        NavigationLink(value: Destination.podcast(podcast)) {
                            PodcastCardView(podcast: podcast)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func load() async {
        if !hasLoadedContent { phase = .loading }
        async let loadedPersonalized = try? await NeteaseAPI.personalizedPodcasts(limit: 12)
        async let loadedCategories = try? await NeteaseAPI.podcastCategories()
        async let loadedSubscriptions = loadSubscriptionsIfNeeded()
        do {
            let featured = try await NeteaseAPI.featuredPodcasts()
            let (personalized, categoryItems, subscribed) = await (loadedPersonalized, loadedCategories, loadedSubscriptions)
            try Task.checkCancellation()
            recommended = uniquePodcasts(featured + (personalized ?? []))
            if let categoryItems { categories = categoryItems }
            if let subscribed { subscriptions = subscribed }
            phase = .loaded
        } catch is CancellationError {
            return
        } catch {
            let (personalized, categoryItems, subscribed) = await (loadedPersonalized, loadedCategories, loadedSubscriptions)
            guard !Task.isCancelled else { return }
            if let personalized { recommended = uniquePodcasts(personalized) }
            if let categoryItems { categories = categoryItems }
            if let subscribed { subscriptions = subscribed }
            phase = hasLoadedContent ? .loaded : .failed(error.localizedDescription)
        }
    }

    private func loadSubscriptionsIfNeeded() async -> [Podcast]? {
        guard account.isLoggedIn else { return [] }
        guard let page = try? await NeteaseAPI.subscribedPodcasts(limit: 50) else { return nil }
        return page.podcasts.map { podcast in
            var subscribedPodcast = podcast
            subscribedPodcast.isSubscribed = true
            return subscribedPodcast
        }
    }

    private func uniquePodcasts(_ podcasts: [Podcast]) -> [Podcast] {
        var seen: Set<Int> = []
        return podcasts.filter { $0.id > 0 && seen.insert($0.id).inserted }
    }
}

private struct PodcastHomeLoadRequest: Hashable {
    let reloadToken: Int
    let isLoggedIn: Bool
}

// MARK: - Podcast detail

struct PodcastDetailView: View {
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var player: PlayerService

    @State private var podcast: Podcast
    @State private var programs: [PodcastProgram] = []
    @State private var phase: PodcastLoadingPhase = .loading
    @State private var order: PodcastProgramOrder = .newest
    @State private var totalProgramCount = 0
    @State private var hasMorePrograms = false
    @State private var isLoadingMore = false
    @State private var loadMoreError: String?
    @State private var isSubscribing = false
    @State private var isDescriptionExpanded = false
    @State private var reloadToken = 0

    private let pageSize = 30

    init(podcast: Podcast) {
        _podcast = State(initialValue: podcast)
    }

    var body: some View {
        ScenePreservingScrollView {
            LazyVStack(spacing: 0) {
                hero

                if let description = podcast.podcastDescription?.podcastNonempty {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { isDescriptionExpanded.toggle() }
                    } label: {
                        Text("\(description)  \(Text(isDescriptionExpanded ? "收起" : "更多").bold())")
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                            .lineLimit(isDescriptionExpanded ? nil : 3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 24)
                }

                programList
                PlayerClearanceSpacer()
            }
            .padding(.bottom, 32)
        }
        .navigationTitle("")
#if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
#endif
        .toolbar {
#if os(iOS)
            ToolbarItem(placement: .topBarTrailing) { orderMenu }
#else
            ToolbarItem(placement: .primaryAction) { orderMenu }
#endif
        }
        .task(id: PodcastDetailLoadRequest(order: order, reloadToken: reloadToken)) {
            await load(reset: true)
        }
    }

    /// The program-order menu in the toolbar. Kept in one place because a
    /// `#if` cannot split a `ToolbarItem` call from its trailing closure:
    /// each branch must be a complete expression, so both placements share
    /// this menu instead of duplicating it.
    private var orderMenu: some View {
        Menu {
            Picker("节目顺序", selection: $order) {
                ForEach(PodcastProgramOrder.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
        }
        .accessibilityLabel("节目顺序")
    }

    private var hero: some View {
        VStack(spacing: 0) {
            CachedAsyncImage(url: podcast.artworkURL, animated: false)
                .frame(width: 210, height: 210)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(0.18), radius: 18, y: 10)

            Text(podcast.name)
                .font(.title2.weight(.bold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .padding(.top, 24)
                .padding(.horizontal, 24)

            Text(podcast.host?.nickname ?? String(localized: "网易云音乐"))
                .font(.title3)
                .lineLimit(1)
                .padding(.top, 8)

            if !metadataText.isEmpty {
                Text(metadataText)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.top, 7)
            }

            HStack(spacing: 14) {
                Button(action: playFirstProgram) {
                    Label("播放", systemImage: "play.fill")
                        .font(.title3.weight(.bold))
                        .frame(minWidth: 116)
                }
                .compatGlassButtonStyle(prominent: true)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .disabled(!programs.contains { Track.podcastPlaybackTrack(for: $0) != nil })

                Button(action: toggleSubscription) {
                    Group {
                        if isSubscribing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: podcast.isSubscribed ? "checkmark" : "plus")
                                .font(.title2.weight(.semibold))
                        }
                    }
                    .frame(width: 30, height: 30)
                }
                .compatGlassButtonStyle()
                .compatCircleButtonBorderShape()
                .controlSize(.large)
                .disabled(isSubscribing)
                .accessibilityLabel(podcast.isSubscribed ? "取消订阅" : "订阅播客")
            }
            .padding(.top, 17)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 26)
        .padding(.bottom, 22)
    }

    private var metadataText: String {
        var values: [String] = []
        if podcast.programCount > 0 { values.append("\(podcast.programCount)期节目") }
        if podcast.subscriberCount > 0 { values.append("\(podcast.subscriberCount.podcastCountText)人订阅") }
        if podcast.playCount > 0 { values.append("播放 \(podcast.playCount.podcastCountText)次") }
        return values.joined(separator: " · ")
    }

    private var programList: some View {
        VStack(spacing: 0) {
            HStack {
                Text("节目")
                    .font(.title3.bold())
                Spacer()
                let count = max(totalProgramCount, max(podcast.programCount, programs.count))
                if count > 0 {
                    Text("共\(count)期")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Group {
                if isInitialLoading {
                    ProgressView("正在加载节目…")
                        .frame(maxWidth: .infinity, minHeight: 180)
                } else if let failureMessage = initialFailureMessage {
                    ErrorStateView(message: failureMessage) { reloadToken += 1 }
                        .frame(maxWidth: .infinity, minHeight: 220)
                } else if programs.isEmpty {
                    EmptyStateView(icon: "waveform", title: "暂无节目")
                        .frame(maxWidth: .infinity, minHeight: 180)
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(programs) { program in
                            PodcastProgramListRow(
                                program: program,
                                isCurrent: isCurrent(program),
                                isPlaying: player.isPlaying
                            ) {
                                PodcastPlayback.play(program, in: programs)
                            }
                            .padding(.leading, 20)
                            .padding(.trailing, 8)
                            .padding(.vertical, 8)
                            .background(isCurrent(program) ? Color.primary.opacity(0.10) : .clear)

                            if program.id != programs.last?.id {
                                Divider()
                                    .overlay(Color.primary.opacity(0.12))
                                    .padding(.leading, 105)
                                    .padding(.trailing, 20)
                            }
                        }

                        if hasMorePrograms {
                            if let loadMoreError {
                                VStack(spacing: 8) {
                                    Text(loadMoreError)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                    Button("重新加载") { Task { await loadMore() } }
                                        .compatGlassButtonStyle()
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 16)
                            } else {
                                HStack(spacing: 8) {
                                    ProgressView()
                                    Text("正在加载更多节目…")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 16)
                                .task(id: programs.count) {
                                    await loadMore()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var isInitialLoading: Bool {
        guard programs.isEmpty else { return false }
        if case .loading = phase { return true }
        return false
    }

    private var initialFailureMessage: String? {
        guard programs.isEmpty, case .failed(let message) = phase else { return nil }
        return message
    }

    private func isCurrent(_ program: PodcastProgram) -> Bool {
        guard let track = Track.podcastPlaybackTrack(for: program) else { return false }
        return player.currentTrack?.id == track.id
    }

    private func playFirstProgram() {
        PodcastPlayback.playFirst(programs)
    }

    private func toggleSubscription() {
        guard account.isLoggedIn else {
            Task { @MainActor in ToastCenter.shared.show("请先登录后订阅") }
            return
        }
        guard !isSubscribing else { return }
        let desiredState = !podcast.isSubscribed
        isSubscribing = true
        Task {
            defer { isSubscribing = false }
            do {
                try await NeteaseAPI.setPodcastSubscribed(id: podcast.id, isSubscribed: desiredState)
                podcast.isSubscribed = desiredState
            } catch is CancellationError {
                return
            } catch {
                Task { @MainActor in ToastCenter.shared.show(error.localizedDescription) }
            }
        }
    }

    private func load(reset: Bool) async {
        if reset {
            phase = .loading
            loadMoreError = nil
        }
        async let loadedPodcast = reset ? try? await NeteaseAPI.podcast(id: podcast.id) : nil
        do {
            let page = try await NeteaseAPI.podcastPrograms(
                radioID: podcast.id, offset: reset ? 0 : programs.count,
                limit: pageSize, ascending: order.ascending)
            let refreshedPodcast = await loadedPodcast
            try Task.checkCancellation()
            if let refreshedPodcast { podcast = refreshedPodcast }
            if reset {
                programs = page.programs
            } else {
                appendUnique(page.programs)
            }
            totalProgramCount = page.totalCount
            hasMorePrograms = page.hasMore
            phase = .loaded
        } catch is CancellationError {
            return
        } catch {
            if let refreshedPodcast = await loadedPodcast { podcast = refreshedPodcast }
            if reset {
                phase = .failed(error.localizedDescription)
            } else {
                loadMoreError = error.localizedDescription
            }
        }
    }

    private func loadMore() async {
        guard hasMorePrograms, !isLoadingMore else { return }
        isLoadingMore = true
        loadMoreError = nil
        defer { isLoadingMore = false }
        await load(reset: false)
    }

    private func appendUnique(_ newPrograms: [PodcastProgram]) {
        var identifiers = Set(programs.map(\.id))
        programs.append(contentsOf: newPrograms.filter { identifiers.insert($0.id).inserted })
    }
}

private struct PodcastDetailLoadRequest: Hashable {
    let order: PodcastProgramOrder
    let reloadToken: Int
}

// MARK: - Podcast category

struct PodcastCategoryView: View {
    let category: PodcastCategory

    @State private var podcasts: [Podcast] = []
    @State private var phase: PodcastLoadingPhase = .loading
    @State private var hasMore = false
    @State private var totalCount: Int?
    @State private var isLoadingMore = false
    @State private var loadMoreError: String?
    @State private var reloadToken = 0

    private let pageSize = 30

    var body: some View {
        Group {
            if podcasts.isEmpty {
                initialState
            } else {
                podcastList
            }
        }
        .navigationTitle(category.name)
#if os(iOS)
        .navigationBarTitleDisplayMode(.large)
#endif
        .task(id: reloadToken) {
            guard podcasts.isEmpty else { return }
            await load(reset: true)
        }
    }

    @ViewBuilder
    private var initialState: some View {
        switch phase {
        case .loading:
            ProgressView("正在加载\(category.name)…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ErrorStateView(message: message) { reloadToken += 1 }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded:
            EmptyStateView(icon: "mic", title: "暂无播客")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var podcastList: some View {
        List {
            if let totalCount, totalCount > 0 {
                Text("共\(totalCount)个播客")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
            }

            ForEach(podcasts) { podcast in
                NavigationLink(value: Destination.podcast(podcast)) {
                    PodcastListRow(podcast: podcast)
                }
            }

            if hasMore {
                paginationFooter
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .refreshable {
            await load(reset: true)
        }
    }

    @ViewBuilder
    private var paginationFooter: some View {
        if let loadMoreError {
            VStack(spacing: 8) {
                Text(loadMoreError)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("重新加载") { Task { await loadMore() } }
                    .compatGlassButtonStyle()
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        } else {
            HStack(spacing: 8) {
                ProgressView()
                Text("正在加载更多…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .task(id: podcasts.count) {
                await loadMore()
            }
        }
    }

    private func load(reset: Bool) async {
        if reset {
            phase = .loading
            loadMoreError = nil
        }
        do {
            let page = try await NeteaseAPI.podcasts(
                categoryID: category.id, offset: reset ? 0 : podcasts.count, limit: pageSize)
            try Task.checkCancellation()
            if reset {
                podcasts = page.podcasts
            } else {
                appendUnique(page.podcasts)
            }
            hasMore = page.hasMore
            totalCount = page.totalCount
            phase = .loaded
        } catch is CancellationError {
            return
        } catch {
            if reset {
                phase = .failed(error.localizedDescription)
            } else {
                loadMoreError = error.localizedDescription
            }
        }
    }

    private func loadMore() async {
        guard hasMore, !isLoadingMore else { return }
        isLoadingMore = true
        loadMoreError = nil
        defer { isLoadingMore = false }
        await load(reset: false)
    }

    private func appendUnique(_ newPodcasts: [Podcast]) {
        var identifiers = Set(podcasts.map(\.id))
        podcasts.append(contentsOf: newPodcasts.filter { identifiers.insert($0.id).inserted })
    }
}

// MARK: - Podcast program detail

struct PodcastProgramDetailView: View {
    let program: PodcastProgram

    @EnvironmentObject private var player: PlayerService

    var body: some View {
        List {
            header

            Section("播客") {
                NavigationLink(value: Destination.podcast(program.podcastSummary)) {
                    LabeledContent("来自", value: program.radio.name)
                }
            }

            Section("节目信息") {
                if let createTime = program.createTime {
                    LabeledContent("发布日期", value: createTime.podcastDateText)
                }
                if program.durationMS > 0 {
                    LabeledContent("时长", value: program.durationMS.podcastDurationText)
                }
                if program.listenerCount > 0 {
                    LabeledContent("播放", value: "播放 \(program.listenerCount.podcastCountText)次")
                }
                if program.likedCount > 0 {
                    LabeledContent("喜欢", value: program.likedCount.podcastCountText)
                }
                if program.commentCount > 0 {
                    LabeledContent("评论", value: program.commentCount.podcastCountText)
                }
            }

            if let description = program.programDescription?.podcastNonempty {
                Section("节目简介") {
                    Text(description)
                        .textSelection(.enabled)
                }
            }
        }
#if os(iOS)
        .listStyle(.insetGrouped)
#else
        .listStyle(.inset)
#endif
        .navigationTitle("节目")
#if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
#endif
    }

    private var header: some View {
        Section {
            VStack(spacing: 16) {
                CachedAsyncImage(url: program.artworkURL, animated: false)
                    .frame(width: 210, height: 210)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .shadow(color: .black.opacity(0.17), radius: 16, y: 8)

                Text(program.name)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)

                if let hostName = program.host?.nickname {
                    Text(hostName)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Button(action: play) {
                    Label(isCurrent && player.isPlaying ? "暂停" : "播放节目",
                          systemImage: isCurrent && player.isPlaying ? "pause.fill" : "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .compatGlassButtonStyle(prominent: true)
                .disabled(Track.podcastPlaybackTrack(for: program) == nil)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
    }

    private var isCurrent: Bool {
        guard let track = Track.podcastPlaybackTrack(for: program) else { return false }
        return player.currentTrack?.id == track.id
    }

    private func play() {
        if isCurrent {
            player.togglePlayPause()
            return
        }
        PodcastPlayback.play(program, in: [program])
    }
}
