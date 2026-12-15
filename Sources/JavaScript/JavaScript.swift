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

    public var description: String {
        switch self {
        case .undefined: return "undefined"
        case .null: return "null"
        case .boolean(let value): return value ? "true" : "false"
        case .number(let value):
            if value.isNaN { return "NaN" }
            if value == .infinity { return "Infinity" }
            if value == -.infinity { return "-Infinity" }
            if value == 0 { return "0" }
            if value.rounded() == value,
                value >= Double(Int64.min), value < -Double(Int64.min)
            {
                return String(Int64(value))
            }
            return String(value)
        case .string(let value): return value
        case .object(let object): return object.description
        }
    }
}

/// A JavaScript object shared by object and array values.
public final class JSObject: CustomStringConvertible {
    var properties: [String: JSValue]
    var accessors: [String: JSAccessor] = [:]
    var elements: [JSValue]?
    var arrayLength: Int?
    var callable: JSCallable?

    /// Creates a plain JavaScript object for values exposed by the host.
    public init() {
        self.properties = [:]
        self.elements = nil
        self.arrayLength = nil
        self.callable = nil
    }

    init(properties: [String: JSValue] = [:], elements: [JSValue]? = nil, callable: JSCallable? = nil) {
        self.properties = properties
        self.elements = elements
        self.arrayLength = elements?.count
        self.callable = callable
    }

    /// Gets an own property. Array indexes and `length` are supported for arrays.
    public subscript(property: String) -> JSValue? {
        get { get(property) }
        set { set(property, newValue ?? .undefined) }
    }

    /// Defines a synchronously evaluated host property. The getter and setter
    /// execute on the same thread as JavaScript evaluation.
    public func defineAccessor(
        _ property: String,
        getter: @escaping () -> JSValue,
        setter: ((JSValue) -> Void)? = nil
    ) {
        accessors[property] = JSAccessor(getter: getter, setter: setter)
    }

    /// Defines a callable host function on this object.
    public func defineHostFunction(
        _ property: String,
        body: @escaping ([JSValue]) throws -> JSValue
    ) {
        properties[property] = .object(JSObject(callable: .native(body)))
    }

    public var description: String {
        if let elements {
            return "[" + elements.map(JSObject.safeElementDescription).joined(separator: ",") + "]"
        }
        return "[object Object]"
    }

    func get(_ key: String) -> JSValue? {
        if let elements {
            if key == "length" { return .number(Double(arrayLength ?? elements.count)) }
            if let index = Int(key), index >= 0, index < elements.count { return elements[index] }
            if let builtin = arrayBuiltin(key) { return builtin }
        }
        return accessors[key]?.getter() ?? properties[key]
    }

    private func arrayBuiltin(_ key: String) -> JSValue? {
        switch key {
        case "push":
            return .object(
                JSObject(
                    callable: .native { [self] arguments in
                        guard var values = self.elements else { return .undefined }
                        values.append(contentsOf: arguments)
                        self.elements = values
                        self.arrayLength = values.count
                        return .number(Double(values.count))
                    }))
        case "pop":
            return .object(
                JSObject(
                    callable: .native { [self] _ in
                        guard var values = self.elements, !values.isEmpty else { return .undefined }
                        let value = values.removeLast()
                        self.elements = values
                        self.arrayLength = values.count
                        return value
                    }))
        case "join":
            return .object(
                JSObject(
                    callable: .native { [self] arguments in
                        guard let values = self.elements else { return .undefined }
                        let separator = arguments.first?.description ?? ","
                        return .string(values.map(\.description).joined(separator: separator))
                    }))
        case "includes":
            return .object(
                JSObject(
                    callable: .native { [self] arguments in
                        guard let values = self.elements, let needle = arguments.first else {
                            return .boolean(false)
                        }
                        return .boolean(values.contains { JSConversions.sameValueZero($0, needle) })
                    }))
        case "indexOf":
            return .object(
                JSObject(
                    callable: .native { [self] arguments in
                        guard let values = self.elements, let needle = arguments.first else {
                            return .number(-1)
                        }
                        return .number(
                            Double(values.firstIndex { JSConversions.equal($0, needle, strict: true) } ?? -1))
                    }))
        case "slice":
            return .object(
                JSObject(
                    callable: .native { [self] arguments in
                        guard let values = self.elements else { return .undefined }
                        let start = JSArrayBuiltins.index(arguments.first, count: values.count, fallback: 0)
                        let end = JSArrayBuiltins.index(
                            arguments.dropFirst().first, count: values.count, fallback: values.count)
                        return .object(JSObject(elements: Array(values[min(start, end)..<max(start, end)])))
                    }))
        default: return nil
        }
    }

