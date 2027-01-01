import SwiftUI

// MARK: - Android-borrowed interaction policies (independent implementation)
//
// Parameters and interaction ideas were learned from MeiloX (GPL: only the
// numeric thresholds / behaviour were studied, no code copied), Zoomable and
// Reorderable (Apache-2.0: snap-back pinch peek and drag-to-reorder
// behaviour re-implemented from scratch in SwiftUI). See README 致谢.

/// Bottom-bar scroll shrink (legacy custom bar, pre-iOS 26; iOS 26 keeps the
/// system `tabBarMinimizeBehavior`).
///
/// Rules: the page must actually be scrollable by at least
/// `minimumScrollableRange`; only user-driven scrolling counts (programmatic
/// offset changes never shrink or expand the bar); the bar shrinks after
/// `displacementThreshold` of accumulated downward scroll and expands after
/// the same amount accumulated in reverse. While accumulating, the bar
/// pre-shrinks by up to `hintFraction` (5%) as a hint.
struct BottomBarShrinkPolicy: Equatable {
    static let minimumScrollableRange: CGFloat = 96
    static let displacementThreshold: CGFloat = 64
    static let hintFraction: CGFloat = 0.05

    private(set) var isShrunk = false
    private var accumulatedDown: CGFloat = 0
    private var accumulatedUp: CGFloat = 0

    /// 0 = fully expanded, 1 = fully shrunk; the 5% hint lives in between.
    var collapseFraction: CGFloat {
        if isShrunk {
            let hint = Self.hintFraction
                * min(accumulatedUp / Self.displacementThreshold, 1)
            return 1 - hint
        }
        return Self.hintFraction
            * min(accumulatedDown / Self.displacementThreshold, 1)
    }

    mutating func reset() {
        isShrunk = false
        accumulatedDown = 0
        accumulatedUp = 0
    }

    /// Feed one scroll-offset change. `deltaY > 0` means the content scrolled
    /// down (offset increased). Returns true when `isShrunk` flipped.
    @discardableResult
    mutating func consume(deltaY: CGFloat,
                          offsetY: CGFloat,
                          minimumOffsetY: CGFloat,
                          scrollableRange: CGFloat,
                          isUserDriven: Bool) -> Bool {
        guard deltaY.isFinite, offsetY.isFinite else { return false }
        // Programmatic scrolling (restore, scroll-to-top, tab switch layout)
        // never triggers the bar; it only re-baselines the accumulators so
        // the next real gesture starts from zero.
        guard isUserDriven else {
            accumulatedDown = 0
            accumulatedUp = 0
            return false
        }
        // Back at the very top the bar is always expanded.
        if offsetY <= minimumOffsetY + 0.5 {
            let flipped = isShrunk
            reset()
            return flipped
        }
        // A page that barely scrolls must not shrink the bar at all.
        guard scrollableRange >= Self.minimumScrollableRange else {
            accumulatedDown = 0
            accumulatedUp = 0
            return false
        }
        if deltaY > 0 {
            accumulatedUp = 0
            guard !isShrunk else { return false }
            accumulatedDown += deltaY
            if accumulatedDown >= Self.displacementThreshold {
                isShrunk = true
                accumulatedDown = 0
                return true
            }
        } else if deltaY < 0 {
            accumulatedDown = 0
            guard isShrunk else { return false }
            accumulatedUp += -deltaY
            if accumulatedUp >= Self.displacementThreshold {
                isShrunk = false
                accumulatedUp = 0
                return true
            }
        }
        return false
    }
}

#if os(iOS)
/// Observable wrapper feeding `BottomBarShrinkPolicy` from the primary
/// scroll view of the visible page (see SceneScrollProbe).
final class BottomBarShrinkTracker: ObservableObject {
    @Published private(set) var collapseFraction: CGFloat = 0
    @Published private(set) var isShrunk = false
    private var policy = BottomBarShrinkPolicy()
    /// The tab's primary scroll view, registered by SceneScrollProbe
    /// so a double-tap on the top header can return it to the top
    /// （洋洋 2027-01-02: 双击顶部返回）.
    private(set) weak var primaryScrollView: UIScrollView?

