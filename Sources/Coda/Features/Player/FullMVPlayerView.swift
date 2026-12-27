#if os(iOS)
import AVFoundation
import AVKit
import SwiftUI

/// The complete official MV in the cover slot: silent, synced to
/// the song's position, tap for fullscreen.
///
/// Sync contract: `position` must return the song's smooth
/// playback position in seconds (not whole-second progress). The
/// MV seeks whenever it drifts more than ~0.35s from that position
/// and pauses/resumes with `isPlaying`, including scrubbing while
/// paused. Playback rate is not synced; at non-1x song speed the
/// drift seeks simply happen more often.
///
/// MV and song lengths differ (intro/outro), so past the MV's end
/// `loops` decides: true (default) wraps the MV by
/// `position mod duration` and keeps it moving; false parks on
/// the last frame until the song position comes back inside the
/// MV (scrub back or repeat).
///
/// Fullscreen shares the same player, so it opens at the synced
/// position, and starts muted like the cover slot. The user can
/// turn the MV's sound on with the overlay button; that is the
/// only moment double audio can happen, and this component never
/// touches the song player itself — it reports through
/// `onFullscreenAudioChange` and the integrator pauses the song
/// on `true` and resumes it on `false` (fired when sound is
/// turned off, and on dismissal if it was still on). Seeking or
/// pausing inside fullscreen does not write back to the song;
/// on dismissal the MV re-syncs to `position()`. An integrator
/// that paused the song for sound-on can instead seek the song
/// to the time reported by `onFullscreenDismiss` (fired before
/// `onFullscreenAudioChange(false)`) so nothing jumps.
///
/// The inline picture is aspect-fill like `LoopingVideo` (frame
/// the view 16:9 to see the whole picture in the cover slot);
/// fullscreen is aspect-fit. No picture-in-picture, no AirPlay
/// video, no background video: the lock screen keeps using the
/// highlight loop's animated artwork. The audio session is left
/// exactly as the app configured it.
struct FullMVPlayerView: View {
    let url: URL
    let isPlaying: Bool
    let position: () -> TimeInterval
    var loops: Bool = true
    var showsFullscreenHint: Bool = true
    var tapToFullscreen: Bool = true
    /// First frame can show; fired once per `url`.
    var onReady: () -> Void = {}
    /// The file cannot play; fired once per `url`. The integrator
    /// should fall back to the highlight loop / still cover.
    var onFailed: () -> Void = {}
    /// True: MV sound turned on in fullscreen, pause the song.
    /// False: sound off again (or fullscreen dismissed with sound
    /// on), the song may resume.
    var onFullscreenAudioChange: (Bool) -> Void = { _ in }
    /// MV position in seconds when fullscreen was dismissed,
    /// fired before `onFullscreenAudioChange(false)`.
    var onFullscreenDismiss: (TimeInterval) -> Void = { _ in }

    @StateObject private var model: FullMVPlayerModel
    @State private var isFullscreen = false
    @State private var soundOn = false

    init(url: URL, isPlaying: Bool,
         position: @escaping () -> TimeInterval,
         loops: Bool = true,
         showsFullscreenHint: Bool = true,
        tapToFullscreen: Bool = true,
         onReady: @escaping () -> Void = {},
         onFailed: @escaping () -> Void = {},
         onFullscreenAudioChange: @escaping (Bool) -> Void = { _ in },
         onFullscreenDismiss: @escaping (TimeInterval) -> Void = { _ in }) {
        self.url = url
        self.isPlaying = isPlaying
        self.position = position
        self.loops = loops
        self.showsFullscreenHint = showsFullscreenHint
        self.tapToFullscreen = tapToFullscreen
        self.onReady = onReady
        self.onFailed = onFailed
        self.onFullscreenAudioChange = onFullscreenAudioChange
        self.onFullscreenDismiss = onFullscreenDismiss
        _model = StateObject(wrappedValue: FullMVPlayerModel(url: url))
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            FullMVInlineView(model: model, url: url, isPlaying: isPlaying,
                             position: position, loops: loops,
                             syncEnabled: !isFullscreen,
                             onReady: onReady, onFailed: onFailed)
            if showsFullscreenHint {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(6)
                    .background(.black.opacity(0.35), in: Circle())
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if tapToFullscreen { isFullscreen = true } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("官方 MV")
        .accessibilityHint("点按全屏播放")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { isFullscreen = true }
        // Drift correction while the cover slot is on screen. The
        // task stops under the fullscreen cover and restarts on
        // dismissal, which re-syncs immediately.
        .task(id: "\(url.absoluteString)|\(isFullscreen)") {
            await model.syncLoop()
        }
        .fullScreenCover(isPresented: $isFullscreen,
                         onDismiss: handleFullscreenDismiss) {
            FullMVFullscreenView(model: model, soundOn: soundOn,
                                 onToggleSound: toggleSound,
                                 onClose: { isFullscreen = false })
                .onAppear {
                    // Every entry starts muted, whatever the last
                    // visit ended with.
                    soundOn = false
                    model.setFullscreen(true, position: position,
                                        isPlaying: isPlaying, loops: loops)
                }
        }
    }

    private func toggleSound() {
        soundOn.toggle()
        model.setSoundOn(soundOn)
        onFullscreenAudioChange(soundOn)
        // Turning sound on means "watch this": play even if the
        // song (and so the MV) was paused on entry.
        if soundOn { model.playFullscreen() }
    }

    private func handleFullscreenDismiss() {
        onFullscreenDismiss(model.currentTime)
        if soundOn {
            soundOn = false
            model.setSoundOn(false)
            onFullscreenAudioChange(false)
        }
        model.setFullscreen(false, position: position,
                            isPlaying: isPlaying, loops: loops)
    }
}

// MARK: - Player model

/// Owns the one `AVPlayer` shared by the cover slot and the
/// fullscreen controller, plus the position-sync state.
@MainActor
private final class FullMVPlayerModel: ObservableObject {
    let player = AVPlayer()

