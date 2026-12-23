// SPDX-License-Identifier: AGPL-3.0-or-later
// App-side widget publishing: writes the now-playing snapshot (with the
// next lyric lines pre-scheduled) into the App Group container and asks
// WidgetKit to reload. When re-signing stripped the App Group, writes
// fail silently and the widget shows its placeholder — see
// WidgetSharedStore for the signing reality.

#if os(iOS)
import Foundation
import UIKit
import WidgetKit

@MainActor
enum WidgetPublisher {
    private static var lastTrackID: Int?
    private static var artworkTask: Task<Void, Never>?

    /// Whether app and widget can exchange data under the current
    /// signing. Surfaced in Settings so a placeholder widget is
    /// explainable instead of mysterious.
    static var isAvailable: Bool { WidgetSharedStore.isSharedContainerAvailable }

    static func publish(player: PlayerService) {
        guard let track = player.currentTrack else {
            LiveActivityPublisher.stop()
            if WidgetSharedStore.write(.placeholder, clearArtwork: true) {
                WidgetCenter.shared.reloadTimelines(ofKind: WidgetSharedStore.widgetKind)
            }
            lastTrackID = nil
            return
        }
        let now = Date()
        let position = player.livePlaybackTime
        let lines = player.lyrics?.lines ?? []
        let active = lines.lastIndex { $0.time <= position }
        let currentLine = active.flatMap { lines.indices.contains($0) ? lines[$0].text : nil }
        let nextLine = active.flatMap { lines.indices.contains($0 + 1) ? lines[$0 + 1].text : nil }
        // Pre-schedule upcoming lines so the widget timeline advances
        // lyrics on its own between app writes.
        var upcoming: [WidgetUpcomingLyric] = []
        if player.isPlaying {
            let start = (active ?? -1) + 1
            for index in start..<min(lines.count, start + 24) {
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
        let snapshot = WidgetNowPlayingSnapshot(
            trackID: track.id, title: track.name, artist: track.artistNames,
            album: track.album.name, lyricLine: currentLine, nextLyricLine: nextLine,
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

    private static func fetchArtwork(for track: Track, snapshot: WidgetNowPlayingSnapshot) {
        artworkTask?.cancel()
        guard let url = track.album.picUrl?.resizedImageURL(512) else { return }
        artworkTask = Task {
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  !Task.isCancelled, lastTrackID == track.id,
                  let image = UIImage(data: data),
                  let jpeg = image.jpegData(compressionQuality: 0.85)
            else { return }
            var updated = snapshot
            updated.hasArtwork = true
            updated.updatedAt = Date()
            if WidgetSharedStore.write(updated, artworkData: jpeg) {
                WidgetCenter.shared.reloadTimelines(ofKind: WidgetSharedStore.widgetKind)
            }
        }
    }
}
#endif
