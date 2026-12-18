import DOM
import JavaScript
import Networking
import Synchronization

/// The registry holds only sendable queues. Snapshot subscriptions in creation
/// order after serialization, since a getter can open or close another channel.
final class BroadcastChannel: ScriptMessageTarget {
    private struct Address: Hashable, Sendable {
        let storage: LocalStorage.Key
        let name: JSString
    }

    private static let subscriptions = Mutex<[Address: [PortQueue]]>([:])
    private let address: Address
    private(set) var queue: PortQueue?
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    var origin: String { address.storage.origin }
    var enabled: Bool { true }

    private init(key: LocalStorage.Key, name: JSString, events: EventInterfaces) {
        address = Address(storage: key, name: name)
        listeners = events.listeners.forSingleTarget()
        let queue = PortQueue()
        self.queue = queue
        Self.subscriptions.withLock { $0[address, default: []].append(queue) }
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
    }

    private func post(_ arguments: [JSValue], in context: JSContext) throws {
        guard let queue else { throw JSHostException("InvalidStateError", "Channel is closed") }
        // BroadcastChannel has no transfer list, even if a second argument is supplied.
        try context.cloneMessage(arguments, transfer: .sequence(.undefined)) { clone in
            let recipients = Self.subscriptions.withLock { $0[address] ?? [] }
            for recipient in recipients where recipient !== queue { recipient.enqueue(clone) }
        }
    }

    private func close() {
        guard let queue else { return }
        self.queue = nil
        Self.subscriptions.withLock { subscriptions in
            subscriptions[address]?.removeAll { $0 === queue }
            if subscriptions[address]?.isEmpty == true { subscriptions[address] = nil }
        }
    }

    deinit { close() }

    func invalidate() {
        close()
        listeners.removeAll()
    }

    private static func require(_ value: JSValue) throws -> BroadcastChannel {
        guard case .object(let object) = value, let channel = object.hostState as? BroadcastChannel else {
            throw JSError.type("Expected a BroadcastChannel")
        }
        return channel
    }

    static func install(in context: JSContext, events: EventInterfaces, ports: MessagePorts) {
        let api = context.installHostInterface(
            "BroadcastChannel",
            length: 1,
            inheriting: events.targetPrototype
        ) { [weak context, weak events, weak ports] object, arguments in
            guard let context, let events, let ports, let name = arguments.first else {
                throw JSError.type("BroadcastChannel requires a name")
            }
            let channel = try BroadcastChannel(
                key: ports.storageKey,
                name: context.javaScriptString(name),
                events: events
            )
            object.hostState = channel
            if ports.closing { channel.close() } else { ports.registerBroadcast(object, channel: channel) }
        }
        api.getter("name") { .string(try require($0).address.name) }
        api.method("postMessage", length: 1) { [weak context, weak ports] receiver, arguments in
            let channel = try require(receiver)
            guard !arguments.isEmpty else { throw JSError.type("A message is required") }
            guard let context, ports?.closing == false else { return .undefined }
            try channel.post(arguments, in: context)
            return .undefined
        }
        api.method("close", length: 0) { receiver, _ in
            try require(receiver).close()
            return .undefined
        }
        api.messageHandlers(require)
    }
}
