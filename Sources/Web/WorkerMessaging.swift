import Foundation
import JavaScript
import Synchronization

package typealias WorkerScriptLoader = @Sendable (URL) async throws -> String

private final class WorkerMailbox: @unchecked Sendable {
    private static let maximumPendingEvents = 64

    private struct State {
        var events: [DedicatedWorkerEvent] = []
        var wake: AsyncStream<Void>.Continuation?
        var closed = false
    }

    private let state = Mutex(State())

    func append(_ event: DedicatedWorkerEvent) {
        let wake = state.withLock { state -> AsyncStream<Void>.Continuation? in
            guard !state.closed, state.events.count < Self.maximumPendingEvents else { return nil }
            state.events.append(event)
            return state.wake
        }
        wake?.yield()
    }

    func observe(_ wake: AsyncStream<Void>.Continuation) {
        state.withLock { state in
            guard !state.closed else { return }
            state.wake = wake
        }
    }

    func take() -> DedicatedWorkerEvent? {
        state.withLock { state in state.closed || state.events.isEmpty ? nil : state.events.removeFirst() }
    }

    var hasEvents: Bool { state.withLock { !$0.closed && !$0.events.isEmpty } }

    func close() {
        state.withLock { state in
            state.events.removeAll(keepingCapacity: false)
            state.wake = nil
            state.closed = true
        }
    }
}

private final class WorkerEndpoint: @unchecked Sendable {
    private struct Registration {
        let callback: JSCallback
        let value: JSValue
    }

    let object = JSObject()
    let mailbox = WorkerMailbox()
    let runtime: DedicatedWorkerRuntime
    private struct RuntimeState {
        var closed = false
        var initialized = false
        var pendingMessages: [JSStructuredClone] = []
    }
    private let runtimeState = Mutex(RuntimeState())
    private var handlers: [String: Registration] = [:]
    private var listeners: [String: [Registration]] = [:]

    init(context: JSContext, source: URL, loader: @escaping WorkerScriptLoader) {
        runtime = DedicatedWorkerRuntime { [mailbox] event in mailbox.append(event) }
        object.defineHostFunction("postMessage") { [weak self, weak context] arguments in
            guard let self, let context else { return .undefined }
            do {
                self.post(try context.serializeStructuredClone(arguments.first ?? .undefined))
            } catch is JSStructuredCloneError {
                throw JSHostException("DataCloneError", "Message cannot be cloned")
            }
            return .undefined
        }
        object.defineHostFunction("terminate") { [weak self] _ in
            self?.terminate()
            return .undefined
        }
        object.defineHostFunction("addEventListener") { [weak self, weak context] arguments in
            guard let self, let context, arguments.count >= 2 else { return .undefined }
            guard let callback = try? context.callback(from: arguments[1]) else { return .undefined }
            let type = try context.string(arguments[0])
            if listeners[type, default: []].contains(where: { $0.callback == callback }) { return .undefined }
            listeners[type, default: []].append(.init(callback: callback, value: arguments[1]))
            return .undefined
        }
        object.defineHostFunction("removeEventListener") { [weak self, weak context] arguments in
            guard let self, let context, arguments.count >= 2,
                let callback = try? context.callback(from: arguments[1])
            else { return .undefined }
            let type = try context.string(arguments[0])
            self.listeners[type]?.removeAll { $0.callback == callback }
            return .undefined
        }
        for type in ["message", "error", "messageerror"] {
            object.defineAccessor(
                "on" + type,
                getter: { [weak self] in self?.handlers[type]?.value ?? .null },
                setter: { [weak self, weak context] value in
                    guard let self, let context else { return }
                    guard let callback = try? context.callback(from: value) else {
                        handlers[type] = nil
                        return
                    }
                    handlers[type] = .init(callback: callback, value: value)
                }
            )
        }
        Task { [weak self] in
            do {
                let text = try await loader(source)
                guard let self, !self.isClosed else { return }
                switch await self.runtime.run(text) {
                case .value:
                    for clone in self.finishInitialization() { self.runtime.post(clone) }
                case .failure(let error):
                    self.failInitialization(error)
                case .terminated:
                    break
                }
            } catch {
                self?.failInitialization(.host("worker script could not be loaded"))
            }
        }
    }

