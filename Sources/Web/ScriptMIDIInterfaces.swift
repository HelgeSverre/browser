import DOM
import JavaScript

extension ScriptMIDI {
    struct Interfaces {
        let access: JSObject
        let inputs: JSObject
        let outputs: JSObject
        let input: JSObject
        let output: JSObject
        let connectionEvent: JSObject
        let messageEvent: JSObject
        static let eventPort = JSHostSlot("port")
        static let eventData = JSHostSlot("data")

        init(in realm: Realm) {
            let context = realm.context
            let events = realm.events
            inputs = Self.installMap(.input, in: context)
            outputs = Self.installMap(.output, in: context)
            access = context.installHostInterface("MIDIAccess", inheriting: events.targetPrototype) {
                interface in
                interface.getter("inputs") { .object(try Access.require($0).inputs) }
                interface.getter("outputs") { .object(try Access.require($0).outputs) }
                interface.getter("sysexEnabled") {
                    let access = try Access.require($0)
                    return .boolean(access.options.sysex && !access.ended)
                }
                interface.eventHandlers(["statechange"], Access.require)
            }
            let port = context.installHostInterface("MIDIPort", inheriting: events.targetPrototype) {
                interface in
                interface.getter("id") { .string(try Port.require($0).endpoint.id) }
                interface.getter("type") {
                    .string(try Port.require($0).endpoint.direction == .input ? "input" : "output")
                }
                interface.getter("name") { try Port.require($0).endpoint.name.map(JSValue.string) ?? .null }
                interface.getter("manufacturer") {
                    try Port.require($0).endpoint.manufacturer.map(JSValue.string) ?? .null
                }
                interface.getter("version") {
                    try Port.require($0).endpoint.version.map(JSValue.string) ?? .null
                }
                interface.getter("state") {
                    .string(try Port.require($0).connected ? "connected" : "disconnected")
                }
                interface.getter("connection") { .string(try Port.require($0).connection.rawValue) }
                interface.eventHandlers(["statechange"], Port.require)
                for method in ["open", "close"] {
                    interface.method(method, length: 0) { [weak context] receiver, _ in
                        guard let context else { throw JSError.host("Context closed") }
                        return try ScriptMIDI.promise(in: context) { promise in
                            let port = try Port.require(receiver)
                            try port.request(open: method == "open", promise: promise)
                        }
                    }
                }
            }
            input = context.installHostInterface("MIDIInput", inheriting: port) { interface in
                interface.eventHandlers(["midimessage"]) { try Port.require($0, direction: .input) }
            }
            output = context.installHostInterface("MIDIOutput", inheriting: port) { interface in
                interface.method("send", length: 1) { [weak context] receiver, arguments in
                    guard let context else { throw JSError.host("Context closed") }
                    let port = try Port.require(receiver, direction: .output)
                    try port.send(arguments, in: context)
                    return .undefined
                }
                interface.method("clear", length: 0) { receiver, _ in
                    let port = try Port.require(receiver, direction: .output)
                    guard port.access?.allowed == true else { throw ScriptMIDI.denied }
                    port.clear()
                    return .undefined
                }
            }
            connectionEvent = Self.installEvent(
                "MIDIConnectionEvent",
                member: "port",
                slot: Self.eventPort,
                in: realm
            ) { _, value in
                _ = try Port.require(value)
            }
            messageEvent = Self.installEvent(
                "MIDIMessageEvent",
                member: "data",
                slot: Self.eventData,
                in: realm
            ) { context, value in
                _ = try context.uint8ArrayByteLength(
                    value,
                    operation: "MIDIMessageEvent",
                    detachedAsEmpty: true
                )
            }
        }

        private static func installEvent(
            _ name: String,
            member: String,
            slot: JSHostSlot,
            in realm: Realm,
            validate: @escaping (JSContext, JSValue) throws -> Void
        ) -> JSObject {
            let context = realm.context
            let events = realm.events
            let interface = context.installHostInterface(
                name,
                length: 1,
                inheriting: events.eventPrototype
            ) { [weak context, weak events] object, arguments in
                guard let context, let events else { throw JSError.host("Context closed") }
                let options = try events.initializeConstructedEvent(object, arguments: arguments)
                slot[object] = .null
                if case .object = options {
                    let value = try context.property(member, of: options)
                    if case .undefined = value { return }
                    try validate(context, value)
                    slot[object] = value
                }
            }
            interface.getter(member) { receiver in
                guard case .object(let object) = receiver, let value = slot[object] else {
                    throw JSError.type("Expected a \(name) receiver")
                }
                return value
            }
            return interface.prototype
        }

        private static func installMap(_ direction: MIDIEndpoint.Direction, in context: JSContext) -> JSObject
        {
            let name = direction == .input ? "MIDIInputMap" : "MIDIOutputMap"
            func require(_ value: JSValue) throws -> PortMap {
                guard case .object(let object) = value, let map = object.hostState as? PortMap,
                    map.direction == direction
                else { throw JSError.type("Expected a \(name) receiver") }
                return map
            }
            return context.installHostInterface(name) { interface in
                interface.getter("size") { .number(Double(try require($0).entries.count)) }
                for method in ["get", "has"] {
                    interface.method(method, length: 1) { [weak context] receiver, arguments in
                        let map = try require(receiver)
                        guard let context, let key = arguments.first else {
                            throw JSError.type("Missing MIDI port ID")
                        }
                        let id = try context.string(key)
                        let port = map.entries.first { $0.id == id }?.port
                        if method == "has" { return .boolean(port != nil) }
                        return port.map(JSValue.object) ?? .undefined
                    }
                }
                context.installPairIteration(name, on: interface, require: require) { map, index in
                    guard map.entries.indices.contains(index) else { return nil }
                    let entry = map.entries[index]
                    return (entry.id, .object(entry.port))
                }
            }
        }
    }

    final class PortMap: JSReferenceHolder {
        let direction: MIDIEndpoint.Direction
        let owner: JSObject
        var entries: [(id: String, port: JSObject)] = []

        init(_ direction: MIDIEndpoint.Direction, owner: JSObject) {
            self.direction = direction
            self.owner = owner
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            graph.visit(record: owner)
            entries.claimStorage()
            for entry in entries { graph.visit(record: entry.port) }
        }
    }
}
