import SwiftUI

enum IOSTab: Hashable {
    case home, search, settings, library

    /// Phone bottom-bar order （洋洋 2026-12-31, Apple Music interaction):
    /// 主页 / 搜索 / 设置 / 我的， icon + small label. Search is reached
    /// only from this bar; settings is a tab page, not a sheet.
    static let phoneTabs: [IOSTab] = [.home, .search, .settings, .library]

    var title: LocalizedStringKey {
        switch self {
        case .home: return "主页"
        case .search: return "搜索"
        case .settings: return "设置"
        case .library: return "我的"
        }
    }

    var icon: String {
        switch self {
        case .home: return "house"
        case .search: return "magnifyingglass"
        case .settings: return "gearshape"
        case .library: return "person.crop.circle"
        }
    }
}

extension IOSTab {
    /// Bottom navigation order for compact windows (iPad / Mac). The phone
    /// uses `PhoneBottomChrome` instead: the four `phoneTabs` under the
    /// mini-player capsule, collapsing on scroll like Apple Music.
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
                // Offset (transform), not position (layout): the pill
                // slides/drag-tracks on the compositor without a layout
                // pass or glass-shape resize per frame.
                selectionPill
                    .frame(width: cellW - 8, height: contentHeight)
                    .offset(x: pillX - (cellW - 8) / 2)

                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    Button {
                        if selection == item.tab { onReselect(item.tab) }
                        else { withAnimation(settle) { selection = item.tab } }
                    } label: {
                        itemLabel(item)
                    }
                    .buttonStyle(.pressable)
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
        .foregroundStyle(Color.primary.opacity(isSelected ? 1 : 0.55))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }

    /// The sliding indicator: shared cold-glass glow fill, the
    /// same accent as both capsules' progress fill.
    private var selectionPill: some View {
        Capsule(style: .continuous)
            .fill(Theme.ColdGlass.glow
                .opacity(colorScheme == .dark ? 0.24 : 0.32))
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

/// Apple Music-style phone bottom bar （洋洋 2026-12-31): the mini-player
/// capsule floats above a four-tab glass bar （主页 / 搜索 / 设置 / 我的，
/// icon + small label). Scrolling content up collapses the tab bar away,
/// leaving the current page's round button on the left, the capsule in
/// the middle and a round search button on the right; scrolling back
/// down (or reaching the top) expands the labels again. Every element is
/// its own clear-glass surface with its own outline and coloured halo
/// (赖猫软件源 1.1.0 standard); nothing shares a fused container.
enum PhoneBottomChromeMetrics {
    /// Diameter of the collapsed state's round side buttons.
    static let circleDiameter: CGFloat = 56
    static let capsuleHeight: CGFloat = 56
    /// Capsule height when scroll-shrunk (56 − 14, matching the old bar).
    static let shrunkHeight: CGFloat = 42
    /// Expanded tab bar height: 22pt icon + 10pt label, Apple Music rhythm.
    static let tabBarHeight: CGFloat = 56
    /// Gap between the mini capsule and the tab bar under it.
    static let capsuleTabSpacing: CGFloat = 8
    static let spacing: CGFloat = 10
    static let horizontalMargin: CGFloat = 12
    static let bottomMargin: CGFloat = 6
    /// Bottom clearance scrollable pages reserve so the last row can
    /// scroll clear of the expanded bar (capsule + tab bar).
    static var clearance: CGFloat {
        capsuleHeight + capsuleTabSpacing + tabBarHeight + bottomMargin + 12
    }
}

struct PhoneBottomChrome: View {
    @Binding var selection: IOSTab
    var onReselect: (IOSTab) -> Void = { _ in }
    /// True once scrolling (or a downward capsule swipe) collapsed the
    /// tab bar into the left-current / capsule / right-search row.
    var isShrunk = false
    /// Second capsule line shows the synced lyric instead of the artist.
    var showsSyncedLyrics = false
    var transitionNamespace: Namespace.ID?
    /// Capsule swiped up (expand a collapsed bar) / down (collapse it).
    /// Swipe up no longer opens search: search lives in the tab bar only.
    var onSwipeUpCapsule: () -> Void = {}
    var onSwipeDownCapsule: () -> Void = {}
    /// Tapping the collapsed left button expands the tab bar again.
    var onExpand: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: PhoneBottomChromeMetrics.capsuleTabSpacing) {
            // One capsule instance in both states: its flight anchor,
            // scrub state and rotating cover survive the collapse.
            HStack(alignment: .center, spacing: PhoneBottomChromeMetrics.spacing) {
                if isShrunk {
                    circleButton(tab: selection, title: selection.title,
                                 icon: selection.icon, action: onExpand)
                        .transition(sideButtonTransition)
                }
                IOSMiniPlayerBar(presentation: .phoneCapsule,
                                 collapseFraction: 0,
                                 showsSyncedLyrics: showsSyncedLyrics,
                                 onSwipeUp: onSwipeUpCapsule,
                                 onSwipeDown: onSwipeDownCapsule)
                    .frame(maxWidth: .infinity)
                    .modifier(PhoneMiniTransitionSource(namespace: transitionNamespace))
                if isShrunk {
                    circleButton(tab: .search, title: "搜索", icon: "magnifyingglass") {
                        if selection == .search {
                            onExpand()
                        } else {
                            select(.search)
                        }
                    }
                    .transition(sideButtonTransition)
                }
            }
            if !isShrunk {
                tabBar
                    .transition(reduceMotion
                        ? .opacity
                        : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.horizontal, PhoneBottomChromeMetrics.horizontalMargin)
        // One container so the glass pieces share lighting/sampling;
        // each keeps its own outline, nothing fuses together. Spacing
        // stays at the smallest gap (capsule↔tab bar, 8) so neighbouring
        // surfaces never enter the merge distance and inflate the
        // sampled union.
        .compatGlassContainer(spacing: PhoneBottomChromeMetrics.capsuleTabSpacing)
    }

    private var sideButtonTransition: AnyTransition {
        reduceMotion ? .opacity
            : .scale(scale: 0.6).combined(with: .opacity)
    }

    /// Expanded state: four tabs, icon over small label, selected tab on
    /// the shared cold-glass glow pill. One clear-glass capsule surface.
    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(IOSTab.phoneTabs, id: \.self) { tab in
                tabButton(tab)
            }
        }
        .padding(4)
        .frame(height: PhoneBottomChromeMetrics.tabBarHeight)
        .blocksTouchPassThrough(in: Capsule())
        .independentGlass(in: Capsule())
    }

    private func tabButton(_ tab: IOSTab) -> some View {
        let isSelected = selection == tab
        return Button {
            if isSelected { onReselect(tab) } else { select(tab) }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: tab.icon)
                    .font(.system(size: 22, weight: .semibold))
                    .symbolVariant(isSelected ? .fill : .none)
                Text(tab.title)
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(Color.primary.opacity(isSelected ? 1 : 0.55))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if isSelected {
                    Capsule(style: .continuous)
                        .fill(Theme.ColdGlass.glow
                            .opacity(colorScheme == .dark ? 0.24 : 0.32))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// Collapsed state's round glass button (current page left, search
    /// right), same unified chrome tone as the tab bar icons.
    private func circleButton(tab: IOSTab, title: LocalizedStringKey, icon: String,
                              action: @escaping () -> Void) -> some View {
        let isSelected = selection == tab
        return Button(action: action) {
            ZStack(alignment: .bottom) {
                Image(systemName: icon)
                    .font(.system(size: 22, weight: .semibold))
                    .symbolVariant(isSelected ? .fill : .none)
                    .foregroundStyle(Color.primary.opacity(isSelected ? 1 : 0.55))
                    .frame(width: PhoneBottomChromeMetrics.circleDiameter,
                           height: PhoneBottomChromeMetrics.circleDiameter)
                if isSelected {
                    Circle().fill(Theme.ColdGlass.glow)
                        .frame(width: 4, height: 4)
                        .padding(.bottom, 7)
                }
            }
            .frame(width: PhoneBottomChromeMetrics.circleDiameter,
                   height: PhoneBottomChromeMetrics.circleDiameter)
            .contentShape(Circle())
            // Glass inside the label so the unified press scale
            // moves disc and glyph together.
            .independentGlass(in: Circle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func select(_ tab: IOSTab) {
        // Tab switching is a dozens-of-times-a-day action: instant,
        // no page animation to ghost or lag behind the finger.
        selection = tab
    }
}

/// Bottom clearance for phone tab roots whose content is a Form/List
/// (no trailing `PlayerClearanceSpacer` row): content scrolls under
/// the floating glass bar and the last row can still clear it.
struct PhoneTabBottomClearance: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .phone {
            if #available(iOS 17.0, *) {
                content.contentMargins(.bottom, PhoneBottomChromeMetrics.clearance,
                                       for: .scrollContent)
            } else {
                content.safeAreaInset(edge: .bottom, spacing: 0) {
                    Color.clear.frame(height: PhoneBottomChromeMetrics.clearance)
                }
            }
        } else {
            content
        }
        #else
        content
        #endif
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
        /// and the favourite heart inside one floating glass capsule. No
        /// previous/next buttons — horizontal drag scrubs progress.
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
    @EnvironmentObject private var account: AccountStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
    /// the player page (tap still does): up expands the collapsed tab
    /// bar, down collapses it. Search is tab-bar only.
    var onSwipeUp: (() -> Void)?
    var onSwipeDown: (() -> Void)?

    /// Horizontal swipe-to-skip (1.1.7): follows the finger, a
    /// short swipe springs back, past the threshold it skips.
    /// Taps and transport buttons keep working; a real swipe
    /// suppresses the tap/button release it ends on.
    @State private var dragOffset: CGFloat = 0
    @State private var suppressTapUntil = Date.distantPast
    /// Phone-capsule scrubbing, mirroring the inside 胶囊唱片 bar
    /// one-for-one (洋洋 2026-12-30): horizontal drag previews the
    /// position, release seeks. Width is captured for the drag's
    /// location-to-fraction mapping.
    @State private var capsuleWidth: CGFloat = 0
    @State private var isScrubbingCapsule = false
    @State private var scrubPosition: TimeInterval = 0
    @State private var scrubTrackID: Int?
    /// Completed cover for a track that arrived coverless (Apple
    /// library songs): own cover first, strict cross-platform
    /// completion second, same as list rows and the player page.
    @State private var completedCoverURLString: String?

    var body: some View {
        playerBarSurface
            .offset(x: dragOffset)
            .simultaneousGesture(barDragGesture)
            .task(id: player.currentTrack?.playbackIdentityKey) {
                completedCoverURLString = nil
                guard let track = player.currentTrack,
                      CoverFallbackResolver.ownCoverURLString(track) == nil
                else { return }
                completedCoverURLString =
                    await CoverFallbackResolver.resolvedCoverURLString(for: track)
                publishCapsuleSnapshot()
            }
    }

    private var coverURLString: String? {
        player.currentTrack.flatMap { CoverFallbackResolver.ownCoverURLString($0) }
            ?? completedCoverURLString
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

    /// Outside twin of the player page's 胶囊唱片 progress bar
    /// (洋洋 2026-12-30): same left-to-right progress fill, same
    /// rotating circular cover, same title + synced-lyric stack.
    /// The right slot is the same favourite heart as the inside
    /// capsule (洋洋 2026-12-30: 外面也是收藏，不用改成暂停按钮),
    /// so both ends of the flight correspond exactly.
    /// Tap opens the player page, up/down swipe is handed to the
    /// bottom bar, and horizontal drag scrubs exactly like the
    /// inside capsule (洋洋 2026-12-30: 外面也要能拖进度、和
    /// 里面功能一一对应) — fill and time preview follow the
    /// finger, release seeks, nothing seeks mid-drag. That
    /// replaces swipe-to-skip on this capsule; skipping stays on
    /// the player page / other mini-player presentations.
    @ViewBuilder
    private var phoneCapsuleContent: some View {
        #if os(iOS)
        if let nowPlayingSource {
            // Visibility wrapper observes the flight state, so the
            // 30 fps timeline genuinely pauses while the real capsule
            // is hidden under its flight clone (no body re-evaluation,
            // no progress/rotation redraw, no glass work for an
            // invisible surface) and resumes the frame it lands.
            MiniCapsuleFlightVisibility(source: nowPlayingSource) { isHidden in
                capsuleTimeline(paused: isHidden)
            }
        } else {
            capsuleTimeline(paused: false)
        }
        #else
        capsuleTimeline(paused: false)
        #endif
    }

    private func capsuleTimeline(paused: Bool) -> some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30,
                                paused: paused || !player.isPlaying)) { _ in
            phoneCapsuleBody(position: isScrubbingCapsule
                             ? scrubPosition : player.livePlaybackTime)
        }
        .onAppear { publishCapsuleSnapshot() }
        .onChange(of: player.currentTrack?.playbackIdentityKey) { _ in cancelCapsuleScrub() }
        .onDisappear { cancelCapsuleScrub() }
        .onChange(of: player.currentTrack?.playbackIdentityKey) { _ in publishCapsuleSnapshot() }
        .onChange(of: player.isPlaying) { _ in publishCapsuleSnapshot() }
        .onChange(of: syncedLyricLine) { _ in publishCapsuleSnapshot() }
        .onChange(of: account.likedTrackIDs) { _ in publishCapsuleSnapshot() }
    }

    private func phoneCapsuleBody(position: TimeInterval) -> some View {
        let fraction = min(max(collapseFraction, 0), 1)
        let height = PhoneBottomChromeMetrics.capsuleHeight
            - (PhoneBottomChromeMetrics.capsuleHeight - PhoneBottomChromeMetrics.shrunkHeight) * fraction
        let progress = player.duration > 0
            ? min(max(position / player.duration, 0), 1) : 0
        return ZStack(alignment: .leading) {
            // Progress fill, clipped to the capsule by the glass
            // surface below it in the modifier chain.
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    // Full-width rect scaled on x (transform) instead of
                    // an animated frame width (layout): the 30 fps
                    // progress tick then costs no layout pass and no
                    // glass-shape resize. Solid fill, identical pixels.
                    Rectangle()
                        .fill(Theme.ColdGlass.fill(scrubbing: isScrubbingCapsule))
                        .frame(width: geo.size.width)
                        .scaleEffect(x: max(progress, 0), anchor: .leading)
                    if isScrubbingCapsule {
                        // Same soft edge line the inside capsule's
                        // brightened fill implies, so the finger
                        // position reads at a glance.
                        Rectangle()
                            .fill(Theme.ColdGlass.glow.opacity(0.9))
                            .frame(width: 1.5)
                            .offset(x: min(max(geo.size.width * progress - 0.75, 0),
                                           max(geo.size.width - 1.5, 0)))
                    }
                }
                .onAppear { capsuleWidth = geo.size.width }
                .onChange(of: geo.size.width) { capsuleWidth = $0 }
            }
            .allowsHitTesting(false)

            HStack(spacing: 8) {
                Button(action: showNowPlaying) {
                    trackSummary(position: position)
                }
                .buttonStyle(.pressable)
                .accessibilityLabel(nowPlayingAccessibilityLabel)
                .accessibilityHint("打开正在播放，右边爱心收藏，上滑展开底栏，下滑收起底栏，左右拖动进度，松手跳转")

                if fraction < 0.5 || isScrubbingCapsule {
                    Text(isScrubbingCapsule
                         ? "\(Formatters.duration(position))/\(Formatters.duration(player.duration))"
                         : Formatters.duration(position))
                        .font(.footnote.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                        .accessibilityHidden(true)
                }

                if let track = player.currentTrack {
                    let liked = account.likedTrackIDs.contains(track.id)
                    Button {
                        if !tapSuppressed { Task { await account.toggleLike(trackID: track.id) } }
                    } label: {
                        Image(systemName: liked ? "heart.fill" : "heart")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(liked ? Color(red: 0.996, green: 0.176, blue: 0.333) : Color.primary)
                            .frame(width: controlSize, height: controlSize)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel(liked ? "取消收藏" : "收藏")
                }
            }
            .padding(.leading, 9)
            .padding(.trailing, 6)
        }
        .frame(height: height)
        .clipShape(Capsule())
        .contentShape(Capsule())
        .overlay(alignment: .topLeading) {
            if isScrubbingCapsule, capsuleWidth > 0 {
                // Same drag time bubble as the inside scrubber.
                Text(Formatters.duration(position))
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Capsule().fill(.black.opacity(0.85)))
                    .offset(x: min(max(capsuleWidth * progress - 36, 0),
                                   max(capsuleWidth - 72, 0)),
                            y: -34)
                    .allowsHitTesting(false)
            }
        }
        .onTapGesture { showNowPlaying() }
        .independentGlass(in: Capsule())
        .background {
            #if os(iOS)
            if let nowPlayingSource {
                IMusicNowPlayingCapsuleAnchor(source: nowPlayingSource)
            }
            #endif
        }
        .accessibilityAction(named: "展开底栏") { onSwipeUp?() }
        .accessibilityAdjustableAction { direction in
            guard player.duration > 0 else { return }
            let delta: TimeInterval = direction == .increment ? 10 : -10
            player.seek(to: min(max(player.livePlaybackTime + delta, 0), player.duration)) {
                player.refreshPlaybackPresentation()
                publishCapsuleSnapshot()
            }
        }
    }

    /// Snapshot the capsule's contents for the flight clone that
    /// morphs this capsule into the player page's 胶囊唱片 bar.
    private func publishCapsuleSnapshot() {
        #if os(iOS)
        guard presentation == .phoneCapsule, let nowPlayingSource else { return }
        nowPlayingSource.snapshot = IMusicCapsuleSnapshot(
            title: player.currentTrack?.name ?? String(localized: "未在播放"),
            subtitle: syncedLyricLine ?? player.currentTrack?.artistNames ?? "Meowlody",
            position: player.livePlaybackTime,
            duration: player.duration,
            isPlaying: player.isPlaying,
            liked: player.currentTrack.map { account.likedTrackIDs.contains($0.id) } ?? false,
            capturedAt: Date(),
            coverURL: coverURLString?.resizedImageURL(128))
        #endif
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
            .buttonStyle(.pressable)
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

    private var trackSummary: some View { trackSummary(position: player.livePlaybackTime) }

    private func trackSummary(position: TimeInterval) -> some View {
        HStack(spacing: presentation.isInline ? 8 : 10) {
            CachedAsyncImage(url: coverURLString?.resizedImageURL(128))
                .aspectRatio(1, contentMode: .fit)
                .frame(
                    width: artworkSize,
                    height: artworkSize
                )
                .fixedSize()
                .layoutPriority(1)
                .clipShape(presentation == .phoneCapsule
                           ? AnyShape(Circle())
                           : AnyShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)))
                // Same rotation as the inside capsule: one turn per
                // 10 s of playback, frozen while paused (position
                // stops advancing) and under Reduce Motion.
                .rotationEffect(.degrees(presentation == .phoneCapsule && !reduceMotion
                                         ? position * 36 : 0))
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

    /// Mirror of the inside scrubber's cancel: clear the service
    /// flag whenever the drag ends, is cancelled, or the track
    /// changes mid-drag, or `isScrubbing` latches and freezes
    /// the progress clock.
    private func cancelCapsuleScrub() {
        guard isScrubbingCapsule else { return }
        isScrubbingCapsule = false
        scrubTrackID = nil
        player.isScrubbing = false
    }

    /// Phone capsule only: absolute finger x -> preview position,
    /// exactly like the inside 胶囊唱片 bar. Preview only; the
    /// seek itself happens on release.
    private func updateCapsuleScrub(locationX: CGFloat) {
        guard presentation == .phoneCapsule, player.duration > 0,
              capsuleWidth > 0, player.hasCurrentTrack else { return }
        if !isScrubbingCapsule {
            scrubTrackID = player.currentTrack?.id
            isScrubbingCapsule = true
            player.isScrubbing = true
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
        }
        guard scrubTrackID == player.currentTrack?.id else {
            cancelCapsuleScrub()
            return
        }
        let fraction = min(max(locationX / capsuleWidth, 0), 1)
        withTransaction(Transaction(animation: nil)) {
            scrubPosition = fraction * player.duration
        }
    }

    /// One drag for both axes. Phone capsule: horizontal scrubs
    /// progress one-for-one with the inside capsule (preview
    /// follows the finger, release seeks), vertical up/down is
    /// handed to the bottom bar. Other presentations keep
    /// swipe-to-skip (left = next, right = previous).
    private var barDragGesture: some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                if abs(value.translation.width) > 12 {
                    suppressTapUntil = Date().addingTimeInterval(0.35)
                }
                if presentation == .phoneCapsule {
                    // Capsule stays put; the fill, edge line, time
                    // and cover rotation preview the drag instead.
                    updateCapsuleScrub(locationX: value.location.x)
                    return
                }
                dragOffset = max(-90, min(90, value.translation.width * 0.6))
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
                    if presentation == .phoneCapsule {
                        if isScrubbingCapsule, scrubTrackID == player.currentTrack?.id {
                            let target = scrubPosition
                            #if os(iOS)
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            #endif
                            player.seek(to: target) {
                                player.refreshPlaybackPresentation()
                                publishCapsuleSnapshot()
                            }
                        }
                        cancelCapsuleScrub()
                        return
                    }
                    if width < -60 || predicted < -130 {
                        if !player.isFMMode { player.next() }
                    } else if width > 60 || predicted > 130 {
                        if !player.isFMMode { player.previous() }
                    }
                    return
                }
                cancelCapsuleScrub()
                // Phone capsule: up expands a collapsed tab bar,
                // down collapses it. Tap still opens the player page.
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
        // Fresh flight-clone snapshot at takeoff, not whenever the
        // lyric last changed.
        publishCapsuleSnapshot()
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


#if os(iOS)
/// Hides the real outside capsule while its flight clone is
/// airborne, so clone + real never show together (double
/// capsule). Layout/frame stay valid for landing; only opacity
/// and hit testing switch, with no implicit animation.
private struct MiniCapsuleFlightVisibility<Content: View>: View {
    @ObservedObject var source: IMusicNowPlayingSource
    @ViewBuilder var content: (Bool) -> Content

    var body: some View {
        content(source.isMiniCapsuleHidden)
            .opacity(source.isMiniCapsuleHidden ? 0 : 1)
            .animation(nil, value: source.isMiniCapsuleHidden)
            .allowsHitTesting(!source.isMiniCapsuleHidden)
    }
}
#endif
