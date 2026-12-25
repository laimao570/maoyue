import Foundation

/// Per-cut timing trace: tap → local checks → source race → install
/// → first sound. The last finished cut is kept as one readable line
/// for the settings diagnostics, so "切歌慢" can be pinned to the
/// stage that actually ate the time instead of guessed at.
enum CutTiming {
    private static let lock = NSLock()
    private static var startedAt: Date?
    private static var trackName = ""
    private static var marks: [(label: String, at: Date)] = []
    private static var finished = true
    private static let defaultsKey = "cutTiming.lastReport"

    static var lastReport: String {
        lock.lock()
        defer { lock.unlock() }
        return UserDefaults.standard.string(forKey: defaultsKey) ?? ""
    }

    static func begin(trackName name: String) {
        lock.lock()
        startedAt = Date()
        trackName = name
        marks = []
        finished = false
        lock.unlock()
    }

    static func mark(_ label: String) {
        lock.lock()
        if startedAt != nil, !finished,
           marks.last?.label != label {
            marks.append((label, Date()))
        }
        lock.unlock()
    }

    /// First sound: close the trace and persist the one-line report.
    static func finish() {
        lock.lock()
        guard let startedAt, !finished else {
            lock.unlock()
            return
        }
        finished = true
        let now = Date()
        var parts = ["《\(trackName)》总计 \(seconds(now.timeIntervalSince(startedAt)))"]
        var previous = startedAt
        for mark in marks {
            parts.append("\(mark.label) \(seconds(mark.at.timeIntervalSince(previous)))")
            previous = mark.at
        }
        parts.append("缓冲出声 \(seconds(now.timeIntervalSince(previous)))")
        UserDefaults.standard.set(parts.joined(separator: " · "), forKey: defaultsKey)
        lock.unlock()
    }

    private static func seconds(_ value: TimeInterval) -> String {
        String(format: "%.2fs", max(value, 0))
    }
}
