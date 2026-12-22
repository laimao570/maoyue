// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX a41ea0e1 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
// MeloX's version also owns a 3-band EQ for its smart-mix envelopes; this
// one keeps the 10-band user equalizer and restores that 3-band EQ
// (low/mid/high at 120/1500/7000 Hz) for the AutoMix transition envelope.
// The 3-band node sits after the 10-band node in the chain and is purely
// additive: with all three gains at 0 it is flat, so with no smart
// transition running the sound is exactly the 10-band output.

#if os(iOS) || CODA_STREAMING_TESTS
import AVFoundation

/// The 10-band graphic equalizer, as a pair of `AVAudioUnitEQ` nodes attached
/// to the playback deck's `AudioPlayer`.
///
/// The nodes are created fresh on every `attach(to:)` because the deck builds
/// a new player for each track; `update(configuration:)` then moves the live
/// gains without rebuilding anything, so dragging a slider changes the sound
/// of the song that is already playing.
@MainActor
final class AudioEqualizerProcessor {
    private var configuration: AudioEqualizerConfiguration
    private var equalizer: AVAudioUnitEQ?
    // 智能混音恢复的 3 段 EQ：过渡包络用的低/中/高增益节点（MeloX 的
    // setAutoMixGains 目标）。全 0 时是平直的，不改变 10 段 EQ 的声音。
    private var autoMixEqualizer: AVAudioUnitEQ?

    init(configuration: AudioEqualizerConfiguration) {
        self.configuration = configuration
    }

    func attach(to player: AudioPlayer) {
        let equalizer = AVAudioUnitEQ(numberOfBands: AudioEqualizerBand.count)
        // 智能混音恢复的 3 段 EQ：和 10 段节点一起挂上，频点与 MeloX 一致。
        let autoMixEqualizer = AVAudioUnitEQ(numberOfBands: 3)
        self.equalizer = equalizer
        self.autoMixEqualizer = autoMixEqualizer
        for (band, frequency) in zip(equalizer.bands, AudioEqualizerBand.allCases) {
            band.filterType = .parametric
            band.frequency = Float(frequency.centerFrequency)
            band.bandwidth = 1.4
            band.bypass = false
        }
        for (band, frequency) in zip(autoMixEqualizer.bands, [120.0, 1_500, 7_000]) {
            band.filterType = .parametric
            band.frequency = Float(frequency)
            band.bandwidth = 1.4
            band.bypass = false
        }
        update(configuration: configuration)
        player.attach(nodes: [equalizer, autoMixEqualizer])
    }

    func update(configuration: AudioEqualizerConfiguration) {
        self.configuration = configuration
        equalizer?.bypass = !configuration.isEnabled
        equalizer?.globalGain = Float(configuration.preamp)
        if let equalizer {
            for (band, gain) in zip(equalizer.bands, configuration.bandGains) {
                band.gain = Float(gain)
            }
        }
    }

    /// 智能混音恢复的 3 段 EQ：设置过渡包络的低/中/高增益（dB）。无过渡
    /// 时调用方传全 0；新节点建出来默认就是全 0，所以不跑过渡时声音不变。
    func setAutoMixGains(low: Float, mid: Float, high: Float) {
        guard let autoMixEqualizer else { return }
        for (band, gain) in zip(autoMixEqualizer.bands, [low, mid, high]) { band.gain = gain }
    }
}
#endif
