#if os(iOS)
import Combine
import AVFoundation
import Foundation
import UIKit

enum RepeatMode: String, CaseIterable {
    case off, all, one

    var next: RepeatMode {
        switch self {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }
}

/// Where playback started from — listed under "Recently Played" in the Dock
/// menu, where picking one reloads it and starts playing again.
///
/// This is deliberately separate from `PlaySource`: heartbeat mode plays out
/// of the liked-songs playlist for scrobbling purposes, but as a *place* it is
/// its own thing, and the recents page has no source at all.
struct PlayContext: Codable, Hashable {
    enum Kind: String, Codable {
        /// Reloaded by id.
        case playlist, album, artist
        /// Fixed per-account entry points, each reloaded from its own API.
        case daily, cloud, recents, heartbeat, fm
    }

    let kind: Kind
    /// Zero for the fixed entry points, which have no id of their own.
    let id: Int
    let name: String

    static func playlist(id: Int, name: String) -> PlayContext {
        .init(kind: .playlist, id: id, name: name)
    }

    static func album(id: Int, name: String) -> PlayContext {
        .init(kind: .album, id: id, name: name)
    }

    static func artist(id: Int, name: String) -> PlayContext {
        .init(kind: .artist, id: id, name: name)
    }

    static var daily: PlayContext { .init(kind: .daily, id: 0, name: String(localized: "每日推荐")) }
    static var cloud: PlayContext { .init(kind: .cloud, id: 0, name: String(localized: "音乐云盘")) }
    static var recents: PlayContext { .init(kind: .recents, id: 0, name: String(localized: "最近播放")) }
    static var heartbeat: PlayContext { .init(kind: .heartbeat, id: 0, name: String(localized: "心动模式")) }
    static var fm: PlayContext { .init(kind: .fm, id: 0, name: String(localized: "私人漫游")) }

    /// Identity is the place, not its current title — a renamed playlist is
    /// still the same entry in the recents list.
    static func == (lhs: PlayContext, rhs: PlayContext) -> Bool {
        lhs.kind == rhs.kind && lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(kind)
        hasher.combine(id)
    }
}

enum RightPanel {
    case lyrics, queue
}

/// The playback engine: queue, shuffle/repeat, personal FM, URL resolution,
/// lyrics and playback history, backed by the iOS streaming deck.
/// High-frequency playback position, isolated so per-tick updates only
/// re-render the scrubbers/lyrics that observe it — not every view holding
/// the PlayerService.
@MainActor
final class PlaybackClock: ObservableObject {
    @Published var progress: TimeInterval = 0
}

@MainActor
final class PlayerService: ObservableObject {
    static let shared = PlayerService()

    // MARK: - Observable state

    @Published private(set) var queue: [Track] = []
    @Published private(set) var shuffledQueue: [Track] = []
    @Published private(set) var playNextList: [Track] = []
    @Published private(set) var currentIndex = -1
    @Published private(set) var currentTrack: Track? {
        didSet {
            // Identity is id + title + artist, not id alone: the
            // same numeric id can recur for a different song
            // (another platform or version), and an id-only guard
            // then never published the change to the widget (or
            // reloaded the timing steps / audio profile).
            let key = currentTrack?.playbackIdentityKey
            let oldKey = oldValue?.playbackIdentityKey
            guard key != oldKey else { return }
            // Until the lyric source resolves, only a legacy
            // per-song value applies; the source default and the
            // per-source cached delta land with the lyrics.
            lyricsTimingSteps = currentTrack.map {
                LyricsTimingStore.steps(track: $0, source: nil)
            } ?? 0
            // The widget must follow the track change itself, not
            // whenever lyrics/scrobble/play-state happen to publish
            // next — if lyrics fail to load it otherwise stays on
            // the previous song. Lyrics/position are still the old
            // song's at this point; publish suppresses both.
            WidgetPublisher.publish(player: self, isTrackChange: true)
            loadAudioProfile(for: currentTrack)
        }
    }

    /// Measured waveform/loudness/silence profile of the current
    /// track (cached audio only; nil = plain progress bar, unity
    /// gain, no silence skipping — nothing estimated).
    @Published private(set) var audioProfile: TrackAudioProfile?
    private var loudnessTrim: Float = 1
    private var tailSilenceSkippedTrackID: Int?

    private func loadAudioProfile(for track: Track?) {
        audioProfile = nil
        loudnessTrim = 1
        tailSilenceSkippedTrackID = nil
        applyEffectiveVolume()
        guard let track else { return }
        let identity = track.playbackIdentityKey
        Task { @MainActor [weak self] in
            let profile = await TrackAudioProfiler.shared.profile(trackID: track.id)
            // Identity, not id alone: a same-id different song
            // must not inherit this profile's loudness trim or
            // head-silence seek.
            guard let self,
                  self.currentTrack?.playbackIdentityKey == identity,
                  let profile else { return }
            // A cached file whose length disagrees with the track
            // is a different edit/version (or a trial fragment):
            // its waveform, loudness and silence bounds do not
            // describe what is playing, so use none of them.
            if track.duration > 0,
               abs(profile.duration - track.duration) > 4 { return }
            self.audioProfile = profile
            if SettingsManager.shared.loudnessNormalizationEnabled {
                self.loudnessTrim = profile.loudnessTrim
                self.applyEffectiveVolume()
            }
            if SettingsManager.shared.skipSilenceEnabled,
               profile.headSilenceEnd > 0,
               self.livePlaybackTime < profile.headSilenceEnd - 0.5 {
                self.seek(to: profile.headSilenceEnd)
            }
        }
    }

    /// User volume times the measured loudness trim. Sleep-fade
    /// and crossfade write the engine gain directly and restore
    /// through here when they finish.
    /// Sleep-fade multiplier while the fade runs; every volume
    /// restore (track change, profile load, crossfade swap)
    /// goes through it, or a cut during the fade blasted full
    /// volume until the next fade step.
    private var sleepFadeGain: Float?
    private func applyEffectiveVolume() {
        engine.volume = min(max(volume * loudnessTrim, 0), 1)
            * (sleepFadeGain ?? 1)
    }
    /// Positive values display lyrics earlier; integer tenths avoid rounding drift.
    @Published private(set) var lyricsTimingSteps = 0 {
        didSet {
            updateLyricsCursor(at: livePlaybackTime)
            lyricsCursor.seekRevision &+= 1
        }
    }
    var lyricsTimeOffset: TimeInterval { Double(lyricsTimingSteps) / 10 }

    func adjustLyricsTiming(by steps: Int) {
        setLyricsTiming(steps: lyricsTimingSteps + steps)
    }

    func setLyricsTiming(steps: Int) {
        guard let track = currentTrack else { return }
        lyricsTimingSteps = steps
        scheduleLyricsResync()
        LyricsTimingStore.save(steps: steps, track: track,
                               source: resolvedLyricsSource)
        WidgetPublisher.publish(player: self, forceCritical: true)
    }
    /// Back to the resolved source's default offset (网易 +1.0s,
    /// QQ +0.5s, others 0), clearing cached adjustments.
    func resetLyricsTiming() {
        guard let track = currentTrack else { return }
        lyricsTimingSteps = LyricsTimingStore.reset(
            track: track, source: resolvedLyricsSource)
        scheduleLyricsResync()
        WidgetPublisher.publish(player: self, forceCritical: true)
    }

    /// The lyric source is known: apply its default offset plus
    /// any cached per-song/per-source adjustment.
    func applyLyricsTiming(for source: LyricsSource) {
        guard let track = currentTrack else { return }
        let steps = LyricsTimingStore.steps(track: track, source: source)
        if steps != lyricsTimingSteps {
            lyricsTimingSteps = steps
            WidgetPublisher.publish(player: self)
        }
    }
    private var playbackAccountID: Int?
    /// Universal (全部歌单总和) queue: track identity -> owning account.
    /// Playlists are not platform-limited: the whole merged list is one
    /// queue, and reaching a song from another platform switches to its
    /// account silently in the background — no toast, no prompt.
    private var universalOwnerByIdentity: [String: String] = [:]
    private var universalSwitchGeneration = 0
    @Published private(set) var source: PlaySource = .none
    private let qishuiContinuation = QishuiQueueContinuation()
    private var qishuiFeedDrained = false
    @Published private var isLoadingQishuiFeed = false
    @Published private(set) var pendingQishuiScene: QishuiListeningScene?
    @Published private var fmLoadID: UUID?

    var showsPlaybackLoading: Bool {
        isLoadingQishuiFeed || fmLoadID != nil
            || (isPlaying && (trackResolution?.generation == resolveGeneration || isBuffering))
    }
    @Published private var trackResolution: (generation: Int, task: Task<Void, Never>)?
    private var qishuiPrefetch: (trackID: String, quality: AudioQuality, task: Task<Void, Never>)?
    /// Address warm-up for the next song when it will need the
    /// third-party race (VIP-only here, or a third party won it
    /// last time): the race runs minutes early at prefetch budget
    /// and only its verified address is kept, so the cut itself
    /// starts from the good-address cache instead of a cold sweep.
    private var nextAddressWarm: (currentID: Int, nextID: Int, quality: AudioQuality,
                                  task: Task<Void, Never>)?
    @Published private(set) var isPlaying = false {
        didSet {
            // Same-value assignments (engine state callbacks repeat
            // them) must not force a budgeted widget reload each time.
            guard oldValue != isPlaying else { return }
            updateLyricsCursor(at: livePlaybackTime)
            samplePlaybackReporting()
            // Pause rebuilds immediately; resume/start inside the
            // merged track-change window rides the pending reload
            // instead of burning a second budgeted one.
            WidgetPublisher.publish(player: self)
        }
    }
    @Published private(set) var isBuffering = false {
        didSet {
            guard oldValue != isBuffering else { return }
            updateLyricsCursor(at: livePlaybackTime)
            samplePlaybackReporting()
            if !isBuffering, isPlaying {
                WidgetPublisher.publish(player: self)
            }
        }
    }
    @Published private(set) var duration: TimeInterval = 0
    typealias AudioQualityBadgeState = PlaybackState.AudioQualityBadge
    /// Keep the last resolved badge while the next stream is being resolved.
    @Published private(set) var audioQualityBadgeState: AudioQualityBadgeState?
    @Published private(set) var servedQishuiQualityOption: AudioQualityOption?
    @Published private(set) var servedQuality: String? {
        didSet {
            // A third-party stream keeps its "external source" badge; the
            // badge reads the served tier alongside it.
            if let servedQuality, !servedQuality.isEmpty, unblockSource == nil {
                audioQualityBadgeState = .quality(servedQuality)
            }
        }
    }
    @Published private(set) var isSwitchingAudioQuality = false
    /// Smart/fixed AutoMix handover progress (0→1) for the "混音中" pill
    /// (MeloX's `autoMixTransitionProgress`): set from the tick that
    /// drives the fade — smart from `Crossfade.smartProgress`, fixed
    /// from the fade `t` — and cleared when the handover reaches 1 or
    /// is cancelled. Non-nil means a handover is running. The pill
    /// hides on progress ≥ 1, not on `crossfade == nil`: a natural
    /// fixed fade (and a smart fade whose swap raced the song's end)
    /// keeps the crossfade armed past progress 1 while the outgoing
    /// song's muted tail finishes, and MeloX's pill is already gone
    /// at 1 — clearing only in `completeCrossfade` would leave the
    /// pill stuck at 100% until the tail ends.
    @Published private(set) var autoMixTransitionProgress: Double?
    /// The song the handover is switching to, for the pill's
    /// accessibility value (MeloX's `autoMixIncomingSongName`).
    @Published private(set) var autoMixIncomingSongName: String?
    /// Whether a handover is running (MeloX's `isAutoMixTransitioning`).
    var isAutoMixTransitioning: Bool { autoMixTransitionProgress != nil }
    /// Phase-3 micro-interaction: a handover that is about to start
    /// (within 10 s), for the player's glass preview capsule. Only
    /// published from real plan data — the fixed mode's fade start
    /// (duration − fixedDuration) or a delivered/armed smart plan's
    /// `outgoingStartTime`. When no plan exists yet (smart mode still
    /// analysing) this stays nil rather than guessing a splice point.
    struct AutoMixHandoverPreview: Equatable {
        let incomingSongName: String
        let secondsUntilStart: TimeInterval
        /// Phase 4: incoming cover, so the backdrop can seep its
        /// blurred colour in during the approach. Nil when the
        /// incoming track has no cover — no seep, never a guess.
        var incomingArtworkURL: String? = nil
    }
    @Published private(set) var autoMixHandoverPreview: AutoMixHandoverPreview?
    private var isReplacingQualityStream = false
    /// The quality title of the third-party stream, with its bitrate.
    @Published private(set) var externalQualityTitle: String?
    /// Bits per second the third-party source reported, kept with its cached copy.
    private var externalBitrate: Int?
    @Published private(set) var unblockSource: String? {
        didSet {
            if unblockSource == nil { externalQualityTitle = nil; externalBitrate = nil }
            if unblockSource != nil {
                audioQualityBadgeState = .externalSource
            } else if oldValue != nil, let servedQuality, !servedQuality.isEmpty {
                audioQualityBadgeState = .quality(servedQuality)
            }
        }
    }
    @Published private(set) var isTrial = false
    /// 音质透明账本 for the current track (see QualityLedger).
    /// Only real resolution data is recorded; nil until the first
    /// resolve for a track lands.
    @Published private(set) var qualityLedger: QualityLedger?
    /// One delayed full-version relay attempt while a trial
    /// fragment plays （喵的接力）; cancelled on any track change.
    private var trialRelayTask: Task<Void, Never>?
    let clock = PlaybackClock()
    let lyricsCursor = LyricsCursor()
    let sleepTimer = SleepTimer()
    /// Passthrough to the clock so existing `progress` reads/writes keep working.
    var progress: TimeInterval {
        get { clock.progress }
        set { clock.progress = newValue }
    }
    @Published var repeatMode: RepeatMode = .off {
        didSet { UserDefaults.standard.set(repeatMode.rawValue, forKey: "player.repeat") }
    }

    @Published private(set) var shuffleEnabled = false
    @Published var volume: Float = 1 {
        didSet {
            applyEffectiveVolume()
            UserDefaults.standard.set(volume, forKey: "player.volume")
        }
    }

    /// Live volume update while a slider is being dragged: moves the audio
    /// gain immediately without publishing, so the player page (and lyrics
    /// page) is not re-evaluated on every drag tick. Callers commit the
    /// final value to `volume` on drag end, which publishes once and
    /// persists it.
    func setVolumeLive(_ value: Float) {
        // Same loudness trim as the committed volume, so letting
        // go of the slider does not jump.
        engine.volume = min(max(value * loudnessTrim, 0), 1)
    }

    @Published private(set) var isFMMode = false
    /// The QQ listening mode FM is playing; nil is the regular FM feed.
    @Published private(set) var qqFMSceneID: String?
    @Published private(set) var fmUpcoming: [Track] = []
    /// Where playback was most recently started from, newest first —
    /// surfaced as "Recently Played" in the Dock menu.
    @Published private(set) var recentContexts: [PlayContext] = []
    @Published private(set) var lyrics: ParsedLyrics? {
        didSet {
            lyricsRevision &+= 1
            updateLyricsCursor(at: livePlaybackTime)
            // Lyrics usually land after the track-change publish;
            // without this the widget / black card / island keep the
            // lyric-less snapshot and show no lyric at all. Arrival
            // is critical (not coalesced 2s) so the widget lyric
            // starts with the song; clearing needs no publish, the
            // track-change snapshot already has no lyric.
            if lyrics != nil {
                // Non-force: inside the merged track-change window
                // this only writes the snapshot and the single
                // pending reload picks the lyrics up.
                WidgetPublisher.publish(player: self)
            }
        }
    }
    private var lyricsRevision: UInt = 0
    private var lyricsSettingsObservation: AnyCancellable?
    private var mixWithOtherAppsObservation: AnyCancellable?
    @Published private(set) var lyricsLoadFailed = false
    @Published private(set) var lyricsSource: LyricsSource = .automatic
    @Published private(set) var resolvedLyricsSource: LyricsSource?
    @Published private(set) var lyricsSourceLoading = false
    private var lyricsRequestID = UUID()
    @Published var activePanel: RightPanel?
    @Published var showNowPlaying = false

    /// The list the player is walking through (shuffled or ordered).
    var activeQueue: [Track] { shuffleEnabled ? shuffledQueue : queue }

    var upcomingTracks: [Track] {
        guard !activeQueue.isEmpty, currentIndex >= 0 else { return playNextList }
        let rest = activeQueue.suffix(from: min(currentIndex + 1, activeQueue.count))
        return playNextList + Array(rest.prefix(200))
    }

    var hasCurrentTrack: Bool { currentTrack != nil }

    // MARK: - Engine

    /// The deck that is currently playing. A `var` (not `let`) because the
    /// AutoMix crossfade swaps in the preloaded deck at the seam.
    private var engine = AudioPlaybackDeck()
    private var lastPlaybackCheckpoint = ContinuousClock.now

    /// AutoMix fixed-crossfade state. Nil when no crossfade is armed. See the
    /// "AutoMix crossfade" section below for the lifecycle.
    private struct Crossfade {
        enum Phase { case arming, ready, fading }
        /// The preloaded deck, already playing the next song muted.
        let deck: AudioPlaybackDeck
        let track: Track
        let step: PlaybackAdvancePlan.Next
        let installationID: UUID
        let generation: Int
        let servedQuality: String?
        let durationMS: Int?
        let remoteURL: URL?
        let cacheLease: UUID?
        let external: ResolvedAudioSource?
        let unblockDisplayName: String?
        let externalQualityTitle: String?
        let bitrate: Int?
        let qishuiOption: AudioQualityOption?
        let fadeDuration: TimeInterval
        let fadeCurve: AutoMixFadeCurve
        var phase: Phase
        /// The smart-mix plan this crossfade executes, nil for a fixed
        /// crossfade. Carries the splice points (outgoingStartTime /
        /// incomingStartTime), the tempo ramps and the fade curve; the
        /// tick drives the fade with AutoMixTempoEnvelope /
        /// AutoMixFadeEnvelope / AutoMixEqualizerEnvelope when it is set,
        /// and with the fixed t-math otherwise.
        let plan: AutoMixTransitionPlan?
        /// Outgoing / incoming media positions when a smart fade started;
        /// the envelope progress is computed from the decks' actual media
        /// times against these anchors (MeloX's method), so pause/buffer
        /// does not advance the fade. Nil until a smart fade starts.
        var outgoingStartPosition: TimeInterval?
        var incomingStartPosition: TimeInterval?
        /// Monotonic envelope progress for a smart fade (never goes
        /// backwards when a deck's position jitters).
        var smartProgress: Double
        /// A user-initiated skip: the fade is anchored to the outgoing
        /// deck's position when the fade started, not to the outgoing
        /// song's end (which may be minutes away). False for the natural
        /// end-of-song fade.
        var isManual: Bool
        /// Outgoing position when a manual fade started; nil until it starts.
        var manualFadeStart: TimeInterval?
    }
    private var crossfade: Crossfade?

    /// An arm is in flight: one `armCrossfade` task is resolving + loading
    /// the next song. The 20ms tick must not spawn another one while it
    /// runs, or every tick in the 10s arm window would preload the same
    /// song again (duplicate API calls, duplicate buffering).
    private var crossfadeArming = false
    /// The in-flight arm task and the song it is preparing, so a
    /// manual cut can stop the duplicate deck load: the formal
    /// resolve joins the arm's single-flight races instead of
    /// buffering the same stream twice on two decks.
    private var crossfadeArmTask: (token: UUID, nextID: Int, task: Task<Void, Never>)?
    /// Pair (current, next) the early deck preload already attempted,
    /// so frequent prefetch updates do not re-resolve the same next
    /// song; a new pair (track/queue change) arms again.
    private var nextPreloadAttempted: (current: Int, next: Int)?

    /// A manual skip is waiting on its crossfade arm: if the arm fails, the
    /// 20ms tick falls back to the hard cut the user asked for, so a tap on
    /// next/previous never swallows the skip. Manual skips no longer arm
    /// (next()/previous() hard-cut directly), so nothing sets this anymore
    /// and the tick branches that read it are inert.
    private enum ManualSkipDirection { case next, previous }
    private var manualSkipPending: ManualSkipDirection?

    /// A tap on next/previous landed while a natural arm was already in
    /// flight: the arm's deck is for the same next song, so the fade starts
    /// as soon as it is ready instead of waiting for the song's end.
    /// Only beginManualCrossfade set this, and that function is gone, so
    /// the reads are inert.
    private var manualCrossfadeRequested = false

    /// Smart-mix planning: the coordinator analyzes + plans (MeloX's
    /// engine role) and hands the plan to the player through
    /// onTransitionPlanned; the player executes it through its existing
    /// crossfade machinery (smartCrossfadeTick), not through MeloX's deck
    /// controller — see that file's header note for why.
    private let autoMixCoordinator = AutoMixPlaybackCoordinator()

    /// On-demand whole-song downloads for smart-mix analysis (MeloX's
    /// staging, ported to the delegate): at most 3 staged files, in tmp,
    /// cleared when AutoMix is turned off.
    private let autoMixAnalysisDownloader = AutoMixAnalysisDownloader()

    /// A plan the coordinator delivered for the current pair, waiting for
    /// its arm window. One-shot: cleared on arm, on pair change, or on
    /// any crossfade cancellation.
    private var pendingSmartPlan: (context: PreparedAutoMixContext, plan: AutoMixTransitionPlan)?

    /// The pair that already spent its one smart-arm retry (see
    /// armCrossfade's defer). Only read for the pair it names, so a
    /// new pair is unaffected and it never needs clearing.
    private var smartArmRetryUsedFor: (outgoing: Int, incoming: Int)?

    /// Live playback position straight from the player, for smooth per-frame
    /// karaoke highlighting (the published `progress` is intentionally coarse).
    var livePlaybackTime: TimeInterval {
        if let pendingSeek, engine.itemID == pendingSeek.itemID { return pendingSeek.target }
        return engine.currentPlaybackTime ?? progress
    }
    private var pendingSeek: (target: TimeInterval, itemID: UUID)?
    /// Seek target chosen while the stream URL was still
    /// resolving (no engine item yet): the install that lands
    /// must start there, not at the position captured when
    /// resolution began.
    private var seekResumeOverride: (generation: Int, position: TimeInterval)?
    private var seekCompletion: (@MainActor () -> Void)?
    private var clockSampling: Task<Void, Never>?
    private var lyricsResync: Task<Void, Never>?
    private var streamCache: StreamingAudioCacheWriter?
    private var audioCacheLease: UUID?
    private var engineInstallationID = UUID()
    private var resolveGeneration = 0
    private var lyricsLoad: (trackID: Int, generation: Int, requestID: UUID, task: Task<Void, Never>)?
    private var consecutiveFailures = 0
    private var attemptedUnblockSources: Set<AudioSourceID> = []
    @Published private(set) var currentUnblockSourceID: AudioSourceID?
    /// The resolve generation that already spent its one reload after a
    /// failed item, so a reload that fails too gives up instead of looping.
    private var itemRetryGeneration: Int?
    /// Set when a failure skips to the next song, so that skip keeps counting
    /// toward the stop after five in a row instead of resetting it.
    private var advancingAfterFailure = false
    private var scrobbled = false
    private var reportingBitrate: Int?
    private let historyReporter = PlaybackHistoryReporter()
    private let kugouReporter = KugouPlaybackReporter()
    private let cloudHistoryReporter = CloudHistoryReporter()
    private var historySession: PlaybackHistoryReporter.Session?

    // MARK: - Offline playback (downloads)

