// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 4934cc9 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
// Two deviations from MeloX:
// - MeloX's stopAudioSession deactivates the session unless playback was
//   prepared; Heartbeat's player configures its audio session only at
//   launch, so deactivating here would leave the session in the .record
//   category and break the next play. This version always hands the
//   session back in playback shape via PlayerService's reactivation.
// - The microphone permission uses AVAudioApplication on iOS 17+ and the
//   older AVAudioSession API below that, for the iOS 16 target.

import Foundation

// The recording error type lives outside the iOS-only section below: the
// audio-buffer and system-audio capture helpers compile on macOS too and
// throw these errors, so the type must exist on both platforms. It carries
// no iOS-only API.
enum SongRecognitionRecordingError: LocalizedError {
    case microphonePermissionDenied
    case microphoneUnavailable
    case recordingFailed(String)
    case recordingTimedOut
    case conversionFailed
    case captureUnavailable
    case captureTimedOut

    var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            String(localized: "没有麦克风权限，请在系统设置里允许 Heartbeat 使用麦克风")
        case .microphoneUnavailable:
            String(localized: "麦克风不可用")
        case .recordingFailed(let message):
            String(localized: "录音失败：\(message)")
        case .recordingTimedOut:
            String(localized: "录音超时，请重试")
        case .conversionFailed:
            String(localized: "音频处理失败")
        case .captureUnavailable:
            String(localized: "音频采集不可用")
        case .captureTimedOut:
            String(localized: "没有收到音频，请确认正在播放音乐。部分内容可能限制录制。")
        }
    }

    var opensSystemSettings: Bool {
        if case .microphonePermissionDenied = self {
            true
        } else {
            false
        }
    }
}

#if os(iOS)
@preconcurrency import AVFoundation

struct SongRecognitionAudioSnapshot {
    let samples: [Float]
    let duration: Int
    let totalDuration: Int
    let reachedLimit: Bool
}

@MainActor
final class SongRecognitionAudioRecorder {
    static let fingerprintSampleRate = 8_000.0
    private static let continuousWindowDuration = 9

    private var engine: AVAudioEngine?
    private var sampleBuffer: SongRecognitionSampleBuffer?
    private var sourceSampleRate = 0.0
    private var isTapInstalled = false
    private var isSessionActive = false
    private var audioCapture: (any SongRecognitionAudioCapture)?

    func start(maximumDuration: Int?, source: SongRecognitionAudioSource) async throws {
        stop()
        resetCapture()

        if let maximumDuration,
           maximumDuration <= 0 {
            throw SongRecognitionRecordingError.conversionFailed
        }

        if source != .microphone {
            let recordingBuffer = makeSampleBuffer(
                sampleRate: SongRecognitionCapturedAudioBuffer.sampleRate,
                maximumDuration: maximumDuration
            )
            let buffer = SongRecognitionCapturedAudioBuffer(recordingBuffer: recordingBuffer)
            let capture = try makeAudioCapture(source: source, buffer: buffer)
            audioCapture = capture
            do { try await capture.start() }
            catch {
                stop()
                resetCapture()
                throw error
            }
            return
        }

        try await ensureMicrophonePermission()
        try Task.checkCancellation()

        let session = AVAudioSession.sharedInstance()
        do {
            let category: AVAudioSession.Category =
                maximumDuration == nil ? .playAndRecord : .record
            let options: AVAudioSession.CategoryOptions =
                maximumDuration == nil
                ? [.allowBluetoothHFP, .defaultToSpeaker]
                : [.allowBluetoothHFP]
            try session.setCategory(
                category,
                mode: .measurement,
                options: options
            )
            try session.setActive(true)
            isSessionActive = true
        } catch {
            throw SongRecognitionRecordingError.recordingFailed(
                error.localizedDescription
            )
        }

        let recordingEngine = AVAudioEngine()
        let inputNode = recordingEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0,
              inputFormat.channelCount > 0,
              inputFormat.commonFormat == .pcmFormatFloat32 else {
            stopAudioSession()
            throw SongRecognitionRecordingError.microphoneUnavailable
        }

        let recordingBuffer = makeSampleBuffer(
            sampleRate: inputFormat.sampleRate,
            maximumDuration: maximumDuration
        )

        engine = recordingEngine

        inputNode.installTap(
            onBus: 0,
            bufferSize: 2_048,
            format: inputFormat
        ) { [weak self] buffer, _ in
            guard recordingBuffer.append(buffer) else { return }
            Task { @MainActor [weak self] in
                guard let self,
                      sampleBuffer === recordingBuffer else {
                    return
                }
                stopEngine()
                stopAudioSession()
            }
        }
        isTapInstalled = true

        do {
            recordingEngine.prepare()
            try recordingEngine.start()
        } catch {
            stop()
            resetCapture()
            throw SongRecognitionRecordingError.recordingFailed(
                error.localizedDescription
            )
        }
    }

