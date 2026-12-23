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
        manager.deviceMotionUpdateInterval = 1.0 / 30
        manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] motion, _ in
            guard let self, let attitude = motion?.attitude else { return }
            if baseRoll == nil {
                baseRoll = attitude.roll
                basePitch = attitude.pitch
            }
            let targetRoll = min(max(attitude.roll - (baseRoll ?? 0), -0.4), 0.4)
            let targetPitch = min(max(attitude.pitch - (basePitch ?? 0), -0.4), 0.4)
            // Quantised publish: a still phone must not re-render the
            // cover 30x/s for sub-pixel tilt noise.
            let nextRoll = roll + (targetRoll - roll) * 0.12
            let nextPitch = pitch + (targetPitch - pitch) * 0.12
            if abs(nextRoll - roll) > 0.002 { roll = nextRoll }
            if abs(nextPitch - pitch) > 0.002 { pitch = nextPitch }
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
        // Complete-cover contract: aspect-FIT (never cropped), sharp,
        // and still. No segmented cutout layer (it can slice the
        // subject), no whole-cover sway; only the blurred fill behind
        // the fitted cover may drift a couple of points with tilt.
        GeometryReader { geometry in
            let side = max(geometry.size.width, geometry.size.height)
            ZStack {
                Image(uiImage: layers.background)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: side * 1.08, height: side * 1.08)
                    .offset(x: reduceMotion ? 0 : -tilt.roll * 6,
                            y: reduceMotion ? 0 : -tilt.pitch * 4)
                Image(uiImage: layers.sharp)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: geometry.size.width, height: geometry.size.height)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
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
