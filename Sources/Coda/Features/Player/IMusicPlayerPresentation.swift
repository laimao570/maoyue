#if os(iOS)
import SwiftUI
import UIKit
import QuartzCore

// MARK: - iMusic player presentation, ported 1:1
//
// Source: DreamDZL/iMusic, platforms/ios/Sources/Kumone/Features/Player/
// NativeNowPlayingCover.swift, NowPlayingPresentation.swift,
// PlayerCollapseGeometry.swift, PlayerMotionFrameRateLease.swift.
// A custom UIKit presentation: the player expands from the mini-player
// artwork (spring 0.56s, damping 0.84) and collapses back into it
// (0.46s), with the artwork flying between the two surfaces and an
// interactive drag-to-close. iOS 16 compatible: the artwork source uses
// ObservableObject instead of iMusic's @Observable (iOS 17+).

// MARK: - Metrics

/// Shared geometry and interaction constants for the iMusic player
/// presentation (iMusic's `NowPlayingPresentationMetrics`).
enum IMusicPresentationMetrics {
    static let indicatorTopSpacing: CGFloat = 1
    static let indicatorWidth: CGFloat = 44
    static let indicatorHeight: CGFloat = 5
    static let indicatorHitWidth: CGFloat = 180
    static let indicatorHitHeight: CGFloat = 82

    static let dismissDistance: CGFloat = 110
    static let dismissPrediction: CGFloat = 190
    /// Style-driven (设置 › 胶囊过渡, default 液态绽放 0.58/0.48/0.86).
    /// Read straight from UserDefaults: SettingsManager is @MainActor,
    /// and these metrics are referenced from nonisolated contexts
    /// (1.4.8 build error). Key must match
    /// SettingsManager.Keys.capsuleTransitionStyle.
    static var transitionStyle: CapsuleTransitionStyle {
        UserDefaults.standard.string(forKey: "settings.capsuleTransitionStyle")
            .flatMap(CapsuleTransitionStyle.init(rawValue:)) ?? .liquidBloom
    }
    static var expandTransitionDuration: TimeInterval { transitionStyle.expandDuration }
    static var dismissTransitionDuration: TimeInterval { transitionStyle.dismissDuration }
    static var transitionSpringDamping: CGFloat { CGFloat(transitionStyle.springDamping) }
    static let expandFadeDelay: CGFloat = 0.08
    static let dismissFadeDelay: CGFloat = 0.22
    static let miniPlayerExpandDistance: CGFloat = 28
    static let miniPlayerExpandPrediction: CGFloat = 72

    static func isLyricsControlsRevealTap(
        locationY: CGFloat,
        pageHeight: CGFloat,
        revealRegionHeight: CGFloat,
        controlsVisible: Bool
    ) -> Bool {
        guard !controlsVisible, pageHeight > 0, revealRegionHeight > 0 else { return false }
        return locationY >= pageHeight - revealRegionHeight
    }

    static func shouldDismiss(
        translation: CGFloat,
        predictedTranslation: CGFloat
    ) -> Bool {
        translation > dismissDistance || predictedTranslation > dismissPrediction
    }

    static func shouldExpandFromMiniPlayer(
        translation: CGFloat,
        predictedTranslation: CGFloat
    ) -> Bool {
        translation < -miniPlayerExpandDistance
            || predictedTranslation < -miniPlayerExpandPrediction
    }
}

// MARK: - Dismiss policy + environment

struct IMusicDismissDragAction {
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat, CGFloat) -> Void
}

private struct DismissNowPlayingDragActionKey: EnvironmentKey {
    static let defaultValue: IMusicDismissDragAction? = nil
}

private struct NowPlayingDismissRegionKey: EnvironmentKey {
    static let defaultValue: ((UIView, Bool, Bool) -> Void)? = nil
}

private struct PlayerCardCornerRadiusKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var dismissNowPlayingDragAction: IMusicDismissDragAction? {
        get { self[DismissNowPlayingDragActionKey.self] }
        set { self[DismissNowPlayingDragActionKey.self] = newValue }
    }

    var nowPlayingDismissRegion: ((UIView, Bool, Bool) -> Void)? {
        get { self[NowPlayingDismissRegionKey.self] }
        set { self[NowPlayingDismissRegionKey.self] = newValue }
    }

    var playerCardCornerRadius: CGFloat {
        get { self[PlayerCardCornerRadiusKey.self] }
        set { self[PlayerCardCornerRadiusKey.self] = newValue }
    }
}

/// Rounds the player's full-bleed backdrop while it is pulled down. Applied
/// to the backdrop *before* `ignoresSafeArea`, so it clips at the screen edge.
struct IMusicPlayerCardClip: ViewModifier {
    @Environment(\.playerCardCornerRadius) private var cornerRadius

    func body(content: Content) -> some View {
        content.clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

enum IMusicDismissPolicy {
    static func shouldCloseBinding(
        completed: Bool, active: Bool, requestedDismissal: Bool,
        dismissalRevision: Int, currentRevision: Int
    ) -> Bool {
        completed && active && !requestedDismissal && dismissalRevision == currentRevision
    }

    static func shouldBeginPan(velocity: CGPoint) -> Bool {
        velocity.x.isFinite && velocity.y.isFinite
            && velocity.y > 0 && velocity.y > abs(velocity.x) * 1.25
    }

    static func shouldRequestDismiss(translation: CGSize, predicted: CGSize) -> Bool {
        guard translation.width.isFinite, translation.height.isFinite,
              predicted.width.isFinite, predicted.height.isFinite,
              translation.height >= 44,
              translation.height > abs(translation.width) * 1.25 else { return false }
        return translation.height > IMusicPresentationMetrics.dismissDistance
            || (predicted.height > IMusicPresentationMetrics.dismissPrediction
                && predicted.height > abs(predicted.width) * 1.25)
    }
}

private struct IMusicDismissRegionMarker: UIViewRepresentable {
    let register: (UIView, Bool, Bool) -> Void
    var acceptsTap = false
    var excluded = false

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        register(view, acceptsTap, excluded)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        register(view, acceptsTap, excluded)
    }
}

/// Apply to sliders/buttons/decks inside a broad opted-in song-page surface.
/// Lyrics scrolling must stay outside that surface (or explicitly excluded).
struct IMusicNowPlayingDismissExclusion: ViewModifier {
    @Environment(\.nowPlayingDismissRegion) private var register

    @ViewBuilder func body(content: Content) -> some View {
        if let register {
            content.background(IMusicDismissRegionMarker(register: register, excluded: true))
        } else {
            content
        }
    }
}

/// Opt in the grabber, artwork and non-control song-page surface, not lyrics.
/// UIKit owns native-cover recognition; SwiftUI is a compatibility fallback.
struct IMusicNowPlayingDismissRequest: ViewModifier {
    @Environment(\.dismissNowPlayingAction) private var dismiss
    @Environment(\.dismissNowPlayingDragAction) private var dragAction
    @Environment(\.nowPlayingDismissRegion) private var register
    @GestureState private var isDragging = false
    var acceptsTap = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if let register {
            content.background(IMusicDismissRegionMarker(register: register, acceptsTap: acceptsTap))
        } else {
            fallback(content: content)
        }
    }

    @ViewBuilder
    private func fallback(content: Content) -> some View {
        if acceptsTap {
            content.gesture(
                DragGesture(minimumDistance: 14, coordinateSpace: .global)
                    .updating($isDragging) { _, state, _ in state = true }
                    .onChanged(reportDrag)
                    .exclusively(before: TapGesture())
                    .onEnded { result in
                        switch result {
                        case .first(let drag): requestDismissal(drag)
                        case .second: dismiss?()
                        }
                    }
            )
            .onChange(of: isDragging) { dragging in
                if !dragging {
                    DispatchQueue.main.async { dragAction?.onEnded(0, 0) }
                }
            }
        } else {
            content.simultaneousGesture(
                DragGesture(minimumDistance: 14, coordinateSpace: .global)
                    .updating($isDragging) { _, state, _ in state = true }
                    .onChanged(reportDrag)
                    .onEnded(requestDismissal)
            )
            .onChange(of: isDragging) { dragging in
                if !dragging {
                    DispatchQueue.main.async { dragAction?.onEnded(0, 0) }
                }
            }
        }
    }

    private func requestDismissal(_ value: DragGesture.Value) {
        if let dragAction {
            let downward = value.translation.height > abs(value.translation.width) * 1.25
            let accepts = IMusicDismissPolicy.shouldRequestDismiss(
                translation: value.translation, predicted: value.predictedEndTranslation
            )
            dragAction.onEnded(downward ? value.translation.height : 0,
                               accepts ? value.predictedEndTranslation.height : 0)
            return
        }
        guard IMusicDismissPolicy.shouldRequestDismiss(
            translation: value.translation, predicted: value.predictedEndTranslation
        ) else { return }
        dismiss?()
    }

    private func reportDrag(_ value: DragGesture.Value) {
        let downward = value.translation.height > abs(value.translation.width) * 1.25
        dragAction?.onChanged(downward ? value.translation.height : 0)
    }
}

// MARK: - Frame rate lease

/// A short-lived ProMotion request for interaction, separate from the much
/// slower decorative background budget. The OS still owns actual scheduling.
@MainActor
final class IMusicFrameRateLease: NSObject, ObservableObject {
    weak var window: UIWindow?
    private var link: CADisplayLink?
    private var deadline: CFTimeInterval = 0
    private lazy var target = TickTarget(owner: self)

    static func range(maximum: Int, lowPower: Bool,
                      thermal: ProcessInfo.ThermalState) -> CAFrameRateRange {
        let panel = Float(max(1, maximum))
        let constrained = lowPower || thermal == .serious || thermal == .critical
        let ceiling = min(panel, constrained ? 60 : panel)
        return CAFrameRateRange(minimum: min(ceiling, 80), maximum: ceiling, preferred: ceiling)
    }

