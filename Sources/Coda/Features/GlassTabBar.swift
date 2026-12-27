import SwiftUI

enum IOSTab: Hashable {
    case home, search, library
}

extension IOSTab {
    /// Bottom navigation order for compact windows (iPad / Mac). The phone
    /// uses `PhoneBottomChrome` instead: 推荐 / 音乐库 circles around the
    /// mini-player capsule, 探索 reached by swiping the capsule up.
    static let barItems: [GlassTabBar.Item] = [
        .init(tab: .home, title: "推荐", icon: "house"),
        .init(tab: .search, title: "探索", icon: "magnifyingglass"),
        .init(tab: .library, title: "我的", icon: "person.crop.circle"),
    ]
}

private struct CompactWindowLayoutKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var compactWindowLayout: Bool {
        get { self[CompactWindowLayoutKey.self] }
        set { self[CompactWindowLayoutKey.self] = newValue }
    }
}

/// The phone presentation is shared by iPhone and every compact app window.
struct PhonePageLayout: DynamicProperty {
    var contentInset: CGFloat { isEnabled ? Theme.Spacing.phonePage : Theme.Layout.contentInset }
    @Environment(\.compactWindowLayout) private var compactWindowLayout
    var isEnabled: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone || compactWindowLayout
        #else
        compactWindowLayout
        #endif
    }
}

enum WindowLayout {
    static let compactWidth: CGFloat = 760
    #if os(macOS)
    // Playback needs more room for two columns than browsing with a sidebar.
    static let singleColumnPlayerWidth: CGFloat = 1180
    #endif
    static let minimumWidth: CGFloat = 360
}


/// The navigation capsule stays fully expanded; every tab, search included,
/// is a regular item in it.
struct GlassTabBar: View {
    struct Item: Identifiable {
        let tab: IOSTab
        let title: LocalizedStringKey
        let icon: String
        var id: IOSTab { tab }
    }

    let items: [Item]
    @Binding var selection: IOSTab
    var onReselect: (IOSTab) -> Void = { _ in }
    /// 0 = expanded, 1 = scroll-shrunk (see BottomBarShrinkPolicy); the
    /// 5% hint arrives as a small fraction while the user accumulates.
    var collapseFraction: CGFloat = 0

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Finger x (in content space) while actively dragging the pill; nil at rest.
    @State private var dragX: CGFloat?
    @State private var isDragging = false

    private let innerInset: CGFloat = 4
    private var contentHeight: CGFloat { 56 - 14 * collapseFraction }
    private var settle: Animation {
        reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.35, dampingFraction: 0.82)
    }

    var body: some View {
        GeometryReader { geo in
            let count = max(items.count, 1)
            let cellW = max(geo.size.width, 1) / CGFloat(count)
            let selectedIndex = items.firstIndex { $0.tab == selection } ?? 0
            let restX = cellW * (CGFloat(selectedIndex) + 0.5)
            let pillX = isDragging
                ? min(max(dragX ?? restX, cellW / 2), geo.size.width - cellW / 2)
                : restX

            ZStack(alignment: .leading) {
                selectionPill
                    .frame(width: cellW - 8, height: contentHeight)
                    .position(x: pillX, y: geo.size.height / 2)

                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    Button {
                        if selection == item.tab { onReselect(item.tab) }
                        else { withAnimation(settle) { selection = item.tab } }
                    } label: {
                        itemLabel(item)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selection == item.tab ? .isSelected : [])
                    .frame(width: cellW, height: contentHeight)
                    .position(x: cellW * (CGFloat(index) + 0.5), y: contentHeight / 2)
                }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(dragGesture(cellW: cellW, count: count))
        }
        .frame(height: contentHeight)
        .padding(innerInset)
        .blocksTouchPassThrough(in: Capsule())
        .modifier(LegacyTabSurface())
    }

    private func itemLabel(_ item: GlassTabBar.Item) -> some View {
        let isSelected = selection == item.tab
        return VStack(spacing: 3) {
            Image(systemName: item.icon)
                .font(.system(size: 23 - 3 * collapseFraction, weight: .semibold))
                .symbolVariant(.fill)
            Text(item.title)
                .font(.system(size: 10, weight: .semibold))
                .opacity(1 - collapseFraction)
        }
        .foregroundStyle(isSelected
                         ? AnyShapeStyle(Theme.accent)
                         : AnyShapeStyle(Color.primary.opacity(0.8)))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }

    /// The sliding indicator — a bar-height capsule with Telegram's faint tint.
    private var selectionPill: some View {
        Capsule(style: .continuous)
            .fill(colorScheme == .dark
                  ? Color.white.opacity(0.10)
                  : Color.black.opacity(0.075))
    }

    private func index(for x: CGFloat, cellW: CGFloat, count: Int) -> Int {
        min(max(Int(x / cellW), 0), count - 1)
    }

    private func dragGesture(cellW: CGFloat, count: Int) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                // Wait for a clear horizontal intent before "lifting" the pill,
                // so a plain tap slides rather than teleporting to the finger.
                guard abs(value.translation.width) > abs(value.translation.height), !items.isEmpty else { return }
                if !isDragging && abs(value.translation.width) < 8 { return }
                isDragging = true
                dragX = value.location.x
                let tab = items[index(for: value.location.x, cellW: cellW, count: count)].tab
                if tab != selection { selection = tab }   // live switch, pill tracks finger
            }
            .onEnded { value in
                guard isDragging, !items.isEmpty else { return }
                let tab = items[index(for: value.location.x, cellW: cellW, count: count)].tab
                withAnimation(settle) { selection = tab; dragX = nil; isDragging = false }
            }
    }
}

