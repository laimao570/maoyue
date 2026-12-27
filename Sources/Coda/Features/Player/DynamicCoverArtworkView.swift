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

/// Always-visible MV entry on the player cover. The cover slot
/// itself prioritises official motion artwork, so on songs that
/// have one the full MV never appeared and there was no way in.
/// This button is independent of that priority: tap fetches the
/// complete official MV (cached after first download) and plays
/// it fullscreen with sound; no matched MV says so plainly.
struct OfficialMVEntryButton: View {
    let track: Track?
    @State private var phase: Phase = .idle
    @State private var presentedURL: URL?
    @State private var pausedSong = false

    private enum Phase { case idle, loading, notFound }

    var body: some View {
        Button { open() } label: {
            HStack(spacing: 4) {
                if phase == .loading {
                    ProgressView().controlSize(.small).tint(.white)
                } else {
                    Image(systemName: "play.tv.fill").font(.caption.weight(.bold))
                }
                Text(phase == .notFound ? "暂无 MV" : "MV")
                    .font(.caption.weight(.bold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.black.opacity(0.45), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.35), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(phase == .loading || track == nil)
        .accessibilityLabel("官方 MV 完整播放")
        .fullScreenCover(isPresented: Binding(
            get: { presentedURL != nil },
            set: { if !$0 { presentedURL = nil } })) {
            if let presentedURL {
                ZStack(alignment: .topTrailing) {
                    Color.black.ignoresSafeArea()
                    VideoPlayer(player: AVPlayer(url: presentedURL))
                        .ignoresSafeArea()
                    Button { self.presentedURL = nil } label: {
                        Image(systemName: "xmark")
                            .font(.headline.weight(.bold)).foregroundStyle(.white)
                            .padding(10)
                            .background(.black.opacity(0.45), in: Circle())
                    }
                    .padding(16)
                    .accessibilityLabel("关闭 MV")
                }
                .onAppear {
                    if PlayerService.shared.isPlaying {
                        pausedSong = true; PlayerService.shared.pause()
                    }
                }
                .onDisappear {
                    if pausedSong { pausedSong = false; PlayerService.shared.togglePlayPause() }
                }
            }
        }
        .onChange(of: track?.id) { _ in phase = .idle }
    }

    private func open() {
        guard let track, phase != .loading else { return }
        if let cached = FullMVStore.shared.cachedFull(for: track) {
            presentedURL = cached; return
        }
        phase = .loading
        let token = CoverWorkGate.noteTrack(key: DynamicCoverModel.coverKey(track))
        Task { @MainActor in
            let url = await FullMVStore.shared.fullVideo(
                for: track, token: token, ensureHighlight: false)
            if let url { phase = .idle; presentedURL = url }
            else { phase = .notFound }
        }
    }
}
