import AVFoundation
import Combine
#if os(iOS)
import CoreImage
import UIKit
#endif
import Foundation
import MediaPlayer
import os

/// System Now Playing integration: media keys, Control Center, lock-screen metadata.
@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private nonisolated static let log = Logger(subsystem: "com.maoyue.app",
                                    category: "now-playing")

    /// Last lock-screen animated-artwork outcome, persisted so the
    /// settings diagnostic can show it after the fact: on device
    /// there is no console, and "no lyric cover" alone cannot tell
    /// a missing mount from a system-side ignore.
    nonisolated static var lastLockDiagnostic: String {
        get { UserDefaults.standard.string(forKey: "nowPlaying.lockDiagnostic") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "nowPlaying.lockDiagnostic") }
    }

    private nonisolated static func recordLockDiagnostic(_ text: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        lastLockDiagnostic = "\(formatter.string(from: Date())) 锁屏：\(text)"
        log.info("\(text, privacy: .public)")
    }

    // MARK: - Animated-artwork diagnostics (device-localisable)
    //
    // "Mounted" in our code only means we wrote nowPlayingInfo;
    // the system may never request the handlers (it only does
    // while someone is viewing the artwork), may reject the
    // file, or may fall back to the static cover for device
    // conditions (Reduce Motion / low power / thermal). These
    // counters separate those cases on device: supported keys,
    // how often the system actually requested preview/video
    // (and at what size, and whether the file still existed),
    // the last mounted file's size/duration/codec, and every
    // nowPlayingInfo write by reason (whole-dictionary rewrites
    // are the churn that can interrupt artwork loading).
    private nonisolated static let diagnosticLock = NSLock()
    private nonisolated(unsafe) static var previewRequestCount = 0
    private nonisolated(unsafe) static var videoRequestCount = 0
    private nonisolated(unsafe) static var lastHandlerRequest = "系统尚未请求过预览/视频"
    private nonisolated(unsafe) static var lastMountDescription = "尚未挂载动态封面"
    private nonisolated(unsafe) static var publishCounts: [String: Int] = [:]
    private nonisolated(unsafe) static var segmentRenderCount = 0
    private nonisolated(unsafe) static var segmentMountCount = 0
    private nonisolated(unsafe) static var segmentFailureCount = 0
    private nonisolated(unsafe) static var lastSegmentEvent = "分段尚未推进"

    nonisolated static func noteSegmentEvent(_ text: String,
                                             render: Bool = false,
                                             mounted: Bool = false,
                                             failed: Bool = false) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        diagnosticLock.lock()
        if render { segmentRenderCount += 1 }
        if mounted { segmentMountCount += 1 }
        if failed { segmentFailureCount += 1 }
        lastSegmentEvent = "\(formatter.string(from: Date())) \(text)"
        diagnosticLock.unlock()
    }
    private nonisolated(unsafe) static var recentPublishes: [String] = []

    nonisolated static func notePublish(reason: String) {
        diagnosticLock.lock()
        publishCounts[reason, default: 0] += 1
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        recentPublishes.append("\(formatter.string(from: Date())) \(reason)")
        if recentPublishes.count > 8 { recentPublishes.removeFirst() }
        diagnosticLock.unlock()
    }

    private nonisolated static func noteHandlerRequest(
        kind: String, artworkID: String, size: CGSize, file: URL?) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        var fileText = ""
        if let file {
            let bytes = (try? FileManager.default
                .attributesOfItem(atPath: file.path)[.size] as? NSNumber)?
                .int64Value ?? -1
            fileText = bytes >= 0
                ? "，文件 \(bytes / 1024)KB 存在"
                : "，文件已不存在（\(file.lastPathComponent)）"
        }
        diagnosticLock.lock()
        if kind == "预览" { previewRequestCount += 1 } else { videoRequestCount += 1 }
        // Size comes from the system handler; clamp before
        // Int(...) so a non-finite/huge value cannot trap.
        func dimension(_ value: CGFloat) -> Int {
            value.isFinite ? Int(min(max(value, 0), 100_000)) : 0
        }
        lastHandlerRequest = "\(formatter.string(from: Date())) 系统请求\(kind)"
            + " \(dimension(size.width))x\(dimension(size.height)) id=\(artworkID)\(fileText)"
        diagnosticLock.unlock()
        log.info("animated artwork \(kind, privacy: .public) requested id=\(artworkID, privacy: .public)")
    }

    private nonisolated static func noteMount(_ text: String) {
        diagnosticLock.lock()
        lastMountDescription = text
        diagnosticLock.unlock()
    }

    /// Live snapshot for the settings diagnostic rows, read at
    /// display time. Handler counts are per app launch.
    nonisolated static func lockArtworkSnapshot() -> String {
        diagnosticLock.lock()
        let preview = previewRequestCount
        let video = videoRequestCount
        let handler = lastHandlerRequest
        let mount = lastMountDescription
        let counts = publishCounts
            .sorted { $0.value > $1.value }
            .map { "\($0.key)×\($0.value)" }
            .joined(separator: " ")
        let recent = recentPublishes.joined(separator: "；")
        let segmentLine = "分段推进：渲染×\(segmentRenderCount) "
            + "挂载×\(segmentMountCount) 失败×\(segmentFailureCount)；"
            + lastSegmentEvent
        diagnosticLock.unlock()
        var lines = [segmentLine, "挂载：\(mount)",
                     "系统请求：预览×\(preview) 视频×\(video)；\(handler)",
                     "nowPlayingInfo 写入：\(counts.isEmpty ? "无" : counts)"
                        + (recent.isEmpty ? "" : "；最近：\(recent)")]
        #if os(iOS)
        if #available(iOS 26, *) {
            let supported = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
            var keys: [String] = []
            if supported.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork) { keys.append("3x4") }
            if supported.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork) { keys.append("1x1") }
            lines.insert("系统支持的动态封面键：\(keys.isEmpty ? "无" : keys.joined(separator: "+"))"
                            + "（共 \(supported.count) 个）", at: 0)
        } else {
            lines.insert("系统低于 iOS 26，无动态封面键", at: 0)
        }
        let thermal: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "正常"
        case .fair: thermal = "略高"
        case .serious: thermal = "高（系统可能只显示预览图）"
        case .critical: thermal = "严重（系统可能只显示预览图）"
        @unknown default: thermal = "未知"
        }
        lines.append("设备条件：减少动态效果 \(UIAccessibility.isReduceMotionEnabled ? "开（系统只显示预览图）" : "关")"
                        + "，低电量 \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "开（系统只显示预览图）" : "关")"
                        + "，温度 \(thermal)")
        #endif
        return lines.joined(separator: "\n")
    }

    /// Last Now Playing ownership claim outcome, persisted for the
    /// settings diagnostic: the media Dynamic Island belongs to
    /// whichever app the system considers primary, and on device
    /// there is no other way to see whether our claim even ran,
    /// whether the session is mixable (mixable apps are not
    /// eligible to become the Now Playing app), or whether
    /// another app's audio is still active.
    nonisolated static var lastOwnershipDiagnostic: String {
        get { UserDefaults.standard.string(forKey: "nowPlaying.ownershipDiagnostic") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "nowPlaying.ownershipDiagnostic") }
    }

    /// Live session snapshot for the diagnostic row, read at
    /// display time so it reflects the session as it is now,
    /// not as it was at the last claim.
    nonisolated static func ownershipSnapshot() -> String {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let mixable = session.categoryOptions.contains(.mixWithOthers)
        let state: String
        switch MPNowPlayingInfoCenter.default().playbackState {
        case .playing: state = "playing"
        case .paused: state = "paused"
        case .stopped: state = "stopped"
        case .interrupted: state = "interrupted"
        case .unknown: state = "unknown"
        @unknown default: state = "?"
        }
        return "类别 \(session.category.rawValue)"
            + "，混音 \(mixable ? "开（岛归属会被别的软件拿走）" : "关")"
            + "，其他音频 \(session.isOtherAudioPlaying ? "在播" : "无")"
            + "，playbackState \(state)"
        #else
        return ""
        #endif
    }

    nonisolated static func recordOwnershipDiagnostic(_ text: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        lastOwnershipDiagnostic =
            "\(formatter.string(from: Date())) \(text)；\(ownershipSnapshot())"
        log.info("ownership: \(text, privacy: .public)")
    }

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
    private var lastStaticArtworkIdentity = ""
    #if os(iOS)
    /// Lyric-cover scheduling (lock screen): segments first,
    /// whole song as a background upgrade. `lyricCoverTask` is
    /// the lyrics-wait orchestrator, then the segment pipeline;
    /// `lyricWholeTask` renders the whole song behind it at low
    /// priority and replaces the segments when it lands. An
    /// official-dynamic mount cancels both. `lyricMounted` /
    /// `lyricWholeState` are the two halves of the combined
    /// settings diagnostic (what is on screen now, and where
    /// the whole-song upgrade stands).
    private enum LyricMounted { case none, segment, whole }
    private enum LyricWholeState {
        case idle, rendering, mountingCached, upgraded, timedOut
        case failed(String), skippedTooLong
    }
    /// Whole-song background render budget. Past this the render
    /// is cancelled and the segments simply continue — the old
    /// design waited indefinitely behind the static cover.
    private static let lyricWholeTimeoutSeconds: TimeInterval = 60
    /// 洋洋定版（2026-12-25）：锁屏封面歌词列停用，不再渲染省电；
    /// 锁屏保留官方动态封面，没有官方动态时静态封面加歌手行歌词。
    /// 渲染代码保留但永不启动，官方动态链路不受影响。
    private var lockLyricCoverEnabled: Bool { false }
    private var lyricCoverTask: Task<Void, Never>?
    private var lyricSegmentToken: CoverWorkToken?
    private var lyricWholeTask: Task<Void, Never>?
    private var lyricWholeToken: CoverWorkToken?
    private var lyricRestartTask: Task<Void, Never>?
    private var lyricContext: (track: Track, cover: UIImage,
                               generation: Int, token: CoverWorkToken)?
    private var lyricWholeURL: URL?
    private var lyricMounted: LyricMounted = .none
    private var lyricWholeState: LyricWholeState = .idle
    private var lyricSegmentsRunning = false
    /// Bumped on every segment-pipeline spawn/cancel so a stale
    /// pipeline's completion cannot clear the running flag of
    /// the pipeline that replaced it (seek realign).
    private var lyricSegmentRunID = 0
    /// Last segment failure already written to the diagnostic,
    /// so a retry loop does not rewrite it every backoff.
    private var lastLyricSegmentFailure = ""
    /// Token-cancellation recovery (see scheduleTokenRecovery):
    /// the pending recovery and when the last one ran, so a stale
    /// surface repeatedly reporting an old track cannot spin it.
    private var tokenRecoveryTask: Task<Void, Never>?
    private var lastTokenRecovery: Date?
    #endif

    private init() {}

    private var remoteTargetsRegistered = false

    /// Single source of truth for the system card / Dynamic Island:
    /// the player's intent (`isPlaying`), never a transient engine
    /// rate. Seek, buffering and quality switches report rate 0
    /// while the song is still playing; publishing that flipped
    /// the island to a grey paused triangle while the player page
    /// showed pause (playing), and the artwork-mounted heartbeat /
    /// reassert throttles then never repaired it.
    private func desiredRate(passedRate: Double? = nil) -> Double {
        guard let player else { return passedRate ?? 0 }
        if !player.isPlaying { return 0 }
        if let passedRate, passedRate > 0 { return passedRate }
        return 1
    }

    private func ensureRemoteCommandsEnabled() {
        let center = MPRemoteCommandCenter.shared()
        for command in [center.playCommand, center.pauseCommand,
                        center.togglePlayPauseCommand, center.nextTrackCommand,
                        center.previousTrackCommand,
                        center.changePlaybackPositionCommand] {
            command.isEnabled = true
        }
    }

    /// Repair only on mismatch, so the heartbeat can call this
    /// without churning nowPlayingInfo / restarting artwork.
    private func syncPlaybackStateIfNeeded(reason: String) {
        guard currentKey != nil, !info.isEmpty, let player else { return }
        ensureRemoteCommandsEnabled()
        let desired: MPNowPlayingPlaybackState = player.isPlaying ? .playing : .paused
        let infoRate = info[MPNowPlayingInfoPropertyPlaybackRate] as? Double
        let rateOK = player.isPlaying ? (infoRate ?? 0) > 0 : (infoRate ?? 0) == 0
        if MPNowPlayingInfoCenter.default().playbackState != desired || !rateOK {
            publishInfo(reason: reason)
        }
    }

    func attach(to player: PlayerService) {
        self.player = player
        #if os(iOS)
        // Declare remote-control reception explicitly: mature
        // players (and Apple's sample) do this alongside the
        // command center; without it the system has one less
        // signal that this app is the actionable Now Playing app.
        UIApplication.shared.beginReceivingRemoteControlEvents()
        #endif
        playbackStateCancellables.removeAll()
        let center = MPRemoteCommandCenter.shared()
        // Explicitly enabled: a disabled command set can make iOS
        // treat another app as the actionable Now Playing owner.
        for command in [center.playCommand, center.pauseCommand,
                        center.togglePlayPauseCommand, center.nextTrackCommand,
                        center.previousTrackCommand,
                        center.changePlaybackPositionCommand] {
            command.isEnabled = true
        }

        // Re-attach must not stack handlers (a doubled toggle
        // handler pauses then resumes, looking like a dead button).
        if remoteTargetsRegistered {
            for command in [center.playCommand, center.pauseCommand,
                            center.togglePlayPauseCommand, center.nextTrackCommand,
                            center.previousTrackCommand,
                            center.changePlaybackPositionCommand,
                            center.likeCommand,
                            center.changeShuffleModeCommand,
                            center.changeRepeatModeCommand] {
                command.removeTarget(nil)
            }
        }
        remoteTargetsRegistered = true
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

        // Pause/resume/start anywhere in the app syncs the island
        // at once, even if that path forgot updateElapsed.
        player.$isPlaying
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.syncPlaybackStateIfNeeded(reason: "播放状态同步")
            }
            .store(in: &playbackStateCancellables)

        // Toggling a dynamic-cover switch re-applies to the current song
        // immediately instead of waiting for the next track.
        let settings = SettingsManager.shared
        Publishers.MergeMany([settings.$motionCoverEnabled.dropFirst(),
                              settings.$showLyricsTranslation.dropFirst(),
                              settings.$lyricAmbienceEnabled.dropFirst(),
                              settings.$duetLyricsEnabled.dropFirst(),
                              settings.$lockPosterEnabled.dropFirst()])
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
        cancelLyricCover()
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

