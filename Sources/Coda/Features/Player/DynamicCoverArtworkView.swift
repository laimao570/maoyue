#if os(iOS)
import AVKit
import SwiftUI

/// Dynamic-cover priority (2026-12-23):
/// 1. Official motion artwork: Apple Music -> NetEase Live Cover -> QQ.
/// 2. Official MV, complete in the player (lock screen mounts the
///    MV highlight short loop; iOS animated artwork cannot play a
///    whole MV in sync, it only loops a short file).
/// 3. Animated lyric cover (blurred cover + karaoke line).
/// Only these three layers exist.
@MainActor
final class DynamicCoverModel: ObservableObject {
    enum Content {
        case motion(URL)
        case fullMV(URL)
        case lyric
    }

    @Published private(set) var content: Content?
    @Published private(set) var contentKey: String?
    private var albumKey: String?

    static func coverKey(_ track: Track) -> String { MotionCoverStore.artworkKey(track) }

    func load(track: Track?, cover: UIImage?,
              motionEnabled: Bool, mvEnabled: Bool,
              lyricEnabled: Bool = true) async {
        guard let track else {
            albumKey = nil; content = nil; contentKey = nil; return
        }
        let key = Self.coverKey(track)
        let token = CoverWorkGate.noteTrack(key: key)
        if key != albumKey {
            albumKey = key; content = nil; contentKey = nil
        }
        func current() -> Bool { !Task.isCancelled && albumKey == key && !token.isCancelled }
        func show(_ value: Content) { content = value; contentKey = key }

        // Cache phase, best first, instant.
        if motionEnabled {
            if let cached = MotionCoverStore.shared.cached(for: track) { show(.motion(cached)); return }
            if let cached = OfficialDynamicCoverStore.shared.cached(for: track) { show(.motion(cached)); return }
        }
        // Cached MV/lyric shows instantly but must not block the
        // official layer: it can arrive late and upgrade in place.
        var showingCachedMV = false
        if mvEnabled, let cached = FullMVStore.shared.cachedFull(for: track) {
            show(.fullMV(cached)); showingCachedMV = true
        } else if lyricEnabled { show(.lyric) }

        guard await CoverWorkGate.waitUntilSettled(token, minimumDelay: 0.5), current() else { return }

        // 1. Official: Apple -> NetEase -> QQ.
        if motionEnabled {
            if let url = await MotionCoverStore.shared.video(for: track, token: token) {
                guard current() else { return }; show(.motion(url)); return
            }
            guard current() else { return }
            if let url = await OfficialDynamicCoverStore.shared.video(for: track, token: token) {
                guard current() else { return }; show(.motion(url)); return
            }
            guard current() else { return }
        }

        // 2. Official MV complete, player page only. No highlight
        // ensure here: NowPlayingManager owns the lock-screen MV
        // highlight loop and renders it from this cached full MV
        // when present, so ensuring here would only duplicate it.
        if mvEnabled, !showingCachedMV {
            if let url = await FullMVStore.shared.fullVideo(
                for: track, token: token, ensureHighlight: false) {
                guard current() else { return }; show(.fullMV(url)); return
            }
            guard current() else { return }
        }

        // 3. Animated lyric cover.
        if lyricEnabled, current() { show(.lyric) }
    }
}

/// Alignment facts for one track's MV, read live so lyrics that
/// arrive after the MV appears still calibrate it. Guarded by
/// the track's MV song key: after a skip, a stale closure must
/// never feed the new song's duration/lyrics into the old MV
/// (or vice versa).
@MainActor
private func mvAlignmentFacts(for track: Track?)
    -> (songDuration: () -> TimeInterval,
        firstLyricTime: () -> TimeInterval?) {
    let key = track.flatMap { MVCoverStore.songKey($0) }
    let fallbackDuration = track?.duration ?? 0
    func isCurrent() -> Bool {
        guard let key, let current = PlayerService.shared.currentTrack
        else { return false }
        return MVCoverStore.songKey(current) == key
    }
    return (
        songDuration: {
            guard isCurrent() else { return fallbackDuration }
            let live = PlayerService.shared.duration
            return live > 0 ? live : fallbackDuration
        },
        firstLyricTime: {
            guard isCurrent(),
                  let first = PlayerService.shared.lyrics?.lines.first
            else { return nil }
            return max(0, first.time - PlayerService.shared.lyricsTimeOffset)
        })
}

