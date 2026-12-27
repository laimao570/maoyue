import Foundation

/// Cross-platform cover completion. Some platform songs arrive with no
/// cover at all (颜人中《我只能离开》 showed the music-note placeholder):
/// the track's album picUrl was an empty string, so the old
/// "search only when picUrl is nil" fallback never ran, and it only ever
/// searched NetEase with a loose first-result match anyway.
///
/// Order: the track's own cover fields first, then strict same-song
/// matches on NetEase / QQ / Kugou (title + main artist + duration,
/// version-variant markers must agree, same album preferred). A wrong
/// cover is worse than the placeholder, so anything uncertain is refused.
enum CoverFallbackResolver {
    /// The track's own cover address, whichever field carries it.
    /// Empty/whitespace strings count as missing.
    static func ownCoverURLString(_ track: Track) -> String? {
        for candidate in [track.album.picUrl, track.platformSong?.coverURL?.absoluteString] {
            if let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty, URL(string: value) != nil {
                return value
            }
        }
        return nil
    }

    /// Own cover, else strict cross-platform completion, cached per song
    /// (in-flight coalesced) so list rows can complete missing covers
    /// without a search storm while scrolling.
    static func resolvedCoverURLString(for track: Track) async -> String? {
        if let own = ownCoverURLString(track) { return own }
        return await CoverCompletionCache.shared.cover(for: track)
    }

    /// Strict same-song cover from another platform, or nil.
    static func crossPlatformCoverURLString(for track: Track) async -> String? {
        let artist = track.artists.first?.name ?? ""
        guard !track.name.isEmpty, !artist.isEmpty else { return nil }
        let query = "\(track.name) \(artist)"

        // NetEase
        if let result = try? await NeteaseAPI.search(query, type: .songs, limit: 10),
           let songs = result.songs {
            let candidates = songs.compactMap { song -> (score: Int, cover: String)? in
                guard let cover = song.album.picUrl, !cover.isEmpty,
                      accepts(title: song.name, artists: song.artistNames,
                              album: song.album.name, duration: song.duration,
                              track: track) else { return nil }
                return (score(album: song.album.name, track: track), cover)
            }
            if let best = candidates.max(by: { $0.score < $1.score }) { return best.cover }
        }
        if Task.isCancelled { return nil }

        // QQ
        if let songs = try? await QQMusicAPI.shared.searchSongs(keyword: query, limit: 10) {
            if let cover = bestProviderCover(songs, track: track) { return cover }
        }
        if Task.isCancelled { return nil }

        // Kugou
        if let songs = try? await KugouMusicAPI.shared.searchSongs(keyword: query, limit: 10) {
            if let cover = bestProviderCover(songs, track: track) { return cover }
        }
        return nil
    }

    private static func bestProviderCover(_ songs: [ProviderSong], track: Track) -> String? {
        let candidates = songs.compactMap { song -> (score: Int, cover: String)? in
            guard let cover = song.coverURL?.absoluteString, !cover.isEmpty,
                  accepts(title: song.name, artists: song.artists,
                          album: song.album, duration: song.duration,
                          track: track) else { return nil }
            return (score(album: song.album, track: track), cover)
        }
        return candidates.max(by: { $0.score < $1.score })?.cover
    }

    /// Same album outranks a compilation/single cover of the same song.
    private static func score(album: String, track: Track) -> Int {
        MotionCoverMatcher.sameRelease(album, track.album.name) ? 2 : 1
    }

    static func accepts(title: String, artists: String, album: String,
                        duration: TimeInterval, track: Track) -> Bool {
        guard MotionCoverMatcher.titleMatches(title, track.name),
              let mainArtist = track.artists.first?.name,
              artists.split(separator: "/").contains(where: {
                  MotionCoverMatcher.artistMatches(
                      String($0).trimmingCharacters(in: .whitespaces), mainArtist)
              }),
              !MotionCoverMatcher.variantMismatch(
                  candidateTitle: title, candidateAlbum: album,
                  ownTitle: track.name, ownAlbum: track.album.name)
        else { return false }
        if track.duration > 0, duration > 0 {
            return abs(duration - track.duration) <= 5
        }
        return true
    }
}


/// Session cache for completed covers: one search per missing-cover song,
/// shared by every row showing it; misses are remembered for the session
/// so scrolling back does not re-search the same song.
actor CoverCompletionCache {
    static let shared = CoverCompletionCache()
    private var results: [String: String?] = [:]
    private var inflight: [String: Task<String?, Never>] = [:]

    func cover(for track: Track) async -> String? {
        let key = track.playbackIdentityKey
        if let hit = results[key] { return hit }
        if let task = inflight[key] { return await task.value }
        let task = Task { await CoverFallbackResolver.crossPlatformCoverURLString(for: track) }
        inflight[key] = task
        let value = await task.value
        inflight[key] = nil
        results[key] = value
        return value
    }
}

extension Track {
    /// Same track with a completed cover (identity/platform untouched).
    func withCoverURLString(_ cover: String) -> Track {
        Track(id: id, name: name, platformSong: platformSong, artists: artists,
              album: AlbumRef(id: album.id, name: album.name, picUrl: cover),
              durationMS: durationMS, alias: alias, transNames: transNames,
              fee: fee, mvID: mvID, trackNo: trackNo, disc: disc,
              noCopyright: noCopyright, isCloud: isCloud,
              embeddedPrivilege: embeddedPrivilege)
    }
}
