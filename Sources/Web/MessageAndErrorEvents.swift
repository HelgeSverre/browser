import JavaScript

extension JSContext {
    /// Entry parse failures and resource limits have no catchable value and
    /// continue to the host. Only execution errors enter event dispatch.
    func reportingExceptions(to report: ((JSValue) -> Void)?, _ operation: () throws -> JSValue) throws
        -> JSValue
    {
        guard let report else { return try operation() }
        return try withExceptionCapture { take in
            do {
                return try operation()
            } catch {
                guard let value = take() else { throw error }
                report(value)
                return .undefined
            }
        }
    }
}

/// The throw itself never crosses the worker boundary.
package struct ScriptErrorInfo: Sendable, Equatable {
    let message: String
    let filename: String
    let line: UInt32
    let column: UInt32

    static let muted = ScriptErrorInfo(message: "Script error.", filename: "", line: 0, column: 0)

    /// Inspect intrinsic values only. An exception can itself have throwing
    /// getters, proxies or a user-defined string conversion.
    static func describe(_ value: JSValue, filename: String, position: JSSourcePosition?) -> Self {
        let message: String
        switch value.inspection {
        case .error(let name, let text):
            message = text.map { name + ": " + jsDisplayText($0) } ?? name
        case .string(let text): message = jsDisplayText(text)
        case .object, .array, .function, .proxy: message = "Uncaught exception"
        default: message = jsDisplayText(value.description)
        }
        return Self(
            message: message,
            filename: filename,
            line: UInt32(clamping: position?.line ?? 0),
            column: UInt32(clamping: position?.column ?? 0)
        )
    }
}

/// Event values are private slots so that cycles through data or error are collectible.
struct EventAttribute {
    let name: String
    let slot: JSHostSlot

    init(_ name: String) {
        self.name = name
        slot = JSHostSlot(name)
    }

    func install(on interface: JSHostInterface) {
        interface.getter(name) { receiver in
            guard case .object(let object) = receiver, let value = slot[object] else {
                throw JSError.type("Invalid receiver for \(name)")
            }
            return value
        }
    }
}

struct MessageEventFields {
    private let isWindow: Bool
    private let data = EventAttribute("data")
    private let origin = EventAttribute("origin")
    private let lastEventID = EventAttribute("lastEventId")
    private let source = EventAttribute("source")
    private let ports = EventAttribute("ports")
    private let freeze: Result<JSCallback, Error>

    init(context: JSContext, isWindow: Bool) {
        self.isWindow = isWindow
        freeze = Result {
            let object = context.globalObject["Object"] ?? .undefined
            return try context.callback(from: context.property("freeze", of: object))
        }
    }

    func install(on interface: JSHostInterface) {
        for field in [data, origin, lastEventID, source, ports] { field.install(on: interface) }
    }

    func isMessage(_ object: JSObject) -> Bool { data.slot[object] != nil }

    func validatePorts(_ value: JSValue, in context: JSContext) throws -> [JSValue] {
        if case .undefined = value { return [] }
        guard case .object = value else { throw JSError.type("Expected a sequence of MessagePort objects") }
        let values = try context.iterate(value)
        for port in values { _ = try MessagePort.require(port) }
        return values
    }

    func validateSource(_ value: JSValue, in context: JSContext) throws -> JSValue {
        switch value {
        case .null, .undefined: return .null
        case .object(let source)
        where isWindow && (source === context.globalObject || ScriptBridge.isWindowProxy(source)):
            return value
        case .object(let source) where source.hostState is MessagePort: return value
        default: throw JSError.type("Invalid message source")
        }
    }

    func initialize(
        _ object: JSObject,
        in context: JSContext,
        data: JSValue,
        origin: String,
        lastEventID: String = "",
        source: JSValue,
        ports: [JSValue]
    ) throws {
        self.data.slot[object] = data
        self.origin.slot[object] = .string(origin)
        self.lastEventID.slot[object] = .string(lastEventID)
        self.source.slot[object] = source
        self.ports.slot[object] = try context.invoke(freeze.get(), arguments: [context.makeArray(ports)])
    }
}

struct ErrorEventFields {
    private let message = EventAttribute("message")
    private let filename = EventAttribute("filename")
    private let line = EventAttribute("lineno")
    private let column = EventAttribute("colno")
    private let error = EventAttribute("error")

    func install(on interface: JSHostInterface) {
        for field in [message, filename, line, column, error] { field.install(on: interface) }
    }

    func initialize(_ object: JSObject, info: ScriptErrorInfo, error: JSValue) {
        message.slot[object] = .string(info.message)
        filename.slot[object] = .string(info.filename)
        line.slot[object] = .number(Double(info.line))
        column.slot[object] = .number(Double(info.column))
        self.error.slot[object] = error
    }

    func handlerArguments(for object: JSObject) -> [JSValue]? {
        guard error.slot[object] != nil else { return nil }
        return [message, filename, line, column, error].compactMap { $0.slot[object] }
    }
}
