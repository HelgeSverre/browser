/// These operations read interpreter storage only. In particular, ordinary host
/// property lookup may call a live property provider even for a missing key.
extension JSContext {
    /// Preserve thrown values for inspection without converting them to host errors.
    package func evaluateForInspection(_ source: String) throws -> (value: JSValue, thrown: Bool) {
        try perform {
            do {
                return (try interpreter.run(interpreter.parse(source)), false)
            } catch {
                guard let value = interpreter.catchValue(for: error) else { throw error }
                return (value, true)
            }
        }
    }

    package struct Completion: Equatable, Sendable {
        package enum Kind: String, Sendable {
            case binding, function, method, property, accessor
        }

        package let name: String
        package let kind: Kind
    }

    /// Resolve only dotted paths through stored data. Never parse or execute
    /// partial source, and stop at shadowing accessors and proxy boundaries.
    package func completions(for expression: String) -> [Completion] {
        var path = expression.split(separator: ".", omittingEmptySubsequences: false)
        guard let last = path.popLast() else { return [] }
        var target = globalObject
        for (index, part) in path.enumerated() {
            let name = String(part)
            guard !name.isEmpty else { return [] }
            if index == 0, let binding = interpreter.globalScope.bindings[name] {
                guard binding.initialized, case .object(let object) = binding.value else { return [] }
                target = object
            } else {
                guard case .data(.object(let object)) = target.storedSlot(name) else { return [] }
                target = object
            }
        }

        var matches = Set<JSString>()
        func collect(_ name: JSString) {
            if name.text.utf8.starts(with: last.utf8) { matches.insert(name) }
        }
        if path.isEmpty { interpreter.globalScope.bindings.keys.forEach(collect) }
        var cursor: JSObject? = target
        var seen = Set<ObjectIdentifier>()
        while let object = cursor, object.proxy == nil, seen.insert(ObjectIdentifier(object)).inserted {
            object.forEachStored { key, _ in
                if case .string(let name) = key { collect(name) }
            }
            if object.kind == .array, "length".hasPrefix(last) { matches.insert(JSString("length")) }
            cursor = object.prototype
        }
        // Look up each match from the receiver so an own property shadows its prototype.
        func kind(of name: String) -> Completion.Kind {
            if path.isEmpty, let binding = interpreter.globalScope.bindings[name] {
                guard binding.initialized, case .object(let value) = binding.value,
                    value.proxy == nil, value.kind == .function
                else { return .binding }
                return .function
            }
            switch target.storedSlot(name) {
            case .accessor, .host: return .accessor
            case .data(.object(let value)) where value.proxy == nil && value.kind == .function:
                return path.isEmpty ? .function : .method
            default: return .property
            }
        }
        return matches.map(\.text).sorted().map { Completion(name: $0, kind: kind(of: $0)) }
    }
}

extension JSValue {
    /// A trusted class without coercion, reflection or prototype lookup.
    package var redactedError: JSError {
        guard case .object(let object) = self else { return .host("") }
        switch object.nativeError {
        case .syntax: return .syntax("")
        case .reference: return .reference("")
        case .type: return .type("")
        case .range: return .range("")
        case .eval, .uri, .aggregate, .suppressed, nil: return .host("")
        }
    }

    package enum Inspection {
        case undefined, null
        case boolean(Bool)
        case number(String)
        case bigInt(String)
        case string(String)
        case symbol(String)
        case function(String)
        case array(Int)
        case object(String)
        case error(String, String?)
        case proxy
    }

    package var inspection: Inspection {
        switch self {
        case .undefined: .undefined
        case .null: .null
        case .boolean(let flag): .boolean(flag)
        case .number(let n): .number(n == 0 && n.sign == .minus ? "-0" : JSNumber.string(from: n))
        case .bigInt(let n): .bigInt(n.description + "n")
        case .string(let text): .string(text.text)
        case .symbol(let symbol): .symbol(symbol.label ?? "")
        case .object(let object): object.inspection
        }
    }
}

extension JSObject {
    fileprivate func storedSlot(_ name: String) -> JSProperty.Slot? {
        var cursor: JSObject? = self
        var seen = Set<ObjectIdentifier>()
        while let object = cursor, object.proxy == nil, seen.insert(ObjectIdentifier(object)).inserted {
            if let slot = object.storedProperty(.string(name))?.slot { return slot }
            cursor = object.prototype
        }
        return nil
    }

