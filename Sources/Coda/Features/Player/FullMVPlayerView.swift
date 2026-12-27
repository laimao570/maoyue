#if os(iOS)
import AVFoundation
import AVKit
import SwiftUI

/// The complete official MV in the cover slot: silent, synced to
/// the song's position, tap for fullscreen.
///
/// Sync contract: `position` must return the song's smooth
/// playback position in seconds (not whole-second progress). The
/// MV is calibrated per song (`MVAlignment`: MV/song duration
/// surplus, the MV audio's measured music onset/end, first lyric
/// time) and plays at `position + offset`, so a story/title head
/// or silent credits do not push its burned-in subtitles away
/// from the sung lyric; an implausible calibration falls back to
/// offset 0. The MV seeks whenever it drifts more than ~0.35s
/// from the mapped position and pauses/resumes with `isPlaying`,
/// including scrubbing while paused. Playback rate is not
/// synced; at non-1x song speed the drift seeks simply happen
/// more often. `songDuration`/`firstLyricTime` feed the
/// calibration and are re-read every sync tick, so lyrics that
/// load after the MV appears still refine it.
///
/// Before the mapped start (trimmed intro) the MV parks on its
/// first frame; past its end `loops` decides: true wraps by
/// `mapped mod duration`; false (default) parks on the last
/// frame until the song position comes back inside the MV
/// (scrub back or repeat).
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
/// The inline picture is aspect-fit, never cropped: a 16:9 MV
/// shows whole inside the square cover slot (burned-in lyrics
/// included), with a blurred, dimmed aspect-fill copy of the
/// same picture filling the bands above and below it. The
/// fullscreen hint and the page's "关闭 MV" badge sit in that
/// lower band, clear of the picture's own subtitles.
/// Fullscreen is aspect-fit too. No picture-in-picture, no AirPlay
/// video, no background video: the lock screen keeps using the
/// highlight loop's animated artwork. The audio session is left
/// exactly as the app configured it.
struct FullMVPlayerView: View {
    let url: URL
    let isPlaying: Bool
    let position: () -> TimeInterval
    /// Song length for MV alignment calibration; 0 = unknown.
    var songDuration: () -> TimeInterval = { 0 }
    /// First sung line in song time; nil until lyrics load.
    var firstLyricTime: () -> TimeInterval? = { nil }
    var loops: Bool = false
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
    /// Song position in seconds corresponding to where the MV
    /// stopped when fullscreen was dismissed (alignment offset
    /// already removed), fired before
    /// `onFullscreenAudioChange(false)`.
    var onFullscreenDismiss: (TimeInterval) -> Void = { _ in }

    @StateObject private var model: FullMVPlayerModel
    @State private var isFullscreen = false
    @State private var soundOn = false

