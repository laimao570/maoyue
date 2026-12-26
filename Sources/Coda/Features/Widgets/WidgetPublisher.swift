// SPDX-License-Identifier: AGPL-3.0-or-later
// App-side widget publishing: writes the now-playing snapshot (with the
// next lyric lines pre-scheduled) into the App Group container and asks
// WidgetKit to reload. When re-signing stripped the App Group, writes
// fail silently and the widget shows its placeholder — see
// WidgetSharedStore for the signing reality.

#if os(iOS)
import Foundation
import ImageIO
import UIKit
import WidgetKit

@MainActor
enum WidgetPublisher {
    private static var lastTrackID: Int?
    private static var artworkTask: Task<Void, Never>?
    private static var lastPublishedSignature: String?
    private static var lastPublishedProgress: (progress: TimeInterval, isPlaying: Bool, updatedAt: Date)?
    private static var lastIsPlaying: Bool?
    /// Trailing coalesced reload for non-critical publishes (lyrics /
    /// artwork arrival). WidgetKit reloads are budgeted by the system;
    /// reloading on every publish (track change + lyrics-nil + lyrics
    /// arrival + scrobble + artwork = 5+ per song) burns the budget and
    /// the system then drops the one reload that matters — the track
    /// change — leaving the widget stuck on the previous song.
    private static var pendingReloadTask: Task<Void, Never>?
    /// A merged track-change reload is pending: publishes that land
    /// inside the window (lyrics, artwork, buffering end, play
    /// state) only write the snapshot; the one reload reads the
    /// latest. Per song this costs ONE budgeted reload instead of
    /// 4-5, which is what exhausted the WidgetKit budget and made
    /// the system drop the track-change reload itself （真机：切歌
    /// 小组件还停在上一首，必须点一下才刷新）.
    private static var mergedReloadPending = false
    private static var mergedWindowStart: Date?
    private static var lastTrackReloadAt: Date?
    private static var artworkPendingTrackID: Int?
    /// Reloads actually requested today, for Settings diagnostics.
    private(set) static var reloadCountToday: Int {
        get {
            let key = "widget.reloadCount." + Self.dayKey
            return UserDefaults.standard.integer(forKey: key)
        }
        set { UserDefaults.standard.set(newValue, forKey: "widget.reloadCount." + Self.dayKey) }
    }
    private static var dayKey: String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }
    static func requestReload() {
        reloadCountToday += 1
        // Reload every timeline, not only the expected kind: after
        // re-signing, an extension can be re-registered under the
        // same bundle while WidgetKit still holds the old kind
        // registration, and a kind-scoped reload then reaches
        // nothing the user actually placed on the Home Screen.
        WidgetCenter.shared.reloadAllTimelines()
    }
    /// Continuation publish scheduled before the 60 pre-scheduled
    /// lyric entries run out; without it a long song's widget froze
    /// on the 60th line until some unrelated publish happened.
    private static var continuationTask: Task<Void, Never>?
    private static var lastPublishAt: Date?

    /// Whether app and widget can exchange data under the current
    /// signing. Surfaced in Settings so a placeholder widget is
    /// explainable instead of mysterious.
    static var isAvailable: Bool { WidgetSharedStore.isSharedContainerAvailable }

    /// `isTrackChange` is set from `currentTrack`'s didSet, the one
    /// moment the widget must follow immediately. At that point
    /// `player.lyrics` still holds the previous song's lines and the
    /// playback position is still the old song's, so both are
    /// suppressed: the snapshot carries the new title/artist with no
    /// lyric and no upcoming lines, and the lyrics-arrival publish a
    /// moment later fills them in. Without this call, a track change
    /// only reached the widget incidentally (lyrics arrival, scrobble
    /// start, play-state toggle) — when lyrics failed to load, the
    /// widget stayed on the previous song indefinitely.
    /// `positionOverride`: seek publishes before the engine lands
    /// on the target, when `livePlaybackTime` still reports the
    /// pre-seek position — scheduling from that stale position
    /// left the widget walking the old timeline after a scrub
    /// (真机: 拉进度条后小组件歌词不动/跑偏). `forceCritical`
    /// bypasses dedupe/coalescing for seek completion, pause and
    /// resume, where the timeline must be rebuilt now.
    static func publish(player: PlayerService, isTrackChange: Bool = false,
                        positionOverride: TimeInterval? = nil,
                        forceCritical: Bool = false) {
        guard let track = player.currentTrack else {
            lastPublishedSignature = nil
            lastPublishedProgress = nil
            lastIsPlaying = nil
            pendingReloadTask?.cancel()
            pendingReloadTask = nil
            continuationTask?.cancel()
            continuationTask = nil
            if WidgetSharedStore.write(.placeholder, clearArtwork: true) {
                requestReload()
            }
            lastTrackID = nil
            return
        }
        let now = Date()
        let position = isTrackChange
            ? 0
            : (positionOverride ?? player.livePlaybackTime)
                + player.lyricsTimeOffset
        let lines = isTrackChange ? [] : (player.lyrics?.lines ?? [])
        let active = lines.lastIndex { $0.time <= position }
        let currentLine = active.flatMap { lines.indices.contains($0) ? lines[$0].text : nil }
        let nextLine = active.flatMap { lines.indices.contains($0 + 1) ? lines[$0 + 1].text : nil }
        // Pre-schedule upcoming lines so the widget timeline advances
        // lyrics on its own between app writes.
        var upcoming: [WidgetUpcomingLyric] = []
        // Only pre-schedule while audio actually advances: during
        // buffering the wall clock runs but the song does not, and
        // entries dated from `now` would fire early and drift the
        // widget ahead of lock screen / island. The play-state /
        // buffering-end publish rebuilds the schedule.
        if player.isPlaying, !player.isBuffering {
            let start = (active ?? -1) + 1
            for index in start..<min(lines.count, start + 60) {
                let line = lines[index]
                guard line.time > position else { continue }
                upcoming.append(WidgetUpcomingLyric(
                    date: now.addingTimeInterval(line.time - position),
                    text: line.text,
                    nextText: lines.indices.contains(index + 1) ? lines[index + 1].text : nil
                ))
            }
        }
        let trackChanged = isTrackChange || lastTrackID != track.id
        lastTrackID = track.id
        // Critical publishes reload immediately; everything else
        // (lyrics arrival, artwork arrival, duplicate state reports)
        // only writes the snapshot and coalesces into one trailing
        // reload, so a song costs ~2 budgeted reloads instead of 5+.
        // Lyric-line advance within a song never publishes at all —
        // the pre-scheduled timeline entries walk the lines.
        var seekDeviation = false
        if let last = lastPublishedProgress, !trackChanged {
            var expected = last.progress
            if last.isPlaying {
                expected += now.timeIntervalSince(last.updatedAt)
            }
            seekDeviation = abs(position - expected) > 2.5
        }
        let critical = forceCritical
            || trackChanged
            || lastIsPlaying != player.isPlaying
            || seekDeviation
        // Duplicate publish (play-state didSet + scrobble start):
        // same track/state/lyric/upcoming lines and progress where
        // extrapolation expects it — skip the App Group write and
        // the WidgetKit timeline reload. The first upcoming date is
        // rounded to whole seconds: the raw Double differs on every
        // publish, which made this dedupe almost never hit.
        let signature = "\(track.id)|\(player.isPlaying)|\(currentLine ?? "")|"
            + "\(upcoming.count)|\(Int(upcoming.first?.date.timeIntervalSince1970 ?? 0))"
        if !critical, signature == lastPublishedSignature,
           let last = lastPublishedProgress {
            var expected = last.progress
            if last.isPlaying {
                expected += now.timeIntervalSince(last.updatedAt)
            }
            if abs(position - expected) <= 1.5 {
                return
            }
        }
        if critical, signature == lastPublishedSignature,
           let last = lastPublishedProgress, let lastAt = lastPublishAt,
           abs(position - last.progress) <= 1,
           now.timeIntervalSince(lastAt) < 2 {
            return
        }
        lastIsPlaying = player.isPlaying
        lastPublishedSignature = signature
        lastPublishAt = now
        lastPublishedProgress = (position, player.isPlaying, now)
        let duration = player.duration > 0 ? player.duration : track.duration
        let rawPosition = isTrackChange ? 0
            : (positionOverride ?? player.livePlaybackTime)
        let next = nextTrack(player: player, current: track)
        let endDate: Date? = (player.isPlaying && !player.isBuffering
            && duration > rawPosition && next != nil)
            ? now.addingTimeInterval(duration - rawPosition) : nil
        let snapshot = WidgetNowPlayingSnapshot(
            trackID: track.id, title: track.name, artist: track.artistNames,
            album: track.album.name, lyricLine: currentLine, nextLyricLine: nextLine,
                    nextLyricDate: upcoming.first?.date,
            isPlaying: player.isPlaying, progress: position,
            duration: duration,
            updatedAt: now, hasArtwork: !trackChanged, upcomingLyrics: upcoming,
            nextTrackID: next?.id, nextTitle: next?.name,
            nextArtist: next?.artistNames, nextAlbum: next?.album.name,
            nextDuration: next?.duration, trackEndDate: endDate
        )
        guard WidgetSharedStore.write(snapshot, clearArtwork: trackChanged) else { return }
        if trackChanged {
            // Reload NOW with the new title/artist. The previous
            // design waited 1.2-3.5s to merge lyrics/artwork into
            // a single reload, but that delayed Task is exactly
            // what iOS suspends when the user skips a song and
            // immediately goes Home / locks the phone: the reload
            // never fired and the widget stayed on the old song
            // until tapped. Rapid skipping still coalesces: only
            // the first change in a 2s burst reloads immediately,
            // later ones ride the trailing merged reload.
            if let last = lastTrackReloadAt, now.timeIntervalSince(last) < 2 {
                scheduleMergedReload()
            } else {
                lastTrackReloadAt = now
                requestReload()
                scheduleMergedReload()
            }
        } else if critical && (forceCritical || !mergedReloadPending || !player.isPlaying) {
            // Pause / seek / user action: immediate. A play-state
            // or buffering critical inside the merged window only
            // writes; the pending reload picks it up.
            reloadTimelines(critical: true)
        } else {
            reloadTimelines(critical: false)
        }
        scheduleContinuation(upcoming: upcoming, totalLines: lines.count,
                             scheduledThrough: min(lines.count, (active ?? -1) + 1 + upcoming.count),
                             isPlaying: player.isPlaying && !player.isBuffering)
        if trackChanged {
            fetchArtwork(for: track, snapshot: snapshot)
        }
    }

    private static func scheduleContinuation(upcoming: [WidgetUpcomingLyric],
                                             totalLines: Int, scheduledThrough: Int,
                                             isPlaying: Bool) {
        continuationTask?.cancel()
        continuationTask = nil
        guard isPlaying, scheduledThrough < totalLines,
              let last = upcoming.last else { return }
        // Republish 10s before the last pre-scheduled line fires so
        // the next 60 entries are ready; at least 20s out to avoid
        // a publish loop on dense lyrics.
        let delay = max(20, last.date.timeIntervalSinceNow - 10)
        continuationTask = Task {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            publish(player: PlayerService.shared)
        }
    }

    private static func nextTrack(player: PlayerService, current: Track) -> Track? {
        if player.repeatMode == .one, !player.isFMMode { return current }
        if let next = player.upcomingTracks.first { return next }
        if player.isFMMode { return player.fmUpcoming.first }
        if player.repeatMode == .all { return player.activeQueue.first }
        return nil
    }

    /// One reload for the whole track-change burst: wait 1.2s for
    /// lyrics/artwork/buffering to land in the snapshot, extend
    /// while they are still in flight up to 3.5s from the first
    /// change in the burst (rapid skipping coalesces into the
    /// same single reload, latest snapshot wins).
    private static func scheduleMergedReload() {
        if mergedReloadPending { return }
        mergedReloadPending = true
        mergedWindowStart = Date()
        pendingReloadTask?.cancel()
        pendingReloadTask = Task {
            try? await Task.sleep(for: .seconds(1.2))
            while !Task.isCancelled,
                  let start = mergedWindowStart,
                  Date().timeIntervalSince(start) < 3.5 {
                let player = PlayerService.shared
                let lyricsInFlight = player.lyrics == nil && !player.lyricsLoadFailed
                let artworkInFlight = artworkPendingTrackID != nil
                    && artworkPendingTrackID == player.currentTrack?.id
                if !lyricsInFlight && !artworkInFlight { break }
                try? await Task.sleep(for: .seconds(0.4))
            }
            guard !Task.isCancelled else { return }
            mergedReloadPending = false
            mergedWindowStart = nil
            pendingReloadTask = nil
            requestReload()
        }
    }

    private static func reloadTimelines(critical: Bool) {
        if critical {
            pendingReloadTask?.cancel()
            pendingReloadTask = nil
            mergedReloadPending = false
            mergedWindowStart = nil
            requestReload()
            return
        }
        // Inside the merged track-change window the pending reload
        // already covers this write; scheduling another would burn
        // a second budgeted reload for the same song.
        if mergedReloadPending { return }
        // Coalesce bursts (lyrics + artwork landing seconds apart)
        // into a single trailing reload.
        pendingReloadTask?.cancel()
        pendingReloadTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            pendingReloadTask = nil
            requestReload()
        }
    }

    /// ImageIO thumbnail decode bounded to `maxSide` pixels.
    private static func thumbnail(_ data: Data, maxSide: Int) -> UIImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(
            data as CFData, sourceOptions as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    private static func fetchArtwork(for track: Track, snapshot: WidgetNowPlayingSnapshot) {
        artworkTask?.cancel()
        artworkPendingTrackID = track.id
        guard let url = track.album.picUrl?.resizedImageURL(512) else {
            artworkPendingTrackID = nil
            return
        }
        artworkTask = Task {
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  !Task.isCancelled, lastTrackID == track.id,
                  // Bounded decode: some platform covers ignore the
                  // requested 512px and arrive at original size;
                  // UIImage(data:) would decode all of it just to
                  // re-encode a widget thumbnail.
                  let image = Self.thumbnail(data, maxSide: 512),
                  let jpeg = image.jpegData(compressionQuality: 0.85)
            else {
                if artworkPendingTrackID == track.id { artworkPendingTrackID = nil }
                return
            }
            if artworkPendingTrackID == track.id { artworkPendingTrackID = nil }
            // Store the artwork file only — writing the captured
            // snapshot back would rewind lyric/progress to seconds
            // ago if the widget reloaded in between. The fresh
            // publish below flips hasArtwork on the current snapshot.
            guard WidgetSharedStore.writeArtwork(jpeg) else { return }
            lastPublishedSignature = nil
            publish(player: PlayerService.shared)
        }
    }
}
#endif
