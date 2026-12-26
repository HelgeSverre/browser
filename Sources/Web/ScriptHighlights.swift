import JavaScript

/// CSS Custom Highlight API 1 §3 (`Highlight` enum `HighlightType`).
private enum HighlightType: String {
    case highlight
    case spellingError = "spelling-error"
    case grammarError = "grammar-error"
}

private final class HighlightState: JSReferenceHolder {
    private(set) var ranges: [JSObject] = []
    var priority: Int32 = 0
    var type: HighlightType = .highlight

    func add(_ range: JSObject) {
        if !ranges.contains(where: { $0 === range }) {
            ranges.append(range)
        }
    }

    func has(_ range: JSObject) -> Bool {
        ranges.contains(where: { $0 === range })
    }

    func delete(_ range: JSObject) -> Bool {
        guard let index = ranges.firstIndex(where: { $0 === range }) else { return false }
        ranges.remove(at: index)
        return true
    }

    func clear() {
        ranges.removeAll()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        ranges.claimStorage()
        for range in ranges { graph.visit(.object(range)) }
    }
}

private final class HighlightCursor: JSReferenceHolder {
    private(set) var snapshot: [JSObject]
    let pairs: Bool
    var index = 0

    init(snapshot: [JSObject], pairs: Bool) {
        self.snapshot = snapshot
        self.pairs = pairs
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        snapshot.claimStorage()
        for range in snapshot { graph.visit(.object(range)) }
    }
}

private final class HighlightRegistryState: JSReferenceHolder {
    private(set) var keys: [String] = []
    private(set) var values: [JSObject] = []

    var count: Int { keys.count }

    func get(_ key: String) -> JSObject? {
        guard let index = keys.firstIndex(of: key) else { return nil }
        return values[index]
    }

    func has(_ key: String) -> Bool {
        keys.contains(key)
    }

    func set(_ key: String, _ highlight: JSObject) {
        if let index = keys.firstIndex(of: key) {
            values[index] = highlight
        } else {
            keys.append(key)
            values.append(highlight)
        }
    }

    func delete(_ key: String) -> Bool {
        guard let index = keys.firstIndex(of: key) else { return false }
        keys.remove(at: index)
        values.remove(at: index)
        return true
    }

    func clear() {
        keys.removeAll()
        values.removeAll()
    }

    func pair(at index: Int) -> (String, JSValue)? {
        guard keys.indices.contains(index) else { return nil }
        return (keys[index], .object(values[index]))
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        keys.claimStorage()
        values.claimStorage()
        for highlight in values { graph.visit(.object(highlight)) }
    }
}