    /// The song that could not play because it is not on this device.
    @Published var offlineIssue: OfflinePlaybackIssue?
    /// Held while the player item reads a downloaded file, so the download
    /// cannot be deleted from under it.
    private var offlinePlaybackLease: OfflinePlaybackLease?
    private var offlineScan: Task<Void, Never>?
    private var offlineScanID = UUID()
    private var networkState = DownloadNetworkState.unknown
    private var networkObservation: AnyCancellable?
    private var equalizerObservation: AnyCancellable?
    private var autoMixObservation: AnyCancellable?
    private var loudnessObservation: AnyCancellable?
    private var skipSilenceObservation: AnyCancellable?
    private var offlineActivatedScope: String?
    /// Set by an automatic advance and consumed by `startPlaying`: a song that
    /// turns out to be missing offline is skipped rather than reported.
    private var pendingAutoAdvance = false
    /// Request tokens for async advances: a pause (or a newer
    /// explicit play) invalidates a context load / FM advance
    /// that has not landed yet, so it cannot hijack playback
    /// after the listener already moved on.
    private var contextLoadRequest = 0
    private var fmAdvanceRequest = 0
    private var currentWasAdvanced = false

    // MARK: - Queue prefetch (song cache)

    /// Fills the cache with the next few songs while the network is free.
    private let queuePrefetcher = QueuePrefetcher()
    private var prefetchObservations: Set<AnyCancellable> = []
    private var prefetchUpdateScheduled = false

    private enum ResolvedURLLoadResult {
        case loaded
        case superseded
    }

