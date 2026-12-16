import Foundation
import JavaScript
import Networking
import Synchronization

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

    private struct Reply: Sendable {
        let id: Int
        let response: Response?
        let ready: ContinuousClock.Instant
    }

    private final class Inbox: Sendable {
        struct State {
            var replies: [Reply] = []
            var wake: (@Sendable () -> Void)?
        }
        let state = Mutex(State())

        func post(_ reply: Reply) {
            let wake = state.withLock {
                $0.replies.append(reply)
                return $0.wake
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
    private var remainingBytes = 32 * 1_024 * 1_024

    var hasPending: Bool { !promises.isEmpty }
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
        guard promises.count < 32, remainingBytes > 0 else {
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
                let response = try? await session.fetchScriptResource(
                    request.url,
                    from: request.client,
                    credentials: request.credentials,
                    referrer: request.referrer,
                    requestPolicy: request.policy,
                    method: request.method,
                    inspector: request.inspector
                )
                guard !Task.isCancelled else { return }
                inbox.post(Reply(id: request.id, response: response, ready: now()))
            }
        }
    }

    func deliver(before timer: ContinuousClock.Instant?, in context: JSContext) throws -> Bool {
        guard hasPending else { return false }
        let reply = inbox.state.withLock { state -> Reply? in
            guard let first = state.replies.first else { return nil }
            if let timer, timer < first.ready { return nil }
            return state.replies.removeFirst()
        }
        guard let reply, let promise = promises.removeValue(forKey: reply.id) else { return false }
        active.removeValue(forKey: reply.id)
        if let result = reply.response, result.data.count <= remainingBytes, let response {
            remainingBytes -= result.data.count
            try context.resolve(promise, with: response.value(for: result, in: context))
        } else {
            try context.reject(promise, typeError: "Failed to fetch")
        }
        return true
    }

    func cancelAll() {
        for task in active.values { task.cancel() }
        active.removeAll()
        pending.removeAll()
        promises.removeAll()
        inbox.state.withLock { $0 = Inbox.State() }
    }
}
