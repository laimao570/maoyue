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

#if os(iOS)
import AppIntents
import Foundation

@available(iOS 17.0, *)
public struct MaoyueToggleWidgetStyleIntent: AppIntent {
    public static var title: LocalizedStringResource = "切换小组件大海报样式"
    public static var isDiscoverable: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        WidgetSharedStore.togglePosterStyle()
        return .result()
    }
}
#endif