    private var currentURL: URL?
    private var itemStatus: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var isSeeking = false
    private var ended = false
    private var readyReported = false
    private var failedReported = false

    // Latest parameters from the view, refreshed on every update.
    private var isPlaying = false
    private var position: () -> TimeInterval = { 0 }
    private var loops = true
    private var syncEnabled = true
    private var fullscreen = false
    private var onReady: () -> Void = {}
    private var onFailed: () -> Void = {}
    /// Ready/failed are only reported once the view's callbacks
    /// are installed, so a fast-loading item cannot consume the
    /// one-shot report before the first `apply`.
    private var callbacksInstalled = false

    private static let driftThreshold: TimeInterval = 0.35

    init(url: URL) {
        player.isMuted = true
        player.allowsExternalPlayback = false
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.audiovisualBackgroundPlaybackPolicy = .pauses
        player.actionAtItemEnd = .pause
        loadIfNeeded(url)
    }

    deinit {
        player.pause()
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
    }

    var currentTime: TimeInterval {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? max(0, seconds) : 0
    }

    private var duration: TimeInterval? {
        guard let item = player.currentItem else { return nil }
        let seconds = item.duration.seconds
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    func loadIfNeeded(_ url: URL) {
        guard url != currentURL else { return }
        currentURL = url
        ended = false
        isSeeking = false
        readyReported = false
        failedReported = false
        let item = AVPlayerItem(url: url)
        itemStatus = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard let self else { return }
            let status = item.status
            Task { @MainActor in self.handleStatus(status) }
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.handleEnded() }
        }
        player.replaceCurrentItem(with: item)
    }

    func apply(isPlaying: Bool, position: @escaping () -> TimeInterval,
               loops: Bool, syncEnabled: Bool,
               onReady: @escaping () -> Void, onFailed: @escaping () -> Void) {
        self.isPlaying = isPlaying
        self.position = position
        self.loops = loops
        self.syncEnabled = syncEnabled
        self.onReady = onReady
        self.onFailed = onFailed
        callbacksInstalled = true
        // The item may have become ready before the first apply
        // installed the callbacks.
        if let item = player.currentItem { handleStatus(item.status) }
        syncTick()
    }

    func syncLoop() async {
        while !Task.isCancelled {
            syncTick()
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
        }
    }

    /// One sync step: seek on drift, then match play/pause.
    /// No-op in fullscreen, where the user drives the player.
    func syncTick() {
        guard syncEnabled, !fullscreen, !isSeeking, let duration else { return }
        let song = max(0, position())
        if song >= duration, !loops {
            // Past the MV's end: park on the last frame.
            player.pause()
            if currentTime < duration - 0.5 {
                seek(to: duration - 0.05)
            }
            return
        }
        let target = loops && song >= duration
            ? song.truncatingRemainder(dividingBy: duration)
            : song
        var drift = currentTime - target
        if loops {
            // Wrap-aware: 0.2s before the loop point vs 0.2s after
            // it is 0.4s of drift, not a whole MV.
            drift -= duration * (drift / duration).rounded()
        }
        if ended || abs(drift) > Self.driftThreshold {
            ended = false
            seek(to: target)
        }
        if isPlaying {
            if player.timeControlStatus == .paused { player.play() }
        } else {
            player.pause()
        }
    }

