#if os(iOS) || CODA_STREAMING_TESTS
//
//  Created by Dimitrios Chatzieleftheriou on 27/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AudioToolbox
import AVFoundation
import Foundation
import Network

enum RemoteAudioSourceError: LocalizedError {
    case mp4NotSeekable
    /// The server answered a Range request with a full 200 body:
    /// feeding byte 0 as if it were the seek offset would corrupt
    /// the timeline, so the seek fails visibly instead.
    case rangeIgnored
    /// The first probe (or a reconnect) never produced a response.
    case probeFailed

    var errorDescription: String? {
        switch self {
        case .mp4NotSeekable: return "This stream is not seekable"
        case .rangeIgnored: return "The audio source ignored the Range request"
        case .probeFailed: return "The audio source did not respond"
        }
    }
}

public class RemoteAudioSource: AudioStreamSource {
    public weak var delegate: AudioStreamSourceDelegate?

    public var position: Int {
        return seekOffset + relativePosition
    }

    public var length: Int {
        guard let parsedHeader = parsedHeaderOutput else { return 0 }
        return parsedHeader.fileLength
    }

    private let url: URL
    private let httpMethod: String?
    private let httpBody: Data?
    private let networkingClient: NetworkingClient
    private var streamRequest: NetworkDataStream?

    private var additionalRequestHeaders: [String: String]

    private var parsedHeaderOutput: HTTPHeaderParserOutput?
    private var relativePosition: Int
    private var seekOffset: Int
    private var supportsSeek: Bool

    /// Whether a byte-range seek can be honoured. Only a 206 to
    /// the opening probe proves it; a 200 proves the opposite,
    /// whatever `Accept-Ranges` claims. The seek processor reads
    /// this and falls back to decoding from byte 0 (discarding
    /// frames up to the target) when it is false.
    public var supportsByteRangeSeek: Bool { supportsSeek }

    /// Bumped by every close/seek so a probe or retry belonging
    /// to a superseded open can never resurrect a stream the
    /// user has already moved away from.
    private var openGeneration = 0
    private var probeTask: NetworkDataStream?
    /// Bytes received since the last failure; only sustained
    /// progress earns a fresh retry budget, so a server that
    /// accepts then drops at the same spot still exhausts it.
    private var bytesSinceFailure = 0

    var metadataStreamProcessor: MetadataStreamSource

    private var shouldTryParsingIcycastHeaders: Bool = false
    private let icycastHeadersProcessor: IcycastHeadersProcessor

    public var audioFileHint: AudioFileTypeID {
        guard let output = parsedHeaderOutput, output.typeId != 0 else {
            return audioFileType(fileExtension: url.pathExtension)
        }
        return output.typeId
    }

    private let mp4Restructure: RemoteMp4Restructure

    public let underlyingQueue: DispatchQueue
    let streamOperationQueue: OperationQueue
    let netStatusService: NetStatusProvider
    var waitingForNetwork = false
    let retrierTimeout: Retrier

    init(networking: NetworkingClient,
         metadataStreamSource: MetadataStreamSource,
         icycastHeadersProcessor: IcycastHeadersProcessor,
         netStatusProvider: NetStatusProvider,
         retrier: Retrier,
         url: URL,
         httpMethod: String?,
         httpBody: Data?,
         underlyingQueue: DispatchQueue,
         httpHeaders: [String: String])
    {
        networkingClient = networking
        metadataStreamProcessor = metadataStreamSource
        self.url = url
        self.httpMethod = httpMethod
        self.httpBody = httpBody
        additionalRequestHeaders = httpHeaders
        relativePosition = 0
        seekOffset = 0
        supportsSeek = false
        netStatusService = netStatusProvider
        self.icycastHeadersProcessor = icycastHeadersProcessor
        self.underlyingQueue = underlyingQueue
        streamOperationQueue = OperationQueue()
        streamOperationQueue.underlyingQueue = underlyingQueue
        streamOperationQueue.maxConcurrentOperationCount = 1
        streamOperationQueue.isSuspended = true
        streamOperationQueue.name = "remote.audio.source.data.stream.queue"
        retrierTimeout = retrier
        mp4Restructure = RemoteMp4Restructure(url: url, networking: networkingClient)
        startNetworkService()
    }
    
