import DOM
import Foundation
import JavaScript
import Networking
import Synchronization

package typealias WorkerScriptLoader = @Sendable (URL) async throws -> String

/// The two realms share only structured clones and the wake signal. Messages
/// sent before startup are drained under the same lock as later submissions.
final class WorkerMailbox: Sendable {
    private struct State {
        var pending: [JSStructuredClone]? = []
        var events: [(event: DedicatedWorkerEvent, bytes: Int)] = []
        var queuedBytes = 0
        var sender: DispatchSemaphore?
        var wake: AsyncStream<Void>.Continuation?
        var closed = false

        mutating func resumeSender() {
            sender?.signal()
            sender = nil
        }
    }

    private let capacity: Int
    private let byteCapacity: Int
    private let state = Mutex(State())

    init(capacity: Int, byteCapacity: Int = 2 * JSStructuredCloneLimits.default.maximumBytes) {
        self.capacity = capacity
        self.byteCapacity = byteCapacity
    }

    func post(_ clone: JSStructuredClone, to runtime: DedicatedWorkerRuntime) throws {
        try state.withLock { state in
            guard !state.closed else { return }
            if let count = state.pending?.count {
                guard count < capacity else {
                    throw JSError.budgetExceeded("Worker startup queue is full")
                }
                state.pending?.append(clone)
            } else {
                try runtime.post(clone)
            }
        }
    }

    func start(_ runtime: DedicatedWorkerRuntime) throws {
        try state.withLock { state in
            guard !state.closed, let pending = state.pending else { return }
            state.pending = nil
            for clone in pending { try runtime.post(clone) }
        }
    }

    /// Only the worker's serial dispatch queue sends here. Wait outside the lock
    /// so the owner can take a reply or shut down even during a long burst.
    func send(_ event: DedicatedWorkerEvent) throws {
        let bytes: Int =
            switch event {
            case .message(let clone): clone.storageBytes
            case .scriptError(let error): error.message.utf8.count + error.filename.utf8.count
            case .startupError: 0
            }
        guard capacity > 0, bytes <= byteCapacity else {
            throw JSHostException("QuotaExceededError", "Worker message exceeds queue capacity")
        }
        while true {
            var sender: DispatchSemaphore?
            let wake = try state.withLock { state -> AsyncStream<Void>.Continuation? in
                guard !state.closed else { throw JSHostException("InvalidStateError", "Worker is closed") }
                guard state.events.count < capacity, bytes <= byteCapacity - state.queuedBytes else {
                    sender = DispatchSemaphore(value: 0)
                    state.sender = sender
                    return nil
                }
                state.events.append((event, bytes))
                state.queuedBytes += bytes
                return state.wake
            }
            guard let sender else {
                wake?.yield()
                return
            }
            sender.wait()
        }
    }

    func observe(_ wake: AsyncStream<Void>.Continuation) {
        state.withLock { if !$0.closed { $0.wake = wake } }
    }

    func take() -> DedicatedWorkerEvent? {
        state.withLock { state in
            guard !state.events.isEmpty else { return nil }
            let next = state.events.removeFirst()
            state.queuedBytes -= next.bytes
            state.resumeSender()
            return next.event
        }
    }

    var hasEvents: Bool { state.withLock { !$0.events.isEmpty } }
    var isBackpressured: Bool { state.withLock { $0.sender != nil } }
    var finished: Bool { state.withLock { $0.closed && $0.events.isEmpty } }

    func close(discardEvents: Bool = false, startupFailed: Bool = false) {
        let wake = state.withLock { state in
            if discardEvents {
                state.events.removeAll()
                state.queuedBytes = 0
            } else if !state.closed, startupFailed {
                // Reserve a final startup error without blocking the asynchronous loader.
                state.events.append((.startupError, 0))
            }
            state.pending = nil
            state.closed = true
            state.resumeSender()
            defer { state.wake = nil }
            return state.wake
        }
        wake?.yield()
    }
}

/// Worker-specific handlers use the same listener registry as the rest of their realm.
final class WorkerEvents {
    private let object: JSObject
    private let events: EventInterfaces

    init(object: JSObject, events: EventInterfaces) {
        self.object = object
        self.events = events
        let target = DOMEventTarget()
        object.hostState = target
        for type in ["message", "messageerror", "error"] {
            events.listeners.installHandler(type, on: object, target: target)
        }
    }

    func deliver(_ clone: JSStructuredClone, in context: JSContext) throws {
        let data: JSValue
        do {
            data = try context.reconstructStructuredClone(clone)
        } catch is JSStructuredCloneError {
            try events.dispatchMessage("messageerror", on: object, data: .null)
            return
        }
        try events.dispatchMessage("message", on: object, data: data)
    }

    func startupFailed() throws {
        try events.dispatch(DOMEvent(type: "error"), on: object)
    }

    func dispatchError(_ info: ScriptErrorInfo, error: JSValue = .null) throws -> Bool {
        try events.dispatchError(info, on: object, error: error)
    }

