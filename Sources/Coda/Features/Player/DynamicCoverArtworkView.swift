#if os(iOS)
import SwiftUI

/// Resolves what stands in for the still cover, in priority order:
/// real motion artwork > AI prebuilt library > AI generation (user
/// key) > MV highlight loop > element distortion > spatial fallback >
/// still cover. Distortion/spatial show first as placeholders and get
/// upgraded. (Spatial always succeeds, so above MV it made MV
/// unreachable.)
@MainActor
final class DynamicCoverModel: ObservableObject {
    enum Content {
        case motion(URL)
        case spatial(SpatialCoverLayers)
    }

    @Published private(set) var content: Content?
    /// Key the current content belongs to; the view renders nothing
    /// when it doesn't match the playing track (no stale cover flash).
    @Published private(set) var contentKey: String?
    private var albumKey: String?
    /// Whether the motion-artwork lookup already finished for `albumKey`,
    /// so re-runs (cover arriving late) don't search again — but a spatial
    /// scene shown meanwhile can still be upgraded when motion is found.
    private var motionResolved = false

    /// Identity for the dynamic layer. Falls back to artist/title/track id
    /// when the album or artist name is missing (singles, some platforms):
    /// a nil album key must not skip spatial/MV entirely.
    static func coverKey(_ track: Track) -> String { MotionCoverStore.artworkKey(track) }

    func load(track: Track?, cover: UIImage?,
              motionEnabled: Bool, mvEnabled: Bool, spatialEnabled: Bool,
              elementEnabled: Bool = true,
              aiLibraryEnabled: Bool = true,
              aiGenerateEnabled: Bool = false) async {
        guard let track else {
            albumKey = nil
            content = nil
            contentKey = nil
            motionResolved = false
            return
        }
        let key = Self.coverKey(track)
        if key != albumKey {
            albumKey = key
            content = nil
            contentKey = nil
            motionResolved = false
        }
        if motionEnabled, let cached = MotionCoverStore.shared.cached(for: track) {
            motionResolved = true
            content = .motion(cached)
            contentKey = key
            return
        }
        if aiLibraryEnabled || aiGenerateEnabled,
           let cached = AICoverStore.shared.cached(for: track) {
            content = .motion(cached)
            contentKey = key
            return
        }
        if case .motion = content, motionResolved || !motionEnabled { return }

        // Cached layers above apply instantly; everything below is heavy
        // (Vision segmentation, element analysis + video render, network
        // lookups). Starting it in the same frame as the detail page's
        // entrance animation made opening the page stutter, so let the
        // presentation settle first. Track changes cancel via .task(id:).
        if content == nil {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard albumKey == key else { return }
        }

        // Show the spatial scene right away instead of leaving the still
        // cover up for the whole motion-artwork network lookup; if real
        // motion artwork turns up below, it replaces the spatial scene.
        if spatialEnabled, let cover, content == nil {
            // Shared with the lock-screen sweep render: one segmentation
            // per album, neither side redoes or cancels the other's.
            if let layers = await SpatialCoverEngine.layers(forKey: key, cover: cover) {
                guard !Task.isCancelled, albumKey == key else { return }
                if content == nil { content = .spatial(layers); contentKey = key }
            }
        }

        // Element motion outranks the spatial scene: render (or reuse)
        // the local loop and swap it in over the spatial placeholder.
        var elementStrong = false
        if elementEnabled, let cover {
            if let videos = await ElementMotionEngine.loopVideos(for: track, cover: cover),
               let square = videos.square {
                guard !Task.isCancelled, albumKey == key else { return }
                content = .motion(square)
                contentKey = key
                elementStrong = videos.strong
                // Distortion is a placeholder: real motion, AI and MV
                // below all upgrade it.
            }
        }

        if motionEnabled, !motionResolved {
            // Skipping through songs should not search for each of them.
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            let url = await MotionCoverStore.shared.video(for: track)
            guard !Task.isCancelled, albumKey == key else { return }
            motionResolved = true
            if let url {
                content = .motion(url)
                contentKey = key
                return
            }
        }
        _ = elementStrong

        if aiLibraryEnabled {
            if let url = await AICoverStore.shared.libraryVideo(for: track) {
                guard !Task.isCancelled, albumKey == key else { return }
                content = .motion(url)
                contentKey = key
                return
            }
        }
        if aiGenerateEnabled {
            if let url = AICoverStore.shared.generatedCached(for: track) {
                guard albumKey == key else { return }
                content = .motion(url)
                contentKey = key
                return
            }
            let settings = SettingsManager.shared
            let prompt = settings.aiCoverPrompt.isEmpty
                ? AICoverPrompt.defaultTemplate : settings.aiCoverPrompt
            AICoverStore.shared.requestGeneration(
                for: track, coverURL: track.album.picUrl, prompt: prompt)
        }

        if mvEnabled {
            if let cached = MVCoverStore.shared.cached(for: track) {
                guard albumKey == key else { return }
                content = .motion(cached)
                contentKey = key
                return
            }
            if !motionEnabled, !spatialEnabled {
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            }
            if let url = await MVCoverStore.shared.video(for: track) {
                guard !Task.isCancelled, albumKey == key else { return }
                content = .motion(url)
                contentKey = key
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
    var elementEnabled: Bool = true
    var aiLibraryEnabled: Bool = true
    var aiGenerateEnabled: Bool = false

    @StateObject private var model = DynamicCoverModel()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if !reduceMotion, model.contentKey == track.map({ DynamicCoverModel.coverKey($0) }) {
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
                             spatialEnabled: spatialEnabled,
                             elementEnabled: elementEnabled,
                             aiLibraryEnabled: aiLibraryEnabled,
                             aiGenerateEnabled: aiGenerateEnabled)
        }
    }

    private var taskKey: String {
        // Cover presence, not object identity: a re-decoded cover image for
        // the same song must not cancel and restart the whole load.
        let album = track.map { DynamicCoverModel.coverKey($0) } ?? ""
        return "\(album)|\(cover != nil)|\(motionEnabled)|\(mvEnabled)|\(spatialEnabled)|\(elementEnabled)|\(aiLibraryEnabled)|\(aiGenerateEnabled)"
    }
}
#endif
