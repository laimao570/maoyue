// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
// MeloX's version is an `@Observable` macro class; this one is an
// `ObservableObject` for the iOS 16 deployment target. Keys, defaults
// and ranges are the same.

import Foundation

/// Fullscreen skyline lyrics preferences, owned by `SettingsManager`.
final class SkylineLyricsPreferences: ObservableObject {
    private enum Key {
        static let keepsScreenAwake = "skylineKeepsScreenAwake"
        static let currentLyricFontSize = "skylineCurrentLyricFontSize"
        static let currentLyricMaximumScale = "skylineCurrentLyricMaximumScale"
        static let nextLyricFontSize = "skylineNextLyricFontSize"
        static let currentLyricsSpacing = "skylineCurrentLyricsSpacing"
        static let currentLyricsWidth = "skylineCurrentLyricsWidth"
        static let nextLyricOpacity = "skylineNextLyricOpacity"
        static let ambientFontSize = "skylineAmbientFontSize"
        static let ambientMaximumCharacters = "skylineAmbientMaximumCharacters"
        static let ambientMaximumVisibleTexts = "skylineAmbientMaximumVisibleTexts"
        static let ambientOpacity = "skylineAmbientOpacity"
        static let ambientBlur = "skylineAmbientBlur"
        static let ambientMaximumTilt = "skylineAmbientMaximumTilt"
        static let ambientDrift = "skylineAmbientDrift"
    }

    private enum Default {
        static let keepsScreenAwake = true
        static let currentLyricFontSize = 54.0
        static let currentLyricMaximumScale = 1.10
        static let nextLyricFontSize = 24.0
        static let currentLyricsSpacing = 14.0
        static let currentLyricsWidth = 0.64
        static let nextLyricOpacity = 0.48
        static let ambientFontSize = 44.0
        static let ambientMaximumCharacters = 4
        static let ambientMaximumVisibleTexts = 16
        static let ambientOpacity = 1.0
        static let ambientBlur = 1.0
        static let ambientMaximumTilt = 8.0
        static let ambientDrift = 1.0
    }

    @Published var keepsScreenAwake: Bool {
        didSet { UserDefaults.standard.set(keepsScreenAwake, forKey: Key.keepsScreenAwake) }
    }

    @Published var currentLyricFontSize: Double {
        didSet { UserDefaults.standard.set(currentLyricFontSize, forKey: Key.currentLyricFontSize) }
    }

    @Published var currentLyricMaximumScale: Double {
        didSet { UserDefaults.standard.set(currentLyricMaximumScale, forKey: Key.currentLyricMaximumScale) }
    }

    @Published var nextLyricFontSize: Double {
        didSet { UserDefaults.standard.set(nextLyricFontSize, forKey: Key.nextLyricFontSize) }
    }

    @Published var currentLyricsSpacing: Double {
        didSet { UserDefaults.standard.set(currentLyricsSpacing, forKey: Key.currentLyricsSpacing) }
    }

    @Published var currentLyricsWidth: Double {
        didSet { UserDefaults.standard.set(currentLyricsWidth, forKey: Key.currentLyricsWidth) }
    }

    @Published var nextLyricOpacity: Double {
        didSet { UserDefaults.standard.set(nextLyricOpacity, forKey: Key.nextLyricOpacity) }
    }

    @Published var ambientFontSize: Double {
        didSet { UserDefaults.standard.set(ambientFontSize, forKey: Key.ambientFontSize) }
    }

    @Published var ambientMaximumCharacters: Int {
        didSet { UserDefaults.standard.set(ambientMaximumCharacters, forKey: Key.ambientMaximumCharacters) }
    }

    @Published var ambientMaximumVisibleTexts: Int {
        didSet { UserDefaults.standard.set(ambientMaximumVisibleTexts, forKey: Key.ambientMaximumVisibleTexts) }
    }

    @Published var ambientOpacity: Double {
        didSet { UserDefaults.standard.set(ambientOpacity, forKey: Key.ambientOpacity) }
    }

    @Published var ambientBlur: Double {
        didSet { UserDefaults.standard.set(ambientBlur, forKey: Key.ambientBlur) }
    }

    @Published var ambientMaximumTilt: Double {
        didSet { UserDefaults.standard.set(ambientMaximumTilt, forKey: Key.ambientMaximumTilt) }
    }

    @Published var ambientDrift: Double {
        didSet { UserDefaults.standard.set(ambientDrift, forKey: Key.ambientDrift) }
    }

    init() {
        let defaults = UserDefaults.standard
        keepsScreenAwake = defaults.object(forKey: Key.keepsScreenAwake) as? Bool
            ?? Default.keepsScreenAwake
        currentLyricFontSize = defaults.object(forKey: Key.currentLyricFontSize) as? Double
            ?? Default.currentLyricFontSize
        currentLyricMaximumScale = min(
            max(
                defaults.object(forKey: Key.currentLyricMaximumScale) as? Double
                    ?? Default.currentLyricMaximumScale,
                1
            ),
            1.2
        )
        nextLyricFontSize = defaults.object(forKey: Key.nextLyricFontSize) as? Double
            ?? Default.nextLyricFontSize
        currentLyricsSpacing = defaults.object(forKey: Key.currentLyricsSpacing) as? Double
            ?? Default.currentLyricsSpacing
        currentLyricsWidth = defaults.object(forKey: Key.currentLyricsWidth) as? Double
            ?? Default.currentLyricsWidth
        nextLyricOpacity = defaults.object(forKey: Key.nextLyricOpacity) as? Double
            ?? Default.nextLyricOpacity
        ambientFontSize = defaults.object(forKey: Key.ambientFontSize) as? Double
            ?? Default.ambientFontSize
        ambientMaximumCharacters = min(
            max(
                defaults.object(forKey: Key.ambientMaximumCharacters) as? Int
                    ?? Default.ambientMaximumCharacters,
                1
            ),
            4
        )
        ambientMaximumVisibleTexts = min(
            max(
                defaults.object(forKey: Key.ambientMaximumVisibleTexts) as? Int
                    ?? Default.ambientMaximumVisibleTexts,
                4
            ),
            24
        )
        ambientOpacity = defaults.object(forKey: Key.ambientOpacity) as? Double
            ?? Default.ambientOpacity
        ambientBlur = defaults.object(forKey: Key.ambientBlur) as? Double
            ?? Default.ambientBlur
        ambientMaximumTilt = defaults.object(forKey: Key.ambientMaximumTilt) as? Double
            ?? Default.ambientMaximumTilt
        ambientDrift = defaults.object(forKey: Key.ambientDrift) as? Double
            ?? Default.ambientDrift
    }

    func reset() {
        keepsScreenAwake = Default.keepsScreenAwake
        currentLyricFontSize = Default.currentLyricFontSize
        currentLyricMaximumScale = Default.currentLyricMaximumScale
        nextLyricFontSize = Default.nextLyricFontSize
        currentLyricsSpacing = Default.currentLyricsSpacing
        currentLyricsWidth = Default.currentLyricsWidth
        nextLyricOpacity = Default.nextLyricOpacity
        ambientFontSize = Default.ambientFontSize
        ambientMaximumCharacters = Default.ambientMaximumCharacters
        ambientMaximumVisibleTexts = Default.ambientMaximumVisibleTexts
        ambientOpacity = Default.ambientOpacity
        ambientBlur = Default.ambientBlur
        ambientMaximumTilt = Default.ambientMaximumTilt
        ambientDrift = Default.ambientDrift
    }
}
