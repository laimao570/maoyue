// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Chorus position for the player-page progress marker (1.1.7).
/// No platform structure data is available in the lyric payloads,
/// so this is a lyric-repetition heuristic: the chorus is the
/// longest block of lines that repeats later in the song, and the
/// marker sits at that block's first occurrence. When no block of
/// at least two lines repeats, there is no marker — never guess.
enum ChorusDetector {
    static func chorusStart(lines: [LyricLine], duration: TimeInterval) -> TimeInterval? {
        let texts = lines.map {
            LyricsMatching.normalized($0.text)
        }
        let usable = texts.indices.filter { texts[$0].count >= 4 }
        guard usable.count >= 8, duration > 30 else { return nil }

        // Count repeated adjacent pairs; a chorus block shows up as
        // a run of pairs that all occur again later.
        var pairOccurrences: [String: [Int]] = [:]
        for index in 0..<(texts.count - 1)
        where texts[index].count >= 4 && texts[index + 1].count >= 4 {
            pairOccurrences[texts[index] + "\u{1}" + texts[index + 1],
                            default: []].append(index)
        }
        var bestStart: Int?
        var bestLength = 0
        for (_, occurrences) in pairOccurrences where occurrences.count >= 2 {
            let start = occurrences[0]
            // Extend while following pairs also repeat.
            var length = 2
            while start + length < texts.count - 1 {
                let key = texts[start + length - 1] + "\u{1}" + texts[start + length]
                guard (pairOccurrences[key]?.count ?? 0) >= 2 else { break }
                length += 1
            }
            // Prefer the longest block; ties go to the earlier one
            // that is not in the opening seconds (intro hooks).
            if length > bestLength
                || (length == bestLength && (bestStart.map { start < $0 } ?? false)) {
                bestLength = length
                bestStart = start
            }
        }
        guard let bestStart, bestLength >= 3 else { return nil }
        let time = lines[bestStart].time
        // A chorus in the first 10 s or last 15% is likelier a
        // repeated intro/outro line than the chorus.
        guard time > 10, time < duration * 0.85 else { return nil }
        return time
    }
}
