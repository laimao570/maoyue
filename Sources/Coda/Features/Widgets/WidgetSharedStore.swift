// Shared now-playing snapshot exchanged between the app and the widget
// extension through an App Group container.
//
// This file is compiled into BOTH CodaCore (main app) and the MaoyueWidgets
// extension target (see ios/project.yml), so it must stay free of app-only
// types: Foundation only, no SwiftUI / WidgetKit / UIKit.
//
// Signing reality (unsigned IPA, re-signed by the user): the App Group that
// actually gets provisioned is often NOT the literal identifier below.
//   * AltStore / SideStore (free Apple ID) register their own group and
//     record it in the Info.plist under `ALTAppGroups`.
//   * Certificate signing tools （全能签 / ESign with a paid certificate) may
//     substitute one of the profile's own group slots, or strip the
//     entitlement entirely when the profile has none (typical free certs).
//   * TrollStore keeps the baked-in entitlements as-is, so the literal
//     group works there.
// Discovery therefore asks the system what this process was actually
// granted (SecTask entitlement lookup, resolved dynamically so no private
// symbol is linked), then falls back to `ALTAppGroups`, then the literal.
// When nothing is granted, every entry point returns nil/false and callers
// degrade to a placeholder instead of crashing or showing stale data.
import Foundation
#if os(iOS)
import ActivityKit
import AppIntents
#endif

/// One future lyric line, pre-scheduled by the app so the widget timeline
/// can advance lyrics on its own without burning reload budget per line.
struct WidgetUpcomingLyric: Codable, Hashable {
    var date: Date
    var text: String
    var nextText: String?
}

/// Everything the widget renders. Written by the app on track / play-state /
/// lyric changes; read by the widget's timeline provider.
struct WidgetNowPlayingSnapshot: Codable, Hashable {
    var trackID: Int?
    var title: String?
    var artist: String?
    var album: String?
    var lyricLine: String?
    var nextLyricLine: String?
    var nextLyricDate: Date?
    var isPlaying: Bool
    /// Playback position (seconds) at `updatedAt`.
    var progress: TimeInterval
    var duration: TimeInterval
    var updatedAt: Date
    var hasArtwork: Bool
    var upcomingLyrics: [WidgetUpcomingLyric]

    static var placeholder: WidgetNowPlayingSnapshot {
        WidgetNowPlayingSnapshot(
            trackID: nil, title: nil, artist: nil, album: nil,
            lyricLine: nil, nextLyricLine: nil, isPlaying: false,
            progress: 0, duration: 0, updatedAt: .distantPast,
            hasArtwork: false, upcomingLyrics: []
        )
    }

    var hasTrack: Bool { title?.isEmpty == false }

    /// The app may have been killed mid-playback; a snapshot that claims to
    /// still be playing long past the end of the track is stale.
    func isStale(at date: Date) -> Bool {
        guard isPlaying else { return false }
        let remaining = max(duration - progress, 0)
        return date > updatedAt.addingTimeInterval(remaining + 180)
    }
}

enum WidgetSharedStore {
    /// The group baked into both targets' entitlements. Re-signing tools
    /// read this declaration to know a group must be provisioned, even when
    /// they end up granting a different identifier (see header).
    static let literalGroupID = "group.com.maoyue.app"
    static let widgetKind = "MaoyueNowPlayingWidget"

    private static let snapshotFileName = "widget-now-playing.json"
    private static let artworkFileName = "widget-artwork.jpg"

    // MARK: - Group discovery