    convenience init(networking: NetworkingClient,
                     url: URL,
                     httpMethod: String?,
                     httpBody: Data?,
                     underlyingQueue: DispatchQueue,
                     httpHeaders: [String: String])
    {
        let metadataParser = MetadataParser()
        let metadataProcessor = MetadataStreamProcessor(parser: metadataParser.eraseToAnyParser())
        let netStatusProvider = NetStatusService(network: NWPathMonitor())
        let icyheaderProcessor = IcycastHeadersProcessor()
        let retrierTimeout = Retrier(interval: .seconds(1), maxInterval: 5, underlyingQueue: nil)
        self.init(networking: networking,
                  metadataStreamSource: metadataProcessor,
                  icycastHeadersProcessor: icyheaderProcessor,
                  netStatusProvider: netStatusProvider,
                  retrier: retrierTimeout,
                  url: url,
                  httpMethod: httpMethod,
                  httpBody: httpBody,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: httpHeaders)
    }

    convenience init(networking: NetworkingClient,
                     url: URL,
                     underlyingQueue: DispatchQueue,
                     httpHeaders: [String: String])
    {
        self.init(networking: networking,
                  url: url,
                  httpMethod: nil,
                  httpBody: nil,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: httpHeaders)
    }

    convenience init(networking: NetworkingClient,
                     url: URL,
                     underlyingQueue: DispatchQueue)
    {
        self.init(networking: networking,
                  url: url,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: [:])
    }

    public func close() {
        openGeneration += 1
        // Stop the pending retry but keep its spent budget: the
        // retry reconnects through seek(), and resetting here
        // would make the retry limit unreachable.
        retrierTimeout.stop()
        streamOperationQueue.isSuspended = false
        streamOperationQueue.cancelAllOperations()
        if let probeTask {
            probeTask.cancel()
            networkingClient.remove(task: probeTask)
        }
        probeTask = nil
        if let streamTask = streamRequest {
            streamTask.cancel()
            networkingClient.remove(task: streamTask)
        }
        streamRequest = nil
    }

    public func seek(at offset: Int) {
        seek(at: offset, resetRetryBudget: true)
    }

    private func seek(at offset: Int, resetRetryBudget: Bool) {
        close()
        if resetRetryBudget { retrierTimeout.reset() }

        relativePosition = 0
        seekOffset = offset

        // No silent death: a non-Range source used to return here
        // with the stream already closed, leaving the player in
        // waitingForDataAfterSeek forever. The seek processor now
        // routes known non-Range sources through byte 0, so an
        // offset reaching this point means Range was expected;
        // fail visibly instead of hanging.
        if !supportsSeek, offset != 0 {
            delegate?.errorOccurred(source: self,
                                    error: RemoteAudioSourceError.rangeIgnored)
            return
        }

        mp4Restructure.clear()
        metadataStreamProcessor.reset()
        icycastHeadersProcessor.reset()
        shouldTryParsingIcycastHeaders = false

        performOpen(seek: offset)
    }

    public func suspend() {
        streamOperationQueue.isSuspended = true
    }

    public func resume() {
        streamOperationQueue.isSuspended = false
    }

    // MARK: Private

    private func startNetworkService() {
        netStatusService.start { [weak self] connection in
            guard let self = self else { return }
            guard connection.isConnected else { return }
            if self.waitingForNetwork {
                self.seek(at: self.supportsSeek ? self.position : 0)
                self.waitingForNetwork = false
            }
        }
    }

