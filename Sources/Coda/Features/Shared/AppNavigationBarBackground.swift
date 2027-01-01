import SwiftUI

/// The active page supplies the same color to its system bar and window safe areas.
struct AppPageBackgroundKey: PreferenceKey {
    static var defaultValue: Color?
    static func reduce(value: inout Color?, nextValue: () -> Color?) {
        value = nextValue() ?? value
    }
}

private struct AppMainTitleBoundsKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>?
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

private struct AppMainTitleHiddenKey: PreferenceKey {
    static var defaultValue: Bool?
    static func reduce(value: inout Bool?, nextValue: () -> Bool?) {
        value = nextValue() ?? value
    }
}

private struct AppMainTitleHiddenEnvironmentKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var appMainTitleHidden: Bool {
        get { self[AppMainTitleHiddenEnvironmentKey.self] }
        set { self[AppMainTitleHiddenEnvironmentKey.self] = newValue }
    }
}

extension View {
    /// Every main tab shares title sizing and the same native toolbar host.
    func appRootNavigationTitle(_ title: String) -> some View {
        modifier(AppRootNavigationTitle(title: title))
    }

    /// Mark the title itself, rather than the cover or the entire header, so
    /// wrapping, Dynamic Type and different header layouts share one boundary.
    func appMainTitle() -> some View {
        anchorPreference(key: AppMainTitleBoundsKey.self, value: .bounds) { $0 }
    }

    @ViewBuilder
    func appNavigationBarBackground() -> some View {
        modifier(AppNavigationBarBackground())
    }
}

#if os(iOS)
/// Top title bar that temporarily hides while the page scrolls up
/// （洋洋 2027-01-02 真机录屏: 「页面上滑，上方的遮挡暂时隐藏」).
/// The safeAreaInset keeps its full height while hidden, so the
/// scroll view's insets never change mid-gesture: no content jump,
/// no offset feedback loop, the content simply shows through the
/// band the bar used to occlude. Scrolling back down the same
/// accumulated distance, or reaching the top, restores it
/// (BottomBarShrinkPolicy). The opaque page-colour background is
/// part of the hiding view, so nothing透出重叠 while it is shown
/// and nothing is left behind while it is hidden.
struct ScrollHidingTopHeader<Content: View>: View {
    @ObservedObject var tracker: BottomBarShrinkTracker
    /// Keep the bar up regardless of scroll (e.g. settings search
    /// text present, so the field being typed in never vanishes).
    var forceVisible = false
    /// Double-tap top returns to the top （洋洋 2027-01-02). Disabled
    /// while the settings search field is being typed in, so the
    /// double-tap never steals its focus.
    var doubleTapEnabled = true
    @ViewBuilder var content: () -> Content
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var hidden: Bool { tracker.isShrunk && !forceVisible }

    var body: some View {
        content()
            .background {
                Theme.LikedMusic.background(colorScheme)
                    .ignoresSafeArea(.container, edges: .top)
            }
            .opacity(hidden ? 0 : 1)
            .offset(y: hidden && !reduceMotion ? -64 : 0)
            .allowsHitTesting(!hidden)
            .accessibilityHidden(hidden)
            // The double-tap area lives outside the hiding content:
            // it stays live while the bar is hidden (top safe area
            // included) and never consumes single taps or scrolls.
            .background {
                DoubleTapTopArea(tracker: tracker,
                                 isEnabled: doubleTapEnabled) {
                    tracker.scrollToTop(animated: !reduceMotion)
                }
            }
            .animation(reduceMotion ? .easeOut(duration: 0.2)
                       : .spring(response: 0.38, dampingFraction: 0.88),
                       value: hidden)
    }
}

