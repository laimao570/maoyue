// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
// Written from MeloX's math, NOT a call into Heartbeat's
// AutoMixFadeCurve: the two are not the same set. For .smooth and .linear
// they agree, but for .equalPower MeloX smoothsteps the progress first
// (smoothed = t²(3−2t), then cos/smoothed·π/2, sin/smoothed·π/2), while
// Heartbeat's AutoMixFadeCurve.outgoingGain/incomingGain apply cos/sin
// directly to the raw progress. MeloX's version is kept here so the
// scorer's overlap trial listen and the player's fade agree with MeloX.

import Foundation

nonisolated enum AutoMixFadeEnvelope {
    static func gains(
        at rawProgress: Double,
        curve: AutoMixFadeCurve
    ) -> (outgoing: Float, incoming: Float) {
        let progress = min(max(rawProgress, 0), 1)
        switch curve {
        case .equalPower:
            let smoothed =
                progress * progress * (3 - 2 * progress)
            return (
                Float(cos(smoothed * .pi / 2)),
                Float(sin(smoothed * .pi / 2))
            )
        case .smooth:
            let smoothed =
                progress * progress * (3 - 2 * progress)
            return (
                Float(1 - smoothed),
                Float(smoothed)
            )
        case .linear:
            return (
                Float(1 - progress),
                Float(progress)
            )
        }
    }
}
