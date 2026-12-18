import DOM
import JavaScript
import Synchronization

/// Only the incoming queue crosses realms. A transfer carries pending tasks,
/// never a JavaScript wrapper, a listener, or the previous port's enabled flag.
private final class PortQueue: Sendable {
    private struct Task: Sendable {
        let order: UInt64
        let clone: JSStructuredClone
    }

    private struct State {
        weak var peer: PortQueue?
        weak var container: PortQueue?
        var messages = TaskQueue<Task>()
        var wake: (@Sendable () -> Void)?
        var owner: ObjectIdentifier?
    }

    private let state = Mutex(State())
    // HTML's unshipped port message queue orders even messages that arrived
    // before start(), across all local channels.
    private static let sequence = Atomic<UInt64>(0)
    private static let transferLock = Mutex(())

    var peer: PortQueue? { state.withLock { $0.peer } }

    func entangle(with other: PortQueue) {
        state.withLock { $0.peer = other }
        other.state.withLock { $0.peer = self }
    }

    func disconnect() {
        let other = state.withLock { state in
            defer { state.peer = nil }
            return state.peer
        }
        other?.state.withLock { $0.peer = nil }
    }

    func observe(_ owner: MessagePort, wake: @escaping @Sendable () -> Void) {
        state.withLock {
            $0.owner = ObjectIdentifier(owner)
            $0.wake = wake
        }
    }

    func stopObserving(_ owner: MessagePort) {
        state.withLock {
            guard $0.owner == ObjectIdentifier(owner) else { return }
            $0.owner = nil
            $0.wake = nil
        }
    }

    /// A remote post followed by close must not look like an empty,
    /// disconnected port between two separate reads.
    var status: (first: UInt64?, entangled: Bool) {
        state.withLock { ($0.messages.first?.order, $0.peer != nil) }
    }

    func enqueue(_ clone: JSStructuredClone) {
        if !clone.hostTransfers.isEmpty {
            // Posting the destination (even indirectly via other pending
            // transfers) makes the new message unreachable. Avoid an ARC cycle.
            let queues = clone.hostTransfers.compactMap { ($0.payload as? PortTransfer)?.queue }
            let doomed = Self.transferLock.withLock { _ in
                var current: PortQueue? = self
                while let queue = current {
                    if queues.contains(where: { $0 === queue }) { return true }
                    current = queue.state.withLock { $0.container }
                }
                for queue in queues { queue.state.withLock { $0.container = self } }
                return false
            }
            if doomed { return }
        }
        let wake = state.withLock { state in
            let order = Self.sequence.wrappingAdd(1, ordering: .relaxed).oldValue
            let wasEmpty = state.messages.isEmpty
            state.messages.append(Task(order: order, clone: clone))
            return wasEmpty ? state.wake : nil
        }
        wake?()
    }

    func take() -> JSStructuredClone {
        let clone = state.withLock { $0.messages.take().clone }
        for transfer in clone.hostTransfers {
            (transfer.payload as? PortTransfer)?.queue?.state.withLock { $0.container = nil }
        }
        return clone
    }
}

/// Consuming a serialized endpoint twice must never create two live recipients.
private final class PortTransfer: Sendable {
    private let pending: Mutex<PortQueue?>

    init(_ queue: PortQueue) { pending = Mutex(queue) }

    var queue: PortQueue? { pending.withLock { $0 } }

    func receive() throws -> PortQueue {
        try pending.withLock {
            guard let queue = $0 else { throw JSStructuredCloneError.invalidGraph }
            $0 = nil
            return queue
        }
    }
}

final class MessagePort: JSHostTransferable, JSReferenceHolder {
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    fileprivate private(set) var queue: PortQueue?
    fileprivate var enabled = false
    private var closed = false

    fileprivate init(_ queue: PortQueue, events: EventInterfaces) {
        self.queue = queue
        listeners = events.listeners.forSingleTarget()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
    }

    func prepareTransfer() throws -> JSHostTransfer {
        guard let queue, !closed else { throw JSStructuredCloneError.unsupportedValue }
        return JSHostTransfer(PortTransfer(queue))
    }

    func commitTransfer() {
        queue?.stopObserving(self)
        queue = nil
    }