    func observe(_ wake: AsyncStream<Void>.Continuation) { mailbox.observe(wake) }
    var hasEvents: Bool { mailbox.hasEvents }

    func terminate() {
        let shouldTerminate = runtimeState.withLock { state in
            guard !state.closed else { return false }
            state.closed = true
            state.pendingMessages.removeAll(keepingCapacity: false)
            return true
        }
        if shouldTerminate { runtime.terminate() }
        mailbox.close()
    }

    func deliver(in context: JSContext) throws {
        guard let event = mailbox.take() else { return }
        switch event {
        case .message(let clone):
            do {
                try dispatch("message", data: context.reconstructStructuredClone(clone), in: context)
            } catch is JSStructuredCloneError {
                try dispatch("messageerror", data: .undefined, in: context)
            }
        case .messageError:
            try dispatch("messageerror", data: .undefined, in: context)
        case .scriptError(let error):
            try dispatch("error", data: .string(error.description), in: context)
        }
    }

    private func dispatch(_ type: String, data: JSValue, in context: JSContext) throws {
        let event = JSObject()
        event["data"] = data
        if type == "error" { event["message"] = data }
        if let handler = handlers[type] {
            _ = try context.invoke(handler.callback, this: .object(object), arguments: [.object(event)])
        }
        for listener in listeners[type, default: []] {
            _ = try context.invoke(listener.callback, this: .object(object), arguments: [.object(event)])
        }
    }

    private var isClosed: Bool { runtimeState.withLock { $0.closed } }

    private func post(_ clone: JSStructuredClone) {
        let deliverNow = runtimeState.withLock { state -> Bool in
            guard !state.closed else { return false }
            guard state.initialized else {
                state.pendingMessages.append(clone)
                return false
            }
            return true
        }
        if deliverNow { runtime.post(clone) }
    }

    private func finishInitialization() -> [JSStructuredClone] {
        runtimeState.withLock { state in
            guard !state.closed else { return [] }
            state.initialized = true
            let pending = state.pendingMessages
            state.pendingMessages.removeAll(keepingCapacity: false)
            return pending
        }
    }

    private func failInitialization(_ error: JSError) {
        let shouldEmit = runtimeState.withLock { state -> Bool in
            guard !state.closed else { return false }
            state.closed = true
            state.pendingMessages.removeAll(keepingCapacity: false)
            return true
        }
        guard shouldEmit else { return }
        mailbox.append(.scriptError(error))
        runtime.terminate()
    }
}

final class WorkerHost {
    private let context: JSContext
    private let base: URL
    private let loader: WorkerScriptLoader
    private var endpoints: [WorkerEndpoint] = []

    init(context: JSContext, base: URL, loader: @escaping WorkerScriptLoader) {
        self.context = context
        self.base = base
        self.loader = loader
    }

    func install(on global: JSObject) throws {
        global.defineHostFunction("__createWorker") { [weak self] arguments in
            guard let self, let argument = arguments.first,
                let text = try? self.context.string(argument),
                let url = URL(string: text, relativeTo: base)?.absoluteURL
            else { throw JSHostException("SyntaxError", "Invalid worker URL") }
            let endpoint = WorkerEndpoint(context: context, source: url, loader: loader)
            endpoints.append(endpoint)
            return .object(endpoint.object)
        }
        try context.evaluate(
            "function Worker(url) { const worker = __createWorker(url); Object.setPrototypeOf(worker, Worker.prototype); return worker; }"
        )
    }

    func observe(_ wake: AsyncStream<Void>.Continuation) {
        for endpoint in endpoints { endpoint.observe(wake) }
    }

    var hasEvents: Bool { endpoints.contains { $0.hasEvents } }

    func deliverNext() throws -> Bool {
        guard let endpoint = endpoints.first(where: { $0.hasEvents }) else { return false }
        try endpoint.deliver(in: context)
        return true
    }

    func close() {
        for endpoint in endpoints { endpoint.terminate() }
        endpoints.removeAll()
    }
}