#if os(iOS)
    /// The gate token for the still-current track was cancelled
    /// (a stale surface reported the previous track through
    /// `CoverWorkGate.noteTrack`, cancelling this song's token):
    /// re-apply the lock layer with a fresh token instead of
    /// leaving the static cover for the rest of the song. The
    /// delayed re-check makes the ordinary cases no-ops: a real
    /// track change has bumped the generation by then, and
    /// `clear()` has dropped the current track. Rate-limited so
    /// repeated stale reports cannot spin renders.
    private func scheduleTokenRecovery(generation: Int) {
        guard generation == dynamicArtworkGeneration,
              currentTrack != nil, currentCover != nil else { return }
        if let lastTokenRecovery,
           Date().timeIntervalSince(lastTokenRecovery) < 3 { return }
        tokenRecoveryTask?.cancel()
        tokenRecoveryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self,
                  generation == self.dynamicArtworkGeneration,
                  self.currentTrack != nil, self.currentCover != nil,
                  // Either token may have been replaced by a
                  // same-song metadata refresh meanwhile; the
                  // lyric context still holds the cancelled one
                  // its segments died with.
                  self.coverToken?.isCancelled == true
                    || self.lyricContext?.token.isCancelled == true
            else { return }
            self.lastTokenRecovery = Date()
            Self.recordLockDiagnostic("封面任务被旧歌曲报告取消，已重新挂载")
            self.reapplyDynamicArtwork()
        }
    }
#endif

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
            let oldBaseArtist = baseArtist
            baseArtist = track.artistNames
            var changed = false
            // Artist corrected for the same song while the row
            // shows the artist (not a lyric): refresh it now —
            // the lyric poll only runs while playing, so a
            // paused card kept the stale name indefinitely.
            if displayedArtist == oldBaseArtist, displayedArtist != baseArtist {
                displayedArtist = baseArtist
                info[MPMediaItemPropertyArtist] = baseArtist
                changed = true
            }
            for (field, value) in [(MPMediaItemPropertyTitle, track.name),
                                   (MPMediaItemPropertyAlbumTitle, track.album.name)] {
                if info[field] as? String != value { info[field] = value; changed = true }
            }
            if duration > 0,
               info[MPMediaItemPropertyPlaybackDuration] as? TimeInterval != duration {
                info[MPMediaItemPropertyPlaybackDuration] = duration; changed = true
            }
            if changed { publishInfo(reason: "元数据修正") }
            refreshSystemCardLyric(force: true)
            refreshLikeState()
            return
        }
#if os(iOS)
        cancelLyricCover()
        lyricContext = nil
