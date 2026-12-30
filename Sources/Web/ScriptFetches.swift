import Foundation
import JavaScript
import Networking
import Synchronization
import WebAssemblyBindings

/// Promise capabilities stay on the owning realm's executor. Only plain requests
/// and responses cross the boundary to the network session.
final class ScriptFetches {
    private struct Request: Sendable {
        let id: Int
        let url: URL
        let client: URL
        let topLevel: URL
        let referrer: RequestReferrer?
        let method: FetchMethod
        let headers: AuthorRequestHeaders
        let cacheMode: FetchCacheMode
        let fetchMode: ScriptFetchMode?
        let redirectMode: FetchRedirectMode
        let integrity: String
        let keepaliveLease: KeepaliveLease?
        let credentials: ScriptCredentials
        let policy: ResourceRequestPolicy
        let clientHints: ClientHintContext?
        let inspector: NetworkLog.Source?
        let notifyChunks: Bool
        let bodyByteCount: Int
        var observesUpload = false
    }

    enum Update {
        /// Only for a request that observes its upload. A server can answer before it has the whole body.
        case sent(RequestBodyProgress)
        case headers(Response)
        case bytes(Data)
        case complete
        case failure
        case policyFailure
        case timeout
    }

    enum Consumer {
        case promise(JSHostPromise, WindowFetchClient?)
        case stream((Update) throws -> Void)
    }

    /// A single reader can attach before or after EOF. Coalescing notifications
    /// bounds the queue even when an unclaimed body arrives in tiny fragments.
    final class Body: Sendable {
        let id: Int
        let now: @Sendable () -> ContinuousClock.Instant
        private let buffer = Mutex(Data())
        private let signal = AsyncThrowingStream<Void, any Error>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )

        init(id: Int, now: @escaping @Sendable () -> ContinuousClock.Instant) {
            self.id = id
            self.now = now
        }

        func append(_ data: Data) -> Bool {
            let first = buffer.withLock { bytes in
                let wasEmpty = bytes.isEmpty
                bytes.append(data)
                return wasEmpty
            }
            signal.continuation.yield()
            return first
        }

        func finish(_ failure: (any Error)? = nil) {
            if failure != nil { buffer.withLock { $0 = Data() } }
            signal.continuation.finish(throwing: failure)
        }

        fileprivate func take() -> Data {
            buffer.withLock { bytes in
                defer { bytes = Data() }
                return bytes
            }
        }

