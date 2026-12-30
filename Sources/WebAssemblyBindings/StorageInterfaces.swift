import JavaScript
import WebAssembly

extension WebAssemblyHost {
    func installMemory() {
        let type = interface("Memory", length: 1) { host, object, args in
            let descriptor = try descriptor(args)
            let wide = try host.wideAddress(descriptor)
            let (initial, maximum) = try host.bounds(descriptor, wide: wide)
            let pageValue = try host.context.property("pageSize", of: descriptor)
            let pageSize: Int
            if case .undefined = pageValue {
                pageSize = WebAssemblyMemoryInstance.pageSize
            } else {
                let bytes = try host.context.number(pageValue)
                guard bytes == 1 || bytes == Double(WebAssemblyMemoryInstance.pageSize) else {
                    throw JSError.range("Invalid WebAssembly memory page size")
                }
                pageSize = Int(bytes)
            }
            if try host.context.property("shared", of: descriptor).isTruthy {
                throw JSError.type("Shared WebAssembly memory is unavailable")
            }
            let memory: WebAssemblyMemoryInstance
            do {
                memory = try WebAssemblyMemoryInstance(
                    minimum: initial,
                    declaredMaximum: maximum,
                    limits: host.limits,
                    uses64BitAddresses: wide,
                    pageSize: pageSize
                )
            } catch {
                throw JSError.range("WebAssembly memory exceeds the allocation limit")
            }
            object.hostState = MemoryBuffer(memory)
            host.remember(object, as: .memory(ObjectIdentifier(memory)))
        }
        type.getter("buffer") { [weak context] receiver in
            guard let context else { throw JSError.host("Realm has been closed") }
            let buffer: MemoryBuffer = try state(receiver)
            return try buffer.buffer(in: context)
        }
        type.method("grow", length: 1) { [weak self] receiver, args in
            guard let self else { throw JSError.host("Realm has been closed") }
            let buffer: MemoryBuffer = try state(receiver)
            let wide = buffer.memory.uses64BitAddresses
            let delta = try index(args.first, wide: wide)
            let previous = try buffer.memory.grow(delta)
            guard previous >= 0 else { throw JSError.range("WebAssembly memory cannot grow") }
            return buffer.memory.addressValue(UInt64(previous))
        }
        type.method("type", length: 0) { [weak self] receiver, _ in
            guard let self else { throw JSError.host("Realm has been closed") }
            let buffer: MemoryBuffer = try state(receiver)
            let memory = buffer.memory
            let result = try context.makeObject()
            result["minimum"] = memory.addressValue(UInt64(memory.pages))
            if let maximum = memory.maximum {
                result["maximum"] = memory.addressValue(maximum)
            }
            result["shared"] = .boolean(false)
            result["address"] = .string(memory.uses64BitAddresses ? "i64" : "i32")
            result["pageSize"] = .number(Double(memory.pageSize))
            return .object(result)
        }
    }

