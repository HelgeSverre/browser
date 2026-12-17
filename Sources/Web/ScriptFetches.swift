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
        let referrer: RequestReferrer?
        let method: FetchMethod
        let credentials: ScriptCredentials
        let policy: ResourceRequestPolicy
        let inspector: NetworkLog.Source?
    }

    /// A single reader can attach before or after EOF. Coalescing notifications
    /// bounds the queue even when an unclaimed body arrives in tiny fragments.
    final class Body: Sendable {
        let now: @Sendable () -> ContinuousClock.Instant
        private let buffer = Mutex(Data())
        private let signal = AsyncThrowingStream<Void, any Error>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )

        init(now: @escaping @Sendable () -> ContinuousClock.Instant) {
            self.now = now
        }

        func append(_ data: Data) {
            buffer.withLock { $0.append(data) }
            signal.continuation.yield()
        }

        func finish(_ failure: (any Error)? = nil) {
            if failure != nil { buffer.withLock { $0 = Data() } }
            signal.continuation.finish(throwing: failure)
        }

        private func take() -> Data {
            buffer.withLock { bytes in
                defer { bytes = Data() }
                return bytes
            }
        }

        func read(into compilation: WebAssemblyHost.Compilation?) async throws -> Data {
            for try await _ in signal.stream {
                try Task.checkCancellation()
                if let compilation { compilation.append(take()) }
            }
            try Task.checkCancellation()
            return take()
        }
    }

    struct Reader {
        let compilation: WebAssemblyHost.Compilation?
        let task: Task<Void, Never>
        let complete: (Result<Data, any Error>) throws -> Void
    }

    private enum Delivery: Sendable {
        case head(Response, Body)
        case finished
        case read(Data?)
    }

    private struct Reply: Sendable {
        let id: Int
        let delivery: Delivery
        let ready: ContinuousClock.Instant
    }

    private final class Inbox: Sendable {
        struct State {
            var remainingBytes = 32 * 1_024 * 1_024
            var replies: [Reply] = []
            var wake: (@Sendable () -> Void)?
        }
        let state = Mutex(State())

        var remainingBytes: Int { state.withLock { $0.remainingBytes } }

        func charge(_ count: Int) throws {
            try state.withLock {
                guard count <= $0.remainingBytes else { throw URLError(.dataLengthExceedsMaximum) }
                $0.remainingBytes -= count
            }
        }

        func post(_ reply: Reply) {
            let wake = state.withLock { state -> (@Sendable () -> Void)? in
                guard !Task.isCancelled else { return nil }
                state.replies.append(reply)
                return state.wake
            }
            wake?()
        }
    }

    private let inbox = Inbox()
    private var pending: [Request] = []
    private var active: [Int: Task<Void, Never>] = [:]
    private var promises: [Int: JSHostPromise] = [:]
    private var response: ScriptResponse?
    private var nextID = 0
    private(set) var readers: [Int: Reader] = [:]

    var hasPending: Bool { !pending.isEmpty || !active.isEmpty || !readers.isEmpty }
    var nextDeadline: ContinuousClock.Instant? {
        guard hasPending else { return nil }
        return inbox.state.withLock { $0.replies.first?.ready }
    }

    func observe(_ wake: AsyncStream<Void>.Continuation) {
        observe { wake.yield() }
    }

    func observe(_ wake: @escaping @Sendable () -> Void) {
        if hasPending { inbox.state.withLock { $0.wake = wake } }
    }

    func installResponse(in context: JSContext) {
        response = ScriptResponse(in: context)
    }

    func enqueue(
        _ promise: JSHostPromise,
        url: URL,
        client: URL,
        referrer: RequestReferrer?,
        method: FetchMethod,
        credentials: ScriptCredentials,
        policy: ResourceRequestPolicy,
        inspector: NetworkLog.Source? = nil
    ) throws {
        guard pending.count + active.count < 32, inbox.remainingBytes > 0 else {
            inspector?.begin(url, method: method.name).fail(URLError(.dataLengthExceedsMaximum))
            throw JSError.type("Fetch capacity exceeded")
        }
        nextID &+= 1
        promises[nextID] = promise
        pending.append(
            Request(
                id: nextID,
                url: url,
                client: client,
                referrer: referrer,
                method: method,
                credentials: credentials,
                policy: policy,
                inspector: inspector
            )
        )
    }

    /// Start at a task boundary, after any document.cookie writes have committed.
    func startPending(session: BrowserSession, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        while !pending.isEmpty && active.count < 6 {
            let request = pending.removeFirst()
            active[request.id] = Task { [inbox] in
                let body = Body(now: now)
                do {
                    let stream = try await session.fetchScriptStream(
                        request.url,
                        from: request.client,
                        credentials: request.credentials,
                        referrer: request.referrer,
                        requestPolicy: request.policy,
                        method: request.method,
                        inspector: request.inspector,
                        maxBytes: inbox.remainingBytes
                    )
                    try Task.checkCancellation()
                    inbox.post(Reply(id: request.id, delivery: .head(stream.head, body), ready: now()))
                    while let chunk = try await stream.next() {
                        try inbox.charge(chunk.count)
                        body.append(chunk)
                    }
                    body.finish()
                } catch {
                    body.finish(error)
                }
                inbox.post(Reply(id: request.id, delivery: .finished, ready: now()))
            }
        }
    }

    func read(
        _ body: Body,
        into compilation: WebAssemblyHost.Compilation?,
        complete: @escaping (Result<Data, any Error>) throws -> Void
    ) {
        nextID &+= 1
        let id = nextID
        let task = Task { [inbox] in
            let bytes = try? await body.read(into: compilation)
            inbox.post(Reply(id: id, delivery: .read(bytes), ready: body.now()))
        }
        readers[id] = Reader(compilation: compilation, task: task, complete: complete)
    }

    func deliver(before timer: ContinuousClock.Instant?, in context: JSContext) throws -> Bool {
        guard hasPending else { return false }
        let reply = inbox.state.withLock { state -> Reply? in
            guard let first = state.replies.first else { return nil }
            if let timer, timer < first.ready { return nil }
            return state.replies.removeFirst()
        }
        guard let reply else { return false }
        switch reply.delivery {
        case .head(let head, let body):
            guard let promise = promises.removeValue(forKey: reply.id), let response else { return false }
            try context.resolve(
                promise,
                with: response.value(for: head, body: body, fetches: self, in: context)
            )
        case .finished:
            active.removeValue(forKey: reply.id)
            if let promise = promises.removeValue(forKey: reply.id) {
                try context.reject(promise, typeError: "Failed to fetch")
            }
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
        for task in active.values { task.cancel() }
        for reader in readers.values { reader.task.cancel() }
        readers.removeAll()
        active.removeAll()
        pending.removeAll()
        promises.removeAll()
        inbox.state.withLock { $0 = Inbox.State() }
    }
}