/// Double-tap on the top band (header area plus the top safe area
/// above it, also while the header is scroll-hidden) returns the
/// page to the top （洋洋 2027-01-02: 双击顶部返回）.
///
/// Implemented as a window-level recogniser that never cancels
/// touches: single taps, buttons, the settings search field and
/// scroll pans starting in the band all behave exactly as before;
/// only a genuine double-tap inside the band fires. Touches on
/// controls (search field, clear button) never count, a presented
/// sheet/player blocks it, and a pushed page's top band does not
/// scroll the root page behind it (the touch must land on this
/// page's own scroll view, header, or their hosting container).
private struct DoubleTapTopArea: UIViewRepresentable {
    let tracker: BottomBarShrinkTracker
    var isEnabled: Bool
    var action: () -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.tracker = tracker
        view.isEnabled = isEnabled
        view.action = action
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.tracker = tracker
        view.isEnabled = isEnabled
        view.action = action
        view.installIfNeeded()
    }

    static func dismantleUIView(_ view: ProbeView, coordinator: Void) {
        view.uninstall()
    }

    final class ProbeView: UIView, UIGestureRecognizerDelegate {
        weak var tracker: BottomBarShrinkTracker?
        var isEnabled = true
        var action: () -> Void = {}
        private weak var installedWindow: UIWindow?
        private var recognizer: UITapGestureRecognizer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            installIfNeeded()
        }

        func installIfNeeded() {
            guard installedWindow !== window else { return }
            uninstall()
            guard let window else { return }
            let tap = UITapGestureRecognizer(target: self,
                                             action: #selector(handleDoubleTap))
            tap.numberOfTapsRequired = 2
            tap.cancelsTouchesInView = false
            tap.delegate = self
            window.addGestureRecognizer(tap)
            recognizer = tap
            installedWindow = window
        }

        func uninstall() {
            if let recognizer { installedWindow?.removeGestureRecognizer(recognizer) }
            recognizer = nil
            installedWindow = nil
        }

        @objc private func handleDoubleTap() {
            action()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldReceive touch: UITouch) -> Bool {
            guard isEnabled, let window, installedWindow === window else { return false }
            // This tab must actually be on screen (retained tabs
            // keep their headers in the hierarchy).
            var ancestor: UIView? = self
            while let view = ancestor {
                if view.isHidden || view.alpha < 0.01 { return false }
                ancestor = view.superview
            }
            // A sheet / player over the tab owns the top band.
            if window.rootViewController?.presentedViewController != nil { return false }
            // Inside the header band or the safe area above it.
            let band = convert(bounds, to: window)
            let location = touch.location(in: window)
            guard location.y <= band.maxY,
                  location.x >= band.minX, location.x <= band.maxX else { return false }
            guard let hit = touch.view else { return false }
            // Controls keep their touches: the settings search
            // field and its clear button never trigger scroll-to-top.
            var node: UIView? = hit
            while let view = node {
                if view is UIControl { return false }
                node = view.superview
            }
            // The touch must belong to this page: its scroll view,
            // its header, or the hosting container hit in empty
            // header space. A pushed page hits its own container.
            if let scroll = tracker?.primaryScrollView,
               hit === scroll || hit.isDescendant(of: scroll) { return true }
            if hit === self || hit.isDescendant(of: self) { return true }
            node = superview
            while let view = node {
                if hit === view { return true }
                node = view.superview
            }
            return false
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }
    }
}
#endif

private struct AppRootNavigationTitle: ViewModifier {
    let title: String
    #if os(macOS)
    @ObservedObject private var player = PlayerChromeState.shared
    #endif
    @Environment(\.compactWindowLayout) private var compactWindowLayout
    #if os(iOS)
    /// One hide tracker per tab header; the page's primary scroll
    /// view feeds it through the environment (SceneScrollProbe).
    @StateObject private var headerTracker = BottomBarShrinkTracker()
    #endif
    var phoneLayout = PhonePageLayout()

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if phoneLayout.isEnabled {
            // Phone root pages （洋洋 2026-12-31 再往上移）: no system
            // large-title bar (its empty toolbar row pushed every page
            // down); the 34pt title sits right under the safe area,
            // Apple Music style, identical on all four tabs.
            content
                .environment(\.appHeaderScrollTracker, headerTracker)
                .navigationTitle("")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.hidden, for: .navigationBar)
                .safeAreaInset(edge: .top, spacing: 0) {
                    // 上滑暂时隐藏整条标题栏（实底一起走），下滑
                    // 或回顶部恢复；显示时实底遮住滚动内容不透出
                    // 重叠，不加雾蒙蒙模糊（洋洋 2027-01-02）。
                    ScrollHidingTopHeader(tracker: headerTracker) {
                        HStack(spacing: 0) {
                            Text(title)
                                .font(.system(size: 34, weight: .bold))
                                .lineLimit(1)
                                .accessibilityAddTraits(.isHeader)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 2)
                        .padding(.bottom, 6)
                    }
                }
        } else {
            content
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.large)
        }
        #else
        content
            .navigationTitle(compactWindowLayout ? "" : title)
            .toolbar {
                // AppKit's editor-style title moves leading when actions appear.
                // Use the standard principal item for every compact root tab.
                if compactWindowLayout && !player.showNowPlaying {
                    ToolbarItem(placement: .principal) {
                        Text(title)
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
            }
            #endif
    }
}

