#if os(iOS)
import AVFoundation
import Combine
import AVKit
import MediaPlayer
import SwiftUI
import UIKit

// MARK: - iMusic player page, ported 1:1 (layout, controls, animations)
//
// Source: DreamDZL/iMusic, platforms/ios/Sources/Kumone/Features/Player/NowPlayingView.swift
// (appleMusicCompactLayout and its dependencies). Wired to Coda's PlayerService.
// The quality picker is a system Menu on the scrubber pill, like Coda's
// NowPlayingQualityControl (the old iMusic full-screen sheet is gone).
// iOS 16 compatible: haptics use UIImpactFeedbackGenerator, symbol effects use
// Coda's PlayerSymbolTransition / PlayerSymbolBounce modifiers.

/// Motion vocabulary for the player. Springs, not eases: the system player
/// moves with a soft settle, and one shared set keeps every part in step.
enum IMusicMotion {
    /// Song ↔ lyrics page change, deck show/hide, artwork move.
    static let page = Animation.spring(response: 0.5, dampingFraction: 0.86)
    /// Sung lyric line swelling in while the previous one relaxes.
    static let lyricEmphasis = Animation.spring(response: 0.55, dampingFraction: 0.78)
    /// Artwork growing back when playback resumes (slight overshoot).
    static let artworkPlay = Animation.spring(response: 0.55, dampingFraction: 0.66)
    /// Artwork receding when paused (no overshoot).
    static let artworkPause = Animation.spring(response: 0.5, dampingFraction: 0.9)
    /// Lyric auto-scroll to the sung line.
    static let lyricScroll = Animation.spring(response: 0.6, dampingFraction: 0.9)
}

/// Shared press timing: a fast, damped press and a softer release with a
/// little overshoot, the feel of system controls.
enum IMusicPressMotion {
    static let down = Animation.spring(response: 0.18, dampingFraction: 0.86)
    static let release = Animation.spring(response: 0.42, dampingFraction: 0.62)
}

/// Light impact haptics. iMusic uses `.sensoryFeedback` (iOS 17+); Coda
/// targets iOS 16, so the generator is used directly.
enum IMusicHaptics {
    static func lightImpact() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}

/// Fixed cold-light palette for the player page (2026-12-30 spec):
/// red/orange theme tints are gone, the seven progress styles keep
/// their own materials untouched.
enum IMusicPlayerPalette {
    // One shared cold palette (Theme.ColdGlass) so the player
    // page, home capsule and bottom bar cannot drift apart.
    static let highlight = Theme.ColdGlass.highlight // #F4FBFF
    static let secondary = Theme.ColdGlass.highlight.opacity(0.78)
    /// Was white 0.48: over a warm blurred cover the bottom
    /// buttons read as blurred smudges (1.4.4 device feedback).
    static let inactive = Theme.ColdGlass.inactiveOnArtwork
    static let track = Theme.ColdGlass.highlight.opacity(0.18)
    static let glow = Theme.ColdGlass.glow // #7EE3FF
    static let glassStroke = Theme.ColdGlass.stroke
}

// MARK: - PlayerService adapters (iMusic API surface, backed by Coda)

extension PlayerService {
    /// Currently requested quality tier (iMusic's `currentQuality`).
    var imusicCurrentQuality: AudioQuality { SettingsManager.shared.audioQuality }

    /// LX-style identifier of the requested tier (iMusic's `requestedQuality`).
    var imusicRequestedQuality: String? { SettingsManager.shared.audioQuality.lxType }

    /// Coda has no separate resolving flag; buffering is the equivalent state
    /// for the quality badge ("检测中").
    var imusicIsResolvingSource: Bool { isBuffering }

    /// Switch the current track to the given quality (iMusic's `selectQuality`).
    func imusicSelectQuality(_ quality: AudioQuality) {
        Task { await switchAudioQuality(to: quality, alwaysHighest: false) }
    }

    /// Tiers the current source advertises for the current track
    /// (iMusic's `availableQualitiesForCurrentTrack`). Same sources as
    /// NowPlayingQualityControl: the serving unblock source, else NetEase.
    /// Returns the options with their unified titles (measured bitrate,
    /// e.g. "无损 · 约 792 kbps") so the portrait menu shows exactly the
    /// same rows as the landscape menu instead of the platform's own
    /// labels ("无损 FLAC" / "极高 · 320 kbps"). Both sources already
    /// return unified options (ascending, deduplicated), so the portrait
    /// menu's row order is unchanged.
    func imusicAvailableQualities() async -> [AudioQualityOption] {
        guard let track = currentTrack else { return [] }
        let id = track.id
        if let source = currentUnblockSourceID {
            let options = await UnblockResolver.qualityOptions(for: track, source: source)
            guard !Task.isCancelled, currentTrack?.id == id,
                  currentUnblockSourceID == source else { return [] }
            return options
        }
        do {
            let options = try await NeteaseAPI.songAudioQualityOptions(id: id)
            guard !Task.isCancelled, currentTrack?.id == id else { return [] }
            return options
        } catch {
            return []
        }
    }
}

// MARK: - Track swipe

/// Horizontal intent belongs to track navigation, never to the lyrics toggle.
enum IMusicTrackSwipePolicy {
    static func direction(translation: CGSize, predicted: CGSize) -> Int? {
        guard translation.width.isFinite, translation.height.isFinite,
              predicted.width.isFinite, predicted.height.isFinite, abs(translation.width) >= 24,
              abs(translation.width) > abs(translation.height) * 1.5 else { return nil }
        let x = translation.width
        guard abs(x) >= 64 || (abs(predicted.width) >= 180 && x * predicted.width > 0) else { return nil }
        return x < 0 ? 1 : -1
    }
}

/// Horizontal layout for a two-lane title carousel. Keeping the track names in
/// separate viewport-width cells makes their gutter invariant under dragging.
struct IMusicTrackTitleSwipeLayout {
    let width: CGFloat
    let gap: CGFloat
    let direction: Int
    let translation: CGFloat

    var stripOffset: CGFloat {
        direction > 0 ? translation : -(width + gap) + translation
    }
}

struct IMusicTrackSwipeSession {
    let revision: UInt
    var isInvalidated = false
    private(set) var isHorizontal: Bool?

    mutating func update(translation: CGSize) {
        if isHorizontal == nil {
            isHorizontal = abs(translation.width) > abs(translation.height) * 1.5
        }
    }

    func direction(translation: CGSize, predicted: CGSize, currentRevision: UInt) -> Int? {
        guard !isInvalidated, revision == currentRevision, isHorizontal == true else { return nil }
        return IMusicTrackSwipePolicy.direction(translation: translation, predicted: predicted)
    }
}

/// One upper-surface carousel. Vertical drags remain available to the native
/// collapse recognizer; a cancelled drag springs back without changing tracks.
struct IMusicTrackSwipe: ViewModifier {
    let revision: UInt
    let enabled: Bool
    let canGoBack: Bool
    let canGoForward: Bool
    /// Keep artwork stationary while the track-title row previews the queue.
    var movesContent = true
    let onCommit: (Int) -> Void
    var onDragChange: (CGFloat) -> Void = { _ in }
    var onDragEnd: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var isDragging = false
    @State private var session: IMusicTrackSwipeSession?
    @State private var drag: CGFloat = 0
    @State private var settling: CGFloat = 0
    @State private var commitTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        GeometryReader { geometry in
            content
                .frame(width: geometry.size.width, height: geometry.size.height)
                .offset(x: reduceMotion || !movesContent ? 0 : settling + drag)
                .opacity(reduceMotion || !movesContent
                         ? 1
                         : 1 - min(abs(settling + drag) / max(1, geometry.size.width), 1) * 0.3)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 18, coordinateSpace: .global)
                        .updating($isDragging) { _, state, _ in state = true }
                        .onChanged { value in
                            guard enabled, commitTask == nil else { return }
                            if session == nil { session = IMusicTrackSwipeSession(revision: revision) }
                            session?.update(translation: value.translation)
                            guard session?.isHorizontal == true, session?.isInvalidated == false else { return }
                            onDragChange(value.translation.width)
                            let available = value.translation.width < 0 ? canGoForward : canGoBack
                            withTransaction(Transaction(animation: nil)) {
                                drag = value.translation.width * (available ? 0.75 : 0.12)
                            }
                        }
                        .onEnded { value in
                            let direction = session?.direction(translation: value.translation,
                                                               predicted: value.predictedEndTranslation,
                                                               currentRevision: revision)
                            session = nil
                            guard enabled, commitTask == nil, let direction,
                                  (direction > 0 ? canGoForward : canGoBack) else {
                                onDragEnd()
                                withAnimation(reduceMotion ? nil : IMusicMotion.page) { drag = 0 }
                                return
                            }
                            withTransaction(Transaction(animation: nil)) { settling = drag; drag = 0 }
                            withAnimation(reduceMotion ? nil : .easeIn(duration: 0.16)) {
                                settling = reduceMotion ? 0 : (direction > 0 ? -1 : 1) * geometry.size.width
                            }
                            commitTask = Task { @MainActor in
                                do { try await Task.sleep(for: .milliseconds(reduceMotion ? 0 : 160)) }
                                catch { return }
                                guard !Task.isCancelled else { return }
                                commitTask = nil
                                withTransaction(Transaction(animation: nil)) {
                                    settling = reduceMotion ? 0 : (direction > 0 ? 1 : -1) * geometry.size.width * 0.3
                                }
                                onCommit(direction)
                                onDragEnd()
                                withAnimation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.9)) { settling = 0 }
                            }
                        }
                )
        }
        .clipped()
        .onChange(of: revision) { _ in
            session?.isInvalidated = true
            onDragEnd()
            commitTask?.cancel()
            commitTask = nil
            withAnimation(reduceMotion ? nil : IMusicMotion.page) { drag = 0; settling = 0 }
        }
        .onChange(of: enabled) { enabled in
            guard !enabled else { return }
            session?.isInvalidated = true
            onDragEnd()
            commitTask?.cancel()
            commitTask = nil
            withAnimation(reduceMotion ? nil : IMusicMotion.page) { drag = 0; settling = 0 }
        }
        .onChange(of: isDragging) { active in
            if !active {
                // onEnded gets first refusal. A cancelled recognizer has no
                // onEnded; clear its session on the following main-loop turn.
                DispatchQueue.main.async {
                    guard !isDragging else { return }
                    session = nil
                    onDragEnd()
                    withAnimation(reduceMotion ? nil : IMusicMotion.page) { drag = 0 }
                }
            }
        }
        .onDisappear {
            commitTask?.cancel()
            commitTask = nil
            session = nil
            drag = 0
            settling = 0
            onDragEnd()
        }
    }
}

/// Only the active portrait page supplies an anchor. No cached screen-space
/// rectangles can survive a rotation, safe-area change or controls reveal.
private struct IMusicPlayerArtworkAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        if let next = nextValue() { value = next }
    }
}

/// Lyric line frames used only for tap hit-testing. Mutating it does not
/// invalidate any view.
private final class IMusicLyricLineFrameStore {
    var frames: [Int: CGRect] = [:]
}

/// While playing, read the live clock for smooth rendering. While paused,
/// prefer the published value so an asynchronous seek completion can
/// invalidate the scrubber and leave it on the settled position.
enum IMusicPlaybackPositionPolicy {
    static func displayPosition(
        isPlaying: Bool,
        isSeeking: Bool = false,
        livePosition: TimeInterval,
        publishedPosition: TimeInterval
    ) -> TimeInterval {
        let candidate = isPlaying && !isSeeking ? livePosition : publishedPosition
        guard candidate.isFinite else {
            return publishedPosition.isFinite ? max(0, publishedPosition) : 0
        }
        return max(0, candidate)
    }
}

// MARK: - Main layout (iMusic appleMusicCompactLayout, portrait iPhone)

