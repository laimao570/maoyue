import Foundation

/// Conservative same-recording identity for search de-duplication and
/// playlist-health repair candidates (1.5.2 items 5 and 7).
///
/// Two tracks merge only when every checkable fact agrees: normalized
/// title, version tags (live / instrumental / cover / remix …), artist
/// credits, duration within two seconds, and — for search grouping —
/// the album. Anything unknown or conflicting stays separate; showing
/// a duplicate is recoverable, merging two different recordings is not.
enum RecordingIdentity {
    /// Search grouping and strict repair both cap the duration gap here.
    static let maximumDurationDifferenceMS = 2_000

    /// Version tags from the title plus the album name. Instrumental
    /// editions often keep a plain title and only say 伴奏 in the album.
    static func versionTags(of track: Track) -> Set<String> {
        // Album-derived tags stay limited to the recording-changing
        // kinds; an album called 钢琴曲集 must not brand every studio
        // track on it a piano version.
        let albumTags = LyricsTitle.versionTags(in: track.album.name)
            .intersection(["live", "inst", "cover", "remix", "dj"])
        return LyricsTitle(track.name).versions.union(albumTags)
    }

    /// Short badge for a non-studio recording, nil for a plain studio cut.
    /// Never claims 原版: absence of a tag is not proof of the original.
    static func variantLabel(of track: Track) -> String? {
        let tags = versionTags(of: track)
        if tags.contains("live") { return "现场版" }
        if tags.contains("inst") { return "伴奏版" }
        if tags.contains("cover") { return "翻唱版" }
        if tags.contains("remix") { return "Remix" }
        if tags.contains("dj") { return "DJ版" }
        if tags.contains("acoustic") { return "不插电版" }
        if tags.contains("demo") { return "Demo" }
        return tags.isEmpty ? nil : "其他版本"
    }

    static func isLive(_ track: Track) -> Bool { versionTags(of: track).contains("live") }
    static func isInstrumental(_ track: Track) -> Bool { versionTags(of: track).contains("inst") }

    /// Normalized artist credit set. Provider tracks often carry the
    /// whole "A / B" credit in one ArtistRef, so split before keying.
    static func artistKeys(of track: Track) -> Set<String> {
        var keys = Set<String>()
        for artist in track.artists {
            for part in artist.name.split(whereSeparator: { "/&、,，;；".contains($0) }) {
                let key = LyricsArtistName.key(String(part).trimmingCharacters(in: .whitespaces))
                if !key.isEmpty { keys.insert(key) }
            }
        }
        return keys
    }

    private static func primaryArtistKey(of track: Track) -> String? {
        guard let first = track.artists.first else { return nil }
        let head = first.name.split(whereSeparator: { "/&、,，;；".contains($0) }).first
            .map { String($0).trimmingCharacters(in: .whitespaces) } ?? first.name
        let key = LyricsArtistName.key(head)
        return key.isEmpty ? nil : key
    }

    /// Parsed-once identity features, so grouping a page of results
    /// never re-parses titles inside the pairwise comparisons.
    private struct Feature {
        let track: Track
        let title: LyricsTitle
        let titleNames: Set<String>
        let tags: Set<String>
        let artists: Set<String>
        let albumBase: String

        init(_ track: Track) {
            self.track = track
            title = LyricsTitle(track.name)
            titleNames = title.names(aliases: track.alias + track.transNames)
            tags = versionTags(of: track)
            artists = artistKeys(of: track)
            albumBase = LyricsTitle(track.album.name).base
        }
    }

    private static func titlesMatch(_ lhs: Feature, _ rhs: Feature) -> Bool {
        guard !lhs.title.base.isEmpty, !rhs.title.base.isEmpty else { return false }
        if lhs.title.base == rhs.title.base { return true }
        // A catalog alias / translated title counts only when it names
        // the other side's base title exactly; a shared annotation
        // alone never merges two songs.
        return lhs.titleNames.contains(rhs.title.base)
            || rhs.titleNames.contains(lhs.title.base)
    }

