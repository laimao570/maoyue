// SPDX-License-Identifier: AGPL-3.0-or-later
// 猫乐小组件：主屏（封面 + 歌名 + 当前歌词）与锁屏（歌词 / 封面）。
// 数据来自 App Group 共享快照；未签名 IPA 重签后 App Group 可能被
// 替换或剥离（见 WidgetSharedStore），此时显示占位而不是旧数据。

import SwiftUI
import WidgetKit

struct MaoyueWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetNowPlayingSnapshot
    let artworkData: Data?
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
                entries.append(MaoyueWidgetEntry(
                    date: upcoming.date, snapshot: snapshot,
                    artworkData: base.artworkData))
            }
        }
        let refresh = entries.last.map { $0.date.addingTimeInterval(60) }
            ?? now.addingTimeInterval(15 * 60)
        completion(Timeline(entries: entries, policy: .after(refresh)))
    }

    private func currentEntry(at date: Date) -> MaoyueWidgetEntry {
        guard let read = WidgetSharedStore.read() else {
            return MaoyueWidgetEntry(date: date, snapshot: .placeholder, artworkData: nil)
        }
        var snapshot = read.snapshot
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
            snapshot.progress += due.date.timeIntervalSince(snapshot.updatedAt)
            snapshot.updatedAt = due.date
            snapshot.upcomingLyrics.removeAll { $0.date <= date }
        }
        return MaoyueWidgetEntry(date: date, snapshot: snapshot, artworkData: read.artworkData)
    }
}

struct MaoyueWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: MaoyueWidgetEntry

    private var snapshot: WidgetNowPlayingSnapshot { entry.snapshot }
    private var artwork: UIImage? {
        entry.artworkData.flatMap(UIImage.init(data:))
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
                homeSmall
            }
        }
        .modifier(WidgetBackground(family: family, artwork: artwork))
    }

    private func nextLyricText(_ next: String) -> String {
        guard let date = snapshot.nextLyricDate else { return next }
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm:ss"
        return "\(formatter.string(from: date)) \(next)"
    }

    private var inlineText: String {
        guard snapshot.hasTrack else { return "猫乐" }
        return snapshot.lyricLine ?? "\(snapshot.title ?? "") · \(snapshot.artist ?? "")"
    }

    private var lockScreenLyrics: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: snapshot.isPlaying ? "music.note" : "pause.fill")
                    .font(.caption2)
                Text(snapshot.hasTrack ? (snapshot.title ?? "") : "猫乐")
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
            Text(snapshot.hasTrack ? (snapshot.title ?? "") : "猫乐")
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
    }

    private var homeMedium: some View {
        HStack(spacing: 14) {
            coverImage(size: 104)
            VStack(alignment: .leading, spacing: 5) {
                Text(snapshot.hasTrack ? (snapshot.title ?? "") : "猫乐")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(snapshot.artist ?? "")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                Text(snapshot.hasTrack
                     ? (snapshot.lyricLine ?? "")
                     : "播放歌曲后这里同步歌词")
                    .font(.callout)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                if let next = snapshot.nextLyricLine, snapshot.hasTrack {
                    Text(nextLyricText(next))
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.65))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if snapshot.duration > 0 {
                    ProgressView(value: min(max(progressFraction, 0), 1))
                        .tint(.white)
                }
            }
            Spacer(minLength: 0)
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
        .configurationDisplayName("猫乐正在播放")
        .description("封面、歌名与当前歌词，主屏和锁屏都能放。")
        .supportedFamilies([
            .systemSmall, .systemMedium,
            .accessoryRectangular, .accessoryCircular, .accessoryInline,
        ])
    }
}