    func registerPrimaryScrollView(_ scrollView: UIScrollView?) {
        primaryScrollView = scrollView
    }

    /// Double-tap top: restore the header immediately and animate
    /// the primary scroll view back to its very top.
    func scrollToTop(animated: Bool = true) {
        reset()
        guard let scrollView = primaryScrollView, scrollView.window != nil else { return }
        let insets = scrollView.adjustedContentInset
        scrollView.setContentOffset(
            CGPoint(x: -insets.left, y: -insets.top), animated: animated)
    }

    func consume(deltaY: CGFloat, offsetY: CGFloat,
                 minimumOffsetY: CGFloat, scrollableRange: CGFloat,
                 isUserDriven: Bool) {
        policy.consume(deltaY: deltaY, offsetY: offsetY,
                       minimumOffsetY: minimumOffsetY,
                       scrollableRange: scrollableRange,
                       isUserDriven: isUserDriven)
        publish()
    }

    func reset() {
        policy.reset()
        publish()
    }

    private func publish() {
        // Quantise the hint so a scroll does not republish every frame.
        let fraction = (policy.collapseFraction * 200).rounded() / 200
        if collapseFraction != fraction {
            collapseFraction = fraction
        }
        if isShrunk != policy.isShrunk {
            isShrunk = policy.isShrunk
        }
    }
}

private struct BottomBarShrinkTrackerKey: EnvironmentKey {
    static let defaultValue: BottomBarShrinkTracker? = nil
}

extension EnvironmentValues {
    var bottomBarShrinkTracker: BottomBarShrinkTracker? {
        get { self[BottomBarShrinkTrackerKey.self] }
        set { self[BottomBarShrinkTrackerKey.self] = newValue }
    }
}

/// Per-tab top-header hide tracker （洋洋 2027-01-02: 页面上滑，上方的
/// 遮挡暂时隐藏）. Same policy as the bottom bar (64pt accumulated
/// user scroll flips, top always restores) but one instance per tab
/// header, so switching tabs never inherits another page's hidden
/// title. Fed by the same SceneScrollProbe observation.
private struct AppHeaderScrollTrackerKey: EnvironmentKey {
    static let defaultValue: BottomBarShrinkTracker? = nil
}

extension EnvironmentValues {
    var appHeaderScrollTracker: BottomBarShrinkTracker? {
        get { self[AppHeaderScrollTrackerKey.self] }
        set { self[AppHeaderScrollTrackerKey.self] = newValue }
    }
}
#endif

/// Cover snap-back pinch peek: pinch zooms up to `maximumScale` and springs
/// back to the resting scale on release; double-tap toggles the resting
/// scale between 1 and `doubleTapScale`.
enum CoverPeekPolicy {
    static let doubleTapScale: CGFloat = 2.5
    static let maximumScale: CGFloat = 5
    /// Slight rubber-band below the resting scale while pinching in.
    static let minimumDisplayScale: CGFloat = 0.85

    static func displayScale(resting: CGFloat, pinch: CGFloat) -> CGFloat {
        guard resting.isFinite, pinch.isFinite, pinch > 0 else { return resting }
        return min(max(resting * pinch, minimumDisplayScale), maximumScale)
    }

    static func toggledRestingScale(current: CGFloat) -> CGFloat {
        current > 1 ? 1 : doubleTapScale
    }

    /// Pan clamp so the zoomed cover never reveals past its own edges.
    static func clampedPan(_ pan: CGSize, scale: CGFloat, size: CGFloat) -> CGSize {
        guard scale > 1, size > 0 else { return .zero }
        let limit = (scale - 1) * size / 2
        return CGSize(width: min(max(pan.width, -limit), limit),
                      height: min(max(pan.height, -limit), limit))
    }
}

