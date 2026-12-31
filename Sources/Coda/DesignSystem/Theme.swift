import SwiftUI

/// Design tokens: color, radius, spacing, layout metrics.
enum Theme {
    /// App-wide primary colour: follows the user's 主题色 choice
    /// (default Meowlody 蓝 #1A6EE0). Every button / link / selected
    /// state / settings icon that reads `Theme.accent` (or the root
    /// `.tint`) changes together when the theme is switched; the
    /// app root observes the persisted key so the tree re-renders.
    /// 曜石白 uses its graphite settings variant here so it stays
    /// visible on light surfaces.
    static var accent: Color { PlayerColorTheme.current.settingsAccent }
    static var accentDeep: Color { PlayerColorTheme.current.deep }

    /// One cold-glass palette for every floating control (1.4.4
    /// device feedback: home capsule filled saturated blue while the
    /// player capsule filled white and the bottom buttons sat in
    /// grey clear glass, so the chrome read as three different
    /// apps). #F4FBFF is the highlight/icon colour on dark or
    /// artwork surfaces, #7EE3FF the only accent: glass tint,
    /// progress fill, selected dot and active glyph all derive
    /// from it. Small text on light surfaces keeps `accent` for
    /// contrast; #7EE3FF on white is decorative-only.
    enum ColdGlass {
        static let highlight = Color(red: 0.957, green: 0.984, blue: 1.0) // #F4FBFF
        static let glow = Color(red: 0.494, green: 0.890, blue: 1.0) // #7EE3FF
        /// Tint washed into clear/interactive glass everywhere.
        static let glassTint = glow.opacity(0.14)
        /// Progress fill inside both capsules (home + player).
        static func fill(scrubbing: Bool) -> Color {
            glow.opacity(scrubbing ? 0.38 : 0.24)
        }
        /// Hairline rim shared by transport discs and bottom buttons.
        static let stroke = highlight.opacity(0.35)
        /// Inactive glyph on artwork: still clearly readable.
        /// (Was white 0.48, which read as blurred over warm covers.)
        static let inactiveOnArtwork = highlight.opacity(0.82)
        /// Coloured halo accents (2026-12-31, 赖猫软件源 liquid-glass
        /// standard: extremely clear glass, stronger coloured halo).
        /// The cold base above is unchanged; violet/pink only ride the
        /// rim gradient and the soft outer glow, never the fill, so the
        /// global tone stays cold and clear.
        static let haloViolet = Color(red: 0.545, green: 0.486, blue: 1.0) // #8B7CFF
        static let haloPink = Color(red: 1.0, green: 0.494, blue: 0.714) // #FF7EB6
        /// Blue -> violet -> pink rim light shared by native glass and
        /// the pre-OS 26 fallback, so both light the same colours.
        static func haloGradient(opacity: Double = 0.55) -> LinearGradient {
            LinearGradient(
                colors: [glow.opacity(opacity),
                         haloViolet.opacity(opacity * 0.85),
                         haloPink.opacity(opacity * 0.7),
                         highlight.opacity(opacity)],
                startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }

    /// System sheet/bar surface only (presentationBackground, pre-16.4
    /// sheet fallback). This is the OS's own material for surfaces the
    /// system owns; it is never presented as Liquid Glass. Floating
    /// chrome uses `liquidGlass` (native glassEffect on OS 26+).
    static let barMaterial: Material = .regular

    enum LikedMusic {
        static func background(_ scheme: ColorScheme) -> Color {
            #if os(iOS)
            return Color(uiColor: .systemBackground)
            #else
            return groupedBackground(scheme)
            #endif
        }
        static func groupedBackground(_ scheme: ColorScheme) -> Color {
            scheme == .dark ? Color(white: 0.063) : Color(red: 0.95, green: 0.95, blue: 0.965)
        }
        static func surface(_ scheme: ColorScheme) -> Color {
            scheme == .dark ? Color(red: 0.106, green: 0.106, blue: 0.118) : .white
        }
        static func selection(_ scheme: ColorScheme) -> Color {
            scheme == .dark ? Color(red: 0.18, green: 0.12, blue: 0.12) : Color(red: 0.99, green: 0.94, blue: 0.94)
        }
        static func accent(_ scheme: ColorScheme) -> Color {
            scheme == .dark ? Color(red: 1, green: 0.43, blue: 0.38) : Color(red: 0.81, green: 0.19, blue: 0.16)
        }
        static let cover = Color(red: 0.43, green: 0.43, blue: 0.45)
    }

    static var accentGradient: LinearGradient {
        LinearGradient(
            colors: [PlayerColorTheme.current.secondary, accentDeep],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
    }

    enum Radius {
        static let badge: CGFloat = 6
        static let small: CGFloat = 9
        static let standard: CGFloat = 12
        static let large: CGFloat = 16
        /// Playlist and album covers, matching the home radar cards.
        static let cover: CGFloat = 22
        static let panel: CGFloat = 24
    }

    /// Shared spacing rhythm. Safe-area clearance and optical corrections live
    /// with their owning component rather than being rounded to this scale.
    enum Spacing {
        static let micro: CGFloat = 2
        static let tight: CGFloat = 4
        static let small: CGFloat = 8
        static let control: CGFloat = 12
        static let component: CGFloat = 16
        /// Space within a composed component, independent of page section rhythm.
        static let group: CGFloat = 24
        static let phonePage: CGFloat = 20
        static let page: CGFloat = 24
        static let section: CGFloat = 20
        static let largeSection: CGFloat = 24
        static let discoverySection: CGFloat = 32
    }

    /// iOS follows Dynamic Type; desktop keeps a denser reading rhythm.
    /// Symbol sizes and lyric typography are intentionally separate roles.
    enum Typography {
        #if os(iOS)
        static let pageTitle: Font = .largeTitle.bold()
        static let sectionTitle: Font = .title2.weight(.bold)
        static let detailTitle: Font = .title2.bold()
        static let cardTitle: Font = .headline
        static let body: Font = .body
        static let trackTitle: Font = .body.weight(.medium)
        static let secondary: Font = .subheadline
        static let caption: Font = .footnote
        static let badge: Font = .caption2.weight(.medium)
        #else
        static let pageTitle: Font = .system(size: 28, weight: .bold)
        static let sectionTitle: Font = .system(size: 22, weight: .semibold)
        static let detailTitle: Font = .system(size: 22, weight: .bold)
        static let cardTitle: Font = .system(size: 15, weight: .semibold)
        static let body: Font = .system(size: 13)
        static let trackTitle: Font = .system(size: 13, weight: .medium)
        static let secondary: Font = .system(size: 12)
        static let caption: Font = .system(size: 11)
        static let badge: Font = .system(size: 10, weight: .medium)
        #endif
    }

    enum Layout {
        static var contentInset: CGFloat {
            #if os(iOS)
            UIDevice.current.userInterfaceIdiom == .phone ? Spacing.phonePage : Spacing.page
            #else
            Spacing.page
            #endif
        }
        static let dividedColumnSpacing: CGFloat = 32
        static let emptyStateInset: CGFloat = 40
        static let controlHeight: CGFloat = 44
        static let detailActionHeight: CGFloat = 56
        static let trackRowHeight: CGFloat = 64
        static let trackArtworkSize: CGFloat = 48
        static let trackRowHorizontalInset = Spacing.control
        /// Align row content, including its internal inset, to the page edge.
        static var trackListInset: CGFloat { contentInset - trackRowHorizontalInset }
        /// Home song shelves use one column width on Mac, iPad and iPhone:
        /// the width of a 393pt-wide iPhone's column (393 − 2×8 − 20pt peek).
        static let homeSongColumnWidth: CGFloat = 357
        /// Cover cards everywhere match the home radar cards.
        static let cardSize: CGFloat = 178
        /// Row height for a shelf of cover cards: artwork, then up to two lines
        /// of title and one of subtitle.
        static let coverShelfHeight: CGFloat = cardSize + 96
        static let sidebarWidth: CGFloat = 332
        static let playerBarHeight: CGFloat = 64
        static let playerBarHorizontalMargin: CGFloat = 16
        static let playerBarProgressMinimumWidth: CGFloat = 720
        /// Gap between the floating player bar and the window's bottom edge.
        /// Must match the bar's own `.padding(.bottom,)` in PlayerBar.
        static let playerBarBottomMargin: CGFloat = 10
        /// Bottom inset pages need so scrolled content clears the floating bar.
        static var playerChromeClearance: CGFloat { playerBarHeight + playerBarBottomMargin }
        /// Extra breathing margin for scrollable content clearing chrome.
        static let scrollBreathingMargin: CGFloat = 8

        #if os(iOS)
        /// Shared dimensions for the floating iPad playback surface.
        static let iPadPlayerBarHeight = playerBarHeight
        static let iPadPlayerBarHorizontalMargin = playerBarHorizontalMargin
        static let iPadPlayerBarBottomMargin = playerBarBottomMargin
        static let iPadChromeCornerRadius: CGFloat = 26
        static var iPadPlayerChromeClearance: CGFloat {
            iPadPlayerBarHeight + iPadPlayerBarBottomMargin
        }

        #endif

        enum FloatingChrome {
            /// Total height of GlassTabBar: 56pt content + 2 * 4pt inset.
            static let tabBarHeight: CGFloat = 64
            /// Total height of legacy mini player bar: 44pt button + 2 * 4pt vertical padding.
            static let miniPlayerHeight: CGFloat = 52
            static let horizontalMargin: CGFloat = 12
            /// Spacing between mini player and tab bar in customTabInterface.
            static let barSpacing: CGFloat = 8
            /// Bottom padding under the tab bar.
            static let bottomMargin: CGFloat = 6
            /// Breathing margin ensuring content clears above the floating bars.
            static let extraPadding: CGFloat = 12

            /// Clearance needed when only the tab bar is visible.
            static var tabBarClearance: CGFloat {
                tabBarHeight + bottomMargin + extraPadding
            }

            /// Clearance needed when both mini player and tab bar are visible.
            static var fullChromeClearance: CGFloat {
                miniPlayerHeight + barSpacing + tabBarHeight + bottomMargin + extraPadding
            }
        }
        static let minWindowHeight: CGFloat = 640
        static let defaultWindowWidth: CGFloat = 1200
        static let defaultWindowHeight: CGFloat = 780
    }
}

/// Motion tokens (mirrors kaset's `AppAnimation`).
enum AppAnimation {
    /// Button press: feedback lands well inside 100 ms, release
    /// settles a touch slower (100-160 ms band).
    static let pressDown = Animation.easeOut(duration: 0.12)
    static let pressRelease = Animation.easeOut(duration: 0.16)
    static let quick = Animation.easeOut(duration: 0.15)
    static let standard = Animation.easeInOut(duration: 0.25)
    static let smooth = Animation.easeInOut(duration: 0.35)
    static let spring = Animation.spring(response: 0.35, dampingFraction: 0.7)
    static let bouncy = Animation.spring(response: 0.4, dampingFraction: 0.6)
    static let snappy = Animation.spring(response: 0.25, dampingFraction: 0.8)

    static let staggerDelay = 0.04
    static let maxStaggerDelay = 0.4

    static func stagger(for index: Int) -> Double {
        min(Double(index) * staggerDelay, maxStaggerDelay)
    }
}

extension View {
    /// `buttonBorderShape(.circle)` is iOS 17 / macOS 14; older systems keep the default shape.
    @ViewBuilder
    func compatCircleButtonBorderShape() -> some View {
        if #available(iOS 17.0, macOS 14.0, *) { buttonBorderShape(.circle) } else { self }
    }

    /// `scrollClipDisabled` is iOS 17 / macOS 14; older systems clip normally.
    @ViewBuilder
    func compatScrollClipDisabled() -> some View {
        if #available(iOS 17.0, macOS 14.0, *) { scrollClipDisabled() } else { self }
    }

    /// `listSectionSpacing` / `contentMargins` are iOS 17 / macOS 14;
    /// iOS 16 keeps the default list spacing and margins.
    @ViewBuilder
    func compatListSpacing(section: CGFloat, horizontalContentMargin: CGFloat) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            listSectionSpacing(section)
                .contentMargins(.horizontal, horizontalContentMargin, for: .scrollContent)
        } else { self }
    }

    /// Pulls grouped-form content up to match the other phone tabs
    /// (洋洋 2026-12-31: 搜索/设置和主页/我的一样整体上移).
    @ViewBuilder
    func compatTopContentMargin(_ margin: CGFloat) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            contentMargins(.top, margin, for: .scrollContent)
        } else { self }
    }

    /// Hides the toolbar background; `toolbarBackgroundVisibility` is
    /// macOS 15+/iOS 18+, so iOS 17 falls back to `toolbarBackground`.
    @ViewBuilder
    func compatHiddenToolbarBackground() -> some View {
        #if os(macOS)
        toolbarBackgroundVisibility(.hidden, for: .automatic)
        #else
        if #available(iOS 18.0, *) {
            toolbarBackgroundVisibility(.hidden, for: .automatic)
        } else {
            toolbarBackground(.hidden, for: .navigationBar)
        }
        #endif
    }

}