/// iMusic's Apple Music-style player page, wired to Coda's PlayerService.
/// Portrait iPhone only; iPad/macOS keep Coda's own layouts.
/// The "…" menu is Coda's `NowPlayingTrackMoreMenu` (kept as-is per the
/// user's instruction), not iMusic's menu. The quality picker sheet is
/// Quality switching uses an in-page 快捷浮层 (QualityFloatingPanel).
struct IMusicPlayerPage: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    @ObservedObject private var lyricPiP = LyricPiPController.shared
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var settings: SettingsManager
    @AppStorage(PlayerAppearanceKeys.playerSkin)
    private var playerSkinRaw = PlayerSkin.classic.rawValue
    @StateObject private var motionFrameRate = IMusicFrameRateLease()

    let onOpenDestination: (Destination) -> Void
    var onAddToPlaylist: (() -> Void)? = nil
    var onShowComments: (() -> Void)? = nil

    @State private var artworkImage: PlatformImage?
    @State private var artworkSourceKey: String?
    @State private var activeIndex: Int?
    @State private var lyricLineFrames = IMusicLyricLineFrameStore()
    @State private var lyricViewportFrame: CGRect = .zero
    @State private var lyricsPageHeight: CGFloat = 0
    // The lyrics page height while the bottom deck is visible (full height
    // minus the deck), plus the deck height itself. The reading target is
    // derived from this fixed geometry — 46% of it while the deck is
    // visible, 50% of the full height once the deck hides — so the active
    // line glides to the middle of the screen. Both values are fixed at
    // layout time; deriving the target from the live page height instead
    // would drag it around as the page grows and shrinks.
    @State private var lyricsTargetBaseHeight: CGFloat = 0
    @State private var lyricsDeckHeight: CGFloat = 0
    // Bumped to re-scroll the active line onto the current reading target
    // once the deck hide/show spring has settled (see
    // scheduleLyricsRecenter).
    @State private var lyricRecenterRevision: UInt = 0
    @State private var lyricRecenterTask: Task<Void, Never>?
    @State private var isUserScrolling = false
    @State private var isLyricsDragActive = false
    @State private var resumeTask: Task<Void, Never>?
    @State private var showLyricsOnMobile = false
    @State private var pageRevision: UInt = 0
    @State private var trackSwipeOffsetX: CGFloat = 0
    @State private var trackSwipeDirection: Int?
    @State private var portraitArtworkRect: CGRect = .zero
    @State private var lyricsControlsVisible = true
    @State private var showTranslationPanel = false
    @State private var lyricsControlsTask: Task<Void, Never>?
    /// A Menu opened from the player page (quality picker, "…" menu) is
    /// currently up. While true, the lyrics-page bottom controls must not
    /// auto-hide: the user is mid-action and hasn't chosen anything yet.
    @State private var isPlayerMenuOpen = false
    /// When the current Menu opened. The Menu close signal is not
    /// reliable (Menu content has no teardown lifecycle — see
    /// MenuLifetimeObserver), so the flag can latch true after a
    /// tap-outside dismissal; the auto-hide treats a flag older than
    /// the stale-menu bound as a missed close instead of holding the
    /// controls forever.
    @State private var playerMenuOpenedAt: Date?
    @State private var showAddToPlaylist = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.nowPlayingTransitionNamespace) private var transitionNamespace
    @Environment(\.imusicPullDownState) private var pullDownState
    /// Finger is pulling the card down: freeze decorative motion so
    /// nothing lags behind the card transform (pull-down ghost fix).
    @State private var isPullDownActive = false
    @ScaledMetric(relativeTo: .largeTitle) private var lyricFontSize: CGFloat = 34
    /// Centre play/pause glyph flashed when the large artwork is
    /// tapped (the transport row is gone: swipe skips, tap pauses).
    @State private var artworkFlashIcon: String?
    @State private var artworkFlashTask: Task<Void, Never>?
    @State private var showQueueOnMobile = false
    /// Cover pinch-peek is zoomed: one-finger drag pans the cover instead
    /// of swiping to the next track.
    @State private var coverPeekZoomActive = false
    /// Phase-3 idle dimming: after 4.5 s without interaction the
    /// quality badge, volume row and bottom toolbar ease down to
    /// 0.45 opacity; any touch restores them. The progress
    /// bar itself never dims.
    @State private var chromeDimmed = false
    @State private var chromeIdleTask: Task<Void, Never>?
    @State private var lastChromeActivityAt = Date.distantPast
    /// One light haptic per artwork swipe, fired when the drag
    /// crosses the commit threshold (not on every move).
    @State private var trackSwipeHapticArmed = true

    init(onOpenDestination: @escaping (Destination) -> Void,
         onAddToPlaylist: (() -> Void)? = nil,
         onShowComments: (() -> Void)? = nil) {
        self.onOpenDestination = onOpenDestination
        self.onAddToPlaylist = onAddToPlaylist
        self.onShowComments = onShowComments
        let player = PlayerService.shared
        var seededImage: PlatformImage?
        if let picURL = player.currentTrack?.album.picUrl,
           let url = picURL.resizedImageURL(1536),
           let image = ImageCache.shared.cachedImage(for: url) {
            seededImage = image
        }
        _artworkImage = State(initialValue: seededImage)
        _artworkSourceKey = State(initialValue: seededImage == nil ? nil : player.currentTrack?.album.picUrl)
    }

    var body: some View {
        ZStack {
            backdrop
            GeometryReader { geo in
                appleMusicCompactLayout(size: geo.size)
                    .frame(width: geo.size.width, height: geo.size.height)
            }
        }
        .preferredColorScheme(settings.appearance.preferredColorScheme)
        .background(IMusicFrameRateAnchor(lease: motionFrameRate).frame(width: 0, height: 0))
        .keepsScreenAwake(keepsScreenAwake)
        // Idle-dimming activity: simultaneous so buttons, scrubbing
        // and swipes keep working exactly as before; a touch only
        // restores the chrome and re-arms the idle timer.
        .simultaneousGesture(TapGesture().onEnded { noteChromeActivity() })
        .simultaneousGesture(DragGesture(minimumDistance: 8)
            .onChanged { _ in noteChromeActivity() }
            .onEnded { _ in noteChromeActivity() })
        .onAppear { scheduleChromeIdleDim() }
        .onDisappear {
            chromeIdleTask?.cancel()
            chromeIdleTask = nil
            chromeDimmed = false
        }
        .onReceive(pullDownPublisher) { isPullDownActive = $0 }
        .onChange(of: player.isPlaying) { _ in noteChromeActivity() }
        .onChange(of: player.currentTrack?.playbackIdentityKey) { _ in
            noteChromeActivity()
        }
        .task(id: player.currentTrack.map { "\($0.playbackIdentityKey)|\($0.album.picUrl ?? "")" }) {
            await loadArtwork()
        }
        // Two-arg onChange is iOS 17+; this file builds for iOS 16, so the
        // one-arg form (new value) is used here, like the rest of the file.
        .onChange(of: isPlayerMenuOpen) { isOpen in
            noteChromeActivity()
            if isOpen {
                // A menu opened from the player page: hold the bottom
                // controls so the 3s auto-hide can't slide them away while
                // the user is still choosing. The in-flight hide task is
                // deliberately NOT cancelled here: cancelling it left the
                // re-arm entirely to the menu-close signal, and that
                // signal never arrives for a tap-outside dismissal (Menu
                // content has no teardown lifecycle — the lifetime
                // observer's deinit doesn't fire), so the controls stayed
                // up forever after one menu open. The task keeps its
                // countdown and re-arms itself at wake-up while a menu
                // is up; the stale-menu bound is the backstop.
                playerMenuOpenedAt = Date()
                // And hold the display at full refresh for the menu's
                // entrance animation, like the page switch and tap-to-show
                // already do: without it the panel can sit at the low rate
                // paced by the 30 Hz background link when the menu opens,
                // and the animation starts on a starved frame budget.
                motionFrameRate.request()
            } else {
                playerMenuOpenedAt = nil
                if showLyricsOnMobile, lyricsControlsVisible, !showAddToPlaylist {
                    // Menu closed: resume the normal 3s auto-hide from now, so
                    // the controls neither hide instantly nor stay up forever.
                    scheduleLyricsControlsAutoHide()
                }
            }
        }
        .onChange(of: showAddToPlaylist) { isPresented in
            // The hide task is deliberately not cancelled while the sheet
            // is up either (same reason as the menu above): the wake-up
            // check re-arms it while the sheet is up.
            if !isPresented, showLyricsOnMobile, lyricsControlsVisible, !isPlayerMenuOpen {
                scheduleLyricsControlsAutoHide()
            }
        }
    }

    private var pullDownPublisher: AnyPublisher<Bool, Never> {
        pullDownState?.$isActive.eraseToAnyPublisher()
            ?? Empty().eraseToAnyPublisher()
    }

    // MARK: - Backdrop

    private var backdrop: some View {
        artworkBackdrop
            .background(.black)
            .modifier(IMusicPlayerCardClip())
            .ignoresSafeArea()
    }

    private var artworkBackdrop: some View {
        // The background style comes from the player-appearance
        // setting: flowing light (Coda's fluid background) or blurred
        // artwork. The page chrome is
        // white-on-dark by design, so the background is forced dark
        // like the rest of the page instead of following the system
        // theme. While a menu is open the background freezes on its
        // last frame: the menu is a live-blur card, and an animated
        // layer under it forces the blur to be recomputed for the
        // whole card on every animation frame — that's the stutter.
        // A frozen backdrop (a still frame of the fluid background)
        // lets the blur be computed once and the animation become a
        // cheap transform. The flow resumes exactly where it stopped
        // when the menu closes.
        NowPlayingBackground(
            artworkURL: player.currentTrack.flatMap { CoverFallbackResolver.ownCoverURLString($0) }.flatMap(URL.init(string:)),
            isPlaying: player.isPlaying,
            // Frozen while a menu is open (live-blur cost) and while
            // the card is being pulled down: the fluid Metal layer
            // presents asynchronously and would otherwise trail one
            // frame behind the drag transform as a ghost smear.
            frozen: isPlayerMenuOpen || isPullDownActive,
            incomingArtworkURL: player.autoMixHandoverPreview?.incomingArtworkURL
                .flatMap(URL.init(string:)),
            incomingSeep: player.autoMixHandoverPreview.map {
                min(max((10 - $0.secondsUntilStart) / 10, 0), 1)
            } ?? 0
        )
        .environment(\.colorScheme, .dark)
    }

    /// Whether the screen stays awake on this page, from the
    /// player-appearance setting. The lyrics mode keeps the screen
    /// awake only while the lyrics page is up; the hidden-UI mode
    /// also requires the lyrics controls to be hidden.
    private var keepsScreenAwake: Bool {
        switch settings.playerScreenAwakeMode {
        case .disabled:
            return false
        case .player:
            return true
        case .lyrics:
            return showLyricsOnMobile
        case .hiddenLyricsInterface:
            return showLyricsOnMobile && !lyricsControlsVisible
        }
    }

    /// Any interaction: restore the chrome at once and restart the
    /// 4.5 s idle countdown. Throttled so a long drag does not
    /// recreate the timer on every move event.
    private func noteChromeActivity() {
        let now = Date()
        if chromeDimmed {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
                chromeDimmed = false
            }
        } else if now.timeIntervalSince(lastChromeActivityAt) < 0.5 {
            return
        }
        lastChromeActivityAt = now
        scheduleChromeIdleDim()
    }

    private func scheduleChromeIdleDim() {
        chromeIdleTask?.cancel()
        chromeIdleTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4.5))
            guard !Task.isCancelled else { return }
            // Never dim while paused (the user is looking at the
            // page), while a menu/sheet is up, or under VoiceOver.
            // Re-arm instead so dimming still happens later.
            guard player.isPlaying, !isPlayerMenuOpen, !showAddToPlaylist,
                  !UIAccessibility.isVoiceOverRunning else {
                scheduleChromeIdleDim()
                return
            }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.6)) {
                chromeDimmed = true
            }
        }
    }

    private func loadArtwork() async {
        guard !Task.isCancelled else { return }
        if artworkImage != nil,
           artworkSourceKey == player.currentTrack?.album.picUrl,
           artworkSourceKey != nil {
            return
        }
        guard let track = player.currentTrack else {
            setArtwork(nil)
            return
        }
        let trackID = CoverFallbackResolver.coverIdentityKey(track)
        var urlString = CoverFallbackResolver.ownCoverURLString(track)
        // Bind artwork to the current song immediately: never keep the
        // previous track's cover (or crossfade from it) while the new
        // one loads. A memory-cached cover for THIS song swaps in now;
        // otherwise clear to the placeholder until its own art lands.
        if artworkSourceKey != urlString {
            var seeded: PlatformImage?
            if let own = urlString {
                for size in [1536, 1024, 768, 384] {
                    if let url = own.resizedImageURL(size),
                       let hit = ImageCache.shared.cachedImage(for: url) {
                        seeded = hit; break
                    }
                }
            }
            artworkImage = seeded
            artworkSourceKey = seeded == nil ? nil : urlString
        }
        var cachedImage: PlatformImage?
        if let own = urlString, let url = own.resizedImageURL(1536) {
            cachedImage = await ImageCache.shared.image(for: url)
            guard !Task.isCancelled, player.currentTrack.map(CoverFallbackResolver.coverIdentityKey) == trackID else { return }
        }
        if cachedImage == nil {
            // No cover on the track, or its cover failed to load:
            // complete it from the same song on another platform.
            urlString = await CoverFallbackResolver.crossPlatformCoverURLString(for: track)
            guard !Task.isCancelled, player.currentTrack.map(CoverFallbackResolver.coverIdentityKey) == trackID else { return }
            if let found = urlString, let url = found.resizedImageURL(1536) {
                cachedImage = await ImageCache.shared.image(for: url)
                guard !Task.isCancelled, player.currentTrack.map(CoverFallbackResolver.coverIdentityKey) == trackID else { return }
            }
        }
        guard let urlString, cachedImage != nil else {
            guard !Task.isCancelled, player.currentTrack.map(CoverFallbackResolver.coverIdentityKey) == trackID else { return }
            setArtwork(nil)
            return
        }
        if let image = cachedImage {
            let prepared = await image.byPreparingForDisplay() ?? image
            guard !Task.isCancelled, player.currentTrack.map(CoverFallbackResolver.coverIdentityKey) == trackID else { return }
            setArtwork(prepared)
            artworkSourceKey = urlString
        } else {
            guard player.currentTrack.map(CoverFallbackResolver.coverIdentityKey) == trackID else { return }
            setArtwork(nil)
        }
    }

    private func setArtwork(_ image: PlatformImage?) {
        if image == nil { artworkSourceKey = nil }
        guard image !== artworkImage else { return }
        if reduceMotion {
            artworkImage = image
        } else {
            withAnimation(.easeInOut(duration: 0.35)) { artworkImage = image }
        }
    }

    // MARK: - Compact layout

    private func appleMusicCompactLayout(size: CGSize) -> some View {
        let isShortScreen = size.height < 680
        // No transport row any more: the scrubber sits where
        // previous/play/next were, above volume + accessory row.
        let controlsHeight: CGFloat = isShortScreen ? 184 : 208
        let deckVisible = queuePageVisible || !showLyricsOnMobile || lyricsControlsVisible
        let songPageChrome: CGFloat = isShortScreen ? 112 : 120
        let isImmersiveSkin = PlayerSkin(rawValue: playerSkinRaw) == .immersive
        let artworkSize = max(0, min(
            isImmersiveSkin ? size.width : size.width - 56,
            size.height - controlsHeight - songPageChrome,
            isImmersiveSkin ? size.width : 400
        ))

        return ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                Group {
                    if queuePageVisible {
                        appleMusicQueuePage
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("appleMusicQueuePage")
                    } else if showLyricsOnMobile {
                        appleMusicLyricsPage(revealRegionHeight: controlsHeight, fullHeight: size.height, usesSharedArtwork: true)
                            .transition(.identity)
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("appleMusicLyricsPage")
                    } else {
                        VStack(spacing: 0) {
                            Spacer(minLength: isImmersiveSkin ? 0 : (isShortScreen ? 8 : 14))

                            artworkPlaceholder(size: artworkSize)
                                // Immersive poster bleeds past the
                                // page's 28 pt side margins to the
                                // screen edges.
                                .padding(.horizontal, isImmersiveSkin ? -28 : 0)
                                .padding(.bottom, isImmersiveSkin ? 16 : (isShortScreen ? 22 : 40))

                            trackMetaView
                                .modifier(IMusicNowPlayingDismissExclusion())

                            Spacer(minLength: isShortScreen ? 8 : 16)
                        }
                        .padding(.horizontal, 28)
                        .padding(.top, isImmersiveSkin ? 0 : (isShortScreen ? 18 : 28))
                        .contentShape(Rectangle())
                        .modifier(IMusicNowPlayingDismissRequest())
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("appleMusicSongPage")
                        .transition(.identity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Keep the spacer in the layout and animate its height:
                // a conditional spacer appears/disappears with the default
                // opacity transition, so its height jumped instantly and the
                // lyrics lurched whenever the controls hid or showed.
                Color.clear
                    .frame(height: deckVisible ? controlsHeight : 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlayPreferenceValue(IMusicPlayerArtworkAnchorKey.self) { anchor in
                GeometryReader { proxy in
                    let resolvedRect = anchor.map { proxy[$0] }
                    let rect = resolvedRect ?? portraitArtworkRect
                    artworkView(
                        size: rect.width,
                        identifier: (showLyricsOnMobile || queuePageVisible) ? "lyricsHeaderArtwork" : "nowPlayingArtworkImage",
                        anchorsCollapse: true
                    )
                    .scaleEffect(rect.width > 120 && !player.isPlaying && settings.shrinksPausedArtwork ? 0.88 : 1)
                    // Phase-3 artwork swipe feel: the cover follows
                    // the finger with damping (0.35×, rubber-banded
                    // past 90 pt) and a slight tilt, instead of
                    // staying frozen while only the title previews.
                    // Header-size artwork never moves.
                    .offset(x: rect.width > 120 && !reduceMotion
                            ? Self.dampedSwipeOffset(trackSwipeOffsetX) : 0)
                    .rotationEffect(.degrees(rect.width > 120 && !reduceMotion
                        ? Double(Self.dampedSwipeOffset(trackSwipeOffsetX)) / 40 : 0))
                    .animation(reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.72), value: player.isPlaying)
                    .position(x: rect.midX, y: rect.midY)
                    .animation(portraitArtworkRect == .zero ? nil : pageAnimation, value: rect)
                    .onAppear {
                        // Seed the cached rect when the anchor is already
                        // resolved: onChange below only fires on *changes*,
                        // so if the anchor was delivered before this view
                        // mounted, portraitArtworkRect stayed .zero and the
                        // first cover<->lyrics toggle had no artwork flight
                        // animation (the second one did, because the first
                        // toggle's anchor change had seeded it by then).
                        // Seeding only flips the guard; rect itself is
                        // unchanged here, so nothing animates from it.
                        if let next = resolvedRect { portraitArtworkRect = next }
                    }
                    .onChange(of: resolvedRect) { next in
                        guard let next else { return }
                        portraitArtworkRect = next
                    }
                }
            }
            .modifier(trackSwipe)

            ZStack {
                if deckVisible {
                    appleMusicPlaybackControls(height: controlsHeight)
                        .modifier(IMusicNowPlayingDismissExclusion())
                        .transition(.opacity)
                }
            }
            .animation(pageAnimation, value: deckVisible)
        }
    }

    private func artworkPlaceholder(size: CGFloat) -> some View {
        Color.clear
            .frame(width: size, height: size)
            .anchorPreference(key: IMusicPlayerArtworkAnchorKey.self, value: .bounds) { $0 }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
    }

    private var pageAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.48, dampingFraction: 0.9)
    }

    private func setLyricsPage(_ showLyrics: Bool) {
        guard showLyricsOnMobile != showLyrics || queuePageVisible else { return }
        showQueueOnMobile = false
        motionFrameRate.request()
        resumeTask?.cancel()
        resumeTask = nil
        isUserScrolling = false
        isLyricsDragActive = false
        lyricsControlsTask?.cancel()
        lyricRecenterTask?.cancel()
        withTransaction(Transaction(animation: nil)) {
            pageRevision &+= 1
            lyricsControlsVisible = true
            showLyricsOnMobile = showLyrics
        }
        // Entering the lyrics page must start the 3s auto-hide timer:
        // previously nothing scheduled it here, so the bottom controls
        // stayed visible forever unless the user tapped or sought.
        if showLyrics {
            scheduleLyricsControlsAutoHide()
        }
    }

    /// Rubber-band damping for the artwork's swipe follow: linear
    /// at 0.35× up to 90 pt of finger travel, then progressively
    /// stiffer so the cover never flies off with the finger.
    private static func dampedSwipeOffset(_ translation: CGFloat) -> CGFloat {
        let magnitude = abs(translation)
        let linear = min(magnitude, 90) * 0.35
        let excess = max(magnitude - 90, 0)
        let damped = linear + 24 * CGFloat(1 - exp(-Double(excess) / 120))
        return translation < 0 ? -damped : damped
    }

    private var trackSwipe: IMusicTrackSwipe {
        IMusicTrackSwipe(
            revision: pageRevision,
            enabled: !showLyricsOnMobile && !queuePageVisible && !coverPeekZoomActive,
            canGoBack: !player.isFMMode && (player.currentIndex > 0 || (player.repeatMode == .all && !player.activeQueue.isEmpty)),
            canGoForward: !player.upcomingTracks.isEmpty || player.repeatMode == .all || player.isFMMode,
            movesContent: false,
            onCommit: { direction in
                if direction > 0 { player.next() }
                else { player.previous() }
            },
            onDragChange: { offset in
                trackSwipeOffsetX = offset
                trackSwipeDirection = offset < 0 ? 1 : -1
                // Light tick the moment the swipe is far enough to
                // commit (64 pt, the policy threshold), once per drag.
                if trackSwipeHapticArmed, abs(offset) >= 64 {
                    trackSwipeHapticArmed = false
                    IMusicHaptics.lightImpact()
                }
            },
            onDragEnd: {
                trackSwipeOffsetX = 0
                trackSwipeDirection = nil
                trackSwipeHapticArmed = true
            }
        )
    }

    private var swipePreviewTrack: Track? {
        guard let direction = trackSwipeDirection else { return nil }
        if direction > 0 { return player.upcomingTracks.first }
        let index = player.currentIndex
        if index > 0, player.activeQueue.indices.contains(index - 1) {
            return player.activeQueue[index - 1]
        }
        return player.repeatMode == .all ? player.activeQueue.last : nil
    }

    private var queuePageVisible: Bool { showQueueOnMobile }

    private var appleMusicQueuePage: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                artworkPlaceholder(size: 56)
                trackMeta(compact: true)
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("待播清单").font(.title2.weight(.semibold))
                    Text(player.upcomingTracks.isEmpty ? "没有待播歌曲" : "接下来播放 \(player.upcomingTracks.count) 首")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.6))
                }
                Spacer(minLength: 0)
                if !player.isFMMode {
                    Button { player.toggleShuffle() } label: {
                        accessoryGlyph("shuffle", isActive: player.shuffleEnabled)
                    }
                    .frame(width: 44)
                    .accessibilityLabel(player.shuffleEnabled ? "关闭随机播放" : "开启随机播放")
                    .accessibilityIdentifier("queueShuffle")
                    Button { player.cycleRepeatMode() } label: {
                        accessoryGlyph(player.repeatMode == .one ? "repeat.1" : "repeat", isActive: player.repeatMode != .off)
                    }
                    .frame(width: 44)
                    .accessibilityLabel(player.repeatMode == .off ? "开启循环播放" : "切换循环模式")
                    .accessibilityIdentifier("queueRepeat")
                }
            }
            .buttonStyle(.pressable)

            // Long-press drag to reorder: centre-line swap, edge
            // auto-scroll, haptics, release persists the queue.
            IMusicReorderableQueueList()
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 32)
        .padding(.top, 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private static let deckAccessoryHeight: CGFloat = 44
    private static let deckVerticalPadding: CGFloat = 8
    /// Volume row to bottom toolbar gap: 28 on spacious screens
    /// (2026-12-30 spec 28-32), tighter only on short screens.
    // 洋洋哥哥 2026-12-31: 胶囊进度条和「极高」往上去一点，
    // 还是保持居中。The scrubber block (capsule + time/quality
    // row) moves up by taking space from this gap and giving it
    // to the spacer under the scrubber (see below): volume row
    // and accessory row stay exactly where they were, deck
    // height and artwork size are untouched.
    private static func deckRowSpacing(spacious: Bool) -> CGFloat { spacious ? 14 : 6 }

    private func appleMusicPlaybackControls(height: CGFloat) -> some View {
        // 208 = spacious deck, 184 = short-screen deck.
        let spacious = height > 190
        let playbackControlsHeight: CGFloat = spacious ? 134 : 118

        return ZStack(alignment: .bottom) {
            VStack(spacing: Self.deckRowSpacing(spacious: spacious)) {
                VStack(spacing: 0) {
                    IMusicScrubber(
                        showsRemainingTime: true,
                        chromeDimmed: chromeDimmed,
                        isMenuOpen: $isPlayerMenuOpen,
                        onSeek: {
                            guard showLyricsOnMobile else { return }
                            isUserScrolling = false
                            resumeTask?.cancel()
                            resumeTask = nil
                        }
                    )
                    .frame(height: 76)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(
                        showLyricsOnMobile ? "lyricsProgressControls" : "nowPlayingProgressControls"
                    )

                    Spacer(minLength: spacious ? 30 : 14)

                    if settings.volumeControlMode != .hidden {
                        IMusicVolumeControl()
                            .opacity(chromeDimmed ? 0.45 : 1)
                            .frame(height: 28)
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier(
                                showLyricsOnMobile ? "lyricsVolumeControl" : "nowPlayingVolumeControl"
                            )
                    }
                }
                .frame(height: playbackControlsHeight)
                .simultaneousGesture(TapGesture().onEnded {
                    if showLyricsOnMobile { scheduleLyricsControlsAutoHide() }
                })
                .simultaneousGesture(DragGesture(minimumDistance: 8)
                    .onChanged { _ in
                        guard showLyricsOnMobile else { return }
                        lyricsControlsTask?.cancel()
                        if isUserScrolling {
                            isUserScrolling = false
                            resumeTask?.cancel()
                        }
                    }
                    .onEnded { _ in
                        if showLyricsOnMobile { scheduleLyricsControlsAutoHide() }
                    })

                songPageAccessoryControls
                    .opacity(chromeDimmed ? 0.45 : 1)
                    .frame(height: Self.deckAccessoryHeight)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("nowPlayingAccessoryControls")
            }
            .padding(.vertical, Self.deckVerticalPadding)
            .frame(maxWidth: 460)
            .padding(.horizontal, 28)
            .frame(maxWidth: .infinity)
            .frame(height: height, alignment: .bottom)
        }
        .frame(height: height, alignment: .bottom)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("nowPlayingBottomControls")
        .accessibilityAction(named: Text(player.isPlaying ? "暂停" : "播放")) {
            togglePlaybackFromArtwork()
        }
        .accessibilityAction(named: Text("下一首")) { player.next() }
        .accessibilityAction(named: Text("上一首")) {
            if !player.isFMMode { player.previous() }
        }
    }

    // MARK: - Lyrics page

    private func appleMusicLyricsPage(
        revealRegionHeight: CGFloat? = nil,
        fullHeight: CGFloat = 0,
        usesSharedArtwork: Bool = false
    ) -> some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                // The whole header row is a dismiss region (drag only, no
                // tap): together with the drag indicator above it, a downward
                // swipe starting anywhere near the grabber closes the page.
                // The star / "…" buttons stay usable — the host refuses the
                // dismiss pan for touches starting on a UIControl.
                HStack(spacing: 12) {
                    if usesSharedArtwork {
                        artworkPlaceholder(size: 56)
                    } else {
                        artworkView(size: 56, identifier: "lyricsHeaderArtwork", anchorsCollapse: true)
                    }
                    trackMeta(compact: true)
                }
                .padding(.bottom, 14)
                .modifier(IMusicNowPlayingDismissRequest())

                ZStack(alignment: .trailing) {
                    lyricsColumn
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // Right-side empty strip: the lyrics ScrollView spans the
                    // full width, so a downward swipe here would otherwise
                    // land on the scroll view and never reach the dismiss pan
                    // (the host refuses touches starting on a UIScrollView).
                    // This transparent overlay sits above the scroll view and
                    // makes the strip a dismiss region instead. Taps still
                    // reach the page's tap-to-seek / reveal handling, and the
                    // left side (where the lines are) keeps scrolling.
                    Color.clear
                        .frame(width: (geometry.size.width - 64) * 0.25)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .modifier(IMusicNowPlayingDismissRequest())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Translation entry stays resident at the lyrics
                // page's bottom-left like Apple Music: it used to
                // appear only when the song already had translation
                // data AND the auto-hiding controls were up, so it
                // was effectively invisible. No data greys it out
                // and the panel says so instead of hiding the entry.
                Group {
                    VStack(alignment: .leading, spacing: 10) {
                        if showTranslationPanel {
                            // Apple Music-style quick panel, in place:
                            // tap the row to toggle, no sheet.
                            Button {
                                if hasLyricTranslation {
                                    settings.showLyricsTranslation.toggle()
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("显示翻译")
                                            .font(.system(size: 16, weight: .semibold))
                                        if !hasLyricTranslation {
                                            Text("这首歌暂无翻译数据")
                                                .font(.system(size: 12))
                                                .foregroundStyle(.white.opacity(0.6))
                                        }
                                    }
                                    Spacer(minLength: 24)
                                    if hasLyricTranslation,
                                       settings.showLyricsTranslation {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 15, weight: .bold))
                                    }
                                }
                                .padding(.horizontal, 16)
                                .frame(height: hasLyricTranslation ? 48 : 60)
                                .background(.black.opacity(0.55),
                                            in: RoundedRectangle(cornerRadius: 14,
                                                                 style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 14,
                                                     style: .continuous)
                                        .strokeBorder(.white.opacity(0.25),
                                                      lineWidth: 0.75)
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("显示翻译")
                            .accessibilityValue(!hasLyricTranslation
                                                ? "这首歌暂无翻译数据"
                                                : settings.showLyricsTranslation
                                                ? "已开启" : "已关闭")
                            .transition(.opacity.combined(
                                with: .offset(y: 8)))
                        }
                        HStack {
                            Button {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    showTranslationPanel.toggle()
                                }
                            } label: {
                                Image(systemName: "character.bubble.fill")
                                    .font(.system(size: 20, weight: .semibold))
                                    .foregroundStyle(settings.showLyricsTranslation
                                                     && hasLyricTranslation
                                                     ? IMusicPlayerPalette.glow
                                                     : IMusicPlayerPalette.highlight)
                                    .frame(width: 44, height: 44)
                                    .liquidGlass(.clearInteractive,
                                                 tint: Theme.ColdGlass.glassTint,
                                                 in: Circle())
                                    .overlay {
                                        Circle().strokeBorder(
                                            IMusicPlayerPalette.glassStroke,
                                            lineWidth: 0.75)
                                    }
                                    .opacity(hasLyricTranslation ? 1 : 0.55)
                            }
                            .buttonStyle(.pressable)
                            .accessibilityLabel("歌词翻译选项")
                            .accessibilityValue(!hasLyricTranslation
                                                ? "这首歌暂无翻译数据"
                                                : settings.showLyricsTranslation
                                                ? "翻译已显示" : "翻译已隐藏")
                            Spacer()
                            // 画中画悬浮歌词入口，与翻译按钮同在歌词页
                            // 底部工具区（右下角）。不支持 PiP 的设备
                            // 按钮禁用置灰，辅助功能里说明原因。
                            Button {
                                lyricPiP.toggle()
                            } label: {
                                Image(systemName: lyricPiP.isActive
                                      || lyricPiP.isStarting
                                      ? "pip.fill" : "pip")
                                    .font(.system(size: 20, weight: .semibold))
                                    .foregroundStyle(lyricPiP.isActive
                                                     || lyricPiP.isStarting
                                                     ? IMusicPlayerPalette.glow
                                                     : IMusicPlayerPalette.highlight)
                                    .frame(width: 44, height: 44)
                                    .liquidGlass(.clearInteractive,
                                                 tint: Theme.ColdGlass.glassTint,
                                                 in: Circle())
                                    .overlay {
                                        Circle().strokeBorder(
                                            IMusicPlayerPalette.glassStroke,
                                            lineWidth: 0.75)
                                    }
                                    .opacity(LyricPiPController.isSupported
                                             ? 1 : 0.35)
                            }
                            .buttonStyle(.pressable)
                            .accessibilityLabel("画中画悬浮歌词")
                            .accessibilityValue(
                                !LyricPiPController.isSupported
                                ? "此设备不支持画中画"
                                : lyricPiP.isActive ? "已开启" : "已关闭")
                            .accessibilityIdentifier("lyricPictureInPicture")
                            .alert("画中画歌词",
                                   isPresented: Binding(
                                    get: { lyricPiP.lastErrorMessage != nil },
                                    set: { if !$0 { lyricPiP.clearError() } })) {
                                Button("知道了", role: .cancel) {
                                    lyricPiP.clearError()
                                }
                            } message: {
                                Text(lyricPiP.lastErrorMessage ?? "")
                            }
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.bottom, 8)
                    .animation(.easeOut(duration: 0.2),
                               value: showTranslationPanel)
                }
            }
            .padding(.horizontal, 32)
            .padding(.top, 22)
            .frame(width: geometry.size.width, height: geometry.size.height)
            .contentShape(Rectangle())
            .coordinateSpace(name: "lyricsPage")
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { lyricsPageHeight = $0 }
            .onAppear {
                lyricsTargetBaseHeight = fullHeight - (revealRegionHeight ?? 0)
                lyricsDeckHeight = revealRegionHeight ?? 0
            }
            .onChange(of: fullHeight) { lyricsTargetBaseHeight = $0 - (revealRegionHeight ?? 0) }
            .onChange(of: revealRegionHeight) {
                lyricsTargetBaseHeight = fullHeight - ($0 ?? 0)
                lyricsDeckHeight = $0 ?? 0
            }
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: Text("显示播放控制")) { revealLyricsControls() }
            .simultaneousGesture(SpatialTapGesture(coordinateSpace: .named("lyricsPage"))
                .onEnded { value in
                    if let revealRegionHeight,
                       IMusicPresentationMetrics.isLyricsControlsRevealTap(
                           locationY: value.location.y,
                           pageHeight: geometry.size.height,
                           revealRegionHeight: revealRegionHeight,
                           controlsVisible: lyricsControlsVisible
                       ) {
                        revealLyricsControls()
                        return
                    }
                    guard lyricViewportFrame.contains(value.location),
                          let id = lyricLineFrames.frames.first(where: { $0.value.contains(value.location) })?.key,
                          let line = player.lyrics?.lines.first(where: { $0.id == id }),
                          line.time.isFinite else { return }
                    resumeTask?.cancel()
                    isUserScrolling = false
                    player.seek(to: line.time)
                    if lyricsControlsVisible { scheduleLyricsControlsAutoHide() }
                })
        }
    }

    private func revealLyricsControls() {
        guard showLyricsOnMobile else { return }
        motionFrameRate.request()
        withAnimation(pageAnimation) {
            lyricsControlsVisible = true
        }
        scheduleLyricsRecenter()
        scheduleLyricsControlsAutoHide()
    }

    private func scheduleLyricsControlsAutoHide() {
        lyricsControlsTask?.cancel()
        lyricsControlsTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, showLyricsOnMobile, !queuePageVisible, !isLyricsDragActive else { return }
            if isPlayerMenuOpen || showAddToPlaylist {
                // A menu/sheet is still up: try again in 3s instead of
                // giving up. But the menu flag can latch: its close
                // signal is the Menu content's @StateObject deinit, and
                // that never fires on a tap-outside dismissal (Menu
                // content has no teardown lifecycle — onDisappear and
                // didMoveToWindow already proved this in 1.0.2/1.0.3).
                // A real menu session is a few seconds, so a flag older
                // than 15s is a missed close, not a menu still open:
                // clear it and return — the close handler re-arms the
                // hide from now, so the controls can never stay up
                // forever. The sheet flag is a plain binding whose close
                // signal is reliable, so the bound applies to the menu
                // only; if the sheet is still up, its own close handler
                // re-arms the hide when it dismisses.
                if isPlayerMenuOpen, !showAddToPlaylist,
                   let openedAt = playerMenuOpenedAt,
                   Date().timeIntervalSince(openedAt) > 15 {
                    isPlayerMenuOpen = false
                    playerMenuOpenedAt = nil
                    return
                }
                scheduleLyricsControlsAutoHide()
                return
            }
            guard !UIAccessibility.isVoiceOverRunning else { return }
            motionFrameRate.request()
            withAnimation(pageAnimation) {
                lyricsControlsVisible = false
            }
            scheduleLyricsRecenter()
        }
    }

    /// Re-scrolls the active line onto the current reading target once the
    /// deck hide/show spring has settled. The headroom glide carries the
    /// line in the common case, but a line change that lands inside the
    /// 0.48s transition snapshots the mid-animation layout in scrollToLyric
    /// and can leave the line well below center until the next line change;
    /// this glides it the rest of the way. It fires ~1.2s after the flip,
    /// when the 0.48s spring is settled — firing earlier would snapshot a
    /// still-moving headroom and overshoot by the remaining travel. A
    /// no-op when the line is already on target.
    private func scheduleLyricsRecenter() {
        lyricRecenterTask?.cancel()
        lyricRecenterTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, showLyricsOnMobile, !queuePageVisible,
                  !isUserScrolling, !isLyricsDragActive else { return }
            lyricRecenterRevision &+= 1
        }
    }

    // MARK: - Accessory row + artwork tap

    private var songPageAccessoryControls: some View {
        HStack(spacing: 0) {
            Button {
                setLyricsPage(queuePageVisible || !showLyricsOnMobile)
            } label: {
                accessoryGlyph(showLyricsOnMobile && !queuePageVisible ? "quote.bubble.fill" : "quote.bubble",
                               isActive: showLyricsOnMobile && !queuePageVisible,
                               bareIcon: true)
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(showLyricsOnMobile && !queuePageVisible ? "返回歌曲页" : "显示同步歌词")
            .accessibilityAddTraits(showLyricsOnMobile && !queuePageVisible ? .isSelected : [])
            .accessibilityIdentifier("showSynchronizedLyrics")

            IMusicRoutePickerButton(diameter: 44, glyphSize: 20, tint: IMusicPlayerPalette.highlight, background: .clear, bareIcon: true)
                .frame(maxWidth: .infinity)

            Button {
                pageRevision &+= 1
                lyricsControlsTask?.cancel()
                lyricsControlsVisible = true
                motionFrameRate.request()
                withAnimation(pageAnimation) { showQueueOnMobile.toggle() }
                if !showQueueOnMobile, showLyricsOnMobile { scheduleLyricsControlsAutoHide() }
            } label: {
                accessoryGlyph("list.bullet", isActive: showQueueOnMobile, bareIcon: true)
            }
            .buttonStyle(.pressable)
            .accessibilityLabel("播放队列")
            .accessibilityIdentifier("showPlaybackQueue")

        }
        // No GlassEffectContainer here any more: the bottom three
        // (lyrics / AirPlay / queue) are bare icons — no outer
        // circle, no fill, no glass — so there is nothing to fuse
        // and no container lighting pass over the animated
        // backdrop (卡顿治理 C).
        .frame(maxWidth: 360)
    }

    /// `bareIcon` is the bottom-row treatment (lyrics / queue, and
    /// AirPlay via `IMusicRoutePickerButton`): icon only — no
    /// outer circle, no fill and no glass at all, just a semibold
    /// glyph (洋洋哥哥 2026-12-31: 下面按钮把外圆去掉). Each
    /// `liquidGlass(.clearInteractive)` disc was a backdrop-sampling
    /// layer plus a halo stroke with a radius-7 glow shadow behind
    /// it; three of those over the animated backdrop re-sampled
    /// every frame (卡) and the refracted rim + glyph shadow read
    /// as 糊. A bare glyph samples nothing, stays razor sharp,
    /// and press feedback still comes from `.pressable`. The 44pt
    /// frame / hit area and the active dot underneath stay, so
    /// positions and tap targets do not move.
    /// Queue-page shuffle/repeat keep the glass disc (unchanged).
    private func accessoryGlyph(_ systemName: String, isActive: Bool,
                                bareIcon: Bool = false) -> some View {
        let glyph = VStack(spacing: 3) {
            Image(systemName: systemName)
                // Semibold, not bold, on the bottom row: bold
                // strokes at 20pt close up quote.bubble/list.bullet
                // counters and merge into a blob (糊 feedback).
                .font(.system(size: 20, weight: bareIcon ? .semibold : .bold))
                .foregroundStyle(isActive ? IMusicPlayerPalette.glow
                                          : IMusicPlayerPalette.highlight)
                // No shadow on the bottom row: the old radius-2
                // black shadow smeared every glyph edge. The bare
                // glyph at full-strength highlight carries contrast.
                .shadow(color: bareIcon ? .clear : .black.opacity(0.45),
                        radius: bareIcon ? 0 : 2, y: bareIcon ? 0 : 1)
            Circle()
                .fill(isActive ? IMusicPlayerPalette.glow : Color.clear)
                .frame(width: 4, height: 4)
        }
        .frame(width: 44, height: 44)
        return Group {
            if bareIcon {
                // Icon only: no outer circle / ring / fill.
                glyph
            } else {
                glyph.liquidGlass(.clearInteractive,
                                  tint: Theme.ColdGlass.glow.opacity(0.05),
                                  in: Circle())
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(Rectangle())
    }

    private var hasLyricTranslation: Bool {
        player.lyrics?.lines.contains { line in
            guard let translation = line.translation else { return false }
            return !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } == true
    }

    /// Tap the large artwork (vinyl first, every skin unified —
    /// with the transport row gone the other skins would have no
    /// pause entry at all) to play/pause. Swipe left/right still
    /// skips, pull-down still dismisses, double-tap still zooms
    /// the cover peek (CoverPeekModifier makes single/double
    /// exclusive, so a double-tap never toggles playback).
    private func togglePlaybackFromArtwork() {
        let wasPlaying = player.isPlaying
        IMusicHaptics.lightImpact()
        player.togglePlayPause()
        noteChromeActivity()
        artworkFlashTask?.cancel()
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
            // Intended state, not the published one: resuming a
            // restored session flips `isPlaying` asynchronously.
            artworkFlashIcon = wasPlaying ? "pause.fill" : "play.fill"
        }
        artworkFlashTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.35)) {
                artworkFlashIcon = nil
            }
        }
    }

    /// Centre glyph flashed on artwork tap, then gone. The vinyl
    /// itself stops/starts with `player.isPlaying` (skin rotation
    /// and tonearm already key off it), so no extra disc state.
    @ViewBuilder
    private var artworkFlashOverlay: some View {
        if let artworkFlashIcon {
            ZStack {
                Color.clear
                    .frame(width: 76, height: 76)
                    .liquidGlass(.clearInteractive,
                                 tint: Theme.ColdGlass.glow.opacity(0.05),
                                 in: Circle())
                Image(systemName: artworkFlashIcon)
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(IMusicPlayerPalette.highlight)
                    .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                    .offset(x: artworkFlashIcon == "play.fill" ? 2 : 0)
            }
            .transition(.opacity.combined(with: .scale(scale: 0.85)))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    // MARK: - Track meta

    private var trackMetaView: some View { trackMeta(compact: false) }

    /// Title row shared by the song page, the lyric header and the queue page.
    /// The "…" menu is Coda's own `NowPlayingTrackMoreMenu` (kept as-is);
    /// artist/album navigation lives inside that menu.
    private func trackMeta(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: compact ? 1 : 2) {
                    GeometryReader { geometry in
                        let width = geometry.size.width
                        let currentTitle = player.currentTrack?.name ?? ""
                        let gap: CGFloat = 36
                        Group {
                            if !reduceMotion, let preview = swipePreviewTrack,
                               let direction = trackSwipeDirection {
                                let layout = IMusicTrackTitleSwipeLayout(
                                    width: width,
                                    gap: gap,
                                    direction: direction,
                                    translation: trackSwipeOffsetX
                                )
                                HStack(spacing: gap) {
                                    if direction > 0 {
                                        trackTitleCell(currentTitle, compact: compact, width: width)
                                        trackTitleCell(preview.name, compact: compact, width: width, hidden: true)
                                    } else {
                                        trackTitleCell(preview.name, compact: compact, width: width, hidden: true)
                                        trackTitleCell(currentTitle, compact: compact, width: width)
                                    }
                                }
                                .frame(width: width * 2 + gap, alignment: .leading)
                                .offset(x: layout.stripOffset)
                            } else {
                                trackTitleCell(currentTitle, compact: compact, width: width)
                            }
                        }
                        .frame(width: width, height: geometry.size.height, alignment: .leading)
                        .clipped()
                    }
                    .frame(height: compact ? 22 : 28)
                    // 歌手名 / 专辑名可点：走现有 Destination 导航进
                    // 歌手页/专辑页（播放页先收起，返回回标签页，
                    // 胶囊可重开播放页）；拿不到 id 时严格匹配补齐，
                    // 匹配不上明说，不猜。单行布局不变。
                    HStack(spacing: 6) {
                        if let track = player.currentTrack {
                            NowPlayingTrackDestinationLinks(
                                track: track,
                                font: compact ? Font.subheadline : Font.title3,
                                color: .white.opacity(0.62),
                                onOpenDestination: onOpenDestination)
                            if !track.album.name.isEmpty {
                                Text("·")
                                    .font(compact ? Font.subheadline : Font.title3)
                                    .foregroundStyle(.white.opacity(0.4))
                                NowPlayingAlbumDestinationLink(
                                    track: track,
                                    font: compact ? Font.subheadline : Font.title3,
                                    color: .white.opacity(0.62),
                                    onOpenDestination: onOpenDestination)
                            }
                        }
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let track = player.currentTrack {
                    // Add to playlist lives in the "…" menu now: the menu
                    // item calls back here and opens the existing
                    // AddToPlaylistSheet (same picker as the panel and track
                    // lists). The onAddToPlaylist callback is NOT used here:
                    // it toggles NowPlayingView's playlist panel, which is
                    // only rendered in Coda's own layouts, not this page.
                    // No star here any more: it was the same
                    // `account.toggleLike` as the capsule's red
                    // heart. In capsule style the heart lives in
                    // the progress capsule (and its outside twin,
                    // same likedTrackIDs, so they stay in sync);
                    // the other seven styles have no capsule
                    // heart, so the same heart sits here instead
                    // of leaving those styles with no favourite.
                    if settings.progressBarStyle != .aweCapsule {
                        let liked = account.likedTrackIDs.contains(track.id)
                        Button {
                            Task { await account.toggleLike(trackID: track.id) }
                        } label: {
                            Image(systemName: liked ? "heart.fill" : "heart")
                                .font(.system(size: compact ? 16 : 21, weight: .medium))
                                .foregroundStyle(liked
                                    ? Color(red: 0.996, green: 0.176, blue: 0.333)
                                    : IMusicPlayerPalette.secondary)
                                .modifier(PlayerSymbolTransition(symbol: liked ? "heart.fill" : "heart"))
                                .modifier(PlayerSymbolBounce(trigger: liked ? 1 : 0))
                                .frame(width: compact ? 30 : 34, height: compact ? 30 : 34)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.pressable)
                        .accessibilityLabel(liked ? "取消收藏" : "收藏")
                    }

                    NowPlayingTrackMoreMenu(track: track,
                                            onAddToPlaylist: onAddToPlaylist,
                                            onShowAddToPlaylistSheet: { showAddToPlaylist = true },
                                            onShowComments: onShowComments,
                                            onOpenDestination: onOpenDestination,
                                            onMenuOpenChange: { isPlayerMenuOpen = $0 })
                    .sheet(isPresented: $showAddToPlaylist) {
                        AddToPlaylistSheet(track: track)
                    }
                }
            }
            .frame(maxWidth: 460)
        }
    }

    private func trackTitleCell(
        _ title: String,
        compact: Bool,
        width: CGFloat,
        hidden: Bool = false
    ) -> some View {
        Group {
            if hidden {
                Text(title)
                    .font(compact ? Font.headline : Font.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                // Long titles scroll with edge fade instead of
                // hard-truncating; short ones are plain text.
                MarqueeText(text: title,
                            font: compact ? Font.headline : Font.title3.weight(.semibold))
            }
        }
        .frame(width: width, height: compact ? 22 : 28, alignment: .leading)
        .accessibilityHidden(hidden)
        .accessibilityAddTraits(hidden ? [] : .isHeader)
    }

    // MARK: - Artwork

    private func artworkView(
        size: CGFloat,
        identifier: String = "nowPlayingArtworkImage",
        anchorsCollapse: Bool = false
    ) -> some View {
        let isImmersive = size > 120
            && PlayerSkin(rawValue: playerSkinRaw) == .immersive
        let cornerRadius: CGFloat = isImmersive ? 0
            : size > 120 ? Theme.Radius.cover : min(20, max(8, size * 0.06))
        let artwork = Color.clear
            .overlay {
                if let artworkImage {
                    Image(platformImage: artworkImage)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .id(ObjectIdentifier(artworkImage))
                        .transition(.asymmetric(insertion: .opacity, removal: .identity))
                } else {
                    Rectangle()
                        .fill(.white.opacity(0.06))
                        .overlay(
                            Image(systemName: "music.note")
                                .font(.system(size: min(48, size * 0.42), weight: .light))
                                .foregroundStyle(.white.opacity(0.3))
                        )
                }
            }
            .overlay {
                if size > 120 {
                    DynamicCoverArtworkView(
                        track: player.currentTrack,
                        cover: artworkImage,
                        isPlaying: player.isPlaying,
                        motionEnabled: settings.motionCoverEnabled && !isPullDownActive,
                        lyricEnabled: false
                    )
                }
            }
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            // Shadow on a static background shape, not on the artwork
            // stack: with a dynamic-cover video inside, .shadow on the
            // stack forces an offscreen shadow pass every video frame.
            .background {
                ZStack {
                    // Cold diffuse shadow linked to play/pause:
                    // playing y:18 radius:36 opacity:0.45,
                    // paused y:8 radius:20 (scale 0.88 at call site).
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(.black.opacity(0.01))
                        .shadow(color: Color(red: 10 / 255, green: 18 / 255, blue: 28 / 255)
                                    .opacity(size > 120 ? (player.isPlaying ? 0.45 : 0.30) : 0.2),
                                radius: size > 120 ? (player.isPlaying ? 36 : 20) : 6,
                                y: size > 120 ? (player.isPlaying ? 18 : 8) : 3)
                    if size > 120 {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(.clear)
                            .shadow(color: IMusicPlayerPalette.glow.opacity(0.10),
                                    radius: 24, y: 8)
                    }
                }
            }
            .frame(width: size, height: size)
            .accessibilityLabel("专辑封面")
            .accessibilityIdentifier(identifier)
        // Snap-back pinch peek (double-tap 1 <-> 2.5, pinch max 5, release
        // springs back); inert at header sizes, coexists with swipe-skip.
        // The portrait iPhone page is the player most people actually
        // see; the skin must be applied here, not only in the alternate
        // portrait artwork view, or switching skins changes nothing.
        let skinned = artwork.playerSkin(
            PlayerSkin(rawValue: playerSkinRaw) ?? .classic,
            isPlaying: player.isPlaying,
            accent: IMusicPlayerPalette.glow,
            size: size
        )
        let tapToToggle = size > 120 && !showLyricsOnMobile && !queuePageVisible
        let peekable = skinned
            .overlay { if tapToToggle { artworkFlashOverlay } }
            .modifier(CoverPeekModifier(
                size: size, trackID: player.currentTrack?.id,
                onZoomActiveChange: { coverPeekZoomActive = $0 },
                onSingleTap: tapToToggle ? { togglePlaybackFromArtwork() } : nil))
            .accessibilityHint(tapToToggle ? "点按播放或暂停，左右滑动切歌" : "")
            .accessibilityAction {
                if tapToToggle { togglePlaybackFromArtwork() }
            }
            .accessibilityAction(named: Text(player.isPlaying ? "暂停" : "播放")) {
                if tapToToggle { togglePlaybackFromArtwork() }
            }
            .accessibilityAction(named: Text("下一首")) { player.next() }
            .accessibilityAction(named: Text("上一首")) {
                if !player.isFMMode { player.previous() }
            }
        let matched = matchedArtwork(peekable, size: size)
        if anchorsCollapse {
            return AnyView(matched
                .modifier(IMusicNowPlayingArtwork(image: artworkImage, cornerRadius: cornerRadius))
                .modifier(IMusicNowPlayingDismissRequest()))
        } else {
            return AnyView(matched.modifier(IMusicNowPlayingDismissRequest()))
        }
    }

    /// Phase-4 seamless transition: the large cover shares a
    /// matched-geometry identity with the Cover Flow centre cover
    /// (same track), so opening the player from there flies the
    /// artwork instead of cross-fading. The player side is the
    /// geometry source while presented; Cover Flow yields.
    @ViewBuilder
    private func matchedArtwork(_ view: some View, size: CGFloat) -> some View {
        if size > 120, !reduceMotion, let transitionNamespace,
           let trackID = player.currentTrack?.id {
            view.matchedGeometryEffect(
                id: "coverflow-cover-\(trackID)",
                in: transitionNamespace,
                isSource: player.showNowPlaying)
        } else {
            view
        }
    }

    // MARK: - Lyrics column

    @ViewBuilder
    private var lyricsColumn: some View {
        if let lyrics = player.lyrics, !lyrics.isEmpty {
            // 合唱分列接进常用播放页（此前只在备用页生效）：
            // 男左女右、合唱居中，独唱歌保持原样左对齐。
            let duetSides: [Int: LyricDuetSide] =
                settings.duetLyricsEnabled ? {
                    let timeline = lyrics.synchronizedLines
                    let byID = LyricDuetLayout.sides(
                        for: timeline,
                        artists: player.currentTrack?.artists
                            .map(\.name) ?? [])
                    return Dictionary(uniqueKeysWithValues:
                        timeline.enumerated().compactMap {
                            index, line in
                            byID[line.id].map { (index, $0) }
                        })
                }() : [:]
            GeometryReader { geometry in
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 24) {
                            // Fixed headroom (see lyricTopHeadroom): the first
                            // line already sits on the reading target, so the
                            // opening lines no longer leave half the screen blank.
                            Color.clear.frame(height: lyricTopHeadroom)
                            ForEach(Array(lyrics.lines.enumerated()),
                                    id: \.element.id) { index, line in
                                bigLyricLine(
                                    line,
                                    isActive: line.id == activeIndex,
                                    duetSide: duetSides.isEmpty ? .left
                                        : duetSides[index] ?? .center)
                                    .id(line.id)
                            }
                            Color.clear.frame(height: geometry.size.height * 0.78)
                        }
                        .padding(.leading, 6) // 首字墨迹不贴边
                        .padding(.trailing, 24)
                    }
                    .coordinateSpace(name: "synchronizedLyrics")
                    .accessibilityIdentifier("synchronizedLyricsScrollView")
                    .onGeometryChange(for: CGRect.self) {
                        $0.frame(in: .named("lyricsPage"))
                    } action: { lyricViewportFrame = $0 }
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 0.08),
                                .init(color: .black, location: 0.86),
                                .init(color: .clear, location: 1),
                            ],
                            startPoint: .top, endPoint: .bottom
                        )
                    )
                    .onChange(of: lyricsCursor.activeIndex) { index in
                        guard index != activeIndex else { return }
                        activeIndex = index
                        guard !isUserScrolling, let index else { return }
                        scrollToLyric(index, proxy: proxy)
                    }
                    .onChange(of: lyricRecenterRevision) { _ in
                        // Settles the active line onto the current reading
                        // target after a deck hide/show (see
                        // scheduleLyricsRecenter). A no-op when the line is
                        // already on target.
                        guard !isUserScrolling, let index = lyricsCursor.activeIndex else { return }
                        activeIndex = index
                        scrollToLyric(index, proxy: proxy)
                    }
                    .onAppear {
                        adoptCursor(proxy: proxy)
                    }
                    .onChange(of: player.currentTrack?.playbackIdentityKey) { _ in
                        activeIndex = nil
                        lyricLineFrames.frames.removeAll()
                        // A new song always brings the controls back
                        // first (then the 3s auto-hide countdown
                        // restarts), so the new song's active line
                        // lands at 46% even if the controls were
                        // hidden on the old song.
                        if showLyricsOnMobile {
                            revealLyricsControls()
                        }
                    }
                    .simultaneousGesture(
                        DragGesture()
                            .onChanged { value in
                                guard abs(value.translation.height) > abs(value.translation.width),
                                      !isLyricsDragActive else { return }
                                isLyricsDragActive = true
                                lyricsControlsTask?.cancel()
                                isUserScrolling = true
                                resumeTask?.cancel()
                            }
                            .onEnded { _ in
                                guard isLyricsDragActive else { return }
                                isLyricsDragActive = false
                                resumeTask?.cancel()
                                resumeTask = Task { @MainActor in
                                    try? await Task.sleep(for: .milliseconds(2500))
                                    guard !Task.isCancelled, !isLyricsDragActive else { return }
                                    isUserScrolling = false
                                    if let index = lyricsCursor.activeIndex {
                                        activeIndex = index
                                        scrollToLyric(index, proxy: proxy)
                                    }
                                }
                                if showLyricsOnMobile, lyricsControlsVisible {
                                    scheduleLyricsControlsAutoHide()
                                }
                            }
                    )
                }
            }
        } else if player.lyrics != nil, player.lyrics?.isInstrumental != true {
            VStack(spacing: 10) {
                Image(systemName: "quote.bubble")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(.white.opacity(0.45))
                Text("暂无歌词")
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.65))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if player.lyrics?.isInstrumental == true {
            VStack(spacing: 10) {
                Image(systemName: "music.quarternote.3")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.white.opacity(0.4))
                Text("纯音乐，请欣赏")
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.6))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ProgressView()
                .controlSize(.small)
                .tint(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func lyricBlurRadius(for lineID: Int, isActive: Bool) -> CGFloat {
        guard !isActive, !isUserScrolling, !reduceMotion else { return 0 }
        guard let activeIndex else { return 0.8 }
        let distance = CGFloat(abs(lineID - activeIndex))
        return min(0.5 + (distance - 1) * 0.35, 1.3) // 重影：旧模糊太重，行间叠字残影
    }

    private func bigLyricLine(_ line: LyricLine, isActive: Bool,
                              duetSide: LyricDuetSide = .center)
        -> some View {
        let alignment: HorizontalAlignment =
            duetSide == .right ? .trailing
            : duetSide == .center ? .center : .leading
        return VStack(alignment: alignment, spacing: 6) {
            if settings.lyricsAnnotation == .romaji, let romaji = line.romaji {
                Text(romaji)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.white.opacity(isActive ? 0.9 : 0.34))
            }
            LyricMainText(
                line: line, isActive: isActive,
                size: lyricFontSize, weight: .bold,
                verbatim: settings.verbatimLyrics,
                inactiveOpacity: isUserScrolling ? 0.5 : 0.32
            )
            if settings.showLyricsTranslation, let translation = line.translation {
                Text(translation)
                    .font(.system(size: lyricFontSize * 0.62, weight: .semibold))
                    .foregroundStyle(.white.opacity(isActive ? 0.9 : 0.3))
            }
        }
        .multilineTextAlignment(
            duetSide == .right ? .trailing
            : duetSide == .center ? .center : .leading)
        .scaleEffect(isActive ? Self.activeLyricScale : 1,
                     anchor: duetSide == .right ? .trailing
                     : duetSide == .center ? .center : .leading)
        .frame(maxWidth: .infinity,
               alignment: duetSide == .right ? .trailing
               : duetSide == .center ? .center : .leading)
        .contentShape(Rectangle())
        .onGeometryChange(for: CGRect.self) {
            $0.frame(in: .named("lyricsPage"))
        } action: { frame in
            lyricLineFrames.frames[line.id] = frame
        }
        .onDisappear { lyricLineFrames.frames[line.id] = nil }
        .blur(radius: lyricBlurRadius(for: line.id, isActive: isActive))
        .animation(reduceMotion ? .easeOut(duration: 0.2) : IMusicMotion.lyricEmphasis, value: isActive)
        .animation(.easeOut(duration: 0.25), value: isUserScrolling)
    }

    // The reading target follows the deck: 46% of the deck-visible height
    // (full height minus the deck) while the controls are showing, 50% of
    // the full height once they hide, so the active line glides to the
    // middle of the screen. The target is a pure function of
    // lyricsControlsVisible, which flips inside the same
    // withAnimation(pageAnimation) transaction as the deck fade and the
    // spacer shrink — so the headroom derived from it animates with the
    // same 0.48s spring and the line glides in sync with the fading
    // controls instead of jumping. (The old 6a58619 approach pinned the
    // target to the deck-visible geometry so the lyrics never moved; the
    // user has since asked for the glide to center instead.) Deriving the
    // target from the live page height would still be wrong: geometry
    // callbacks land outside the deck's animation transaction, so the
    // headroom would snap while the deck was still fading and the lyrics
    // would ghost over the half-faded controls.
    private var lyricTargetY: CGFloat {
        if lyricsTargetBaseHeight > 0 {
            if lyricsControlsVisible {
                return lyricsTargetBaseHeight * 0.46
            }
            return (lyricsTargetBaseHeight + lyricsDeckHeight) * 0.5
        }
        return lyricsPageHeight > 0 ? lyricsPageHeight * 0.46 : 0
    }

    private var lyricReadingAnchor: UnitPoint {
        let height = lyricViewportFrame.height
        guard height > 0, lyricTargetY > 0 else { return UnitPoint(x: 0.5, y: 0.4) }
        let y = (lyricTargetY - lyricViewportFrame.minY) / height
        return UnitPoint(x: 0.5, y: min(max(y, 0.05), 0.95))
    }

    // Fixed headroom, NOT a fraction of the viewport height: a
    // viewport-relative spacer grows when the deck hides and shoves every
    // line down. Sized so the first line already sits on the reading
    // target with offset 0 — no blank half-screen above the opening lines.
    private var lyricTopHeadroom: CGFloat {
        guard lyricTargetY > 0 else { return 280 }
        let top = lyricViewportFrame.minY > 0 ? lyricViewportFrame.minY : 92
        return max(24, lyricTargetY - top - 20)
    }

    private static let activeLyricScale: CGFloat = 1.06

    private func adoptCursor(proxy: ScrollViewProxy) {
        let index = lyricsCursor.activeIndex
        activeIndex = index
        guard let index else { return }
        DispatchQueue.main.async {
            // Glide in with the same spring as a lyric advance instead of
            // snapping the list to the active line on appear.
            scrollToLyric(index, proxy: proxy)
        }
    }

    private func scrollToLyric(_ index: Int, proxy: ScrollViewProxy) {
        if reduceMotion {
            proxy.scrollTo(index, anchor: lyricReadingAnchor)
        } else {
            withAnimation(IMusicMotion.lyricScroll) {
                proxy.scrollTo(index, anchor: lyricReadingAnchor)
            }
        }
    }
}

