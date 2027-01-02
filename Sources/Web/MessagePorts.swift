import DOM
import JavaScript
import Networking
import Synchronization

/// Only the incoming queue crosses realms. A transfer carries pending tasks,
/// never a JavaScript wrapper, a listener, or the previous port's enabled flag.
final class PortQueue: Sendable {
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
    fileprivate static var nextOrder: UInt64 { sequence.load(ordering: .relaxed) }
    fileprivate let receivesAudioQuanta: Bool

    init(receivesAudioQuanta: Bool = false) {
        self.receivesAudioQuanta = receivesAudioQuanta
    }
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

    func observe(_ owner: any ScriptMessageTarget, wake: @escaping @Sendable () -> Void) {
        state.withLock {
            $0.owner = ObjectIdentifier(owner)
            $0.wake = wake
        }
    }

    func stopObserving(_ owner: any ScriptMessageTarget) {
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

protocol ScriptMessageTarget: ScriptEventTarget {
    var queue: PortQueue? { get }
    var origin: String { get }
    var enabled: Bool { get }
    func invalidate()
}

extension JSHostInterface {
    func messageHandlers<T: ScriptMessageTarget>(_ require: @escaping (JSValue) throws -> T) {
        for type in ["message", "messageerror"] {
            accessor(
                "on" + type,
                get: { receiver in
                    let target = try require(receiver)
                    return target.listeners.handler(type, on: target.target)
                },
                set: { receiver, value in
                    let target = try require(receiver)
                    target.listeners.setHandler(type, on: target.target, to: value)
                    if type == "message" { (target as? MessagePort)?.enabled = true }
                }
            )
        }
    }
}

final class MessagePort: JSHostTransferable, ScriptMessageTarget {
    var origin: String { "" }
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    private(set) var queue: PortQueue?
    var enabled = false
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

    func invalidate() {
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
    private final class Registration {
        weak var object: JSObject?
        var retained: JSObject?

        init(_ object: JSObject) {
            self.object = object
            retained = object
        }
    }

    var storageKey = LocalStorage.Key()
    /// Recreates transferred offscreen canvases.
    weak var canvases: CanvasRealm?
    weak var midi: ScriptMIDI?
    var closing = false
    private var active: [Registration] = []

    func registerBroadcast(_ object: JSObject, channel: BroadcastChannel) {
        let entry = Registration(object)
        entry.retained = nil
        active.append(entry)
        // An open channel with a message or messageerror listener is rooted
        // by its global. Otherwise the wrapper can be collected.
        channel.listeners.didChange = { [weak entry, weak channel] in
            guard let entry, let channel else { return }
            let listeners = channel.listeners
            entry.retained =
                listeners.observes("message") || listeners.observes("messageerror")
                ? entry.object : nil
        }
    }

    var hasBroadcastListeners: Bool {
        active.contains { ($0.retained?.hostState as? BroadcastChannel)?.queue != nil }
    }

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
            api.messageHandlers(MessagePort.require)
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
            active.append(contentsOf: [Registration(port1), Registration(port2)])
            first.slot[object] = .object(port1)
            second.slot[object] = .object(port2)
        }
        first.install(on: channel)
        second.install(on: channel)
        context.installStructuredClone(ports: self)
        BroadcastChannel.install(in: context, events: events, ports: self)
    }

    func adopt(_ queue: PortQueue) -> JSObject {
        let port = wrap(queue)
        active.append(Registration(port))
        return port
    }

    private func wrap(_ queue: PortQueue) -> JSObject {
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = MessagePort(queue, events: events)
        return object
    }

    func deserialize(_ clone: JSStructuredClone) throws -> (data: JSValue, ports: [JSValue]) {
        var ports: [JSObject] = []
        let transfers = try clone.hostTransfers.map { item in
            switch item.payload {
            case let transfer as PortTransfer:
                let port = try wrap(transfer.receive())
                ports.append(port)
                return port
            case let transfer as ScriptMIDI.Transfer:
                guard let midi else { throw JSStructuredCloneError.unsupportedValue }
                return try midi.receive(transfer)
            case let transfer as OffscreenCanvas.Transfer:
                guard let canvases else { throw JSStructuredCloneError.unsupportedValue }
                return canvases.receive(transfer)
            default: throw JSStructuredCloneError.invalidGraph
            }
        }
        let data = try context.reconstructStructuredClone(clone, transfers: transfers)
        active.append(contentsOf: ports.map(Registration.init))
        return (data, ports.map(JSValue.object))
    }

    private func next() -> (JSObject, PortQueue)? {
        var earliest: (object: JSObject, queue: PortQueue, order: UInt64)?
        active.removeAll { entry in
            guard let object = entry.object, let port = object.hostState as? any ScriptMessageTarget,
                let queue = port.queue
            else { return true }
            let status = queue.status
            guard let order = status.first else { return port is MessagePort && !status.entangled }
            if port.enabled, earliest.map({ order < $0.order }) ?? true {
                earliest = (object, queue, order)
            }
            return false
        }
        return earliest.map { ($0.object, $0.queue) }
    }

    var hasEvents: Bool { next() != nil }

    func observe(_ wake: @escaping @Sendable () -> Void) {
        for entry in active {
            guard let port = entry.object?.hostState as? any ScriptMessageTarget, port.enabled else {
                continue
            }
            port.queue?.observe(port, wake: wake)
        }
    }

    func deliverNext(
        now: () -> ContinuousClock.Instant = { .now },
        checkpoint: (() throws -> Void)? = nil
    ) throws -> Bool {
        guard let (object, queue) = next() else { return false }
        let origin = (object.hostState as? any ScriptMessageTarget)?.origin ?? ""
        guard queue.receivesAudioQuanta, let checkpoint else {
            try events.deliverMessage(queue.take(), on: object, origin: origin)
            return true
        }

        // At 48 kHz one processor can post 375 times per second. Share the
        // document's render pass for already queued quanta from this port.
        // A checkpoint may transfer the port or start an older queue.
        let boundary = PortQueue.nextOrder
        let deadline = now() + .seconds(1.0 / 60)
        try events.deliverMessage(queue.take(), on: object, origin: origin)
        while let order = queue.status.first, order < boundary, now() < deadline {
            try checkpoint()
            guard let (receiver, candidate) = next(), receiver === object, candidate === queue,
                let order = candidate.status.first, order < boundary
            else { break }
            try events.deliverMessage(queue.take(), on: object, origin: origin)
        }
        return true
    }

    func close() {
        closing = true
        for entry in active { (entry.object?.hostState as? any ScriptMessageTarget)?.invalidate() }
        active.removeAll()
    }

    deinit { close() }
}
