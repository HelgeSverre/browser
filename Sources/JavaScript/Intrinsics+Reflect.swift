import Foundation

extension JSInterpreter {
    func installReflect() {
        let reflect = makeObject()
        globalObject.defineOwn("Reflect", .hidden(.object(reflect)))
        defineTag(reflect, "Reflect")

        func target(_ arguments: UnsafeBufferPointer<JSValue>, _ name: String) throws -> JSObject {
            try requireObject(arguments.at(0), "Reflect.\(name)")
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
        method(reflect, "get", 2) { interpreter, _, arguments, _ in
            let object = try target(arguments, "get")
            let rawKey = arguments.at(1)
            if case .string(let name) = rawKey {
                if let packed = name.packedASCII, object.storesName(packed),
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
        method(reflect, "has", 2) { interpreter, _, arguments, _ in
            let object = try target(arguments, "has")
            return .boolean(
                try interpreter.hasProperty(object, try interpreter.toPropertyKey(arguments.at(1)))
            )
        }
        method(reflect, "isExtensible", 1) { interpreter, _, arguments, _ in
            .boolean(try interpreter.isExtensible(try target(arguments, "isExtensible")))
        }
        method(reflect, "ownKeys", 1) { interpreter, _, arguments, _ in
            let keys = try interpreter.ownPropertyKeys(try target(arguments, "ownKeys"))
            return .object(interpreter.makeArray(keys.map(\.value)))
        }
        method(reflect, "preventExtensions", 1) { interpreter, _, arguments, _ in
            .boolean(try interpreter.preventExtensions(try target(arguments, "preventExtensions")))
        }
        method(reflect, "set", 3) { interpreter, _, arguments, _ in
            let object = try target(arguments, "set")
            let key = try interpreter.toPropertyKey(arguments.at(1))
            let receiver = arguments.count > 3 ? arguments[3] : arguments[0]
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
