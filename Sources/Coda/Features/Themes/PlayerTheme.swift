// SPDX-License-Identifier: AGPL-3.0-or-later
// Player colour themes and skins for Meowlody, designed in-house.
// The idea of offering switchable player skins / accent themes /
// alternate app icons is a common music-player feature; every colour,
// layout and line of code here is original to this project.

import SwiftUI

/// UserDefaults keys for the player-appearance choices. Read through
/// `@AppStorage` at each call site so the player page, the settings
/// page and the artwork views all observe the same persisted value
/// without widening `SettingsManager`.
enum PlayerAppearanceKeys {
    static let colorTheme = "settings.playerColorTheme"
    static let playerSkin = "settings.playerSkin"
    static let appIcon = "settings.appIconOption"
}

/// A switchable accent palette for the player page. The theme tints
/// the player's controls (transport, liked star, quality badge,
/// volume bar, bottom entries; the eleven progress styles keep
/// their own material colours) and washes a soft gradient over
/// the artwork backdrop; it never
/// replaces the artwork-driven background itself, so the flowing
/// light / blurred artwork styles keep working underneath.
enum PlayerColorTheme: String, CaseIterable, Identifiable {
    case classicBlue
    case coralRed
    case deepTeal
    case violet
    case amberGold
    case rosePink
    case monochrome

    var id: String { rawValue }

    var title: String {
        switch self {
        case .classicBlue: String(localized: "Meowlody 蓝")
        case .coralRed: String(localized: "珊瑚红")
        case .deepTeal: String(localized: "深海青")
        case .violet: String(localized: "紫罗兰")
        case .amberGold: String(localized: "琥珀金")
        case .rosePink: String(localized: "玫瑰粉")
        case .monochrome: String(localized: "曜石白")
        }
    }

    /// Primary accent: progress fill, active states, control tint.
    var accent: Color {
        switch self {
        case .classicBlue: Color(red: 0.102, green: 0.431, blue: 0.878) // #1A6EE0, the app-icon blue
        case .coralRed: Color(red: 0.925, green: 0.286, blue: 0.286) // #EC4949
        case .deepTeal: Color(red: 0.055, green: 0.624, blue: 0.541) // #0E9F8A
        case .violet: Color(red: 0.486, green: 0.361, blue: 1.0) // #7C5CFF
        case .amberGold: Color(red: 0.910, green: 0.627, blue: 0.125) // #E8A020
        case .rosePink: Color(red: 0.910, green: 0.365, blue: 0.620) // #E85D9E
        case .monochrome: Color(red: 0.949, green: 0.949, blue: 0.961) // #F2F2F5
        }
    }

    /// Companion colour for gradients and secondary highlights.
    var secondary: Color {
        switch self {
        case .classicBlue: Color(red: 0.302, green: 0.639, blue: 1.0) // #4DA3FF
        case .coralRed: Color(red: 1.0, green: 0.541, blue: 0.361) // #FF8A5C
        case .deepTeal: Color(red: 0.220, green: 0.839, blue: 0.769) // #38D6C4
        case .violet: Color(red: 0.694, green: 0.549, blue: 1.0) // #B18CFF
        case .amberGold: Color(red: 1.0, green: 0.788, blue: 0.361) // #FFC95C
        case .rosePink: Color(red: 1.0, green: 0.620, blue: 0.769) // #FF9EC4
        case .monochrome: Color(red: 0.604, green: 0.604, blue: 0.639) // #9A9AA3
        }
    }

    /// Darker companion for gradients / pressed states, app-wide.
    var deep: Color {
        switch self {
        case .classicBlue: Color(red: 0.055, green: 0.322, blue: 0.702) // #0E52B3
        case .coralRed: Color(red: 0.780, green: 0.165, blue: 0.180)
        case .deepTeal: Color(red: 0.024, green: 0.431, blue: 0.380)
        case .violet: Color(red: 0.341, green: 0.208, blue: 0.851)
        case .amberGold: Color(red: 0.761, green: 0.459, blue: 0.047)
        case .rosePink: Color(red: 0.780, green: 0.243, blue: 0.478)
        case .monochrome: Color(red: 0.200, green: 0.200, blue: 0.235)
        }
    }

