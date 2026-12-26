import CommonCrypto
import Compression
import CryptoKit
import Foundation
import JavaScriptCore
import os.log
import Security

/// Runs one imported LX Music custom-source script in its own JavaScript
/// context. The script only sees `globalThis.lx` from `LXHostPreload`; network
/// access goes through an ephemeral, cookie-free session owned here.
///
/// All JavaScript runs on `queue`, so the context is never touched from two
/// threads at once.
///
/// Timeout isolation: a script stuck in a synchronous JS loop
/// blocks `queue` forever — JavaScriptCore has no public
/// interrupt — so a timeout scheduled *on* `queue` (the old
/// design) never fired, the caller hung, `close()` queued
/// behind the loop, and the store's serial load chain waited on
/// this script before loading any other: one bad script
/// poisoned every custom source. Watchdogs therefore run off
/// `queue`, continuations are resumed under a lock from any
/// thread, and a runtime whose queue stops answering is marked
/// poisoned: pending callers fail at once, new calls fail fast
/// instead of queueing behind the loop, and the store evicts
/// it so the next use builds a fresh context on a fresh queue.
/// The loop itself cannot be killed in-process; it is abandoned
/// on its own queue, which nothing else shares.
final class LXScriptRuntime: @unchecked Sendable {
    /// Platform code (`wy`, `tx`, `kg`, `kw`, `mg`, `qs`) → the quality
    /// tokens the script declares for `musicUrl`. The `qsvip` alias some
    /// scripts declare for Qishui is normalised to `qs`.
    typealias Capabilities = [String: [String]]

    /// What a script returned for `musicUrl`: the address plus any
    /// encryption marker it carried (`ekey` for QQ, `spade_a` for
    /// Qishui). The marker is passed through untouched — the custom
    /// chain has no decryption layer for script streams, so a marked
    /// address must never be played as if it were plain audio.
    struct MusicURLResult: Sendable, Equatable {
        let url: String
        var ekey: String? = nil
        var spadeA: String? = nil

        /// The marker's name, for diagnostics; the value itself is
        /// never written to logs or shown to the user.
        var encryptionMarker: String? {
            if ekey != nil { return "ekey" }
            if spadeA != nil { return "spade_a" }
            return nil
        }
    }

    struct UpdateNotice: Sendable, Equatable {
        let log: String
        let url: URL?
    }

    enum RuntimeError: LocalizedError {
        case unavailable
        case script(String)
        case initTimedOut
        case requestTimedOut
        case notLoaded

        var errorDescription: String? {
            switch self {
            case .unavailable: return String(localized: "无法创建脚本运行环境")
            case .script(let message): return message
            case .initTimedOut: return String(localized: "脚本初始化超时（12 秒内没完成，可能是它要连的服务器没响应），点「重新加载」可重试")
            case .requestTimedOut: return String(localized: "音源请求超时")
            case .notLoaded: return String(localized: "音源脚本未加载")
            }
        }
    }

    static let initTimeout: TimeInterval = 12
    /// One `musicUrl` call. Slow scripts chain several requests
    /// before answering; 15 seconds cut working ones off.
    static let callTimeout: TimeInterval = 20
    private static let log = Logger(subsystem: "com.5suodiaowei.heartbeat", category: "custom-source")
    private static let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    let name: String
    var onUpdateNotice: (@Sendable (UpdateNotice) -> Void)?

    private let queue = DispatchQueue(label: "com.5suodiaowei.heartbeat.custom-source")
    private let sessionConfiguration: URLSessionConfiguration
    private let key = UUID().uuidString
    private var context: JSContext?
    private var tasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    /// Queue-confined mirror of `closedFlag` for context paths.
    private var isClosed = false

    /// Guards everything a watchdog or cancellation may touch
    /// from off `queue`: the continuations and the closed /
    /// poisoned flags. Resuming happens outside the lock.
    private let stateLock = NSLock()
    private var initContinuation: CheckedContinuation<Capabilities, Error>?
    private var calls: [String: CheckedContinuation<MusicURLResult, Error>] = [:]
    private var closedFlag = false
    private var poisonedFlag = false