// MARK: - Dancing waveform bars

/// Dancing waveform progress bars, shared by both player-page
/// scrubbers. Always a waveform from the first frame: measured
/// peaks when the cached file has been profiled, seeded
/// placeholder bars until then (morphing over when they land),
/// heights bouncing with the live spectrum while playing. No
/// plain-bar phase. Seek gestures stay with the owning scrubber;
/// this view only draws.
struct DancingWaveformBars: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var settings = SettingsManager.shared
    let width: CGFloat
    let progress: Double
    let position: TimeInterval
    var isDragging = false
    var tint: Color = .white
    /// Chorus position as a 0...1 fraction, drawn inside the
    /// chosen style in its own material (see `chorusMarker`).
    /// The owning scrubber keeps the tap target.
    var chorusFraction: Double? = nil
    /// Canvas bleed around the shared 24pt track. Every style
    /// canvas is this much larger than the track and translated
    /// back by the same amount, so glows and bar
    /// tips spill past the track bounds and fade out in the
    /// page background instead of being sliced by the canvas
    /// edge — that slice (plus the old feather mask, which
    /// only faded the last 1.44pt) is what framed the bar in
    /// a hard-edged horizontal band. Layout is untouched: the
    /// waveform still occupies exactly width x 24, the bleed
    /// is draw-only overflow, and hit testing is off (the
    /// owning scrubber keeps every gesture).
    private var canvasBleedX: CGFloat { 16 }
    private var canvasBleedY: CGFloat { 18 }
    /// Placeholder→measured morph. `nil` until measured peaks
    /// arrive after the placeholder was already on screen; see
    /// `waveformBlend`.
    @State private var morphBlend: Double?
    /// True when this appearance/track started without measured
    /// peaks, so their later arrival morphs in instead of snapping.
    @State private var startedWithoutPeaks = false
    /// Previous progress sample, used only to detect the moment
    /// natural playback crosses the chorus point.
    @State private var previousProgress: Double?
    /// Start of the one-shot chorus-arrival burst. Set only on a
    /// small forward crossing while playing — never on a drag,
    /// a seek, or the tap-to-chorus jump landing on the marker.
    @State private var chorusBurstStart: Date?
    /// Motion phase for every style's time-based effects (sweeps,
    /// drifting particles, lyric scroll, head hops). It only
    /// advances while real audio levels are arriving — see
    /// `advanceMotion(to:)` — so buffering, a silent intro, an
    /// untappable source and pause all hold the bar still instead
    /// of dancing to a clock with no sound behind it.
    @State private var motionPhase: Double = 0
    /// Capsule spectrum spring state （借鉴 apple-like-waves 的阻尼弹簧胶囊；本地实现）。
    @State private var capsuleHeights: [Double] = Array(repeating: 0, count: AudioSpectrum.capsuleBandCount)
    @State private var capsuleVelocities: [Double] = Array(repeating: 0, count: AudioSpectrum.capsuleBandCount)
    @State private var lastCapsulePosition: TimeInterval?
    @State private var lastMotionPosition: TimeInterval?

    /// Whether measured peaks for the current track are in hand.
    private var hasMeasuredPeaks: Bool {
        !(player.audioProfile?.peaks.isEmpty ?? true)
    }

    /// 0 = placeholder bars, 1 = measured peaks. Entering the page
    /// with peaks already loaded shows them on the first frame;
    /// peaks arriving later morph over from the placeholder so the
    /// scrubber is a dancing waveform from the first frame either
    /// way — never a plain bar that later turns into a waveform.
    private var waveformBlend: Double {
        if let morphBlend { return morphBlend }
        return startedWithoutPeaks ? 0 : (hasMeasuredPeaks ? 1 : 0)
    }

    /// Deterministic placeholder envelope for one track, used only
    /// until measured peaks land (or when no cached file ever
    /// yields them): seeded by track id so it is stable across
    /// re-renders and page entries, shaped like a song — quieter
    /// ends, louder middle — purely as a dancing stand-in, never
    /// presented as measured data.
    private func placeholderPeak(trackID: Int, index: Int,
                                 count: Int) -> Double {
        let seed = Double(abs(trackID % 997)) * 0.618_034
        let x = count > 1 ? Double(index) / Double(count - 1) : 0
        let wave = 0.52
            + 0.26 * sin(x * 21 + seed * 7)
            + 0.18 * sin(x * 47 + seed * 13)
            + 0.12 * sin(x * 89 + seed * 29)
        let envelope = 0.45 + 0.55 * sin(.pi * min(max(x, 0), 1))
        return min(max(wave * envelope + 0.18, 0.16), 1)
    }

    /// How hard the bars dance right now, 0...1 — real band
    /// levels from `AudioSpectrum` only (bass bands weigh most,
    /// that is where the beat reads). No pseudo-beat fallback:
    /// before the tap delivers samples, on an untappable source,
    /// during a silent passage, paused or Reduce Motion, this is
    /// exactly 0 and the bar holds still. A small deadband keeps
    /// near-silence from trembling.
    private func bounceEnergy(position: TimeInterval) -> Double {
        guard player.isPlaying, !reduceMotion else { return 0 }
        let spectrum = AudioSpectrum.shared
        guard spectrum.tapState == .tapped, spectrum.isLive else {
            return 0
        }
        let bass = max(Double(spectrum.backgroundLevel(at: 0)),
                       Double(spectrum.backgroundLevel(at: 1)))
        let rest = (2..<AudioSpectrum.backgroundBandCount)
            .map { Double(spectrum.backgroundLevel(at: $0)) }
            .max() ?? 0
        let raw = min(max(bass * 0.75 + rest * 0.45, 0), 1)
        // The spectrum windows track each band's own extremes, so
        // the published levels hover mid-scale and barely move —
        // fed straight into the styles, the rhythm was a couple
        // of points in a 24pt track and read as no motion at all
        // on device. Expand the contrast around that mid-scale
        // hover so quiet passages sit near 0 and loud beats reach
        // near 1, still purely from the real level: silence
        // decays to 0 and stays exactly 0.
        let shaped = min(max((raw - 0.30) / 0.55, 0), 1)
        let energy = pow(shaped, 1.25)
        return energy < 0.02 ? 0 : energy
    }

    /// Advance the shared motion phase by the playback time that
    /// actually elapsed, scaled by the real audio level: loud
    /// passages move at full speed, quiet ones crawl, silence
    /// and pause freeze every style's sweeps, particles, lyric
    /// scroll and hops in place. Seeks and track changes (large
    /// or backwards jumps) never advance it.
    private func advanceMotion(to newPosition: TimeInterval) {
        defer { lastMotionPosition = newPosition }
        guard let last = lastMotionPosition else { return }
        let delta = newPosition - last
        guard delta > 0, delta < 0.25 else { return }
        let energy = bounceEnergy(position: newPosition)
        guard energy > 0 else { return }
        motionPhase += delta * (0.15 + 1.35 * energy)
    }

    // MARK: - Progress styles （十一版可切换，设置 › 外观、歌词与交互）

    /// Gradient colour at fraction `t` through `stops` (RGB triples).
    private func gradientColor(_ stops: [(Double, Double, Double)],
                               _ t: Double) -> Color {
        guard stops.count > 1 else {
            let c = stops.first ?? (1, 1, 1)
            return Color(red: c.0, green: c.1, blue: c.2)
        }
        let scaled = min(max(t, 0), 1) * Double(stops.count - 1)
        let i = min(Int(scaled), stops.count - 2)
        let f = scaled - Double(i)
        let a = stops[i], b = stops[i + 1]
        return Color(red: a.0 + (b.0 - a.0) * f,
                     green: a.1 + (b.1 - a.1) * f,
                     blue: a.2 + (b.2 - a.2) * f)
    }

    private static let blueCyan: [(Double, Double, Double)] =
        [(0.10, 0.43, 0.88), (0.25, 0.78, 1.0)]
    private static let bluePurplePink: [(Double, Double, Double)] =
        [(0.10, 0.43, 0.88), (0.59, 0.35, 1.0), (1.0, 0.35, 0.63)]
    private static let cyanPurple: [(Double, Double, Double)] =
        [(0.25, 0.85, 0.95), (0.59, 0.35, 1.0)]
    private static let aurora: [(Double, Double, Double)] =
        [(0.20, 0.95, 0.75), (0.25, 0.70, 1.0), (0.65, 0.45, 1.0)]
    private static let champagne: [(Double, Double, Double)] =
        [(0.85, 0.65, 0.35), (1.0, 0.85, 0.55), (0.90, 0.70, 0.40)]
    private static let neon: [(Double, Double, Double)] =
        [(1.0, 0.30, 0.65), (0.65, 0.35, 1.0), (0.25, 0.80, 1.0)]
    private static let prism: [(Double, Double, Double)] =
        [(0.55, 0.90, 1.0), (0.67, 0.75, 1.0), (0.90, 0.71, 1.0)]

    /// Bar values 0...~1.4 (base peak × live bounce) for `count`
    /// bars: measured peaks when profiled, seeded placeholder
    /// until then, morphed between the two. Shared by every style
    /// so switching style never changes the rhythm or the data.
    private func barValues(count: Int) -> [Double] {
        let peaks = player.audioProfile?.peaks
        let blend = waveformBlend
        let energy = bounceEnergy(position: position)
        let trackID = player.currentTrack?.id ?? 0
        return (0..<count).map { index in
            let measured: Double = {
                guard let peaks, !peaks.isEmpty else { return 0 }
                let start = index * peaks.count / count
                let end = max(start + 1, (index + 1) * peaks.count / count)
                return Double(peaks[start..<min(end, peaks.count)].max() ?? 0)
            }()
            let placeholder = placeholderPeak(
                trackID: trackID, index: index, count: count)
            let base = placeholder + (measured - placeholder) * blend
            let ripple = 0.5 + 0.5 * sin(
                motionPhase * 2 * .pi * 2.1 - Double(index) * 0.55)
            return base * (1 + energy * 0.85 * ripple)
        }
    }

    /// One shared track geometry for every style: the track always
    /// spans x = 0...width at height 24, and every style's visual
    /// envelope fills that same 24pt height (dot rows sum to 24,
    /// the rainbow tube is 20pt tall centred in the track, curve
    /// amplitudes reach the same top/bottom bounds) so switching
    /// style never changes the bar's length, height or position.
    /// Slot centres are spread
    /// evenly across that full width, and the head centre is always
    /// `width * progress`. No style may size itself from its own
    /// element count (the old dot/gilded rows were only ~60-75% of
    /// the width and then got centred by the outer frame, so their
    /// length and head position drifted against every other style).
    private var headX: CGFloat { width * min(max(progress, 0), 1) }

    private func slotCenter(_ index: Int, _ count: Int) -> CGFloat {
        width * (CGFloat(index) + 0.5) / CGFloat(max(count, 1))
    }

    private func slotFraction(_ index: Int, _ count: Int) -> Double {
        (Double(index) + 0.5) / Double(max(count, 1))
    }

    private func played(_ index: Int, _ count: Int) -> Bool {
        slotFraction(index, count) <= progress
    }

    /// Chorus （高潮点） marker, drawn inside each style in that
    /// style's own material instead of one generic blue bar laid
    /// over all styles: same x (`width * chorusFraction`) and same
    /// 24pt track height everywhere, only the glyph changes. The
    /// owning scrubber keeps the invisible 28pt tap target.
    @ViewBuilder
    private func chorusMarker(values: [Double]) -> some View {
        if let chorusFraction {
            let x = width * min(max(chorusFraction, 0), 1)
            let style = settings.progressBarStyle
            Group {
                switch style {
                case .gildedLine:
                    // Gold bead threaded on the gold line.
                    ZStack {
                        Circle()
                            .fill(LinearGradient(
                                colors: [.white,
                                         gradientColor(Self.champagne, 0.5),
                                         gradientColor(Self.champagne, 0)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing))
                            .frame(width: 14.0, height: 14.0)
                        Circle().stroke(.white.opacity(0.32),
                                        lineWidth: 0.8)
                            .frame(width: 14.0, height: 14.0)
                    }
                    .shadow(color: gradientColor(Self.champagne, 0.5)
                        .opacity(0.42), radius: 9)
                    .scaleEffect(0.82)
                    .offset(x: x - 7.0, y: 5.0)
                case .fluidCapsule:
                    // 液滴融进胶囊：同色渐变圆泡+高光，不再竖线。
                    Circle().fill(LinearGradient(colors:[Color(red:1,green:0.72,blue:0.51),Color(red:1,green:0.37,blue:0.61)],startPoint:.topLeading,endPoint:.bottomTrailing))
                        .overlay(Circle().fill(.white.opacity(0.55)).frame(width:4,height:4).offset(x:-2,y:-2))
                        .frame(width:13,height:13).shadow(color:Color(red:1,green:0.45,blue:0.63).opacity(0.55),radius:5).offset(x:x-6.5,y:5.5)
                case .acousticWaveform:
                    // 声波里一根更亮的圆头峰柱，和其他柱同形。
                    Capsule().fill(LinearGradient(colors:[.white,Color(red:0.29,green:0.92,blue:1)],startPoint:.top,endPoint:.bottom))
                        .frame(width:5,height:20).shadow(color:.cyan.opacity(0.65),radius:4).offset(x:x-2.5,y:2)
                case .harmonicWave:
                    // 波浪上的紫色水珠，坐在波形里。
                    Circle().fill(LinearGradient(colors:[.white,Color(red:0.78,green:0.67,blue:1)],startPoint:.topLeading,endPoint:.bottomTrailing))
                        .frame(width:11,height:11).shadow(color:Color(red:0.68,green:0.52,blue:1).opacity(0.7),radius:5).offset(x:x-5.5,y:6.5)
                case .chorusSegments:
                    // 分段交界的金色星点，和副歌标签同色。
                    Image(systemName:"star.fill").font(.system(size:11,weight:.bold)).foregroundStyle(Color(red:1,green:0.78,blue:0.37))
                        .frame(width:12,height:12)
                        .shadow(color:Color(red:1,green:0.70,blue:0.28).opacity(0.6),radius:4).offset(x:x-6,y:6)
                case .auroraGlow:
                    // 极光条里的青绿光晕珠，融进光带。
                    Circle().fill(LinearGradient(colors:[.white,Color(red:0.40,green:0.97,blue:0.75)],startPoint:.topLeading,endPoint:.bottomTrailing))
                        .frame(width:12,height:12).shadow(color:Color(red:0.35,green:0.95,blue:0.78).opacity(0.85),radius:6).offset(x:x-6,y:6)
                case .aweCapsule:
                    // 胶囊唱片：白色小圆点融进填充。
                    Circle().fill(.white.opacity(0.9)).frame(width:8,height:8).offset(x:x-4,y:8)
                case .sunMoonStars:
                    // 日月同辉：金环与银月相叠，小而克制。
                    ZStack {
                        Circle()
                            .stroke(LinearGradient(
                                colors: [.white,
                                         Color(red: 1.0, green: 0.72,
                                               blue: 0.28)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing),
                                    lineWidth: 1.2)
                            .frame(width: 13, height: 13)
                        Circle()
                            .fill(LinearGradient(
                                colors: [.white,
                                         Color(red: 0.78, green: 0.84,
                                               blue: 0.95)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing))
                            .frame(width: 8, height: 8)
                            .offset(x: 2.2, y: -1)
                            .mask {
                                Circle().frame(width: 9, height: 9)
                                    .offset(x: 2.4, y: -1.1)
                                    .overlay {
                                        Circle()
                                            .frame(width: 5.6,
                                                   height: 5.6)
                                            .offset(x: 4.8, y: -2.2)
                                            .blendMode(.destinationOut)
                                    }
                            }
                    }
                    .frame(width: 16, height: 16)
                    .shadow(color: Color(red: 1.0, green: 0.72,
                                         blue: 0.28).opacity(0.45),
                            radius: 3.5)
                    .offset(x: x - 8, y: 4)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    // MARK: - Chorus-arrival burst （到达高潮点特效）

    /// Detect natural playback crossing the chorus point. The
    /// step must be small (one 30 Hz tick is well under 1% of a
    /// song), so seeks and the tap-to-chorus jump — which land
    /// on or past the marker in one large step — never fire it.
    /// Dragging across the marker does not fire it either; the
    /// sample still updates, so releasing past the marker stays
    /// quiet, while scrubbing back before it re-arms naturally.
    private func noteProgress(_ newProgress: Double) {
        defer { previousProgress = newProgress }
        guard let chorusFraction, let previousProgress,
              !reduceMotion, !isDragging, player.isPlaying
        else { return }
        if previousProgress < chorusFraction,
           newProgress >= chorusFraction,
           newProgress - previousProgress < 0.02 {
            chorusBurstStart = Date()
        }
    }

    /// Expanding ring centred on the chorus point.
    private func burstRing(x: CGFloat, y: CGFloat, phase: Double,
                           color: Color, maxDiameter: CGFloat = 62,
                           lineWidth: CGFloat = 2,
                           delay: Double = 0) -> some View {
        let local = min(max((phase - delay) / max(1 - delay, 0.01), 0), 1)
        let ease = 1 - pow(1 - local, 3)
        let diameter = 8 + (maxDiameter - 8) * CGFloat(ease)
        return Circle()
            .stroke(color.opacity(local <= 0 ? 0 : 0.85 * (1 - local)),
                    lineWidth: lineWidth)
            .frame(width: diameter, height: diameter)
            .offset(x: x - diameter / 2, y: y - diameter / 2)
    }

    /// Particles flying out from the chorus point: capsules,
    /// dots, diamonds or bubbles depending on the style's own
    /// material. Deterministic angles, no randomness per frame.
    @ViewBuilder
    private func burstParticles(x: CGFloat, y: CGFloat, phase: Double,
                                count: Int, color: Color,
                                kind: Int, rise: CGFloat = 0)
        -> some View {
        let ease = 1 - pow(1 - phase, 2)
        ForEach(0..<count, id: \.self) { index in
            let angle = Double(index) / Double(count) * 2 * .pi
                + Double(index % 3) * 0.17
            let distance = (7 + 30 * ease)
                * (0.72 + 0.28 * Double((index * 37) % 5) / 4)
            let px = x + CGFloat(cos(angle) * distance)
            let py = y + CGFloat(sin(angle) * distance * 0.62)
                - rise * CGFloat(ease)
            let alpha = 0.95 * (1 - phase)
            Group {
                switch kind {
                case 1: // dot
                    Circle().fill(color.opacity(alpha))
                        .frame(width: 4.4, height: 4.4)
                case 2: // diamond shard
                    Path { path in
                        path.move(to: CGPoint(x: 3, y: 0))
                        path.addLine(to: CGPoint(x: 6, y: 5))
                        path.addLine(to: CGPoint(x: 3, y: 10))
                        path.addLine(to: CGPoint(x: 0, y: 5))
                        path.closeSubpath()
                    }
                    .fill(color.opacity(alpha))
                    .frame(width: 6, height: 10)
                    .rotationEffect(.radians(angle + phase * 2.4))
                case 3: // bubble
                    Circle()
                        .stroke(color.opacity(alpha), lineWidth: 1.4)
                        .frame(width: 7, height: 7)
                default: // spark capsule
                    Capsule().fill(color.opacity(alpha))
                        .frame(width: 9, height: 2.2)
                        .rotationEffect(.radians(angle))
                }
            }
            .offset(x: px - 4, y: py - 4)
        }
    }

    /// One-shot burst when playback reaches the chorus point,
    /// drawn in each style's own material, ~1.15 s, overflowing
    /// the 24pt track vertically (no clipping) so it reads as an
    /// arrival moment rather than another marker. Reduce Motion
    /// never starts it; pausing hides it — pause means still.
    @ViewBuilder
    private func chorusBurst(values: [Double]) -> some View {
        if let chorusBurstStart, let chorusFraction, !reduceMotion, player.isPlaying {
            let x = width * min(max(chorusFraction, 0), 1)
            TimelineView(.animation(minimumInterval: 1.0 / 60)) { context in
                let elapsed = context.date
                    .timeIntervalSince(chorusBurstStart)
                let phase = min(max(elapsed / 1.15, 0), 1)
                if phase < 1 {
                    ZStack(alignment: .topLeading) {
                        switch settings.progressBarStyle {
                        case .gildedLine:
                            // Gold bead flashes, sparks along the line.
                            burstRing(x: x, y: 12, phase: phase,
                                      color: gradientColor(
                                        Self.champagne, 0.5))
                            burstParticles(
                                x: x, y: 12, phase: phase, count: 12,
                                color: gradientColor(
                                    Self.champagne, 0.5), kind: 0)
                        case .fluidCapsule, .acousticWaveform, .harmonicWave, .chorusSegments, .auroraGlow, .aweCapsule:
                            burstRing(x: x, y: 12, phase: phase, color: .white, maxDiameter: 42, lineWidth: 1.5)
                            burstParticles(x: x, y: 12, phase: phase, count: 9, color: .white, kind: 0)
                        case .sunMoonStars:
                            burstRing(
                                x: x, y: 12, phase: phase,
                                color: Color(red: 1.0, green: 0.72,
                                             blue: 0.28),
                                maxDiameter: 46, lineWidth: 1.9)
                            burstRing(
                                x: x, y: 12, phase: phase,
                                color: Color(red: 0.82, green: 0.88,
                                             blue: 1.0),
                                maxDiameter: 34, lineWidth: 1.4,
                                delay: 0.16)
                            burstParticles(
                                x: x, y: 12, phase: phase, count: 9,
                                color: Color(red: 1.0, green: 0.78,
                                             blue: 0.36), kind: 0)
                            burstParticles(
                                x: x, y: 12,
                                phase: max(phase - 0.2, 0), count: 7,
                                color: .white, kind: 1)
                        }
                        // Shared white flash core at the marker.
                        Circle()
                            .fill(.white.opacity(0.85 * (1 - phase)))
                            .frame(width: 6 + 16 * phase,
                                   height: 6 + 16 * phase)
                            .blur(radius: 3)
                            .offset(x: x - (6 + 16 * phase) / 2,
                                    y: 12 - (6 + 16 * phase) / 2)
                    }
                    .frame(width: width, height: 24,
                           alignment: .topLeading)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    // MARK: - 七版定版（高级感 + 特效拉满）

    /// Deterministic 0...1 hash for particles/stars: stable
    /// across frames, no per-frame randomness.
    private func hash01(_ seed: Int) -> Double {
        let v = sin(Double(seed) * 127.1 + 311.7) * 43758.5453
        return v - v.rounded(.down)
    }

    /// Smoothed song level at fraction `u` through `values`.
    private func levelAt(_ values: [Double], _ u: Double) -> Double {
        guard values.count > 1 else { return 0.5 }
        let x = min(max(u, 0), 1) * Double(values.count - 1)
        let i = min(Int(x), values.count - 2)
        let f = x - Double(i)
        func tap(_ j: Int) -> Double {
            values[min(max(j, 0), values.count - 1)]
        }
        let smooth = (tap(i - 1) + tap(i) * 2 + tap(i + 1)) / 4
        let next = (tap(i) + tap(i + 1) * 2 + tap(i + 2)) / 4
        return min(smooth + (next - smooth) * f, 1.4)
    }

    /// No backdrop stage, no dark band, no capsule outline,
    /// no ground light pool: the styles draw directly on the
    /// page background and only their own material light
    /// spills into the canvas bleed. (`top`/`bottom`/`glow`/
    /// `tube` are retained only so the call sites keep naming
    /// their old stage colours; nothing is drawn here.)
    private func drawBackdrop(_ context: GraphicsContext,
                              top: Color, bottom: Color,
                              glow: Color, energy: Double,
                              tube: Bool = false)
        -> GraphicsContext {
        _ = (top, bottom, tube, glow, energy)
        // 融入背景：不画光带/地面光池，线条直接浮在页面背景上。
        return context
    }

    /// Hairline capsule rim (虹彩琉璃 tube only).
    private func drawRim(_ context: GraphicsContext,
                         color: Color, energy: Double) {
        context.stroke(
            Path(roundedRect: CGRect(x: 0.5, y: 0.5,
                                     width: width - 1,
                                     height: 23),
                 cornerRadius: 11.5),
            with: .color(color.opacity(0.16 + energy * 0.12)),
            style: StrokeStyle(lineWidth: 0.7))
    }

    /// Soft radial glow blob: alpha reaches zero exactly at
    /// the rim, and the radius is capped at 15 so that rim
    /// always lands inside the canvas bleed even when the
    /// head sits on the track's first or last point. The old
    /// solid disc + blur still carried visible alpha where
    /// the 24pt canvas sliced it, drawing a straight cut
    /// through every head halo.
    private func glowBlob(_ ctx: GraphicsContext,
                          center: CGPoint, radius: CGFloat,
                          color: Color, alpha: Double) {
        let r = min(radius, 15)
        ctx.fill(Path(ellipseIn: CGRect(
                     x: center.x - r, y: center.y - r,
                     width: r * 2, height: r * 2)),
                 with: .radialGradient(
                    Gradient(stops: [
                        .init(color: color.opacity(
                                min(alpha * 1.15, 0.85)),
                              location: 0),
                        .init(color: color.opacity(alpha * 0.42),
                              location: 0.55),
                        .init(color: color.opacity(0),
                              location: 1)]),
                    center: center,
                    startRadius: 0, endRadius: r))
    }

    /// Feather a bottom-filled style （流光织锦 silk, 墨金千山
    /// ranges, 日月星辰 mountains) into the page: those fills
    /// close along the track's bottom edge and start/end
    /// with vertical cuts at x = 0 / width, which read as a
    /// framed band once the canvas no longer clips them.
    /// Erase progressively toward the bottom and both ends
    /// (destination-out gradient) right after drawing the
    /// fills, before ridge lines, particles and the head, so
    /// only the fill body dissolves — its lit edge and head
    /// stay crisp.
    private func featherFillEdges(_ ctx: GraphicsContext,
                                  bottomFrom: CGFloat) {
        var bottom = ctx
        bottom.blendMode = .destinationOut
        bottom.fill(Path(CGRect(
                        x: -canvasBleedX, y: bottomFrom,
                        width: width + canvasBleedX * 2,
                        height: 25 - bottomFrom)),
                    with: .linearGradient(
                        Gradient(colors: [.clear, .black]),
                        startPoint: CGPoint(x: 0, y: bottomFrom),
                        endPoint: CGPoint(x: 0, y: 25)))
        var left = ctx
        left.blendMode = .destinationOut
        left.fill(Path(CGRect(
                        x: -canvasBleedX, y: -canvasBleedY,
                        width: canvasBleedX + 14,
                        height: 24 + canvasBleedY * 2)),
                  with: .linearGradient(
                        Gradient(colors: [.black, .clear]),
                        startPoint: CGPoint(x: -canvasBleedX, y: 0),
                        endPoint: CGPoint(x: 14, y: 0)))
        var right = ctx
        right.blendMode = .destinationOut
        right.fill(Path(CGRect(
                        x: width - 14, y: -canvasBleedY,
                        width: canvasBleedX + 14,
                        height: 24 + canvasBleedY * 2)),
                   with: .linearGradient(
                        Gradient(colors: [.clear, .black]),
                        startPoint: CGPoint(x: width - 14, y: 0),
                        endPoint: CGPoint(
                            x: width + canvasBleedX, y: 0)))
    }

    /// Four-point star sparkle with a bright core.
    private func sparkle(_ ctx: GraphicsContext,
                         center: CGPoint, arm: CGFloat,
                         color: Color, alpha: Double) {
        var path = Path()
        path.move(to: CGPoint(x: center.x - arm, y: center.y))
        path.addLine(to: CGPoint(x: center.x + arm, y: center.y))
        path.move(to: CGPoint(x: center.x, y: center.y - arm))
        path.addLine(to: CGPoint(x: center.x, y: center.y + arm))
        var halo = ctx
        halo.addFilter(.blur(radius: 2.2))
        halo.stroke(path, with: .color(color.opacity(alpha * 0.55)),
                    style: StrokeStyle(lineWidth: 1.6,
                                       lineCap: .round))
        ctx.stroke(path, with: .color(color.opacity(alpha * 0.85)),
                   style: StrokeStyle(lineWidth: 0.7,
                                      lineCap: .round))
        ctx.fill(Path(ellipseIn: CGRect(
                    x: center.x - 0.8, y: center.y - 0.8,
                    width: 1.6, height: 1.6)),
                 with: .color(.white.opacity(min(alpha + 0.25, 1))))
    }

    /// Diagonal sheen sweeping over the glass tube
    /// (虹彩琉璃 only). Static under Reduce Motion.
    private func sheenSweep(_ ctx: GraphicsContext,
                            clock: Double, alpha: Double) {
        guard !reduceMotion else { return }
        let cycle = (clock * 0.055).truncatingRemainder(
            dividingBy: 1.5)
        let cx = (cycle - 0.25) * Double(width)
        var band = Path()
        band.move(to: CGPoint(x: cx - 26, y: 24))
        band.addLine(to: CGPoint(x: cx + 6, y: 0))
        band.addLine(to: CGPoint(x: cx + 30, y: 0))
        band.addLine(to: CGPoint(x: cx - 2, y: 24))
        band.closeSubpath()
        var soft = ctx
        soft.addFilter(.blur(radius: 6))
        soft.fill(band, with: .color(.white.opacity(alpha)))
    }

    /// Drifting ambient particles (dust / embers / snow),
    /// brighter over the played length.
    private func ambientParticles(_ ctx: GraphicsContext,
                                  count: Int, clock: Double,
                                  color: Color, alpha: Double,
                                  rise: Double = 0) {
        for i in 0..<count {
            let speed = 0.008 + hash01(i * 31) * 0.02
            var u = hash01(i * 17 + 3)
                + (reduceMotion ? 0 : clock * speed)
            u -= u.rounded(.down)
            let driftY = rise == 0 ? 0
                : sin(clock * 0.9 + hash01(i * 7) * 6.28) * rise
            let x = u * Double(width)
            let y = 3 + hash01(i * 23 + 5) * 18 + driftY
            let playedHere = u <= progress
            let twinkle = reduceMotion ? 0.85
                : 0.6 + 0.4 * sin(clock * (1.6 + hash01(i) * 2.4)
                                  + hash01(i * 13) * 6.28)
            let r = 0.45 + hash01(i * 41) * 0.85
            ctx.fill(Path(ellipseIn: CGRect(
                        x: x - r, y: y - r,
                        width: r * 2, height: r * 2)),
                     with: .color(color.opacity(
                        alpha * twinkle
                            * (playedHere ? 1 : 0.35))))
        }
    }

    /// Smooth curve points through the song level, shared by
    /// the ribbon/aurora/neon/ink styles. `lift` raises the
    /// whole curve; amplitude scales with the beat.
    private func levelCurve(_ values: [Double],
                            amplitude: Double, lift: Double,
                            energy: Double) -> Path {
        var path = Path()
        let samples = 72
        for i in 0...samples {
            let u = Double(i) / Double(samples)
            let y = 12 + lift
                - (levelAt(values, u) - 0.42) * amplitude
                    * (0.75 + energy * 0.45)
            let point = CGPoint(x: width * u,
                                y: min(max(y, 1.5), 22.5))
            if i == 0 { path.move(to: point) }
            else { path.addLine(to: point) }
        }
        return path
    }

    // MARK: - 融入背景的细线工具（定版重做，鎏金一线不使用）

    /// 两端羽化：线条在轨道两头散开进背景，不留硬切口。
    private func endFade(_ u: Double) -> Double {
        let edge = 0.05
        let t = min(min(max(u / edge, 0), 1),
                    min(max((1 - u) / edge, 0), 1))
        return 0.10 + 0.90 * t * t * (3 - 2 * t)
    }

    /// 已播/未播之间 1.8% 宽的柔和过渡，不用矩形硬裁切。
    private func playedFade(_ u: Double) -> Double {
        let t = min(max((progress - u) / 0.018 + 0.5, 0), 1)
        return 0.28 + 0.72 * t
    }

    /// 羽化光点：径向渐变到全透明，没有实心圆盘的硬边。
    private func softDot(_ ctx: GraphicsContext, center: CGPoint,
                         radius: CGFloat, color: Color,
                         alpha: Double) {
        let r = min(radius, 14)
        ctx.fill(Path(ellipseIn: CGRect(
                    x: center.x - r, y: center.y - r,
                    width: r * 2, height: r * 2)),
                 with: .radialGradient(
                    Gradient(stops: [
                        .init(color: color.opacity(
                                min(alpha, 0.9)), location: 0),
                        .init(color: color.opacity(alpha * 0.35),
                              location: 0.5),
                        .init(color: color.opacity(0), location: 1)]),
                    center: center, startRadius: 0, endRadius: r))
    }

    /// 细线：横向渐变、两端透明散开，可选轻微模糊晕开。
    private func hairline(_ ctx: GraphicsContext, _ path: Path,
                          colors: [Color], lineWidth: CGFloat,
                          alpha: Double, blur: CGFloat = 0) {
        guard colors.count > 1 else { return }
        var stops: [Gradient.Stop] = [
            .init(color: colors[0].opacity(0), location: 0)]
        for (i, color) in colors.enumerated() {
            let loc = 0.05 + 0.90 * Double(i)
                / Double(colors.count - 1)
            stops.append(.init(color: color.opacity(alpha),
                               location: loc))
        }
        stops.append(.init(
            color: colors[colors.count - 1].opacity(0),
            location: 1))
        var line = ctx
        if blur > 0 { line.addFilter(.blur(radius: blur)) }
        line.stroke(path, with: .linearGradient(
                        Gradient(stops: stops), startPoint: .zero,
                        endPoint: CGPoint(x: width, y: 0)),
                    style: StrokeStyle(lineWidth: lineWidth,
                                       lineCap: .round,
                                       lineJoin: .round))
    }

    /// 曲线采样点：高度只认歌曲电平与真实律动能量。
    private func curvePoints(_ values: [Double], amplitude: Double,
                             lift: Double, energy: Double,
                             weave: Double = 0,
                             weavePhase: Double = 0) -> [CGPoint] {
        let samples = 72
        return (0...samples).map { i in
            let u = Double(i) / Double(samples)
            var y = 12 + lift
                - (levelAt(values, u) - 0.42) * amplitude
                    * (0.72 + energy * 0.55)
            if weave != 0 {
                y += sin(u * .pi * 4 + weavePhase) * weave
                    * (0.4 + energy * 0.6)
            }
            return CGPoint(x: width * u,
                           y: min(max(y, 1.8), 22.2))
        }
    }

    private func pathThrough(_ points: [CGPoint]) -> Path {
        var path = Path()
        for (i, point) in points.enumerated() {
            if i == 0 { path.move(to: point) }
            else { path.addLine(to: point) }
        }
        return path
    }

    /// 分段描曲线：每段按位置算羽化与已播亮度，过渡柔和。
    private func strokeCurve(_ ctx: GraphicsContext,
                             points: [CGPoint],
                             colorAt: (Double) -> Color,
                             lineWidth: CGFloat, alpha: Double,
                             playedOnly: Bool = false) {
        guard points.count > 1 else { return }
        for i in 1..<points.count {
            let u = Double(i) / Double(points.count - 1)
            var segment = Path()
            segment.move(to: points[i - 1])
            segment.addLine(to: points[i])
            ctx.stroke(segment, with: .color(
                        colorAt(u).opacity(
                            alpha * endFade(u) * (playedOnly
                                ? max(playedFade(u) - 0.28, 0) / 0.72
                                : playedFade(u)))),
                       style: StrokeStyle(lineWidth: lineWidth,
                                          lineCap: .round))
        }
    }

    private func levelY(_ values: [Double], _ u: Double,
                        amplitude: Double, lift: Double,
                        energy: Double) -> CGFloat {
        let y = 12 + lift
            - (levelAt(values, u) - 0.42) * amplitude
                * (0.72 + energy * 0.55)
        return min(max(y, 1.8), 22.2)
    }

    /// 版本五 鎏金一线：黑漆底上熔金流动——金刻度如
    /// 金箔参差，一线熔金贯穿全宽、流光在金线上奔涌，
    /// 金色余烬升腾，进度头是熔金珠。
    private func gildedLine(values: [Double]) -> some View {
        let clock = reduceMotion ? 0 : motionPhase
        let energy = bounceEnergy(position: position)
        let count = values.count
        return ZStack(alignment: .topLeading) {
        Canvas { context, _ in
            var context = context
            context.translateBy(x: canvasBleedX,
                                y: canvasBleedY)
            let ctx = drawBackdrop(
                context,
                top: Color(red: 0.09, green: 0.07, blue: 0.04),
                bottom: Color(red: 0.04, green: 0.03, blue: 0.02),
                glow: Color(red: 0.95, green: 0.72, blue: 0.35),
                energy: energy)
            // Gold-leaf ticks, taller where the song is loud.
            for index in 0..<count {
                let u = slotFraction(index, count)
                let h = min(22.5, max(3, CGFloat(values[index])
                                      * (isDragging ? 20 : 17.5)))
                let x = slotCenter(index, count)
                let isPlayed = played(index, count)
                let gold = gradientColor(Self.champagne, u)
                if isPlayed && h > 15 {
                    glowBlob(ctx, center: CGPoint(x: x, y: 12),
                             radius: 5 + CGFloat(energy) * 2,
                             color: gold,
                             alpha: 0.20 + energy * 0.16)
                }
                ctx.fill(Path(roundedRect: CGRect(
                            x: x - 0.85, y: 12 - h / 2,
                            width: 1.7, height: h),
                              cornerRadius: 0.85),
                         with: .linearGradient(
                            Gradient(colors: [
                                gold.opacity(isPlayed ? 0.25 : 0.10),
                                (isPlayed ? Color.white : gold)
                                    .opacity(isPlayed ? 0.95 : 0.28),
                                gold.opacity(isPlayed ? 0.25 : 0.10)]),
                            startPoint: CGPoint(x: x, y: 12 - h / 2),
                            endPoint: CGPoint(x: x, y: 12 + h / 2)))
            }
            // Molten gold thread: unplayed faint, played bright
            // with a flowing highlight racing along it.
            ctx.fill(Path(CGRect(x: 0, y: 11.4, width: width,
                                 height: 1.2)),
                     with: .linearGradient(
                        Gradient(stops: [
                            .init(color: gradientColor(
                                Self.champagne, 0.5).opacity(0),
                                  location: 0),
                            .init(color: gradientColor(
                                Self.champagne, 0.5).opacity(0.22),
                                  location: 0.06),
                            .init(color: gradientColor(
                                Self.champagne, 0.5).opacity(0.22),
                                  location: 0.94),
                            .init(color: gradientColor(
                                Self.champagne, 0.5).opacity(0),
                                  location: 1)]),
                        startPoint: .zero,
                        endPoint: CGPoint(x: width, y: 0)))
            if headX > 1 {
                var moltenGlow = ctx
                moltenGlow.addFilter(.blur(radius: 2.4 + energy * 1.8))
                moltenGlow.fill(Path(CGRect(
                                   x: 0, y: 10.9, width: headX,
                                   height: 2.2)),
                                with: .color(Color(
                                    red: 1, green: 0.76, blue: 0.36)
                                    .opacity(0.55 + energy * 0.3)))
                ctx.fill(Path(roundedRect: CGRect(
                            x: 0, y: 11.15, width: headX,
                            height: 1.7), cornerRadius: 0.85),
                         with: .linearGradient(
                            Gradient(colors: [
                                Color(red: 0.85, green: 0.60,
                                      blue: 0.28),
                                Color(red: 1, green: 0.88,
                                      blue: 0.58),
                                Color(red: 0.92, green: 0.68,
                                      blue: 0.34)]),
                            startPoint: .zero,
                            endPoint: CGPoint(x: width, y: 0)))
                if !reduceMotion {
                    let flowU = (clock * 0.16)
                        .truncatingRemainder(dividingBy: 1.2) - 0.1
                    let fx = width * flowU
                    if fx < headX {
                        glowBlob(ctx, center: CGPoint(x: fx, y: 12),
                                 radius: 11,
                                 color: Color(red: 1, green: 0.90,
                                              blue: 0.62),
                                 alpha: 0.55 + energy * 0.25)
                    }
                }
            }
            // Rising gold embers.
            ambientParticles(ctx, count: 26, clock: clock,
                             color: Color(red: 1, green: 0.82,
                                          blue: 0.48),
                             alpha: 0.65, rise: 2.2)
            // Molten bead head with sparkle crown.
            glowBlob(ctx, center: CGPoint(x: headX, y: 12),
                     radius: 13 + CGFloat(energy) * 5,
                     color: Color(red: 1, green: 0.76, blue: 0.36),
                     alpha: 0.48 + energy * 0.26)
            let beadR: CGFloat = isDragging ? 5.6 : 4.8
            ctx.fill(Path(ellipseIn: CGRect(
                        x: headX - beadR, y: 12 - beadR,
                        width: beadR * 2, height: beadR * 2)),
                     with: .radialGradient(
                        Gradient(colors: [
                            .white,
                            Color(red: 1, green: 0.87, blue: 0.56),
                            Color(red: 0.88, green: 0.62,
                                  blue: 0.28)]),
                        center: CGPoint(x: headX - 1.6, y: 10.4),
                        startRadius: 0, endRadius: beadR * 1.7))
            sparkle(ctx, center: CGPoint(x: headX, y: 12),
                    arm: 7 + CGFloat(energy) * 3,
                    color: Color(red: 1, green: 0.90, blue: 0.62),
                    alpha: 0.9)
        }
        .frame(width: width + canvasBleedX * 2,
               height: 24 + canvasBleedY * 2)
        .offset(x: -canvasBleedX, y: -canvasBleedY)
        chorusMarker(values: values)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
    }

    /// 版本十一 日月星辰（优化融入）：寓意不变——太阳是
    /// 进度头、月亮在右端随进度渐盈、星辰在夜空、高潮点
    /// 日月同辉。去掉黎明光池、云海、山影与星云色块，
    /// 只剩星点、黄道细线、日月本身，光都羽化散开。
    private func sunMoonStars(values: [Double]) -> some View {
        let clock = reduceMotion ? 0 : motionPhase
        let energy = bounceEnergy(position: position)
        let headU = min(max(progress, 0), 1)
        let champagne = Color(red: 0.96, green: 0.80, blue: 0.52)
        let pearl = Color(red: 0.90, green: 0.93, blue: 0.99)
        return ZStack(alignment: .topLeading) {
        Canvas { context, _ in
            var context = context
            context.translateBy(x: canvasBleedX, y: canvasBleedY)
            let ctx = context
            // 银河细尘与星野：稀疏、两端散开、近太阳变暗。
            for i in 0..<70 {
                let u = hash01(i * 43 + 7)
                let bandY = 17 - u * 10
                    + (hash01(i * 53 + 9) - 0.5) * 6
                let nearSun = abs(width * u - headX) < 40
                let twinkle = 0.6 + 0.4 * sin(
                    clock * (1 + hash01(i) * 2.2)
                        + hash01(i * 11) * 6.28)
                let r = 0.3 + hash01(i * 61) * 0.5
                ctx.fill(Path(ellipseIn: CGRect(
                            x: width * u - r, y: bandY - r,
                            width: r * 2, height: r * 2)),
                         with: .color(pearl.opacity(
                            0.40 * twinkle * endFade(u)
                                * (nearSun ? 0.3 : 1))))
            }
            for i in 0..<46 {
                let sx = hash01(i * 3 + 1) * Double(width)
                let sy = 1.8 + hash01(i * 3 + 2) * 20.4
                let nearSun = abs(sx - Double(headX)) < 42
                let twinkle = 0.62 + 0.38 * sin(
                    clock * (1.4 + hash01(i) * 2.2)
                        + hash01(i * 7) * 6.28)
                let alpha = (0.30 + hash01(i * 3 + 3) * 0.55)
                    * twinkle * (nearSun ? 0.3 : 1)
                    * endFade(sx / Double(width))
                let r = 0.32 + hash01(i * 11) * 0.5
                ctx.fill(Path(ellipseIn: CGRect(
                            x: sx - r, y: sy - r,
                            width: r * 2, height: r * 2)),
                         with: .color(pearl.opacity(min(alpha, 0.9))))
            }
            // 黄道细线：已播香槟金、未播银色点线，两端散开。
            func arcY(_ u: Double) -> CGFloat {
                let lift = sin(u * .pi) * 2.0
                let wave = (levelAt(values, u) - 0.42) * 3.2
                    * (0.6 + energy * 0.6)
                return 12.6 - CGFloat(lift) - CGFloat(wave)
            }
            let arcPoints = (0...72).map { i -> CGPoint in
                let u = Double(i) / 72
                return CGPoint(x: width * u, y: arcY(u))
            }
            var ahead = Path()
            for (i, point) in arcPoints.enumerated() {
                let u = Double(i) / 72
                if u > headU {
                    if ahead.isEmpty {
                        ahead.move(to: CGPoint(x: headX,
                                               y: arcY(headU)))
                    }
                    ahead.addLine(to: point)
                }
            }
            ctx.stroke(ahead, with: .color(pearl.opacity(0.26)),
                       style: StrokeStyle(lineWidth: 0.9,
                                          lineCap: .round,
                                          dash: [0.1, 4.2]))
            strokeCurve(ctx, points: arcPoints,
                        colorAt: { _ in champagne },
                        lineWidth: 1.25, alpha: 0.9,
                        playedOnly: true)
            // 太阳身后金色星尘。
            if !reduceMotion {
                for i in 0..<12 {
                    let back = hash01(i * 31
                                      + Int(clock * 2.4) * 13)
                        * 0.12
                    let u = headU - back
                    guard u > 0 else { continue }
                    let r = 0.45 + hash01(i * 41) * 0.8
                    ctx.fill(Path(ellipseIn: CGRect(
                                x: width * u - r,
                                y: arcY(u)
                                    + CGFloat(hash01(i * 37) - 0.5)
                                        * 6 - r,
                                width: r * 2, height: r * 2)),
                             with: .color(champagne.opacity(
                                0.65 * (1 - back / 0.12))))
                }
            }
            // 流星：偶尔一道细线划过。
            if !reduceMotion {
                let cycle = clock.truncatingRemainder(dividingBy: 9)
                if cycle < 0.65 {
                    let round = Int(clock / 9)
                    let startX = Double(width)
                        * (0.5 + hash01(round * 13) * 0.42)
                    let startY = 3.0 + hash01(round * 17) * 3.5
                    let t = cycle / 0.65
                    let head = CGPoint(x: startX - t * 52,
                                       y: startY + t * 10)
                    let tail = CGPoint(x: head.x + 26,
                                       y: head.y - 5.5)
                    var streak = Path()
                    streak.move(to: tail)
                    streak.addLine(to: head)
                    ctx.stroke(streak, with: .linearGradient(
                        Gradient(colors: [
                            .clear,
                            pearl.opacity(0.8 * (1 - t))]),
                        startPoint: tail, endPoint: head),
                               style: StrokeStyle(
                                   lineWidth: 1.1,
                                   lineCap: .round))
                }
            }
            // MARK: 月亮——终点，随进度由弯月渐盈至满月
            let moonC = CGPoint(x: width - 12, y: 12)
            let moonR: CGFloat = isDragging ? 8.2 : 7.6
            let moonGlow = 0.35 + headU * 0.65
            softDot(ctx, center: moonC,
                    radius: moonR + 6 + CGFloat(energy) * 2.5,
                    color: pearl,
                    alpha: 0.22 * moonGlow + energy * 0.05)
            let haloR = moonR + 3 + CGFloat(energy) * 1.0
            ctx.stroke(Path(ellipseIn: CGRect(
                          x: moonC.x - haloR, y: moonC.y - haloR,
                          width: haloR * 2, height: haloR * 2)),
                       with: .color(pearl.opacity(
                           0.18 * moonGlow)),
                       style: StrokeStyle(lineWidth: 0.7,
                                          dash: [3, 3.4],
                                          dashPhase: reduceMotion
                                              ? 0
                                              : CGFloat(clock * 2.4)))
            let moonDisc = Path(ellipseIn: CGRect(
                x: moonC.x - moonR, y: moonC.y - moonR,
                width: moonR * 2, height: moonR * 2))
            ctx.fill(moonDisc, with: .radialGradient(
                Gradient(colors: [
                    Color(red: 0.36, green: 0.40, blue: 0.55)
                        .opacity(0.85),
                    Color(red: 0.15, green: 0.18, blue: 0.32)
                        .opacity(0.85)]),
                center: CGPoint(x: moonC.x - 2, y: moonC.y - 2),
                startRadius: 0, endRadius: moonR * 1.5))
            let illum = min(max(headU, 0.04), 1)
            var lit = Path()
            let phaseSteps = 36
            for i in 0...phaseSteps {
                let a = Double.pi * (0.5
                    + Double(i) / Double(phaseSteps))
                let point = CGPoint(
                    x: moonC.x + moonR * CGFloat(cos(a)),
                    y: moonC.y + moonR * CGFloat(sin(a)))
                if i == 0 { lit.move(to: point) }
                else { lit.addLine(to: point) }
            }
            let terminator = moonR * CGFloat(1 - 2 * illum)
            for i in 0...phaseSteps {
                let a = Double.pi * (1.5
                    - Double(i) / Double(phaseSteps))
                lit.addLine(to: CGPoint(
                    x: moonC.x + terminator * CGFloat(cos(a)),
                    y: moonC.y + moonR * CGFloat(sin(a))))
            }
            lit.closeSubpath()
            var moonLit = ctx
            moonLit.clip(to: moonDisc)
            moonLit.fill(lit, with: .radialGradient(
                Gradient(colors: [
                    .white,
                    Color(red: 0.94, green: 0.95, blue: 0.99),
                    Color(red: 0.72, green: 0.76, blue: 0.89)]),
                center: CGPoint(x: moonC.x - moonR * 0.55,
                                y: moonC.y - moonR * 0.4),
                startRadius: 0, endRadius: moonR * 1.9))
            moonLit.clip(to: lit)
            let maria: [(Double, Double, Double)] = [
                (-0.34, -0.30, 0.34), (0.10, -0.42, 0.26),
                (-0.08, 0.06, 0.40), (0.34, 0.22, 0.24),
                (-0.42, 0.34, 0.22),
            ]
            for sea in maria {
                let sx = moonC.x + moonR * CGFloat(sea.0)
                let sy = moonC.y + moonR * CGFloat(sea.1)
                let sr = moonR * CGFloat(sea.2)
                var seaCtx = moonLit
                seaCtx.addFilter(.blur(radius: 1.2))
                seaCtx.fill(Path(ellipseIn: CGRect(
                               x: sx - sr, y: sy - sr * 0.8,
                               width: sr * 2, height: sr * 1.6)),
                            with: .color(Color(
                                red: 0.56, green: 0.62, blue: 0.76)
                                .opacity(0.32)))
            }
            var limb = Path()
            limb.addArc(center: moonC, radius: moonR - 0.4,
                        startAngle: .degrees(105),
                        endAngle: .degrees(255), clockwise: false)
            ctx.stroke(limb, with: .color(.white.opacity(
                           0.30 + moonGlow * 0.38)),
                       style: StrokeStyle(lineWidth: 1.0,
                                          lineCap: .round))
            // MARK: 太阳——进度头，日冕细丝随真实律动呼吸
            let sunC = CGPoint(x: headX, y: 12)
            let sunR: CGFloat = isDragging ? 6.6 : 6.0
            softDot(ctx, center: sunC,
                    radius: sunR + 8 + CGFloat(energy) * 4.5,
                    color: Color(red: 0.99, green: 0.72,
                                 blue: 0.38),
                    alpha: 0.36 + energy * 0.22)
            for i in 0..<14 {
                let angle = Double(i) / 14 * 2 * .pi
                    + (reduceMotion ? 0 : clock * 0.10)
                let length = Double(sunR) + 2.6
                    + hash01(i * 19) * 2.8
                    + energy * 2.6
                        * (0.6 + 0.4 * sin(clock * 2.6
                                           + Double(i) * 1.7))
                let bend = 0.38
                var streamer = Path()
                streamer.move(to: CGPoint(
                    x: sunC.x + CGFloat(cos(angle)) * (sunR - 0.6),
                    y: sunC.y + CGFloat(sin(angle)) * (sunR - 0.6)))
                streamer.addQuadCurve(
                    to: CGPoint(
                        x: sunC.x + CGFloat(cos(angle + bend))
                            * CGFloat(length),
                        y: sunC.y + CGFloat(sin(angle + bend))
                            * CGFloat(length)),
                    control: CGPoint(
                        x: sunC.x + CGFloat(cos(angle + bend * 0.4))
                            * CGFloat(length * 0.72),
                        y: sunC.y + CGFloat(sin(angle + bend * 0.4))
                            * CGFloat(length * 0.72)))
                var streamerCtx = ctx
                streamerCtx.addFilter(.blur(radius: 1.0))
                streamerCtx.stroke(streamer, with: .color(Color(
                                       red: 1, green: 0.76,
                                       blue: 0.40)
                                       .opacity(0.36
                                                + energy * 0.24)),
                                   style: StrokeStyle(
                                       lineWidth: 1.3,
                                       lineCap: .round))
            }
            let sunDisc = Path(ellipseIn: CGRect(
                x: sunC.x - sunR, y: sunC.y - sunR,
                width: sunR * 2, height: sunR * 2))
            ctx.fill(sunDisc, with: .radialGradient(
                Gradient(stops: [
                    .init(color: .white, location: 0),
                    .init(color: Color(red: 1, green: 0.96,
                                       blue: 0.85), location: 0.40),
                    .init(color: Color(red: 0.99, green: 0.83,
                                       blue: 0.50), location: 0.76),
                    .init(color: Color(red: 0.93, green: 0.63,
                                       blue: 0.30), location: 1),
                ]),
                center: CGPoint(x: sunC.x - sunR * 0.22,
                                y: sunC.y - sunR * 0.22),
                startRadius: 0, endRadius: sunR * 1.32))
            ctx.stroke(sunDisc, with: .color(Color(
                            red: 1, green: 0.90, blue: 0.66)
                            .opacity(0.85)),
                       style: StrokeStyle(lineWidth: 0.8))
        }
        .frame(width: width + canvasBleedX * 2,
               height: 24 + canvasBleedY * 2)
        .offset(x: -canvasBleedX, y: -canvasBleedY)
        chorusMarker(values: values)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
    }


    // MARK: - 洋洋哥哥五套新版（流体胶囊/动态声波/律动波浪/高潮分段/光晕极光条）
    private func fluidCapsule(values:[Double])->some View{
        let h:CGFloat=isDragging ? 16:8; let e=bounceEnergy(position:position)
        // 统一几何：容器 topLeading，轨道/标记/进度头圆心全在 y=12 中线。
        return ZStack(alignment:.topLeading){
            Capsule().fill(.white.opacity(0.16)).frame(width:width,height:h).offset(y:12-h/2)
            Capsule().fill(LinearGradient(colors:[Color(red:1,green:0.72,blue:0.51),Color(red:1,green:0.37,blue:0.61)],startPoint:.leading,endPoint:.trailing))
                .frame(width:max(h,headX),height:h).offset(y:12-h/2)
                .overlay(alignment:.top){Capsule().fill(.white.opacity(0.42)).frame(height:max(1.5,h*0.32)).padding(.horizontal,6).padding(.top,1.5)}
                .shadow(color:Color(red:1,green:0.45,blue:0.63).opacity(0.25+e*0.3),radius:5+e*5)
            chorusMarker(values:values)
        }.frame(width:width,height:24,alignment:.topLeading)
    }
    /// 动态声波：胶囊频谱（借鉴 apple-like-waves）。每根胶囊对应一个
    /// 对数频段，高度只来自真实 PCM→FFT 的 AudioSpectrum.capsuleLevel；
    /// 无 PCM/静音/暂停时弹簧落回圆点，绝不假动。已播段着色、未播段
    /// 暗淡，进度头与高潮点圆心仍在 y=12 中线。
    private func acousticWaveform(values:[Double])->some View{
        let count=AudioSpectrum.capsuleBandCount
        let spacing=max(2,(width-CGFloat(count)*4)/CGFloat(max(count-1,1)))
        return ZStack(alignment:.topLeading){
            HStack(alignment:.center,spacing:spacing){ForEach(0..<count,id:\.self){i in
                let u=slotFraction(i,count); let near=abs(u-progress)<0.028
                let level=capsuleHeights.indices.contains(i) ? capsuleHeights[i] : 0
                Capsule().fill(played(i,count) ? (near ? .white:Color(red:0.43*(1-u)+0.29*u,green:0.69*(1-u)+0.92*u,blue:1)) : .white.opacity(0.24))
                    .frame(width:4,height:max(4,min(24,4+level*20)))
            }}.frame(width:width,height:24)
            Circle().fill(.white).frame(width:11,height:11).shadow(color:.cyan.opacity(0.65),radius:4).offset(x:min(max(headX-5.5,0),width-11),y:6.5)
            chorusMarker(values:values)
        }.frame(width:width,height:24,alignment:.topLeading)
    }
    /// Damped-spring step toward the live PCM band levels.
    private func advanceCapsules(dt rawDt:Double){
        guard settings.progressBarStyle == .acousticWaveform else{return}
        let dt=min(max(rawDt,0),0.05)
        guard dt>0 else{return}
        let spectrum=AudioSpectrum.shared
        let live=player.isPlaying && !reduceMotion && spectrum.tapState == .tapped && spectrum.isLive
        var heights=capsuleHeights; var velocities=capsuleVelocities
        if heights.count != AudioSpectrum.capsuleBandCount{heights=Array(repeating:0,count:AudioSpectrum.capsuleBandCount);velocities=heights}
        // ~0.325s characteristic spring, critically damped-ish.
        let stiffness=380.0, damping=34.0
        for i in heights.indices{
            let raw=live ? Double(spectrum.capsuleLevel(at:i)) : 0
            let target=raw<0.02 ? 0 : pow(min(max((raw-0.18)/0.72,0),1),1.15)
            let accel=stiffness*(target-heights[i])-damping*velocities[i]
            velocities[i]+=accel*dt; heights[i]=min(max(heights[i]+velocities[i]*dt,0),1.08)
        }
        capsuleHeights=heights; capsuleVelocities=velocities
    }
    private func harmonicWave(values:[Double])->some View{
        let e=bounceEnergy(position:position)
        return ZStack(alignment:.topLeading){
            Capsule().fill(.white.opacity(0.24)).frame(width:width,height:3.5).offset(y:12-3.5/2)
            Path{p in let end=headX; guard end>1 else{return}; var x:CGFloat=0
                while x<=end{let y=12+sin(x*0.082-CGFloat(motionPhase*6.8))*(2+CGFloat(e)*5)*min(1,x/18)*min(1,(end-x)/18)
                    if x==0{p.move(to:CGPoint(x:x,y:y))}else{p.addLine(to:CGPoint(x:x,y:y))}; x+=2.5}}
                .stroke(Color(red:0.78,green:0.67,blue:1),style:StrokeStyle(lineWidth:4,lineCap:.round))
                .shadow(color:Color(red:0.68,green:0.52,blue:1).opacity(0.55),radius:5)
            Circle().fill(.white).frame(width:isDragging ? 16:12,height:isDragging ? 16:12)
                .shadow(color:Color(red:0.72,green:0.58,blue:1).opacity(0.8),radius:6).offset(x:min(max(headX-(isDragging ? 8:6),0),width-(isDragging ? 16:12)),y:isDragging ? 4:6)
            chorusMarker(values:values)
        }.frame(width:width,height:24,alignment:.topLeading)
    }
    private func chorusSegments(values:[Double])->some View{
        // 真实副歌点才分段标注；无数据单段无标签，不造假曲式。
        let cf=chorusFraction.map{min(max($0,0),1)}
        return ZStack(alignment:.topLeading){
            if let cf{
                Capsule().fill(.white.opacity(0.16)).frame(width:max(4,width*cf-3),height:8).offset(y:8)
                Capsule().fill(Color(red:1,green:0.78,blue:0.37).opacity(0.30)).frame(width:max(4,width*(1-cf)-3),height:10).offset(x:width*cf+3,y:7)
                Capsule().fill(.white.opacity(0.92)).frame(width:max(0,min(headX,width*cf-3)),height:8).offset(y:8)
                if progress>cf{Capsule().fill(LinearGradient(colors:[Color(red:1,green:0.70,blue:0.28),Color(red:1,green:0.50,blue:0.34)],startPoint:.leading,endPoint:.trailing))
                    .frame(width:max(0,headX-width*cf-3),height:10).offset(x:width*cf+3,y:7)}
                Text("副歌 ★").font(.system(size:10,weight:.semibold)).foregroundStyle(Color(red:1,green:0.83,blue:0.46))
                    .offset(x:min(width*cf+3,width-44),y:-2)
            }else{
                Capsule().fill(.white.opacity(0.16)).frame(width:width,height:8).offset(y:8)
                Capsule().fill(.white.opacity(0.92)).frame(width:max(8,headX),height:8).offset(y:8)
            }
            Circle().fill(.white).overlay(Circle().stroke(Color(red:1,green:0.68,blue:0.27),lineWidth:2))
                .frame(width:12,height:12).shadow(color:Color(red:1,green:0.76,blue:0.36).opacity(0.5),radius:4)
                .offset(x:min(max(headX-6,0),width-12),y:6)
            chorusMarker(values:values)
        }.frame(width:width,height:24,alignment:.topLeading)
    }
    private func auroraGlow(values:[Double])->some View{
        let e=bounceEnergy(position:position); let h:CGFloat=isDragging ? 7:3.5
        return ZStack(alignment:.topLeading){
            Capsule().fill(.white.opacity(0.2)).frame(width:width,height:h).offset(y:12-h/2)
            Capsule().fill(LinearGradient(colors:[Color(red:0.32,green:0.69,blue:1),Color(red:0.40,green:0.97,blue:0.75)],startPoint:.leading,endPoint:.trailing))
                .frame(width:max(h,headX),height:h).shadow(color:Color(red:0.35,green:0.95,blue:0.78).opacity(0.45+e*0.3),radius:6+e*4).offset(y:12-h/2)
            Circle().fill(.white).frame(width:isDragging ? 16:12,height:isDragging ? 16:12)
                .shadow(color:Color(red:0.35,green:0.95,blue:0.78).opacity(0.85),radius:5).offset(x:min(max(headX-(isDragging ? 8:6),0),width-(isDragging ? 16:12)),y:isDragging ? 4:6)
            chorusMarker(values:values)
        }.frame(width:width,height:24,alignment:.topLeading)
    }

    /// Waveform across the scrubber width in the chosen style,
    /// always dancing from the first frame: measured peaks when
    /// available, the seeded placeholder until then, morphed
    /// between the two, heights bouncing with `bounceEnergy`,
    /// phase-shifted per bar so a ripple runs along instead of
    /// every bar pumping in unison. Seek gestures and the chorus
    /// marker stay with the owning scrubber; this view only draws.
    var body: some View {
        let style = settings.progressBarStyle
        let count: Int = {
            // Element counts only set density: every style spreads
            // its slots across the same full track width, so the
            // length and head position never change with style.
            switch style {
            case .gildedLine:
                return max(Int(width / 6), 1)
            case .sunMoonStars:
                return 64
            case .fluidCapsule, .harmonicWave, .chorusSegments, .auroraGlow, .aweCapsule:
                return 56
            case .acousticWaveform:
                return AudioSpectrum.capsuleBandCount
            }
        }()
        let values = barValues(count: count)
        return Group {
            switch style {
            case .gildedLine: gildedLine(values: values)
            case .sunMoonStars: sunMoonStars(values: values)
            case .fluidCapsule: fluidCapsule(values: values)
            case .acousticWaveform: acousticWaveform(values: values)
            case .harmonicWave: harmonicWave(values: values)
            case .chorusSegments: chorusSegments(values: values)
            case .auroraGlow: auroraGlow(values: values)
            case .aweCapsule: auroraGlow(values: values) // 胶囊本体在 scrubber 层绘制，此处不单独出图
            }
        }
        .frame(width: width, height: 24, alignment: .topLeading)
        // No mask and no clip: the old feather masks confined
        // every style to this exact 24pt strip (fading only
        // the last 1.44pt), which is what framed the bar in
        // a hard-edged band. Styles now draw into a bleed
        // canvas and their light fades out in the page
        // background; layout stays width x 24 and the
        // overflow is draw-only.
        .allowsHitTesting(false)
        .overlay(alignment: .topLeading) {
            chorusBurst(values: values)
        }
        .onChange(of: progress) { newProgress in
            noteProgress(newProgress)
        }
        .onChange(of: position) { newPosition in
            advanceMotion(to: newPosition)
        }
        .task(id: chorusBurstStart) {
            guard let start = chorusBurstStart else { return }
            try? await Task.sleep(for: .milliseconds(1250))
            if chorusBurstStart == start { chorusBurstStart = nil }
        }
        .task(id: settings.progressBarStyle) {
            guard settings.progressBarStyle == .acousticWaveform else { return }
            while !Task.isCancelled {
                advanceCapsules(dt: 1.0 / 60.0)
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25),
                   value: style)
        .onAppear {
            morphBlend = nil
            startedWithoutPeaks = !hasMeasuredPeaks
        }
        .onChange(of: player.currentTrack?.playbackIdentityKey) { _ in
            morphBlend = nil
            startedWithoutPeaks = !hasMeasuredPeaks
            previousProgress = nil
            chorusBurstStart = nil
            lastMotionPosition = nil
        }
        .onChange(of: hasMeasuredPeaks) { hasPeaks in
            guard hasPeaks, startedWithoutPeaks, morphBlend == nil
            else { return }
            morphBlend = 0
            withAnimation(reduceMotion ? nil
                          : .easeInOut(duration: 0.6)) {
                morphBlend = 1
            }
        }
    }

}


// MARK: - 胶囊唱片进度条（借鉴 huami1314/Awe 玻璃胶囊条布局，独立实现）

/// 整条 54pt 玻璃胶囊，白色填充从左推进即进度（拖动时 30%）。
/// 左 36pt 圆形封面随播放旋转，歌名+当前歌词，时间，收藏爱心。
/// 位置仍在原 scrubber 槽位，原七种样式不变。
struct AweCapsuleBar: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let progress: Double
    let position: TimeInterval
    let isDragging: Bool

    private var lyricLine: String {
        if let lyrics = player.lyrics, let i = lyricsCursor.activeIndex,
           lyrics.lines.indices.contains(i) {
            let t = lyrics.lines[i].text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t }
        }
        return player.currentTrack?.artistNames ?? ""
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Theme.ColdGlass.fill(scrubbing: isDragging))
                    .frame(width: geo.size.width * min(max(progress, 0), 1))
                    .animation(.linear(duration: 0.25), value: progress)
                HStack(spacing: 11) {
                    // Own cover first, strict cross-platform completion
                    // when the track arrived coverless (Apple library
                    // songs) — the progress bar's left cover must show.
                    Group {
                        if let track = player.currentTrack {
                            TrackArtworkImage(track: track, size: 128)
                        } else {
                            CachedAsyncImage(url: nil)
                        }
                    }
                        .aspectRatio(1, contentMode: .fit)
                        .frame(width: 36, height: 36)
                        .fixedSize()
                        .layoutPriority(1)
                        .clipShape(Circle())
                        .rotationEffect(.degrees(reduceMotion ? 0 : position * 36))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(player.currentTrack?.name ?? "")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(IMusicPlayerPalette.highlight).lineLimit(1)
                        Text(lyricLine)
                            .font(.caption)
                            .foregroundStyle(IMusicPlayerPalette.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 0) {
                        Text(Formatters.duration(position)).font(.footnote.weight(.semibold))
                        Text("/" + Formatters.duration(player.duration))
                            .font(.footnote).foregroundStyle(.white.opacity(0.6))
                    }
                    .monospacedDigit().foregroundStyle(.white)
                    if let track = player.currentTrack {
                        let liked = account.likedTrackIDs.contains(track.id)
                        Button { Task { await account.toggleLike(trackID: track.id) } } label: {
                            Image(systemName: liked ? "heart.fill" : "heart")
                                .font(.system(size: 22, weight: .medium))
                                .foregroundStyle(liked ? Color(red: 0.996, green: 0.176, blue: 0.333)
                                                       : IMusicPlayerPalette.highlight)
                                .frame(width: 48, height: 48).contentShape(Rectangle())
                        }
                        .buttonStyle(.pressable)
                        .accessibilityLabel(liked ? "取消收藏" : "收藏")
                    }
                }
                .padding(.leading, 9).padding(.trailing, 4)
            }
            .frame(width: geo.size.width, height: 54)
            .clipShape(Capsule())
            // Same clear interactive glass as the home capsule;
            // `.regular` here rendered grey over the warm cover
            // while home stayed light (1.4.4 tone mismatch).
            .liquidGlass(.clearInteractive, tint: Theme.ColdGlass.glassTint,
                         in: Capsule())
            #if os(iOS)
            // Flight clone destination: registers this bar's frame
            // and hides it while the clone morphs in/out.
            .modifier(IMusicCapsuleDestination())
            #endif
        }
        .frame(height: 54)
    }
}

// MARK: - Scrubber (iMusic NowPlayingScrubber, white-on-dark variant)

struct IMusicScrubber: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.imusicPullDownState) private var pullDownState
    /// True during the capsule transition / pull-down: the real
    /// bar is hidden under its flight clone, so its 30 Hz timeline
    /// only steals frames from the spring. Paused, not removed —
    /// it resumes on landing with the live position.
    @State private var isTransitionFrozen = false
    @ObservedObject private var settings = SettingsManager.shared
    let showsRemainingTime: Bool
    /// Idle dimming applies to the quality badge only — never to
    /// the progress bar or the time labels.
    var chromeDimmed = false
    let onSeek: (() -> Void)?

    @State private var isHovering = false
    @State private var isDragging = false
    @State private var dragProgress: Double = 0
    @State private var dragTrackID: Int?
    /// Previous drag position, for the chorus-crossing haptic.
    @State private var lastDragProgress: Double?
    /// Touch began on the capsule heart: scrubbing must not steal it.
    @State private var dragStartedOnHeart = false
    /// Vertical pull-down took over: end without seeking.
    @State private var dragYieldedToPullDown = false
    @State private var availableQualities: [AudioQualityOption] = []
    @State private var isLoadingQualities = true
    /// In-flight quality probe, so a track or serving-source change can
    /// cancel it and start a fresh one instead of leaving the old tiers up.
    @State private var qualityProbeTask: Task<Void, Never>?
    /// Cached chorus position + the key it was computed for: the
    /// scrubber re-renders at 30 Hz, and re-running the detector
    /// (normalising every line) per frame is wasted work.
    @State private var cachedChorusKey: String?
    @State private var cachedChorusTime: TimeInterval?
    /// Reports whether the quality Menu is open, so the player page can
    /// hold its bottom controls while the user is choosing. Defaults to a
    /// constant false for call sites that don't observe it.
    @Binding var isMenuOpen: Bool
    @State private var showsSourcePriority = false

    init(
        showsRemainingTime: Bool = false,
        chromeDimmed: Bool = false,
        isMenuOpen: Binding<Bool> = .constant(false),
        onSeek: (() -> Void)? = nil
    ) {
        self.showsRemainingTime = showsRemainingTime
        self.chromeDimmed = chromeDimmed
        self._isMenuOpen = isMenuOpen
        self.onSeek = onSeek
    }

    /// Mirrors Coda's `NowPlayingProgressView.cancelScrubbing`: the service
    /// flag must be cleared whenever a drag ends, is cancelled, or the track
    /// changes mid-drag. Without this, `isScrubbing` latches `true` after the
    /// first touch of the bar and `samplePlaybackClock()` early-returns
    /// forever, freezing the progress bar while the song keeps playing.
    private func cancelScrubbing() {
        guard isDragging else { return }
        isDragging = false
        dragTrackID = nil
        lastDragProgress = nil
        player.isScrubbing = false
    }

    /// Track + serving source the tiers were probed for. The tiers depend
    /// on the serving source as well as the track: the same song can be
    /// served by NetEase or by a custom source, and the tiers differ.
    private var qualityProbeKey: String {
        "\(player.currentTrack?.id ?? 0)|\(player.currentUnblockSourceID?.rawValue ?? "")"
    }

    /// Probe the current track's tiers fresh. Driven explicitly from appear
    /// and from `qualityProbeKey` changes — the previous `.task(id:)` on
    /// the TimelineView did not re-fire on track change, so the Menu kept
    /// showing the previous song's tiers and the next song never probed.
    private func startQualityProbe() {
        qualityProbeTask?.cancel()
        let key = player.currentTrack?.id
        let source = player.currentUnblockSourceID
        isLoadingQualities = true
        availableQualities = []
        qualityProbeTask = Task { @MainActor in
            let result = await player.imusicAvailableQualities()
            guard !Task.isCancelled, key == player.currentTrack?.id,
                  source == player.currentUnblockSourceID else {
                // A superseding probe already reset the loading state; only
                // clear it here when nothing replaced this probe, so the
                // "正在获取音质…" row cannot get stuck on.
                if key == player.currentTrack?.id, source == player.currentUnblockSourceID {
                    isLoadingQualities = false
                }
                return
            }
            availableQualities = result
            isLoadingQualities = false
        }
    }

    private var chorusKey: String {
        let lines = player.lyrics?.lines ?? []
        let sample = [lines.first?.text, lines.dropFirst(lines.count / 2).first?.text,
                      lines.last?.text]
            .map { $0 ?? "" }.joined(separator: "|")
        return "\(player.currentTrack?.id ?? 0)|\(lines.count)"
            + "|\(Int(player.duration))|\(sample.hashValue)"
    }

    private var chorusTime: TimeInterval? {
        cachedChorusKey == chorusKey ? cachedChorusTime : nil
    }

    private func refreshChorus() {
        let key = chorusKey
        guard key != cachedChorusKey else { return }
        cachedChorusKey = key
        if let lines = player.lyrics?.lines {
            cachedChorusTime = ChorusDetector.chorusStart(
                lines: lines, duration: player.duration)
        } else {
            cachedChorusTime = nil
        }
    }


    private func fraction(at playbackPosition: TimeInterval) -> Double {
        guard player.duration > 0 else { return 0 }
        let value = isDragging ? dragProgress : playbackPosition
        return min(max(value / player.duration, 0), 1)
    }

    var body: some View {
        // 30 Hz, like Coda's own progress view: the fill moves under a point
        // per step, so it reads as smooth, without re-rendering the player
        // at display rate (which the NowPlaying progress comment notes
        // stalls window and presentation animations). The previous 0.25 s
        // tick stepped the fill ~0.4pt four times a second — visible judder.
        TimelineView(.animation(
            minimumInterval: 1.0 / 30,
            paused: !player.isPlaying || isTransitionFrozen
        )) { _ in
            scrubberContent(position: IMusicPlaybackPositionPolicy.displayPosition(
                isPlaying: player.isPlaying,
                isSeeking: player.isScrubbing,
                livePosition: player.livePlaybackTime,
                publishedPosition: player.progress
            ))
        }
        .onChange(of: player.currentTrack?.playbackIdentityKey) { _ in cancelScrubbing() }
        .onReceive(pullDownState?.$isActive.eraseToAnyPublisher()
                   ?? Empty<Bool, Never>().eraseToAnyPublisher()) { isTransitionFrozen = $0 }
        .onChange(of: qualityProbeKey) { _ in startQualityProbe() }
        .onAppear { refreshChorus() }
        .onChange(of: chorusKey) { _ in refreshChorus() }
        .onDisappear {
            cancelScrubbing()
            qualityProbeTask?.cancel()
        }
        .task {
            // Let the page entrance finish before the network probe and
            // its state churn compete with the presentation animation.
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            startQualityProbe()
        }
    }

    private func scrubberContent(position: TimeInterval) -> some View {
        VStack(spacing: 5) {
            GeometryReader { geo in
                let width = geo.size.width
                let progress = fraction(at: position)
                ZStack(alignment: .leading) {
                    // Dancing waveform scrubber, from the first
                    // frame: measured peaks when the cached file
                    // has been profiled, seeded placeholder bars
                    // until then (morphing over when they land),
                    // heights bouncing with the live spectrum.
                    // No plain-bar phase.
                    // No capsule glow behind the waveform: a
                    // 24pt-tall flat-topped capsule read as a
                    // band framing the played length, and every
                    // style already spills its own played glow.
                    if settings.progressBarStyle == .aweCapsule {
                        AweCapsuleBar(progress: progress, position: position, isDragging: isDragging)
                            .frame(width: width, height: 54)
                            .offset(y: -5)
                    }
                    DancingWaveformBars(
                        width: width, progress: progress,
                        position: position,
                        isDragging: isDragging,
                        chorusFraction: chorusTime.flatMap {
                            player.duration > 0
                                ? $0 / player.duration : nil })
                        .opacity(settings.progressBarStyle == .aweCapsule ? 0 : 1)
                    // Chorus marker (1.1.7): tap to jump to the
                    // chorus. Shown only when the lyric-repetition
                    // heuristic actually finds one.
                    if let chorus = chorusTime, player.duration > 0 {
                        // The marker glyph itself is drawn inside
                        // the chosen progress style (each style in
                        // its own material, same x); this is only
                        // the wide invisible tap target for the
                        // chorus jump, centred on the same x.
                        Color.clear
                            .frame(width: 28, height: 36)
                            .contentShape(Rectangle())
                            .offset(x: width * chorus / player.duration - 14)
                            // High priority: the scrubber's own
                            // zero-distance drag would otherwise
                            // also fire and seek to the tap point,
                            // racing the chorus jump.
                            .highPriorityGesture(TapGesture().onEnded {
                                onSeek?()
                                player.seek(to: chorus) {
                                    player.refreshPlaybackPresentation()
                                }
                            })
                            .accessibilityLabel("跳到副歌")
                    }
                    if isDragging {
                        Text(Formatters.duration(dragProgress))
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(Capsule().fill(.black.opacity(0.85)))
                            .position(x: min(max(width * progress, 36), max(width - 36, 36)), y: -14)
                            .allowsHitTesting(false)
                    }
                }
                .animation(isDragging ? nil : .spring(response: 0.26, dampingFraction: 0.82), value: isDragging)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                // Simultaneous, not high-priority: high priority on the
                // whole bar starved the capsule heart button inside it,
                // so tapping 收藏 seeked instead of liking (2026-12-31).
                .simultaneousGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard player.duration > 0, width > 0 else { return }
                            if !isDragging && !dragStartedOnHeart && !dragYieldedToPullDown {
                                // Heart zone (right 56pt of 胶囊唱片):
                                // leave the touch to the heart button.
                                if settings.progressBarStyle == .aweCapsule,
                                   value.startLocation.x > width - 56 {
                                    dragStartedOnHeart = true
                                    return
                                }
                            }
                            if dragStartedOnHeart { return }
                            // Pull-down wins over scrubbing: a mostly
                            // vertical drag dismisses the page, it must
                            // not also seek / flash the bar black.
                            if abs(value.translation.height) > 18,
                               abs(value.translation.height) > abs(value.translation.width) * 1.25 {
                                dragYieldedToPullDown = true
                                if isDragging { cancelScrubbing() }
                                return
                            }
                            if dragYieldedToPullDown { return }
                            if !isDragging {
                                dragTrackID = player.currentTrack?.id
                                isDragging = true
                                player.isScrubbing = true
                            }
                            guard dragTrackID == player.currentTrack?.id else {
                                cancelScrubbing()
                                return
                            }
                            let newProgress = min(max(value.location.x / width, 0), 1) * player.duration
                            // Phase-3: a light tick when the drag
                            // crosses the chorus node (same
                            // ChorusDetector position as the marker
                            // drawn inside the progress style; the
                            // style itself is untouched). Fires in
                            // both directions, once per crossing.
                            if let chorus = chorusTime,
                               let previous = lastDragProgress,
                               (previous < chorus && newProgress >= chorus)
                                || (previous > chorus && newProgress <= chorus) {
                                UIImpactFeedbackGenerator(style: .light)
                                    .impactOccurred()
                            }
                            lastDragProgress = newProgress
                            withTransaction(Transaction(animation: nil)) { dragProgress = newProgress }
                        }
                        .onEnded { _ in
                            defer { dragStartedOnHeart = false; dragYieldedToPullDown = false }
                            if isDragging, dragTrackID == player.currentTrack?.id {
                                onSeek?()
                                player.seek(to: dragProgress) {
                                    player.refreshPlaybackPresentation()
                                }
                            }
                            cancelScrubbing()
                        }
                )
            }
            .frame(height: 44)
            .onHover { hovering in
                withAnimation(AppAnimation.quick) { isHovering = hovering }
            }

            HStack(alignment: .center, spacing: 8) {
                // Equal-width time slots so the quality badge sits
                // at the exact centre even when the two times have
                // different digit counts (0:56 vs −2:00).
                Text(Formatters.duration(isDragging ? dragProgress : position))
                    .frame(width: 64, alignment: .leading)
                Spacer()
                Button {
                    // 快捷浮层: floats up in place over the player
                    // page, no sheet and no system Menu. isMenuOpen
                    // keeps its old meaning (hold the bottom
                    // controls while choosing).
                    isMenuOpen.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "waveform")
                            .font(.system(size: 9, weight: .semibold))
                        Text(qualityBadgeText)
                    }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(IMusicPlayerPalette.highlight)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Theme.ColdGlass.glow.opacity(0.16), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(IMusicPlayerPalette.glassStroke, lineWidth: 0.5))
                        .frame(minHeight: 32)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .opacity(player.isAutoMixTransitioning
                         || player.autoMixHandoverPreview != nil
                         ? 0 : (chromeDimmed ? 0.45 : 1))
                .accessibilityHidden(player.isAutoMixTransitioning
                                     || player.autoMixHandoverPreview != nil)
                .disabled(player.isAutoMixTransitioning
                          || player.autoMixHandoverPreview != nil)
                .accessibilityLabel("音质账本与选择播放音质，当前为\(qualityDisplayName)")
                .qualityFloatingPanel(
                    isPresented: isMenuOpen && !player.isAutoMixTransitioning,
                    rows: qualityPanelRows,
                    statusText: isLoadingQualities
                        ? String(localized: "正在获取音质…")
                        : (availableQualities.isEmpty
                            ? String(localized: "当前音源暂无可切换音质") : nil),
                    ledgerLines: player.qualityLedgerLines)
                Spacer()
                Text(showsRemainingTime
                     ? "−\(Formatters.duration(max(player.duration - (isDragging ? dragProgress : position), 0)))"
                     : Formatters.duration(player.duration))
                    .frame(width: 64, alignment: .trailing)
            }
            .overlay {
                // MeloX swaps the pill and the quality menu in this
                // center slot with a 0.25s animation; the menu above
                // is only hidden (not removed), so the row keeps the
                // menu label's height and nothing jumps.
                if player.isAutoMixTransitioning {
                    AutoMixTransitionStatusPill()
                } else if let preview = player.autoMixHandoverPreview {
                    AutoMixHandoverPreviewPill(preview: preview)
                        .transition(.opacity.combined(
                            with: .scale(scale: 0.92)))
                }
            }
            // MeloX's `.smooth(duration: 0.25)`; the spring below is
            // the codebase's iOS 16 fallback for it (see
            // PortraitPageMotion.smooth).
            .animation(.spring(response: 0.25, dampingFraction: 1), value: player.isAutoMixTransitioning)
            .animation(.spring(response: 0.35, dampingFraction: 0.9),
                       value: player.autoMixHandoverPreview != nil)
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.56))
            // Sheet anchored on the row container, not the badge
            // button: anchored on the button inside the floating
            // panel's overlay stack, presentation silently failed
            // and 切换音源 read as a dead tap.
            .sheet(isPresented: $showsSourcePriority) {
                NavigationStack { SourcePriorityView() }
            }
        }
    }

    /// Rows for the quality 快捷浮层: tiers in probe order, then
    /// 总是最高 (shared setting with the other player layout).
    private var qualityPanelRows: [QualityPanelRow] {
        var rows = availableQualities.map { option in
            let isSelected = player.servedQuality.flatMap(AudioQuality.init(rawValue:)) == option.quality
            return QualityPanelRow(id: option.id, title: option.title,
                                   isSelected: isSelected) {
                isMenuOpen = false
                guard !isSelected else { return }
                player.imusicSelectQuality(option.quality)
            }
        }
        rows.append(QualityPanelRow(
            id: "switch-source", title: String(localized: "切换音源"),
            isSelected: false) {
                isMenuOpen = false
                // Let the panel's dismissal finish before presenting:
                // flipping both in the same runloop dropped the sheet.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    showsSourcePriority = true
                }
            })
        if player.canRelayToFullVersion {
            rows.append(QualityPanelRow(
                id: "relay-full-version",
                title: String(localized: "喵的接力：同进度找完整版"),
                isSelected: false) {
                    isMenuOpen = false
                    player.relayToFullVersion()
                })
        }
        rows.append(QualityPanelRow(
            id: "always-highest", title: String(localized: "总是最高"),
            isSelected: settings.alwaysHighestAudioQuality) {
                isMenuOpen = false
                let newValue = !settings.alwaysHighestAudioQuality
                Task { await player.switchAudioQuality(to: newValue ? nil : settings.audioQuality, alwaysHighest: newValue) }
            })
        return rows
    }

    private var qualityBadgeText: String {
        if let served = player.servedQuality {
            return AudioQuality(lxType: served)?.displayName ?? served.uppercased()
        }
        if let requested = player.imusicRequestedQuality, player.currentTrack != nil, !player.imusicIsResolvingSource {
            return AudioQuality(lxType: requested)?.displayName ?? requested.uppercased()
        }
        return qualityDisplayName
    }

    private var qualityDisplayName: String {
        if let served = player.servedQuality {
            return AudioQuality(lxType: served)?.sourceDisplayName ?? served.uppercased()
        }
        if player.imusicIsResolvingSource { return "检测中" }
        guard player.currentTrack != nil else { return "未播放" }
        if let requested = player.imusicRequestedQuality {
            return "请求 " + (AudioQuality(lxType: requested)?.sourceDisplayName ?? requested.uppercased())
        }
        return "待播放"
    }
}

