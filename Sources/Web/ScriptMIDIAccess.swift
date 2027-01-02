import DOM
import JavaScript

extension ScriptMIDI {
    final class Access: ScriptEventTarget {
        let target = DOMEventTarget()
        let listeners: ScriptEventListeners
        let options: Options
        let inputs: JSObject
        let outputs: JSObject
        weak var midi: ScriptMIDI?
        weak var object: JSObject?
        var grant: Grant?
        var client: MIDIDeviceClient? { grant?.client }
        var allowed: Bool {
            guard !ended, let grant, let midi, grant.revoked == nil else { return false }
            return midi.bridge != nil ? midi.allowed(options) : grant.allowed
        }
        private(set) var ended = false
        private var discovery: JSHostPromise?

        /// A handler can transfer access before its current native packet has been consumed.
        struct Remainder: Sendable {
            let id: String
            let bytes: ArraySlice<UInt8>
            let received: ContinuousClock.Instant
            let ready: ContinuousClock.Instant
        }
        private(set) var remainder: Remainder?

        func take(before deadline: ContinuousClock.Instant?) -> MIDIDeviceEvent? {
            guard let remainder else { return client?.take(before: deadline) }
            if let deadline, remainder.ready > deadline { return nil }
            self.remainder = nil
            return .input(remainder.id, bytes: Array(remainder.bytes), received: remainder.received)
        }
        /// Maps own connected ports. Keep a weak identity for a disconnected port held by script.
        private struct Reference { weak var port: JSObject? }
        private var ports: [String: Reference] = [:]

        init(
            options: Options,
            midi: ScriptMIDI,
            promise: JSHostPromise?,
            object: JSObject,
            interfaces: Interfaces,
            realm: Realm
        ) {
            self.options = options
            self.midi = midi
            self.object = object
            discovery = promise
            inputs = realm.context.makeHostObject(prototype: interfaces.inputs)
            inputs.hostState = PortMap(.input, owner: object)
            outputs = realm.context.makeHostObject(prototype: interfaces.outputs)
            outputs.hostState = PortMap(.output, owner: object)
            listeners = realm.events.listeners.forSingleTarget()
            listeners.didChange = { [weak self] in self?.updateLifetime() }
        }

        static func require(_ receiver: JSValue) throws -> Access {
            guard case .object(let object) = receiver, let access = object.hostState as? Access else {
                throw JSError.type("Expected a MIDIAccess receiver")
            }
            return access
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            listeners.visitReferences(&graph)
            graph.visit(discovery)
            graph.visit(record: inputs)
            graph.visit(record: outputs)
        }

        func releaseReferences() {
            grant = nil
            listeners.removeAll()
        }

        private func updateLifetime() {
            guard let object else { return }
            midi?.retain(object, while: !ended && (discovery != nil || listeners.observes("statechange")))
        }

        func start(wake: @escaping @Sendable () -> Void) throws {
            updateLifetime()
            guard let midi, let gate = midi.bridge?.permissionGate, let provider = gate.provider else {
                return end(revoked: true)
            }
            let client = midi.devices.map { MIDIDeviceClient($0, wake: wake) }
            let grant = Grant(
                scope: midi.scope,
                options: options,
                gate: gate,
                provider: provider,
                client: client
            )
            self.grant = grant
            midi.issued.add(grant)
            grant.observe(wake)
            if client == nil {
                // A host without a MIDI transport has no endpoints to enumerate.
                try receive(.endpoints([]))
            }
        }

        func receive(_ event: MIDIDeviceEvent) throws {
            guard !ended, let object, let realm = midi?.realm else { return }
            switch event {
            case .failed(let reason):
                let error = reason == .unsupported ? "NotSupportedError" : "InvalidStateError"
                if let discovery {
                    try realm.context.reject(
                        discovery,
                        because: JSHostException(error, "MIDI initialization failed")
                    )
                    self.discovery = nil
                }
                end(revoked: false)
            case .endpoints(let endpoints):
                try synchronize(endpoints, in: realm)
                if let discovery {
                    self.discovery = nil
                    try realm.context.resolve(discovery, with: .object(object))
                    updateLifetime()
                }
            case .opened(let id), .closed(let id), .openFailed(let id, _):
                try (ports[id]?.port?.hostState as? Port)?.complete(event)
            case .input(let id, let bytes, let received):
                guard let wrapper = ports[id]?.port, let port = wrapper.hostState as? Port,
                    port.endpoint.direction == .input, port.connection == .open,
                    let midi, let prototype = midi.interfaces?.messageEvent
                else { return }
                for (index, byte) in bytes.enumerated() {
                    guard let message = port.input.receive(byte, sysex: options.sysex),
                        port.listeners.observes("midimessage")
                    else { continue }
                    // A previous handler can revoke permission before the change task runs.
                    guard midi.isCurrent, allowed else { return }
                    let event = DOMEvent(type: "midimessage")
                    event.created = received
                    if index + 1 < bytes.count {
                        remainder = Remainder(
                            id: id,
                            bytes: bytes[(index + 1)...],
                            received: received,
                            ready: realm.events.clock.now()
                        )
                    }
                    defer { remainder = nil }
                    try realm.events.dispatch(event, on: wrapper, prototype: prototype) {
                        Interfaces.eventData[$0] = try realm.context.makeUint8Array(copying: message)
                    }
                    guard !ended, port.connection == .open else { return }
                }
            }
        }