    func request(duration: TimeInterval = 0.85) {
        guard let window, window.windowScene?.activationState == .foregroundActive,
              !UIAccessibility.isReduceMotionEnabled, duration.isFinite, duration > 0 else { return }
        deadline = CACurrentMediaTime() + min(duration, 2)
        let displayLink: CADisplayLink
        if let link { displayLink = link }
        else {
            displayLink = CADisplayLink(target: target, selector: #selector(TickTarget.tick(_:)))
            link = displayLink
            displayLink.add(to: .main, forMode: .common)
        }
        displayLink.preferredFrameRateRange = Self.range(
            maximum: window.screen.maximumFramesPerSecond,
            lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermal: ProcessInfo.processInfo.thermalState)
    }

    func stop() {
        link?.invalidate()
        link = nil
        deadline = 0
    }

    private func tick(_ displayLink: CADisplayLink) {
        if CACurrentMediaTime() >= deadline || window?.windowScene?.activationState != .foregroundActive {
            stop()
        }
    }

    deinit { link?.invalidate() }

    @MainActor
    private final class TickTarget: NSObject {
        weak var owner: IMusicFrameRateLease?
        init(owner: IMusicFrameRateLease) { self.owner = owner }
        @objc func tick(_ link: CADisplayLink) { owner?.tick(link) }
    }
}

struct IMusicFrameRateAnchor: UIViewRepresentable {
    let lease: IMusicFrameRateLease

    func makeUIView(context: Context) -> UIView { Anchor(lease: lease) }
    func updateUIView(_ uiView: UIView, context: Context) {
        (uiView as? Anchor)?.lease = lease
        lease.window = uiView.window
    }
    static func dismantleUIView(_ uiView: UIView, coordinator: ()) {
        (uiView as? Anchor)?.lease?.stop()
    }

    private final class Anchor: UIView {
        weak var lease: IMusicFrameRateLease?
        init(lease: IMusicFrameRateLease) {
            self.lease = lease
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            lease?.window = window
            if window == nil { lease?.stop() }
        }
    }
}

// MARK: - Collapse geometry

/// A frozen, window-local path, independent of the distance/velocity commit policy.
/// The player keeps its aspect ratio; the real mini player supplies the landing
/// point, not a stretched rendering of the full player's controls.
struct IMusicCollapseGeometry {
    struct Pose {
        let progress: CGFloat
        let scale: CGFloat
        let offset: CGPoint

        var transform: CGAffineTransform {
            CGAffineTransform(translationX: offset.x, y: offset.y)
                .scaledBy(x: scale, y: scale)
        }
    }

    let baseFrame: CGRect
    let viewport: CGRect
    let targetFrame: CGRect
    let usesFallback: Bool
    let travel: CGFloat
    private let startScale: CGFloat
    private let startOffset: CGPoint
    private let endScale: CGFloat
    private let endOffset: CGPoint

    init?(baseFrame: CGRect, viewport: CGRect, sourceFrame: CGRect?,
          grabY: CGFloat? = nil, initialTransform: CGAffineTransform = .identity) {
        guard Self.isUsableFrame(baseFrame), Self.isUsableFrame(viewport),
              baseFrame.width >= 44, baseFrame.height >= 44,
              viewport.width >= 44, viewport.height >= 44,
              baseFrame.width <= viewport.width * 2,
              baseFrame.height <= viewport.height * 2 else { return nil }
        self.baseFrame = baseFrame
        self.viewport = viewport
        let validSource = sourceFrame.flatMap { Self.validSource($0, base: baseFrame, viewport: viewport) }
        usesFallback = validSource == nil
        let target = validSource ?? Self.fallbackFrame(base: baseFrame, viewport: viewport)
        targetFrame = target
        let finalScale = min(1, min(target.width / baseFrame.width, target.height / baseFrame.height))
        endScale = finalScale
        endOffset = CGPoint(x: target.midX - baseFrame.midX, y: target.midY - baseFrame.midY)

        let initial = Self.usableUniformTransform(initialTransform)
            && abs(initialTransform.tx) <= viewport.width * 2
            && abs(initialTransform.ty) <= viewport.height * 2 ? initialTransform : .identity
        let firstScale = max(finalScale, min(1.05, initial.a))
        startScale = firstScale
        let firstOffset = CGPoint(x: initial.tx, y: initial.ty)
        startOffset = firstOffset
        let press = grabY.flatMap {
            $0.isFinite && $0 >= viewport.minY && $0 <= viewport.maxY ? $0 : nil
        } ?? (baseFrame.minY + firstOffset.y)
        let grip = min(0, max(-baseFrame.height / 2,
            (press - baseFrame.midY - firstOffset.y) / firstScale))
        let startGrip = baseFrame.midY + firstOffset.y + grip * firstScale
        let endGrip = target.midY + grip * finalScale
        travel = max(44, endGrip - startGrip)
    }

    func pose(translation: CGFloat, reduceMotion: Bool = false) -> Pose {
        let distance = translation.isFinite ? max(0, translation) : 0
        if reduceMotion {
            return Pose(progress: min(1, distance / travel), scale: 1,
                        offset: CGPoint(x: 0, y: min(24, distance * 0.15)))
        }
        let progress = min(1, distance / travel)
        return Pose(progress: progress,
                    scale: startScale + (endScale - startScale) * progress,
                    offset: CGPoint(x: startOffset.x + (endOffset.x - startOffset.x) * progress,
                                    y: startOffset.y + (endOffset.y - startOffset.y) * progress))
    }

    func collapsedTransform(reduceMotion: Bool) -> CGAffineTransform {
        reduceMotion ? CGAffineTransform(translationX: 0, y: 24) : pose(translation: travel).transform
    }

    func canContinue(baseFrame current: CGRect, viewport: CGRect) -> Bool {
        Self.isUsableFrame(current) && viewport == self.viewport
            && abs(current.minX - baseFrame.minX) <= 0.5
            && abs(current.minY - baseFrame.minY) <= 0.5
            && abs(current.width - baseFrame.width) <= 0.5
            && abs(current.height - baseFrame.height) <= 0.5
    }

    static func untransformedFrame(bounds: CGRect, center: CGPoint) -> CGRect? {
        guard isUsableFrame(bounds), center.x.isFinite, center.y.isFinite else { return nil }
        let rect = CGRect(x: center.x - bounds.width / 2, y: center.y - bounds.height / 2,
                          width: bounds.width, height: bounds.height)
        return isUsableFrame(rect) ? rect : nil
    }

    static func isUsableFrame(_ frame: CGRect) -> Bool {
        frame.origin.x.isFinite && frame.origin.y.isFinite
            && frame.width.isFinite && frame.height.isFinite
            && frame.size.width > 1 && frame.size.height > 1
            && frame.width < CGFloat.greatestFiniteMagnitude / 4
            && frame.height < CGFloat.greatestFiniteMagnitude / 4
            && abs(frame.origin.x) < CGFloat.greatestFiniteMagnitude / 4
            && abs(frame.origin.y) < CGFloat.greatestFiniteMagnitude / 4
            && frame.maxX.isFinite && frame.maxY.isFinite
            && frame.midX.isFinite && frame.midY.isFinite
    }

    private static func usableUniformTransform(_ transform: CGAffineTransform) -> Bool {
        transform.a.isFinite && transform.d.isFinite && transform.tx.isFinite && transform.ty.isFinite
            && transform.b == 0 && transform.c == 0 && transform.a == transform.d && transform.a > 0
    }

    private static func validSource(_ frame: CGRect, base: CGRect, viewport: CGRect) -> CGRect? {
        guard isUsableFrame(frame), frame.width >= 24, frame.height >= 24,
              frame.width <= min(base.width, viewport.width) * 1.05,
              frame.height <= min(160, base.height * 0.3),
              frame.midY >= viewport.midY,
              viewport.insetBy(dx: -1, dy: -1).contains(frame) else { return nil }
        return frame
    }

    private static func fallbackFrame(base: CGRect, viewport: CGRect) -> CGRect {
        let width = max(2, min(base.width, viewport.width) - min(32, viewport.width * 0.1))
        let height = max(2, min(64, viewport.height * 0.15))
        return CGRect(x: viewport.midX - width / 2,
                      y: viewport.maxY - height - min(84, viewport.height * 0.12),
                      width: width, height: height)
    }
}

// MARK: - Mini-player source anchor + artwork flight

/// Owned by the main view, not shared across windows. The anchor supplies geometry only.
/// Contents of the outside mini capsule at capture time. The flight
/// clone extrapolates `position` while playing, so a snapshot taken
/// when the lyric last changed still lands on the right second.
struct IMusicCapsuleSnapshot {
    let title: String
    let subtitle: String
    let position: TimeInterval
    let duration: TimeInterval
    let isPlaying: Bool
    let liked: Bool
    let capturedAt: Date
    /// Same resized cover URL the outside capsule displays, so the
    /// flight clone can resolve the decoded image from cache even
    /// before the player page's artwork marker registers (opening).
    var coverURL: URL? = nil

    func position(at date: Date) -> TimeInterval {
        let elapsed = isPlaying ? max(0, date.timeIntervalSince(capturedAt)) : 0
        let value = position + elapsed
        return duration > 0 ? min(max(value, 0), duration) : max(value, 0)
    }
}

@MainActor
final class IMusicNowPlayingSource: ObservableObject {
    weak var view: UIView?
    /// Whole outside mini capsule (洋洋 2026-12-30): the player card
    /// morphs from/to this frame, and the 胶囊唱片 flight clone
    /// starts/lands exactly on it.
    weak var capsuleView: UIView?
    var snapshot: IMusicCapsuleSnapshot?
    /// True while the capsule flight clone is airborne: the real
    /// outside capsule hides so clone + real never show together
    /// (double capsule / ghost in the 2026-12-31 recording).
    @Published var isMiniCapsuleHidden = false

    func frame(in reference: UIView) -> CGRect? {
        Self.frame(of: view, in: reference)
    }

    func capsuleFrame(in reference: UIView) -> CGRect? {
        Self.frame(of: capsuleView, in: reference)
    }

    private static func frame(of view: UIView?, in reference: UIView) -> CGRect? {
        guard let view, let window = view.window,
              !view.isHidden, IMusicCollapseGeometry.isUsableFrame(view.bounds) else { return nil }
        let referenceWindow = (reference as? UIWindow) ?? reference.window
        if window === referenceWindow {
            return view.convert(view.bounds, to: reference)
        }
        // Opening transition: UIKit may hand the animator its
        // container before the container joins the window, so
        // `reference.window` is nil and the strict window match
        // above rejected the mini capsule frame — the flight clone
        // was never created on open and the whole card hard-scaled
        // from the fallback rect instead. The presentation
        // container is full-window at the origin, so window
        // coordinates are container coordinates in that moment.
        guard referenceWindow == nil else { return nil }
        return view.convert(view.bounds, to: window)
    }
}

/// Registers the whole outside mini capsule with the source.
@MainActor
struct IMusicNowPlayingCapsuleAnchor: UIViewRepresentable {
    let source: IMusicNowPlayingSource

    final class Coordinator {
        var source: IMusicNowPlayingSource
        init(source: IMusicNowPlayingSource) { self.source = source }
    }

