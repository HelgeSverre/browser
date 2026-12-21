import JavaScript
import WebAssembly

enum ExternalKey: Hashable {
    case function(WebAssemblyFunction.Identity)
    case memory(ObjectIdentifier)
    case global(ObjectIdentifier)
    case table(ObjectIdentifier)
    case tag(ObjectIdentifier)
}

private final class ExternalValue {
    let value: JSValue
    init(_ value: JSValue) { self.value = value }
}

extension WebAssemblyHost {
    func resolve(
        _ value: JSValue,
        as descriptor: WebAssemblyImportDescriptor,
        in module: WebAssemblyValidatedModule
    ) throws -> WebAssemblyExternal {
        let binding: AnyObject? = if case .object(let object) = value { object.hostState } else { nil }
        switch descriptor {
        case .function(let index):
            if let function = binding as? WebAssemblyFunction { return .function(function) }
            let type = module.declarations.functionTypes[Int(index)]
            let callback: JSCallback
            do {
                callback = try context.callback(from: value)
            } catch {
                throw context.hostError("LinkError", "A function import must be callable")
            }
            let function = WebAssemblyFunction(type: type) { [weak self] args in
                guard let self else { throw JSError.host("Realm has been closed") }
                guard !type.parameters.contains(.v128), !type.results.contains(.v128) else {
                    throw JSError.type("A v128 value cannot cross the JavaScript boundary")
                }
                let returned = try context.invokeCallback(
                    callback,
                    this: .undefined,
                    arguments: args.map(scriptValue)
                )
                switch type.results.count {
                case 0: return []
                case 1: return [try guestValue(returned, as: type.results[0])]
                default:
                    let values = try context.iterate(returned)
                    guard values.count == type.results.count else {
                        throw JSError.type("Wrong number of WebAssembly import results")
                    }
                    return try zip(values, type.results).map { try guestValue($0, as: $1) }
                }
            }
            return .function(function)
        case .memory:
            if let memory = binding as? MemoryBuffer { return .memory(memory.memory) }
        case .table:
            if let table = binding as? WebAssemblyTableInstance { return .table(table) }
        case .global(let type):
            if let global = binding as? WebAssemblyGlobalInstance { return .global(global) }
            if !type.isMutable {
                if case .reference = type.value {
                    return .global(try WebAssemblyGlobalInstance(guestValue(value, as: type.value)))
                }
                if type.value == .i64, case .bigInt = value {
                    return .global(try WebAssemblyGlobalInstance(guestValue(value, as: type.value)))
                }
                if case .number = value {
                    return .global(try WebAssemblyGlobalInstance(guestValue(value, as: type.value)))
                }
            }
        case .tag: if let tag = binding as? WebAssemblyTag { return .tag(tag) }
        }
        throw context.hostError("LinkError", "Incompatible WebAssembly import")
    }

    func export(_ external: WebAssemblyExternal, name: String) throws -> JSValue {
        let key: ExternalKey
        switch external {
        case .function(let function): key = .function(function.identity)
        case .global(let global): key = .global(global.identity)
        case .memory(let memory): key = .memory(ObjectIdentifier(memory))
        case .tag(let tag): key = .tag(ObjectIdentifier(tag))
        case .table(let table): key = .table(table.identity)
        }
        if let existing = wrapper(for: key) { return .object(existing) }
        let object: JSObject
        switch external {
        case .memory(let memory): object = try wrap("Memory", MemoryBuffer(memory))
        case .global(let global): object = try wrap("Global", global)
        case .tag(let tag): object = try wrap("Tag", tag)
        case .table(let table): object = try wrap("Table", table)
        case .function(let function):
            let parameters = function.type.parameters
            object = context.makeHostFunction(name, length: parameters.count) { [weak self] arguments in
                guard let self else { throw JSError.host("Realm has been closed") }
                guard !parameters.contains(.v128), !function.type.results.contains(.v128) else {
                    throw JSError.type("A v128 value cannot cross the JavaScript boundary")
                }
                let values = try parameters.enumerated().map { index, type in
                    try guestValue(index < arguments.count ? arguments[index] : .undefined, as: type)
                }
                do {
                    let results = try function.call(values)
                    switch results.count {
                    case 0: return .undefined
                    case 1: return try scriptValue(results[0])
                    default: return try context.makeArray(results.map(scriptValue))
                    }
                } catch let trap as WebAssemblyTrap {
                    throw runtimeError(trap)
                }
            }
            object.hostState = function
        }
        remember(object, as: key)
        return .object(object)
    }

    func guestValue(_ value: JSValue, as type: WebAssemblyValueType) throws -> WebAssemblyValue {
        switch type {
        case .i32: return .i32(try context.int32(value))
        case .f32: return .f32(try Float(context.number(value)).bitPattern)
        case .f64: return .f64(try context.number(value).bitPattern)
        case .reference(let reference): return try guestReference(value, as: reference.heapType)
        case .i64: return .i64(Int64(bitPattern: try context.bigInt(value).lowWord))
        case .v128: throw JSError.type("A v128 value cannot cross the JavaScript boundary")
        }
    }

    func guestReference(_ value: JSValue, as type: WebAssemblyHeapType) throws -> WebAssemblyValue {
        switch type {
        case .external:
            if case .null = value { return .external(nil) }
            return .external(WebAssemblyExternalReference(payload: ExternalValue(value)))
        case .function:
            if case .null = value { return .function(nil) }
            let function: WebAssemblyFunction = try state(value)
            return .function(function)
        default: throw JSError.type("Unsupported WebAssembly reference")
        }
    }

    func scriptValue(_ value: WebAssemblyValue) throws -> JSValue {
        switch value {
        case .v128: throw JSError.type("A v128 value cannot cross the JavaScript boundary")
        case .i32(let number): return .number(Double(number))
        case .i64(let value): return .bigInt(JSBigInt(bitPattern: UInt64(bitPattern: value), signed: true))
        case .f32(let bits): return .number(Double(Float(bitPattern: bits)))
        case .f64(let bits): return .number(Double(bitPattern: bits))
        case .external(let reference):
            return (reference?.payload as? ExternalValue)?.value ?? .null
        case .function(let function):
            guard let function else { return .null }
            return try export(.function(function), name: "")
        }
    }
}
