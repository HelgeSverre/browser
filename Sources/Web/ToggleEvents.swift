import DOM
import JavaScript

/// HTML §6.12.1 and §4.10.6. ToggleEvent and CommandEvent report the element
/// that caused them, seen from the tree of the listener.
extension EventInterfaces {
    private static func source(_ value: JSValue, in context: JSContext) throws -> Node? {
        switch value {
        case .null, .undefined: return nil
        default:
            guard let bridge = context.hostObjectCache as? ScriptBridge else {
                throw JSError.type("source is not an Element")
            }
            return try bridge.wrappedElement(from: value)
        }
    }

    static func toggleDetails(
        in context: JSContext,
        member: (String) throws -> JSValue
    ) throws -> ToggleEventDetails {
        let newState = try context.eventString(member("newState"))
        let oldState = try context.eventString(member("oldState"))
        return try ToggleEventDetails(
            oldState: oldState,
            newState: newState,
            source: source(member("source"), in: context)
        )
    }

    static func commandDetails(
        in context: JSContext,
        member: (String) throws -> JSValue
    ) throws -> CommandEventDetails {
        let command = try member("command")
        let name: DOMString
        if case .undefined = command { name = "" } else { name = try context.domString(command) }
        return try CommandEventDetails(command: name, source: source(member("source"), in: context))
    }

    func installToggleMembers(on interface: JSHostInterface) {
        func details(_ receiver: JSValue) throws -> ToggleEventDetails {
            guard let details = try Self.event(receiver).toggle else {
                throw JSError.type("Expected a ToggleEvent")
            }
            return details
        }
        interface.getter("oldState") { .string(try details($0).oldState) }
        interface.getter("newState") { .string(try details($0).newState) }
        interface.getter("source") { [weak self] receiver in
            guard let source = try details(receiver).source else { return .null }
            let observer = try Self.event(receiver).currentTarget
            return self?.wrapNode(source.retargeted(against: observer)) ?? .null
        }
    }

    func installCommandMembers(on interface: JSHostInterface) {
        func details(_ receiver: JSValue) throws -> CommandEventDetails {
            guard let details = try Self.event(receiver).command else {
                throw JSError.type("Expected a CommandEvent")
            }
            return details
        }
        interface.getter("command") { .domString(try details($0).command) }
        interface.getter("source") { [weak self] receiver in
            guard let source = try details(receiver).source else { return .null }
            let observer = try Self.event(receiver).currentTarget
            return self?.wrapNode(source.retargeted(against: observer)) ?? .null
        }
    }
}