    private func performOpen(seek seekOffset: Int) {
        if seekOffset == 0 {
            let generation = openGeneration
            initialRequest { [weak self] result in
                guard let self, self.openGeneration == generation else { return }
                switch result {
                case .success:
                    if self.parsedHeaderOutput?.isMp4 == true {
                        self.handleMp4Files()
                    } else {
                        self.doPerfomOpen(seek: 0)
                    }
                case .failure(let error):
                    // The probe failed before any response: this
                    // used to be swallowed, completion never fired
                    // and the player buffered forever. Treat it as
                    // the stream failure it is — bounded retry,
                    // then a visible error.
                    self.handleStreamFailure(error)
                }
            }
        } else {
            if mp4Restructure.dataOptimized {
                let adjustedOffset = mp4Restructure.seekAdjusted(offset: seekOffset)
                doPerfomOpen(seek: adjustedOffset)
            } else {
                doPerfomOpen(seek: seekOffset)
            }
        }
    }

    private func doPerfomOpen(seek seekOffset: Int) {
        let urlRequest = buildUrlRequest(with: url, seekIfNeeded: seekOffset)
        streamRequest = networkingClient.stream(request: urlRequest)
            .responseStream { [weak self] event in
                guard let self = self else { return }
                self.handleResponse(event: event)
            }
            .resume()

        metadataStreamProcessor.delegate = self
    }

    /// Opening probe (`Range: bytes=0-1`): learns the length,
    /// format and whether byte ranges work. Every outcome —
    /// response, transport failure, completion without a
    /// response, or no event at all within the watchdog — must
    /// settle the completion exactly once; the old version only
    /// handled `.response` and hung playback on any failure.
    private func initialRequest(
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        let urlRequest = fetchUrlForPartialContent(with: url)
        let task: NetworkDataStream = networkingClient.stream(request: urlRequest)
        probeTask = task
        let settleLock = NSLock()
        var settled = false
        var watchdog: DispatchWorkItem?
        let client = networkingClient
        let settle: (Result<Void, Error>) -> Void = { [weak self] result in
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            settled = true
            settleLock.unlock()
            watchdog?.cancel()
            task.cancel()
            client.remove(task: task)
            if self?.probeTask === task { self?.probeTask = nil }
            completion(result)
        }
        // A stalled socket may deliver no event at all; the
        // request timeout alone is an inactivity timer some
        // servers keep resetting, so bound the probe outright.
        let item = DispatchWorkItem {
            settle(.failure(RemoteAudioSourceError.probeFailed))
        }
        watchdog = item
        DispatchQueue.global(qos: .userInitiated)
            .asyncAfter(deadline: .now() + 15, execute: item)
        task.responseStream { [weak self] event in
            switch event {
            case let .response(urlResponse):
                guard let self else {
                    settle(.failure(RemoteAudioSourceError.probeFailed))
                    return
                }
                if let status = urlResponse?.statusCode, status >= 300 {
                    settle(.failure(NetworkError.serverError))
                    return
                }
                self.parseResponseHeader(response: urlResponse)
                // Only a 206 proves Range works. A 200 to
                // `bytes=0-1` proves it does not, even when the
                // response advertises Accept-Ranges.
                if urlResponse?.statusCode != 206 {
                    self.supportsSeek = false
                }
                settle(.success(()))
            case let .stream(.failure(error)):
                settle(.failure(error))
            case let .complete(event):
                settle(.failure(event.error
                                ?? RemoteAudioSourceError.probeFailed))
            case .stream(.success):
                // Data without a response event cannot be parsed
                // for length/format; do not wait for more.
                settle(.failure(RemoteAudioSourceError.probeFailed))
            }
        }.resume()
    }

    private func handleMp4Files() {
        mp4Restructure.optimizeIfNeeded { [weak self] result in
            guard let self else { return }
            switch result {
            case let .success(value):
                if let value {
                    self.addStreamOperation {
                        let audioCount = self.processAudio(data: value.initialData)
                        self.relativePosition += audioCount
                    }
                    self.doPerfomOpen(seek: value.mdatOffset)
                } else {
                    self.doPerfomOpen(seek: 0)
                }
            case let .failure(failure):
                self.delegate?.errorOccurred(source: self, error: failure)
            }
        }
    }

