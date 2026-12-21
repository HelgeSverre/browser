/// The integer payloads are signed bit patterns. Floating-point payloads preserve NaNs and signed zero.
public enum WebAssemblyValue: Equatable {
    case i32(Int32)
    case i64(Int64)
    case f32(UInt32)
    case f64(UInt64)
    case v128(UInt128)
    case function(WebAssemblyFunction?)
    case external(WebAssemblyExternalReference?)

    public var type: WebAssemblyValueType {
        switch self {
        case .i32: .i32
        case .i64: .i64
        case .f32: .f32
        case .f64: .f64
        case .v128: .v128
        case .function: .nullable(.function)
        case .external: .nullable(.external)
        }
    }
}

/// Opaque identity supplied by the embedding application.
public final class WebAssemblyExternalReference: Equatable {
    package let payload: AnyObject?
    public init() { payload = nil }
    package init(payload: AnyObject) { self.payload = payload }
    public static func == (lhs: WebAssemblyExternalReference, rhs: WebAssemblyExternalReference) -> Bool {
        lhs === rhs
    }
}

public final class WebAssemblyGlobalInstance {
    private final class Cell {
        weak var owner: WebAssemblyInstance?
        var value: WebAssemblyValue

        init(value: WebAssemblyValue, owner: WebAssemblyInstance?) {
            if case .function = value { self.owner = owner }
            self.value = value.forStorage(in: owner)
        }
    }

    public let type: WebAssemblyGlobalType
    public var value: WebAssemblyValue { cell.value.resolved }
    private let cell: Cell
    package var identity: ObjectIdentifier { ObjectIdentifier(cell) }
    private let retainedOwner: WebAssemblyInstance?

    public convenience init(_ value: WebAssemblyValue, mutable: Bool = false) {
        self.init(value, mutable: mutable, owner: nil)
    }

    init(_ value: WebAssemblyValue, mutable: Bool, owner: WebAssemblyInstance?) {
        type = .init(value: value.type, isMutable: mutable)
        cell = Cell(value: value, owner: owner)
        retainedOwner = nil
    }

    private init(exporting global: WebAssemblyGlobalInstance) {
        type = global.type
        cell = global.cell
        retainedOwner = cell.owner
    }

    var exported: WebAssemblyGlobalInstance {
        cell.owner == nil || retainedOwner != nil ? self : WebAssemblyGlobalInstance(exporting: self)
    }

    public func set(_ value: WebAssemblyValue) throws {
        guard type.isMutable, value.type == type.value else { throw WebAssemblyTrap.typeMismatch }
        cell.value = value.forStorage(in: cell.owner)
    }
}

public final class WebAssemblyFunction: Equatable {
    public typealias Callback = ([WebAssemblyValue]) throws -> [WebAssemblyValue]
    public let type: WebAssemblyFunctionType
    enum Body {
        case host(Callback)
        case guest(WebAssemblyInstance, Int)
        case stored(StoredFunction)
    }
    let body: Body

    /// Re-reading a table may materialize a new handle for the same guest function.
    package var identity: Identity {
        if case .guest(let instance, let index) = body {
            return Identity(owner: ObjectIdentifier(instance), index: index)
        }
        return Identity(owner: ObjectIdentifier(self), index: nil)
    }

    package struct Identity: Hashable {
        let owner: ObjectIdentifier
        let index: Int?
    }

    public init(type: WebAssemblyFunctionType, callback: @escaping Callback) {
        self.type = type
        body = .host(callback)
    }

    init(instance: WebAssemblyInstance, index: Int) {
        let declarations = instance.module.declarations
        type = declarations.functionTypes[Int(declarations.definedFunctionTypeIndices[index])]
        body = .guest(instance, index)
    }

    init(storing function: WebAssemblyFunction, instance: WebAssemblyInstance, index: Int) {
        type = function.type
        body = .stored(.init(instance: instance, index: index))
    }

    public func call(_ arguments: [WebAssemblyValue] = []) throws -> [WebAssemblyValue] {
        switch body {
        case .host(let callback):
            guard arguments.lazy.map(\.type).elementsEqual(type.parameters) else {
                throw WebAssemblyTrap.typeMismatch
            }
            let results = try callback(arguments)
            guard results.lazy.map(\.type).elementsEqual(type.results) else {
                throw WebAssemblyTrap.typeMismatch
            }
            return results
        case .guest(let instance, _):
            return try instance.invoke(self, arguments: arguments)
        case .stored:
            throw WebAssemblyTrap.uninitializedElement
        }
    }

    public static func == (lhs: WebAssemblyFunction, rhs: WebAssemblyFunction) -> Bool {
        if case .guest(let a, let i) = lhs.body, case .guest(let b, let j) = rhs.body {
            return a === b && i == j
        }
        return lhs === rhs
    }
}

/// Private slots must not retain their own instance through a function reference.
/// Materialize a strong reference when the value leaves the slot.
struct StoredFunction {
    weak var instance: WebAssemblyInstance?
    let index: Int
}

extension WebAssemblyValue {
    func forStorage(in storage: AnyObject?) -> WebAssemblyValue {
        if case .function(let function?) = self, case .guest(let instance, let index) = function.body,
            storage === instance
        {
            return .function(.init(storing: function, instance: instance, index: index))
        }
        return self
    }

    var resolved: WebAssemblyValue {
        if case .function(let function?) = self, case .stored(let stored) = function.body {
            return .function(stored.instance.map { .init(instance: $0, index: stored.index) })
        }
        return self
    }
}

extension Array where Element == WebAssemblyValue {
    mutating func popI32() throws -> Int32 {
        guard case .i32(let value) = popLast() else { throw WebAssemblyTrap.typeMismatch }
        return value
    }

    mutating func popI64() throws -> Int64 {
        guard case .i64(let value) = popLast() else { throw WebAssemblyTrap.typeMismatch }
        return value
    }

    mutating func popF32() throws -> UInt32 {
        guard case .f32(let value) = popLast() else { throw WebAssemblyTrap.typeMismatch }
        return value
    }

    mutating func popF64() throws -> UInt64 {
        guard case .f64(let value) = popLast() else { throw WebAssemblyTrap.typeMismatch }
        return value
    }
}