    func reportToOwner(_ info: ScriptErrorInfo, in context: JSContext, console: PageConsole?) throws {
        if try dispatchError(info), try events.dispatchError(info, on: context.globalObject) {
            console?.append(
                .error,
                .exception,
                info.message,
                position: info.filename.isEmpty
                    ? nil : .init(address: info.filename, line: Int(info.line), column: Int(info.column))
            )
        }
    }
}

private final class WorkerEndpoint {
    let mailbox: WorkerMailbox
    private let runtime: DedicatedWorkerRuntime
    private let events: WorkerEvents
    private let console: PageConsole?
    private var pending: WorkerRequest?
    private var loading: Task<Void, Never>?
    private let imports = WorkerScriptFetch()

    init(
        context: JSContext,
        object: JSObject,
        interfaces: EventInterfaces,
        request: WorkerRequest
    ) {
        let limits = DedicatedWorkerLimits()
        let mailbox = WorkerMailbox(capacity: limits.maximumPendingTasks)
        self.mailbox = mailbox
        let runtime = DedicatedWorkerRuntime(
            limits: limits,
            isSecureContext: request.policy.isSecureContext,
            onClose: { mailbox.close() },
            emit: { try mailbox.send($0) }
        )
        self.runtime = runtime
        console = request.policy.network?.console
        events = WorkerEvents(object: object, events: interfaces)
        pending = request
        object.defineHostFunction("postMessage") { [weak self, weak context] arguments in
            guard let self, let context else { return .undefined }
            try context.cloneMessage(arguments) { clone in
                try self.mailbox.post(clone, to: self.runtime)
            }
            return .undefined
        }
        object.defineHostFunction("terminate") { [weak self] _ in
            self?.terminate()
            return .undefined
        }
    }

    func start(session: BrowserSession) {
        guard let request = pending else { return }
        pending = nil
        loading = Task { [imports, runtime, mailbox] in
            do {
                let script = try await request.load(session: session, imports: imports)
                try Task.checkCancellation()
                switch await runtime.run(script) {
                case .value: try mailbox.start(runtime)
                case .failure(let error): throw error
                case .terminated: return
                }
            } catch {
                if !Task.isCancelled {
                    mailbox.close(startupFailed: true)
                }
                runtime.terminate()
            }
        }
    }

    func terminate() {
        pending = nil
        loading?.cancel()
        imports.cancel()
        mailbox.close(discardEvents: true)
        runtime.terminate()
    }

    func deliver(in context: JSContext) throws {
        guard let event = mailbox.take() else { return }
        switch event {
        case .message(let clone):
            try events.deliver(clone, in: context)
        case .startupError:
            try events.startupFailed()
        case .scriptError(let error):
            try events.reportToOwner(error, in: context, console: console)
        }
    }
}

final class WorkerHost {
    private let context: JSContext
    private let events: EventInterfaces
    private var endpoints: [WorkerEndpoint] = []

    init(
        context: JSContext,
        base: URL,
        events: EventInterfaces? = nil,
        policy: (() -> ScriptPolicy)? = nil,
        loader: WorkerScriptLoader? = nil
    ) {
        self.context = context
        self.events = events ?? EventInterfaces(context: context)
        _ = context.installHostInterface("Worker", length: 1, inheriting: self.events.targetPrototype) {
            [weak self] object, arguments in
            guard let self, let argument = arguments.first else {
                throw JSError.type("Worker requires a URL")
            }
            let text = try self.context.string(argument)
            let options = try WorkerOptions(arguments.dropFirst().first, in: self.context)
            guard text.utf8.count <= 65_536, let url = URL(string: text, relativeTo: base)?.absoluteURL else {
                throw JSHostException("SyntaxError", "Invalid worker URL")
            }
            endpoints.removeAll { $0.mailbox.finished }
            guard endpoints.count < 32 else { throw JSError.budgetExceeded("Too many workers") }
            endpoints.append(
                WorkerEndpoint(
                    context: self.context,
                    object: object,
                    interfaces: self.events,
                    request: WorkerRequest(
                        url: url,
                        owner: base,
                        options: options,
                        policy: policy?() ?? ScriptPolicy(documentURL: base, headerValues: []),
                        loader: loader
                    )
                )
            )
        }
    }

    /// Start after the owner task commits its synchronous cookie writes.
    func startPending(session: BrowserSession) {
        for endpoint in endpoints { endpoint.start(session: session) }
    }

    func observe(_ wake: AsyncStream<Void>.Continuation) {
        for endpoint in endpoints { endpoint.mailbox.observe(wake) }
    }

    var hasPending: Bool { endpoints.contains { !$0.mailbox.finished } }
    var hasEvents: Bool { endpoints.contains { $0.mailbox.hasEvents } }
    var hasBlockedWorker: Bool { endpoints.contains { $0.mailbox.isBackpressured } }

    func deliverNext() throws -> Bool {
        guard let index = endpoints.firstIndex(where: { $0.mailbox.hasEvents }) else { return false }
        let endpoint = endpoints.remove(at: index)
        endpoints.append(endpoint)
        try endpoint.deliver(in: context)
        return true
    }

    func close() {
        for endpoint in endpoints { endpoint.terminate() }
        endpoints.removeAll()
    }

    deinit { close() }
}
