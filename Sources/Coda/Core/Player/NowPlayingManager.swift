import AVFoundation
import Combine
import Foundation
import MediaPlayer

/// System Now Playing integration: media keys, Control Center, lock-screen metadata.
@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private weak var player: PlayerService?
    private var artworkTask: Task<Void, Never>?
    private var dynamicArtworkGeneration = 0
    private var playbackStateCancellables: Set<AnyCancellable> = []
    private var info: [String: Any] = [:]
    private var currentKey: String?
    private var currentTrack: Track?
    private var currentCover: PlatformImage?
    private var lastWrittenElapsed: TimeInterval?
    private var lastWrittenRate: Double?

    private init() {}

    func attach(to player: PlayerService) {
        self.player = player
        playbackStateCancellables.removeAll()
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.addTarget { [weak player] _ in
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if !player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.pauseCommand.addTarget { [weak player] _ in
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak player] _ in
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            player.togglePlayPause()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak player] _ in
            player?.next()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak player] _ in
            player?.previous()
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak player] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            player?.seek(to: event.positionTime)
            return .success
        }

        // Like feedback (Control Center long-press / CarPlay; isActive = hearted)
        center.likeCommand.isEnabled = true
        center.likeCommand.localizedTitle = String(localized: "喜欢")
        center.likeCommand.localizedShortTitle = String(localized: "喜欢")
        center.likeCommand.addTarget { [weak player] _ in
            guard let track = player?.currentTrack else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                await AccountStore.shared.toggleLike(trackID: track.id)
                NowPlayingManager.shared.refreshLikeState()
            }
            return .success
        }

        // NB: we deliberately do NOT register skipForward/skipBackward (±15s).
        // Enabling those commands makes iOS show "back 15s / forward 15s" on the
        // lock screen and Dynamic Island *instead of* previous/next track — a
        // podcast-style layout that's wrong for a music player and hid the
        // skip-track buttons (#83, #87). Previous/next above stay the system
        // media buttons everywhere, including CarPlay.

        // Shuffle / Repeat — backs the shuffle and repeat buttons on the CarPlay Now Playing screen.
        center.changeShuffleModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            let wantOn = event.shuffleType != .off
            if player.shuffleEnabled != wantOn { player.toggleShuffle() }
            return .success
        }
        center.changeRepeatModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            // MPRepeatType: .off / .one / .all → RepeatMode: .off / .one / .all
            let target: RepeatMode? = switch event.repeatType {
                case .off:  .off
                case .one:  .one
                case .all:  .all
                default:    nil
            }
            if let target, player.repeatMode != target { player.repeatMode = target }
            return .success
        }

        #if os(macOS)
        // Shuffle is one of the queue orders on macOS (`shuffleEnabled` is
        // derived), so observe the order and map it back to on/off.
        player.$queueOrder
            .map { $0 == .shuffled }
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #else
        player.$shuffleEnabled
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #endif

        player.$repeatMode
            .removeDuplicates()
            .sink { mode in
                center.changeRepeatModeCommand.currentRepeatType = switch mode {
                case .off: .off
                case .one: .one
                case .all: .all
                }
            }
            .store(in: &playbackStateCancellables)

        // Toggling a dynamic-cover switch re-applies to the current song
        // immediately instead of waiting for the next track.
        let settings = SettingsManager.shared
        Publishers.Merge4(settings.$motionCoverEnabled.dropFirst(),
                          settings.$spatialCoverEnabled.dropFirst(),
                          settings.$mvCoverEnabled.dropFirst(),
                          settings.$elementMotionCoverEnabled.dropFirst())
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, let track = self.currentTrack, let cover = self.currentCover else { return }
                self.dynamicArtworkGeneration += 1
                let generation = self.dynamicArtworkGeneration
                self.artworkTask?.cancel()
                self.artworkTask = Task { [weak self] in
                    #if os(iOS)
                    await self?.applyDynamicArtwork(for: track, cover: cover, generation: generation)
                    #endif
                }
            }
            .store(in: &playbackStateCancellables)
    }

    /// Reflects the current track's hearted state on the like command.
    func refreshLikeState() {
        guard let track = player?.currentTrack else {
            MPRemoteCommandCenter.shared().likeCommand.isActive = false
            return
        }
        MPRemoteCommandCenter.shared().likeCommand.isActive =
            AccountStore.shared.isLiked(track.id)
    }

    func updateMetadata(for track: Track, duration: TimeInterval) {
        let key = MotionCoverStore.artworkKey(track)
        // Same song reported again (seek, quality switch, session restore):
        // refresh the fields but never reset the dictionary or cancel the
        // artwork work — that dropped the animated artwork every time.
        if key == currentKey, !info.isEmpty {
            info[MPMediaItemPropertyTitle] = track.name
            info[MPMediaItemPropertyArtist] = track.artistNames
            info[MPMediaItemPropertyAlbumTitle] = track.album.name
            info[MPMediaItemPropertyPlaybackDuration] = duration
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            refreshLikeState()
            return
        }
        currentKey = key
        currentTrack = track
        currentCover = nil
        lastWrittenElapsed = nil
        lastWrittenRate = nil
        info = [
            MPMediaItemPropertyTitle: track.name,
            MPMediaItemPropertyArtist: track.artistNames,
            MPMediaItemPropertyAlbumTitle: track.album.name,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
            // Declare the session as audio so system surfaces treat it as a
            // complete now-playing app (best-effort hardening for #36/#40).
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        // New track: info has no artwork keys, so writing it now clears
        // the previous track's static + animated artwork immediately.
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = .playing
        refreshLikeState()

        artworkTask?.cancel()
        dynamicArtworkGeneration += 1
        let generation = dynamicArtworkGeneration
        artworkTask = Task { [weak self] in
            guard let self else { return }
            // 1024px: the lock screen's tap-to-fullscreen artwork
            // presentation needs high-resolution art to engage.
            var url = track.album.picUrl?.resizedImageURL(1024)
            if url == nil {
                // No cover URL on the track: search one, like the player.
                let query = [track.name, track.artistNames]
                    .filter { !$0.isEmpty }.joined(separator: " ")
                if let result = try? await NeteaseAPI.search(query, type: .songs, limit: 6),
                   let match = result.songs?.first(where: { $0.name == track.name }) ?? result.songs?.first {
                    url = match.album.picUrl?.resizedImageURL(1024)
                }
            }
            var cover: PlatformImage?
            if let url {
                let apply: ImageCache.CachedImageHandler = { [weak self] image in
                    guard let self, !Task.isCancelled, generation == self.dynamicArtworkGeneration else { return }
                    self.currentCover = image
                    let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                    self.info[MPMediaItemPropertyArtwork] = artwork
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
                }
                if let image = await ImageCache.shared.image(for: url, onCachedImage: apply) {
                    apply(image)
                    cover = image
                }
            }
            #if os(iOS)
            guard generation == self.dynamicArtworkGeneration, !Task.isCancelled else { return }
            if cover == nil { cover = Self.generatedCover(for: track) }
            if let cover {
                currentCover = cover
                if info[MPMediaItemPropertyArtwork] == nil {
                    info[MPMediaItemPropertyArtwork] =
                        MPMediaItemArtwork(boundsSize: cover.size) { _ in cover }
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
                }
                await applyDynamicArtwork(for: track, cover: cover, generation: generation)
            }
            #endif
        }
    }

    #if os(iOS)
    /// Blue placeholder cover so even a track with no artwork anywhere
    /// still gets a valid animated lock-screen video.
    private static func generatedCover(for track: Track) -> UIImage {
        let size = CGSize(width: 1024, height: 1024)
        return UIGraphicsImageRenderer(size: size).image { context in
            UIColor(red: 0x1A / 255, green: 0x6E / 255, blue: 0xE0 / 255, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let note = UIImage(systemName: "music.note",
                               withConfiguration: UIImage.SymbolConfiguration(pointSize: 420, weight: .semibold))?
                .withTintColor(.white, renderingMode: .alwaysOriginal)
            note?.draw(in: CGRect(x: 302, y: 302, width: 420, height: 420))
        }
    }

    /// Lock-screen dynamic cover (iOS 26+). Every song must end up with a
    /// valid local animated video on the 3x4 key — that is what makes the
    /// lock screen go fullscreen and move. Layers apply progressively
    /// with per-layer timeouts, so a slow or failing layer never leaves
    /// the lock screen static. Priority: real motion > element motion >
    /// spatial (sharp cover, blurred edges) > MV > still.
    /// The static artwork stays as preview/fallback throughout.
    private func applyDynamicArtwork(for track: Track, cover: UIImage, generation: Int) async {
        guard #available(iOS 26, *) else { return }
        let settings = SettingsManager.shared
        let key = MotionCoverStore.artworkKey(track)
        func current() -> Bool { generation == dynamicArtworkGeneration && !Task.isCancelled }

        // 1. Cached real motion artwork: instant.
        if settings.motionCoverEnabled,
           let url = MotionCoverStore.shared.cached(for: track) {
            await setAnimatedArtwork(video: url, source: "motion", key: key, cover: cover, generation: generation)
            return
        }

        // 2. Element motion next: the cover's own elements move
        // (flame/water/cloud/glow/eyes), everything else sharp.
        var elementApplied = false
        if settings.elementMotionCoverEnabled {
            let videos = await withTimeout(30) {
                await ElementMotionEngine.loopVideos(for: track, cover: cover)
            }
            guard current() else { return }
            if let videos, videos.tall != nil || videos.square != nil {
                await setAnimatedArtwork(tall: videos.tall, square: videos.square,
                                         source: "element", key: key, cover: cover, generation: generation)
                elementApplied = true
            }
        }

        // 3. Spatial sweep (fast, local, guaranteed fallback layers):
        //    the lock screen is animated within seconds, not after a
        //    network lookup that may never answer.
        var spatialApplied = false
        if !elementApplied, settings.spatialCoverEnabled {
            let videos = await withTimeout(25) {
                await SpatialCoverEngine.sweepVideos(for: track, cover: cover)
            }
            guard current() else { return }
            if let videos, videos.tall != nil || videos.square != nil {
                await setAnimatedArtwork(tall: videos.tall, square: videos.square,
                                         source: "spatial", key: key, cover: cover, generation: generation)
                spatialApplied = true
            }
        }

        // 4. Real motion artwork lookup, time-boxed; upgrades the element/spatial
        //    sweep when found. The underlying lookup keeps running and
        //    caches for the player/next song even past the timeout.
        if settings.motionCoverEnabled {
            let url = await withTimeout(15) {
                await MotionCoverStore.shared.video(for: track)
            }
            guard current() else { return }
            if let url {
                await setAnimatedArtwork(video: url, source: "motion", key: key, cover: cover, generation: generation)
                return
            }
        }
        if elementApplied || spatialApplied { return }

        // 5. MV highlight loop.
        if settings.mvCoverEnabled {
            if let cached = MVCoverStore.shared.cached(for: track) {
                await setAnimatedArtwork(video: cached, source: "mv", key: key, cover: cover, generation: generation)
                return
            }
            let url = await withTimeout(30) {
                await MVCoverStore.shared.video(for: track)
            }
            guard current() else { return }
            if let url {
                await setAnimatedArtwork(video: url, source: "mv", key: key, cover: cover, generation: generation)
                return
            }
        }

        // 6. Everything above off or failed: still guarantee a video.
        //    (Spatial disabled + no motion + no MV must not mean static.)
        if !settings.spatialCoverEnabled {
            let videos = await withTimeout(25) {
                await SpatialCoverEngine.sweepVideos(for: track, cover: cover)
            }
            guard current() else { return }
            if let videos {
                await setAnimatedArtwork(tall: videos.tall, square: videos.square,
                                         source: "spatial", key: key, cover: cover, generation: generation)
            }
        }
    }

    /// Races an operation against a deadline; nil on timeout. The
    /// operation itself is not cancelled into oblivion — stores keep
    /// their inflight work and cache the result.
    private func withTimeout<T>(_ seconds: Double,
                                _ operation: @escaping () async -> T?) async -> T? {
        await withTaskGroup(of: T??.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? nil
        }
    }

    /// Mounts one video on the key matching its real aspect ratio: a
    /// square-only motion cover goes on 1x1 only, never forced onto 3x4.
    private func setAnimatedArtwork(video: URL, source: String, key: String, cover: UIImage, generation: Int) async {
        let ratio = await Self.aspectRatio(of: video)
        if ratio < 0.9 {
            await setAnimatedArtwork(tall: video, square: nil, source: source, key: key, cover: cover, generation: generation)
        } else {
            await setAnimatedArtwork(tall: nil, square: video, source: source, key: key, cover: cover, generation: generation)
        }
    }

    private func setAnimatedArtwork(tall: URL?, square: URL?, source: String,
                                    key: String, cover: UIImage, generation: Int) async {
        guard #available(iOS 26, *) else { return }
        // Stale-result guard: a render/download for the previous track
        // must never mount over the current one. Checked again after
        // every await below, right before writing nowPlayingInfo.
        func stillCurrent() -> Bool {
            generation == dynamicArtworkGeneration && key == currentKey && !Task.isCancelled
        }
        guard stillCurrent() else { return }
        let keys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        var changed = false
        if let tall, keys.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork) {
            let preview = await Self.previewImage(for: tall, fallback: cover)
            guard stillCurrent() else { return }
            info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = MPMediaItemAnimatedArtwork(
                artworkID: "\(key)-\(source)-\(tall.lastPathComponent)",
                previewImageRequestHandler: { _ in preview },
                videoAssetFileURLRequestHandler: { _ in tall }
            )
            changed = true
        }
        if let square, keys.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork) {
            let preview = await Self.previewImage(for: square, fallback: cover)
            guard stillCurrent() else { return }
            info[MPNowPlayingInfoProperty1x1AnimatedArtwork] = MPMediaItemAnimatedArtwork(
                artworkID: "\(key)-\(source)-\(square.lastPathComponent)",
                previewImageRequestHandler: { _ in preview },
                videoAssetFileURLRequestHandler: { _ in square }
            )
            changed = true
        }
        if changed, stillCurrent() {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }
    }

    private static func aspectRatio(of url: URL) async -> Double {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let size = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform) else { return 0.75 }
        let rect = CGRect(origin: .zero, size: size).applying(transform)
        guard rect.height > 0 else { return 0.75 }
        return Double(abs(rect.width) / abs(rect.height))
    }

    /// The preview must match the video's first frame, or the system can
    /// reject the animated artwork: extract frame zero from the file
    /// itself instead of handing over the square cover.
    private static func previewImage(for url: URL, fallback: UIImage) async -> UIImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 720, height: 960)
        if let cgImage = try? await generator.image(at: .zero).image {
            return UIImage(cgImage: cgImage)
        }
        return fallback
    }
    #endif

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        // Throttled: rewriting the whole nowPlayingInfo dictionary at
        // sample rate makes the system re-read (and can drop/reset) the
        // animated artwork. Write at most once a second, on rate change,
        // or on a seek jump; the system extrapolates between writes.
        let rateChanged = lastWrittenRate == nil || abs((lastWrittenRate ?? 0) - rate) > 0.001
        let due = lastWrittenElapsed.map { abs(elapsed - $0) >= 1.0 } ?? true
        guard rateChanged || due else { return }
        lastWrittenElapsed = elapsed
        lastWrittenRate = rate
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        if rateChanged {
            MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
        }
    }

    func clear() {
        dynamicArtworkGeneration += 1
        artworkTask?.cancel()
        artworkTask = nil
        currentKey = nil
        currentTrack = nil
        currentCover = nil
        lastWrittenElapsed = nil
        lastWrittenRate = nil
        info = [:]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }
}