    func snapshot() throws -> SongRecognitionAudioSnapshot? {
        if let failure = audioCapture?.failure { throw failure }
        guard let sampleBuffer,
              sourceSampleRate > 0 else {
            return nil
        }

        let rawSnapshot = sampleBuffer.snapshot()
        let availableDuration = Int(
            Double(rawSnapshot.samples.count)
                / sourceSampleRate
        )
        let totalDuration = Int(
            Double(rawSnapshot.totalFrameCount)
                / sourceSampleRate
        )
        guard availableDuration > 0 else { return nil }

        let sourceFrameCount = min(
            rawSnapshot.samples.count,
            Int(
                (Double(availableDuration) * sourceSampleRate)
                    .rounded(.down)
            )
        )
        let sourceSamples = Array(
            rawSnapshot.samples.suffix(sourceFrameCount)
        )
        let targetFrameCount =
            availableDuration * Int(Self.fingerprintSampleRate)

        return SongRecognitionAudioSnapshot(
            samples: try resample(
                sourceSamples,
                sourceSampleRate: sourceSampleRate,
                targetFrameCount: targetFrameCount
            ),
            duration: availableDuration,
            totalDuration: totalDuration,
            reachedLimit: rawSnapshot.reachedLimit
        )
    }

    func cancel() {
        stop()
    }

    func stop() {
        stopEngine()
        stopAudioSession()
    }

