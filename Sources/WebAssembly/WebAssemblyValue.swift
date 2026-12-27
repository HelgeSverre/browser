/// The integer payloads are signed bit patterns. Floating-point payloads preserve NaNs and signed zero.
public enum WebAssemblyValue: Equatable {
    case i32(Int32)
    case i64(Int64)
    case f32(UInt32)
    case f64(UInt64)
    case v128(UInt128)
    case function(WebAssemblyFunction?)
    case external(WebAssemblyExternalReference?)
    case gc(WebAssemblyGCObject?)
    case i31(Int32)
    case any(WebAssemblyExternalReference)
    case exception(WebAssemblyException?)

    public var type: WebAssemblyValueType {
        switch self {
        case .i32: .i32
        case .i64: .i64
        case .f32: .f32
        case .f64: .f64
        case .v128: .v128
        case .function: .nullable(.function)
        case .external: .nullable(.external)
        case .gc(let object): .nullable(object.map { .indexed($0.index) } ?? .none)
        case .any: .nullable(.any)
        case .i31: .nullable(.i31)
        case .exception: .nullable(.exception)
        }
    }
}

/// Runtime instance of a thrown WebAssembly exception. Identity distinguishes rethrows.
public final class WebAssemblyException: Equatable {
    public let tag: WebAssemblyTag
    public let values: [WebAssemblyValue]

    public init(tag: WebAssemblyTag, values: [WebAssemblyValue]) {
        self.tag = tag
        self.values = values
    }

    public static func == (lhs: WebAssemblyException, rhs: WebAssemblyException) -> Bool {
        lhs === rhs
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

    let definitions: [GCType]
    public let type: WebAssemblyGlobalType
    public var value: WebAssemblyValue { cell.value.resolved }
    private let cell: Cell
    package var identity: ObjectIdentifier { ObjectIdentifier(cell) }
    private let retainedOwner: WebAssemblyInstance?

    public convenience init(_ value: WebAssemblyValue, mutable: Bool = false) {
        self.init(value, mutable: mutable, owner: nil)
    }

    package convenience init(
        _ value: WebAssemblyValue,
        mutable: Bool = false,
        declared: WebAssemblyValueType
    ) throws {
        guard value.matches(declared, in: []) else {
            throw WebAssemblyTrap.typeMismatch
        }
        self.init(value, mutable: mutable, owner: nil, declared: declared)
    }

    init(
        _ value: WebAssemblyValue,
        mutable: Bool,
        owner: WebAssemblyInstance?,
        declared: WebAssemblyValueType? = nil
    ) {
        definitions = owner?.module.declarations.definitions ?? []
        type = .init(value: declared ?? value.type, isMutable: mutable)
        cell = Cell(value: value, owner: owner)
        retainedOwner = nil
    }

    private init(exporting global: WebAssemblyGlobalInstance) {
        definitions = global.definitions
        type = global.type
        cell = global.cell
        retainedOwner = cell.owner
    }

    var exported: WebAssemblyGlobalInstance {
        cell.owner == nil || retainedOwner != nil ? self : WebAssemblyGlobalInstance(exporting: self)
    }

    public func set(_ value: WebAssemblyValue) throws {
        guard type.isMutable, value.matches(type.value, in: definitions) else {
            throw WebAssemblyTrap.typeMismatch
        }
        cell.value = value.forStorage(in: cell.owner)
    }
}

public final class WebAssemblyFunction: Equatable {
    public typealias Callback = ([WebAssemblyValue]) throws -> [WebAssemblyValue]
    public let type: WebAssemblyFunctionType
    private let definitions: [GCType]
    private let hostTypeIndex: UInt32?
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

    /// Module function index for a guest function, accounting for imported functions.
    package var moduleFunctionIndex: Int? {
        guard case .guest(let instance, let index) = body else { return nil }
        return instance.importedFunctionCount + index
    }

    package struct Identity: Hashable {
        let owner: ObjectIdentifier
        let index: Int?
    }

    public init(type: WebAssemblyFunctionType, callback: @escaping Callback) {
        self.type = type
        self.definitions = []
        self.hostTypeIndex = nil
        body = .host(callback)
    }

    package init(
        typeIndex: UInt32,
        declarations: WebAssemblyDeclarations,
        callback: @escaping Callback
    ) {
        self.type = declarations.functionTypes[Int(typeIndex)]
        self.definitions = declarations.definitions
        self.hostTypeIndex = typeIndex
        body = .host(callback)
    }

    init(instance: WebAssemblyInstance, index: Int) {
        let declarations = instance.module.declarations
        type = declarations.functionTypes[Int(declarations.definedFunctionTypeIndices[index])]
        definitions = []
        hostTypeIndex = nil
        body = .guest(instance, index)
    }

    init(storing function: WebAssemblyFunction, instance: WebAssemblyInstance, index: Int) {
        type = function.type
        definitions = []
        hostTypeIndex = nil
        body = .stored(.init(instance: instance, index: index))
    }

    func matches(_ index: UInt32, in declarations: WebAssemblyDeclarations) -> Bool {
        if case .guest(let owner, let i) = body {
            let source = owner.module.declarations
            return declarations.definitions.subtype(
                .indexed(source.definedFunctionTypeIndices[i]),
                .indexed(index),
                from: source.definitions
            )
        }
        if let hostTypeIndex, !definitions.isEmpty {
            return declarations.definitions.subtype(
                .indexed(hostTypeIndex),
                .indexed(index),
                from: definitions
            )
        }
        return type == declarations.functionTypes[Int(index)]
    }
    package func accepts(_ value: WebAssemblyValue, as type: WebAssemblyValueType) -> Bool {
        if case .guest(let owner, _) = body {
            return value.matches(type, in: owner.module.declarations.definitions)
        }
        return value.matches(type, in: definitions)
    }
    public func call(_ arguments: [WebAssemblyValue] = []) throws -> [WebAssemblyValue] {
        switch body {
        case .host(let callback):
            guard arguments.elementsEqual(type.parameters, by: { accepts($0, as: $1) }) else {
                throw WebAssemblyTrap.typeMismatch
            }
            let results = try callback(arguments)
            guard results.elementsEqual(type.results, by: { accepts($0, as: $1) }) else {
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
