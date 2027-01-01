import SwiftUI

struct HomeDiscoverySections: View {
    @ObservedObject var model: HomeDiscoveryModel
    /// Song-row slots sit above the toplists; playlist and radio shelves stay below.
    let songRows: Bool
    @EnvironmentObject private var account: AccountStore
    /// Compact covers on phone, shared 178pt on wider windows.
    private var coverSize: CGFloat {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone ? 140 : HomeLayout.coverSize
        #else
        HomeLayout.coverSize
        #endif
    }
    @Environment(\.openDestination) private var openDestination

    var body: some View {
        ForEach(visibleSlots, id: \.self) { slot in
            VStack(alignment: .leading, spacing: 0) {
                SectionHeader(title: LocalizedStringKey(slot.title), action: {
                    openDestination(.homeRecommendation(.discovery(slot)))
                })
                    .frame(maxWidth: .infinity, minHeight: HomeLayout.headerHeight, alignment: .leading)
                    .padding(.bottom, HomeLayout.headerSpacing)
                    .padding(.horizontal, Theme.Layout.contentInset)

                if !account.isLoggedIn, slot.requiresLogin(on: account.provider) {
                    HomeLoginPrompt(message: String(localized: "「\(slot.title)」为个性化内容，需登录后查看"))
                        .padding(.horizontal, Theme.Layout.contentInset)
                } else if let content = model.contents[slot], !content.isEmpty {
                    // 上次成功内容先显示：刷新中/刷新失败都不让
                    // 架子变骨架或空白（创新优化第 10 项）。
                    contentView(content, slot: slot)
                } else if model.loadingSlots.contains(slot) {
                    if slot == .radios {
                        ProgressView()
                            .frame(maxWidth: .infinity, minHeight: 120)
                            .accessibilityLabel("正在加载电台")
                    } else {
                        MusicLibraryLoadingView(rowsPerColumn: 3, scrollsHorizontally: true,
                                                showsHorizontalPanel: false,
                                                horizontalInset: Theme.Layout.trackListInset,
                                        fixedColumnWidth: Theme.Layout.homeSongColumnWidth)
                    }
                } else if !model.failedSlots.contains(slot) {
                    Text("暂无内容")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 120)
                }

                if model.failedSlots.contains(slot), account.isLoggedIn || !slot.requiresLogin(on: account.provider) {
                    HStack(spacing: Theme.Spacing.control) {
                        Text(model.slotErrors[slot] ?? String(localized: "推荐加载失败，请重试"))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(model.loadingSlots.contains(slot) ? "重试中" : "重试") {
                            Task { await model.retry(slot: slot, loggedIn: account.isLoggedIn) }
                        }
                        .frame(minHeight: 44)
                        .disabled(model.loadingSlots.contains(slot))
                    }
                    .font(Theme.Typography.secondary)
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .frame(maxWidth: .infinity, minHeight: 64)
                }
            }
            .accessibilityIdentifier("homeDiscovery-\(slot.rawValue)")
        }
    }

    /// Bodian's module list varies by account; hide the modules it did not send.
    private var visibleSlots: [HomeDiscoverySlot] {
        account.provider.homeDiscoverySlots.filter { slot in
            guard slot.showsSongRows == songRows else { return false }
            guard account.provider == .bodian, !model.loadingSlots.contains(slot), !model.failedSlots.contains(slot) else { return true }
            if !account.isLoggedIn, slot.requiresLogin(on: account.provider) { return true }
            return model.contents[slot].map { !$0.isEmpty } ?? false
        }
    }

    @ViewBuilder
    private func contentView(_ content: HomeDiscoveryContent, slot: HomeDiscoverySlot) -> some View {
        switch content {
        case .songs(let songs):
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 0.5)
                .padding(.bottom, Theme.Spacing.control)
                .padding(.horizontal, Theme.Layout.contentInset)
            MusicTrackPanel(tracks: songs, scrollsHorizontally: true,
                            horizontalRowLimit: 3, horizontalInset: Theme.Layout.trackListInset, fixedColumnWidth: Theme.Layout.homeSongColumnWidth,
                            showsHorizontalPanel: false, showsRowSeparators: false)
        case .playlists(let playlists):
            HomeCoverShelf(items: playlists, cardWidth: coverSize) { playlist in
                playlistCard(playlist, subtitle: slot == .radios ? playlist.copywriter ?? playlist.creator?.nickname : nil,
                             size: coverSize)
            }
        }
    }

    private func playlistCard(_ playlist: PlaylistSummary, subtitle: String? = nil,
                              size: CGFloat = Theme.Layout.cardSize) -> some View {
        NavigationLink(value: Destination.playlist(playlist.id)) {
            PlaylistCoverCard(playlist: playlist, subtitle: subtitle, size: size,
                              cornerRadius: HomeLayout.coverCornerRadius) {
                Task { await play(playlist) }
            }
        }
        .buttonStyle(.interactiveCard)
    }

    private func play(_ playlist: PlaylistSummary) async {
        do {
            let detail = try await NeteaseAPI.playlistDetail(id: playlist.id)
            var tracks = detail.playlist.tracks
            if tracks.isEmpty {
                tracks = try await NeteaseAPI.songDetails(ids: Array(detail.playlist.trackIds.prefix(500).map(\.id))).songs
            }
            guard !Task.isCancelled else { return }
            PlayerService.shared.play(tracks: tracks, source: .playlist(playlist.id),
                                      context: .playlist(id: playlist.id, name: playlist.name))
        } catch {
            ToastCenter.shared.show(error.localizedDescription)
        }
    }
}