    func installTable() {
        let type = interface("Table", length: 1) { host, object, args in
            let descriptor = try descriptor(args)
            let element: WebAssemblyHeapType
            switch try host.context.string(host.context.property("element", of: descriptor)) {
            case "anyfunc", "funcref": element = .function
            case "externref": element = .external
            default: throw JSError.type("Invalid WebAssembly table element")
            }
            let wide = try host.wideAddress(descriptor)
            let (initial, upper) = try host.bounds(descriptor, wide: wide)
            guard upper ?? 0 <= Int.max else { throw JSError.range("WebAssembly index out of range") }
            let maximum = upper.map(Int.init)
            let fill = try host.tableValue(args, as: element)
            let table: WebAssemblyTableInstance
            do {
                table = try WebAssemblyTableInstance(
                    element: element,
                    minimum: 0,
                    maximum: maximum,
                    limits: host.limits,
                    uses64BitAddresses: wide
                )
                guard try table.grow(initial, value: fill) >= 0 else {
                    throw WebAssemblyLinkError.resourceLimit
                }
            } catch {
                throw JSError.range("WebAssembly table exceeds the allocation limit")
            }
            object.hostState = table
            host.remember(object, as: .table(table.identity))
        }
        type.getter("length") { receiver in
            let table: WebAssemblyTableInstance = try state(receiver)
            return table.addressValue(table.count)
        }
        type.method("get", length: 1) { [weak self] receiver, args in
            guard let self else { throw JSError.host("Realm has been closed") }
            let table: WebAssemblyTableInstance = try state(receiver)
            let offset = try index(args.first, wide: table.uses64BitAddresses)
            guard offset < table.count else { throw JSError.range("Table index out of bounds") }
            return try scriptValue(table.get(offset))
        }
        type.method("set", length: 1) { [weak self] receiver, args in
            guard let self else { throw JSError.host("Realm has been closed") }
            let table: WebAssemblyTableInstance = try state(receiver)
            let offset = try index(args.first, wide: table.uses64BitAddresses)
            guard offset < table.count else { throw JSError.range("Table index out of bounds") }
            do { try table.set(offset, to: tableValue(args, as: table.element)) } catch WebAssemblyTrap
                .typeMismatch
            { throw JSError.type("Incompatible WebAssembly table element") }
            return .undefined
        }
        type.method("grow", length: 1) { [weak self] receiver, args in
            guard let self else { throw JSError.host("Realm has been closed") }
            let table: WebAssemblyTableInstance = try state(receiver)
            let delta = try index(args.first, wide: table.uses64BitAddresses)
            let previous: Int32
            do {
                previous = try table.grow(delta, value: tableValue(args, as: table.element))
            } catch WebAssemblyTrap.typeMismatch {
                throw JSError.type("Incompatible WebAssembly table element")
            }
            // The guest returns the old u32 size as i32 bits. A full table can still grow by zero.
            guard previous != -1 || delta == 0 else { throw JSError.range("WebAssembly table cannot grow") }
            return table.addressValue(UInt64(UInt32(bitPattern: previous)))
        }
        type.method("type", length: 0) { [weak self] receiver, _ in
            guard let self else { throw JSError.host("Realm has been closed") }
            let table: WebAssemblyTableInstance = try state(receiver)
            let result = try context.makeObject()
            result["element"] = .string(try heapTypeName(table.element))
            result["minimum"] = table.addressValue(UInt64(table.count))
            if let maximum = table.maximum {
                result["maximum"] = table.addressValue(maximum)
            }
            result["address"] = .string(table.uses64BitAddresses ? "i64" : "i32")
            return .object(result)
        }
    }

    private func tableValue(_ args: [JSValue], as element: WebAssemblyHeapType) throws -> WebAssemblyValue {
        let fallback: JSValue = element == .function ? .null : .undefined
        return try guestReference(args.count > 1 ? args[1] : fallback, as: element)
    }

    func installTag() {
        let type = interface("Tag", length: 1) { host, object, args in
            let parameters = try host.context.property("parameters", of: descriptor(args))
            let tag = WebAssemblyTag(parameters: try host.context.iterate(parameters).map(host.valueType))
            object.hostState = tag
            host.remember(object, as: .tag(ObjectIdentifier(tag)))
        }
        type.method("type", length: 0) { [weak self] receiver, _ in
            guard let self else { throw JSError.host("Realm has been closed") }
            let tag: WebAssemblyTag = try state(receiver)
            let result = try context.makeObject()
            result["parameters"] = try context.makeArray(
                tag.parameters.map { .string(try valueTypeName($0)) }
            )
            return .object(result)
        }
        if let jsTagObject = try? wrap("Tag", jsTag) {
            remember(jsTagObject, as: .tag(ObjectIdentifier(jsTag)))
            namespace.defineConstant("JSTag", value: .object(jsTagObject))
        }
    }

