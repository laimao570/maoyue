// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
// MeloX's store is @Observable and takes its NeteaseAPI as an environment
// object; this version is ObservableObject for the iOS 16 target and calls
// Heartbeat's static NeteaseAPI directly. The enrichment step is different
// too: instead of MeloX's songDetails call (which would look the NetEase
// song IDs up in the *current* platform's catalog when another tab is
// active), each result is mapped to the current platform via
// NeteaseAPI.resolveToCurrentPlatform.

#if os(iOS)
import Foundation
import UIKit

enum SongRecognitionPhase: Equatable {
    case ready
    case requestingPermission
    case listening
    case matching
    case results
    case noMatch
    case failed(SongRecognitionFailure)

    var isWorking: Bool {
        switch self {
        case .requestingPermission, .listening, .matching:
            true
        case .ready, .results, .noMatch, .failed:
            false
        }
    }
}

struct SongRecognitionFailure: Equatable {
    let message: String
    let opensSystemSettings: Bool
}

@MainActor
final class SongRecognitionStore: ObservableObject {
    private static let queryInterval = 3
    private static let maximumStoredResults = 100

    @Published private(set) var phase: SongRecognitionPhase = .ready
    @Published private(set) var results: [SongRecognitionResult] = []
    @Published private(set) var isContinuous = false
    @Published private(set) var audioSource: SongRecognitionAudioSource = .microphone

    private let recorder = SongRecognitionAudioRecorder()

    private let fingerprintGenerator =
        NeteaseAudioFingerprintGenerator()

    private var recognitionTask: Task<Void, Never>?

    private var generation = 0

    func start(
        duration: SongRecognitionDuration,
        source: SongRecognitionAudioSource
    ) {
        guard !phase.isWorking else { return }

        let previousTask = recognitionTask
        previousTask?.cancel()
        recorder.cancel()
        generation &+= 1
        let currentGeneration = generation
        results = []
        isContinuous = duration.isContinuous
        audioSource = source
        phase = .requestingPermission

        recognitionTask = Task { @MainActor [weak self] in
            // Let an earlier asynchronous capture startup finish its cleanup.
            await previousTask?.value
            guard let self else { return }
            guard !Task.isCancelled, generation == currentGeneration else { return }
            await recognize(
                duration: duration,
                source: source,
                generation: currentGeneration
            )
        }
    }

    func stopContinuousRecognition() {
        guard isContinuous, phase.isWorking else { return }

        generation &+= 1
        recognitionTask?.cancel()
        recorder.cancel()
        phase = results.isEmpty ? .noMatch : .results
    }

    func cancel() {
        let wasWorking = phase.isWorking
        generation &+= 1
        recognitionTask?.cancel()
        recorder.cancel()
        if wasWorking {
            phase = .ready
        }
    }

