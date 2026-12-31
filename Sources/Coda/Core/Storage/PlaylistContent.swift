import Combine
import Foundation

@MainActor
final class PlaylistContent: ObservableObject {
    let playlistID: Int
    @Published var detail: PlaylistDetail?
    @Published var tracks: [Track] = [] {
        didSet { orderedTracks = sortOrder.sorted(tracks) }
    }
    @Published var sortOrder: PlaylistTrackSort = .addedNewestFirst {
        didSet {
            orderedTracks = sortOrder.sorted(tracks)
            Self.saveSortOrder(sortOrder, playlistID: playlistID, scope: accountScope())
        }
    }

    /// Per-playlist sort preference, kept in UserDefaults keyed by account
    /// scope + playlist id, so each playlist remembers its own sort and
    /// accounts/platforms never share one. Falls back to the default
    /// (newest first) when nothing was saved or the saved value is stale.
    private static func sortOrderKey(playlistID: Int, scope: String?) -> String {
        if let scope { return "playlist.trackSort.\(scope).\(playlistID)" }
        return "playlist.trackSort.\(playlistID)"
    }

    static func savedSortOrder(playlistID: Int, scope: String?) -> PlaylistTrackSort {
        guard let raw = UserDefaults.standard.string(forKey: sortOrderKey(playlistID: playlistID, scope: scope)),
              let order = PlaylistTrackSort(rawValue: raw) else { return .addedNewestFirst }
        return order
    }

    static func saveSortOrder(_ order: PlaylistTrackSort, playlistID: Int, scope: String?) {
        UserDefaults.standard.set(order.rawValue, forKey: sortOrderKey(playlistID: playlistID, scope: scope))
    }
    private(set) var orderedTracks: [Track] = []
    @Published var privileges: [Int: TrackPrivilege] = [:]
    @Published var isLoading = true
    @Published var isLoadingMore = false
    @Published var errorMessage: String?
    @Published var filter = ""
    private(set) var loadedScope: String?
    private var reducedRecommendationIDs: Set<Int> = []
    private var recommendationReplacements: [Int: Track] = [:]
    private var removedTrackIDs: Set<Int> = []
    private var loadGeneration = 0
    private let detailLoader: (Int) async throws -> NeteaseAPI.PlaylistDetailResponse
    private let tracksLoader: ([Int]) async throws -> NeteaseAPI.SongDetailResponse
    private let snapshots: PlaylistSnapshotStore?
    private let accountScope: @MainActor () -> String?

    init(playlistID: Int,
         snapshots: PlaylistSnapshotStore? = .shared,
         accountScope: @escaping @MainActor () -> String? = { AccountStore.shared.offlineScope },
         detailLoader: @escaping (Int) async throws -> NeteaseAPI.PlaylistDetailResponse = { try await NeteaseAPI.playlistDetail(id: $0) },
         tracksLoader: @escaping ([Int]) async throws -> NeteaseAPI.SongDetailResponse = { try await NeteaseAPI.songDetails(ids: $0) }) {
        self.playlistID = playlistID
        self.detailLoader = detailLoader
        self.tracksLoader = tracksLoader
        self.snapshots = snapshots
        self.accountScope = accountScope
        // Restore this playlist's saved sort (if any); a fresh model used to
        // always start at the default, so re-entering a playlist lost the
        // user's choice.
        self.sortOrder = Self.savedSortOrder(playlistID: playlistID, scope: accountScope())
    }

    var canDownloadAll: Bool {
        guard MusicProviderContext.shared.current.supportsDownloads, let detail, !isLoading, !isLoadingMore, !tracks.isEmpty else { return false }
        return detail.trackIds.count == detail.trackCount && Set(tracks.map(\.id)) == Set(detail.trackIds.map(\.id))
    }