    func set(_ key: String, _ value: JSValue) {
        if let setter = accessors[key]?.setter {
            setter(value)
            return
        }
        if var elements, let index = Int(key), index >= 0, index < Int.max {
            arrayLength = max(arrayLength ?? elements.count, index + 1)
            if index <= elements.count {
                if index == elements.count { elements.append(value) } else { elements[index] = value }
                self.elements = elements
                return
            }
        }
        properties[key] = value
    }

    private static func safeElementDescription(_ value: JSValue) -> String {
        switch value {
        case .object: return "[object Object]"
        default: return value.description
        }
    }
}

struct JSAccessor {
    let getter: () -> JSValue
    let setter: ((JSValue) -> Void)?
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
    private let global: JSScope
    private var hostFunctions: [String: ([JSValue]) throws -> JSValue] = [:]

    public init(limits: JSExecutionLimits = .init()) {
        self.limits = limits
        self.global = JSScope(parent: nil)
        installBuiltins()
    }

    /// Evaluates a script using the context's persistent global scope.
    @discardableResult
    public func evaluate(_ source: String) throws -> JSValue {
        guard source.utf8.count <= limits.maximumSourceLength else {
            throw JSError.budgetExceeded("source is larger than maximumSourceLength")
        }
        let tokens = try JSLexer(source: source, maximumTokens: limits.maximumTokens).lex()
        let program = try JSParser(tokens: tokens).parseProgram()
        let evaluator = JSEvaluator(context: self, stepsRemaining: limits.maximumSteps)
        return try evaluator.evaluate(program, in: global)
    }

    /// Installs an explicit bridge from JavaScript to the embedding application.
    /// The bridge is visible in the global object as a callable function.
    public func setHostFunction(_ name: String, body: @escaping ([JSValue]) throws -> JSValue) {
        hostFunctions[name] = body
        global.define(name, value: .object(JSObject(callable: .host(name))))
    }

    /// Publishes a value to the persistent global object. This is intended for
    /// explicit Web IDL bindings such as `document` and `window`.
    public func setGlobal(_ name: String, value: JSValue) {
        global.define(name, value: value)
    }

    func callHost(_ name: String, arguments: [JSValue]) throws -> JSValue {
        guard let body = hostFunctions[name] else {
            throw JSError.reference("host function '\(name)' is unavailable")
        }
        do { return try body(arguments) } catch let error as JSError { throw error } catch {
            throw JSError.host(String(describing: error))
        }
    }

    private func installBuiltins() {
        global.define("undefined", value: .undefined)
        global.define("NaN", value: .number(.nan))
        global.define("Infinity", value: .number(.infinity))
        let number = JSObject(
            callable: .native { arguments in
                guard let value = arguments.first else { return .number(0) }
                return .number(JSConversions.number(value))
            })
        number["NaN"] = .number(.nan)
        number["POSITIVE_INFINITY"] = .number(.infinity)
        number["NEGATIVE_INFINITY"] = .number(-.infinity)
        number["MAX_VALUE"] = .number(Double.greatestFiniteMagnitude)
        number["MIN_VALUE"] = .number(Double.leastNonzeroMagnitude)
        global.define("Number", value: .object(number))
        global.define(
            "Object",
            value: .object(
                JSObject(
                    callable: .native { _ in .object(JSObject())
                    })))
        global.define(
            "String",
            value: .object(
                JSObject(
                    callable: .native { arguments in
                        guard let value = arguments.first else { return .string("") }
                        return .string(value.description)
                    })))
        global.define(
            "Boolean",
            value: .object(
                JSObject(
                    callable: .native { arguments in
                        .boolean(JSConversions.truthy(arguments.first ?? .undefined))
                    })))
        global.define(
            "isNaN",
            value: .object(
                JSObject(
                    callable: .native { arguments in
                        .boolean(JSConversions.number(arguments.first ?? .undefined).isNaN)
                    })))
    }
}

enum JSCallable {
    case native(([JSValue]) throws -> JSValue)
    case host(String)
    case user(parameters: [String], body: JSStatement, closure: JSScope)
}

final class JSScope {
    let parent: JSScope?
    private var bindings: [String: JSValue] = [:]

    init(parent: JSScope?) { self.parent = parent }

    func define(_ name: String, value: JSValue) { bindings[name] = value }

    func get(_ name: String) -> JSValue? {
        bindings[name] ?? parent?.get(name)
    }

    func assign(_ name: String, value: JSValue) -> Bool {
        if bindings[name] != nil {
            bindings[name] = value
            return true
        }
        return parent?.assign(name, value: value) ?? false
    }
}