    func makeCoordinator() -> Coordinator { Coordinator(source: source) }

    func makeUIView(context: Context) -> UIView {
        let view = IMusicNowPlayingPassthroughView()
        view.backgroundColor = .clear
        source.capsuleView = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        let previous = context.coordinator.source
        if previous !== source, previous.capsuleView === view { previous.capsuleView = nil }
        context.coordinator.source = source
        source.capsuleView = view
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        if coordinator.source.capsuleView === view { coordinator.source.capsuleView = nil }
    }
}

@MainActor
enum IMusicNowPlayingCoordinates {
    static func interpolate(from start: CGRect, to end: CGRect, progress: CGFloat) -> CGRect {
        CGRect(x: start.minX + (end.minX - start.minX) * progress,
               y: start.minY + (end.minY - start.minY) * progress,
               width: start.width + (end.width - start.width) * progress,
               height: start.height + (end.height - start.height) * progress)
    }

    static func transform(_ transform: CGAffineTransform, from source: UIView, to target: UIView) -> CGAffineTransform? {
        let sourceWindow = (source as? UIWindow) ?? source.window
        let targetWindow = (target as? UIWindow) ?? target.window
        guard let sourceWindow, sourceWindow === targetWindow,
              transform.a.isFinite, transform.a > 0, transform.a == transform.d,
              transform.b == 0, transform.c == 0,
              transform.tx.isFinite, transform.ty.isFinite else { return nil }
        let origin = source.convert(CGPoint.zero, to: target)
        let endpoint = source.convert(CGPoint(x: transform.tx, y: transform.ty), to: target)
        let offset = CGPoint(x: endpoint.x - origin.x, y: endpoint.y - origin.y)
        guard offset.x.isFinite, offset.y.isFinite else { return nil }
        return CGAffineTransform(translationX: offset.x, y: offset.y).scaledBy(x: transform.a, y: transform.a)
    }
}

@MainActor
struct IMusicNowPlayingSourceAnchor: UIViewRepresentable {
    let source: IMusicNowPlayingSource

    final class Coordinator {
        var source: IMusicNowPlayingSource
        init(source: IMusicNowPlayingSource) { self.source = source }
    }

    func makeCoordinator() -> Coordinator { Coordinator(source: source) }

    func makeUIView(context: Context) -> UIView {
        let view = IMusicNowPlayingPassthroughView()
        view.backgroundColor = .clear
        source.view = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        let previous = context.coordinator.source
        if previous !== source, previous.view === view { previous.view = nil }
        context.coordinator.source = source
        source.view = view
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        if coordinator.source.view === view { coordinator.source.view = nil }
    }
}

private final class IMusicNowPlayingPassthroughView: UIView {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }
}

/// iMusic uses @Observable (iOS 17+); Coda targets iOS 16, so this is an
/// ObservableObject. The artwork modifier observes it via an inner view.
@MainActor
final class IMusicNowPlayingArtworkSource: ObservableObject {
    fileprivate weak var marker: IMusicNowPlayingArtworkAnchor.Marker?
    @Published fileprivate(set) var isLifted = false
    /// Inside 胶囊唱片 bar (only present when that progress style is
    /// selected): the flight clone's destination / departure frame.
    fileprivate weak var capsuleMarker: IMusicNowPlayingArtworkAnchor.Marker?
    @Published fileprivate(set) var isCapsuleLifted = false
}

/// Marks the inside 胶囊唱片 bar as the capsule flight's other end
/// and hides the real bar while its clone is airborne, so the two
/// never show side by side.
struct IMusicCapsuleDestination: ViewModifier {
    @Environment(\.nativeNowPlayingArtworkSource) private var source

    func body(content: Content) -> some View {
        if let source {
            IMusicCapsuleDestinationLifted(source: source, content: content)
        } else {
            content
        }
    }
}

private struct IMusicCapsuleDestinationLifted<Content: View>: View {
    @ObservedObject var source: IMusicNowPlayingArtworkSource
    let content: Content

    var body: some View {
        content
            .opacity(source.isCapsuleLifted ? 0 : 1)
            .animation(nil, value: source.isCapsuleLifted)
            .background {
                IMusicCapsuleDestinationAnchor(source: source)
            }
    }
}

fileprivate struct IMusicCapsuleDestinationAnchor: UIViewRepresentable {
    let source: IMusicNowPlayingArtworkSource

    func makeUIView(context: Context) -> IMusicNowPlayingArtworkAnchor.Marker {
        IMusicNowPlayingArtworkAnchor.Marker()
    }

    func updateUIView(_ view: IMusicNowPlayingArtworkAnchor.Marker, context: Context) {
        view.source = source
        source.capsuleMarker = view
    }

    static func dismantleUIView(_ view: IMusicNowPlayingArtworkAnchor.Marker, coordinator: Void) {
        if let source = view.source, source.capsuleMarker === view {
            source.capsuleMarker = nil
        }
    }
}

extension EnvironmentValues {
    var nativeNowPlayingArtworkSource: IMusicNowPlayingArtworkSource? {
        get { self[NativeNowPlayingArtworkSourceKey.self] }
        set { self[NativeNowPlayingArtworkSourceKey.self] = newValue }
    }
}

private struct NativeNowPlayingArtworkSourceKey: EnvironmentKey {
    static let defaultValue: IMusicNowPlayingArtworkSource? = nil
}

/// True while the finger is pulling the player card down (and through
/// the dismissal that follows a committed pull). The page freezes its
/// decorative motion while this is set: the Metal fluid backdrop
/// presents asynchronously (presentsWithTransaction = false), so a
/// live backdrop lags one frame behind the card transform and smears
/// into a ghost trail; a frozen last frame rides the transform 1:1.
@MainActor
final class IMusicPullDownState: ObservableObject {
    @Published fileprivate(set) var isActive = false
}

extension EnvironmentValues {
    var imusicPullDownState: IMusicPullDownState? {
        get { self[IMusicPullDownStateKey.self] }
        set { self[IMusicPullDownStateKey.self] = newValue }
    }
}

private struct IMusicPullDownStateKey: EnvironmentKey {
    static let defaultValue: IMusicPullDownState? = nil
}

struct IMusicNowPlayingArtwork: ViewModifier {
    @Environment(\.nativeNowPlayingArtworkSource) private var source
    let image: UIImage?
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        if let source {
            IMusicNowPlayingArtworkLifted(source: source, image: image, cornerRadius: cornerRadius, content: content)
        } else {
            content
        }
    }
}

private struct IMusicNowPlayingArtworkLifted<Content: View>: View {
    @ObservedObject var source: IMusicNowPlayingArtworkSource
    let image: UIImage?
    let cornerRadius: CGFloat
    let content: Content

    var body: some View {
        content
            .opacity(source.isLifted ? 0 : 1)
            .animation(nil, value: source.isLifted)
            .background {
                IMusicNowPlayingArtworkAnchor(source: source, image: image, cornerRadius: cornerRadius)
            }
    }
}

fileprivate struct IMusicNowPlayingArtworkAnchor: UIViewRepresentable {
    let source: IMusicNowPlayingArtworkSource
    let image: UIImage?
    let cornerRadius: CGFloat

    final class Marker: UIView {
        weak var source: IMusicNowPlayingArtworkSource?
        var image: UIImage?
        var cornerRadius: CGFloat = 0

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }
    }

    func makeUIView(context: Context) -> Marker { Marker() }

    func updateUIView(_ view: Marker, context: Context) {
        view.source = source
        view.image = image
        view.cornerRadius = cornerRadius
        source.marker = view
    }

    static func dismantleUIView(_ view: Marker, coordinator: Void) {
        if let source = view.source, source.marker === view { source.marker = nil }
    }
}

@MainActor
private final class IMusicNowPlayingArtworkFlight {
    private let source: IMusicNowPlayingArtworkSource
    private let imageView: UIImageView
    private let restFrame: CGRect
    private let restRadius: CGFloat
    private let targetFrame: CGRect
    private var startFrame: CGRect
    private var startRadius: CGFloat

    init?(source: IMusicNowPlayingArtworkSource, player: UIView, window: UIWindow, target: CGRect) {
        guard let marker = source.marker, marker.window === window, marker.isDescendant(of: player),
              let image = marker.image, let container = player.superview else { return nil }
        let rest = marker.convert(marker.bounds, to: container)
        let end = window.convert(target, to: container)
        guard IMusicCollapseGeometry.isUsableFrame(rest), IMusicCollapseGeometry.isUsableFrame(end),
              marker.bounds.width > 1 else { return nil }

        self.source = source
        restFrame = rest
        targetFrame = end
        restRadius = marker.cornerRadius * rest.width / marker.bounds.width
        startFrame = rest
        startRadius = restRadius
        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.layer.cornerCurve = .continuous
        imageView.isUserInteractionEnabled = false
        imageView.accessibilityElementsHidden = true
        self.imageView = imageView
        move(to: rest, radius: restRadius)
        container.insertSubview(imageView, aboveSubview: player)
        source.isLifted = true
    }

    func follow(progress: CGFloat) {
        move(to: IMusicNowPlayingCoordinates.interpolate(from: startFrame, to: targetFrame, progress: progress),
             radius: startRadius + (Theme.Radius.small - startRadius) * progress)
    }

    func land(at frame: CGRect?, in window: UIWindow?) {
        let liveTarget = frame.flatMap { frame -> CGRect? in
            guard let window, let container = imageView.superview, container.window === window else { return nil }
            return window.convert(frame, to: container)
        }
        move(to: liveTarget ?? targetFrame, radius: Theme.Radius.small)
    }

    func rebound() { move(to: restFrame, radius: restRadius) }

    func presentationPose() -> (frame: CGRect, radius: CGFloat)? {
        imageView.layer.presentation().map { ($0.frame, $0.cornerRadius) }
    }

    func resume(from pose: (frame: CGRect, radius: CGFloat)) {
        startFrame = pose.frame
        startRadius = pose.radius
        move(to: pose.frame, radius: pose.radius)
    }

    func finish() {
        source.isLifted = false
        imageView.removeFromSuperview()
    }

    private func move(to frame: CGRect, radius: CGFloat) {
        imageView.bounds = CGRect(origin: .zero, size: frame.size)
        imageView.center = CGPoint(x: frame.midX, y: frame.midY)
        imageView.layer.cornerRadius = radius
    }
}

// MARK: - 胶囊唱片 flight (outside mini capsule <-> inside progress capsule)

