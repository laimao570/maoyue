// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
// MeloX's result is just the matched NetEase song; this version also
// carries the track resolved to the current platform's catalog, so the
// audio that plays comes from the platform the user is on.

import Foundation

struct SongRecognitionResult: Identifiable {
    var id: Int { song.id }

    /// The song the matcher found, always from NetEase's library.
    var song: Track
    let startTimeMilliseconds: Int?

    /// The track that actually plays: the same song from the current
    /// platform's catalog when one was found, otherwise the NetEase song.
    var resolvedTrack: Track
    /// Which platform `resolvedTrack` belongs to.
    var resolvedProvider: MusicProvider

    var playbackPosition: TimeInterval {
        TimeInterval(max(startTimeMilliseconds ?? 0, 0)) / 1_000
    }

    init(song: Track, startTimeMilliseconds: Int?) {
        self.song = song
        self.startTimeMilliseconds = startTimeMilliseconds
        self.resolvedTrack = song
        self.resolvedProvider = .netease
    }
}