@main
struct MaoyueWidgetsBundle: WidgetBundle {
    var body: some Widget {
        MaoyueNowPlayingWidget()
        if #available(iOSApplicationExtension 16.1, *) {
            MaoyueLiveActivityWidget()
        }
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

// MARK: - Live Activity rainbow progress ring (Dynamic Island)
//
// The island's outer edge is system-owned; this ring lives inside the
// expanded / compact / minimal regions. It is a progress ring in the
// floating-button visual language: faint track, rainbow played arc,
// marquee dots along the arc, glowing head dot at the tip. Progress
// comes from the state's position/duration/updatedAt, extrapolated to
// render time. Continuous animation is not supported in Live
// Activities (2 s cap per update), so the app relays updates every
// 2 s and the arc animates between them — the system may throttle,
// making the motion step instead of flow. The expanded bottom region
// also carries a system timer-interval progress bar, which the system
// advances itself between updates.

#if canImport(ActivityKit)
import ActivityKit

@available(iOSApplicationExtension 16.1, *)
struct MaoyueLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MaoyueActivityAttributes.self) { context in
            lockScreenView(context: context)
                .activityBackgroundTint(Color.black.opacity(0.85))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    coverWithRing(size: 52, state: context.state)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    WaveformIcon(isPlaying: context.state.isPlaying, font: .title3)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.state.title)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(context.state.artist)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.7))
                            .lineLimit(1)
                        if let lyric = context.state.lyricLine, !lyric.isEmpty {
                            Text(lyric)
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.9))
                                .lineLimit(1)
                        }
                        progressBar(state: context.state)
                        playbackControls(state: context.state)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                coverWithRing(size: 22, state: context.state)
            } compactTrailing: {
                WaveformIcon(isPlaying: context.state.isPlaying, font: .body)
            } minimal: {
                RainbowProgressRing(state: context.state, lineWidth: 3)
                    .frame(width: 20, height: 20)
            }
            .keylineTint(.purple)
        }
    }

    private func lockScreenView(
        context: ActivityViewContext<MaoyueActivityAttributes>
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                coverWithRing(size: 48, state: context.state)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.state.title)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(context.state.artist)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                }
                Spacer()
                WaveformIcon(isPlaying: context.state.isPlaying, font: .title3)
            }
            if let lyric = context.state.lyricLine, !lyric.isEmpty {
                Text(lyric)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
            }
            playbackControls(state: context.state)
        }
        .padding(14)
    }

    /// Previous / play-pause / next on the black card (and island
    /// expanded region). Interactive Live Activity buttons need
    /// iOS 17+; below that the card degrades to display-only.
    /// There is no scrub bar — Live Activities cannot host one.
    @ViewBuilder
    private func playbackControls(
        state: MaoyueActivityAttributes.ContentState
    ) -> some View {
        if #available(iOSApplicationExtension 17.0, *) {
            HStack(spacing: 36) {
                Button(intent: MaoyuePreviousTrackIntent()) {
                    Image(systemName: "backward.fill")
                        .font(.title3)
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                Button(intent: MaoyueTogglePlayPauseIntent()) {
                    Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title2)
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                Button(intent: MaoyueNextTrackIntent()) {
                    Image(systemName: "forward.fill")
                        .font(.title3)
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity)
        }
    }

    /// Record-spin angle for the circular cover: one revolution per
    /// ~12 s of playback, derived from the extrapolated position so
    /// pausing freezes it and seeking jumps with the song. Total
    /// degrees (not modulo) so relay updates animate forward instead
    /// of unwinding. Live Activities cap each transition's animation
    /// at 2 s and updates relay every 4 s, so on the lock screen and
    /// island the spin steps rather than flowing per-frame; the
    /// system may throttle updates and make it jump.
    private func discDegrees(
        state: MaoyueActivityAttributes.ContentState
    ) -> Double {
        guard state.discSpinEnabled ?? true else { return 0 }
        var position = state.progress
        if state.isPlaying {
            position += Date().timeIntervalSince(state.updatedAt)
        }
        return max(position, 0) / 12 * 360
    }

    private func coverWithRing(
        size: CGFloat, state: MaoyueActivityAttributes.ContentState
    ) -> some View {
        ZStack {
            if let artwork = sharedArtwork() {
                Image(uiImage: artwork)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                    .rotationEffect(.degrees(discDegrees(state: state)))
                    .animation(
                        (state.discSpinEnabled ?? true) && state.isPlaying
                            ? .linear(duration: 2) : nil,
                        value: discDegrees(state: state))
                    .overlay {
                        // Record centre hole, stays put while art spins.
                        Circle()
                            .fill(Color.black.opacity(0.85))
                            .frame(width: size * 0.16, height: size * 0.16)
                            .overlay {
                                Circle().stroke(
                                    Color.white.opacity(0.5), lineWidth: 1)
                            }
                    }
            } else {
                Circle()
                    .fill(Color(red: 0.102, green: 0.431, blue: 0.878))
                    .frame(width: size, height: size)
                    .overlay {
                        Image(systemName: "music.note")
                            .foregroundStyle(.white)
                    }
            }
            RainbowProgressRing(state: state, lineWidth: size > 30 ? 3.5 : 2.5)
                .frame(width: size + 6, height: size + 6)
        }
    }

    /// System-driven progress bar: while playing, the timer-interval
    /// form advances itself between app updates; paused shows the
    /// frozen fraction. This is the smoothest progress the system
    /// allows inside a Live Activity — still not per-frame custom
    /// drawing, and the rainbow arc above updates on the 2 s relay.
    @ViewBuilder
    private func progressBar(
        state: MaoyueActivityAttributes.ContentState
    ) -> some View {
        if state.duration > 0 {
            if state.isPlaying {
                let start = state.updatedAt.addingTimeInterval(-state.progress)
                let end = start.addingTimeInterval(state.duration)
                ProgressView(timerInterval: start...end, countsDown: false) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
                .progressViewStyle(.linear)
                .tint(.pink)
            } else {
                ProgressView(
                    value: min(max(state.progress, 0), state.duration),
                    total: state.duration
                )
                .progressViewStyle(.linear)
                .tint(.pink)
            }
        }
    }

    private func sharedArtwork() -> UIImage? {
        WidgetSharedStore.read()?.artworkData.flatMap(UIImage.init(data:))
    }
}