/// A UIKit replica of the capsule that flies between the outside
/// mini player and the player page's 胶囊唱片 progress bar
/// (洋洋 2026-12-30: 两个做一个对应丝滑的过渡). Every element
/// corresponds 1:1 — rotating circular cover, title, lyric line,
/// progress fill, time, favourite heart — and cross-fades between
/// the outside look (light glass, accent fill/lyric) and the
/// inside look (dark glass, white fill); the heart stays the
/// heart at both ends (洋洋 2026-12-30). The real
/// inside bar hides while the clone is airborne; the outside mini
/// capsule is covered exactly at takeoff/landing.
@MainActor
final class IMusicCapsuleFlight {
    static let cloneIdentifier = "imusicCapsuleFlightClone"
    private let artworkSource: IMusicNowPlayingArtworkSource
    private let miniSource: IMusicNowPlayingSource?
    private let snapshot: IMusicCapsuleSnapshot
    private var finished = false
    private(set) var currentBlend: CGFloat = 0
    private var startCoverDiameter: CGFloat = 40
    private var coverDiameter: CGFloat = 40
    private let view = UIView()
    private let lightBlur = IMusicCapsuleFlight.makeCapsuleSurface(dark: false)
    // One glass surface only: the inside (dark) look is a plain
    // black overlay cross-faded by alpha, not a second glass layer
    // sampling the backdrop every frame of the flight.
    private let darkBlur: UIView = {
        let v = UIView()
        v.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        v.alpha = 0
        return v
    }()

    /// The flying clone must match the real capsule it replaces: native
    /// `UIGlassEffect` (clear) on iOS 26+, where the real capsule is
    /// native Liquid Glass; the ultra-thin blur is only the pre-26
    /// fallback, matching the legacy tint surface there.
    private static func makeCapsuleSurface(dark: Bool) -> UIVisualEffectView {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            let glass = UIGlassEffect(style: .clear)
            if dark { glass.tintColor = UIColor.black.withAlphaComponent(0.35) }
            return UIVisualEffectView(effect: glass)
        }
        #endif
        return UIVisualEffectView(effect: UIBlurEffect(
            style: dark ? .systemUltraThinMaterialDark : .systemUltraThinMaterial))
    }
    private let fill = UIView()
    private let cover = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let timeLabel = UILabel()
    private let heartIcon = UIImageView()

    private var position: TimeInterval { snapshot.position(at: Date()) }
    private var progress: CGFloat {
        snapshot.duration > 0 ? CGFloat(min(max(position / snapshot.duration, 0), 1)) : 0
    }

    init?(snapshot: IMusicCapsuleSnapshot?, image: UIImage?,
          artworkSource: IMusicNowPlayingArtworkSource?,
          miniSource: IMusicNowPlayingSource? = nil,
          outsideHeight: CGFloat? = nil,
          start: CGRect?, container: UIView) {
        guard let snapshot, let artworkSource, let start,
              IMusicCollapseGeometry.isUsableFrame(start),
              start.width >= 120, start.height >= 36 else { return nil }
        self.snapshot = snapshot
        self.artworkSource = artworkSource
        self.miniSource = miniSource
        // Single clone instance: drop any stale clone a cancelled
        // transition left in this container before adding ours.
        for stale in container.subviews
        where stale.accessibilityIdentifier == Self.cloneIdentifier {
            stale.removeFromSuperview()
        }

        view.frame = start
        view.clipsToBounds = true
        view.layer.cornerCurve = .continuous
        view.layer.cornerRadius = start.height / 2
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        view.accessibilityIdentifier = Self.cloneIdentifier

        for blur in [lightBlur, darkBlur] {
            blur.frame = view.bounds
            blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(blur)
        }
        // Autoresizing masks so UIKit interpolates subview geometry
        // with the clone's frame during the spring; without them the
        // labels/cover snapped to the end layout on frame one while
        // the shell was still travelling (stiff, jumpy clone).
        fill.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(fill)

        cover.image = image ?? snapshot.coverURL.flatMap {
            ImageCache.shared.cachedImage(for: $0)
        }
        cover.contentMode = .scaleAspectFill
        cover.autoresizingMask = [.flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
        cover.clipsToBounds = true
        cover.layer.cornerCurve = .continuous
        view.addSubview(cover)

        titleLabel.text = snapshot.title
        titleLabel.font = .preferredFont(forTextStyle: .callout).withWeight(.semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.text = snapshot.subtitle
        subtitleLabel.font = .preferredFont(forTextStyle: .caption1)
        subtitleLabel.lineBreakMode = .byTruncatingTail
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        timeLabel.textAlignment = .right
        titleLabel.autoresizingMask = [.flexibleWidth, .flexibleTopMargin, .flexibleBottomMargin]
        subtitleLabel.autoresizingMask = [.flexibleWidth, .flexibleTopMargin, .flexibleBottomMargin]
        timeLabel.autoresizingMask = [.flexibleLeftMargin, .flexibleTopMargin, .flexibleBottomMargin]
        for label in [titleLabel, subtitleLabel, timeLabel] { view.addSubview(label) }

        heartIcon.image = UIImage(systemName: snapshot.liked ? "heart.fill" : "heart")
        heartIcon.contentMode = .center
        heartIcon.autoresizingMask = [.flexibleLeftMargin, .flexibleTopMargin, .flexibleBottomMargin]
        heartIcon.tintColor = snapshot.liked
            ? UIColor(red: 0.996, green: 0.176, blue: 0.333, alpha: 1) : .white
        view.addSubview(heartIcon)

        startCoverDiameter = min(40, max(28, (outsideHeight ?? start.height) - 16))
        coverDiameter = startCoverDiameter
        container.addSubview(view)
        // Both real capsules hide while the clone is airborne and
        // only reappear at landing (finish): no double capsule.
        artworkSource.isCapsuleLifted = true
        miniSource?.isMiniCapsuleHidden = true
    }

    /// Pose for one end of the flight. Call inside the spring's
    /// animation block so frame, colours and alphas ride the same
    /// spring as the player card.
    func pose(frame: CGRect, inside: Bool) {
        pose(frame: frame, blend: inside ? 1 : 0)
    }

    /// Interpolated pose: blend 0 = outside look (light glass,
    /// accent fill/lyric, elapsed time only), 1 = inside look
    /// (dark glass, white fill, elapsed/total). Drag-to-close
    /// drives this from the finger; open/close springs animate
    /// between the two ends in one animation block.
    func pose(frame: CGRect, blend rawBlend: CGFloat) {
        let blend = min(max(rawBlend, 0), 1)
        currentBlend = blend
        view.frame = frame
        view.layer.cornerRadius = frame.height / 2
        coverDiameter = startCoverDiameter + (36 - startCoverDiameter) * blend
        layout(in: frame.size)
        lightBlur.alpha = 1
        darkBlur.alpha = blend * 0.45
        // Opaque-enough body under the glass: clear glass alone let
        // the card text ghost through the clone mid-flight.
        view.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.72)
            .blended(with: UIColor.black.withAlphaComponent(0.26), by: blend)
        fill.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.16)
            .blended(with: UIColor.white.withAlphaComponent(0.16), by: blend)
        titleLabel.textColor = UIColor.label.blended(with: .white, by: blend)
        subtitleLabel.textColor = UIColor.systemBlue
            .blended(with: UIColor.white.withAlphaComponent(0.65), by: blend)
        timeLabel.textColor = UIColor.secondaryLabel.blended(with: .white, by: blend)
        timeLabel.text = blend > 0.5
            ? "\(Formatters.duration(position))/\(Formatters.duration(snapshot.duration))"
            : Formatters.duration(position)
        heartIcon.tintColor = snapshot.liked
            ? UIColor(red: 0.996, green: 0.176, blue: 0.333, alpha: 1)
            : UIColor.label.blended(with: .white, by: blend)
        heartIcon.alpha = 1
    }

    /// Live on-screen frame while a spring/rebound is running, so
    /// an interrupted rebound can hand the clone back to the
    /// finger without a jump.
    func presentationFrame() -> CGRect? {
        view.layer.presentation()?.frame
    }

    private func layout(in size: CGSize) {
        fill.frame = CGRect(x: 0, y: 0, width: size.width * progress, height: size.height)
        // Cover is positioned by bounds + center, never frame:
        // frame is undefined while the spin rotation transform is
        // applied, and setting it squashed the round cover into a
        // line (2026-12-31 recording). Bounds stay square at
        // every blend, so the cover is a true circle throughout.
        let coverSize = coverDiameter
        cover.bounds = CGRect(x: 0, y: 0, width: coverSize, height: coverSize)
        cover.center = CGPoint(x: 9 + coverSize / 2, y: size.height / 2)
        cover.layer.cornerRadius = coverSize / 2
        let actionWidth: CGFloat = 40
        let timeWidth: CGFloat = 76
        let textX = 9 + coverSize + 11
        let textWidth = max(40, size.width - textX - timeWidth - actionWidth - 4)
        titleLabel.frame = CGRect(x: textX, y: size.height / 2 - 20,
                                  width: textWidth, height: 20)
        subtitleLabel.frame = CGRect(x: textX, y: size.height / 2 + 1,
                                     width: textWidth, height: 16)
        timeLabel.frame = CGRect(x: size.width - actionWidth - timeWidth - 4,
                                 y: (size.height - 18) / 2, width: timeWidth, height: 18)
        let actionFrame = CGRect(x: size.width - actionWidth - 4,
                                 y: (size.height - 36) / 2, width: actionWidth, height: 36)
        heartIcon.frame = actionFrame
    }

    /// Keep the cover spinning at the capsule's own rate (one turn
    /// per 10 s) for the length of the flight, starting from the
    /// angle the real covers are at.
    func spin(duration: TimeInterval) {
        guard snapshot.isPlaying, duration > 0 else {
            cover.transform = CGAffineTransform(rotationAngle: position * 36 * .pi / 180)
            return
        }
        let from = position * 36 * .pi / 180
        let animation = CABasicAnimation(keyPath: "transform.rotation.z")
        animation.fromValue = from
        animation.toValue = from + duration * 36 * .pi / 180
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        cover.layer.add(animation, forKey: "capsuleSpin")
        cover.transform = CGAffineTransform(rotationAngle: from + duration * 36 * .pi / 180)
    }

    func bringToFront() {
        view.superview?.bringSubviewToFront(view)
    }

    func finish() {
        guard !finished else { return }
        finished = true
        artworkSource.isCapsuleLifted = false
        miniSource?.isMiniCapsuleHidden = false
        view.removeFromSuperview()
    }
}

