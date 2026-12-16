/// The integer payloads are signed bit patterns. Floating-point payloads preserve NaNs and signed zero.
public enum WebAssemblyValue: Equatable {
    case i32(Int32)
    case i64(Int64)
    case f32(UInt32)
    case f64(UInt64)
    case function(WebAssemblyFunction?)
    case external(WebAssemblyExternalReference?)

    public var type: WebAssemblyValueType {
        switch self {
        case .i32: .i32
        case .i64: .i64
        case .f32: .f32
        case .f64: .f64
        case .function: .nullable(.function)
        case .external: .nullable(.external)
        }
    }
}

/// Opaque identity supplied by the embedding application.
public final class WebAssemblyExternalReference: Equatable {
    public init() {}
    public static func == (lhs: WebAssemblyExternalReference, rhs: WebAssemblyExternalReference) -> Bool {
        lhs === rhs
    }
}

public final class WebAssemblyGlobalInstance {
    public let type: WebAssemblyGlobalType
    public private(set) var value: WebAssemblyValue

    public init(_ value: WebAssemblyValue, mutable: Bool = false) {
        self.value = value
        type = .init(value: value.type, isMutable: mutable)
    }

    public func set(_ value: WebAssemblyValue) throws {
        guard type.isMutable, value.type == type.value else { throw WebAssemblyTrap.typeMismatch }
        self.value = value
    }
}

public final class WebAssemblyFunction: Equatable {
    public typealias Callback = ([WebAssemblyValue]) throws -> [WebAssemblyValue]
    public let type: WebAssemblyFunctionType
    let callback: Callback

    public init(type: WebAssemblyFunctionType, callback: @escaping Callback) {
        self.type = type
        self.callback = callback
    }

    public func call(_ arguments: [WebAssemblyValue] = []) throws -> [WebAssemblyValue] {
        guard arguments.lazy.map(\.type).elementsEqual(type.parameters) else {
            throw WebAssemblyTrap.typeMismatch
        }
        let results = try callback(arguments)
        guard results.lazy.map(\.type).elementsEqual(type.results) else {
            throw WebAssemblyTrap.typeMismatch
        }
        return results
    }

    public static func == (lhs: WebAssemblyFunction, rhs: WebAssemblyFunction) -> Bool { lhs === rhs }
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
