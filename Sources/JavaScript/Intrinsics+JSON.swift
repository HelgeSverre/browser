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
    func parseJSON(_ text: JSString, records: JSONParseRecords? = nil) throws -> JSValue {
        try text.withView { view in
            var parser = JSONParser(view, interpreter: self, records: records)
            return try parser.parse()
        }
    }

    func installJSON() {
        let json = makeObject()
        globalObject.defineOwn("JSON", .hidden(.object(json)))
        defineTag(json, "JSON")

        method(json, "isRawJSON", 1) { _, _, arguments, _ in
            guard case .object(let object) = arguments.at(0) else { return .boolean(false) }
            return .boolean(try object.checkedViewTarget().extra?.isRawJSON == true)
        }
        method(json, "rawJSON", 1) { interpreter, _, arguments, _ in
            let text = try interpreter.toJSString(arguments.at(0))
            try text.withView { view in
                var parser = JSONParser(view, interpreter: interpreter)
                try parser.validateRawJSON()
            }
            let object = interpreter.makeObject(prototype: nil)
            object.ensureExtra().isRawJSON = true
            object.defineOwn("rawJSON", JSProperty(slot: .data(.string(text))))
            try interpreter.setIntegrity(of: object, frozen: true)
            return .object(object)
        }
        method(json, "parse", 2) { interpreter, _, arguments, _ in
            let text = try interpreter.toJSString(arguments.at(0))
            let reviver = arguments.at(1)
            guard JSInterpreter.isCallable(reviver) else { return try interpreter.parseJSON(text) }
            if interpreter.ignoresReviverContext(reviver) {
                let value = try interpreter.parseJSON(text)
                let root = interpreter.makeObject()
                root.defineOwn("", JSProperty(slot: .data(value)))
                return try interpreter.internalize(value, of: root, { "" }, reviver: reviver)
            }
            let records = JSONParseRecords(text: text, reviver: reviver)
            let value = try interpreter.parseJSON(text, records: records)
            let root = interpreter.makeObject()
            root.defineOwn("", JSProperty(slot: .data(value)))
            return try interpreter.internalize(
                value,
                of: root,
                { "" },
                records: records,
                original: 0
            )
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
                    case .object(let wrapper):
                        let kind = try wrapper.checkedViewTarget().kind
                        if kind == .string || kind == .number { key = try interpreter.toJSString(item) }
                    default: break
                    }
                    if let key, !keys.contains(key) { keys.append(key) }
                }
                writer.allowed = keys
            default: break
            }
            var space = arguments.at(2)
            if case .object(let wrapper) = space {
                let kind = try wrapper.checkedViewTarget().kind
                if kind == .number { space = .number(try interpreter.toNumber(space)) }
                if kind == .string { space = .string(try interpreter.toJSString(space)) }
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

    /// True when `reviver` is a non-native script function whose compiled bytecode cannot observe
    /// argument index 2 (`context`). Any other callable falls back to recording source spans.
    private func ignoresReviverContext(_ reviver: JSValue) -> Bool {
        guard case .object(let object) = reviver,
            let function = object.asFunction,
            !function.isNative,
            let node = function.node,
            node.kind == .normal,
            let code = function.code ?? (try? enterableCode(of: object))
        else { return false }
        return code._withUnsafeGuaranteedRef {
            $0.entry.isCallable && $0.parameterCount < 3 && !$0.entry.takesEveryArgument
        }
    }

    /// `InternalizeJSONProperty` when the reviver cannot observe the context argument.
    private func internalize(
        _ value: JSValue,
        of holder: JSObject,
        _ name: () -> JSString,
        reviver: JSValue
    ) throws -> JSValue {
        try step()
        if case .object(let object) = value {
            try checkStack()
            if object.isProxy ? try isArray(value) : object.kind == .array {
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
            } else if object.kind == .ordinary, object.storesEveryNamedProperty,
                object.hostOperations == nil, object.hasOnlySharedNames
            {
                let shape = object.shape
                for index in 0..<Int(shape.count) {
                    guard case .string(let key) = shape.table.keys[index] else { continue }
                    let property = shape.table.properties[index]
                    guard property.attributes.contains(.enumerable) else { continue }
                    let member =
                        object.shape === shape && property.attributes.isData
                        ? object.cachedValue(at: property.slot) : try get(object, .string(key))
                    let revived = try internalize(member, of: object, { key }, reviver: reviver)
                    if case .undefined = revived {
                        _ = try deleteProperty(object, .string(key))
                    } else if object.shape === shape && property.attributes == .plain {
                        object.replaceCachedData(at: property.slot, of: key, revived)
                    } else if !object.replaceOrdinaryData(key, revived) {
                        _ = try defineOwnProperty(object, .string(key), .data(revived))
                    }
                }
            } else {
                for key in try enumerableKeys(of: object) {
                    let member = try get(object, .string(key))
                    let revived = try internalize(member, of: object, { key }, reviver: reviver)
                    if case .undefined = revived {
                        _ = try deleteProperty(object, .string(key))
                    } else if !object.replaceOrdinaryData(key, revived) {
                        _ = try defineOwnProperty(object, .string(key), .data(revived))
                    }
                }
            }
        }
        return try callBack(reviver, this: .object(holder), count: 2) {
            $0 == 0 ? .string(name()) : value
        }
    }

    /// `InternalizeJSONProperty` when the reviver may observe the context argument.
    private func internalize(
        _ value: JSValue,
        of holder: JSObject,
        _ name: () -> JSString,
        records: JSONParseRecords,
        original: Int?
    ) throws -> JSValue {
        try step()
        // An earlier call can replace a whole subtree, even with a copy
        // whose primitive children compare equal to the original ones.
        let record = records.matching(original, value: value)
        if case .object(let object) = value {
            try checkStack()
            if try isArray(value) {
                for index in 0..<Int(try lengthOfArrayLike(object)) {
                    let element = try element(of: object, at: Double(index))
                    let name = { JSNumber.text(from: Double(index)) }
                    let revived = try internalize(
                        element,
                        of: object,
                        name,
                        records: records,
                        original: records.element(of: record, at: index)
                    )
                    if case .undefined = revived {
                        _ = try deleteProperty(object, .string(name()))
                    } else if object.isPlainArray, object.replaceElement(at: index, with: revived) {
                    } else {
                        _ = try defineOwnProperty(object, .string(name()), .data(revived))
                    }
                }
            } else {
                for key in try enumerableKeys(of: object) {
                    let member = try get(object, .string(key))
                    let revived = try internalize(
                        member,
                        of: object,
                        { key },
                        records: records,
                        original: records.entry(of: record, for: key)
                    )
                    if case .undefined = revived {
                        _ = try deleteProperty(object, .string(key))
                    } else if !object.replaceOrdinaryData(key, revived) {
                        _ = try defineOwnProperty(object, .string(key), .data(revived))
                    }
                }
            }
        }
        return try callBack(records.reviver, this: .object(holder), count: 3) { index in
            if index == 0 { return .string(name()) }
            if index == 1 { return value }
            let context = makeObject()
            if case .object = value {
                return .object(context)
            }
            if let record {
                let source = records.source(of: record)
                context.defineOwn("source", JSProperty(slot: .data(.string(source))))
            }
            return .object(context)
        }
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