    private func stopEngine() {
        audioCapture?.stop()
        audioCapture = nil
        guard let engine else { return }
        if isTapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            isTapInstalled = false
        }
        engine.stop()
        self.engine = nil
    }

    private func stopAudioSession() {
        guard isSessionActive else { return }
        // Hand the session back in playback shape: the player only
        // configures its session at launch, so leaving it in .record
        // would break the next play.
        PlayerService.shared.reactivatePlaybackSession()
        isSessionActive = false
    }

    private func resetCapture() {
        sampleBuffer = nil
        sourceSampleRate = 0
    }

    private func makeSampleBuffer(sampleRate: Double, maximumDuration: Int?) -> SongRecognitionSampleBuffer {
        let duration = maximumDuration ?? Self.continuousWindowDuration
        let buffer = SongRecognitionSampleBuffer(
            retainedFrameCount: Int((Double(duration) * sampleRate).rounded(.up)),
            stoppingFrameCount: maximumDuration.map { Int((Double($0) * sampleRate).rounded(.up)) }
        )
        sourceSampleRate = sampleRate
        sampleBuffer = buffer
        return buffer
    }

    private func makeAudioCapture(
        source: SongRecognitionAudioSource,
        buffer: SongRecognitionCapturedAudioBuffer
    ) throws -> any SongRecognitionAudioCapture {
        #if canImport(ScreenCaptureKit)
        if #available(iOS 27, *) {
            return SongRecognitionSystemAudioCapture(buffer: buffer, capturesSystemAudio: source == .systemAudio)
        }
        #endif
        guard source == .appAudio else { throw SongRecognitionRecordingError.captureUnavailable }
        return SongRecognitionAppAudioCapture(buffer: buffer)
    }

    private func ensureMicrophonePermission() async throws {
        if #available(iOS 17, *) {
            switch AVAudioApplication.shared.recordPermission {
            case .granted:
                return
            case .denied:
                throw SongRecognitionRecordingError
                    .microphonePermissionDenied
            case .undetermined:
                let granted = await withCheckedContinuation { continuation in
                    AVAudioApplication.requestRecordPermission { isGranted in
                        continuation.resume(returning: isGranted)
                    }
                }
                guard granted else {
                    throw SongRecognitionRecordingError
                        .microphonePermissionDenied
                }
            @unknown default:
                throw SongRecognitionRecordingError
                    .microphonePermissionDenied
            }
        } else {
            switch AVAudioSession.sharedInstance().recordPermission {
            case .granted:
                return
            case .denied:
                throw SongRecognitionRecordingError
                    .microphonePermissionDenied
            case .undetermined:
                let granted = await withCheckedContinuation { continuation in
                    AVAudioSession.sharedInstance().requestRecordPermission { isGranted in
                        continuation.resume(returning: isGranted)
                    }
                }
                guard granted else {
                    throw SongRecognitionRecordingError
                        .microphonePermissionDenied
                }
            @unknown default:
                throw SongRecognitionRecordingError
                    .microphonePermissionDenied
            }
        }
    }

    private func resample(
        _ samples: [Float],
        sourceSampleRate: Double,
        targetFrameCount: Int
    ) throws -> [Float] {
        guard !samples.isEmpty,
              targetFrameCount > 0 else {
            throw SongRecognitionRecordingError.conversionFailed
        }

        if sourceSampleRate == Self.fingerprintSampleRate {
            return normalizedFrameCount(
                samples,
                targetFrameCount: targetFrameCount
            )
        }

        guard let sourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sourceSampleRate,
            channels: 1,
            interleaved: false
        ),
        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.fingerprintSampleRate,
            channels: 1,
            interleaved: false
        ),
        let inputBuffer = AVAudioPCMBuffer(
            pcmFormat: sourceFormat,
            frameCapacity: AVAudioFrameCount(samples.count)
        ),
        let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: AVAudioFrameCount(targetFrameCount + 32)
        ),
        let inputChannel = inputBuffer.floatChannelData?[0],
        let converter = AVAudioConverter(
            from: sourceFormat,
            to: targetFormat
        ) else {
            throw SongRecognitionRecordingError.conversionFailed
        }

        samples.withUnsafeBufferPointer { source in
            guard let baseAddress = source.baseAddress else { return }
            inputChannel.update(
                from: baseAddress,
                count: samples.count
            )
        }
        inputBuffer.frameLength = AVAudioFrameCount(samples.count)
        converter.primeMethod = .none

        var suppliedInput = false
        var conversionError: NSError?
        let status = converter.convert(
            to: outputBuffer,
            error: &conversionError
        ) { _, inputStatus in
            if suppliedInput {
                inputStatus.pointee = .endOfStream
                return nil
            }
            suppliedInput = true
            inputStatus.pointee = .haveData
            return inputBuffer
        }

        guard status != .error,
              conversionError == nil,
              let outputChannel = outputBuffer.floatChannelData?[0] else {
            throw SongRecognitionRecordingError.conversionFailed
        }

        let output = Array(
            UnsafeBufferPointer(
                start: outputChannel,
                count: Int(outputBuffer.frameLength)
            )
        )
        return normalizedFrameCount(
            output,
            targetFrameCount: targetFrameCount
        )
    }

    private func normalizedFrameCount(
        _ samples: [Float],
        targetFrameCount: Int
    ) -> [Float] {
        if samples.count >= targetFrameCount {
            return Array(samples.prefix(targetFrameCount))
        }
        return samples + Array(
            repeating: 0,
            count: targetFrameCount - samples.count
        )
    }
}
#endif
