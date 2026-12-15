import Foundation

/// A value produced by the embedded ECMAScript interpreter.
///
/// Objects use identity semantics. A value returned from `JSContext.evaluate(_:)`
/// remains connected to its object graph for as long as the value is retained.
public enum JSValue: CustomStringConvertible {
    case undefined
    case null
    case boolean(Bool)
    case number(Double)
    case string(String)
    case object(JSObject)
    case symbol(JSSymbol)

    public var description: String {
        switch self {
        case .undefined: return "undefined"
        case .null: return "null"
        case .boolean(let value): return value ? "true" : "false"
        case .number(let value): return JSNumber.string(from: value)
        case .string(let value): return value
        case .object(let object): return object.description
        case .symbol(let symbol): return symbol.description
        }
    }
}

/// A callable object retained by one JavaScript realm.
///
/// Callbacks are intentionally not `Sendable`. A host must invoke one on the
/// same serialized execution path as the context that created it.
public struct JSCallback: Hashable {
    let function: JSObject
    let realm: JSRealmIdentity

    public static func == (left: JSCallback, right: JSCallback) -> Bool {
        left.function === right.function && left.realm === right.realm
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(function))
        hasher.combine(ObjectIdentifier(realm))
    }
}

final class JSRealmIdentity {}

/// Explicit resource limits for a single evaluation.
public struct JSExecutionLimits: Sendable, Equatable {
    public var maximumSourceLength: Int
    public var maximumTokens: Int
    public var maximumSteps: Int
    public var maximumCallDepth: Int

    public init(
        maximumSourceLength: Int = 1_000_000,
        maximumTokens: Int = 100_000,
        maximumSteps: Int = 1_000_000,
        maximumCallDepth: Int = 256
    ) {
        self.maximumSourceLength = maximumSourceLength
        self.maximumTokens = maximumTokens
        self.maximumSteps = maximumSteps
        self.maximumCallDepth = maximumCallDepth
    }
}

public enum JSError: Error, Equatable, CustomStringConvertible {
    case syntax(String)
    case reference(String)
    case type(String)
    case range(String)
    case budgetExceeded(String)
    case host(String)

    public var description: String {
        switch self {
        case .syntax(let message): "SyntaxError: \(message)"
        case .reference(let message): "ReferenceError: \(message)"
        case .type(let message): "TypeError: \(message)"
        case .range(let message): "RangeError: \(message)"
        case .budgetExceeded(let message): "Execution limit exceeded: \(message)"
        case .host(let message): "HostError: \(message)"
        }
    }
}

/// A small, independent ECMAScript interpreter.
///
/// This type contains no DOM implementation. Browser-facing code installs a
/// narrow set of host functions with `setHostFunction(_:body:)`.
public final class JSContext {
    let limits: JSExecutionLimits
    let interpreter: JSInterpreter
    private let realm = JSRealmIdentity()
    private var invalidated = false
    private var invalidationPending = false

    public init(limits: JSExecutionLimits = .init()) {
        self.limits = limits
        self.interpreter = JSInterpreter(limits: limits, realm: realm)
    }

    /// Evaluates a script using the context's persistent global scope.
    @discardableResult
    public func evaluate(_ source: String) throws -> JSValue {
        try requireLive()
        defer { finishPendingInvalidation() }
        do {
            return try interpreter.run(try interpreter.parse(source))
        } catch {
            throw interpreter.hostError(for: error)
        }
    }

    /// Converts a callable value from this realm into a stable host callback.
    public func callback(from value: JSValue) throws -> JSCallback {
        try requireLive()
        guard case .object(let function) = value, function.realm === realm, function.callable != nil else {
            throw JSError.type("value is not a callable from this context")
        }
        return JSCallback(function: function, realm: realm)
    }

    /// Invokes a callback with a supplied JavaScript receiver and arguments.
    /// Nested invocations share the surrounding execution budget.
    @discardableResult
    public func invoke(
        _ callback: JSCallback, this receiver: JSValue = .undefined, arguments: [JSValue] = []
    ) throws -> JSValue {
        try requireLive()
        guard callback.realm === realm else {
            throw JSError.type("callback belongs to a different context")
        }
        defer { finishPendingInvalidation() }
        do {
            return try interpreter.invoke(callback.function, this: receiver, arguments)
        } catch {
            throw interpreter.hostError(for: error)
        }
    }

    /// Releases script references after the owning document has finished using its realm.
    public func invalidate() {
        guard !invalidated else { return }
        guard interpreter.activations == 0 else {
            invalidationPending = true
            return
        }
        invalidateNow()
    }

    /// Installs an explicit bridge from JavaScript to the embedding application.
    /// The bridge is visible in the global object as a callable function.
    public func setHostFunction(_ name: String, body: @escaping ([JSValue]) throws -> JSValue) {
        guard !invalidated else { return }
        interpreter.hostFunctions[name] = body
        let function = interpreter.makeObject(prototype: interpreter.functionPrototype, kind: .function)
        function.callable = .host(name)
        interpreter.globalObject.defineOwn(name, JSProperty(slot: .data(.object(function))))
    }

    /// Publishes a value to the persistent global object. This is intended for
    /// explicit Web IDL bindings such as `document` and `window`.
    public func setGlobal(_ name: String, value: JSValue) {
        guard !invalidated else { return }
        interpreter.adopt(value)
        interpreter.globalObject.defineOwn(name, JSProperty(slot: .data(value)))
    }

    private func requireLive() throws {
        guard !invalidated else { throw JSError.host("context is invalidated") }
    }

    private func finishPendingInvalidation() {
        guard invalidationPending, interpreter.activations == 0 else { return }
        invalidateNow()
    }

    private func invalidateNow() {
        invalidated = true
        invalidationPending = false
        interpreter.releaseObjectGraph()
    }
}
