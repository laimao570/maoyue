import SwiftUI

/// The full playlist list of one category, opened from a browse card.
/// MeloX's PlaylistCategoryView: a grid of cover cards — title + creator —
/// and tapping one opens the playlist. Data still comes from
/// ExploreViewModel, which dispatches to the current platform.
struct ExploreCategoryView: View {
    let category: String
    var phoneLayout = PhonePageLayout()
    @StateObject private var model = ExploreViewModel()

    init(category: String) { self.category = category }

    var body: some View {
        ScenePreservingScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.section) {
                if let error = model.errorMessage {
                    ErrorStateView(message: error) { Task { await model.refresh(force: true) } }
                }
                CardGrid {
                    ForEach(Array(model.playlists.enumerated()), id: \.element.id) { index, playlist in
                        NavigationLink(value: Destination.playlist(playlist.id)) {
                            CoverCardBody(coverURL: playlist.coverURL?.resizedImageURL(640),
                                          playlistID: playlist.id,
                                          title: playlist.name,
                                          subtitle: playlist.creator?.nickname)
                        }
                        .buttonStyle(.plain)
                        .staggeredAppearance(index: index % 10, id: "explore-category-\(playlist.id)")
                    }
                }
                .padding(.horizontal, phoneLayout.contentInset)
                .pageHeaderTopPadding(8)

                if model.isLoading {
                    ProgressView().controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, Theme.Spacing.phonePage)
                } else if model.hasMore && model.errorMessage == nil {
                    Color.clear.frame(height: 1)
                        .onAppear { Task { await model.loadMore() } }
                } else if model.playlists.isEmpty, model.errorMessage == nil, model.selectedCategory == category {
                    EmptyStateView(icon: "music.note.list", title: "暂无歌单")
                        .padding(.vertical, Theme.Spacing.section)
                }

                PlayerClearanceSpacer()
            }
        }
        .navigationTitle(LocalizedStringKey(category))
        .task {
            if model.selectedCategory != category {
                model.select(category)
            } else {
                await model.refresh()
            }
        }
    }
}
