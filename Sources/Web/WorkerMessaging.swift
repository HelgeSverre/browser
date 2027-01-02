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
        var events: [DedicatedWorkerEvent] = []
        var sender: DispatchSemaphore?
        var wake: (@Sendable () -> Void)?
        var closed = false

        mutating func resumeSender() {
            sender?.signal()
            sender = nil
        }
    }

    private let state = Mutex(State())
    // Pause a fast sender until the owner takes a reply. Nothing is discarded.
    private let highWaterMark: Int

    init(highWaterMark: Int = 64) {
        self.highWaterMark = highWaterMark
    }

    func post(_ clone: JSStructuredClone, to runtime: DedicatedWorkerRuntime) {
        state.withLock { state in
            guard !state.closed else { return }
            if state.pending != nil {
                state.pending?.append(clone)
            } else {
                runtime.post(clone)
            }
        }
    }

    func start(_ runtime: DedicatedWorkerRuntime) {
        state.withLock { state in
            guard !state.closed, let pending = state.pending else { return }
            state.pending = nil
            for clone in pending { runtime.post(clone) }
        }
    }

    /// Only the worker's serial dispatch queue sends here. Wait outside the lock
    /// so the owner can take a reply or shut down even during a long burst.
    func send(_ event: DedicatedWorkerEvent) throws {
        while true {
            var sender: DispatchSemaphore?
            let wake = try state.withLock { state -> (@Sendable () -> Void)? in
                guard !state.closed else { throw JSHostException("InvalidStateError", "Worker is closed") }
                guard state.events.count < highWaterMark else {
                    sender = DispatchSemaphore(value: 0)
                    state.sender = sender
                    return nil
                }
                state.events.append(event)
                return state.wake
            }
            guard let sender else {
                wake?()
                return
            }
            sender.wait()
        }
    }

    func observe(_ wake: @escaping @Sendable () -> Void) {
        state.withLock { if !$0.closed { $0.wake = wake } }
    }

    func take() -> DedicatedWorkerEvent? {
        state.withLock { state in
            guard !state.events.isEmpty else { return nil }
            let next = state.events.removeFirst()
            state.resumeSender()
            return next
        }
    }

    var hasEvents: Bool { state.withLock { !$0.events.isEmpty } }
    var isBackpressured: Bool { state.withLock { $0.sender != nil } }
    var finished: Bool { state.withLock { $0.closed && $0.events.isEmpty } }

    func close(discardEvents: Bool = false, startupFailure: String? = nil) {
        let wake = state.withLock { state in
            if discardEvents {
                state.events.removeAll()
            } else if !state.closed, let startupFailure {
                // Reserve a final startup error without blocking the asynchronous loader.
                state.events.append(.startupError(startupFailure))
            }
            state.pending = nil
            state.closed = true
            state.resumeSender()
            defer { state.wake = nil }
            return state.wake
        }
        wake?()
    }
}

/// Worker-specific handlers use the same listener registry as the rest of their realm.
final class WorkerEvents {
    private let object: JSObject
    let interfaces: EventInterfaces

    init(object: JSObject, events: EventInterfaces) {
        self.object = object
        interfaces = events
    }

    /// The handlers of a worker's own global object.
    convenience init(global: JSObject, events: EventInterfaces, handlers: [String]) {
        self.init(object: global, events: events)
        let target = DOMEventTarget()
        global.hostState = target
        for type in ["message", "messageerror", "error"] + handlers {
            events.listeners.installHandler(type, on: global, target: target)
        }
    }

    var ports: MessagePorts { interfaces.ports }

    func deliver(_ clone: JSStructuredClone) throws {
        try interfaces.deliverMessage(clone, on: object)
    }

    func startupFailed() throws {
        try interfaces.dispatch(DOMEvent(type: "error"), on: object)
    }

    func dispatchError(_ info: ScriptErrorInfo, error: JSValue = .null) throws -> Bool {
        try interfaces.dispatchError(info, on: object, error: error)
    }

    func reportToOwner(_ info: ScriptErrorInfo, in context: JSContext) throws -> Bool {
        try dispatchError(info) && interfaces.dispatchError(info, on: context.globalObject)
    }
}