private extension UIColor {
    func blended(with other: UIColor, by fraction: CGFloat) -> UIColor {
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        guard getRed(&r1, green: &g1, blue: &b1, alpha: &a1),
              other.getRed(&r2, green: &g2, blue: &b2, alpha: &a2) else {
            return fraction > 0.5 ? other : self
        }
        let t = min(max(fraction, 0), 1)
        return UIColor(red: r1 + (r2 - r1) * t, green: g1 + (g2 - g1) * t,
                       blue: b1 + (b2 - b1) * t, alpha: a1 + (a2 - a1) * t)
    }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: weight]
        ])
        return UIFont(descriptor: descriptor, size: pointSize)
    }
}


// MARK: - Morph shell (capsule -> player page, one surface)

/// The single expanding surface the eye tracks. Previous rounds
/// only retuned spring/duration while the player card popped in
/// full-screen opaque (10% travel, alpha 1) and the capsule clone
/// flew a short hop on top of it — two disconnected motions, so
/// every retune felt the same. Now a cover-tinted shell starts
/// exactly on the mini capsule frame and springs to full screen
/// (and back), the real player content fades/scales in over it,
/// and the clone rides on top to the inside capsule. Frame
/// animation of one image view is GPU-cheap; no SwiftUI relayout.
@MainActor
private final class IMusicMorphShell: UIView {
    init(frame: CGRect, image: UIImage?) {
        super.init(frame: frame)
        clipsToBounds = true
        layer.cornerCurve = .continuous
        layer.cornerRadius = frame.height / 2
        backgroundColor = .black
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        let cover = UIImageView(image: image)
        cover.contentMode = .scaleAspectFill
        cover.frame = bounds
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(cover)
        // Player backdrop is cover-derived and dark; matching that
        // tint keeps the shell -> content cross-fade continuous.
        let shade = UIView()
        shade.backgroundColor = UIColor.black.withAlphaComponent(0.48)
        shade.frame = bounds
        shade.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(shade)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// MARK: - The cover

/// Install as a stable, zero-size background of app content. Content owns its opaque backdrop.
@MainActor
struct IMusicNowPlayingCover<Content: View>: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let source: IMusicNowPlayingSource
    let content: Content

    init(isPresented: Binding<Bool>, source: IMusicNowPlayingSource,
         @ViewBuilder content: () -> Content) {
        _isPresented = isPresented
        self.source = source
        self.content = content()
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIViewController {
        let presenter = IMusicNowPlayingPresenter()
        let coordinator = context.coordinator
        coordinator.presenter = presenter
        presenter.onAppear = { [weak coordinator] in coordinator?.reconcile() }
        return presenter
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        context.coordinator.update(self)
    }

    static func dismantleUIViewController(_ controller: UIViewController, coordinator: Coordinator) {
        (controller as? IMusicNowPlayingPresenter)?.onAppear = nil
        coordinator.active = false
        coordinator.desired = false
        coordinator.cancelInteraction()
        coordinator.reconcile()
    }

    final class Coordinator: NSObject, UIViewControllerTransitioningDelegate {
        private enum Phase { case idle, presenting, presented, dismissing }
        fileprivate weak var presenter: UIViewController?
        fileprivate var active = true
        fileprivate var desired: Bool
        private var value: IMusicNowPlayingCover
        private var host: IMusicNowPlayingHost<AnyView>?
        private var phase: Phase = .idle
        private var revision = 0
        private var dismissalRevision = 0
        private var presentationID = UUID()
        private var requestedDismissal = false
        private var interaction = false
        private var interactionEnding = false
        private var rebound: UIViewPropertyAnimator?
        private var collapseGeometry: IMusicCollapseGeometry?
        private weak var collapseWindow: UIWindow?
        private var artworkSource = IMusicNowPlayingArtworkSource()
        private var pullDownState = IMusicPullDownState()
        private var artworkFlight: IMusicNowPlayingArtworkFlight?
        /// Capsule flight clone while the finger pulls the card
        /// down (胶囊唱片 style only): created at drag start so
        /// both real capsules hide and the clone follows the
        /// finger back toward the mini capsule; handed to the
        /// dismissal animator on commit, rebounded on release.
        private var capsuleFlight: IMusicCapsuleFlight?
        private var capsuleInsideFrame: CGRect?
        private var capsuleMiniFrame: CGRect?
        private var capsuleDragFromFrame: CGRect?
        private var capsuleDragFromBlend: CGFloat = 1
        private var capsuleDragBaseY: CGFloat = 0
        private var capsuleDragBaseScale: CGFloat = 1
        private var clippingBeforePull: Bool?
        private var initialCornerRadius: CGFloat = 0
        private var initialPullAlpha: CGFloat = 1
        private let frameRate = IMusicFrameRateLease()
        private var childDismissalInFlight = false

        init(_ value: IMusicNowPlayingCover) {
            self.value = value
            desired = value.isPresented
        }

        fileprivate func update(_ value: IMusicNowPlayingCover) {
            self.value = value
            if desired != value.isPresented {
                desired = value.isPresented
                revision += 1
            }
            reconcile()
        }

        fileprivate func reconcile() {
            switch phase {
            case .idle:
                guard active, desired, let presenter, presenter.viewIfLoaded?.window != nil,
                      presenter.presentedViewController == nil else { return }
                let id = UUID()
                presentationID = id
                artworkSource = IMusicNowPlayingArtworkSource()
                pullDownState = IMusicPullDownState()
                // Freeze the fluid Metal backdrop + dynamic cover for
                // the whole entrance (same mechanism as pull-down):
                // they present asynchronously and re-render every
                // frame, competing with the spring for the main
                // thread and the GPU — the transition read as no
                // animation + lag (2027-01-01). The animator clears
                // this on completion; the still frame is identical,
                // motion resumes where it stopped. No quality loss.
                pullDownState.isActive = true
                let close: () -> Void = { [weak self] in
                    guard let self, self.presentationID == id else { return }
                    self.close()
                }
                let drag = IMusicDismissDragAction(
                    onChanged: { [weak self] translation in
                        guard let self, self.presentationID == id else { return }
                        self.dragChanged(translation)
                    },
                    onEnded: { [weak self] translation, predicted in
                        guard let self, self.presentationID == id else { return }
                        self.dragEnded(translation, predicted: predicted)
                    }
                )
                let root = AnyView(value.content
                    .environment(\.dismissNowPlayingAction, close)
                    .environment(\.dismissNowPlayingDragAction, drag)
                    .environment(\.nativeNowPlayingArtworkSource, artworkSource)
                    .environment(\.imusicPullDownState, pullDownState)
                    .environment(\.nowPlayingDismissRegion, { [weak self] view, tap, excluded in
                        guard let self, self.presentationID == id else { return }
                        self.host?.registerRegion(view, acceptsTap: tap, excluded: excluded)
                    }))
                let host = IMusicNowPlayingHost(rootView: root)
                self.host = host
                host.onDragChanged = drag.onChanged
                host.onDragEnded = drag.onEnded
                host.onClose = close
                host.modalPresentationStyle = .custom
                host.modalPresentationCapturesStatusBarAppearance = true
                host.transitioningDelegate = self
                // Opaque black: the player is a dark design, so a rounded
                // corner left by the expand animation must not reveal the
                // light library behind the card (white dot, top-left).
                host.view.backgroundColor = .black
                host.onAppear = { [weak self] in self?.reconcile() }
                phase = .presenting
                presenter.present(host, animated: true) { [self, weak host] in
                    guard let host, self.host === host else { return }
                    phase = .presented
                    // Clear any residue an interrupted expand animation left
                    // on the card (corner radius / offset / alpha).
                    host.view.layer.cornerRadius = 0
                    host.view.transform = .identity
                    host.view.alpha = 1
                    reconcile()
                }
            case .presented:
                if !desired { beginDismissal(requested: true) }
            case .presenting, .dismissing:
                break
            }
            syncContainerBackground()
        }

        /// Black out the presentation container while the card rests, so the
        /// light library can't peek through a rounded-corner gap. Restored to
        /// transparent while the card moves, so the collapse animation still
        /// reveals the library and mini player behind it.
        private func syncContainerBackground() {
            guard let container = host?.presentationController?.containerView else { return }
            let atRest = phase == .presented && !interaction && !interactionEnding
            container.backgroundColor = atRest ? .black : .clear
        }

        private func beginDismissal(requested: Bool) {
            guard phase == .presented, let host,
                  !childDismissalInFlight,
                  let owner = host.presentingViewController,
                  owner.presentedViewController === host else { return }
            stopRebound()
            interaction = false
            frameRate.stop()
            if host.presentedViewController != nil {
                childDismissalInFlight = true
                let requestRevision = revision
                host.dismiss(animated: active) { [self, weak host] in
                    childDismissalInFlight = false
                    guard let host, self.host === host else { return }
                    if revision == requestRevision && (!requested || !desired) {
                        beginDismissal(requested: requested)
                    } else {
                        reconcile()
                    }
                }
                return
            }
            requestedDismissal = requested
            dismissalRevision = revision
            phase = .dismissing
            syncContainerBackground()
            if !active { finishArtworkFlight() }
            owner.dismiss(animated: active)
        }

        private func close() {
            guard !interaction else { return }
            beginDismissal(requested: false)
        }

        private func dragChanged(_ translation: CGFloat) {
            guard active, translation.isFinite else { return }
            if !interaction {
                guard translation > 0, phase == .presented,
                      let host, host.presentedViewController == nil,
                      let view = host.viewIfLoaded, let window = view.window,
                      let superview = view.superview else { return }
                if collapseGeometry == nil { clippingBeforePull = view.clipsToBounds }
                stopRebound()
                guard let layoutFrame = IMusicCollapseGeometry.untransformedFrame(bounds: view.bounds, center: view.center),
                      let initialTransform = IMusicNowPlayingCoordinates.transform(view.transform, from: superview, to: window),
                      let geometry = IMusicCollapseGeometry(
                        baseFrame: superview.convert(layoutFrame, to: window), viewport: window.bounds,
                        sourceFrame: value.source.capsuleFrame(in: window) ?? value.source.frame(in: window), grabY: host.panOriginY,
                        initialTransform: initialTransform) else {
                    interactionEnding = true
                    restoreAfterPull()
                    host.cancelDismissPan()
                    return
                }
                collapseGeometry = geometry
                collapseWindow = window
                initialCornerRadius = view.layer.cornerRadius
                initialPullAlpha = view.alpha
                // No artwork lift while the finger is down: lifting the
                // cover into a separate flying copy left a see-through
                // hole in the card plus a second cover travelling on a
                // different path — the pull-down ghost. The cover rides
                // the card 1:1 during the drag; the dismissal animator
                // lifts it only once the pull commits.
                pullDownState.isActive = true
                beginCapsuleDragFlight(player: view, container: superview)
                interaction = true
                syncContainerBackground()
            }
            guard let view = host?.view, let geometry = collapseGeometry,
                  let window = collapseWindow, view.window === window,
                  let superview = view.superview,
                  let layoutFrame = IMusicCollapseGeometry.untransformedFrame(bounds: view.bounds, center: view.center),
                  geometry.canContinue(baseFrame: superview.convert(layoutFrame, to: window), viewport: window.bounds) else {
                finishArtworkFlight()
                finishCapsuleFlight()
                cancelInteraction()
                host?.cancelDismissPan()
                return
            }
            frameRate.window = view.window
            frameRate.request()
            let reduced = UIAccessibility.isReduceMotionEnabled
            if reduced { finishArtworkFlight(); finishCapsuleFlight() }
            let pose = geometry.pose(translation: translation, reduceMotion: reduced)
            guard let transform = IMusicNowPlayingCoordinates.transform(pose.transform, from: window, to: superview) else {
                cancelInteraction()
                host?.cancelDismissPan()
                return
            }
            if capsuleFlight != nil, !reduced {
                // Capsule style: the card slides down opaque with
                // a slight scale instead of hard-shrinking into
                // the capsule; the clone carries the shared
                // element back to the mini capsule. No scaled-down
                // duplicate controls, no homepage through the card.
                let scale = capsuleDragBaseScale * (1 - 0.03 * pose.progress)
                view.transform = CGAffineTransform(
                    translationX: 0,
                    y: capsuleDragBaseY + min(translation, window.bounds.height) * 0.85)
                    .scaledBy(x: scale, y: scale)
                if let capsuleDragFromFrame, let capsuleMiniFrame {
                    capsuleFlight?.pose(
                        frame: IMusicNowPlayingCoordinates.interpolate(
                            from: capsuleDragFromFrame, to: capsuleMiniFrame,
                            progress: pose.progress),
                        blend: capsuleDragFromBlend * (1 - pose.progress))
                }
            } else {
                view.transform = transform
            }
            view.clipsToBounds = true
            view.layer.cornerCurve = .continuous
            view.layer.cornerRadius = reduced ? 0
                : initialCornerRadius + (28 - initialCornerRadius) * min(1, pose.progress * 4)
            // The card stays fully opaque under the finger. Fading it
            // mid-drag made the whole page translucent over the library
            // behind it, so two screens showed through each other —
            // the other half of the pull-down ghost. Alpha only fades
            // in the dismissal animator, after the finger lifts.
            view.alpha = initialPullAlpha
            artworkFlight?.follow(progress: pose.progress)
        }

        private func dragEnded(_ translation: CGFloat, predicted: CGFloat) {
            guard interaction, !interactionEnding else { return }
            interaction = false
            interactionEnding = true
            if IMusicDismissPolicy.shouldRequestDismiss(
                translation: CGSize(width: 0, height: translation),
                predicted: CGSize(width: 0, height: predicted)
            ) {
                frameRate.stop()
                beginDismissal(requested: false)
            } else {
                restoreAfterPull()
            }
        }

        private func stopRebound() {
            if let rebound {
                let view = host?.view
                let layer = view?.layer.presentation()
                let transform = layer?.affineTransform()
                let radius = layer?.cornerRadius
                let opacity = layer?.opacity
                let artworkPose = artworkFlight?.presentationPose()
                let capsuleFrame = capsuleFlight?.presentationFrame()
                let capsuleBlend = capsuleFlight?.currentBlend
                rebound.stopAnimation(true)
                if let transform, let radius, let opacity {
                    view?.transform = transform
                    view?.layer.cornerRadius = radius
                    view?.alpha = CGFloat(opacity)
                }
                if let artworkPose { artworkFlight?.resume(from: artworkPose) }
                if let capsuleFrame, let capsuleBlend {
                    capsuleFlight?.pose(frame: capsuleFrame, blend: capsuleBlend)
                }
            }
            rebound = nil
            interactionEnding = false
        }

        fileprivate func cancelInteraction() {
            guard interaction else { return }
            interaction = false
            interactionEnding = true
            restoreAfterPull()
        }

        private func restoreAfterPull() {
            guard let view = host?.view else {
                pullDownState.isActive = false
                finishArtworkFlight()
                finishCapsuleFlight()
                interactionEnding = false
                collapseGeometry = nil
                collapseWindow = nil
                clippingBeforePull = nil
                frameRate.stop()
                return
            }
            frameRate.window = view.window
            frameRate.request()
            let animator = UIAccessibility.isReduceMotionEnabled
                ? UIViewPropertyAnimator(duration: 0.22, curve: .easeOut)
                : UIViewPropertyAnimator(duration: 0.40,
                                         dampingRatio: IMusicPresentationMetrics.transitionSpringDamping)
            rebound = animator
            let artwork = artworkFlight
            let capsule = capsuleFlight
            let capsuleHome = capsuleInsideFrame
            capsule?.spin(duration: animator.duration)
            animator.addAnimations {
                view.transform = .identity
                view.layer.cornerRadius = 0
                view.alpha = 1
                artwork?.rebound()
                if let capsuleHome {
                    capsule?.pose(frame: capsuleHome, blend: 1)
                }
            }
            animator.addCompletion { [weak self, weak animator] _ in
                guard let self, let animator, self.rebound === animator else { return }
                self.rebound = nil
                self.interactionEnding = false
                self.pullDownState.isActive = false
                self.finishArtworkFlight()
                self.finishCapsuleFlight()
                view.clipsToBounds = self.clippingBeforePull ?? false
                self.collapseGeometry = nil
                self.collapseWindow = nil
                self.clippingBeforePull = nil
                view.superview?.setNeedsLayout()
                self.frameRate.stop()
                self.reconcile()
            }
            animator.startAnimation()
        }

        private func beginCapsuleDragFlight(player: UIView, container: UIView) {
            capsuleDragBaseY = player.transform.ty
            capsuleDragBaseScale = player.transform.a > 0 ? player.transform.a : 1
            if let capsuleFlight {
                // Rebound interrupted by a new pull: continue from
                // where the clone actually is, no jump.
                capsuleDragFromFrame = capsuleFlight.presentationFrame()
                    ?? capsuleInsideFrame
                capsuleDragFromBlend = capsuleFlight.currentBlend
                return
            }
            guard capsuleFlight == nil,
                  !UIAccessibility.isReduceMotionEnabled,
                  SettingsManager.shared.progressBarStyle == .aweCapsule,
                  let marker = artworkSource.capsuleMarker,
                  marker.window === player.window,
                  let miniFrame = value.source.capsuleFrame(in: container)
            else { return }
            let insideFrame = marker.convert(marker.bounds, to: container)
            guard IMusicCollapseGeometry.isUsableFrame(insideFrame),
                  insideFrame.width >= 160, insideFrame.height >= 36,
                  let flight = IMusicCapsuleFlight(
                    snapshot: value.source.snapshot,
                    image: artworkSource.marker?.image,
                    artworkSource: artworkSource,
                    miniSource: value.source,
                    outsideHeight: miniFrame.height,
                    start: insideFrame, container: container)
            else { return }
            capsuleInsideFrame = insideFrame
            capsuleMiniFrame = miniFrame
            capsuleDragFromFrame = insideFrame
            capsuleDragFromBlend = 1
            capsuleFlight = flight
            flight.pose(frame: insideFrame, blend: 1)
            flight.spin(duration: 2)
        }

        private func finishCapsuleFlight() {
            capsuleFlight?.finish()
            capsuleFlight = nil
            capsuleInsideFrame = nil
            capsuleMiniFrame = nil
            capsuleDragFromFrame = nil
            capsuleDragFromBlend = 1
            capsuleDragBaseY = 0
            capsuleDragBaseScale = 1
        }

        private func finishArtworkFlight() {
            artworkFlight?.finish()
            artworkFlight = nil
        }

        private func dismissalEnded(_ dismissed: IMusicNowPlayingHost<AnyView>, completed: Bool) {
            guard host === dismissed else { return }
            pullDownState.isActive = false
            finishArtworkFlight()
            finishCapsuleFlight()
            interaction = false
            interactionEnding = false
            collapseGeometry = nil
            collapseWindow = nil
            clippingBeforePull = nil
            frameRate.stop()
            guard completed else {
                phase = .presented
                requestedDismissal = false
                reconcile()
                return
            }
            host = nil
            phase = .idle
            if IMusicDismissPolicy.shouldCloseBinding(
                completed: completed, active: active, requestedDismissal: requestedDismissal,
                dismissalRevision: dismissalRevision, currentRevision: revision
            ) {
                desired = false
                if value.isPresented { value.isPresented = false }
            }
            requestedDismissal = false
            reconcile()
        }

        func presentationController(forPresented presented: UIViewController,
                                    presenting: UIViewController?, source: UIViewController) -> UIPresentationController? {
            IMusicNowPlayingRetainedPresentation(presentedViewController: presented, presenting: presenting)
        }

        func animationController(forPresented presented: UIViewController,
                                 presenting: UIViewController, source: UIViewController) -> UIViewControllerAnimatedTransitioning? {
            IMusicNowPlayingAnimator(opening: true, source: value.source, artworkSource: artworkSource,
                                        pullDownState: pullDownState)
        }

        func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
            IMusicNowPlayingAnimator(opening: false, source: value.source,
                                      collapseGeometry: collapseGeometry, collapseWindow: collapseWindow,
                                      clippingBeforePull: clippingBeforePull, artworkSource: artworkSource,
                                      artworkFlight: artworkFlight,
                                      capsuleFlight: capsuleFlight,
                                      pullDownState: pullDownState) { [self, weak host] completed in
                guard let host else { return }
                dismissalEnded(host, completed: completed)
            }
        }
    }
}

private final class IMusicNowPlayingPresenter: UIViewController {
    var onAppear: (() -> Void)?

