import Foundation

extension JSInterpreter {
    func installReflect() {
        let reflect = makeObject()
        globalObject.defineOwn("Reflect", .hidden(.object(reflect)))
        defineTag(reflect, "Reflect")

        @inline(__always)
        func target(_ arguments: UnsafeBufferPointer<JSValue>, _ name: StaticString) throws -> JSObject {
            guard case .object(let object) = arguments.at(0) else {
                throw JSError.type("Reflect.\(name) requires an object")
            }
            return object
        }

        method(reflect, "apply", 3) { interpreter, _, arguments, _ in
            guard JSInterpreter.isCallable(arguments.at(0)) else {
                throw JSError.type("Reflect.apply requires a function")
            }
            let list = try interpreter.list(fromArrayLike: arguments.at(2))
            return try interpreter.call(arguments.at(0), this: arguments.at(1), list)
        }.forwarding = .reflectApply
        method(reflect, "construct", 2) { interpreter, _, arguments, _ in
            guard case .object(let constructor) = arguments.at(0), JSInterpreter.isConstructor(constructor)
            else { throw JSError.type("Reflect.construct requires a constructor") }
            var newTarget = constructor
            if arguments.count > 2 {
                guard case .object(let object) = arguments[2], JSInterpreter.isConstructor(object) else {
                    throw JSError.type("the new target of Reflect.construct must be a constructor")
                }
                newTarget = object
            }
            let list = try interpreter.list(fromArrayLike: arguments.at(1))
            return try interpreter.construct(constructor, list, newTarget: newTarget)
        }
        method(reflect, "defineProperty", 3) { interpreter, _, arguments, _ in
            let object = try target(arguments, "defineProperty")
            let key = try interpreter.toPropertyKey(arguments.at(1))
            let descriptor = try interpreter.toPropertyDescriptor(arguments.at(2))
            return .boolean(try interpreter.defineOwnProperty(object, key, descriptor, origin: .data))
        }
        method(reflect, "deleteProperty", 2) { interpreter, _, arguments, _ in
            let object = try target(arguments, "deleteProperty")
            return .boolean(
                try interpreter.deleteProperty(object, try interpreter.toPropertyKey(arguments.at(1)))
            )
        }
        let getDirect: JSDirectBody = { arguments, count, result, _ in
            guard count >= 2 else { return false }
            let args = arguments.assumingMemoryBound(to: JSValue.self)
            guard args.isObject, let packed = (args + 1).words.pointee.inlinePackedASCII else {
                return false
            }
            let dst = result.assumingMemoryBound(to: JSValue.self)
            return args.knownObject._withUnsafeGuaranteedRef {
                $0.directOwnData(packed: packed, into: dst)
            }
        }
        method(reflect, "get", 2, direct: getDirect) { interpreter, _, arguments, _ in
            let object = try target(arguments, "get")
            let rawKey = arguments.at(1)
            if case .string(let name) = rawKey {
                if let packed = name.packedASCII, object.hostProperties?.value == nil,
                    let value = object.ownData(packed: packed)
                {
                    return value
                }
                return try interpreter.get(
                    object,
                    .string(name),
                    receiver: arguments.count > 2 ? arguments[2] : arguments[0]
                )
            }
            let key = try interpreter.toPropertyKey(rawKey)
            return try interpreter.get(
                object,
                key,
                receiver: arguments.count > 2 ? arguments[2] : arguments[0]
            )
        }
        method(reflect, "getOwnPropertyDescriptor", 2) { interpreter, _, arguments, _ in
            let object = try target(arguments, "getOwnPropertyDescriptor")
            let key = try interpreter.toPropertyKey(arguments.at(1))
            return try interpreter.getOwnProperty(object, key).map(interpreter.fromPropertyDescriptor)
                ?? .undefined
        }
        method(reflect, "getPrototypeOf", 1) { interpreter, _, arguments, _ in
            try interpreter.getPrototypeOf(try target(arguments, "getPrototypeOf")).map(JSValue.object)
                ?? .null
        }
        let hasDirect: JSDirectBody = { arguments, count, result, _ in
            guard count >= 2 else { return false }
            let args = arguments.assumingMemoryBound(to: JSValue.self)
            guard args.isObject, let packed = (args + 1).words.pointee.inlinePackedASCII else {
                return false
            }
            let found = args.knownObject._withUnsafeGuaranteedRef { object in
                object.hostProperties?.lazy == nil
                    && object.storesName(packed)
                    && object.shape.index(packed: packed) != nil
            }
            guard found else { return false }
            result.assumingMemoryBound(to: JSValue.self).setBoolean(true)
            return true
        }
        method(reflect, "has", 2, direct: hasDirect) { interpreter, _, arguments, _ in
            let object = try target(arguments, "has")
            let rawKey = arguments.at(1)
            if case .string(let name) = rawKey {
                if let packed = name.packedASCII, object.hostProperties?.lazy == nil,
                    object.storesName(packed),
                    object.shape.index(packed: packed) != nil
                {
                    return .boolean(true)
                }
                return .boolean(try interpreter.hasProperty(object, .string(name)))
            }
            return .boolean(try interpreter.hasProperty(object, try interpreter.toPropertyKey(rawKey)))
        }
        method(reflect, "isExtensible", 1) { interpreter, _, arguments, _ in
            .boolean(try interpreter.isExtensible(try target(arguments, "isExtensible")))
        }
        let ownKeysDirect: JSDirectBody = { arguments, count, result, rawInterpreter in
            guard count >= 1 else { return false }
            let args = arguments.assumingMemoryBound(to: JSValue.self)
            guard case .object(let object) = args[0],
                object.hasFastOrdinaryShape,
                !object.hasStoredSymbols,
                let keyCount = object.countOrdinaryStringKeys(enumerableOnly: false)
            else { return false }
            return Unmanaged<JSInterpreter>.fromOpaque(rawInterpreter)._withUnsafeGuaranteedRef {
                interpreter in
                let remaining = interpreter.executionState.pointee.stepsRemaining
                guard keyCount <= 62, remaining & 63 >= 2 + keyCount else { return false }
                let array = interpreter.makePooledArray()
                array.fillStringKeys(of: object, count: keyCount, enumerableOnly: false)
                interpreter.executionState.pointee.stepsRemaining = remaining &- keyCount
                return JSDirect.store(.object(array), in: result)
            }
        }
        method(reflect, "ownKeys", 1, direct: ownKeysDirect) { interpreter, _, arguments, _ in
            let keys = try interpreter.ownPropertyKeys(try target(arguments, "ownKeys"))
            return .object(interpreter.makeArray(keys.map(\.value)))
        }
        method(reflect, "preventExtensions", 1) { interpreter, _, arguments, _ in
            .boolean(try interpreter.preventExtensions(try target(arguments, "preventExtensions")))
        }
        let setDirect: JSDirectBody = { arguments, count, result, _ in
            guard count >= 3 else { return false }
            let args = arguments.assumingMemoryBound(to: JSValue.self)
            guard args.isObject, let packed = (args + 1).words.pointee.inlinePackedASCII else {
                return false
            }
            if count >= 4 {
                let receiver = args + 3
                guard receiver.isObject,
                    receiver.words.pointee.payload.bitPattern == args.words.pointee.payload.bitPattern
                else { return false }
            }
            let stored = args.knownObject._withUnsafeGuaranteedRef { object in
                object.replaceOwnWritableData(packed: packed, from: args + 2)
            }
            guard stored else { return false }
            result.assumingMemoryBound(to: JSValue.self).setBoolean(true)
            return true
        }
        method(reflect, "set", 3, direct: setDirect) { interpreter, _, arguments, _ in
            let object = try target(arguments, "set")
            let rawKey = arguments.at(1)
            let receiver = arguments.count > 3 ? arguments[3] : arguments[0]
            let key: JSPropertyKey
            if case .string(let name) = rawKey {
                key = .string(name)
            } else {
                key = try interpreter.toPropertyKey(rawKey)
            }
            return .boolean(
                try interpreter.set(object, key, arguments.at(2), receiver: receiver, origin: .data)
            )
        }
        method(reflect, "setPrototypeOf", 2) { interpreter, _, arguments, _ in
            let object = try target(arguments, "setPrototypeOf")
            switch arguments.at(1) {
            case .object, .null: break
            default: throw JSError.type("an object prototype may only be an object or null")
            }
            return .boolean(try interpreter.setPrototype(of: .object(object), to: arguments.at(1)))
        }
    }
}
