import Foundation

/// Cancellation token for one track's dynamic-cover work.
///
/// A plain `Task` cancellation does not reach the render loops: they
/// run inside `AVAssetWriterInput.requestMediaDataWhenReady`
/// closures on a dispatch queue, where `Task.isCancelled` is always
/// false. The token is a thread-safe flag those closures can check
/// per frame, plus cancel handlers for the unstructured store tasks
/// (network lookups) that are deliberately not tied to their caller.
final class CoverWorkToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var handlers: [@Sendable () -> Void] = []

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        let first = !cancelled
        cancelled = true
        let pending = handlers
        handlers = []
        lock.unlock()
        guard first else { return }
        for handler in pending { handler() }
    }

    /// Runs `handler` on cancel, or immediately if already cancelled.
    func onCancel(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        if cancelled {
            lock.unlock()
            handler()
            return
        }
        handlers.append(handler)
        lock.unlock()
    }
}

/// Shared gate for every dynamic-cover surface (player page and lock
/// screen), so skipping through songs cannot start heavy work twice
/// — or at all — for songs the user only passed through.
///
/// Rules:
/// - Both surfaces report the track through `noteTrack`; the first
///   report starts the settle clock, the second (same key) does not
///   restart it. A different key cancels the previous token, which
///   stops in-flight renders per frame and network lookups through
///   their cancel handlers.
/// - Heavy work (video renders, network lookups) waits until the
///   track has been current
///   for `settleSeconds`. Cache hits never wait: callers mount them
///   before asking the gate.
/// - Heavy CPU work additionally runs one at a time through
///   `acquireHeavy`: MV and lyric-cover renders used to run
///   concurrently for the same song (and, on
///   fast skips, for several songs at once), saturating the CPU
///   while the lock screen was trying to animate.
enum CoverWorkGate {
    /// How long a track must stay current before heavy work starts.
    static let settleSeconds: TimeInterval = 2.0

    private static let lock = NSLock()
    private static var currentKey: String?
    private static var currentToken: CoverWorkToken?
    private static var changedAt = Date.distantPast
    private static var generation = 0

    /// Reports the now-current track. Same key returns the existing
    /// token without restarting the settle clock; a new key cancels
    /// the previous track's token immediately.
    @discardableResult
    static func noteTrack(key: String) -> CoverWorkToken {
        lock.lock()
        if key == currentKey, let token = currentToken, !token.isCancelled {
            lock.unlock()
            return token
        }
        let previous = currentToken
        let token = CoverWorkToken()
        currentKey = key
        currentToken = token
        changedAt = Date()
        generation += 1
        lock.unlock()
        previous?.cancel()
        return token
    }

    /// Playback cleared: cancel everything and forget the track, so
    /// the next song starts a fresh settle clock.
    static func cancelCurrent() {
        lock.lock()
        let previous = currentToken
        currentKey = nil
        currentToken = nil
        changedAt = .distantPast
        generation += 1
        lock.unlock()
        previous?.cancel()
    }

    static func isCurrent(_ token: CoverWorkToken) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return token === currentToken && !token.isCancelled
    }

    /// Waits until the track has been current for `settleSeconds`
    /// (and at least `minimumDelay` from now, for entrance
    /// animations). False when the track changed or the caller was
    /// cancelled meanwhile — the caller must not start heavy work.
    static func waitUntilSettled(_ token: CoverWorkToken,
                                 minimumDelay: TimeInterval = 0) async -> Bool {
        let start = Date()
        while true {
            if token.isCancelled || Task.isCancelled { return false }
            lock.lock()
            let settledAt = changedAt.addingTimeInterval(settleSeconds)
            let isCurrent = token === currentToken
            lock.unlock()
            guard isCurrent else { return false }
            let deadline = max(settledAt, start.addingTimeInterval(minimumDelay))
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return true }
            do {
                try await Task.sleep(for: .seconds(min(remaining, 0.25)))
            } catch {
                return false
            }
        }
    }

    // MARK: - Serial heavy-work slot (concurrency 1)

    private actor HeavySlot {
        private var busy = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func acquire() async {
            if !busy {
                busy = true
                return
            }
            await withCheckedContinuation { waiters.append($0) }
            // Ownership transferred by release(); busy stays true.
        }

        func tryAcquire() -> Bool {
            guard !busy else { return false }
            busy = true
            return true
        }

        func release() {
            if waiters.isEmpty {
                busy = false
            } else {
                waiters.removeFirst().resume()
            }
        }
    }

    private static let heavySlot = HeavySlot()

    /// Waits for the single heavy-work slot. False when the token
    /// was cancelled while waiting (the slot is handed on, no CPU
    /// was spent). Every true return must pair with `releaseHeavy`.
    static func acquireHeavy(_ token: CoverWorkToken) async -> Bool {
        if token.isCancelled { return false }
        await heavySlot.acquire()
        if token.isCancelled {
            await heavySlot.release()
            return false
        }
        return true
    }

    /// Non-blocking slot grab for background work (the lock-screen
    /// tall cut): foreground work for the current song always goes
    /// first instead of queueing behind a background render.
    static func tryAcquireHeavy(_ token: CoverWorkToken) async -> Bool {
        if token.isCancelled { return false }
        return await heavySlot.tryAcquire()
    }

    static func releaseHeavy() async {
        await heavySlot.release()
    }
}
