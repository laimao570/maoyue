import Foundation

/// Which side of the lyric column a line stands on in duet mode:
/// first voice left, second voice right, together (or unknown)
/// centred. 男左女右 when the labels say so.
enum LyricDuetSide: Hashable, Sendable {
    case left
    case right
    case center
}

/// Decides, per lyric line, whether a song is a duet and who sings
/// what. Evidence, strongest first:
///
/// 1. Agent metadata on the lines themselves — TTML agents from
///    Apple Music, or the role markers `LyricDuetParser` recovered
///    from NetEase LRC ("男：", "【女】", singer names…). Group
///    agents （合/合唱/all…) stand in the middle.
/// 2. Inline role labels still present in the text (providers whose
///    LRC never went through the duet parser), including the two
///    credited artists' own names as labels.
/// 3. Two credited artists and a long lyric: lines alternate
///    between the voices in blocks — a new block starts after an
///    instrumental gap or a repeated-line chorus boundary, not
///    blindly every line. This is the weakest evidence, so it only
///    fires when nothing above did and the song really has two
///    singers credited; a solo song never gets split.
///
/// When nothing qualifies every line is `.center` and the column
/// renders exactly as before — no invented duet.
enum LyricDuetLayout {
    /// Sides keyed by line id. Empty when the song is not a duet
    /// (callers then keep the ordinary single column).
    static func sides(for lines: [TimedLyricLine],
                      artists: [String]) -> [String: LyricDuetSide] {
        let sung = lines.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard sung.count >= 4 else { return [:] }
        if let fromAgents = sidesFromAgents(sung) { return fromAgents }
        if let fromLabels = sidesFromLabels(sung, artists: artists) {
            return fromLabels
        }
        return sidesFromAlternation(sung, artists: artists) ?? [:]
    }

    // MARK: - Agent metadata

    private static func sidesFromAgents(
        _ lines: [TimedLyricLine]
    ) -> [String: LyricDuetSide]? {
        var persons: [LyricAgent] = []
        for line in lines {
            guard let agent = line.agent, agent.kind == .person,
                  agent.identifier != LyricAgent.backgroundVocalIdentifier,
                  !persons.contains(where: { $0.identifier == agent.identifier })
            else { continue }
            persons.append(agent)
        }
        guard persons.count == 2 else { return nil }
        let (left, right) = orderedPair(persons[0], persons[1])
        var result: [String: LyricDuetSide] = [:]
        for line in lines {
            guard let agent = line.agent else {
                result[line.id] = .center
                continue
            }
            if agent.kind == .group {
                result[line.id] = .center
            } else if agent.identifier == left.identifier {
                result[line.id] = .left
            } else if agent.identifier == right.identifier {
                result[line.id] = .right
            } else {
                result[line.id] = .center
            }
        }
        return result
    }

    /// 男左女右 when the names say so; otherwise first voice left.
    private static func orderedPair(
        _ a: LyricAgent, _ b: LyricAgent
    ) -> (LyricAgent, LyricAgent) {
        if isFemaleLabel(a.displayName), isMaleLabel(b.displayName) {
            return (b, a)
        }
        return (a, b)
    }

    private static func isMaleLabel(_ name: String) -> Bool {
        name.contains("男") || name.lowercased().contains("male")
    }

    private static func isFemaleLabel(_ name: String) -> Bool {
        name.contains("女") || name.lowercased().contains("female")
    }

    // MARK: - Inline labels

    private static let groupLabels: Set<String> = [
        "合", "合唱", "合声", "和声", "众", "全体", "全员", "二人",
        "all", "both", "together", "chorus",
    ]

    /// The label before a colon at the start of a line, if it names
    /// a voice: 男/女/合…, or one of the credited artists.
    static func inlineLabel(of text: String, artists: [String]) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        var label: String?
        if trimmed.hasPrefix("【"), let close = trimmed.firstIndex(of: "】") {
            label = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
        } else if let colon = trimmed.firstIndex(where: { $0 == ":" || $0 == "：" }) {
            label = String(trimmed[..<colon])
        }
        guard let raw = label?.trimmingCharacters(in: .whitespaces),
              !raw.isEmpty, raw.count <= 24,
              !LyricsParser.isCreditRole(raw) else { return nil }
        if isMaleLabel(raw) || isFemaleLabel(raw)
            || groupLabels.contains(raw.lowercased()) {
            return raw
        }
        if artists.contains(where: {
            $0.caseInsensitiveCompare(raw) == .orderedSame
        }) {
            return raw
        }
        return nil
    }

    private static func sidesFromLabels(
        _ lines: [TimedLyricLine], artists: [String]
    ) -> [String: LyricDuetSide]? {
        var personLabels: [String] = []
        var labelByLine: [String: String] = [:]
        for line in lines {
            guard let label = inlineLabel(of: line.text, artists: artists)
            else { continue }
            labelByLine[line.id] = label
            if !groupLabels.contains(label.lowercased()),
               !personLabels.contains(label) {
                personLabels.append(label)
            }
        }
        guard personLabels.count == 2 else { return nil }
        // Both voices must actually sing, not one stray label.
        for label in personLabels
        where labelByLine.values.filter({ $0 == label }).count < 2 {
            return nil
        }
        var left = personLabels[0]
        var right = personLabels[1]
        if isFemaleLabel(left), isMaleLabel(right) { swap(&left, &right) }
        var result: [String: LyricDuetSide] = [:]
        var current: LyricDuetSide = .center
        for line in lines {
            if let label = labelByLine[line.id] {
                if label == left { current = .left }
                else if label == right { current = .right }
                else { current = .center }
            }
            // Unlabelled lines keep the voice that was singing —
            // providers label the first line of a block, not every
            // line. Before the first label there is no voice yet.
            result[line.id] = current
        }
        return result
    }

    // MARK: - Two-artist alternation (weakest evidence)

    private static func sidesFromAlternation(
        _ lines: [TimedLyricLine], artists: [String]
    ) -> [String: LyricDuetSide]? {
        let credited = artists.filter {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }
        guard credited.count == 2, lines.count >= 12 else { return nil }
        // Blocks, not line-by-line ping-pong: the voice changes
        // after an instrumental gap (> 6 s between lines) or when a
        // line repeats an earlier one (chorus return). A song with
        // no such boundaries stays unsplit rather than guessing.
        var result: [String: LyricDuetSide] = [:]
        var side: LyricDuetSide = .left
        var seen = Set<String>()
        var switches = 0
        for (index, line) in lines.enumerated() {
            if index > 0 {
                let gap = line.time - lines[index - 1].time
                let key = line.text.trimmingCharacters(in: .whitespaces)
                if gap > 6 || (seen.contains(key) && key.count >= 4) {
                    side = side == .left ? .right : .left
                    switches += 1
                }
            }
            seen.insert(line.text.trimmingCharacters(in: .whitespaces))
            result[line.id] = side
        }
        guard switches >= 2 else { return nil }
        return result
    }
}