    func installFunction() {
        let create = context.makeHostFunction("Function", length: 3) { [weak self] args in
            guard let self else { throw JSError.host("Realm has been closed") }
            let descriptor = try descriptor(args)
            let parametersValue = try context.property("parameters", of: descriptor)
            let parameters = try context.iterate(parametersValue).map(valueType)
            let resultsValue = try context.property("results", of: descriptor)
            let results = try context.iterate(resultsValue).map(valueType)
            let funcValue: JSValue = args.count > 1 ? args[1] : .undefined
            let callback = try context.callback(from: funcValue)
            let functionType = WebAssemblyFunctionType(parameters: parameters, results: results)
            let function = makeHostWasmFunction(type: functionType, callback: callback)
            let exported = try export(.function(function), name: "")
            if case .object(let object) = exported,
                args.count > 2,
                case .object(let targetPrototype) = args[2],
                targetPrototype !== prototype(named: "Function")
            {
                try context.setPrototype(of: object, to: targetPrototype)
            }
            return exported
        }
        let bootstrapSource = """
            (function(ns, create) {
                const NativeFunction = globalThis.Function;
                const NativeTypeError = globalThis.TypeError;
                function Function(type, func) {
                    if (!new.target) {
                        throw new NativeTypeError("WebAssembly.Function requires 'new'");
                    }
                    const targetProto = new.target.prototype;
                    const proto =
                        (typeof targetProto === "object" && targetProto !== null)
                        || typeof targetProto === "function"
                            ? targetProto
                            : intrinsicProto;
                    return create(type, func, proto);
                }
                const intrinsicProto = Function.prototype;
                Object.setPrototypeOf(Function, NativeFunction);
                Object.setPrototypeOf(intrinsicProto, NativeFunction.prototype);
                Object.defineProperty(intrinsicProto, Symbol.toStringTag, {
                    value: "WebAssembly.Function",
                    writable: false,
                    enumerable: false,
                    configurable: true,
                });
                Object.defineProperty(Function, "prototype", {
                    value: intrinsicProto,
                    writable: false,
                    enumerable: false,
                    configurable: false,
                });
                Object.defineProperty(ns, "Function", {
                    value: Function,
                    writable: true,
                    enumerable: false,
                    configurable: true,
                });
                return Function;
            })
            """
        guard let installer = try? context.evaluate(bootstrapSource),
            let installerCallback = try? context.callback(from: installer),
            case .object(let constructor)? = try? context.invokeCallback(
                installerCallback,
                this: .undefined,
                arguments: [.object(namespace), .object(create)]
            ),
            case .object(let functionPrototype)? = constructor["prototype"]
        else { return }
        setPrototype(functionPrototype, named: "Function")
        method("type", on: constructor, length: 1) { host, args in
            let function: WebAssemblyFunction = try state(args.first)
            let result = try host.context.makeObject()
            result["parameters"] = try host.context.makeArray(
                function.type.parameters.map { .string(try host.valueTypeName($0)) }
            )
            result["results"] = try host.context.makeArray(
                function.type.results.map { .string(try host.valueTypeName($0)) }
            )
            return .object(result)
        }
    }

    func installException() {
        let type = interface("Exception", length: 2) { host, object, args in
            let tag: WebAssemblyTag = try state(args.first)
            guard args.count >= 2 else { throw JSError.type("Expected an exception payload") }
            let inputs = try host.context.iterate(args[1])
            let traceStack: Bool
            if args.count > 2 {
                switch args[2] {
                case .undefined, .null:
                    traceStack = false
                case .object:
                    traceStack = try host.context.property("traceStack", of: args[2]).isTruthy
                default:
                    throw JSError.type("Exception options must be an object")
                }
            } else {
                traceStack = false
            }
            guard !tag.parameters.contains(.v128) else {
                throw JSError.type("A v128 value cannot cross the JavaScript boundary")
            }
            guard inputs.count == tag.parameters.count else {
                throw JSError.type("Exception payload length does not match tag")
            }
            let values = try zip(inputs, tag.parameters).map { input, paramType in
                if case .reference(let ref) = paramType, !ref.isNullable, case .null = input {
                    throw JSError.type("Null value is not allowed for non-nullable reference")
                }
                return try host.guestValue(input, as: paramType)
            }
            let stack = traceStack ? host.captureStackTrace() : nil
            let exception = WebAssemblyException(tag: tag, values: values)
            object.hostState = ExceptionBox(exception, stack: stack)
            host.remember(object, as: .exception(ObjectIdentifier(exception)))
        }
        type.method("getArg", length: 2) { [weak self] receiver, args in
            guard let self else { throw JSError.host("Realm has been closed") }
            let box: ExceptionBox = try state(receiver)
            let tag: WebAssemblyTag = try state(args.first)
            let offset = try index(args.count > 1 ? args[1] : .undefined)
            guard box.exception.tag === tag else {
                throw JSError.type("Exception tag does not match")
            }
            guard offset < box.exception.values.count else {
                throw JSError.range("Exception argument index out of range")
            }
            return try scriptValue(box.exception.values[offset])
        }
        type.method("is", length: 1) { receiver, args in
            let box: ExceptionBox = try state(receiver)
            let tag: WebAssemblyTag = try state(args.first)
            return .boolean(box.exception.tag === tag)
        }
        type.getter("stack") { receiver in
            let box: ExceptionBox = try state(receiver)
            return box.stack.map { .string($0) } ?? .undefined
        }
    }

