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
    private var lastElapsedWriteDate: Date?
    /// Shared dynamic-cover gate token for the current track (see
    /// CoverWorkGate): a skip cancels renders/lookups per frame.
    private var coverToken: CoverWorkToken?
    /// Whether a 3:4 animated artwork is mounted for the current track.
    /// The lock-screen fullscreen page needs the tall key; a square-only
    /// placeholder must not count as "dynamic cover done".
    private var hasTallAnimatedArtwork = false
    /// Artwork IDs currently mounted, by now-playing key: re-applying
    /// the same layer (settings toggle, tall-ready notification,
    /// duplicate metadata) must not rewrite nowPlayingInfo and make
    /// the system re-read the animated artwork again.
    private var mountedArtworkIDs: [String: String] = [:]
    #if os(iOS)
    /// Lyric-cover segment scheduling (lock screen): the running
    /// scheduler, its current render token, and the context a
    /// seek/pause restart needs.
    private var lyricSegmentTask: Task<Void, Never>?
    private var lyricSegmentToken: CoverWorkToken?
    private var lyricRestartTask: Task<Void, Never>?
    private var lyricContext: (track: Track, cover: UIImage,
                               generation: Int, token: CoverWorkToken)?
    #endif

    /// 「锁屏只显示黑卡」: while on, nothing is written to
    /// MPNowPlayingInfoCenter, so the system lock-screen card (and with
    /// it the fullscreen dynamic cover, system controls and scrubbing)
    /// disappears and only the black Live Activity card remains.
    /// Remote commands stay registered, but without now-playing info
    /// the system may not route headphone / CarPlay commands to us.
    private var suppressSystemCard: Bool {
        #if os(iOS)
        SettingsManager.shared.lockScreenBlackCardOnlyEnabled
        #else
        false
        #endif
    }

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
        Publishers.Merge3(settings.$motionCoverEnabled.dropFirst(),
                          settings.$mvCoverEnabled.dropFirst(),
                          settings.$lyricCoverEnabled.dropFirst())
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.reapplyDynamicArtwork() }
            .store(in: &playbackStateCancellables)
        // 「锁屏只显示黑卡」 toggled: suppress or restore the system card
        // for the current song immediately.
        settings.$lockScreenBlackCardOnlyEnabled.dropFirst()
            .sink { [weak self] blackCardOnly in
                guard let self else { return }
                if blackCardOnly {
#if os(iOS)
                    self.cancelLyricSegments()
                    self.lyricContext = nil
#endif
                    self.dynamicArtworkGeneration += 1
                    self.artworkTask?.cancel()
                    self.artworkTask = nil
                    self.hasTallAnimatedArtwork = false
                    self.mountedArtworkIDs = [:]
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
                } else if let track = self.currentTrack {
                    self.currentKey = nil
                    self.info = [:]
                    self.updateMetadata(
                        for: track,
                        duration: self.player?.duration ?? track.duration)
                    if let player = self.player {
                        self.updateElapsed(player.livePlaybackTime,
                                           rate: player.isPlaying ? 1 : 0)
                    }
                }
            }
            .store(in: &playbackStateCancellables)
        // Black-card buttons (Live Activity intents run in this process
        // and post these notifications; see WidgetSharedStore).
        #if os(iOS)
        for (name, action) in [
            (MaoyuePlaybackIntentNotification.togglePlayPause,
             { [weak player] in player?.togglePlayPause() }),
            (MaoyuePlaybackIntentNotification.next,
             { [weak player] in player?.next() }),
            (MaoyuePlaybackIntentNotification.previous,
             { [weak player] in player?.previous() }),
        ] {
            NotificationCenter.default.publisher(for: name)
                .sink { _ in action() }
                .store(in: &playbackStateCancellables)
        }
        #endif
    }

    private func reapplyDynamicArtwork() {
#if os(iOS)
        cancelLyricSegments()
        lyricContext = nil
#endif
        guard let track = currentTrack, let cover = currentCover else { return }
        dynamicArtworkGeneration += 1
        let generation = dynamicArtworkGeneration
        // Same key: returns the existing token, settle clock and
        // in-flight work for this song are untouched.
        let token = CoverWorkGate.noteTrack(key: MotionCoverStore.artworkKey(track))
        coverToken = token
        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            #if os(iOS)
            await self?.applyDynamicArtwork(for: track, cover: cover,
                                            generation: generation, token: token)
            #endif
        }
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
        // First surface to see the track starts the settle clock;
        // a new key cancels the previous song's cover work at once.
        let token = CoverWorkGate.noteTrack(key: key)
        coverToken = token
        // Same song reported again (seek, quality switch, session restore):
        // refresh the fields but never reset the dictionary or cancel the
        // artwork work — that dropped the animated artwork every time.
        if suppressSystemCard {
            currentTrack = track
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        if key == currentKey, !info.isEmpty {
            info[MPMediaItemPropertyTitle] = track.name
            info[MPMediaItemPropertyArtist] = track.artistNames
            info[MPMediaItemPropertyAlbumTitle] = track.album.name
            info[MPMediaItemPropertyPlaybackDuration] = duration
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            refreshLikeState()
            return
        }
#if os(iOS)
        cancelLyricSegments()
        lyricContext = nil
#endif
        currentKey = key
        currentTrack = track
        currentCover = nil
        if suppressSystemCard {
            // Black-card-only: remember the track for restore, write
            // nothing to the system, skip artwork/dynamic-cover work.
            artworkTask?.cancel()
            dynamicArtworkGeneration += 1
            hasTallAnimatedArtwork = false
            info = [:]
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            refreshLikeState()
            return
        }
        hasTallAnimatedArtwork = false
        mountedArtworkIDs = [:]
        lastWrittenElapsed = nil
        lastWrittenRate = nil
        lastElapsedWriteDate = nil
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
                    guard let self, !Task.isCancelled, generation == self.dynamicArtworkGeneration,
                          !self.suppressSystemCard else { return }
                    self.currentCover = image
                    // Static artwork handed to the system is bounded
                    // to 1024px: some platform covers decode at
                    // original size, and the system re-reads this
                    // image on every now-playing write.
                    let bounded = Self.boundedArtwork(image, maxSide: 1024)
                    let artwork = MPMediaItemArtwork(boundsSize: bounded.size) { _ in bounded }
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
                if info[MPMediaItemPropertyArtwork] == nil, !suppressSystemCard {
                    let bounded = Self.boundedArtwork(cover, maxSide: 1024)
                    info[MPMediaItemPropertyArtwork] =
                        MPMediaItemArtwork(boundsSize: bounded.size) { _ in bounded }
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
                }
                await applyDynamicArtwork(for: track, cover: cover,
                                          generation: generation, token: token)
            }
            #endif
        }
    }

    /// Downscales to at most `maxSide` pixels on the long edge;
    /// returns the image untouched when already within bounds.
    private static func boundedArtwork(_ image: PlatformImage, maxSide: CGFloat) -> PlatformImage {
        let side = max(image.size.width, image.size.height)
        guard side > maxSide else { return image }
        let scale = maxSide / side
        let size = CGSize(width: image.size.width * scale,
                          height: image.size.height * scale)
        #if os(iOS)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        #else
        let resized = NSImage(size: size)
        resized.lockFocus()
        image.draw(in: CGRect(origin: .zero, size: size))
        resized.unlockFocus()
        return resized
        #endif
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
    /// lock screen go fullscreen and move. Only three layers exist:
    /// 1. official motion (Apple -> NetEase -> QQ), 2. official MV
    /// highlight on the lock screen, 3. animated lyric cover.
    ///
    /// Two phases, shared with the player page through CoverWorkGate:
    /// 1. Cache phase (instant, no settle wait): the best cached
    ///    layer mounts in ONE now-playing write. Mounting layers in
    ///    succession made the system re-read the artwork repeatedly —
    ///    the double-card / ghost frames on track change.
    /// 2. Heavy phase (only after the track stayed current for the
    ///    settle window): renders and network lookups, serialised
    ///    one at a time and cancelled per frame / per await when
    ///    the song changes. Skipping through songs starts none of
    ///    it, and a skip mid-render stops it within a frame.
    /// The static artwork stays as preview/fallback throughout.
    private func applyDynamicArtwork(for track: Track, cover: UIImage,
                                     generation: Int, token: CoverWorkToken) async {
        guard #available(iOS 26, *) else { return }
        let settings = SettingsManager.shared
        let key = MotionCoverStore.artworkKey(track)
        func current() -> Bool {
            generation == dynamicArtworkGeneration && !Task.isCancelled && !token.isCancelled
        }
        func mount(_ url: URL, _ source: String) async {
            if source == "official" || source == "motion" { cancelLyricSegments() }
            await setAnimatedArtwork(video: url, source: source, key: key, cover: cover, generation: generation)
        }

        // Cache phase in priority order, one mount, no settle wait.
        if settings.motionCoverEnabled {
            if let url = MotionCoverStore.shared.cached(for: track) { await mount(url, "motion"); return }
            if let url = OfficialDynamicCoverStore.shared.cached(for: track) { await mount(url, "official"); return }
        }
        // Cached MV/lyric mounts instantly, then the official layer
        // still gets its chance below and upgrades in place.
        var mountedLowerLayer = false
        if settings.mvCoverEnabled, let url = FullMVStore.shared.cachedHighlight(for: track) {
            await mount(url, "mv"); mountedLowerLayer = true
        }
        if settings.lyricCoverEnabled, let lyrics = PlayerService.shared.lyrics,
           PlayerService.shared.currentTrack?.id == track.id {
            // A cached segment for the upcoming boundary can mount
            // in sync immediately; scheduling owns it from there.
            let position = lyricPosition()
            let length = LyricCoverRenderer.segmentSeconds
            var boundary = (position / length).rounded(.up) * length
            if boundary - position < 6 { boundary += length }
            if LyricCoverRenderer.cachedSegment(
                for: track, lyrics: lyrics.synchronizedLines,
                start: boundary, duration: length) != nil {
                startLyricSegments(track: track, cover: cover,
                                   generation: generation, token: token)
                mountedLowerLayer = true
            }
        }

        guard await CoverWorkGate.waitUntilSettled(token), current() else { return }

        // 1. Official motion: Apple -> NetEase -> QQ.
        if settings.motionCoverEnabled {
            if let url = await withTimeout(15, { await MotionCoverStore.shared.video(for: track, token: token) }) {
                guard current() else { return }; await mount(url, "motion"); return
            }
            guard current() else { return }
            if let url = await withTimeout(30, { await OfficialDynamicCoverStore.shared.video(for: track, token: token) }) {
                guard current() else { return }; await mount(url, "official"); return
            }
            guard current() else { return }
        }

        if mountedLowerLayer { return }
        // 2. Official MV: complete file in the player; the lock
        // screen can only take a local animated artwork file, so it
        // mounts the highlight segment (never pretend it is complete).
        if settings.mvCoverEnabled {
            _ = await withTimeout(60, { await FullMVStore.shared.fullVideo(for: track, token: token) })
            guard current() else { return }
            if let url = await withTimeout(45, { await FullMVStore.shared.highlightVideo(for: track, token: token) }) {
                guard current() else { return }; await mount(url, "mv"); return
            }
            guard current() else { return }
        }

        // 3. Animated lyric cover: segments rendered aligned to
        // the playback timeline and mounted at their boundaries
        // (the system loops animated artwork on its own clock, so
        // a fixed loop would drift off the song).
        if settings.lyricCoverEnabled,
           PlayerService.shared.currentTrack?.id == track.id {
            startLyricSegments(track: track, cover: cover,
                               generation: generation, token: token)
        }
    }


    // MARK: - Lyric-cover segment scheduling

    /// Lock-screen animated artwork loops on the system's clock and
    /// cannot be seeked, so lyric segments are rendered aligned to
    /// the song timeline, pre-rendered one ahead, and mounted at
    /// their exact boundary. Seek/pause/resume restarts scheduling
    /// from the new position. One render at a time through the
    /// shared heavy gate; the settle gate already passed before the
    /// first segment starts.
    private func startLyricSegments(track: Track, cover: UIImage,
                                    generation: Int, token: CoverWorkToken) {
        cancelLyricSegments()
        lyricContext = (track, cover, generation, token)
        lyricSegmentTask = Task { [weak self] in
            await self?.runLyricSegments(track: track, cover: cover,
                                         generation: generation, token: token)
        }
    }

    private func cancelLyricSegments() {
        lyricSegmentTask?.cancel()
        lyricSegmentTask = nil
        lyricSegmentToken?.cancel()
        lyricSegmentToken = nil
        lyricRestartTask?.cancel()
        lyricRestartTask = nil
    }

    /// Seek / pause / resume: restart segment scheduling from the
    /// new position, debounced so a seek's pause+resume pair (and
    /// scrubbing) renders once, not per event.
    private func scheduleLyricSegmentRestart() {
        guard let context = lyricContext else { return }
        lyricSegmentTask?.cancel()
        lyricSegmentToken?.cancel()
        lyricRestartTask?.cancel()
        lyricRestartTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self,
                  self.lyricContext?.generation == context.generation,
                  !self.suppressSystemCard,
                  SettingsManager.shared.lyricCoverEnabled else { return }
            self.startLyricSegments(track: context.track, cover: context.cover,
                                    generation: context.generation,
                                    token: context.token)
        }
    }

    private func lyricPosition() -> TimeInterval {
        (player?.livePlaybackTime ?? 0) + (player?.lyricsTimeOffset ?? 0)
    }

    private func runLyricSegments(track: Track, cover: UIImage,
                                  generation: Int,
                                  token: CoverWorkToken) async {
        let segmentLength = LyricCoverRenderer.segmentSeconds
        func current() -> Bool {
            generation == dynamicArtworkGeneration && !Task.isCancelled
                && !token.isCancelled && !suppressSystemCard
                && SettingsManager.shared.lyricCoverEnabled
                && currentTrack?.id == track.id
        }
        // First segment starts at a future boundary so rendering
        // time does not put it behind the song on mount.
        var segmentStart: TimeInterval?
        var mountedEnd: TimeInterval?
        while current() {
            guard let lyrics = PlayerService.shared.lyrics,
                  !lyrics.synchronizedLines.isEmpty else {
                // Lyrics may land after the cover layer is chosen.
                try? await Task.sleep(for: .seconds(1))
                continue
            }
            // Paused: leave the last mounted segment alone (the
            // system pauses animated artwork with playback) and
            // restart exact on resume via updateElapsed.
            guard player?.isPlaying == true else {
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            let position = lyricPosition()
            let start: TimeInterval
            if let segmentStart {
                start = segmentStart
            } else {
                // Next aligned boundary, at least ~6 s out so the
                // render can finish before it; otherwise the one
                // after.
                var boundary = (position / segmentLength).rounded(.up) * segmentLength
                if boundary - position < 6 { boundary += segmentLength }
                start = boundary
            }
            let duration = segmentLength
            let segmentToken = CoverWorkToken()
            lyricSegmentToken = segmentToken
            token.onCancel { segmentToken.cancel() }
            let url = await LyricCoverRenderer.renderSegment(
                for: track, cover: cover, lyrics: lyrics.synchronizedLines,
                token: segmentToken, start: start, duration: duration)
            guard current(), !segmentToken.isCancelled else { return }
            guard let url else {
                // Render failed/cancelled: brief backoff, retry from
                // a fresh boundary instead of spinning.
                segmentStart = nil
                try? await Task.sleep(for: .seconds(2))
                continue
            }
            // Wait for the boundary, watching for seek drift. The
            // previous segment (if any) keeps playing meanwhile.
            var drifted = false
            while current(), player?.isPlaying == true {
                let now = lyricPosition()
                if now >= start - 0.03 { break }
                if let mountedEnd, now > mountedEnd + 2 {
                    drifted = true
                    break
                }
                if now < start - segmentLength - 2 {
                    drifted = true
                    break
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
            guard current() else { return }
            let mountPosition = lyricPosition()
            if drifted || mountPosition > start + 0.75 {
                // Missed the boundary (seek, stall, slow render):
                // discard and schedule a fresh exact segment.
                segmentStart = nil
                mountedEnd = nil
                continue
            }
            if player?.isPlaying != true {
                segmentStart = nil
                continue
            }
            await setAnimatedArtwork(
                tall: url, square: nil,
                source: "lyric-\(Int((start * 1000).rounded()))",
                key: MotionCoverStore.artworkKey(track), cover: cover,
                generation: generation)
            mountedEnd = start + duration
            // Pre-render the next segment during this one.
            segmentStart = start + duration
        }
    }

    /// Races an operation against a deadline; nil on timeout. The
    /// operation itself is not cancelled into oblivion — stores keep
    /// their inflight work and cache the result.
    private func withTimeout<T>(_ seconds: Double,
                                _ operation: @escaping () async -> T?) async -> T? {
        // True race via unstructured tasks: a task group would wait for
        // a cancelled-but-uncooperative child, so the "timeout" never
        // actually fired
        // and the lock-screen mount could stall for the whole render.
        await withCheckedContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            func resume(_ value: T?) {
                lock.lock()
                let first = !resumed
                resumed = true
                lock.unlock()
                if first { continuation.resume(returning: value) }
            }
            Task { resume(await operation()) }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                resume(nil)
            }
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
            generation == dynamicArtworkGeneration && key == currentKey
                && !Task.isCancelled && !suppressSystemCard
        }
        guard stillCurrent() else { return }
        let keys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        let tallID = tall.map { "\(key)-\(source)-\($0.lastPathComponent)" }
        let squareID = square.map { "\(key)-\(source)-\($0.lastPathComponent)" }
        // Already mounted exactly this: no preview extraction, no
        // now-playing rewrite, no system artwork re-read.
        let tallDone = tall == nil
            || !keys.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork)
            || mountedArtworkIDs[MPNowPlayingInfoProperty3x4AnimatedArtwork] == tallID
        let squareDone = square == nil
            || !keys.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork)
            || mountedArtworkIDs[MPNowPlayingInfoProperty1x1AnimatedArtwork] == squareID
        if tallDone, squareDone { return }
        var changed = false
        if let tall, let tallID, !tallDone {
            let preview = await Self.previewImage(for: tall, fallback: cover)
            guard stillCurrent() else { return }
            info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = MPMediaItemAnimatedArtwork(
                artworkID: tallID,
                previewImageRequestHandler: { _ in preview },
                videoAssetFileURLRequestHandler: { _ in tall }
            )
            mountedArtworkIDs[MPNowPlayingInfoProperty3x4AnimatedArtwork] = tallID
            changed = true
        }
        if let square, let squareID, !squareDone {
            let preview = await Self.previewImage(for: square, fallback: cover)
            guard stillCurrent() else { return }
            info[MPNowPlayingInfoProperty1x1AnimatedArtwork] = MPMediaItemAnimatedArtwork(
                artworkID: squareID,
                previewImageRequestHandler: { _ in preview },
                videoAssetFileURLRequestHandler: { _ in square }
            )
            mountedArtworkIDs[MPNowPlayingInfoProperty1x1AnimatedArtwork] = squareID
            changed = true
        }
        if changed, stillCurrent() {
            if tall != nil,
               info[MPNowPlayingInfoProperty3x4AnimatedArtwork] != nil {
                hasTallAnimatedArtwork = true
            }
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }
    }

    /// Preview frames and aspect ratios by file identity, so
    /// re-mounting or upgrading layers does not re-decode frame
    /// zero from the same file every time.
    private static var previewCache: [String: UIImage] = [:]
    private static var aspectCache: [String: Double] = [:]

    private static func fileIdentity(_ url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return "\(url.path)|\(values?.fileSize ?? 0)|\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
    }

    private static func aspectRatio(of url: URL) async -> Double {
        let identity = fileIdentity(url)
        if let cached = aspectCache[identity] { return cached }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let size = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform) else { return 0.75 }
        let rect = CGRect(origin: .zero, size: size).applying(transform)
        guard rect.height > 0 else { return 0.75 }
        let ratio = Double(abs(rect.width) / abs(rect.height))
        if aspectCache.count > 64 { aspectCache.removeAll() }
        aspectCache[identity] = ratio
        return ratio
    }

    /// The preview must match the video's first frame, or the system can
    /// reject the animated artwork: extract frame zero from the file
    /// itself instead of handing over the square cover.
    private static func previewImage(for url: URL, fallback: UIImage) async -> UIImage {
        let identity = fileIdentity(url)
        if let cached = previewCache[identity] { return cached }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        // Bounded decode: the preview never needs more than the
        // 720-wide video frame itself.
        generator.maximumSize = CGSize(width: 720, height: 960)
        if let cgImage = try? await generator.image(at: .zero).image {
            let preview = UIImage(cgImage: cgImage)
            if previewCache.count > 24 { previewCache.removeAll() }
            previewCache[identity] = preview
            return preview
        }
        return boundedArtwork(fallback, maxSide: 720)
    }
    #endif

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        // Throttled: rewriting the whole nowPlayingInfo dictionary at
        // sample rate makes the system re-read (and can drop/reset) the
        // animated artwork. Write at most once a second, on rate change,
        // or on a seek jump; the system extrapolates between writes.
        // Never write an elapsed-only dictionary before metadata: that
        // would replace the system card with a blank one.
        guard !suppressSystemCard, currentKey != nil, !info.isEmpty else { return }
        let rateChanged = lastWrittenRate == nil || abs((lastWrittenRate ?? 0) - rate) > 0.001
        let elapsedDelta = lastWrittenElapsed.map { abs(elapsed - $0) } ?? .infinity
        // Wall-clock floor as well as elapsed delta: callers on a
        // fast tick (engine state, clock sampling) could otherwise
        // rewrite the whole dictionary — artwork included — many
        // times a second whenever elapsed jumped around. At most
        // one write per second, except a rate change (pause must
        // land at once) or a real seek jump.
        let wallDue = lastElapsedWriteDate.map {
            Date().timeIntervalSince($0) >= 0.95
        } ?? true
        let due = elapsedDelta >= 1.0 && wallDue
        let seekJump = elapsedDelta > 2.5
        guard rateChanged || due || seekJump else { return }
        #if os(iOS)
        if rateChanged || seekJump {
            scheduleLyricSegmentRestart()
        }
        #endif
        lastWrittenElapsed = elapsed
        lastWrittenRate = rate
        lastElapsedWriteDate = Date()
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        if rateChanged {
            MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
        }
    }

    func clear() {
#if os(iOS)
        cancelLyricSegments()
        lyricContext = nil
#endif
        CoverWorkGate.cancelCurrent()
        coverToken = nil
        dynamicArtworkGeneration += 1
        artworkTask?.cancel()
        artworkTask = nil
        currentKey = nil
        currentTrack = nil
        currentCover = nil
        hasTallAnimatedArtwork = false
        mountedArtworkIDs = [:]
        lastWrittenElapsed = nil
        lastWrittenRate = nil
        lastElapsedWriteDate = nil
        info = [:]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }
}
