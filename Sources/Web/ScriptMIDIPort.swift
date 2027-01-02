import DOM
import JavaScript

extension ScriptMIDI {
    final class Port: ScriptEventTarget {
        enum Connection: String { case closed, open, pending }
        enum Reply { case opening, closing, reopening }
        /// Adjacent requests of one kind share a device operation, including its failure.
        private struct Command {
            let open: Bool
            var promises: [JSHostPromise] = []
            var output: [Send] = []
        }

        let target = DOMEventTarget()
        let listeners: ScriptEventListeners
        var endpoint: MIDIEndpoint
        private let owner: JSObject
        private weak var object: JSObject?
        var access: Access? { owner.hostState as? Access }
        private(set) var connected = false
        private(set) var connection = Connection.closed {
            didSet {
                if connection != .open { input = MIDIInputStream() }
            }
        }
        var input = MIDIInputStream()
        struct Snapshot: Sendable {
            let endpoint: MIDIEndpoint
            let connected: Bool
            let connection: Connection
            let input: MIDIInputStream
            let commands: [(open: Bool, output: [Send])]
            let waiting: Reply?
            let staleReplies: Int
        }

        var snapshot: Snapshot {
            Snapshot(
                endpoint: endpoint,
                connected: connected,
                connection: connection,
                input: input,
                commands: commands.map { ($0.open, $0.output) },
                waiting: waiting,
                staleReplies: staleReplies
            )
        }

        func restore(_ snapshot: Snapshot) {
            connected = snapshot.connected
            connection = snapshot.connection
            input = snapshot.input
            commands = snapshot.commands.map { Command(open: $0.open, output: $0.output) }
            waiting = snapshot.waiting
            staleReplies = snapshot.staleReplies
            updateLifetime()
            schedule()
        }

        private var commands: [Command] = []
        private var waiting: Reply?
        private var scheduled = false
        private var staleReplies = 0

        init(endpoint: MIDIEndpoint, owner: JSObject, object: JSObject, events: EventInterfaces) {
            self.endpoint = endpoint
            self.owner = owner
            self.object = object
            listeners = events.listeners.forSingleTarget()
            listeners.didChange = { [weak self] in self?.updateLifetime() }
            if endpoint.direction == .input {
                listeners.didAdd = { [weak self] type in
                    if type == "midimessage" { try? self?.request(open: true) }
                }
            }
        }

        static func require(_ receiver: JSValue) throws -> Port {
            guard case .object(let object) = receiver, let port = object.hostState as? Port else {
                throw JSError.type("Expected a MIDIPort receiver")
            }
            return port
        }

        static func require(_ receiver: JSValue, direction: MIDIEndpoint.Direction) throws -> Port {
            let port = try require(receiver)
            guard port.endpoint.direction == direction else {
                throw JSError.type("Wrong MIDI port direction")
            }
            return port
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            graph.visit(record: owner)
            listeners.visitReferences(&graph)
            commands.claimStorage()
            for i in commands.indices {
                commands[i].promises.claimStorage()
                for promise in commands[i].promises { graph.visit(promise) }
            }
        }

        private func updateLifetime() {
            guard let object, let access else { return }
            let needed =
                !commands.isEmpty || waiting != nil || staleReplies > 0
                || listeners.observes("statechange") || listeners.observes("midimessage")
            access.midi?.retain(object, while: !access.ended && needed)
        }

        func request(open: Bool, promise: JSHostPromise? = nil, output: Send? = nil) throws {
            guard let access, let midi = access.midi, midi.isCurrent else { throw ScriptMIDI.aborted }
            guard access.allowed else { throw ScriptMIDI.denied }
            if let output, connection == .open, commands.isEmpty {
                access.client?.session.send(output.bytes, to: endpoint.id, at: output.deadline)
                return
            }
            if commands.last?.open != open { commands.append(Command(open: open)) }
            let last = commands.count - 1
            if let promise { commands[last].promises.append(promise) }
            if let output { commands[last].output.append(output) }
            updateLifetime()
            schedule()
        }

        private func schedule() {
            guard !scheduled, waiting == nil, !commands.isEmpty, let midi = access?.midi else { return }
            scheduled = true
            midi.realm?.timers.queueTask(for: self) { [weak self] _ in
                guard let self else { return }
                self.scheduled = false
                try self.run()
            }
        }

        private func run() throws {
            guard waiting == nil, let command = commands.first, let access, let midi = access.midi,
                let session = access.client?.session
            else { return }
            guard midi.isCurrent, access.allowed else {
                return access.end(revoked: midi.isCurrent)
            }
            if command.open {
                if !connected { return try finish(.pending) }
                if connection == .open { return try finish(.open) }
                waiting = .opening
                session.open(endpoint.id)
            } else {
                if !connected || connection == .closed {
                    session.clear(endpoint.id)
                    return try finish(.closed)
                }
                waiting = .closing
                session.close(endpoint.id)
            }
        }

        func complete(_ event: MIDIDeviceEvent) throws {
            if staleReplies > 0 {
                staleReplies -= 1
                updateLifetime()
                return
            }
            guard let operation = waiting else { return }
            waiting = nil
            if operation == .reopening {
                connection = event == .opened(endpoint.id) ? .open : .closed
                if let object { try access?.notify(object) }
                updateLifetime()
                schedule()
                return
            }
            switch event {
            case .opened: try finish(.open)
            case .openFailed:
                try finish(.closed, error: JSHostException("NotAllowedError", "MIDI port unavailable"))
            case .closed: try finish(.closed)
            default: break
            }
        }

        private func finish(_ next: Connection, error: JSHostException? = nil) throws {
            guard let object, let access, let context = access.midi?.realm?.context else { return }
            let command = commands.removeFirst()
            let changed = connection != next
            connection = next
            if next == .open {
                // The open reply may arrive after several deadlines. Stable ordering
                // preserves call order for ties even when all sends are now due.
                for send in command.output.sorted(by: { $0.deadline < $1.deadline }) {
                    access.client?.session.send(send.bytes, to: endpoint.id, at: send.deadline)
                }
            }
            if changed { try access.notify(object) }
            for promise in command.promises {
                if let error {
                    try context.reject(promise, because: error)
                } else {
                    try context.resolve(promise, with: .object(object))
                }
            }
            updateLifetime()
            schedule()
        }

        /// A snapshot can overtake a command issued after the native removal.
        /// Discard its eventual reply without applying it to a replacement handle.
        func unplug() {
            connected = false
            if connection == .open { connection = .pending }
            if waiting != nil {
                staleReplies += 1
                waiting = nil
            }
            clear()
            schedule()
        }

        /// Hold the notification until the provider reports the outcome of a pending reopen.
        func plugIn() -> Bool {
            connected = true
            guard connection == .pending, let session = access?.client?.session else { return true }
            waiting = .reopening
            updateLifetime()
            session.open(endpoint.id)
            return false
        }

        func clear() {
            for i in commands.indices { commands[i].output.removeAll() }
            access?.client?.session.clear(endpoint.id)
        }

        func end(_ reason: JSHostException) -> Bool {
            let changed = connected || connection != .closed
            connected = false
            connection = .closed
            waiting = nil
            staleReplies = 0
            if let bridge = access?.midi?.realm {
                bridge.timers.cancelTasks(for: self)
                for command in commands {
                    for promise in command.promises { try? bridge.context.reject(promise, because: reason) }
                }
            }
            commands.removeAll()
            updateLifetime()
            return changed
        }
    }
}
