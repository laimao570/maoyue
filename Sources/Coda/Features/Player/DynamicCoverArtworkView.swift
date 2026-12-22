#if os(iOS)
import SwiftUI

/// Resolves what stands in for the still cover, in priority order:
/// real motion artwork, spatial scene, MV highlight loop, then nothing
/// (still cover).
@MainActor
final class DynamicCoverModel: ObservableObject {
    enum Content {
        case motion(URL)
        case spatial(SpatialCoverLayers)
    }

    @Published private(set) var content: Content?
    private var albumKey: String?
    private static var spatialCache: [String: SpatialCoverLayers] = [:]

    func load(track: Track?, cover: UIImage?,
              motionEnabled: Bool, mvEnabled: Bool, spatialEnabled: Bool) async {
        guard let track, let key = MotionCoverStore.albumKey(track) else {
            albumKey = nil
            content = nil
            return
        }
        if key == albumKey, content != nil { return }
        albumKey = key
        content = nil

        if motionEnabled {
            if let cached = MotionCoverStore.shared.cached(for: track) {
                guard albumKey == key else { return }
                content = .motion(cached)
                return
            }
            // Skipping through songs should not search for each of them.
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            if let url = await MotionCoverStore.shared.video(for: track) {
                guard !Task.isCancelled, albumKey == key else { return }
                content = .motion(url)
                return
            }
        }

        if spatialEnabled, let cover {
            if let layers = Self.spatialCache[key] {
                guard albumKey == key else { return }
                content = .spatial(layers)
                return
            }
            if let layers = await SpatialCoverEngine.layers(from: cover) {
                Self.spatialCache[key] = layers
                guard !Task.isCancelled, albumKey == key else { return }
                content = .spatial(layers)
                return
            }
        }

        if mvEnabled {
            if let cached = MVCoverStore.shared.cached(for: track) {
                guard albumKey == key else { return }
                content = .motion(cached)
                return
            }
            if !motionEnabled {
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            }
            if let url = await MVCoverStore.shared.video(for: track) {
                guard !Task.isCancelled, albumKey == key else { return }
                content = .motion(url)
                return
            }
        }
    }
}

/// The dynamic layer over the still cover. Renders nothing until a motion
/// video or spatial layers are ready, so the still cover shows meanwhile.
struct DynamicCoverArtworkView: View {
    let track: Track?
    let cover: UIImage?
    let isPlaying: Bool
    let motionEnabled: Bool
    let mvEnabled: Bool
    let spatialEnabled: Bool

    @StateObject private var model = DynamicCoverModel()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if !reduceMotion {
                switch model.content {
                case .motion(let url):
                    LoopingVideo(url: url, playing: isPlaying, onReady: {})
                case .spatial(let layers):
                    SpatialCoverView(layers: layers, isPlaying: isPlaying)
                case nil:
                    Color.clear
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: taskKey) {
            await model.load(track: track, cover: cover,
                             motionEnabled: motionEnabled,
                             mvEnabled: mvEnabled,
                             spatialEnabled: spatialEnabled)
        }
    }

    private var taskKey: String {
        let album = track.map { MotionCoverStore.albumKey($0) ?? "" } ?? ""
        let coverID = cover.map { String(ObjectIdentifier($0).hashValue) } ?? "none"
        return "\(album)|\(coverID)|\(motionEnabled)|\(mvEnabled)|\(spatialEnabled)"
    }
}
#endif
