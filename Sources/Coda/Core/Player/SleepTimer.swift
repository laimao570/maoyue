import Combine
import Foundation

@MainActor
final class SleepTimer: ObservableObject {
    enum State: Equatable {
        case inactive
        case countdown(deadline: Date)
        case endOfCurrentTrack

        var isActive: Bool {
            self != .inactive
        }
    }

    @Published private(set) var state: State = .inactive {
        didSet { if state != oldValue { onStateChange?(state) } }
    }

    var onDeadlineReached: (() -> Void)?
    /// Fired `fadeOutSeconds` before the deadline so playback can
    /// ramp down instead of cutting out (借鉴 Musify 的睡眠渐弱).
    var onFadeOutStart: (() -> Void)?
    /// Fired when a pending timer is cancelled/replaced, so a
    /// fade already in progress can restore the volume.
    var onCancelled: (() -> Void)?
    static let fadeOutSeconds: TimeInterval = 30
    /// Every change of `state`. The player uses it to drop an already-armed
    /// hand-over the moment "stop after this track" is chosen, and to re-arm
    /// one if that is cancelled — a hand-over would otherwise carry playback
    /// past the end the listener asked to stop at. (iOS: the smart
    /// crossfade swaps before the outgoing song ends, so without this
    /// the timer only stopped the NEXT song.)
    var onStateChange: ((State) -> Void)?

    private var deadlineTask: Task<Void, Never>?
    private var fadeTask: Task<Void, Never>?
    private var generation = 0

    func schedule(afterMinutes minutes: Int) {
        precondition(minutes > 0, "Sleep timer duration must be positive")

        generation += 1
        let scheduledGeneration = generation
        deadlineTask?.cancel()
        fadeTask?.cancel()
        // Replacing a timer whose fade is already running must
        // restore the volume, or playback stays faded until the
        // new timer's own fade (or deadline) happens to fire.
        onCancelled?()

        let seconds = TimeInterval(minutes * 60)
        if seconds > Self.fadeOutSeconds {
            fadeTask = Task { [weak self] in
                do {
                    try await Task.sleep(
                        for: .seconds(seconds - Self.fadeOutSeconds))
                } catch { return }
                guard let self, !Task.isCancelled,
                      self.generation == scheduledGeneration else { return }
                self.onFadeOutStart?()
            }
        }
        state = .countdown(deadline: Date.now.addingTimeInterval(seconds))
        deadlineTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(seconds))
            } catch is CancellationError {
                return
            } catch {
                assertionFailure("Unexpected sleep timer failure: \(error)")
                return
            }

            guard let self,
                  !Task.isCancelled,
                  self.generation == scheduledGeneration else {
                return
            }

            self.deadlineTask = nil
            self.state = .inactive
            self.onDeadlineReached?()
        }
    }

    func scheduleAtEndOfCurrentTrack() {
        generation += 1
        deadlineTask?.cancel()
        fadeTask?.cancel()
        // Same restore as schedule(): a fade in progress ends here.
        onCancelled?()
        deadlineTask = nil
        state = .endOfCurrentTrack
    }

    func cancel() {
        generation += 1
        deadlineTask?.cancel()
        fadeTask?.cancel()
        onCancelled?()
        deadlineTask = nil
        state = .inactive
    }

    func consumeEndOfCurrentTrack() -> Bool {
        guard state == .endOfCurrentTrack else { return false }
        cancel()
        return true
    }
}