    func valueType(_ value: JSValue) throws -> WebAssemblyValueType {
        switch try context.string(value) {
        case "i32": return .i32
        case "i64": return .i64
        case "f32": return .f32
        case "f64": return .f64
        case "v128": return .v128
        case "anyfunc", "funcref": return .nullable(.function)
        case "externref": return .nullable(.external)
        case "anyref": return .nullable(.any)
        case "eqref": return .nullable(.equality)
        case "i31ref": return .nullable(.i31)
        case "structref": return .nullable(.structure)
        case "arrayref": return .nullable(.array)
        case "exnref": return .nullable(.exception)
        default: throw JSError.type("Unsupported WebAssembly value type")
        }
    }

    func valueTypeName(_ type: WebAssemblyValueType) throws -> String {
        switch type {
        case .i32: return "i32"
        case .i64: return "i64"
        case .f32: return "f32"
        case .f64: return "f64"
        case .v128: return "v128"
        case .reference(let reference):
            guard reference.isNullable else {
                throw JSError.type("Non-nullable WebAssembly reference type cannot be reflected")
            }
            return try heapTypeName(reference.heapType)
        }
    }

    func heapTypeName(_ type: WebAssemblyHeapType) throws -> String {
        switch type {
        case .function: return "funcref"
        case .external: return "externref"
        case .any: return "anyref"
        case .equality: return "eqref"
        case .i31: return "i31ref"
        case .structure: return "structref"
        case .array: return "arrayref"
        case .exception: return "exnref"
        default: throw JSError.type("Unsupported WebAssembly reference type for reflection")
        }
    }

    func installGlobal() {
        let type = interface("Global", length: 1) { host, object, args in
            let descriptor = try descriptor(args)
            let mutable = try host.context.property("mutable", of: descriptor).isTruthy
            let type = try host.valueType(host.context.property("value", of: descriptor))
            let input: JSValue = args.count > 1 ? args[1] : .undefined
            let initial: WebAssemblyValue
            if case .undefined = input {
                switch type {
                case .i64: initial = .i64(0)
                case .reference(let reference):
                    initial = try host.guestReference(
                        reference.heapType == .external ? .undefined : .null,
                        as: reference.heapType
                    )
                default: initial = try host.guestValue(.number(0), as: type)
                }
            } else {
                initial = try host.guestValue(input, as: type)
            }
            let global: WebAssemblyGlobalInstance
            do {
                global = try WebAssemblyGlobalInstance(initial, mutable: mutable, declared: type)
            } catch WebAssemblyTrap.typeMismatch {
                throw JSError.type("Incompatible WebAssembly global value")
            }
            object.hostState = global
            host.remember(object, as: .global(global.identity))
        }
        let read: (JSValue) throws -> JSValue = { [weak self] receiver in
            guard let self else { throw JSError.host("Realm has been closed") }
            let global: WebAssemblyGlobalInstance = try state(receiver)
            return try scriptValue(global.value)
        }
        type.accessor("value", get: read) { [weak self] receiver, value in
            guard let self else { throw JSError.host("Realm has been closed") }
            let global: WebAssemblyGlobalInstance = try state(receiver)
            guard global.type.isMutable else { throw JSError.type("Immutable WebAssembly global") }
            do { try global.set(guestValue(value, as: global.type.value)) } catch WebAssemblyTrap.typeMismatch
            { throw JSError.type("Incompatible WebAssembly global value") }
        }
        type.method("valueOf", length: 0) { receiver, _ in try read(receiver) }
        type.method("type", length: 0) { [weak self] receiver, _ in
            guard let self else { throw JSError.host("Realm has been closed") }
            let global: WebAssemblyGlobalInstance = try state(receiver)
            let result = try context.makeObject()
            result["value"] = .string(try valueTypeName(global.type.value))
            result["mutable"] = .boolean(global.type.isMutable)
            return .object(result)
        }
    }

