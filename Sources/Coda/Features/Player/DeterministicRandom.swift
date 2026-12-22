// SPDX-License-Identifier: GPL-3.0-only
// Copied from MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
import CoreGraphics

enum DeterministicRandom {
    static func mixed(_ seed: UInt64) -> UInt64 {
        var value = seed
        value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
        value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
        value ^= value >> 31
        return value
    }

    static func unit(_ seed: UInt64) -> CGFloat {
        CGFloat(mixed(seed) % 10_000) / 10_000
    }
}