@available(iOSApplicationExtension 16.1, *)
struct RainbowProgressRing: View {
    let state: MaoyueActivityAttributes.ContentState
    var lineWidth: CGFloat = 3

    private var extrapolatedPosition: Double {
        var position = state.progress
        if state.isPlaying {
            position += Date().timeIntervalSince(state.updatedAt)
        }
        return max(position, 0)
    }

    /// Played fraction extrapolated from the last app update.
    private var fraction: Double {
        guard state.duration > 0 else { return 0 }
        return min(max(extrapolatedPosition / state.duration, 0), 1)
    }

    var body: some View {
        GeometryReader { geometry in
            let size = min(geometry.size.width, geometry.size.height)
            // One continuous pastel gradient, densely sampled with
            // matching ends: no dashed dots (they read as nodes),
            // no seam. Breathing is brightness/glow only.
            let breath = state.isPlaying
                ? 0.84 + 0.16 * (0.5 + 0.5 * sin(extrapolatedPosition * 2 * .pi / 2.8))
                : 1.0
            let gradient = AngularGradient(
                stops: (0...32).map { step in
                    Gradient.Stop(
                        color: Color(hue: Double(step) / 32,
                                     saturation: 0.38, brightness: 0.96),
                        location: Double(step) / 32)
                },
                center: .center,
                angle: .degrees(state.ringDegrees))
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.18), lineWidth: lineWidth)
                if fraction > 0 {
                    Circle()
                        .trim(from: 0, to: fraction)
                        .stroke(gradient,
                                style: StrokeStyle(lineWidth: lineWidth,
                                                   lineCap: .round,
                                                   lineJoin: .round))
                        .opacity(breath)
                        .shadow(color: .pink.opacity(0.10 + 0.18 * breath),
                                radius: 2 + 2 * breath)
                        .rotationEffect(.degrees(-90))
                    headDot(size: size)
                }
            }
            .frame(width: size, height: size)
            .animation(.linear(duration: 2), value: fraction)
            .animation(.linear(duration: 2), value: state.ringDegrees)
        }
    }

    private func headDot(size: CGFloat) -> some View {
        let angle = (fraction * 360 - 90) * Double.pi / 180
        let radius = size / 2
        return Circle()
            .fill(Color.white)
            .frame(width: lineWidth + 3, height: lineWidth + 3)
            .shadow(color: .pink.opacity(0.35), radius: 3)
            .position(
                x: radius + CGFloat(cos(angle)) * radius,
                y: radius + CGFloat(sin(angle)) * radius
            )
    }
}

@available(iOSApplicationExtension 16.1, *)
struct WaveformIcon: View {
    let isPlaying: Bool
    var font: Font = .body

    var body: some View {
        if #available(iOSApplicationExtension 17.0, *) {
            Image(systemName: isPlaying ? "waveform" : "pause.fill")
                .font(font)
                .foregroundStyle(.white)
                .symbolEffect(.variableColor.iterative, isActive: isPlaying)
        } else {
            Image(systemName: isPlaying ? "waveform" : "pause.fill")
                .font(font)
                .foregroundStyle(.white)
        }
    }
}
#endif