    /// True once the script's queue stopped answering (a
    /// synchronous loop). The store evicts a poisoned runtime
    /// instead of handing it out again.
    var isPoisoned: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return poisonedFlag
    }

    private var isUnavailable: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return closedFlag || poisonedFlag
    }

    init(name: String) {
        self.name = name
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        // One lx.request may use the whole call budget; the call
        // timeout above it is what bounds the script as a whole.
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        sessionConfiguration = configuration
    }


    /// Evaluates the script and waits for its `inited` event.
    func load(script: String, info: [String: String]) async throws -> Capabilities {
        guard !isUnavailable else { throw RuntimeError.notLoaded }
        // One runtime loads once; reject before arming a watchdog
        // that would otherwise govern the first load's deadline.
        guard !hasPendingInit else { throw CancellationError() }
        // Arm the watchdog before queueing, off `queue`: if the
        // script loops during evaluation the queue block below
        // never returns and nothing scheduled inside it can fire.
        armWatchdog(after: Self.initTimeout,
                    isPending: { [weak self] in self?.hasPendingInit ?? false },
                    expire: { [weak self] in
                        self?.finishInit(.failure(RuntimeError.initTimedOut))
                    },
                    timeoutError: .initTimedOut)
        // Cancellation must resume the continuation: without this,
        // unloading/reloading a script mid-init hung its load task
        // (and the row) in 加载中 forever.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Capabilities, Error>) in
            // Register before queueing so the watchdog sees the
            // pending init from the start, even if the queue
            // block itself is delayed. One runtime loads once: a
            // second load must not overwrite the first caller.
            stateLock.lock()
            let alreadyLoading = initContinuation != nil
            if !alreadyLoading { initContinuation = continuation }
            stateLock.unlock()
            guard !alreadyLoading else {
                continuation.resume(throwing: CancellationError())
                return
            }
            queue.async { [self] in
                guard !isClosed, !isUnavailable, context == nil else {
                    finishInit(.failure(CancellationError()))
                    return
                }
                guard let context = JSContext(virtualMachine: JSVirtualMachine()) else {
                    finishInit(.failure(RuntimeError.unavailable))
                    return
                }
                context.name = "Heartbeat custom source: \(name)"
                context.exceptionHandler = { [name] context, exception in
                    // Keep it readable through `context.exception`, like the default handler.
                    context?.exception = exception
                    Self.log.error("script=\(name, privacy: .public) exception=\(exception?.toString() ?? "", privacy: .public)")
                }
                self.context = context
                installHost(in: context)
                context.evaluateScript(LXHostPreload.script)
                context.objectForKeyedSubscript("__coda_setup__")?.call(withArguments: [key, info])
                if let error = takeException(context) {
                    finishInit(.failure(RuntimeError.script(String(localized: "运行环境初始化失败：\(error)"))))
                    return
                }
                context.evaluateScript(script)
                if let error = takeException(context) {
                    finishInit(.failure(RuntimeError.script(String(localized: "脚本错误：\(error)"))))
                    return
                }
                // No queue-side timeout here: the off-queue
                // watchdog armed in `load` owns the deadline, so
                // it fires even if evaluation never returned.
            }
            }
        } onCancel: {
            close()
        }
    }

    /// Asks the script for a playable URL.
    func musicURL(platform: String, quality: String, musicInfo: [String: Any]) async throws -> MusicURLResult {
        let id = UUID().uuidString
        let payload: [String: Any] = [
            "id": id, "source": platform, "action": "musicUrl",
            "info": ["type": quality, "musicInfo": musicInfo],
        ]
        guard !isUnavailable else { throw RuntimeError.notLoaded }
        // Off-queue watchdog, armed before queueing: a handler
        // that loops synchronously blocks `queue`, so a timeout
        // scheduled on `queue` after `callJS` would never exist.
        armWatchdog(after: Self.callTimeout,
                    isPending: { [weak self] in self?.hasPendingCall(id) ?? false },
                    expire: { [weak self] in
                        self?.finishCall(id, .failure(RuntimeError.requestTimedOut))
                    },
                    timeoutError: .requestTimedOut)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MusicURLResult, Error>) in
                // Register before queueing so the watchdog sees
                // the call even if the queue is already stuck
                // behind an earlier script invocation.
                stateLock.lock()
                calls[id] = continuation
                stateLock.unlock()
                queue.async { [self] in
                    guard hasPendingCall(id) else { return }
                    guard context != nil, !isClosed, !isUnavailable else {
                        finishCall(id, .failure(RuntimeError.notLoaded))
                        return
                    }
                    callJS("call", payload)
                }
            }
        } onCancel: {
            // Resume directly, not via `queue`: cancellation must
            // work precisely when the queue is stuck.
            finishCall(id, .failure(CancellationError()))
        }
    }

    /// Stops every request and releases the context. Pending
    /// callers are resumed immediately from the calling thread:
    /// queueing that behind a stuck script made unload/reload
    /// hang on exactly the scripts that needed unloading.
    func close() {
        stateLock.lock()
        closedFlag = true
        let initPending = initContinuation
        initContinuation = nil
        let pendingCalls = calls
        calls.removeAll()
        stateLock.unlock()
        initPending?.resume(throwing: RuntimeError.notLoaded)
        for continuation in pendingCalls.values {
            continuation.resume(throwing: RuntimeError.notLoaded)
        }
        queue.async { [self] in
            isClosed = true
            tasks.values.forEach { $0.task.cancel() }
            tasks.removeAll()
            context = nil
        }
    }

    // MARK: - Watchdog (off-queue timeout isolation)

    private var hasPendingInit: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return initContinuation != nil
    }

    private func hasPendingCall(_ id: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return calls[id] != nil
    }

    /// At the deadline, distinguish a slow script from a stuck
    /// one: ping `queue`; if it answers within the grace period
    /// the script is merely slow, so only that call/init times
    /// out and the runtime stays usable. If the ping never runs,
    /// the script is looping synchronously — poison the runtime
    /// so every pending and future caller fails fast and the
    /// store replaces it, instead of all of them queueing
    /// behind the loop one timeout at a time.
    private func armWatchdog(after timeout: TimeInterval,
                             isPending: @escaping () -> Bool,
                             expire: @escaping () -> Void,
                             timeoutError: RuntimeError) {
        DispatchQueue.global(qos: .userInitiated)
            .asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, isPending() else { return }
                let pingLock = NSLock()
                var pinged = false
                queue.async {
                    pingLock.lock()
                    pinged = true
                    pingLock.unlock()
                }
                DispatchQueue.global(qos: .userInitiated)
                    .asyncAfter(deadline: .now() + 2) { [weak self] in
                        guard let self, isPending() else { return }
                        pingLock.lock()
                        let queueAlive = pinged
                        pingLock.unlock()
                        if queueAlive {
                            // Only the call/init that hit its own
                            // deadline expires; younger pending
                            // calls keep their own budgets.
                            expire()
                        } else {
                            poison(with: timeoutError)
                        }
                    }
            }
    }

    /// The queue is dead. Fail everyone now, refuse new work,
    /// and let the store evict this runtime; the abandoned loop
    /// keeps only its own queue and context.
    private func poison(with error: RuntimeError) {
        stateLock.lock()
        guard !poisonedFlag else { stateLock.unlock(); return }
        poisonedFlag = true
        closedFlag = true
        let initPending = initContinuation
        initContinuation = nil
        let pendingCalls = calls
        calls.removeAll()
        stateLock.unlock()
        Self.log.error("script=\(self.name, privacy: .public) queue unresponsive, runtime poisoned and isolated")
        initPending?.resume(throwing: error)
        for continuation in pendingCalls.values {
            continuation.resume(throwing: error)
        }
        // Best-effort cleanup if the loop ever exits; never awaited.
        queue.async { [weak self] in
            guard let self else { return }
            isClosed = true
            tasks.values.forEach { $0.task.cancel() }
            tasks.removeAll()
            context = nil
        }
    }

    // MARK: - Completion helpers (any thread; context stays on queue)

    private func finishInit(_ result: Result<Capabilities, Error>) {
        stateLock.lock()
        let continuation = initContinuation
        initContinuation = nil
        stateLock.unlock()
        guard let continuation else { return }
        if case .failure = result {
            // Context teardown belongs on `queue`; if the queue
            // is stuck this simply never runs, which is fine —
            // the runtime is being discarded either way.
            queue.async { [weak self] in self?.context = nil }
        }
        continuation.resume(with: result)
    }

    private func finishCall(_ id: String, _ result: Result<MusicURLResult, Error>) {
        stateLock.lock()
        let continuation = calls.removeValue(forKey: id)
        stateLock.unlock()
        continuation?.resume(with: result)
    }

    private func takeException(_ context: JSContext) -> String? {
        guard let exception = context.exception else { return nil }
        context.exception = nil
        return exception.toString()
    }

    private func callJS(_ action: String, _ payload: Any) {
        guard let context, !isClosed,
              let function = context.objectForKeyedSubscript("__coda_native__"), !function.isUndefined,
              let json = Self.json(payload) else { return }
        function.call(withArguments: [key, action, json])
        if let error = takeException(context) {
            Self.log.error("script=\(self.name, privacy: .public) callback=\(action, privacy: .public) error=\(error, privacy: .public)")
        }
    }

    private static func json(_ value: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Host functions

    private func installHost(in context: JSContext) {
        let consoleLog: @convention(block) () -> Void = { [name] in
            let message = (JSContext.currentArguments() ?? []).compactMap { ($0 as? JSValue)?.toString() }.joined(separator: " ")
            Self.log.debug("script=\(name, privacy: .public) \(message, privacy: .public)")
        }
        let console = JSValue(newObjectIn: context)
        for level in ["log", "info", "warn", "error", "debug"] {
            console?.setObject(consoleLog, forKeyedSubscript: level as NSString)
        }
        context.setObject(console, forKeyedSubscript: "console" as NSString)

        let host = JSValue(newObjectIn: context)
        let call: @convention(block) (String, String, String) -> Void = { [weak self] key, action, payload in
            guard let self, key == self.key else { return }
            self.handle(action, payload)
        }
        let setTimeout: @convention(block) (String, Int, Double) -> Void = { [weak self] key, id, delay in
            guard let self, key == self.key else { return }
            self.queue.asyncAfter(deadline: .now() + .milliseconds(Int(min(max(0, delay), 600_000)))) { [weak self] in
                self?.callJS("timer", id)
            }
        }
        let md5: @convention(block) (String) -> String = { text in
            Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let aes: @convention(block) (String, String, String, String) -> String? = { data, key, iv, mode in
            Self.aesEncrypt(data: data, key: key, iv: iv, mode: mode)
        }
        let rsa: @convention(block) (String, String) -> String? = { data, key in
            Self.rsaEncrypt(data: data, publicKey: key)
        }
        let inflate: @convention(block) (String) -> String? = { data in
            Self.zlib(data: data, compress: false)
        }
        let deflate: @convention(block) (String) -> String? = { data in
            Self.zlib(data: data, compress: true)
        }
        host?.setObject(call, forKeyedSubscript: "call" as NSString)
        host?.setObject(setTimeout, forKeyedSubscript: "setTimeout" as NSString)
        host?.setObject(md5, forKeyedSubscript: "md5" as NSString)
        host?.setObject(aes, forKeyedSubscript: "aesEncrypt" as NSString)
        host?.setObject(rsa, forKeyedSubscript: "rsaEncrypt" as NSString)
        host?.setObject(inflate, forKeyedSubscript: "inflate" as NSString)
        host?.setObject(deflate, forKeyedSubscript: "deflate" as NSString)
        context.setObject(host, forKeyedSubscript: "__coda_host__" as NSString)
    }

    private func handle(_ action: String, _ payload: String) {
        let object = payload.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) }
        let data = object as? [String: Any] ?? [:]
        switch action {
        case "inited":
            let sources = data["sources"] as? [String: Any] ?? [:]
            var capabilities: Capabilities = [:]
            for (declared, value) in sources {
                guard let value = value as? [String: Any],
                      (value["actions"] as? [String] ?? []).contains("musicUrl") else { continue }
                // The preload already normalises qsvip → qs; do it
                // here too so a stored or future declaration under
                // the alias can never split into a second platform.
                let platform = declared == "qsvip" ? "qs" : declared
                let qualitys = value["qualitys"] as? [String] ?? []
                // Dedupe against the accumulating list, not the
                // pre-merge snapshot: a script declaring
                // ["flac", "flac"] used to keep both, and the
                // duplicate later crashed Dictionary(
                // uniqueKeysWithValues:) when musicInfo._types
                // was built from the declared tokens.
                var merged = capabilities[platform] ?? []
                for quality in qualitys where !merged.contains(quality) {
                    merged.append(quality)
                }
                capabilities[platform] = merged
            }
            finishInit(.success(capabilities))
        case "reply":
            guard let id = data["id"] as? String else { return }
            if data["ok"] as? Bool == true, let url = data["url"] as? String {
                // Encryption markers pass through untouched (capped
                // like the preload caps them); deciding what a
                // marked address means is the caller's job.
                func marker(_ key: String) -> String? {
                    guard let value = data[key] as? String, !value.isEmpty else { return nil }
                    return String(value.prefix(32_768))
                }
                finishCall(id, .success(MusicURLResult(url: url,
                                                       ekey: marker("ekey"),
                                                       spadeA: marker("spade_a") ?? marker("spadeA"))))
            } else {
                finishCall(id, .failure(RuntimeError.script(data["error"] as? String ?? String(localized: "音源没有返回有效地址"))))
            }
        case "request":
            perform(data)
        case "cancel":
            if let id = data["id"] as? String { tasks.removeValue(forKey: id)?.task.cancel() }
        case "updateAlert":
            let notice = UpdateNotice(log: data["log"] as? String ?? "",
                                      url: (data["updateUrl"] as? String).flatMap(URL.init(string:)))
            onUpdateNotice?(notice)
        default:
            break
        }
    }

    private func perform(_ data: [String: Any]) {
        guard let id = data["id"] as? String else { return }
        guard let address = data["url"] as? String, let url = URL(string: address),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            callJS("response", ["id": id, "error": "Invalid URL"])
            return
        }
        var request = URLRequest(url: url)
        // Script-supplied method/header names are untrusted: an
        // invalid header field (colon, newline) can raise an
        // NSException inside URLRequest and take the app down,
        // so only token-shaped names and single-line values pass.
        let method = (data["method"] as? String ?? "GET").uppercased()
        request.httpMethod = method.allSatisfy({ $0.isLetter }) && !method.isEmpty
            ? method : "GET"
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if let timeout = data["timeout"] as? Double, timeout > 0 { request.timeoutInterval = min(timeout / 1000, 60) }
        for (field, value) in data["headers"] as? [String: Any] ?? [:] {
            let text = String(describing: value)
            guard !field.isEmpty,
                  field.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
                  !text.contains("\n"), !text.contains("\r") else { continue }
            request.setValue(text, forHTTPHeaderField: field)
        }
        if let body = data["body"], !(body is NSNull) {
            if let text = body as? String {
                request.httpBody = Data(text.utf8)
            } else if JSONSerialization.isValidJSONObject(body) {
                request.httpBody = try? JSONSerialization.data(withJSONObject: body)
                if request.value(forHTTPHeaderField: "Content-Type") == nil {
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                }
            }
        } else if let form = (data["form"] as? [String: Any]) ?? (data["formData"] as? [String: Any]) {
            request.httpBody = Data(Self.formEncoded(form).utf8)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            }
        } else if let form = data["formData"] as? String {
            request.httpBody = Data(form.utf8)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            }
        }
        let binary = data["binary"] as? Bool == true
        // Stream the body with a hard cap instead of dataTask's
        // whole-body buffer: lx.request answers are API JSON, but
        // a script (28 of them race at once) pointing one at an
        // audio file or a hostile endpoint used to buffer the
        // entire response in memory per script — a jetsam peak
        // during playback. 16 MB is far beyond any API answer.
        // The token also stops a stale completion from removing
        // a newer request that reused the same id.
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            var body = Data()
            var http: HTTPURLResponse?
            var failure: Error?
            do {
                let collector = CappedResponseCollector(
                    limit: 16 * 1024 * 1024)
                let (data, response) = try await collector.load(
                    configuration: sessionConfiguration, request: request)
                body = data
                http = response as? HTTPURLResponse
            } catch {
                failure = error
            }
            let resultBody = body
            let resultHTTP = http
            let resultFailure = failure
            queue.async { [weak self] in
                guard let self, self.tasks[id]?.token == token else { return }
                self.tasks[id] = nil
                if let resultFailure {
                    self.callJS("response",
                                ["id": id, "error": resultFailure.localizedDescription])
                    return
                }
                var payload: [String: Any] = [
                    "statusCode": resultHTTP?.statusCode ?? 0,
                    "statusMessage": HTTPURLResponse.localizedString(
                        forStatusCode: resultHTTP?.statusCode ?? 0),
                    "headers": (resultHTTP?.allHeaderFields ?? [:])
                        .reduce(into: [String: String]()) {
                            $0[String(describing: $1.key).lowercased()]
                                = String(describing: $1.value)
                        },
                ]
                if binary {
                    payload["bodyBase64"] = resultBody.base64EncodedString()
                } else if let json = try? JSONSerialization.jsonObject(
                            with: resultBody, options: [.fragmentsAllowed]),
                          json is [String: Any] || json is [Any] {
                    payload["body"] = json
                } else {
                    payload["body"] = String(data: resultBody, encoding: .utf8)
                        ?? String(decoding: resultBody, as: UTF8.self)
                }
                self.callJS("response", ["id": id, "response": payload])
            }
        }
        tasks[id]?.task.cancel()
        tasks[id] = (token, task)
    }

    private static func formEncoded(_ form: [String: Any]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return form.map { key, value in
            let name = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let text = String(describing: value).addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            return "\(name)=\(text)"
        }.joined(separator: "&")
    }

    // MARK: - zlib for lx.utils (desktop LX has it; mobile never implemented it)

    /// Base64 in, base64 out, zlib (RFC 1950) framing like Node's zlib.
    /// The Compression framework's COMPRESSION_ZLIB is raw DEFLATE, so
    /// the two-byte header and Adler-32 trailer are handled here.
    static func zlib(data: String, compress: Bool) -> String? {
        guard let input = Data(base64Encoded: data), input.count <= 16 * 1024 * 1024 else { return nil }
        if compress {
            guard let raw = rawDeflate(input, compress: true) else { return nil }
            var out = Data([0x78, 0x9C])
            out.append(raw)
            var adler = adler32(input).bigEndian
            withUnsafeBytes(of: &adler) { out.append(contentsOf: $0) }
            return out.base64EncodedString()
        }
        // Accept zlib-framed and raw DEFLATE alike.
        if input.count > 6, input[0] & 0x0F == 8,
           let raw = rawDeflate(Data(input.dropFirst(2).dropLast(4)), compress: false) {
            return raw.base64EncodedString()
        }
        return rawDeflate(input, compress: false)?.base64EncodedString()
    }

    private static func rawDeflate(_ input: Data, compress: Bool) -> Data? {
        let capacity = compress ? input.count + 1024 : max(input.count * 4, 65_536)
        guard capacity <= 64 * 1024 * 1024 else { return nil }
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { out -> Int in
            input.withUnsafeBytes { bytes -> Int in
                guard let destination = out.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let source = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                return compress
                    ? compression_encode_buffer(destination, capacity, source, input.count, nil, COMPRESSION_ZLIB)
                    : compression_decode_buffer(destination, capacity, source, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        return output.prefix(written)
    }

    private static func adler32(_ data: Data) -> UInt32 {
        var a: UInt32 = 1
        var b: UInt32 = 0
        for byte in data {
            a = (a + UInt32(byte)) % 65_521
            b = (b + a) % 65_521
        }
        return (b << 16) | a
    }

    // MARK: - Crypto for lx.utils

    /// `aes-128-cbc` uses PKCS#7 padding; `aes-128-ecb` uses none, like LX.
    static func aesEncrypt(data: String, key: String, iv: String, mode: String) -> String? {
        guard let input = Data(base64Encoded: data), input.count <= 16 * 1024 * 1024,
              let keyData = Data(base64Encoded: key) else { return nil }
        let isCBC = mode.lowercased().contains("cbc")
        let ivData = isCBC ? (Data(base64Encoded: iv) ?? Data(count: kCCBlockSizeAES128)) : Data()
        var output = Data(count: input.count + kCCBlockSizeAES128)
        let outputCapacity = output.count
        var written = 0
        let options = CCOptions(isCBC ? kCCOptionPKCS7Padding : kCCOptionECBMode)
        let status = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { inBytes in
                keyData.withUnsafeBytes { keyBytes in
                    ivData.withUnsafeBytes { ivBytes in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), options,
                                keyBytes.baseAddress, keyData.count, isCBC ? ivBytes.baseAddress : nil,
                                inBytes.baseAddress, input.count, out.baseAddress, outputCapacity, &written)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return output.prefix(written).base64EncodedString()
    }

    /// Raw (no padding) RSA with a PEM or bare Base64 public key, like LX.
    static func rsaEncrypt(data: String, publicKey: String) -> String? {
        let body = publicKey
            .replacingOccurrences(of: "-----BEGIN PUBLIC KEY-----", with: "")
            .replacingOccurrences(of: "-----END PUBLIC KEY-----", with: "")
            .components(separatedBy: .whitespacesAndNewlines).joined()
        guard let input = Data(base64Encoded: data), var der = Data(base64Encoded: body) else { return nil }
        der = stripSubjectPublicKeyInfo(der)
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        guard let key = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil) else { return nil }
        let blockSize = SecKeyGetBlockSize(key)
        var padded = Data(count: max(0, blockSize - input.count))
        padded.append(input.suffix(blockSize))
        guard let encrypted = SecKeyCreateEncryptedData(key, .rsaEncryptionRaw, padded as CFData, nil) else { return nil }
        return (encrypted as Data).base64EncodedString()
    }

    /// SecKey wants PKCS#1; PEM public keys are usually X.509 SubjectPublicKeyInfo.
    private static func stripSubjectPublicKeyInfo(_ der: Data) -> Data {
        let bytes = [UInt8](der)
        // The SPKI header for RSA ends with the BIT STRING tag 0x03, length, 0x00.
        let rsaOID: [UInt8] = [0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01]
        guard let oidRange = bytes.firstRange(of: rsaOID) else { return der }
        var index = oidRange.upperBound
        while index < bytes.count, bytes[index] != 0x03 { index += 1 }
        guard index + 1 < bytes.count else { return der }
        index += 1
        if bytes[index] & 0x80 != 0 { index += Int(bytes[index] & 0x7f) }
        index += 2 // length byte and the unused-bits byte
        return index < bytes.count ? Data(bytes[index...]) : der
    }
}

/// Collects one lx.request response in chunks with a hard size
/// cap, cancelling the transfer the moment the cap is crossed
/// instead of buffering an unbounded body (see `perform`).
private final class CappedResponseCollector: NSObject,
    URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    private var data = Data()
    private var response: URLResponse?
    private var continuation:
        CheckedContinuation<(Data, URLResponse), Error>?
    private var task: URLSessionDataTask?
    private var finished = false

    init(limit: Int) { self.limit = limit }

    func load(configuration: URLSessionConfiguration,
              request: URLRequest) async throws -> (Data, URLResponse) {
        let session = URLSession(configuration: configuration,
                                 delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                self.continuation = continuation
                let task = session.dataTask(with: request)
                self.task = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            lock.lock()
            let task = self.task
            lock.unlock()
            task?.cancel()
        }
    }

    private func finish(_ result: Result<(Data, URLResponse), Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        self.response = response
        lock.unlock()
        if response.expectedContentLength > Int64(limit) {
            completionHandler(.cancel)
            finish(.failure(LXScriptRuntime.RuntimeError.script(
                String(localized: "音源响应过大，已中断"))))
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive chunk: Data) {
        lock.lock()
        data.append(chunk)
        let overLimit = data.count > limit
        lock.unlock()
        if overLimit {
            dataTask.cancel()
            finish(.failure(LXScriptRuntime.RuntimeError.script(
                String(localized: "音源响应过大，已中断"))))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        lock.lock()
        let collected = data
        let response = self.response ?? task.response
        lock.unlock()
        if let error {
            finish(.failure(error))
        } else if let response {
            finish(.success((collected, response)))
        } else {
            finish(.failure(LXScriptRuntime.RuntimeError.script(
                String(localized: "音源没有返回有效地址"))))
        }
    }
}
