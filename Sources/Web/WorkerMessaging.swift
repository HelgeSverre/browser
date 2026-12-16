import DOM
import Foundation
import JavaScript
import Networking
import Synchronization

package typealias WorkerScriptLoader = @Sendable (URL) async throws -> String

/// The two realms share only structured clones and the wake signal. Messages
/// sent before startup are drained under the same lock as later submissions.
private final class WorkerMailbox: Sendable {
    private struct State {
        var pending: [JSStructuredClone]? = []
        var events: [DedicatedWorkerEvent] = []
        var wake: AsyncStream<Void>.Continuation?
        var closed = false
    }

    private let capacity: Int
    private let state = Mutex(State())

    init(capacity: Int) {
        self.capacity = capacity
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

    func append(_ event: DedicatedWorkerEvent) {
        let wake = state.withLock { state -> AsyncStream<Void>.Continuation? in
            guard !state.closed, state.events.count < capacity else { return nil }
            state.events.append(event)
            return state.wake
        }
        wake?.yield()
    }

    func observe(_ wake: AsyncStream<Void>.Continuation) {
        state.withLock { if !$0.closed { $0.wake = wake } }
    }

    func take() -> DedicatedWorkerEvent? {
        state.withLock { $0.events.isEmpty ? nil : $0.events.removeFirst() }
    }

    var hasEvents: Bool { state.withLock { !$0.events.isEmpty } }
    var finished: Bool { state.withLock { $0.closed && $0.events.isEmpty } }

    func close(discardEvents: Bool = false) {
        let wake = state.withLock { state in
            if discardEvents { state.events.removeAll() }
            state.pending = nil
            state.closed = true
            defer { state.wake = nil }
            return state.wake
        }
        wake?.yield()
    }
}

/// One listener registry per worker endpoint, confined to its own JS realm.
final class WorkerEvents {
    private let context: JSContext
    private let object: JSObject
    private let target = DOMEventTarget()
    private let messagePrototype: JSObject
    private var current: JSObject?
    private var exception: Error?
    private lazy var listeners = ScriptEventListeners(context: context) { [weak self] callback, _ in
        guard let self, let current else { return }
        do {
            try context.invoke(callback, this: .object(object), arguments: [.object(current)])
        } catch {
            if exception == nil { exception = error }
        }
    }

    init(context: JSContext, object: JSObject, messagePrototype: JSObject) {
        self.context = context
        self.object = object
        self.messagePrototype = messagePrototype
        listeners.install(on: object, target: target)
        for type in ["message", "messageerror", "error"] {
            listeners.installHandler(type, on: object, target: target)
        }
    }

    func dispatch(_ type: String, data: JSValue) throws {
        let event = DOMEvent(type: type)
        let value: JSObject
        if type == "error" {
            value = try context.makeObject()
            value["message"] = data
        } else {
            value = context.makeHostObject(prototype: messagePrototype)
            value["data"] = data
            value["origin"] = .string("")
            value["source"] = .null
        }
        value["type"] = .string(type)
        value["target"] = .object(object)
        value.defineAccessor("currentTarget") { [weak object] in
            guard let object, event.currentTarget != nil else { return .null }
            return .object(object)
        }
        value.defineHostFunction("stopImmediatePropagation") { _ in
            event.stopImmediatePropagation()
            return .undefined
        }
        current = value
        defer {
            current = nil
            exception = nil
        }
        try target.dispatchEvent(event)
        if let exception { throw exception }
    }
}

private final class WorkerEndpoint {
    let mailbox: WorkerMailbox
    private let runtime: DedicatedWorkerRuntime
    private let events: WorkerEvents
    private var pending: WorkerRequest?
    private var loading: Task<Void, Never>?
    private let imports = WorkerScriptFetch()

    init(
        context: JSContext,
        object: JSObject,
        messagePrototype: JSObject,
        request: WorkerRequest
    ) {
        let limits = DedicatedWorkerLimits()
        let mailbox = WorkerMailbox(capacity: limits.maximumPendingTasks)
        self.mailbox = mailbox
        let runtime = DedicatedWorkerRuntime(
            limits: limits,
            onClose: { mailbox.close() },
            emit: { mailbox.append($0) }
        )
        self.runtime = runtime
        events = WorkerEvents(context: context, object: object, messagePrototype: messagePrototype)
        pending = request
        object.defineHostFunction("postMessage") { [weak self, weak context] arguments in
            guard let self, let context else { return .undefined }
            let clone = try context.cloneMessage(arguments.first ?? .undefined)
            try self.mailbox.post(clone, to: self.runtime)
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
                    mailbox.append(
                        .scriptError(error as? JSError ?? .host("Worker script could not be loaded"))
                    )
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
            do {
                try events.dispatch("message", data: context.reconstructStructuredClone(clone))
            } catch is JSStructuredCloneError {
                try events.dispatch("messageerror", data: .undefined)
            }
        case .messageError:
            try events.dispatch("messageerror", data: .undefined)
        case .scriptError(let error):
            try events.dispatch("error", data: .string(error.description))
        }
    }
}

final class WorkerHost {
    private let context: JSContext
    private var endpoints: [WorkerEndpoint] = []

    init(
        context: JSContext,
        base: URL,
        messagePrototype: JSObject? = nil,
        policy: (() -> ScriptPolicy)? = nil,
        loader: WorkerScriptLoader? = nil
    ) {
        self.context = context
        let prototype = messagePrototype ?? context.installHostInterface("MessageEvent")
        _ = context.installHostInterface("Worker", length: 1) { [weak self] object, arguments in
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
                    messagePrototype: prototype,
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