/// "混音中" pill (MeloX's `NowPlayingAutoMixStatus`, same slot as the
/// quality menu): shows while a smart/fixed AutoMix handover is running,
/// with the handover's 0→1 progress and percentage. The player pages
/// swap it with the quality menu in the time row's center slot, with
/// MeloX's 0.25s animation. iOS 16 notes: MeloX's `.smooth` → spring
/// fallback at the use sites, `.rect` → RoundedRectangle,
/// `.variableColor` → guarded (static icon on iOS 16).
struct AutoMixTransitionStatusPill: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 5) {
            waveformIcon
            Text("混音中")
                .fontWeight(.medium)
            ProgressView(value: player.autoMixTransitionProgress ?? 0)
                .progressViewStyle(.linear)
                .tint(.white)
                .frame(width: 30)
            Text("\(progressPercent)%")
                .monospacedDigit()
                .frame(minWidth: 24, alignment: .trailing)
        }
        .font(.caption2.monospacedDigit())
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .foregroundStyle(.white.opacity(0.86))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("自动混音中")
        .accessibilityValue(accessibilityValue)
    }

    @ViewBuilder
    private var waveformIcon: some View {
        if #available(iOS 17, *) {
            Image(systemName: "waveform")
                .font(.system(size: 9, weight: .semibold))
                .symbolEffect(
                    .variableColor.iterative,
                    options: .repeating.speed(1.2),
                    isActive: !reduceMotion && player.isAutoMixTransitioning
                )
        } else {
            Image(systemName: "waveform")
                .font(.system(size: 9, weight: .semibold))
        }
    }

    private var accessibilityValue: String {
        if let songName = player.autoMixIncomingSongName {
            return "正在过渡到\(songName)，\(progressPercent)%"
        }
        return "\(progressPercent)%"
    }

    private var progressPercent: Int {
        Int((player.autoMixTransitionProgress ?? 0) * 100)
    }
}

