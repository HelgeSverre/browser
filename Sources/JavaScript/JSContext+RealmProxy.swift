extension JSContext {
    /// Keep the target's code and object graph in its own interpreter. The
    /// embedder supplies identity mapping and revalidates access on every trap.
    package func makeRealmProxy(
        for object: JSObject,
        access: @escaping () throws -> JSContext,
        toLocal: @escaping (JSValue) throws -> JSValue,
        toOwner: @escaping (JSValue) throws -> JSValue
    ) throws -> JSObject {
        func remote<T>(_ body: (JSInterpreter) throws -> T) throws -> T {
            let owner = try access()
            return try owner.withRealmAccess(translatingErrors: toLocal) {
                try body(owner.interpreter)
            }
        }

        let target: JSObject
        if object.callable != nil {
            target = interpreter.makeBuiltin("", 0, constructs: JSInterpreter.isConstructor(object)) {
                _,
                receiver,
                arguments,
                newTarget in
                let values = try arguments.map(toOwner)
                return try remote { vm in
                    if let newTarget {
                        guard case .object(let constructor) = try toOwner(.object(newTarget)) else {
                            throw JSError.type("Invalid constructor")
                        }
                        return try toLocal(vm.construct(object, values, newTarget: constructor))
                    }
                    return try toLocal(vm.call(.object(object), this: toOwner(receiver), values))
                }
            }
        } else if try remote({ try $0.isArray(.object(object)) }) {
            target = interpreter.makeArray()
        } else {
            target = interpreter.makeObject(prototype: nil)
        }

        let handler = interpreter.makeObject(prototype: nil)
        interpreter.method(handler, "get", 3) { local, _, arguments, _ in
            let key = try local.toPropertyKey(arguments[1])
            return try remote { vm in
                try toLocal(vm.get(object, key, receiver: toOwner(arguments[2])))
            }
        }
        interpreter.method(handler, "set", 4) { local, _, arguments, _ in
            let key = try local.toPropertyKey(arguments[1])
            return try remote { vm in
                .boolean(try vm.set(object, key, toOwner(arguments[2]), receiver: toOwner(arguments[3])))
            }
        }
        interpreter.method(handler, "has", 2) { local, _, arguments, _ in
            let key = try local.toPropertyKey(arguments[1])
            return .boolean(try remote { try $0.hasProperty(object, key) })
        }
        interpreter.method(handler, "deleteProperty", 2) { local, _, arguments, _ in
            let key = try local.toPropertyKey(arguments[1])
            return .boolean(try remote { try $0.deleteProperty(object, key) })
        }
        interpreter.method(handler, "ownKeys", 1) { local, _, _, _ in
            let keys = try remote { try $0.ownPropertyKeys(object) }
            return .object(local.makeArray(keys.map(\.value)))
        }
        interpreter.method(handler, "getPrototypeOf", 1) { _, _, _, _ in
            try remote { vm in
                guard let prototype = try vm.getPrototypeOf(object) else { return .null }
                return try toLocal(.object(prototype))
            }
        }
        interpreter.method(handler, "getOwnPropertyDescriptor", 2) { local, _, arguments, _ in
            let key = try local.toPropertyKey(arguments[1])
            return try remote { vm in
                guard var property = try vm.getOwnProperty(object, key) else { return .undefined }
                switch property.slot {
                case .data(let value): property.slot = .data(try toLocal(value))
                case .accessor(let get, let set):
                    func wrap(_ function: JSObject?) throws -> JSObject? {
                        guard let function, case .object(let local) = try toLocal(.object(function)) else {
                            return nil
                        }
                        return local
                    }
                    property.slot = .accessor(getter: try wrap(get), setter: try wrap(set))
                case .host(let accessor): property.slot = .data(try toLocal(accessor.getter()))
                }
                return local.fromPropertyDescriptor(property)
            }
        }
        interpreter.method(handler, "defineProperty", 3) { local, _, arguments, _ in
            let key = try local.toPropertyKey(arguments[1])
            var descriptor = try local.toPropertyDescriptor(arguments[2])
            func own(_ function: JSObject?) throws -> JSObject? {
                guard let function, case .object(let result) = try toOwner(.object(function)) else {
                    return nil
                }
                return result
            }
            descriptor.value = try descriptor.value.map(toOwner)
            descriptor.getter = try own(descriptor.getter)
            descriptor.setter = try own(descriptor.setter)
            return try remote { .boolean(try $0.defineOwnProperty(object, key, descriptor)) }
        }
        interpreter.method(handler, "setPrototypeOf", 2) { _, _, arguments, _ in
            let prototype = try toOwner(arguments[1])
            return try remote { .boolean(try $0.setPrototype(of: .object(object), to: prototype)) }
        }
        interpreter.method(handler, "isExtensible", 1) { _, _, _, _ in
            try remote { .boolean(try $0.isExtensible(object)) }
        }
        interpreter.method(handler, "preventExtensions", 1) { _, _, _, _ in
            try remote { .boolean(try $0.preventExtensions(object)) }
        }
        let view = try interpreter.makeProxy(.object(target), .object(handler), isView: true)
        view.proxy?.viewed = object
        return view
    }
}

extension JSObject {
    /// The object of another realm that this one stands for, or the object itself.
    package var resolvingView: JSObject { proxy?.viewed ?? self }
}
