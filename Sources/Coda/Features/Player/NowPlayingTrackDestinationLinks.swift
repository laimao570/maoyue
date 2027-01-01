import SwiftUI

/// Links the current track artists without requiring another navigation stack.
/// Tapping a name opens the artist page through the existing
/// Destination navigation (the player dismisses first, back returns
/// to the tab and the capsule reopens the player). When the track
/// carries no usable artist id (some cross-platform tracks), the
/// name is resolved by strict exact-name search on the current
/// platform; no exact unique match means a plain toast, never a
/// guessed artist page.
struct NowPlayingTrackDestinationLinks: View {
    let track: Track
    let font: Font
    let color: Color
    let onOpenDestination: (Destination) -> Void

    @State private var resolvingName: String?

    private var artists: [ArtistRef] {
        track.artists.filter { !$0.name.isEmpty }
    }

    var body: some View {
        HStack(spacing: 0) {
            if artists.isEmpty {
                Text(track.artistNames)
            } else {
                ForEach(Array(artists.enumerated()), id: \.offset) { index, artist in
                    if index > 0 {
                        Text(" / ")
                    }
                    Button {
                        openArtist(artist)
                    } label: {
                        Text(artist.name)
                            .contentShape(Rectangle())
                            .padding(.vertical, 3)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开歌手：\(artist.name)")
                }
            }

        }
        .font(font)
        .foregroundStyle(color)
        .lineLimit(1)
        .accessibilityElement(children: .contain)
    }

    private func openArtist(_ artist: ArtistRef) {
        if artist.id != 0 {
            onOpenDestination(.artist(artist.id))
            return
        }
        guard resolvingName == nil else { return }
        resolvingName = artist.name
        Task { @MainActor in
            defer { resolvingName = nil }
            let result = try? await NeteaseAPI.search(
                artist.name, type: .artists, limit: 10)
            let exact = (result?.artists ?? []).filter {
                $0.id != 0
                    && AudioSourceTrackMatcher.normalized($0.name)
                        == AudioSourceTrackMatcher.normalized(artist.name)
            }
            if exact.count == 1, let match = exact.first {
                onOpenDestination(.artist(match.id))
            } else {
                ToastCenter.shared.show(
                    String(localized: "没找到歌手「\(artist.name)」的资料页"))
            }
        }
    }
}

/// Album name link for the player page, same navigation and the
/// same strict-match fallback as the artist links: exact album
/// name, and the artist name must also match when the search
/// result carries one.
struct NowPlayingAlbumDestinationLink: View {
    let track: Track
    let font: Font
    let color: Color
    let onOpenDestination: (Destination) -> Void

    @State private var resolving = false

    var body: some View {
        if track.album.name.isEmpty {
            EmptyView()
        } else {
            Button {
                openAlbum()
            } label: {
                Text(track.album.name)
                    .contentShape(Rectangle())
                    .padding(.vertical, 3)
            }
            .buttonStyle(.plain)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
            .accessibilityLabel("打开专辑：\(track.album.name)")
        }
    }

    private func openAlbum() {
        if track.album.id != 0 {
            onOpenDestination(.album(track.album.id))
            return
        }
        guard !resolving else { return }
        resolving = true
        Task { @MainActor in
            defer { resolving = false }
            let result = try? await NeteaseAPI.search(
                track.album.name, type: .albums, limit: 10)
            let artistNames = Set(track.artists.map {
                AudioSourceTrackMatcher.normalized($0.name)
            })
            let exact = (result?.albums ?? []).filter { album in
                guard album.id != 0,
                      AudioSourceTrackMatcher.normalized(album.name)
                        == AudioSourceTrackMatcher.normalized(track.album.name)
                else { return false }
                if album.artistName.isEmpty { return true }
                return artistNames.contains(
                    AudioSourceTrackMatcher.normalized(album.artistName))
            }
            if exact.count == 1, let match = exact.first {
                onOpenDestination(.album(match.id))
            } else {
                ToastCenter.shared.show(
                    String(localized: "没找到专辑「\(track.album.name)」的资料页"))
            }
        }
    }
}
