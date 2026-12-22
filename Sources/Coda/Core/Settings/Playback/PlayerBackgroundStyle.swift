// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.

import Foundation

/// Player background style, from the player-appearance settings page.
enum PlayerBackgroundStyle: String, CaseIterable, Identifiable {
    case flowingLight
    case blurredArtwork

    var id: String { rawValue }

    var title: String {
        switch self {
        case .flowingLight:
            String(localized: "流动光影")
        case .blurredArtwork:
            String(localized: "模糊封面")
        }
    }
}