    // MARK: - Network Handle Methods

    private func handleResponse(event: NetworkDataStream.ResponseEvent) {
        switch event {
        case let .response(urlResponse):
            // Range was requested (seekOffset > 0) but the server
            // answered 200 from byte 0. Mark the source non-Range
            // (later seeks decode from byte 0) and fail this seek
            // visibly rather than feeding byte 0 as the offset.
            if seekOffset > 0, urlResponse?.statusCode == 200 {
                supportsSeek = false
                if let streamRequest {
                    streamRequest.cancel()
                    networkingClient.remove(task: streamRequest)
                }
                streamRequest = nil
                delegate?.errorOccurred(
                    source: self, error: RemoteAudioSourceError.rangeIgnored)
                return
            }
            if let status = urlResponse?.statusCode,
               status >= 300, status != 416 {
                // An error body is not audio: do not feed it to
                // the parser after reporting the error.
                if let streamRequest {
                    streamRequest.cancel()
                    networkingClient.remove(task: streamRequest)
                }
                streamRequest = nil
                handleStreamFailure(NetworkError.serverError)
                return
            }
            parseResponseHeader(response: urlResponse)
            streamOperationQueue.isSuspended = false
        case let .stream(.success(response)):
            handleSuccessfulStreamEvent(response: response)
        case let .stream(.failure(error)):
            handleStreamFailure(error)
        case let .complete(event):
            if let error = event.error {
                handleStreamFailure(error)
            } else {
                addCompletionOperation { [weak self] in
                    guard let self = self else { return }
                    self.delegate?.endOfFileOccurred(source: self)
                }
            }
        }
    }

    private func handleSuccessfulStreamEvent(response: NetworkDataStream.Response) {
        if let count = response.data?.count {
            bytesSinceFailure += count
            if bytesSinceFailure >= 512 * 1024 {
                bytesSinceFailure = 0
                retrierTimeout.reset()
            }
        }
        guard let audioData = response.data else {
            delegate?.errorOccurred(source: self, error: NetworkError.missingData)
            return
        }
        addStreamOperation { [weak self] in
            guard let self = self else { return }
            if self.shouldTryParsingIcycastHeaders {
                let (header, extractedAudio) = self.icycastHeadersProcessor.process(data: audioData)
                if let header = header {
                    self.shouldTryParsingIcycastHeaders = false
                    let parser = IcycastHeaderParser()
                    self.parsedHeaderOutput = parser.parse(input: header)
                    if let metadataStep = self.parsedHeaderOutput?.metadataStep {
                        self.metadataStreamProcessor.metadataAvailable(step: metadataStep)
                    }
                }
                let audioCount = self.processAudio(data: extractedAudio)
                self.relativePosition += audioCount
                return
            }
            let audioCount = self.processAudio(data: audioData)
            self.relativePosition += audioCount
        }
    }

    private func handleStreamFailure(_ error: Error) {
        bytesSinceFailure = 0
        if !netStatusService.isConnected {
            waitingForNetwork = true
            return
        }
        waitingForNetwork = false
        retryOnError(error)
    }

    /// Processing audio data, extracting metadata if needed.
    /// - Parameter data: The audio to be processed
    /// - Returns: An `Int` value representing the amount of audio data bytes.
    private func processAudio(data: Data) -> Int {
        if metadataStreamProcessor.canProcessMetadata {
            let extractedAudioData = metadataStreamProcessor.processMetadata(data: data)
            delegate?.dataAvailable(source: self, data: extractedAudioData)
            return extractedAudioData.count
        } else {
            delegate?.dataAvailable(source: self, data: data)
            return data.count
        }
    }

