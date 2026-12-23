#if os(iOS)
import SwiftUI
import UIKit

/// Third dynamic-cover layer on the player page: the lyric itself
/// is the moving cover. The still cover sits blurred and darkened
/// behind, the current line stands large in the middle and lights
/// up character by character along the real lyric timeline
/// (syllable timings when the line has them, an even spread over
/// the line's span when it does not), a warm glow travels with the
/// singing frontier, and the next line waits small underneath.
/// Line changes rise and fade; nothing else moves.
///
/// Redraws are capped at 30 fps through the timeline schedule and
/// stop entirely while paused. With Reduce Motion the timeline
/// pauses, the glow and the line transition go away, and the
/// current line simply stands fully lit, changing on line
/// boundaries only.
///
/// Lyrics come from `PlayerService.shared` unless the caller passes
/// them explicitly. The view observes only the lyrics cursor, not
/// the player (whose progress publishes far too often to redraw a
/// cover), so a caller that swaps lyrics without a cursor change
/// should pass `lyrics` itself.
struct LyricCoverView: View {
    private let track: Track
    private let cover: UIImage?
    private let isPlaying: Bool
    private let suppliedLyrics: [TimedLyricLine]?
    /// Live media position (+ lyric offset), sampled every frame.
    /// The cursor alone can lag a seek/pause transition; this is
    /// the same clock the progress bar and karaoke wipe use.
    private let position: () -> TimeInterval

    @ObservedObject private var cursor = PlayerService.shared.lyricsCursor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// `PlayerService.shared.lyrics?.synchronizedLines` is a computed
    /// mapping over every line; resolving it per frame would waste
    /// the frame budget the 30 fps cap is protecting, so the lines
    /// are cached and refreshed only when their fingerprint moves.
    @State private var resolvedLines: [TimedLyricLine] = []
    @State private var resolvedFingerprint: String?