struct DynamicCoverArtworkView: View {
    let track: Track?
    let cover: UIImage?
    let isPlaying: Bool
    let motionEnabled: Bool
    let mvEnabled: Bool
    var lyricEnabled: Bool = true
    var position: () -> TimeInterval = { PlayerService.shared.livePlaybackTime }

    @StateObject private var model = DynamicCoverModel()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pausedForMV = false

    var body: some View {
        Group {
            if model.contentKey == track.map({ DynamicCoverModel.coverKey($0) }) {
                switch model.content {
                case .motion(let url):
                    if !reduceMotion { LoopingVideo(url: url, playing: isPlaying, onReady: {}) }
                case .fullMV(let url):
                    let facts = mvAlignmentFacts(for: track)
                    FullMVPlayerView(url: url, isPlaying: isPlaying, position: position,
                                     songDuration: facts.songDuration,
                                     firstLyricTime: facts.firstLyricTime,
                                     onFullscreenAudioChange: { audible in
                        // Avoid double audio: pause the song while the
                        // fullscreen MV has sound, resume afterwards.
                        let player = PlayerService.shared
                        if audible, player.isPlaying { pausedForMV = true; player.pause() }
                        else if !audible, pausedForMV { pausedForMV = false; player.togglePlayPause() }
                    }, onFullscreenDismiss: { mvTime in
                        // Sound was on: the song was paused while the
                        // MV moved on, so land the song where the MV
                        // stopped instead of jumping back. Muted
                        // fullscreen never pauses the song and the MV
                        // re-syncs to it on dismissal.
                        if pausedForMV { PlayerService.shared.seek(to: mvTime) }
                    })
                    // Identity per file: a skip must not leave the
                    // previous MV's last frame (or offset) on screen.
                    .id(url.absoluteString)
                case .lyric:
                    if let track {
                        LyricCoverView(track: track, cover: cover, isPlaying: isPlaying,
                                       position: { position() + PlayerService.shared.lyricsTimeOffset })
                    }
                case nil:
                    Color.clear
                }
            }
        }
        .accessibilityHidden(true)
        .task(id: taskKey) {
            await model.load(track: track, cover: cover,
                             motionEnabled: motionEnabled, mvEnabled: mvEnabled,
                             lyricEnabled: lyricEnabled)
        }
    }

    private var taskKey: String {
        let album = track.map { DynamicCoverModel.coverKey($0) } ?? ""
        return "\(album)|\(cover != nil)|\(motionEnabled)|\(mvEnabled)|\(lyricEnabled)"
    }
}
#endif

#if os(iOS)
/// MV playing inline in the cover slot (2026-12-27): the
/// complete official MV auto-plays over the poster in place —
/// same size, same corner radius, inside the skin card. The MV
/// is picture-only (muted, synced to the song position); the
/// song keeps playing and stays the only sound, so there is
/// never double audio. Tap the MV itself or its fullscreen
/// button (bottom-leading; the badge owns bottom-trailing) to
/// watch fullscreen at the song's position; fullscreen starts
/// muted, turning its sound on pauses the song, and dismissal
/// returns to the poster slot re-synced (song seeked to the MV
/// position first when it was paused for sound). Tap the badge
/// ("关闭 MV") to return to the cover; switching tracks clears
/// it automatically (the page owns the state and resets it).
struct InlineMVCoverView: View {
    let url: URL
    let track: Track?
    let isPlaying: Bool
    @State private var pausedForMV = false
    var body: some View {
        let facts = mvAlignmentFacts(for: track)
        FullMVPlayerView(url: url, isPlaying: isPlaying,
                         position: { PlayerService.shared.livePlaybackTime },
                         songDuration: facts.songDuration,
                         firstLyricTime: facts.firstLyricTime,
                         onFullscreenAudioChange: { audible in
            let player = PlayerService.shared
            if audible, player.isPlaying { pausedForMV = true; player.pause() }
            else if !audible, pausedForMV { pausedForMV = false; player.togglePlayPause() }
        }, onFullscreenDismiss: { mvTime in
            if pausedForMV { PlayerService.shared.seek(to: mvTime) }
        })
        .id(url.absoluteString)
    }
}

