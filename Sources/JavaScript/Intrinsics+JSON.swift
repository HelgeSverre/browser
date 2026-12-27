import Foundation

extension JSContext {
    /// Parse host-supplied JSON without consulting a replaceable global or reviver.
    package func parseJSON(_ source: String) throws -> JSValue {
        try perform {
            try interpreter.withActivation { try interpreter.parseJSON(JSString(source)) }
        }
    }

    /// Serialize a value using intrinsic JSON.stringify semantics without a replacer or space.
    /// Returns `nil` when JSON.stringify would return `undefined`.
    package func stringifyJSON(_ value: JSValue) throws -> String? {
        try perform {
            try interpreter.withActivation {
                var writer = JSONWriter(interpreter)
                return try writer.text(for: value)?.text
            }
        }
    }
}

extension JSValue {
    /// Own data entries of a parsed JSON object in property order. Arrays and
    /// primitives are distinct JSON types, and inherited keys are never read.
    package var jsonObjectEntries: [(JSString, JSValue)]? {
        guard case .object(let object) = self, object.kind == .ordinary else { return nil }
        return object.ownStringKeys().compactMap { name in
            guard case .data(let value) = object.ownProperty(.string(name))?.slot else { return nil }
            return (name, value)
        }
    }
}

extension JSInterpreter {
    /// Runs the same parser used by the JSON intrinsic without evaluating source text.
    func parseJSON(_ text: JSString) throws -> JSValue {
        try text.withView { view in
            var parser = JSONParser(view, interpreter: self)
            return try parser.parse()
        }
    }

    func installJSON() {
        let json = makeObject()
        globalObject.defineOwn("JSON", .hidden(.object(json)))
        defineTag(json, "JSON")

        method(json, "parse", 2) { interpreter, _, arguments, _ in
            let value = try interpreter.parseJSON(try interpreter.toJSString(arguments.at(0)))
            guard JSInterpreter.isCallable(arguments.at(1)) else { return value }
            let root = interpreter.makeObject()
            root.defineOwn("", JSProperty(slot: .data(value)))
            return try interpreter.internalize(root, "", reviver: arguments.at(1))
        }
        method(json, "stringify", 3) { interpreter, _, arguments, _ in
            var writer = JSONWriter(interpreter)
            switch arguments.at(1) {
            case .object(let replacer) where replacer.isCallable: writer.replacer = .object(replacer)
            case .object(let list) where try interpreter.isArray(arguments.at(1)):
                var keys: [JSString] = []
                for index in 0..<Int(try interpreter.lengthOfArrayLike(list)) {
                    try interpreter.step()
                    let item = try interpreter.get(list, String(index))
                    var key: JSString?
                    switch item {
                    case .string(let text): key = text
                    case .number: key = try interpreter.toJSString(item)
                    case .object(let wrapper) where wrapper.kind == .string || wrapper.kind == .number:
                        key = try interpreter.toJSString(item)
                    default: break
                    }
                    if let key, !keys.contains(key) { keys.append(key) }
                }
                writer.allowed = keys
            default: break
            }
            var space = arguments.at(2)
            if case .object(let wrapper) = space {
                if wrapper.kind == .number { space = .number(try interpreter.toNumber(space)) }
                if wrapper.kind == .string { space = .string(try interpreter.toJSString(space)) }
            }
            switch space {
            case .number(let count):
                let length = Int(min(10, max(0, JSNumber.toIntegerOrInfinity(count))))
                writer.gap = JSString(String(repeating: " ", count: length))
            case .string(let text): writer.gap = text.substring(0, min(text.length, 10))
            default: break
            }
            return try writer.text(for: arguments.at(0)).map(JSValue.string) ?? .undefined
        }
    }

    /// `InternalizeJSONProperty`.
    fileprivate func internalize(_ holder: JSObject, _ name: JSString, reviver: JSValue) throws -> JSValue {
        let value = try get(holder, .string(name))
        return try internalize(value, of: holder, { name }, reviver: reviver)
    }

    /// The same for a value that has been read. The name of an element of an array is only made for the
    /// function.
    private func internalize(
        _ value: JSValue,
        of holder: JSObject,
        _ name: () -> JSString,
        reviver: JSValue
    ) throws -> JSValue {
        try step()
        if case .object(let object) = value {
            try checkStack()
            if try isArray(value) {
                for index in 0..<Int(try lengthOfArrayLike(object)) {
                    let element = try element(of: object, at: Double(index))
                    let name = { JSNumber.text(from: Double(index)) }
                    let revived = try internalize(element, of: object, name, reviver: reviver)
                    if case .undefined = revived {
                        _ = try deleteProperty(object, .string(name()))
                    } else if object.isPlainArray, object.replaceElement(at: index, with: revived) {
                    } else {
                        _ = try defineOwnProperty(object, .string(name()), .data(revived))
                    }
                }
            } else {
                for key in try enumerableKeys(of: object) {
                    let revived = try internalize(object, key, reviver: reviver)
                    if case .undefined = revived {
                        _ = try deleteProperty(object, .string(key))
                    } else if !object.replaceOrdinaryData(key, revived) {
                        _ = try defineOwnProperty(object, .string(key), .data(revived))
                    }
                }
            }
        }
        return try callBack(reviver, this: .object(holder), count: 2) { $0 == 0 ? .string(name()) : value }
    }
}

extension JSObject {
    /// Gives a plain property of an ordinary object another value. False if it has none.
    fileprivate func replaceOrdinaryData(_ name: JSString, _ value: JSValue) -> Bool {
        guard kind == .ordinary, storesEveryNamedProperty, let index = shape.index(of: .string(name)) else {
            return false
        }
        let property = shape.property(at: index)
        guard property.attributes == .plain else { return false }
        replaceCachedData(at: property.slot, of: name, value)
        return true
    }
}