    fileprivate func close() {
        // Already queued messages still dispatch, including after start().
        closed = true
        queue?.disconnect()
    }

    fileprivate func invalidate() {
        close()
        commitTransfer()
        listeners.removeAll()
    }

    static func require(_ value: JSValue) throws -> MessagePort {
        guard case .object(let object) = value, let port = object.hostState as? MessagePort else {
            throw JSError.type("Expected a MessagePort")
        }
        return port
    }
}

/// A global retains entangled ports and ports with queued tasks, even if the
/// script kept only a listener. All wrapper access stays on this realm's queue.
final class MessagePorts {
    private unowned let events: EventInterfaces
    private let context: JSContext
    private let prototype: JSObject
    private var active: [JSObject] = []

    init(context: JSContext, events: EventInterfaces) {
        self.context = context
        self.events = events
        prototype = context.installHostInterface("MessagePort", inheriting: events.targetPrototype) { api in
            api.method("start", length: 0) { receiver, _ in
                try MessagePort.require(receiver).enabled = true
                return .undefined
            }
            api.method("close", length: 0) { receiver, _ in
                try MessagePort.require(receiver).close()
                return .undefined
            }
            api.method("postMessage", length: 1) { [weak context] receiver, arguments in
                let port = try MessagePort.require(receiver)
                guard let context, case .object(let source) = receiver else { return .undefined }
                let destination = port.queue?.peer
                try context.cloneMessage(arguments, excluding: source) { destination?.enqueue($0) }
                return .undefined
            }
            for type in ["message", "messageerror"] {
                api.accessor(
                    "on" + type,
                    get: { receiver in
                        let port = try MessagePort.require(receiver)
                        return port.listeners.handler(type, on: port.target)
                    },
                    set: { receiver, value in
                        let port = try MessagePort.require(receiver)
                        port.listeners.setHandler(type, on: port.target, to: value)
                        if type == "message" { port.enabled = true }
                    }
                )
            }
        }
        let first = EventAttribute("port1")
        let second = EventAttribute("port2")
        let channel = context.installHostInterface("MessageChannel", length: 0) { [weak self] object, _ in
            guard let self else { return }
            let a = PortQueue()
            let b = PortQueue()
            a.entangle(with: b)
            let port1 = wrap(a)
            let port2 = wrap(b)
            active.append(contentsOf: [port1, port2])
            first.slot[object] = .object(port1)
            second.slot[object] = .object(port2)
        }
        first.install(on: channel)
        second.install(on: channel)
        context.installStructuredClone(ports: self)
    }

    private func wrap(_ queue: PortQueue) -> JSObject {
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = MessagePort(queue, events: events)
        return object
    }

    func deserialize(_ clone: JSStructuredClone) throws -> (data: JSValue, ports: [JSValue]) {
        let ports = try clone.hostTransfers.map { item in
            guard let transfer = item.payload as? PortTransfer else {
                throw JSStructuredCloneError.invalidGraph
            }
            return try wrap(transfer.receive())
        }
        let data = try context.reconstructStructuredClone(clone, transfers: ports)
        active.append(contentsOf: ports)
        return (data, ports.map(JSValue.object))
    }

    private func next() -> (JSObject, PortQueue)? {
        var earliest: (object: JSObject, queue: PortQueue, order: UInt64)?
        active.removeAll { object in
            guard let port = object.hostState as? MessagePort, let queue = port.queue else { return true }
            let status = queue.status
            guard let order = status.first else { return !status.entangled }
            if port.enabled, earliest.map({ order < $0.order }) ?? true {
                earliest = (object, queue, order)
            }
            return false
        }
        return earliest.map { ($0.object, $0.queue) }
    }

    var hasEvents: Bool { next() != nil }

    func observe(_ wake: @escaping @Sendable () -> Void) {
        for object in active {
            guard let port = object.hostState as? MessagePort, port.enabled else { continue }
            port.queue?.observe(port, wake: wake)
        }
    }

    func deliverNext() throws -> Bool {
        guard let (object, queue) = next() else { return false }
        try events.deliverMessage(queue.take(), on: object)
        return true
    }

    func close() {
        for object in active { (object.hostState as? MessagePort)?.invalidate() }
        active.removeAll()
    }

    deinit { close() }
}