    init(track: Track,
         cover: UIImage?,
         isPlaying: Bool,
         lyrics: [TimedLyricLine]? = nil,
         position: (() -> TimeInterval)? = nil) {
        self.track = track
        self.cover = cover
        self.isPlaying = isPlaying
        self.suppliedLyrics = lyrics
        self.position = position ?? { PlayerService.shared.lyricsCursor.playbackTime }
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                background(size: geometry.size)
                TimelineView(.animation(
                    minimumInterval: 1.0 / 30.0,
                    paused: !isPlaying || reduceMotion)) { _ in
                    content(size: geometry.size)
                        // Paused, the timeline stops; a seek or a
                        // play/pause flip must still repaint the
                        // exact frame for the new position at once.
                        .id("\(cursor.seekRevision)-\(isPlaying)")
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .onAppear { refreshLines() }
        .onChange(of: track.id) { _ in refreshLines() }
        .onChange(of: suppliedLyrics?.count) { _ in refreshLines() }
        // Lyrics often land after the cover mounts; the cursor
        // publishing a new active line is the signal to re-check.
        .onChange(of: cursor.activeIndex) { _ in refreshLines() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    // MARK: - Lyrics resolution

    private var lines: [TimedLyricLine] {
        suppliedLyrics ?? resolvedLines
    }

    private func refreshLines() {
        guard suppliedLyrics == nil else { return }
        let parsed = PlayerService.shared.lyrics
        let fingerprint = parsed.map {
            "\($0.lines.count)|\($0.timeline?.count ?? -1)"
                + "|\($0.lines.first?.id ?? -1)|\($0.lines.last?.id ?? -1)"
                + "|\($0.lines.isEmpty ? "" : $0.lines[$0.lines.count / 2].text)"
        }
        guard fingerprint != resolvedFingerprint else { return }
        resolvedFingerprint = fingerprint
        resolvedLines = parsed?.synchronizedLines ?? []
    }

    /// The line to stand large, the one under it, and whether the
    /// large one is being sung right now (before the first line it
    /// is merely upcoming and stays dim).
    private var stage: (current: TimedLyricLine?, next: TimedLyricLine?, singing: Bool) {
        let sung = lines.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !sung.isEmpty else { return (nil, nil, false) }
        let time = position()
        if let index = sung.lastIndex(where: { $0.time <= time }) {
            return (sung[index],
                    index + 1 < sung.count ? sung[index + 1] : nil,
                    true)
        }
        return (sung[0], sung.count > 1 ? sung[1] : nil, false)
    }

    private var accessibilityText: String {
        if let current = stage.current { return current.text }
        return "\(track.name)，\(track.artistNames)"
    }

    // MARK: - Background

    @ViewBuilder
    private func background(size: CGSize) -> some View {
        ZStack {
            if let cover {
                Image(uiImage: cover)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .clipped()
                    // Overscale before the blur so its transparent
                    // fringe never reaches the frame's edges.
                    .scaleEffect(1.25)
                    .blur(radius: 32)
                    .saturation(1.12)
            } else {
                // Black card, matching the rendered loop's fallback.
                LinearGradient(
                    colors: [Color(red: 0.10, green: 0.11, blue: 0.14), .black],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing)
            }
            LinearGradient(
                colors: [.black.opacity(0.52), .black.opacity(0.30),
                         .black.opacity(0.58)],
                startPoint: .top,
                endPoint: .bottom)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    // MARK: - Lyric stage

    @ViewBuilder
    private func content(size: CGSize) -> some View {
        let stage = self.stage
        VStack(spacing: size.width * 0.055) {
            Spacer(minLength: 0)
            if let current = stage.current {
                currentLine(current, next: stage.next,
                            singing: stage.singing, size: size)
                    .id(current.id)
                    .transition(reduceMotion ? .identity : .asymmetric(
                        insertion: .opacity
                            .combined(with: .offset(y: 18))
                            .combined(with: .scale(scale: 0.97)),
                        removal: .opacity
                            .combined(with: .offset(y: -14))))
                if let next = stage.next {
                    Text(next.text)
                        .font(.system(
                            size: Self.fittedFontSize(
                                text: next.text,
                                maxWidth: size.width * 0.84,
                                maxHeight: size.height * 0.16,
                                preferred: size.width * 0.045,
                                minimum: 11, weight: .medium),
                            weight: .medium))
                        // Pre-light: brighten as its turn approaches.
                        .foregroundStyle(.white.opacity(
                            reduceMotion ? 0.5
                            : 0.5 + 0.35 * max(0, 1 - max(next.time - position(), 0) / 1.5)))
                        .multilineTextAlignment(.center)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: size.width * 0.84)
                        .id(next.id)
                        .transition(reduceMotion ? .identity : .opacity)
                }
            } else {
                // No lyrics (or none yet): the song itself stands
                // on the card instead of an empty frame.
                VStack(spacing: size.width * 0.03) {
                    Image(systemName: "music.note")
                        .font(.system(size: size.width * 0.09, weight: .light))
                        .foregroundStyle(.white.opacity(0.55))
                    Text(track.name)
                        .font(.system(size: size.width * 0.075, weight: .bold,
                                      design: .rounded))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(nil)
                        .minimumScaleFactor(0.5)
                    if !track.artistNames.isEmpty {
                        Text(track.artistNames)
                            .font(.system(size: size.width * 0.045, weight: .medium))
                            .foregroundStyle(.white.opacity(0.6))
                            .multilineTextAlignment(.center)
                            .lineLimit(nil)
                            .minimumScaleFactor(0.6)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, size.width * 0.08)
        .frame(width: size.width, height: size.height)
        .animation(reduceMotion ? nil
                   : .spring(response: 0.45, dampingFraction: 0.85),
                   value: stage.current?.id)
    }

    /// The large line, one attributed run per character so colour
    /// and glow can ride the singing frontier without re-laying
    /// out the row.
    private func currentLine(_ line: TimedLyricLine,
                             next: TimedLyricLine?,
                             singing: Bool,
                             size: CGSize) -> some View {
        let characters = LyricCoverTiming.characters(for: line, next: next)
        let time = position()
        // Measure the real wrapped block and pick the largest size
        // that fits the safe area whole: short lines stay large,
        // long lines wrap (two rows when they can) and shrink —
        // never truncated by a line limit or a size floor.
        let fontSize = Self.fittedFontSize(
            text: line.text,
            maxWidth: size.width * 0.84,
            maxHeight: size.height * 0.52,
            preferred: size.width * 0.115,
            minimum: 12, weight: .bold, rounded: true)
        let font = Font.system(size: fontSize, weight: .bold, design: .rounded)

        var attributed = AttributedString()
        var strongestGlow = 0.0
        for character in characters {
            var run = AttributedString(character.text)
            run.font = font
            if reduceMotion {
                run.foregroundColor = .white
            } else if singing {
                let emphasis = LyricCoverTiming.emphasis(
                    for: character, at: time)
                strongestGlow = max(strongestGlow, emphasis.glow)
                run.foregroundColor = Color(
                    red: 1,
                    green: 1 - 0.08 * emphasis.glow,
                    blue: 1 - 0.25 * emphasis.glow)
                    .opacity(emphasis.alpha)
            } else {
                run.foregroundColor = .white.opacity(0.55)
            }
            attributed.append(run)
        }

        return Text(attributed)
            .multilineTextAlignment(.center)
            .lineSpacing(fontSize * 0.18)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: size.width * 0.84)
            // Breathing halo around the singing line (brightness
            // only, ~2.8 s cycle; off with Reduce Motion / paused).
            .shadow(color: .white.opacity(
                        0.55 * strongestGlow
                        + (reduceMotion || !singing ? 0
                           : 0.10 + 0.08 * sin(time * 2 * .pi / 2.8))),
                    radius: 14 * strongestGlow
                        + (reduceMotion || !singing ? 0
                           : 6 + 4 * sin(time * 2 * .pi / 2.8)))
            .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
    }

    /// Largest font size whose wrapped text fits `maxWidth` x
    /// `maxHeight` completely. Binary search over real UIKit text
    /// measurement (same rounded design the view draws with), so
    /// completeness is measured, not guessed from character count.
    private static func fittedFontSize(text: String,
                                       maxWidth: CGFloat,
                                       maxHeight: CGFloat,
                                       preferred: CGFloat,
                                       minimum: CGFloat,
                                       weight: UIFont.Weight,
                                       rounded: Bool = false) -> CGFloat {
        func font(_ size: CGFloat) -> UIFont {
            let base = UIFont.systemFont(ofSize: size, weight: weight)
            guard rounded,
                  let descriptor = base.fontDescriptor.withDesign(.rounded)
            else { return base }
            return UIFont(descriptor: descriptor, size: size)
        }
        func fits(_ size: CGFloat) -> Bool {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineBreakMode = .byWordWrapping
            paragraph.lineSpacing = size * 0.18
            let bounds = (text as NSString).boundingRect(
                with: CGSize(width: maxWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font(size), .paragraphStyle: paragraph],
                context: nil)
            return bounds.height <= maxHeight && bounds.width <= maxWidth + 0.5
        }
        if fits(preferred) { return preferred }
        var low = minimum
        var high = preferred
        guard fits(low) else {
            // Extremely long line: keep shrinking below the usual
            // floor rather than truncating a single character.
            while low > 8, !fits(low) { low -= 1 }
            return low
        }
        for _ in 0..<12 {
            let mid = (low + high) / 2
            if fits(mid) { low = mid } else { high = mid }
        }
        return low
    }
}
#endif
