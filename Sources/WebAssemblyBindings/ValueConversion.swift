import JavaScript
import WebAssembly

enum ExternalKey: Hashable {
    case function(WebAssemblyFunction.Identity)
    case memory(ObjectIdentifier)
    case global(ObjectIdentifier)
    case table(ObjectIdentifier)
    case gc(ObjectIdentifier)
    case tag(ObjectIdentifier)
    case exception(ObjectIdentifier)
}

final class ExceptionBox {
    let exception: WebAssemblyException
    let stack: String?

    init(_ exception: WebAssemblyException, stack: String? = nil) {
        self.exception = exception
        self.stack = stack
    }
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
            let function = makeHostWasmFunction(type: type, callback: callback)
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

    func makeHostWasmFunction(
        type: WebAssemblyFunctionType,
        callback: JSCallback
    ) -> WebAssemblyFunction {
        WebAssemblyFunction(type: type) { [weak self] args in
            guard let self else { throw JSError.host("Realm has been closed") }
            do {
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
            } catch {
                throw wasmThrownException(for: error)
            }
        }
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
                    let input: JSValue = index < arguments.count ? arguments[index] : .undefined
                    if case .reference(let ref) = type {
                        if case .null = input, ref.isNullable, case .indexed = ref.heapType,
                            function.accepts(.function(nil), as: type)
                        {
                            return WebAssemblyValue.function(nil)
                        }
                        let value = try guestReference(input, as: ref.heapType)
                        guard function.accepts(value, as: type) else {
                            throw JSError.type("Incompatible WebAssembly reference")
                        }
                        return value
                    }
                    return try guestValue(input, as: type)
                }
                do {
                    let results = try function.call(values)
                    switch results.count {
                    case 0: return .undefined
                    case 1: return try scriptValue(results[0])
                    default: return try context.makeArray(results.map(scriptValue))
                    }
                } catch let thrown as WebAssemblyThrownException {
                    throw try jsException(for: thrown.exception)
                } catch let trap as WebAssemblyTrap {
                    throw runtimeError(trap)
                }
            }
            if let functionPrototype = prototype(named: "Function") {
                try context.setPrototype(of: object, to: functionPrototype)
            }
            object.hostState = function
        }
        remember(object, as: key)
        return .object(object)
    }

    func jsException(for exception: WebAssemblyException) throws -> any Error {
        if exception.tag === jsTag {
            let value = try exception.values.first.map(scriptValue) ?? .undefined
            return JSStoredError.thrown(value).error
        }
        return JSStoredError.thrown(.object(try wrapException(exception))).error
    }

    func wrapException(_ exception: WebAssemblyException) throws -> JSObject {
        let key = ExternalKey.exception(ObjectIdentifier(exception))
        if let existing = wrapper(for: key) { return existing }
        let object = try wrap("Exception", ExceptionBox(exception))
        remember(object, as: key)
        return object
    }

    func wasmThrownException(for error: any Error) -> any Error {
        if error is WebAssemblyThrownException || error is WebAssemblyTrap { return error }
        let jsValue: JSValue
        switch JSStoredError(error) {
        case .thrown(let value):
            jsValue = value
        case .native(let native):
            switch native {
            case JSError.syntax(let message):
                jsValue = materializedHostError("SyntaxError", message)
            case JSError.reference(let message):
                jsValue = materializedHostError("ReferenceError", message)
            case JSError.type(let message):
                jsValue = materializedHostError("TypeError", message)
            case JSError.range(let message):
                jsValue = materializedHostError("RangeError", message)
            default:
                return error
            }
        }
        if case .object(let object) = jsValue,
            let box = object.hostState as? ExceptionBox,
            box.exception.tag !== jsTag
        {
            return WebAssemblyThrownException(exception: box.exception)
        }
        let payload = (try? guestReference(jsValue, as: .external)) ?? .external(nil)
        return WebAssemblyThrownException(
            exception: WebAssemblyException(tag: jsTag, values: [payload])
        )
    }

    func captureStackTrace() -> String? {
        guard case .thrown(let errorValue) = JSStoredError(context.hostError("WebAssembly.Exception", "")),
            case .string(let trace) = try? context.property("stack", of: errorValue)
        else { return nil }
        return trace.text
    }

    private func materializedHostError(_ name: String, _ message: String) -> JSValue {
        if case .thrown(let value) = JSStoredError(context.hostError(name, message)) {
            return value
        }
        return .undefined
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
        case .external, .noExternal:
            if case .null = value { return .external(nil) }
            if case .object(let object) = value, let ref = object.hostState as? WebAssemblyGCObject {
                return .external(.init(payload: ref))
            }
            if case .number(let n) = value, let i = i31(n) { return .external(.init(payload: BoxedI31(i))) }
            return .external(WebAssemblyExternalReference(payload: ExternalValue(value)))
        case .function, .noFunction:
            if case .null = value { return .function(nil) }
            let function: WebAssemblyFunction = try state(value)
            return .function(function)
        case .exception, .noException: throw JSError.type("Unsupported exception reference")
        default:
            if case .null = value { return .gc(nil) }
            if case .object(let object) = value {
                if let ref = object.hostState as? WebAssemblyGCObject { return .gc(ref) }
                if case .indexed = type, let function = object.hostState as? WebAssemblyFunction {
                    return .function(function)
                }
            }
            if case .number(let n) = value, let i = i31(n) { return .i31(i) }
            return .any(.init(payload: ExternalValue(value)))
        }
    }

    private func i31(_ n: Double) -> Int32? {
        guard let i = Int32(exactly: n), i >= -(1 << 30), i < 1 << 30, n != 0 || n.sign == .plus else {
            return nil
        }
        return i
    }
    func scriptValue(_ value: WebAssemblyValue) throws -> JSValue {
        switch value {
        case .v128: throw JSError.type("A v128 value cannot cross the JavaScript boundary")
        case .exception: throw JSError.type("An exnref value cannot cross the JavaScript boundary")
        case .i32(let number): return .number(Double(number))
        case .i64(let value): return .bigInt(JSBigInt(bitPattern: UInt64(bitPattern: value), signed: true))
        case .f32(let bits): return .number(Double(Float(bitPattern: bits)))
        case .f64(let bits): return .number(Double(bitPattern: bits))
        case .gc(let object):
            guard let object else { return .null }
            let key = ExternalKey.gc(ObjectIdentifier(object))
            if let existing = wrapper(for: key) { return .object(existing) }
            let wrapper = context.frozenRecord([])
            wrapper.hostState = object
            wrapper.allowsPrivateElements = false
            remember(wrapper, as: key)
            return .object(wrapper)
        case .i31(let value): return .number(Double(value))
        case .any(let reference): return (reference.payload as? ExternalValue)?.value ?? .null
        case .external(let reference):
            if let object = reference?.payload as? WebAssemblyGCObject { return try scriptValue(.gc(object)) }
            if let n = reference?.payload as? BoxedI31 { return .number(Double(n.value)) }
            return (reference?.payload as? ExternalValue)?.value ?? .null
        case .function(let function):
            guard let function else { return .null }
            return try export(
                .function(function),
                name: function.moduleFunctionIndex.map(String.init) ?? ""
            )
        }
    }

    func externalString(_ value: WebAssemblyValue) -> JSString? {
        guard case .external(let reference?) = value,
            let external = reference.payload as? ExternalValue,
            case .string(let text) = external.value
        else { return nil }
        return text
    }

    func externalValue(for string: JSString) -> WebAssemblyValue {
        .external(WebAssemblyExternalReference(payload: ExternalValue(.string(string))))
    }
}
