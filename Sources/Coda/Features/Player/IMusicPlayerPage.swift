#if os(iOS)
import AVFoundation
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

/// Transport buttons in the player: a translucent circle swells behind the
/// glyph while pressed and the glyph dips, like the system player.
struct IMusicTransportButtonStyle: ButtonStyle {
    var highlightDiameter: CGFloat = 76

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.86 : 1)
            .background {
                Circle()
                    .fill(.white.opacity(configuration.isPressed ? 0.16 : 0))
                    .frame(width: highlightDiameter, height: highlightDiameter)
                    .scaleEffect(configuration.isPressed ? 1 : 0.6)
            }
            .animation(
                configuration.isPressed ? IMusicPressMotion.down : IMusicPressMotion.release,
                value: configuration.isPressed
            )
    }
}

extension ButtonStyle where Self == IMusicTransportButtonStyle {
    static var imusicPlayerTransport: IMusicTransportButtonStyle { IMusicTransportButtonStyle() }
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
    @AppStorage(PlayerAppearanceKeys.colorTheme)
    private var playerThemeRaw = PlayerColorTheme.classicBlue.rawValue
    private var playerTheme: PlayerColorTheme {
        PlayerColorTheme(rawValue: playerThemeRaw) ?? .classicBlue
    }
    @StateObject private var motionFrameRate = IMusicFrameRateLease()

    let onOpenDestination: (Destination) -> Void
    var onAddToPlaylist: (() -> Void)? = nil
    var onShowComments: (() -> Void)? = nil

    @State private var artworkImage: PlatformImage?
    /// MV shown inline over the poster, keyed to its song by the
    /// MV cache's per-song key (numeric ids repeat across
    /// platforms). Cleared the moment the track changes, so the
    /// poster shows until the new song's MV arrives.
    @State private var inlineMVURL: URL?
    @State private var inlineMVTrackKey: String?