    private func recognize(
        duration: SongRecognitionDuration,
        source: SongRecognitionAudioSource,
        generation currentGeneration: Int
    ) async {
        defer {
            if generation == currentGeneration {
                recognitionTask = nil
            }
        }

        do {
            try await recorder.start(
                maximumDuration: duration.maximumDuration,
                source: source
            )
            defer {
                if generation == currentGeneration { recorder.stop() }
            }
            try Task.checkCancellation()
            guard generation == currentGeneration else { return }

            phase = .listening
            var nextQueryDuration = min(
                Self.queryInterval,
                duration.maximumDuration ?? Self.queryInterval
            )

            while true {
                var snapshot = try await waitForSnapshot(
                    minimumTotalDuration: nextQueryDuration
                )

                try Task.checkCancellation()
                guard generation == currentGeneration else { return }

                if source != .microphone {
                    // Keep capture active in other apps; run the WebKit fingerprint runtime in the foreground.
                    while UIApplication.shared.applicationState != .active {
                        try await Task.sleep(for: .milliseconds(500))
                    }
                    try Task.checkCancellation()
                    if let latest = try recorder.snapshot() { snapshot = latest }
                }

                if snapshot.reachedLimit {
                    recorder.stop()
                    phase = .matching
                }

                let fingerprint =
                    try await fingerprintGenerator.generate(
                        from: snapshot.samples
                    )
                let candidates = try await NeteaseAPI.audioMatches(
                    fingerprint: fingerprint,
                    duration: snapshot.duration
                )

                try Task.checkCancellation()
                guard generation == currentGeneration else { return }

                let immediateResults = candidateResults(
                    from: candidates
                )
                if !immediateResults.isEmpty {
                    if duration.isContinuous {
                        mergeContinuousResults(immediateResults)
                        phase = .listening
                    } else {
                        recorder.stop()
                        results = immediateResults
                        phase = .results
                    }

                    let detailedResults = await resolvedResults(
                        from: immediateResults
                    )
                    guard generation == currentGeneration else {
                        return
                    }
                    if duration.isContinuous {
                        mergeContinuousResults(detailedResults)
                    } else {
                        results = detailedResults
                        return
                    }
                }

                if snapshot.reachedLimit {
                    phase = .noMatch
                    return
                }

                phase = .listening
                let nextDuration =
                    snapshot.totalDuration + Self.queryInterval
                nextQueryDuration = min(
                    duration.maximumDuration ?? nextDuration,
                    nextDuration
                )
            }
        } catch is CancellationError {
            guard generation == currentGeneration else { return }
            phase = .ready
        } catch {
            guard generation == currentGeneration else { return }
            let recordingError =
                error as? SongRecognitionRecordingError
            phase = .failed(
                SongRecognitionFailure(
                    message: error.localizedDescription,
                    opensSystemSettings:
                        recordingError?.opensSystemSettings ?? false
                )
            )
        }
    }

    private func waitForSnapshot(
        minimumTotalDuration: Int
    ) async throws -> SongRecognitionAudioSnapshot {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(
            by: .seconds(Self.queryInterval + 4)
        )

        while true {
            try Task.checkCancellation()
            if let snapshot = try recorder.snapshot(),
               snapshot.totalDuration >= minimumTotalDuration
                    || snapshot.reachedLimit {
                return snapshot
            }
            guard clock.now < deadline else {
                throw audioSource != .microphone
                    ? SongRecognitionRecordingError.captureTimedOut
                    : SongRecognitionRecordingError.recordingTimedOut
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func candidateResults(
        from candidates: [AudioMatchCandidate]
    ) -> [SongRecognitionResult] {
        var results: [SongRecognitionResult] = []
        var seenIDs = Set<Int>()

        for candidate in candidates {
            guard let song = candidate.song,
                  song.id > 0,
                  seenIDs.insert(song.id).inserted else { continue }
            results.append(
                SongRecognitionResult(
                    song: song,
                    startTimeMilliseconds: candidate.startTime
                )
            )
        }
        return results
    }

    /// Maps each matched NetEase song to the current platform's catalog,
    /// so the played track comes from the platform the user is on.
    /// MeloX instead enriches via songDetails; that call looks the NetEase
    /// IDs up in the current platform's catalog when another tab is
    /// active, so it is not used here — the matched song JSON already
    /// carries everything needed to display and play it.
    private func resolvedResults(
        from results: [SongRecognitionResult]
    ) async -> [SongRecognitionResult] {
        var resolved: [SongRecognitionResult] = []
        resolved.reserveCapacity(results.count)
        for result in results {
            let (track, provider) = await NeteaseAPI.resolveToCurrentPlatform(result.song)
            var resolvedResult = result
            resolvedResult.resolvedTrack = track
            resolvedResult.resolvedProvider = provider
            resolved.append(resolvedResult)
        }
        return resolved
    }

    private func mergeContinuousResults(
        _ newResults: [SongRecognitionResult]
    ) {
        for newResult in newResults.reversed() {
            if let index = results.firstIndex(
                where: { $0.id == newResult.id }
            ) {
                results[index] = newResult
            } else {
                results.insert(newResult, at: 0)
            }
        }

        if results.count > Self.maximumStoredResults {
            results.removeLast(
                results.count - Self.maximumStoredResults
            )
        }
    }
}
#endif