/// Phase-3 AutoMix preview capsule: shown in the quality badge's
/// slot during the last ≤10 s before a handover starts, naming the
/// incoming song. Light clear glass over the colourful backdrop —
/// a floating control layer, per the glass rules. The countdown
/// comes from the player's real plan data (see
/// `PlayerService.autoMixHandoverPreview`); no plan, no capsule.
struct AutoMixHandoverPreviewPill: View {
    let preview: PlayerService.AutoMixHandoverPreview

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "waveform")
                .font(.system(size: 9, weight: .semibold))
            Text("即将接入")
                .fontWeight(.medium)
            Text(preview.incomingSongName)
                .lineLimit(1)
                .truncationMode(.tail)
            Text("\(max(Int(preview.secondsUntilStart.rounded(.up)), 1))s")
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.65))
        }
        .font(.caption2)
        .foregroundStyle(IMusicPlayerPalette.highlight)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(maxWidth: 240)
        .liquidGlass(.clear, in: Capsule())
        .overlay(Capsule().strokeBorder(
            IMusicPlayerPalette.glassStroke, lineWidth: 0.5))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "自动混音即将接入\(preview.incomingSongName)，约\(max(Int(preview.secondsUntilStart.rounded(.up)), 1))秒后")
    }
}

// MARK: - Volume (iMusic CompactVolumeControl, iOS)