/// Queue drag-to-reorder geometry: a row swaps once the dragged row's centre
/// crosses the neighbour's centre line; near the list edges the list
/// auto-scrolls with a speed proportional to edge penetration.
enum QueueReorderPolicy {
    static let edgeZone: CGFloat = 56
    static let maximumAutoScrollSpeed: CGFloat = 420 // pt per second

    /// Target index for a drag of `translationY` from `startIndex`.
    /// Rounding is the centre-line rule: half a stride crosses the line.
    static func targetIndex(startIndex: Int, translationY: CGFloat,
                            stride: CGFloat, count: Int) -> Int {
        guard count > 0, stride > 0, translationY.isFinite else { return startIndex }
        let steps = Int((translationY / stride).rounded())
        return min(max(startIndex + steps, 0), count - 1)
    }

    /// Vertical offset a non-dragged row takes while `startIndex` is dragged
    /// to `targetIndex`, opening the gap the dragged row will land in.
    static func displacedOffset(rowIndex: Int, startIndex: Int,
                                targetIndex: Int, stride: CGFloat) -> CGFloat {
        if targetIndex > startIndex, rowIndex > startIndex, rowIndex <= targetIndex {
            return -stride
        }
        if targetIndex < startIndex, rowIndex < startIndex, rowIndex >= targetIndex {
            return stride
        }
        return 0
    }

    /// Auto-scroll velocity (pt/s, signed) for a finger at `fingerY` inside a
    /// viewport of `viewportHeight`; zero outside the edge zones.
    static func autoScrollVelocity(fingerY: CGFloat, viewportHeight: CGFloat) -> CGFloat {
        guard fingerY.isFinite, viewportHeight > edgeZone * 2 else { return 0 }
        if fingerY < edgeZone {
            let penetration = min(max((edgeZone - fingerY) / edgeZone, 0), 1)
            return -maximumAutoScrollSpeed * penetration
        }
        let bottomDistance = viewportHeight - fingerY
        if bottomDistance < edgeZone {
            let penetration = min(max((edgeZone - bottomDistance) / edgeZone, 0), 1)
            return maximumAutoScrollSpeed * penetration
        }
        return 0
    }

    /// `move(fromOffsets:toOffset:)` destination that lands the row dragged
    /// from `startIndex` at final position `targetIndex`.
    static func moveDestination(startIndex: Int, targetIndex: Int) -> Int {
        targetIndex > startIndex ? targetIndex + 1 : targetIndex
    }
}

// MARK: - Independent glass controls

/// One control, one glass surface, one outline. Each control samples the
/// backdrop on its own (`glassEffect` per view, deliberately no shared
/// container that would fuse neighbours into one blob) and carries its own
/// hairline stroke, per the liquid-glass rule that every button keeps its
/// own contour.
struct IndependentGlassControl<S: Shape>: ViewModifier {
    let shape: S
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        // Clear interactive glass, one rim only: native glassEffect
        // already draws its edge lighting, and the extra stroke we
        // used to overlay doubled it into a thick grey outline that
        // killed the transparency (洋洋 2026-12-30 真机反馈).
        content
            .liquidGlass(.clearInteractive, tint: Theme.ColdGlass.glassTint, in: shape)
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.28 : 0.12),
                    radius: 14, y: 5)
    }
}

extension View {
    func independentGlass<S: Shape>(in shape: S) -> some View {
        modifier(IndependentGlassControl(shape: shape))
    }
}

// MARK: - Cover peek modifier (iOS)