    override func loadView() { view = IMusicNowPlayingPassthroughView() }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        onAppear?()
    }
}

private final class IMusicNowPlayingHost<Content: View>: UIHostingController<Content>, UIGestureRecognizerDelegate {
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    var onAppear: (() -> Void)?
    var onDragChanged: ((CGFloat) -> Void)?
    var onDragEnded: ((CGFloat, CGFloat) -> Void)?
    var onClose: (() -> Void)?
    private final class Region {
        weak var view: UIView?
        let acceptsTap: Bool
        let excluded: Bool
        init(_ view: UIView, acceptsTap: Bool, excluded: Bool) {
            self.view = view
            self.acceptsTap = acceptsTap
            self.excluded = excluded
        }
    }
    private var regions: [Region] = []
    private var pan: UIPanGestureRecognizer!
    private var tap: UITapGestureRecognizer!
    private(set) var panOriginY: CGFloat?

    override func viewDidLoad() {
        super.viewDidLoad()
        pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        pan.delegate = self
        tap.delegate = self
        tap.require(toFail: pan)
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(tap)
    }

    func registerRegion(_ view: UIView, acceptsTap: Bool, excluded: Bool) {
        regions.removeAll { $0.view == nil || $0.view === view }
        regions.append(Region(view, acceptsTap: acceptsTap, excluded: excluded))
    }

