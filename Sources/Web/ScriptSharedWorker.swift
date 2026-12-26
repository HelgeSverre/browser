import DOM
import Foundation
import JavaScript
import Networking
import Synchronization

/// Client-side `SharedWorker` host state (HTML §10.2.6.2).
private final class SharedWorkerHandle: ScriptEventTarget {
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    let port: JSObject
    weak var client: SharedWorkerClient?

    init(port: JSObject, listeners: ScriptEventListeners) {
        self.port = port
        self.listeners = listeners
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
        graph.visit(.object(port))
    }

    static func from(_ receiver: JSValue) throws -> SharedWorkerHandle {
        guard case .object(let object) = receiver, let worker = object.hostState as? SharedWorkerHandle else {
            throw JSError.type("Expected a SharedWorker")
        }
        return worker
    }
}

/// Mailbox bridging startup failures from a `SharedWorkerEntry` back to one client realm.
final class SharedWorkerClientMailbox: Sendable {
    private struct State {
        var startupError: String?
        var wake: (@Sendable () -> Void)?
        var closed = false
    }

    private let state = Mutex(State())

    func reportStartupError(_ reason: String) {
        let wake = state.withLock { state -> (@Sendable () -> Void)? in
            guard !state.closed else { return nil }
            state.startupError = reason
            return state.wake
        }
        wake?()
    }

    func notifyClosed() {
        let wake = state.withLock { state -> (@Sendable () -> Void)? in
            guard !state.closed else { return nil }
            return state.wake
        }
        wake?()
    }

    func observe(_ wake: @escaping @Sendable () -> Void) {
        state.withLock { if !$0.closed { $0.wake = wake } }
    }

    var hasEvents: Bool { state.withLock { $0.startupError != nil } }

    func takeStartupError() -> String? {
        state.withLock { state in
            defer { state.startupError = nil }
            return state.startupError
        }
    }

    func close() {
        let wake = state.withLock { state -> (@Sendable () -> Void)? in
            state.startupError = nil
            state.closed = true
            defer { state.wake = nil }
            return state.wake
        }
        wake?()
    }
}

/// Owns one document's connection to a `SharedWorkerEntry`.
final class SharedWorkerClient {
    let clientID: UUID
    private let entry: SharedWorkerEntry
    private let clientQueue: PortQueue
    private let mailbox: SharedWorkerClientMailbox
    private let events: WorkerEvents
    private let console: PageConsole?
    private var disconnected = false

    init(
        clientID: UUID,
        object: JSObject,
        port: JSObject,
        clientQueue: PortQueue,
        mailbox: SharedWorkerClientMailbox,
        entry: SharedWorkerEntry,
        interfaces: EventInterfaces,
        console: PageConsole?
    ) {
        self.clientID = clientID
        self.entry = entry
        self.clientQueue = clientQueue
        self.mailbox = mailbox
        self.events = WorkerEvents(object: object, events: interfaces)
        self.console = console
        let handle = SharedWorkerHandle(port: port, listeners: interfaces.listeners.forSingleTarget())
        handle.client = self
        object.hostState = handle
    }

    func start(session: BrowserSession) {
        guard !disconnected else { return }
        entry.start(session: session)
    }

    func observe(_ wake: @escaping @Sendable () -> Void) {
        mailbox.observe(wake)
    }

    var hasEvents: Bool { mailbox.hasEvents }

    var isPending: Bool {
        guard !disconnected else { return false }
        if mailbox.hasEvents { return true }
        return !entry.isClosed && clientQueue.peer != nil
    }

    func deliver() throws {
        guard let reason = mailbox.takeStartupError() else { return }
        console?.append(.error, .exception, "The shared worker did not start: \(reason)")
        try events.startupFailed()
    }

    func disconnect() {
        guard !disconnected else { return }
        disconnected = true
        mailbox.close()
        clientQueue.disconnect()
        entry.disconnect(clientID: clientID)
    }
}

extension WorkerHost {
    func installSharedWorker(
        base: URL,
        client: URL,
        policy: (() -> ScriptPolicy)?,
        loader: WorkerScriptLoader?
    ) {
        let interface = context.installHostInterface(
            "SharedWorker",
            length: 1,
            inheriting: events.targetPrototype
        ) { [weak self] object, arguments in
            guard let self, let argument = arguments.first else {
                throw JSError.type("SharedWorker requires a URL")
            }
            let text = try self.context.string(argument)
            let options = try WorkerOptions(shared: arguments.dropFirst().first, in: self.context)
            let baseRecord = URLRecord.parse(base.absoluteString)
            guard let record = URLRecord.parse(text, base: baseRecord) else {
                throw JSHostException("SyntaxError", "Invalid shared worker URL")
            }
            let currentPolicy = policy?() ?? ScriptPolicy(documentURL: base, headerValues: [])
            // HTML §10.2.6.2 step 7: SharedWorker script URL must be same-origin with creator.
            let creatorOrigin = baseRecord?.origin ?? "null"
            let scriptOrigin = record.origin
            if currentPolicy.opaqueOrigin || creatorOrigin == "null" || scriptOrigin != creatorOrigin {
                throw JSHostException("SecurityError", "SharedWorker script URL must be same-origin")
            }
            let request = try WorkerRequest(
                url: record,
                owner: base,
                client: client,
                options: options,
                policy: currentPolicy,
                loader: loader
            )
            let clientQueue = PortQueue()
            let workerQueue = PortQueue()
            clientQueue.entangle(with: workerQueue)
            let clientPort = self.events.ports.adopt(clientQueue)
            let key = SharedWorkerKey(
                storageKey: self.events.ports.storageKey,
                url: record.href,
                name: options.name
            )
            let clientID = UUID()
            let mailbox = SharedWorkerClientMailbox()
            let entry: SharedWorkerEntry
            do {
                entry = try SharedWorkerRegistry.shared.connect(
                    key: key,
                    request: request,
                    storageKey: self.events.ports.storageKey,
                    hasDocumentOwner: self.hasDocumentOwner,
                    clientID: clientID,
                    workerQueue: workerQueue,
                    onStartupError: { reason in mailbox.reportStartupError(reason) },
                    onWorkerClose: { mailbox.notifyClosed() }
                )
            } catch {
                clientQueue.disconnect()
                throw error
            }
            let sharedClient = SharedWorkerClient(
                clientID: clientID,
                object: object,
                port: clientPort,
                clientQueue: clientQueue,
                mailbox: mailbox,
                entry: entry,
                interfaces: self.events,
                console: currentPolicy.network?.console
            )
            self.sharedClients.removeAll { !$0.isPending && !$0.hasEvents }
            self.sharedClients.append(sharedClient)
        }
        interface.getter("port") { .object(try SharedWorkerHandle.from($0).port) }
        interface.eventHandlers(["error"], SharedWorkerHandle.from)
    }
}
