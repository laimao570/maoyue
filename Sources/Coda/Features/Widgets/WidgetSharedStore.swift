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
    /// Next track pre-scheduled at `trackEndDate` so a natural
    /// advance needs no budgeted reload at all: the timeline
    /// itself flips to the next song, and `.atEnd` then re-reads
    /// the fresh snapshot even if the app's reload was dropped
    /// by the system budget. Optional for decode compatibility
    /// with snapshots written by older builds.
    var nextTrackID: Int? = nil
    var nextTitle: String? = nil
    var nextArtist: String? = nil
    var nextAlbum: String? = nil
    var nextDuration: TimeInterval? = nil
    var trackEndDate: Date? = nil
    /// Lyrics and/or artwork for this track had not landed when the
    /// snapshot was written. The timeline provider re-reads the
    /// snapshot on a short policy while this is set (bounded by
    /// snapshot age), so the app does not need a second budgeted
    /// reload per song for lyrics/artwork arrival — those extra
    /// reloads exhausted the WidgetKit budget and the system then
    /// dropped the track-change reload itself, leaving the widget
    /// on the previous song. Optional for decode compatibility.
    var contentPending: Bool? = nil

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

/// A tap-to-seek command from the medium widget's progress bar.
/// The seek intent normally runs in the app process
/// (`AudioPlaybackIntent`) and applies directly; this file is the
/// fallback for a cold launch where the player has not registered
/// its handler yet. The app consumes it on the next publish and
/// drops it when stale or for another track, so a command written
/// while the app was suspended never seeks unexpectedly later.
struct WidgetSeekCommand: Codable, Hashable {
    /// Target position as a fraction of the track, 0...1.
    var fraction: Double
    var trackID: Int?
    var issuedAt: Date
}

/// Cold-launch fallback for the medium widget's invisible
/// previous / play-pause / next tap zones, same contract as
/// `WidgetSeekCommand`: consumed once, dropped when stale.
struct WidgetPlaybackCommand: Codable, Hashable {
    var action: String
    var issuedAt: Date
}

enum WidgetSharedStore {
    /// Darwin notification posted after writing a seek command so a
    /// running app applies it immediately.
    static let seekCommandNotification = "com.maoyue.app.widget-seek"
    /// The group baked into both targets' entitlements. Re-signing tools
    /// read this declaration to know a group must be provisioned, even when
    /// they end up granting a different identifier (see header).
    static let literalGroupID = "group.com.maoyue.app"
    static let widgetKind = "MaoyueNowPlayingWidget"

    private static let snapshotFileName = "widget-now-playing.json"
    private static let artworkFileName = "widget-artwork.jpg"
    private static let styleFileName = "widget-poster-style.txt"
    private static let seekCommandFileName = "widget-seek-command.json"
    private static let playbackCommandFileName = "widget-playback-command.json"
    /// Legacy MV still-frame files written by 1.3.4 development
    /// builds (widget MV was dropped before release): clearing
    /// removes the old slots so they never linger in the
    /// container. Nothing writes or reads them any more.
    private static let legacyMVFrameCount = 6

    private static func legacyMVFrameFileName(_ index: Int) -> String {
        "widget-mvframe-\(index).jpg"
    }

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
    private static var cachedContainers: [Bool: URL] = [:]
    private static let containerLock = NSLock()