    private func parseResponseHeader(response: HTTPURLResponse?) {
        guard let response = response else { return }
        let httpStatusCode = response.statusCode
        let parser = HTTPHeaderParser()
        parsedHeaderOutput = parser.parse(input: response)

        if parsedHeaderOutput == nil {
            shouldTryParsingIcycastHeaders = true
            checkHTTP(statusCode: httpStatusCode)
            return
        }

        if httpStatusCode == 206 {
            supportsSeek = true
        } else if let acceptRanges = parser.value(forHTTPHeaderField: HeaderField.acceptRanges, in: response) {
            supportsSeek = acceptRanges != "none"
        }

        // check to see if we have metadata to process
        if let metadataStep = parsedHeaderOutput?.metadataStep {
            metadataStreamProcessor.metadataAvailable(step: metadataStep)
        }
        checkHTTP(statusCode: httpStatusCode)
    }

    private func checkHTTP(statusCode: Int) {
        // check for error
        if statusCode == 416 { // range not satisfied error
            if length >= 0 { seekOffset = length }
            delegate?.endOfFileOccurred(source: self)
        } else if statusCode >= 300 {
            delegate?.errorOccurred(
                source: self,
                error: NetworkError.serverError
            )
        }
    }

    private func buildUrlRequest(with url: URL, seekIfNeeded seekOffset: Int) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.networkServiceType = .avStreaming
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.timeoutInterval = 60
        urlRequest.httpMethod = httpMethod
        urlRequest.httpBody = httpBody

        for header in additionalRequestHeaders {
            urlRequest.addValue(header.value, forHTTPHeaderField: header.key)
        }
        BilibiliStreamHeaders.apply(to: &urlRequest)
        urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.addValue("1", forHTTPHeaderField: "Icy-MetaData")
        urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")

        if supportsSeek, seekOffset > 0 {
            urlRequest.addValue("bytes=\(seekOffset)-", forHTTPHeaderField: "Range")
        }
        return urlRequest
    }

    private func fetchUrlForPartialContent(with url: URL) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.networkServiceType = .avStreaming
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.timeoutInterval = 15
        urlRequest.httpMethod = httpMethod
        urlRequest.httpBody = httpBody

        for header in additionalRequestHeaders {
            urlRequest.addValue(header.value, forHTTPHeaderField: header.key)
        }
        BilibiliStreamHeaders.apply(to: &urlRequest)
        urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.addValue("1", forHTTPHeaderField: "Icy-MetaData")
        urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")
        urlRequest.addValue("bytes=0-1", forHTTPHeaderField: "Range")
        return urlRequest
    }

    private func retryOnError(_ error: Error) {
        let generation = openGeneration
        retrierTimeout.retry { [weak self] in
            guard let self, self.openGeneration == generation else { return }
            // Internal reconnect: must not restore the budget it
            // is spending, or the cap is unreachable.
            self.seek(at: self.supportsSeek ? self.position : 0,
                      resetRetryBudget: false)
        } onExhausted: { [weak self] in
            guard let self, self.openGeneration == generation else { return }
            self.delegate?.errorOccurred(source: self, error: error)
        }
    }

    // MARK: - Network Stream Operation Queue

    /// Schedules the given block on the stream operation queue
    ///
    /// - Parameter block: A closure to be executed
    private func addStreamOperation(_ block: @escaping () -> Void) {
        let operation = BlockOperation(block: block)
        operation.qualityOfService = .userInitiated
        streamOperationQueue.addOperation(operation)
    }

    /// Schedules the given block on the stream operation queue as a completion
    ///
    /// - Parameter block: A closure to be executed
    private func addCompletionOperation(_ block: @escaping () -> Void) {
        let operation = BlockOperation(block: block)
        operation.queuePriority = .veryLow
        streamOperationQueue.addOperation(operation)
    }
}

extension RemoteAudioSource: MetadataStreamSourceDelegate {
    func didReceiveMetadata(metadata: Result<[String: String], MetadataParsingError>) {
        guard case let .success(data) = metadata else { return }
        delegate?.metadataReceived(data: data)
    }
}
#endif