    /// Candidate group identifiers, most trustworthy first: the entitlement
    /// this process was actually granted, AltStore's recorded remapping,
    /// then the literal baked-in group.
    static func candidateGroupIDs(bundle: Bundle = .main) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        func add(_ id: String?) {
            guard let id, !id.isEmpty, seen.insert(id).inserted else { return }
            result.append(id)
        }
        grantedGroupIDs().forEach(add)
        if let alt = bundle.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] {
            alt.forEach(add)
        }
        add(literalGroupID)
        return result
    }

    /// `com.apple.security.application-groups` as granted to this process,
    /// via Security.framework's SecTask API resolved with dlsym. Returns []
    /// when the entitlement was stripped at signing time.
    private static func grantedGroupIDs() -> [String] {
        typealias CreateFromSelf = @convention(c) (UnsafeRawPointer?) -> UnsafeMutableRawPointer?
        typealias CopyEntitlement = @convention(c) (
            UnsafeMutableRawPointer, CFString, UnsafeMutableRawPointer?
        ) -> UnsafeMutableRawPointer?

        // RTLD_DEFAULT
        guard let handle = UnsafeMutableRawPointer(bitPattern: -2),
              let createSym = dlsym(handle, "SecTaskCreateFromSelf"),
              let copySym = dlsym(handle, "SecTaskCopyValueForEntitlement")
        else { return [] }
        let create = unsafeBitCast(createSym, to: CreateFromSelf.self)
        let copy = unsafeBitCast(copySym, to: CopyEntitlement.self)
        guard let task = create(nil) else { return [] }
        defer { Unmanaged<CFTypeRef>.fromOpaque(task).release() }
        guard let value = copy(
            task, "com.apple.security.application-groups" as CFString, nil
        ) else { return [] }
        let groups = Unmanaged<NSArray>.fromOpaque(value).takeRetainedValue()
        return groups.compactMap { $0 as? String }
    }

    /// First candidate container that is actually usable. For writing, the
    /// directory must accept a probe file (a container URL can be returned
    /// for a group the process is not entitled to, but writes then fail).
    /// For reading, the snapshot file must exist there.
    static func containerURL(forWriting: Bool) -> URL? {
        for groupID in candidateGroupIDs() {
            guard let url = FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: groupID)
            else { continue }
            if forWriting {
                let probe = url.appendingPathComponent(".widget-write-probe")
                do {
                    try FileManager.default.createDirectory(
                        at: url, withIntermediateDirectories: true)
                    try Data().write(to: probe, options: .atomic)
                    try? FileManager.default.removeItem(at: probe)
                    return url
                } catch { continue }
            } else if FileManager.default.fileExists(
                atPath: url.appendingPathComponent(snapshotFileName).path) {
                return url
            }
        }
        return nil
    }

    /// Whether app and widget can exchange data under the current signing.
    /// The app can use this to explain a placeholder widget; the widget
    /// itself just shows the placeholder.
    static var isSharedContainerAvailable: Bool {
        containerURL(forWriting: true) != nil
    }

    // MARK: - Read / write

    /// Writes the snapshot (and artwork when supplied). Pass
    /// `artworkData: nil, clearArtwork: true` on track change before the new
    /// cover arrives so the widget never shows the previous song's cover.
    /// Returns false when no shared container is available (degraded
    /// signing); the caller should simply skip reloading timelines then.
    @discardableResult
    static func write(
        _ snapshot: WidgetNowPlayingSnapshot,
        artworkData: Data? = nil,
        clearArtwork: Bool = false
    ) -> Bool {
        guard let container = containerURL(forWriting: true) else { return false }
        do {
            if let artworkData {
                try artworkData.write(
                    to: container.appendingPathComponent(artworkFileName),
                    options: .atomic)
            } else if clearArtwork {
                try? FileManager.default.removeItem(
                    at: container.appendingPathComponent(artworkFileName))
            }
            let data = try JSONEncoder().encode(snapshot)
            try data.write(
                to: container.appendingPathComponent(snapshotFileName),
                options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Snapshot + artwork for the widget. Nil when the shared container is
    /// unavailable or nothing has been written yet (placeholder state).
    static func read() -> (snapshot: WidgetNowPlayingSnapshot, artworkData: Data?)? {
        guard let container = containerURL(forWriting: false),
              let data = try? Data(
                  contentsOf: container.appendingPathComponent(snapshotFileName)),
              let snapshot = try? JSONDecoder().decode(
                  WidgetNowPlayingSnapshot.self, from: data)
        else { return nil }
        let artwork = snapshot.hasArtwork
            ? try? Data(contentsOf: container.appendingPathComponent(artworkFileName))
            : nil
        return (snapshot, artwork ?? nil)
    }
}

#if os(iOS)
/// Live Activity attributes shared by the app and the widget extension.
/// Payload stays tiny (well under the 4 KB system limit): no artwork
/// data crosses here, the extension reads the cover from the App Group.
@available(iOS 16.1, *)
struct MaoyueActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var title: String
        var artist: String
        var isPlaying: Bool
        /// Marquee phase in degrees, advanced by the app on each update.
        /// The ring is a progress ring: played arc = progress/duration
        /// (progress extrapolated from updatedAt while playing), marquee
        /// dots ride this phase. Live Activities cannot run a continuous
        /// animation (system cap: 2 s per transition), so updates are a
        /// relay and may be throttled by the system.
        var ringDegrees: Double
        var progress: TimeInterval
        var duration: TimeInterval
        var updatedAt: Date
        /// Current lyric line (whole line, no per-word wipe). Optional
        /// so activities started by an older build still decode.
        /// Payload stays far under the 4 KB limit.
        var lyricLine: String?
        /// Spin the circular cover like a record (black card + island).
        /// Optional so activities started by an older build still decode;
        /// nil means on (the default).
        var discSpinEnabled: Bool?
    }

    var trackID: Int
}
#endif

#if os(iOS)
/// Black-card playback buttons. Interactive Live Activity buttons
/// (iOS 17+) run their intent in the app process without opening the
/// app; the intent types must be visible to the widget extension,
/// which is why they live in this shared file. They cannot reference
/// the player (extension compile), so they post a notification the
/// app observes in NowPlayingManager.attach. Below iOS 17 the card
/// simply shows no buttons. Taps can lag a beat — the system
/// delivers the intent, it is not a direct call.
enum MaoyuePlaybackIntentNotification {
    static let togglePlayPause =
        Notification.Name("maoyue.liveActivity.togglePlayPause")
    static let next = Notification.Name("maoyue.liveActivity.next")
    static let previous = Notification.Name("maoyue.liveActivity.previous")
}

@available(iOS 17.0, *)
struct MaoyueTogglePlayPauseIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "播放/暂停"
    static var openAppWhenRun: Bool = false
    func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(
            name: MaoyuePlaybackIntentNotification.togglePlayPause,
            object: nil)
        return .result()
    }
}

@available(iOS 17.0, *)
struct MaoyueNextTrackIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "下一首"
    static var openAppWhenRun: Bool = false
    func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(
            name: MaoyuePlaybackIntentNotification.next, object: nil)
        return .result()
    }
}

@available(iOS 17.0, *)
struct MaoyuePreviousTrackIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "上一首"
    static var openAppWhenRun: Bool = false
    func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(
            name: MaoyuePlaybackIntentNotification.previous, object: nil)
        return .result()
    }
}
#endif
