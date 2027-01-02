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
        private(set) var client: MIDIDeviceClient?
        private(set) var ended = false
        private var discovery: JSHostPromise?
        /// Maps own connected ports. Keep a weak identity for a disconnected port held by script.
        private struct Reference { weak var port: JSObject? }
        private var ports: [String: Reference] = [:]

        init(
            options: Options,
            midi: ScriptMIDI,
            promise: JSHostPromise,
            object: JSObject,
            interfaces: Interfaces,
            bridge: ScriptBridge
        ) {
            self.options = options
            self.midi = midi
            self.object = object
            discovery = promise
            inputs = bridge.context.makeHostObject(prototype: interfaces.inputs)
            inputs.hostState = PortMap(.input, owner: object)
            outputs = bridge.context.makeHostObject(prototype: interfaces.outputs)
            outputs.hostState = PortMap(.output, owner: object)
            listeners = bridge.events.listeners.forSingleTarget()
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
            client?.close()
            client = nil
            listeners.removeAll()
        }

        private func updateLifetime() {
            guard let object else { return }
            midi?.retain(object, while: !ended && (discovery != nil || listeners.observes("statechange")))
        }

        func start(wake: @escaping @Sendable () -> Void) throws {
            updateLifetime()
            if let devices = midi?.devices {
                client = MIDIDeviceClient(devices, wake: wake)
            } else {
                // A host without a MIDI transport has no endpoints to enumerate.
                try receive(.endpoints([]))
            }
        }

        func receive(_ event: MIDIDeviceEvent) throws {
            guard !ended, let object, let bridge = midi?.bridge else { return }
            switch event {
            case .failed(let reason):
                let error = reason == .unsupported ? "NotSupportedError" : "InvalidStateError"
                if let discovery {
                    try bridge.context.reject(
                        discovery,
                        because: JSHostException(error, "MIDI initialization failed")
                    )
                    self.discovery = nil
                }
                end(revoked: false)
            case .endpoints(let endpoints):
                try synchronize(endpoints, in: bridge)
                if let discovery {
                    self.discovery = nil
                    try bridge.context.resolve(discovery, with: .object(object))
                    updateLifetime()
                }
            case .opened(let id), .closed(let id), .openFailed(let id, _):
                try (ports[id]?.port?.hostState as? Port)?.complete(event)
            case .input(let id, let bytes, let received):
                guard let wrapper = ports[id]?.port, let port = wrapper.hostState as? Port,
                    port.endpoint.direction == .input, port.connection == .open,
                    let midi, let prototype = midi.interfaces?.messageEvent
                else { return }
                for byte in bytes {
                    guard let message = port.input.receive(byte, sysex: options.sysex),
                        port.listeners.observes("midimessage")
                    else { continue }
                    // A previous handler can revoke permission before the change task runs.
                    guard midi.isCurrent, midi.allowed(options) else { return }
                    let event = DOMEvent(type: "midimessage")
                    event.created = received
                    try bridge.events.dispatch(event, on: wrapper, prototype: prototype) {
                        Interfaces.eventData[$0] = try bridge.context.makeUint8Array(copying: message)
                    }
                    guard !ended, port.connection == .open else { return }
                }
            }
        }

        private func synchronize(_ endpoints: [MIDIEndpoint], in bridge: ScriptBridge) throws {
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
                    wrapper = bridge.context.makeHostObject(prototype: prototype)
                    wrapper.hostState = Port(
                        endpoint: endpoint,
                        owner: object,
                        object: wrapper,
                        events: bridge.events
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

        func notify(_ port: JSObject) throws {
            guard let object, let bridge = midi?.bridge, let prototype = midi?.interfaces?.connectionEvent
            else {
                return
            }
            for target in [port, object] {
                try bridge.events.dispatch(DOMEvent(type: "statechange"), on: target, prototype: prototype) {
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
            client?.close()
            client = nil
            let reason = revoked ? ScriptMIDI.denied : ScriptMIDI.aborted
            if let discovery { try? midi?.bridge?.context.reject(discovery, because: reason) }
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