/// The lock-screen lyric cover's ambient glow: warm and pulsing
/// for fast, bright songs; cool and slowly breathing for slow,
/// quiet ones; a neutral soft glow when the data does not say.
///
/// There is no BPM/energy field on `Track` from any provider, so
/// the mood is read from what is actually available: how densely
/// the lyric is sung (characters per sung second — a fast song
/// packs its lines), emotion words in the lyric, and genre words
/// in the title/album. Nothing is invented: a song that scores
/// near zero gets the neutral glow.
struct LyricAmbience: Hashable, Sendable {
    enum Mood: Hashable, Sendable {
        case warm
        case cool
        case neutral
    }

    let mood: Mood
    /// 0...1 — how strongly the mood reads. Drives glow alpha and
    /// pulse depth, kept restrained so lyrics stay legible.
    let intensity: Double

    static let neutral = LyricAmbience(mood: .neutral, intensity: 0.35)

    /// Seconds for one glow pulse/breath cycle. Warm songs pulse
    /// quicker; cool songs breathe slowly.
    var period: TimeInterval {
        switch mood {
        case .warm: return 1.6
        case .cool: return 4.8
        case .neutral: return 3.2
        }
    }

    static func derive(track: Track, lyrics: [TimedLyricLine]) -> LyricAmbience {
        let sung = lyrics
            .filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
            .sorted { $0.time < $1.time }
        guard sung.count >= 4 else { return .neutral }

        var score = 0.0

        // Singing density: characters per sung second.
        var characters = 0
        var sungSeconds = 0.0
        for (index, line) in sung.enumerated() {
            characters += line.text.filter { !$0.isWhitespace }.count
            let next = index + 1 < sung.count ? sung[index + 1].time : line.time + 4
            let span = line.duration ?? max(next - line.time, 0)
            sungSeconds += min(max(span, 0.5), 8)
        }
        if sungSeconds > 0 {
            let density = Double(characters) / sungSeconds
            if density >= 3.4 { score += 2 }
            else if density >= 2.6 { score += 1 }
            else if density <= 1.4 { score -= 2 }
            else if density <= 1.9 { score -= 1 }
        }

        // Emotion words in the lyric itself.
        let text = sung.map(\.text).joined(separator: " ").lowercased()
        let warmWords = ["爱", "热", "火", "燃", "阳光", "夏天", "跳舞", "派对",
                         "狂欢", "闪耀", "梦想", "飞翔", "自由", "青春", "心跳",
                         "love", "fire", "dance", "party", "summer", "shine",
                         "dream", "free", "alive", "heartbeat", "tonight"]
        let coolWords = ["雨", "雪", "夜", "孤独", "眼泪", "伤", "离别", "思念",
                         "冷", "冬天", "月亮", "遗憾", "叹息",
                         "rain", "snow", "lonely", "tears", "goodbye", "night",
                         "cold", "winter", "moon", "alone", "cry", "blue"]
        let warmHits = warmWords.reduce(0) { $0 + occurrences(of: $1, in: text) }
        let coolHits = coolWords.reduce(0) { $0 + occurrences(of: $1, in: text) }
        score += Double(min(max(warmHits - coolHits, -3), 3)) * 0.7

        // Genre words the providers do carry, in title/album.
        let meta = (track.name + " " + track.album.name + " "
            + track.alias.joined(separator: " ")).lowercased()
        let warmMeta = ["dj", "remix", "dance", "电子", "摇滚", "rock", "edm"]
        let coolMeta = ["钢琴", "piano", "民谣", "吉他", "guitar", "睡眠",
                        "轻音乐", "acoustic", "ballad", "抒情"]
        if warmMeta.contains(where: meta.contains) { score += 1.5 }
        if coolMeta.contains(where: meta.contains) { score -= 1.5 }

        if score >= 2 {
            return LyricAmbience(mood: .warm,
                                 intensity: min(0.45 + score * 0.12, 1))
        }
        if score <= -2 {
            return LyricAmbience(mood: .cool,
                                 intensity: min(0.45 - score * 0.12, 1))
        }
        return .neutral
    }

    private static func occurrences(of word: String, in text: String) -> Int {
        var count = 0
        var search = text[...]
        while let range = search.range(of: word) {
            count += 1
            search = search[range.upperBound...]
        }
        return count
    }
}
