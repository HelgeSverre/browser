import JavaScript
import WebAssembly

extension WebAssemblyHost {
    func installMemory() {
        let type = interface("Memory", length: 1) { host, object, args in
            let descriptor = try descriptor(args)
            let (initial, maximum) = try host.bounds(descriptor)
            if try host.context.property("shared", of: descriptor).isTruthy {
                throw JSError.type("Shared WebAssembly memory is unavailable")
            }
            let memory: WebAssemblyMemoryInstance
            do {
                memory = try WebAssemblyMemoryInstance(
                    minimum: initial,
                    maximum: maximum,
                    limits: host.limits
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
            let delta = try index(args.first)
            let previous = try buffer.memory.grow(delta)
            guard previous >= 0 else { throw JSError.range("WebAssembly memory cannot grow") }
            return .number(Double(previous))
        }
    }

    func installTable() {
        let type = interface("Table", length: 1) { host, object, args in
            let descriptor = try descriptor(args)
            let element: WebAssemblyHeapType
            switch try host.context.string(host.context.property("element", of: descriptor)) {
            case "anyfunc": element = .function
            case "externref": element = .external
            default: throw JSError.type("Invalid WebAssembly table element")
            }
            let (initial, maximum) = try host.bounds(descriptor)
            let fill = try host.tableValue(args, as: element)
            let table: WebAssemblyTableInstance
            do {
                table = try WebAssemblyTableInstance(
                    element: element,
                    minimum: 0,
                    maximum: maximum,
                    limits: host.limits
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
            return .number(Double(table.count))
        }
        type.method("get", length: 1) { [weak self] receiver, args in
            guard let self else { throw JSError.host("Realm has been closed") }
            let table: WebAssemblyTableInstance = try state(receiver)
            let offset = try index(args.first)
            guard offset < table.count else { throw JSError.range("Table index out of bounds") }
            return try scriptValue(table.get(offset))
        }
        type.method("set", length: 1) { [weak self] receiver, args in
            guard let self else { throw JSError.host("Realm has been closed") }
            let table: WebAssemblyTableInstance = try state(receiver)
            let offset = try index(args.first)
            guard offset < table.count else { throw JSError.range("Table index out of bounds") }
            try table.set(offset, to: tableValue(args, as: table.element))
            return .undefined
        }
        type.method("grow", length: 1) { [weak self] receiver, args in
            guard let self else { throw JSError.host("Realm has been closed") }
            let table: WebAssemblyTableInstance = try state(receiver)
            let delta = try index(args.first)
            let previous = try table.grow(delta, value: tableValue(args, as: table.element))
            // The guest returns the old u32 size as i32 bits. A full table can still grow by zero.
            guard previous != -1 || delta == 0 else { throw JSError.range("WebAssembly table cannot grow") }
            return .number(Double(UInt32(bitPattern: previous)))
        }
    }

    private func tableValue(_ args: [JSValue], as element: WebAssemblyHeapType) throws -> WebAssemblyValue {
        let fallback: JSValue = element == .function ? .null : .undefined
        return try guestReference(args.count > 1 ? args[1] : fallback, as: element)
    }

    func installGlobal() {
        let type = interface("Global", length: 1) { host, object, args in
            let descriptor = try descriptor(args)
            let mutable = try host.context.property("mutable", of: descriptor).isTruthy
            let type: WebAssemblyValueType
            switch try host.context.string(host.context.property("value", of: descriptor)) {
            case "i32": type = .i32
            case "f32": type = .f32
            case "f64": type = .f64
            case "anyfunc": type = .nullable(.function)
            case "externref": type = .nullable(.external)
            default: throw JSError.type("Unsupported WebAssembly global type")
            }
            let input: JSValue = args.count > 1 ? args[1] : .undefined
            let initial: WebAssemblyValue
            if case .undefined = input {
                switch type {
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
            let global = WebAssemblyGlobalInstance(initial, mutable: mutable)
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
            try global.set(guestValue(value, as: global.type.value))
        }
        type.method("valueOf", length: 0) { receiver, _ in try read(receiver) }
    }

    private func bounds(_ descriptor: JSValue) throws -> (Int, Int?) {
        let initial = try index(context.property("initial", of: descriptor))
        let value = try context.property("maximum", of: descriptor)
        if case .undefined = value { return (initial, nil) }
        let maximum = try index(value)
        guard maximum >= initial else { throw JSError.range("Maximum is smaller than initial") }
        return (initial, maximum)
    }

    private func index(_ value: JSValue?) throws -> Int {
        guard let value else { throw JSError.type("Missing WebAssembly index") }
        let index = try context.number(value).rounded(.towardZero)
        guard let unsigned = UInt32(exactly: index) else {
            throw JSError.type("Expected an unsigned 32-bit index")
        }
        return Int(unsigned)
    }
}

private func descriptor(_ arguments: [JSValue]) throws -> JSValue {
    guard let first = arguments.first, case .object = first else {
        throw JSError.type("Expected a WebAssembly descriptor")
    }
    return first
}
