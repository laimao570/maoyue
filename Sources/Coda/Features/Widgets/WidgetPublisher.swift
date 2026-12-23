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

    /// Whether app and widget can exchange data under the current
    /// signing. Surfaced in Settings so a placeholder widget is
    /// explainable instead of mysterious.
    static var isAvailable: Bool { WidgetSharedStore.isSharedContainerAvailable }

    static func publish(player: PlayerService) {
        guard let track = player.currentTrack else {
            lastPublishedSignature = nil
            lastPublishedProgress = nil
            LiveActivityPublisher.stop()
            if WidgetSharedStore.write(.placeholder, clearArtwork: true) {
                WidgetCenter.shared.reloadTimelines(ofKind: WidgetSharedStore.widgetKind)
            }
            lastTrackID = nil
            return
        }
        let now = Date()
        let position = player.livePlaybackTime + player.lyricsTimeOffset
        let lines = player.lyrics?.lines ?? []
        let active = lines.lastIndex { $0.time <= position }
        let currentLine = active.flatMap { lines.indices.contains($0) ? lines[$0].text : nil }
        let nextLine = active.flatMap { lines.indices.contains($0 + 1) ? lines[$0 + 1].text : nil }
        // Pre-schedule upcoming lines so the widget timeline advances
        // lyrics on its own between app writes.
        var upcoming: [WidgetUpcomingLyric] = []
        if player.isPlaying {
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
        let trackChanged = lastTrackID != track.id
        lastTrackID = track.id
        // Duplicate publish (play-state didSet + scrobble start):
        // same track/state/lyric/upcoming lines and progress where
        // extrapolation expects it — skip the App Group write and
        // the WidgetKit timeline reload.
        let signature = "\(track.id)|\(player.isPlaying)|\(currentLine ?? "")|"
            + "\(upcoming.count)|\(upcoming.first?.date.timeIntervalSince1970 ?? 0)"
        if !trackChanged, signature == lastPublishedSignature,
           let last = lastPublishedProgress {
            var expected = last.progress
            if last.isPlaying {
                expected += now.timeIntervalSince(last.updatedAt)
            }
            if abs(position - expected) <= 1.5 {
                LiveActivityPublisher.publish(snapshot: WidgetNowPlayingSnapshot(
                    trackID: track.id, title: track.name, artist: track.artistNames,
                    album: track.album.name, lyricLine: currentLine, nextLyricLine: nextLine,
                    nextLyricDate: upcoming.first?.date,
                    isPlaying: player.isPlaying, progress: position,
                    duration: player.duration > 0 ? player.duration : track.duration,
                    updatedAt: now, hasArtwork: true, upcomingLyrics: upcoming))
                return
            }
        }
        lastPublishedSignature = signature
        lastPublishedProgress = (position, player.isPlaying, now)
        let snapshot = WidgetNowPlayingSnapshot(
            trackID: track.id, title: track.name, artist: track.artistNames,
            album: track.album.name, lyricLine: currentLine, nextLyricLine: nextLine,
                    nextLyricDate: upcoming.first?.date,
            isPlaying: player.isPlaying, progress: position,
            duration: player.duration > 0 ? player.duration : track.duration,
            updatedAt: now, hasArtwork: !trackChanged, upcomingLyrics: upcoming
        )
        LiveActivityPublisher.publish(snapshot: snapshot)
        guard WidgetSharedStore.write(snapshot, clearArtwork: trackChanged) else { return }
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetSharedStore.widgetKind)
        if trackChanged {
            fetchArtwork(for: track, snapshot: snapshot)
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
        guard let url = track.album.picUrl?.resizedImageURL(512) else { return }
        artworkTask = Task {
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  !Task.isCancelled, lastTrackID == track.id,
                  // Bounded decode: some platform covers ignore the
                  // requested 512px and arrive at original size;
                  // UIImage(data:) would decode all of it just to
                  // re-encode a widget thumbnail.
                  let image = Self.thumbnail(data, maxSide: 512),
                  let jpeg = image.jpegData(compressionQuality: 0.85)
            else { return }
            // Never write the stale snapshot back: its lyric/progress
            // are seconds old and would rewind the widget. Store the
            // artwork, then publish a fresh snapshot.
            var marker = snapshot
            marker.hasArtwork = true
            guard WidgetSharedStore.write(marker, artworkData: jpeg) else { return }
            lastPublishedSignature = nil
            publish(player: PlayerService.shared)
        }
    }
}
#endif
