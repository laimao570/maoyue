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
    /// Cover identity must separate same-title/same-artist releases:
    /// playback identity alone collides across albums/versions (and
    /// some providers report id 0), letting one release's completed
    /// cover paint onto another on every surface sharing the cache.
    static func coverIdentityKey(_ track: Track) -> String {
        let albumID = track.platformSong?.qqAlbumMID ?? track.platformSong?.kugouAlbumId ?? ""
        return "\(track.playbackIdentityKey)|album:\(track.album.id):\(albumID):\(MotionCoverMatcher.normalized(track.album.name))|duration:\(Int(track.duration.rounded()))"
    }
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

    /// Playlist cover when the playlist has none of its own （洋洋
    /// 2027-01-02: 「拿首歌做封面不就好了」): the first track in
    /// playlist order whose cover resolves — own field first, else the
    /// same strict completion the song rows already use. Rows showed
    /// covers while the hero/cards stayed grey because they only ever
    /// looked at the tracks' own (empty) fields and depended on a
    /// backfill write-back that could miss. Sequential in playlist
    /// order, stops at the first hit; completion is cached/coalesced
    /// per song, so this shares the rows' searches.
    static func firstPlaylistCoverURLString(tracks: [Track]) async -> String? {
        for track in tracks {
            if Task.isCancelled { return nil }
            if let cover = await resolvedCoverURLString(for: track) {
                return cover
            }
        }
        return nil
    }

    /// Strict same-song cover from another platform, or nil.
    static func crossPlatformCoverURLString(for track: Track) async -> String? {
        let artist = track.artists.first?.name ?? ""
        guard !track.name.isEmpty, !artist.isEmpty else { return nil }
        let query = "\(track.name) \(artist)"
        let isAppleTrack = track.platformSong?.source == .apple

        // Apple catalog first for Apple library songs: their own
        // artwork often never loads from MusicKit (sparse playlist
        // tracks), and the catalog cover is the same release's art.
        if isAppleTrack {
            if let cover = await appleCatalogCover(query: query, track: track) {
                return cover
            }
            if Task.isCancelled { return nil }
        } else if let result = try? await NeteaseAPI.search(query, type: .songs, limit: 10),
           let songs = result.songs {
            let candidates = songs.compactMap { song -> (score: Int, cover: String)? in
                guard let cover = song.album.picUrl, !cover.isEmpty,
                      accepts(title: song.name, artists: song.artistNames,
                              album: song.album.name, duration: song.duration,
                              track: track) else { return nil }
                return (score(album: song.album.name, track: track), cover)
            }
            if let best = bestCandidate(candidates) { return best }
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
        if Task.isCancelled { return nil }

        // Apple catalog last for non-Apple tracks.
        if !isAppleTrack {
            return await appleCatalogCover(query: query, track: track)
        }
        return nil
    }

    private static func appleCatalogCover(query: String, track: Track) async -> String? {
        guard let songs = try? await AppleMusicAPI.shared.searchSongs(keyword: query, limit: 10)
        else { return nil }
        return bestProviderCover(songs, track: track)
    }

    private static func bestProviderCover(_ songs: [ProviderSong], track: Track) -> String? {
        let candidates = songs.compactMap { song -> (score: Int, cover: String)? in
            // Apple library song with a known album: a different-album
            // catalog hit with no duration to verify is a wrong cover
            // waiting to happen — refuse it.
            if track.platformSong?.source == .apple,
               !track.album.name.isEmpty,
               !MotionCoverMatcher.sameRelease(song.album, track.album.name),
               track.duration <= 0 || song.duration <= 0 { return nil }
            guard let cover = song.coverURL?.absoluteString, !cover.isEmpty,
                  accepts(title: song.name, artists: song.artists,
                          album: song.album, duration: song.duration,
                          track: track) else { return nil }
            return (score(album: song.album, track: track), cover)
        }
        return bestCandidate(candidates)
    }

    /// Highest score, earliest search hit on ties. `max(by:)` returns
    /// the LAST tied candidate, which silently preferred later,
    /// less-relevant editions over the top strict match.
    private static func bestCandidate(_ candidates: [(score: Int, cover: String)]) -> String? {
        candidates.enumerated().max {
            $0.element.score == $1.element.score ? $0.offset > $1.offset : $0.element.score < $1.element.score
        }?.element.cover
    }

    /// Same album outranks a compilation/single cover of the same song.
    private static func score(album: String, track: Track) -> Int {
        MotionCoverMatcher.sameRelease(album, track.album.name) ? 2 : 1
    }

    static func accepts(title: String, artists: String, album: String,
                        duration: TimeInterval, track: Track) -> Bool {
        accepts(title: title, artists: artists, album: album, duration: duration,
                ownTitle: track.name, ownArtist: track.artists.first?.name ?? "",
                ownAlbum: track.album.name, ownDuration: track.duration)
    }

    /// Strict same-song test shared with the Apple library enrichment:
    /// title + main artist + variant markers + duration must agree.
    static func accepts(title: String, artists: String, album: String,
                        duration: TimeInterval, ownTitle: String,
                        ownArtist: String, ownAlbum: String,
                        ownDuration: TimeInterval) -> Bool {
        guard !ownArtist.isEmpty,
              MotionCoverMatcher.titleMatches(title, ownTitle),
              artists.components(separatedBy: CharacterSet(charactersIn: "/、&")).contains(where: {
                  MotionCoverMatcher.artistMatches(
                      String($0).trimmingCharacters(in: .whitespaces), ownArtist)
              }),
              !MotionCoverMatcher.variantMismatch(
                  candidateTitle: title, candidateAlbum: album,
                  ownTitle: ownTitle, ownAlbum: ownAlbum)
        else { return false }
        // A known album only accepts that album's cover. Accepting a
        // same-title compilation/single cover (the old score-1 path)
        // is exactly how a song ends up wearing another release's art.
        if !ownAlbum.isEmpty {
            return MotionCoverMatcher.sameRelease(album, ownAlbum)
                && (ownDuration <= 0 || duration <= 0 || abs(duration - ownDuration) <= 5)
        }
        // No album to verify against: duration is the only evidence
        // this is the same recording, so unknown duration refuses.
        return ownDuration > 0 && duration > 0 && abs(duration - ownDuration) <= 5
    }
}


/// Session cache for completed covers: one search per missing-cover song,
/// shared by every row showing it. Hits are kept for the session; misses
/// are retried after a minute — a transient network/token failure used
/// to grey a song's cover on every surface until relaunch.
actor CoverCompletionCache {
    static let shared = CoverCompletionCache()
    private var results: [String: (value: String?, at: Date)] = [:]
    private var inflight: [String: Task<String?, Never>] = [:]

    func cover(for track: Track) async -> String? {
        let key = CoverFallbackResolver.coverIdentityKey(track)
        if let hit = results[key],
           hit.value != nil || Date().timeIntervalSince(hit.at) < 60 {
            return hit.value
        }
        if let task = inflight[key] { return await task.value }
        let task = Task { await CoverFallbackResolver.crossPlatformCoverURLString(for: track) }
        inflight[key] = task
        let value = await task.value
        inflight[key] = nil
        results[key] = (value, Date())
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