enum JSConversions {
    static func truthy(_ value: JSValue) -> Bool {
        switch value {
        case .undefined, .null: false
        case .boolean(let value): value
        case .number(let value): !value.isNaN && value != 0
        case .string(let value): !value.isEmpty
        case .object: true
        }
    }

    static func number(_ value: JSValue) -> Double {
        switch value {
        case .undefined: return .nan
        case .null: return 0
        case .boolean(let value): return value ? 1 : 0
        case .number(let value): return value
        case .string(let value):
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? 0 : Double(trimmed) ?? .nan
        case .object: return .nan
        }
    }

    static func equal(_ left: JSValue, _ right: JSValue, strict: Bool) -> Bool {
        if strict {
            switch (left, right) {
            case (.undefined, .undefined), (.null, .null): return true
            case (.boolean(let a), .boolean(let b)): return a == b
            case (.number(let a), .number(let b)): return a == b
            case (.string(let a), .string(let b)): return a == b
            case (.object(let a), .object(let b)): return a === b
            default: return false
            }
        } else {
            if case (.null, .undefined) = (left, right) { return true }
            if case (.undefined, .null) = (left, right) { return true }
            if case (.number, .string) = (left, right) { return number(left) == number(right) }
            if case (.string, .number) = (left, right) { return number(left) == number(right) }
            if case (.boolean, _) = (left, right) { return number(left) == number(right) }
            if case (_, .boolean) = (left, right) { return number(left) == number(right) }
            return equal(left, right, strict: true)
        }
    }

    static func sameValueZero(_ left: JSValue, _ right: JSValue) -> Bool {
        switch (left, right) {
        case (.number(let a), .number(let b)): return (a.isNaN && b.isNaN) || a == b
        default: return equal(left, right, strict: true)
        }
    }

    static func int32(_ value: JSValue) -> Int32 {
        let number = number(value)
        guard number.isFinite, number != 0 else { return 0 }
        let modulo = number.rounded(.towardZero).truncatingRemainder(dividingBy: 4_294_967_296)
        let unsigned = modulo < 0 ? modulo + 4_294_967_296 : modulo
        return unsigned >= 2_147_483_648 ? Int32(unsigned - 4_294_967_296) : Int32(unsigned)
    }

    static func uint32(_ value: JSValue) -> UInt32 { UInt32(bitPattern: int32(value)) }
}

enum JSArrayBuiltins {
    static func index(_ value: JSValue?, count: Int, fallback: Int) -> Int {
        guard let value else { return fallback }
        let number = JSConversions.number(value)
        guard number.isFinite else { return number.sign == .minus ? 0 : count }
        guard number > Double(Int.min), number < Double(Int.max) else {
            return number.sign == .minus ? 0 : count
        }
        let integer = Int(number.rounded(.towardZero))
        if integer < 0 { return integer < -count ? 0 : count + integer }
        return min(integer, count)
    }
}

enum JSStringBuiltins {
    static func get(_ key: String, on string: String) -> JSValue? {
        let characters = Array(string)
        if key == "length" { return .number(Double(characters.count)) }
        if let index = Int(key), index >= 0, index < characters.count {
            return .string(String(characters[index]))
        }
        switch key {
        case "toLowerCase": return function { _ in .string(string.lowercased()) }
        case "toUpperCase": return function { _ in .string(string.uppercased()) }
        case "trim": return function { _ in .string(string.trimmingCharacters(in: .whitespacesAndNewlines)) }
        case "includes":
            return function { arguments in .boolean(string.contains(arguments.first?.description ?? "")) }
        case "startsWith":
            return function { arguments in .boolean(string.hasPrefix(arguments.first?.description ?? "")) }
        case "endsWith":
            return function { arguments in .boolean(string.hasSuffix(arguments.first?.description ?? "")) }
        case "indexOf":
            return function { arguments in
                .number(
                    Double(
                        string.range(of: arguments.first?.description ?? "").map {
                            string.distance(from: string.startIndex, to: $0.lowerBound)
                        } ?? -1))
            }
        case "split":
            return function { arguments in
                let separator = arguments.first?.description ?? ""
                let values =
                    separator.isEmpty
                    ? characters.map { JSValue.string(String($0)) }
                    : string.components(separatedBy: separator).map(JSValue.string)
                return .object(JSObject(elements: values))
            }
        case "replace":
            return function { arguments in
                guard let search = arguments.first?.description else { return .string(string) }
                let replacement = arguments.dropFirst().first?.description ?? ""
                return .string(
                    string.replacingOccurrences(
                        of: search, with: replacement, options: [], range: string.range(of: search)))
            }
        default: return nil
        }
    }

    private static func function(_ body: @escaping ([JSValue]) throws -> JSValue) -> JSValue {
        .object(JSObject(callable: .native(body)))
    }
}
