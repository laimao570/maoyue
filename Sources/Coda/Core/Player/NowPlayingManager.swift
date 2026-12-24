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
    /// Artist name of the current track, restored whenever the
    /// system-card lyric line is not showing.
    private var baseArtist = ""
    /// What the artist row currently shows (lyric line or artist).
    private var displayedArtist = ""
    private var lyricLineTask: Task<Void, Never>?
    private var lastLyricLinePush: Date?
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
        // lock screen *instead of* previous/next track — a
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
        // System-card lyric line: toggling the switch or lyrics
        // arriving after metadata re-evaluates the artist row at once.
        settings.$lockScreenLyricArtistEnabled.dropFirst()
            .sink { [weak self] _ in self?.refreshSystemCardLyric(force: true) }
            .store(in: &playbackStateCancellables)
        player.$lyrics.dropFirst()
            .sink { [weak self] _ in self?.refreshSystemCardLyric(force: true) }
            .store(in: &playbackStateCancellables)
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
        if key == currentKey, !info.isEmpty {
            // Only write when a field really changed: rewriting the
            // whole dictionary for an identical report makes the
            // system re-read the artwork and can restart the
            // animated cover off the song timeline.
            baseArtist = track.artistNames
            var changed = false
            for (field, value) in [(MPMediaItemPropertyTitle, track.name),
                                   (MPMediaItemPropertyAlbumTitle, track.album.name)] {
                if info[field] as? String != value { info[field] = value; changed = true }
            }
            if info[MPMediaItemPropertyPlaybackDuration] as? TimeInterval != duration {
                info[MPMediaItemPropertyPlaybackDuration] = duration; changed = true
            }
            if changed { publishInfo() }
            refreshSystemCardLyric(force: true)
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
        baseArtist = track.artistNames
        displayedArtist = track.artistNames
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
            // 512px square static art for the system card. Larger
            // art (1024px) is what engaged the system's fullscreen
            // lock-screen presentation, which is not wanted: the
            // lock screen stays a normal card with square cover.
            var url = track.album.picUrl?.resizedImageURL(512)
            if url == nil {
                // No cover URL on the track: search one, like the player.
                let query = [track.name, track.artistNames]
                    .filter { !$0.isEmpty }.joined(separator: " ")
                if let result = try? await NeteaseAPI.search(query, type: .songs, limit: 6),
                   let match = result.songs?.first(where: { $0.name == track.name }) ?? result.songs?.first {
                    url = match.album.picUrl?.resizedImageURL(512)
                }
            }
            var cover: PlatformImage?
            if let url {
                let apply: ImageCache.CachedImageHandler = { [weak self] image in
                    guard let self, !Task.isCancelled, generation == self.dynamicArtworkGeneration
                    else { return }
                    self.currentCover = image
                    let bounded = Self.boundedArtwork(image, maxSide: 512)
                    let artwork = MPMediaItemArtwork(boundsSize: bounded.size) { _ in bounded }
                    self.info[MPMediaItemPropertyArtwork] = artwork
                    self.publishInfo()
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
                    let bounded = Self.boundedArtwork(cover, maxSide: 512)
                    info[MPMediaItemPropertyArtwork] =
                        MPMediaItemArtwork(boundsSize: bounded.size) { _ in bounded }
                    publishInfo()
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
        let size = CGSize(width: 512, height: 512)
        return UIGraphicsImageRenderer(size: size).image { context in
            UIColor(red: 0x1A / 255, green: 0x6E / 255, blue: 0xE0 / 255, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let note = UIImage(systemName: "music.note",
                               withConfiguration: UIImage.SymbolConfiguration(pointSize: 210, weight: .semibold))?
                .withTintColor(.white, renderingMode: .alwaysOriginal)
            note?.draw(in: CGRect(x: 151, y: 151, width: 210, height: 210))
        }
    }

    /// Lock-screen dynamic cover (iOS 26+): a square animated video
    /// on the 1x1 key inside the normal system card — never the
    /// tall key, never fullscreen. Only three layers exist:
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
            if boundary - position < 3 { boundary += length }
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
                && !token.isCancelled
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
                // Next aligned boundary, at least ~3 s out so the
                // render can finish before it; otherwise the one
                // after.
                var boundary = (position / segmentLength).rounded(.up) * segmentLength
                if boundary - position < 3 { boundary += segmentLength }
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
            // Pre-extract the preview frame while waiting: doing it
            // after the boundary (the old order) mounted every
            // segment late by the decode time, so the lyric cover
            // ran behind the song and jumped at each boundary.
            _ = await Self.previewImage(for: url, fallback: cover)
            // Wait for the boundary, watching for seek drift. The
            // previous segment (if any) keeps playing meanwhile.
            // Poll tightens near the boundary so the mount lands
            // within a frame or two of it, not up to 200 ms late.
            var drifted = false
            while current(), player?.isPlaying == true {
                let now = lyricPosition()
                if now >= start - 0.02 { break }
                if let mountedEnd, now > mountedEnd + 2 {
                    drifted = true
                    break
                }
                if now < start - segmentLength - 2 {
                    drifted = true
                    break
                }
                let remaining = start - now
                try? await Task.sleep(for: .milliseconds(remaining > 1 ? 200 : 20))
            }
            guard current() else { return }
            let mountPosition = lyricPosition()
            if drifted || mountPosition > start + 0.25 {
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
                square: url,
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

    /// Mounts one video as square animated artwork on the 1x1 key
    /// only. The tall key is never used: it is what turned the lock
    /// screen into a fullscreen cover page. A tall official/MV
    /// video is centre-cropped to a cached square file first; the
    /// player page keeps using the original tall video untouched.
    private func setAnimatedArtwork(video: URL, source: String, key: String, cover: UIImage, generation: Int) async {
        let ratio = await Self.aspectRatio(of: video)
        if ratio >= 0.9 && ratio <= 1.1 {
            await setAnimatedArtwork(square: video, source: source, key: key, cover: cover, generation: generation)
        } else if let square = await Self.squareVersion(of: video) {
            await setAnimatedArtwork(square: square, source: source, key: key, cover: cover, generation: generation)
        }
        // Crop failed: leave the static square cover rather than
        // mounting a tall video that would go fullscreen.
    }

    private func setAnimatedArtwork(square: URL, source: String,
                                    key: String, cover: UIImage, generation: Int) async {
        guard #available(iOS 26, *) else { return }
        func stillCurrent() -> Bool {
            generation == dynamicArtworkGeneration && key == currentKey
                && !Task.isCancelled
        }
        guard stillCurrent() else { return }
        let artworkKey = MPNowPlayingInfoProperty1x1AnimatedArtwork
        guard MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys.contains(artworkKey)
        else { return }
        let artworkID = "\(key)-\(source)-\(square.lastPathComponent)"
        // Already mounted exactly this: no preview extraction, no
        // now-playing rewrite, no system artwork re-read.
        if mountedArtworkIDs[artworkKey] == artworkID { return }
        let preview = await Self.previewImage(for: square, fallback: cover)
        guard stillCurrent() else { return }
        info[artworkKey] = MPMediaItemAnimatedArtwork(
            artworkID: artworkID,
            previewImageRequestHandler: { _ in preview },
            videoAssetFileURLRequestHandler: { _ in square }
        )
        mountedArtworkIDs[artworkKey] = artworkID
        publishInfo()
    }

    /// Centre-cropped square copy of a tall/wide video, cached by
    /// file identity so each official cover is cropped once.
    private static func squareVersion(of url: URL) async -> URL? {
        let identity = fileIdentity(url)
        var hash: UInt64 = 1469598103934665603
        for byte in identity.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("square-artwork", isDirectory: true)
        let output = directory.appendingPathComponent("square-\(String(hash, radix: 16)).mp4")
        if FileManager.default.fileExists(atPath: output.path) { return output }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let naturalSize = try? await track.load(.naturalSize),
              let preferred = try? await track.load(.preferredTransform),
              let duration = try? await asset.load(.duration),
              duration.seconds > 0 else { return nil }
        let displayRect = CGRect(origin: .zero, size: naturalSize).applying(preferred)
        let displayWidth = abs(displayRect.width)
        let displayHeight = abs(displayRect.height)
        guard displayWidth > 0, displayHeight > 0 else { return nil }
        let side = min(720, min(displayWidth, displayHeight))
        let scale = side / min(displayWidth, displayHeight)
        let composition = AVMutableComposition()
        guard let compositionTrack = composition.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return nil }
        do {
            try compositionTrack.insertTimeRange(
                CMTimeRange(start: .zero, duration: duration), of: track, at: .zero)
        } catch { return nil }
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: compositionTrack)
        // Display space first (preferred transform), then scale to
        // fill the square and centre: the overflow is cropped.
        let transform = preferred
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(
                translationX: (side - displayWidth * scale) / 2
                    - displayRect.origin.x * scale,
                y: (side - displayHeight * scale) / 2
                    - displayRect.origin.y * scale))
        layer.setTransform(transform, at: .zero)
        instruction.layerInstructions = [layer]
        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = CGSize(width: side, height: side)
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        videoComposition.instructions = [instruction]
        guard let exporter = AVAssetExportSession(
            asset: composition, presetName: AVAssetExportPresetHighestQuality)
        else { return nil }
        exporter.videoComposition = videoComposition
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(output.lastPathComponent).tmp.mp4")
        try? FileManager.default.removeItem(at: temporary)
        exporter.outputURL = temporary
        exporter.outputFileType = .mp4
        await withCheckedContinuation { continuation in
            exporter.exportAsynchronously { continuation.resume() }
        }
        guard exporter.status == .completed else {
            try? FileManager.default.removeItem(at: temporary)
            return nil
        }
        do {
            try FileManager.default.moveItem(at: temporary, to: output)
            return output
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            return nil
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
        generator.maximumSize = CGSize(width: 720, height: 720)
        if let cgImage = try? await generator.image(at: .zero).image {
            let preview = UIImage(cgImage: cgImage)
            if previewCache.count > 24 { previewCache.removeAll() }
            previewCache[identity] = preview
            return preview
        }
        return boundedArtwork(fallback, maxSide: 720)
    }
    #endif

    /// Writes the info dictionary with elapsed/rate stamped fresh
    /// from the player. Every write goes through here: a write
    /// carrying a stale elapsed makes the system card's progress
    /// (and the animated artwork clock) jump backwards.
    private func publishInfo() {
        guard currentKey != nil, !info.isEmpty else { return }
        if let player {
            let elapsed = player.livePlaybackTime
            let rate = player.isPlaying ? 1.0 : 0.0
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
            info[MPNowPlayingInfoPropertyPlaybackRate] = rate
            lastWrittenElapsed = elapsed
            lastWrittenRate = rate
            lastElapsedWriteDate = Date()
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: - System-card lyric line (artist row)

    /// Current lyric line in the artist row, title untouched;
    /// paused / no lyric / switch off restores the artist name.
    /// Borrowed idea from mihua17/Coda (see README thanks): push
    /// ~0.18 s early to compensate system paint latency, change
    /// only the text, and stamp fresh elapsed/rate so progress
    /// never snaps back. Debounced so rapid lines cannot spam
    /// whole-dictionary writes (which disturb the artwork).
    func refreshSystemCardLyric(force: Bool = false) {
        guard currentKey != nil, !info.isEmpty else { return }
        let target: String
        if SettingsManager.shared.lockScreenLyricArtistEnabled,
           player?.isPlaying == true,
           let lines = player?.lyrics?.synchronizedLines, !lines.isEmpty {
            let position = (player?.livePlaybackTime ?? 0)
                + (player?.lyricsTimeOffset ?? 0) + 0.18
            let line = lines.last { $0.time <= position }?.text
                .trimmingCharacters(in: .whitespacesAndNewlines)
            target = (line?.isEmpty == false) ? line! : baseArtist
        } else {
            target = baseArtist
        }
        ensureLyricLineTask()
        guard target != displayedArtist else { return }
        if !force, let last = lastLyricLinePush,
           Date().timeIntervalSince(last) < 0.3 { return }
        displayedArtist = target
        lastLyricLinePush = Date()
        info[MPMediaItemPropertyArtist] = target
        publishInfo()
    }

    /// Polls the lyric line while playing; the check itself is
    /// cheap and writes only on an actual line change.
    private func ensureLyricLineTask() {
        guard lyricLineTask == nil else { return }
        lyricLineTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, self.currentKey != nil else { break }
                if self.player?.isPlaying == true {
                    self.refreshSystemCardLyric()
                }
            }
            self?.lyricLineTask = nil
        }
    }

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        // No periodic writes: the system extrapolates progress from
        // the last elapsed+rate on its own. Rewriting the whole
        // dictionary every second (the old behaviour) made the
        // system re-read the artwork each time and restarted /
        // re-synced the animated lyric cover off the song timeline
        // — the visible jumping. Write only on a rate change
        // (pause/resume must land at once) or a real seek jump.
        guard currentKey != nil, !info.isEmpty else { return }
        let rateChanged = lastWrittenRate == nil || abs((lastWrittenRate ?? 0) - rate) > 0.001
        let elapsedDelta = lastWrittenElapsed.map { abs(elapsed - $0) } ?? .infinity
        // Expected position if playback simply continued: a seek is
        // a deviation from extrapolation, not merely elapsed time.
        var expectedDelta = elapsedDelta
        if let lastElapsed = lastWrittenElapsed, let lastRate = lastWrittenRate,
           let lastDate = lastElapsedWriteDate {
            let expected = lastElapsed + Date().timeIntervalSince(lastDate) * lastRate
            expectedDelta = abs(elapsed - expected)
        }
        let seekJump = expectedDelta > 2.5
        guard rateChanged || seekJump else { return }
        #if os(iOS)
        scheduleLyricSegmentRestart()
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
        refreshSystemCardLyric(force: true)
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
        lyricLineTask?.cancel()
        lyricLineTask = nil
        baseArtist = ""
        displayedArtist = ""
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