    private init() {
        sleepTimer.onDeadlineReached = { [weak self] in
            self?.finishSleepFade()
            self?.pause()
        }
        sleepTimer.onFadeOutStart = { [weak self] in
            self?.beginSleepFade()
        }
        sleepTimer.onCancelled = { [weak self] in
            self?.cancelSleepFade()
        }
        sleepTimer.onStateChange = { [weak self] state in
            // "Stop after this track": drop any armed/fading
            // hand-over now — the smart fade swaps before the
            // outgoing song ends, so it would otherwise carry
            // playback into the next song and only stop there.
            if state == .endOfCurrentTrack { self?.cancelCrossfade() }
        }
        // The iPad uses the system volume control; avoid a second persisted
        // gain underneath it. Other layouts retain their in-app volume control.
        volume = UIDevice.current.userInterfaceIdiom == .pad
            ? 1 : (UserDefaults.standard.object(forKey: "player.volume") as? Float ?? 0.8)
        engine.volume = volume
        engine.setEqualizerConfiguration(SettingsManager.shared.equalizer.configuration)
        repeatMode = UserDefaults.standard.string(forKey: "player.repeat")
            .flatMap(RepeatMode.init) ?? .off

        #if os(iOS)
        do {
            try setSessionCategory(mixing: SettingsManager.shared.allowMixWithOtherApps)
            sessionMixesWithOthers = SettingsManager.shared.allowMixWithOtherApps
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            print("Failed to activate audio session: \(error)")
        }

        // Resume after interruptions (phone calls, WeChat voice messages, …).
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                self?.handleAudioInterruption(note)
            }
        }
        // Pause when the output route disappears (headphones unplugged).
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.kugouReporter.finish(position: self.engine.currentPlaybackTime ?? self.progress, completed: false)
            }
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self,
                      let reasonValue = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue),
                      reason == .oldDeviceUnavailable, self.isPlaying else { return }
                self.pause()
            }
        }
        #endif

        clockSampling = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                // 20 ms only while actually playing (lyric wipe /
                // crossfade timing). Paused or idle, 200 ms is plenty
                // to notice resume — a fixed 50 Hz wakeup forever was
                // pure main-thread churn behind every screen.
                let playing = self?.isPlaying == true && self?.currentTrack != nil
                try? await Task.sleep(for: .milliseconds(playing ? 20 : 200))
                guard !Task.isCancelled else { return }
                self?.samplePlaybackClock()
            }
        }

        lyricsSettingsObservation = SettingsManager.shared.$verbatimLyrics
            .removeDuplicates().dropFirst().sink { [weak self] enabled in
                guard let self else { return }
                // This switch changes presentation and lead time, not
                // the authored source timeline. @Published delivers before
                // the setting is stored, so use its incoming value explicitly.
                self.updateLyricsCursor(at: self.livePlaybackTime, wordByWord: enabled)
                self.lyricsCursor.seekRevision &+= 1
            }

        // The mix switch applies live. @Published delivers before the
        // setting is stored, and under rapid toggling several blocks
        // queue up — so each block reads the CURRENT value when it runs
        // instead of replaying the value captured when the sink fired.
        // That way every queued block converges on the latest switch
        // position, and the guard inside applyMixSetting coalesces
        // redundant applies. Deferred one runloop turn so didSet has
        // persisted the value before AudioPlayer.resume() re-reads it
        // from UserDefaults; applying synchronously let the resume
        // overwrite the new category with the stale one.
        mixWithOtherAppsObservation = SettingsManager.shared.$allowMixWithOtherApps
            .removeDuplicates().dropFirst().sink { [weak self] _ in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.applyMixSetting(mixing: SettingsManager.shared.allowMixWithOtherApps)
                }
            }

        NowPlayingManager.shared.attach(to: self)
        offlineActivatedScope = AccountStore.shared.offlineScope
        networkObservation = DownloadManager.shared.$network.removeDuplicates().sink { [weak self] network in
            self?.networkState = network
            // The network tier picker reads this: Wi-Fi tier on Wi-Fi, the
            // cellular tier on a metered connection.
            SettingsManager.shared.isCellularData = network.expensive
            self?.handleNetworkTypeChange(network)
        }
        // The equalizer curve applies live: dragging a band changes the sound
        // of the song that is already playing. objectWillChange fires before
        // the mutation lands, so the apply hops a turn to read the new curve.
        equalizerObservation = SettingsManager.shared.equalizer.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.engine.setEqualizerConfiguration(SettingsManager.shared.equalizer.configuration)
            }
        }
        // Turning AutoMix off mid-fade stops the crossfade; the current song
        // just plays out and advances normally.
        autoMixObservation = SettingsManager.shared.autoMix.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !SettingsManager.shared.autoMix.isEnabled else { return }
                self.cancelCrossfade()
                await self.autoMixAnalysisDownloader.clear()
            }
        }
        // Loudness normalization / skip-silence apply to the song
        // already playing, not only from the next track: toggling
        // either switch mid-song must be audible at once (or the
        // switch reads as a fake). @Published fires before the new
        // value lands, so read the incoming value.
        loudnessObservation = SettingsManager.shared
            .$loudnessNormalizationEnabled
            .removeDuplicates().dropFirst().sink { [weak self] enabled in
                guard let self else { return }
                if enabled, let profile = self.audioProfile {
                    self.loudnessTrim = profile.loudnessTrim
                } else {
                    self.loudnessTrim = 1
                    if enabled, self.audioProfile == nil {
                        self.loadAudioProfile(for: self.currentTrack)
                        return
                    }
                }
                self.applyEffectiveVolume()
            }
        skipSilenceObservation = SettingsManager.shared
            .$skipSilenceEnabled
            .removeDuplicates().dropFirst().sink { [weak self] enabled in
                guard let self, enabled,
                      let profile = self.audioProfile else {
                    if enabled { self?.loadAudioProfile(for: self?.currentTrack) }
                    return
                }
                // Tail silence is re-checked every clock tick; the
                // head only needs this one jump when switched on
                // while still inside the measured intro gap.
                if profile.headSilenceEnd > 0,
                   self.livePlaybackTime < profile.headSilenceEnd - 0.5 {
                    self.seek(to: profile.headSilenceEnd)
                }
            }
        // Smart-mix planning: the coordinator hands each plan to the
        // player once per pair; the player arms its spare deck from it
        // in smartCrossfadeTick.
        autoMixCoordinator.delegate = self
        autoMixCoordinator.onTransitionPlanned = { [weak self] context, plan in
            self?.pendingSmartPlan = (context, plan)
        }
        observePrefetchInputs()
        // The cache keeps its default limit until something writes to it, and
        // trims to that on every release; a cache-only session must not lose
        // songs on the way.
        if SettingsManager.shared.enableAudioCache {
            Task { try? await AudioCache.shared.enforce(maximumSizeMB: await SettingsManager.shared.effectiveAudioCacheSizeMB()) }
        }
        restoreState()
        // Restoring a paused session does not call startPlaying. Its lyrics
        // still need to load before the player is opened for the first time.
        Task { await loadCurrentLyricsIfNeeded() }
    }

    /// Set while the user drags the seek bar so the time observer doesn't fight the thumb.
    var isScrubbing = false

    #if os(iOS)
    private var wasPlayingBeforeInterruption = false
    /// The mix state the audio session is actually running with. The
    /// switch and the session can drift apart when a category change
    /// fails, so the toggle is reconciled against this, not the
    /// other way round.
    private var sessionMixesWithOthers = SettingsManager.shared.allowMixWithOtherApps

    /// Configures the audio session for the mix switch. The session
    /// does not allow the long-form policy together with `mixWithOthers`,
    /// so mixing uses the default policy and only the non-mixing case
    /// keeps long-form (AirPlay 2 routing).
    private func setSessionCategory(mixing: Bool) throws {
        try AVAudioSession.sharedInstance().setCategory(
            .playback, mode: .default,
            policy: mixing ? .default : .longFormAudio,
            options: mixing ? .mixWithOthers : [])
    }

    /// Re-applies the playback audio session (same category as launch, then
    /// active). Used by song recognition, which borrows the session for
    /// recording (.record / .playAndRecord) and must hand it back in
    /// playback shape — the session is otherwise only configured at launch,
    /// so leaving it in .record would break the next play.
    func reactivatePlaybackSession() {
        do {
            try setSessionCategory(mixing: sessionMixesWithOthers)
            try AVAudioSession.sharedInstance().setActive(true)
            NowPlayingManager.recordOwnershipDiagnostic(
                "会话已激活（混音开关\(sessionMixesWithOthers ? "开" : "关")）")
        } catch {
            // Not just a console print: a failed activation is
            // exactly how the island ends up owned by another
            // app, and the settings diagnostic is the only place
            // it can be seen on device.
            NowPlayingManager.recordOwnershipDiagnostic(
                "会话激活失败：\(error.localizedDescription)")
            print("Failed to reactivate audio session: \(error)")
        }
    }

    /// Applies a changed mix switch. Changing the policy can reroute the
    /// output, so a playing engine is paused first and resumed after the
    /// category is set; a paused player only changes the category, and
    /// the next playback starts under it. On failure the switch is put
    /// back to what the session really is.
    private func applyMixSetting(mixing: Bool) {
        guard mixing != sessionMixesWithOthers else { return }
        let wasPlaying = isPlaying
        if wasPlaying { engine.pause() }
        do {
            try setSessionCategory(mixing: mixing)
            sessionMixesWithOthers = mixing
        } catch {
            SettingsManager.shared.allowMixWithOtherApps = sessionMixesWithOthers
            ToastCenter.shared.show("切换同时播放失败，请稍后重试")
        }
        guard wasPlaying else { return }
        engine.play()
        isPlaying = engine.state == .playing || engine.state == .loading
        NowPlayingManager.shared.updateElapsed(progress, rate: isPlaying ? 1 : 0)
    }

    private func handleAudioInterruption(_ note: Notification) {
        guard let typeValue = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        switch type {
        case .began:
            wasPlayingBeforeInterruption = isPlaying
            if isPlaying {
                // Freeze decoding too, so resume can restart the hardware after
                // the system releases our audio session.
                engine.pause()
                isPlaying = false
                NowPlayingManager.shared.updateElapsed(progress, rate: 0)
                persistState()
            }
            // No resume here: resuming after an interruption is the
            // auto-resume switch's job (.ended below). A .began is a
            // hard interruption (call / Siri / alarm), and pausing
            // for it is correct.
        case .ended:
            let optionsValue = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            // Auto-resume is always on (the switch was removed):
            // after an interruption ends, resume if we were playing.
            let shouldResume = wasPlayingBeforeInterruption && options.contains(.shouldResume)
            wasPlayingBeforeInterruption = false
            guard shouldResume else { return }
            // Hand the session back in playback shape and re-claim
            // Now Playing, or the island can stay pointed at the
            // interrupting app (call / Siri / alarm).
            reactivatePlaybackSession()
            engine.play()
            isPlaying = engine.state == .playing || engine.state == .loading
            NowPlayingManager.shared.reassertOwnership(
                elapsed: progress, rate: isPlaying ? 1 : 0)
        @unknown default:
            break
        }
    }

    #endif

    // MARK: - Entry points

    /// - Parameter context: the place these tracks came from. Supplying it
    ///   lists that place in the Dock menu's recently played section; callers
    ///   playing an ad-hoc selection (search results, a single track) omit it.
    /// Plays `tracks` starting at `track` (or the first track). `startPosition`
    /// resumes the starting track from that point — used by song recognition,
    /// which plays a match from where the song was heard.
    func play(tracks: [Track], source: PlaySource, startAt track: Track? = nil,
              context: PlayContext? = nil, startPosition: TimeInterval = 0) {
        guard !tracks.isEmpty else { return }
        contextLoadRequest += 1
        // Any platform's songs may start here: startPlaying switches to the
        // song's platform account automatically (guest if none is saved),
        // so a mixed or other-platform queue never asks the user to switch.
        universalOwnerByIdentity = Dictionary(
            tracks.compactMap { track -> (String, String)? in
                guard let owner = Self.savedOwner(for: track) else { return nil }
                return (track.playbackIdentityKey, owner.id)
            }, uniquingKeysWith: { first, _ in first })
        tracks.forEach { PlatformMusicAPI.shared.restore($0) }
        if let context { recordRecent(context) }
        isFMMode = false
        queue = tracks
        self.source = source
        playNextList.removeAll()
        let startTrack = track ?? tracks[0]
        if shuffleEnabled {
            reshuffle(keeping: startTrack)
            currentIndex = 0
        } else {
            currentIndex = tracks.firstIndex(where: { $0.id == startTrack.id }) ?? 0
        }
        startPlaying(activeQueue[currentIndex], resumeAt: startPosition)
        qishuiContinuation.reset()
    }

    /// One queue across every platform: tap any song, the whole merged
    /// list plays through, switching accounts silently per song.
    func playUniversal(_ entries: [(track: Track, ownerID: String)], startAt start: Track) {
        guard !entries.isEmpty else { return }
        contextLoadRequest += 1
        universalOwnerByIdentity = Dictionary(entries.map { ($0.track.playbackIdentityKey, $0.ownerID) },
                                              uniquingKeysWith: { first, _ in first })
        entries.forEach { PlatformMusicAPI.shared.restore($0.track) }
        isFMMode = false
        queue = entries.map(\.track)
        source = .none
        playNextList.removeAll()
        if shuffleEnabled {
            reshuffle(keeping: start)
            currentIndex = 0
        } else {
            currentIndex = queue.firstIndex(where: { $0.playbackIdentityKey == start.playbackIdentityKey }) ?? 0
        }
        startPlaying(activeQueue[currentIndex])
        qishuiContinuation.reset()
    }

    func playQishuiScene(_ scene: QishuiListeningScene) {
        guard MusicProviderContext.shared.current == .qishui, pendingQishuiScene != scene else { return }
        pause()
        let outgoing = currentTrack
        let played = QishuiPlayedMedia(track: outgoing, position: progress)
        let state = QishuiMusicAPI.shared.feedState(.scene(scene))
        pendingQishuiScene = scene
        isLoadingQishuiFeed = true
        qishuiContinuation.load(state, excluding: [outgoing].compactMap { $0 },
                                played: [played].compactMap { $0 }) { [weak self] result in
            guard let self else { return }
            self.pendingQishuiScene = nil
            self.isLoadingQishuiFeed = false
            switch result {
            case .success(let batch):
                guard !batch.tracks.isEmpty else {
                    ToastCenter.shared.show(String(localized: "此场景暂无推荐歌曲"))
                    return
                }
                self.play(tracks: batch.tracks, source: .qishuiFeed(batch.state, playlistID: nil))
            case .failure(let error):
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func cancelQishuiFeedLoad() {
        qishuiContinuation.cancel()
        pendingQishuiScene = nil
        isLoadingQishuiFeed = false
    }

    /// Whether this track belongs to the platform in use.
    /// Checked BEFORE any queue mutation: advance/jump used to
    /// move currentIndex (or consume the play-next head) and
    /// only then discover the mismatch in startPlaying, leaving
    /// the index pointing at a song that never started.
    private func isCurrentProvider(_ track: Track) -> Bool {
        track.isLocalSourceTrack
            || (track.platformSong?.source.rawValue ?? "netease")
                == MusicProviderContext.shared.current.rawValue
    }
    /// The saved account that should play this song: the current account
    /// when it is on the song's platform, otherwise the first saved
    /// account on that platform. Nil means guest playback on that platform.
    private static func savedOwner(for track: Track) -> MusicAccount? {
        guard !track.isLocalSourceTrack else { return nil }
        let provider = track.platformSong.flatMap { MusicProvider(rawValue: $0.source.rawValue) } ?? .netease
        let manager = MusicAccountManager.shared
        if let currentID = manager.currentID,
           let current = manager.accounts.first(where: { $0.id == currentID }),
           current.provider == provider {
            return current
        }
        return manager.accounts.first { $0.provider == provider }
    }

    /// Every song is playable from wherever the user taps it: startPlaying
    /// switches to the song's platform account silently (or guest on that
    /// platform) instead of asking the user to switch first.
    private func canPlay(_ track: Track) -> Bool { true }

    func playTrack(_ track: Track) {
        if let idx = activeQueue.firstIndex(where: { $0 == track })
            ?? activeQueue.firstIndex(where: { $0.id == track.id }) {
            currentIndex = idx
            startPlaying(track)
        } else {
            play(tracks: [track], source: .none)
        }
    }

    /// Insert a track right after the current one.
    func addToPlayNext(_ track: Track, playNow: Bool = false) {
        playNextList.append(track)
        if playNow || currentTrack == nil {
            advanceToNext(userInitiated: true)
        } else {
            ToastCenter.shared.show(String(localized: "已添加到下一首播放"))
        }
    }

    /// Append several tracks to the play-next queue, in list order.
    func addToPlayNext(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        playNextList.append(contentsOf: tracks)
        if currentTrack == nil {
            advanceToNext(userInitiated: true)
        } else {
            ToastCenter.shared.show(String(localized: "已添加 \(tracks.count) 首到下一首播放"))
        }
    }

    func togglePlayPause() {
        if isLoadingQishuiFeed || fmLoadID != nil {
            pause()
            return
        }
        guard let track = currentTrack else { return }
        if !isPlaying, qishuiFeedDrained, source.qishuiFeed?.hasMore == true {
            advanceToNext(userInitiated: true)
            return
        }
        if isPlaying {
            pause()
            return
        } else if !engine.hasCurrentItem {
            zzTrace("toggle restart resumeAt=\(progress)")
            // Restored session: re-resolve the source.
            startPlaying(track, resumeAt: progress)
            return
        } else {
            // Claim the audio session before playing so the system
            // media island / lock card belong to Meowlody, not whichever
            // app played last while we were paused.
            reactivatePlaybackSession()
            engine.play()
            zzTrace("toggle engine.play state=\(engine.state) t=\(String(describing: engine.currentPlaybackTime)) progress=\(progress)")
            isPlaying = engine.state == .playing || engine.state == .loading
            if isPlaying { scrobbleStartIfNeeded() }
        }
        NowPlayingManager.shared.reassertOwnership(
            elapsed: progress, rate: isPlaying ? 1 : 0)
    }

    func pause(cancellingPendingAdvance: Bool = true) {
        if cancellingPendingAdvance {
            contextLoadRequest += 1
            fmAdvanceRequest += 1
            if offlineScan != nil {
                // A scan that lands after the pause would start
                // playing on its own.
                offlineScan?.cancel()
                offlineScan = nil
                offlineScanID = UUID()
                resolveGeneration += 1
            }
        }
        fmLoadID = nil
        cancelQishuiFeedLoad()
        if let resolution = trackResolution, resolution.generation == resolveGeneration {
            resolveGeneration += 1
            resolution.task.cancel()
            trackResolution = nil
            seekResumeOverride = nil
            clearEngine()
            releaseCurrentPlaybackResources()
        }
        engine.pause()
        // Pause the spare deck too, but keep the crossfade: MeloX's
        // pauseAll() only stops the decks, and the transition resumes
        // from where it stopped (the tick restarts the spare deck).
        crossfade?.deck.pause()
        isPlaying = false
        AudioSpectrum.shared.reset()
        NowPlayingManager.shared.reassertOwnership(elapsed: progress, rate: 0)
        persistState()
    }

    // MARK: - Sleep timer fade-out (1.1.7, 借鉴 Musify)

    private var sleepFadeTask: Task<Void, Never>?

    /// Ramps the live gain to silence over the timer's last
    /// 30 seconds (cosine curve), without touching the persisted
    /// volume. Cancelling the timer restores it at once.
    private func beginSleepFade() {
        sleepFadeTask?.cancel()
        sleepFadeGain = 1
        let steps = 60
        sleepFadeTask = Task { @MainActor [weak self] in
            for step in 1...steps {
                try? await Task.sleep(
                    for: .seconds(SleepTimer.fadeOutSeconds / Double(steps)))
                guard let self, !Task.isCancelled else { return }
                let t = Double(step) / Double(steps)
                // applyEffectiveVolume reads the live user volume
                // + loudness trim each step: dragging the volume
                // during the fade is honoured instead of
                // overwritten by a stale start.
                self.sleepFadeGain = Float(cos(t * .pi / 2))
                self.applyEffectiveVolume()
            }
        }
    }

    private func cancelSleepFade() {
        guard sleepFadeTask != nil else { return }
        sleepFadeTask?.cancel()
        sleepFadeTask = nil
        sleepFadeGain = nil
        applyEffectiveVolume()
    }

    /// Deadline reached: stop the ramp and restore the real
    /// volume so the next play is not silent.
    private func finishSleepFade() {
        sleepFadeTask?.cancel()
        sleepFadeTask = nil
        sleepFadeGain = nil
        applyEffectiveVolume()
    }

    // Manual skips cut straight to the next/previous song: MeloX's
    // next()/previous() bypass the auto-mix transition controller
    // entirely, and the fade only runs when a song ends on its own.
    func next() {
        advanceToNext(userInitiated: true)
    }

    func previous() {
        hardCutToPrevious()
    }

    /// A hard cut to the previous queue song, so a tap on previous
    /// never swallows the skip.
    private func hardCutToPrevious() {
        guard let idx = PlaybackAdvancePlan.previousIndex(
            queueCount: activeQueue.count, currentIndex: currentIndex,
            isFM: isFMMode, repeatMode: repeatMode),
              activeQueue.indices.contains(idx) else { return }
        currentIndex = idx
        startPlaying(activeQueue[idx])
    }

    /// Recomputes the current lyric line, publishing only on a change.
    /// Uses the same media-time basis as karaoke word highlighting.
    /// Cached "these lyrics carry word timing" — rescanning every
    /// line on the 20 ms clock tick was 50 full scans a second.
    private var wordTimingCache: (revision: UInt, hasWords: Bool)?

    private func updateLyricsCursor(at seconds: TimeInterval, wordByWord: Bool? = nil) {
        let hasWords: Bool
        if let wordTimingCache, wordTimingCache.revision == lyricsRevision {
            hasWords = wordTimingCache.hasWords
        } else {
            hasWords = lyrics?.lines.contains(where: { $0.words?.isEmpty == false }) == true
            wordTimingCache = (lyricsRevision, hasWords)
        }
        let wordTimed = (wordByWord ?? SettingsManager.shared.verbatimLyrics) && hasWords
        // Line lyrics lead by 0.2s. Authored word timing uses its original timestamps.
        lyricsCursor.synchronize(lyrics: lyrics, revision: lyricsRevision, at: seconds, playing: isPlaying && !isBuffering && pendingSeek == nil,
            rate: Double(engine.rate), duration: duration, advanceTime: wordTimed ? 0 : 0.2, timeOffset: lyricsTimeOffset)
    }

    /// After a user adjustment (progress, lyrics timing/source, audio quality),
    /// wait until the engine is actually rendering again, then re-anchor the
    /// lyrics to its media time. A few follow-up checks catch a stream that
    /// settles late; they only redraw when the lyric clock has drifted.
    private func scheduleLyricsResync() {
        lyricsResync?.cancel()
        lyricsResync = Task { @MainActor [weak self] in
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline {
                guard !Task.isCancelled, let self else { return }
                if self.pendingSeek == nil, !self.isBuffering, !self.isScrubbing,
                   self.engine.currentPlaybackTime != nil { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            for (index, delay) in [0, 400, 1200, 3000].enumerated() {
                if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                guard !Task.isCancelled, let self else { return }
                self.resyncLyricsToPlayback(force: index == 0)
            }
        }
    }

    private func resyncLyricsToPlayback(force: Bool) {
        guard !isScrubbing, pendingSeek == nil, !isBuffering,
              let seconds = engine.currentPlaybackTime, seconds.isFinite else { return }
        let drift = abs(lyricsCursor.playbackTime - lyricsTimeOffset - seconds)
        progress = seconds
        updateLyricsCursor(at: seconds)
        if force || drift > 0.12 {
            zzTrace("lyricsResync t=\(seconds) drift=\(drift) force=\(force)")
            lyricsCursor.seekRevision &+= 1
            NowPlayingManager.shared.updateElapsed(seconds, rate: Double(engine.rate))
        }
    }

    func seek(to seconds: TimeInterval, completion: (@MainActor () -> Void)? = nil) {
        guard seconds.isFinite else { return }
        // A scrub voids the preload's timing.
        cancelCrossfade()
        scheduleLyricsResync()
        cancelQishuiFeedLoad()
        qishuiFeedDrained = false
        cloudHistoryReporter.discontinuity()
        kugouReporter.willSeek(position: engine.currentPlaybackTime ?? progress)
        let target = min(max(0, seconds), duration > 0 ? duration : max(0, seconds))
        // Seeking back before the measured tail re-arms the
        // tail-silence skip for this play-through.
        if let tailStart = audioProfile?.tailSilenceStart, target < tailStart {
            tailSilenceSkippedTrackID = nil
        }
        zzTrace("seek target=\(target) item=\(engine.itemID != nil) state=\(engine.state) progress=\(progress)")
        progress = target
        guard let itemID = engine.itemID else {
            // No engine item: the seek cannot run, so it will never reach
            // finishSeek. Clear the scrub flag here, otherwise a drag that
            // ends on this path latches `isScrubbing` and freezes the
            // progress bar (samplePlaybackClock early-returns on it).
            isScrubbing = false
            if trackResolution?.generation == resolveGeneration {
                seekResumeOverride = (resolveGeneration, target)
            }
            updateLyricsCursor(at: target)
            lyricsCursor.seekRevision &+= 1
            persistState()
            completion?()
            return
        }
        seekCompletion?()
        pendingSeek = (target, itemID)
        seekCompletion = completion
        engine.seek(to: target)
        updateLyricsCursor(at: target)
        lyricsCursor.seekRevision &+= 1
        NowPlayingManager.shared.updateElapsed(target, rate: 0)
        // Rebuild the widget lyric timeline from the seek target
        // now — livePlaybackTime still reports the pre-seek
        // position until the engine lands.
        WidgetPublisher.publish(player: self, positionOverride: target,
                                forceCritical: true, seekPending: true)
        persistState()
    }

    /// Resolve first while the old stream keeps playing. Only swap after a
    /// usable URL arrives; the queue, lyrics and current play/pause state stay put.
    /// Set the playback tier for one network type (the "播放与音频" page's
    /// pickers). Mirrors MeloX's `selectPlaybackQuality`: the stored tier
    /// always changes, but the current song only reloads when the changed
    /// tier is the one in use right now.
    func setPlaybackQuality(_ quality: AudioQuality, forCellular: Bool) {
        let settings = SettingsManager.shared
        if forCellular {
            guard settings.cellularQuality != quality else { return }
            settings.cellularQuality = quality
        } else {
            guard settings.audioQuality != quality else { return }
            settings.audioQuality = quality
        }
        guard forCellular == settings.isCellularData else { return }
        Task { await switchAudioQuality(to: nil, alwaysHighest: settings.alwaysHighestAudioQuality) }
    }

    /// Wi-Fi ↔ cellular flip: if the tier in use actually changes, reload
    /// the current song at the new tier from where it stopped. The next song
    /// would pick the new tier up anyway; this makes the switch immediate.
    /// A local file has no tier to switch, and a trial-only or unblock-served
    /// stream cannot be compared by tier, so those stay put.
    private func handleNetworkTypeChange(_ network: DownloadNetworkState) {
        guard isPlaying, engine.hasCurrentItem, !isBuffering, !isSwitchingAudioQuality,
              network.connected, engine.sourceURL?.isFileURL != true else { return }
        let settings = SettingsManager.shared
        guard !settings.alwaysHighestAudioQuality else { return }
        let effective = network.expensive ? settings.cellularQuality : settings.audioQuality
        guard let served = servedQuality.flatMap(AudioQuality.init(rawValue:)),
              served != effective else { return }
        Task { await switchAudioQuality(to: nil, alwaysHighest: settings.alwaysHighestAudioQuality) }
    }

    /// Start a fresh ledger entry for a track, keeping the request
    /// that produced it. Called at track start; resolution paths
    /// fill the measured fields in as they land.
    private func beginQualityLedger(for track: Track) {
        var entry = QualityLedger()
        entry.trackIdentity = track.playbackIdentityKey
        entry.requestedTier = SettingsManager.shared.preferredPlaybackQuality.rawValue
        entry.alwaysHighest = SettingsManager.shared.alwaysHighestAudioQuality
        qualityLedger = entry
    }

    /// Merge measured fields into the current track's ledger.
    /// A stale entry (previous song) is replaced, never shown.
    private func updateQualityLedger(for track: Track,
                                     _ mutate: (inout QualityLedger) -> Void) {
        var entry = qualityLedger?.trackIdentity == track.playbackIdentityKey
            ? qualityLedger! : QualityLedger(trackIdentity: track.playbackIdentityKey)
        if entry.requestedTier == nil {
            entry.requestedTier = SettingsManager.shared.preferredPlaybackQuality.rawValue
            entry.alwaysHighest = SettingsManager.shared.alwaysHighestAudioQuality
        }
        mutate(&entry)
        qualityLedger = entry
    }

    /// Ledger rows for the quality badge panel; 未记录 when the
    /// current track has no recorded resolution yet.
    var qualityLedgerLines: [String] {
        guard let track = currentTrack,
              let entry = qualityLedger,
              entry.trackIdentity == track.playbackIdentityKey else {
            return ["音质账本", "未记录：这首歌还没有可展示的找源记录"]
        }
        return entry.lines
    }

    /// Whether the badge panel should offer the manual relay:
    /// trial fragment (see below).
    var canRelayToFullVersion: Bool {
        // Trial only: a full stream playing below the requested
        // tier upgrades through the existing tier switch, which
        // keeps the old stream until the replacement loads and
        // rolls back on failure. Relay loading clears the deck
        // first, so it must not gamble a working full stream.
        currentTrack != nil && isTrial
    }

    /// 喵的接力 (manual entry): find a full / higher-tier stream
    /// from another source and switch at the current position.
    /// Automatic quality upgrade mid-song is deliberately manual —
    /// an unprompted re-resolve can stall or land on a worse copy —
    /// while trial fragments also get one automatic attempt (see
    /// scheduleTrialRelay). Duration/version mismatches refuse.
    func relayToFullVersion() {
        guard let track = currentTrack else { return }
        let generation = resolveGeneration
        let position = livePlaybackTime
        let floorRank = isTrial ? -1
            : (servedQuality.flatMap(AudioQuality.init(rawValue:))?.unblockRank ?? -1)
        ToastCenter.shared.show(String(localized: "正在找完整版，接力中…"))
        Task {
            let loaded = await relayResolveAndLoad(
                track, generation: generation, resumeAt: position,
                bypassFailureMemory: true, requireRankAbove: floorRank)
            guard generation == resolveGeneration,
                  currentTrack?.playbackIdentityKey == track.playbackIdentityKey
            else { return }
            if !loaded {
                ToastCenter.shared.show(
                    String(localized: "没找到可接力的完整版"))
            }
        }
    }

    /// Relay resolve loop: resolve, gate on duration/version,
    /// load at `resumeAt`. A refused candidate excludes its source
    /// and the next source gets its turn (at most three rounds);
    /// playback is never restarted from zero by a relay.
    private func relayResolveAndLoad(_ track: Track, generation: Int,
                                     resumeAt: TimeInterval,
                                     bypassFailureMemory: Bool = false,
                                     requireRankAbove: Int? = nil) async -> Bool {
        var rejected = Set<AudioSourceID>()
        for _ in 0..<3 {
            guard generation == resolveGeneration else { return false }
            let started = Date()
            let resolution = await UnblockResolver.resolve(
                track,
                quality: SettingsManager.shared.preferredPlaybackQuality,
                excluding: bypassFailureMemory
                    ? rejected
                    : attemptedUnblockSources.union(rejected),
                bypassFailureMemory: bypassFailureMemory)
            attemptedUnblockSources.formUnion(resolution.attemptedSources)
            guard generation == resolveGeneration,
                  let source = resolution.source else { return false }
            if let requireRankAbove,
               (source.quality?.unblockRank ?? -1) <= requireRankAbove {
                rejected.insert(source.id)
                updateQualityLedger(for: track) {
                    $0.relayNote = "找到的\(source.displayName)音质不高于当前，未切"
                }
                continue
            }
            if let refusal = RelayValidation.refusalReason(track: track, source: source) {
                rejected.insert(source.id)
                updateQualityLedger(for: track) { $0.relayNote = refusal }
                continue
            }
            // Paused manual relay still switches (install keeps
            // the paused state); failure paths guard isPlaying
            // themselves before calling here.
            let loaded = await loadUnblockedSource(
                track, source, generation: generation,
                requiresActivePlayback: false, resumeAt: resumeAt)
            guard loaded else {
                // The deck was cleared for this candidate; give
                // the next source its turn instead of stopping.
                rejected.insert(source.id)
                continue
            }
            updateQualityLedger(for: track) {
                $0.raceElapsedSeconds = Date().timeIntervalSince(started)
                $0.relayNote = "已接力到\(source.displayName)，同进度继续"
            }
            ToastCenter.shared.show(String(localized: "已接力到\(source.displayName)，同进度继续"))
            return true
        }
        return false
    }

    /// Trial fragment playing: one automatic relay attempt after
    /// a short delay (membership/network may have changed since
    /// the race that settled for the fragment). Manual relay from
    /// the quality panel stays available either way.
    private func scheduleTrialRelay(for track: Track, generation: Int) {
        trialRelayTask?.cancel()
        trialRelayTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(25))
            guard let self, !Task.isCancelled,
                  generation == self.resolveGeneration,
                  self.isTrial, self.isPlaying,
                  self.currentTrack?.playbackIdentityKey == track.playbackIdentityKey
            else { return }
            _ = await self.relayResolveAndLoad(
                track, generation: generation,
                resumeAt: self.livePlaybackTime,
                bypassFailureMemory: true, requireRankAbove: -1)
        }
    }

    func switchAudioQuality(to quality: AudioQuality?, alwaysHighest: Bool) async {
        guard !isSwitchingAudioQuality else { return }
        let settings = SettingsManager.shared
        settings.alwaysHighestAudioQuality = alwaysHighest
        if let quality {
            // The player-page quality menu changes the tier for the network
            // in use right now (Wi-Fi tier on Wi-Fi, cellular tier on data).
            if settings.isCellularData { settings.cellularQuality = quality } else { settings.audioQuality = quality }
        }
        guard let track = currentTrack else { return }
        guard networkState.connected else {
            ToastCenter.shared.show("音质偏好已保存，联网播放时生效")
            return
        }
        guard engine.hasCurrentItem, !isBuffering else {
            ToastCenter.shared.show("音质偏好已保存，下次载入时生效")
            return
        }
        let generation = resolveGeneration
        let scope = offlineAccountScope
        isSwitchingAudioQuality = true
        defer { isSwitchingAudioQuality = false }
        do {
            let url: URL
            let served: String?
            var qishuiOption: AudioQualityOption?
            var bitrate: Int?
            var durationMS: Int?
            var trial = false
            var external: ResolvedAudioSource?
            if let sourceID = currentUnblockSourceID {
                // A gray track switches tiers on the source that is serving it.
                let resolution = await UnblockResolver.resolve(
                    track, quality: settings.preferredPlaybackQuality,
                    excluding: Set(AudioSourceID.allCases).subtracting([sourceID]))
                guard !Task.isCancelled, generation == resolveGeneration,
                      currentTrack?.id == track.id, scope == offlineAccountScope else { return }
                guard let resolved = resolution.source else {
                    ToastCenter.shared.show("当前音源暂不支持此音质，继续原音质播放")
                    return
                }
                url = resolved.url
                served = resolved.quality?.rawValue
                external = resolved
            } else {
                // With official sources off, custom sources go first; the
                // logged-in account's platform is the fallback when they
                // have nothing for this track.
                var fallbackURL: URL?
                var fallbackServed: String?
                if !settings.enableOfficialSource {
                    let resolution = await UnblockResolver.resolve(
                        track, quality: settings.preferredPlaybackQuality,
                        excluding: attemptedUnblockSources)
                    guard !Task.isCancelled, generation == resolveGeneration,
                          currentTrack?.id == track.id, scope == offlineAccountScope else { return }
                    if let resolved = resolution.source {
                        fallbackURL = resolved.url
                        fallbackServed = resolved.quality?.rawValue
                        external = resolved
                    }
                }
                if external == nil {
                    // Same ladder as track loading: try the picked tier, then each
                    // lower tier, instead of a single shot that fails outright
                    // when the endpoint returns nothing for the picked tier.
                    let result = try await NeteaseAPI.preferredSongURL(id: track.id,
                        quality: settings.preferredPlaybackQuality, alwaysHighest: alwaysHighest)
                    guard !Task.isCancelled, generation == resolveGeneration,
                          currentTrack?.id == track.id, scope == offlineAccountScope else { return }
                    guard let data = result, let address = data.url,
                          let platformURL = track.playbackURL(address) else {
                        ToastCenter.shared.show("当前歌曲或账号暂不支持此音质，继续原音质播放")
                        return
                    }
                    guard data.freeTrialInfo == nil || isTrial else {
                        ToastCenter.shared.show("此音质仅可试听，继续原音质完整播放")
                        return
                    }
                    fallbackURL = platformURL
                    fallbackServed = data.resolvedAudioQuality?.rawValue ?? data.level
                    qishuiOption = track.platformSong?.source == .qishui ? data.qishuiQualityOption : nil
                    bitrate = data.br > 0 ? data.br / 1000 : nil
                    durationMS = data.time
                    trial = data.freeTrialInfo != nil
                }
                // `url` / `served` are `let`: they must be assigned exactly once
                // on every path, so collect into temporaries first.
                guard let fallbackURL else { return }
                url = fallbackURL
                served = fallbackServed
            }
            let actual = served.flatMap(AudioQuality.init(rawValue:))
            if let served, served == servedQuality, external?.id == currentUnblockSourceID, trial == isTrial {
                if let actual, !alwaysHighest, actual != quality {
                    ToastCenter.shared.show("当前可播放音质为\(actual.displayName)")
                }
                return
            }
            let position = livePlaybackTime
            let previousURL = engine.sourceURL
            let previousQuality = servedQuality
            let previousQishuiQualityOption = servedQishuiQualityOption
            let previousBitrate = reportingBitrate
            let previousDuration = duration
            let previousTrial = isTrial
            let previousUnblock = unblockSource
            let previousExternalTitle = externalQualityTitle
            let previousExternalBitrate = externalBitrate
            let previousSourceID = currentUnblockSourceID
            // Hold a file lease until the replacement succeeds, so a cache trim
            // cannot remove the rollback file while the new stream is buffering.
            let previousCacheLease = audioCacheLease
            let previousOfflineLease = offlinePlaybackLease
            audioCacheLease = nil
            offlinePlaybackLease = nil
            var transferredPreviousLeases = false
            defer {
                isReplacingQualityStream = false
                if !transferredPreviousLeases {
                    if let previousCacheLease { releaseAudioCacheLease(previousCacheLease) }
                    if let previousOfflineLease {
                        Task { try? await OfflineStore.shared.release(previousOfflineLease) }
                    }
                }
            }
            isReplacingQualityStream = true
            progress = position
            servedQuality = served
            servedQishuiQualityOption = qishuiOption
            reportingBitrate = bitrate
            isTrial = trial
            unblockSource = external?.displayName
            externalQualityTitle = external?.title
            externalBitrate = external?.bitrate
            if let external { reportingBitrate = external.bitrate.map { $0 / 1000 } }
            currentUnblockSourceID = external?.id
            AudioSpectrum.shared.beginPreparing()
            let loaded = await loadResolvedURL(track, url: url, durationMS: durationMS,
                generation: generation, resumeAt: position)
            guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
            if case .loaded = loaded {
                updateQualityLedger(for: track) {
                    $0.requestedTier = SettingsManager.shared.preferredPlaybackQuality.rawValue
                    $0.alwaysHighest = alwaysHighest
                    $0.actualTier = served
                    $0.actualBitrateKbps = reportingBitrate
                    $0.isTrial = trial
                    $0.winner = external?.displayName ?? "官方"
                    if let external {
                        $0.scriptTier = external.quality?.rawValue
                        $0.scriptSource = external.displayName
                    } else {
                        $0.officialTier = served
                        $0.officialBitrateKbps = reportingBitrate
                        $0.officialTrialOnly = trial
                    }
                }
                scheduleLyricsResync()
                persistState()
                if let actual, !alwaysHighest, actual != quality {
                    ToastCenter.shared.show("当前可播放音质为\(actual.displayName)")
                }
            } else if let previousURL {
                servedQuality = previousQuality
                servedQishuiQualityOption = previousQishuiQualityOption
                reportingBitrate = previousBitrate
                duration = previousDuration
                NowPlayingManager.shared.updateMetadata(for: track, duration: duration)
                isTrial = previousTrial
                unblockSource = previousUnblock
                externalQualityTitle = previousExternalTitle
                externalBitrate = previousExternalBitrate
                currentUnblockSourceID = previousSourceID
                transferredPreviousLeases = true
                let restored = await installResolvedAsset(AVURLAsset(url: previousURL), for: track,
                    generation: generation, durationMS: nil,
                    remoteURL: previousURL.isFileURL ? nil : previousURL,
                    cacheLease: previousCacheLease, offlineLease: previousOfflineLease,
                    resumeAt: position)
                guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
                if case .loaded = restored {
                    scheduleLyricsResync()
                    ToastCenter.shared.show("音质切换失败，已恢复原音源")
                } else {
                    ToastCenter.shared.show("音质切换失败，请重试播放")
                }
            }
        } catch is CancellationError { return }
        catch {
            guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
            ToastCenter.shared.show("音质切换失败，继续原音质播放")
        }
    }

    private func finishSeek() {
        guard let pendingSeek, engine.itemID == pendingSeek.itemID else { return }
        self.pendingSeek = nil
        // Any seek completion unlatches the scrub flag, so a drag whose view
        // went away mid-seek cannot leave the progress bar frozen either.
        isScrubbing = false
        progress = livePlaybackTime
        zzTrace("finishSeek progress=\(progress)")
        updateLyricsCursor(at: progress)
        lyricsCursor.seekRevision &+= 1
        NowPlayingManager.shared.updateElapsed(progress, rate: Double(engine.rate))
        // Seek landed: rebuild the widget timeline from the real
        // position so its lyrics keep walking after a scrub.
        WidgetPublisher.publish(player: self, forceCritical: true)
        let completion = seekCompletion
        seekCompletion = nil
        completion?()
        persistState()
    }

    private func clearEngine() {
        // Any track change, quality switch or failure drops an armed
        // crossfade with it (the swap path tears the old deck down inline
        // instead, so it never passes through here).
        cancelCrossfade()
        engineInstallationID = UUID()
        engine.onStateChanged = nil
        engine.onSeekCompleted = nil
        engine.onEnded = nil
        engine.onFailure = nil
        pendingSeek = nil
        let completion = seekCompletion
        seekCompletion = nil
        engine.clear()
        engine.httpDataSink = nil
        isBuffering = false
        completion?()
    }

    /// Reanchor from the engine before showing lyrics after system overlays or
    /// background suspension; a projected clock may span missed engine events.
    func refreshPlaybackPresentation() {
        // Returning to the foreground: re-claim the system media
        // island so tapping it comes back to Meowlody. Foreground is
        // when a system-primary claim can actually land, and the
        // claim is the session activation — rewriting the info
        // dictionary alone (the old behaviour here) does not
        // take the island back from another app.
        if currentTrack != nil {
            if isPlaying { reactivatePlaybackSession() }
            NowPlayingManager.shared.reassertOwnership(
                elapsed: livePlaybackTime, rate: isPlaying ? 1 : 0)
        }
        samplePlaybackClock()
        updateLyricsCursor(at: livePlaybackTime)
        lyricsCursor.seekRevision &+= 1
    }

    private func samplePlaybackClock() {
        guard !isScrubbing, pendingSeek == nil,
              let seconds = engine.currentPlaybackTime, seconds.isFinite else { return }
        // Skip-silence (measured tail): advance once when playback
        // reaches the trailing silence, unless a crossfade already
        // owns the seam.
        if SettingsManager.shared.skipSilenceEnabled,
           crossfade == nil, isPlaying,
           let track = currentTrack,
           tailSilenceSkippedTrackID != track.id,
           let tailStart = audioProfile?.tailSilenceStart,
           seconds >= tailStart {
            tailSilenceSkippedTrackID = track.id
            advanceToNext(userInitiated: false)
            return
        }
        if isPlaying, engine.state == .playing {
            NowPlayingManager.shared.ownershipHeartbeat(elapsed: seconds)
        }
        samplePlaybackReporting(position: seconds, advancing: isPlaying && engine.state == .playing && !isBuffering)
        updateLyricsCursor(at: seconds)
        if let actualDuration = engine.playbackDuration(referenceDuration: currentTrack?.duration ?? duration), abs(actualDuration - duration) > 0.1 {
            duration = actualDuration
            if let track = currentTrack { NowPlayingManager.shared.updateMetadata(for: track, duration: duration) }
        }
        if abs(seconds - progress) > 0.45 {
            progress = seconds
            NowPlayingManager.shared.updateElapsed(seconds, rate: Double(engine.rate))
        }
        if isPlaying, lastPlaybackCheckpoint.duration(to: .now) >= .seconds(20) { persistState() }
        crossfadeTick()
    }

    func toggleShuffle() {
        guard !isFMMode else { return }
        // A reshuffle invalidates the preloaded next song.
        cancelCrossfade()
        shuffleEnabled.toggle()
        guard let current = currentTrack else { return }
        if shuffleEnabled {
            reshuffle(keeping: current)
            currentIndex = 0
        } else {
            currentIndex = queue.firstIndex(where: { $0.id == current.id }) ?? 0
        }
    }

    func cycleRepeatMode() {
        guard !isFMMode else { return }
        // The armed preload assumed the old repeat mode (single-repeat must
        // never crossfade; list-repeat wraps).
        cancelCrossfade()
        repeatMode = repeatMode.next
    }

    /// Jump to a track in the upcoming list (queue panel click).
    func jumpTo(_ track: Track) {
        if let nextIdx = playNextList.firstIndex(where: { $0.id == track.id }) {
            playNextList.removeSubrange(0...nextIdx)
            startPlaying(track)
            return
        }
        // Prefer the upcoming occurrence: a repeated song's
        // first match can be the current/history row, and
        // jumping there replays backwards instead of forward.
        let idx = activeQueue.indices.first {
            $0 > currentIndex && activeQueue[$0].id == track.id
        } ?? activeQueue.firstIndex(where: { $0.id == track.id })
        if let idx {
            currentIndex = idx
            startPlaying(track)
        }
    }

    func removeFromUpcoming(_ track: Track) {
        if let idx = playNextList.firstIndex(where: { $0.id == track.id }) {
            playNextList.remove(at: idx)
            return
        }
        // Only an upcoming occurrence may be removed. The old
        // first-match removal could delete the CURRENT song
        // from both queues (duplicate id later in the queue),
        // leaving currentIndex pointing at the next song.
        guard let idx = activeQueue.indices.first(where: {
            $0 > currentIndex && activeQueue[$0].id == track.id
        }) else { return }
        removeQueueRow(at: idx, trackID: track.id)
    }

    /// Queue rows carry their occurrence, so a repeated song selects the row
    /// the listener clicked rather than its first occurrence.
    func jumpToUpcoming(at index: Int, matching trackID: Int) {
        guard let selected = upcomingCandidate(at: index, matching: trackID) else { return }
        switch selected.origin {
        case .inserted(let offset):
            playNextList.removeSubrange(0...offset)
        case .queue(let offset):
            if !playNextList.isEmpty { playNextList.removeAll() }
            currentIndex = offset
        case .fm: return
        }
        startPlaying(selected.track)
    }

    /// Removes the row itself: a repeated song leaves the occurrence the
    /// listener chose, not its first one, so the current index stays put.
    func removeUpcoming(at index: Int, matching trackID: Int) {
        guard let selected = upcomingCandidate(at: index, matching: trackID) else { return }
        switch selected.origin {
        case .inserted(let offset): playNextList.remove(at: offset)
        case .queue(let offset): removeQueueRow(at: offset, trackID: selected.track.id)
        case .fm: return
        }
    }

    /// Match the displayed snapshot so a drag cannot edit a different row if
    /// playback advances before it is dropped. Index-based movement preserves
    /// separate occurrences of the same song.
    @discardableResult
    func moveUpcoming(from offsets: IndexSet, to destination: Int, matching trackIDs: [Int]) -> Bool {
        guard !isFMMode, upcomingTracks.map(\.id) == trackIDs,
              offsets.allSatisfy({ trackIDs.indices.contains($0) }),
              (0...trackIDs.count).contains(destination),
              let reordered = PlaybackQueuePlan.reorderingUpcoming(
                queue: activeQueue, currentIndex: currentIndex, inserted: playNextList,
                from: offsets, to: destination
              ) else { return false }
        if shuffleEnabled {
            // Keep the canonical order's membership in sync when priority
            // entries are promoted; only the active shuffled order is edited.
            queue.append(contentsOf: playNextList)
            shuffledQueue = reordered
        } else {
            queue = reordered
        }
        playNextList.removeAll()
        persistState()
        return true
    }

    /// The row sits after the current index in the active order; the other
    /// order drops one copy of the same song so both stay the same length.
    private func removeQueueRow(at offset: Int, trackID: Int) {
        if shuffleEnabled {
            shuffledQueue.remove(at: offset)
            if let idx = queue.firstIndex(where: { $0.id == trackID }) { queue.remove(at: idx) }
        } else {
            queue.remove(at: offset)
            if let idx = shuffledQueue.firstIndex(where: { $0.id == trackID }) { shuffledQueue.remove(at: idx) }
        }
    }

    /// The row at `index` of `upcomingTracks`, if it still shows `trackID`.
    private func upcomingCandidate(at index: Int, matching trackID: Int) -> PlaybackQueueCandidate? {
        let candidates = PlaybackQueuePlan.next(queue: activeQueue, currentIndex: currentIndex, inserted: playNextList,
                                                fm: [], isFM: false, repeatAll: false, limit: max(0, index + 1))
        guard candidates.indices.contains(index), candidates[index].track.id == trackID else { return nil }
        return candidates[index]
    }

    // MARK: - Personal FM

    func startFM(qqScene: QQMusicRecommendationMode? = nil) {
        let switchesScene = qqScene?.id != qqFMSceneID
        guard fmLoadID == nil, !isFMMode || !isPlaying || switchesScene else { return }
        if MusicProviderContext.shared.current == .qq {
            PlatformMusicAPI.shared.resetQQFM(scene: qqScene)
            // Songs prefetched for another mode must not play in this one.
            if switchesScene { fmUpcoming = [] }
            qqFMSceneID = qqScene?.id
        }
        qishuiContinuation.reset()
        qishuiFeedDrained = false
        recordRecent(.fm)
        isFMMode = true
        shuffleEnabled = false
        repeatMode = .off
        queue = []
        shuffledQueue = []
        playNextList = []
        currentIndex = -1
        source = .none
        contextLoadRequest += 1
        requestFMAdvance()
    }

    private func requestFMAdvance() {
        fmAdvanceRequest += 1
        let request = fmAdvanceRequest
        Task { await fmAdvance(request: request) }
    }

    func fmNext() {
        guard isFMMode else { return }
        requestFMAdvance()
    }

    func fmTrash() {
        guard isFMMode, let track = currentTrack else { return }
        fmAdvanceRequest += 1
        let request = fmAdvanceRequest
        Task {
            await fmAdvance(request: request)
            try? await NeteaseAPI.fmTrash(id: track.id)
        }
    }

    private func fmAdvance(request: Int? = nil) async {
        guard isFMMode, fmLoadID == nil,
              request == nil || request == fmAdvanceRequest else { return }
        if usesOfflineQueue {
            advanceOffline()
            return
        }
        if fmUpcoming.isEmpty {
            // Internal pause while refilling: it must not
            // invalidate this very advance.
            pause(cancellingPendingAdvance: false)
            let requestID = UUID()
            fmLoadID = requestID
            let refill = await PersonalFMRefill.load { self.fmLoadID == requestID }
            if refill == .superseded { return }
            if case .loaded(let tracks) = refill { fmUpcoming = tracks }
            fmLoadID = nil
        }
        guard !fmUpcoming.isEmpty,
              request == nil || request == fmAdvanceRequest else { return }
        let track = fmUpcoming.removeFirst()
        pendingAutoAdvance = true
        startPlaying(track)
        if fmUpcoming.isEmpty {
            let generation = resolveGeneration
            if let more = try? await NeteaseAPI.personalFM(),
               isFMMode, fmLoadID == nil, generation == resolveGeneration {
                fmUpcoming.append(contentsOf: more)
            }
        }
    }

    // MARK: - Advancing

    private func advanceToNext(userInitiated: Bool) {
        if pendingQishuiScene != nil { cancelQishuiFeedLoad() }
        let step = PlaybackAdvancePlan.next(
            queueCount: activeQueue.count, currentIndex: currentIndex,
            hasPlayNext: !playNextList.isEmpty, isFM: isFMMode,
            offlineHasCandidates: usesOfflineQueue && !nextCandidates().isEmpty,
            repeatMode: repeatMode, qishuiFeed: source.qishuiFeed,
            isLoadingQishuiFeed: isLoadingQishuiFeed)
        // No platform precheck: a next song from another platform switches
        // accounts automatically in startPlaying instead of stopping here.
        // Manual skip reuses the preloaded next deck when it is ready
        // for exactly this step: no cold resolve, no re-buffer. The
        // outgoing scrobble settles here (completeCrossfade expects it
        // already settled, as at natural end).
        if userInitiated, let xf = crossfade,
           xf.phase == .ready || xf.phase == .fading,
           xf.generation == resolveGeneration, xf.step == step {
            scrobbleIfNeeded(completed: false)
            CutTiming.begin(trackName: xf.track.name)
            CutTiming.mark("预加载命中")
            completeCrossfade(xf)
            CutTiming.finish()
            return
        }
        switch step {
        case .offline:
            pendingAutoAdvance = !userInitiated
            advanceOffline()
        case .personalFM:
            requestFMAdvance()
        case .playNext:
            let track = playNextList.removeFirst()
            pendingAutoAdvance = !userInitiated
            startPlaying(track)
        case .queue(let idx):
            currentIndex = idx
            pendingAutoAdvance = !userInitiated
            startPlaying(activeQueue[idx])
        case .loadMoreQishui(let feed):
            loadMoreQishui(feed, userInitiated: userInitiated)
        case .endOfQueue:
            if userInitiated {
                ToastCenter.shared.show(String(localized: "已经是最后一首了"))
            } else {
                isPlaying = false
                NowPlayingManager.shared.updateElapsed(progress, rate: 0)
            }
        case .waitForQishui, .idle:
            break
        }
    }

    private func loadMoreQishui(_ state: QishuiFeedState, userInitiated: Bool) {
        pause()
        qishuiFeedDrained = true
        isLoadingQishuiFeed = true
        qishuiContinuation.record(currentTrack, position: progress)
        let excluded = PlaybackAdvancePlan.qishuiExclusions(
            queue: queue, playNext: playNextList, current: currentTrack)
        qishuiContinuation.load(state, excluding: excluded) { [weak self] result in
            guard let self else { return }
            self.isLoadingQishuiFeed = false
            let message: String
            switch result {
            case .success(let batch):
                self.source = self.source.withQishuiFeed(batch.state)
                let tracks = batch.tracks
                if !tracks.isEmpty {
                    self.queue.append(contentsOf: tracks)
                    if self.shuffleEnabled { self.shuffledQueue.append(contentsOf: tracks) }
                    self.advanceToNext(userInitiated: userInitiated)
                    return
                }
                message = String(localized: "汽水暂时没有新的推荐歌曲")
            case .failure(let error):
                message = error.localizedDescription
            }
            self.persistState()
            ToastCenter.shared.show(message)
        }
    }

    private func handleItemEnded() {
        scrobbleIfNeeded(completed: true)

        if sleepTimer.consumeEndOfCurrentTrack() {
            progress = duration
            updateLyricsCursor(at: duration)
            pause()
            clearEngine()
            releaseCurrentPlaybackResources()
            return
        }

        guard isPlaying else { return }

        if repeatMode == .one, !isFMMode {
            tailSilenceSkippedTrackID = nil
            scrobbled = false
            historySession = nil
            seek(to: 0)
            engine.play()
            isPlaying = true
            scrobbleStartIfNeeded()
            return
        }
        // A crossfade that is ready takes the seam: the next song is already
        // playing (muted, then faded in) on the spare deck.
        if tryCompleteCrossfade() { return }
        advanceToNext(userInitiated: false)
    }

    // MARK: - AutoMix crossfade (fixed + smart modes)

    /// The 20ms clock tick's crossfade work: fixed mode drives the
    /// preload + fade directly; smart mode plans through the coordinator
    /// and executes the plan with MeloX's envelopes. The swap happens
    /// in `handleItemEnded` when the outgoing song ends, or in the tick
    /// as soon as a fade completes (a smart transition at progress 1);
    /// the scrobble is settled exactly once before either swap.
    private func crossfadeTick() {
        guard SettingsManager.shared.autoMix.isEnabled,
              sleepTimer.state != .endOfCurrentTrack,
              isPlaying, !isFMMode, repeatMode != .one,
              currentTrack != nil,
              engine.state == .playing, !isBuffering,
              duration > 0 else {
            setAutoMixHandoverPreview(nil)
            return
        }
        updateAutoMixHandoverPreview()
        // A pause mid-fade pauses both decks; on resume the engine is
        // playing again but the spare deck is still paused, so restart
        // it here — the fade then continues from its frozen progress
        // (MeloX's resumeIncomingIfNeeded). Only the fading phase: a
        // ready deck is paused by design until the fade starts.
        if let xf = crossfade, xf.phase == .fading, xf.deck.state == .paused {
            xf.deck.play()
        }
        let config = SettingsManager.shared.autoMix.configuration
        if config.mode == .smart {
            // A fixed crossfade may be armed in smart mode (a manual skip
            // with no smart plan available): drive it with the fixed logic
            // instead of leaving it stranded.
            if let xf = crossfade, xf.plan == nil {
                fixedCrossfadeTick(config: config)
                return
            }
            smartCrossfadeTick(config: config)
            return
        }
        fixedCrossfadeTick(config: config)
    }

    /// Publish/clear the "next song about to join" preview. Runs on
    /// the 20 ms tick, so it only assigns when the name changes or
    /// the countdown moves by at least half a second.
    private func setAutoMixHandoverPreview(_ preview: AutoMixHandoverPreview?) {
        guard let preview else {
            if autoMixHandoverPreview != nil { autoMixHandoverPreview = nil }
            return
        }
        if let current = autoMixHandoverPreview,
           current.incomingSongName == preview.incomingSongName,
           abs(current.secondsUntilStart - preview.secondsUntilStart) < 0.5 {
            return
        }
        autoMixHandoverPreview = preview
    }

    private func updateAutoMixHandoverPreview() {
        // Once the fade itself is running the "混音中" pill owns the
        // slot; the preview is only for the approach.
        guard !isAutoMixTransitioning, let current = currentTrack else {
            setAutoMixHandoverPreview(nil)
            return
        }
        let config = SettingsManager.shared.autoMix.configuration
        let startTime: TimeInterval?
        let incomingName: String?
        let incomingArtworkURL: String?
        if let xf = crossfade {
            // Armed (or arming) handover: a smart plan knows its
            // splice point; a fixed fade starts one fade-duration
            // before the song ends.
            startTime = xf.plan?.outgoingStartTime
                ?? (duration - xf.fadeDuration)
            incomingName = xf.track.name
            incomingArtworkURL = xf.track.album.picUrl
        } else if config.mode == .smart, let pending = pendingSmartPlan,
                  pending.context.outgoingTrackID == current.id {
            // Plan delivered but not armed yet: its splice point is
            // real, and the incoming name comes from the queue (the
            // context only carries the ID).
            startTime = pending.plan.outgoingStartTime
            let incoming = upcomingTracks.first {
                $0.id == pending.context.incomingTrack.id
            } ?? upcomingTracks.first
            incomingName = incoming?.name
            incomingArtworkURL = incoming?.album.picUrl
        } else if config.mode == .fixed {
            startTime = duration - config.fixedDuration
            incomingName = upcomingTracks.first?.name
            incomingArtworkURL = upcomingTracks.first?.album.picUrl
        } else {
            // Smart mode with no plan yet: no honest countdown.
            startTime = nil
            incomingName = nil
            incomingArtworkURL = nil
        }
        guard let startTime, let incomingName, !incomingName.isEmpty else {
            setAutoMixHandoverPreview(nil)
            return
        }
        let seconds = startTime - livePlaybackTime
        guard seconds > 0, seconds <= 10 else {
            setAutoMixHandoverPreview(nil)
            return
        }
        setAutoMixHandoverPreview(AutoMixHandoverPreview(
            incomingSongName: incomingName, secondsUntilStart: seconds,
            incomingArtworkURL: incomingArtworkURL))
    }

    /// The fixed-crossfade tick: arm the preload, start the fade and ramp
    /// the two decks. Every branch is guarded so a half-armed crossfade
    /// can only ever fall back to the normal advance.
    private func fixedCrossfadeTick(config: AutoMixConfiguration) {
        let remaining = duration - livePlaybackTime
        guard remaining.isFinite else { return }
        if crossfade == nil {
            // A manual skip whose preload failed falls back to the hard cut
            // the user asked for, so the tap is never swallowed. This runs
            // before the arm-window guard: the skip was tapped mid-song.
            if let pending = manualSkipPending, !crossfadeArming {
                manualSkipPending = nil
                switch pending {
                case .next: advanceToNext(userInitiated: true)
                case .previous: hardCutToPrevious()
                }
                return
            }
            // Arm once, early enough to resolve + buffer the next song, but
            // late enough that the spare does not sit loaded for long.
            // Arm 20 s out, not 10: a VIP next song's prefetch race
            // alone can spend most of its 16 s budget, and arming
            // inside that window guaranteed a late preload and a
            // hard cut back into a cold resolve.
            guard remaining <= config.fixedDuration + 20, remaining > config.fixedDuration,
                  duration > config.fixedDuration + 5 else { return }
            guard !crossfadeArming else { return }
            // Resolve the next song here (was inside armCrossfade): the arm
            // only preloads; the plan decides what "next" is.
            guard let target = manualCrossfadeTarget(direction: .next) else { return }
            startArmCrossfade(generation: resolveGeneration, currentID: currentTrack?.id,
                              isManual: false, step: target.step, nextTrack: target.track)
            return
        }
        guard var xf = crossfade else { return }
        switch xf.phase {
        case .arming:
            break
        case .ready:
            // A manual skip starts its fade as soon as the deck is ready —
            // mid-song, not at the outgoing song's end.
            if xf.isManual || manualCrossfadeRequested {
                guard xf.deck.state == .playing || xf.deck.state == .paused else { return }
                manualCrossfadeRequested = false
                manualSkipPending = nil
                xf.deck.play()
                xf.isManual = true
                xf.manualFadeStart = livePlaybackTime
                xf.phase = .fading
                crossfade = xf
            } else {
                guard remaining <= config.fixedDuration else { return }
                guard xf.deck.state == .playing || xf.deck.state == .paused else { return }
                // Start the incoming deck from the top, muted; the ramp below
                // raises it as the outgoing deck falls.
                xf.deck.play()
                xf.phase = .fading
                crossfade = xf
            }
        case .fading:
            let now = livePlaybackTime
            let t: Double
            if xf.isManual, let fadeStart = xf.manualFadeStart {
                // Manual skip: the fade is anchored to the outgoing
                // position when the fade started.
                t = min(max((now - fadeStart) / xf.fadeDuration, 0), 1)
            } else {
                let fadeStart = duration - xf.fadeDuration
                t = min(max((now - fadeStart) / xf.fadeDuration, 0), 1)
            }
            // Outgoing keeps its measured loudness trim through the
            // fade (dropping it would jump the level at fade start);
            // the incoming song's trim is applied when its profile
            // loads after the swap.
            let base = volume * (sleepFadeGain ?? 1)
            let outgoingBase = min(max(volume * loudnessTrim, 0), 1)
                * (sleepFadeGain ?? 1)
            // MeloX's envelope: the progress is smoothstepped before the
            // cos/sin (equal-power) gains, so the fade eases in and out
            // instead of starting and ending abruptly.
            let gains = AutoMixFadeEnvelope.gains(at: t, curve: xf.fadeCurve)
            engine.volume = outgoingBase * gains.outgoing
            xf.deck.volume = base * gains.incoming
            // Publish the handover progress for the "混音中" pill
            // (same as the smart tick). At 1 the pill hides — the
            // branch below clears it, so only publish below 1.
            if t < 1 {
                autoMixTransitionProgress = t
                autoMixIncomingSongName = xf.track.name
            }
            if t >= 1 {
                // Fully handed over; the outgoing deck ends on its own and
                // its onEnded swaps the decks. The crossfade stays armed
                // until then, so the pill hides here on progress ≥ 1 —
                // otherwise it would stick at 100% until the tail ends.
                clearAutoMixTransitionStatus()
                xf.deck.volume = base
                engine.volume = 0
                if xf.isManual {
                    // The outgoing song has not ended: swap now, and settle
                    // its scrobble as skipped, the way a hard cut would.
                    // The installationID check keeps a natural end racing
                    // this branch from swapping twice.
                    guard let current = crossfade, current.installationID == xf.installationID else { return }
                    scrobbleIfNeeded(completed: false)
                    completeCrossfade(xf)
                    currentWasAdvanced = false
                    return
                }
            }
        }
    }

    /// The smart-crossfade tick: hand the current pair to the coordinator
    /// (it analyzes + plans and delivers the plan once), arm a delivered
    /// plan, and drive an armed smart crossfade with MeloX's envelopes.
    /// The plan's splice points decide when the fade starts and where the
    /// incoming song starts; progress comes from the decks' actual media
    /// times (pause/buffer does not advance it), gains from
    /// AutoMixFadeEnvelope, rates from AutoMixTempoEnvelope, and the bass
    /// swap from AutoMixEqualizerEnvelope — the same math as MeloX's deck
    /// controller, executed here because the player owns the decks. A
    /// fallback plan (analysis unavailable) has rates 1→1, so the same
    /// code degrades to a fixed crossfade at the plan's splice points.
    private func smartCrossfadeTick(config: AutoMixConfiguration) {
        // A manual skip whose arm failed falls back to the hard cut the
        // user asked for, so the tap is never swallowed (same as the
        // fixed path).
        if crossfade == nil, !crossfadeArming, let pending = manualSkipPending {
            manualSkipPending = nil
            switch pending {
            case .next: advanceToNext(userInitiated: true)
            case .previous: hardCutToPrevious()
            }
            return
        }
        // An armed smart crossfade is driven first: planning a new pair
        // while one is armed would be wasted work, and a vanished next
        // target must not stall a fade that is already running (the swap
        // still happens at the song's end).
        if let xf = crossfade, xf.plan != nil {
            driveSmartCrossfade(xf: xf)
            return
        }
        guard let current = currentTrack else { return }
        guard let target = manualCrossfadeTarget(direction: .next) else {
            // No next song: nothing to plan; drop any delivered plan.
            autoMixCoordinator.cancel()
            pendingSmartPlan = nil
            return
        }
        // A delivered plan for a different pair is stale: drop it.
        if let pending = pendingSmartPlan,
           pending.context.outgoingTrackID != current.id
            || pending.context.incomingTrack.id != target.track.id {
            pendingSmartPlan = nil
        }
        autoMixCoordinator.prepareIfNeeded(
            isEnabled: true, isPlaying: isPlaying,
            repeatsCurrentSong: repeatMode == .one,
            outgoingTrackID: current.id, outgoingDuration: duration,
            incomingTrackID: target.track.id, incomingDuration: target.track.duration,
            configuration: config
        )
        // Arm a delivered plan (once): the coordinator delivers it a
        // single time per pair; a failed arm just drops it and the natural
        // advance takes over — no retry loop.
        if let pending = pendingSmartPlan, crossfade == nil, !crossfadeArming {
            pendingSmartPlan = nil
            startArmCrossfade(generation: resolveGeneration, currentID: current.id,
                              isManual: false, step: target.step, nextTrack: target.track,
                              plan: pending.plan)
            return
        }
    }

    /// Drive one armed smart crossfade through its phases: start the fade
    /// at the plan's splice point (or at once for a manual skip), then
    /// ramp the two decks with MeloX's envelopes.
    private func driveSmartCrossfade(xf: Crossfade) {
        guard let plan = xf.plan else { return }
        var xf = xf
        switch xf.phase {
        case .arming:
            break
        case .ready:
            if xf.isManual || manualCrossfadeRequested {
                // A manual skip starts its fade as soon as the deck is
                // ready — mid-song, not at the outgoing song's end.
                guard xf.deck.state == .playing || xf.deck.state == .paused else { return }
                manualCrossfadeRequested = false
                manualSkipPending = nil
                xf.deck.play()
                xf.isManual = true
                xf.manualFadeStart = livePlaybackTime
                xf.outgoingStartPosition = livePlaybackTime
                xf.incomingStartPosition = xf.deck.currentPlaybackTime ?? plan.incomingStartTime
                xf.phase = .fading
                crossfade = xf
            } else {
                // Natural fade: start at the plan's splice point, not at
                // the outgoing song's end.
                guard livePlaybackTime >= plan.outgoingStartTime else { return }
                guard xf.deck.state == .playing || xf.deck.state == .paused else { return }
                xf.deck.play()
                xf.outgoingStartPosition = livePlaybackTime
                xf.incomingStartPosition = xf.deck.currentPlaybackTime ?? plan.incomingStartTime
                xf.phase = .fading
                crossfade = xf
            }
        case .fading:
            // The fade already finished on an earlier tick: the decks
            // hold their final state until the outgoing song ends and
            // the swap happens. Do not re-apply the envelope (at
            // progress 1 it would bend the outgoing deck back). The
            // pill hides on progress ≥ 1 even here, where the swap
            // has not run yet.
            if xf.smartProgress >= 1 {
                clearAutoMixTransitionStatus()
                return
            }
            // Progress from the decks' actual media times against the
            // anchors captured at fade start (MeloX's method).
            let outPosition = livePlaybackTime
            let inPosition = xf.deck.currentPlaybackTime ?? plan.incomingStartTime
            let outProgress = AutoMixTempoEnvelope.progress(
                forContentDuration: max(outPosition - (xf.outgoingStartPosition ?? plan.outgoingStartTime), 0),
                wallClockDuration: plan.duration, startRate: 1, endRate: plan.outgoingEndPlaybackRate)
            let inProgress = AutoMixTempoEnvelope.progress(
                forContentDuration: max(inPosition - (xf.incomingStartPosition ?? plan.incomingStartTime), 0),
                wallClockDuration: plan.duration, startRate: plan.incomingStartPlaybackRate, endRate: 1)
            var progress = min(max(min(outProgress, inProgress), 0), 1)
            progress = max(progress, xf.smartProgress)
            xf.smartProgress = progress
            // Crossfade is a value type: write the monotonic progress
            // back, or it resets to 0 on the next tick.
            crossfade = xf
            // Publish the handover progress for the "混音中" pill
            // (MeloX's onTransitionProgress). At 1 the pill hides —
            // the branch below (or completeCrossfade) clears it, so
            // only publish below 1.
            if progress < 1 {
                autoMixTransitionProgress = progress
                autoMixIncomingSongName = xf.track.name
            }
            let base = volume * (sleepFadeGain ?? 1)
            let outgoingBase = min(max(volume * loudnessTrim, 0), 1)
                * (sleepFadeGain ?? 1)
            let gains = AutoMixFadeEnvelope.gains(at: progress, curve: plan.fadeCurve)
            engine.volume = outgoingBase * gains.outgoing
            xf.deck.volume = base * gains.incoming
            engine.rate = AutoMixTempoEnvelope.playbackRate(
                at: progress, startRate: 1, endRate: plan.outgoingEndPlaybackRate)
            xf.deck.rate = AutoMixTempoEnvelope.playbackRate(
                at: progress, startRate: plan.incomingStartPlaybackRate, endRate: 1)
            let eq = AutoMixEqualizerEnvelope.adjustments(at: progress)
            engine.setAutoMixEqualizer(lowGain: eq.outgoing.low, midGain: eq.outgoing.mid, highGain: eq.outgoing.high)
            xf.deck.setAutoMixEqualizer(lowGain: eq.incoming.low, midGain: eq.incoming.mid, highGain: eq.incoming.high)
            if progress >= 1 {
                // Fully handed over: the incoming deck is at full volume
                // and rate 1 with a flat smart EQ. Swap now instead of
                // waiting for the outgoing song's muted tail to end —
                // MeloX's finish() discards those last bars by design.
                xf.deck.volume = base
                xf.deck.rate = 1
                xf.deck.resetAutoMixEqualizer()
                engine.volume = 0
                engine.rate = 1
                engine.resetAutoMixEqualizer()
                // The outgoing song has not ended: settle its scrobble
                // the way its end would have — skipped for a manual
                // skip, completed for a natural transition (it played
                // to its splice point). The installationID check keeps
                // a natural end racing this branch from swapping twice.
                // If the race already swapped, the pill still hides on
                // progress ≥ 1.
                guard let current = crossfade, current.installationID == xf.installationID else {
                    clearAutoMixTransitionStatus()
                    return
                }
                scrobbleIfNeeded(completed: !xf.isManual)
                completeCrossfade(xf)
                if xf.isManual { currentWasAdvanced = false }
                return
            }
        }
    }

    /// Resolve the next song and preload it into a spare deck, muted and
    /// paused, so the fade can start on time. Any failure leaves `crossfade`
    /// nil and the normal advance takes over at the end of the song.
    private func startArmCrossfade(generation: Int, currentID: Int?, isManual: Bool,
                                   step: PlaybackAdvancePlan.Next, nextTrack: Track,
                                   plan: AutoMixTransitionPlan? = nil,
                                   preloadOnly: Bool = false) {
        crossfadeArming = true
        let token = UUID()
        let task: Task<Void, Never> = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.armCrossfade(generation: generation, currentID: currentID,
                                     isManual: isManual, step: step, nextTrack: nextTrack,
                                     plan: plan, preloadOnly: preloadOnly, armToken: token)
        }
        crossfadeArmTask = (token, nextTrack.id, task)
    }

    private func armCrossfade(generation: Int, currentID: Int?, isManual: Bool,
                              step: PlaybackAdvancePlan.Next, nextTrack: Track,
                              plan: AutoMixTransitionPlan? = nil,
                              preloadOnly: Bool = false,
                              armToken: UUID? = nil) async {
        defer {
            // Only the arm that owns the flag clears it: a cancelled
            // arm finishing late must not unlock a newer arm.
            if armToken == nil || crossfadeArmTask?.token == armToken {
                crossfadeArming = false
                crossfadeArmTask = nil
            }
            // A failed arm must not leave a stale manual request behind:
            // the next natural arm would otherwise start a manual fade.
            if crossfade == nil { manualCrossfadeRequested = false }
            // A failed smart arm drops the delivered plan, and the
            // coordinator still thinks this pair is delivered, so
            // nothing would ever re-arm it. Reset the coordinator once
            // for this pair (MeloX clears the attempt when preparation
            // fails) so the next tick re-plans and re-arms; a second
            // failure leaves the pair to the normal advance instead of
            // retrying every tick.
            if crossfade == nil, plan != nil {
                let pair = (outgoing: currentID ?? -1, incoming: nextTrack.id)
                if smartArmRetryUsedFor.map({ $0 != pair }) ?? true {
                    smartArmRetryUsedFor = pair
                    autoMixCoordinator.cancel()
                }
            }
        }
        guard crossfade == nil, currentTrack?.id == currentID,
              generation == resolveGeneration, isPlaying, !isFMMode,
              sleepTimer.state != .endOfCurrentTrack,
              repeatMode != .one else { return }
        let config = SettingsManager.shared.autoMix.configuration
        // preloadOnly arms the spare deck for a fast manual skip /
        // gapless natural end even with AutoMix off; the fade tick
        // still only runs when AutoMix is enabled.
        guard config.isEnabled || preloadOnly else { return }
        guard nextTrack.id != currentID else { return }
        guard let asset = await resolveCrossfadeAsset(for: nextTrack) else { return }
        guard crossfade == nil, currentTrack?.id == currentID,
              generation == resolveGeneration, isPlaying else {
            if let lease = asset.cacheLease { releaseAudioCacheLease(lease) }
            return
        }
        let deck = AudioPlaybackDeck()
        deck.volume = 0
        // No sampleSink here: makeStreamingSink() replaces the shared
        // spectrum store, so arming a preload would point the progress
        // bar at this silent spare deck and freeze its rhythm for the
        // rest of the current song. installEngineCallbacks assigns
        // the sink when this deck actually becomes current.
        let installationID = UUID()
        deck.onEnded = { [weak self] in
            // The spare finished before the swap (its song is shorter than
            // the fade): drop the crossfade and let the outgoing song end
            // normally, which reloads the next song from the top.
            guard let self, let xf = self.crossfade,
                  xf.installationID == installationID,
                  xf.generation == self.resolveGeneration else { return }
            self.cancelCrossfade()
        }
        deck.onFailure = { [weak self] _ in
            guard let self, let xf = self.crossfade,
                  xf.installationID == installationID,
                  xf.generation == self.resolveGeneration else { return }
            self.cancelCrossfade()
        }
        let extendedBuffer = !asset.url.isFileURL
            && ["lossless", "hires", "jyeffect", "sky", "jymaster"].contains(asset.servedQuality ?? "")
        // A smart plan starts the incoming song at its splice point
        // (skipping a quiet intro / landing on a beat), not at the top.
        let loaded = await deck.load(asset.url, identifier: nextTrack.id,
                                     startAt: plan?.incomingStartTime ?? 0,
                                     autoplay: false, bufferDuration: extendedBuffer ? 16 : 8)
        guard loaded, crossfade == nil, currentTrack?.id == currentID,
              generation == resolveGeneration, isPlaying,
              engine.state == .playing else {
            deck.clear()
            if let lease = asset.cacheLease { releaseAudioCacheLease(lease) }
            return
        }
        // A manual skip tapped while this arm was in flight may want a
        // different song than the one armed here (the natural arm is
        // always for the next song; the user may have tapped previous):
        // drop the preload and let the tick fall back to the hard cut
        // for the right song. A missing target counts as a mismatch.
        if let pending = manualSkipPending {
            let matches = manualCrossfadeTarget(direction: pending)
                .map { $0.track.id == nextTrack.id && $0.step == step } ?? false
            if !matches {
                deck.clear()
                if let lease = asset.cacheLease { releaseAudioCacheLease(lease) }
                return
            }
        }
        crossfade = Crossfade(
            deck: deck, track: nextTrack, step: step, installationID: installationID,
            generation: generation, servedQuality: asset.servedQuality,
            durationMS: asset.durationMS, remoteURL: asset.remoteURL,
            cacheLease: asset.cacheLease, external: asset.external,
            unblockDisplayName: asset.unblockDisplayName,
            externalQualityTitle: asset.externalQualityTitle,
            bitrate: asset.bitrate, qishuiOption: asset.qishuiOption,
            fadeDuration: plan?.duration ?? config.fixedDuration,
            fadeCurve: plan?.fadeCurve ?? config.fadeCurve,
            phase: .ready,
            plan: plan,
            outgoingStartPosition: nil,
            incomingStartPosition: nil,
            smartProgress: 0,
            isManual: isManual || manualCrossfadeRequested,
            manualFadeStart: nil
        )
        // The arm carried the pending manual skip: the crossfade owns it
        // now, so the tick must not fall back to a hard cut.
        manualCrossfadeRequested = false
        manualSkipPending = nil
    }

    /// A playable asset for the next song, for the crossfade preload only.
    /// Same ladder as the normal load, trimmed: song cache, then the official
    /// URL (or the custom sources when official sources are off / the
    /// official call comes back empty). No toasts, no failure handling —
    /// nil just means "no crossfade this time".
    private struct CrossfadeAsset {
        let url: URL
        let servedQuality: String?
        let durationMS: Int?
        let remoteURL: URL?
        let cacheLease: UUID?
        let external: ResolvedAudioSource?
        let unblockDisplayName: String?
        let externalQualityTitle: String?
        let bitrate: Int?
        let qishuiOption: AudioQualityOption?
    }

    private func resolveCrossfadeAsset(for track: Track) async -> CrossfadeAsset? {
        let settings = SettingsManager.shared
        let quality = settings.preferredPlaybackQuality
        let alwaysHighest = settings.alwaysHighestAudioQuality

        func localAsset(_ cached: AudioCacheEntry) async -> CrossfadeAsset {
            let lease = await AudioCache.shared.retain(cached)
            let served = AudioQualityCheck.localLevel(
                url: cached.fileURL, reported: cached.metadata.servedQuality)
            var displayName: String?
            var title: String?
            if case .unblock(let source) = cached.metadata.source {
                displayName = source
                title = served.flatMap(AudioQuality.init(rawValue:)).map { tier in
                    if let bitrate = cached.metadata.servedBitrate {
                        return AudioQualityOption.unifiedTitle(
                            quality: tier, bitrate: Double(bitrate))
                    }
                    return AudioQualityOption.unifiedLocal(
                        url: cached.fileURL, quality: tier, duration: track.duration).title
                }
            }
            return CrossfadeAsset(
                url: cached.fileURL, servedQuality: served, durationMS: nil,
                remoteURL: nil, cacheLease: lease, external: nil,
                unblockDisplayName: displayName, externalQualityTitle: title,
                bitrate: nil, qishuiOption: nil
            )
        }

        // A cached copy beats the network. Under always-highest the
        // copy is the floor instead: top tier preloads at once, a
        // lower copy only preloads when the race cannot beat it, so
        // a manual swap never lands on a lower tier than the formal
        // ladder would have chosen.
        var localFloor: AudioCacheEntry?
        var localFloorRank = -1
        if settings.enableAudioCache {
            if alwaysHighest,
               let cached = try? await AudioCache.shared.fallbackEntry(for: track.id),
               let served = cached.metadata.servedQuality
                   .flatMap(AudioQuality.init(rawValue:)) {
                if served.unblockRank >= AudioQuality.hires.unblockRank {
                    return await localAsset(cached)
                }
                localFloor = cached
                localFloorRank = served.unblockRank
            } else if let cached = try? await AudioCache.shared.entry(
                for: track.id,
                requestedQuality: quality.rawValue,
                requiresServedQuality: MusicProviderContext.shared.current == .netease
                    && !usesOfflineQueue
            ), !cached.metadata.qualityRecheckDue() {
                // Downgraded + due: skip the low-quality copy so
                // the network resolve below can find a better
                // tier; the copy stays as fallback for main load.
                return await localAsset(cached)
            }
        }
        if !settings.enableOfficialSource {
            // Official sources off: custom sources only.
            let resolution = await UnblockResolver.resolve(
                track, quality: quality, excluding: [], purpose: .prefetch)
            if let localFloor,
               (resolution.source?.quality?.unblockRank ?? -1) <= localFloorRank {
                return await localAsset(localFloor)
            }
            guard let resolved = resolution.source else { return nil }
            return CrossfadeAsset(
                url: resolved.url, servedQuality: resolved.quality?.rawValue,
                durationMS: nil, remoteURL: resolved.url, cacheLease: nil,
                external: resolved, unblockDisplayName: nil,
                externalQualityTitle: nil, bitrate: resolved.bitrate.map { $0 / 1000 },
                qishuiOption: nil
            )
        }
        // Official and third-party sources race in parallel at
        // prefetch budget; a trial fragment never crossfades. The
        // official probe only asks for tiers above the local floor.
        let floorRank = alwaysHighest ? localFloorRank : -1
        let race = await UnblockResolver.raceWithOfficial(
            track: track, quality: quality, excluding: [], purpose: .prefetch
        ) {
            try await NeteaseAPI.preferredSongURL(
                id: track.id, quality: quality, alwaysHighest: alwaysHighest,
                floorRank: floorRank)
        }
        var raceRank = -1
        if let resolved = race.unblock {
            raceRank = resolved.quality?.unblockRank ?? -1
        } else if let data = race.data, data.freeTrialInfo == nil {
            raceRank = (race.officialQuality ?? data.resolvedAudioQuality)?.unblockRank ?? -1
        }
        if let localFloor, localFloorRank >= raceRank {
            return await localAsset(localFloor)
        }
        if let resolved = race.unblock {
            return CrossfadeAsset(
                url: resolved.url, servedQuality: resolved.quality?.rawValue,
                durationMS: nil, remoteURL: resolved.url, cacheLease: nil,
                external: resolved, unblockDisplayName: nil,
                externalQualityTitle: nil, bitrate: resolved.bitrate.map { $0 / 1000 },
                qishuiOption: nil
            )
        }
        guard let data = race.data, data.freeTrialInfo == nil, let url = race.url else { return nil }
        let remote = NeteaseCDNHost.preferred(for: url)
        return CrossfadeAsset(
            url: remote,
            servedQuality: race.officialQuality?.rawValue ?? data.resolvedAudioQuality?.rawValue ?? data.level,
            durationMS: data.time, remoteURL: remote, cacheLease: nil,
            external: nil, unblockDisplayName: nil, externalQualityTitle: nil,
            bitrate: data.br > 0 ? data.br / 1000 : nil,
            qishuiOption: track.platformSong?.source == .qishui ? data.qishuiQualityOption : nil
        )
    }

    /// Swap in the preloaded deck at the seam. Returns false when there is
    /// no crossfade ready, so the caller falls through to the normal advance.
    /// The swap adopts the next track's state (queue position, lyrics,
    /// metadata, scrobble, history) the same way `startPlaying` does — the
    /// only difference is the audio is already playing on the incoming deck,
    /// so nothing is resolved or reloaded.
    private func tryCompleteCrossfade() -> Bool {
        guard let xf = crossfade, xf.phase == .ready || xf.phase == .fading,
              xf.generation == resolveGeneration else { return false }
        completeCrossfade(xf)
        return true
    }

    private func completeCrossfade(_ xf: Crossfade) {
        guard canPlay(xf.track) else {
            cancelCrossfade()
            advanceToNext(userInitiated: false)
            return
        }
        crossfade = nil
        // The incoming song gets its own resolve generation:
        // sharing the outgoing one let its lyrics fetch, item
        // retry and failure handling leak across the seam
        // (same-id songs especially).
        resolveGeneration += 1
        let generation = resolveGeneration
        trackResolution = nil
        seekResumeOverride = nil
        attemptedUnblockSources.removeAll()
        itemRetryGeneration = nil
        offlineIssue = nil
        qishuiFeedDrained = false
        isBuffering = false
        clearAutoMixTransitionStatus()
        // The pair changed: the coordinator plans the next pair from
        // scratch, and any delivered plan for this pair is dead.
        autoMixCoordinator.cancel()
        pendingSmartPlan = nil
        let incoming = xf.deck
        let nextTrack = xf.track
        // Commit the queue step the peek promised.
        switch xf.step {
        case .queue(let idx):
            currentIndex = idx
        case .playNext:
            if playNextList.first?.id == nextTrack.id { playNextList.removeFirst() }
        default:
            // The peek only ever arms .queue/.playNext; anything else means
            // the state is stale — drop the spare and advance normally.
            incoming.clear()
            if let lease = xf.cacheLease { releaseAudioCacheLease(lease) }
            advanceToNext(userInitiated: false)
            return
        }
        // Stop the outgoing deck. This deliberately bypasses clearEngine():
        // that would cancel the crossfade state this swap is consuming.
        let outgoing = engine
        let rate = outgoing.rate
        outgoing.onStateChanged = nil
        outgoing.onSeekCompleted = nil
        outgoing.onEnded = nil
        outgoing.onFailure = nil
        outgoing.pause()
        outgoing.clear()
        // The outgoing track's cache writer and leases belong to it.
        releaseCurrentPlaybackResources()
        // Swap in.
        engine = incoming
        engineInstallationID = xf.installationID
        // The spare deck was built with the EQ curve from arm time; a curve
        // change during the fade must not leave the new song on stale gains.
        engine.setEqualizerConfiguration(SettingsManager.shared.equalizer.configuration)
        installEngineCallbacks(engine, for: nextTrack, generation: generation,
                               installationID: xf.installationID, sourceID: xf.external?.id,
                               remoteURL: xf.remoteURL, durationMS: xf.durationMS)
        if xf.plan != nil {
            // A smart transition ends with the incoming deck at rate 1
            // with a flat smart EQ; the outgoing deck's ramped rate must
            // not carry over to the new song (this also covers the
            // immediate swap when the user taps next mid-fade).
            engine.resetRate()
            engine.resetAutoMixEqualizer()
        } else if rate > 0 { engine.rate = rate }
        applyEffectiveVolume()
        // The swap may happen while the incoming deck never started (a
        // smart plan whose splice point was never reached before the
        // outgoing song ended): make sure it is playing.
        if engine.state != .playing { engine.play() }
        // Adopt the next track's state (mirrors startPlaying's tail; the
        // outgoing song's scrobble was already settled by handleItemEnded).
        currentWasAdvanced = true
        pendingAutoAdvance = false
        currentTrack = nextTrack
        playbackAccountID = AccountStore.shared.profile?.userId
        progress = incoming.currentPlaybackTime ?? 0
        duration = nextTrack.duration
        trialRelayTask?.cancel()
        trialRelayTask = nil
        beginQualityLedger(for: nextTrack)
        updateQualityLedger(for: nextTrack) {
            $0.actualTier = xf.servedQuality
            $0.actualBitrateKbps = xf.bitrate
            $0.winner = xf.external?.displayName ?? xf.unblockDisplayName ?? "官方/缓存"
            if let external = xf.external {
                $0.scriptTier = external.quality?.rawValue
                $0.scriptSource = external.displayName
            }
        }
        servedQuality = xf.servedQuality
        servedQishuiQualityOption = xf.qishuiOption
        reportingBitrate = xf.bitrate
        isTrial = false
        if let external = xf.external {
            currentUnblockSourceID = external.id
            unblockSource = external.displayName
            externalQualityTitle = external.title
            externalBitrate = external.bitrate
        } else {
            currentUnblockSourceID = nil
            unblockSource = xf.unblockDisplayName
            externalQualityTitle = xf.externalQualityTitle
            externalBitrate = nil
        }
        audioCacheLease = xf.cacheLease
        lyrics = nil
        resolvedLyricsSource = nil
        lyricsLoadFailed = false
        scrobbled = false
        historySession = nil
        isPlaying = true
        lyricsCursor.activeIndex = nil
        NowPlayingManager.shared.updateMetadata(for: nextTrack, duration: duration)
        updateLyricsCursor(at: progress)
        lyricsCursor.seekRevision &+= 1
        Task { await loadLyrics(for: nextTrack, generation: generation) }
        scrobbleStartIfNeeded()
        itemBecameReady(generation: generation)
        persistState()
    }

    /// Clear the published handover status (the "混音中" pill hides).
    /// Idempotent: assigning the same nil twice still publishes, so
    /// only touch it when it is set — the fixed tick re-enters its
    /// `t >= 1` branch every 20ms until the outgoing song ends.
    private func clearAutoMixTransitionStatus() {
        if autoMixTransitionProgress != nil {
            autoMixTransitionProgress = nil
            autoMixIncomingSongName = nil
        }
        setAutoMixHandoverPreview(nil)
    }

    /// Drop an armed crossfade and restore the outgoing deck's volume. The
    /// normal advance takes over at the end of the song. Called from
    /// clearEngine (any track change / quality switch / failure), seek,
    /// repeat/shuffle changes, and AutoMix-off. Pause no longer cancels:
    /// it only pauses both decks, and the fade resumes (MeloX's pauseAll).
    private func cancelCrossfade() {
        clearAutoMixTransitionStatus()
        // Any cancellation abandons a pending manual skip too: pause,
        // seek, a track change or AutoMix-off must not leave a stale
        // request that later fires a hard cut on its own.
        manualSkipPending = nil
        manualCrossfadeRequested = false
        // A cancellation also drops any delivered smart plan and resets
        // the coordinator, so the next pair plans from scratch. This runs
        // even when no crossfade is armed yet (a plan may be delivered
        // but unarmed).
        autoMixCoordinator.cancel()
        pendingSmartPlan = nil
        guard let xf = crossfade else { return }
        crossfade = nil
        xf.deck.onStateChanged = nil
        xf.deck.onSeekCompleted = nil
        xf.deck.onEnded = nil
        xf.deck.onFailure = nil
        xf.deck.clear()
        if let lease = xf.cacheLease { releaseAudioCacheLease(lease) }
        // The fade may have lowered the outgoing deck: put it back
        // (with its loudness trim, not bare user volume).
        applyEffectiveVolume()
        if xf.plan != nil {
            // A smart fade may have ramped the outgoing deck's rate and
            // bent its EQ: put both back before the song plays on alone.
            // resetRate (not the rate setter) so a paused deck stays paused.
            engine.resetRate()
            engine.resetAutoMixEqualizer()
        }
    }


    /// The deterministic target of a manual skip, if there is one. Next
    /// reuses the advance plan; previous uses the previous index. Anything
    /// else (FM / offline / queue end / Qishui) has no target, so the skip
    /// falls through to the hard cut.
    private func manualCrossfadeTarget(direction: ManualSkipDirection) -> (step: PlaybackAdvancePlan.Next, track: Track)? {
        switch direction {
        case .next:
            let step = PlaybackAdvancePlan.next(
                queueCount: activeQueue.count, currentIndex: currentIndex,
                hasPlayNext: !playNextList.isEmpty, isFM: isFMMode,
                offlineHasCandidates: usesOfflineQueue && !nextCandidates().isEmpty,
                repeatMode: repeatMode, qishuiFeed: source.qishuiFeed,
                isLoadingQishuiFeed: isLoadingQishuiFeed)
            switch step {
            case .queue(let idx):
                guard activeQueue.indices.contains(idx),
                      isCurrentProvider(activeQueue[idx]) else { return nil }
                return (step, activeQueue[idx])
            case .playNext:
                guard let first = playNextList.first, isCurrentProvider(first) else { return nil }
                return (step, first)
            default:
                return nil
            }
        case .previous:
            guard let idx = PlaybackAdvancePlan.previousIndex(
                queueCount: activeQueue.count, currentIndex: currentIndex,
                isFM: isFMMode, repeatMode: repeatMode) else { return nil }
            guard activeQueue.indices.contains(idx),
                  isCurrentProvider(activeQueue[idx]) else { return nil }
            return (.queue(index: idx), activeQueue[idx])
        }
    }

    // MARK: - Source resolution

    private func startPlaying(_ track: Track,
                              localLease: OfflinePlaybackLease? = nil, resumeAt: TimeInterval = 0) {
        if !isCurrentProvider(track) {
            // Other-platform song: switch to its platform in the background
            // (the queue's owning account when known, else a saved account
            // on that platform, else guest there), then play. The user is
            // never asked to switch platforms first.
            let provider = track.platformSong.flatMap { MusicProvider(rawValue: $0.source.rawValue) } ?? .netease
            let owner = universalOwnerByIdentity[track.playbackIdentityKey]
                .flatMap { ownerID in MusicAccountManager.shared.accounts.first { $0.id == ownerID } }
                ?? Self.savedOwner(for: track)
            universalSwitchGeneration += 1
            let generation = universalSwitchGeneration
            currentTrack = track
            duration = track.duration
            progress = resumeAt
            isPlaying = true
            isBuffering = true
            Task {
                // A switch already in flight makes select/browse return
                // without switching; wait it out instead of recursing.
                while MusicAccountManager.shared.isSwitching {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard generation == universalSwitchGeneration else { return }
                }
                do {
                    if let owner {
                        try await MusicAccountManager.shared.select(owner, preservePlayback: true)
                    } else {
                        try await MusicAccountManager.shared.browseAsGuest(provider, preservePlayback: true)
                    }
                } catch {
                    if generation == universalSwitchGeneration {
                        isBuffering = false
                        ToastCenter.shared.show(error.localizedDescription)
                    }
                    return
                }
                guard generation == universalSwitchGeneration,
                      currentTrack?.playbackIdentityKey == track.playbackIdentityKey else { return }
                startPlaying(track, localLease: localLease, resumeAt: resumeAt)
            }
            return
        }
        seekResumeOverride = nil
        fmLoadID = nil
        cancelQishuiFeedLoad()
        qishuiFeedDrained = false
        PlatformMusicAPI.shared.restore(track)
        offlineScan?.cancel()
        offlineScan = nil
        offlineScanID = UUID()
        offlineIssue = nil
        currentWasAdvanced = pendingAutoAdvance
        pendingAutoAdvance = false
        scrobbleIfNeeded(completed: false)
        // A preload arm still in flight for this (or another) song
        // stops loading its spare deck: the formal resolve below
        // joins the arm's single-flight races, so the stream is
        // resolved once and buffered once, on the deck that plays.
        crossfadeArmTask?.task.cancel()
        crossfadeArmTask = nil
        crossfadeArming = false
        clearEngine()
        releaseCurrentPlaybackResources()
        CutTiming.begin(trackName: track.name)
        currentTrack = track
        playbackAccountID = AccountStore.shared.profile?.userId
        progress = resumeAt
        duration = track.duration
        reportingBitrate = nil
        servedQishuiQualityOption = nil
        servedQuality = nil
        unblockSource = nil
        currentUnblockSourceID = nil
        attemptedUnblockSources.removeAll()
        isTrial = false
        trialRelayTask?.cancel()
        trialRelayTask = nil
        beginQualityLedger(for: track)
        lyrics = nil
        resolvedLyricsSource = nil
        lyricsLoadFailed = false
        scrobbled = false
        historySession = nil
        isPlaying = true
        lyricsCursor.activeIndex = nil
        // Before the URL is even resolved: holds the bars still rather than
        // letting them fall back to the decorative animation for the moment it
        // takes to find out whether this source can be tapped.
        AudioSpectrum.shared.beginPreparing()
        resolveGeneration += 1
        let generation = resolveGeneration
        if advancingAfterFailure {
            advancingAfterFailure = false
        } else {
            consecutiveFailures = 0
        }

        // Claim the session before publishing metadata: metadata
        // written while another app owns the active session does
        // not make us the Now Playing app, and buffering can take
        // seconds before the engine's own activation runs — the
        // island stayed on the previous app for that whole window
        // (and tapping it opened that app and stopped us).
        reactivatePlaybackSession()
        NowPlayingManager.shared.updateMetadata(for: track, duration: track.duration)
        persistState()

        trackResolution?.task.cancel()
        let resolution = Task {
            defer {
                if trackResolution?.generation == generation { trackResolution = nil }
            }
            await resolveAndLoad(track, generation: generation, localLease: localLease, resumeAt: resumeAt)
        }
        trackResolution = (generation, resolution)
        Task {
            await loadLyrics(for: track, generation: generation)
        }
    }

    /// The best copy of a song already in hand, for the
    /// always-highest ladder: a downloaded file, the song cache, or
    /// a probe-verified good address at the top tier.
    private enum HighestLocalFloor {
        case downloaded(OfflinePlaybackLease, rank: Int)
        case cached(AudioCacheEntry, rank: Int)
        case address(ResolvedAudioSource, rank: Int)

        var rank: Int {
            switch self {
            case .downloaded(_, let rank), .cached(_, let rank), .address(_, let rank):
                return rank
            }
        }
        var isLocalFile: Bool {
            if case .address = self { return false }
            return true
        }
    }

    private func highestLocalFloor(for track: Track, generation: Int,
                                   localLease: OfflinePlaybackLease?) async -> HighestLocalFloor? {
        var best: HighestLocalFloor?
        if let lease = await acquireOfflineLease(
            for: track, generation: generation, reusing: localLease,
            anyQuality: true, preferredQuality: AudioQuality.hires.rawValue) {
            let rank = AudioQuality(rawValue: lease.descriptor.identity.quality)?.unblockRank ?? -1
            if rank >= 0 {
                best = .downloaded(lease, rank: rank)
            } else {
                try? await OfflineStore.shared.release(lease)
            }
        }
        if SettingsManager.shared.enableAudioCache,
           let cached = try? await AudioCache.shared.fallbackEntry(for: track.id),
           let served = cached.metadata.servedQuality.flatMap(AudioQuality.init(rawValue:)),
           served.unblockRank > (best?.rank ?? -1) {
            releaseHighestLocalFloor(best)
            best = .cached(cached, rank: served.unblockRank)
        }
        // Only a top-tier verified address shortcuts the network
        // probe; a lower cached address stays with the normal race,
        // which can still chase a better tier around it.
        if networkState.connected,
           (best?.rank ?? -1) < AudioQuality.hires.unblockRank,
           let address = await UnblockResolver.verifiedCachedSource(
               for: track, aboveRank: AudioQuality.lossless.unblockRank),
           let quality = address.quality {
            releaseHighestLocalFloor(best)
            best = .address(address, rank: quality.unblockRank)
        }
        return best
    }

    private func releaseHighestLocalFloor(_ floor: HighestLocalFloor?,
                                          keeping keptLease: OfflinePlaybackLease? = nil) {
        guard case .downloaded(let lease, _)? = floor else { return }
        // A lease handed in by the caller stays the caller's to
        // release; the ladder below may still play from it.
        if lease.token == keptLease?.token { return }
        Task { try? await OfflineStore.shared.release(lease) }
    }

    private func playHighestLocalFloor(_ floor: HighestLocalFloor, for track: Track,
                                       generation: Int, resumeAt: TimeInterval) async {
        switch floor {
        case .downloaded(let lease, _):
            await playOfflineFile(lease, for: track, generation: generation, resumeAt: resumeAt)
        case .cached(let cached, _):
            let lease = await AudioCache.shared.retain(cached)
            guard generation == resolveGeneration else {
                releaseAudioCacheLease(lease)
                return
            }
            servedQuality = AudioQualityCheck.localLevel(
                url: cached.fileURL, reported: cached.metadata.servedQuality)
            if case .unblock(let source) = cached.metadata.source {
                unblockSource = source
                externalQualityTitle = cachedQualityTitle(cached, track: track)
            }
            _ = await installResolvedAsset(
                AVURLAsset(url: cached.fileURL), for: track, generation: generation,
                durationMS: nil, cacheLease: lease, resumeAt: resumeAt)
        case .address(let source, _):
            // If this address will not load, the failure path must
            // not resolve straight back to the same cached address.
            attemptedUnblockSources.insert(source.id)
            let origin = AudioSourceID(platform: UnblockQuery(track: track).origin)
            if source.id == origin {
                servedQuality = source.quality?.rawValue
                _ = await loadResolvedURL(track, url: source.url, durationMS: nil,
                                          generation: generation, resumeAt: resumeAt)
            } else {
                _ = await loadUnblockedSource(track, source, generation: generation,
                                              resumeAt: resumeAt)
            }
        }
    }

    /// - Parameter skipsLocalCopies: set when the downloaded or cached copy
    ///   just failed to play, so the reload fetches the song again instead
    ///   of the same file.
    private func resolveAndLoad(_ track: Track, generation: Int,
                                localLease: OfflinePlaybackLease? = nil,
                                skipsLocalCopies: Bool = false,
                                resumeAt: TimeInterval = 0) async {
        // User-owned track (local file / WebDAV): resolve directly,
        // before cache, custom sources or any platform request.
        if let localURL = LocalSourceStore.shared.playbackURL(for: track) {
            _ = await loadResolvedURL(track, url: localURL, durationMS: track.durationMS > 0 ? track.durationMS : nil,
                                      generation: generation, resumeAt: resumeAt)
            return
        }
        if track.isLocalSourceTrack {
            handleUnplayable(track, reason: String(localized: "本地文件或服务器歌曲不可用，请检查文件或服务器连接"))
            return
        }
        let settings = SettingsManager.shared
        // The first third-party failure reason in this load, for the
        // unplayable toast when nothing can serve the song.
        var unblockFailureReason: Error?
        // Always-highest checks what is already in hand before the
        // network: a downloaded copy, the song cache and the
        // verified good-address cache. A copy at the top tier plays
        // at once with no tier probing at all; a lower local copy
        // becomes the floor and the network is only asked for tiers
        // above it (in parallel), so a lower-tier prefetch never
        // silently overrides "always highest" and the tiers the
        // local copy already covers are never re-probed serially.
        var highestSource: SongURLData?
        if settings.alwaysHighestAudioQuality, track.platformSong?.source != .qishui,
           !skipsLocalCopies {
            // Official tier probe runs beside the local-floor check
            // instead of after it: serially, a slow verified-address
            // probe (up to 1.2 s) delayed the official answer by its
            // whole budget on every cut. Probing all tiers (no
            // floor) costs a few staggered calls the single-flight
            // registry already dedupes; the floor still wins below
            // whenever the network cannot beat it.
            let officialTask: Task<SongURLData?, Never>? =
                settings.enableOfficialSource && networkState.connected
                ? Task {
                    try? await NeteaseAPI.preferredSongURL(
                        id: track.id, quality: settings.preferredPlaybackQuality,
                        alwaysHighest: true)
                } : nil
            let floor = await highestLocalFloor(for: track, generation: generation,
                                                localLease: localLease)
            guard generation == resolveGeneration else {
                officialTask?.cancel()
                releaseHighestLocalFloor(floor, keeping: localLease)
                return
            }
            if let floor, floor.rank >= AudioQuality.hires.unblockRank {
                officialTask?.cancel()
                await playHighestLocalFloor(floor, for: track,
                                            generation: generation, resumeAt: resumeAt)
                return
            }
            if let officialTask {
                highestSource = await officialTask.value
                guard generation == resolveGeneration else {
                    releaseHighestLocalFloor(floor, keeping: localLease)
                    return
                }
                let probedRank = highestSource?.resolvedAudioQuality?.unblockRank ?? -1
                // A low-tier copy does not shortcut here: with the
                // official side dead, the third-party race below may
                // still find a much better tier, and the copy stays
                // reachable through the ladder's fallback.
                if let floor, floor.isLocalFile,
                   floor.rank >= AudioQuality.exhigh.unblockRank,
                   highestSource?.freeTrialInfo != nil || probedRank <= floor.rank {
                    // The network cannot beat the copy in hand (or
                    // only offers a trial above it): play the copy.
                    if case .cached(let cached, _) = floor,
                       cached.metadata.qualityRecheckDue() {
                        try? await AudioCache.shared.markQualityRechecked(trackID: track.id)
                    }
                    await playHighestLocalFloor(floor, for: track,
                                                generation: generation, resumeAt: resumeAt)
                    return
                }
            } else if let floor, floor.isLocalFile, !networkState.connected {
                await playHighestLocalFloor(floor, for: track,
                                            generation: generation, resumeAt: resumeAt)
                return
            }
            // The floor did not win: hand its lease back and let the
            // ladder below re-acquire at the resolved tier.
            releaseHighestLocalFloor(floor, keeping: localLease)
        }
        let quality = highestSource?.resolvedAudioQuality?.rawValue ?? highestSource?.level ?? settings.preferredPlaybackQuality.rawValue
        let cacheEnabled = SettingsManager.shared.enableAudioCache && !skipsLocalCopies

        // A downloaded copy beats the network, and is all there is without one.
        if !skipsLocalCopies, let lease = await acquireOfflineLease(for: track, generation: generation, reusing: localLease, preferredQuality: quality) {
            await playOfflineFile(lease, for: track, generation: generation, resumeAt: resumeAt)
            return
        }
        guard generation == resolveGeneration else { return }

        if cacheEnabled {
            do {
                if let cached = try await AudioCache.shared.entry(
                    for: track.id,
                    requestedQuality: quality,
                    requiresServedQuality: MusicProviderContext.shared.current == .netease && !usesOfflineQueue
                ) {
                    guard generation == resolveGeneration else { return }
                    // Quality-aware cache: a downgraded entry due for
                    // re-check goes back to the network once for a
                    // better tier. The low-quality copy stays on disk
                    // and `loadFallbackCache` still serves it if the
                    // network has nothing better.
                    if cached.metadata.qualityRecheckDue(), networkState.connected {
                        try? await AudioCache.shared.markQualityRechecked(trackID: track.id)
                    } else {
                    let lease = await AudioCache.shared.retain(cached)
                    guard generation == resolveGeneration else {
                        releaseAudioCacheLease(lease)
                        return
                    }
                    servedQuality = AudioQualityCheck.localLevel(url: cached.fileURL, reported: cached.metadata.servedQuality)
                    if case .unblock(let source) = cached.metadata.source {
                        unblockSource = source
                        externalQualityTitle = cachedQualityTitle(cached, track: track)
                    }
                    _ = await installResolvedAsset(
                        AVURLAsset(url: cached.fileURL),
                        for: track,
                        generation: generation,
                        durationMS: nil,
                        cacheLease: lease,
                        resumeAt: resumeAt
                    )
                    return
                    }
                }
            } catch {
                print("Audio cache lookup failed: \(error)")
            }
        }

        // Without a network, the cache is the last place to look.
        if usesOfflineQueue {
            if cacheEnabled, await loadFallbackCache(for: track, generation: generation, resumeAt: resumeAt) { return }
            guard generation == resolveGeneration else { return }
            unavailableOffline(track, generation: generation)
            return
        }

        CutTiming.mark("本地检查")
        var data: SongURLData?
        var resolvedURL: URL?
        var officialQuality: AudioQuality?
        var qishuiRefusal: Error?
        if !settings.enableOfficialSource {
            // Official sources off: custom sources first, the
            // logged-in account's platform only as fallback, and a
            // trial fragment last of all.
            let unblocked = await resolveAndLoadUnblocked(track, generation: generation, resumeAt: resumeAt)
            if unblockFailureReason == nil { unblockFailureReason = unblocked.failureReason }
            if unblocked.loaded { return }
            guard generation == resolveGeneration else { return }
            do {
                if let highestSource {
                    data = highestSource
                } else {
                    data = try await NeteaseAPI.preferredSongURL(id: track.id,
                        quality: SettingsManager.shared.preferredPlaybackQuality,
                        alwaysHighest: SettingsManager.shared.alwaysHighestAudioQuality)
                }
            } catch {
                guard generation == resolveGeneration else { return }
                if track.platformSong?.source == .qishui {
                    guard (error as? QishuiError)?.invitesUnblock == true else {
                        isPlaying = false
                        ToastCenter.shared.show(error.localizedDescription)
                        return
                    }
                    qishuiRefusal = error
                } else if ConnectivityFailure.matches(error) {
                    if let lease = await acquireOfflineLease(for: track, generation: generation, anyQuality: true) {
                        await playOfflineFile(lease, for: track, generation: generation, resumeAt: resumeAt)
                        return
                    }
                    guard generation == resolveGeneration else { return }
                    if usesOfflineQueue {
                        if cacheEnabled, await loadFallbackCache(for: track, generation: generation, resumeAt: resumeAt) { return }
                        guard generation == resolveGeneration else { return }
                        unavailableOffline(track, generation: generation)
                        return
                    }
                }
            }
            if let urlString = data?.url {
                resolvedURL = track.playbackURL(urlString)
            }
        } else {
            // Official and third-party sources race in parallel;
            // the chain order only decides who starts first. A full
            // stream meeting the requested tier wins at once, a
            // below-tier stream opens the catch-up window, and the
            // trial fragment plays only when nothing full exists.
            let preferred = SettingsManager.shared.preferredPlaybackQuality
            let alwaysHighest = SettingsManager.shared.alwaysHighestAudioQuality
            let prefetched = highestSource
            let raceStarted = Date()
            let race = await UnblockResolver.raceWithOfficial(
                track: track, quality: preferred, excluding: attemptedUnblockSources
            ) {
                if let prefetched { return prefetched }
                return try await NeteaseAPI.preferredSongURL(
                    id: track.id, quality: preferred, alwaysHighest: alwaysHighest)
            }
            guard generation == resolveGeneration else { return }
            attemptedUnblockSources.formUnion(race.attemptedSources)
            updateQualityLedger(for: track) {
                $0.raceElapsedSeconds = Date().timeIntervalSince(raceStarted)
                $0.attemptedSources = AudioSourceID.allCases
                    .filter { attemptedUnblockSources.contains($0) }
                    .map(\.displayName)
                if let data = race.data {
                    $0.officialTier = race.officialQuality?.rawValue
                        ?? data.resolvedAudioQuality?.rawValue ?? data.level
                    $0.officialBitrateKbps = data.br > 0 ? data.br / 1000 : nil
                    $0.officialTrialOnly = data.freeTrialInfo != nil
                }
                if let unblocked = race.unblock {
                    $0.scriptTier = unblocked.quality?.rawValue
                    $0.scriptSource = unblocked.displayName
                }
            }
            if unblockFailureReason == nil { unblockFailureReason = race.failureReason }
            if let unblocked = race.unblock {
                if await loadUnblockedSource(track, unblocked, generation: generation,
                                              resumeAt: resumeAt) {
                    return
                }
                guard generation == resolveGeneration else { return }
                // The winning address probed live but would not load:
                // fall back to the official answer rather than
                // declaring the track unplayable.
                data = try? await NeteaseAPI.preferredSongURL(
                    id: track.id, quality: preferred, alwaysHighest: alwaysHighest)
                if let urlString = data?.url {
                    resolvedURL = track.playbackURL(urlString)
                }
            } else {
                data = race.data
                resolvedURL = race.url
                officialQuality = race.officialQuality
                if resolvedURL == nil, let error = race.officialError {
                    if track.platformSong?.source == .qishui {
                        // Without membership or rights, third parties
                        // already had their chance in the race.
                        guard (error as? QishuiError)?.invitesUnblock == true else {
                            isPlaying = false
                            ToastCenter.shared.show(error.localizedDescription)
                            return
                        }
                        qishuiRefusal = error
                    } else if ConnectivityFailure.matches(error) {
                        // A download covers a request that died on
                        // the network.
                        if let lease = await acquireOfflineLease(for: track, generation: generation, anyQuality: true) {
                            await playOfflineFile(lease, for: track, generation: generation, resumeAt: resumeAt)
                            return
                        }
                        guard generation == resolveGeneration else { return }
                        if usesOfflineQueue {
                            if cacheEnabled, await loadFallbackCache(for: track, generation: generation, resumeAt: resumeAt) { return }
                            guard generation == resolveGeneration else { return }
                            unavailableOffline(track, generation: generation)
                            return
                        }
                    }
                }
            }
        }
        guard generation == resolveGeneration else { return }

        guard let url = resolvedURL else {
            // Official refused （无会员/无版权） or returned nothing:
            // third parties get a fresh race — no attempted-source
            // exclusion, no failure-memory veto — before any error.
            let retry = await resolveAndLoadUnblocked(
                track, generation: generation, resumeAt: resumeAt,
                bypassFailureMemory: true)
            if retry.loaded { return }
            guard generation == resolveGeneration else { return }
            if cacheEnabled, await loadFallbackCache(
                for: track,
                generation: generation,
                resumeAt: resumeAt
            ) {
                return
            }
            handleUnplayable(track, reason: qishuiRefusal?.localizedDescription ?? unblockFailureReason?.localizedDescription)
            return
        }

        servedQuality = officialQuality?.rawValue ?? data?.resolvedAudioQuality?.rawValue ?? data?.level
        servedQishuiQualityOption = track.platformSong?.source == .qishui ? data?.qishuiQualityOption : nil
        reportingBitrate = data.flatMap { $0.br > 0 ? $0.br / 1000 : nil }
        updateQualityLedger(for: track) {
            $0.officialTier = servedQuality
            $0.officialBitrateKbps = reportingBitrate
            $0.officialTrialOnly = data?.freeTrialInfo != nil
            $0.actualTier = servedQuality
            $0.actualBitrateKbps = reportingBitrate
            $0.isTrial = data?.freeTrialInfo != nil
            $0.winner = "官方"
        }
        if data?.freeTrialInfo != nil {
            // Trial means official membership refusal: one fresh
            // third-party race before settling for the fragment.
            let retry = await resolveAndLoadUnblocked(
                track, generation: generation, resumeAt: resumeAt,
                bypassFailureMemory: true)
            if retry.loaded { return }
            guard generation == resolveGeneration else { return }
            isTrial = true
            ToastCenter.shared.show(String(localized: "VIP 歌曲，第三方音源无完整版，当前为试听片段"))
            scheduleTrialRelay(for: track, generation: generation)
        }
        _ = await loadResolvedURL(track, url: url, durationMS: data?.time, generation: generation, resumeAt: resumeAt)
    }

    private func resolveAndLoadUnblocked(
        _ track: Track,
        generation: Int,
        requiresActivePlayback: Bool = false,
        resumeAt: TimeInterval = 0,
        bypassFailureMemory: Bool = false
    ) async -> (loaded: Bool, failureReason: Error?) {
        guard generation == resolveGeneration,
              !requiresActivePlayback || isPlaying
        else { return (false, nil) }

        let resolveStarted = Date()
        let resolution = await UnblockResolver.resolve(
            track,
            quality: SettingsManager.shared.preferredPlaybackQuality,
            excluding: bypassFailureMemory ? [] : attemptedUnblockSources,
            bypassFailureMemory: bypassFailureMemory
        )
        attemptedUnblockSources.formUnion(resolution.attemptedSources)
        updateQualityLedger(for: track) {
            $0.raceElapsedSeconds = Date().timeIntervalSince(resolveStarted)
            $0.attemptedSources = AudioSourceID.allCases
                .filter { attemptedUnblockSources.contains($0) }
                .map(\.displayName)
        }
        guard let unblocked = resolution.source else { return (false, resolution.failureReason) }
        let loaded = await loadUnblockedSource(track, unblocked, generation: generation,
                                               requiresActivePlayback: requiresActivePlayback,
                                               resumeAt: resumeAt)
        return (loaded, nil)
    }

    /// Loads a third-party stream that already won its race.
    private func loadUnblockedSource(
        _ track: Track,
        _ unblocked: ResolvedAudioSource,
        generation: Int,
        requiresActivePlayback: Bool = false,
        resumeAt: TimeInterval = 0
    ) async -> Bool {
        guard generation == resolveGeneration,
              !requiresActivePlayback || isPlaying
        else { return false }

        currentUnblockSourceID = unblocked.id
        unblockSource = unblocked.displayName
        externalQualityTitle = unblocked.title
        externalBitrate = unblocked.bitrate
        reportingBitrate = unblocked.bitrate.map { $0 / 1000 }
        servedQishuiQualityOption = nil
        servedQuality = unblocked.quality?.rawValue
        isTrial = false
        updateQualityLedger(for: track) {
            $0.scriptTier = unblocked.quality?.rawValue
            $0.scriptSource = unblocked.displayName
            $0.actualTier = unblocked.quality?.rawValue
            $0.actualBitrateKbps = unblocked.bitrate.map { $0 / 1000 }
            $0.isTrial = false
            $0.winner = unblocked.displayName
        }

        let loadResult = await loadResolvedURL(
            track,
            url: unblocked.url,
            durationMS: nil,
            generation: generation,
            resumeAt: resumeAt
        )
        guard case .loaded = loadResult else { return false }

        return true
    }

    private func handleUnplayable(_ track: Track, reason explicitReason: String? = nil) {
        consecutiveFailures += 1
        let reason = explicitReason ?? track.playability(privilege: nil,
                                       isLoggedIn: AccountStore.shared.isLoggedIn,
                                       vipType: AccountStore.shared.vipType).reason
        ToastCenter.shared.show(String(localized: "《\(track.name)》无法播放\(reason.map { "：\($0)" } ?? "")"))
        guard isPlaying else {
            clearEngine()
            releaseCurrentPlaybackResources()
            return
        }
        if consecutiveFailures < 5 {
            advancingAfterFailure = true
            advanceToNext(userInitiated: false)
        } else {
            isPlaying = false
        }
    }

    private func loadResolvedURL(
        _ track: Track,
        url: URL,
        durationMS: Int?,
        generation: Int,
        resumeAt: TimeInterval = 0
    ) async -> ResolvedURLLoadResult {
        // Skip a CDN host that just failed to connect (see NeteaseCDNHost).
        let remote = url.isFileURL ? url : NeteaseCDNHost.preferred(for: url)

        // Bilibili DASH audio needs a bilibili.com Referer (403 without);
        // the streaming downloader applies the same headers per request.
        return await installResolvedAsset(
            AVURLAsset(url: remote, options: BilibiliStreamHeaders.assetOptions(for: remote)),
            for: track, generation: generation,
            durationMS: durationMS, remoteURL: remote.isFileURL ? nil : remote, resumeAt: resumeAt
        )
    }

    private func loadFallbackCache(
        for track: Track,
        generation: Int,
        resumeAt: TimeInterval = 0
    ) async -> Bool {
        do {
            guard let cached = try await AudioCache.shared.fallbackEntry(for: track.id) else { return false }
            guard generation == resolveGeneration else { return true }
            let lease = await AudioCache.shared.retain(cached)
            guard generation == resolveGeneration else {
                releaseAudioCacheLease(lease)
                return true
            }
            servedQuality = AudioQualityCheck.localLevel(url: cached.fileURL, reported: cached.metadata.servedQuality)
            servedQishuiQualityOption = nil
            if case .unblock(let source) = cached.metadata.source {
                unblockSource = source
                externalQualityTitle = cachedQualityTitle(cached, track: track)
            }
            _ = await installResolvedAsset(
                AVURLAsset(url: cached.fileURL),
                for: track,
                generation: generation,
                durationMS: nil,
                cacheLease: lease,
                resumeAt: resumeAt
            )
            return true
        } catch {
            print("Audio cache fallback lookup failed: \(error)")
            return false
        }
    }

    /// The bitrate the source reported when the file was cached; only older
    /// entries without one fall back to measuring the file.
    private func cachedQualityTitle(_ cached: AudioCacheEntry, track: Track) -> String? {
        servedQuality.flatMap(AudioQuality.init(rawValue:)).map { quality in
            if let bitrate = cached.metadata.servedBitrate {
                return AudioQualityOption.unifiedTitle(quality: quality, bitrate: Double(bitrate))
            }
            return AudioQualityOption.unifiedLocal(url: cached.fileURL, quality: quality, duration: track.duration).title
        }
    }

    /// Install the standard deck callbacks (state / seek / end / failure).
    /// Shared by the normal install and the crossfade swap, so a deck that
    /// becomes the current engine behaves exactly like a freshly installed
    /// one. The closures capture the track's own info; the installationID
    /// guard is what retires them when the deck stops being current. They
    /// read `self.engine` (not `deck`) for state, so they keep tracking the
    /// current deck after a swap.
    private func installEngineCallbacks(
        _ deck: AudioPlaybackDeck,
        for track: Track,
        generation: Int,
        installationID: UUID,
        sourceID: AudioSourceID?,
        remoteURL: URL?,
        durationMS: Int?
    ) {
        deck.sampleSink = AudioSpectrum.shared.makeStreamingSink()
        deck.onStateChanged = { [weak self] in
            guard let self, generation == self.resolveGeneration, installationID == self.engineInstallationID else { return }
            self.isBuffering = self.engine.state == .loading
            self.updateLyricsCursor(at: self.livePlaybackTime)
            if self.engine.state == .playing {
                CutTiming.finish()
                // Audio is really flowing now: claim the session and
                // Now Playing ownership at this moment, not only when
                // metadata was written before buffering finished.
                self.reactivatePlaybackSession()
                NowPlayingManager.shared.reassertOwnership(
                    elapsed: self.livePlaybackTime, rate: 1)
            } else {
                NowPlayingManager.shared.updateElapsed(self.livePlaybackTime, rate: Double(self.engine.rate))
            }
        }
        deck.onSeekCompleted = { [weak self] in
            guard let self, installationID == self.engineInstallationID else { return }
            self.finishSeek()
        }
        deck.onEnded = { [weak self] in
            guard let self, generation == self.resolveGeneration, installationID == self.engineInstallationID else { return }
            self.progress = self.engine.currentPlaybackTime ?? self.duration
            self.handleItemEnded()
        }
        deck.onFailure = { [weak self] error in
            // Leave the delegate stack before replacing/discarding its player.
            Task { @MainActor in
                guard let self, generation == self.resolveGeneration, installationID == self.engineInstallationID else { return }
                // A quality replacement owns its rollback. It must not trigger
                // the ordinary failure path that may advance to another song.
                guard !self.isReplacingQualityStream else { return }
                if let sourceID {
                    self.handleUnblockItemFailure(track: track, generation: generation, sourceID: sourceID)
                } else {
                    self.handleItemFailure(track: track, generation: generation, remoteURL: remoteURL,
                                           durationMS: durationMS, error: error)
                }
            }
        }
    }

    private func installResolvedAsset(
        _ asset: AVURLAsset,
        for track: Track,
        generation: Int,
        durationMS: Int?,
        remoteURL: URL? = nil,
        cacheLease: UUID? = nil,
        offlineLease: OfflinePlaybackLease? = nil,
        resumeAt: TimeInterval = 0
    ) async -> ResolvedURLLoadResult {
        CutTiming.mark("找源")
        guard generation == resolveGeneration else {
            if let cacheLease { releaseAudioCacheLease(cacheLease) }
            if let offlineLease { Task { try? await OfflineStore.shared.release(offlineLease) } }
            return .superseded
        }
        clearEngine()
        releaseCurrentPlaybackResources()
        audioCacheLease = cacheLease
        offlinePlaybackLease = offlineLease
        let installationID = engineInstallationID
        let sourceID = currentUnblockSourceID
        // Bilibili streams stay out of the song cache: the cache writer
        // cannot replay the Referer-gated CDN fetch, so caching one
        // would only store a dead entry. Playback itself is unaffected.
        if let remoteURL, SettingsManager.shared.enableAudioCache, !isTrial,
           !BilibiliStreamHeaders.isBilibiliCDN(remoteURL) {
            let writer = await StreamingAudioCacheWriter.make(
                url: remoteURL, track: track,
                requestedQuality: SettingsManager.shared.alwaysHighestAudioQuality
                    ? (servedQuality ?? SettingsManager.shared.preferredPlaybackQuality.rawValue)
                    : SettingsManager.shared.preferredPlaybackQuality.rawValue,
                servedQuality: servedQuality,
                source: unblockSource.map(AudioCacheSource.unblock) ?? .netease,
                servedBitrate: unblockSource == nil ? nil : externalBitrate,
                scope: AccountStore.shared.offlineScope)
            guard generation == resolveGeneration, installationID == engineInstallationID else {
                writer?.cancel()
                return .superseded
            }
            streamCache = writer
            engine.httpDataSink = writer.map { writer in { chunk in writer.receive(chunk) } }
        }
        installEngineCallbacks(engine, for: track, generation: generation,
                               installationID: installationID, sourceID: sourceID,
                               remoteURL: remoteURL, durationMS: durationMS)
        if let durationMS, durationMS > 0 {
            duration = TimeInterval(durationMS) / 1000
            NowPlayingManager.shared.updateMetadata(for: track, duration: duration)
        }
        var effectiveResumeAt = resumeAt
        if let override = seekResumeOverride, override.generation == generation {
            effectiveResumeAt = override.position
            seekResumeOverride = nil
        }
        let length = durationMS.map { TimeInterval($0) / 1000 } ?? duration
        let initialPosition = max(0, length > 0.1 ? min(effectiveResumeAt, length - 0.1) : effectiveResumeAt)
        zzTrace("install start=\(initialPosition) resumeAt=\(resumeAt) file=\(asset.url.isFileURL) ext=\(asset.url.pathExtension)")
        let extendedBuffer = !asset.url.isFileURL
            && ["lossless", "hires", "jyeffect", "sky", "jymaster"].contains(servedQuality ?? "")
        CutTiming.mark("装载准备")
        let loaded = await engine.load(asset.url, identifier: track.id, startAt: initialPosition,
                                       autoplay: isPlaying, bufferDuration: extendedBuffer ? 16 : 8)
        guard generation == resolveGeneration, installationID == engineInstallationID else { return .superseded }
        if loaded {
            itemBecameReady(generation: generation)
            if track.platformSong?.source == .qishui, asset.url.isFileURL,
               let option = AudioQualityOption.qishuiLocal(url: asset.url, level: servedQuality, duration: duration) {
                servedQishuiQualityOption = option
            }
            progress = livePlaybackTime
            updateLyricsCursor(at: progress)
            lyricsCursor.seekRevision &+= 1
            if isPlaying { scrobbleStartIfNeeded() }
            zzTrace("install loaded t=\(String(describing: engine.currentPlaybackTime)) progress=\(progress)")
        }
        return loaded ? .loaded : .superseded
    }

    private func handleUnblockItemFailure(
        track: Track,
        generation: Int,
        sourceID: AudioSourceID
    ) {
        guard generation == resolveGeneration,
              currentTrack?.id == track.id,
              currentUnblockSourceID == sourceID
        else { return }

        // 喵的接力： capture the position before teardown — the
        // replacement source resumes here, never from zero.
        let resumeAt = livePlaybackTime
        attemptedUnblockSources.insert(sourceID)
        currentUnblockSourceID = nil
        unblockSource = nil
        clearEngine()
        releaseCurrentPlaybackResources()
        AudioSpectrum.shared.beginPreparing()

        guard isPlaying else {
            return
        }

        Task {
            let loaded = await relayResolveAndLoad(
                track, generation: generation, resumeAt: resumeAt)
            guard isPlaying else { return }
            guard loaded else {
                guard generation == resolveGeneration else { return }
                handleUnplayable(track, reason: nil)
                return
            }
        }
    }

    /// The song is playing for real: the failure streak is over.
    private func itemBecameReady(generation: Int) {
        guard generation == resolveGeneration else { return }
        consecutiveFailures = 0
    }

    /// A NetEase stream or a cached file failed. The song gets one reload,
    /// resuming where it stopped: on the CDN twin when the host could not be
    /// reached (the caching loader already swaps hosts itself, so this covers
    /// streams that bypass it), otherwise from a freshly resolved URL, since a
    /// signature may have expired, the network changed, or the local file
    /// was bad. With no network at all, or when the reload fails for lack of
    /// one, a downloaded copy takes over; any other second failure goes to the
    /// third-party sources, then skips.
    private func handleItemFailure(
        track: Track,
        generation: Int,
        remoteURL: URL?,
        durationMS: Int?,
        error: Error?
    ) {
        guard generation == resolveGeneration,
              currentTrack?.id == track.id,
              currentUnblockSourceID == nil
        else { return }

        clearEngine()
        releaseCurrentPlaybackResources()
        let connectivity = error.map(ConnectivityFailure.matches) ?? false

        guard itemRetryGeneration != generation else {
            if connectivity {
                handleConnectivityItemFailure(track: track, generation: generation)
                return
            }
            // Official stream died twice: 喵的接力 to another
            // source at the position where it stopped.
            let relayResumeAt = progress > 1 ? progress : livePlaybackTime
            Task {
                let loaded = await relayResolveAndLoad(
                    track, generation: generation, resumeAt: relayResumeAt,
                    bypassFailureMemory: true)
                guard loaded else {
                    guard generation == resolveGeneration else { return }
                    handleUnplayable(track, reason: nil)
                    return
                }
            }
            return
        }
        itemRetryGeneration = generation
        let twin = remoteURL.flatMap { url in
            error.flatMap { NeteaseCDNHost.failover(from: url, after: $0) }
        }
        // No network at all: the downloaded copy is the only way on.
        if twin == nil, connectivity, usesOfflineQueue {
            handleConnectivityItemFailure(track: track, generation: generation)
            return
        }
        AudioSpectrum.shared.beginPreparing()
        let resumeAt = progress > 1 ? progress : 0
        zzTrace("itemFailure resumeAt=\(resumeAt) error=\(String(describing: error))")
        Task {
            if let twin {
                _ = await loadResolvedURL(track, url: twin, durationMS: durationMS, generation: generation, resumeAt: resumeAt)
            } else {
                await resolveAndLoad(track, generation: generation, skipsLocalCopies: remoteURL == nil, resumeAt: resumeAt)
            }
        }
    }

    private func releaseAudioCacheLease(_ leaseID: UUID) {
        Task {
            do {
                try await AudioCache.shared.release(leaseID)
            } catch {
                print("Audio cache could not release its playback lease: \(error)")
            }
        }
    }

    private func releaseCurrentPlaybackResources() {
        let cacheLease = audioCacheLease
        audioCacheLease = nil
        streamCache?.cancel()
        streamCache = nil
        if let cacheLease {
            releaseAudioCacheLease(cacheLease)
        }
        releaseOfflineLease()
    }

    private func displayLyrics(_ response: LyricResponse) {
        lyrics = LyricsParser.parse(response, track: currentTrack)
    }

    func selectLyricsSource(_ source: LyricsSource) async {
        guard let track = currentTrack else { return }
        lyricsLoad?.task.cancel()
        lyricsLoad = nil
        source.save(for: track)
        await loadLyrics(for: track, generation: resolveGeneration, userInitiated: true)
        scheduleLyricsResync()
    }

    func loadCurrentLyricsIfNeeded() async {
        guard lyrics == nil, let track = currentTrack else { return }
        await loadLyrics(for: track, generation: resolveGeneration)
    }

    private func loadLyrics(for track: Track, generation: Int, userInitiated: Bool = false) async {
        guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
        if let pending = lyricsLoad, pending.trackID == track.id, pending.generation == generation {
            await pending.task.value
            return
        }
        lyricsLoad?.task.cancel()
        lyricsLoadFailed = false
        // Owned by the player, so closing the lyric view does not cancel a
        // useful request. Startup and presentation share this same task.
        let requestID = UUID()
        lyricsRequestID = requestID
        let source = LyricsSource.saved(for: track)
        if lyrics == nil { lyricsSource = source }
        lyricsSourceLoading = true
        let task = Task { await fetchLyrics(for: track, generation: generation, source: source, requestID: requestID, userInitiated: userInitiated) }
        lyricsLoad = (track.id, generation, requestID, task)
        await task.value
        if lyricsLoad?.requestID == requestID {
            lyricsLoad = nil
        }
    }

    private func fetchLyrics(for track: Track, generation: Int, source: LyricsSource, requestID: UUID, userInitiated: Bool) async {
        let scope = offlineAccountScope
        defer { if lyricsRequestID == requestID { lyricsSourceLoading = false } }
        do {
            guard !usesOfflineQueue else { throw URLError(.notConnectedToInternet) }
            let selection = try await AlternativeLyricsAPI.resolve(track: track, source: source, onUpdate: { [weak self] interim in
                await MainActor.run {
                    guard let self, self.lyricsRequestID == requestID,
                          self.resolveGeneration == generation, self.currentTrack?.id == track.id else { return }
                    self.displayLyrics(interim.response)
                    self.lyricsSource = source
                    self.resolvedLyricsSource = interim.source
                    self.applyLyricsTiming(for: interim.source)
                    self.updateLyricsCursor(at: self.livePlaybackTime)
                    // Lyrics landing must reach the widget now:
                    // without this publish the widget stayed on
                    // the track-change snapshot (no lyric line,
                    // stale progress) until an unrelated publish.
                    WidgetPublisher.publish(player: self)
                }
            })
            guard !Task.isCancelled, lyricsRequestID == requestID,
                  generation == resolveGeneration, currentTrack?.id == track.id else { return }
            displayLyrics(selection.response)
            lyricsSource = source
            resolvedLyricsSource = selection.source
            applyLyricsTiming(for: selection.source)
            updateLyricsCursor(at: livePlaybackTime)
            WidgetPublisher.publish(player: self)
            if let scope, SettingsManager.shared.enableAudioCache || DownloadManager.shared.isDownloaded(trackID: track.id) {
                await OfflineMetadataStore.shared.keepPlaybackData(track: track, scope: scope)
            }
        } catch {
            guard !Task.isCancelled, lyricsRequestID == requestID,
                  generation == resolveGeneration, currentTrack?.id == track.id else { return }
            lyricsLoadFailed = lyrics == nil
            // Clear the widget's content-pending state even when
            // lyrics failed, so it stops re-reading and shows the
            // current progress instead of a stale snapshot.
            WidgetPublisher.publish(player: self)
            // Keep the displayed lyrics and their selection if a replacement fails.
            if lyrics != nil { lyricsSource.save(for: track) }
            if let message = source.failureToast(for: error, userInitiated: userInitiated, keptLyrics: !(lyrics?.isEmpty ?? true)) {
                ToastCenter.shared.show(message)
            }
        }
    }

    // MARK: - Offline playback

    /// Downloads belong to one account; see `activateAccount`.
    private var offlineAccountScope: String? { AccountStore.shared.offlineScope }
    private var usesOfflineQueue: Bool { networkState.isKnown && !networkState.connected }

    private func nextCandidates() -> [PlaybackQueueCandidate] {
        PlaybackQueuePlan.next(queue: activeQueue, currentIndex: currentIndex, inserted: playNextList,
                               fm: fmUpcoming, isFM: isFMMode, repeatAll: repeatMode == .all && source.qishuiFeed == nil)
    }

    /// Everything the prefetch window depends on. `@Published` fires before
    /// the value lands, so the update itself waits for the next turn.
    private func observePrefetchInputs() {
        let player: [AnyPublisher<Void, Never>] = [
            $queue.map { _ in }.eraseToAnyPublisher(), $shuffledQueue.map { _ in }.eraseToAnyPublisher(),
            $shuffleEnabled.map { _ in }.eraseToAnyPublisher(), $playNextList.map { _ in }.eraseToAnyPublisher(),
            $currentIndex.map { _ in }.eraseToAnyPublisher(), $currentTrack.map { _ in }.eraseToAnyPublisher(),
            $fmUpcoming.map { _ in }.eraseToAnyPublisher(), $isFMMode.map { _ in }.eraseToAnyPublisher(),
            $repeatMode.map { _ in }.eraseToAnyPublisher(), $isPlaying.map { _ in }.eraseToAnyPublisher(),
            $isBuffering.map { _ in }.eraseToAnyPublisher(),
        ]
        let environment: [AnyPublisher<Void, Never>] = [
            DownloadManager.shared.$network.map { _ in }.eraseToAnyPublisher(),
            DownloadManager.shared.$jobs.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$enableAudioCache.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$audioQuality.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$alwaysHighestAudioQuality.map { _ in }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).map { _ in }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(player + environment)
            .sink { [weak self] _ in self?.scheduleUpdatePrefetch() }
            .store(in: &prefetchObservations)
    }

    private func scheduleUpdatePrefetch() {
        guard !prefetchUpdateScheduled else { return }
        prefetchUpdateScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.prefetchUpdateScheduled = false
            self.updatePrefetch()
        }
    }

    private func updatePrefetch() {
        guard isPlaying, !isBuffering,
              let current = currentTrack,
              QueuePrefetcher.permits(network: networkState, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        else {
            cancelQishuiPrefetch()
            // Buffering right after a cut must not cancel the warm
            // race for the song just cut to: the formal resolve is
            // joining that flight. A warm for any other song goes.
            if nextAddressWarm?.nextID != currentTrack?.id { cancelNextAddressWarm() }
            queuePrefetcher.update(nil)
            return
        }
        // The address warm-up is not tied to the song cache: it
        // only spends a prefetch-budget race on an unmetered
        // network, so it runs even with the cache switched off.
        scheduleNextAddressWarm(current: current)
        scheduleNextDeckPreload(current: current)
        guard SettingsManager.shared.enableAudioCache else {
            cancelQishuiPrefetch(); queuePrefetcher.update(nil); return
        }
        if current.platformSong?.source == .qishui {
            queuePrefetcher.update(nil)
            guard let next = nextCandidates().first?.track.platformSong?.qishui?.trackID else {
                cancelQishuiPrefetch()
                return
            }
            let quality = SettingsManager.shared.preferredPlaybackQuality
            guard qishuiPrefetch?.trackID != next || qishuiPrefetch?.quality != quality else { return }
            cancelQishuiPrefetch()
            qishuiPrefetch = (next, quality, Task {
                _ = try? await QishuiMusicAPI.shared.playback(trackID: next, quality: quality)
            })
            return
        }
        cancelQishuiPrefetch()
        // Always-highest prefetches too (at the preferred top
        // tier): disabling it made every cut a cold race, which
        // read as slow switching exactly when quality was maxed.
        let upcoming = PrefetchLimits().window(nextCandidates().map(\.track).filter { isCurrentProvider($0) })
        guard !upcoming.isEmpty else { queuePrefetcher.update(nil); return }
        let scope = offlineAccountScope
        let pending = Set(DownloadManager.shared.pendingJobs.filter { $0.accountScope == scope }.map(\.track.id))
        queuePrefetcher.update(.init(scope: scope, currentTrackID: current.id, tracks: upcoming,
                                     quality: SettingsManager.shared.preferredPlaybackQuality.rawValue,
                                     pendingDownloadTrackIDs: pending))
    }

    private func cancelQishuiPrefetch() {
        qishuiPrefetch?.task.cancel()
        qishuiPrefetch = nil
    }

    /// Preload the next song into the spare deck early (not just in
    /// AutoMix's last-20-seconds window), so a manual skip swaps decks
    /// instead of cold-resolving. Unmetered network only (the same
    /// permit as address warm-up); one attempt per (current, next)
    /// pair; a queue edit that changes "next" drops the stale deck.
    private func scheduleNextDeckPreload(current: Track) {
        guard !isFMMode, repeatMode != .one,
              sleepTimer.state != .endOfCurrentTrack,
              let target = manualCrossfadeTarget(direction: .next),
              target.track.id != current.id else { return }
        if let xf = crossfade, xf.track.id != target.track.id {
            cancelCrossfade()
        }
        guard crossfade == nil, !crossfadeArming else { return }
        let pair = (current: current.id, next: target.track.id)
        guard nextPreloadAttempted?.current != pair.current
                || nextPreloadAttempted?.next != pair.next else { return }
        nextPreloadAttempted = pair
        let generation = resolveGeneration
        Task { @MainActor [weak self] in
            // Let the current song's own first sound win the network.
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let self, self.isPlaying, !self.isBuffering,
                  self.currentTrack?.id == pair.current,
                  self.crossfade == nil, !self.crossfadeArming,
                  QueuePrefetcher.permits(
                      network: self.networkState,
                      lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled),
                  let target = self.manualCrossfadeTarget(direction: .next),
                  target.track.id == pair.next else { return }
            self.startArmCrossfade(generation: generation, currentID: pair.current,
                                   isManual: false, step: target.step,
                                   nextTrack: target.track, preloadOnly: true)
        }
    }

    private func cancelNextAddressWarm() {
        nextAddressWarm?.task.cancel()
        nextAddressWarm = nil
    }

    /// Warm the next song's third-party address while this one
    /// plays. Only songs that will actually need the race qualify
    /// — not playable on their own platform for this account, or
    /// a third party won them last time — so ordinary next songs
    /// never spend a script sweep. The race itself records the
    /// verified address and winning source; nothing is downloaded.
    private func scheduleNextAddressWarm(current: Track) {
        guard let next = nextCandidates().first?.track, next.id != current.id,
              !next.isLocalSourceTrack else { cancelNextAddressWarm(); return }
        let quality = SettingsManager.shared.preferredPlaybackQuality
        if let warm = nextAddressWarm, warm.currentID == current.id,
           warm.nextID == next.id, warm.quality == quality { return }
        cancelNextAddressWarm()
        let currentID = current.id
        nextAddressWarm = (currentID, next.id, quality, Task { @MainActor [weak self] in
            // Let the current song's own first sound win the
            // network before spending anything on the next one.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled, self.isPlaying, !self.isBuffering,
                  self.currentTrack?.id == currentID,
                  self.nextCandidates().first?.track.id == next.id,
                  QueuePrefetcher.permits(
                      network: self.networkState,
                      lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled),
                  !DownloadManager.shared.isDownloaded(trackID: next.id)
            else { return }
            if SettingsManager.shared.enableAudioCache,
               (try? await AudioCache.shared.entry(
                   for: next.id, requestedQuality: quality.rawValue)) != nil {
                return // A cached file already covers the cut.
            }
            guard !Task.isCancelled, self.currentTrack?.id == currentID else { return }
            let query = UnblockQuery(track: next)
            let memory = UnblockRaceMemory.shared
            // Already warm: a verified address is on file.
            if await memory.cachedAddress(query: query, quality: quality) != nil { return }
            let remembered = await memory.rememberedSource(query: query)
            let rememberedThirdParty = remembered.map {
                $0.sourceID != AudioSourceID(platform: query.origin)?.rawValue
            } ?? false
            let needsRace = next.playability(
                privilege: nil, isLoggedIn: AccountStore.shared.isLoggedIn,
                vipType: AccountStore.shared.vipType) != .playable
            guard needsRace || rememberedThirdParty, !Task.isCancelled,
                  self.currentTrack?.id == currentID else { return }
            _ = await UnblockResolver.resolve(next, quality: quality, purpose: .prefetch)
        })
    }

    /// A downloaded copy of the track. Online it must match the chosen quality
    /// or better; offline, any quality will do.
    private func acquireOfflineLease(for track: Track, generation: Int, reusing lease: OfflinePlaybackLease? = nil,
                                     anyQuality: Bool = false,
                                     preferredQuality: String? = nil) async -> OfflinePlaybackLease? {
        let scope = offlineAccountScope
        var lease = lease
        if lease == nil, let scope {
            lease = try? await OfflineStore.shared.acquire(accountScope: scope, trackID: track.id,
                preferredQuality: preferredQuality ?? SettingsManager.shared.preferredPlaybackQuality.rawValue,
                allowLowerQuality: anyQuality || !networkState.connected)
        }
        guard let lease else { return nil }
        guard generation == resolveGeneration, scope == offlineAccountScope,
              lease.descriptor.identity.accountScope == scope else {
            try? await OfflineStore.shared.release(lease)
            return nil
        }
        return lease
    }

    private func playOfflineFile(_ lease: OfflinePlaybackLease, for track: Track, generation: Int,
                                 resumeAt: TimeInterval = 0) async {
        servedQishuiQualityOption = nil
        servedQuality = AudioQualityCheck.localLevel(url: lease.url, reported: lease.descriptor.identity.quality)
        _ = await installResolvedAsset(AVURLAsset(url: lease.url), for: track, generation: generation,
                                       durationMS: Int(lease.descriptor.duration * 1000),
                                       offlineLease: lease, resumeAt: resumeAt)
    }

    /// The stream died for lack of network. A download of the same song picks
    /// up where it stopped; otherwise the song is reported or skipped.
    private func handleConnectivityItemFailure(track: Track, generation: Int) {
        guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
        let position = max(progress, livePlaybackTime)
        resolveGeneration += 1
        let recovery = resolveGeneration
        clearEngine()
        releaseCurrentPlaybackResources()
        Task {
            if let lease = await acquireOfflineLease(for: track, generation: recovery, anyQuality: true) {
                await playOfflineFile(lease, for: track, generation: recovery, resumeAt: position)
                return
            }
            guard recovery == resolveGeneration else { return }
            unavailableOffline(track, generation: recovery, autoAdvance: currentWasAdvanced && position < 0.5)
        }
    }

    private func releaseOfflineLease() {
        guard let lease = offlinePlaybackLease else { return }
        offlinePlaybackLease = nil
        Task { try? await OfflineStore.shared.release(lease) }
    }

    private func unavailableOffline(_ track: Track, generation: Int, autoAdvance: Bool? = nil) {
        guard generation == resolveGeneration else { return }
        if autoAdvance ?? currentWasAdvanced {
            advanceOffline(initialSkipped: 1, excludingFailedCurrent: true)
            return
        }
        clearEngine()
        releaseCurrentPlaybackResources()
        isPlaying = false
        isBuffering = false
        offlineIssue = .init(kind: .missingTrack, trackName: track.name)
        NowPlayingManager.shared.updateElapsed(progress, rate: 0)
    }

    func playNextAvailableOffline() {
        offlineIssue = nil
        advanceOffline()
    }

    /// Walks the upcoming list for the first song that is on this device.
    private func advanceOffline(initialSkipped: Int = 0, excludingFailedCurrent: Bool = false) {
        offlineScan?.cancel()
        let requestID = UUID()
        offlineScanID = requestID
        resolveGeneration += 1
        let generation = resolveGeneration
        let scope = offlineAccountScope
        var candidates = nextCandidates()
        if excludingFailedCurrent { candidates.removeAll { $0.origin == .queue(currentIndex) } }
        clearEngine()
        releaseCurrentPlaybackResources()
        isPlaying = false
        offlineScan = Task { [weak self] in
            guard let self, !Task.isCancelled, self.offlineScanID == requestID else { return }
            let selected = try? await OfflineQueueSelector.firstAvailable(candidates, scope: scope,
                quality: SettingsManager.shared.preferredPlaybackQuality.rawValue, store: .shared,
                isCached: { await self.isCachedForOffline($0) })
            guard !Task.isCancelled, self.offlineScanID == requestID, self.resolveGeneration == generation,
                  self.offlineAccountScope == scope else {
                if let lease = selected?.lease { try? await OfflineStore.shared.release(lease) }
                return
            }
            self.offlineScan = nil
            guard let selected else {
                self.pendingAutoAdvance = false
                self.offlineIssue = .init(kind: .emptyQueue, trackName: nil)
                self.isBuffering = false
                NowPlayingManager.shared.updateElapsed(self.progress, rate: 0)
                return
            }
            // The queue may have been edited while the scan ran.
            guard self.stillHolds(selected.candidate) else {
                if let lease = selected.lease { try? await OfflineStore.shared.release(lease) }
                self.advanceOffline(initialSkipped: initialSkipped, excludingFailedCurrent: excludingFailedCurrent)
                return
            }
            switch selected.candidate.origin {
            case .inserted(let index): self.playNextList.removeSubrange(0...index)
            case .queue(let index):
                if !self.playNextList.isEmpty { self.playNextList.removeAll() }
                self.currentIndex = index
            case .fm(let index): self.fmUpcoming.removeSubrange(0...index)
            }
            let skipped = initialSkipped + selected.skipped
            self.pendingAutoAdvance = true
            self.startPlaying(selected.candidate.track, localLease: selected.lease)
            if skipped > 0 { ToastCenter.shared.show(String(localized: "已跳过 \(skipped) 首未下载歌曲")) }
        }
    }

    /// Whether the song cache can play the track without the network.
    private func isCachedForOffline(_ trackID: Int) async -> Bool {
        guard SettingsManager.shared.enableAudioCache else { return false }
        return (try? await AudioCache.shared.fallbackEntry(for: trackID)) != nil
    }

    private func stillHolds(_ candidate: PlaybackQueueCandidate) -> Bool {
        switch candidate.origin {
        case .inserted(let index): return playNextList.indices.contains(index) && playNextList[index].id == candidate.track.id
        case .queue(let index): return activeQueue.indices.contains(index) && activeQueue[index].id == candidate.track.id
        case .fm(let index): return fmUpcoming.indices.contains(index) && fmUpcoming[index].id == candidate.track.id
        }
    }

    /// Downloads belong to one account. Audio leased under the previous
    /// account stops, and the offline queue scan starts over.
    func activateAccount(scope: String?) {
        guard offlineActivatedScope != scope else { return }
        offlineActivatedScope = scope
        offlineScan?.cancel()
        offlineScan = nil
        offlineScanID = UUID()
        offlineIssue = nil
        scheduleUpdatePrefetch()
        // A lease belonging to the incoming account (a song just played
        // from its playlist while switching) keeps playing.
        guard let lease = offlinePlaybackLease,
              lease.descriptor.identity.accountScope != scope else { return }
        resolveGeneration += 1
        clearEngine()
        releaseCurrentPlaybackResources()
        isPlaying = false
        NowPlayingManager.shared.updateElapsed(progress, rate: 0)
    }

    // MARK: - Scrobble

    private func samplePlaybackReporting() {
        guard !isScrubbing, pendingSeek == nil else { return }
        samplePlaybackReporting(position: engine.currentPlaybackTime ?? progress,
            advancing: isPlaying && !isBuffering && engine.state == .playing)
    }


    private func samplePlaybackReporting(position: TimeInterval, advancing: Bool) {
        kugouReporter.sample(position: position, advancing: advancing)
        cloudHistoryReporter.sample(position: position, advancing: advancing)
        ListeningHistoryStore.shared.sample(position: position, advancing: advancing)
    }

    private func scrobbleStartIfNeeded() {
        guard let track = currentTrack else { return }
        ListeningHistoryStore.shared.begin(track: track, position: engine.currentPlaybackTime ?? progress)
        WidgetPublisher.publish(player: self)
        if !isTrial { cloudHistoryReporter.begin(track) }
        kugouReporter.begin(track: track, position: engine.currentPlaybackTime ?? progress)
        guard historySession == nil else { return }
        let sourceID = source.sourceID > 0 ? source.sourceID : track.album.id
        historySession = historyReporter.start(trackID: track.id, sourceID: sourceID,
            duration: track.duration, quality: servedQuality, fee: track.fee, bitrate: reportingBitrate)
    }

    private func scrobbleIfNeeded(completed: Bool) {
        ListeningHistoryStore.shared.finish(position: engine.currentPlaybackTime ?? progress, completed: completed)
        cloudHistoryReporter.finish()
        if source.qishuiFeed != nil { qishuiContinuation.record(currentTrack, position: progress) }
        kugouReporter.finish(position: engine.currentPlaybackTime ?? progress, completed: completed)
        guard let session = historySession, !scrobbled else { return }
        scrobbled = true
        historyReporter.finish(session, playbackTime: progress, duration: duration, completed: completed)
    }

    // MARK: - Shuffle helpers

    private func reshuffle(keeping first: Track) {
        var rest = queue
        if let index = rest.firstIndex(where: { $0.id == first.id }) { rest.remove(at: index) }
        rest.shuffle()
        shuffledQueue = [first] + rest
    }

    // MARK: - Persistence

    private static let recentContextsLimit = 6

    private func recordRecent(_ context: PlayContext) {
        recentContexts.removeAll { $0 == context }
        recentContexts.insert(context, at: 0)
        if recentContexts.count > Self.recentContextsLimit {
            recentContexts.removeLast(recentContexts.count - Self.recentContextsLimit)
        }
    }

    /// Reloads a place from the recents list and starts playing it again.
    func play(context: PlayContext) {
        // Personal FM is a stream, not a fixed list — restart it in place.
        guard context.kind != .fm else { return startFM() }
        contextLoadRequest += 1
        let request = contextLoadRequest
        let generation = resolveGeneration
        Task {
            do {
                guard let resolved = try await resolve(context) else { return }
                // A newer explicit play / pause / skip while this
                // place was loading wins; landing now would
                // hijack playback back to the stale tap.
                guard request == contextLoadRequest,
                      generation == resolveGeneration else { return }
                play(tracks: resolved.tracks, source: resolved.source, context: context)
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    func resolve(_ context: PlayContext) async throws -> (tracks: [Track], source: PlaySource)? {
        try await OfflineContextResolver.resolve(context, offline: usesOfflineQueue) { try await resolveOnline(context) }
    }

    private func resolveOnline(_ context: PlayContext) async throws -> (tracks: [Track], source: PlaySource)? {
        switch context.kind {
        case .fm:
            return nil
        case .album:
            return (try await NeteaseAPI.album(id: context.id).songs, .album(context.id))
        case .artist:
            return (try await NeteaseAPI.artist(id: context.id).hotSongs, .artist(context.id))
        case .daily:
            return (try await NeteaseAPI.dailyRecommendSongs(), .daily)
        case .cloud:
            let songs = try await NeteaseAPI.cloudSongs().data?.compactMap(\.simpleSong) ?? []
            return (songs, .cloud)
        case .recents:
            if MusicProviderContext.shared.current == .qishui {
                return (try await NeteaseAPI.recentSongs().map(\.song), .none)
            }
            guard let uid = AccountStore.shared.profile?.userId else { return nil }
            return (try await NeteaseAPI.playRecords(uid: uid, week: false).map(\.song), .none)
        case .heartbeat:
            // Regenerated from a fresh seed, the same way the Home card does it.
            guard let liked = AccountStore.shared.likedSongsPlaylist,
                  let seed = AccountStore.shared.likedTrackIDs.randomElement() else { return nil }
            let tracks = try await NeteaseAPI.intelligenceList(songID: seed, playlistID: liked.id)
            return (tracks, .playlist(liked.id))
        case .playlist:
            let response = try await NeteaseAPI.playlistDetail(id: context.id)
            if response.playlist.qishuiFeed != nil {
                return (response.playlist.tracks, response.playlist.playSource)
            }
            var tracks = response.playlist.tracks
            // /v6/playlist/detail only carries the first page of tracks.
            let remaining = response.playlist.trackIds.map(\.id).dropFirst(tracks.count)
            for chunk in stride(from: 0, to: remaining.count, by: 500)
                .map({ Array(remaining.dropFirst($0).prefix(500)) }) {
                guard let more = try? await NeteaseAPI.songDetails(ids: chunk) else { break }
                tracks += more.songs
            }
            return (tracks, .playlist(context.id))
        }
    }

    var playbackSession: PlaybackSession? {
        guard let currentTrack else { return nil }
        return PlaybackSession(accountID: playbackAccountID, queue: queue, orderedQueue: activeQueue,
                               currentIndex: currentIndex, currentTrack: currentTrack, playNext: playNextList,
                               source: source, repeatMode: repeatMode.rawValue, shuffled: shuffleEnabled,
                               automaticOrder: false, isFM: isFMMode, progress: progress)
    }

    func resume(_ session: PlaybackSession) throws {
        let accountID = AccountStore.shared.authenticatedAccountID
        try session.validateAccess(accountID: accountID)
        scrobbleIfNeeded(completed: false)
        pause()
        applyPlaybackSession(session)
        startPlaying(session.currentTrack, resumeAt: session.progress)
    }

    private func applyPlaybackSession(_ session: PlaybackSession) {
        // Materialize a Mac AutoMix order on iOS, which has no AutoMix engine.
        queue = session.automaticOrder ? session.orderedQueue : session.queue
        shuffledQueue = session.shuffled ? session.orderedQueue : []
        shuffleEnabled = session.shuffled
        currentIndex = session.currentIndex
        currentTrack = session.currentTrack
        playbackAccountID = session.accountID
        playNextList = session.playNext
        qishuiContinuation.reset()
        qishuiFeedDrained = false
        source = PlatformMusicAPI.shared.restoredPlaySource(session.source)
        if let mode = RepeatMode(rawValue: session.repeatMode) { repeatMode = mode }
        isFMMode = session.isFM
        fmUpcoming = []
        progress = session.progress
        duration = session.currentTrack.duration
        scrobbled = true
    }

    func checkpointPlayback() { samplePlaybackReporting(); persistState() }

    func finishPlaybackReporting() async {
        pause()
        kugouReporter.finish(position: engine.currentPlaybackTime ?? progress, completed: false)
        await kugouReporter.waitForPendingSubmissions(timeout: 3)
    }

    func suspendForAccountChange() {
        cloudHistoryReporter.finish()
        resolveGeneration += 1
        trackResolution?.task.cancel()
        trackResolution = nil
        cancelQishuiPrefetch()
        cancelNextAddressWarm()
        scrobbled = true
        pause()
        clearEngine()
        releaseCurrentPlaybackResources()
    }

    func resetForMusicAccountChange() {
        suspendForAccountChange()
        qishuiContinuation.reset()
        qishuiFeedDrained = false
        queue = []; shuffledQueue = []; playNextList = []
        currentTrack = nil; currentIndex = -1
        recentContexts = []; source = .none; fmUpcoming = []
        progress = 0; duration = 0
        isPlaying = false; isBuffering = false; isFMMode = false
        showNowPlaying = false
        audioQualityBadgeState = nil
        lyricsLoad?.task.cancel(); lyricsLoad = nil
        lyricsRequestID = UUID(); lyrics = nil
        lyricsSourceLoading = false
        persistState()
        NowPlayingManager.shared.clear()
    }

    private func persistState() {
        lastPlaybackCheckpoint = .now
        let state = PlaybackState(session: playbackSession, recentContexts: recentContexts, audioQualityBadge: audioQualityBadgeState)
        PlaybackStateStorage.save(state, to: Self.stateFileURL)
    }

    private func restoreState() {
        guard let data = try? Data(contentsOf: Self.stateFileURL),
              let state = try? JSONDecoder().decode(PlaybackState.self, from: data)
        else { return }
        // Recents outlive the queue: restore them before bailing out on an
        // empty queue, or the next played track persists an empty list over
        // them and the Dock menu loses its history for good.
        recentContexts = Array((state.recentContexts ?? []).prefix(Self.recentContextsLimit))
        if let session = state.session {
            do {
                try session.validate()
                guard (session.currentTrack.platformSong?.source.rawValue ?? "netease") == MusicProviderContext.shared.current.rawValue else { recentContexts = []; return }
                session.queue.forEach { PlatformMusicAPI.shared.restore($0) }
                applyPlaybackSession(session)
                audioQualityBadgeState = state.audioQualityBadge
                NowPlayingManager.shared.updateMetadata(for: session.currentTrack, duration: duration)
            } catch { ToastCenter.shared.show(error.localizedDescription) }
            return
        }
        guard MusicProviderContext.shared.current == .netease, let legacy = state.legacy, !legacy.queue.isEmpty else { return }
        queue = legacy.queue
        shuffleEnabled = legacy.shuffle
        if shuffleEnabled {
            shuffledQueue = queue.shuffled()
        }
        if let id = legacy.currentID,
           let idx = activeQueue.firstIndex(where: { $0.id == id }) {
            currentIndex = idx
            currentTrack = activeQueue[idx]
            duration = activeQueue[idx].duration
            NowPlayingManager.shared.updateMetadata(for: activeQueue[idx], duration: duration)
        }
    }

    private static var stateFileURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Heartbeat", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent("player-state.json")
    }
}

// MARK: - AutoMixCoordinatorDelegate (smart mixing)

extension PlayerService: AutoMixCoordinatorDelegate {
    /// Local file URL for analysis. The song cache first; when the song
    /// has no cached copy and "分析网络歌曲" (`analyzesStreamingTracks`)
    /// is on, the whole song is downloaded on demand through the
    /// playback resolve ladder (`resolveCrossfadeAsset`: cache, then the
    /// official URL, then custom sources) and staged in tmp for the
    /// analyzer — MeloX's chain (full download, staged, max 3 files).
    /// A staged file still counts as streaming (`isDownloaded` false),
    /// so the coordinator's gate still decides. Any failure — no track,
    /// no URL, download error — returns nil and the planner falls back
    /// to the fixed crossfade; the song switch never waits on this.
    /// With the switch off, uncached songs stay unanalyzed, exactly as
    /// before. The analysis download never touches AudioCache (no lease
    /// to hold across the analysis, no race with playback's own cache
    /// writer); the incoming song still ends up cached the normal way,
    /// by playback's resource loader while it plays.
    func autoMixLocalAudio(forTrackID trackID: Int) async -> AutoMixLocalAudio? {
        let settings = SettingsManager.shared
        let quality = settings.preferredPlaybackQuality
        if settings.enableAudioCache {
            do {
                if let cached = try await AudioCache.shared.entry(
                    for: trackID,
                    requestedQuality: quality.rawValue,
                    requiresServedQuality: MusicProviderContext.shared.current == .netease && !usesOfflineQueue
                ) {
                    return AutoMixLocalAudio(fileURL: cached.fileURL, isDownloaded: true)
                }
            } catch {
                // No cached copy: try the on-demand download below.
            }
        }
        guard settings.autoMix.analyzesStreamingTracks else { return nil }
        guard let track = trackForAutoMix(trackID: trackID) else { return nil }
        guard let asset = await resolveCrossfadeAsset(for: track) else { return nil }
        // The ladder may have found a cached copy after all (raced with
        // playback caching it): use it as a download, not a staged file.
        if asset.url.isFileURL {
            if let lease = asset.cacheLease { releaseAudioCacheLease(lease) }
            return AutoMixLocalAudio(fileURL: asset.url, isDownloaded: true)
        }
        guard asset.url.scheme?.lowercased() == "https"
                || asset.url.scheme?.lowercased() == "http" else { return nil }
        do {
            let staged = try await autoMixAnalysisDownloader.stagedFile(
                forTrackID: trackID, remoteURL: asset.url
            )
            return AutoMixLocalAudio(fileURL: staged, isDownloaded: false)
        } catch {
            // Download failed: the planner falls back — never block the switch.
            return nil
        }
    }

    /// The track behind an AutoMix pair side: the outgoing side is the
    /// current track, the incoming side is in the play-next list or the
    /// active queue (same lookup as `autoMixPlaybackURL`).
    private func trackForAutoMix(trackID: Int) -> Track? {
        if currentTrack?.id == trackID { return currentTrack }
        return playNextList.first(where: { $0.id == trackID })
            ?? activeQueue.first(where: { $0.id == trackID })
    }

    /// Playable URL for the incoming track, from the same ladder the
    /// crossfade arm uses (cached file first, then official/custom URL).
    /// A retained cache lease is released at once: the arm re-resolves
    /// and holds its own lease, so keeping this one would pin the entry.
    func autoMixPlaybackURL(forTrackID trackID: Int) async -> URL? {
        guard let track = playNextList.first(where: { $0.id == trackID })
            ?? activeQueue.first(where: { $0.id == trackID }) else { return nil }
        guard let asset = await resolveCrossfadeAsset(for: track) else { return nil }
        if let lease = asset.cacheLease { releaseAudioCacheLease(lease) }
        return asset.url
    }

    func autoMixCurrentPlaybackTime() -> TimeInterval? {
        livePlaybackTime
    }
}
#endif

#if os(iOS)
import os
private let zzLog = Logger(subsystem: "com.5suodiaowei.heartbeat.zz", category: "seek")
func zzTrace(_ m: String) { zzLog.notice("ZZ \(m, privacy: .public)") }
#endif