    private var currentMVTrackKey: String? {
        player.currentTrack.flatMap { MVCoverStore.songKey($0) }
            ?? player.currentTrack.map { "id:\($0.id)" }
    }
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
    @ScaledMetric(relativeTo: .largeTitle) private var lyricFontSize: CGFloat = 34
    @State private var skipForwardTrigger = 0
    @State private var skipBackTrigger = 0
    @State private var playPauseTrigger = 0
    @State private var showQueueOnMobile = false
    /// Cover pinch-peek is zoomed: one-finger drag pans the cover instead
    /// of swiping to the next track.
    @State private var coverPeekZoomActive = false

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
        .task(id: player.currentTrack.map { "\($0.id)|\($0.album.picUrl ?? "")" }) {
            await loadArtwork()
        }
        // Two-arg onChange is iOS 17+; this file builds for iOS 16, so the
        // one-arg form (new value) is used here, like the rest of the file.
        .onChange(of: isPlayerMenuOpen) { isOpen in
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

    // MARK: - Backdrop

    private var backdrop: some View {
        artworkBackdrop
            .overlay(playerTheme.backdropWash)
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
            artworkURL: player.currentTrack?.album.picUrl.flatMap(URL.init(string:)),
            isPlaying: player.isPlaying,
            frozen: isPlayerMenuOpen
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
        let trackID = track.id
        var urlString = CoverFallbackResolver.ownCoverURLString(track)
        var cachedImage: PlatformImage?
        if let own = urlString, let url = own.resizedImageURL(1536) {
            cachedImage = await ImageCache.shared.image(for: url)
            guard !Task.isCancelled, player.currentTrack?.id == trackID else { return }
        }
        if cachedImage == nil {
            // No cover on the track, or its cover failed to load:
            // complete it from the same song on another platform.
            urlString = await CoverFallbackResolver.crossPlatformCoverURLString(for: track)
            guard !Task.isCancelled, player.currentTrack?.id == trackID else { return }
            if let found = urlString, let url = found.resizedImageURL(1536) {
                cachedImage = await ImageCache.shared.image(for: url)
                guard !Task.isCancelled, player.currentTrack?.id == trackID else { return }
            }
        }
        guard let urlString, cachedImage != nil else {
            guard !Task.isCancelled, player.currentTrack?.id == trackID else { return }
            setArtwork(nil)
            return
        }
        if let image = cachedImage {
            let prepared = await image.byPreparingForDisplay() ?? image
            guard !Task.isCancelled, player.currentTrack?.id == trackID else { return }
            setArtwork(prepared)
            artworkSourceKey = urlString
        } else {
            guard player.currentTrack?.id == trackID else { return }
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
        let controlsHeight: CGFloat = isShortScreen ? 242 : 292
        let deckVisible = queuePageVisible || !showLyricsOnMobile || lyricsControlsVisible
        let songPageChrome: CGFloat = isShortScreen ? 112 : 120
        let artworkSize = max(0, min(
            size.width - 64,
            size.height - controlsHeight - songPageChrome,
            400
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
                            Spacer(minLength: isShortScreen ? 8 : 14)

                            artworkPlaceholder(size: artworkSize)
                                .padding(.bottom, isShortScreen ? 22 : 40)

                            trackMetaView
                                .modifier(IMusicNowPlayingDismissExclusion())

                            Spacer(minLength: isShortScreen ? 8 : 16)
                        }
                        .padding(.horizontal, 32)
                        .padding(.top, isShortScreen ? 18 : 22)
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
                    .scaleEffect(rect.width > 120 && !player.isPlaying && settings.shrinksPausedArtwork ? 0.74 : 1)
                    .animation(reduceMotion ? nil : (player.isPlaying ? IMusicMotion.artworkPlay : IMusicMotion.artworkPause), value: player.isPlaying)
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
            },
            onDragEnd: {
                trackSwipeOffsetX = 0
                trackSwipeDirection = nil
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
    private static let deckRowSpacing: CGFloat = 4

    private func appleMusicPlaybackControls(height: CGFloat) -> some View {
        let spacious = height > 260
        let playbackControlsHeight: CGFloat = spacious ? 220 : 170

        return ZStack(alignment: .bottom) {
            VStack(spacing: Self.deckRowSpacing) {
                VStack(spacing: 0) {
                    IMusicScrubber(
                        showsRemainingTime: true,
                        isMenuOpen: $isPlayerMenuOpen,
                        onSeek: {
                            guard showLyricsOnMobile else { return }
                            isUserScrolling = false
                            resumeTask?.cancel()
                            resumeTask = nil
                        }
                    )
                    .frame(height: 64)

                    Spacer(minLength: spacious ? 10 : 0)

                    primaryTransportControls
                        .frame(height: spacious ? 80 : 64)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier(
                            showLyricsOnMobile ? "lyricsTransportControls" : "nowPlayingTransportControls"
                        )

                    Spacer(minLength: spacious ? 24 : 0)

                    if settings.volumeControlMode != .hidden {
                        IMusicVolumeControl()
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
                    .frame(height: Self.deckAccessoryHeight)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("nowPlayingAccessoryControls")
            }
            .padding(.vertical, Self.deckVerticalPadding)
            .frame(maxWidth: 460)
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity)
            .frame(height: height, alignment: .bottom)
        }
        .frame(height: height, alignment: .bottom)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("nowPlayingBottomControls")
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
                                    .font(.system(size: 20, weight: .medium))
                                    .frame(width: 44, height: 44)
                                    .background(
                                        .white.opacity(
                                            !hasLyricTranslation ? 0.12
                                            : settings.showLyricsTranslation
                                                ? 0.38 : 0.2),
                                        in: Circle())
                                    .opacity(hasLyricTranslation ? 1 : 0.55)
                            }
                            .buttonStyle(.plain)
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
                                    .font(.system(size: 20, weight: .medium))
                                    .frame(width: 44, height: 44)
                                    .background(
                                        .white.opacity(
                                            lyricPiP.isActive
                                            || lyricPiP.isStarting
                                            ? 0.38 : 0.2),
                                        in: Circle())
                                    .opacity(LyricPiPController.isSupported
                                             ? 1 : 0.35)
                            }
                            .buttonStyle(.plain)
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

    // MARK: - Accessory + transport

    private var songPageAccessoryControls: some View {
        HStack(spacing: 0) {
            Button {
                setLyricsPage(queuePageVisible || !showLyricsOnMobile)
            } label: {
                accessoryGlyph(showLyricsOnMobile && !queuePageVisible ? "quote.bubble.fill" : "quote.bubble",
                               isActive: showLyricsOnMobile && !queuePageVisible)
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(showLyricsOnMobile && !queuePageVisible ? "返回歌曲页" : "显示同步歌词")
            .accessibilityAddTraits(showLyricsOnMobile && !queuePageVisible ? .isSelected : [])
            .accessibilityIdentifier("showSynchronizedLyrics")

            IMusicRoutePickerButton(diameter: 44, glyphSize: 20, background: .clear)
                .frame(maxWidth: .infinity)

            Button {
                pageRevision &+= 1
                lyricsControlsTask?.cancel()
                lyricsControlsVisible = true
                motionFrameRate.request()
                withAnimation(pageAnimation) { showQueueOnMobile.toggle() }
                if !showQueueOnMobile, showLyricsOnMobile { scheduleLyricsControlsAutoHide() }
            } label: {
                accessoryGlyph("list.bullet", isActive: showQueueOnMobile)
            }
            .buttonStyle(.pressable)
            .accessibilityLabel("播放队列")
            .accessibilityIdentifier("showPlaybackQueue")

            // MV entry last in the bottom row, beside lyrics /
            // route / queue, same glyph style (2026-12-27).
            if settings.mvCoverEnabled {
                OfficialMVEntryButton(
                    track: player.currentTrack,
                    inlineURL: Binding(
                        get: { inlineMVTrackKey != nil
                               && inlineMVTrackKey == currentMVTrackKey
                               ? inlineMVURL : nil },
                        set: { inlineMVURL = $0
                               inlineMVTrackKey = $0 == nil ? nil
                                   : currentMVTrackKey }),
                    compact: true,
                    secondary: playerTheme.secondary)
                .accessibilityIdentifier("toggleOfficialMV")
            }
        }
        .frame(maxWidth: 360)
    }

    private func accessoryGlyph(_ systemName: String, isActive: Bool) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 20, weight: .medium))
            .foregroundStyle(isActive ? Color.white : playerTheme.secondary.opacity(0.92))
            .frame(width: 44, height: 44)
            .background {
                if isActive {
                    Circle().fill(playerTheme.gradient)
                        .shadow(color: playerTheme.accent.opacity(0.55), radius: 10)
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

    private var primaryTransportControls: some View {
        HStack(spacing: 0) {
            Button {
                skipBackTrigger += 1
                IMusicHaptics.lightImpact()
                if player.isFMMode { player.fmTrash() } else { player.previous() }
            } label: {
                Image(systemName: player.isFMMode ? "hand.thumbsdown.fill" : "backward.fill")
                    .font(.system(size: player.isFMMode ? 26 : 32, weight: .regular))
                    .modifier(PlayerSymbolBounce(trigger: reduceMotion ? 0 : skipBackTrigger))
                    .frame(width: 72, height: 64)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(player.isFMMode ? "不喜欢" : "上一首")

            playPauseButton
                .frame(maxWidth: .infinity)

            Button {
                skipForwardTrigger += 1
                IMusicHaptics.lightImpact()
                player.next()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 32, weight: .regular))
                    .modifier(PlayerSymbolBounce(trigger: reduceMotion ? 0 : skipForwardTrigger))
                    .frame(width: 72, height: 64)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("下一首")
        }
        .foregroundStyle(playerTheme.gradient)
        .shadow(color: playerTheme.accent.opacity(0.45), radius: 12)
        .buttonStyle(.imusicPlayerTransport)
        .frame(maxWidth: 360)
        .frame(maxWidth: .infinity)
    }

    private var playPauseButton: some View {
        Button {
            playPauseTrigger += 1
            IMusicHaptics.lightImpact()
            player.togglePlayPause()
        } label: {
            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(.white)
                .frame(width: 64, height: 64)
                .background(Circle().fill(playerTheme.gradient)
                    .shadow(color: playerTheme.accent.opacity(0.65), radius: 16))
                .modifier(PlayerSymbolTransition(symbol: player.isPlaying ? "pause.fill" : "play.fill"))
                .animation(reduceMotion ? nil : IMusicPressMotion.release, value: player.isPlaying)
                .frame(width: 72, height: 72)
                .contentShape(Rectangle())
        }
        .buttonStyle(IMusicTransportButtonStyle(highlightDiameter: 84))
        .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
        .accessibilityIdentifier("nowPlayingPlayPause")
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
                    Text(player.currentTrack?.artistNames ?? "")
                        .font(compact ? Font.subheadline : Font.title3)
                        .foregroundStyle(.white.opacity(0.62))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityLabel("歌手：\(player.currentTrack?.artistNames ?? "")")
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let track = player.currentTrack {
                    // Add to playlist lives in the "…" menu now: the menu
                    // item calls back here and opens the existing
                    // AddToPlaylistSheet (same picker as the panel and track
                    // lists). The onAddToPlaylist callback is NOT used here:
                    // it toggles NowPlayingView's playlist panel, which is
                    // only rendered in Coda's own layouts, not this page.
                    let liked = account.likedTrackIDs.contains(track.id)
                    Button {
                        Task { await account.toggleLike(trackID: track.id) }
                    } label: {
                        Image(systemName: liked ? "star.fill" : "star")
                            .font(.system(size: compact ? 15 : 20, weight: .semibold))
                            .foregroundStyle(liked ? playerTheme.accent : .white.opacity(0.9))
                            .modifier(PlayerSymbolTransition(symbol: liked ? "star.fill" : "star"))
                            .modifier(PlayerSymbolBounce(trigger: liked ? 1 : 0))
                            .frame(width: compact ? 30 : 34, height: compact ? 30 : 34)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel(liked ? "取消收藏" : "收藏")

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
        Text(title)
            .font(compact ? Font.headline : Font.title3.weight(.semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(width: width, alignment: .leading)
            .accessibilityHidden(hidden)
            .accessibilityAddTraits(hidden ? [] : .isHeader)
    }

    // MARK: - Artwork

    private func artworkView(
        size: CGFloat,
        identifier: String = "nowPlayingArtworkImage",
        anchorsCollapse: Bool = false
    ) -> some View {
        let cornerRadius = min(20, max(8, size * 0.06))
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
                        motionEnabled: settings.motionCoverEnabled,
                        mvEnabled: settings.mvCoverEnabled,
                        lyricEnabled: false
                    )
                }
            }
            .overlay {
                // Inline MV replaces the poster in place (same
                // size/corner radius, inside the skin card),
                // picture-only; the song stays the only sound.
                if size > 120, let inlineMVURL,
                   inlineMVTrackKey != nil,
                   inlineMVTrackKey == currentMVTrackKey {
                    InlineMVCoverView(url: inlineMVURL,
                                      track: player.currentTrack,
                                      isPlaying: player.isPlaying)
                }
            }
            .onChange(of: currentMVTrackKey) { _ in
                // Skip: old MV off, poster back, until the new
                // song's MV is fetched and auto-plays. The key
                // check keeps a cached new MV that the entry
                // button already installed in the same update.
                if inlineMVTrackKey != currentMVTrackKey {
                    inlineMVURL = nil
                    inlineMVTrackKey = nil
                }
            }
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            // Shadow on a static background shape, not on the artwork
            // stack: with a dynamic-cover video inside, .shadow on the
            // stack forces an offscreen shadow pass every video frame.
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.black.opacity(0.01))
                    .shadow(color: .black.opacity(size > 120 ? 0.32 : 0.2),
                            radius: size > 120 ? 22 : 6, y: size > 120 ? 12 : 3)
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
            accent: playerTheme.accent,
            size: size
        )
        let peekable = skinned.modifier(CoverPeekModifier(
            size: size, trackID: player.currentTrack?.id,
            onZoomActiveChange: { coverPeekZoomActive = $0 }))
        if anchorsCollapse {
            return AnyView(peekable
                .modifier(IMusicNowPlayingArtwork(image: artworkImage, cornerRadius: cornerRadius))
                .modifier(IMusicNowPlayingDismissRequest()))
        } else {
            return AnyView(peekable.modifier(IMusicNowPlayingDismissRequest()))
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
                    .onChange(of: player.currentTrack?.id) { _ in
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
    /// back by the same amount, so glows, ground pools and bar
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
    /// over all ten: same x (`width * chorusFraction`) and same
    /// 24pt track height everywhere, only the glyph changes. The
    /// owning scrubber keeps the invisible 28pt tap target.
    @ViewBuilder
    private func chorusMarker(values: [Double]) -> some View {
        if let chorusFraction {
            let x = width * min(max(chorusFraction, 0), 1)
            let style = settings.progressBarStyle
            Group {
                switch style {
                case .mirroredGradient:
                    // Split mirror tick: gradient bar, white core.
                    ZStack {
                        Capsule()
                            .fill(LinearGradient(
                                colors: [gradientColor(Self.bluePurplePink, 0),
                                         gradientColor(Self.bluePurplePink, 1)],
                                startPoint: .top, endPoint: .bottom))
                            .frame(width: 5.6, height: 33.6)
                        Capsule().fill(.white.opacity(0.80))
                            .frame(width: 2.0, height: 25.2)
                    }
                    .shadow(color: gradientColor(Self.bluePurplePink, 0.5)
                        .opacity(0.42), radius: 9)
                    .scaleEffect(0.82)
                    .offset(x: x - 2.8, y: -4.8)
                case .dotMatrix:
                    // One enlarged column of the matrix itself.
                    VStack(spacing: 1.2) {
                        ForEach(0..<5, id: \.self) { row in
                            Circle()
                                .fill(gradientColor(
                                    Self.cyanPurple,
                                    Double(row) / 4))
                                .frame(width: row == 2 ? 5 : 3.4,
                                       height: row == 2 ? 5 : 3.4)
                        }
                    }
                    .frame(width: 16.8, height: 33.6)
                    .shadow(color: gradientColor(Self.cyanPurple, 0.5)
                        .opacity(0.42), radius: 9)
                    .scaleEffect(0.82)
                    .offset(x: x - 8.4, y: -4.8)
                case .flowingRibbon:
                    // A droplet riding the ribbon curve.
                    let y = curveY(values: values, amplitude: 9,
                                   at: chorusFraction)
                    ZStack {
                        Path { path in
                            path.move(to: CGPoint(x: 5, y: 0))
                            path.addQuadCurve(
                                to: CGPoint(x: 9.4, y: 7),
                                control: CGPoint(x: 9.4, y: 3.4))
                            path.addArc(
                                center: CGPoint(x: 5, y: 7),
                                radius: 4.4, startAngle: .degrees(0),
                                endAngle: .degrees(180), clockwise: false)
                            path.addQuadCurve(
                                to: CGPoint(x: 5, y: 0),
                                control: CGPoint(x: 0.6, y: 3.4))
                            path.closeSubpath()
                        }
                        .fill(LinearGradient(
                            colors: [.white,
                                     gradientColor(Self.blueCyan, 1)],
                            startPoint: .top, endPoint: .bottom))
                        Circle().fill(.white.opacity(0.9))
                            .frame(width: 3.4, height: 3.4)
                            .offset(x: -1.4, y: 1.8)
                    }
                    .frame(width: 14.0, height: 16.8)
                    .shadow(color: gradientColor(Self.blueCyan, 1)
                        .opacity(0.42), radius: 9)
                    .scaleEffect(0.82)
                    .offset(x: x - 7.0, y: y - 11)
                case .auroraGlass:
                    // Aurora orb with a soft halo.
                    ZStack {
                        Circle()
                            .fill(gradientColor(Self.aurora, 0.5)
                                .opacity(0.45))
                            .frame(width: 28.0, height: 28.0).blur(radius: 5)
                        Circle()
                            .fill(LinearGradient(
                                colors: [gradientColor(Self.aurora, 0),
                                         gradientColor(Self.aurora, 1)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing))
                            .frame(width: 12.6, height: 12.6)
                        Circle().fill(.white.opacity(0.85))
                            .frame(width: 4.2, height: 4.2)
                            .offset(x: -1.6, y: -1.6)
                    }
                    .frame(width: 28.0, height: 33.6)
                    .scaleEffect(0.82)
                    .offset(x: x - 14.0, y: -4.8)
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
                case .stardust:
                    // Four-point sparkle among the stars.
                    Path { path in
                        path.move(to: CGPoint(x: 7, y: 0))
                        path.addQuadCurve(to: CGPoint(x: 14, y: 7),
                                          control: CGPoint(x: 8.6, y: 5.4))
                        path.addQuadCurve(to: CGPoint(x: 7, y: 14),
                                          control: CGPoint(x: 8.6, y: 8.6))
                        path.addQuadCurve(to: CGPoint(x: 0, y: 7),
                                          control: CGPoint(x: 5.4, y: 8.6))
                        path.addQuadCurve(to: CGPoint(x: 7, y: 0),
                                          control: CGPoint(x: 5.4, y: 5.4))
                        path.closeSubpath()
                    }
                    .fill(.white.opacity(0.80))
                    .frame(width: 19.6, height: 19.6)
                    .shadow(color: .white.opacity(0.42), radius: 9)
                    .scaleEffect(0.82)
                    .offset(x: x - 9.8, y: 2.2)
                case .neonTrack:
                    // Neon light slit bridging the twin rails.
                    ZStack {
                        Capsule()
                            .fill(gradientColor(Self.neon, 0.5)
                                .opacity(0.55))
                            .frame(width: 12.6, height: 30.8).blur(radius: 4)
                        Capsule()
                            .fill(LinearGradient(
                                colors: [gradientColor(Self.neon, 0),
                                         gradientColor(Self.neon, 1)],
                                startPoint: .top, endPoint: .bottom))
                            .frame(width: 4.8, height: 28.0)
                        Capsule().fill(.white.opacity(0.80))
                            .frame(width: 1.7, height: 21.0)
                    }
                    .frame(width: 16.8, height: 33.6)
                    .scaleEffect(0.82)
                    .offset(x: x - 8.4, y: -4.8)
                case .inkGold:
                    // Gold seal stamped on the ridge.
                    let y = curveY(values: values, amplitude: 9,
                                   at: chorusFraction)
                    ZStack {
                        RoundedRectangle(cornerRadius: 2.5,
                                         style: .continuous)
                            .fill(gradientColor(Self.champagne, 0.5))
                            .frame(width: 14.0, height: 14.0)
                        RoundedRectangle(cornerRadius: 2.5,
                                         style: .continuous)
                            .stroke(.white.opacity(0.32), lineWidth: 0.8)
                            .frame(width: 14.0, height: 14.0)
                        Circle().fill(.white.opacity(0.9))
                            .frame(width: 3.6, height: 3.6)
                    }
                    .rotationEffect(.degrees(45))
                    .shadow(color: gradientColor(Self.champagne, 0.5)
                        .opacity(0.42), radius: 9)
                    .scaleEffect(0.82)
                    .offset(x: x - 7.0, y: y - 5)
                case .icePrism:
                    // One oversized cut diamond.
                    ZStack {
                        Path { path in
                            path.move(to: CGPoint(x: 6, y: 0))
                            path.addLine(to: CGPoint(x: 12, y: 11))
                            path.addLine(to: CGPoint(x: 6, y: 22))
                            path.addLine(to: CGPoint(x: 0, y: 11))
                            path.closeSubpath()
                        }
                        .fill(LinearGradient(
                            colors: [gradientColor(Self.prism, 0),
                                     gradientColor(Self.prism, 1)],
                            startPoint: .top, endPoint: .bottom))
                        Path { path in
                            path.move(to: CGPoint(x: 6, y: 0))
                            path.addLine(to: CGPoint(x: 12, y: 11))
                            path.addLine(to: CGPoint(x: 6, y: 11))
                            path.closeSubpath()
                        }
                        .fill(.white.opacity(0.55))
                    }
                    .frame(width: 16.8, height: 30.8)
                    .shadow(color: gradientColor(Self.prism, 0.5)
                        .opacity(0.42), radius: 9)
                    .scaleEffect(0.82)
                    .offset(x: x - 8.4, y: -3.4)
                case .rainbowMarquee:
                    // Spectrum pearl bubble inside the glass tube.
                    ZStack {
                        Circle()
                            .stroke(LinearGradient(
                                colors: [Color(hue: 0.0, saturation: 0.52,
                                               brightness: 0.9),
                                         Color(hue: 0.33, saturation: 0.52,
                                               brightness: 0.9),
                                         Color(hue: 0.66, saturation: 0.52,
                                               brightness: 0.9),
                                         Color(hue: 0.85, saturation: 0.52,
                                               brightness: 0.9)],
                                startPoint: .leading, endPoint: .trailing),
                                lineWidth: 1.3)
                            .frame(width: 16.8, height: 16.8)
                        Circle().fill(.white.opacity(0.92))
                            .frame(width: 5.6, height: 5.6)
                        Circle().fill(.white.opacity(0.9))
                            .frame(width: 2.8, height: 2.8)
                            .offset(x: -2.6, y: -2.6)
                    }
                    .shadow(color: .white.opacity(0.38), radius: 9)
                    .scaleEffect(0.82)
                    .offset(x: x - 9.1, y: 2.9)
                case .sunMoonStars:
                    // Eclipse glyph: gold sun ring with a silver
                    // crescent moon crossing it — 日月同辉.
                    ZStack {
                        Circle()
                            .stroke(LinearGradient(
                                colors: [.white,
                                         Color(red: 1.0, green: 0.72,
                                               blue: 0.28),
                                         Color(red: 0.92, green: 0.48,
                                               blue: 0.14)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing),
                                    lineWidth: 1.3)
                            .frame(width: 16.8, height: 16.8)
                        Circle()
                            .fill(LinearGradient(
                                colors: [.white,
                                         Color(red: 0.78, green: 0.84,
                                               blue: 0.95)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing))
                            .frame(width: 10.6, height: 10.6)
                            .offset(x: 2.4, y: -1.1)
                            .mask {
                                Circle().frame(width: 11.9, height: 11.9)
                                    .offset(x: 2.6, y: -1.2)
                                    .overlay {
                                        Circle()
                                            .frame(width: 7.6,
                                                   height: 7.6)
                                            .offset(x: 5.4, y: -2.4)
                                            .blendMode(.destinationOut)
                                    }
                            }
                        Circle().fill(.white.opacity(0.80))
                            .frame(width: 3.1, height: 3.1)
                            .offset(x: -3.4, y: 3.6)
                    }
                    .frame(width: 22.4, height: 33.6)
                    .shadow(color: Color(red: 1.0, green: 0.72,
                                         blue: 0.28).opacity(0.9),
                            radius: 5)
                    .scaleEffect(0.82)
                    .offset(x: x - 11.2, y: -4.8)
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
                        case .mirroredGradient:
                            // Mirror shockwave: twin gradient rings
                            // plus bars bursting up and down.
                            burstRing(x: x, y: 12, phase: phase,
                                      color: gradientColor(
                                        Self.bluePurplePink, 0.5))
                            burstRing(x: x, y: 12, phase: phase,
                                      color: .white, maxDiameter: 42,
                                      lineWidth: 1.4, delay: 0.18)
                            burstParticles(
                                x: x, y: 12, phase: phase, count: 12,
                                color: gradientColor(
                                    Self.bluePurplePink, 0.5), kind: 0)
                        case .dotMatrix:
                            // Dot rings expanding out of the matrix.
                            burstRing(x: x, y: 12, phase: phase,
                                      color: gradientColor(
                                        Self.cyanPurple, 0.5),
                                      lineWidth: 1.4)
                            burstParticles(
                                x: x, y: 12, phase: phase, count: 16,
                                color: gradientColor(
                                    Self.cyanPurple, 0.5), kind: 1)
                            burstParticles(
                                x: x, y: 12, phase: max(phase - 0.22, 0),
                                count: 10, color: .white, kind: 1)
                        case .flowingRibbon:
                            // Droplet splash + ripple on the ribbon.
                            let y = curveY(values: values, amplitude: 9,
                                           at: chorusFraction)
                            burstRing(x: x, y: y, phase: phase,
                                      color: gradientColor(
                                        Self.blueCyan, 1))
                            burstParticles(
                                x: x, y: y, phase: phase, count: 12,
                                color: gradientColor(Self.blueCyan, 1),
                                kind: 1, rise: 7)
                        case .auroraGlass:
                            // Aurora halo blooming open.
                            burstRing(x: x, y: 12, phase: phase,
                                      color: gradientColor(Self.aurora, 0),
                                      maxDiameter: 70, lineWidth: 5)
                            burstRing(x: x, y: 12, phase: phase,
                                      color: gradientColor(Self.aurora, 1),
                                      maxDiameter: 52, lineWidth: 3.4,
                                      delay: 0.16)
                            burstParticles(
                                x: x, y: 12, phase: phase, count: 10,
                                color: .white, kind: 1, rise: 5)
                        case .gildedLine:
                            // Gold bead flashes, sparks along the line.
                            burstRing(x: x, y: 12, phase: phase,
                                      color: gradientColor(
                                        Self.champagne, 0.5))
                            burstParticles(
                                x: x, y: 12, phase: phase, count: 12,
                                color: gradientColor(
                                    Self.champagne, 0.5), kind: 0)
                        case .stardust:
                            // Starburst among the stars.
                            burstRing(x: x, y: 12, phase: phase,
                                      color: .white, lineWidth: 1.2)
                            burstParticles(
                                x: x, y: 12, phase: phase, count: 14,
                                color: .white, kind: 0)
                            burstParticles(
                                x: x, y: 12, phase: max(phase - 0.2, 0),
                                count: 8, color: .white, kind: 1)
                        case .neonTrack:
                            // Twin-rail pulse: pink and cyan rings
                            // plus neon sparks.
                            burstRing(x: x, y: 12, phase: phase,
                                      color: gradientColor(Self.neon, 0),
                                      maxDiameter: 66, lineWidth: 2.6)
                            burstRing(x: x, y: 12, phase: phase,
                                      color: gradientColor(Self.neon, 1),
                                      maxDiameter: 48, lineWidth: 2.2,
                                      delay: 0.15)
                            burstParticles(
                                x: x, y: 12, phase: phase, count: 12,
                                color: gradientColor(Self.neon, 0.5),
                                kind: 0)
                        case .inkGold:
                            // Gold seal stamp ripple + gold dust.
                            let y = curveY(values: values, amplitude: 9,
                                           at: chorusFraction)
                            burstRing(x: x, y: y, phase: phase,
                                      color: gradientColor(
                                        Self.champagne, 0.5))
                            burstParticles(
                                x: x, y: y, phase: phase, count: 12,
                                color: gradientColor(
                                    Self.champagne, 0.5), kind: 1,
                                rise: 4)
                        case .icePrism:
                            // Crystal shards flying off the diamond.
                            burstRing(x: x, y: 12, phase: phase,
                                      color: gradientColor(Self.prism, 0.5))
                            burstParticles(
                                x: x, y: 12, phase: phase, count: 10,
                                color: gradientColor(Self.prism, 0.5),
                                kind: 2)
                        case .rainbowMarquee:
                            // Spectrum bubble burst out of the tube.
                            burstRing(
                                x: x, y: 12, phase: phase,
                                color: Color(hue: 0.83, saturation: 0.52,
                                             brightness: 0.92),
                                maxDiameter: 66, lineWidth: 2.6)
                            burstRing(
                                x: x, y: 12, phase: phase,
                                color: Color(hue: 0.36, saturation: 0.52,
                                             brightness: 0.92),
                                maxDiameter: 46, lineWidth: 2.2,
                                delay: 0.16)
                            burstParticles(
                                x: x, y: 12, phase: phase, count: 12,
                                color: .white, kind: 3, rise: 8)
                        case .sunMoonStars:
                            // 日月同辉迸发：金色日冕环与银色月华环
                            // 交错扩散，金火花与星尘齐飞。
                            burstRing(
                                x: x, y: 12, phase: phase,
                                color: Color(red: 1.0, green: 0.72,
                                             blue: 0.28),
                                maxDiameter: 70, lineWidth: 2.8)
                            burstRing(
                                x: x, y: 12, phase: phase,
                                color: Color(red: 0.82, green: 0.88,
                                             blue: 1.0),
                                maxDiameter: 50, lineWidth: 2.0,
                                delay: 0.16)
                            burstParticles(
                                x: x, y: 12, phase: phase, count: 12,
                                color: Color(red: 1.0, green: 0.78,
                                             blue: 0.36), kind: 0)
                            burstParticles(
                                x: x, y: 12,
                                phase: max(phase - 0.2, 0), count: 10,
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

    // MARK: - 十一版质感重做（高级感 + 特效拉满）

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

    /// No backdrop stage, no dark band, no capsule outline:
    /// only light the material itself spills into the page —
    /// a wide, heavily blurred wash in the style's glow
    /// colour plus a soft ground-contact pool under the
    /// played length. Both are ellipses (never rectangles,
    /// so no straight edge anywhere), both are faint, and
    /// both now fade inside the canvas bleed instead of
    /// being cut at the 24pt track bounds, so the bar sits
    /// IN the background light rather than on a strip of it.
    /// (`top`/`bottom`/`tube` are retained only so the ten
    /// call sites keep naming their old stage colours.)
    private func drawBackdrop(_ context: GraphicsContext,
                              top: Color, bottom: Color,
                              glow: Color, energy: Double,
                              tube: Bool = false)
        -> GraphicsContext {
        _ = (top, bottom, tube)
        var ctx = context
        var wash = ctx
        wash.addFilter(.blur(radius: 9))
        wash.fill(Path(ellipseIn: CGRect(
                    x: width * 0.03, y: 12 - 16,
                    width: width * 0.94, height: 32)),
                  with: .color(glow.opacity(0.07 + energy * 0.06)))
        var pool = ctx
        pool.addFilter(.blur(radius: 5))
        pool.fill(Path(ellipseIn: CGRect(
                    x: -4, y: 14.5,
                    width: max(headX, 12) + 8, height: 11)),
                  with: .color(glow.opacity(0.12 + energy * 0.10)))
        return ctx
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
                        width: canvasBleedX + 7,
                        height: 24 + canvasBleedY * 2)),
                  with: .linearGradient(
                        Gradient(colors: [.black, .clear]),
                        startPoint: CGPoint(x: -canvasBleedX, y: 0),
                        endPoint: CGPoint(x: 7, y: 0)))
        var right = ctx
        right.blendMode = .destinationOut
        right.fill(Path(CGRect(
                        x: width - 7, y: -canvasBleedY,
                        width: canvasBleedX + 7,
                        height: 24 + canvasBleedY * 2)),
                   with: .linearGradient(
                        Gradient(colors: [.clear, .black]),
                        startPoint: CGPoint(x: width - 7, y: 0),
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

    /// 版本一 镜影流光：水晶镜像柱阵——上柱实、下柱倒影
    /// 渐隐，柱尖星光，中央激光线，进度头是棱镜光刃，
    /// 光尘漂移、玻璃扫光。蓝→紫→粉宝石渐变。
    private func mirroredGradient(values: [Double]) -> some View {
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
                top: Color(red: 0.05, green: 0.05, blue: 0.14),
                bottom: Color(red: 0.02, green: 0.02, blue: 0.07),
                glow: Color(red: 0.45, green: 0.30, blue: 0.95),
                energy: energy)
            ambientParticles(ctx, count: 26, clock: clock,
                             color: Color(red: 0.75, green: 0.70,
                                          blue: 1.0),
                             alpha: 0.5, rise: 1.2)
            let slot = width / CGFloat(max(count, 1))
            let barW = min(3.4, slot * 0.60)
            for index in 0..<count {
                let u = slotFraction(index, count)
                let half = min(10.6, max(2.2, CGFloat(values[index])
                                         * (isDragging ? 10 : 8.8)))
                let x = slotCenter(index, count) - barW / 2
                let isPlayed = played(index, count)
                let base = gradientColor(Self.bluePurplePink, u)
                if isPlayed {
                    var bloom = ctx
                    bloom.addFilter(.blur(radius: 2.2 + energy * 1.6))
                    bloom.fill(Path(roundedRect: CGRect(
                                  x: x, y: 11 - half,
                                  width: barW, height: half * 2),
                                    cornerRadius: barW / 2),
                               with: .color(base.opacity(
                                   0.35 + energy * 0.25)))
                }
                // Upper crystal bar with a lit top edge.
                ctx.fill(Path(roundedRect: CGRect(
                            x: x, y: 11 - half,
                            width: barW, height: half),
                              cornerRadius: barW / 2),
                         with: .linearGradient(
                            Gradient(colors: [
                                .white.opacity(isPlayed ? 0.95 : 0.25),
                                base.opacity(isPlayed ? 1 : 0.30)]),
                            startPoint: CGPoint(x: x, y: 11 - half),
                            endPoint: CGPoint(x: x, y: 11)))
                // Reflection below, fading into the mirror floor.
                ctx.fill(Path(roundedRect: CGRect(
                            x: x, y: 13,
                            width: barW, height: half),
                              cornerRadius: barW / 2),
                         with: .linearGradient(
                            Gradient(colors: [
                                base.opacity(isPlayed ? 0.55 : 0.16),
                                base.opacity(0.02)]),
                            startPoint: CGPoint(x: x, y: 13),
                            endPoint: CGPoint(x: x, y: 13 + half)))
                if isPlayed && half > 8.6 && index % 5 == 2 {
                    sparkle(ctx,
                            center: CGPoint(
                                x: slotCenter(index, count),
                                y: 11 - half),
                            arm: 2.6 + CGFloat(energy) * 1.6,
                            color: .white, alpha: 0.75)
                }
            }
            // Centre laser line the mirror hangs on.
            ctx.fill(Path(CGRect(x: 0, y: 11.55, width: width,
                                 height: 0.9)),
                     with: .linearGradient(
                        Gradient(colors: [
                            Color(red: 0.30, green: 0.55, blue: 1)
                                .opacity(0.15),
                            .white.opacity(0.75),
                            Color(red: 1, green: 0.40, blue: 0.65)
                                .opacity(0.15)]),
                        startPoint: .zero,
                        endPoint: CGPoint(x: width, y: 0)))
            // Prism blade head with halo and flare.
            glowBlob(ctx, center: CGPoint(x: headX, y: 12),
                     radius: 13 + CGFloat(energy) * 5,
                     color: gradientColor(Self.bluePurplePink,
                                          progress),
                     alpha: 0.42 + energy * 0.25)
            var blade = Path()
            blade.move(to: CGPoint(x: headX, y: 0.8))
            blade.addLine(to: CGPoint(x: headX + 2.6, y: 12))
            blade.addLine(to: CGPoint(x: headX, y: 23.2))
            blade.addLine(to: CGPoint(x: headX - 2.6, y: 12))
            blade.closeSubpath()
            ctx.fill(blade, with: .linearGradient(
                Gradient(colors: [.white,
                                  gradientColor(
                                    Self.bluePurplePink, progress)]),
                startPoint: CGPoint(x: headX, y: 0),
                endPoint: CGPoint(x: headX, y: 24)))
            sparkle(ctx, center: CGPoint(x: headX, y: 12),
                    arm: 6 + CGFloat(energy) * 3,
                    color: .white, alpha: 0.9)
        }
        .frame(width: width + canvasBleedX * 2,
               height: 24 + canvasBleedY * 2)
        .offset(x: -canvasBleedX, y: -canvasBleedY)
        chorusMarker(values: values)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
    }

    /// 版本二 繁星点阵：深空 LED 星阵——未亮的点是暗星，
    /// 点亮的点带辉光晕开，峰值点迸出四芒星，扫描光波
    /// 随节拍横扫，进度头是轨道光环。
    private func dotMatrix(values: [Double]) -> some View {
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
                top: Color(red: 0.03, green: 0.05, blue: 0.12),
                bottom: Color(red: 0.01, green: 0.02, blue: 0.06),
                glow: Color(red: 0.25, green: 0.65, blue: 0.95),
                energy: energy)
            ambientParticles(ctx, count: 20, clock: clock,
                             color: .white, alpha: 0.35, rise: 0.8)
            // Scanning light wave travelling with the beat.
            if !reduceMotion {
                let waveU = (clock * 0.09)
                    .truncatingRemainder(dividingBy: 1.3) - 0.15
                glowBlob(ctx,
                         center: CGPoint(x: width * waveU, y: 12),
                         radius: 26,
                         color: Color(red: 0.35, green: 0.75,
                                      blue: 1),
                         alpha: 0.10 + energy * 0.08)
            }
            let rows = 5
            for index in 0..<count {
                let u = slotFraction(index, count)
                let lit = Int((min(values[index], 1.2) / 1.2
                               * Double(rows)).rounded())
                let isPlayed = played(index, count)
                for row in 0..<rows {
                    let on = (rows - 1 - row) < lit
                    let cx = slotCenter(index, count)
                    let cy = 2.4 + CGFloat(row) * 4.8
                    if on {
                        let color = gradientColor(Self.cyanPurple, u)
                        if isPlayed {
                            glowBlob(ctx,
                                     center: CGPoint(x: cx, y: cy),
                                     radius: 4.6 + CGFloat(energy) * 1.8,
                                     color: color,
                                     alpha: 0.38 + energy * 0.22)
                        }
                        let r: CGFloat = row == rows - lit
                            ? 2.15 : 1.8
                        ctx.fill(Path(ellipseIn: CGRect(
                                    x: cx - r, y: cy - r,
                                    width: r * 2, height: r * 2)),
                                 with: .radialGradient(
                                    Gradient(colors: [
                                        .white,
                                        color.opacity(
                                            isPlayed ? 1 : 0.38)]),
                                    center: CGPoint(x: cx - 0.6,
                                                    y: cy - 0.6),
                                    startRadius: 0, endRadius: r * 1.5))
                        if isPlayed && row == rows - lit
                            && lit >= 4 && index % 4 == 1 {
                            sparkle(ctx,
                                    center: CGPoint(x: cx, y: cy),
                                    arm: 3.4 + CGFloat(energy) * 1.8,
                                    color: color, alpha: 0.85)
                        }
                    } else {
                        ctx.fill(Path(ellipseIn: CGRect(
                                    x: cx - 1.1, y: cy - 1.1,
                                    width: 2.2, height: 2.2)),
                                 with: .color(.white.opacity(0.10)))
                    }
                }
            }
            // 星座连线：已播峰值点连成一条发光波浪线。
            if progress > 0.02 {
                var link = Path()
                let steps = 48
                for i in 0...steps {
                    let u = progress * Double(i) / Double(steps)
                    let y = 12 - (levelAt(values, u) - 0.42)
                        * 13 * (0.75 + energy * 0.45)
                    let pt = CGPoint(x: width * u,
                                     y: min(max(y, 2), 22))
                    if i == 0 { link.move(to: pt) }
                    else { link.addLine(to: pt) }
                }
                ctx.stroke(link,
                           with: .color(Color(red: 0.75, green: 0.82,
                                              blue: 1)
                               .opacity(0.35 + energy * 0.30)),
                           style: StrokeStyle(lineWidth: 0.8,
                                              lineCap: .round))
            }
            // Orbit-ring head.
            glowBlob(ctx, center: CGPoint(x: headX, y: 12),
                     radius: 12 + CGFloat(energy) * 4,
                     color: gradientColor(Self.cyanPurple, progress),
                     alpha: 0.40 + energy * 0.22)
            let ringR: CGFloat = isDragging ? 8.6 : 7.6
            ctx.stroke(Path(ellipseIn: CGRect(
                          x: headX - ringR, y: 12 - ringR,
                          width: ringR * 2, height: ringR * 2)),
                       with: .color(.white.opacity(0.95)),
                       style: StrokeStyle(lineWidth: 1.5))
            let orbitAngle = reduceMotion ? 0.6 : clock * 2.6
            let satellite = CGPoint(
                x: headX + CGFloat(cos(orbitAngle)) * ringR,
                y: 12 + CGFloat(sin(orbitAngle)) * ringR)
            ctx.fill(Path(ellipseIn: CGRect(
                        x: satellite.x - 1.9, y: satellite.y - 1.9,
                        width: 3.8, height: 3.8)),
                     with: .color(.white))
            ctx.fill(Path(ellipseIn: CGRect(
                        x: headX - 2.2, y: 9.8,
                        width: 4.4, height: 4.4)),
                     with: .color(.white))
        }
        .frame(width: width + canvasBleedX * 2,
               height: 24 + canvasBleedY * 2)
        .offset(x: -canvasBleedX, y: -canvasBleedY)
        chorusMarker(values: values)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
    }

    /// 版本三 流光织锦：三层丝绸带面叠出纵深，金线沿带面
    /// 缝边，流光在缎面上游走，露珠星点缀，进度头是
    /// 一颗带光晕的水滴珍珠。
    private func flowingRibbon(values: [Double]) -> some View {
        let clock = reduceMotion ? 0 : motionPhase
        let energy = bounceEnergy(position: position)
        return ZStack(alignment: .topLeading) {
        Canvas { context, _ in
            var context = context
            context.translateBy(x: canvasBleedX,
                                y: canvasBleedY)
            let ctx = drawBackdrop(
                context,
                top: Color(red: 0.03, green: 0.07, blue: 0.16),
                bottom: Color(red: 0.01, green: 0.03, blue: 0.09),
                glow: Color(red: 0.20, green: 0.60, blue: 0.95),
                energy: energy)
            func ribbonArea(amplitude: Double, lift: Double)
                -> Path {
                var area = levelCurve(values, amplitude: amplitude,
                                      lift: lift, energy: energy)
                area.addLine(to: CGPoint(x: width, y: 24))
                area.addLine(to: CGPoint(x: 0, y: 24))
                area.closeSubpath()
                return area
            }
            // Three silk layers, back to front.
            let layers: [(Double, Double, Double)] = [
                (7.5, 3.5, 0.16), (8.5, 1.2, 0.26), (9.5, -1.2, 0.42),
            ]
            for layer in layers {
                let area = ribbonArea(amplitude: layer.0,
                                      lift: layer.1)
                ctx.fill(area, with: .linearGradient(
                    Gradient(colors: [
                        gradientColor(Self.blueCyan, 0)
                            .opacity(layer.2),
                        gradientColor(Self.blueCyan, 0.55)
                            .opacity(layer.2 * 0.75),
                        gradientColor(Self.blueCyan, 1)
                            .opacity(layer.2 * 0.45)]),
                    startPoint: .zero,
                    endPoint: CGPoint(x: width, y: 24)))
                // Played length: silk lights up rich and deep.
                var playedCtx = ctx
                playedCtx.clip(to: Path(CGRect(
                    x: 0, y: 0, width: headX, height: 24)))
                playedCtx.fill(area, with: .linearGradient(
                    Gradient(colors: [
                        gradientColor(Self.blueCyan, 0)
                            .opacity(layer.2 + 0.38),
                        Color(red: 0.35, green: 0.55, blue: 1)
                            .opacity(layer.2 + 0.30),
                        gradientColor(Self.blueCyan, 1)
                            .opacity(layer.2 + 0.22)]),
                    startPoint: .zero,
                    endPoint: CGPoint(x: width, y: 24)))
            }
            featherFillEdges(ctx, bottomFrom: 16)
            // Flowing light travelling along the silk surface.
            if !reduceMotion && headX > 10 {
                let flowU = (clock * 0.11)
                    .truncatingRemainder(dividingBy: 1.25) - 0.12
                let fx = width * flowU
                if fx < headX {
                    let fy = 12 - 1.2
                        - (levelAt(values, flowU) - 0.42) * 9.5
                            * (0.75 + energy * 0.45)
                    glowBlob(ctx, center: CGPoint(x: fx, y: fy),
                             radius: 17,
                             color: Color(red: 0.55, green: 0.85,
                                          blue: 1),
                             alpha: 0.30 + energy * 0.18)
                }
            }
            // Gold thread stitched along the front edge.
            let edge = levelCurve(values, amplitude: 9.5,
                                  lift: -1.2, energy: energy)
            var edgeGlow = ctx
            edgeGlow.addFilter(.blur(radius: 2 + energy * 1.6))
            edgeGlow.stroke(edge,
                            with: .color(Color(
                                red: 0.55, green: 0.85, blue: 1)
                                .opacity(0.55 + energy * 0.3)),
                            style: StrokeStyle(lineWidth: 3,
                                               lineCap: .round))
            ctx.stroke(edge, with: .linearGradient(
                Gradient(colors: [.white,
                                  Color(red: 0.95, green: 0.82,
                                        blue: 0.55),
                                  Color(red: 0.45, green: 0.85,
                                        blue: 1)]),
                startPoint: .zero,
                endPoint: CGPoint(x: width, y: 0)),
                       style: StrokeStyle(lineWidth: 1.5,
                                          lineCap: .round))
            ambientParticles(ctx, count: 22, clock: clock,
                             color: Color(red: 0.70, green: 0.90,
                                          blue: 1),
                             alpha: 0.55, rise: 1.4)
            // Dewdrop pearl head riding the edge.
            let headY = 12 - 1.2
                - (levelAt(values, progress) - 0.42) * 9.5
                    * (0.75 + energy * 0.45)
            glowBlob(ctx, center: CGPoint(x: headX, y: headY),
                     radius: 13 + CGFloat(energy) * 5,
                     color: Color(red: 0.40, green: 0.80, blue: 1),
                     alpha: 0.45 + energy * 0.25)
            let pearlR: CGFloat = isDragging ? 5.2 : 4.4
            ctx.fill(Path(ellipseIn: CGRect(
                        x: headX - pearlR, y: headY - pearlR,
                        width: pearlR * 2, height: pearlR * 2)),
                     with: .radialGradient(
                        Gradient(colors: [
                            .white,
                            Color(red: 0.62, green: 0.88, blue: 1),
                            Color(red: 0.20, green: 0.50, blue: 0.95)]),
                        center: CGPoint(x: headX - 1.5,
                                        y: headY - 1.6),
                        startRadius: 0, endRadius: pearlR * 1.6))
            sparkle(ctx, center: CGPoint(x: headX, y: headY),
                    arm: 6.5 + CGFloat(energy) * 2.5,
                    color: .white, alpha: 0.85)
        }
        .frame(width: width + canvasBleedX * 2,
               height: 24 + canvasBleedY * 2)
        .offset(x: -canvasBleedX, y: -canvasBleedY)
        chorusMarker(values: values)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
    }

    /// 版本四 极光轻纱：极光帘幕——竖直光射线随音律明暗
    /// 摇曳，三层纱带晕染，星野与雪尘，进度头是极光
    /// 光球。已播段极光盛放，未播段只剩 faint 夜空。
    private func auroraGlass(values: [Double]) -> some View {
        let clock = reduceMotion ? 0 : motionPhase
        let energy = bounceEnergy(position: position)
        return ZStack(alignment: .topLeading) {
        Canvas { context, _ in
            var context = context
            context.translateBy(x: canvasBleedX,
                                y: canvasBleedY)
            let ctx = drawBackdrop(
                context,
                top: Color(red: 0.02, green: 0.06, blue: 0.12),
                bottom: Color(red: 0.01, green: 0.03, blue: 0.08),
                glow: Color(red: 0.25, green: 0.90, blue: 0.70),
                energy: energy)
            // Starfield behind the aurora.
            for i in 0..<46 {
                let sx = hash01(i * 19 + 2) * Double(width)
                let sy = 2 + hash01(i * 29 + 4) * 20
                let twinkle = reduceMotion ? 0.8
                    : 0.55 + 0.45 * sin(clock * (1.2 + hash01(i) * 2)
                                        + hash01(i * 7) * 6.28)
                let r = 0.35 + hash01(i * 37) * 0.6
                ctx.fill(Path(ellipseIn: CGRect(
                            x: sx - r, y: sy - r,
                            width: r * 2, height: r * 2)),
                         with: .color(.white.opacity(
                            0.55 * twinkle)))
            }
            // Aurora curtains: vertical rays whose brightness
            // rides the song level and shimmers along x.
            let rays = 64
            for i in 0..<rays {
                let u = (Double(i) + 0.5) / Double(rays)
                let x = width * u
                let level = levelAt(values, u)
                let shimmer = reduceMotion ? 0.8
                    : 0.65 + 0.35 * sin(clock * 1.7
                                        + u * 14
                                        + sin(clock * 0.6) * 2)
                let height = min(22, 7 + level * 13
                                 * (0.7 + energy * 0.5))
                let topY = 12 - height / 2
                    + sin(u * 9 + clock * 0.8) * 1.6
                let isPlayed = u <= progress
                let color = gradientColor(Self.aurora, u)
                var ray = ctx
                ray.addFilter(.blur(radius: 1.6))
                ray.fill(Path(roundedRect: CGRect(
                            x: x - 1.7, y: topY,
                            width: 3.4, height: height),
                              cornerRadius: 1.7),
                         with: .linearGradient(
                            Gradient(colors: [
                                color.opacity(0),
                                color.opacity(
                                    (isPlayed ? 0.50 : 0.13)
                                        * shimmer),
                                color.opacity(0)]),
                            startPoint: CGPoint(x: x, y: topY),
                            endPoint: CGPoint(
                                x: x, y: topY + height)))
            }
            // Three gauze ribbons over the rays.
            for layer in 0..<3 {
                let lift = Double(layer - 1) * 3.4
                let curve = levelCurve(
                    values, amplitude: 6.5 - Double(layer),
                    lift: lift, energy: energy)
                var gauze = ctx
                gauze.addFilter(.blur(radius: layer == 1 ? 1.4 : 3.2))
                gauze.stroke(curve, with: .linearGradient(
                    Gradient(colors: [
                        gradientColor(Self.aurora, 0),
                        gradientColor(Self.aurora, 0.5),
                        gradientColor(Self.aurora, 1)]),
                    startPoint: .zero,
                    endPoint: CGPoint(x: width, y: 0)),
                             style: StrokeStyle(
                                lineWidth: layer == 1 ? 2.6 : 4.6,
                                lineCap: .round))
            }
            ambientParticles(ctx, count: 24, clock: clock,
                             color: .white, alpha: 0.5, rise: 1.6)
            // Aurora orb head.
            let headY = 12
                - (levelAt(values, progress) - 0.42) * 5.5
                    * (0.75 + energy * 0.45)
            glowBlob(ctx, center: CGPoint(x: headX, y: headY),
                     radius: 15 + CGFloat(energy) * 6,
                     color: gradientColor(Self.aurora, progress),
                     alpha: 0.50 + energy * 0.28)
            let orbR: CGFloat = isDragging ? 5.4 : 4.6
            ctx.fill(Path(ellipseIn: CGRect(
                        x: headX - orbR, y: headY - orbR,
                        width: orbR * 2, height: orbR * 2)),
                     with: .radialGradient(
                        Gradient(colors: [
                            .white,
                            gradientColor(Self.aurora, progress),
                            gradientColor(Self.aurora,
                                          min(progress + 0.25, 1))]),
                        center: CGPoint(x: headX - 1.4,
                                        y: headY - 1.5),
                        startRadius: 0, endRadius: orbR * 1.7))
            sparkle(ctx, center: CGPoint(x: headX, y: headY),
                    arm: 7 + CGFloat(energy) * 3,
                    color: .white, alpha: 0.9)
        }
        .frame(width: width + canvasBleedX * 2,
               height: 24 + canvasBleedY * 2)
        .offset(x: -canvasBleedX, y: -canvasBleedY)
        chorusMarker(values: values)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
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
                     with: .color(gradientColor(Self.champagne, 0.5)
                         .opacity(0.22)))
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

    /// 版本六 漫天星尘：银河横贯——星云晕染、银河带、
    /// 三组星座连线、流星划过，星点按音律闪烁，进度头
    /// 是最亮的一颗星。
    private func stardust(values: [Double]) -> some View {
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
                top: Color(red: 0.04, green: 0.04, blue: 0.13),
                bottom: Color(red: 0.02, green: 0.02, blue: 0.08),
                glow: Color(red: 0.55, green: 0.50, blue: 0.95),
                energy: energy)
            // Nebula veils in violet and teal.
            for veil in 0..<3 {
                let drift = reduceMotion ? 0
                    : sin(clock * 0.06 + Double(veil) * 2.2) * 16
                let cx = Double(width) * (0.22 + Double(veil) * 0.28)
                    + drift
                let cy = veil % 2 == 0 ? 7.0 : 17.0
                var nebula = ctx
                nebula.addFilter(.blur(radius: 7))
                nebula.fill(Path(ellipseIn: CGRect(
                               x: cx - 58, y: cy - 8,
                               width: 116, height: 16)),
                            with: .color(
                                (veil == 1
                                    ? Color(red: 0.18, green: 0.48,
                                            blue: 0.58)
                                    : Color(red: 0.42, green: 0.32,
                                            blue: 0.78))
                                .opacity(0.15 + energy * 0.05)))
            }
            // Milky-way band of dense faint stars, diagonal.
            for i in 0..<110 {
                let u = hash01(i * 43 + 7)
                let bandY = 17 - u * 10
                    + (hash01(i * 53 + 9) - 0.5) * 7
                let sx = u * Double(width)
                let twinkle = reduceMotion ? 0.8
                    : 0.6 + 0.4 * sin(clock * (1 + hash01(i) * 2.4)
                                      + hash01(i * 11) * 6.28)
                let r = 0.3 + hash01(i * 61) * 0.55
                ctx.fill(Path(ellipseIn: CGRect(
                            x: sx - r, y: bandY - r,
                            width: r * 2, height: r * 2)),
                         with: .color(.white.opacity(
                            0.42 * twinkle
                                * (u <= progress ? 1 : 0.45))))
            }
            // Constellations with hairline links.
            let constellations: [[(Double, Double)]] = [
                [(0.10, 6), (0.17, 10), (0.24, 6.5), (0.31, 11)],
                [(0.55, 5.5), (0.62, 9.5), (0.70, 6), (0.77, 10.5)],
                [(0.84, 7), (0.90, 11), (0.96, 7.5)],
            ]
            for group in constellations {
                var links = Path()
                for (index, node) in group.enumerated() {
                    let point = CGPoint(
                        x: Double(width) * node.0, y: node.1)
                    if index == 0 { links.move(to: point) }
                    else { links.addLine(to: point) }
                }
                ctx.stroke(links,
                           with: .color(.white.opacity(0.20)),
                           style: StrokeStyle(lineWidth: 0.65))
                for node in group {
                    let point = CGPoint(
                        x: Double(width) * node.0, y: node.1)
                    let lit = node.0 <= progress
                    if lit {
                        glowBlob(ctx, center: point, radius: 5,
                                 color: .white,
                                 alpha: 0.30 + energy * 0.18)
                    }
                    ctx.fill(Path(ellipseIn: CGRect(
                                x: point.x - 1.15,
                                y: point.y - 1.15,
                                width: 2.3, height: 2.3)),
                             with: .color(.white.opacity(
                                lit ? 0.95 : 0.45)))
                }
            }
            // Song stars scattered by level, flaring near head.
            for index in 0..<count {
                let u = slotFraction(index, count)
                let spread = CGFloat(min(values[index], 1.25)) * 7.6
                let phase = sin(Double(index) * 2.399963)
                let y = 12 + CGFloat(phase) * spread
                let x = slotCenter(index, count)
                let twinkle = reduceMotion ? 0.85
                    : 0.55 + 0.45 * sin(clock * 4.2
                                        + Double(index) * 1.7)
                let nearHead = abs(u - progress) < 0.055
                let isPlayed = played(index, count)
                if nearHead {
                    sparkle(ctx, center: CGPoint(x: x, y: y),
                            arm: 3.6 + CGFloat(energy) * 2,
                            color: .white, alpha: 0.9)
                }
                let r: CGFloat = nearHead ? 1.9 : 1.25
                ctx.fill(Path(ellipseIn: CGRect(
                            x: x - r, y: y - r,
                            width: r * 2, height: r * 2)),
                         with: .color(.white.opacity(
                            (isPlayed ? 0.45 + 0.55 * twinkle
                                      : 0.20))))
            }
            // Shooting star every few seconds.
            if !reduceMotion {
                let cycle = clock.truncatingRemainder(dividingBy: 7)
                if cycle < 0.7 {
                    let round = Int(clock / 7)
                    let startX = Double(width)
                        * (0.45 + hash01(round * 13) * 0.48)
                    let startY = 3.0 + hash01(round * 17) * 4
                    let t = cycle / 0.7
                    let head = CGPoint(x: startX - t * 58,
                                       y: startY + t * 11)
                    let tail = CGPoint(x: head.x + 30,
                                       y: head.y - 6)
                    var streak = Path()
                    streak.move(to: tail)
                    streak.addLine(to: head)
                    ctx.stroke(streak,
                               with: .linearGradient(
                                Gradient(colors: [
                                    .clear,
                                    .white.opacity(0.85 * (1 - t))]),
                                startPoint: tail, endPoint: head),
                               style: StrokeStyle(lineWidth: 1.3,
                                                  lineCap: .round))
                    glowBlob(ctx, center: head, radius: 5,
                             color: .white, alpha: 0.5 * (1 - t))
                }
            }
            // 彗星拖尾：进度头后拖一串渐淡星点。
            for k in 1...14 {
                let tu = progress - Double(k) * 0.009
                guard tu > 0 else { break }
                let tx = width * tu
                let ty = 12 + sin(tu * 4.2 + 0.6) * 4.2
                let tr = 1.9 * (1 - Double(k) / 15)
                    * (0.6 + energy * 0.6)
                ctx.fill(Path(ellipseIn: CGRect(
                            x: tx - tr, y: ty - tr,
                            width: tr * 2, height: tr * 2)),
                         with: .color(Color(red: 0.75, green: 0.86,
                                            blue: 1)
                             .opacity(0.75 * (1 - Double(k) / 15))))
            }
            // Brightest star head.
            glowBlob(ctx, center: CGPoint(x: headX, y: 12),
                     radius: 14 + CGFloat(energy) * 6,
                     color: Color(red: 0.80, green: 0.82, blue: 1),
                     alpha: 0.48 + energy * 0.26)
            sparkle(ctx, center: CGPoint(x: headX, y: 12),
                    arm: 8.5 + CGFloat(energy) * 3.5,
                    color: .white, alpha: 0.95)
            ctx.fill(Path(ellipseIn: CGRect(
                        x: headX - 2.6, y: 9.4,
                        width: 5.2, height: 5.2)),
                     with: .color(.white))
        }
        .frame(width: width + canvasBleedX * 2,
               height: 24 + canvasBleedY * 2)
        .offset(x: -canvasBleedX, y: -canvasBleedY)
        chorusMarker(values: values)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
    }

    /// 版本七 霓虹双轨：赛博霓虹管——双轨强辉光、管内
    /// 白芯、能量脉冲沿轨奔跑、火花四溅，进度头是
    /// 等离子光球。粉→紫→青。
    private func neonTrack(values: [Double]) -> some View {
        let clock = reduceMotion ? 0 : motionPhase
        let energy = bounceEnergy(position: position)
        return ZStack(alignment: .topLeading) {
        Canvas { context, _ in
            var context = context
            context.translateBy(x: canvasBleedX,
                                y: canvasBleedY)
            let ctx = drawBackdrop(
                context,
                top: Color(red: 0.07, green: 0.03, blue: 0.13),
                bottom: Color(red: 0.03, green: 0.01, blue: 0.07),
                glow: Color(red: 0.85, green: 0.35, blue: 0.85),
                energy: energy)
            let neonGradient = Gradient(colors: [
                gradientColor(Self.neon, 0),
                gradientColor(Self.neon, 0.5),
                gradientColor(Self.neon, 1)])
            for dy in [-3.8, 3.8] {
                let rail = levelCurve(values, amplitude: 6.0,
                                      lift: dy, energy: energy)
                // Dark unlit tube.
                ctx.stroke(rail,
                           with: .color(.white.opacity(0.13)),
                           style: StrokeStyle(lineWidth: 2.6,
                                              lineCap: .round))
                // Played neon: outer bloom, tube, white core.
                var playedCtx = ctx
                playedCtx.clip(to: Path(CGRect(
                    x: 0, y: 0, width: headX, height: 24)))
                var bloom = playedCtx
                bloom.addFilter(.blur(radius: 4.5 + energy * 3))
                bloom.stroke(rail, with: .linearGradient(
                    neonGradient, startPoint: .zero,
                    endPoint: CGPoint(x: width, y: 0)),
                             style: StrokeStyle(
                                lineWidth: 4.2, lineCap: .round))
                playedCtx.stroke(rail, with: .linearGradient(
                    neonGradient, startPoint: .zero,
                    endPoint: CGPoint(x: width, y: 0)),
                                 style: StrokeStyle(
                                    lineWidth: 2.5,
                                    lineCap: .round))
                playedCtx.stroke(rail,
                                 with: .color(.white.opacity(0.92)),
                                 style: StrokeStyle(
                                    lineWidth: 0.85,
                                    lineCap: .round))
                // Energy pulses racing along the lit rails.
                if !reduceMotion && headX > 12 {
                    for pulse in 0..<3 {
                        var u = (clock * 0.22
                                 + Double(pulse) * 0.37)
                            .truncatingRemainder(dividingBy: 1.15)
                            - 0.07
                        u = min(u, progress)
                        if u > 0 {
                            let py = 12 + dy
                                - (levelAt(values, u) - 0.42) * 6.0
                                    * (0.75 + energy * 0.45)
                            glowBlob(
                                ctx,
                                center: CGPoint(x: width * u, y: py),
                                radius: 8,
                                color: gradientColor(Self.neon, u),
                                alpha: 0.55 + energy * 0.25)
                        }
                    }
                }
            }
            // Sparks crackling off the rails near the head.
            if !reduceMotion {
                for i in 0..<10 {
                    let u = progress
                        - hash01(i * 29 + Int(clock * 3) * 7) * 0.16
                    guard u > 0 else { continue }
                    let sx = width * u
                    let sy = 12 + (hash01(i * 31) - 0.5) * 17
                    sparkle(ctx, center: CGPoint(x: sx, y: sy),
                            arm: 1.8 + CGFloat(energy) * 1.6,
                            color: gradientColor(Self.neon, u),
                            alpha: 0.65)
                }
            }
            ambientParticles(ctx, count: 18, clock: clock,
                             color: Color(red: 0.90, green: 0.65,
                                          blue: 1),
                             alpha: 0.45, rise: 1.0)
            // 脉冲光圈：随真律动相位从进度头扩散，没声音冻结。
            if !reduceMotion && energy > 0.01 {
                for k in 0..<3 {
                    let phase = (clock * 0.9 + Double(k) / 3)
                        .truncatingRemainder(dividingBy: 1)
                    let rr = 6 + phase * 16
                    ctx.stroke(
                        Path(ellipseIn: CGRect(
                            x: headX - rr, y: 12 - rr * 0.62,
                            width: rr * 2, height: rr * 1.24)),
                        with: .color(Color(red: 1, green: 0.67,
                                           blue: 0.92)
                            .opacity(0.55 * (1 - phase) * energy)),
                        style: StrokeStyle(lineWidth: 1.1))
                }
            }
            // Plasma orb head.
            let headY = 12
                - (levelAt(values, progress) - 0.42) * 6.0
                    * (0.75 + energy * 0.45)
            glowBlob(ctx, center: CGPoint(x: headX, y: headY),
                     radius: 15 + CGFloat(energy) * 6,
                     color: gradientColor(Self.neon, progress),
                     alpha: 0.55 + energy * 0.28)
            let orbR: CGFloat = isDragging ? 5.6 : 4.8
            ctx.fill(Path(ellipseIn: CGRect(
                        x: headX - orbR, y: headY - orbR,
                        width: orbR * 2, height: orbR * 2)),
                     with: .radialGradient(
                        Gradient(colors: [
                            .white,
                            gradientColor(Self.neon, progress),
                            gradientColor(Self.neon,
                                          min(progress + 0.3, 1))]),
                        center: CGPoint(x: headX - 1.5,
                                        y: headY - 1.6),
                        startRadius: 0, endRadius: orbR * 1.7))
            sparkle(ctx, center: CGPoint(x: headX, y: headY),
                    arm: 7.5 + CGFloat(energy) * 3,
                    color: .white, alpha: 0.92)
        }
        .frame(width: width + canvasBleedX * 2,
               height: 24 + canvasBleedY * 2)
        .offset(x: -canvasBleedX, y: -canvasBleedY)
        chorusMarker(values: values)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
    }

    /// 版本八 墨金千山：三层水墨山峦纵深，雾带在山间
    /// 流动，金线描近山脊、已播段金色晕染，金尘飘落，
    /// 进度头是山脊上的金印光点。
    private func inkGold(values: [Double]) -> some View {
        let clock = reduceMotion ? 0 : motionPhase
        let energy = bounceEnergy(position: position)
        return ZStack(alignment: .topLeading) {
        Canvas { context, _ in
            var context = context
            context.translateBy(x: canvasBleedX,
                                y: canvasBleedY)
            let ctx = drawBackdrop(
                context,
                top: Color(red: 0.06, green: 0.07, blue: 0.09),
                bottom: Color(red: 0.03, green: 0.03, blue: 0.04),
                glow: Color(red: 0.92, green: 0.72, blue: 0.40),
                energy: energy)
            func silhouette(amplitude: Double, lift: Double,
                            scale: Double) -> Path {
                let scaled = values.map { $0 * scale }
                var area = levelCurve(scaled, amplitude: amplitude,
                                      lift: lift, energy: energy)
                area.addLine(to: CGPoint(x: width, y: 24))
                area.addLine(to: CGPoint(x: 0, y: 24))
                area.closeSubpath()
                return area
            }
            // Far range, pale ink.
            ctx.fill(silhouette(amplitude: 6, lift: -3.5,
                                scale: 0.55),
                     with: .linearGradient(
                        Gradient(colors: [
                            Color(red: 0.45, green: 0.50,
                                  blue: 0.58).opacity(0.34),
                            Color(red: 0.30, green: 0.34,
                                  blue: 0.42).opacity(0.20)]),
                        startPoint: .zero,
                        endPoint: CGPoint(x: 0, y: 24)))
            // Drifting mist between ranges.
            for band in 0..<2 {
                let drift = reduceMotion ? 0
                    : sin(clock * 0.14 + Double(band) * 2.4) * 22
                var mist = ctx
                mist.addFilter(.blur(radius: 3.4))
                mist.fill(Path(ellipseIn: CGRect(
                             x: Double(width) * 0.5 - 90 + drift,
                             y: band == 0 ? 8.5 : 13.5,
                             width: 180, height: 5.5)),
                          with: .color(.white.opacity(
                              band == 0 ? 0.13 : 0.17)))
            }
            // Middle range.
            ctx.fill(silhouette(amplitude: 8, lift: -1,
                                scale: 0.8),
                     with: .linearGradient(
                        Gradient(colors: [
                            Color(red: 0.26, green: 0.29,
                                  blue: 0.36).opacity(0.72),
                            Color(red: 0.14, green: 0.16,
                                  blue: 0.22).opacity(0.85)]),
                        startPoint: .zero,
                        endPoint: CGPoint(x: 0, y: 24)))
            // Near range, deep ink with gold wash on played part.
            let near = silhouette(amplitude: 9.5, lift: 1.2,
                                  scale: 1)
            ctx.fill(near, with: .linearGradient(
                Gradient(colors: [
                    Color(red: 0.16, green: 0.17, blue: 0.21),
                    Color(red: 0.05, green: 0.05, blue: 0.07)]),
                startPoint: .zero,
                endPoint: CGPoint(x: 0, y: 24)))
            var playedCtx = ctx
            playedCtx.clip(to: Path(CGRect(
                x: 0, y: 0, width: headX, height: 24)))
            playedCtx.fill(near, with: .linearGradient(
                Gradient(colors: [
                    Color(red: 0.98, green: 0.78, blue: 0.42)
                        .opacity(0.42 + energy * 0.14),
                    Color(red: 0.85, green: 0.60, blue: 0.28)
                        .opacity(0.10)]),
                startPoint: .zero,
                endPoint: CGPoint(x: 0, y: 24)))
            featherFillEdges(ctx, bottomFrom: 16.5)
            // Gold ridge line with bloom.
            let ridge = levelCurve(values, amplitude: 9.5,
                                   lift: 1.2, energy: energy)
            ctx.stroke(ridge,
                       with: .color(.white.opacity(0.22)),
                       style: StrokeStyle(lineWidth: 1,
                                          lineCap: .round))
            var ridgeGlow = playedCtx
            ridgeGlow.addFilter(.blur(radius: 2.2 + energy * 1.6))
            ridgeGlow.stroke(ridge,
                             with: .color(Color(
                                red: 1, green: 0.80, blue: 0.42)
                                .opacity(0.65 + energy * 0.25)),
                             style: StrokeStyle(lineWidth: 2.8,
                                                lineCap: .round))
            playedCtx.stroke(ridge, with: .linearGradient(
                Gradient(colors: [
                    .white,
                    Color(red: 1, green: 0.85, blue: 0.52),
                    Color(red: 0.90, green: 0.66, blue: 0.32)]),
                startPoint: .zero,
                endPoint: CGPoint(x: width, y: 0)),
                             style: StrokeStyle(lineWidth: 1.6,
                                                lineCap: .round))
            // Falling gold dust over the peaks.
            ambientParticles(ctx, count: 26, clock: clock,
                             color: Color(red: 1, green: 0.85,
                                          blue: 0.52),
                             alpha: 0.6, rise: 1.8)
            // Gold seal light on the ridge.
            let headY = 12 + 1.2
                - (levelAt(values, progress) - 0.42) * 9.5
                    * (0.75 + energy * 0.45)
            glowBlob(ctx, center: CGPoint(x: headX, y: headY),
                     radius: 13 + CGFloat(energy) * 5,
                     color: Color(red: 1, green: 0.80, blue: 0.42),
                     alpha: 0.50 + energy * 0.26)
            let sealR: CGFloat = isDragging ? 5.4 : 4.6
            ctx.fill(Path(ellipseIn: CGRect(
                        x: headX - sealR, y: headY - sealR,
                        width: sealR * 2, height: sealR * 2)),
                     with: .radialGradient(
                        Gradient(colors: [
                            .white,
                            Color(red: 1, green: 0.86, blue: 0.54),
                            Color(red: 0.86, green: 0.62,
                                  blue: 0.30)]),
                        center: CGPoint(x: headX - 1.5,
                                        y: headY - 1.6),
                        startRadius: 0, endRadius: sealR * 1.7))
            sparkle(ctx, center: CGPoint(x: headX, y: headY),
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

    /// 版本九 冰晶菱光：菱形晶体阵列多切面折射，棱边
    /// 泛虹彩，霜花星点闪烁，焦散光在底部流动，进度头
    /// 是最大的一颗冰晶。
    private func icePrism(values: [Double]) -> some View {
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
                top: Color(red: 0.04, green: 0.09, blue: 0.16),
                bottom: Color(red: 0.02, green: 0.04, blue: 0.09),
                glow: Color(red: 0.55, green: 0.85, blue: 1),
                energy: energy)
            // Caustic light flowing along the floor.
            if headX > 6 {
                var caustic = ctx
                caustic.addFilter(.blur(radius: 3.6 + energy * 2))
                caustic.fill(Path(ellipseIn: CGRect(
                                x: -8, y: 17, width: headX + 16,
                                height: 9)),
                             with: .color(Color(
                                red: 0.55, green: 0.85, blue: 1)
                                .opacity(0.24 + energy * 0.16)))
            }
            let slot = width / CGFloat(max(count, 1))
            let diamondW = min(10, slot * 0.94)
            for index in 0..<count {
                let u = slotFraction(index, count)
                let h = min(23, max(6, CGFloat(values[index])
                                    * (isDragging ? 20.5 : 18)))
                let cx = slotCenter(index, count)
                let isPlayed = played(index, count)
                let base = gradientColor(Self.prism, u)
                if isPlayed {
                    glowBlob(ctx, center: CGPoint(x: cx, y: 12),
                             radius: 7 + CGFloat(energy) * 2.4,
                             color: base,
                             alpha: 0.26 + energy * 0.18)
                }
                // Four facets: top-left lit, top-right mid,
                // bottom-left deep, bottom-right darkest.
                let top = CGPoint(x: cx, y: 12 - h / 2)
                let right = CGPoint(x: cx + diamondW / 2, y: 12)
                let bottom = CGPoint(x: cx, y: 12 + h / 2)
                let left = CGPoint(x: cx - diamondW / 2, y: 12)
                let centre = CGPoint(x: cx, y: 12)
                func facet(_ a: CGPoint, _ b: CGPoint,
                           _ color: Color) {
                    var path = Path()
                    path.move(to: a)
                    path.addLine(to: b)
                    path.addLine(to: centre)
                    path.closeSubpath()
                    ctx.fill(path, with: .color(color))
                }
                let alpha = isPlayed ? 1.0 : 0.30
                facet(top, left,
                      Color.white.opacity(0.85 * alpha))
                facet(top, right, base.opacity(0.95 * alpha))
                facet(left, bottom, base.opacity(0.55 * alpha))
                facet(right, bottom,
                      Color(red: 0.35, green: 0.55, blue: 0.95)
                          .opacity(0.75 * alpha))
                // Rainbow edge glint on played crystals.
                if isPlayed {
                    var edge = Path()
                    edge.move(to: top)
                    edge.addLine(to: right)
                    ctx.stroke(edge,
                               with: .color(Color(
                                   hue: (u * 0.8
                                         + clock * 0.05)
                                       .truncatingRemainder(
                                           dividingBy: 1),
                                   saturation: 0.55,
                                   brightness: 0.95)
                                   .opacity(0.85)),
                               style: StrokeStyle(lineWidth: 1))
                    if h > 16 && index % 4 == 2 {
                        sparkle(ctx, center: top,
                                arm: 3 + CGFloat(energy) * 1.8,
                                color: .white, alpha: 0.9)
                    }
                }
            }
            // Frost sparkles drifting down.
            ambientParticles(ctx, count: 24, clock: clock,
                             color: Color(red: 0.85, green: 0.95, blue: 1),
                             alpha: 0.6, rise: 1.5)
            // Largest crystal head.
            glowBlob(ctx, center: CGPoint(x: headX, y: 12),
                     radius: 14 + CGFloat(energy) * 5,
                     color: gradientColor(Self.prism, progress),
                     alpha: 0.50 + energy * 0.26)
            let headH: CGFloat = isDragging ? 23 : 21
            let headW: CGFloat = 11
            var crystal = Path()
            crystal.move(to: CGPoint(x: headX, y: 12 - headH / 2))
            crystal.addLine(to: CGPoint(x: headX + headW / 2,
                                        y: 12))
            crystal.addLine(to: CGPoint(x: headX,
                                        y: 12 + headH / 2))
            crystal.addLine(to: CGPoint(x: headX - headW / 2,
                                        y: 12))
            crystal.closeSubpath()
            ctx.fill(crystal, with: .linearGradient(
                Gradient(colors: [
                    .white,
                    gradientColor(Self.prism, progress),
                    Color(red: 0.45, green: 0.65, blue: 1)]),
                startPoint: CGPoint(x: headX, y: 0),
                endPoint: CGPoint(x: headX, y: 24)))
            var facetLine = Path()
            facetLine.move(to: CGPoint(x: headX, y: 12 - headH / 2))
            facetLine.addLine(to: CGPoint(x: headX, y: 12 + headH / 2))
            facetLine.move(to: CGPoint(x: headX - headW / 2, y: 12))
            facetLine.addLine(to: CGPoint(x: headX + headW / 2, y: 12))
            ctx.stroke(facetLine,
                       with: .color(.white.opacity(0.75)),
                       style: StrokeStyle(lineWidth: 0.8))
            sparkle(ctx, center: CGPoint(x: headX, y: 12),
                    arm: 8 + CGFloat(energy) * 3,
                    color: .white, alpha: 0.92)
        }
        .frame(width: width + canvasBleedX * 2,
               height: 24 + canvasBleedY * 2)
        .offset(x: -canvasBleedX, y: -canvasBleedY)
        chorusMarker(values: values)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
    }

    /// Smooth top-edge path through `values` inside `rect`,
    /// shared by the chorus marker placement. Endpoints sit
    /// exactly on the shared track bounds x = 0 and x = width.
    private func curvePath(values: [Double], in rect: CGRect,
                           amplitude: CGFloat,
                           yOffset: CGFloat = 0) -> Path {
        var path = Path()
        guard values.count > 1 else { return path }
        let step = rect.width / CGFloat(values.count - 1)
        let points = values.enumerated().map { index, value in
            CGPoint(x: rect.minX + step * CGFloat(index),
                     y: rect.midY + yOffset
                        - CGFloat(min(value, 1.25)) * amplitude)
        }
        path.move(to: points[0])
        for i in 1..<points.count {
            let mid = CGPoint(x: (points[i - 1].x + points[i].x) / 2,
                              y: (points[i - 1].y + points[i].y) / 2)
            path.addQuadCurve(to: mid, control: points[i - 1])
        }
        path.addLine(to: points[points.count - 1])
        return path
    }

    private func curveY(values: [Double], amplitude: CGFloat,
                        at fraction: Double? = nil) -> CGFloat {
        guard values.count > 1 else { return 12 }
        let x = (fraction ?? progress) * Double(values.count - 1)
        let i = min(max(Int(x), 0), values.count - 2)
        let f = min(max(x - Double(i), 0), 1)
        let value = values[i] + (values[i + 1] - values[i]) * f
        return 12 - CGFloat(min(value, 1.25)) * amplitude
    }

    /// Played-length mask in shared track coordinates.
    private var playedMask: some View {
        Rectangle().frame(width: headX, height: 24)
            .frame(width: width, height: 24, alignment: .leading)
    }

    /// 虹彩琉璃（恢复上一版效果）：一支玻璃管，已播段是管内
    /// 虹彩液体，液面随音律晃荡，弯月面在进度头处发亮，管身
    /// 玻璃高光与管下焦散彩光；未播段是空管，只透极淡虹影。
    /// 宝石色调压饱和，液体纵向光影与内发光。时钟仍走真律动
    /// motionPhase：没声音不动、暂停不动。
    private func rainbowMarquee(values: [Double]) -> some View {
        let clock = reduceMotion ? 0 : motionPhase
        let energy = bounceEnergy(position: position)
        let headU = min(max(progress, 0), 1)
        let tubeY: CGFloat = isDragging ? 3 : 4.5
        let tubeH: CGFloat = isDragging ? 18 : 15
        let tube = Path(roundedRect: CGRect(x: 0.5, y: tubeY,
                                            width: width - 1,
                                            height: tubeH),
                        cornerRadius: tubeH / 2)
        func surfaceY(_ u: Double) -> CGFloat {
            let lv = levelAt(values, u)
            let amp = reduceMotion ? 0
                : 0.6 + lv * 1.8 + energy * 2.6
            let wave = sin(u * .pi * 6 - clock * 7.5) * amp
                + sin(u * .pi * 13 + clock * 11) * amp * 0.45
            return tubeY + tubeH * 0.30 + CGFloat(wave)
        }
        func liquidPath() -> Path {
            var path = Path()
            let samples = 72
            path.move(to: CGPoint(x: 0, y: tubeY + tubeH))
            path.addLine(to: CGPoint(x: 0, y: surfaceY(0)))
            for i in 1...samples {
                let u = headU * Double(i) / Double(samples)
                path.addLine(to: CGPoint(x: width * u,
                                         y: surfaceY(u)))
            }
            path.addQuadCurve(
                to: CGPoint(x: headX, y: tubeY + tubeH),
                control: CGPoint(x: headX + 3,
                                 y: surfaceY(headU) + 2))
            path.closeSubpath()
            return path
        }
        func spectrum(opacity: Double) -> [Color] {
            (0...8).map { i in
                let raw = Double(i) / 8 * 0.85 + clock * 0.03
                return Color(hue: raw - raw.rounded(.down),
                             saturation: 0.52, brightness: 0.88)
                    .opacity(opacity)
            }
        }
        let headRaw = headU * 0.85 + clock * 0.03
        let headColor = Color(
            hue: headRaw - headRaw.rounded(.down),
            saturation: 0.52, brightness: 0.92)
        return ZStack(alignment: .topLeading) {
        Canvas { context, _ in
            var context = context
            context.translateBy(x: canvasBleedX,
                                y: canvasBleedY)
            // Caustic rainbow light pooled under the tube.
            if headU > 0.02 {
                var caustic = context
                caustic.addFilter(.blur(radius: 4 + energy * 3))
                caustic.fill(
                    Path(roundedRect: CGRect(
                        x: 2, y: tubeY + tubeH - 1,
                        width: max(headX - 2, 0), height: 5),
                         cornerRadius: 2.5),
                    with: .linearGradient(
                        Gradient(colors: spectrum(
                            opacity: 0.20 + energy * 0.22)),
                        startPoint: .zero,
                        endPoint: CGPoint(x: width, y: 0)))
            }
            // Empty glass: faint body, ghost spectrum, rim.
            context.fill(tube, with: .color(tint.opacity(0.07)))
            var ghost = context
            ghost.clip(to: tube)
            ghost.fill(Path(CGRect(x: 0, y: tubeY, width: width,
                                   height: tubeH)),
                       with: .linearGradient(
                        Gradient(colors: spectrum(opacity: 0.10)),
                        startPoint: .zero,
                        endPoint: CGPoint(x: width, y: 0)))
            // Liquid inside the played length.
            if headU > 0.005 {
                var glass = context
                glass.clip(to: tube)
                let liquid = liquidPath()
                var glow = glass
                glow.addFilter(.blur(radius: 2.5 + energy * 2.5))
                glow.fill(liquid, with: .linearGradient(
                    Gradient(colors: spectrum(
                        opacity: 0.45 + energy * 0.25)),
                    startPoint: .zero,
                    endPoint: CGPoint(x: width, y: 0)))
                glass.fill(liquid, with: .linearGradient(
                    Gradient(colors: spectrum(opacity: 0.95)),
                    startPoint: .zero,
                    endPoint: CGPoint(x: width, y: 0)))
                var shade = glass
                shade.clip(to: liquid)
                shade.fill(Path(CGRect(x: 0, y: tubeY,
                                       width: width,
                                       height: tubeH)),
                           with: .linearGradient(
                            Gradient(stops: [
                                .init(color: .white.opacity(0.38),
                                      location: 0),
                                .init(color: .clear,
                                      location: 0.45),
                                .init(color: .black.opacity(0.30),
                                      location: 1),
                            ]),
                            startPoint: CGPoint(x: 0, y: tubeY),
                            endPoint: CGPoint(
                                x: 0, y: tubeY + tubeH)))
                // 气泡在液体里缓缓上升（特效拉满预览）；
                // clock 是真律动相位，没声音/暂停时冻结。
                for i in 0..<26 {
                    let bu = hash01(i * 37 + 11)
                    guard bu < headU - 0.01 else { continue }
                    let rise = (hash01(i * 53 + 7)
                        + clock * 0.05 * (0.3 + energy))
                        .truncatingRemainder(dividingBy: 1)
                    let bx = width * bu
                    let by = tubeY + tubeH - 2
                        - CGFloat(rise) * (tubeH - 5)
                    let br = 0.7 + hash01(i * 71) * 1.3
                    glass.stroke(
                        Path(ellipseIn: CGRect(
                            x: bx - br, y: by - br,
                            width: br * 2, height: br * 2)),
                        with: .color(.white.opacity(0.55)),
                        style: StrokeStyle(lineWidth: 0.6))
                }
                // Bright surface line riding the wave.
                var surface = Path()
                let samples = 72
                surface.move(to: CGPoint(x: 0, y: surfaceY(0)))
                for i in 1...samples {
                    let u = headU * Double(i) / Double(samples)
                    surface.addLine(to: CGPoint(
                        x: width * u, y: surfaceY(u)))
                }
                glass.stroke(surface,
                             with: .color(.white.opacity(
                                0.55 + energy * 0.30)),
                             style: StrokeStyle(
                                lineWidth: 1.3, lineCap: .round,
                                lineJoin: .round))
            }
            // Glass rim + top highlight streak.
            context.stroke(tube, with: .linearGradient(
                Gradient(colors: spectrum(
                    opacity: 0.38 + energy * 0.14)),
                startPoint: .zero,
                endPoint: CGPoint(x: width, y: 0)),
                style: StrokeStyle(lineWidth: 1))
            var streak = context
            streak.clip(to: tube)
            streak.fill(Path(roundedRect: CGRect(
                x: 6, y: tubeY + 1.6, width: width - 12,
                height: 2.6), cornerRadius: 1.3),
                with: .linearGradient(
                    Gradient(colors: [
                        .white.opacity(0.55),
                        .white.opacity(0.10)]),
                    startPoint: .zero,
                    endPoint: CGPoint(x: width, y: 0)))
            // Meniscus pearl at the liquid edge.
            if headU > 0.005 {
                let pearl = CGPoint(x: headX, y: tubeY + tubeH / 2)
                let haloR = 8 + energy * 4
                context.fill(
                    Path(ellipseIn: CGRect(
                        x: pearl.x - haloR, y: pearl.y - haloR,
                        width: haloR * 2, height: haloR * 2)),
                    with: .radialGradient(
                        Gradient(colors: [
                            headColor.opacity(
                                0.20 + energy * 0.16),
                            headColor.opacity(0)]),
                        center: pearl,
                        startRadius: 0, endRadius: haloR))
                context.fill(
                    Path(ellipseIn: CGRect(
                        x: pearl.x - 4, y: pearl.y - 4,
                        width: 8, height: 8)),
                    with: .radialGradient(
                        Gradient(colors: [.white, headColor]),
                        center: CGPoint(x: pearl.x - 1.4,
                                        y: pearl.y - 1.4),
                        startRadius: 0, endRadius: 5))
                context.fill(
                    Path(ellipseIn: CGRect(
                        x: pearl.x - 2.2, y: pearl.y - 2.6,
                        width: 2.2, height: 2.2)),
                    with: .color(.white.opacity(0.95)))
            }
        }
        .frame(width: width + canvasBleedX * 2,
               height: 24 + canvasBleedY * 2)
        .offset(x: -canvasBleedX, y: -canvasBleedY)
        chorusMarker(values: values)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
    }

    /// 版本十一 日月星辰（寓意不变，电影级重做）：太阳仍是
    /// 进度头、月亮在右端随进度由弯月渐盈至满月、星辰
    /// 仍在夜空、高潮点仍是日月同辉。太阳有等离子日冕
    /// 流光、日珥弧、米粒组织与横向耀斑；月亮有珍珠
    /// 月面、月海环形山、月华环与碎银月路；银河、星云、
    /// 星座、流星与黎明光池齐备，特效拉满但压饱和保高级。
    private func sunMoonStars(values: [Double]) -> some View {
        let clock = reduceMotion ? 0 : motionPhase
        let energy = bounceEnergy(position: position)
        let headU = min(max(progress, 0), 1)
        let champagne = Color(red: 0.96, green: 0.80, blue: 0.52)
        let pearl = Color(red: 0.90, green: 0.93, blue: 0.99)
        return ZStack(alignment: .topLeading) {
        Canvas { context, _ in
            var context = context
            context.translateBy(x: canvasBleedX,
                                y: canvasBleedY)
            let ctx = drawBackdrop(
                context,
                top: Color(red: 0.045, green: 0.055, blue: 0.14),
                bottom: Color(red: 0.02, green: 0.025, blue: 0.08),
                glow: Color(red: 0.98, green: 0.68, blue: 0.36),
                energy: energy)
            // Nebula veils, violet / teal / rose, slow drift.
            for veil in 0..<3 {
                let drift = reduceMotion ? 0
                    : sin(clock * 0.05 + Double(veil) * 2.1) * 15
                let cx = Double(width) * (0.20 + Double(veil) * 0.30)
                    + drift
                let cy = veil % 2 == 0 ? 7.0 : 17.0
                var nebula = ctx
                nebula.addFilter(.blur(radius: 7))
                nebula.fill(Path(ellipseIn: CGRect(
                               x: cx - 62, y: cy - 8.5,
                               width: 124, height: 17)),
                            with: .color(
                                [Color(red: 0.38, green: 0.30,
                                       blue: 0.72),
                                 Color(red: 0.18, green: 0.50,
                                       blue: 0.60),
                                 Color(red: 0.62, green: 0.34,
                                       blue: 0.55)][veil]
                                .opacity(0.15 + energy * 0.05)))
            }
            // Milky-way band.
            for i in 0..<100 {
                let u = hash01(i * 43 + 7)
                let bandY = 17.5 - u * 11
                    + (hash01(i * 53 + 9) - 0.5) * 6.5
                let sx = u * Double(width)
                let nearSun = abs(sx - Double(headX)) < 44
                let twinkle = reduceMotion ? 0.8
                    : 0.6 + 0.4 * sin(clock * (1 + hash01(i) * 2.2)
                                      + hash01(i * 11) * 6.28)
                let r = 0.3 + hash01(i * 61) * 0.55
                ctx.fill(Path(ellipseIn: CGRect(
                            x: sx - r, y: bandY - r,
                            width: r * 2, height: r * 2)),
                         with: .color(pearl.opacity(
                            0.45 * twinkle * (nearSun ? 0.3 : 1))))
            }
            // Starfield with cross flares on the brightest.
            for i in 0..<84 {
                let sx = hash01(i * 3 + 1) * Double(width)
                let sy = 1.6 + hash01(i * 3 + 2) * 20.8
                let nearSun = abs(sx - Double(headX)) < 46
                let twinkle = reduceMotion ? 0.85
                    : 0.62 + 0.38 * sin(
                        clock * (1.4 + hash01(i) * 2.2)
                            + hash01(i * 7) * 6.28)
                let alpha = (0.32 + hash01(i * 3 + 3) * 0.62)
                    * twinkle * (nearSun ? 0.32 : 1)
                    * (0.82 + energy * 0.35)
                let r = 0.32 + hash01(i * 11) * 0.55
                ctx.fill(Path(ellipseIn: CGRect(
                            x: sx - r, y: sy - r,
                            width: r * 2, height: r * 2)),
                         with: .color(pearl.opacity(min(alpha, 0.95))))
                if i % 14 == 0 && !nearSun {
                    sparkle(ctx, center: CGPoint(x: sx, y: sy),
                            arm: 2.4 + CGFloat(energy) * 1.4,
                            color: pearl, alpha: alpha * 0.8)
                }
            }
            // Constellations.
            let constellations: [[(Double, Double)]] = [
                [(0.56, 5.5), (0.63, 9.5), (0.70, 6.5),
                 (0.77, 11)],
                [(0.14, 6), (0.21, 10.5), (0.28, 7)],
            ]
            for group in constellations {
                var links = Path()
                for (index, node) in group.enumerated() {
                    let point = CGPoint(
                        x: Double(width) * node.0, y: node.1)
                    if index == 0 { links.move(to: point) }
                    else { links.addLine(to: point) }
                }
                ctx.stroke(links,
                           with: .color(pearl.opacity(0.18)),
                           style: StrokeStyle(lineWidth: 0.65))
                for node in group {
                    let point = CGPoint(
                        x: Double(width) * node.0, y: node.1)
                    glowBlob(ctx, center: point, radius: 4.5,
                             color: pearl, alpha: 0.26)
                    ctx.fill(Path(ellipseIn: CGRect(
                                x: point.x - 1.1,
                                y: point.y - 1.1,
                                width: 2.2, height: 2.2)),
                             with: .color(pearl.opacity(0.92)))
                }
            }
            // Dawn pool travelling with the sun + horizon glow.
            // It fades out over the first/last 12% of the song:
            // a 116pt-wide ellipse centred on a sun sitting at
            // a track end was sliced by the canvas side edge
            // into a vertical cut in the page padding.
            let dawnFade = min(max(
                min(headU, 1 - headU) / 0.12, 0), 1)
            var dawn = ctx
            dawn.addFilter(.blur(radius: 6 + energy * 2.5))
            dawn.fill(Path(ellipseIn: CGRect(
                         x: headX - 40, y: -5, width: 80,
                         height: 34)),
                      with: .color(Color(red: 0.98, green: 0.62,
                                         blue: 0.32)
                          .opacity((0.14 + energy * 0.07)
                                   * dawnFade)))
            // Ecliptic thread: champagne played, dotted silver
            // ahead, comet dust trailing the sun.
            func arcY(_ u: Double) -> CGFloat {
                let lift = sin(u * .pi) * 2.2
                let wave = (levelAt(values, u) - 0.42) * 3.4
                    * (0.6 + energy * 0.6)
                return 12.6 - CGFloat(lift) - CGFloat(wave)
            }
            var arcPlayed = Path()
            var arcAhead = Path()
            let samples = 80
            for i in 0...samples {
                let u = Double(i) / Double(samples)
                let point = CGPoint(x: width * u, y: arcY(u))
                if u <= headU {
                    if i == 0 { arcPlayed.move(to: point) }
                    else { arcPlayed.addLine(to: point) }
                } else {
                    if arcAhead.isEmpty {
                        arcAhead.move(to: CGPoint(
                            x: headX, y: arcY(headU)))
                    }
                    arcAhead.addLine(to: point)
                }
            }
            ctx.stroke(arcAhead,
                       with: .color(pearl.opacity(0.30)),
                       style: StrokeStyle(lineWidth: 1,
                                          lineCap: .round,
                                          dash: [0.1, 4.2]))
            var arcGlow = ctx
            arcGlow.addFilter(.blur(radius: 2 + energy * 1.4))
            arcGlow.stroke(arcPlayed,
                           with: .color(champagne.opacity(
                               0.55 + energy * 0.28)),
                           style: StrokeStyle(lineWidth: 2.4,
                                              lineCap: .round))
            ctx.stroke(arcPlayed, with: .linearGradient(
                Gradient(colors: [
                    champagne.opacity(0.60),
                    Color(red: 1, green: 0.92, blue: 0.70)]),
                startPoint: .zero,
                endPoint: CGPoint(x: width, y: 0)),
                       style: StrokeStyle(lineWidth: 1.4,
                                          lineCap: .round))
            // Golden comet dust behind the sun.
            if !reduceMotion {
                for i in 0..<16 {
                    let back = hash01(i * 31
                                      + Int(clock * 2.4) * 13)
                        * 0.14
                    let u = headU - back
                    guard u > 0 else { continue }
                    let px = width * u
                    let py = arcY(u)
                        + CGFloat(hash01(i * 37) - 0.5) * 7
                    let r = 0.5 + hash01(i * 41) * 0.9
                    ctx.fill(Path(ellipseIn: CGRect(
                                x: px - r, y: py - r,
                                width: r * 2, height: r * 2)),
                             with: .color(champagne.opacity(
                                0.75 * (1 - back / 0.14))))
                }
            }
            // Shooting stars, two staggered cycles.
            if !reduceMotion {
                for lane in 0..<2 {
                    let period = lane == 0 ? 7.0 : 11.0
                    let cycle = (clock + Double(lane) * 3.7)
                        .truncatingRemainder(dividingBy: period)
                    if cycle < 0.7 {
                        let round = Int((clock + Double(lane) * 3.7)
                                        / period)
                        let startX = Double(width)
                            * (0.45 + hash01(round * 13 + lane * 7)
                               * 0.48)
                        let startY = 3.0
                            + hash01(round * 17 + lane) * 4
                        let t = cycle / 0.7
                        let head = CGPoint(x: startX - t * 58,
                                           y: startY + t * 11)
                        let tail = CGPoint(x: head.x + 30,
                                           y: head.y - 6)
                        var streak = Path()
                        streak.move(to: tail)
                        streak.addLine(to: head)
                        ctx.stroke(streak,
                                   with: .linearGradient(
                                    Gradient(colors: [
                                        .clear,
                                        pearl.opacity(
                                            0.85 * (1 - t))]),
                                    startPoint: tail,
                                    endPoint: head),
                                   style: StrokeStyle(
                                       lineWidth: 1.3,
                                       lineCap: .round))
                        glowBlob(ctx, center: head, radius: 5,
                                 color: pearl, alpha: 0.5 * (1 - t))
                    }
                }
            }
            // Distant mountain silhouette + cloud sea at base.
            var mountains = Path()
            mountains.move(to: CGPoint(x: 0, y: 24))
            let peaks = 26
            for i in 0...peaks {
                let u = Double(i) / Double(peaks)
                let peakY = 20.5
                    - abs(sin(u * 17 + 1.3)) * 2.6
                    - hash01(i * 7) * 1.2
                mountains.addLine(to: CGPoint(
                    x: width * u, y: peakY))
            }
            mountains.addLine(to: CGPoint(x: width, y: 24))
            mountains.closeSubpath()
            ctx.fill(mountains, with: .color(
                Color(red: 0.05, green: 0.06, blue: 0.13)
                    .opacity(0.85)))
            var cloudSea = ctx
            cloudSea.addFilter(.blur(radius: 3))
            cloudSea.fill(Path(ellipseIn: CGRect(
                             x: -20, y: 19.5,
                             width: width + 40, height: 7)),
                          with: .color(pearl.opacity(0.10)))

            featherFillEdges(ctx, bottomFrom: 18.5)
            // MARK: Moon — destination, waxing with progress
            let moonC = CGPoint(x: width - 12, y: 12)
            let moonR: CGFloat = isDragging ? 8.8 : 8.1
            let moonGlow = 0.35 + headU * 0.65
            glowBlob(ctx, center: moonC,
                     radius: moonR + 8 + CGFloat(energy) * 3,
                     color: pearl,
                     alpha: 0.20 * moonGlow + energy * 0.06)
            // 22° halo ring, breathing with the beat.
            let haloR = moonR + 3.4 + CGFloat(energy) * 1.2
            ctx.stroke(Path(ellipseIn: CGRect(
                          x: moonC.x - haloR, y: moonC.y - haloR,
                          width: haloR * 2, height: haloR * 2)),
                       with: .color(pearl.opacity(
                           0.22 * moonGlow)),
                       style: StrokeStyle(lineWidth: 0.8,
                                          dash: [3, 3.4],
                                          dashPhase: reduceMotion
                                              ? 0
                                              : CGFloat(clock * 2.4)))
            // Silver dust moon-road under the moon.
            for i in 0..<14 {
                let u = 0.78 + hash01(i * 29) * 0.20
                let sx = width * u
                let sy = 19.5 + hash01(i * 31) * 3.4
                let shimmer = reduceMotion ? 0.8
                    : 0.5 + 0.5 * sin(clock * 3.4
                                      + hash01(i * 7) * 6.28)
                let r = 0.45 + hash01(i * 37) * 0.8
                ctx.fill(Path(ellipseIn: CGRect(
                            x: sx - r, y: sy - r * 0.5,
                            width: r * 2, height: r)),
                         with: .color(pearl.opacity(
                            0.5 * shimmer * moonGlow)))
            }
            let moonDisc = Path(ellipseIn: CGRect(
                x: moonC.x - moonR, y: moonC.y - moonR,
                width: moonR * 2, height: moonR * 2))
            // Earthshine dark side.
            ctx.fill(moonDisc, with: .radialGradient(
                Gradient(colors: [
                    Color(red: 0.36, green: 0.40, blue: 0.55),
                    Color(red: 0.15, green: 0.18, blue: 0.32)]),
                center: CGPoint(x: moonC.x - 2, y: moonC.y - 2),
                startRadius: 0, endRadius: moonR * 1.5))
            // Lit phase: crescent → full as progress runs.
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
                                .opacity(0.36)))
            }
            let craters: [(Double, Double, Double)] = [
                (-0.52, 0.10, 0.12), (0.02, -0.62, 0.10),
                (0.44, -0.18, 0.11), (-0.18, 0.58, 0.09),
                (0.52, 0.48, 0.08),
            ]
            for crater in craters {
                let sx = moonC.x + moonR * CGFloat(crater.0)
                let sy = moonC.y + moonR * CGFloat(crater.1)
                let sr = moonR * CGFloat(crater.2)
                moonLit.stroke(Path(ellipseIn: CGRect(
                                  x: sx - sr, y: sy - sr,
                                  width: sr * 2, height: sr * 2)),
                               with: .color(.white.opacity(0.36)),
                               style: StrokeStyle(lineWidth: 0.65))
                moonLit.fill(Path(ellipseIn: CGRect(
                                x: sx - sr * 0.6, y: sy - sr * 0.6,
                                width: sr * 1.2, height: sr * 1.2)),
                             with: .color(Color(
                                red: 0.62, green: 0.67, blue: 0.80)
                                .opacity(0.30)))
            }
            // Bright limb.
            var limb = Path()
            limb.addArc(center: moonC, radius: moonR - 0.4,
                        startAngle: .degrees(105),
                        endAngle: .degrees(255), clockwise: false)
            ctx.stroke(limb,
                       with: .color(.white.opacity(
                           0.34 + moonGlow * 0.42)),
                       style: StrokeStyle(lineWidth: 1.1,
                                          lineCap: .round))
            // Sparkles orbiting the moon.
            for i in 0..<5 {
                let angle = Double(i) / 5 * 2 * .pi
                    + (reduceMotion ? 0 : clock * 0.35)
                let px = moonC.x + CGFloat(cos(angle)) * (haloR + 1.4)
                let py = moonC.y + CGFloat(sin(angle)) * (haloR + 1.4)
                sparkle(ctx, center: CGPoint(x: px, y: py),
                        arm: 1.9 + CGFloat(energy) * 1.1,
                        color: pearl, alpha: 0.75 * moonGlow)
            }

            // MARK: Sun — plasma head with corona streamers
            let sunC = CGPoint(x: headX, y: 12)
            let sunR: CGFloat = isDragging ? 7.2 : 6.5
            glowBlob(ctx, center: sunC,
                     radius: sunR + 11 + CGFloat(energy) * 6,
                     color: Color(red: 0.99, green: 0.72,
                                  blue: 0.38),
                     alpha: 0.40 + energy * 0.26)
            // Curved corona streamers, breathing and turning.
            for i in 0..<16 {
                let angle = Double(i) / 16 * 2 * .pi
                    + (reduceMotion ? 0 : clock * 0.10)
                let length = Double(sunR) + 3.2
                    + hash01(i * 19) * 3.4
                    + energy * 3.2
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
                streamerCtx.addFilter(.blur(radius: 1.1))
                streamerCtx.stroke(streamer,
                                   with: .color(Color(
                                       red: 1, green: 0.76,
                                       blue: 0.40)
                                       .opacity(0.42 + energy * 0.28)),
                                   style: StrokeStyle(
                                       lineWidth: 1.5,
                                       lineCap: .round))
            }
            // Prominence arcs leaping off the limb.
            for i in 0..<3 {
                let baseAngle = -2.2 + Double(i) * 1.9
                    + (reduceMotion ? 0 : sin(clock * 0.7
                                              + Double(i)) * 0.2)
                let lift = 3.4 + energy * 2.6
                var arc = Path()
                arc.move(to: CGPoint(
                    x: sunC.x + CGFloat(cos(baseAngle)) * sunR,
                    y: sunC.y + CGFloat(sin(baseAngle)) * sunR))
                arc.addQuadCurve(
                    to: CGPoint(
                        x: sunC.x + CGFloat(cos(baseAngle + 0.85))
                            * sunR,
                        y: sunC.y + CGFloat(sin(baseAngle + 0.85))
                            * sunR),
                    control: CGPoint(
                        x: sunC.x + CGFloat(cos(baseAngle + 0.42))
                            * (sunR + CGFloat(lift)),
                        y: sunC.y + CGFloat(sin(baseAngle + 0.42))
                            * (sunR + CGFloat(lift))))
                ctx.stroke(arc,
                           with: .color(Color(
                               red: 1, green: 0.66, blue: 0.34)
                               .opacity(0.70 + energy * 0.22)),
                           style: StrokeStyle(lineWidth: 1.3,
                                              lineCap: .round))
            }
            // Horizontal lens flare.
            var flare = ctx
            flare.addFilter(.blur(radius: 1.6))
            flare.fill(Path(ellipseIn: CGRect(
                          x: sunC.x - 26 - CGFloat(energy) * 10,
                          y: sunC.y - 1.1,
                          width: 52 + CGFloat(energy) * 20,
                          height: 2.2)),
                       with: .color(Color(red: 1, green: 0.86,
                                          blue: 0.58)
                           .opacity(0.38 + energy * 0.22)))
            // Sun disc: white-hot core to amber limb.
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
            // Granulation churn + two sunspots.
            var granules = ctx
            granules.clip(to: sunDisc)
            for i in 0..<30 {
                let angle = hash01(i * 41) * 6.283
                    + clock * 0.06 * (i % 2 == 0 ? 1 : -1)
                let dist = sqrt(hash01(i * 43)) * Double(sunR) * 0.86
                let gx = sunC.x + CGFloat(cos(angle) * dist)
                let gy = sunC.y + CGFloat(sin(angle) * dist)
                let gr = 0.45 + hash01(i * 47) * 0.85
                granules.fill(Path(ellipseIn: CGRect(
                                 x: gx - gr, y: gy - gr,
                                 width: gr * 2, height: gr * 2)),
                              with: .color(
                                Color(red: 0.90, green: 0.60,
                                      blue: 0.28).opacity(0.10)))
            }
            for spot in [(-0.34, 0.18), (0.30, -0.30)] {
                let sx = sunC.x + sunR * CGFloat(spot.0)
                let sy = sunC.y + sunR * CGFloat(spot.1)
                var spotCtx = granules
                spotCtx.addFilter(.blur(radius: 0.7))
                spotCtx.fill(Path(ellipseIn: CGRect(
                                x: sx - 1.15, y: sy - 0.9,
                                width: 2.3, height: 1.8)),
                             with: .color(Color(
                                 red: 0.62, green: 0.36, blue: 0.16)
                                 .opacity(0.42)))
            }
            // Chromosphere rim.
            ctx.stroke(sunDisc,
                       with: .color(Color(red: 1, green: 0.90,
                                          blue: 0.66)
                           .opacity(0.88)),
                       style: StrokeStyle(lineWidth: 0.9))
            sparkle(ctx, center: sunC,
                    arm: 5.2 + CGFloat(energy) * 2,
                    color: .white, alpha: 0.55)
        }
        .frame(width: width + canvasBleedX * 2,
               height: 24 + canvasBleedY * 2)
        .offset(x: -canvasBleedX, y: -canvasBleedY)
        chorusMarker(values: values)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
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
            case .mirroredGradient:
                return max(Int(width / 5), 1)
            case .rainbowMarquee, .sunMoonStars:
                return 64
            case .dotMatrix:
                return max(Int(width / 7), 1)
            case .gildedLine:
                return max(Int(width / 6), 1)
            case .flowingRibbon, .auroraGlass, .neonTrack, .inkGold:
                return 56
            case .stardust:
                return max(Int(width / 6), 1)
            case .icePrism:
                return max(Int(width / 9), 1)
            }
        }()
        let values = barValues(count: count)
        return Group {
            switch style {
            case .mirroredGradient: mirroredGradient(values: values)
            case .dotMatrix: dotMatrix(values: values)
            case .flowingRibbon: flowingRibbon(values: values)
            case .auroraGlass: auroraGlass(values: values)
            case .gildedLine: gildedLine(values: values)
            case .stardust: stardust(values: values)
            case .neonTrack: neonTrack(values: values)
            case .inkGold: inkGold(values: values)
            case .icePrism: icePrism(values: values)
            case .rainbowMarquee: rainbowMarquee(values: values)
            case .sunMoonStars: sunMoonStars(values: values)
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
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25),
                   value: style)
        .onAppear {
            morphBlend = nil
            startedWithoutPeaks = !hasMeasuredPeaks
        }
        .onChange(of: player.currentTrack?.id) { _ in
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

// MARK: - Scrubber (iMusic NowPlayingScrubber, white-on-dark variant)

struct IMusicScrubber: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var settings = SettingsManager.shared
    @AppStorage(PlayerAppearanceKeys.colorTheme)
    private var playerThemeRaw = PlayerColorTheme.classicBlue.rawValue
    private var playerTheme: PlayerColorTheme {
        PlayerColorTheme(rawValue: playerThemeRaw) ?? .classicBlue
    }
    let showsRemainingTime: Bool
    let onSeek: (() -> Void)?

    @State private var isHovering = false
    @State private var isDragging = false
    @State private var dragProgress: Double = 0
    @State private var dragTrackID: Int?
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

    init(
        showsRemainingTime: Bool = false,
        isMenuOpen: Binding<Bool> = .constant(false),
        onSeek: (() -> Void)? = nil
    ) {
        self.showsRemainingTime = showsRemainingTime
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
            paused: !player.isPlaying
        )) { _ in
            scrubberContent(position: IMusicPlaybackPositionPolicy.displayPosition(
                isPlaying: player.isPlaying,
                isSeeking: player.isScrubbing,
                livePosition: player.livePlaybackTime,
                publishedPosition: player.progress
            ))
        }
        .onChange(of: player.currentTrack?.id) { _ in cancelScrubbing() }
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
                    DancingWaveformBars(
                        width: width, progress: progress,
                        position: position,
                        isDragging: isDragging,
                        chorusFraction: chorusTime.flatMap {
                            player.duration > 0
                                ? $0 / player.duration : nil })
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
                }
                .animation(.spring(response: 0.26, dampingFraction: 0.82), value: isDragging)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard player.duration > 0, width > 0 else { return }
                            if !isDragging {
                                dragTrackID = player.currentTrack?.id
                                isDragging = true
                                player.isScrubbing = true
                            }
                            guard dragTrackID == player.currentTrack?.id else {
                                cancelScrubbing()
                                return
                            }
                            dragProgress = min(max(value.location.x / width, 0), 1) * player.duration
                        }
                        .onEnded { _ in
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
            .frame(height: 24)
            .onHover { hovering in
                withAnimation(AppAnimation.quick) { isHovering = hovering }
            }

            HStack(alignment: .center, spacing: 8) {
                Text(Formatters.duration(isDragging ? dragProgress : position))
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
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(playerTheme.gradient.opacity(0.88), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .frame(minHeight: 32)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(player.isAutoMixTransitioning ? 0 : 1)
                .accessibilityHidden(player.isAutoMixTransitioning)
                .disabled(player.isAutoMixTransitioning)
                .accessibilityLabel("选择播放音质，当前为\(qualityDisplayName)")
                .qualityFloatingPanel(
                    isPresented: isMenuOpen && !player.isAutoMixTransitioning,
                    rows: qualityPanelRows,
                    statusText: isLoadingQualities
                        ? String(localized: "正在获取音质…")
                        : (availableQualities.isEmpty
                            ? String(localized: "当前音源暂无可切换音质") : nil))
                Spacer()
                Text(showsRemainingTime
                     ? "−\(Formatters.duration(max(player.duration - (isDragging ? dragProgress : position), 0)))"
                     : Formatters.duration(player.duration))
            }
            .overlay {
                // MeloX swaps the pill and the quality menu in this
                // center slot with a 0.25s animation; the menu above
                // is only hidden (not removed), so the row keeps the
                // menu label's height and nothing jumps.
                if player.isAutoMixTransitioning {
                    AutoMixTransitionStatusPill()
                }
            }
            // MeloX's `.smooth(duration: 0.25)`; the spring below is
            // the codebase's iOS 16 fallback for it (see
            // PortraitPageMotion.smooth).
            .animation(.spring(response: 0.25, dampingFraction: 1), value: player.isAutoMixTransitioning)
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.56))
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

// MARK: - Volume (iMusic CompactVolumeControl, iOS)

private struct IMusicVolumeControl: View {
    @EnvironmentObject private var settings: SettingsManager
    @AppStorage(PlayerAppearanceKeys.colorTheme)
    private var playerThemeRaw = PlayerColorTheme.classicBlue.rawValue
    private var playerTheme: PlayerColorTheme {
        PlayerColorTheme(rawValue: playerThemeRaw) ?? .classicBlue
    }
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
        HStack(spacing: 11) {
            Image(systemName: "speaker.fill")
                .font(.caption2)
            GeometryReader { geo in
                let width = geo.size.width
                let level = CGFloat(isDragging ? dragLevel : self.level)
                let trackHeight: CGFloat = isDragging ? 11 : 7
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(0.22))
                        .frame(height: trackHeight)
                    Capsule()
                        .fill(playerTheme.gradient.opacity(isDragging ? 1 : 0.92))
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
                .font(.caption)
        }
        .foregroundStyle(playerTheme.secondary.opacity(0.95))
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

    @State private var isAirPlayActive = false

    var body: some View {
        IMusicRoutePickerRepresentable(request: request)
            .frame(width: diameter, height: diameter)
            .background(background, in: Circle())
            .overlay {
                // AVRoutePickerView draws its AirPlay glyph at a fixed
                // regular weight and offers no weight API, so its glyph
                // stays hidden (clear tints — the same trick
                // AnchoredAirPlayPicker uses) and the same `airplayaudio`
                // symbol is drawn here instead. Size stays `glyphSize`
                // (20pt, matching the 20pt symbols on either side per the
                // 1.0.2 size fix); weight is bold, whose stroke is ~1.9x
                // regular — Apple Music's glyph measures ~1.8x the stock
                // picker's stroke in the user's screenshots.
                Image(systemName: "airplayaudio")
                    .font(.system(size: glyphSize, weight: .bold))
                    .foregroundStyle(isAirPlayActive ? Theme.accent : tint)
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

private struct IMusicRoutePickerRepresentable: UIViewRepresentable {
    let request: Int

    final class Coordinator {
        var request: Int
        init(request: Int) { self.request = request }
    }

    func makeCoordinator() -> Coordinator { Coordinator(request: request) }

    /// The picker is kept only as the route-presentation mechanism: its own
    /// glyph is hidden (clear tints) and the visible glyph is the bold SF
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
