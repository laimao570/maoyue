#if os(iOS)
import AVKit
import SwiftUI

/// Dynamic cover (2026-12-27): official motion artwork only
/// (Apple Music -> NetEase Live Cover -> QQ). The MV layer was
/// removed entirely: matching + burned-in lyrics could not be
/// guaranteed, and a wrong MV is worse than the cover.
@MainActor
final class DynamicCoverModel: ObservableObject {
    enum Content {
        case motion(URL)
        case lyric
    }

    @Published private(set) var content: Content?
    @Published private(set) var contentKey: String?
    private var albumKey: String?
    private var standaloneToken: CoverWorkToken?

    /// Playlist posters look up motion artwork for a track that is
    /// NOT playing: they must not register in CoverWorkGate, or
    /// browsing a playlist cancels the playing song's lookup and
    /// the next song change cancels the poster's (洋洋 2027-01-03:
    /// 歌单官方动态封面不生效 while another song was playing).
    func cancelStandalone() { standaloneToken?.cancel(); standaloneToken = nil }

    static func coverKey(_ track: Track) -> String { MotionCoverStore.artworkKey(track) }

    func load(track: Track?, cover: UIImage?,
              motionEnabled: Bool,
              lyricEnabled: Bool = true,
              gated: Bool = true) async {
        guard let track else {
            albumKey = nil; content = nil; contentKey = nil; return
        }
        let key = Self.coverKey(track)
        let token: CoverWorkToken
        if gated {
            token = CoverWorkGate.noteTrack(key: key)
        } else {
            cancelStandalone()
            token = CoverWorkToken()
            standaloneToken = token
        }
        if key != albumKey {
            albumKey = key; content = nil; contentKey = nil
        }
        func current() -> Bool { !Task.isCancelled && albumKey == key && !token.isCancelled }
        func show(_ value: Content) { content = value; contentKey = key }
        // Same track, switch just turned off: the previously
        // shown motion/lyric layer must come down now, not at
        // the next track change (both callers pass
        // lyricEnabled: false, so nothing overwrote it).
        if !motionEnabled, case .motion = content { content = nil; contentKey = nil }
        if !lyricEnabled, case .lyric = content { content = nil; contentKey = nil }

        // Cache phase, best first, instant. A cached
        // low-quality square is rejected here too (the lock
        // screen already refused it; the player used to show
        // it anyway) and the lookup below runs so the next
        // source can supply a sharp cut.
        if motionEnabled {
            if let cached = MotionCoverStore.shared.cached(for: track),
               !(await MotionCoverQuality.isLowQualitySquare(cached)) {
                guard current() else { return }
                show(.motion(cached)); return
            }
            if let cached = OfficialDynamicCoverStore.shared.cached(for: track),
               !(await MotionCoverQuality.isLowQualitySquare(cached)) {
                guard current() else { return }
                show(.motion(cached)); return
            }
            guard current() else { return }
        }
        if lyricEnabled { show(.lyric) }

        if gated {
            guard await CoverWorkGate.waitUntilSettled(token, minimumDelay: 0.5), current() else { return }
        } else {
            guard current() else { return }
        }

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

        // Animated lyric cover.
        if lyricEnabled, current() { show(.lyric) }
    }
}

struct DynamicCoverArtworkView: View {
    let track: Track?
    let cover: UIImage?
    let isPlaying: Bool
    let motionEnabled: Bool
    var lyricEnabled: Bool = true
    var gated: Bool = true
    var position: () -> TimeInterval = { PlayerService.shared.livePlaybackTime }

    @StateObject private var model = DynamicCoverModel()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if model.contentKey == track.map({ DynamicCoverModel.coverKey($0) }) {
                switch model.content {
                case .motion(let url):
                    if !reduceMotion { LoopingVideo(url: url, playing: isPlaying, onReady: {}) }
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
        // Pure display layer: touches belong to the artwork
        // swipe / peek / dismiss gestures around it, never to
        // the video view itself.
        .onDisappear { model.cancelStandalone() }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: taskKey) {
            await model.load(track: track, cover: cover,
                             motionEnabled: motionEnabled,
                             lyricEnabled: lyricEnabled,
                             gated: gated)
        }
    }

    private var taskKey: String {
        let album = track.map { DynamicCoverModel.coverKey($0) } ?? ""
        return "\(album)|\(cover != nil)|\(motionEnabled)|\(lyricEnabled)|\(gated)"
    }
}
#endif