/// Safari-style minimal phone bottom bar: a round glass button on each
/// side （推荐 left, 音乐库 right) and the floating mini-player capsule in
/// the middle. Every element is its own glass surface with its own
/// outline; nothing shares a container that would fuse them together.
/// Colours come from the system (primary / secondary / accent), so the
/// bar follows light and dark appearance automatically.
enum PhoneBottomChromeMetrics {
    static let circleDiameter: CGFloat = 56
    static let capsuleHeight: CGFloat = 56
    /// Safari-shrunk size while scrolling (or after a downward swipe on
    /// the capsule): circles and capsule settle at this height.
    static let shrunkHeight: CGFloat = 44
    static let spacing: CGFloat = 10
    static let horizontalMargin: CGFloat = 12
    static let bottomMargin: CGFloat = 6
    /// Bottom clearance scrollable pages reserve so the last row can
    /// scroll clear of the expanded bar.
    static var clearance: CGFloat { capsuleHeight + bottomMargin + 12 }
}

struct PhoneBottomChrome: View {
    @Binding var selection: IOSTab
    var onReselect: (IOSTab) -> Void = { _ in }
    /// 0 = expanded, 1 = shrunk (scroll policy hint / manual swipe).
    var collapseFraction: CGFloat = 0
    /// Second capsule line shows the synced lyric instead of the artist.
    var showsSyncedLyrics = false
    var transitionNamespace: Namespace.ID?
    /// Capsule swiped up (open 探索， or expand while shrunk) / down (shrink).
    var onSwipeUpCapsule: () -> Void = {}
    var onSwipeDownCapsule: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var fraction: CGFloat { min(max(collapseFraction, 0), 1) }
    private var circleDiameter: CGFloat {
        PhoneBottomChromeMetrics.circleDiameter
            - (PhoneBottomChromeMetrics.circleDiameter - PhoneBottomChromeMetrics.shrunkHeight) * fraction
    }

    var body: some View {
        HStack(alignment: .center, spacing: PhoneBottomChromeMetrics.spacing) {
            circleButton(tab: .home, title: "推荐", icon: "house")
            IOSMiniPlayerBar(presentation: .phoneCapsule,
                             collapseFraction: fraction,
                             showsSyncedLyrics: showsSyncedLyrics,
                             onSwipeUp: onSwipeUpCapsule,
                             onSwipeDown: onSwipeDownCapsule)
                .frame(maxWidth: .infinity)
                .modifier(PhoneMiniTransitionSource(namespace: transitionNamespace))
            circleButton(tab: .library, title: "音乐库", icon: "music.note.list")
        }
        .padding(.horizontal, PhoneBottomChromeMetrics.horizontalMargin)
    }

