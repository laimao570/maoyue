#if os(iOS)
import AVKit
import SwiftUI

/// Dynamic-cover priority (2026-12-23):
/// 1. Official motion artwork: Apple Music -> NetEase Live Cover -> QQ.
/// 2. Official MV, complete in the player (lock screen uses highlight).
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
        // ensure: the lock screen stopped mounting the MV layer
        // in 1.1.6, so rendering the highlight loop in the
        // background only held the shared heavy-work slot (a
        // second MV download plus a 10 s export) ahead of the
        // lock-screen lyric segments queued behind it.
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
                    FullMVPlayerView(url: url, isPlaying: isPlaying, position: position,
                                     onFullscreenAudioChange: { audible in
                        // Avoid double audio: pause the song while the
                        // fullscreen MV has sound, resume afterwards.
                        let player = PlayerService.shared
                        if audible, player.isPlaying { pausedForMV = true; player.pause() }
                        else if !audible, pausedForMV { pausedForMV = false; player.togglePlayPause() }
                    })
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

/// MV playing inline in the cover slot (2026-12-27): tap the
/// MV badge and the complete official MV replaces the poster
/// in place — same size, same corner radius, inside the skin
/// card. The MV is picture-only (muted, synced to the song
/// position); the song keeps playing and stays the only sound,
/// so there is never double audio. Tap the badge again (now
/// "关闭 MV") to return to the cover; switching tracks clears
/// it automatically (the page owns the state and resets it).
struct InlineMVCoverView: View {
    let url: URL
    let isPlaying: Bool
    var body: some View {
        FullMVPlayerView(url: url, isPlaying: isPlaying,
                         position: { PlayerService.shared.livePlaybackTime },
                         showsFullscreenHint: false,
                         tapToFullscreen: false)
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
    @State private var phase: Phase = .idle
    /// Track the user closed the MV on: no auto-reopen for it.
    @State private var dismissedTrackID: Int?

    private enum Phase { case idle, loading, notFound }

    private var showing: Bool { inlineURL != nil }

    var body: some View {
        Button { toggle() } label: {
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
        .buttonStyle(.plain)
        .disabled(phase == .loading || track == nil)
        .accessibilityLabel(showing ? "关闭 MV，回到封面" : "在封面位置播放官方 MV")
        .onAppear { autoStart() }
        .onChange(of: track?.id) { _ in
            phase = .idle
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
        let token = CoverWorkGate.noteTrack(key: DynamicCoverModel.coverKey(track))
        Task { @MainActor in
            let url = await FullMVStore.shared.fullVideo(
                for: track, token: token, ensureHighlight: false)
            guard self.track?.id == track.id,
                  dismissedTrackID != track.id else { return }
            if let url { phase = .idle; inlineURL = url }
            else { phase = .notFound }
        }
    }
}