        func read(into compilation: WebAssemblyHost.Compilation?, chunk: (@Sendable (Data) -> Void)?)
            async throws -> Data
        {
            for try await _ in signal.stream {
                try Task.checkCancellation()
                if let compilation { compilation.append(take()) }
                if let chunk { chunk(take()) }
            }
            try Task.checkCancellation()
            return take()
        }
    }

    /// The transport counts a large body in many small steps. One outstanding
    /// notification carries the newest count.
    private final class Upload: Sendable {
        private let latest = Mutex<RequestBodyProgress?>(nil)

        func record(_ progress: RequestBodyProgress) -> Bool {
            latest.withLock { latest in
                guard latest != nil else {
                    latest = progress
                    return true
                }
                latest?.merge(progress)
                return false
            }
        }

        func take() -> RequestBodyProgress? {
            latest.withLock { latest in
                defer { latest = nil }
                return latest
            }
        }
    }

    struct Reader {
        let compilation: WebAssemblyHost.Compilation?
        let task: Task<Void, Never>
        let chunk: ((Data) throws -> Void)?
        let complete: (Result<Data, any Error>) throws -> Void
    }

    private enum Delivery: Sendable {
        case upload(Upload)
        case head(Response, Body?)
        case progress(Body)
        case finished(
            success: Bool,
            fatal: Bool = false,
            bodyByteCount: Int = 0,
            endTime: ContinuousClock.Instant? = nil,
            timing: NavigationFetchTiming? = nil
        )
        case read(Data?)
        case chunk(Data)
        case socket(ScriptWebSocket.Update)
    }

    private struct Reply: Sendable {
        let id: Int
        let delivery: Delivery
    }

    /// The realm schedules and delivers expirations. The producer also checks
    /// them so a late chunk cannot be folded into an earlier progress task.
    private final class Deadlines: Sendable {
        private let times = Mutex<[Int: ContinuousClock.Instant]>([:])

        var next: (key: Int, value: ContinuousClock.Instant)? {
            times.withLock { deadlines in
                deadlines.min { ($0.value, $0.key) < ($1.value, $1.key) }
            }
        }

        func set(_ id: Int, deadline: ContinuousClock.Instant?, now: ContinuousClock.Instant) {
            times.withLock { deadlines in
                // A timeout that has already elapsed cannot be extended by a late script task.
                if let previous = deadlines[id], previous <= now { return }
                deadlines[id] = deadline.map { max(now, $0) }
            }
        }

        func expired(_ id: Int, at instant: ContinuousClock.Instant) -> Bool {
            times.withLock { $0[id].map { $0 < instant } ?? false }
        }

        func remove(_ id: Int) {
            times.withLock { $0[id] = nil }
        }
    }

    fileprivate final class BeaconQuota: Sendable {
        private let inFlight = Mutex(0)

        func reserve(_ byteCount: Int) -> Bool {
            // W3C Beacon §3.1 & Fetch §4.1 keepalive quota: at most 64 KiB (65,536 bytes).
            inFlight.withLock { current in
                guard byteCount <= ScriptBeacon.maxPayloadBytes,
                    current <= ScriptBeacon.maxPayloadBytes - byteCount
                else { return false }
                current += byteCount
                return true
            }
        }

        func release(_ byteCount: Int) {
            guard byteCount > 0 else { return }
            inFlight.withLock { current in
                current = max(0, current - byteCount)
            }
        }
    }

    /// Idempotent reservation handle for a keepalive fetch sharing the 64 KiB `BeaconQuota`.
    final class KeepaliveLease: Sendable {
        private let quota: BeaconQuota
        private let remaining: Mutex<Int>

        fileprivate init(quota: BeaconQuota, byteCount: Int) {
            self.quota = quota
            self.remaining = Mutex(byteCount)
        }

        func release() {
            let amount = remaining.withLock { current in
                defer { current = 0 }
                return current
            }
            quota.release(amount)
        }

        deinit {
            release()
        }
    }

    func reserveKeepalive(byteCount: Int) -> KeepaliveLease? {
        guard beaconQuota.reserve(byteCount) else { return nil }
        return KeepaliveLease(quota: beaconQuota, byteCount: byteCount)
    }

    private struct ResourceRecord {
        let url: URL
        let client: URL
        let initiatorType: String
        let startTime: ContinuousClock.Instant
        let isLocal: Bool
        var head: Response?
    }

    private var deadlines = Deadlines()
    private var beaconQuota = BeaconQuota()
    private var keepaliveLeases: [Int: KeepaliveLease] = [:]
    private var pendingBeacons: [Request] = []
    private var inbox = DocumentInbox<Reply>()
    private var pending: [Request] = []
    private var active: [Int: Task<Void, Never>] = [:]
    private var consumers: [Int: Consumer] = [:]
    private var resourceRecords: [Int: ResourceRecord] = [:]
    weak var performance: PerformanceTimeline?
    var reporting: ReportingQueue?
    private var response: ScriptResponse?
    var requestPrototype: JSObject?
    var requestSettings: (() -> ScriptRequest.Settings)?
    var defaultReferrerPolicy: ReferrerPolicy?
    var parseDocument: ((Data, String, URL) -> JSValue)?
    var blobURLs = BlobURLStore.Environment()
    var now: @Sendable () -> ContinuousClock.Instant = { .now }
    private(set) weak var events: EventInterfaces?
    private(set) var streams: ScriptStreams.Readable?
    private(set) var bodyPrototypes: ScriptBlob.Prototypes?
    private weak var streamsContext: JSContext?
    private var aborts: [Int: FetchAbort] = [:]
    private var nextID = 0
    private(set) var readers: [Int: Reader] = [:]
    private var sockets: [Int: ScriptWebSocket.Registration] = [:]
    private var pendingSockets: [Int] = []
    private var eventSources: [Int: ScriptEventSource.Registration] = [:]

    var hasPending: Bool {
        !consumers.isEmpty || !active.isEmpty || !readers.isEmpty || !sockets.isEmpty || !eventSources.isEmpty
    }
    var nextDeadline: ContinuousClock.Instant? {
        guard hasPending else { return nil }
        let ready = inbox.nextDeadline
        guard let expiry = deadlines.next?.value else { return ready }
        return min(ready ?? expiry, expiry)
    }

    func observe(_ wake: AsyncStream<Void>.Continuation) {
        observe { wake.yield() }
    }

    func observe(_ wake: @escaping @Sendable () -> Void) {
        if hasPending { inbox.observe(wake) }
    }

    func ensureStreams() -> ScriptStreams.Readable {
        if let streams { return streams }
        guard let streamsContext else {
            preconditionFailure("Stream realm is not initialized")
        }
        let readable = ScriptStreams.install(in: streamsContext)
        streams = readable
        return readable
    }

    func installStreams(in context: JSContext, events: EventInterfaces) {
        self.events = events
        streamsContext = context
        ScriptStreams.registerLazyInstaller(in: context) { [weak self] in
            guard let self else { preconditionFailure("Stream realm closed") }
            return self.ensureStreams()
        }
        context.defineLazyGlobals(schema: LazyWebAPIs.streams) { [weak self] _ in
            _ = self?.ensureStreams()
        }
        bodyPrototypes = ScriptBlob.install(in: context) { [weak self] in
            guard let self else { preconditionFailure("Stream realm closed") }
            return self.ensureStreams()
        }
    }

    func installResponse(
        in context: JSContext,
        headers: JSObject,
        bodyPrototypes: ScriptBlob.Prototypes,
        settings: @escaping () -> ScriptRequest.Settings
    ) {
        response = ScriptResponse(
            in: context,
            streams: { [weak self] in
                guard let self else { preconditionFailure("Stream realm closed") }
                return self.ensureStreams()
            },
            headers: headers,
            bodyPrototypes: bodyPrototypes,
            settings: settings
        )
    }

    func makeResponseValue(for snapshot: ScriptResponse.Snapshot, in context: JSContext) throws -> JSValue {
        guard let response else { throw JSError.host("Response realm is not initialized") }
        return response.value(for: snapshot, in: context)
    }

    func makeRequestValue(for snapshot: ScriptRequest.Snapshot, in context: JSContext) throws -> JSValue {
        guard let requestPrototype, let events else {
            throw JSError.host("Request realm is not initialized")
        }
        return ScriptRequest.makeValue(
            for: snapshot,
            prototype: requestPrototype,
            in: context,
            events: events
        )
    }

    func resolveRequest(_ input: JSValue, in context: JSContext) throws -> ScriptRequest {
        if let existing = try? ScriptRequest.require(input) { return existing }
        return try convertRequest(input, in: context)
    }

    func convertRequest(_ input: JSValue, in context: JSContext) throws -> ScriptRequest {
        guard let events, let requestSettings else {
            throw JSError.host("Fetch realm is not initialized")
        }
        return try ScriptRequest(
            [input],
            in: context,
            events: events,
            streams: ensureStreams(),
            settings: requestSettings
        )
    }

    func startRequest(_ request: ScriptRequest, promise: JSHostPromise, in context: JSContext) throws {
        guard let requestSettings else { throw JSError.host("Fetch realm is not initialized") }
        let environment = requestSettings()
        try request.start(
            promise,
            with: self,
            in: context,
            settings: environment,
            defaultPolicy: defaultReferrerPolicy ?? environment.policy.referrerPolicy
        )
    }

    private final class FetchAbort: AbortAlgorithm {
        private weak var context: JSContext?
        private weak var fetches: ScriptFetches?
        private let signal: JSValue
        private let id: Int
        weak var state: ScriptResponse.State?
        weak var body: Body?
        weak var stream: ScriptStream?

        init(_ signal: JSValue, for id: Int, fetches: ScriptFetches, in context: JSContext) {
            self.signal = signal
            self.id = id
            self.context = context
            self.fetches = fetches
        }

        func visitReferences(_ graph: inout JSReferenceGraph) { graph.visit(signal) }

        func remove() {
            if case .object(let object) = signal {
                (object.hostState as? ScriptAbortSignal)?.remove(self)
            }
        }

        func abort(reason: JSValue) throws {
            guard let context, let fetches else { return }
            let consumer = fetches.consumers[id]
            fetches.cancel(id)
            if case .promise(let promise, _) = consumer {
                try context.reject(promise, because: JSStoredError.thrown(reason).error)
            } else {
                state?.abortError = .thrown(reason)
                body?.finish(CancellationError())
                try stream?.fail(JSStoredError.thrown(reason).error)
            }
        }
    }

    func observeAbort(_ signal: JSValue, for id: Int, in context: JSContext) throws {
        let abort = FetchAbort(signal, for: id, fetches: self, in: context)
        aborts[id] = abort
        do {
            try ScriptAbortSignal.require(signal, in: context).add(abort)
        } catch {
            cancel(id)
            throw error
        }
    }

    /// A buffered response is ready immediately but is still delivered as a
    /// networking task, so a synchronous abort can cancel it.
    func enqueueLocal(
        _ response: Response?,
        for consumer: Consumer,
        client: URL? = nil,
        initiatorType: String? = nil
    ) -> Int {
        nextID &+= 1
        consumers[nextID] = consumer
        guard let response else {
            inbox.post(Reply(id: nextID, delivery: .finished(success: false)), at: now())
            return nextID
        }
        if let client, let initiatorType {
            resourceRecords[nextID] = ResourceRecord(
                url: response.url,
                client: client,
                initiatorType: initiatorType,
                startTime: now(),
                isLocal: true
            )
        }
        inbox.post(Reply(id: nextID, delivery: .head(response, nil)), at: now())
        if case .stream = consumer {
            inbox.post(Reply(id: nextID, delivery: .finished(success: true)), at: now())
        }
        return nextID
    }

    @discardableResult
    func enqueue(
        _ consumer: Consumer,
        url: URL,
        client: URL,
        referrer: RequestReferrer?,
        method: FetchMethod,
        headers: AuthorRequestHeaders = .init(),
        cacheMode: FetchCacheMode = .default,
        credentials: ScriptCredentials,
        policy: ScriptPolicy,
        fetchMode: ScriptFetchMode = .cors,
        redirectMode: FetchRedirectMode = .follow,
        integrity: String = "",
        keepaliveLease: KeepaliveLease? = nil,
        initiatorType: String? = nil,
        observesUpload: Bool = false,
        context: JSContext
    ) -> Int {
        let position = PageConsole.position(in: context)
        let inspector = policy.network?.source(
            .fetch,
            from: client,
            position: position,
            policy: fetchMode == .sameOrigin && !matchesCSPOrigin(url, client)
                ? "Same-origin policy" : "Content Security Policy"
        )
        if let violation = policy.violatedConnectionPolicy(for: url) {
            reporting?.recordCSPViolation(
                documentURL: client.absoluteString,
                referrer: nil,
                blockedURL: url.absoluteString,
                effectiveDirective: violation.effectiveDirective,
                originalPolicy: violation.originalPolicy,
                sourceFile: position?.address,
                disposition: "enforce",
                statusCode: 0,
                lineNumber: position?.line,
                columnNumber: position?.column
            )
        }
        nextID &+= 1
        consumers[nextID] = consumer
        if let keepaliveLease {
            keepaliveLeases[nextID] = keepaliveLease
        }
        if let initiatorType {
            resourceRecords[nextID] = ResourceRecord(
                url: url,
                client: client,
                initiatorType: initiatorType,
                startTime: now(),
                isLocal: false
            )
        }
        let notifyChunks = if case .stream = consumer { true } else { false }
        pending.append(
            Request(
                id: nextID,
                url: url,
                client: client,
                topLevel: policy.ancestorURLs.last ?? client,
                referrer: referrer,
                method: method,
                headers: headers,
                cacheMode: cacheMode,
                fetchMode: fetchMode,
                redirectMode: redirectMode,
                integrity: integrity,
                keepaliveLease: keepaliveLease,
                credentials: credentials,
                policy: policy.connectionPolicy(
                    sameOriginOnly: fetchMode == .sameOrigin,
                    noCORS: fetchMode == .noCORS
                ),
                clientHints: policy.network?.clientHints,
                inspector: inspector,
                notifyChunks: notifyChunks,
                bodyByteCount: 0,
                observesUpload: observesUpload
            )
        )
        return nextID
    }

    @discardableResult
    func enqueueBeacon(
        url: URL,
        client: URL,
        referrer: RequestReferrer?,
        body: Data?,
        headers: AuthorRequestHeaders,
        policy: ScriptPolicy,
        context: JSContext
    ) -> Bool {
        let byteCount = body?.count ?? 0
        guard beaconQuota.reserve(byteCount) else { return false }
        let inspector = policy.network?.source(
            .fetch,
            from: client,
            position: PageConsole.position(in: context),
            policy: "Content Security Policy"
        )
        nextID &+= 1
        pendingBeacons.append(
            Request(
                id: nextID,
                url: url,
                client: client,
                topLevel: policy.ancestorURLs.last ?? client,
                referrer: referrer,
                method: .post(body),
                headers: headers,
                cacheMode: .default,
                fetchMode: nil,
                redirectMode: .follow,
                integrity: "",
                keepaliveLease: nil,
                credentials: .include,
                policy: policy.connectionPolicy(sameOriginOnly: false, type: .ping),
                clientHints: policy.network?.clientHints,
                inspector: inspector,
                notifyChunks: false,
                bodyByteCount: byteCount
            )
        )
        return true
    }

    func setDeadline(_ deadline: ContinuousClock.Instant?, for id: Int, now: ContinuousClock.Instant) {
        guard case .stream = consumers[id] else { return }
        deadlines.set(id, deadline: deadline, now: now)
    }

    func cancel(_ id: Int) {
        aborts.removeValue(forKey: id)?.remove()
        deadlines.remove(id)
        keepaliveLeases.removeValue(forKey: id)?.release()
        pending.removeAll { $0.id == id }
        active.removeValue(forKey: id)?.cancel()
        consumers.removeValue(forKey: id)
        resourceRecords.removeValue(forKey: id)
        inbox.removeAll { $0.id == id }
    }

    func register(_ socket: ScriptWebSocket, on object: JSObject) {
        nextID &+= 1
        let id = nextID
        sockets[id] = ScriptWebSocket.Registration(object)
        pendingSockets.append(id)
        socket.unregister = { [weak self] in
            self?.sockets[id] = nil
            self?.inbox.removeAll { $0.id == id }
        }
        socket.post = { [inbox, now] update in
            inbox.post(Reply(id: id, delivery: .socket(update)), at: now())
        }
    }

    func register(_ source: ScriptEventSource, on object: JSObject) -> Int {
        nextID &+= 1
        let id = nextID
        eventSources[id] = ScriptEventSource.Registration(object)
        source.unregister = { [weak self] in
            self?.eventSources[id] = nil
            self?.deadlines.remove(id)
        }
        return id
    }

    func scheduleReconnect(_ id: Int, after delay: Duration) {
        guard eventSources[id] != nil else { return }
        let instant = now()
        deadlines.set(id, deadline: instant + delay, now: instant)
    }

    /// Start at a task boundary, after any document.cookie writes have committed.
    func startPending(session: BrowserSession, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        if !pendingBeacons.isEmpty {
            let beacons = pendingBeacons
            pendingBeacons.removeAll(keepingCapacity: true)
            for request in beacons {
                let byteCount = request.bodyByteCount
                Task { [beaconQuota] in
                    defer { beaconQuota.release(byteCount) }
                    do {
                        let stream = try await session.fetchScriptStream(
                            request.url,
                            from: request.client,
                            topLevel: request.topLevel,
                            credentials: request.credentials,
                            referrer: request.referrer,
                            requestPolicy: request.policy,
                            method: request.method,
                            headers: request.headers,
                            cacheMode: request.cacheMode,
                            fetchMode: request.fetchMode,
                            inspector: request.inspector,
                            clientHints: request.clientHints
                        )
                        // Fire-and-forget: discard the response body immediately.
                        stream.cancel()
                    } catch {
                        // Beacon transmission failures are intentionally ignored per spec.
                    }
                }
            }
        }
        for id in pendingSockets { sockets[id]?.socket?.start(session: session) }
        pendingSockets.removeAll()
        while !pending.isEmpty && active.count < session.requestConcurrency {
            let request = pending.removeFirst()
            if request.notifyChunks && deadlines.expired(request.id, at: now()) { continue }
            let transfer: @Sendable () async -> Void = { [inbox, deadlines] in
                let body = Body(id: request.id, now: now)
                var bodyProgress: (@Sendable (RequestBodyProgress) -> Void)?
                if request.observesUpload {
                    let upload = Upload()
                    bodyProgress = { progress in
                        if !deadlines.expired(request.id, at: now()), upload.record(progress) {
                            inbox.post(Reply(id: request.id, delivery: .upload(upload)), at: now())
                        }
                    }
                }
                defer { request.keepaliveLease?.release() }
                do {
                    try Task.checkCancellation()
                    let stream = try await session.fetchScriptStream(
                        request.url,
                        from: request.client,
                        topLevel: request.topLevel,
                        credentials: request.credentials,
                        referrer: request.referrer,
                        requestPolicy: request.policy,
                        method: request.method,
                        headers: request.headers,
                        cacheMode: request.cacheMode,
                        fetchMode: request.fetchMode,
                        redirectMode: request.redirectMode,
                        inspector: request.inspector,
                        clientHints: request.clientHints,
                        bodyProgress: bodyProgress
                    )
                    try Task.checkCancellation()
                    if !request.integrity.isEmpty {
                        // Fetch §4.5: Subresource Integrity requires buffering the complete decoded body
                        // before resolving the fetch promise, and rejects opaque / opaque-redirect responses.
                        guard !stream.head.isOpaque && !stream.head.isOpaqueRedirect else {
                            stream.cancel()
                            throw BrowserSessionError.policyRejected
                        }
                        var buffered = Data()
                        if request.method == .head {
                            stream.cancel()
                        } else {
                            while let chunk = try await stream.next() {
                                buffered.append(chunk)
                            }
                        }
                        let verifiedHead = stream.head.withData(buffered)
                        try verifiedHead.verifyScriptIntegrity(request.integrity, from: request.client)
                        let content = request.method == .head ? nil : body
                        if !buffered.isEmpty { _ = content?.append(buffered) }
                        body.finish()
                        let endTime = now()
                        let completedTiming = stream.completedTiming()
                        inbox.post(
                            Reply(id: request.id, delivery: .head(verifiedHead, content)),
                            at: endTime
                        )
                        inbox.post(
                            Reply(
                                id: request.id,
                                delivery: .finished(
                                    success: true,
                                    bodyByteCount: buffered.count,
                                    endTime: endTime,
                                    timing: completedTiming
                                )
                            ),
                            at: endTime
                        )
                    } else if stream.head.isOpaqueRedirect {
                        stream.cancel()
                        body.finish()
                        let endTime = now()
                        let completedTiming = stream.completedTiming()
                        inbox.post(Reply(id: request.id, delivery: .head(stream.head, nil)), at: endTime)
                        inbox.post(
                            Reply(
                                id: request.id,
                                delivery: .finished(
                                    success: true,
                                    bodyByteCount: 0,
                                    endTime: endTime,
                                    timing: completedTiming
                                )
                            ),
                            at: endTime
                        )
                    } else {
                        let content = request.method == .head || stream.head.isOpaque ? nil : body
                        inbox.post(Reply(id: request.id, delivery: .head(stream.head, content)), at: now())
                        var receivedBytes = 0
                        while let chunk = try await stream.next() {
                            if request.notifyChunks && deadlines.expired(request.id, at: now()) {
                                throw URLError(.timedOut)
                            }
                            receivedBytes += chunk.count
                            // One outstanding notification per body, even for tiny wire fragments.
                            if content?.append(chunk) == true, request.notifyChunks {
                                inbox.post(Reply(id: request.id, delivery: .progress(body)), at: now())
                            }
                        }
                        body.finish()
                        let endTime = now()
                        let completedTiming = stream.completedTiming()
                        inbox.post(
                            Reply(
                                id: request.id,
                                delivery: .finished(
                                    success: true,
                                    bodyByteCount: receivedBytes,
                                    endTime: endTime,
                                    timing: completedTiming
                                )
                            ),
                            at: endTime
                        )
                    }
                } catch {
                    if !request.notifyChunks { body.finish(error) }
                    let fatal = error is BrowserSessionError
                    inbox.post(
                        Reply(id: request.id, delivery: .finished(success: false, fatal: fatal)),
                        at: now()
                    )
                }
            }
            if case .promise(_, let client?) = consumers[request.id] {
                // A cancelled producer cannot post to DocumentInbox. The owner
                // must notify the still-live calling realm when it closes.
                let failed: @Sendable () -> Void = { [inbox, id = request.id] in
                    inbox.post(Reply(id: id, delivery: .finished(success: false)), at: now())
                }
                if let task = client.start(transfer, onClose: failed) {
                    active[request.id] = task
                } else {
                    failed()
                }
            } else {
                active[request.id] = Task(operation: transfer)
            }
        }
    }

    @discardableResult
    func read(
        _ body: Body,
        into compilation: WebAssemblyHost.Compilation?,
        chunk: ((Data) throws -> Void)? = nil,
        complete: @escaping (Result<Data, any Error>) throws -> Void
    ) -> Int {
        nextID &+= 1
        let id = nextID
        let progress: (@Sendable (Data) -> Void)?
        if chunk != nil {
            progress = { [inbox] data in
                if !data.isEmpty { inbox.post(Reply(id: id, delivery: .chunk(data)), at: body.now()) }
            }
        } else {
            progress = nil
        }
        let task = Task { [inbox] in
            let bytes = try? await body.read(into: compilation, chunk: progress)
            inbox.post(Reply(id: id, delivery: .read(bytes)), at: body.now())
        }
        readers[id] = Reader(compilation: compilation, task: task, chunk: chunk, complete: complete)
        return id
    }

    /// The original stream remains the only transport reader after a tee.
    /// Its cancel algorithm runs once both live branches have cancelled.
    func connect(_ body: Body, to stream: ScriptStream) throws {
        let owner = try stream.controller
        aborts[body.id]?.stream = stream
        let reader = read(body, into: nil) { data in
            guard stream.readError == nil, !stream.readClosed else { return }
            try stream.enqueue(stream.context.makeUint8Array(copying: Array(data)))
        } complete: { result in
            guard let stream = owner.hostState as? ScriptStream,
                stream.readError == nil, !stream.readClosed
            else { return }
            switch result {
            case .failure(let error): try stream.fail(error)
            case .success:
                do {
                    try stream.closeReadable()
                    if stream.readClosed, let bytes = stream.bytes,
                        let view = try bytes.takeView(in: stream.context)
                    {
                        try bytes.respond(0, with: stream.context.bufferView(view), in: stream)
                    }
                } catch {
                    try stream.fail(error)
                }
            }
        }
        stream.cancelSource = { [weak self] in
            self?.cancel(body.id)
            self?.readers.removeValue(forKey: reader)?.task.cancel()
            self?.inbox.removeAll { $0.id == reader }
        }
    }

    func deliver(
        before timer: ContinuousClock.Instant?,
        now: ContinuousClock.Instant = .now,
        in context: JSContext
    ) throws -> Bool {
        guard hasPending else { return false }
        let expiry = deadlines.next
        let cutoff = min(now, timer ?? now)
        // A completed response already in the inbox wins through the deadline,
        // even when a long script delayed the document's next networking task.
        let limit = min(cutoff, expiry?.value ?? cutoff)
        guard let reply = inbox.take(before: limit)?.message else {
            guard let expiry, expiry.value <= cutoff else { return false }
            if case .stream(let update) = consumers[expiry.key] {
                cancel(expiry.key)
                try update(.timeout)
                return true
            }
            if let entry = eventSources[expiry.key] {
                deadlines.remove(expiry.key)
                if let object = entry.object {
                    entry.source?.reconnect(on: object, in: context)
                } else {
                    eventSources[expiry.key] = nil
                }
                return true
            }
            return false
        }
        switch reply.delivery {
        case .socket(let update):
            if let entry = sockets[reply.id], let object = entry.object, let events, let bodyPrototypes {
                try entry.socket?.deliver(
                    update,
                    on: object,
                    in: context,
                    events: events,
                    blobPrototype: bodyPrototypes.blob
                )
            }
        case .upload(let upload):
            if case .stream(let update) = consumers[reply.id], let progress = upload.take() {
                try update(.sent(progress))
            }
        case .head(let head, let body):
            if var record = resourceRecords[reply.id] {
                if record.isLocal {
                    resourceRecords.removeValue(forKey: reply.id)
                    performance?.recordResource(
                        requestURL: record.url,
                        client: record.client,
                        response: head,
                        initiatorType: record.initiatorType,
                        startTime: record.startTime,
                        endTime: now,
                        decodedSize: head.data.count
                    )
                } else {
                    record.head = head
                    resourceRecords[reply.id] = record
                }
            }
            if case .stream(let update) = consumers[reply.id] {
                if head.data.isEmpty {
                    try update(.headers(head))
                } else {
                    // Deliver a buffered body like a network chunk, keeping only metadata on the request.
                    try update(.headers(head.withData(Data())))
                    try update(.bytes(head.data))
                }
            } else if case .promise(let promise, let owner) = consumers.removeValue(forKey: reply.id),
                let response
            {
                keepaliveLeases.removeValue(forKey: reply.id)?.release()
                if let owner, !owner.isActive {
                    cancel(reply.id)
                    try context.reject(promise, typeError: "The document is no longer active")
                    return true
                }
                let value = response.value(for: head, body: body, fetches: self, in: context)
                if active[reply.id] == nil {
                    aborts.removeValue(forKey: reply.id)?.remove()
                } else if let abort = aborts[reply.id] {
                    abort.state = try ScriptResponse.require(value)
                    abort.body = body
                }
                try context.resolve(promise, with: value)
            }
        case .progress(let body):
            if case .stream(let update) = consumers[reply.id] { try update(.bytes(body.take())) }
        case .finished(let success, let fatal, let bodyByteCount, let endTime, let timing):
            aborts.removeValue(forKey: reply.id)?.remove()
            deadlines.remove(reply.id)
            keepaliveLeases.removeValue(forKey: reply.id)?.release()
            active.removeValue(forKey: reply.id)
            let record = resourceRecords.removeValue(forKey: reply.id)
            if success, let record, let head = record.head {
                performance?.recordResource(
                    requestURL: record.url,
                    client: record.client,
                    response: head,
                    initiatorType: record.initiatorType,
                    startTime: record.startTime,
                    endTime: endTime ?? now,
                    decodedSize: bodyByteCount,
                    timing: timing
                )
            }
            switch consumers.removeValue(forKey: reply.id) {
            case .stream(let update):
                try update(success ? .complete : (fatal ? .policyFailure : .failure))
            case .promise(let promise, _): try context.reject(promise, typeError: "Failed to fetch")
            case nil: break
            }
        case .chunk(let bytes):
            try readers[reply.id]?.chunk?(bytes)
        case .read(let bytes):
            guard let reader = readers.removeValue(forKey: reply.id) else { return false }
            if let bytes {
                try reader.complete(.success(bytes))
            } else {
                try reader.complete(.failure(JSError.type("Failed to read response body")))
            }
        }
        return true
    }

    func cancelAll() {
        for entry in eventSources.values { entry.source?.discard() }
        eventSources.removeAll()
        for entry in sockets.values { entry.socket?.discard() }
        sockets.removeAll()
        pendingSockets.removeAll()
        blobURLs.close()
        for abort in aborts.values { abort.remove() }
        aborts.removeAll()
        for task in active.values { task.cancel() }
        for reader in readers.values { reader.task.cancel() }
        readers.removeAll()
        active.removeAll()
        pending.removeAll()
        for beacon in pendingBeacons { beaconQuota.release(beacon.bodyByteCount) }
        pendingBeacons.removeAll()
        for lease in keepaliveLeases.values { lease.release() }
        keepaliveLeases.removeAll()
        consumers.removeAll()
        resourceRecords.removeAll()
        reporting?.close()
        reporting = nil
        inbox = DocumentInbox()
        deadlines = Deadlines()
    }
}
