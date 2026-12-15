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

    public init(limits: JSExecutionLimits = .init()) {
        self.limits = limits
        self.interpreter = JSInterpreter(limits: limits)
    }

    /// Evaluates a script using the context's persistent global scope.
    @discardableResult
    public func evaluate(_ source: String) throws -> JSValue {
        do {
            return try interpreter.run(try interpreter.parse(source))
        } catch {
            throw interpreter.hostError(for: error)
        }
    }

    /// Installs an explicit bridge from JavaScript to the embedding application.
    /// The bridge is visible in the global object as a callable function.
    public func setHostFunction(_ name: String, body: @escaping ([JSValue]) throws -> JSValue) {
        interpreter.hostFunctions[name] = body
        let function = interpreter.makeObject(prototype: interpreter.functionPrototype, kind: .function)
        function.callable = .host(name)
        interpreter.globalObject.defineOwn(name, JSProperty(slot: .data(.object(function))))
    }

    /// Publishes a value to the persistent global object. This is intended for
    /// explicit Web IDL bindings such as `document` and `window`.
    public func setGlobal(_ name: String, value: JSValue) {
        interpreter.globalObject.defineOwn(name, JSProperty(slot: .data(value)))
    }
}
