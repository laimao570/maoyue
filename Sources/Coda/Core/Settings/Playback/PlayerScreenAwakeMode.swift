// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.

import Foundation

/// When the player page keeps the screen awake, from the
/// player-appearance settings page.
enum PlayerScreenAwakeMode: String, CaseIterable, Identifiable {
    case disabled
    case player
    case lyrics
    case hiddenLyricsInterface

    var id: String { rawValue }

    var title: String {
        switch self {
        case .disabled:
            String(localized: "关闭")
        case .player:
            String(localized: "播放器常亮")
        case .lyrics:
            String(localized: "歌词页常亮")
        case .hiddenLyricsInterface:
            String(localized: "歌词页隐藏 UI 后常亮")
        }
    }
}