/// The state of a `Worker` object. The host owns the endpoint until the worker ends.
private final class WorkerHandle: ScriptEventTarget {
    let target = DOMEventTarget()
    /// The registry of the realm, which reports the listeners it holds.
    let listeners: ScriptEventListeners
    weak var endpoint: WorkerEndpoint?

    init(listeners: ScriptEventListeners) {
        self.listeners = listeners
    }

    static func from(_ receiver: JSValue) throws -> WorkerHandle {
        guard case .object(let object) = receiver, let worker = object.hostState as? WorkerHandle else {
            throw JSError.type("Expected a Worker")
        }
        return worker
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {}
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
        object: JSObject,
        interfaces: EventInterfaces,
        hasDocumentOwner: @escaping @Sendable () -> Bool,
        request: WorkerRequest
    ) {
        let mailbox = WorkerMailbox()
        self.mailbox = mailbox
        console = request.policy.network?.console
        let origin = URLRecord.parse(request.client.absoluteString)?.origin
        let sameOrigin =
            origin != nil && origin != "null" && origin == URLRecord.parse(request.url.absoluteString)?.origin
        runtime = DedicatedWorkerRuntime(
            isSecureContext: request.policy.isSecureContext,
            allowsHighEntropyValues: request.policy.network?.clientHints.policy?.allowsHighEntropyValues
                ?? true,
            storageKey: interfaces.ports.storageKey,
            midiScope: sameOrigin ? interfaces.ports.midi?.scope ?? UUID() : UUID(),
            console: console,
            hasDocumentOwner: hasDocumentOwner,
            onClose: { mailbox.close() },
            emit: { try mailbox.send($0) }
        )
        events = WorkerEvents(object: object, events: interfaces)
        pending = request
        let handle = WorkerHandle(listeners: interfaces.listeners)
        object.hostState = handle
        handle.endpoint = self
    }

    func post(_ arguments: [JSValue], from context: JSContext) throws {
        try context.cloneMessage(arguments) { mailbox.post($0, to: runtime) }
    }

