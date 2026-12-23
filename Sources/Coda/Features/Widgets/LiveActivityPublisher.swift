// SPDX-License-Identifier: AGPL-3.0-or-later
// App-side Live Activity driver for the Dynamic Island rainbow ring.
//
// Honest limits (verified against Apple docs / DTS guidance):
//  * The system Now Playing island cannot be customised, and the
//    island's outer edge is system-owned — no app can ring the island
//    border itself. This activity draws INSIDE the island regions
//    (expanded / compact / minimal) and on the Lock Screen.
//  * Live Activities cannot run a continuous animation: each data
//    update animates for at most 2 seconds. The progress ring is
//    therefore a relay — every 2 s while playing the app sends the
//    extrapolated playback position plus an advanced `ringDegrees`
//    (marquee phase) and the extension animates the arc between
//    states. The system may throttle or merge updates (Low Power
//    Mode, background limits), in which case the arc steps or pauses
//    instead of flowing; it is never per-frame. The expanded region's
//    timer-interval progress bar is advanced by the system itself.
//  * A Live Activity and the system Now Playing island can coexist;
//    the system decides which occupies the compact island, so ours
//    may appear as the minimal dot while music plays.
//  * Unsigned / re-signed builds: the widget extension only runs if
//    the signing tool keeps it and its entitlements (same caveat as
//    the home/lock-screen widgets).

#if os(iOS)
import ActivityKit
import Foundation

@MainActor
enum LiveActivityPublisher {
    private static var lastSnapshot: WidgetNowPlayingSnapshot?
    private static var ringDegrees: Double = 0
    private static var relayTask: Task<Void, Never>?
    /// Signature + time of the last state actually sent, so the
    /// publish path and the relay cannot send the same ring/lyric/
    /// disc state twice (the system throttles Live Activity
    /// updates; duplicates waste the budget and can make the card
    /// step). Ring, lyric line and disc spin all ride the one
    /// ContentState, so one dedupe covers all three.
    private static var lastSentSignature: String?
    private static var lastSentAt: Date?

    private static var enabled: Bool {
        let rainbow = UserDefaults.standard.object(
            forKey: "settings.liveActivityRainbowEnabled") as? Bool ?? true
        // Black-card-only mode must keep the card even if the rainbow
        // ring toggle is off — otherwise the lock screen shows nothing.
        let blackCardOnly = UserDefaults.standard.object(
            forKey: "settings.lockScreenBlackCardOnlyEnabled") as? Bool ?? false
        return rainbow || blackCardOnly
    }

    static func publish(snapshot: WidgetNowPlayingSnapshot) {
        guard #available(iOS 16.1, *) else { return }
        guard enabled, snapshot.hasTrack else {
            stop()
            return
        }
        if lastSnapshot?.trackID != snapshot.trackID {
            ringDegrees = 0
        }
        // Duplicate publish (play-state didSet + scrobble start +
        // relay refill all publish): same track/state/lyric with
        // progress where extrapolation expects it, and no new
        // upcoming lines, changes nothing — skip the upsert and
        // do not restart (and thereby delay) the relay.
        if let last = lastSnapshot, last.trackID == snapshot.trackID,
           last.isPlaying == snapshot.isPlaying,
           last.lyricLine == snapshot.lyricLine,
           last.title == snapshot.title, last.artist == snapshot.artist,
           last.upcomingLyrics.count == snapshot.upcomingLyrics.count,
           last.upcomingLyrics.first?.date == snapshot.upcomingLyrics.first?.date {
            var expected = last.progress
            if last.isPlaying {
                expected += Date().timeIntervalSince(last.updatedAt)
            }
            if abs(snapshot.progress - expected) <= 1.5 {
                lastSnapshot = snapshot
                return
            }
        }
        lastSnapshot = snapshot
        Task { @MainActor in await upsert(snapshot: snapshot) }
        restartRelay()
    }

    static func stop() {
        relayTask?.cancel()
        relayTask = nil
        lastSnapshot = nil
        lastSentSignature = nil
        lastSentAt = nil
        guard #available(iOS 16.1, *) else { return }
        Task { @MainActor in
            for activity in Activity<MaoyueActivityAttributes>.activities {
                await end(activity)
            }
        }
    }

    // MARK: - Relay

