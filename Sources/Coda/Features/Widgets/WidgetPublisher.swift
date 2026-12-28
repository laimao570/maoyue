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
    /// Identity by id + title + artist, not id alone: the same
    /// numeric id can recur for a different song (another platform
    /// or version), and id-only detection then never published the
    /// change at all.
    private static var lastTrackKey: String?
    private static var artworkTask: Task<Void, Never>?
    private static var lastPublishedSignature: String?
    private static var lastPublishedProgress: (progress: TimeInterval, isPlaying: Bool, updatedAt: Date)?
    private static var lastIsPlaying: Bool?
    /// ONE budgeted reload per song: the track change itself.
    /// Lyrics/artwork/buffering/scrobble publishes only write the
    /// snapshot; the timeline provider re-reads it on a short
    /// policy while `contentPending` is set, and the pre-scheduled
    /// lyric/next-track entries walk the rest. The previous design
    /// reloaded immediately on track change AND again 1.2-3.5s
    /// later (merged), plus trailing reloads for late artwork /
    /// lyrics / continuation — 2-4 budgeted reloads per song. The
    /// WidgetKit budget ran out and the system dropped the
    /// track-change reload, so the widget stayed on the previous
    /// song until tapped （真机反复复现）.
    /// The only trailing reload left is a rapid-skip burst: changes
    /// inside 1.5s of the last track reload coalesce into one
    /// reload for the final song of the burst.
    private static var pendingTrackReloadTask: Task<Void, Never>?
    private static var lastTrackReloadAt: Date?
    /// Seek / lyric-offset reload coalescing: one scrub used to
    /// reload at seek start AND again at seek finish (whenever
    /// the landing was not deduped), and repeated scrubbing
    /// burned the WidgetKit budget until the system dropped a
    /// reload and the widget stayed on the pre-scrub lyric
    /// timeline （真机：拉动歌词进度条后小组件跟不上）. Now the
    /// first forced publish reloads immediately, further forced
    /// publishes inside 4s only write the snapshot, and one
    /// trailing reload fires 1.5s after the last of them — the
    /// final position wins, at most ~2 reloads per burst. The
    /// seek-start snapshot also carries `contentPending`, so
    /// the provider re-reads the landed snapshot on its own
    /// short policy even if a reload is dropped.
    private static var pendingForceReloadTask: Task<Void, Never>?
    private static var lastForceReloadAt: Date?
    private static var lastContentPending = false
    /// Track whose complete lyric timeline already spent its one
    /// lyrics-ready reload (see publish). Reset per track.
    private static var timelineReadyKey: String?
    private static var artworkPendingTrackID: Int?
    /// Track key whose artwork file actually landed in the
    /// shared container. `hasArtwork` used to be `!trackChanged`,
    /// claiming a cover that never downloaded (no picUrl / fetch
    /// failed) for the rest of the song.
    private static var artworkReadyKey: String?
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
                        forceCritical: Bool = false,
                        seekPending: Bool = false,
                        continuationReload: Bool = false) {
        ensureSeekBridge()
        guard let track = player.currentTrack else {
            lastPublishedSignature = nil
            lastPublishedProgress = nil
            lastIsPlaying = nil
            pendingTrackReloadTask?.cancel()
            pendingTrackReloadTask = nil
            pendingForceReloadTask?.cancel()
            pendingForceReloadTask = nil
            lastContentPending = false
            timelineReadyKey = nil
            continuationTask?.cancel()
            continuationTask = nil
            artworkTask?.cancel()
            artworkTask = nil
            artworkPendingTrackID = nil
            artworkReadyKey = nil
            if WidgetSharedStore.write(.placeholder, clearArtwork: true) {
                requestReload()
            }
            lastTrackID = nil
            lastTrackKey = nil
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
        // Before the first line (intro) the next line is the
        // first one; `active` is nil there and the widget used
        // to show no upcoming lyric at all until line one hit.
        let nextLine = active.flatMap { lines.indices.contains($0 + 1) ? lines[$0 + 1].text : nil }
            ?? lines.first?.text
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
        let trackKey = track.playbackIdentityKey
        let trackChanged = isTrackChange || lastTrackKey != trackKey
        if trackChanged { timelineReadyKey = nil }
        lastTrackID = track.id
        lastTrackKey = trackKey
        let playStateChanged = lastIsPlaying != player.isPlaying
        // Only track change, play/pause and forced publishes
        // (seek, lyric offset) reload; everything else (lyrics
        // arrival, artwork arrival, buffering end, scrobble,
        // continuation) only writes the snapshot. The provider
        // re-reads it while content is pending, and pre-scheduled
        // entries walk lyric lines / flip to the next song.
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
            || playStateChanged
            || seekDeviation
        // Duplicate publish (play-state didSet + scrobble start):
        // same track/state/lyric/upcoming lines and progress where
        // extrapolation expects it — skip the App Group write and
        // the WidgetKit timeline reload. The first upcoming date is
        // rounded to whole seconds: the raw Double differs on every
        // publish, which made this dedupe almost never hit.
        // Seek start: the engine has not landed yet and the
        // timeline below assumes playback advances from the
        // target immediately. Marking content pending makes the
        // provider re-read the snapshot shortly after, so the
        // landed position (written at seek finish) corrects the
        // widget without a second budgeted reload.
        let contentPending = seekPending
            || isTrackChange
            || player.isBuffering
            || (player.lyrics == nil && !player.lyricsLoadFailed)
            || artworkPendingTrackID == track.id
        // Identity, not id alone: a same-id different song (or a
        // changed next track) inside the dedupe window used to
        // be swallowed, leaving the widget on the previous title.
        let nextForSignature = nextTrack(player: player, current: track)
        let signature = "\(trackKey)|\(player.isPlaying)|\(currentLine ?? "")|"
            + "\(upcoming.count)|\(Int(upcoming.first?.date.timeIntervalSince1970 ?? 0))|"
            + "\(nextForSignature.map { "\($0.id)|\($0.name)" } ?? "")|"
            + "\(artworkReadyKey == trackKey)|"
            // Duration becoming known after the track-change
            // snapshot (some platforms report 0 at first) must
            // republish, or the widget progress bar stays gone.
            + "\(Int(player.duration))|\(lines.count)"
        if !critical, signature == lastPublishedSignature,
           contentPending == lastContentPending,
           let last = lastPublishedProgress {
            var expected = last.progress
            if last.isPlaying {
                expected += now.timeIntervalSince(last.updatedAt)
            }
            if abs(position - expected) <= 1.5 {
                return
            }
        }
        // A forced publish that lands where the last timeline
        // already extrapolates (seek finish right after seek
        // start) needs no reload — but it must still write when
        // it clears the seek-start `contentPending` flag,
        // otherwise the provider keeps re-reading for nothing.
        let settledForce = forceCritical
            && signature == lastPublishedSignature
            && lastPublishedProgress.map { abs(position - $0.progress) <= 1 } == true
            && lastPublishAt.map { now.timeIntervalSince($0) < 2 } == true
        if critical, signature == lastPublishedSignature,
           let last = lastPublishedProgress, let lastAt = lastPublishAt,
           abs(position - last.progress) <= 1,
           now.timeIntervalSince(lastAt) < 2,
           contentPending == lastContentPending {
            return
        }
        lastIsPlaying = player.isPlaying
        lastPublishedSignature = signature
        lastPublishAt = now
        lastPublishedProgress = (position, player.isPlaying, now)
        // At the track-change didSet, `player.duration` still holds
        // the PREVIOUS song's duration (startPlaying sets it after
        // currentTrack); using it scheduled the next-track flip at
        // the wrong end time.
        let duration = isTrackChange
            ? track.duration
            : (player.duration > 0 ? player.duration : track.duration)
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
            updatedAt: now, hasArtwork: artworkReadyKey == trackKey, upcomingLyrics: upcoming,
            nextTrackID: next?.id, nextTitle: next?.name,
            nextArtist: next?.artistNames, nextAlbum: next?.album.name,
            nextDuration: next?.duration, trackEndDate: endDate,
            contentPending: contentPending
        )
        guard WidgetSharedStore.write(snapshot, clearArtwork: trackChanged) else { return }
        lastContentPending = contentPending
        if trackChanged {
            pendingForceReloadTask?.cancel()
            pendingForceReloadTask = nil
            // The song's ONE budgeted reload, immediately, with the
            // new title/artist. Lyrics/artwork landing later only
            // rewrite the snapshot; the provider re-reads it while
            // `contentPending` is set. Rapid skipping coalesces:
            // changes inside 1.5s of the last track reload ride one
            // trailing reload for the final song of the burst.
            if let last = lastTrackReloadAt, now.timeIntervalSince(last) < 1.5 {
                scheduleBurstReload()
            } else {
                pendingTrackReloadTask?.cancel()
                pendingTrackReloadTask = nil
                lastTrackReloadAt = now
                requestReload()
            }
        } else if forceCritical {
            if !lines.isEmpty, player.isPlaying, !player.isBuffering {
                timelineReadyKey = trackKey
            }
            // Seek / lyric offset: user action, reload now — but
            // coalesced (see `pendingForceReloadTask`): a scrub
            // burst costs the first reload plus one trailing
            // reload for the final position, not two per scrub.
            pendingTrackReloadTask?.cancel()
            pendingTrackReloadTask = nil
            if settledForce {
                // Landed where the seek-start timeline already
                // points; the snapshot write above (clearing
                // contentPending) is all that was needed.
                pendingForceReloadTask?.cancel()
                pendingForceReloadTask = nil
            } else if let last = lastForceReloadAt,
                      now.timeIntervalSince(last) < 4 {
                scheduleForceReload()
            } else {
                pendingForceReloadTask?.cancel()
                pendingForceReloadTask = nil
                lastForceReloadAt = now
                requestReload()
            }
        } else if (playStateChanged && (!player.isPlaying
                || lastTrackReloadAt == nil
                || now.timeIntervalSince(lastTrackReloadAt!) >= 3))
            || (seekDeviation && lastTrackReloadAt != nil
                && now.timeIntervalSince(lastTrackReloadAt!) > 30) {
            // Pause: user action, reload now. Resume right after
            // a track change is write-only (the provider's
            // pending re-read picks the corrected play state up)
            // so starting a song from paused does not burn a
            // second reload. A large position deviation long
            // after the track reload means buffering/seek landed
            // late and the timeline must be rebuilt once.
            // This also covers any pending burst reload.
            pendingTrackReloadTask?.cancel()
            pendingTrackReloadTask = nil
            pendingForceReloadTask?.cancel()
            pendingForceReloadTask = nil
            if !lines.isEmpty, player.isPlaying, !player.isBuffering {
                timelineReadyKey = trackKey
            }
            requestReload()
        } else if continuationReload {
            // Next 60 lines are written; reload once so the new
            // timeline is installed before the old entries run
            // out instead of relying solely on `.atEnd` re-reads,
            // which the system may defer past the seam.
            requestReload()
        } else if !trackChanged, timelineReadyKey != trackKey,
                  player.isPlaying, !player.isBuffering,
                  !lines.isEmpty,
                  currentLine != nil || !upcoming.isEmpty {
            // Lyrics-ready reload, once per song. The track-change
            // snapshot has no lyrics (they had not landed yet) and
            // the old design relied on the provider's short
            // `.after` policy to re-read the completed snapshot.
            // WidgetKit treats those policy refreshes as budgeted
            // and may defer them for minutes, so the widget sat
            // on the lyric-less snapshot / stale line until tapped
            // （真机反复复现）. Spending one reload at the moment
            // the timeline first becomes complete (playing, not
            // buffering, lines scheduled) installs the walking
            // lyric timeline deterministically; every later
            // publish stays write-only.
            timelineReadyKey = trackKey
            requestReload()
        }
        // Everything else is write-only by design (see above).
        scheduleContinuation(upcoming: upcoming, totalLines: lines.count,
                             scheduledThrough: min(lines.count, (active ?? -1) + 1 + upcoming.count),
                             isPlaying: player.isPlaying && !player.isBuffering)
        if trackChanged {
            fetchArtwork(for: track, snapshot: snapshot)
        }
    }

    // MARK: - Widget tap-to-seek

    private static var seekBridgeReady = false
    private static var applyingWidgetSeek = false

    /// Registers the app-process handler for the medium widget's
    /// progress-bar taps and the Darwin observer for the
    /// cold-launch command-file fallback, then consumes any
    /// command left before the player was up. Called from every
    /// publish; the registration itself runs once.
    private static func ensureSeekBridge() {
        if #available(iOS 17.0, *) {
            if !seekBridgeReady {
                seekBridgeReady = true
                WidgetSeekBridge.register { fraction, trackID in
                    applyWidgetSeek(fraction: fraction, trackID: trackID)
                }
                WidgetSeekBridge.registerPlayback { action in
                    applyWidgetPlayback(action: action)
                }
                CFNotificationCenterAddObserver(
                    CFNotificationCenterGetDarwinNotifyCenter(), nil,
                    { _, _, _, _, _ in
                        Task { @MainActor in
                            WidgetPublisher.consumePendingSeekCommand()
                            WidgetPublisher.consumePendingPlaybackCommand()
                        }
                    },
                    WidgetSharedStore.seekCommandNotification as CFString,
                    nil, .deliverImmediately)
                // A command left by a cold-launch tap before the
                // player was up. Later commands arrive through
                // the handler or the Darwin observer, so this
                // consume runs once, not on every publish.
                consumePendingSeekCommand()
                consumePendingPlaybackCommand()
            }
        }
    }

    private static func consumePendingSeekCommand() {
        guard !applyingWidgetSeek,
              let command = WidgetSharedStore.consumeSeekCommand()
        else { return }
        applyWidgetSeek(fraction: command.fraction, trackID: command.trackID)
    }

    private static func applyWidgetSeek(fraction: Double, trackID: Int?) {
        let player = PlayerService.shared
        guard let track = player.currentTrack,
              trackID == nil || track.id == trackID else { return }
        let duration = player.duration > 0 ? player.duration : track.duration
        guard duration > 0 else { return }
        applyingWidgetSeek = true
        defer { applyingWidgetSeek = false }
        // seek() republishes the widget timeline from the target
        // (forceCritical + seekPending), so lyric and progress
        // follow the tap without extra reloads here.
        player.seek(to: min(max(fraction, 0), 1) * duration)
    }

    private static func consumePendingPlaybackCommand() {
        guard let command = WidgetSharedStore.consumePlaybackCommand()
        else { return }
        applyWidgetPlayback(action: command.action)
    }

    /// Medium widget invisible zones: left previous, center
    /// play/pause, right next. Publishing follows from the
    /// player's own track/play-state changes.
    private static func applyWidgetPlayback(action: String) {
        let player = PlayerService.shared
        guard player.currentTrack != nil else { return }
        switch action {
        case "previous": player.previous()
        case "next": player.next()
        case "toggle": player.togglePlayPause()
        default: break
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
            publish(player: PlayerService.shared, continuationReload: true)
        }
    }

    private static func nextTrack(player: PlayerService, current: Track) -> Track? {
        if player.repeatMode == .one, !player.isFMMode { return current }
        if let next = player.upcomingTracks.first { return next }
        if player.isFMMode { return player.fmUpcoming.first }
        if player.repeatMode == .all { return player.activeQueue.first }
        return nil
    }

    /// Rapid-skip burst: one trailing reload for the final song.
    /// Each new change resets the timer, so a burst of skips costs
    /// the first immediate reload plus this one, not one per song.
    private static func scheduleBurstReload() {
        pendingTrackReloadTask?.cancel()
        pendingTrackReloadTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            pendingTrackReloadTask = nil
            lastTrackReloadAt = Date()
            requestReload()
        }
    }

    /// Trailing reload for a scrub burst: debounced, so the
    /// final scrub position is the one that reloads.
    private static func scheduleForceReload() {
        pendingForceReloadTask?.cancel()
        pendingForceReloadTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            pendingForceReloadTask = nil
            lastForceReloadAt = Date()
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
        artworkReadyKey = nil
        artworkPendingTrackID = track.id
        artworkTask = Task {
            // Own cover first, else the same strict cross-platform
            // completion the player page/list use. The widget used
            // to try only the track's own fields, so songs with no
            // own cover (e.g. some Qishui tracks) sat on the
            // music-note placeholder forever even though the app
            // had already completed their cover elsewhere.
            var jpeg: Data?
            for attempt in 0..<2 {
                if attempt > 0 {
                    try? await Task.sleep(for: .seconds(3))
                }
                guard !Task.isCancelled,
                      lastTrackKey == track.playbackIdentityKey else { return }
                guard let url = await CoverFallbackResolver
                    .resolvedCoverURLString(for: track)?.resizedImageURL(384)
                else { continue }
                guard let (data, _) = try? await URLSession.shared.data(from: url),
                      // Bounded decode: some platform covers ignore
                      // the requested size and arrive at original
                      // size; UIImage(data:) would decode all of it
                      // just to re-encode a widget thumbnail.
                      let image = Self.thumbnail(data, maxSide: 384)
                else { continue }
                jpeg = image.jpegData(compressionQuality: 0.85)
                if jpeg != nil { break }
            }
            guard !Task.isCancelled,
                  lastTrackKey == track.playbackIdentityKey else { return }
            if artworkPendingTrackID == track.id { artworkPendingTrackID = nil }
            guard let jpeg else {
                // No cover anywhere / download failed twice: clear
                // contentPending so the provider stops re-reading;
                // the placeholder is then honest, not stale.
                publish(player: PlayerService.shared)
                return
            }
            // Store the artwork file only — writing the captured
            // snapshot back would rewind lyric/progress to seconds
            // ago if the widget reloaded in between. The fresh
            // publish below flips hasArtwork on the current snapshot.
            guard WidgetSharedStore.writeArtwork(jpeg) else { return }
            artworkReadyKey = track.playbackIdentityKey
            lastPublishedSignature = nil
            publish(player: PlayerService.shared)
        }
    }
}
#endif
