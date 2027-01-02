import SwiftUI

/// Share lookups between visible cards and rows, scoped to the current login.
@MainActor
final class PlaylistArtworkStore {
    static let shared = PlaylistArtworkStore()
    private struct Key: Hashable {
        let id: Int
        let authentication: String?
    }
    private var cached: [Key: (url: String, date: Date)] = [:]
    private var pending: [Key: Task<String?, Never>] = [:]

    func cover(id: Int) async -> String? {
        // A playlist with no cover of its own takes the first track
        // cover that resolves （洋洋 2027-01-02: 「拿首歌做封面不就
        // 好了」) — the same strict per-song completion the rows use,
        // not a backfill write-back that can miss. Applies to every
        // platform: NetEase details read through its own endpoint,
        // other platforms through the provider detail (which also
        // covers Apple library lists, whose tracks arrive sparse).
        // Ids are scoped to the current login; a card from another
        // account simply fails to resolve and keeps its placeholder
        // rather than borrowing an unrelated cover.
        let provider = MusicProviderContext.shared.current
        let key = Key(id: id, authentication: MusicProviderContext.shared.authenticationKey)
        if let entry = cached[key], Date().timeIntervalSince(entry.date) < 300 { return entry.url }
        if let task = pending[key] { return await task.value }
        let task = Task<String?, Never> {
            if provider == .netease {
                if let cover = try? await NeteaseAPI.playlistCover(id: id), let cover {
                    return cover
                }
                guard let detail = try? await NeteaseAPI.playlistDetail(id: id).playlist
                else { return nil }
                if let cover = detail.coverURL { return cover }
                return await CoverFallbackResolver.firstPlaylistCoverURLString(tracks: detail.tracks)
            }
            guard let detail = try? await PlatformMusicAPI.shared.playlistDetail(id: id).playlist
            else { return nil }
            if let cover = detail.coverURL { return cover }
            return await CoverFallbackResolver.firstPlaylistCoverURLString(tracks: detail.tracks)
        }
        pending[key] = task
        let result = await task.value
        pending[key] = nil
        guard key.authentication == MusicProviderContext.shared.authenticationKey else { return nil }
        if let result {
            if cached.count >= 256 { cached.removeAll() }
            cached[key] = (result, Date())
        }
        return result
    }
}

struct PlaylistArtwork: View {
    let coverURL: URL?
    let playlistID: Int?
    var pixelSize: Int = 1024
    /// 显示点数：给了就按小/中/大档取图（卡片不再默认取 1024）。
    var displayPoints: CGFloat?
    /// No crossfade by default: covers live on scrolling shelves and grids,
    /// where a 0.22 s opacity animation per arriving image (inside a
    /// drawingGroup-flattened card, re-rasterized on every frame of the
    /// animation) drops frames while scrolling. Rows already pass false.
    var animated = false
    @State private var resolvedURL: URL?
    @State private var resolvedID: Int?

    init(coverURL: URL?, playlistID: Int?, pixelSize: Int = 1024, animated: Bool = false,
         displayPoints: CGFloat? = nil) {
        self.coverURL = coverURL
        self.playlistID = playlistID
        self.pixelSize = pixelSize
        self.animated = animated
        self.displayPoints = displayPoints
    }

    init(playlist: PlaylistSummary, pixelSize: Int, animated: Bool = false) {
        self.init(coverURL: playlist.coverURL?.resizedImageURL(pixelSize),
                  playlistID: playlist.id, pixelSize: pixelSize, animated: animated)
    }

    var body: some View {
        CachedAsyncImage(url: coverURL ?? (resolvedID == playlistID ? resolvedURL : nil),
                         animated: animated, displayPoints: displayPoints)
            .task(id: lookupKey) {
                guard coverURL == nil, let playlistID else { return }
                let result = await PlaylistArtworkStore.shared.cover(id: playlistID)
                guard !Task.isCancelled else { return }
                resolvedURL = result?.resizedImageURL(pixelSize)
                resolvedID = playlistID
            }
    }

    private var lookupKey: String {
        "\(playlistID ?? 0)|\(coverURL?.absoluteString ?? "")|\(MusicProviderContext.shared.authenticationKey ?? "")"
    }
}