    func setFullscreen(_ active: Bool, position: @escaping () -> TimeInterval,
                       isPlaying: Bool, loops: Bool) {
        fullscreen = active
        syncEnabled = !active
        self.position = position
        self.isPlaying = isPlaying
        self.loops = loops
        player.preventsDisplaySleepDuringVideoPlayback = active
        if active {
            // Open at the song's position, muted, following the
            // song's play state; the controls take over from here.
            player.isMuted = true
            if let duration {
                let song = max(0, position())
                let target = song >= duration
                    ? (loops ? song.truncatingRemainder(dividingBy: duration)
                             : duration - 0.05)
                    : song
                if abs(currentTime - target) > Self.driftThreshold {
                    ended = false
                    seek(to: target)
                }
            }
            if isPlaying { player.play() } else { player.pause() }
        } else {
            // Back in the cover slot: always muted, re-sync now
            // rather than waiting for the next drift tick.
            player.isMuted = true
            syncTick()
        }
    }

    func setSoundOn(_ on: Bool) {
        player.isMuted = !on
    }

    func playFullscreen() {
        if ended || (duration.map { currentTime >= $0 - 0.1 } ?? false) {
            ended = false
            seek(to: 0)
        }
        player.play()
    }

    // MARK: - Internals

    private func seek(to seconds: TimeInterval) {
        isSeeking = true
        let tolerance = CMTime(seconds: 0.1, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 600),
                    toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.isSeeking = false }
        }
    }

    private func handleStatus(_ status: AVPlayerItem.Status) {
        switch status {
        case .readyToPlay:
            if callbacksInstalled, !readyReported {
                readyReported = true
                onReady()
            }
            syncTick()
        case .failed:
            if callbacksInstalled, !failedReported {
                failedReported = true
                onFailed()
            }
        default:
            break
        }
    }

    private func handleEnded() {
        ended = true
        if fullscreen {
            // Fullscreen loop is the viewer's choice via `loops`;
            // otherwise the last frame stays up with the controls.
            if loops {
                ended = false
                seek(to: 0)
                player.play()
            }
        } else {
            syncTick()
        }
    }
}

// MARK: - Inline (cover slot)

private struct FullMVInlineView: UIViewRepresentable {
    let model: FullMVPlayerModel
    let url: URL
    let isPlaying: Bool
    let position: () -> TimeInterval
    let loops: Bool
    let syncEnabled: Bool
    let onReady: () -> Void
    let onFailed: () -> Void

    func makeUIView(context: Context) -> FullMVInlineUIView {
        FullMVInlineUIView(player: model.player)
    }

    func updateUIView(_ view: FullMVInlineUIView, context: Context) {
        view.attach(model.player)
        model.loadIfNeeded(url)
        model.apply(isPlaying: isPlaying, position: position, loops: loops,
                    syncEnabled: syncEnabled, onReady: onReady, onFailed: onFailed)
    }

    static func dismantleUIView(_ view: FullMVInlineUIView, coordinator: ()) {
        view.detach()
    }
}

private final class FullMVInlineUIView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }

    init(player: AVPlayer) {
        super.init(frame: .zero)
        backgroundColor = .black
        let layer = layer as! AVPlayerLayer
        layer.videoGravity = .resizeAspectFill
        layer.player = player
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func attach(_ player: AVPlayer) {
        let layer = layer as! AVPlayerLayer
        if layer.player !== player { layer.player = player }
    }

    func detach() {
        (layer as? AVPlayerLayer)?.player = nil
    }
}

// MARK: - Fullscreen

private struct FullMVFullscreenView: View {
    let model: FullMVPlayerModel
    let soundOn: Bool
    let onToggleSound: () -> Void
    let onClose: () -> Void

    var body: some View {
        ZStack(alignment: .top) {
            FullMVPlayerControllerView(player: model.player)
                .ignoresSafeArea()
            HStack {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(10)
                        .background(.black.opacity(0.35), in: Circle())
                }
                .accessibilityLabel("关闭全屏")
                Spacer()
                Button(action: onToggleSound) {
                    Label(soundOn ? "声音开" : "声音关",
                          systemImage: soundOn
                              ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.35), in: Capsule())
                }
                .accessibilityLabel(soundOn ? "关闭 MV 声音" : "打开 MV 声音")
                .accessibilityHint(soundOn
                    ? "恢复歌曲播放" : "歌曲将暂停，只播放 MV 声音")
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
        .background(Color.black)
    }
}

private struct FullMVPlayerControllerView: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = true
        controller.videoGravity = .resizeAspect
        controller.allowsPictureInPicturePlayback = false
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController,
                                          coordinator: ()) {
        // The player is shared with the cover slot; only detach it
        // from this controller, never stop it here.
        controller.player = nil
    }
}
#endif
