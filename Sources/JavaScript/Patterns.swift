import Foundation

/// An iterator together with its `next` method, as `GetIterator` returns it.
final class JSIteratorRecord {
    let iterator: JSObject
    let next: JSValue
    var done = false

    init(iterator: JSObject, next: JSValue) {
        self.iterator = iterator
        self.next = next
    }
}

/// How a pattern stores the values it extracts.
enum JSBindingMode {
    /// `PutValue` on an assignment target.
    case assign
    /// Assigns the existing binding of a `var`.
    case variable
    /// Initializes a `let`, `const` or catch parameter binding in the current scope.
    case lexical(mutable: Bool)
    /// Initializes a parameter binding in the current scope.
    case parameter
}

/// An evaluated assignment target.
private enum JSReference {
    case binding(String, JSScope?)
    /// The key is converted when the value is stored.
    case property(JSValue, JSValue)
    case superProperty(JSSuperReference)
    case privateProperty(JSValue, JSPrivateName)
}

extension JSInterpreter {
    // MARK: Iteration protocol

    func getIterator(_ value: JSValue) throws -> JSIteratorRecord {
        if JSInterpreter.isNullish(value) { throw JSError.type("\(value.description) is not iterable") }
        let method = try getValue(value, .symbol(symbols.iterator))
        return try getIterator(value, method: method)
    }

    func getIterator(_ value: JSValue, method: JSValue) throws -> JSIteratorRecord {
        guard JSInterpreter.isCallable(method) else { throw JSError.type("value is not iterable") }
        guard case .object(let iterator) = try call(method, this: value, []) else {
            throw JSError.type("an iterator must be an object")
        }
        return JSIteratorRecord(iterator: iterator, next: try get(iterator, "next"))
    }

    /// `IteratorStepValue`. Returns nil once the iterator is exhausted.
    func iteratorStep(_ record: JSIteratorRecord) throws -> JSValue? {
        do {
            try step()
            guard case .object(let result) = try call(record.next, this: .object(record.iterator), []) else {
                throw JSError.type("an iterator result must be an object")
            }
            if JSInterpreter.toBoolean(try get(result, "done")) {
                record.done = true
                return nil
            }
            return try get(result, "value")
        } catch {
            record.done = true
            throw error
        }
    }

    /// `IteratorClose`. After a throw, failures of `return` are ignored so the original error survives.
    func iteratorClose(_ record: JSIteratorRecord, afterThrow: Bool = false) throws {
        record.done = true
        do {
            let method = try get(record.iterator, "return")
            if JSInterpreter.isNullish(method) { return }
            let result = try call(method, this: .object(record.iterator), [])
            if afterThrow { return }
            guard case .object = result else { throw JSError.type("an iterator result must be an object") }
        } catch {
            if afterThrow, catchValue(for: error) != nil { return }
            throw error
        }
    }

    /// Runs `body` and closes the iterator if it throws something a script could catch.
    func closingOnThrow<T>(_ record: JSIteratorRecord, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch {
            if !record.done, catchValue(for: error) != nil { try iteratorClose(record, afterThrow: true) }
            throw error
        }
    }

    /// Collects every remaining value of an iterable.
    func iterate(_ value: JSValue) throws -> [JSValue] {
        let record = try getIterator(value)
        var values: [JSValue] = []
        while let next = try iteratorStep(record) { values.append(next) }
        return values
    }

    /// Evaluates an argument list or the elements of an array literal, expanding spread elements.
    func evaluateList(_ expressions: [JSExpression], in scope: JSScope) throws -> [JSValue] {
        var values: [JSValue] = []
        values.reserveCapacity(expressions.count)
        for expression in expressions {
            if case .spread(let iterable) = expression {
                values.append(contentsOf: try iterate(try evaluate(iterable, in: scope)))
            } else {
                values.append(try evaluate(expression, in: scope))
            }
        }
        return values
    }

    /// `CopyDataProperties`.
    func copyDataProperties(
        from value: JSValue,
        to target: JSObject,
        excluding excluded: Set<JSPropertyKey> = []
    )
        throws
    {
        if JSInterpreter.isNullish(value) { return }
        let source = try toObject(value)
        for key in try ownPropertyKeys(source) where !excluded.contains(key) {
            try step()
            guard try getOwnProperty(source, key)?.enumerable == true else { continue }
            target.defineOwn(key, JSProperty(slot: .data(try get(source, key))))
        }
    }

    // MARK: Patterns