    private func circleButton(tab: IOSTab, title: LocalizedStringKey, icon: String) -> some View {
        let isSelected = selection == tab
        return Button {
            if selection == tab {
                onReselect(tab)
            } else {
                withAnimation(reduceMotion ? .easeOut(duration: 0.15)
                              : .spring(response: 0.35, dampingFraction: 0.82)) {
                    selection = tab
                }
            }
        } label: {
            Image(systemName: icon)
                .font(.system(size: 22 - 3 * fraction, weight: .semibold))
                .symbolVariant(isSelected ? .fill : .none)
                .foregroundStyle(isSelected
                                 ? AnyShapeStyle(Theme.accent)
                                 : AnyShapeStyle(Color.primary.opacity(0.8)))
                .frame(width: circleDiameter, height: circleDiameter)
                .background {
                    if isSelected {
                        Circle().fill(Theme.accent.opacity(0.14))
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .independentGlass(in: Circle())
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The player zoom still grows out of the mini capsule on the phone.
private struct PhoneMiniTransitionSource: ViewModifier {
    let namespace: Namespace.ID?

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        content.nowPlayingTransitionSource(in: namespace)
        #else
        content
        #endif
    }
}

/// Shared floating glass material for the tab capsule.
struct LegacyTabSurface: ViewModifier {
    func body(content: Content) -> some View {
        content.modifier(FloatingGlassSurface(shape: Capsule()))
    }
}

/// Renders mini-player content inside either a system-owned tab accessory or
/// the material-backed compatibility overlay used before iOS 26.
///
/// Do not add a background for `bottomAccessory` or `inlineAccessory`: the
/// tab view owns their Liquid Glass surface and adding another material creates
/// a visibly nested card.
struct IOSMiniPlayerBar: View {
    enum Presentation {
        case bottomAccessory
        case inlineAccessory
        case legacyOverlay
        case compactOverlay
        /// Phone bottom bar centre: cover, title, artist (or synced lyric)
        /// and the play button inside one floating glass capsule. No
        /// previous/next buttons — left/right swipe skips instead.
        case phoneCapsule

        var isInline: Bool { self == .inlineAccessory || self == .compactOverlay }
        var drawsBackground: Bool {
            self == .legacyOverlay || self == .compactOverlay || self == .phoneCapsule
        }
        /// Track capsule and transport buttons each draw their own glass.
        var drawsSeparateControls: Bool {
            self == .legacyOverlay || self == .compactOverlay
        }
    }

    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    #if os(iOS)
    @Environment(\.imusicNowPlayingSource) private var nowPlayingSource
    #endif
    let presentation: Presentation
    /// Scroll-shrink fraction (0 expanded, 1 shrunk).
    var collapseFraction: CGFloat = 0
    /// Phone capsule only: second line is the realtime synced lyric.
    var showsSyncedLyrics = false
    /// Phone capsule vertical swipes. When set, swipe up no longer expands
    /// the player page (tap still does): up opens 探索 / expands the bar,
    /// down shrinks it.
    var onSwipeUp: (() -> Void)?
    var onSwipeDown: (() -> Void)?

    /// Horizontal swipe-to-skip (1.1.7): follows the finger, a
    /// short swipe springs back, past the threshold it skips.
    /// Taps and transport buttons keep working; a real swipe
    /// suppresses the tap/button release it ends on.
    @State private var dragOffset: CGFloat = 0
    @State private var suppressTapUntil = Date.distantPast

    var body: some View {
        playerBarSurface
            .offset(x: dragOffset)
            .simultaneousGesture(barDragGesture)
    }

    private var tapSuppressed: Bool { Date() < suppressTapUntil }

    @ViewBuilder
    private var playerBarSurface: some View {
        if presentation.drawsBackground {
            // No fused whole-bar glass: the track capsule and every transport
            // button sample the backdrop independently and keep their own
            // outline (IndependentGlassControl). The clear capsule only
            // blocks touches falling through the gaps.
            content
                .blocksTouchPassThrough(in: Capsule())
        } else {
            content
        }
    }

    @ViewBuilder
    private func independentControl<Control: View>(_ control: Control) -> some View {
        if presentation.drawsSeparateControls {
            control.independentGlass(in: Circle())
        } else {
            control
        }
    }

    @ViewBuilder
    private var content: some View {
        if presentation == .phoneCapsule {
            phoneCapsuleContent
        } else {
            standardContent
        }
    }

    /// One capsule, one glass surface, one outline: cover + title +
    /// artist/lyric + play button. Tap opens the player page, left/right
    /// swipe skips, up/down swipe is handed to the bottom bar.
    private var phoneCapsuleContent: some View {
        HStack(spacing: 6) {
            Button(action: showNowPlaying) {
                trackSummary
            }
            .buttonStyle(.plain)
            .accessibilityLabel(nowPlayingAccessibilityLabel)
            .accessibilityHint("打开正在播放，上滑打开探索，下滑收缩底栏，左右滑切歌")

            PlayerPlayPauseButton(isPlaying: player.isPlaying, isLoading: player.showsPlaybackLoading,
                                  size: controlIconSize, width: controlSize,
                                  tint: PlayerControlAppearance.barTint,
                                  height: controlSize,
                                  action: { if !tapSuppressed { player.togglePlayPause() } })
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .frame(height: PhoneBottomChromeMetrics.capsuleHeight
               - (PhoneBottomChromeMetrics.capsuleHeight - PhoneBottomChromeMetrics.shrunkHeight)
               * min(max(collapseFraction, 0), 1))
        .contentShape(Capsule())
        .onTapGesture { showNowPlaying() }
        .independentGlass(in: Capsule())
        .accessibilityAction(named: "打开探索") { onSwipeUp?() }
    }

    // Cover, type, control sizes and spacing follow MeloX's iOS mini player.
    private var standardContent: some View {
        HStack(spacing: presentation.isInline ? 8 : 10) {
            Button(action: showNowPlaying) {
                trackSummary
                    .padding(.horizontal, presentation.drawsBackground ? 10 : 0)
                    .padding(.vertical, presentation.drawsBackground ? 6 - 2 * collapseFraction : 0)
                    .modifier(TrackCapsuleGlass(enabled: presentation.drawsSeparateControls))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(nowPlayingAccessibilityLabel)
            .accessibilityHint("打开正在播放")

            if !presentation.isInline {
                independentControl(
                    PlayerTransportButton(icon: "backward.fill", label: "上一首", size: controlIconSize,
                                          width: controlSize, tint: PlayerControlAppearance.barTint, height: controlSize, disabled: player.isFMMode,
                                          action: { if !tapSuppressed { player.previous() } })
                )
                    .transition(presentation.drawsBackground ? .identity : .opacity)
            }

            independentControl(
                PlayerPlayPauseButton(isPlaying: player.isPlaying, isLoading: player.showsPlaybackLoading,
                                      size: controlIconSize, width: controlSize, tint: PlayerControlAppearance.barTint,
                                      height: controlSize, action: { if !tapSuppressed { player.togglePlayPause() } })
            )

            if !presentation.isInline {
                independentControl(
                    PlayerTransportButton(icon: "forward.fill", label: "下一首", size: controlIconSize,
                                          width: controlSize, tint: PlayerControlAppearance.barTint, height: controlSize, action: { if !tapSuppressed { player.next() } })
                )
                    .transition(presentation.drawsBackground ? .identity : .opacity)
            }
        }
        .padding(.horizontal, presentation.drawsBackground ? 6 : (presentation.isInline ? 8 : 12))
        .padding(.vertical, presentation.drawsBackground ? 0 : (presentation.isInline ? 3 : 6))
        .frame(maxWidth: .infinity)
    }

    private var trackSummary: some View {
        HStack(spacing: presentation.isInline ? 8 : 10) {
            CachedAsyncImage(url: player.currentTrack.flatMap { CoverFallbackResolver.ownCoverURLString($0) }?.resizedImageURL(128))
                .frame(
                    width: artworkSize,
                    height: artworkSize
                )
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                .shadow(color: .black.opacity(0.15), radius: 4, y: 1)
                // Anchor for the iMusic player cover: the player expands
                // from this artwork and collapses back into it.
                .background {
                    #if os(iOS)
                    if let nowPlayingSource {
                        IMusicNowPlayingSourceAnchor(source: nowPlayingSource)
                    }
                    #endif
                }

            VStack(alignment: .leading, spacing: 1) {
                Text(player.currentTrack?.name ?? String(localized: "未在播放"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                // The compact inline accessory has room for the title only.
                if !presentation.isInline {
                    if let syncedLyricLine {
                        Text(syncedLyricLine)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Theme.accent)
                            .lineLimit(1)
                            .contentTransition(.opacity)
                    } else {
                        Text(player.currentTrack?.artistNames ?? "Meowlody")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(.easeInOut(duration: 0.25), value: syncedLyricLine)
        }
        .contentShape(Rectangle())
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Realtime synced lyric for the phone capsule's second line, from the
    /// same cursor the player page and desktop lyrics follow. No lyric
    /// (interlude, paused before the first line, lyrics not loaded) falls
    /// back to the artist name instead of showing a blank line.
    private var syncedLyricLine: String? {
        guard presentation == .phoneCapsule, showsSyncedLyrics,
              player.hasCurrentTrack,
              let lyrics = player.lyrics,
              let index = lyricsCursor.activeIndex,
              lyrics.lines.indices.contains(index) else { return nil }
        let text = lyrics.lines[index].text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private var artworkSize: CGFloat {
        if presentation == .phoneCapsule {
            return 40 - 8 * min(max(collapseFraction, 0), 1)
        }
        return (presentation.isInline ? 30 : 40) - (presentation.drawsBackground ? 8 * collapseFraction : 0)
    }

    /// 36pt hit area with a `.title3`-sized (20pt) symbol.
    private let controlSize: CGFloat = 36
    private let controlIconSize: CGFloat = 20

    private var nowPlayingAccessibilityLabel: String {
        let title = player.currentTrack?.name ?? String(localized: "正在播放")
        guard let artist = player.currentTrack?.artistNames, !artist.isEmpty else {
            return title
        }
        return "\(title)，\(artist)"
    }

    /// One drag for both axes: horizontal follows the finger and
    /// skips on release past the threshold (left = next, right =
    /// previous); vertical up keeps expanding to the player page.
    private var barDragGesture: some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                // The phone capsule sits between the two round buttons, so
                // it only nudges toward the finger instead of sliding over
                // them; the skip threshold is unchanged.
                let limit: CGFloat = presentation == .phoneCapsule ? 28 : 90
                dragOffset = max(-limit, min(limit, value.translation.width * 0.6))
                if abs(value.translation.width) > 12 {
                    suppressTapUntil = Date().addingTimeInterval(0.35)
                }
            }
            .onEnded { value in
                // Re-arm suppression at release: onChanged armed it
                // 0.35 s ago, and a held swipe would otherwise let
                // the button under the finger fire on lift.
                if abs(value.translation.width) > 12 {
                    suppressTapUntil = Date().addingTimeInterval(0.35)
                }
                let width = value.translation.width
                let predicted = value.predictedEndTranslation.width
                withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                    dragOffset = 0
                }
                if abs(width) > abs(value.translation.height) {
                    if width < -60 || predicted < -130 {
                        if !player.isFMMode { player.next() }
                    } else if width > 60 || predicted > 130 {
                        if !player.isFMMode { player.previous() }
                    }
                    return
                }
                // Phone capsule: up opens 探索 (or expands a shrunk bar),
                // down shrinks the bar. Tap still opens the player page.
                if onSwipeUp != nil || onSwipeDown != nil {
                    if value.translation.height < -24
                        || value.predictedEndTranslation.height < -60 {
                        onSwipeUp?()
                    } else if value.translation.height > 24
                        || value.predictedEndTranslation.height > 60 {
                        onSwipeDown?()
                    }
                    return
                }
                #if os(iOS)
                guard NowPlayingPresentationMetrics.shouldExpandFromMiniPlayer(
                    translation: value.translation.height,
                    predictedTranslation: value.predictedEndTranslation.height
                ) else { return }
                #else
                guard value.translation.height < -24 || value.predictedEndTranslation.height < -60 else { return }
                #endif
                showNowPlaying()
            }
    }

    private func showNowPlaying() {
        // The bar stays visible while idle; there is no player page to open yet.
        guard player.hasCurrentTrack, !tapSuppressed else { return }
        #if os(iOS)
        if #available(iOS 18.0, *) {
            player.showNowPlaying = true
        } else {
            withAnimation(NowPlayingPresentationMetrics.presentationAnimation) {
                player.showNowPlaying = true
            }
        }
        #else
        withAnimation(AppAnimation.smooth) { player.showNowPlaying = true }
        #endif
    }
}


/// The mini player's track capsule is its own glass surface, separate from
/// the transport buttons' circles; system accessories draw no background.
private struct TrackCapsuleGlass: ViewModifier {
    let enabled: Bool
    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.independentGlass(in: Capsule())
        } else {
            content
        }
    }
}
