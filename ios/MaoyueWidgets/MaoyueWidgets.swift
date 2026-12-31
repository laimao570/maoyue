// SPDX-License-Identifier: AGPL-3.0-or-later
// Meowlody小组件：主屏（封面 + 歌名 + 当前歌词）与锁屏小组件（歌词 / 封面）。
// 小组件不放 MV、不播官方动态海报视频（WidgetKit 不能播视频，也不做
// 定时换帧假动态）。小号与大号（中号）同为 1.1.6 效果（2026-12-31
// 洋洋哥哥下令大号也恢复该版）：普通样式点封面切大海报（封面铺满、
// 歌名歌词浮层），再点切回，封面以外点按进软件，样式记住；大号后加的
// 点按进度跳转（1.3.8）与全幅海报+电平律动（1.4.7）已撤。
// 跟不上溯源与对策：切歌/暂停/恢复/歌词到达即时 reload（每首歌词一次），
// 进度与歌词靠预排 timeline（2 秒一档）推进不烧额度，封面按歌存文件
// （下一首预取、渲染时读文件）不再塞进每个 timeline 条目。
// 数据来自 App Group 共享快照；未签名 IPA 重签后 App Group 可能被
// 替换或剥离（见 WidgetSharedStore），此时显示占位而不是旧数据。

import SwiftUI
import UIKit
import WidgetKit

struct MaoyueWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetNowPlayingSnapshot
    /// No artwork bytes in the entry: the cover is a per-song
    /// file in the App Group, loaded by track key at render
    /// time. Embedding the JPEG in every lyric/progress entry
    /// bloated the archived timeline (part of the lag), and a
    /// cover landing after the timeline was built could not
    /// show until a budgeted reload; the file read fixes both.
    var posterStyle: Bool = false
}