    func cancelDismissPan() {
        guard let pan, pan.state == .began || pan.state == .changed else { return }
        pan.isEnabled = false
        pan.isEnabled = true
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard presentedViewController == nil else { return false }
        var touched = touch.view
        while let candidate = touched, candidate !== view {
            if candidate is UIControl || candidate is UIScrollView { return false }
            touched = candidate.superview
        }
        let hits = regions.filter { region in
            guard let marker = region.view, marker.window === view.window,
                  !marker.isHidden, marker.bounds.width > 0, marker.bounds.height > 0 else { return false }
            return marker.bounds.contains(touch.location(in: marker))
        }
        guard !hits.contains(where: { $0.excluded }) else { return false }
        return hits.contains { recognizer === pan || $0.acceptsTap }
    }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard recognizer === pan else { return true }
        let velocity = pan.velocity(in: view.window)
        return IMusicDismissPolicy.shouldBeginPan(velocity: velocity)
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        recognizer === pan && other !== tap
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        let translation = recognizer.translation(in: view.window)
        switch recognizer.state {
        case .began:
            panOriginY = recognizer.location(in: view.window).y - translation.y
            onDragChanged?(max(0, translation.y))
        case .changed:
            onDragChanged?(max(0, translation.y))
        case .ended:
            let velocity = recognizer.velocity(in: view.window)
            let predicted = CGSize(width: translation.x + velocity.x * 0.2,
                                   height: translation.y + velocity.y * 0.2)
            let accepted = IMusicDismissPolicy.shouldRequestDismiss(
                translation: CGSize(width: translation.x, height: translation.y), predicted: predicted)
            if accepted { onDragChanged?(max(0, translation.y)) }
            onDragEnded?(accepted ? translation.y : 0, accepted ? predicted.height : 0)
            panOriginY = nil
        case .cancelled, .failed:
            onDragEnded?(0, 0)
            panOriginY = nil
        default: break
        }
    }

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        if recognizer.state == .ended { onClose?() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        onDragEnded?(0, 0)
        cancelDismissPan()
        panOriginY = nil
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        onDragEnded?(0, 0)
        cancelDismissPan()
        panOriginY = nil
        super.viewWillTransition(to: size, with: coordinator)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        onAppear?()
    }
}

/// Keep the real library and mini player in the same window during collapse.
private final class IMusicNowPlayingRetainedPresentation: UIPresentationController {
    override var shouldRemovePresentersView: Bool { false }
    override var frameOfPresentedViewInContainerView: CGRect { containerView?.bounds ?? .zero }
    override func containerViewWillLayoutSubviews() {
        super.containerViewWillLayoutSubviews()
        if presentedView?.transform == .identity {
            presentedView?.frame = frameOfPresentedViewInContainerView
        }
    }
}