    var filteredTracks: [Track] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return orderedTracks }
        return orderedTracks.filter {
            $0.name.localizedStandardContains(query)
                || $0.artistNames.localizedStandardContains(query)
                || $0.album.name.localizedStandardContains(query)
        }
    }

    func load(allowNetwork: Bool = true, summary: PlaylistSummary? = nil, background: Bool = false) async {
        loadGeneration += 1
        let generation = loadGeneration
        let scope = accountScope()
        if loadedScope != scope {
            detail = nil
            tracks = []
            privileges = [:]
            reducedRecommendationIDs = []
            recommendationReplacements = [:]
            loadedScope = scope
            // The account changed under this page: pick up that account's
            // saved sort for this playlist instead of keeping the old one.
            sortOrder = Self.savedSortOrder(playlistID: playlistID, scope: scope)
        }
        removedTrackIDs = []
        isLoading = tracks.isEmpty
        isLoadingMore = false
        errorMessage = nil
        defer { if generation == loadGeneration { isLoading = false; isLoadingMore = false } }
        // Without an account scope (the profile is still loading, or failed to)
        // there is no snapshot to read or write; the network still answers.
        if let scope, let snapshots, let saved = await snapshots.load(id: playlistID, scope: scope) {
            guard valid(generation, scope: scope) else { return }
            let saved = applyingRecommendations(to: saved)
            detail = saved.detail
            tracks = saved.detail.tracks
            privileges = saved.privileges
            isLoading = false
            if background, !saved.needsBackgroundRefresh(summary: summary) { return }
        }
        guard valid(generation, scope: scope) else { return }
        if detail == nil, let summary { detail = PlaylistDetail(summary: summary) }
        guard allowNetwork else { return }
        var token: UUID?
        if let scope, let snapshots {
            token = await snapshots.beginRefresh(id: playlistID, scope: scope, background: background)
            if token == nil { return }
        }
        defer {
            if let snapshots, let scope, let token {
                Task { await snapshots.finishRefresh(id: playlistID, scope: scope, token: token) }
            }
        }
        // First load auto-retries with the skeleton up instead
        // of erroring on the first transient failure (2026-12-31
        // 真机：点歌单先加载失败、必须点重试才加载 — the manual
        // retry then succeeded immediately, so the first failure
        // is transient: token/session warm-up or a dropped
        // request). Cached content keeps the single-attempt
        // refresh; only an empty first load retries, and the
        // error state shows only after the last attempt.
        let maxAttempts = tracks.isEmpty ? 3 : 1
        for attempt in 0..<maxAttempts {
        do {
            let response = try await detailLoader(playlistID)
            guard await current(generation, scope: scope, token: token, background: background) else { return }
            var loaded = response.playlist
            // Some responses include songs but omit membership IDs. Preserve
            // that order without treating a partial response as a complete list.
            if loaded.trackIds.isEmpty, !loaded.tracks.isEmpty {
                loaded.trackIds = loaded.tracks.map { TrackIDRef(id: $0.id) }
            }
            loaded = applyingRecommendations(to: .init(detail: loaded, privileges: [:])).detail
            // A truncated membership response cannot remove the tail of a saved list.
            if loaded.trackIds.count < loaded.trackCount, !tracks.isEmpty {
                if attempt + 1 < maxAttempts {
                    try? await Task.sleep(for: .milliseconds(800 * (attempt + 1)))
                    continue
                }
                errorMessage = String(localized: "歌单数据不完整，请重试")
                return
            }
            if !removedTrackIDs.isEmpty {
                loaded.tracks.removeAll { removedTrackIDs.contains($0.id) }
                loaded.trackIds.removeAll { removedTrackIDs.contains($0.id) }
                loaded.trackCount = loaded.trackIds.count
            }
            let known = Dictionary((tracks + loaded.tracks).map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
            loaded.tracks = loaded.trackIds.compactMap { known[$0.id] }
            detail = loaded
            tracks = loaded.tracks.filter { !reducedRecommendationIDs.contains($0.id) }
            let ids = Set(loaded.trackIds.map(\.id))
            merge(privileges: response.privileges, retaining: ids)
            isLoading = false
            await save(scope: scope, token: token)
            try await loadRemainingTracks(generation: generation, scope: scope, token: token, background: background)
            return
        } catch {
            guard await current(generation, scope: scope, token: token, background: background) else { return }
            if attempt + 1 < maxAttempts, !Task.isCancelled {
                // Keep the skeleton up between attempts; no
                // error flash for a failure that is about to
                // be retried automatically.
                isLoading = tracks.isEmpty
                isLoadingMore = false
                try? await Task.sleep(for: .milliseconds(800 * (attempt + 1)))
                guard valid(generation, scope: scope) else { return }
                continue
            }
            errorMessage = error is OfflineAudioError
                ? String(localized: "无法加载歌单，请重试") : error.localizedDescription
            return
        }
        }
    }

    private func loadRemainingTracks(generation: Int, scope: String?, token: UUID?, background: Bool) async throws {
        guard let detail, tracks.count < detail.trackIds.count else { return }
        isLoadingMore = true
        let loadedIDs = Set(tracks.map(\.id))
        let remaining = detail.trackIds.map(\.id).filter { !loadedIDs.contains($0) && !reducedRecommendationIDs.contains($0) }
        for chunk in stride(from: 0, to: remaining.count, by: 500)
            .map({ Array(remaining.dropFirst($0).prefix(500)) }) {
            guard await current(generation, scope: scope, token: token, background: background) else { return }
            let response = try await tracksLoader(chunk)
            guard await current(generation, scope: scope, token: token, background: background) else { return }
            let known = Dictionary((tracks + response.songs).map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
            tracks = (self.detail?.trackIds ?? []).compactMap { known[$0.id] }
                .filter { !reducedRecommendationIDs.contains($0.id) && !removedTrackIDs.contains($0.id) }
            // The hero cover falls back to loaded tracks; keep detail.tracks
            // in step while pages arrive or a coverless playlist stays grey
            // even after its songs (with covers) have loaded.
            if self.detail?.coverURL == nil { self.detail?.tracks = tracks }
            merge(privileges: response.privileges)
            await save(scope: scope, token: token)
        }
    }

    private func valid(_ generation: Int, scope: String?) -> Bool {
        generation == loadGeneration && !Task.isCancelled && scope == accountScope()
    }

    private func current(_ generation: Int, scope: String?, token: UUID?, background: Bool) async -> Bool {
        guard valid(generation, scope: scope) else { return false }
        // Each visible caller finishes its own list. The newest refresh alone
        // may save the shared snapshot; superseded background work can stop.
        if background, let snapshots, let scope, let token,
           !(await snapshots.isCurrent(id: playlistID, scope: scope, token: token)) { return false }
        return valid(generation, scope: scope)
    }

    private func save(scope: String?, token: UUID?) async {
        guard let snapshots, let scope, let token, var detail, scope == accountScope(), !Task.isCancelled else { return }
        detail.tracks = tracks
        try? await snapshots.save(.init(detail: detail, privileges: privileges), scope: scope, token: token)
    }

    private func merge(privileges list: [TrackPrivilege]?, retaining ids: Set<Int>? = nil) {
        // Publish a complete response once. Mutating the @Published dictionary
        // per song notifies every observer and can copy a retained dictionary
        // for each of the 500 entries in a page.
        var merged = ids.map { ids in privileges.filter { ids.contains($0.key) } } ?? privileges
        for privilege in list ?? [] {
            merged[privilege.id] = privilege
        }
        if merged != privileges { privileges = merged }
    }

    func remove(_ track: Track) async {
        removedTrackIDs.insert(track.id)
        tracks.removeAll { $0.id == track.id }
        detail?.tracks.removeAll { $0.id == track.id }
        detail?.trackIds.removeAll { $0.id == track.id }
        detail?.trackCount = detail?.trackIds.count ?? 0
        privileges[track.id] = nil
        if let scope = loadedScope, scope == accountScope() {
            try? await snapshots?.remove(trackID: track.id, playlistID: playlistID, scope: scope)
        }
    }

    private func applyingRecommendations(to snapshot: PlaylistSnapshot) -> PlaylistSnapshot {
        var snapshot = snapshot
        for (id, replacement) in recommendationReplacements {
            snapshot.replaceRecommendation(id, with: replacement)
        }
        return snapshot
    }

    @discardableResult
    func replaceRecommendation(_ rejected: Track, with replacement: Track) -> Task<Void, Never>? {
        guard tracks.replaceRecommendation(rejected, with: replacement) else { return nil }
        // A replacement occupies the same position in membership as in the
        // visible list, so subsequent pages and offline loads preserve it.
        for (id, previous) in recommendationReplacements where previous.id == rejected.id {
            recommendationReplacements[id] = replacement
        }
        recommendationReplacements[rejected.id] = replacement
        reducedRecommendationIDs.insert(rejected.id)
        if var detail {
            detail.tracks = tracks
            let snapshot = applyingRecommendations(to: .init(detail: detail, privileges: privileges))
            self.detail = snapshot.detail
            privileges = snapshot.privileges
        }
        guard let snapshots, let scope = loadedScope, scope == accountScope() else { return nil }
        return Task {
            guard scope == accountScope() else { return }
            try? await snapshots.replaceRecommendation(trackID: rejected.id, with: replacement,
                                                       playlistID: playlistID, scope: scope)
        }
    }
}