#if os(iOS)
/// Snap-back pinch peek for the now-playing cover. Coexists with the
/// horizontal swipe-to-skip and the downward dismiss drag: pinch is a
/// two-finger gesture, double-tap is discrete, and one-finger pan only
/// engages while zoomed (the parent disables swipe-to-skip then via
/// `onZoomActiveChange`).
struct CoverPeekModifier: ViewModifier {
    /// Cover edge length; peek only applies to the large artwork.
    let size: CGFloat
    /// Identity of the current track; changing track resets the peek.
    let trackID: Int?
    var onZoomActiveChange: (Bool) -> Void = { _ in }
    /// Single-tap action (player page: play/pause). When set,
    /// single and double tap are exclusive — the double-tap zoom
    /// wins and a double-tap never also fires the single tap;
    /// the single tap waits out the double-tap window.
    var onSingleTap: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var restingScale: CGFloat = 1
    @State private var pinchScale: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var panAtDragStart: CGSize?
    @State private var isPinching = false

    private var isEnabled: Bool { size > 120 }
    private var displayScale: CGFloat {
        CoverPeekPolicy.displayScale(resting: restingScale, pinch: pinchScale)
    }
    private var zoomActive: Bool { isEnabled && (restingScale > 1 || isPinching) }

    func body(content: Content) -> some View {
        // Branch in the view body, not a gesture builder: the
        // exclusive and plain double-tap have different gesture
        // types, and the deployment target predates relying on
        // gesture result builders here.
        if let onSingleTap {
            base(content)
                .simultaneousGesture(
                    doubleTapGesture.exclusively(before:
                        TapGesture().onEnded {
                            guard isEnabled else { return }
                            onSingleTap()
                        }))
        } else {
            base(content)
                .simultaneousGesture(doubleTapGesture)
        }
    }

    private func base(_ content: Content) -> some View {
        content
            .scaleEffect(isEnabled ? displayScale : 1)
            .offset(isEnabled ? CoverPeekPolicy.clampedPan(pan, scale: displayScale, size: size) : .zero)
            .zIndex(zoomActive ? 10 : 0)
            .simultaneousGesture(pinchGesture)
            .simultaneousGesture(panGesture)
            .onChange(of: zoomActive) { onZoomActiveChange($0) }
            .onChange(of: trackID) { _ in reset() }
            .onChange(of: isEnabled) { enabled in if !enabled { reset() } }
    }

    private var snapBack: Animation? {
        reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.78)
    }

    private func reset() {
        restingScale = 1
        pinchScale = 1
        pan = .zero
        panAtDragStart = nil
        isPinching = false
    }

    private var pinchGesture: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                guard isEnabled else { return }
                isPinching = true
                pinchScale = value
            }
            .onEnded { _ in
                guard isEnabled else { return }
                // Snap back to the resting scale (1, or 2.5 after double-tap).
                withAnimation(snapBack) {
                    pinchScale = 1
                    pan = CoverPeekPolicy.clampedPan(pan, scale: restingScale, size: size)
                }
                isPinching = false
            }
    }

    private var doubleTapGesture: some Gesture {
        SpatialTapGesture(count: 2)
            .onEnded { value in
                guard isEnabled else { return }
                let target = CoverPeekPolicy.toggledRestingScale(current: restingScale)
                withAnimation(snapBack) {
                    restingScale = target
                    if target > 1 {
                        // Centre the tapped point as far as the pan clamp allows.
                        let centred = CGSize(width: (size / 2 - value.location.x) * target,
                                             height: (size / 2 - value.location.y) * target)
                        pan = CoverPeekPolicy.clampedPan(centred, scale: target, size: size)
                    } else {
                        pan = .zero
                    }
                    panAtDragStart = nil
                }
            }
    }

    private var panGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                // One-finger pan only while zoomed; at rest the drag belongs
                // to swipe-to-skip / dismiss.
                guard isEnabled, restingScale > 1, !isPinching else { return }
                if panAtDragStart == nil { panAtDragStart = pan }
                let base = panAtDragStart ?? .zero
                pan = CoverPeekPolicy.clampedPan(
                    CGSize(width: base.width + value.translation.width,
                           height: base.height + value.translation.height),
                    scale: displayScale, size: size)
            }
            .onEnded { _ in
                panAtDragStart = nil
            }
    }
}
#endif