#endif
        currentKey = key
        currentTrack = track
        currentCover = nil
        baseArtist = track.artistNames
        displayedArtist = track.artistNames
        mountedArtworkIDs = [:]
        lastStaticArtworkIdentity = ""
        lastHeartbeatPublish = nil
        lastReassert = nil
        lastWrittenElapsed = nil
        lastWrittenRate = nil
        lastElapsedWriteDate = nil
        info = [
            MPMediaItemPropertyTitle: track.name,
            MPMediaItemPropertyArtist: track.artistNames,
            MPMediaItemPropertyAlbumTitle: track.album.name,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
            MPNowPlayingInfoPropertyPlaybackRate: desiredRate(),
            // Declare the session as audio so system surfaces treat it as a
            // complete now-playing app (best-effort hardening for #36/#40).
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyIsLiveStream: false,
        ]
        // New track: info has no artwork keys, so writing it now clears
        // the previous track's static + animated artwork immediately.
        Self.notePublish(reason: "切歌元数据")
        ensureRemoteCommandsEnabled()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState =
            (player?.isPlaying ?? true) ? .playing : .paused
        lastWrittenElapsed = 0
        lastWrittenRate = desiredRate()
        lastElapsedWriteDate = Date()
        refreshLikeState()

        artworkTask?.cancel()
        dynamicArtworkGeneration += 1
        let generation = dynamicArtworkGeneration
        artworkTask = Task { [weak self] in
            guard let self else { return }
            #if os(iOS)
            Self.recordLockDiagnostic("已切歌，等待封面图后挂锁屏层")
            #endif
            // Fetch the cover large (1536px) for the framed
            // lock-screen layer below; the static artwork
            // published to the system card is still bounded to
            // 512px, because larger static art is what engaged
            // the system's automatic fullscreen presentation
            // (which then upscales and crops the square cover).
            var url = CoverFallbackResolver.ownCoverURLString(track)?.resizedImageURL(1536)
            if url == nil {
                // No cover on the track: complete it cross-platform,
                // strictly matched, like the player page.
                url = await CoverFallbackResolver.crossPlatformCoverURLString(for: track)?
                    .resizedImageURL(1536)
            }
            var cover: PlatformImage?
            if let url {
                let apply: ImageCache.CachedImageHandler = { [weak self] image in
                    guard let self, !Task.isCancelled, generation == self.dynamicArtworkGeneration
                    else { return }
                    self.currentCover = image
                    // ImageCache may report the same cover
                    // repeatedly (cached + fresh); each publish
                    // rewrites the whole dictionary and can
                    // restart animated-artwork loading. Publish
                    // once per cover, and not at all once an
                    // animated layer is mounted (its preview
                    // is what the lock screen shows).
                    let identity = "\(generation)|\(url.absoluteString)|\(Int(max(image.size.width, image.size.height)))"
                    guard identity != self.lastStaticArtworkIdentity
                    else { return }
                    self.lastStaticArtworkIdentity = identity
                    let bounded = Self.boundedArtwork(image, maxSide: 512)
                    let artwork = MPMediaItemArtwork(boundsSize: bounded.size) { _ in bounded }
                    self.info[MPMediaItemPropertyArtwork] = artwork
                    if self.mountedArtworkIDs.isEmpty {
                        self.publishInfo(reason: "静态封面")
                    }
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
                    publishInfo(reason: "静态封面兜底")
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

    /// Lock-screen dynamic cover (iOS 26+). 定版 (洋洋
    /// 2026-12-30): the official dynamic cover is the same
    /// cover on the lock screen and the player page, and it
    /// mounts on BOTH animated-artwork keys with the tall 3:4
    /// key primary — the iPhone lock screen only honours the
    /// 3:4 key and ignores a square-only mount, so the old
    /// "switch off = square only" rule silently killed the
    /// lock dynamic cover and left the static small cover for
    /// every song (the settings text already promised
    /// 官方动态不受影响）. The 锁屏大海报 switch (default off)
    /// owns only the framed-still poster layer: on mounts the
    /// framed complete cover as the auto-fullscreen poster,
    /// off mounts no framed layer and the lock screen keeps
    /// the small-cover presentation. Lock layers, best first:
    /// 1. official motion (Apple -> NetEase -> QQ),
    /// 2. framed poster (switch on) / static cover. iOS
    /// animated artwork only loops a short file on the
    /// system's own clock.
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
        // The shared gate token can be cancelled by a stale
        // surface reporting the previous track after this one
        // (player page still showing the old song at a crossfade
        // handover): that used to kill the lock layer for the
        // whole song with nothing restarting it. Recover instead.
        token.onCancel { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleTokenRecovery(generation: generation)
            }
        }
        /// True only when the variant the poster switch selects
        /// really mounted. The lyric layer is cancelled only then: an
        /// official file whose conversion/mount fails must not
        /// take the working lyric layer down with it and leave
        /// the static cover for the rest of the song. Cancelling
        /// also stops an in-flight whole-song lyric render.
        func mount(_ url: URL, _ source: String) async -> Bool {
            let mounted = await setAnimatedArtwork(
                video: url, source: source, key: key, cover: cover,
                generation: generation)
            if mounted, source == "official" || source == "motion" {
                cancelLyricCover()
                // This layer owns the lock screen now: a later
                // seek/resume realign must not resurrect the
                // lyric layer over it.
                lyricContext = nil
                Self.recordLockDiagnostic("官方动态已挂载（3:4主挂+1:1双挂，锁屏与播放页同一张）")
            }
            return mounted
        }

        // Both layers off: drop any animated artwork a previous
        // setting mounted, or its segment keeps looping forever.
        if !settings.motionCoverEnabled, !settings.lockPosterEnabled {
            Self.recordLockDiagnostic("官方动态关闭，锁屏静态小封面")
            clearAnimatedArtwork()
            return
        }
        // Cache phase in priority order, one mount, no settle wait.
        // A cached official file that fails to mount falls through
        // to the lyric layer instead of returning to a static cover.
        if settings.motionCoverEnabled {
            if let url = MotionCoverStore.shared.cached(for: track),
               await mount(url, "motion") { return }
            if let url = OfficialDynamicCoverStore.shared.cached(for: track),
               await mount(url, "official") { return }
            guard current() else { return }
        }
        // No cached official mounted. With the poster switch
        // off, strip any tall layer a previous state left
        // (framed still from switch-on) before the lookup, so
        // the lock screen cannot stay an auto-fullscreen
        // poster while waiting; an official hit below re-mounts
        // the tall key as part of its double mount.
        if !settings.lockPosterEnabled {
            removeTallAnimatedArtwork()
        }
        // 锁屏大海报开关开：先挂装裱竖版循环，官方动态查到
        // 后照常升级替换；开关关则不挂（见下）。
        var mountedPoster = false
        if settings.lockPosterEnabled,
           let url = await Self.framedCoverVideo(cover: cover),
           current() {
            mountedPoster = await mount(url, "framed")
            if mountedPoster {
                Self.recordLockDiagnostic("锁屏大海报已挂载（开关开启）")
            }
        }
        // 开关关时不挂 framed-cover animated layer; the
        // official layers below still double-mount 3:4+1:1
        // (see setAnimatedArtwork) — that is the only mount
        // the iPhone lock screen honours, and the switch was
        // never meant to disable the official dynamic cover.
        // Lyric layer first (1.1.7): with no cached official motion,
        // start the lyric cover immediately instead of after the
        // official lookups. Previously a song with no official
        // dynamic waited out settle + Apple 15 s + NetEase/QQ 30 s
        // before the lyric cover even began — nearly 50 s of plain
        // static cover, indistinguishable from the feature being
        // absent. Inside the lyric layer the first segment mounts
        // as soon as lyrics arrive and the whole song renders
        // behind it as an upgrade. The official lookup below runs
        // in parallel and upgrades in place when it lands (mount
        // cancels both lyric tasks); its failure leaves the lyric
        // layer untouched. The lyric layer polls for lyrics, so
        // late-arriving lyrics still mount.
        var mountedLowerLayer = false
        if lockLyricCoverEnabled {
            // Not gated on PlayerService's current id: during a
            // crossfade/preload handover it can lag this track,
            // and the old gate silently skipped the lyric layer
            // for the whole song. The orchestrator waits for
            // the id to match before reading lyrics (they
            // belong to the player's track) and says so in the
            // diagnostic while it waits.
            startLyricCover(track: track, cover: cover,
                               generation: generation, token: token)
            mountedLowerLayer = true
        }

        guard await CoverWorkGate.waitUntilSettled(token), current() else { return }


        // 1. Official motion: Apple -> NetEase -> QQ. A found file
        // that fails to mount does not end the chain: the lyric layer below stays the lock screen
        // instead of the static cover.
        if settings.motionCoverEnabled {
            if let url = await withTimeout(15, { await MotionCoverStore.shared.video(for: track, token: token) }) {
                guard current() else { return }
                if await mount(url, "motion") { return }
            }
            guard current() else { return }
            if let url = await withTimeout(30, { await OfficialDynamicCoverStore.shared.video(for: track, token: token) }) {
                guard current() else { return }
                if await mount(url, "official") { return }
            }
            guard current() else { return }
        }


        if mountedLowerLayer { return }
        // No official motion. 锁屏大海报开：装裱循环留作大海报；
        // 关：keep the 512px static artwork (small cover, tap to
        // expand), do not mount a framed still loop — that
        // induced automatic fullscreen.
        if settings.lockPosterEnabled {
            if !mountedPoster,
               let url = await Self.framedCoverVideo(cover: cover),
               current() {
                _ = await mount(url, "framed")
            }
            return
        }
        if !lockLyricCoverEnabled {
            // Nothing dynamic for this song (no official motion):
            // drop any animated layer a previous state mounted so
            // the lock screen cannot keep looping another song's.
            if !mountedPoster { clearAnimatedArtwork() }
            Self.recordLockDiagnostic("无官方动态，锁屏静态小封面（不自动全屏）")
            return
        }
        // 2. Cover + lyrics: first segment mounts as soon as it
        // renders, whole song upgrades behind it (the system
        // loops animated artwork on its own clock from frame
        // zero, so alignment is chosen at mount time by trimming).
        if lockLyricCoverEnabled {
            startLyricCover(track: track, cover: cover,
                               generation: generation, token: token)
        }
    }


    // MARK: - Lyric-cover scheduling (segments; whole only if <30 s)

    /// Lock-screen animated artwork plays from frame zero on the
    /// system's clock and cannot be seeked, so alignment is
    /// chosen at mount time. Segments: the first 8 s segment
    /// renders the moment lyrics arrive, starting at the
    /// current position, and mounts as soon as it lands — a
    /// segment that lands late is trimmed to the current
    /// position + 0.6 s and mounted, never discarded
    /// (discarding late segments is what livelocked the old
    /// pipeline into a whole song of static cover). Later
    /// segments run 20 s (inside the system's preferred <30 s
    /// loop, fewer artworkID changes). A whole-song file
    /// mounts only when its trimmed remainder fits that
    /// preference; the old unconditional whole upgrade could
    /// cancel working segments behind a minutes-long file the
    /// system silently ignores. An official-dynamic mount
    /// cancels both tasks. Starts immediately on an
    /// official-cache miss; token cancellation stops everything
    /// on track change.
    ///
    /// Combined diagnostic in the existing settings row: what
    /// is mounted now (none/segment/whole) plus where the
    /// whole-song upgrade stands (rendering/upgraded/timeout/
    /// failure reason), instead of one overwriting the other.
    private func recordLyricDiagnostic(note: String? = nil) {
        let mountedText: String
        switch lyricMounted {
        case .none: mountedText = "暂无（静态封面）"
        case .segment: mountedText = "分段"
        case .whole: mountedText = "整首"
        }
        let wholeText: String
        switch lyricWholeState {
        case .idle: wholeText = "未开始"
        case .rendering: wholeText = "后台渲染中"
        case .mountingCached: wholeText = "缓存命中挂载中"
        case .upgraded: wholeText = "已升级挂载"
        case .timedOut:
            wholeText = "渲染超时（\(Int(Self.lyricWholeTimeoutSeconds))s）已取消，继续分段"
        case .failed(let reason):
            wholeText = "失败（\(reason)），继续分段"
        case .skippedTooLong: wholeText = "整首超系统偏好时长不挂载，分段模式"
        }
        Self.recordLockDiagnostic(
            "封面歌词当前挂载：\(mountedText)；整首：\(wholeText)"
                + (note.map { "；\($0)" } ?? ""))
    }

    private func startLyricCover(track: Track, cover: UIImage,
                                 generation: Int, token: CoverWorkToken) {
        cancelLyricCover()
        lyricContext = (track, cover, generation, token)
        recordLyricDiagnostic(note: "等待歌词，歌词一到分段先行")
        lyricCoverTask = Task { [weak self] in
            await self?.runLyricCover(track: track, cover: cover,
                                      generation: generation, token: token)
        }
    }

    /// Stops only the segment pipeline (whole upgrade, or a
    /// seek/resume restart). The background whole render and
    /// the mounted artwork are untouched.
    private func cancelLyricSegments() {
        lyricSegmentRunID += 1
        lyricSegmentsRunning = false
        lyricCoverTask?.cancel()
        lyricCoverTask = nil
        lyricSegmentToken?.cancel()
        lyricSegmentToken = nil
    }

    /// Stops the whole lyric layer: segment pipeline, background
    /// whole render, and any pending realign. Called on track
    /// change, settings toggle, clear, and official-dynamic
    /// mount (the official layer owns the lock screen then).
    private func cancelLyricCover() {
        cancelLyricSegments()
        lyricWholeTask?.cancel()
        lyricWholeTask = nil
        lyricWholeToken?.cancel()
        lyricWholeToken = nil
        lyricRestartTask?.cancel()
        lyricRestartTask = nil
        lyricWholeURL = nil
        lyricMounted = .none
        lyricWholeState = .idle
        lastLyricSegmentFailure = ""
    }

    private func startLyricSegments(track: Track, cover: UIImage,
                                    generation: Int, token: CoverWorkToken) {
        lyricSegmentRunID += 1
        let runID = lyricSegmentRunID
        lyricSegmentsRunning = true
        lyricCoverTask = Task { [weak self] in
            await self?.runLyricSegments(track: track, cover: cover,
                                         generation: generation, token: token)
            guard let self, self.lyricSegmentRunID == runID else { return }
            self.lyricSegmentsRunning = false
        }
    }

    /// Seek / resume realign, debounced so scrubbing restarts
    /// once. Whole upgraded: re-trim the whole file to the new
    /// position (trim failure falls back to segments). Segments
    /// running (whole still rendering, timed out, or failed):
    /// restart segment scheduling from the new position; the
    /// background whole render is not disturbed. Still waiting
    /// for lyrics: nothing to restart — the orchestrator starts
    /// the first segment at the then-current position.
    private func scheduleLyricCoverRealign() {
        guard let context = lyricContext else { return }
        if case .upgraded = lyricWholeState, let whole = lyricWholeURL {
            lyricRestartTask?.cancel()
            lyricRestartTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled, let self,
                      self.lyricContext?.generation == context.generation,
                      lockLyricCoverEnabled else { return }
                let result = await self.mountLyricWhole(
                    whole, track: context.track, cover: context.cover,
                    generation: context.generation, token: context.token)
                guard self.lyricContext?.generation == context.generation
                else { return }
                if result.mounted {
                    self.lyricMounted = .whole
                    self.recordLyricDiagnostic(note: "整首已重新对齐（\(result.detail)）")
                } else {
                    self.lyricWholeState = .failed(result.detail)
                    self.recordLyricDiagnostic(note: "整首重新对齐失败，切分段")
                    self.startLyricSegments(
                        track: context.track, cover: context.cover,
                        generation: context.generation, token: context.token)
                }
            }
            return
        }
        guard lyricSegmentsRunning else { return }
        cancelLyricSegments()
        lyricRestartTask?.cancel()
        lyricRestartTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self,
                  self.lyricContext?.generation == context.generation,
                  lockLyricCoverEnabled else { return }
            self.startLyricSegments(
                track: context.track, cover: context.cover,
                generation: context.generation, token: context.token)
        }
    }

    /// Orchestrator: waits for lyrics, then either mounts a
    /// cached whole file at once, runs segments only (very long
    /// song), or spawns the segment pipeline and the background
    /// whole render together.
    private func runLyricCover(track: Track, cover: UIImage,
                               generation: Int,
                               token: CoverWorkToken) async {
        func current() -> Bool {
            generation == dynamicArtworkGeneration && !Task.isCancelled
                && !token.isCancelled
                && lockLyricCoverEnabled
                && currentTrack?.id == track.id
        }
        var lyrics: [TimedLyricLine] = []
        var waitedSeconds = 0
        while current() {
            // Lyrics belong to the player's current track; only
            // read them once it is this track (crossfade and
            // preload handovers can lag the metadata).
            if PlayerService.shared.currentTrack?.id == track.id,
               let lines = PlayerService.shared.lyrics?.synchronizedLines,
               !lines.isEmpty {
                lyrics = lines
                break
            }
            waitedSeconds += 1
            if waitedSeconds % 10 == 0 {
                let matched = PlayerService.shared.currentTrack?.id == track.id
                let lineCount = PlayerService.shared.lyrics?
                    .synchronizedLines.count ?? 0
                recordLyricDiagnostic(
                    note: "等待歌词 \(waitedSeconds)s"
                        + "（播放器曲目\(matched ? "已匹配" : "未匹配本曲")"
                        + "，同步歌词 \(lineCount) 行）")
            }
            // Lyrics may land after the cover layer is chosen.
            try? await Task.sleep(for: .seconds(1))
        }
        guard current(), !lyrics.isEmpty else {
            if generation == dynamicArtworkGeneration {
                recordLyricDiagnostic(
                    note: "歌词层退出：\(token.isCancelled ? "封面任务被取消" : "开关关闭或曲目已变")")
            }
            return
        }
        let lastEnd = lyrics.map {
            LyricCoverTiming.lineEnd($0, next: nil)
        }.max() ?? 0
        // Render a few seconds past the end so the system loop
        // restart does not flash the first line before the next
        // track replaces this one.
        // A NaN/infinite track duration must not flow into the
        // render/cache-key math (Int conversions trap on it);
        // fall back to the lyrics' own end.
        let trackDuration = track.duration.isFinite ? track.duration : 0
        let safeLastEnd = lastEnd.isFinite ? min(max(lastEnd, 0), 86_400) : 0
        let duration = trackDuration > 0
            ? max(trackDuration, safeLastEnd) + 3
            : safeLastEnd + 5
        let settings = SettingsManager.shared
        let ambience = settings.lyricAmbienceEnabled
            ? LyricAmbience.derive(track: track, lyrics: lyrics) : nil
        let duetSides = settings.duetLyricsEnabled
            ? LyricDuetLayout.sides(for: lyrics,
                                    artists: track.artists.map(\.name))
            : [:]
        // Whole-song mount only when the trimmed remainder can
        // stay inside the system's preferred <30 s loop. A
        // minutes-long whole file that the system silently
        // ignores still reported "upgraded" here and cancelled
        // the working segments — static cover for the rest of
        // the song. Longer songs stay on segments (8 s first,
        // then 20 s), and no whole render burns CPU behind
        // them. Short songs keep the whole-file path.
        if duration > 31 {
            lyricWholeState = .skippedTooLong
            recordLyricDiagnostic(note: "首段渲染中")
            startLyricSegments(track: track, cover: cover,
                               generation: generation, token: token)
            return
        }
        if let cached = LyricCoverRenderer.cachedWhole(
            for: track, lyrics: lyrics, duration: duration,
            showTranslation: settings.showLyricsTranslation,
            ambience: ambience, duetSides: duetSides) {
            // Cache hit mounts at once; no segment phase needed.
            lyricWholeState = .mountingCached
            lyricWholeURL = cached
            recordLyricDiagnostic()
            let result = await mountLyricWhole(
                cached, track: track, cover: cover,
                generation: generation, token: token)
            guard current() else { return }
            if result.mounted {
                lyricWholeState = .upgraded
                lyricMounted = .whole
                recordLyricDiagnostic(note: result.detail)
            } else {
                lyricWholeState = .failed(result.detail)
                recordLyricDiagnostic(note: "首段渲染中")
                startLyricSegments(track: track, cover: cover,
                                   generation: generation, token: token)
            }
            return
        }
        // Segments first, whole behind them. Both spawn in the
        // same MainActor turn so a cancel can never land between
        // them and leave one running alone.
        lyricWholeState = .rendering
        recordLyricDiagnostic(note: "歌词已到，首段渲染中")
        startLyricSegments(track: track, cover: cover,
                           generation: generation, token: token)
        lyricWholeTask = Task { [weak self] in
            await self?.runLyricWholeBackground(
                track: track, cover: cover, generation: generation,
                token: token, lyrics: lyrics, duration: duration,
                showTranslation: settings.showLyricsTranslation,
                ambience: ambience, duetSides: duetSides)
        }
    }

    /// Background whole-song render with a hard timeout. On
    /// success the trimmed whole file replaces the segments; on
    /// timeout/failure the render is cancelled and the segments
    /// keep running — the lock screen never waits on this task.
    private func runLyricWholeBackground(
        track: Track, cover: UIImage, generation: Int,
        token: CoverWorkToken, lyrics: [TimedLyricLine],
        duration: TimeInterval, showTranslation: Bool,
        ambience: LyricAmbience?,
        duetSides: [String: LyricDuetSide]) async {
        func current() -> Bool {
            generation == dynamicArtworkGeneration && !Task.isCancelled
                && !token.isCancelled
                && lockLyricCoverEnabled
                && currentTrack?.id == track.id
        }
        let renderToken = CoverWorkToken()
        lyricWholeToken = renderToken
        token.onCancel { renderToken.cancel() }
        let fingerprint = LyricCoverRenderer.lyricsFingerprint(lyrics)
        let began = Date()
        let outcome = await withTimeout(Self.lyricWholeTimeoutSeconds) {
            await LyricCoverRenderer.renderWholeDetailed(
                for: track, cover: cover, lyrics: lyrics,
                token: renderToken, duration: duration,
                showTranslation: showTranslation,
                ambience: ambience, duetSides: duetSides)
        }
        guard let outcome else {
            // Timeout: cancel the render (its writer loop checks
            // the token per frame, including while paused behind
            // a segment render) and leave the segments running.
            renderToken.cancel()
            guard current() else { return }
            lyricWholeState = .timedOut
            recordLyricDiagnostic()
            return
        }
        guard current() else { return }
        let took = Int(Date().timeIntervalSince(began))
        switch outcome {
        case .cancelled:
            lyricWholeState = .failed("整首渲染被取消")
            recordLyricDiagnostic()
        case .failure(let reason):
            lyricWholeState = .failed(reason)
            recordLyricDiagnostic(note: "整首渲染 \(took)s 后失败")
        case .success(let whole):
            // Lyrics source changed while rendering: the segments
            // already show the new lyrics, so this file is stale
            // and must not upgrade over them.
            if let lines = PlayerService.shared.lyrics?.synchronizedLines,
               !lines.isEmpty,
               LyricCoverRenderer.lyricsFingerprint(lines) != fingerprint {
                lyricWholeState = .failed("歌词已更新，整首作废")
                recordLyricDiagnostic()
                return
            }
            lyricWholeURL = whole
            let result = await mountLyricWhole(
                whole, track: track, cover: cover,
                generation: generation, token: token)
            guard current() else { return }
            if result.mounted {
                lyricWholeState = .upgraded
                lyricMounted = .whole
                cancelLyricSegments()
                recordLyricDiagnostic(
                    note: "整首渲染 \(took)s，\(result.detail)")
            } else {
                lyricWholeState = .failed(result.detail)
                recordLyricDiagnostic(note: "整首渲染 \(took)s")
                if !lyricSegmentsRunning {
                    startLyricSegments(track: track, cover: cover,
                                       generation: generation, token: token)
                }
            }
        }
    }

    /// Mounts the whole-song lyric video aligned to the current
    /// position: passthrough-trimmed to current + 0.6 s while
    /// playing (mounting when the song reaches the trim point,
    /// so trim/preview latency does not lag the column), at the
    /// exact position while paused. A seek during the trim
    /// retries once from the fresh position. Returns whether it
    /// mounted plus a detail/failure reason for the diagnostic.
    private func mountLyricWhole(_ whole: URL, track: Track,
                                 cover: UIImage, generation: Int,
                                 token: CoverWorkToken)
        async -> (mounted: Bool, detail: String) {
        func current() -> Bool {
            generation == dynamicArtworkGeneration && !Task.isCancelled
                && !token.isCancelled
                && lockLyricCoverEnabled
                && currentTrack?.id == track.id
        }
        // Never mount a remainder beyond the system's
        // preferred <30 s loop (seek-back realign included):
        // a silently-ignored long file reads as "mounted" here
        // and strands the lock screen on the static cover.
        let wholeDuration = (try? await AVURLAsset(url: whole)
            .load(.duration).seconds) ?? 0
        for attempt in 0..<2 {
            let playing = player?.isPlaying == true
            let target = max(0, lyricPosition()) + (playing ? 0.6 : 0)
            if wholeDuration > 0, wholeDuration - target > 28 {
                return (false, "整首剩余 \(Int(wholeDuration - target))s 超系统偏好时长，不挂载")
            }
            let trimToken = CoverWorkToken()
            token.onCancel { trimToken.cancel() }
            let url: URL
            switch await LyricCoverRenderer.trimmedRemainingDetailed(
                of: whole, from: target, token: trimToken) {
            case .success(let trimmed):
                url = trimmed
            case .failure(let reason):
                return (false, "整首裁剪失败：\(reason)")
            case .cancelled:
                return (false, "整首裁剪被取消")
            }
            guard current() else { return (false, "整首挂载时歌曲已切换") }
            _ = await Self.previewImage(for: url)
            if playing, player?.isPlaying == true {
                let now = lyricPosition()
                // Seeked (or the trim ran long) while trimming:
                // re-trim from the fresh position once instead of
                // mounting a file aligned to where the song was.
                if attempt == 0, (now < target - 1.5 || now > target + 0.35) {
                    continue
                }
                let deadline = Date().addingTimeInterval(2)
                while lyricPosition() < target - 0.02, Date() < deadline,
                      current(), player?.isPlaying == true {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                if attempt == 0, lyricPosition() > target + 0.35 {
                    continue
                }
                // Still behind the target (buffering stall, pause
                // mid-wait): mount anyway — frame zero is at most
                // the 0.6 s lead ahead, and resume/seek re-aligns.
            }
            guard current() else { return (false, "整首挂载时歌曲已切换") }
            let mounted = await setAnimatedArtwork(
                video: url,
                source: "lyric-whole-\(Int((target * 1000).rounded()))",
                key: MotionCoverStore.artworkKey(track), cover: cover,
                generation: generation)
            return mounted
                ? (true, "对齐 \(Int(target))s 处挂载")
                : (false, "整首挂载未成功（系统键不支持或转换失败）")
        }
        return (false, "整首挂载时进度反复跳变")
    }

    private func lyricPosition() -> TimeInterval {
        (player?.livePlaybackTime ?? 0) + (player?.lyricsTimeOffset ?? 0)
    }

    private enum LyricSegmentMountResult {
        case mounted(note: String?)
        /// Position moved past/away from this segment: render a
        /// fresh segment from the current position at once.
        case retryImmediate
        case failed(String)
    }

    /// Segment pipeline: first segment from the current position
    /// the moment lyrics are available, then each next segment
    /// pre-renders during the current one and mounts at its
    /// boundary. A segment that lands late is trimmed to the
    /// current position and mounted (see mountLyricSegment),
    /// never discarded, so slow renders degrade to shorter
    /// segments instead of no lyric cover at all. Runs until
    /// the whole-song upgrade replaces it, the official layer
    /// mounts, or the track/settings change.
    private func runLyricSegments(track: Track, cover: UIImage,
                                  generation: Int,
                                  token: CoverWorkToken) async {
        func current() -> Bool {
            generation == dynamicArtworkGeneration && !Task.isCancelled
                && !token.isCancelled
                && lockLyricCoverEnabled
                && currentTrack?.id == track.id
        }
        var segmentStart: TimeInterval?
        var mountedAny = false
        while current() {
            if case .upgraded = lyricWholeState { return }
            guard PlayerService.shared.currentTrack?.id == track.id,
                  let lyrics = PlayerService.shared.lyrics,
                  !lyrics.synchronizedLines.isEmpty else {
                // Lyrics may land after the cover layer is chosen.
                try? await Task.sleep(for: .seconds(1))
                continue
            }
            // Paused with a segment already up: leave it alone
            // (the system pauses animated artwork with playback);
            // resume restarts scheduling exact via the realign
            // hook. Paused with nothing up yet still renders and
            // mounts the first segment at the paused position.
            guard player?.isPlaying == true || !mountedAny else {
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            // First segment (and every recovery) starts at the
            // current position and renders at once — no waiting
            // for a future boundary while the static cover shows.
            let start = segmentStart ?? max(0, lyricPosition())
            // First segment short (8 s) so lyrics appear fast;
            // later segments 20 s — still inside the system's
            // preferred <30 s loop, but a new artworkID (and a
            // fresh system artwork load) every 20 s instead of
            // every 8 s, with a wider pre-render window.
            let segmentLength = mountedAny
                ? LyricCoverRenderer.subsequentSegmentSeconds
                : LyricCoverRenderer.segmentSeconds
            let segmentToken = CoverWorkToken()
            lyricSegmentToken = segmentToken
            token.onCancel { segmentToken.cancel() }
            let settings = SettingsManager.shared
            Self.noteSegmentEvent(
                "渲染段 \(Int(start))s+\(Int(segmentLength))s", render: true)
            // Watchdog: a hung writer/heavy-slot wait must not
            // strand the pipeline on the first segment forever.
            let renderOutcome = await withTimeout(30) {
                await LyricCoverRenderer.renderSegmentDetailed(
                for: track, cover: cover, lyrics: lyrics.synchronizedLines,
                token: segmentToken, start: start, duration: segmentLength,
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
            }
            guard let outcome = renderOutcome else {
                segmentToken.cancel()
                Self.noteSegmentEvent(
                    "段 \(Int(start))s 渲染 30s 超时，取消重试", failed: true)
                recordLyricDiagnostic(
                    note: "分段渲染超时，已取消并从当前进度重试")
                segmentStart = nil
                try? await Task.sleep(for: .seconds(1))
                continue
            }
            guard current(), !segmentToken.isCancelled else { return }
            if case .upgraded = lyricWholeState { return }
            switch outcome {
            case .cancelled:
                return
            case .failure(let reason):
                Self.noteSegmentEvent(
                    "段 \(Int(start))s 渲染失败：\(reason)", failed: true)
                if lastLyricSegmentFailure != reason {
                    lastLyricSegmentFailure = reason
                    recordLyricDiagnostic(
                        note: "分段渲染失败：\(reason)，重试中")
                }
                segmentStart = nil
                try? await Task.sleep(for: .seconds(2))
                continue
            case .success(let url):
                lastLyricSegmentFailure = ""
                // Pre-extract the preview frame while waiting for
                // the boundary: doing it after would mount every
                // segment late by the decode time.
                _ = await Self.previewImage(for: url)
                let result = await mountLyricSegment(
                    url, start: start, duration: segmentLength,
                    track: track, cover: cover,
                    generation: generation, token: token)
                guard current() else { return }
                if case .upgraded = lyricWholeState { return }
                switch result {
                case .mounted(let note):
                    mountedAny = true
                    lyricMounted = .segment
                    segmentStart = start + segmentLength
                    Self.noteSegmentEvent(
                        "段 \(Int(start))s 已挂载，下一段 \(Int(segmentStart ?? 0))s",
                        mounted: true)
                    recordLyricDiagnostic(
                        note: note ?? "段已挂载（段起点 \(Int(start))s）")
                case .retryImmediate:
                    Self.noteSegmentEvent(
                        "段 \(Int(start))s 已过时，从当前进度重渲")
                    segmentStart = nil
                    continue
                case .failed(let reason):
                    Self.noteSegmentEvent(
                        "段 \(Int(start))s 挂载失败：\(reason)", failed: true)
                    if lastLyricSegmentFailure != reason {
                        lastLyricSegmentFailure = reason
                        recordLyricDiagnostic(note: reason)
                    }
                    segmentStart = nil
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
            }
        }
    }

    /// Mounts one rendered segment on the song timeline. Early
    /// (pre-rendered next segment): waits for its boundary,
    /// polling tighter near it. On time (≤0.35 s late): mounts
    /// as-is. Late: passthrough-trims the segment file to the
    /// current position + 0.6 s and mounts the remainder when
    /// the song reaches it — the recovery that replaces the old
    /// discard-and-wait-for-the-next-boundary, which livelocked
    /// whenever renders ran slower than the segment length.
    /// Only a segment with under ~0.7 s left after trimming is
    /// skipped, and then a fresh segment renders immediately
    /// from the current position instead of at a future boundary.
    private func mountLyricSegment(_ url: URL, start: TimeInterval,
                                   duration: TimeInterval,
                                   track: Track, cover: UIImage,
                                   generation: Int,
                                   token: CoverWorkToken)
        async -> LyricSegmentMountResult {
        func current() -> Bool {
            generation == dynamicArtworkGeneration && !Task.isCancelled
                && !token.isCancelled
                && lockLyricCoverEnabled
                && currentTrack?.id == track.id
        }
        func mountFile(_ file: URL, source: String,
                       note: String?) async -> LyricSegmentMountResult {
            let mounted = await setAnimatedArtwork(
                video: file, source: source,
                key: MotionCoverStore.artworkKey(track), cover: cover,
                generation: generation)
            return mounted
                ? .mounted(note: note)
                : .failed("分段挂载未成功（系统键不支持或转换失败）")
        }
        // Wait for the boundary while playing. The previous
        // segment (if any) keeps playing meanwhile. A backward
        // seek out of the segment's window breaks the wait
        // early; the seek restart normally cancels this task.
        while current(), player?.isPlaying == true {
            let now = lyricPosition()
            if now >= start - 0.02 { break }
            if now < start - duration - 2 { break }
            let remaining = start - now
            try? await Task.sleep(for: .milliseconds(remaining > 1 ? 200 : 20))
        }
        guard current() else { return .retryImmediate }
        let position = lyricPosition()
        if position < start - 1 {
            // Seeked back before this segment begins (or paused
            // well before its boundary): mounting it would show
            // future lyrics. Render fresh from here.
            return .retryImmediate
        }
        if player?.isPlaying != true {
            // Paused inside the segment: trim to the exact
            // paused position so the still frame is the current
            // lyric; resume re-aligns either way.
            if position >= start + duration - 0.5 {
                return .retryImmediate
            }
            if position > start + 0.35 {
                let trimToken = CoverWorkToken()
                token.onCancel { trimToken.cancel() }
                let trimOutcome =
                    await LyricCoverRenderer.trimmedRemainingDetailed(
                        of: url, from: position - start, token: trimToken)
                if case .success(let trimmed) = trimOutcome {
                    return await mountFile(
                        trimmed,
                        source: "lyric-\(Int((position * 1000).rounded()))",
                        note: "首段已挂载（暂停位置 \(Int(position))s）")
                }
            }
            return await mountFile(
                url, source: "lyric-\(Int((start * 1000).rounded()))",
                note: nil)
        }
        if position <= start + 0.35 {
            return await mountFile(
                url, source: "lyric-\(Int((start * 1000).rounded()))",
                note: nil)
        }
        // Late segment: trim to current + 0.6 s and mount the
        // remainder instead of discarding it.
        let target = position + 0.6
        guard start + duration - target >= 0.7 else {
            return .retryImmediate
        }
        let trimToken = CoverWorkToken()
        token.onCancel { trimToken.cancel() }
        switch await LyricCoverRenderer.trimmedRemainingDetailed(
            of: url, from: target - start, token: trimToken) {
        case .cancelled:
            return .retryImmediate
        case .failure(let reason):
            // Trim failed: the untrimmed segment at least shows
            // the lyric column (lagging until the next segment
            // mounts exact), which beats discarding it.
            return await mountFile(
                url, source: "lyric-\(Int((start * 1000).rounded()))",
                note: "迟到段裁剪失败（\(reason)），先挂原段")
        case .success(let trimmed):
            _ = await Self.previewImage(for: trimmed)
            let deadline = Date().addingTimeInterval(2)
            while lyricPosition() < target - 0.02, Date() < deadline,
                  current(), player?.isPlaying == true {
                try? await Task.sleep(for: .milliseconds(20))
            }
            guard current() else { return .retryImmediate }
            if lyricPosition() > target + 1 {
                // Seeked forward past the trim point meanwhile;
                // the realign restart renders from the new spot.
                return .retryImmediate
            }
            return await mountFile(
                trimmed,
                source: "lyric-\(Int((target * 1000).rounded()))",
                note: "迟到段已裁剪对齐 \(Int(target))s 处挂载")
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
        guard info[tallKey] != nil || info[squareKey] != nil else {
            mountedArtworkIDs = [:]
            return
        }
        info[tallKey] = nil
        info[squareKey] = nil
        mountedArtworkIDs = [:]
        publishInfo(reason: "清除动态封面")
    }

    /// Strips only the tall (poster) key, leaving any square
    /// small-cover artwork. Called the moment the poster switch
    /// is off so a previously mounted tall layer cannot keep
    /// the lock screen in auto-fullscreen poster presentation.
    private func removeTallAnimatedArtwork() {
        guard #available(iOS 26, *) else { return }
        let tallKey = MPNowPlayingInfoProperty3x4AnimatedArtwork
        guard info[tallKey] != nil else {
            mountedArtworkIDs[tallKey] = nil
            return
        }
        info[tallKey] = nil
        mountedArtworkIDs[tallKey] = nil
        publishInfo(reason: "锁屏大海报关，撤竖版动态封面")
    }

    /// Mounts one video as animated artwork — the single choke
    /// point every lock layer (official, framed, lyric) passes
    /// through:
    /// - Official motion (Apple/NetEase/QQ) double-mounts:
    ///   the tall 3:4 key primary plus the square 1x1 key, in
    ///   ONE now-playing publish, whatever the 锁屏大海报
    ///   switch says. The iPhone lock screen only honours the
    ///   3:4 key and ignores square-only mounts, so gating the
    ///   official cover behind the poster switch left the
    ///   lock screen static for every song (2026-12-30 定版：
    ///   锁屏和播放页同一张官方动态，必须主挂 3:4).
    /// - The framed still poster mounts tall-only and only
    ///   with the switch on; the switch owns that layer alone.
    /// - Other layers keep the single-key rule per switch.
    /// A single-key mount strips the opposite key in the same
    /// publish, so a variant from another layer never lingers
    /// beside the new one.
    ///
    /// Asset aspect must match its key or the system ignores it:
    /// a native-ratio video mounts as-is; anything else (square
    /// NetEase covers, tall Apple covers
    /// fitted to square) is converted once to a cached file
    /// with the COMPLETE frame fitted over a blurred, darkened
    /// fill of itself — never scale-to-fill cropped (the old
    /// conversion cut 12.5% off each side of a square cover and
    /// ~44% off a wide frames: the 《你瞒我瞒》 edge crop), never
    /// stretched. Returns whether the chosen variant mounted,
    /// so callers can fall through when a file fails to mount.
    @discardableResult
    private func setAnimatedArtwork(video: URL, source: String, key: String, cover: UIImage, generation: Int) async -> Bool {
        guard #available(iOS 26, *) else { return false }
        func stillCurrent() -> Bool {
            generation == dynamicArtworkGeneration && key == currentKey
                && !Task.isCancelled
        }
        guard stillCurrent() else { return false }
        // Read the switch at mount time, not lookup time: a
        // toggle during a long official lookup must not let
        // the finishing mount resurrect the poster (the toggle
        // also re-applies with a fresh generation, this is the
        // second guard). The framed still loop exists only for
        // the poster; with the switch off it mounts nowhere.
        let posterEnabled = SettingsManager.shared.lockPosterEnabled
        if source == "framed", !posterEnabled { return false }
        let supported = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        let tallKey = MPNowPlayingInfoProperty3x4AnimatedArtwork
        let squareKey = MPNowPlayingInfoProperty1x1AnimatedArtwork
        guard supported.contains(tallKey) || supported.contains(squareKey)
        else {
            Self.recordLockDiagnostic("系统不支持动态封面键（supported 为空）")
            return false
        }
        if posterEnabled, !supported.contains(tallKey) {
            Self.recordLockDiagnostic("系统只支持方形动态封面键，锁屏大海报可能不显示")
        }
        let isOfficial = source == "official" || source == "motion"
        if !isOfficial, !posterEnabled, !supported.contains(squareKey) {
            // Non-official layers with the switch off mount
            // square-only; without that key they mount nowhere
            // rather than as the tall poster. Official motion
            // is exempt: its primary key is the tall one.
            removeTallAnimatedArtwork()
            Self.recordLockDiagnostic("锁屏大海报关且系统不支持方形动态封面键，锁屏静态小封面")
            return false
        }
        // Validate the file BEFORE claiming a mount. The old
        // path defaulted an unreadable file's aspect to 0.75,
        // fell back to a cover-filled preview when frame zero
        // would not decode, published anyway, and returned
        // true — which cancelled the lyric layer for the rest
        // of the song behind a file the system could only
        // ignore (stale/corrupt official cache, bad trim).
        // A refusal here lets the caller fall through to the
        // lyric layer instead.
        guard let probe = await Self.probeAsset(video) else {
            Self.noteMount("挂载被拒（\(source)）：文件不可读或无视频轨 "
                + video.lastPathComponent)
            return false
        }
        guard stillCurrent() else { return false }
        let ratio = probe.ratio
        // Quality gate (user decision 2026-12-25): a low-quality
        // SQUARE official dynamic is worse than no dynamic.
        // NetEase serves some old albums a 720x720, ~300kbps
        // AI-animated cover (faces/hair warp, cover text turns
        // to mush); fitted to the poster and upscaled by the
        // system to full width it only gets blurrier. Reject
        // square official files that are low-bitrate or truly
        // low-resolution and let the caller fall through (        // loop, framed complete cover when the poster switch
        // is on, else the small static cover). Tall official
        // files (Apple) and sharp square files (high bitrate)
        // pass; our own framed/lyric renders are never gated.
        if source == "official" || source == "motion",
           abs(ratio - 1) <= 0.06 {
            let minSide = min(probe.width, probe.height)
            let kbps = Int(probe.bitrate / 1000)
            if probe.bitrate < 700_000 || minSide < 600 {
                Self.noteMount("官方动态被质量门槛拒绝（方形低清 "
                    + "\(probe.width)x\(probe.height) \(kbps)kbps），"
                    + "改走下一层完整封面")
                Self.recordLockDiagnostic(
                    "官方动态方形低清（\(probe.width)x\(probe.height) "
                    + "\(kbps)kbps）已拒绝，锁屏显示完整封面")
                return false
            }
        }

        // One variant: convert if needed, validate, extract the
        // preview, stage the file and mount. True when this
        // key now holds exactly this artwork (including
        // "already mounted"). With `deferPublish` the caller
        // owns the single publish (official double mount) and
        // the opposite key is left alone — it holds the other
        // half of the same cover, not a rival layer.
        var mountChanged = false
        func mountVariant(_ variantKey: String, targetSize: CGSize,
                          nativeRatio: Double,
                          deferPublish: Bool = false) async -> Bool {
            let oppositeKey = variantKey == tallKey ? squareKey : tallKey
            let url: URL
            // Tight native tolerance: a merely near-ratio file
            // (4:5 on the 3:4 key) mounted as-is is cropped or
            // stretched by the system; converting fits it whole.
            if abs(ratio - nativeRatio) <= 0.02 {
                url = video
            } else if let converted = await Self.convertedVersion(
                of: video, targetSize: targetSize) {
                url = converted
            } else {
                Self.noteMount("挂载被拒（\(source)）：比例转换失败 "
                    + "\(probe.width)x\(probe.height)")
                return false
            }
            guard stillCurrent() else { return false }
            guard let finalProbe = await Self.probeAsset(url),
                  abs(finalProbe.ratio - nativeRatio) <= 0.02 else {
                // A corrupt converted cache would otherwise be
                // reused (and refused) for this song forever.
                if url != video { try? FileManager.default.removeItem(at: url) }
                Self.noteMount("挂载被拒（\(source)）：挂载文件校验失败 "
                    + url.lastPathComponent)
                return false
            }
            // Short opaque ID. The old ID embedded the whole
            // artwork key (album/artist/cover URL with slashes);
            // the system only needs a stable change detector.
            // File identity is included so changed content under
            // the same name still gets a fresh ID.
            let artworkID = Self.artworkID(
                key: key, source: source, targetSize: targetSize,
                identity: Self.fileIdentity(url))
            if mountedArtworkIDs[variantKey] == artworkID {
                // Already mounted. Single-key mounts still strip
                // an opposite-key variant from another layer;
                // a deferred double mount keeps it.
                if !deferPublish, info[oppositeKey] != nil {
                    info[oppositeKey] = nil
                    mountedArtworkIDs[oppositeKey] = nil
                    publishInfo(reason: "动态封面挂载(\(source))")
                }
                return true
            }
            guard let preview = await Self.previewImage(
                for: url, targetSize: targetSize) else {
                // No first frame, no mount: a cover-filled
                // substitute preview neither matches frame zero
                // nor shows the lyric column, and the system
                // may reject the artwork for the mismatch.
                Self.noteMount("挂载被拒（\(source)）：首帧预览抽取失败 "
                    + "\(finalProbe.description)")
                return false
            }
            guard stillCurrent() else { return false }
            // Stage outside Caches: the handler's file URL must
            // stay valid for the artwork's whole lifetime, but
            // the render caches prune old segments and iOS may
            // purge Caches under storage pressure — either one
            // deletes the mounted file from under the system.
            guard let staged = Self.stageArtworkFile(url, artworkID: artworkID)
            else {
                Self.noteMount("挂载被拒（\(source)）：文件暂存失败 "
                    + url.lastPathComponent)
                return false
            }
            guard stillCurrent() else { return false }
            info[variantKey] = MPMediaItemAnimatedArtwork(
                artworkID: artworkID,
                previewImageRequestHandler: { size in
                    Self.noteHandlerRequest(
                        kind: "预览", artworkID: artworkID, size: size,
                        file: nil)
                    return preview
                },
                videoAssetFileURLRequestHandler: { size in
                    Self.noteHandlerRequest(
                        kind: "视频", artworkID: artworkID, size: size,
                        file: staged)
                    return staged
                }
            )
            if !deferPublish {
                // Strip the opposite key in the same write: tall
                // and square variants of different layers must
                // never coexist. A deferred double mount keeps
                // both keys — same cover, two presentations.
                info[oppositeKey] = nil
                mountedArtworkIDs[oppositeKey] = nil
            }
            mountedArtworkIDs[variantKey] = artworkID
            mountChanged = true
            Self.noteMount("\(source) id=\(artworkID) \(finalProbe.description)"
                + (variantKey == tallKey ? "（3:4主挂）" : "（1:1双挂）")
                + (finalProbe.duration > 30
                    ? "（超系统偏好的 30s，系统可能忽略）" : ""))
            if !deferPublish {
                publishInfo(reason: "动态封面挂载(\(source))")
            }
            return true
        }

        if isOfficial {
            // Double mount, tall primary, one publish. The
            // square half is best-effort: if its conversion
            // fails the tall mount still stands. A second
            // now-playing write can restart the video from
            // frame zero, so both keys land together or the
            // already-mounted state is left untouched.
            var mountedTall = false
            var mountedSquare = false
            if supported.contains(tallKey) {
                mountedTall = await mountVariant(
                    tallKey, targetSize: CGSize(width: 720, height: 960),
                    nativeRatio: 0.75, deferPublish: true)
            }
            if supported.contains(squareKey) {
                mountedSquare = await mountVariant(
                    squareKey, targetSize: CGSize(width: 720, height: 720),
                    nativeRatio: 1, deferPublish: true)
            }
            // One half failed: strip that key so a previous
            // layer's variant cannot sit beside this cover.
            if stillCurrent() {
                if mountedTall, !mountedSquare, info[squareKey] != nil {
                    info[squareKey] = nil
                    mountedArtworkIDs[squareKey] = nil
                    mountChanged = true
                }
                if !mountedTall, mountedSquare, info[tallKey] != nil {
                    info[tallKey] = nil
                    mountedArtworkIDs[tallKey] = nil
                    mountChanged = true
                }
            }
            if mountChanged, stillCurrent() {
                publishInfo(reason: "动态封面挂载(\(source))")
            }
            // The tall key is the one the iPhone honours; the
            // square alone only counts where tall is absent.
            return supported.contains(tallKey) ? mountedTall : mountedSquare
        }
        if posterEnabled, supported.contains(tallKey) {
            return await mountVariant(
                tallKey, targetSize: CGSize(width: 720, height: 960),
                nativeRatio: 0.75)
        }
        return await mountVariant(
            squareKey, targetSize: CGSize(width: 720, height: 720),
            nativeRatio: 1)
    }

    private struct AssetProbe {
        let duration: TimeInterval
        let width: Int
        let height: Int
        let codec: String
        let frameRate: Double
        let bytes: Int64
        /// Video-track bitrate (bits/s); falls back to the
        /// whole-file rate when the track reports none.
        let bitrate: Double
        var ratio: Double { height > 0 ? Double(width) / Double(height) : 0 }
        var description: String {
            "\(width)x\(height) \(codec) "
                + "\(String(format: "%.1f", frameRate))fps "
                + "\(String(format: "%.1f", duration))s \(bytes / 1024)KB"
        }
    }

    /// Reads the facts a mount decision needs. Nil when the
    /// file has no readable video track, no duration, or is
    /// implausibly small — never a guessed aspect ratio.
    private static func probeAsset(_ url: URL) async -> AssetProbe? {
        let bytes = (try? FileManager.default
            .attributesOfItem(atPath: url.path)[.size] as? NSNumber)?
            .int64Value ?? 0
        guard bytes >= 10_000 else { return nil }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let duration = try? await asset.load(.duration),
              duration.seconds > 0.2,
              let size = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform)
        else { return nil }
        let rect = CGRect(origin: .zero, size: size).applying(transform)
        // A corrupt track can report an absurd natural size;
        // Int(...) traps on non-finite/huge values.
        guard rect.width.isFinite, rect.height.isFinite,
              abs(rect.width) <= 20_000, abs(rect.height) <= 20_000
        else { return nil }
        let width = Int(abs(rect.width).rounded())
        let height = Int(abs(rect.height).rounded())
        guard width > 0, height > 0 else { return nil }
        var codec = "未知编码"
        if let descriptions = try? await track.load(.formatDescriptions),
           let first = descriptions.first {
            let subtype = CMFormatDescriptionGetMediaSubType(first)
            let chars = [24, 16, 8, 0].map {
                Character(UnicodeScalar(UInt8((subtype >> $0) & 0xFF)))
            }
            codec = String(chars)
        }
        let frameRate = (try? await track.load(.nominalFrameRate)) ?? 0
        let trackRate = Double((try? await track.load(.estimatedDataRate)) ?? 0)
        let fileRate = duration.seconds > 0
            ? Double(bytes) * 8 / duration.seconds : 0
        return AssetProbe(duration: duration.seconds, width: width,
                          height: height, codec: codec,
                          frameRate: Double(frameRate), bytes: bytes,
                          bitrate: trackRate > 0 ? trackRate : fileRate)
    }

    private static func artworkID(key: String, source: String,
                                  targetSize: CGSize,
                                  identity: String) -> String {
        let material = "\(key)|\(source)|"
            + "\(Int(targetSize.width))x\(Int(targetSize.height))|\(identity)"
        var hash: UInt64 = 1469598103934665603
        for byte in material.utf8 {
            hash = (hash ^ UInt64(byte)) &* 1099511628211
        }
        return "maoyue-\(String(hash, radix: 16))"
    }

    /// Hard-links (or copies) the mounted file into Application
    /// Support under its artworkID, so cache pruning and Caches
    /// purges cannot delete it while the system holds the URL.
    /// Keeps the six newest staged files (an official double
    /// mount stages two per song, and the system may still be
    /// reading the previous song's pair during a transition);
    /// the just-mounted one is never pruned.
    private static func stageArtworkFile(_ url: URL,
                                         artworkID: String) -> URL? {
        let directory = CodaPaths.applicationSupport
            .appendingPathComponent("now-playing-artwork", isDirectory: true)
        let staged = directory.appendingPathComponent("\(artworkID).mp4")
        let manager = FileManager.default
        let sourceBytes = (try? manager.attributesOfItem(atPath: url.path)[.size]
            as? NSNumber)?.int64Value ?? -1
        let stagedBytes = (try? manager.attributesOfItem(atPath: staged.path)[.size]
            as? NSNumber)?.int64Value ?? -2
        if sourceBytes != stagedBytes {
            try? manager.createDirectory(
                at: directory, withIntermediateDirectories: true)
            try? manager.removeItem(at: staged)
            do {
                try manager.linkItem(at: url, to: staged)
            } catch {
                do { try manager.copyItem(at: url, to: staged) }
                catch { return nil }
            }
        }
        if let files = try? manager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) {
            let dated = files.sorted {
                let a = (try? $0.resourceValues(
                    forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                let b = (try? $1.resourceValues(
                    forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return a > b
            }
            for (index, file) in dated.enumerated()
            where index >= 6 && file != staged {
                try? manager.removeItem(at: file)
            }
        }
        return staged
    }

    /// Cached copy of `url` reframed to `targetSize`: the complete
    /// frame scaled to fit and centred over a blurred, darkened
    /// fill of itself. No content cropped, nothing stretched.
    /// Cached by file identity + target size so each cover is
    /// converted once; the v4 cache names keep the v3
    /// scale-to-fill centre-crop files (square covers losing
    /// both edges, wide MVs losing nearly half the frame) from
    /// ever being reused here.
    private static func convertedVersion(of url: URL, targetSize: CGSize) async -> URL? {
        let identity = fileIdentity(url)
            + "|\(Int(targetSize.width))x\(Int(targetSize.height))"
        var hash: UInt64 = 1469598103934665603
        for byte in identity.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("artwork-v4", isDirectory: true)
        let output = directory.appendingPathComponent(
            "artwork-v4-\(Int(targetSize.width))x\(Int(targetSize.height))-\(String(hash, radix: 16)).mp4")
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
            // Complete frame fitted whole over a blurred,
            // darkened fill of itself. Scale-to-fill cropping
            // (the previous reframing) cut the sides off square
            // official covers and nearly half of wide frames
            // — faces and cover text clipped at the poster
            // edges on device. The blurred bands are the price
            // of showing the whole picture; nothing is cropped
            // and nothing is stretched.
            let frame = source.transformed(by: CGAffineTransform(
                translationX: -extent.origin.x, y: -extent.origin.y))
            func placed(scale: CGFloat) -> CIImage {
                frame.transformed(
                    by: CGAffineTransform(scaleX: scale, y: scale)
                        .concatenating(CGAffineTransform(
                            translationX: (targetSize.width - extent.width * scale) / 2,
                            y: (targetSize.height - extent.height * scale) / 2)))
            }
            let canvas = CGRect(origin: .zero, size: targetSize)
            let fillScale = max(targetSize.width / extent.width,
                                targetSize.height / extent.height)
            let background = placed(scale: fillScale)
                .clampedToExtent()
                .applyingGaussianBlur(sigma: 24)
                .applyingFilter("CIColorControls", parameters: [
                    kCIInputBrightnessKey: -0.28,
                    kCIInputSaturationKey: 0.82,
                ])
                .cropped(to: canvas)
            let fitScale = min(targetSize.width / extent.width,
                               targetSize.height / extent.height)
            let foreground = placed(scale: fitScale)
            request.finish(with: foreground
                .composited(over: background)
                .cropped(to: canvas), context: nil)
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

    /// Preview frames by file identity, so re-mounting or
    /// upgrading layers does not re-decode frame zero from the
    /// same file every time.
    private static var previewCache: [String: UIImage] = [:]

    private static func fileIdentity(_ url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return "\(url.path)|\(values?.fileSize ?? 0)|\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
    }

    /// Framed static cover as a short still loop on the tall
    /// key: the complete cover (never cropped, never stretched)
    /// centred over a blurred, darkened fill of itself, at
    /// 1080x1440 so the lock screen does not upscale it. This
    /// is the no-official-motion lock layer while the poster
    /// switch is ON, and the layer shown while the official
    /// lookup is still running; switch off mounts it nowhere
    /// (setAnimatedArtwork refuses the framed source).
    /// Cached by cover content; each cover renders once.
    private static func framedCoverVideo(cover: UIImage) async -> URL? {
        guard let jpeg = cover.jpegData(compressionQuality: 0.85)
        else { return nil }
        return await Task.detached(priority: .userInitiated) {
            Self.renderFramedCoverVideo(jpeg: jpeg)
        }.value
    }

    private nonisolated static func renderFramedCoverVideo(jpeg: Data) -> URL? {
        var hash: UInt64 = 1469598103934665603
        for byte in jpeg {
            hash = (hash ^ UInt64(byte)) &* 1099511628211
        }
        let directory = FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("framed-cover-v3", isDirectory: true)
        let output = directory.appendingPathComponent(
            "framed-\(String(hash, radix: 16)).mp4")
        if FileManager.default.fileExists(atPath: output.path) {
            return output
        }
        guard let cover = UIImage(data: jpeg),
              let framed = framedCoverImage(
                cover: cover, size: CGSize(width: 1080, height: 1440)),
              let cgImage = framed.cgImage else { return nil }
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(
            ".\(output.lastPathComponent).tmp.mp4")
        try? FileManager.default.removeItem(at: temporary)
        guard encodeStillLoop(cgImage: cgImage, to: temporary) else {
            try? FileManager.default.removeItem(at: temporary)
            return nil
        }
        do {
            try FileManager.default.moveItem(at: temporary, to: output)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            return output
        }
        // Keep the newest framed covers; older ones re-render
        // on demand in about a second.
        if let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]) {
            let dated = files.sorted {
                let a = (try? $0.resourceValues(
                    forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                let b = (try? $1.resourceValues(
                    forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return a > b
            }
            for (index, file) in dated.enumerated()
            where index >= 16 && file != output {
                try? FileManager.default.removeItem(at: file)
            }
        }
        return output
    }

    private nonisolated static func framedCoverImage(
        cover: UIImage, size: CGSize) -> UIImage? {
        // Complete cover fitted whole, centred over a blurred,
        // darkened fill of itself. Scale-to-fill cropping (the
        // framed-cover-v2 render) cut both edges off square
        // covers — faces and cover text clipped at the poster
        // edges on device; the v3 cache directory above keeps
        // those cropped loops from being reused. Aspect
        // preserved, never stretched, nothing cropped.
        guard cover.size.width > 0, cover.size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format)
            .image { context in
                if let blurred = blurredFill(cover: cover, size: size) {
                    UIImage(cgImage: blurred).draw(
                        in: CGRect(origin: .zero, size: size))
                } else {
                    UIColor.black.setFill()
                    context.fill(CGRect(origin: .zero, size: size))
                }
                UIColor.black.withAlphaComponent(0.22).setFill()
                context.fill(CGRect(origin: .zero, size: size))
                let scale = min(size.width / cover.size.width,
                                size.height / cover.size.height)
                let drawn = CGSize(width: cover.size.width * scale,
                                   height: cover.size.height * scale)
                cover.draw(in: CGRect(
                    x: (size.width - drawn.width) / 2,
                    y: (size.height - drawn.height) / 2,
                    width: drawn.width, height: drawn.height))
            }
    }

    /// The cover scaled to fill `size`, Gaussian-blurred, as the
    /// poster's backdrop. Nil when Core Image cannot render it
    /// (the caller falls back to a dark backdrop).
    private nonisolated static func blurredFill(
        cover: UIImage, size: CGSize) -> CGImage? {
        guard let cgImage = cover.cgImage else { return nil }
        let source = CIImage(cgImage: cgImage)
        let extent = source.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        let scale = max(size.width / extent.width,
                        size.height / extent.height)
        let filled = source
            .transformed(by: CGAffineTransform(
                translationX: -extent.origin.x, y: -extent.origin.y))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale)
                .concatenating(CGAffineTransform(
                    translationX: (size.width - extent.width * scale) / 2,
                    y: (size.height - extent.height * scale) / 2)))
        let blurred = filled
            .clampedToExtent()
            .applyingGaussianBlur(sigma: 36)
            .cropped(to: CGRect(origin: .zero, size: size))
        return CIContext().createCGImage(
            blurred, from: CGRect(origin: .zero, size: size))
    }

    /// Encodes one still frame as a 4-second H.264 loop (6 fps
    /// of identical frames, inside the system's preferred
    /// <30 s animated-artwork loop).
    private nonisolated static func encodeStillLoop(
        cgImage: CGImage, to url: URL) -> Bool {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0,
              let writer = try? AVAssetWriter(
                outputURL: url, fileType: .mp4) else { return false }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 1_200_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: 6,
                AVVideoMaxKeyFrameIntervalKey: 6,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        var pixelBuffer: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
            let buffer = pixelBuffer else { return false }
        CVPixelBufferLockBaseAddress(buffer, [])
        let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue)
        context?.draw(cgImage, in: CGRect(
            x: 0, y: 0, width: width, height: height))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        guard context != nil, writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)
        let frameCount = 24
        let semaphore = DispatchSemaphore(value: 0)
        var appendFailed = false
        var index = 0
        var finished = false
        let queue = DispatchQueue(
            label: "com.maoyue.framed-cover-render", qos: .userInitiated)
        input.requestMediaDataWhenReady(on: queue) {
            guard !finished else { return }
            while input.isReadyForMoreMediaData && index < frameCount {
                let presentation = CMTime(
                    value: CMTimeValue(index), timescale: 6)
                guard adaptor.append(
                    buffer, withPresentationTime: presentation) else {
                    appendFailed = true
                    break
                }
                index += 1
            }
            if index >= frameCount || appendFailed {
                finished = true
                input.markAsFinished()
                writer.finishWriting { semaphore.signal() }
            }
        }
        semaphore.wait()
        return !appendFailed && writer.status == .completed
    }

    /// The preview must match the video's first frame, or the
    /// system can reject the animated artwork: extract frame
    /// zero from the file itself. Nil when frame zero will not
    /// decode or its aspect does not match the key — the
    /// caller refuses the mount instead of substituting a
    /// cover-filled image that shows no lyrics and mismatches
    /// the video.
    private static func previewImage(
        for url: URL,
        targetSize: CGSize = CGSize(width: 720, height: 960)) async -> UIImage? {
        let identity = fileIdentity(url)
        if let cached = previewCache[identity] { return cached }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        // Bounded decode: the preview never needs more than the
        // 720-wide video frame itself.
        generator.maximumSize = CGSize(width: 720, height: 960)
        guard let cgImage = try? await generator.image(at: .zero).image
        else { return nil }
        let preview = UIImage(cgImage: cgImage)
        let ratio = preview.size.height > 0
            ? Double(preview.size.width / preview.size.height) : 0
        let targetRatio = Double(targetSize.width / targetSize.height)
        guard abs(ratio - targetRatio) <= 0.06 else { return nil }
        // Each preview is a decoded 720x960 frame (~2.6 MB);
        // the old 24-entry cap retained ~66 MB across segment
        // mounts during one song. Four covers mount/upgrade/
        // realign reuse without the standing peak.
        if previewCache.count >= 4 { previewCache.removeAll() }
        previewCache[identity] = preview
        return preview
    }
    #endif

    /// Writes the info dictionary with elapsed/rate stamped fresh
    /// from the player. Every write goes through here: a write
    /// carrying a stale elapsed makes the system card's progress
    /// (and the animated artwork clock) jump backwards.
    private func publishInfo(reason: String) {
        guard currentKey != nil, !info.isEmpty else { return }
        Self.notePublish(reason: reason)
        if let player {
            let elapsed = clampedElapsed(player.livePlaybackTime)
            let rate = player.isPlaying ? 1.0 : 0.0
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
            info[MPNowPlayingInfoPropertyPlaybackRate] = rate
            lastWrittenElapsed = elapsed
            lastWrittenRate = rate
            lastElapsedWriteDate = Date()
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        if let player {
            MPNowPlayingInfoCenter.default().playbackState =
                player.isPlaying ? .playing : .paused
        }
    }

    private var lastOwnershipHeartbeat: Date?
    private var lastHeartbeatPublish: Date?
    private var lastReassert: (date: Date, rate: Double)?

    /// While audio is actually playing, periodically re-claim Now
    /// Playing ownership (throttled). Another app that played while
    /// we were paused/buffering otherwise keeps the system media
    /// island, and tapping it opens that app and stops our playback.
    func ownershipHeartbeat(elapsed rawElapsed: TimeInterval) {
        guard currentKey != nil, !info.isEmpty, player?.isPlaying == true else { return }
        if let last = lastOwnershipHeartbeat, Date().timeIntervalSince(last) < 10 { return }
        lastOwnershipHeartbeat = Date()
        #if os(iOS)
        // Rewriting the dictionary alone does not reclaim the
        // island: if our session was deactivated (another app
        // claimed audio, an interruption, a route change) while
        // the engine kept rendering, the system keeps the other
        // app primary no matter how often we rewrite info.
        // Re-activating is the actual claim; it is a no-op when
        // the session is already active. Category is left alone
        // here (the mix switch owns it, and changing category
        // mid-playback can reroute/glitch).
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            Self.recordOwnershipDiagnostic("心跳已激活会话并重申归属")
        } catch {
            Self.recordOwnershipDiagnostic(
                "心跳激活会话失败：\(error.localizedDescription)")
        }
        #endif
        // Session activation above is the ownership claim; the
        // whole-dictionary rewrite is not. Rewriting every 10 s
        // (on top of the artist-row lyric line every few
        // seconds and a new segment artworkID every segment)
        // churns nowPlayingInfo constantly, and each rewrite is
        // a chance for the system to restart/re-validate the
        // animated artwork instead of ever settling on it. With
        // animated artwork mounted, rewrite at most once a
        // minute; without it, keep the old 10 s cadence.
        // Animated artwork mounted: never rewrite the
        // dictionary from the heartbeat. Session activation
        // above is the ownership claim; the rewrite only
        // risks restarting artwork loading (device diag:
        // heartbeat x26 alongside one lyric mount).
        if !mountedArtworkIDs.isEmpty {
            // No periodic rewrite, but a state mismatch (island
            // showing paused while we play) must still be repaired.
            syncPlaybackStateIfNeeded(reason: "心跳状态修复")
            return
        }
        lastHeartbeatPublish = Date()
        let elapsed = clampedElapsed(rawElapsed)
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = 1.0
        lastWrittenElapsed = elapsed
        lastWrittenRate = 1.0
        lastElapsedWriteDate = Date()
        Self.notePublish(reason: "心跳")
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = .playing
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
        // Every artist-row change rewrites the whole dictionary.
        // With animated artwork mounted, coalesce to at most one
        // write per 1.5 s (the 200 ms poll retries, so a long
        // line's later segments still appear, just not in a
        // burst that churns the artwork). Without animated
        // artwork keep the snappier 0.3 s debounce.
        // Force (reassert/metadata) used to bypass this, and
        // the artist row rewrote the dictionary 83 times in
        // one launch. The 200 ms poll retries, so coalescing
        // force too only delays a line by the interval.
        let minimumInterval = mountedArtworkIDs.isEmpty ? 0.3 : 4.0
        if let last = lastLyricLinePush,
           Date().timeIntervalSince(last) < minimumInterval { return }
        _ = force
        displayedArtist = target
        lastLyricLinePush = Date()
        info[MPMediaItemPropertyArtist] = target
        publishInfo(reason: "歌手行歌词")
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

    /// Elapsed clamped to the written duration: a stale progress
    /// from the previous track (or a duration corrected downward
    /// by the file) otherwise extrapolates past the end and the
    /// lock screen shows a negative remaining time (-0:20).
    private func clampedElapsed(_ elapsed: TimeInterval) -> TimeInterval {
        let duration = info[MPMediaItemPropertyPlaybackDuration] as? TimeInterval ?? 0
        let value = max(0, elapsed)
        return duration > 0 ? min(value, duration) : value
    }

    func updateElapsed(_ rawElapsed: TimeInterval, rate passedRate: Double) {
        // Transient rate 0 (seek/buffering) while playing must not
        // flip the island to paused; paused always publishes 0.
        let rate = desiredRate(passedRate: passedRate)
        let elapsed = clampedElapsed(rawElapsed)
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
        let stateMismatch = player.map {
            MPNowPlayingInfoCenter.default().playbackState
                != ($0.isPlaying ? .playing : .paused)
        } ?? false
        guard rateChanged || seekJump || stateMismatch else { return }
        #if os(iOS)
        // Seek or resume re-aligns the lyric video; pause alone
        // does not (the system pauses animated artwork with
        // playback, and resume re-aligns either way).
        if seekJump || (rateChanged && rate > 0) {
            scheduleLyricCoverRealign()
        }
        #endif
        lastWrittenElapsed = elapsed
        lastWrittenRate = rate
        lastElapsedWriteDate = Date()
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        Self.notePublish(reason: seekJump ? "进度跳变" : "播放速率变化")
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
        ensureRemoteCommandsEnabled()
        refreshSystemCardLyric(force: true)
    }

    /// Re-asserts this app as the Now Playing owner: rewrites the
    /// full info dictionary and playback state. The system media
    /// Dynamic Island / lock-screen card belong to whichever app
    /// most recently claimed Now Playing; if another app played
    /// (or a stale session lingered) while Meowlody was paused, tapping
    /// the island opens that app instead. Rewriting on resume,
    /// pause and foreground return keeps the island pointed at
    /// Meowlody. (1.1.5 removed the Live Activity island; what remains
    /// is the system media island, whose tap target iOS decides
    /// from Now Playing ownership — there is no URL to configure.)
    func reassertOwnership(elapsed rawElapsed: TimeInterval, rate passedRate: Double) {
        guard currentKey != nil, !info.isEmpty else { return }
        let rate = desiredRate(passedRate: passedRate)
        let stateMismatch = player.map {
            MPNowPlayingInfoCenter.default().playbackState
                != ($0.isPlaying ? .playing : .paused)
        } ?? false
        // Deck state callbacks can fire this in bursts; an
        // identical re-assert within a second only churns the
        // dictionary (and the animated artwork with it).
        if !stateMismatch, let last = lastReassert, last.rate == rate,
           Date().timeIntervalSince(last.date) < 1 { return }
        // While animated artwork is mounted and playing, a
        // reassert rewrite (x22 in the device diag) buys
        // nothing the heartbeat activation does not, and each
        // rewrite can restart artwork loading. Pause/resume
        // (rate change) still writes at once.
        if !stateMismatch, !mountedArtworkIDs.isEmpty, rate > 0,
           let last = lastReassert, last.rate == rate,
           Date().timeIntervalSince(last.date) < 30 { return }
        lastReassert = (Date(), rate)
        let elapsed = clampedElapsed(rawElapsed)
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        lastWrittenElapsed = elapsed
        lastWrittenRate = rate
        lastElapsedWriteDate = Date()
        Self.notePublish(reason: "重申归属")
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState =
            rate > 0 ? .playing : .paused
        ensureRemoteCommandsEnabled()
        Self.recordOwnershipDiagnostic(
            "重申归属 rate=\(rate > 0 ? 1 : 0)")
        refreshSystemCardLyric(force: true)
    }

    func clear() {
#if os(iOS)
        cancelLyricCover()
        lyricContext = nil
        tokenRecoveryTask?.cancel()
        tokenRecoveryTask = nil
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
        lastHeartbeatPublish = nil
        lastReassert = nil
        lastWrittenElapsed = nil
        lastWrittenRate = nil
        lastElapsedWriteDate = nil
        info = [:]
        Self.notePublish(reason: "清除")
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }
}