    private func wideAddress(_ descriptor: JSValue) throws -> Bool {
        let address = try context.property("address", of: descriptor)
        if case .undefined = address { return false }
        switch try context.string(address) {
        case "i32": return false
        case "i64": return true
        default: throw JSError.type("Invalid WebAssembly address type")
        }
    }

    private func bounds(_ descriptor: JSValue, wide: Bool = false) throws -> (Int, UInt64?) {
        let initialValue = try context.property("initial", of: descriptor)
        let initial: Int? =
            if case .undefined = initialValue { nil } else { try index(initialValue, wide: wide) }
        let maximumValue = try context.property("maximum", of: descriptor)
        let maximum: UInt64? =
            if case .undefined = maximumValue { nil } else { try unsignedIndex(maximumValue, wide: wide) }
        let minimumValue = try context.property("minimum", of: descriptor)
        let minimum: Int? =
            if case .undefined = minimumValue { nil } else { try index(minimumValue, wide: wide) }
        if initial != nil, minimum != nil {
            throw JSError.type("Descriptor cannot specify both initial and minimum")
        }
        guard let lower = initial ?? minimum else {
            throw JSError.type("Descriptor must specify initial or minimum")
        }
        if let maximum, maximum < lower {
            throw JSError.range("Maximum is smaller than initial")
        }
        return (lower, maximum)
    }

    private func index(_ value: JSValue?, wide: Bool = false) throws -> Int {
        guard let value else { throw JSError.type("Missing WebAssembly index") }
        guard let n = Int(exactly: try unsignedIndex(value, wide: wide)) else {
            throw JSError.range("WebAssembly index out of range")
        }
        return n
    }

    private func unsignedIndex(_ value: JSValue, wide: Bool) throws -> UInt64 {
        if wide {
            let n = try context.bigInt(value)
            guard n == JSBigInt(bitPattern: n.lowWord, signed: false)
            else { throw JSError.range("WebAssembly index out of range") }
            return n.lowWord
        }
        let index = try context.number(value).rounded(.towardZero)
        guard let unsigned = UInt32(exactly: index) else {
            throw JSError.type("Expected an unsigned 32-bit index")
        }
        return UInt64(unsigned)
    }
}

extension WebAssemblyMemoryInstance {
    fileprivate func addressValue(_ n: UInt64) -> JSValue {
        uses64BitAddresses ? .bigInt(JSBigInt(bitPattern: n, signed: false)) : .number(Double(n))
    }
}

extension WebAssemblyTableInstance {
    fileprivate func addressValue(_ n: Int) -> JSValue {
        addressValue(UInt64(n))
    }

    fileprivate func addressValue(_ n: UInt64) -> JSValue {
        uses64BitAddresses ? .bigInt(JSBigInt(bitPattern: n, signed: false)) : .number(Double(n))
    }
}

private func descriptor(_ arguments: [JSValue]) throws -> JSValue {
    guard let first = arguments.first, case .object = first else {
        throw JSError.type("Expected a WebAssembly descriptor")
    }
    return first
}