struct MaoyueWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> MaoyueWidgetEntry {
        MaoyueWidgetEntry(date: Date(), snapshot: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping (MaoyueWidgetEntry) -> Void) {
        completion(currentEntry(at: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<MaoyueWidgetEntry>) -> Void) {
        let now = Date()
        let base = currentEntry(at: now)
        var entries = [base]
        // Pre-scheduled entries walk lyrics AND progress with
        // zero budgeted reloads. Progress used to advance only
        // when a lyric line flipped (5-30 s gaps in intros /
        // instrumental breaks), so the bar sat frozen then
        // jumped — "进度跟不上". Now a slim entry flips every
        // 2 s while playing; each flip also re-reads the cover
        // file and the real audio-level file, which is what
        // drives the cover arrival and the律动 bars. Horizon is
        // capped at 150 seconds (~75 entries: the 6-minute /
        // ~180-entry timeline, each entry archiving the poster
        // image, was heavy enough for the system to drop or
        // truncate it — widget frozen, cover never arriving,
        // 2026-12-31 真机）; `.atEnd` then
        // re-reads the fresh snapshot and extends. Entries stay
        // slim: no upcoming list, no next-track fields, no
        // artwork bytes.
        if base.snapshot.isPlaying, !base.snapshot.isStale(at: now) {
            var horizon = now.addingTimeInterval(150)
            if let end = base.snapshot.trackEndDate {
                horizon = min(horizon, end)
            } else if base.snapshot.duration > 0 {
                // No next track pre-scheduled: stop at the
                // song's own end instead of ticking past it.
                horizon = min(horizon, base.snapshot.updatedAt
                    .addingTimeInterval(max(
                        base.snapshot.duration - base.snapshot.progress, 0)))
            }
            var dates = Set<Date>()
            for upcoming in base.snapshot.upcomingLyrics
            where upcoming.date > now && upcoming.date < horizon {
                dates.insert(upcoming.date)
            }
            var tick = now.addingTimeInterval(2)
            while tick < horizon {
                dates.insert(tick)
                tick = tick.addingTimeInterval(2)
            }
            for date in dates.sorted() {
                var snapshot = base.snapshot
                if let due = base.snapshot.upcomingLyrics
                    .last(where: { $0.date <= date }) {
                    snapshot.lyricLine = due.text
                    snapshot.nextLyricLine = due.nextText
                    snapshot.nextLyricDate = base.snapshot.upcomingLyrics
                        .first { $0.date > due.date }?.date
                }
                snapshot.progress += date.timeIntervalSince(base.snapshot.updatedAt)
                snapshot.updatedAt = date
                snapshot.upcomingLyrics = []
                snapshot.nextTrackID = nil; snapshot.nextTitle = nil
                snapshot.nextArtist = nil; snapshot.nextAlbum = nil
                snapshot.nextDuration = nil; snapshot.nextTrackKey = nil
                snapshot.trackEndDate = nil
                entries.append(MaoyueWidgetEntry(
                    date: date, snapshot: snapshot,
                    posterStyle: base.posterStyle))
            }
        }
        // Pre-scheduled next track: natural advance flips with
        // zero budgeted reloads, and `.atEnd` re-reads the fresh
        // snapshot at the seam even if the app's track-change
        // reload was dropped by the system budget. The next
        // cover was pre-fetched into its per-song file while
        // this song played, so the flipped entry loads it by
        // `nextTrackKey` with no placeholder gap.
        if base.snapshot.isPlaying, !base.snapshot.isStale(at: now),
           let end = base.snapshot.trackEndDate, end > now,
           let nextTitle = base.snapshot.nextTitle {
            entries.removeAll { $0.date >= end }
            var next = base.snapshot
            next.trackID = base.snapshot.nextTrackID
            next.trackKey = base.snapshot.nextTrackKey
            next.title = nextTitle
            next.artist = base.snapshot.nextArtist
            next.album = base.snapshot.nextAlbum
            next.lyricLine = nil
            next.nextLyricLine = nil
            next.nextLyricDate = nil
            next.progress = 0
            next.duration = base.snapshot.nextDuration ?? 0
            next.updatedAt = end
            next.hasArtwork = base.snapshot.nextTrackKey != nil
            next.upcomingLyrics = []
            next.nextTrackID = nil; next.nextTitle = nil
            next.nextArtist = nil; next.nextAlbum = nil
            next.nextDuration = nil; next.nextTrackKey = nil
            next.trackEndDate = nil
            entries.append(MaoyueWidgetEntry(
                date: end, snapshot: next,
                posterStyle: base.posterStyle))
        }
        let hasFuture = entries.contains { $0.date > now }
        // No short `.after` re-read policy for pending content:
        // those policy refreshes are budgeted too, and spending
        // them every 5-10 s after each track change starved the
        // budget until the system deferred the track-change
        // reload itself (widget stuck on the previous song).
        // Content now arrives without re-reads: lyrics get one
        // active reload per song from the app, artwork/level
        // are files read at each entry flip, pause/resume and
        // track change reload immediately from the app.
        if base.snapshot.isPlaying, hasFuture {
            completion(Timeline(entries: entries, policy: .atEnd))
        } else if base.snapshot.isPlaying,
                  let end = base.snapshot.trackEndDate, end > now {
            completion(Timeline(entries: entries, policy: .after(end)))
        } else if base.snapshot.isPlaying || base.snapshot.contentPending == true {
            // Playing but no future entries (stale snapshot,
            // end already passed, or content still landing):
            // re-read soon instead of sitting on this song for
            // 15 minutes — "小组件完全不跟着歌动" (2026-12-31).
            // The app's track-change reload normally lands
            // first; this is only the safety net, and the
            // system still throttles it under budget pressure.
            completion(Timeline(entries: entries,
                                policy: .after(now.addingTimeInterval(30))))
        } else {
            completion(Timeline(entries: entries,
                                policy: .after(now.addingTimeInterval(15 * 60))))
        }
    }

    private func currentEntry(at date: Date) -> MaoyueWidgetEntry {
        guard var snapshot = WidgetSharedStore.read() else {
            return MaoyueWidgetEntry(date: date, snapshot: .placeholder)
        }
        // A reload that arrives after the track ended (budget
        // dropped the app's reload) still lands on the next song
        // the snapshot pre-scheduled, not the finished one.
        if snapshot.isPlaying, let end = snapshot.trackEndDate,
           date >= end, date < end.addingTimeInterval(120),
           let nextTitle = snapshot.nextTitle {
            snapshot.trackID = snapshot.nextTrackID
            snapshot.trackKey = snapshot.nextTrackKey
            snapshot.title = nextTitle
            snapshot.artist = snapshot.nextArtist
            snapshot.album = snapshot.nextAlbum
            snapshot.lyricLine = nil
            snapshot.nextLyricLine = nil
            snapshot.nextLyricDate = nil
            snapshot.progress = date.timeIntervalSince(end)
            snapshot.duration = snapshot.nextDuration ?? 0
            snapshot.updatedAt = date
            snapshot.hasArtwork = snapshot.trackKey != nil
            snapshot.upcomingLyrics = []
            snapshot.nextTrackID = nil; snapshot.nextTitle = nil
            snapshot.nextArtist = nil; snapshot.nextAlbum = nil
            snapshot.nextDuration = nil; snapshot.nextTrackKey = nil
            snapshot.trackEndDate = nil
            return MaoyueWidgetEntry(date: date, snapshot: snapshot,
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
            // line's date, so the progress bar and the lyric
            // line describe the same instant.
            snapshot.progress += date.timeIntervalSince(snapshot.updatedAt)
            snapshot.updatedAt = date
            snapshot.upcomingLyrics.removeAll { $0.date <= date }
        }
        return MaoyueWidgetEntry(
            date: date, snapshot: snapshot,
            posterStyle: WidgetSharedStore.posterStyle)
    }
}

struct MaoyueWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let entry: MaoyueWidgetEntry
    /// Decoded once per render (the computed property this
    /// replaces decoded the JPEG again for every surface that
    /// touched it — background + cover + poster).
    private let artwork: UIImage?
    init(entry: MaoyueWidgetEntry) {
        self.entry = entry
        self.artwork = WidgetSharedStore
            .artworkData(forTrackKey: entry.snapshot.trackKey)
            .flatMap(UIImage.init(data:))
    }

    private var snapshot: WidgetNowPlayingSnapshot { entry.snapshot }

    /// Cover crossfade on track change. WidgetKit animates
    /// between timeline entries only as far as the system
    /// allows — in practice this is a short crossfade when the
    /// entry flips, and an instant swap when the system
    /// coalesces updates; it is not a guaranteed smooth
    /// animation and no fake frame sequence is used.
    private var coverAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.45)
    }

    /// Big-poster style (1.1.6 effect, restored for the medium
    /// 大号 widget too on 2026-12-31): both home-screen sizes
    /// toggle normal/poster by tapping the cover; the shared
    /// flag is remembered across sizes, as in 1.1.6.
    private var isPoster: Bool {
        entry.posterStyle
            && (family == .systemSmall || family == .systemMedium)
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
                if isPoster { poster } else { homeMedium }
            default:
                if isPoster { poster } else { homeSmall }
            }
        }
        .modifier(WidgetBackground(family: family, artwork: artwork))
        .overlay { coverTapZone }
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
                    .id(snapshot.trackKey)
                    .transition(.opacity)
                    .animation(coverAnimation, value: snapshot.trackKey)
            }
            LinearGradient(
                colors: [.clear, .black.opacity(0.72)],
                startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 2) {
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
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            // Static glass recipe (WidgetKit cannot sample a live
            // backdrop): same cold-white hairline + translucent
            // face as the player's glass controls.
            .background(Color.white.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.white.opacity(0.22), lineWidth: 0.5))
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    /// Tapping the cover area toggles normal/poster style in the
    /// background (iOS 17+ interactive widgets) on BOTH the small
    /// and medium （大号） widgets — the 1.1.6 effect, restored for
    /// the medium on 2026-12-31; taps elsewhere keep opening the
    /// app. Normal style: the cover thumbnail (small: top-left
    /// corner; medium: the left cover column). Poster style: the
    /// artwork area above the text scrim. Lock-screen accessory
    /// families stay tap-to-open only.
    @ViewBuilder
    private var coverTapZone: some View {
        if family == .systemSmall || family == .systemMedium,
           #available(iOSApplicationExtension 17.0, *) {
            GeometryReader { geo in
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        Button(intent: MaoyueToggleWidgetStyleIntent()) {
                            Color.clear.contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .frame(
                            width: isPoster ? geo.size.width
                                : (family == .systemMedium ? 144 : 96),
                            height: isPoster ? geo.size.height * 0.68
                                : (family == .systemMedium
                                   ? geo.size.height : 96))
                        Spacer(minLength: 0)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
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

    /// Medium （大号） widget, normal style — the 1.1.6 layout
    /// restored 2026-12-31: cover thumbnail on the left, title /
    /// artist / current lyric / next line on the right over the
    /// blurred-cover background. Tapping the cover switches to
    /// the big-poster style (`poster`); tapping elsewhere opens
    /// the app. No seek bar, no level bars, no playback tap
    /// zones — those were later additions (1.3.8 / 1.4.7) and
    /// are removed with this restore.
    private var homeMedium: some View {
        HStack(alignment: .center, spacing: 14) {
            coverImage(size: 112)
            VStack(alignment: .leading, spacing: 3) {
                Text(snapshot.hasTrack ? (snapshot.title ?? "") : "Meowlody")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(snapshot.hasTrack ? (snapshot.artist ?? "") : "")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
                Text(snapshot.hasTrack
                     ? (snapshot.lyricLine ?? snapshot.nextLyricLine
                        ?? snapshot.artist ?? "")
                     : "播放歌曲后这里同步歌词")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                // Next line under the current lyric, small text,
                // no time prefix, left-aligned （老规矩）.
                if snapshot.hasTrack, snapshot.lyricLine != nil,
                   let next = snapshot.nextLyricLine {
                    Text(next)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Same inset the system content margins used to provide,
        // now that they are disabled for the full-bleed poster.
        .padding(16)
    }

    @ViewBuilder
    private func coverImage(size: CGFloat) -> some View {
        if let artwork {
            Image(uiImage: artwork)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: size, height: size)
                .id(snapshot.trackKey)
                .transition(.opacity)
                .animation(coverAnimation, value: snapshot.trackKey)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(.white.opacity(0.22), lineWidth: 0.5))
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
        if family == .systemMedium || family == .systemSmall {
            // Normal style sits on the blurred cover; in poster
            // style the sharp full-bleed cover is the content
            // itself and this only shows if the file is missing.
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
