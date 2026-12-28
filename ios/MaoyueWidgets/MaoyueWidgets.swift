// SPDX-License-Identifier: AGPL-3.0-or-later
// Meowlody小组件：主屏（封面 + 歌名 + 当前歌词）与锁屏小组件（歌词 / 封面）。
// 小组件不放 MV（形态不变），只跟切歌与歌词：切歌即时发布、歌词预排进
// 时间线逐行推进，不烧刷新额度。
// 数据来自 App Group 共享快照；未签名 IPA 重签后 App Group 可能被
// 替换或剥离（见 WidgetSharedStore），此时显示占位而不是旧数据。

import SwiftUI
import UIKit
import WidgetKit

struct MaoyueWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetNowPlayingSnapshot
    /// Cover artwork for this entry's song.
    let artworkData: Data?
    var posterStyle: Bool = false
}

struct MaoyueWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> MaoyueWidgetEntry {
        MaoyueWidgetEntry(date: Date(), snapshot: .placeholder, artworkData: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping (MaoyueWidgetEntry) -> Void) {
        completion(currentEntry(at: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<MaoyueWidgetEntry>) -> Void) {
        let now = Date()
        let base = currentEntry(at: now)
        var entries = [base]
        // Advance through pre-scheduled lyric lines without app writes.
        if base.snapshot.isPlaying, !base.snapshot.isStale(at: now) {
            for upcoming in base.snapshot.upcomingLyrics where upcoming.date > now {
                var snapshot = base.snapshot
                snapshot.lyricLine = upcoming.text
                snapshot.nextLyricLine = upcoming.nextText
                snapshot.nextLyricDate = base.snapshot.upcomingLyrics
                    .first { $0.date > upcoming.date }?.date
                snapshot.progress += upcoming.date.timeIntervalSince(base.snapshot.updatedAt)
                snapshot.updatedAt = upcoming.date
                // Slim each future entry: the full upcoming list
                // (and its dates) is only needed to build the
                // timeline, not to render an entry. Carrying it
                // in all ~60 entries bloated the archived
                // timeline the system stores per widget.
                snapshot.upcomingLyrics = []
                entries.append(MaoyueWidgetEntry(
                    date: upcoming.date, snapshot: snapshot,
                    artworkData: base.artworkData,
                    posterStyle: base.posterStyle))
            }
        }
        // Pre-scheduled next track: natural advance flips with
        // zero budgeted reloads, and `.atEnd` re-reads the fresh
        // snapshot at the seam even if the app's track-change
        // reload was dropped by the system budget.
        if base.snapshot.isPlaying, !base.snapshot.isStale(at: now),
           let end = base.snapshot.trackEndDate, end > now,
           let nextTitle = base.snapshot.nextTitle {
            entries.removeAll { $0.date >= end }
            var next = base.snapshot
            next.trackID = base.snapshot.nextTrackID
            next.title = nextTitle
            next.artist = base.snapshot.nextArtist
            next.album = base.snapshot.nextAlbum
            next.lyricLine = nil
            next.nextLyricLine = nil
            next.nextLyricDate = nil
            next.progress = 0
            next.duration = base.snapshot.nextDuration ?? 0
            next.updatedAt = end
            next.hasArtwork = false
            next.upcomingLyrics = []
            next.nextTrackID = nil; next.nextTitle = nil
            next.nextArtist = nil; next.nextAlbum = nil
            next.nextDuration = nil; next.trackEndDate = nil
            entries.append(MaoyueWidgetEntry(
                date: end, snapshot: next, artworkData: nil,
                posterStyle: base.posterStyle))
        }
        let hasFuture = entries.contains { $0.date > now }
        // Content-pending self-heal: the track-change snapshot is
        // written before lyrics/artwork land, and the app now
        // spends only ONE budgeted reload per song (the change
        // itself) instead of reloading again for lyrics/artwork.
        // While the snapshot says content is still pending, ask
        // the system to re-read it shortly; each re-read that
        // still sees pending schedules the next, bounded by
        // snapshot age so a song whose lyrics never load does not
        // re-read forever. This also picks up the corrected
        // play state written moments after the track-change
        // snapshot (isPlaying/duration are still the old song's
        // at that instant).
        let snapshotAge = now.timeIntervalSince(base.snapshot.updatedAt)
        if base.snapshot.hasTrack, base.snapshot.contentPending == true,
           snapshotAge < 60 {
            // Re-read sooner right after a track change (lyrics
            // and cover usually land within seconds), then back
            // off; these are provider re-reads of the snapshot,
            // not app-requested budgeted reloads.
            let delay: TimeInterval = snapshotAge < 20 ? 5 : 10
            completion(Timeline(entries: entries,
                                policy: .after(now.addingTimeInterval(delay))))
        } else if base.snapshot.isPlaying, hasFuture {
            completion(Timeline(entries: entries, policy: .atEnd))
        } else if base.snapshot.isPlaying,
                  let end = base.snapshot.trackEndDate, end > now {
            completion(Timeline(entries: entries, policy: .after(end)))
        } else {
            completion(Timeline(entries: entries,
                                policy: .after(now.addingTimeInterval(15 * 60))))
        }
    }

    private func currentEntry(at date: Date) -> MaoyueWidgetEntry {
        guard let read = WidgetSharedStore.read() else {
            return MaoyueWidgetEntry(date: date, snapshot: .placeholder, artworkData: nil)
        }
        var snapshot = read.snapshot
        // A reload that arrives after the track ended (budget
        // dropped the app's reload) still lands on the next song
        // the snapshot pre-scheduled, not the finished one.
        if snapshot.isPlaying, let end = snapshot.trackEndDate,
           date >= end, date < end.addingTimeInterval(120),
           let nextTitle = snapshot.nextTitle {
            snapshot.trackID = snapshot.nextTrackID
            snapshot.title = nextTitle
            snapshot.artist = snapshot.nextArtist
            snapshot.album = snapshot.nextAlbum
            snapshot.lyricLine = nil
            snapshot.nextLyricLine = nil
            snapshot.nextLyricDate = nil
            snapshot.progress = date.timeIntervalSince(end)
            snapshot.duration = snapshot.nextDuration ?? 0
            snapshot.updatedAt = date
            snapshot.hasArtwork = false
            snapshot.upcomingLyrics = []
            snapshot.nextTrackID = nil; snapshot.nextTitle = nil
            snapshot.nextArtist = nil; snapshot.nextAlbum = nil
            snapshot.nextDuration = nil; snapshot.trackEndDate = nil
            return MaoyueWidgetEntry(date: date, snapshot: snapshot,
                                     artworkData: nil,
                                     posterStyle: WidgetSharedStore.posterStyle)
        }
        if snapshot.isStale(at: date) {
            snapshot.isPlaying = false
        }
        // If a reload arrived late, jump straight to the line that
        // should be showing now instead of the snapshot's old line.
        if snapshot.isPlaying,
           let due = snapshot.upcomingLyrics.last(where: { $0.date <= date }) {
            snapshot.lyricLine = due.text
            snapshot.nextLyricLine = due.nextText
            snapshot.nextLyricDate = snapshot.upcomingLyrics
                .first { $0.date > due.date }?.date
            // Advance progress to now, not just to the due
            // line's date, so the progress ring and the lyric
            // line describe the same instant.
            snapshot.progress += date.timeIntervalSince(snapshot.updatedAt)
            snapshot.updatedAt = date
            snapshot.upcomingLyrics.removeAll { $0.date <= date }
        }
        return MaoyueWidgetEntry(
            date: date, snapshot: snapshot,
            artworkData: read.artworkData,
            posterStyle: WidgetSharedStore.posterStyle)
    }
}

struct MaoyueWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: MaoyueWidgetEntry

