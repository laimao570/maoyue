import AVFoundation
import Combine
#if os(iOS)
import CoreImage
import UIKit
#endif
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
        Publishers.Merge5(settings.$motionCoverEnabled.dropFirst(),
                          settings.$lyricCoverEnabled.dropFirst(),
                          settings.$showLyricsTranslation.dropFirst(),
                          settings.$lyricAmbienceEnabled.dropFirst(),
                          settings.$duetLyricsEnabled.dropFirst())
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
            // art (1024px) is what engaged the system's automatic
            // fullscreen lock-screen presentation; keeping the
            // static image small leaves expansion to a tap on the
            // cover (final presentation is iOS's call).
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

    /// Lock-screen dynamic cover (iOS 26+): animated video on
    /// the tall 3:4 key (the only key the iPhone lock screen
    /// honours; tap the cover to expand), plus the square 1x1
    /// key where the platform supports it. Only two lock layers:
    /// 1. official motion (Apple -> NetEase -> QQ), 2. the original
    /// cover blurred/darkened with lyrics overlaid in the middle. The official
    /// MV layer is player-page only now, never on the lock screen.
    ///
    /// Two phases, shared with the player page through CoverWorkGate:
    /// 1. Cache phase (instant, no settle wait): the best cached
    ///    layer mounts in ONE now-playing write. Mounting layers in
    ///    succession made the system re-read the artwork repeatedly —
    ///    the double-card / ghost frames on track change.
    /// 2. Lyric layer starts at once on a cache miss (1.1.7) so a
    ///    song without official motion shows cover lyrics within
    ///    seconds; the official lookup still waits for the settle
    ///    window, runs in parallel, and upgrades in place. Renders
    ///    serialise through the heavy gate and cancel per frame /
    ///    per await when the song changes.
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
            if source == "official" || source == "motion" {
                cancelLyricSegments()
                // The official layer owns the lock screen now: a
                // later seek/pause restart must not resurrect the
                // lyric segments over it.
                lyricContext = nil
            }
            await setAnimatedArtwork(video: url, source: source, key: key, cover: cover, generation: generation)
        }

        // Both layers off: drop any animated artwork a previous
        // setting mounted, or its segment keeps looping forever.
        if !settings.motionCoverEnabled, !settings.lyricCoverEnabled {
            clearAnimatedArtwork()
            return
        }
        // Cache phase in priority order, one mount, no settle wait.
        if settings.motionCoverEnabled {
            if let url = MotionCoverStore.shared.cached(for: track) { await mount(url, "motion"); return }
            if let url = OfficialDynamicCoverStore.shared.cached(for: track) { await mount(url, "official"); return }
        }
        // Lyric layer first (1.1.7): with no cached official motion,
        // start cover-lyric segments immediately instead of after
        // the official lookups. Previously a song with no official
        // dynamic waited out settle + Apple 15 s + NetEase/QQ 30 s
        // before the lyric cover even began rendering — nearly
        // 50 s of plain static cover, indistinguishable from the
        // feature being absent. The official lookup below runs in
        // parallel and upgrades in place when it lands (mount
        // cancels the lyric segments); its failure leaves the
        // mounted lyric layer untouched. runLyricSegments polls
        // for lyrics, so late-arriving lyrics still mount.
        var mountedLowerLayer = false
        if settings.lyricCoverEnabled,
           PlayerService.shared.currentTrack?.id == track.id {
            startLyricSegments(track: track, cover: cover,
                               generation: generation, token: token)
            mountedLowerLayer = true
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
        // Lyric layer disabled and no official motion found: a
        // lyric segment mounted under the old setting must not
        // stay on the lock screen.
        if !settings.lyricCoverEnabled {
            clearAnimatedArtwork()
            return
        }
        // 2. Cover + lyrics: segments rendered aligned to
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
    /// shared heavy gate. Starts immediately on an official-cache
    /// miss (1.1.7); token cancellation stops it on track change.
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
            let settings = SettingsManager.shared
            let url = await LyricCoverRenderer.renderSegment(
                for: track, cover: cover, lyrics: lyrics.synchronizedLines,
                token: segmentToken, start: start, duration: duration,
                showTranslation: settings.showLyricsTranslation,
                ambience: settings.lyricAmbienceEnabled
                    ? LyricAmbience.derive(track: track,
                                           lyrics: lyrics.synchronizedLines)
                    : nil,
                duetSides: settings.duetLyricsEnabled
                    ? LyricDuetLayout.sides(
                        for: lyrics.synchronizedLines,
                        artists: track.artists.map(\.name))
                    : [:])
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
                video: url,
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

    /// Removes mounted animated artwork (both keys), leaving the
    /// static cover. Used when the settings no longer allow the
    /// layer that is currently mounted.
    private func clearAnimatedArtwork() {
        guard #available(iOS 26, *) else { return }
        let tallKey = MPNowPlayingInfoProperty3x4AnimatedArtwork
        let squareKey = MPNowPlayingInfoProperty1x1AnimatedArtwork
        guard info[tallKey] != nil || info[squareKey] != nil else { return }
        info[tallKey] = nil
        info[squareKey] = nil
        mountedArtworkIDs = [:]
        publishInfo()
    }

    /// Mounts one video as animated artwork on every key the
    /// platform supports. The iPhone lock screen only honours the
    /// tall 3:4 key (MPNowPlayingInfoProperty3x4AnimatedArtwork);
    /// the square 1x1 key is ignored there, which is why mounting
    /// square-only in 1.1.5 killed the lock-screen dynamic cover
    /// entirely. So the tall key is always mounted when supported,
    /// and the square key too when the platform lists it (the
    /// system picks the variant it wants). Tap-to-expand is the
    /// system's presentation; the static artwork stays a small
    /// 512px image so nothing here asks for auto-fullscreen.
    ///
    /// Asset aspect must match its key or the system ignores it:
    /// a native 3:4 video mounts as-is, anything else (square
    /// NetEase covers, wide MV highlights) is converted once to a
    /// cached 720x960 file — complete frame centred over a blurred
    /// fill of itself, never cropped, never stretched. Same for
    /// the square variant at 720x720.
    private func setAnimatedArtwork(video: URL, source: String, key: String, cover: UIImage, generation: Int) async {
        guard #available(iOS 26, *) else { return }
        func stillCurrent() -> Bool {
            generation == dynamicArtworkGeneration && key == currentKey
                && !Task.isCancelled
        }
        guard stillCurrent() else { return }
        let supported = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        let tallKey = MPNowPlayingInfoProperty3x4AnimatedArtwork
        let squareKey = MPNowPlayingInfoProperty1x1AnimatedArtwork
        guard supported.contains(tallKey) || supported.contains(squareKey)
        else { return }
        let ratio = await Self.aspectRatio(of: video)
        var variants: [(key: String, url: URL, size: CGSize)] = []
        if supported.contains(tallKey) {
            let size = CGSize(width: 720, height: 960)
            if abs(ratio - 0.75) <= 0.06 {
                variants.append((tallKey, video, size))
            } else if let tall = await Self.convertedVersion(of: video, targetSize: size) {
                variants.append((tallKey, tall, size))
            }
        }
        guard stillCurrent() else { return }
        if supported.contains(squareKey) {
            let size = CGSize(width: 720, height: 720)
            if abs(ratio - 1) <= 0.06 {
                variants.append((squareKey, video, size))
            } else if let square = await Self.convertedVersion(of: video, targetSize: size) {
                variants.append((squareKey, square, size))
            }
        }
        guard stillCurrent(), !variants.isEmpty else { return }
        var changed = false
        for variant in variants {
            let artworkID = "\(key)-\(source)-\(variant.url.lastPathComponent)"
            // Already mounted exactly this: no preview extraction,
            // no now-playing rewrite, no system artwork re-read.
            if mountedArtworkIDs[variant.key] == artworkID { continue }
            let preview = await Self.previewImage(
                for: variant.url, fallback: cover, targetSize: variant.size)
            guard stillCurrent() else { return }
            let url = variant.url
            info[variant.key] = MPMediaItemAnimatedArtwork(
                artworkID: artworkID,
                previewImageRequestHandler: { _ in preview },
                videoAssetFileURLRequestHandler: { _ in url }
            )
            mountedArtworkIDs[variant.key] = artworkID
            changed = true
        }
        if changed { publishInfo() }
    }

    /// Cached copy of `url` reframed to `targetSize`: the complete
    /// frame scaled to fit and centred over a blurred, darkened
    /// fill of itself. No content cropped, nothing stretched.
    /// Cached by file identity + target size so each cover is
    /// converted once; the v2 cache names keep 1.1.5's centre-crop
    /// square files from ever being reused here.
    private static func convertedVersion(of url: URL, targetSize: CGSize) async -> URL? {
        let identity = fileIdentity(url)
            + "|\(Int(targetSize.width))x\(Int(targetSize.height))"
        var hash: UInt64 = 1469598103934665603
        for byte in identity.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("artwork-v2", isDirectory: true)
        let output = directory.appendingPathComponent(
            "artwork-v2-\(Int(targetSize.width))x\(Int(targetSize.height))-\(String(hash, radix: 16)).mp4")
        if FileManager.default.fileExists(atPath: output.path) { return output }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let duration = try? await asset.load(.duration),
              duration.seconds > 0 else { return nil }
        let composition = AVMutableComposition()
        guard let compositionTrack = composition.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return nil }
        do {
            try compositionTrack.insertTimeRange(
                CMTimeRange(start: .zero, duration: duration), of: track, at: .zero)
        } catch { return nil }
        let videoComposition = AVMutableVideoComposition(asset: composition) { request in
            let source = request.sourceImage
            let extent = source.extent
            guard extent.width > 0, extent.height > 0,
                  extent.width.isFinite, extent.height.isFinite else {
                request.finish(with: source.cropped(
                    to: CGRect(origin: .zero, size: targetSize)), context: nil)
                return
            }
            // Normalise to origin zero, then: blurred fill behind
            // (scale to cover), complete frame in front (scale to
            // fit, centred).
            let frame = source.transformed(by: CGAffineTransform(
                translationX: -extent.origin.x, y: -extent.origin.y))
            let fillScale = max(targetSize.width / extent.width,
                                targetSize.height / extent.height)
            let background = frame
                .transformed(by: CGAffineTransform(scaleX: fillScale, y: fillScale)
                    .concatenating(CGAffineTransform(
                        translationX: (targetSize.width - extent.width * fillScale) / 2,
                        y: (targetSize.height - extent.height * fillScale) / 2)))
                .clampedToExtent()
                .applyingGaussianBlur(sigma: 36)
                .applyingFilter("CIColorControls", parameters: [
                    kCIInputBrightnessKey: -0.12,
                    kCIInputSaturationKey: 1.1,
                ])
                .cropped(to: CGRect(origin: .zero, size: targetSize))
            let fitScale = min(targetSize.width / extent.width,
                               targetSize.height / extent.height)
            let foreground = frame.transformed(
                by: CGAffineTransform(scaleX: fitScale, y: fitScale)
                    .concatenating(CGAffineTransform(
                        translationX: (targetSize.width - extent.width * fitScale) / 2,
                        y: (targetSize.height - extent.height * fitScale) / 2)))
            request.finish(with: foreground.composited(over: background)
                .cropped(to: CGRect(origin: .zero, size: targetSize)), context: nil)
        }
        videoComposition.renderSize = targetSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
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
    private static func previewImage(for url: URL, fallback: UIImage,
                                     targetSize: CGSize = CGSize(width: 720, height: 960)) async -> UIImage {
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
        // Fallback must still match the key's aspect or the
        // system can reject the artwork: cover-fill the static
        // cover into the target canvas.
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        return UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
            let scale = max(targetSize.width / max(fallback.size.width, 1),
                            targetSize.height / max(fallback.size.height, 1))
            let size = CGSize(width: fallback.size.width * scale,
                              height: fallback.size.height * scale)
            fallback.draw(in: CGRect(
                x: (targetSize.width - size.width) / 2,
                y: (targetSize.height - size.height) / 2,
                width: size.width, height: size.height))
        }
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
            if let index = lines.lastIndex(where: { $0.time <= position }) {
                let text = lines[index].text
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty {
                    target = baseArtist
                } else {
                    // Long lines split into segments shown in turn
                    // across the line's duration (1.1.7): the artist
                    // row does not scroll, so a long English line
                    // was truncated and its tail never appeared.
                    let end = index + 1 < lines.count
                        ? lines[index + 1].time : lines[index].time + 5
                    target = Self.artistRowSegment(
                        of: text,
                        progress: (position - lines[index].time)
                            / max(end - lines[index].time, 0.1))
                }
            } else {
                target = baseArtist
            }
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

    /// Segment of a long lyric line for the artist row. Width is
    /// estimated in units (CJK character = 2, other = 1); the row
    /// fits roughly 32 units (~32 Latin characters / ~16 CJK) at
    /// the system card's artist font. Longer lines split at word
    /// boundaries (spaces) near even width shares, falling back to
    /// character boundaries for spaceless text; `progress` is the
    /// fraction through the line's duration, so the tail shows in
    /// the second half. Short lines return unchanged.
    private static func artistRowSegment(of text: String,
                                         progress: Double) -> String {
        func width(of s: Substring) -> Int {
            s.reduce(0) { $0 + ($1.unicodeScalars.first.map {
                (0x2E80...0x9FFF).contains($0.value)
                    || (0xAC00...0xD7A3).contains($0.value)
                    || (0xF900...0xFAFF).contains($0.value)
                    || (0xFF00...0xFF60).contains($0.value)
            } == true ? 2 : 1) }
        }
        let total = width(of: text[...])
        let limit = 32
        guard total > limit else { return text }
        let segmentCount = (total + limit - 1) / limit
        var segments: [String] = []
        var rest = text[...]
        for index in 0..<segmentCount {
            if index == segmentCount - 1 {
                segments.append(String(rest))
                break
            }
            let share = width(of: rest) / (segmentCount - index)
            var cut = rest.startIndex
            var accumulated = 0
            var lastSpace: String.Index?
            while cut < rest.endIndex, accumulated < share {
                if rest[cut] == " " { lastSpace = cut }
                accumulated += width(of: rest[cut...cut])
                cut = rest.index(after: cut)
            }
            // A space far before the share would leave an
            // oversized tail segment that truncates again; only
            // take the word boundary when it is reasonably near.
            let boundary = lastSpace.flatMap {
                width(of: rest[..<$0]) >= share / 2 ? $0 : nil
            } ?? cut
            segments.append(String(rest[..<boundary])
                .trimmingCharacters(in: .whitespaces))
            rest = rest[boundary...].drop(while: { $0 == " " })
        }
        let clamped = min(max(progress, 0), 0.999)
        return segments[min(Int(clamped * Double(segmentCount)),
                            segments.count - 1)]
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

    /// Re-asserts this app as the Now Playing owner: rewrites the
    /// full info dictionary and playback state. The system media
    /// Dynamic Island / lock-screen card belong to whichever app
    /// most recently claimed Now Playing; if another app played
    /// (or a stale session lingered) while 猫乐 was paused, tapping
    /// the island opens that app instead. Rewriting on resume,
    /// pause and foreground return keeps the island pointed at
    /// 猫乐. (1.1.5 removed the Live Activity island; what remains
    /// is the system media island, whose tap target iOS decides
    /// from Now Playing ownership — there is no URL to configure.)
    func reassertOwnership(elapsed: TimeInterval, rate: Double) {
        guard currentKey != nil, !info.isEmpty else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        lastWrittenElapsed = elapsed
        lastWrittenRate = rate
        lastElapsedWriteDate = Date()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState =
            rate > 0 ? .playing : .paused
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