private struct IMusicVolumeControl: View {
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var player = PlayerService.shared
    @StateObject private var volume = IMusicSystemVolume()
    @GestureState private var isTouching = false
    @State private var dragStartLevel: Float?
    @State private var dragLevel: Float = 0

    private var isDragging: Bool { isTouching && dragStartLevel != nil }
    private var displayLevel: Float { isDragging ? dragLevel : level }
    private var accessibilityPercent: Int { Int((displayLevel * 100).rounded()) }

    /// The level the bar shows and the sink a drag writes to, by volume mode:
    /// system mode drives the device output volume (today's behaviour),
    /// independent mode drives the app's own gain (`player.volume`).
    private var level: Float {
        settings.volumeControlMode == .independent ? player.volume : volume.level
    }

    private func set(_ value: Float) {
        if settings.volumeControlMode == .independent {
            player.volume = value
        } else {
            volume.set(value)
        }
    }

    /// Live update while dragging: independent mode moves only the audio
    /// gain (no publish, no UserDefaults write), so the drag doesn't
    /// re-evaluate the whole player page on every tick; system mode is
    /// already cheap — its StateObject is owned by this control alone.
    private func setLive(_ value: Float) {
        if settings.volumeControlMode == .independent {
            player.setVolumeLive(value)
        } else {
            set(value)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "speaker.fill")
                .font(.system(size: 16))
            GeometryReader { geo in
                let width = geo.size.width
                let level = CGFloat(isDragging ? dragLevel : self.level)
                let trackHeight: CGFloat = 3.5
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(IMusicPlayerPalette.track)
                        .frame(height: trackHeight)
                    Capsule()
                        .fill(Color.white.opacity(0.82))
                        .frame(width: max(trackHeight, width * min(max(level, 0), 1)), height: trackHeight)
                        .transaction { transaction in
                            transaction.animation = nil
                            transaction.disablesAnimations = true
                        }
                }
                .frame(height: trackHeight)
                .animation(.spring(response: 0.26, dampingFraction: 0.82), value: isDragging)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(volumeDragGesture(width: width, level: level))
            }
            .frame(height: 28)
            .onAppear { volume.startTracking() }
            .onDisappear { volume.stopTracking() }
            .onChange(of: isTouching) { touching in
                if !touching, dragStartLevel != nil {
                    // Cancelled drag (onEnded never ran): put the live gain
                    // back to the committed volume so the engine and the
                    // published value agree again.
                    if settings.volumeControlMode == .independent {
                        player.setVolumeLive(level)
                    }
                    dragStartLevel = nil
                }
            }
            .accessibilityElement()
            .accessibilityLabel("音量")
            .accessibilityValue("\(accessibilityPercent)%")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: set(min(level + 0.0625, 1))
                case .decrement: set(max(level - 0.0625, 0))
                @unknown default: break
                }
            }
            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 16))
        }
        .foregroundStyle(Color.white.opacity(0.55))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(settings.volumeControlMode == .independent ? "独立音量" : "系统音量")
    }

    private func volumeDragGesture(width: CGFloat, level: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .updating($isTouching) { _, touching, _ in
                touching = true
            }
            .onChanged { value in
                handleVolumeDragChanged(value, width: width, level: level)
            }
            .onEnded { value in
                handleVolumeDragEnded(value, width: width)
            }
    }

    private func handleVolumeDragChanged(_ value: DragGesture.Value, width: CGFloat, level: CGFloat) {
        guard width > 0 else { return }
        if dragStartLevel == nil {
            guard abs(value.translation.width) >= abs(value.translation.height) else { return }
            dragStartLevel = Float(level)
        }
        dragLevel = draggedLevel(for: value.translation.width, width: width)
        setLive(dragLevel)
    }

    private func handleVolumeDragEnded(_ value: DragGesture.Value, width: CGFloat) {
        if dragStartLevel != nil, width > 0 {
            set(draggedLevel(for: value.translation.width, width: width))
        }
        dragStartLevel = nil
    }

    private func draggedLevel(for translation: CGFloat, width: CGFloat) -> Float {
        let start = dragStartLevel ?? level
        return min(max(start + Float(translation / width), 0), 1)
    }
}

