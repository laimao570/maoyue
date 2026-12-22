// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
// Copied verbatim: the bass swap runs over progress 0.24–0.76
// (smoothstep of (progress − 0.24) / 0.52), outgoing mid/high exit from
// 0.5 onward, incoming mid/high enter over the first 0.48, with −12 dB low,
// −3.5/−1.5 dB outgoing mid/high and −2.5/−1 dB incoming mid/high.

import Foundation

nonisolated enum AutoMixEqualizerEnvelope {
    static func adjustments(
        at rawProgress: Double
    ) -> (
        outgoing: (
            low: Float,
            mid: Float,
            high: Float
        ),
        incoming: (
            low: Float,
            mid: Float,
            high: Float
        )
    ) {
        let progress =
            min(max(rawProgress, 0), 1)
        let bassSwap = smoothstep(
            (progress - 0.24) / 0.52
        )
        let outgoingExit = smoothstep(
            (progress - 0.5) / 0.5
        )
        let incomingEntry = smoothstep(
            progress / 0.48
        )

        return (
            outgoing: (
                low: Float(-12 * bassSwap),
                mid: Float(-3.5 * outgoingExit),
                high: Float(-1.5 * outgoingExit)
            ),
            incoming: (
                low:
                    Float(
                        -12
                            * (1 - bassSwap)
                    ),
                mid:
                    Float(
                        -2.5
                            * (1 - incomingEntry)
                    ),
                high:
                    Float(
                        -1
                            * (1 - incomingEntry)
                    )
            )
        )
    }

    private static func smoothstep(
        _ rawValue: Double
    ) -> Double {
        let value = min(max(rawValue, 0), 1)
        return value * value * (3 - 2 * value)
    }
}