extension ScriptBridge {
    /// Installs CSS Custom Highlight API 1 (`Highlight`, `HighlightRegistry`, and `CSS.highlights`).
    func installHighlights(on css: JSObject) {
        let context = self.context

        func requireHighlight(_ value: JSValue?) throws -> (JSObject, HighlightState) {
            guard case .object(let object) = value, let state = object.hostState as? HighlightState else {
                throw JSError.type("Expected a Highlight")
            }
            return (object, state)
        }

        func requireRegistry(_ receiver: JSValue) throws -> HighlightRegistryState {
            guard case .object(let object) = receiver,
                let state = object.hostState as? HighlightRegistryState
            else {
                throw JSError.type("Expected a HighlightRegistry")
            }
            return state
        }

        let iteratorPrototype = context.makeHostIteratorPrototype("Highlight Iterator")
        iteratorPrototype.method("next", length: 0) { [weak context] receiver, _ in
            guard let context, case .object(let object) = receiver,
                let cursor = object.hostState as? HighlightCursor
            else { throw JSError.type("Expected a Highlight iterator") }
            let result = try context.makeObject()
            if cursor.snapshot.indices.contains(cursor.index) {
                let value = JSValue.object(cursor.snapshot[cursor.index])
                cursor.index += 1
                result["done"] = .boolean(false)
                result["value"] = cursor.pairs ? try context.makeArray([value, value]) : value
            } else {
                result["done"] = .boolean(true)
                result["value"] = .undefined
            }
            return .object(result)
        }

        let highlight = context.installHostInterface("Highlight", length: 0) { object, arguments in
            let state = HighlightState()
            for argument in arguments {
                state.add(try RangeInterfaces.requireAbstractRange(argument))
            }
            object.hostState = state
        }
        highlight.accessor(
            "priority",
            get: { receiver in .number(Double(try requireHighlight(receiver).1.priority)) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                try requireHighlight(receiver).1.priority = try context.int32(value)
            }
        )
        highlight.accessor(
            "type",
            get: { receiver in .string(try requireHighlight(receiver).1.type.rawValue) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                let state = try requireHighlight(receiver).1
                let raw = try context.string(value)
                guard let type = HighlightType(rawValue: raw) else {
                    throw JSError.type(
                        "The provided value '\(raw)' is not a valid enum value of type HighlightType"
                    )
                }
                state.type = type
            }
        )
        highlight.getter("size") { receiver in
            .number(Double(try requireHighlight(receiver).1.ranges.count))
        }
        highlight.method("add", length: 1) { receiver, arguments in
            let (_, state) = try requireHighlight(receiver)
            let range = try RangeInterfaces.requireAbstractRange(arguments.first)
            state.add(range)
            return receiver
        }
        highlight.method("has", length: 1) { receiver, arguments in
            let (_, state) = try requireHighlight(receiver)
            let range = try RangeInterfaces.requireAbstractRange(arguments.first)
            return .boolean(state.has(range))
        }
        highlight.method("delete", length: 1) { receiver, arguments in
            let (_, state) = try requireHighlight(receiver)
            let range = try RangeInterfaces.requireAbstractRange(arguments.first)
            return .boolean(state.delete(range))
        }
        highlight.method("clear", length: 0) { receiver, _ in
            try requireHighlight(receiver).1.clear()
            return .undefined
        }
        for name in ["values", "entries"] {
            highlight.method(name, length: 0) { [weak context] receiver, _ in
                let (_, state) = try requireHighlight(receiver)
                guard let context else { return .undefined }
                let object = context.makeHostObject(prototype: iteratorPrototype.prototype)
                object.hostState = HighlightCursor(snapshot: state.ranges, pairs: name == "entries")
                return .object(object)
            }
        }
        highlight.prototype["keys"] = highlight.prototype["values"]
        context.installIterator(on: highlight.prototype, method: "values")
        highlight.method("forEach", length: 1) { [weak context] receiver, arguments in
            let (_, state) = try requireHighlight(receiver)
            guard let context else { return .undefined }
            let callback = try context.callback(from: arguments.first ?? .undefined)
            let thisArg = arguments.dropFirst().first ?? .undefined
            for range in state.ranges {
                try context.hostIterationStep()
                let value = JSValue.object(range)
                _ = try context.invokeCallback(
                    callback,
                    this: thisArg,
                    arguments: [value, value, receiver]
                )
            }
            return .undefined
        }

        let registryPrototype = context.installHostInterface("HighlightRegistry") { interface in
            interface.getter("size") { receiver in
                .number(Double(try requireRegistry(receiver).count))
            }
            interface.method("get", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let state = try requireRegistry(receiver)
                guard let first = arguments.first else {
                    throw JSError.type("HighlightRegistry.get requires 1 argument")
                }
                let key = try context.string(first)
                return state.get(key).map(JSValue.object) ?? .undefined
            }
            interface.method("has", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .boolean(false) }
                let state = try requireRegistry(receiver)
                guard let first = arguments.first else {
                    throw JSError.type("HighlightRegistry.has requires 1 argument")
                }
                return .boolean(state.has(try context.string(first)))
            }
            interface.method("set", length: 2) { [weak context] receiver, arguments in
                guard let context else { return receiver }
                let state = try requireRegistry(receiver)
                guard arguments.count >= 2 else {
                    throw JSError.type("HighlightRegistry.set requires 2 arguments")
                }
                let key = try context.string(arguments[0])
                let (highlightObject, _) = try requireHighlight(arguments[1])
                state.set(key, highlightObject)
                return receiver
            }
            interface.method("delete", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .boolean(false) }
                let state = try requireRegistry(receiver)
                guard let first = arguments.first else {
                    throw JSError.type("HighlightRegistry.delete requires 1 argument")
                }
                return .boolean(state.delete(try context.string(first)))
            }
            interface.method("clear", length: 0) { receiver, _ in
                try requireRegistry(receiver).clear()
                return .undefined
            }
            context.installPairIteration(
                "HighlightRegistry",
                on: interface,
                require: requireRegistry,
                pair: { state, index in state.pair(at: index) }
            )
        }

        let registry = context.makeHostObject(prototype: registryPrototype)
        registry.hostState = HighlightRegistryState()
        css.defineAccessor("highlights", getter: { .object(registry) })
    }
}