/// MV badge on the player cover (2026-12-27): when the song
/// has an official MV it auto-plays inline over the poster —
/// no tap needed — picture-only and synced to the song/lyric
/// position. Tap "关闭 MV" to return to the cover; that song
/// then stays on the cover, and the next song with an MV
/// auto-plays again. No matched MV says so plainly on the
/// badge. Only mounted while the MV setting is on.
struct OfficialMVEntryButton: View {
    let track: Track?
    @Binding var inlineURL: URL?
    /// Bottom-row form (2026-12-27): sits last beside the
    /// lyrics / route / queue glyphs, same 44pt glyph style.
    var compact: Bool = false
    var secondary: Color = .white
    @State private var phase: Phase = .idle
    /// Track the user closed the MV on: no auto-reopen for it.
    @State private var dismissedTrackID: Int?
    /// Bumped on every track change / toggle. An async fetch
    /// only lands if its generation is still current AND the
    /// live current track is still the one it fetched for —
    /// checking the captured struct's `track` always passes,
    /// which is how the previous song's MV used to land on (and
    /// stay on) the next song.
    @State private var fetchGeneration = 0

    private enum Phase { case idle, loading, notFound }

    private var showing: Bool { inlineURL != nil }

    /// Stronger than the numeric id (ids repeat across
    /// platforms): the MV cache's own per-song key.
    private var trackIdentity: String? {
        track.flatMap { MVCoverStore.songKey($0) }
            ?? track.map { "id:\($0.id)" }
    }

    var body: some View {
        Button { toggle() } label: {
          if compact {
            Group {
                if phase == .loading {
                    ProgressView().controlSize(.small).tint(.white)
                } else {
                    Image(systemName: showing ? "play.rectangle.fill" : "play.rectangle")
                        .font(.system(size: 20, weight: .medium))
                }
            }
            .foregroundStyle(showing ? Color.white : secondary.opacity(0.92))
            .frame(width: 44, height: 44)
            .background {
                if showing {
                    Circle().fill(Color.accentColor)
                        .shadow(color: Color.accentColor.opacity(0.55), radius: 10)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
          } else {
            HStack(spacing: 4) {
                if phase == .loading {
                    ProgressView().controlSize(.small).tint(.white)
                } else {
                    Image(systemName: showing ? "xmark" : "play.tv.fill")
                        .font(.caption.weight(.bold))
                }
                Text(showing ? "关闭 MV" : (phase == .notFound ? "暂无 MV" : "MV"))
                    .font(.caption.weight(.bold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.black.opacity(0.45), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.35), lineWidth: 1))
          }
        }
        .buttonStyle(.plain)
        .disabled(phase == .loading || track == nil)
        .accessibilityLabel(showing ? "关闭 MV，回到封面" : "在封面位置播放官方 MV")
        .onAppear { autoStart() }
        .onChange(of: trackIdentity) { _ in
            // Skip: clear the old MV back to the poster at once,
            // invalidate any in-flight fetch for it, then fetch
            // the new song's MV and auto-play when it arrives.
            fetchGeneration += 1
            phase = .idle
            if inlineURL != nil { inlineURL = nil }
            if dismissedTrackID != track?.id { dismissedTrackID = nil }
            autoStart()
        }
    }

    /// Auto-play: fetch (cached after first download) and show
    /// inline as soon as the song has an official MV, unless
    /// the user closed it on this track.
    private func autoStart() {
        guard let track, !showing, phase != .loading,
              dismissedTrackID != track.id else { return }
        fetch(track)
    }

    private func toggle() {
        fetchGeneration += 1
        if showing {
            dismissedTrackID = track?.id
            inlineURL = nil
            return
        }
        dismissedTrackID = nil
        guard let track, phase != .loading else { return }
        fetch(track)
    }

    private func fetch(_ track: Track) {
        if let cached = FullMVStore.shared.cachedFull(for: track) {
            inlineURL = cached; return
        }
        phase = .loading
        fetchGeneration += 1
        let generation = fetchGeneration
        let identity = trackIdentity
        let token = CoverWorkGate.noteTrack(key: DynamicCoverModel.coverKey(track))
        Task { @MainActor in
            let url = await FullMVStore.shared.fullVideo(
                for: track, token: token, ensureHighlight: false)
            // Live checks only: the generation must not have
            // moved on, and the player must still be on the song
            // this MV belongs to. Otherwise drop it silently —
            // the new song's own fetch is already running.
            guard generation == fetchGeneration,
                  let current = PlayerService.shared.currentTrack,
                  (MVCoverStore.songKey(current) ?? "id:\(current.id)")
                      == identity,
                  dismissedTrackID != track.id else { return }
            if let url { phase = .idle; inlineURL = url }
            else { phase = .notFound }
        }
    }
}
#endif