    func start(session: BrowserSession) {
        guard let request = pending else { return }
        pending = nil
        loading = Task { [imports, runtime, mailbox] in
            do {
                let script = try await request.load(session: session, imports: imports)
                try Task.checkCancellation()
                switch await runtime.run(script) {
                case .value: mailbox.start(runtime)
                case .failure(let error): throw error
                case .terminated: return
                }
            } catch {
                if !Task.isCancelled {
                    mailbox.close(startupFailure: String(describing: error))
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

    func deliver(in context: JSContext, propagate: ((ScriptErrorInfo) -> Void)?) throws {
        guard let event = mailbox.take() else { return }
        switch event {
        case .message(let clone):
            try events.deliver(clone)
        case .startupError(let reason):
            console?.append(.error, .exception, "The worker did not start: \(reason)")
            try events.startupFailed()
        case .scriptError(let error):
            guard try events.reportToOwner(error, in: context) else { return }
            // An uncanceled report crosses one mailbox at a time. Only the
            // outermost owner records it in the document's console.
            if let propagate {
                propagate(error)
            } else {
                console?.append(
                    .error,
                    .exception,
                    error.message,
                    position: error.filename.isEmpty
                        ? nil
                        : .init(address: error.filename, line: Int(error.line), column: Int(error.column))
                )
            }
        }
    }
}

final class WorkerHost {
    let context: JSContext
    let events: EventInterfaces
    let hasDocumentOwner: @Sendable () -> Bool
    private let propagate: ((ScriptErrorInfo) -> Void)?
    private var endpoints: [WorkerEndpoint] = []
    var sharedClients: [SharedWorkerClient] = []

    init(
        context: JSContext,
        events: EventInterfaces,
        hasDocumentOwner: @escaping @Sendable () -> Bool,
        propagate: ((ScriptErrorInfo) -> Void)? = nil
    ) {
        self.context = context
        self.events = events
        self.hasDocumentOwner = hasDocumentOwner
        self.propagate = propagate
        _ = events.ports
    }

    convenience init(
        context: JSContext,
        base: URL,
        events: EventInterfaces? = nil,
        policy: (() -> ScriptPolicy)? = nil,
        loader: WorkerScriptLoader? = nil
    ) {
        self.init(
            context: context,
            events: events ?? EventInterfaces(context: context),
            hasDocumentOwner: { true }
        )
        install(base: base, client: base, policy: policy, loader: loader)
    }

    /// A blob worker keeps its opaque base for relative URLs and referrers,
    /// but uses its creator's origin for network requests.
    func install(
        base: URL,
        client: URL,
        policy: (() -> ScriptPolicy)?,
        loader: WorkerScriptLoader?,
        includeSharedWorker: Bool = true
    ) {
        let interface = context.installHostInterface(
            "Worker",
            length: 1,
            inheriting: self.events.targetPrototype
        ) {
            [weak self] object, arguments in
            guard let self, let argument = arguments.first else {
                throw JSError.type("Worker requires a URL")
            }
            let text = try self.context.string(argument)
            let options = try WorkerOptions(arguments.dropFirst().first, in: self.context)
            guard let url = URLRecord.parse(text, base: URLRecord.parse(base.absoluteString)) else {
                throw JSHostException("SyntaxError", "Invalid worker URL")
            }
            endpoints.removeAll { $0.mailbox.finished }
            endpoints.append(
                WorkerEndpoint(
                    object: object,
                    interfaces: self.events,
                    hasDocumentOwner: self.hasDocumentOwner,
                    request: try WorkerRequest(
                        url: url,
                        owner: base,
                        client: client,
                        options: options,
                        policy: policy?() ?? ScriptPolicy(documentURL: base, headerValues: []),
                        loader: loader
                    )
                )
            )
        }
        interface.method("postMessage", length: 1) { [weak context] receiver, arguments in
            let worker = try WorkerHandle.from(receiver)
            if let context { try worker.endpoint?.post(arguments, from: context) }
            return .undefined
        }
        interface.method("terminate", length: 0) { receiver, _ in
            try WorkerHandle.from(receiver).endpoint?.terminate()
            return .undefined
        }
        interface.eventHandlers(["message", "messageerror", "error"], WorkerHandle.from)
        if includeSharedWorker {
            installSharedWorker(base: base, client: client, policy: policy, loader: loader)
        }
    }

    /// Start after the owner task and any synchronous cookie writes finish.
    func startPending(session: BrowserSession) {
        for endpoint in endpoints { endpoint.start(session: session) }
        for shared in sharedClients { shared.start(session: session) }
    }

    func observe(_ wake: AsyncStream<Void>.Continuation) {
        observe { wake.yield() }
    }

    func observe(_ wake: @escaping @Sendable () -> Void) {
        for endpoint in endpoints { endpoint.mailbox.observe(wake) }
        for shared in sharedClients { shared.observe(wake) }
        events.ports.observe(wake)
    }

    var hasPending: Bool {
        endpoints.contains { !$0.mailbox.finished }
            || sharedClients.contains { $0.isPending }
            || events.ports.hasBroadcastListeners
    }
    var hasEvents: Bool {
        endpoints.contains { $0.mailbox.hasEvents }
            || sharedClients.contains { $0.hasEvents }
            || events.ports.hasEvents
    }
    var hasBlockedWorker: Bool { endpoints.contains { $0.mailbox.isBackpressured } }

    func deliverNext(checkpoint: (() throws -> Void)? = nil) throws -> Bool {
        if let index = endpoints.firstIndex(where: { $0.mailbox.hasEvents }) {
            let endpoint = endpoints.remove(at: index)
            endpoints.append(endpoint)
            try endpoint.deliver(in: context, propagate: propagate)
            return true
        }
        if let index = sharedClients.firstIndex(where: { $0.hasEvents }) {
            let shared = sharedClients.remove(at: index)
            sharedClients.append(shared)
            try shared.deliver()
            return true
        }
        return try events.ports.deliverNext(checkpoint: checkpoint)
    }

    func close() {
        for endpoint in endpoints { endpoint.terminate() }
        endpoints.removeAll()
        for shared in sharedClients { shared.disconnect() }
        sharedClients.removeAll()
        events.ports.close()
    }

    deinit { close() }
}