        private func synchronize(_ endpoints: [MIDIEndpoint], in realm: Realm) throws {
            guard let object, let midi, let interfaces = midi.interfaces,
                let inputMap = inputs.hostState as? PortMap, let outputMap = outputs.hostState as? PortMap
            else { return }
            let visible = endpoints.filter { options.software || $0.kind != .softwareSynthesizer }
            let present = Set(visible.map(\.id))
            var removed: [JSObject] = []
            for map in [inputMap, outputMap] {
                for entry in map.entries where !present.contains(entry.id) {
                    removed.append(entry.port)
                }
                map.entries.removeAll { !present.contains($0.id) }
            }
            ports = ports.filter { $0.value.port != nil }
            var added: [JSObject] = []
            for endpoint in visible {
                let wrapper: JSObject
                if let existing = ports[endpoint.id]?.port, let port = existing.hostState as? Port {
                    port.endpoint = endpoint
                    guard !port.connected else { continue }
                    wrapper = existing
                } else {
                    let prototype = endpoint.direction == .input ? interfaces.input : interfaces.output
                    wrapper = realm.context.makeHostObject(prototype: prototype)
                    wrapper.hostState = Port(
                        endpoint: endpoint,
                        owner: object,
                        object: wrapper,
                        events: realm.events
                    )
                    ports[endpoint.id] = Reference(port: wrapper)
                }
                let map = endpoint.direction == .input ? inputMap : outputMap
                map.entries.append((endpoint.id, wrapper))
                added.append(wrapper)
            }
            // Make the whole snapshot visible before a handler can read either map.
            var changed: [JSObject] = []
            for wrapper in removed {
                (wrapper.hostState as? Port)?.unplug()
                changed.append(wrapper)
            }
            for wrapper in added {
                if let port = wrapper.hostState as? Port, port.plugIn(), discovery == nil {
                    changed.append(wrapper)
                }
            }
            for wrapper in changed { try notify(wrapper) }
        }

        func snapshots() -> [Port.Snapshot] {
            var ordered: [JSObject] = []
            for map in [inputs, outputs] {
                ordered += (map.hostState as? PortMap)?.entries.map(\.port) ?? []
            }
            ordered += ports.values.compactMap(\.port).filter { ($0.hostState as? Port)?.connected == false }
            return ordered.compactMap { ($0.hostState as? Port)?.snapshot }
        }

        func restore(_ contents: Transfer.Contents, realm: Realm, interfaces: Interfaces) {
            guard let object else { return }
            grant = contents.grant
            remainder = contents.remainder
            for state in contents.ports {
                let endpoint = state.endpoint
                let prototype = endpoint.direction == .input ? interfaces.input : interfaces.output
                let wrapper = realm.context.makeHostObject(prototype: prototype)
                let port = Port(endpoint: endpoint, owner: object, object: wrapper, events: realm.events)
                wrapper.hostState = port
                ports[endpoint.id] = Reference(port: wrapper)
                if state.connected {
                    let map = endpoint.direction == .input ? inputs : outputs
                    (map.hostState as? PortMap)?.entries.append((endpoint.id, wrapper))
                }
                port.restore(state)
            }
        }

        func notify(_ port: JSObject) throws {
            guard let object, let realm = midi?.realm, let prototype = midi?.interfaces?.connectionEvent
            else {
                return
            }
            for target in [port, object] {
                try realm.events.dispatch(DOMEvent(type: "statechange"), on: target, prototype: prototype) {
                    Interfaces.eventPort[$0] = .object(port)
                }
            }
        }

        func end(revoked: Bool) {
            invalidate(revoked: revoked)?()
        }

        func invalidate(revoked: Bool) -> ScriptPermissionGate.Notify? {
            guard !ended else { return nil }
            ended = true
            remainder = nil
            grant?.revoke()
            grant = nil
            let reason = revoked ? ScriptMIDI.denied : ScriptMIDI.aborted
            if let discovery { try? midi?.realm?.context.reject(discovery, because: reason) }
            discovery = nil
            let wrappers = ports.values.compactMap(\.port)
            ports.removeAll()
            (inputs.hostState as? PortMap)?.entries.removeAll()
            (outputs.hostState as? PortMap)?.entries.removeAll()
            let changed = wrappers.filter { ($0.hostState as? Port)?.end(reason) == true }
            updateLifetime()
            if revoked {
                guard !changed.isEmpty else { return nil }
                return { [self] in
                    for wrapper in changed { try? notify(wrapper) }
                }
            }
            for wrapper in wrappers { (wrapper.hostState as? Port)?.listeners.removeAll() }
            listeners.removeAll()
            return nil
        }
    }
}