/// A public UIKit spring, not a reproduction of Apple's private Music animator.
/// The terminal timeline inherits the gesture's live transform without a reset.
@MainActor
private final class IMusicNowPlayingAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    private let opening: Bool
    private let source: IMusicNowPlayingSource
    private let collapseGeometry: IMusicCollapseGeometry?
    private weak var collapseWindow: UIWindow?
    private let clippingBeforePull: Bool?
    private let artworkSource: IMusicNowPlayingArtworkSource?
    private let artworkFlight: IMusicNowPlayingArtworkFlight?
    /// Clone already airborne from the pull-down drag, if any:
    /// reused as the single clone instance, never duplicated.
    private let existingCapsuleFlight: IMusicCapsuleFlight?
    private let pullDownState: IMusicPullDownState?
    private let completion: ((Bool) -> Void)?
    private var animator: UIViewPropertyAnimator?
    private let frameRate = IMusicFrameRateLease()

    init(opening: Bool, source: IMusicNowPlayingSource,
         collapseGeometry: IMusicCollapseGeometry? = nil, collapseWindow: UIWindow? = nil,
         clippingBeforePull: Bool? = nil,
         artworkSource: IMusicNowPlayingArtworkSource? = nil,
         artworkFlight: IMusicNowPlayingArtworkFlight? = nil,
         capsuleFlight: IMusicCapsuleFlight? = nil,
         pullDownState: IMusicPullDownState? = nil,
         completion: ((Bool) -> Void)? = nil) {
        self.opening = opening
        self.source = source
        self.collapseGeometry = collapseGeometry
        self.collapseWindow = collapseWindow
        self.clippingBeforePull = clippingBeforePull
        self.artworkSource = artworkSource
        self.artworkFlight = artworkFlight
        self.existingCapsuleFlight = capsuleFlight
        self.pullDownState = pullDownState
        self.completion = completion
    }

    /// Inside capsule frame from the page's fixed deck layout,
    /// used only when the marker has not registered yet.
    private static func estimatedInsideCapsuleFrame(container: UIView,
                                                    player: UIView) -> CGRect {
        let bounds = container.bounds
        let width = min(460, max(160, bounds.width - 56))
        let controlsHeight: CGFloat = bounds.height < 680 ? 184 : 208
        let safeBottom = container.window?.safeAreaInsets.bottom
            ?? player.safeAreaInsets.bottom
        let y = bounds.height - safeBottom - controlsHeight + 3
        return CGRect(x: (bounds.width - width) / 2, y: y, width: width, height: 54)
    }

    func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval {
        guard !UIAccessibility.isReduceMotionEnabled else { return 0.22 }
        return opening
            ? IMusicPresentationMetrics.expandTransitionDuration
            : IMusicPresentationMetrics.dismissTransitionDuration
    }

    func animateTransition(using transitionContext: UIViewControllerContextTransitioning) {
        interruptibleAnimator(using: transitionContext).startAnimation()
    }

    func interruptibleAnimator(using context: UIViewControllerContextTransitioning) -> UIViewImplicitlyAnimating {
        if let animator { return animator }
        let container = context.containerView
        let key: UITransitionContextViewControllerKey = opening ? .to : .from
        guard let controller = context.viewController(forKey: key),
              let player = context.view(forKey: opening ? .to : .from) else {
            let fallback = UIViewPropertyAnimator(duration: 0, curve: .linear)
            fallback.addCompletion { _ in context.completeTransition(false); self.completion?(false) }
            animator = fallback
            return fallback
        }
        let layoutFrame = IMusicCollapseGeometry.untransformedFrame(bounds: player.bounds, center: player.center)
        let frame = opening ? context.finalFrame(for: controller)
            : layoutFrame.map { player.superview?.convert($0, to: container) ?? $0 } ?? container.bounds
        if opening {
            player.transform = .identity
            player.frame = frame
            // Start pose BEFORE entering the container: adding first
            // and transforming after let UIKit present one identity
            // frame, so opening read as no animation at all while
            // dismissal (already on screen) animated fine.
            let openingStyle = IMusicPresentationMetrics.transitionStyle
            if SettingsManager.shared.progressBarStyle == .aweCapsule,
               !UIAccessibility.isReduceMotionEnabled {
                player.transform = CGAffineTransform(
                    translationX: 0, y: 28)
                    .scaledBy(x: 0.97, y: 0.97)
                // Content starts invisible: the morph shell (added
                // below, under the player) is what expands from the
                // capsule; content fades in over it. Alpha 1 here
                // was the full-screen pop every retune kept.
                player.alpha = 0
                player.clipsToBounds = true
                player.layer.cornerCurve = .continuous
                player.layer.cornerRadius = CGFloat(openingStyle.cardCornerRadius)
            }
            container.addSubview(player)
        }
        // NO forced layout here. layoutIfNeeded() x3 rendered the
        // entire SwiftUI player tree (fluid backdrop, lyrics,
        // vinyl, glass) synchronously on the main thread before
        // the spring could start: tap -> freeze -> page already
        // there, i.e. "no transition animation and laggy"
        // (2027-01-01). The shell/clone/home poses are pure UIKit
        // layers; once the spring is committed Core Animation
        // interpolates them on the render server while SwiftUI
        // lays out underneath. The inside capsule marker may not
        // be registered yet on open — estimatedInsideCapsuleFrame
        // (deck geometry) is the landing frame, as before.
        pullDownState?.isActive = true
        // Alpha-fading the whole player tree with group opacity
        // forces a full-screen offscreen pass every frame.
        // Per-sublayer fade over the dark morph shell is visually
        // continuous and skips that pass; restored on completion.
        player.layer.allowsGroupOpacity = false
        frameRate.window = container.window ?? player.window
        frameRate.request()

        let frozenTarget: CGRect? = collapseGeometry.flatMap { geometry in
            guard let window = collapseWindow, window === container.window,
                  window.bounds == geometry.viewport else { return nil }
            return container.convert(geometry.targetFrame, from: window)
        }
        // The card morphs from/to the whole outside capsule, not
        // just its cover, so the two capsules correspond.
        let geometry = IMusicCollapseGeometry(baseFrame: frame, viewport: container.bounds,
                                              sourceFrame: frozenTarget ?? source.capsuleFrame(in: container)
                                                  ?? source.frame(in: container))
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        let window = opening || reduceMotion ? nil : container.window
        let liveTarget = window.flatMap { window -> CGRect? in
            let geometry = IMusicCollapseGeometry(baseFrame: container.convert(frame, to: window),
                                                  viewport: window.bounds, sourceFrame: source.frame(in: window))
            guard let geometry, !geometry.usesFallback else { return nil }
            return geometry.targetFrame
        }
        // (liveTarget stays the cover frame for the artwork flight;
        // the card geometry above targets the whole capsule.)
        // 胶囊唱片 flight: outside mini capsule <-> inside progress
        // capsule. Only when that style is selected; the other
        // seven styles keep the original cover flight below.
        // Opening used to fail here silently: the container may
        // not be in the window yet, so marker/mini window checks
        // rejected both frames and no clone was created — the
        // card hard-scaled with both real capsules visible.
        let capsuleStyle = SettingsManager.shared.progressBarStyle == .aweCapsule
        let capsuleFlight: IMusicCapsuleFlight?
        let capsuleEnd: CGRect?
        var capsuleMiniFrame: CGRect?
        if reduceMotion || !capsuleStyle {
            existingCapsuleFlight?.finish()
            capsuleFlight = nil
            capsuleEnd = nil
        } else if let miniFrame = source.capsuleFrame(in: container) {
            let markerFrame: CGRect? = artworkSource?.capsuleMarker.flatMap { marker in
                guard marker.window === player.window || marker.window === container.window
                else { return nil }
                let rect = marker.convert(marker.bounds, to: container)
                return IMusicCollapseGeometry.isUsableFrame(rect)
                    && rect.width >= 160 && rect.height >= 36 ? rect : nil
            }
            // Marker not registered yet (first layout pass): land
            // on the deck geometry the page layout guarantees —
            // centred, max 460 wide, 54 tall, scrubber at the top
            // of the 208/184 deck — instead of skipping the flight.
            let insideFrame = markerFrame ?? Self.estimatedInsideCapsuleFrame(
                container: container, player: player)
            capsuleMiniFrame = miniFrame
            capsuleEnd = opening ? insideFrame : miniFrame
            if let existingCapsuleFlight {
                capsuleFlight = existingCapsuleFlight
            } else if let artworkSource {
                capsuleFlight = IMusicCapsuleFlight(
                    snapshot: source.snapshot,
                    image: artworkSource.marker?.image,
                    artworkSource: artworkSource,
                    miniSource: source,
                    outsideHeight: miniFrame.height,
                    start: opening ? miniFrame : insideFrame,
                    container: container)
                capsuleFlight?.pose(frame: opening ? miniFrame : insideFrame,
                                    inside: !opening)
            } else {
                capsuleFlight = nil
            }
        } else {
            existingCapsuleFlight?.finish()
            capsuleFlight = nil
            capsuleEnd = nil
        }

        let artwork: IMusicNowPlayingArtworkFlight?
        if opening || reduceMotion || capsuleFlight != nil {
            artworkFlight?.finish()
            artwork = nil
        } else if let artworkFlight {
            artwork = artworkFlight
        } else if let artworkSource, let window, let liveTarget {
            artwork = IMusicNowPlayingArtworkFlight(source: artworkSource, player: player, window: window, target: liveTarget)
        } else {
            artwork = nil
        }
        let containerTransform = geometry?.collapsedTransform(reduceMotion: reduceMotion)
            ?? CGAffineTransform(translationX: 0, y: 24)
        let collapsed = IMusicNowPlayingCoordinates.transform(containerTransform, from: container, to: player.superview ?? container)
            ?? CGAffineTransform(translationX: 0, y: 24)
        let originalClipping = clippingBeforePull ?? player.clipsToBounds
        player.clipsToBounds = true
        player.layer.cornerCurve = .continuous
        // Capsule style: the card stays fully opaque and slides
        // (slight scale, spring) while the clone flies between
        // the capsules. The old whole-card shrink to capsule
        // height + alpha fade showed homepage text through the
        // card and both real capsules at once (recording
        // 2026-12-31). Other styles keep the original motion.
        // Gentle rise, not a half-screen slide: 0.42H read as stiff
        // whole-card scaling next to the flying clone (2026-12-31).
        let style = IMusicPresentationMetrics.transitionStyle
        // Content motion is now only a gentle settle over the
        // morph shell; the shell carries the capsule->page travel.
        // (Old: card slid 10%H opaque / slid 102%H off-screen on
        // dismiss while the clone hopped separately.)
        let capsuleCardStart = CGAffineTransform(translationX: 0, y: 28)
            .scaledBy(x: 0.97, y: 0.97)
        let capsuleCardEnd = CGAffineTransform(
            translationX: 0, y: max(56, player.transform.ty + 40))
            .scaledBy(x: 0.96, y: 0.96)
        // Morph shell + home retreat, capsule style only.
        let homeView = context.view(forKey: opening ? .from : .to)
        var morphShell: IMusicMorphShell?
        var dimView: UIView?
        if capsuleFlight != nil, let capsuleMiniFrame {
            let shellImage = artworkSource?.marker?.image
                ?? source.snapshot?.coverURL.flatMap { ImageCache.shared.cachedImage(for: $0) }
            let shell = IMusicMorphShell(
                frame: opening ? capsuleMiniFrame : player.frame, image: shellImage)
            if !opening { shell.layer.cornerRadius = CGFloat(style.cardCornerRadius) }
            let dim = UIView(frame: container.bounds)
            dim.backgroundColor = .black
            dim.alpha = 0
            dim.isUserInteractionEnabled = false
            dim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.insertSubview(dim, belowSubview: player)
            container.insertSubview(shell, belowSubview: player)
            capsuleFlight?.bringToFront()
            morphShell = shell
            dimView = dim
        }
        if opening {
            if capsuleFlight != nil {
                player.transform = capsuleCardStart
                player.alpha = 0
            } else {
                player.transform = collapsed
                player.alpha = 0
            }
            player.layer.cornerRadius = reduceMotion ? 0 : CGFloat(style.cardCornerRadius)
        } else if capsuleFlight != nil {
            player.alpha = 1
        }
        let spring = reduceMotion
            ? UIViewPropertyAnimator(duration: transitionDuration(using: context), curve: .easeOut)
            : UIViewPropertyAnimator(
                duration: transitionDuration(using: context),
                dampingRatio: IMusicPresentationMetrics.transitionSpringDamping
            )
        capsuleFlight?.spin(duration: transitionDuration(using: context))
        // Choreography (swiftui-animation + emil-design-eng): shared
        // elements lead, card follows 6% later, background retreats.
        // One spring, one clock: shell, clone, content and home
        // retreat all start together (the old 6% card delay put
        // clone and card on visibly different timelines).
        spring.addAnimations {
            artwork?.land(at: liveTarget, in: window)
            if let capsuleEnd {
                capsuleFlight?.pose(frame: capsuleEnd, inside: self.opening)
            }
            if let morphShell, let capsuleMiniFrame {
                morphShell.frame = self.opening ? container.bounds : capsuleMiniFrame
                morphShell.layer.cornerRadius = self.opening
                    ? 0 : capsuleMiniFrame.height / 2
            }
            if morphShell != nil {
                // Dim only: scaling the whole home hierarchy forced
                // every glass/blur surface in the app to recomposite
                // on each animation frame. The dim gives the same
                // depth cue at one layer's cost.
                dimView?.alpha = self.opening ? 0.25 : 0
            }
        }
        spring.addAnimations {
            if capsuleFlight != nil {
                player.transform = self.opening ? .identity : capsuleCardEnd
            } else {
                player.transform = self.opening ? .identity : collapsed
            }
            player.layer.cornerRadius = self.opening || reduceMotion
                ? 0 : CGFloat(style.cardCornerRadius)
        }
        if capsuleFlight != nil {
            // Content cross-fades over the shell: in late on open
            // (shell already most of the way), out early on close
            // (shell shrinking beneath is revealed).
            spring.addAnimations(
                { player.alpha = self.opening ? 1 : 0 },
                delayFactor: self.opening ? 0.18 : 0)
        } else if opening {
            spring.addAnimations(
                { player.alpha = 1 },
                delayFactor: reduceMotion ? 0 : IMusicPresentationMetrics.expandFadeDelay
            )
        } else {
            spring.addAnimations(
                { player.alpha = 0 },
                delayFactor: (reduceMotion || artwork != nil) ? 0 : IMusicPresentationMetrics.dismissFadeDelay
            )
        }
        spring.addCompletion { _ in
            let completed = !context.transitionWasCancelled
            morphShell?.removeFromSuperview()
            dimView?.removeFromSuperview()
            homeView?.transform = .identity
            player.layer.allowsGroupOpacity = true
            self.pullDownState?.isActive = false
            player.transform = .identity
            player.alpha = 1
            player.layer.cornerRadius = 0
            player.clipsToBounds = originalClipping
            if self.opening && !completed { player.removeFromSuperview() }
            context.completeTransition(completed)
            artwork?.finish()
            capsuleFlight?.finish()
            self.frameRate.stop()
            self.animator = nil
            self.completion?(completed)
        }
        animator = spring
        return spring
    }
}

// MARK: - Presentation wrapper (drag indicator)

/// Player content and one accessible close target. The cover owns the motion.
struct IMusicNowPlayingPresentation<Content: View>: View {
    @Environment(\.dismissNowPlayingAction) private var coverDismiss
    private let content: Content

    @Binding private var isPresented: Bool

    init(
        isPresented: Binding<Bool>,
        @ViewBuilder content: () -> Content
    ) {
        _isPresented = isPresented
        self.content = content()
    }

    var body: some View {
        ZStack(alignment: .top) {
            content
            dragIndicator
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.dismissNowPlayingAction, dismiss)
        .accessibilityAction(.escape, dismiss)
    }

    private var dragIndicator: some View {
        dragIndicatorSurface
            .contentShape(Rectangle())
            .modifier(IMusicNowPlayingDismissRequest(acceptsTap: true))
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("nowPlayingDismissIndicator")
            .accessibilityLabel("下拉关闭播放页")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: Text("关闭播放页"), dismiss)
    }

    private var dragIndicatorSurface: some View {
        ZStack(alignment: .top) {
            Color.clear

            Capsule()
                .fill(.white.opacity(0.38))
                .frame(
                    width: IMusicPresentationMetrics.indicatorWidth,
                    height: IMusicPresentationMetrics.indicatorHeight
                )
                .allowsHitTesting(false)
                .padding(.top, IMusicPresentationMetrics.indicatorTopSpacing)
        }
        .frame(
            width: IMusicPresentationMetrics.indicatorHitWidth,
            height: IMusicPresentationMetrics.indicatorHitHeight
        )
    }

    private func dismiss() {
        if let coverDismiss { coverDismiss() }
        else { isPresented = false }
    }
}

// MARK: - Mini-player source (environment)

private struct IMusicNowPlayingSourceKey: EnvironmentKey {
    static let defaultValue: IMusicNowPlayingSource? = nil
}

extension EnvironmentValues {
    /// The mini-player artwork anchor the cover zooms from/to. Set by the
    /// main window on iPhone; nil elsewhere (the cover then falls back to a
    /// bottom-anchored collapse rect).
    var imusicNowPlayingSource: IMusicNowPlayingSource? {
        get { self[IMusicNowPlayingSourceKey.self] }
        set { self[IMusicNowPlayingSourceKey.self] = newValue }
    }
}
#endif
