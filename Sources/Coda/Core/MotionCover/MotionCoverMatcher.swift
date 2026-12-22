import Foundation

/// Finds the Apple Music release a song belongs to. Motion artwork is made for
/// one release, so the release has to match, not just the song: the wrong
/// moving cover is worse than the right still one.
///
/// Adapted from the upstream Coda implementation, with the title/artist
/// normalisation inlined so it stands alone in this codebase.
struct MotionCoverMatcher: Sendable {
    enum Outcome: Equatable, Sendable {
        case video(albumID: String, playlist: URL)
        /// The release was found and has no motion artwork.
        case noVideo
        case unmatched
    }

    /// Album pages opened per song at most.
    static let pageLimit = 4

    /// The search page for a term, and the page of an album. Both throw when
    /// the network fails, which must not be remembered as "no such album".
    let searchPage: @Sendable (String) async throws -> String
    let albumPage: @Sendable (String) async throws -> String

    func find(_ track: Track) async throws -> Outcome {
        guard !track.album.name.isEmpty,
              let artist = track.artists.first?.name, !artist.isEmpty else { return .unmatched }
        var opened = Set<String>()
        var matched = false

        func open(_ ids: [String]) async throws -> Outcome? {
            for id in ids where opened.count < Self.pageLimit && opened.insert(id).inserted {
                try Task.checkCancellation()
                guard let album = AppleMusicPage.album(try await albumPage(id)),
                      Self.accepts(album, track: track) else { continue }
                matched = true
                if let playlist = album.tallVideo ?? album.squareVideo {
                    return .video(albumID: album.id, playlist: playlist)
                }
            }
            return nil
        }

        // By album first: its own page settles both questions at once.
        if let hits = AppleMusicPage.search(try await searchPage("\(track.album.name) \(artist)")) {
            let albums = hits.albums.filter {
                Self.sameRelease($0.title, track.album.name)
                    && Self.creditsMainArtist($0.artists, track: track)
            }
            // "Midnights" before "Midnights (3am Edition)", whose cover differs.
            let exact = albums.filter { Self.exactTitle($0.title, track.album.name) }
            if let found = try await open((exact.isEmpty ? albums : exact).map(\.id)) { return found }
        }
        if matched { return .noVideo }
        // Compilations and albums filed under another artist: by the song.
        if let hits = AppleMusicPage.search(try await searchPage("\(track.name) \(artist)")) {
            let songs = hits.songs.filter {
                Self.titleMatches($0.title, track.name)
                    && Self.creditsMainArtist($0.artists, track: track)
            }
            if let found = try await open(songs.map(\.albumID)) { return found }
        }
        return matched ? .noVideo : .unmatched
    }

    /// The same release, and the song is on it at about the same length.
    static func accepts(_ album: AppleMusicPage.Album, track: Track) -> Bool {
        guard sameRelease(album.title, track.album.name) else { return false }
        return album.tracks.contains { candidate in
            titleMatches(candidate.title, track.name)
                && (track.duration <= 0 || candidate.duration <= 0
                    || abs(candidate.duration - track.duration) <= 5)
        }
    }

    static func sameRelease(_ lhs: String, _ rhs: String) -> Bool {
        let lhs = normalized(plainAlbum(lhs)), rhs = normalized(plainAlbum(rhs))
        return !lhs.isEmpty && lhs == rhs
    }

    private static func exactTitle(_ lhs: String, _ rhs: String) -> Bool {
        normalized(plainAlbum(lhs)) == normalized(plainAlbum(rhs))
    }

    /// Apple files singles as "稻香 - Single"; other catalogs use the bare title.
    private static func plainAlbum(_ title: String) -> String {
        title.replacingOccurrences(of: #"\s+-\s+(single|ep)$"#,
                                   with: "",
                                   options: [.regularExpression, .caseInsensitive])
    }

    // MARK: - Normalisation

    /// Case-, punctuation- and width-insensitive comparison key. Bracketed
    /// suffixes (feat. credits, version tags) are dropped from titles, but
    /// kept distinguishable for albums through `sameRelease` on the full
    /// normalised string.
    static func normalized(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                  locale: nil)
        let kept = folded.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }
        return String(String.UnicodeScalarView(kept)).lowercased()
    }

    /// Title match tolerant of trailing bracketed credits such as
    /// "Song (feat. X)" or "Song（Live）" on either side.
    static func titleMatches(_ lhs: String, _ rhs: String) -> Bool {
        let a = normalized(baseTitle(lhs)), b = normalized(baseTitle(rhs))
        return !a.isEmpty && a == b
    }

    private static func baseTitle(_ title: String) -> String {
        var result = title
        for open in ["(", "（", "[", "【"] {
            if let range = result.range(of: open) {
                result = String(result[..<range.lowerBound])
            }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    static func creditsMainArtist(_ artists: [String], track: Track) -> Bool {
        guard let main = track.artists.first?.name else { return false }
        let key = normalized(main)
        guard !key.isEmpty else { return false }
        return artists.contains { normalized($0) == key }
    }
}
