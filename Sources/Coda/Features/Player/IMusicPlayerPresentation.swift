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
    static let expandTransitionDuration: TimeInterval = 0.56
    static let dismissTransitionDuration: TimeInterval = 0.46
    static let transitionSpringDamping: CGFloat = 0.84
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
@MainActor
final class IMusicNowPlayingSource: ObservableObject {
    weak var view: UIView?

    func frame(in reference: UIView) -> CGRect? {
        let referenceWindow = (reference as? UIWindow) ?? reference.window
        guard let view, let window = view.window, window === referenceWindow,
              !view.isHidden, IMusicCollapseGeometry.isUsableFrame(view.bounds) else { return nil }
        return view.convert(view.bounds, to: reference)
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
        private var artworkFlight: IMusicNowPlayingArtworkFlight?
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
                        sourceFrame: value.source.frame(in: window), grabY: host.panOriginY,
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
                if !UIAccessibility.isReduceMotionEnabled, !geometry.usesFallback, artworkFlight == nil {
                    artworkFlight = IMusicNowPlayingArtworkFlight(source: artworkSource, player: view,
                                                                  window: window, target: geometry.targetFrame)
                }
                interaction = true
                syncContainerBackground()
            }
            guard let view = host?.view, let geometry = collapseGeometry,
                  let window = collapseWindow, view.window === window,
                  let superview = view.superview,
                  let layoutFrame = IMusicCollapseGeometry.untransformedFrame(bounds: view.bounds, center: view.center),
                  geometry.canContinue(baseFrame: superview.convert(layoutFrame, to: window), viewport: window.bounds) else {
                finishArtworkFlight()
                cancelInteraction()
                host?.cancelDismissPan()
                return
            }
            frameRate.window = view.window
            frameRate.request()
            let reduced = UIAccessibility.isReduceMotionEnabled
            if reduced { finishArtworkFlight() }
            let pose = geometry.pose(translation: translation, reduceMotion: reduced)
            guard let transform = IMusicNowPlayingCoordinates.transform(pose.transform, from: window, to: superview) else {
                cancelInteraction()
                host?.cancelDismissPan()
                return
            }
            view.transform = transform
            view.clipsToBounds = true
            view.layer.cornerCurve = .continuous
            view.layer.cornerRadius = reduced ? 0
                : initialCornerRadius + (40 - initialCornerRadius) * min(1, pose.progress * 4)
            let fade = min(1, pose.progress * (artworkFlight == nil ? 0.2 : 1.55))
            view.alpha = reduced ? 1 : initialPullAlpha * (1 - fade)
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
                rebound.stopAnimation(true)
                if let transform, let radius, let opacity {
                    view?.transform = transform
                    view?.layer.cornerRadius = radius
                    view?.alpha = CGFloat(opacity)
                }
                if let artworkPose { artworkFlight?.resume(from: artworkPose) }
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
                finishArtworkFlight()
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
            animator.addAnimations {
                view.transform = .identity
                view.layer.cornerRadius = 0
                view.alpha = 1
                artwork?.rebound()
            }
            animator.addCompletion { [weak self, weak animator] _ in
                guard let self, let animator, self.rebound === animator else { return }
                self.rebound = nil
                self.interactionEnding = false
                self.finishArtworkFlight()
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

        private func finishArtworkFlight() {
            artworkFlight?.finish()
            artworkFlight = nil
        }

        private func dismissalEnded(_ dismissed: IMusicNowPlayingHost<AnyView>, completed: Bool) {
            guard host === dismissed else { return }
            finishArtworkFlight()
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
            IMusicNowPlayingAnimator(opening: true, source: value.source)
        }

        func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
            IMusicNowPlayingAnimator(opening: false, source: value.source,
                                      collapseGeometry: collapseGeometry, collapseWindow: collapseWindow,
                                      clippingBeforePull: clippingBeforePull, artworkSource: artworkSource,
                                      artworkFlight: artworkFlight) { [self, weak host] completed in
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
    private let completion: ((Bool) -> Void)?
    private var animator: UIViewPropertyAnimator?
    private let frameRate = IMusicFrameRateLease()

    init(opening: Bool, source: IMusicNowPlayingSource,
         collapseGeometry: IMusicCollapseGeometry? = nil, collapseWindow: UIWindow? = nil,
         clippingBeforePull: Bool? = nil,
         artworkSource: IMusicNowPlayingArtworkSource? = nil,
         artworkFlight: IMusicNowPlayingArtworkFlight? = nil,
         completion: ((Bool) -> Void)? = nil) {
        self.opening = opening
        self.source = source
        self.collapseGeometry = collapseGeometry
        self.collapseWindow = collapseWindow
        self.clippingBeforePull = clippingBeforePull
        self.artworkSource = artworkSource
        self.artworkFlight = artworkFlight
        self.completion = completion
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
            container.addSubview(player)
        }
        player.layoutIfNeeded()
        frameRate.window = container.window
        frameRate.request()

        let frozenTarget: CGRect? = collapseGeometry.flatMap { geometry in
            guard let window = collapseWindow, window === container.window,
                  window.bounds == geometry.viewport else { return nil }
            return container.convert(geometry.targetFrame, from: window)
        }
        let geometry = IMusicCollapseGeometry(baseFrame: frame, viewport: container.bounds,
                                              sourceFrame: frozenTarget ?? source.frame(in: container))
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        let window = opening || reduceMotion ? nil : container.window
        let liveTarget = window.flatMap { window -> CGRect? in
            let geometry = IMusicCollapseGeometry(baseFrame: container.convert(frame, to: window),
                                                  viewport: window.bounds, sourceFrame: source.frame(in: window))
            guard let geometry, !geometry.usesFallback else { return nil }
            return geometry.targetFrame
        }
        let artwork: IMusicNowPlayingArtworkFlight?
        if opening || reduceMotion {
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
        if opening {
            player.transform = collapsed
            player.alpha = 0
            player.layer.cornerRadius = reduceMotion ? 0 : 18
        }
        let spring = reduceMotion
            ? UIViewPropertyAnimator(duration: transitionDuration(using: context), curve: .easeOut)
            : UIViewPropertyAnimator(
                duration: transitionDuration(using: context),
                dampingRatio: IMusicPresentationMetrics.transitionSpringDamping
            )
        spring.addAnimations {
            player.transform = self.opening ? .identity : collapsed
            player.layer.cornerRadius = self.opening || reduceMotion ? 0 : 18
            artwork?.land(at: liveTarget, in: window)
        }
        if opening {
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
            player.transform = .identity
            player.alpha = 1
            player.layer.cornerRadius = 0
            player.clipsToBounds = originalClipping
            if self.opening && !completed { player.removeFromSuperview() }
            context.completeTransition(completed)
            artwork?.finish()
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