    /// Currently selected theme, read from the same persisted key the
    /// settings picker writes. The app root observes that key via
    /// `@AppStorage`, so switching re-renders the whole tree and every
    /// `Theme.accent` call site picks the new colour up at once.
    /// Fixed since the colour picker was removed from settings
    /// (2026-12-30): a previously stored red/orange choice must not
    /// stick around with no way to change it back.
    static var current: PlayerColorTheme { .classicBlue }

    /// Accent as used on light settings surfaces. 曜石白's accent
    /// is near-white for the dark player page and would vanish as
    /// settings text/borders, so settings use a graphite instead.
    var settingsAccent: Color {
        self == .monochrome
            ? Color(red: 0.32, green: 0.32, blue: 0.36) : accent
    }

    var gradient: LinearGradient {
        LinearGradient(
            colors: [accent, secondary],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    /// Barely-there wash over the player backdrop. Weakened
    /// 2026-12-30 (phase 1): the blurred artwork / flowing light
    /// underneath carries the colour now, so the diagonal tint only
    /// nudges the top corner instead of flattening the backdrop.
    var backdropWash: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: accent.opacity(0.10), location: 0),
                .init(color: secondary.opacity(0.05), location: 0.45),
                .init(color: .clear, location: 0.70),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

/// Layout variant for the artwork on the player page. Skins only
/// re-frame the existing artwork view (still image, dynamic cover,
/// official motion or lyric cover, whichever is active); they never swap
/// the cover source, so the cover priority chain is untouched.
enum PlayerSkin: String, CaseIterable, Identifiable {
    /// The original large rounded-square cover, unchanged.
    case classic
    /// Spinning vinyl disc with the cover as its label and a tonearm.
    case vinyl
    /// Cover mounted on a raised card with a theme-tinted border.
    case card
    /// Phase 4: borderless cover bleeding to the top/side edges,
    /// its foot fading into the backdrop (no hard bottom edge).
    case immersive
    /// Phase 4: transparent acrylic CD jewel case — spine strip,
    /// bevelled rim and a diagonal reflection over the cover.
    case cdJewel

    var id: String { rawValue }

    var title: String {
        switch self {
        case .classic: String(localized: "经典大封面")
        case .vinyl: String(localized: "唱机黑胶")
        case .card: String(localized: "卡片")
        case .immersive: String(localized: "沉浸海报")
        case .cdJewel: String(localized: "CD 盒")
        }
    }

    var subtitle: String {
        switch self {
        case .classic: String(localized: "大尺寸圆角封面")
        case .vinyl: String(localized: "播放时唱片旋转，唱臂落下")
        case .card: String(localized: "封面装裱在冷调卡片里")
        case .immersive: String(localized: "封面贴边铺满，下方渐隐融进背景")
        case .cdJewel: String(localized: "透明亚克力盒，带盒脊与反光边")
        }
    }
}

extension PlayerColorTheme {
    /// Alternate app-icon asset name for this theme; nil = primary icon
    /// (Meowlody 蓝 #1A6EE0). Assets live in the iOS asset catalog as
    /// `AppIcon<Name>.appiconset`, same glyph, theme-coloured ground.
    var alternateIconName: String? {
        switch self {
        case .classicBlue: nil
        case .coralRed: "AppIconCoralRed"
        case .deepTeal: "AppIconDeepTeal"
        case .violet: "AppIconViolet"
        case .amberGold: "AppIconAmberGold"
        case .rosePink: "AppIconRosePink"
        case .monochrome: "AppIconMonochrome"
        }
    }
}