    /// Destructures `value` into `pattern`. Initializers and computed keys are evaluated in `scope`.
    func bind(_ pattern: JSPattern, to value: JSValue, mode: JSBindingMode, in scope: JSScope) throws {
        switch pattern {
        case .target:
            try bind(JSPatternElement(pattern: pattern, initializer: nil), mode: mode, in: scope) { value }
        case .object(let properties, let rest):
            if JSInterpreter.isNullish(value) {
                throw JSError.type("cannot destructure \(value.description)")
            }
            var used: Set<JSPropertyKey> = []
            for property in properties {
                let key: JSPropertyKey
                switch property.key {
                case .fixed(let name): key = .string(name)
                case .computed(let expression): key = try toPropertyKey(try evaluate(expression, in: scope))
                }
                used.insert(key)
                try bind(property.element, mode: mode, in: scope) { try self.getValue(value, key) }
            }
            if let rest {
                let reference = try reference(for: rest, mode: mode, in: scope)
                let remainder = makeObject()
                try copyDataProperties(from: value, to: remainder, excluding: used)
                try store(.object(remainder), in: rest, reference, mode: mode, scope: scope)
            }
        case .array(let elements, let rest):
            let record = try getIterator(value)
            try closingOnThrow(record) {
                for element in elements {
                    guard let element else {
                        if !record.done { _ = try iteratorStep(record) }
                        continue
                    }
                    try bind(element, mode: mode, in: scope) {
                        record.done ? .undefined : try self.iteratorStep(record) ?? .undefined
                    }
                }
                if let rest {
                    let reference = try reference(for: rest, mode: mode, in: scope)
                    var values: [JSValue] = []
                    while !record.done, let next = try iteratorStep(record) { values.append(next) }
                    try store(.object(makeArray(values)), in: rest, reference, mode: mode, scope: scope)
                }
            }
            if !record.done { try iteratorClose(record) }
        }
    }

    /// Binds one element: the target is resolved first, then the value is fetched and defaulted.
    func bind(
        _ element: JSPatternElement,
        mode: JSBindingMode,
        in scope: JSScope,
        value fetch: () throws -> JSValue
    ) throws {
        let reference = try reference(for: element.pattern, mode: mode, in: scope)
        var value = try fetch()
        if let initializer = element.initializer, case .undefined = value {
            value = try evaluate(initializer, in: scope)
        }
        try store(value, in: element.pattern, reference, mode: mode, scope: scope)
    }

    /// Evaluates a simple assignment target before the value that will be stored in it is produced.
    private func reference(for pattern: JSPattern, mode: JSBindingMode, in scope: JSScope) throws
        -> JSReference?
    {
        guard case .assign = mode, case .target(let target) = pattern else { return nil }
        switch target {
        case .identifier(let name): return .binding(name, try lookup(name, in: scope))
        case .member(let object, let key):
            let base = try evaluate(object, in: scope)
            let keyValue = try evaluate(key, in: scope)
            if JSInterpreter.isNullish(base) {
                throw JSError.type("cannot set a property of \(base.description)")
            }
            return .property(base, keyValue)
        case .superMember(let key):
            return .superProperty(try superReference(key, in: scope))
        case .privateMember(let object, let name):
            return .privateProperty(try evaluate(object, in: scope), try privateName(name, in: scope))
        default:
            _ = try evaluate(target, in: scope)
            throw JSError.reference("invalid assignment target")
        }
    }

    private func store(
        _ value: JSValue,
        in pattern: JSPattern,
        _ reference: JSReference?,
        mode: JSBindingMode,
        scope: JSScope
    ) throws {
        guard case .target(let target) = pattern else {
            try bind(pattern, to: value, mode: mode, in: scope)
            return
        }
        switch reference {
        case .binding(let name, let holder): try writeBinding(name, value, in: holder)
        case .property(let base, let key): try put(base, try toPropertyKey(key), value)
        case .privateProperty(let base, let name): try privateSet(base, name, value)
        case .superProperty(let reference):
            try putSuper(reference, try toPropertyKey(reference.key), value)
        case nil:
            guard case .identifier(let name) = target else { return }
            switch mode {
            case .assign, .variable: try writeBinding(name, value, in: try lookup(name, in: scope))
            case .lexical(let mutable):
                scope.bindings[name] = JSScope.Binding(value: value, mutable: mutable, lexical: true)
            case .parameter: scope.bindings[name] = JSScope.Binding(value: value)
            }
        }
    }
}