/// System output volume for the custom bar. Writes go through the
/// `MPVolumeView` slider; reads come from `AVAudioSession.outputVolume` KVO
/// and a light poll while the bar is on screen.
///
/// The `MPVolumeView` must stay in a window for its slider to actually
/// change the system volume: taking it back out of the hierarchy after
/// capturing the slider (the old HUD-preserving trick) leaves a slider
/// that accepts setValue/sendActions but moves nothing — the bar
/// dragged and the volume never changed. So the view stays parked
/// off-screen in the key window while the bar is on screen (invisible,
/// blank slider images), and is removed on disappear. Trade-off: iOS
/// suppresses its own volume HUD while a slider-bearing MPVolumeView
/// is in the hierarchy; the custom bar itself shows the level.
@MainActor
private final class IMusicSystemVolume: ObservableObject {
    @Published private(set) var level: Float = AVAudioSession.sharedInstance().outputVolume
    private var observation: NSKeyValueObservation?
    private var pollTask: Task<Void, Never>?
    private var lastLocalSet: TimeInterval = 0
    private var volumeView: MPVolumeView?
    private var slider: UISlider?

    init() {
        observation = AVAudioSession.sharedInstance().observe(\.outputVolume) { [weak self] session, _ in
            let value = session.outputVolume
            Task { @MainActor in self?.receive(value) }
        }
    }

