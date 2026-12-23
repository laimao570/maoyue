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

    private static var enabled: Bool {
        UserDefaults.standard.object(
            forKey: "settings.liveActivityRainbowEnabled") as? Bool ?? true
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
        lastSnapshot = snapshot
        Task { @MainActor in await upsert(snapshot: snapshot) }
        restartRelay()
    }

    static func stop() {
        relayTask?.cancel()
        relayTask = nil
        lastSnapshot = nil
        guard #available(iOS 16.1, *) else { return }
        Task { @MainActor in
            for activity in Activity<MaoyueActivityAttributes>.activities {
                await end(activity)
            }
        }
    }

    // MARK: - Relay

    /// Relays progress every 4 s (halved: the expanded bar is system-driven)
    /// while playing: extrapolated position + marquee phase. Paused
    /// playback sends one final static state with the frozen position.
    @available(iOS 16.1, *)
    private static func restartRelay() {
        relayTask?.cancel()
        guard let snapshot = lastSnapshot, snapshot.isPlaying else { return }
        relayTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled, let current = lastSnapshot,
                      current.isPlaying, enabled else { return }
                ringDegrees = (ringDegrees + 120)
                    .truncatingRemainder(dividingBy: 360)
                await upsert(snapshot: current)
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
            updatedAt: now
        )
    }

    @available(iOS 16.1, *)
    private static func upsert(snapshot: WidgetNowPlayingSnapshot) async {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let newState = state(for: snapshot)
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