    /// An attribute of a host exception, such as DOMException, which its prototype reads through a
    /// getter.
    private func hostString(_ name: String) -> String? {
        guard let attribute = privateElements.first(where: { $0.key.name == name }),
            case .data(.string(let text)) = attribute.value.slot
        else { return nil }
        return text.text
    }

    fileprivate var inspection: JSValue.Inspection {
        if proxy != nil { return .proxy }
        switch kind {
        case .function: return .function(dataString("name") ?? "")
        case .array: return .array(arrayLength)
        case .error:
            return .error(
                nativeError?.rawValue ?? hostString("name") ?? "Error",
                dataString("message") ?? hostString("message")
            )
        case .ordinary:
            if let collection { return .object(collection.isSet ? "Set" : "Map") }
            if weakCollection != nil { return .object(weakCollectionIsSet ? "WeakSet" : "WeakMap") }
            if weakRef != nil { return .object("WeakRef") }
            if finalizationRegistry != nil { return .object("FinalizationRegistry") }
            if case .data(.object(let constructor)) = prototype?.storedProperty("constructor")?.slot,
                constructor.proxy == nil, let name = constructor.dataString("name"), !name.isEmpty
            {
                return .object(name)
            }
            return .object("Object")
        case .boolean: return .object("Boolean")
        case .number: return .object("Number")
        case .bigInt: return .object("BigInt")
        case .string: return .object("String")
        case .arguments: return .object("Arguments")
        case .symbol: return .object("Symbol")
        case .date: return .object("Date")
        case .promise: return .object("Promise")
        case .regExp: return .object("RegExp")
        case .arrayBuffer: return .object("ArrayBuffer")
        case .typedArray: return .object(typedArray?.elementKind.rawValue ?? "TypedArray")
        case .dataView: return .object("DataView")
        }
    }

    /// A nil value marks an accessor. Apply the caller's limit in property order.
    package func inspectProperties(limit: Int = .max) -> [(name: String, value: JSValue?)] {
        guard proxy == nil else { return [] }
        let count = max(0, limit)
        var result: [(String, JSValue?)] = []
        for (i, value) in elements.prefix(count).enumerated() {
            result.append((String(i), value))
        }
        if kind == .string, case .string(let text) = primitive {
            for (i, unit) in text.utf16.prefix(count).enumerated() {
                let character = String(decoding: [unit], as: UTF16.self)
                result.append((String(i), .string(character)))
            }
            if result.count < count {
                result.append(("length", .number(Double(result.count))))
            }
        }
        if let view = typedArray, !view.isOutOfBounds {
            for index in 0..<min(view.length, count) {
                if let value = try? view.element(at: index) { result.append((String(index), value)) }
            }
        }
        if result.count >= count { return result }

        func append(_ name: String, _ property: JSProperty) {
            if case .data(let value) = property.slot {
                result.append((name, value))
            } else {
                result.append((name, nil))
            }
        }
        var fields: [(key: JSString, value: JSProperty)] = []
        var symbols: [(key: JSSymbol, value: JSProperty)] = []
        forEachStored { key, property in
            switch key {
            case .string(let name): fields.append((name, property))
            case .symbol(let symbol): symbols.append((symbol, property))
            }
        }
        fields.sort {
            let lhs = Self.arrayIndex($0.key.text) ?? Int.max
            let rhs = Self.arrayIndex($1.key.text) ?? Int.max
            return (lhs, $0.value.sequence) < (rhs, $1.value.sequence)
        }
        var needsLength = kind == .array
        for (key, property) in fields {
            let name = key.text
            if needsLength, Self.arrayIndex(name) == nil {
                result.append(("length", .number(Double(arrayLength))))
                if result.count == count { return result }
                needsLength = false
            }
            if kind == .arguments, let index = Self.arrayIndex(name),
                let binding = mappedParameters[index], let scope = parameterScope
            {
                result.append((name, scope.bindings[binding]?.value))
            } else {
                append(name, property)
            }
            if result.count == count { return result }
        }
        if needsLength { result.append(("length", .number(Double(arrayLength)))) }
        symbols.sort { $0.value.sequence < $1.value.sequence }
        for (symbol, property) in symbols.prefix(count - result.count) {
            append("Symbol(\(symbol.label ?? ""))", property)
        }
        return result
    }
}