    func set(_ value: Float) {
        ensureSlider()
        guard let slider, volumeView?.window != nil else { return }
        let clamped = min(max(value, 0), 1)
        lastLocalSet = ProcessInfo.processInfo.systemUptime
        level = clamped
        slider.setValue(clamped, animated: false)
        slider.sendActions(for: .valueChanged)
    }

    /// Park the MPVolumeView off-screen in the key window and capture
    /// its slider. The view stays in the window (see type comment);
    /// if it was removed or never added, (re)add it before writing.
    private func ensureSlider() {
        if let view = volumeView, view.window != nil {
            captureSlider(from: view)
            return
        }
        guard let window = Self.keyWindow else { return }
        let view = volumeView ?? MPVolumeView(frame: CGRect(x: -200, y: -200, width: 1, height: 1))
        view.frame = CGRect(x: -200, y: -200, width: 1, height: 1)
        view.showsRouteButton = false
        view.showsVolumeSlider = true
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        volumeView = view
        window.addSubview(view)
        view.layoutIfNeeded()
        captureSlider(from: view)
    }

    private func captureSlider(from view: MPVolumeView) {
        guard slider == nil else { return }
        guard let captured = view.subviews.compactMap({ $0 as? UISlider }).first else { return }
        slider = captured
        let blank = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
        captured.setMinimumTrackImage(blank, for: .normal)
        captured.setMaximumTrackImage(blank, for: .normal)
        captured.setThumbImage(blank, for: .normal)
    }

    private static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
    }

    func startTracking() {
        ensureSlider()
        receive(AVAudioSession.sharedInstance().outputVolume)
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                // Slider creation is asynchronous; retry capture until
                // it appears, and re-park the view if the window changed.
                self.ensureSlider()
                self.receive(AVAudioSession.sharedInstance().outputVolume)
            }
        }
    }

    func stopTracking() {
        pollTask?.cancel()
        pollTask = nil
        volumeView?.removeFromSuperview()
        volumeView = nil
        slider = nil
    }

    private func receive(_ value: Float) {
        guard ProcessInfo.processInfo.systemUptime - lastLocalSet > 0.35,
              abs(value - level) > 0.001 else { return }
        level = value
    }
}


// MARK: - Queue row (iMusic MinimalQueueRow)

struct IMusicMinimalQueueRow: View {
    let track: Track
    let upcomingIndex: Int?
    let isCurrent: Bool
    var darkBackground = false

    @EnvironmentObject private var player: PlayerService

    var body: some View {
        Button {
            guard !isCurrent else { return }
            if let upcomingIndex {
                player.jumpToUpcoming(at: upcomingIndex, matching: track.id)
            } else {
                player.jumpTo(track)
            }
        } label: {
            HStack(spacing: 10) {
                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(96), animated: false)
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(isCurrent ? Theme.accent : (darkBackground ? Color.white : Color.primary))
                        .lineLimit(1)
                    Text(track.artistNames)
                        .font(.system(size: 11))
                        .foregroundStyle(darkBackground ? Color.white.opacity(0.65) : Color.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                if isCurrent {
                    PlayingIndicator(animating: player.isPlaying)
                } else {
                    Text(Formatters.duration(track.duration))
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(darkBackground ? Color.white.opacity(0.55) : Color.secondary.opacity(0.7))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Route picker (iMusic RoutePickerButton)

struct IMusicRoutePickerButton: View {
    var diameter: CGFloat = 40
    var glyphSize: CGFloat = 15
    var request = 0
    var tint: Color = .white.opacity(0.8)
    var background: Color = .white.opacity(0.1)
    /// Bare icon: no outer circle / ring / fill at all (player
    /// page bottom row; same treatment as its neighbours — no
    /// glass sampling layer, no halo shadow).
    var bareIcon = false

    @State private var isAirPlayActive = false
    @State private var isPressed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        IMusicRoutePickerRepresentable(request: request)
            .frame(width: diameter, height: diameter)
            .modifier(RoutePickerSurface(bare: bareIcon,
                                         fill: background))
            // The picker is a UIView, so no ButtonStyle reaches
            // it; mirror the unified press (0.97 + light haptic)
            // with a simultaneous gesture that leaves the
            // picker's own tap untouched.
            .scaleEffect(isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(isPressed ? 0.88 : 1)
            .animation(isPressed ? AppAnimation.pressDown
                                 : AppAnimation.pressRelease,
                       value: isPressed)
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !isPressed {
                            isPressed = true
                            PressHaptics.light()
                        }
                    }
                    .onEnded { _ in isPressed = false }
            )
            .overlay {
                // AVRoutePickerView draws its AirPlay glyph at a fixed
                // regular weight and offers no weight API, so its glyph
                // stays hidden (clear tints — the same trick
                // AnchoredAirPlayPicker uses) and the same `airplayaudio`
                // symbol is drawn here instead. Size stays `glyphSize`
                // (20pt, matching the 20pt symbols on either side per the
                // 1.0.2 size fix).
                // Semibold, not bold, and no shadow: airplayaudio's
                // concentric arcs merge into a white blob at bold
                // weight, and the old radius-2 black shadow glued
                // the arcs together (bottom-row "糊" feedback).
                // Full-strength tint as a bare icon (no outer
                // circle) keeps the arcs separated and high-contrast.
                Image(systemName: "airplayaudio")
                    .font(.system(size: glyphSize, weight: .semibold))
                    .foregroundStyle(isAirPlayActive ? IMusicPlayerPalette.glow : tint)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .help("AirPlay")
            .onAppear(perform: updateRouteState)
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification).receive(on: RunLoop.main)) { _ in
                updateRouteState()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                updateRouteState()
            }
    }

    /// Mirrors the picker's old activeTintColor: accent while an AirPlay
    /// route is the current output, plain tint otherwise.
    private func updateRouteState() {
        isAirPlayActive = AVAudioSession.sharedInstance().currentRoute.outputs
            .contains { $0.portType == .airPlay }
    }
}

private struct RoutePickerSurface: ViewModifier {
    let bare: Bool
    let fill: Color

    @ViewBuilder
    func body(content: Content) -> some View {
        if bare {
            // Bare icon like the flanking bottom-row buttons:
            // no outer circle, zero glass sampling, zero halo
            // shadow. The glyph itself turns glow while AirPlay
            // is the current route.
            content
        } else {
            content.background(fill, in: Circle())
        }
    }
}

private struct IMusicRoutePickerRepresentable: UIViewRepresentable {
    let request: Int

    final class Coordinator {
        var request: Int
        init(request: Int) { self.request = request }
    }

    func makeCoordinator() -> Coordinator { Coordinator(request: request) }

    /// The picker is kept only as the route-presentation mechanism: its own
    /// glyph is hidden (clear tints) and the visible glyph is the semibold SF
    /// Symbol drawn in IMusicRoutePickerButton's overlay. Taps still land
    /// on the picker itself — the overlay does not intercept them — so the
    /// route sheet opens exactly as before.
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.backgroundColor = .clear
        view.tintColor = .clear
        view.activeTintColor = .clear
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {
        guard request != context.coordinator.request else { return }
        context.coordinator.request = request
        DispatchQueue.main.async {
            view.subviews.compactMap { $0 as? UIButton }.first?
                .sendActions(for: .touchUpInside)
        }
    }
}
#endif