    init(url: URL, isPlaying: Bool,
         position: @escaping () -> TimeInterval,
         songDuration: @escaping () -> TimeInterval = { 0 },
         firstLyricTime: @escaping () -> TimeInterval? = { nil },
         loops: Bool = false,
         showsFullscreenHint: Bool = true,
        tapToFullscreen: Bool = true,
         onReady: @escaping () -> Void = {},
         onFailed: @escaping () -> Void = {},
         onFullscreenAudioChange: @escaping (Bool) -> Void = { _ in },
         onFullscreenDismiss: @escaping (TimeInterval) -> Void = { _ in }) {
        self.url = url
        self.isPlaying = isPlaying
        self.position = position
        self.songDuration = songDuration
        self.firstLyricTime = firstLyricTime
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
        ZStack(alignment: .bottomLeading) {
            FullMVInlineView(model: model, url: url, isPlaying: isPlaying,
                             position: position, songDuration: songDuration,
                             firstLyricTime: firstLyricTime, loops: loops,
                             syncEnabled: !isFullscreen,
                             onReady: onReady, onFailed: onFailed)
            if showsFullscreenHint {
                // Real button, bottom-leading: the MV badge owns
                // bottom-trailing on the player page, and a hint
                // under it was neither visible nor tappable.
                Button { isFullscreen = true } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(8)
                        .background(.black.opacity(0.45), in: Circle())
                        .overlay(Circle().stroke(.white.opacity(0.35), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .padding(10)
                .accessibilityLabel("MV 全屏播放")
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
        onFullscreenDismiss(model.songTime)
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
    private var songDuration: () -> TimeInterval = { 0 }
    private var firstLyricTime: () -> TimeInterval? = { nil }
    private var loops = false
    /// Measured music onset/end inside this MV file; nil until
    /// analysis lands (or from cache, immediately).
    private var audioBounds: MVAlignmentAnalyzer.Bounds?
    private var analysisTask: Task<Void, Never>?
    /// Current calibration; mvPosition = songPosition + offset.
    private(set) var alignmentOffset: TimeInterval = 0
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
        analysisTask?.cancel()
        player.pause()
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
    }

    /// Where the MV stopped, expressed in song time.
    var songTime: TimeInterval {
        MVAlignment.songPosition(mvPosition: currentTime,
                                 offset: alignmentOffset)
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
        // New song, new calibration: never carry the previous
        // MV's offset (or its last frame) into this one.
        alignmentOffset = 0
        audioBounds = MVAlignmentAnalyzer.cachedBounds(for: url)
        analysisTask?.cancel()
        if audioBounds == nil {
            analysisTask = Task { [weak self] in
                let bounds = await MVAlignmentAnalyzer.bounds(for: url)
                guard let self, self.currentURL == url, let bounds
                else { return }
                self.audioBounds = bounds
                self.syncTick()
            }
        }
        let headers = FullMVStore.shared.streamHeaders[url.absoluteString]
        let asset = headers.map {
            AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": $0])
        } ?? AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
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
               songDuration: @escaping () -> TimeInterval,
               firstLyricTime: @escaping () -> TimeInterval?,
               loops: Bool, syncEnabled: Bool,
               onReady: @escaping () -> Void, onFailed: @escaping () -> Void) {
        self.isPlaying = isPlaying
        self.position = position
        self.songDuration = songDuration
        self.firstLyricTime = firstLyricTime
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
    /// Recompute the calibration from the latest facts (MV
    /// duration once known, song duration, first lyric, measured
    /// audio bounds). Cheap; runs every tick so late lyrics or a
    /// finished analysis refine the offset in place.
    private func refreshAlignment(duration: TimeInterval) {
        alignmentOffset = MVAlignment.offset(for: MVAlignmentInput(
            mvDuration: duration,
            songDuration: songDuration(),
            firstLyricTime: firstLyricTime(),
            audioOnset: audioBounds?.onset,
            audioEnd: audioBounds?.end))
    }

    func syncTick() {
        guard syncEnabled, !fullscreen, !isSeeking, let duration else { return }
        refreshAlignment(duration: duration)
        let mapped = MVAlignment.mvPosition(
            songPosition: max(0, position()), offset: alignmentOffset)
        if mapped < 0 {
            // Trimmed intro: the song is still before the MV's
            // first frame. Park there, paused, until it enters.
            player.pause()
            if currentTime > 0.5 { seek(to: 0) }
            return
        }
        if mapped >= duration, !loops {
            // Past the MV's end: park on the last frame.
            player.pause()
            if currentTime < duration - 0.5 {
                seek(to: duration - 0.05)
            }
            return
        }
        let target = loops && mapped >= duration
            ? mapped.truncatingRemainder(dividingBy: duration)
            : mapped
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
            // Open at the song's mapped position, muted, following
            // the song's play state; controls take over from here.
            player.isMuted = true
            if let duration {
                refreshAlignment(duration: duration)
                let mapped = MVAlignment.mvPosition(
                    songPosition: max(0, position()),
                    offset: alignmentOffset)
                let target = mapped < 0 ? 0
                    : mapped >= duration
                        ? (loops
                            ? mapped.truncatingRemainder(dividingBy: duration)
                            : duration - 0.05)
                        : mapped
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
            seek(to: max(0, alignmentOffset))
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
                seek(to: max(0, alignmentOffset))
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
    let songDuration: () -> TimeInterval
    let firstLyricTime: () -> TimeInterval?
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
        model.apply(isPlaying: isPlaying, position: position,
                    songDuration: songDuration,
                    firstLyricTime: firstLyricTime, loops: loops,
                    syncEnabled: syncEnabled, onReady: onReady, onFailed: onFailed)
    }

    static func dismantleUIView(_ view: FullMVInlineUIView, coordinator: ()) {
        view.detach()
    }
}

/// Inline MV picture: aspect-fit so the whole frame (and its
/// burned-in lyrics) is always visible in the square cover
/// slot — aspect-fill used to crop a 16:9 MV's sides away. The
/// bands the fit leaves above/below are filled by a second
/// player layer showing the same picture aspect-fill under a
/// blur + dim, so the slot still reads as one poster. Both
/// layers share the model's one player (no second decode);
/// fullscreen keeps using that player aspect-fit as before.
private final class FullMVInlineUIView: UIView {
    private let backdropView = FullMVPlayerLayerView(gravity: .resizeAspectFill)
    private let blurView = UIVisualEffectView(
        effect: UIBlurEffect(style: .dark))
    private let dimView = UIView()
    private let pictureView = FullMVPlayerLayerView(gravity: .resizeAspect)

    init(player: AVPlayer) {
        super.init(frame: .zero)
        backgroundColor = .black
        dimView.backgroundColor = UIColor.black.withAlphaComponent(0.22)
        for subview in [backdropView, blurView, dimView, pictureView] {
            subview.isUserInteractionEnabled = false
            addSubview(subview)
        }
        attach(player)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        for subview in subviews { subview.frame = bounds }
    }

    func attach(_ player: AVPlayer) {
        for view in [backdropView, pictureView]
        where view.playerLayer.player !== player {
            view.playerLayer.player = player
        }
    }

    func detach() {
        backdropView.playerLayer.player = nil
        pictureView.playerLayer.player = nil
    }
}

private final class FullMVPlayerLayerView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    init(gravity: AVLayerVideoGravity) {
        super.init(frame: .zero)
        playerLayer.videoGravity = gravity
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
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
