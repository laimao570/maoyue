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
        // This lookup is a NetEase endpoint. Other platforms' playlist ids
        // are hashed into the same Int space, so querying NetEase with one
        // can never resolve — and could in principle return an unrelated
        // NetEase playlist's cover (串图). Their covers are filled in at
        // the provider mapping layer instead (own artwork, else first
        // track cover).
        guard MusicProviderContext.shared.current == .netease else { return nil }
        let key = Key(id: id, authentication: MusicProviderContext.shared.authenticationKey)
        if let entry = cached[key], Date().timeIntervalSince(entry.date) < 300 { return entry.url }
        if let task = pending[key] { return await task.value }
        let task = Task { try? await NeteaseAPI.playlistCover(id: id) }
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