    static func containerURL(forWriting: Bool) -> URL? {
        containerLock.lock()
        let cached = cachedContainers[forWriting]
        containerLock.unlock()
        if let cached { return cached }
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
                    containerLock.lock(); cachedContainers[forWriting] = url; containerLock.unlock()
                    return url
                } catch { continue }
            } else if FileManager.default.fileExists(
                atPath: url.appendingPathComponent(snapshotFileName).path) {
                containerLock.lock(); cachedContainers[forWriting] = url; containerLock.unlock()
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

    /// Every candidate container this process can write. Re-signing
    /// can grant the app and the widget extension DIFFERENT groups
    /// (or record a remapping only one side sees); writing only to
    /// the first writable candidate left the widget reading a
    /// different, stale container forever — it never followed the
    /// song no matter how often timelines reloaded. Writing the
    /// snapshot to every writable candidate and reading the newest
    /// snapshot among all candidates makes both sides converge.
    static func writableContainerURLs() -> [URL] {
        var urls: [URL] = []
        for groupID in candidateGroupIDs() {
            guard let url = FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: groupID)
            else { continue }
            let probe = url.appendingPathComponent(".widget-write-probe")
            do {
                try FileManager.default.createDirectory(
                    at: url, withIntermediateDirectories: true)
                try Data().write(to: probe, options: .atomic)
                try? FileManager.default.removeItem(at: probe)
                if !urls.contains(url) { urls.append(url) }
            } catch { continue }
        }
        return urls
    }

    static func readableContainerURLs() -> [URL] {
        var urls: [URL] = []
        for groupID in candidateGroupIDs() {
            guard let url = FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: groupID),
                  !urls.contains(url)
            else { continue }
            urls.append(url)
        }
        return urls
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
        let containers = writableContainerURLs()
        guard !containers.isEmpty,
              let data = try? JSONEncoder().encode(snapshot) else { return false }
        var wrote = false
        for container in containers {
            do {
                if let artworkData {
                    try artworkData.write(
                        to: container.appendingPathComponent(artworkFileName),
                        options: .atomic)
                } else if clearArtwork {
                    try? FileManager.default.removeItem(
                        at: container.appendingPathComponent(artworkFileName))
                    // Drop any legacy MV frame files an earlier
                    // build left in the container.
                    for index in 0..<legacyMVFrameCount {
                        try? FileManager.default.removeItem(
                            at: container.appendingPathComponent(
                                legacyMVFrameFileName(index)))
                    }
                }
                try data.write(
                    to: container.appendingPathComponent(snapshotFileName),
                    options: .atomic)
                wrote = true
            } catch { continue }
        }
        return wrote
    }

    /// Writes only the artwork file, leaving the snapshot untouched.
    /// Used when a cover finishes downloading: the snapshot captured
    /// at track change is already stale (lyric/progress), and writing
    /// it back would rewind the widget.
    @discardableResult
    static func writeArtwork(_ data: Data) -> Bool {
        var wrote = false
        for container in writableContainerURLs() {
            if (try? data.write(
                to: container.appendingPathComponent(artworkFileName),
                options: .atomic)) != nil { wrote = true }
        }
        return wrote
    }

    // MARK: - Poster style flag

    /// Big-poster widget style (artwork fills the widget, title and
    /// lyric overlaid), toggled by tapping the widget's cover area.
    /// Stored in the shared container so the extension's intent and
    /// timeline provider agree; defaults to the normal style.
    static var posterStyle: Bool {
        for container in readableContainerURLs() {
            if let text = try? String(
                contentsOf: container.appendingPathComponent(styleFileName),
                encoding: .utf8) {
                return text == "1"
            }
        }
        return false
    }

    @discardableResult
    static func togglePosterStyle() -> Bool {
        let next = !posterStyle
        for container in writableContainerURLs() {
            try? (next ? "1" : "0").write(
                to: container.appendingPathComponent(styleFileName),
                atomically: true, encoding: .utf8)
        }
        return next
    }

    // MARK: - Seek command fallback

    @discardableResult
    static func writeSeekCommand(_ command: WidgetSeekCommand) -> Bool {
        guard let data = try? JSONEncoder().encode(command) else { return false }
        var wrote = false
        for container in writableContainerURLs() {
            if (try? data.write(
                to: container.appendingPathComponent(seekCommandFileName),
                options: .atomic)) != nil { wrote = true }
        }
        if wrote {
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                CFNotificationName(seekCommandNotification as CFString),
                nil, nil, true)
        }
        return wrote
    }

    /// Reads and clears the newest pending seek command. Returns
    /// nil when none is pending or it is older than `maxAge`
    /// (a stale command must never move playback later).
    static func consumeSeekCommand(maxAge: TimeInterval = 15) -> WidgetSeekCommand? {
        var best: WidgetSeekCommand?
        for container in readableContainerURLs() {
            let url = container.appendingPathComponent(seekCommandFileName)
            if let data = try? Data(contentsOf: url),
               let command = try? JSONDecoder().decode(
                   WidgetSeekCommand.self, from: data),
               best == nil || command.issuedAt > best!.issuedAt {
                best = command
            }
            try? FileManager.default.removeItem(at: url)
        }
        guard let best,
              Date().timeIntervalSince(best.issuedAt) <= maxAge else { return nil }
        return best
    }

    @discardableResult
    static func writePlaybackCommand(_ command: WidgetPlaybackCommand) -> Bool {
        guard let data = try? JSONEncoder().encode(command) else { return false }
        var wrote = false
        for container in writableContainerURLs() {
            if (try? data.write(
                to: container.appendingPathComponent(playbackCommandFileName),
                options: .atomic)) != nil { wrote = true }
        }
        if wrote {
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                CFNotificationName(seekCommandNotification as CFString),
                nil, nil, true)
        }
        return wrote
    }

    static func consumePlaybackCommand(maxAge: TimeInterval = 15) -> WidgetPlaybackCommand? {
        var best: WidgetPlaybackCommand?
        for container in readableContainerURLs() {
            let url = container.appendingPathComponent(playbackCommandFileName)
            if let data = try? Data(contentsOf: url),
               let command = try? JSONDecoder().decode(
                   WidgetPlaybackCommand.self, from: data),
               best == nil || command.issuedAt > best!.issuedAt {
                best = command
            }
            try? FileManager.default.removeItem(at: url)
        }
        guard let best,
              Date().timeIntervalSince(best.issuedAt) <= maxAge else { return nil }
        return best
    }

    /// Snapshot + artwork for the widget. Nil when the shared
    /// container is unavailable or nothing has been written yet
    /// (placeholder state).
    static func read() -> (snapshot: WidgetNowPlayingSnapshot,
                           artworkData: Data?)? {
        // Newest snapshot across every candidate container wins;
        // a stale copy in a remapped group must never shadow the
        // container the app is actually writing to.
        var best: (container: URL, snapshot: WidgetNowPlayingSnapshot)?
        for container in readableContainerURLs() {
            guard let data = try? Data(
                    contentsOf: container.appendingPathComponent(snapshotFileName)),
                  let snapshot = try? JSONDecoder().decode(
                      WidgetNowPlayingSnapshot.self, from: data)
            else { continue }
            if best == nil || snapshot.updatedAt > best!.snapshot.updatedAt {
                best = (container, snapshot)
            }
        }
        guard let best else { return nil }
        let artwork = best.snapshot.hasArtwork
            ? try? Data(contentsOf: best.container.appendingPathComponent(artworkFileName))
            : nil
        return (best.snapshot, artwork ?? nil)
    }
}