    private var snapshot: WidgetNowPlayingSnapshot { entry.snapshot }
    private var artwork: UIImage? {
        entry.artworkData.flatMap(UIImage.init(data:))
    }

    /// Big-poster style is small-widget only. The medium （大号）
    /// widget never switches to the poster on tap — its cover tap
    /// opens the app like the rest of the widget, and its progress
    /// bar is for seeking. A poster flag left on by the small
    /// widget is simply ignored here.
    private var isPoster: Bool {
        entry.posterStyle
            && family == .systemSmall
            && artwork != nil
    }

    var body: some View {
        Group {
            switch family {
            case .accessoryRectangular:
                lockScreenLyrics
            case .accessoryCircular:
                lockScreenCover
            case .accessoryInline:
                Text(inlineText)
            case .systemMedium:
                homeMedium
            default:
                if isPoster { poster } else { homeSmall }
            }
        }
        .modifier(WidgetBackground(family: family, artwork: artwork))
        .overlay { coverTapZone }
        .overlay { mediumControlZones }
    }

    /// Big-poster style: artwork fills the whole widget edge to
    /// edge (aspect-fill, center-cropped, never stretched), title
    /// and lyric overlaid on a bottom scrim. Full-bleed relies on
    /// `contentMarginsDisabled` in the configuration; without it
    /// iOS 17+ insets the content and the blurred background shows
    /// as a border around the cover.
    private var poster: some View {
        ZStack(alignment: .bottomLeading) {
            if let artwork {
                Image(uiImage: artwork)
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            }
            LinearGradient(
                colors: [.clear, .black.opacity(0.72)],
                startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 3) {
                Text(snapshot.hasTrack ? (snapshot.title ?? "") : "Meowlody")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(snapshot.hasTrack
                     ? (snapshot.lyricLine ?? snapshot.artist ?? "")
                     : "播放歌曲后这里同步歌词")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(2)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    /// Tapping the SMALL widget's cover area toggles normal/poster
    /// style in the background (iOS 17+ interactive widgets); taps
    /// elsewhere keep opening the app. Normal style: the cover
    /// thumbnail's corner. Poster style: the artwork area above
    /// the text scrim. The medium （大号） widget has no poster tap
    /// zone at all — tapping it opens the app, and only its
    /// progress-bar taps seek. Lock-screen accessory families
    /// stay tap-to-open only.
    @ViewBuilder
    private var coverTapZone: some View {
        if family == .systemSmall,
           #available(iOSApplicationExtension 17.0, *) {
            GeometryReader { geo in
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        Button(intent: MaoyueToggleWidgetStyleIntent()) {
                            Color.clear.contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .frame(
                            width: isPoster ? geo.size.width : 96,
                            height: isPoster ? geo.size.height * 0.68 : 96)
                        Spacer(minLength: 0)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    /// Medium （大号） invisible control zones, no icons: left
    /// side previous track, center play/pause, right side next
    /// track. They cover only the cover/lyrics area above the
    /// seek bar, so progress-bar taps still seek and are never
    /// swallowed by a zone. iOS 16 has no interactive widgets;
    /// there a tap opens the app as before.
    @ViewBuilder
    private var mediumControlZones: some View {
        if family == .systemMedium,
           #available(iOSApplicationExtension 17.0, *) {
            GeometryReader { geo in
                let zoneHeight = snapshot.duration > 0
                    ? max(geo.size.height - 64, 0)
                    : geo.size.height
                HStack(spacing: 0) {
                    zoneButton(action: "previous")
                        .frame(width: geo.size.width * 0.375)
                    zoneButton(action: "toggle")
                        .frame(width: geo.size.width * 0.25)
                    zoneButton(action: "next")
                        .frame(width: geo.size.width * 0.375)
                }
                .frame(height: zoneHeight)
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
    }

    @available(iOSApplicationExtension 17.0, *)
    private func zoneButton(action: String) -> some View {
        Button(intent: MaoyueWidgetPlaybackIntent(action: action)) {
            Color.clear.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func nextLyricText(_ next: String) -> String {
        guard let date = snapshot.nextLyricDate else { return next }
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm:ss"
        return "\(formatter.string(from: date)) \(next)"
    }

    private var inlineText: String {
        guard snapshot.hasTrack else { return "Meowlody" }
        return snapshot.lyricLine ?? "\(snapshot.title ?? "") · \(snapshot.artist ?? "")"
    }

    private var lockScreenLyrics: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: snapshot.isPlaying ? "music.note" : "pause.fill")
                    .font(.caption2)
                Text(snapshot.hasTrack ? (snapshot.title ?? "") : "Meowlody")
                    .font(.caption.bold())
                    .lineLimit(1)
            }
            Text(snapshot.hasTrack
                 ? (snapshot.lyricLine ?? snapshot.artist ?? "")
                 : "播放歌曲后这里显示歌词")
                .font(.caption)
                .lineLimit(2)
            if let next = snapshot.nextLyricLine, snapshot.hasTrack {
                Text(nextLyricText(next))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Content margins are disabled for the full-bleed poster;
        // keep the lock-screen text off the edges ourselves.
        .padding(.horizontal, 6)
    }

    private var lockScreenCover: some View {
        ZStack {
            if let artwork {
                Image(uiImage: artwork)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "music.note")
                    .font(.title3)
            }
            if snapshot.duration > 0 {
                Circle()
                    .trim(from: 0, to: min(max(progressFraction, 0), 1))
                    .stroke(.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(1)
            }
        }
        .clipShape(Circle())
    }

    private var progressFraction: Double {
        guard snapshot.duration > 0 else { return 0 }
        let elapsed = snapshot.isPlaying
            ? snapshot.progress + entry.date.timeIntervalSince(snapshot.updatedAt)
            : snapshot.progress
        return elapsed / snapshot.duration
    }

    private var homeSmall: some View {
        VStack(alignment: .leading, spacing: 6) {
            coverImage(size: 52)
            Spacer(minLength: 0)
            Text(snapshot.hasTrack ? (snapshot.title ?? "") : "Meowlody")
                .font(.headline)
                .foregroundStyle(.white)
                .lineLimit(1)
            Text(snapshot.hasTrack
                 ? (snapshot.lyricLine ?? snapshot.artist ?? "")
                 : "点按打开，播放后显示歌词")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        // Same inset the system content margins used to provide,
        // now that they are disabled for the full-bleed poster.
        .padding(16)
    }

    /// Medium （大号） widget: cover + title/artist/lyrics on top,
    /// a full-width tap-to-seek progress bar along the bottom.
    /// The bar used to be a display-only `ProgressView` squeezed
    /// into the text column, so tapping it did nothing (or opened
    /// the app). It now looks like one continuous bar; invisible
    /// tap zones underneath map the tap position to a seek.
    private var homeMedium: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                coverImage(size: 92)
                VStack(alignment: .leading, spacing: 4) {
                    Text(snapshot.hasTrack ? (snapshot.title ?? "") : "Meowlody")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(snapshot.artist ?? "")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                    Text(snapshot.hasTrack
                         ? (snapshot.lyricLine ?? snapshot.nextLyricLine
                            ?? snapshot.artist ?? "")
                         : "播放歌曲后这里同步歌词")
                        .font(.callout)
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    // Next line stays in its original spot under
                    // the current lyric, small text, no time
                    // prefix, left edge aligned with the line
                    // above it.
                    if snapshot.hasTrack, snapshot.lyricLine != nil,
                       let next = snapshot.nextLyricLine {
                        Text(next)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.65))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Spacer(minLength: 0)
            }
            if snapshot.hasTrack {
                seekBar
            }
        }
        // Same inset the system content margins used to provide,
        // now that they are disabled for the full-bleed poster.
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// One continuous, unbroken bar (track + filled portion +
    /// playhead knob) — no visible segments or gaps. WidgetKit
    /// buttons cannot report the exact tap coordinate, so 100
    /// invisible, gapless tap zones sit on top of the bar and
    /// each seeks to its own center (1% steps, ~3 seconds on a
    /// five-minute song): tap where you want to jump to and it
    /// lands there. iOS 16 has no interactive widgets, so it
    /// keeps the display-only bar and a tap opens the app.
    @ViewBuilder
    private var seekBar: some View {
        VStack(spacing: 2) {
            if #available(iOSApplicationExtension 17.0, *) {
                GeometryReader { geo in
                    let fraction = min(max(progressFraction, 0), 1)
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.32))
                            .frame(height: 5)
                        Capsule()
                            .fill(Color.white)
                            .frame(width: max(5, geo.size.width * fraction),
                                   height: 5)
                        Circle()
                            .fill(Color.white)
                            .frame(width: 11, height: 11)
                            .offset(x: min(max(geo.size.width * fraction - 5.5, 0),
                                           max(geo.size.width - 11, 0)))
                        HStack(spacing: 0) {
                            ForEach(0..<100, id: \.self) { index in
                                let center = (Double(index) + 0.5) / 100
                                Button(intent: MaoyueWidgetSeekIntent(
                                    fraction: center,
                                    trackID: snapshot.trackID)) {
                                    Color.clear
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 26)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(height: 26)
                }
                .frame(height: 26)
            } else {
                ProgressView(value: min(max(progressFraction, 0), 1))
                    .tint(.white)
                    .frame(height: 26)
            }
        }
    }

    @ViewBuilder
    private func coverImage(size: CGFloat) -> some View {
        if let artwork {
            Image(uiImage: artwork)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 10))
        } else {
            RoundedRectangle(cornerRadius: 10)
                .fill(.white.opacity(0.22))
                .frame(width: size, height: size)
                .overlay {
                    Image(systemName: "music.note")
                        .font(.title2)
                        .foregroundStyle(.white)
                }
        }
    }
}

struct MaoyueNowPlayingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetSharedStore.widgetKind,
                            provider: MaoyueWidgetProvider()) { entry in
            MaoyueWidgetView(entry: entry)
        }
        .configurationDisplayName("Meowlody正在播放")
        .description("封面、歌名与当前歌词，主屏和锁屏都能放。")
        .supportedFamilies([
            .systemSmall, .systemMedium,
            .accessoryRectangular, .accessoryCircular, .accessoryInline,
        ])
        // iOS 17+ insets widget content by default margins, which
        // shrinks the big-poster cover and leaves the background
        // showing as a border. Disable the margins so the poster
        // fills the whole widget; the other styles pad themselves.
        // `contentMarginsDisabled` is available since iOS 15 and
        // is a no-op before iOS 17, so it compiles and runs as-is
        // on the iOS 16 deployment target with no availability
        // branch (WidgetConfiguration has no result builder for
        // conditional branches).
        .contentMarginsDisabled()
    }
}

@main
struct MaoyueWidgetsBundle: WidgetBundle {
    var body: some Widget {
        MaoyueNowPlayingWidget()
    }
}


/// `containerBackground` is iOS 17+; on iOS 16 fall back to a plain
/// background so the extension still loads there.
private struct WidgetBackground: ViewModifier {
    let family: WidgetFamily
    let artwork: UIImage?

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOSApplicationExtension 17.0, *) {
            content.containerBackground(for: .widget) { background }
        } else {
            content.background { background }
        }
    }

    @ViewBuilder
    private var background: some View {
        if family == .systemSmall || family == .systemMedium {
            ZStack {
                Color(red: 0.102, green: 0.431, blue: 0.878)
                if let artwork {
                    Image(uiImage: artwork)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .blur(radius: 24)
                        .overlay(Color.black.opacity(0.35))
                }
            }
        } else {
            Color.clear
        }
    }
}
