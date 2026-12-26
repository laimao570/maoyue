#if os(iOS) || CODA_STREAMING_TESTS
//
//  Created by Dimitrios Chatzieleftheriou on 13/11/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

/// Coordinates bounded retries with growing backoff.
///
/// Root cause of the old unbounded retry: `retry` had no attempt
/// cap, and `internalRetry` called `cancel()`, which reset the
/// interval to one second — so a dead remote stream reconnected
/// every second forever and the backoff never grew. Now at most
/// `maxAttempts` retries are scheduled, the delay grows by one
/// second per attempt up to `maxInterval`, and the caller is told
/// exactly once when the budget is exhausted so it can surface a
/// visible error instead of buffering forever.
///
/// `stop()` only silences a pending timer (closing/seeking the
/// stream); it deliberately keeps the attempt count, otherwise
/// the retry's own reconnect would reset its budget. `reset()`
/// starts a fresh budget — a user seek, or real progress.
final class Retrier {
    private let initialInterval: DispatchTimeInterval
    private let maxInterval: Int
    private let maxAttempts: Int
    private let timeoutTimer: DispatchTimerSource
    private let lock = NSLock()

    private var interval: DispatchTimeInterval
    private var attempts = 0
    private var callback: (() -> Void)?

    init(interval: DispatchTimeInterval, maxInterval: Int,
         maxAttempts: Int = 5, underlyingQueue: DispatchQueue?) {
        initialInterval = interval
        self.interval = interval
        self.maxInterval = maxInterval
        self.maxAttempts = max(0, maxAttempts)
        timeoutTimer = DispatchTimerSource(queue: underlyingQueue)
    }

    /// Schedules the next retry, or reports exhaustion.
    ///
    /// Calls while a retry is already pending are ignored, so a
    /// burst of failure events spends one attempt, not several.
    func retry(callback: @escaping () -> Void,
               onExhausted: @escaping () -> Void) {
        lock.lock()
        guard !timeoutTimer.isRunning else {
            lock.unlock()
            return
        }
        guard attempts < maxAttempts else {
            lock.unlock()
            onExhausted()
            return
        }
        attempts += 1
        self.callback = callback
        let delay = interval
        switch interval {
        case let .seconds(value):
            interval = .seconds(min(value + 1, maxInterval))
        default:
            interval = .seconds(1)
        }
        lock.unlock()

        timeoutTimer.schedule(interval: delay, repeats: false)
        timeoutTimer.add { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let pending = self.callback
            self.callback = nil
            self.lock.unlock()
            self.timeoutTimer.removeHandler()
            self.timeoutTimer.suspend()
            pending?()
        }
        timeoutTimer.activate()
    }

    /// Silences a pending retry without restoring the budget.
    func stop() {
        lock.lock()
        callback = nil
        lock.unlock()
        timeoutTimer.removeHandler()
        timeoutTimer.suspend()
    }

    /// Fresh budget: no attempts spent, backoff back to the start.
    func reset() {
        stop()
        lock.lock()
        attempts = 0
        interval = initialInterval
        lock.unlock()
    }
}
#endif