    /// Relays progress every 4 s (halved: the expanded bar is system-driven)
    /// while playing: extrapolated position + marquee phase. Lyric lines
    /// ride the same relay: wake at whichever comes first, the 4 s tick
    /// or the next pre-scheduled lyric line, and only send an update
    /// when the line actually changes or the tick is due — the system
    /// throttles Live Activity updates, so per-word lyrics are out and
    /// a line can land a second or two late. Paused playback sends one
    /// final static state with the frozen position.
    @available(iOS 16.1, *)
    private static func restartRelay() {
        relayTask?.cancel()
        guard let snapshot = lastSnapshot, snapshot.isPlaying else { return }
        relayTask = Task { @MainActor in
            var nextTick = Date().addingTimeInterval(4)
            while !Task.isCancelled {
                guard let current = lastSnapshot,
                      current.isPlaying, enabled else { return }
                let now = Date()
                let nextLyric = current.upcomingLyrics.first { $0.date > now }
                let wake = min(nextTick, nextLyric?.date ?? nextTick)
                let delay = max(wake.timeIntervalSince(now), 0.05)
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, var latest = lastSnapshot,
                      latest.isPlaying, enabled else { return }
                let tickDue = Date() >= nextTick
                // Advance through every lyric line that came due.
                var lyricChanged = false
                while let due = latest.upcomingLyrics.first,
                      due.date <= Date() {
                    latest.lyricLine = due.text
                    latest.nextLyricLine = due.nextText
                    latest.upcomingLyrics.removeFirst()
                    lyricChanged = true
                }
                if lyricChanged { lastSnapshot = latest }
                guard tickDue || lyricChanged else { continue }
                if tickDue {
                    nextTick = Date().addingTimeInterval(4)
                    ringDegrees = (ringDegrees + 120)
                        .truncatingRemainder(dividingBy: 360)
                }
                await upsert(snapshot: latest)
                // Pre-scheduled lines exhausted mid-song: ask the app
                // for a fresh snapshot (more lines) instead of letting
                // the lyric freeze. Republishing restarts this relay.
                if latest.upcomingLyrics.isEmpty {
                    WidgetPublisher.publish(player: PlayerService.shared)
                    return
                }
            }
        }
    }

    // MARK: - ActivityKit plumbing

    @available(iOS 16.1, *)
    private static func state(
        for snapshot: WidgetNowPlayingSnapshot
    ) -> MaoyueActivityAttributes.ContentState {
        let now = Date()
        var position = snapshot.progress
        if snapshot.isPlaying {
            position += now.timeIntervalSince(snapshot.updatedAt)
        }
        if snapshot.duration > 0 {
            position = min(max(position, 0), snapshot.duration)
        }
        return MaoyueActivityAttributes.ContentState(
            title: snapshot.title ?? "",
            artist: snapshot.artist ?? "",
            isPlaying: snapshot.isPlaying,
            ringDegrees: ringDegrees,
            progress: position,
            duration: snapshot.duration,
            updatedAt: now,
            lyricLine: snapshot.lyricLine,
            discSpinEnabled: UserDefaults.standard.object(
                forKey: "settings.coverDiscSpinEnabled") as? Bool ?? true
        )
    }

    @available(iOS 16.1, *)
    private static func upsert(snapshot: WidgetNowPlayingSnapshot) async {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let newState = state(for: snapshot)
        // One merged update for ring + lyric + disc; an identical
        // state sent again within a second (publish racing the
        // relay tick) is dropped.
        let signature = "\(snapshot.trackID ?? 0)|\(newState.isPlaying)|"
            + "\(newState.ringDegrees)|\(newState.lyricLine ?? "")|"
            + "\(newState.discSpinEnabled)|\(Int(newState.progress))"
        if signature == lastSentSignature,
           let lastSentAt, Date().timeIntervalSince(lastSentAt) < 1 {
            return
        }
        lastSentSignature = signature
        lastSentAt = Date()
        let trackID = snapshot.trackID ?? 0
        if let activity = Activity<MaoyueActivityAttributes>.activities
            .first(where: { $0.attributes.trackID == trackID }) {
            await update(activity, with: newState)
            return
        }
        // Track changed: end the old song's activity, start a fresh one.
        for activity in Activity<MaoyueActivityAttributes>.activities {
            await end(activity)
        }
        let attributes = MaoyueActivityAttributes(trackID: trackID)
        do {
            if #available(iOS 16.2, *) {
                _ = try Activity.request(
                    attributes: attributes,
                    content: ActivityContent(
                        state: newState,
                        staleDate: Date().addingTimeInterval(60 * 30)),
                    pushType: nil)
            } else {
                _ = try Activity.request(
                    attributes: attributes,
                    contentState: newState,
                    pushType: nil)
            }
        } catch {
            // Activities disabled / quota / signing stripped the
            // extension: degrade silently, playback is unaffected.
        }
    }

    @available(iOS 16.1, *)
    private static func update(
        _ activity: Activity<MaoyueActivityAttributes>,
        with newState: MaoyueActivityAttributes.ContentState
    ) async {
        if #available(iOS 16.2, *) {
            await activity.update(ActivityContent(
                state: newState,
                staleDate: Date().addingTimeInterval(60 * 30)))
        } else {
            await activity.update(using: newState)
        }
    }

    @available(iOS 16.1, *)
    private static func end(
        _ activity: Activity<MaoyueActivityAttributes>
    ) async {
        if #available(iOS 16.2, *) {
            await activity.end(nil, dismissalPolicy: .immediate)
        } else {
            await activity.end(
                using: activity.contentState, dismissalPolicy: .immediate)
        }
    }
}
#endif
