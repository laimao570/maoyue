// SPDX-License-Identifier: AGPL-3.0-or-later
// Interactive-widget cover tap: tapping the cover area of the
// home-screen widget toggles between the normal style and the
// big-poster style (artwork filling the whole widget, title/lyric
// overlaid); tapping again switches back, taps outside the cover
// keep opening the app. WidgetKit has no swipe gestures, so a tap
// via App Intent is the mechanism (iOS 17+; iOS 16 widgets stay
// static and a tap opens the app).
//
// This file is compiled into BOTH CodaCore (main app) and the
// MaoyueWidgets extension (see ios/project.yml), so it must not
// reference app-only types. Plain `AppIntent` perform() runs in the
// widget extension process: it flips the style flag in the App
// Group container and the system reloads the timeline when
// perform() returns — no app launch needed.
//
// The seek intent instead conforms to `AudioPlaybackIntent`, so
// the system runs its perform() in the APP process (launching it
// in the background if needed) without opening the UI. It still
// cannot name app-only types at compile time, so the app
// registers a handler closure (`WidgetSeekBridge`) that perform()
// calls when present; on a cold launch where the player is not
// up yet, perform() falls back to a shared-container command the
// app consumes on its next widget publish.

#if os(iOS)
import AppIntents
import Foundation
import WidgetKit

@available(iOS 17.0, *)
public struct MaoyueToggleWidgetStyleIntent: AppIntent {
    public static var title: LocalizedStringResource = "切换小组件大海报样式"
    public static var isDiscoverable: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        WidgetSharedStore.togglePosterStyle()
        // Explicit reload: do not rely on the system's
        // post-intent refresh alone — with a pre-scheduled
        // 2s-step timeline the toggle otherwise waited for
        // the next entry flip and looked unresponsive.
        WidgetCenter.shared.reloadTimelines(
            ofKind: WidgetSharedStore.widgetKind)
        return .result()
    }
}

/// App-side seek handler registered by the player (see
/// WidgetPublisher). Only ever set in the app process; the widget
/// extension process always sees nil and uses the command file.
@available(iOS 17.0, *)
public enum WidgetSeekBridge {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: (@MainActor (Double, Int?) -> Void)?
    private nonisolated(unsafe) static var playbackHandler: (@MainActor (String) -> Void)?

    public static func register(
        _ handler: @escaping @MainActor (Double, Int?) -> Void
    ) {
        lock.lock(); defer { lock.unlock() }
        self.handler = handler
    }

    static var current: (@MainActor (Double, Int?) -> Void)? {
        lock.lock(); defer { lock.unlock() }
        return handler
    }

    public static func registerPlayback(
        _ handler: @escaping @MainActor (String) -> Void
    ) {
        lock.lock(); defer { lock.unlock() }
        playbackHandler = handler
    }

    static var currentPlayback: (@MainActor (String) -> Void)? {
        lock.lock(); defer { lock.unlock() }
        return playbackHandler
    }
}

/// Tap-to-seek from the medium （大号） widget's progress bar.
/// WidgetKit has no drag/slider interaction — only buttons — so
/// the bar is a row of tappable segments, each carrying its
/// center fraction. Tapping a segment seeks there; the rest of
/// the medium widget keeps opening the app, and it never toggles
/// the big-poster style (that stays on the small widget's cover).
@available(iOS 17.0, *)
public struct MaoyueWidgetSeekIntent: AudioPlaybackIntent {
    public static var title: LocalizedStringResource = "小组件进度条跳转"
    public static var isDiscoverable: Bool = false

    @Parameter(title: "进度")
    public var fraction: Double

    @Parameter(title: "歌曲")
    public var trackID: Int?

    public init() {
        fraction = 0
        trackID = nil
    }

    public init(fraction: Double, trackID: Int?) {
        self.fraction = fraction
        self.trackID = trackID
    }

    public func perform() async throws -> some IntentResult {
        let target = min(max(fraction, 0), 1)
        if let handler = WidgetSeekBridge.current {
            await handler(target, trackID)
        } else {
            // Cold launch: the player has not registered yet.
            // Leave a short-lived command the app consumes (and
            // validates against the current track) on its next
            // widget publish; the Darwin post covers an app that
            // is running but has not published since launch.
            WidgetSharedStore.writeSeekCommand(WidgetSeekCommand(
                fraction: target, trackID: trackID, issuedAt: Date()))
        }
        return .result()
    }
}

/// Invisible tap zones on the medium （大号） widget: left side
/// previous track, center play/pause, right side next track —
/// no icons, the cover/lyrics stay clean. The zones cover only
/// the area above the seek bar so progress taps still seek.
/// Same `AudioPlaybackIntent` app-process execution and
/// cold-launch command-file fallback as the seek intent.
@available(iOS 17.0, *)
public struct MaoyueWidgetPlaybackIntent: AudioPlaybackIntent {
    public static var title: LocalizedStringResource = "小组件播放控制"
    public static var isDiscoverable: Bool = false

    /// "previous" | "toggle" | "next"
    @Parameter(title: "操作")
    public var action: String

    public init() { action = "toggle" }
    public init(action: String) { self.action = action }

    public func perform() async throws -> some IntentResult {
        if let handler = WidgetSeekBridge.currentPlayback {
            await handler(action)
        } else {
            WidgetSharedStore.writePlaybackCommand(WidgetPlaybackCommand(
                action: action, issuedAt: Date()))
        }
        return .result()
    }
}
#endif
