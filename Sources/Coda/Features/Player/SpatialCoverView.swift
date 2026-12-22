#if os(iOS)
import CoreMotion
import SwiftUI

/// Device tilt for the spatial cover, smoothed and clamped. The parallax
/// stays clearly visible — the subject pops from the background — without
/// the frame lurching.
@MainActor
final class TiltProvider: ObservableObject {
    @Published private(set) var roll: Double = 0
    @Published private(set) var pitch: Double = 0

    private let manager = CMMotionManager()
    private var baseRoll: Double?
    private var basePitch: Double?

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 60
        manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] motion, _ in
            guard let self, let attitude = motion?.attitude else { return }
            if baseRoll == nil {
                baseRoll = attitude.roll
                basePitch = attitude.pitch
            }
            let targetRoll = min(max(attitude.roll - (baseRoll ?? 0), -0.4), 0.4)
            let targetPitch = min(max(attitude.pitch - (basePitch ?? 0), -0.4), 0.4)
            roll += (targetRoll - roll) * 0.12
            pitch += (targetPitch - pitch) * 0.12
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
        baseRoll = nil
        basePitch = nil
        roll = 0
        pitch = 0
    }
}

/// Spatial-scene cover in the player: blurred background and lifted subject
/// drifting against each other. A slow idle sweep keeps the depth moving
/// even when the phone is still (same phase and relative amplitudes as the
/// lock-screen sweep render, scaled to the cover), and device tilt adds on
/// top. Pausing or Reduce Motion freezes the sweep in place.
struct SpatialCoverView: View {
    let layers: SpatialCoverLayers
    let isPlaying: Bool

    @StateObject private var tilt = TiltProvider()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Idle-sweep seconds banked from finished playing segments, so pausing
    /// freezes the drift where it is instead of snapping back to centre.
    @State private var bankedSeconds: Double = 0
    @State private var segmentStart: Date?

    private var sweeping: Bool { isPlaying && !reduceMotion }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !sweeping)) { timeline in
            GeometryReader { geometry in
                let side = max(geometry.size.width, geometry.size.height)
                // Lock-screen sweep reference at 720pt wide: foreground
                // ±22pt, background ∓12pt over an 8s sin cycle. Scale by
                // the cover size so the depth reads the same at any size —
                // clearly visible, not overdone.
                let scale = side / 720
                let elapsed = bankedSeconds
                    + (segmentStart.map { timeline.date.timeIntervalSince($0) } ?? 0)
                let sweep = sweeping ? sin(elapsed / 8 * 2 * .pi) : sin(bankedSeconds / 8 * 2 * .pi)
                // Foreground travels further than the background; the
                // difference is the depth. Tilt adds on top of the sweep.
                let foregroundX = sweep * 22 * scale + (reduceMotion ? 0 : tilt.roll * 42)
                let foregroundY = sweep * 6 * scale + (reduceMotion ? 0 : tilt.pitch * 30)
                let backgroundX = -sweep * 12 * scale + (reduceMotion ? 0 : -tilt.roll * 24)
                let backgroundY = reduceMotion ? 0 : -tilt.pitch * 18
                ZStack {
                    Image(uiImage: layers.background)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: side * 1.16, height: side * 1.16)
                        .offset(x: backgroundX, y: backgroundY)
                    Image(uiImage: layers.foreground)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: side * 1.10, height: side * 1.10)
                        .offset(x: foregroundX, y: foregroundY)
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
            }
        }
        .onAppear {
            if sweeping {
                segmentStart = Date()
                tilt.start()
            }
        }
        .onDisappear {
            bankSegment()
            tilt.stop()
        }
        .onChange(of: isPlaying) { _ in syncSweep() }
        .onChange(of: reduceMotion) { _ in syncSweep() }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func bankSegment() {
        if let segmentStart {
            bankedSeconds += Date().timeIntervalSince(segmentStart)
            self.segmentStart = nil
        }
    }

    private func syncSweep() {
        if sweeping {
            if segmentStart == nil { segmentStart = Date() }
            tilt.start()
        } else {
            bankSegment()
            tilt.stop()
        }
    }
}
#endif
