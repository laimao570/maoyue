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
        var urlString = track.album.picUrl
        if urlString == nil {
            let query = [track.name, track.artistNames].filter { !$0.isEmpty }.joined(separator: " ")
            let result = try? await NeteaseAPI.search(query, type: .songs, limit: 6)
            guard !Task.isCancelled, player.currentTrack?.id == trackID else { return }
            if let result,
               let match = result.songs?.first(where: { $0.name == track.name }) ?? result.songs?.first {
                urlString = match.album.picUrl
            }
        }
        guard let urlString, let url = urlString.resizedImageURL(1536) else {
            guard !Task.isCancelled, player.currentTrack?.id == trackID else { return }
            setArtwork(nil)
            return
        }
        let cachedImage = await ImageCache.shared.image(for: url)
        guard !Task.isCancelled, player.currentTrack?.id == trackID else { return }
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
                            .disabled(!LyricPiPController.isSupported)
                            .accessibilityLabel("画中画悬浮歌词")
                            .accessibilityValue(
                                !LyricPiPController.isSupported
                                ? "此设备不支持画中画"
                                : lyricPiP.isActive ? "已开启" : "已关闭")
                            .accessibilityIdentifier("lyricPictureInPicture")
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
        }
        .frame(maxWidth: 360)
    }

    private func accessoryGlyph(_ systemName: String, isActive: Bool) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 20, weight: .medium))
            .foregroundStyle(.white.opacity(isActive ? 1 : 0.78))
            .frame(width: 44, height: 44)
            .background {
                if isActive {
                    Circle().fill(.white.opacity(0.28))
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
        .foregroundStyle(.white)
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
                .font(.system(size: 44, weight: .regular))
                .foregroundStyle(.white)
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
                            .foregroundStyle(.white.opacity(liked ? 1 : 0.9))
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
                        lyricEnabled: settings.lyricCoverEnabled
                    )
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
        let peekable = artwork.modifier(CoverPeekModifier(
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
            GeometryReader { geometry in
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 24) {
                            // Fixed headroom (see lyricTopHeadroom): the first
                            // line already sits on the reading target, so the
                            // opening lines no longer leave half the screen blank.
                            Color.clear.frame(height: lyricTopHeadroom)
                            ForEach(lyrics.lines) { line in
                                bigLyricLine(line, isActive: line.id == activeIndex)
                                    .id(line.id)
                            }
                            Color.clear.frame(height: geometry.size.height * 0.78)
                        }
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
        guard let activeIndex else { return 1.6 }
        let distance = CGFloat(abs(lineID - activeIndex))
        return min(1.0 + (distance - 1) * 0.8, 3.4)
    }

    private func bigLyricLine(_ line: LyricLine, isActive: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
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
        .multilineTextAlignment(.leading)
        .scaleEffect(isActive ? Self.activeLyricScale : 1, anchor: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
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
    /// Placeholder→measured morph. `nil` until measured peaks
    /// arrive after the placeholder was already on screen; see
    /// `waveformBlend`.
    @State private var morphBlend: Double?
    /// True when this appearance/track started without measured
    /// peaks, so their later arrival morphs in instead of snapping.
    @State private var startedWithoutPeaks = false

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

    /// How hard the bars dance right now, 0...1. Real band levels
    /// from `AudioSpectrum` when its tap is live (bass bands weigh
    /// most — that is where the beat reads); before the tap is
    /// live, or for an untappable source, a pseudo-beat locked to
    /// the playback clock so it still starts/stops/seeks with the
    /// song. Paused or Reduce Motion: 0, bars rest at base height.
    private func bounceEnergy(position: TimeInterval) -> Double {
        guard player.isPlaying, !reduceMotion else { return 0 }
        let spectrum = AudioSpectrum.shared
        if spectrum.tapState == .tapped, spectrum.isLive {
            let bass = max(Double(spectrum.backgroundLevel(at: 0)),
                           Double(spectrum.backgroundLevel(at: 1)))
            let rest = (2..<AudioSpectrum.backgroundBandCount)
                .map { Double(spectrum.backgroundLevel(at: $0)) }
                .max() ?? 0
            return min(max(bass * 0.75 + rest * 0.45, 0), 1)
        }
        let beat = 0.5 + 0.5 * sin(position * 2 * .pi * 2.1)
        return 0.3 + 0.7 * beat * beat
    }

    // MARK: - Progress styles （十版可切换，设置 › 外观、歌词与交互）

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
                position * 2 * .pi * 2.1 - Double(index) * 0.55)
            return base * (1 + energy * 0.38 * ripple)
        }
    }

    /// One shared track geometry for every style: the track always
    /// spans x = 0...width at height 24, slot centres are spread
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
                            .frame(width: 4, height: 24)
                        Capsule().fill(.white)
                            .frame(width: 1.4, height: 18)
                    }
                    .shadow(color: gradientColor(Self.bluePurplePink, 0.5)
                        .opacity(0.8), radius: 4)
                    .offset(x: x - 2, y: 0)
                case .dotMatrix:
                    // One enlarged column of the matrix itself.
                    VStack(spacing: 1.8) {
                        ForEach(0..<5, id: \.self) { row in
                            Circle()
                                .fill(gradientColor(
                                    Self.cyanPurple,
                                    Double(row) / 4))
                                .frame(width: row == 2 ? 6 : 4.4,
                                       height: row == 2 ? 6 : 4.4)
                        }
                    }
                    .frame(width: 12, height: 24)
                    .shadow(color: gradientColor(Self.cyanPurple, 0.5)
                        .opacity(0.8), radius: 4)
                    .offset(x: x - 6, y: 0)
                case .flowingRibbon:
                    // A droplet riding the ribbon curve.
                    let y = curveY(values: values, amplitude: 8,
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
                            .frame(width: 2.4, height: 2.4)
                            .offset(x: -1.4, y: 1.8)
                    }
                    .frame(width: 10, height: 12)
                    .shadow(color: gradientColor(Self.blueCyan, 1)
                        .opacity(0.85), radius: 4)
                    .offset(x: x - 5, y: y - 11)
                case .auroraGlass:
                    // Aurora orb with a soft halo.
                    ZStack {
                        Circle()
                            .fill(gradientColor(Self.aurora, 0.5)
                                .opacity(0.45))
                            .frame(width: 20, height: 20).blur(radius: 5)
                        Circle()
                            .fill(LinearGradient(
                                colors: [gradientColor(Self.aurora, 0),
                                         gradientColor(Self.aurora, 1)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing))
                            .frame(width: 9, height: 9)
                        Circle().fill(.white.opacity(0.85))
                            .frame(width: 3, height: 3)
                            .offset(x: -1.6, y: -1.6)
                    }
                    .frame(width: 20, height: 24)
                    .offset(x: x - 10, y: 0)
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
                            .frame(width: 10, height: 10)
                        Circle().stroke(.white.opacity(0.75),
                                        lineWidth: 0.8)
                            .frame(width: 10, height: 10)
                    }
                    .shadow(color: gradientColor(Self.champagne, 0.5)
                        .opacity(0.9), radius: 5)
                    .offset(x: x - 5, y: 7)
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
                    .fill(.white)
                    .frame(width: 14, height: 14)
                    .shadow(color: .white.opacity(0.95), radius: 6)
                    .offset(x: x - 7, y: 5)
                case .neonTrack:
                    // Neon light slit bridging the twin rails.
                    ZStack {
                        Capsule()
                            .fill(gradientColor(Self.neon, 0.5)
                                .opacity(0.55))
                            .frame(width: 9, height: 22).blur(radius: 4)
                        Capsule()
                            .fill(LinearGradient(
                                colors: [gradientColor(Self.neon, 0),
                                         gradientColor(Self.neon, 1)],
                                startPoint: .top, endPoint: .bottom))
                            .frame(width: 3.4, height: 20)
                        Capsule().fill(.white)
                            .frame(width: 1.2, height: 15)
                    }
                    .frame(width: 12, height: 24)
                    .offset(x: x - 6, y: 0)
                case .inkGold:
                    // Gold seal stamped on the ridge.
                    let y = curveY(values: values, amplitude: 8,
                                   at: chorusFraction)
                    ZStack {
                        RoundedRectangle(cornerRadius: 2.5,
                                         style: .continuous)
                            .fill(gradientColor(Self.champagne, 0.5))
                            .frame(width: 10, height: 10)
                        RoundedRectangle(cornerRadius: 2.5,
                                         style: .continuous)
                            .stroke(.white.opacity(0.8), lineWidth: 0.8)
                            .frame(width: 10, height: 10)
                        Circle().fill(.white.opacity(0.9))
                            .frame(width: 2.6, height: 2.6)
                    }
                    .rotationEffect(.degrees(45))
                    .shadow(color: gradientColor(Self.champagne, 0.5)
                        .opacity(0.85), radius: 4)
                    .offset(x: x - 5, y: y - 5)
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
                    .frame(width: 12, height: 22)
                    .shadow(color: gradientColor(Self.prism, 0.5)
                        .opacity(0.9), radius: 5)
                    .offset(x: x - 6, y: 1)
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
                                lineWidth: 2)
                            .frame(width: 13, height: 13)
                        Circle().fill(.white.opacity(0.92))
                            .frame(width: 4, height: 4)
                        Circle().fill(.white.opacity(0.9))
                            .frame(width: 2, height: 2)
                            .offset(x: -2.6, y: -2.6)
                    }
                    .shadow(color: .white.opacity(0.7), radius: 4)
                    .offset(x: x - 6.5, y: 5.5)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    /// 版本一 镜像渐变：上下两半镜像柱（中间留缝）蓝→紫→粉，
    /// 白色竖线头。形态是「双排镜像」，与其余九版不同。
    private func mirroredGradient(values: [Double]) -> some View {
        let count = values.count
        let slot = width / CGFloat(max(count, 1))
        return ZStack(alignment: .topLeading) {
            Rectangle().fill(tint.opacity(0.14))
                .frame(width: width, height: 1)
                .offset(y: 11.5)
            ForEach(0..<count, id: \.self) { index in
                let half = min(11, max(2.5, CGFloat(values[index])
                                       * (isDragging ? 10.5 : 9)))
                let color = played(index, count)
                    ? gradientColor(Self.bluePurplePink,
                                    slotFraction(index, count))
                    : tint.opacity(0.20)
                Capsule().fill(color)
                    .frame(width: min(3.2, slot * 0.62), height: half)
                    .offset(x: slotCenter(index, count)
                                - min(3.2, slot * 0.62) / 2,
                            y: 11 - half)
                Capsule().fill(color.opacity(0.72))
                    .frame(width: min(3.2, slot * 0.62), height: half)
                    .offset(x: slotCenter(index, count)
                                - min(3.2, slot * 0.62) / 2,
                            y: 13)
            }
            chorusMarker(values: values)
            Capsule().fill(.white)
                .frame(width: 2.5, height: 24)
                .shadow(color: .white.opacity(0.8), radius: 3)
                .offset(x: headX - 1.25, y: 0)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
    }

    /// 版本二 点阵波形：5 行点阵按律动点亮 + 空心圈头。
    /// 形态是「规则网格点阵」，列距按全宽均分。
    private func dotMatrix(values: [Double]) -> some View {
        let count = values.count
        return ZStack(alignment: .topLeading) {
            ForEach(0..<count, id: \.self) { index in
                let lit = Int((min(values[index], 1.2) / 1.2 * 5)
                    .rounded())
                VStack(spacing: 1.8) {
                    ForEach(0..<5, id: \.self) { row in
                        let on = (4 - row) < lit
                        Circle()
                            .fill(on
                                  ? gradientColor(
                                        Self.cyanPurple,
                                        slotFraction(index, count))
                                      .opacity(played(index, count)
                                               ? 1 : 0.30)
                                  : tint.opacity(0.10))
                            .frame(width: 3.2, height: 3.2)
                    }
                }
                .offset(x: slotCenter(index, count) - 1.6, y: 0.4)
            }
            chorusMarker(values: values)
            Circle().stroke(.white, lineWidth: 1.6)
                .frame(width: 11, height: 11)
                .offset(x: headX - 5.5, y: 6.5)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
    }

    /// Smooth top-edge path through `values` inside `rect`,
    /// shared by the curve styles. Endpoints sit exactly on the
    /// shared track bounds x = 0 and x = width.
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

    /// 版本三 流光丝带：实心丝绸带面（曲线 + 面积填充）+
    /// 发光点。形态是「整幅带面」，不是线条。
    private func flowingRibbon(values: [Double]) -> some View {
        let rect = CGRect(x: 0, y: 0, width: width, height: 24)
        let curve = curvePath(values: values, in: rect, amplitude: 8)
        var area = curve
        area.addLine(to: CGPoint(x: width, y: 24))
        area.addLine(to: CGPoint(x: 0, y: 24))
        area.closeSubpath()
        return ZStack(alignment: .topLeading) {
            area.fill(LinearGradient(
                colors: [gradientColor(Self.blueCyan, 0).opacity(0.16),
                         gradientColor(Self.blueCyan, 1).opacity(0.04)],
                startPoint: .top, endPoint: .bottom))
                .frame(width: width, height: 24)
            area.fill(LinearGradient(
                colors: [gradientColor(Self.blueCyan, 0).opacity(0.50),
                         gradientColor(Self.blueCyan, 1).opacity(0.12)],
                startPoint: .top, endPoint: .bottom))
                .frame(width: width, height: 24)
                .mask(playedMask)
            curve.stroke(LinearGradient(
                colors: [gradientColor(Self.blueCyan, 0),
                         gradientColor(Self.blueCyan, 1)],
                startPoint: .leading, endPoint: .trailing),
                style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .frame(width: width, height: 24)
            chorusMarker(values: values)
            Circle().fill(.white).frame(width: 7, height: 7)
                .shadow(color: Color(red: 0.25, green: 0.78, blue: 1),
                        radius: 5)
                .offset(x: headX - 3.5,
                        y: curveY(values: values, amplitude: 8) - 3.5)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
    }

    /// 版本四 极光玻璃：三层错相极光纱带柔光晕染 + 玻璃
    /// 高光线。形态是「多层透光纱」，无实心填充。
    private func auroraGlass(values: [Double]) -> some View {
        let rect = CGRect(x: 0, y: 0, width: width, height: 24)
        let auroraGradient = LinearGradient(
            colors: [gradientColor(Self.aurora, 0),
                     gradientColor(Self.aurora, 0.5),
                     gradientColor(Self.aurora, 1)],
            startPoint: .leading, endPoint: .trailing)
        return ZStack(alignment: .topLeading) {
            ForEach([-4.5, 0, 4.5], id: \.self) { dy in
                curvePath(values: values, in: rect, amplitude: 6.5,
                          yOffset: dy)
                    .stroke(auroraGradient.opacity(dy == 0 ? 0.85 : 0.38),
                            style: StrokeStyle(
                                lineWidth: dy == 0 ? 3.2 : 5,
                                lineCap: .round))
                    .frame(width: width, height: 24)
                    .blur(radius: dy == 0 ? 1.2 : 3.5)
            }
            curvePath(values: values, in: rect, amplitude: 6.5)
                .stroke(.white.opacity(0.65),
                        style: StrokeStyle(lineWidth: 0.7, lineCap: .round))
                .frame(width: width, height: 24)
                .offset(y: -1.6)
            chorusMarker(values: values)
            ZStack {
                Circle().fill(gradientColor(Self.aurora, progress)
                    .opacity(0.45))
                    .frame(width: 20, height: 20).blur(radius: 6)
                Circle().fill(.white).frame(width: 7, height: 7)
            }
            .offset(x: headX - 10,
                    y: curveY(values: values, amplitude: 6.5) - 10)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
    }

    /// 版本五 鎏金细线：稀疏香槟金刻度 + 一根金线贯穿全宽
    /// （已播亮、未播淡）+ 金珠头。形态是「刻度 + 线」。
    private func gildedLine(values: [Double]) -> some View {
        let count = values.count
        return ZStack(alignment: .topLeading) {
            Rectangle().fill(tint.opacity(0.16))
                .frame(width: width, height: 1.2)
                .offset(y: 11.4)
            ForEach(0..<count, id: \.self) { index in
                let h = min(22, max(3, CGFloat(values[index])
                                    * (isDragging ? 19 : 16)))
                Capsule()
                    .fill(played(index, count)
                          ? gradientColor(Self.champagne,
                                          slotFraction(index, count))
                          : tint.opacity(0.18))
                    .frame(width: 1.7, height: h)
                    .offset(x: slotCenter(index, count) - 0.85,
                            y: 12 - h / 2)
            }
            Rectangle()
                .fill(LinearGradient(
                    colors: [gradientColor(Self.champagne, 0),
                             gradientColor(Self.champagne, 1)],
                    startPoint: .leading, endPoint: .trailing))
                .frame(width: headX, height: 1.6)
                .offset(y: 11.2)
            chorusMarker(values: values)
            Circle()
                .fill(LinearGradient(
                    colors: [.white, gradientColor(Self.champagne, 0.5)],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 8, height: 8)
                .shadow(color: gradientColor(Self.champagne, 0.5)
                    .opacity(0.8), radius: 4)
                .offset(x: headX - 4, y: 8)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
    }

    /// 版本六 星尘：星点不规则散布 + 星座连线，播放处闪烁。
    /// 形态是「散点星野」，不是规则点阵。
    private func stardust(values: [Double]) -> some View {
        let count = values.count
        func starY(_ index: Int) -> CGFloat {
            let spread = CGFloat(min(values[index], 1.25)) * 8.5
            // Deterministic scatter: alternate above/below centre
            // with a per-star phase so no two rows line up.
            let phase = sin(Double(index) * 2.399963) // golden angle
            return 12 + CGFloat(phase) * spread
        }
        return ZStack(alignment: .topLeading) {
            // Faint constellation thread through the upper stars.
            Path { path in
                var started = false
                for index in stride(from: 0, to: count, by: 4) {
                    let point = CGPoint(x: slotCenter(index, count),
                                        y: starY(index))
                    if started { path.addLine(to: point) }
                    else { path.move(to: point); started = true }
                }
            }
            .stroke(.white.opacity(0.14),
                    style: StrokeStyle(lineWidth: 0.7, lineCap: .round))
            .frame(width: width, height: 24)
            ForEach(0..<count, id: \.self) { index in
                let twinkle = 0.55 + 0.45 * sin(
                    position * 5 + Double(index) * 1.7)
                let nearHead = abs(slotFraction(index, count)
                                   - progress) < 0.06
                let size: CGFloat = nearHead ? 4.5 : 2.6
                Circle()
                    .fill(.white.opacity(
                        played(index, count)
                            ? 0.35 + 0.6 * twinkle : 0.16))
                    .frame(width: size, height: size)
                    .shadow(color: .white.opacity(nearHead ? 0.9 : 0),
                            radius: 4)
                    .offset(x: slotCenter(index, count) - size / 2,
                            y: starY(index) - size / 2)
            }
            chorusMarker(values: values)
            Circle().fill(.white).frame(width: 6, height: 6)
                .shadow(color: .white, radius: 6)
                .offset(x: headX - 3, y: 9)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
    }

    /// 版本七 霓虹光轨：上下双轨霓虹管，已播强光、未播暗轨。
    /// 形态是「双平行光轨」，不是单曲线。
    private func neonTrack(values: [Double]) -> some View {
        let rect = CGRect(x: 0, y: 0, width: width, height: 24)
        let neonGradient = LinearGradient(
            colors: [gradientColor(Self.neon, 0),
                     gradientColor(Self.neon, 0.5),
                     gradientColor(Self.neon, 1)],
            startPoint: .leading, endPoint: .trailing)
        return ZStack(alignment: .topLeading) {
            ForEach([-3.6, 3.6], id: \.self) { dy in
                let rail = curvePath(values: values, in: rect,
                                     amplitude: 5.5, yOffset: dy)
                rail.stroke(tint.opacity(0.16),
                            style: StrokeStyle(lineWidth: 2.4,
                                               lineCap: .round))
                    .frame(width: width, height: 24)
                rail.stroke(neonGradient,
                            style: StrokeStyle(lineWidth: 3.2,
                                               lineCap: .round))
                    .frame(width: width, height: 24)
                    .blur(radius: 4)
                    .mask(playedMask)
                rail.stroke(neonGradient,
                            style: StrokeStyle(lineWidth: 1.9,
                                               lineCap: .round))
                    .frame(width: width, height: 24)
                    .mask(playedMask)
                rail.stroke(.white.opacity(0.85),
                            style: StrokeStyle(lineWidth: 0.7,
                                               lineCap: .round))
                    .frame(width: width, height: 24)
                    .mask(playedMask)
            }
            chorusMarker(values: values)
            Circle().fill(.white).frame(width: 8, height: 8)
                .shadow(color: gradientColor(Self.neon, progress),
                        radius: 7)
                .offset(x: headX - 4,
                        y: curveY(values: values, amplitude: 5.5) - 4)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
    }

    /// 版本八 墨金山水：远山 + 近山双层水墨剪影，已播段
    /// 金色晕染 + 金线描山脊。形态是「层叠山峦剪影」。
    private func inkGold(values: [Double]) -> some View {
        let rect = CGRect(x: 0, y: 0, width: width, height: 24)
        let ridge = curvePath(values: values, in: rect, amplitude: 8)
        let farRidge = curvePath(
            values: values.map { $0 * 0.55 + 0.18 },
            in: rect, amplitude: 8, yOffset: -2.5)
        func silhouette(_ curve: Path) -> Path {
            var area = curve
            area.addLine(to: CGPoint(x: width, y: 24))
            area.addLine(to: CGPoint(x: 0, y: 24))
            area.closeSubpath()
            return area
        }
        let gold = gradientColor(Self.champagne, 0.5)
        return ZStack(alignment: .topLeading) {
            silhouette(farRidge).fill(tint.opacity(0.10))
                .frame(width: width, height: 24)
            silhouette(ridge).fill(tint.opacity(0.20))
                .frame(width: width, height: 24)
            silhouette(ridge).fill(gold.opacity(0.32))
                .frame(width: width, height: 24)
                .mask(playedMask)
            // Mist band between the two ranges.
            Rectangle().fill(.white.opacity(0.10))
                .frame(width: width, height: 3)
                .blur(radius: 2)
                .offset(y: 13)
            ridge.stroke(tint.opacity(0.45),
                         style: StrokeStyle(lineWidth: 1.2,
                                            lineCap: .round))
                .frame(width: width, height: 24)
            ridge.stroke(gold,
                         style: StrokeStyle(lineWidth: 2,
                                            lineCap: .round))
                .frame(width: width, height: 24)
                .mask(playedMask)
            chorusMarker(values: values)
            Circle().fill(gold).frame(width: 7, height: 7)
                .shadow(color: gold.opacity(0.9), radius: 4)
                .offset(x: headX - 3.5,
                        y: curveY(values: values, amplitude: 8) - 3.5)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
    }

    /// 版本九 冰晶棱镜：菱形切面阵列 + 冰蓝折射高光。
    /// 形态是「菱形晶体阵」，菱心按全宽均分。
    private func icePrism(values: [Double]) -> some View {
        let count = values.count
        let slot = width / CGFloat(max(count, 1))
        let diamondW = min(9, slot * 0.92)
        return ZStack(alignment: .topLeading) {
            ForEach(0..<count, id: \.self) { index in
                let h = min(24, max(6, CGFloat(values[index])
                                    * (isDragging ? 21 : 18)))
                let color = played(index, count)
                    ? gradientColor(Self.prism,
                                    slotFraction(index, count))
                    : tint.opacity(0.20)
                ZStack(alignment: .topLeading) {
                    Path { path in
                        path.move(to: CGPoint(x: diamondW / 2, y: 0))
                        path.addLine(to: CGPoint(x: diamondW, y: h / 2))
                        path.addLine(to: CGPoint(x: diamondW / 2, y: h))
                        path.addLine(to: CGPoint(x: 0, y: h / 2))
                        path.closeSubpath()
                    }
                    .fill(color)
                    if played(index, count) {
                        Path { path in
                            path.move(to: CGPoint(x: diamondW / 2, y: 0))
                            path.addLine(to: CGPoint(x: diamondW,
                                                     y: h / 2))
                            path.addLine(to: CGPoint(x: diamondW / 2,
                                                     y: h / 2))
                            path.closeSubpath()
                        }
                        .fill(.white.opacity(0.45))
                    }
                }
                .frame(width: diamondW, height: h)
                .offset(x: slotCenter(index, count) - diamondW / 2,
                        y: 12 - h / 2)
            }
            chorusMarker(values: values)
            Circle().fill(.white).frame(width: 7, height: 7)
                .shadow(color: gradientColor(Self.prism, progress),
                        radius: 6)
                .offset(x: headX - 3.5, y: 8.5)
        }
        .frame(width: width, height: 24, alignment: .topLeading)
    }

    /// 版本十 彩虹琉璃：换思路——不再是带子，是一支玻璃管。
    /// 已播段是管内虹彩液体，液面随音律晃荡（节拍越大浪
    /// 越高），弯月面在进度头处发亮，管身有玻璃高光与管下
    /// 焦散彩光；未播段是空管，只透出极淡的虹影。宝石色调
    /// 压饱和，液体有纵向光影与内发光，暂停液面静止，
    /// 减弱动态效果液面平直。
    private func rainbowMarquee(values: [Double]) -> some View {
        let clock = reduceMotion ? 0 : position
        let energy = bounceEnergy(position: position)
        func level(_ u: Double) -> Double {
            guard values.count > 1 else { return 0.5 }
            let x = u * Double(values.count - 1)
            let i = min(Int(x), values.count - 2)
            let f = x - Double(i)
            func tap(_ j: Int) -> Double {
                values[min(max(j, 0), values.count - 1)]
            }
            let smooth = (tap(i - 1) + tap(i) * 2 + tap(i + 1)) / 4
            let next = (tap(i) + tap(i + 1) * 2 + tap(i + 2)) / 4
            return min(smooth + (next - smooth) * f, 1.4)
        }
        let headU = min(max(progress, 0), 1)
        let headX = width * headU
        // Glass tube geometry.
        let tubeY: CGFloat = isDragging ? 3 : 4.5
        let tubeH: CGFloat = isDragging ? 18 : 15
        let tube = Path(roundedRect: CGRect(x: 0, y: tubeY,
                                            width: width,
                                            height: tubeH),
                        cornerRadius: tubeH / 2)
        // Liquid surface: sloshing wave, amplitude from the
        // song level plus live beat energy — obvious rhythm.
        func surfaceY(_ u: Double) -> CGFloat {
            let lv = level(u)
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
            // Meniscus: surface climbs the glass at the head.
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
            // Caustic rainbow light pooled under the tube,
            // breathing with the beat.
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
            context.fill(tube, with: .color(
                tint.opacity(0.07)))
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
                // Liquid shading: lit surface, deep bottom.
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
                // Bright surface line riding the wave.
                var surface = Path()
                let samples = 72
                surface.move(to: CGPoint(x: 0,
                                         y: surfaceY(0)))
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
            context.stroke(tube, with: .color(
                tint.opacity(0.28 + energy * 0.12)),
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
                let pearl = CGPoint(
                    x: headX, y: tubeY + tubeH / 2)
                let haloR = 8 + energy * 4
                context.fill(
                    Path(ellipseIn: CGRect(
                        x: pearl.x - haloR, y: pearl.y - haloR,
                        width: haloR * 2, height: haloR * 2)),
                    with: .color(headColor.opacity(
                        0.18 + energy * 0.16)))
                context.fill(
                    Path(ellipseIn: CGRect(
                        x: pearl.x - 4, y: pearl.y - 4,
                        width: 8, height: 8)),
                    with: .radialGradient(
                        Gradient(colors: [.white, headColor]),
                        center: CGPoint(x: pearl.x - 1.4,
                                        y: pearl.y - 1.4),
                        startRadius: 0, endRadius: 5))
            }
        }
        .frame(width: width, height: 24)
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
            case .rainbowMarquee:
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
            }
        }
        .frame(width: width, height: 24, alignment: .topLeading)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25),
                   value: player.isPlaying)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25),
                   value: style)
        .onAppear {
            morphBlend = nil
            startedWithoutPeaks = !hasMeasuredPeaks
        }
        .onChange(of: player.currentTrack?.id) { _ in
            morphBlend = nil
            startedWithoutPeaks = !hasMeasuredPeaks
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
                        .foregroundStyle(.white.opacity(0.78))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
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
                        .fill(.white.opacity(isDragging ? 1 : 0.72))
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
        .foregroundStyle(.white.opacity(0.7))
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
/// The `MPVolumeView` is **not** kept in the view hierarchy: a slider-bearing
/// `MPVolumeView` in the hierarchy tells iOS to suppress the system volume
/// HUD, so dragging the bar never showed it. Instead the view is only added
/// to the key window long enough for its slider to be created, then taken
/// back out — the slider is held alive and keeps working for writes, and
/// with nothing suppressing it iOS shows the system HUD on volume changes
/// (the flutter_volume_controller `showSystemUI` pattern).
@MainActor
private final class IMusicSystemVolume: ObservableObject {
    @Published private(set) var level: Float = AVAudioSession.sharedInstance().outputVolume
    private var observation: NSKeyValueObservation?
    private var pollTask: Task<Void, Never>?
    private var lastLocalSet: TimeInterval = 0
    /// Held strongly: the view is out of the hierarchy (so the HUD is not
    /// suppressed) but its slider must stay alive for writes.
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
        guard let slider else { return }
        let clamped = min(max(value, 0), 1)
        lastLocalSet = ProcessInfo.processInfo.systemUptime
        level = clamped
        slider.setValue(clamped, animated: false)
        slider.sendActions(for: .valueChanged)
    }

    /// Build the slider once. The `MPVolumeView` only creates its slider
    /// after joining a window, so add it to the key window, lay it out, grab
    /// the slider, then remove the view again so iOS shows the system HUD.
    /// If the slider is not there yet, the view stays in the window and a
    /// later call retries the capture — writes then fall back to the old
    /// in-hierarchy path (HUD suppressed, same as before).
    ///
    /// The view is added off-screen: the slider is created asynchronously,
    /// so a zero frame at the window origin would leave its white thumb
    /// painting at the top-left corner until the capture succeeds (the
    /// white dot seen on the player page).
    private func ensureSlider() {
        if slider != nil { return }
        if let view = volumeView {
            if view.window == nil {
                // Detached (removed by stopTracking, or never added); drop it
                // and build a fresh one below.
                volumeView = nil
            } else {
                captureSlider(from: view)
                if slider != nil {
                    view.removeFromSuperview()
                    return
                }
                return
            }
        }
        guard let window = Self.keyWindow else { return }
        let view = MPVolumeView(frame: CGRect(x: -200, y: -200, width: 1, height: 1))
        view.showsRouteButton = false
        view.showsVolumeSlider = true
        volumeView = view
        window.addSubview(view)
        view.layoutIfNeeded()
        captureSlider(from: view)
        if slider != nil {
            view.removeFromSuperview()
        }
    }

    private func captureSlider(from view: MPVolumeView) {
        guard slider == nil else { return }
        guard let captured = view.subviews.compactMap({ $0 as? UISlider }).first else { return }
        slider = captured
        // Blank the slider's own rendering: while hatching, the
        // MPVolumeView sits in the key window, and its white thumb would
        // otherwise paint at the window's top-left corner (the white dot).
        // Blank images keep it invisible even if the view lingers; writes
        // are programmatic (setValue + sendActions) so they are unaffected.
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
                // Retry the hatch: the slider is created asynchronously, so
                // the first attempt often misses it and the view lingers in
                // the key window — grab it (and take the view back out) as
                // soon as the slider appears. No-op once captured.
                self.ensureSlider()
                // Read the true system value, not the hidden slider's lagging
                // mirror: the two disagreed and the bar jumped back and
                // forth after hardware-button presses.
                self.receive(AVAudioSession.sharedInstance().outputVolume)
            }
        }
    }

    func stopTracking() {
        pollTask?.cancel()
        pollTask = nil
        // If the slider never materialised, the fallback view is still in
        // the window doing nothing but suppressing the HUD — take it out.
        // The next startTracking builds a fresh one.
        if slider == nil {
            volumeView?.removeFromSuperview()
        }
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