    private static func durationsMatch(_ lhs: Track, _ rhs: Track) -> Bool {
        lhs.durationMS > 0 && rhs.durationMS > 0
            && abs(lhs.durationMS - rhs.durationMS) <= maximumDurationDifferenceMS
    }

    private static func isSameRecording(_ lhs: Feature, _ rhs: Feature) -> Bool {
        guard lhs.track.playbackIdentityKey != rhs.track.playbackIdentityKey else { return true }
        guard titlesMatch(lhs, rhs), lhs.tags == rhs.tags,
              durationsMatch(lhs.track, rhs.track) else { return false }
        guard !lhs.artists.isEmpty, !rhs.artists.isEmpty,
              lhs.artists.isSubset(of: rhs.artists) || rhs.artists.isSubset(of: lhs.artists)
        else { return false }
        guard !lhs.albumBase.isEmpty, !rhs.albumBase.isEmpty else { return false }
        return lhs.albumBase == rhs.albumBase
    }

    /// Same recording for search grouping: title, version, artists,
    /// duration and album must all agree. A missing album on either
    /// side refuses the merge (专辑对不上不合并, unknown included).
    static func isSameRecording(_ lhs: Track, _ rhs: Track) -> Bool {
        isSameRecording(Feature(lhs), Feature(rhs))
    }

    /// Strict repair candidate for a broken playlist entry: same title,
    /// same primary artist, duration within two seconds, and neither
    /// side is a live or instrumental cut. The album is not required —
    /// the broken edition's album may be exactly what disappeared.
    static func isStrictReplacement(original: Track, candidate: Track) -> Bool {
        guard original.playbackIdentityKey != candidate.playbackIdentityKey,
              titlesMatch(Feature(original), Feature(candidate)),
              versionTags(of: original) == versionTags(of: candidate),
              !isLive(original), !isLive(candidate),
              !isInstrumental(original), !isInstrumental(candidate),
              durationsMatch(original, candidate),
              let originalArtist = primaryArtistKey(of: original),
              primaryArtistKey(of: candidate) == originalArtist
        else { return false }
        return true
    }

    /// One search row: the first-seen track represents the recording,
    /// later strict matches ride along as its versions. Matching runs
    /// against the representative only, so a chain of near-misses can
    /// never drift two different recordings into one row.
    struct Group: Identifiable {
        let representative: Track
        var versions: [Track]
        var id: String { representative.playbackIdentityKey }
    }

    static func group(_ tracks: [Track]) -> [Group] {
        var groups: [Group] = []
        var representativeFeatures: [Feature] = []
        // Bucket representatives by every title name they answer to, so
        // a thousand-track playlist scan only compares plausible pairs.
        var buckets: [String: [Int]] = [:]
        for track in tracks {
            let feature = Feature(track)
            var candidateIndices = Set<Int>()
            for name in feature.titleNames {
                candidateIndices.formUnion(buckets[name] ?? [])
            }
            if let index = candidateIndices.sorted().first(where: {
                isSameRecording(representativeFeatures[$0], feature)
            }) {
                if !groups[index].versions.contains(where: {
                    $0.playbackIdentityKey == track.playbackIdentityKey
                }) {
                    groups[index].versions.append(track)
                }
            } else {
                let index = groups.count
                groups.append(Group(representative: track, versions: [track]))
                representativeFeatures.append(feature)
                for name in feature.titleNames {
                    buckets[name, default: []].append(index)
                }
            }
        }
        return groups
    }

    /// Platform a track belongs to, for version badges. NetEase tracks
    /// carry no platformSong; local files have no platform at all.
    static func provider(of track: Track) -> MusicProvider? {
        if track.isLocalSourceTrack { return nil }
        guard let source = track.platformSong?.source else { return .netease }
        return MusicProvider(rawValue: source.rawValue)
    }
}