private struct AppNavigationBarBackground: ViewModifier {
    @State private var mainTitleHidden: Bool?
    @State private var pageBackground: Color?
    var phoneLayout = PhonePageLayout()
    #if os(macOS)
    @ObservedObject private var player = PlayerChromeState.shared
    #endif
    func body(content: Content) -> some View {
        titleTracking(content)
            #if os(iOS)
            .toolbarRole(.navigationStack)
            .toolbar(phoneLayout.isEnabled ? .visible : .hidden, for: .navigationBar)
            .modifier(PhoneNavigationGlass(backgroundColor: pageBackground))
            #else
            // MainWindowConfigurator controls NSToolbar visibility. Hiding the
            // SwiftUI window toolbar also removes the native window buttons
            // from a hidden-titlebar window on current macOS releases.
            .toolbar {
                if phoneLayout.isEnabled && player.showNowPlaying {
                    ToolbarItem(placement: .principal) {
                        Color.clear
                            .frame(width: 1, height: 1)
                            .accessibilityHidden(true)
                    }
                }
            }
            #endif
            .onPreferenceChange(AppPageBackgroundKey.self) { pageBackground = $0 }
    }

    private func titleTracking(_ content: Content) -> some View {
        content
            .environment(\.appMainTitleHidden, mainTitleHidden ?? false)
            .backgroundPreferenceValue(AppMainTitleBoundsKey.self) { anchor in
                GeometryReader { viewport in
                    Color.clear.preference(key: AppMainTitleHiddenKey.self,
                        value: anchor.map { viewport[$0].maxY <= viewport.safeAreaInsets.top })
                }
            }
            .onPreferenceChange(AppMainTitleHiddenKey.self) { mainTitleHidden = $0 }
            // A retained parent page must not consume a pushed page's title.
            .transformPreference(AppMainTitleBoundsKey.self) { $0 = nil }
            .transformPreference(AppMainTitleHiddenKey.self) { $0 = nil }
    }
}

#if os(iOS)
/// Decorate the system bar on older releases; UIKit still owns layout,
/// titles and the back gesture. No foggy scroll-edge blur on either
/// edge （洋洋 2026-12-31): iOS 26 hides the system scroll edge effect
/// so content passes under the clear Liquid Glass chrome untouched,
/// older systems get a transparent, blur-free bar background.
private struct PhoneNavigationGlass: ViewModifier {
    let backgroundColor: Color?
    var phoneLayout = PhonePageLayout()
    @ViewBuilder
    func body(content: Content) -> some View {
        if phoneLayout.isEnabled {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                content.scrollEdgeEffectHidden(true, for: [.top, .bottom])
            } else {
                content.background(LegacyPhoneNavigationGlass(backgroundColor: backgroundColor))
            }
            #else
            content.background(LegacyPhoneNavigationGlass(backgroundColor: backgroundColor))
            #endif
        } else { content }
    }
}

/// Style the existing navigation bar, including its status-bar extension, so
/// large titles and pushed pages keep UIKit's sizing and back gestures.
private struct LegacyPhoneNavigationGlass: UIViewControllerRepresentable {
    let backgroundColor: Color?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func makeUIViewController(context: Context) -> NavigationGlassController {
        NavigationGlassController()
    }

    func updateUIViewController(_ controller: NavigationGlassController, context: Context) {
        controller.pageBackground = backgroundColor.map { UIColor($0) }
        controller.dark = colorScheme == .dark
        controller.reduceTransparency = reduceTransparency
        controller.applyAppearance()
    }
}

private final class NavigationGlassController: UIViewController {
    var pageBackground: UIColor?
    var dark = false
    var reduceTransparency = false

    override func loadView() {
        view = UIView()
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        applyAppearance()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        applyAppearance()
    }

    func applyAppearance() {
        // Updates can arrive while a retained tab is off screen. Its next
        // appearance will apply its own environment without recoloring another tab.
        guard isViewLoaded, view.window != nil,
              let bar = navigationController?.navigationBar else { return }
        let appearance = UINavigationBarAppearance()
        appearance.configureWithTransparentBackground()
        if reduceTransparency {
            appearance.backgroundColor = pageBackground ?? .systemBackground
        } else {
            // No backdrop blur: the foggy material edge is gone
            // （洋洋 2026-12-31). A clear translucent tint only, the
            // pre-iOS 26 stand-in for Liquid Glass; toolbar buttons
            // keep their own glass surfaces.
            appearance.backgroundColor = (dark ? UIColor.black : .white)
                .withAlphaComponent(GlassSurfaceStyle.faceOpacity(dark: dark))
            appearance.shadowColor = .clear
        }
        bar.standardAppearance = appearance
        // At the scroll edge, match the page without a material tint or seam.
        let scrollEdge = UINavigationBarAppearance()
        scrollEdge.configureWithOpaqueBackground()
        scrollEdge.backgroundColor = pageBackground ?? .systemBackground
        scrollEdge.shadowColor = .clear
        bar.scrollEdgeAppearance = scrollEdge
        bar.compactAppearance = appearance
        bar.compactScrollEdgeAppearance = scrollEdge
    }

}

#endif
