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

    init(_ kind: JSVariableKind?) {
        switch kind {
        case .let, .const: self = .lexical(mutable: kind == .let)
        case .var: self = .variable
        case nil: self = .assign
        }
    }
}

/// An evaluated assignment target.
enum JSReference {
    case binding(String, JSScope?)
    /// The key is converted at the first read or write.
    case property(JSValue, JSValue)
    case superProperty(JSSuperReference)
    case privateProperty(JSValue, JSPrivateName)

    func visitReferences(_ graph: inout JSReferenceGraph) {
        switch self {
        case .binding(_, let holder): graph.visit(holder)
        case .property(let base, let key):
            graph.visit(base)
            graph.visit(key)
        case .privateProperty(let base, _): graph.visit(base)
        case .superProperty(let reference):
            graph.visit(reference.base)
            graph.visit(reference.receiver)
            graph.visit(reference.key)
        }
    }

    /// A compound assignment uses the same converted key for both operations.
    mutating func read(using interpreter: JSInterpreter) throws -> JSValue {
        switch self {
        case .binding(let name, let holder):
            guard let holder else { throw JSError.reference("'\(name)' is not defined") }
            return try interpreter.readBinding(name, in: holder)
        case .property(let base, let key):
            let name = try interpreter.propertyKey(key, of: base)
            self = .property(base, name.value)
            return try interpreter.getValue(base, name)
        case .privateProperty(let base, let name):
            return try interpreter.privateGet(base, name)
        case .superProperty(let reference):
            let name = try interpreter.toPropertyKey(reference.key)
            self = .superProperty(
                JSSuperReference(base: reference.base, receiver: reference.receiver, key: name.value)
            )
            return try interpreter.getSuper(reference, name)
        }
    }

    func write(_ value: JSValue, using interpreter: JSInterpreter) throws {
        switch self {
        case .binding(let name, let holder): try interpreter.writeBinding(name, value, in: holder)
        case .property(let base, let key):
            try interpreter.put(base, interpreter.propertyKey(key, of: base), value)
        case .privateProperty(let base, let name): try interpreter.privateSet(base, name, value)
        case .superProperty(let reference):
            try interpreter.putSuper(reference, interpreter.toPropertyKey(reference.key), value)
        }
    }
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

    /// Destructures `value` into `pattern`. Ordinary evaluation stays synchronous.
    func bind(_ pattern: JSPattern, to value: JSValue, mode: JSBindingMode, in scope: JSScope) throws {
        if pattern.isIdentifier {
            try store(value, in: pattern, nil, mode: mode, scope: scope)
            return
        }
        let binding = try JSDestructuring(pattern, value: value, mode: mode, using: self)
        var input: Result<JSValue, Error>?
        while let expression = try binding.advance(input, using: self, in: scope) {
            input = Result { try evaluate(expression, in: scope) }
        }
    }

    fileprivate func store(
        _ value: JSValue,
        in pattern: JSPattern,
        _ reference: JSReference?,
        mode: JSBindingMode,
        scope: JSScope
    ) throws {
        if let reference {
            try reference.write(value, using: self)
        } else {
            guard case .target(.identifier(let name)) = pattern else { return }
            switch mode {
            case .assign, .variable: try writeBinding(name, value, in: try lookup(name, in: scope))
            case .lexical(let mutable):
                scope.bindings[name] = JSScope.Binding(value: value, mutable: mutable, lexical: true)
            case .parameter: scope.bindings[name] = JSScope.Binding(value: value)
            }
        }
    }
}

/// A computed key pauses before the target is resolved. A default pauses after
/// resolving the target and fetching the value, without advancing the iterator again.
final class JSDestructuring: JSReferenceHolder {
    private struct Level {
        enum Source {
            case single(JSValue, JSPattern)
            case object(JSValue, [JSPatternProperty])
            case array(JSIteratorRecord, [JSPatternElement?])
        }

        let source: Source
        let rest: JSPattern?
        var index = 0
        var used: Set<JSPropertyKey> = []

        enum Item {
            case element(JSPatternElement, JSPropertyNode.Key?)
            case rest(JSPattern)
            case elision(JSIteratorRecord)
            case end
        }

        var item: Item {
            let count: Int
            switch source {
            case .single(_, let target):
                if index == 0 { return .element(JSPatternElement(pattern: target, initializer: nil), nil) }
                return .end
            case .object(_, let properties):
                count = properties.count
                if index < count { return .element(properties[index].element, properties[index].key) }
            case .array(let record, let elements):
                count = elements.count
                if index < count {
                    guard let element = elements[index] else { return .elision(record) }
                    return .element(element, nil)
                }
            }
            if index == count, let rest { return .rest(rest) }
            return .end
        }

        mutating func fetch(_ key: JSPropertyKey?, rest isRest: Bool, using interpreter: JSInterpreter) throws
            -> JSValue
        {
            index += 1
            switch source {
            case .single(let value, _): return value
            case .object(let source, _):
                if let key {
                    if rest != nil { used.insert(key) }
                    return try interpreter.getValue(source, key)
                }
                let remainder = interpreter.makeObject()
                try interpreter.copyDataProperties(from: source, to: remainder, excluding: used)
                return .object(remainder)
            case .array(let record, _):
                if !isRest {
                    return record.done ? .undefined : try interpreter.iteratorStep(record) ?? .undefined
                }
                var values: [JSValue] = []
                while !record.done, let next = try interpreter.iteratorStep(record) { values.append(next) }
                return .object(interpreter.makeArray(values))
            }
        }
    }

    private let mode: JSBindingMode
    private var levels: [Level] = []
    private var sourceKey: JSPropertyKey?
    private var memberBase: JSValue?
    private var pendingDefault: (JSPattern, JSReference?)?

    init(_ pattern: JSPattern, value: JSValue, mode: JSBindingMode, using interpreter: JSInterpreter) throws {
        self.mode = mode
        try enter(pattern, value, using: interpreter)
    }

    private func enter(_ pattern: JSPattern, _ value: JSValue, using interpreter: JSInterpreter) throws {
        switch pattern {
        case .object(let properties, let rest):
            if JSInterpreter.isNullish(value) {
                throw JSError.type("cannot destructure \(value.description)")
            }
            levels.append(Level(source: .object(value, properties), rest: rest))
        case .array(let elements, let rest):
            let record = try interpreter.getIterator(value)
            levels.append(Level(source: .array(record, elements), rest: rest))
        case .target: levels.append(Level(source: .single(value, pattern), rest: nil))
        }
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        levels.claimStorage()
        for level in levels {
            switch level.source {
            case .single(let value, _), .object(let value, _): graph.visit(value)
            case .array(let record, _): graph.visit(record: record)
            }
        }
        graph.visit(memberBase)
        pendingDefault?.1?.visitReferences(&graph)
    }

    private enum Resolution {
        case evaluate(JSExpression)
        case ready(JSReference?)
    }

    /// Assignment targets are resolved before calling a getter or stepping an iterator.
    /// A computed member can suspend twice, first for the base and then for the key.
    private func resolve(
        _ pattern: JSPattern,
        operand: JSValue?,
        using interpreter: JSInterpreter,
        in scope: JSScope
    ) throws -> Resolution {
        guard case .assign = mode, case .target(let target) = pattern else { return .ready(nil) }
        switch target {
        case .identifier(let name):
            return .ready(.binding(name, try interpreter.lookup(name, in: scope)))
        case .member(let object, let key):
            guard let operand else { return .evaluate(object) }
            guard let base = memberBase else {
                memberBase = operand
                return .evaluate(key)
            }
            memberBase = nil
            if JSInterpreter.isNullish(base) {
                throw JSError.type("cannot set a property of \(base.description)")
            }
            return .ready(.property(base, operand))
        case .superMember(let key):
            return .ready(.superProperty(try interpreter.superReference(key, in: scope)))
        case .privateMember(let object, let name):
            guard let base = operand else { return .evaluate(object) }
            return .ready(.privateProperty(base, try interpreter.privateName(name, in: scope)))
        default:
            guard operand != nil else { return .evaluate(target) }
            throw JSError.reference("invalid assignment target")
        }
    }

    /// Returns the next expression to evaluate. Supply its result on the next
    /// step, either immediately or after suspension.
    func advance(
        _ input: Result<JSValue, Error>?,
        using interpreter: JSInterpreter,
        in scope: JSScope
    ) throws -> JSExpression? {
        do {
            var operand = try input?.get()
            if let (pattern, reference) = pendingDefault, let value = operand {
                pendingDefault = nil
                operand = nil
                try store(value, in: pattern, reference, using: interpreter, scope: scope)
            }
            while !levels.isEmpty {
                let depth = levels.count - 1
                let pattern: JSPattern
                let initializer: JSExpression?
                let isRest: Bool
                switch levels[depth].item {
                case .end:
                    if case .array(let record, _) = levels.removeLast().source, !record.done {
                        try interpreter.iteratorClose(record)
                    }
                    continue
                case .elision(let record):
                    levels[depth].index += 1
                    if !record.done { _ = try interpreter.iteratorStep(record) }
                    continue
                case .rest(let rest):
                    pattern = rest
                    initializer = nil
                    isRest = true
                case .element(let element, let key):
                    pattern = element.pattern
                    initializer = element.initializer
                    isRest = false
                    if sourceKey == nil {
                        switch key {
                        case .fixed(let name): sourceKey = .string(name)
                        case .computed(let expression):
                            guard let computed = operand else { return expression }
                            operand = nil
                            sourceKey = try interpreter.toPropertyKey(computed)
                        case nil: break
                        }
                    }
                }
                let reference: JSReference?
                switch try resolve(pattern, operand: operand, using: interpreter, in: scope) {
                case .evaluate(let expression): return expression
                case .ready(let resolved): reference = resolved
                }
                operand = nil
                let value = try levels[depth].fetch(sourceKey, rest: isRest, using: interpreter)
                sourceKey = nil
                if let initializer, case .undefined = value {
                    pendingDefault = (pattern, reference)
                    return initializer
                }
                try store(value, in: pattern, reference, using: interpreter, scope: scope)
            }
            return nil
        } catch {
            var abrupt = error
            for level in levels.reversed() {
                guard case .array(let record, _) = level.source, !record.done else { continue }
                do {
                    if abrupt is JSGeneratorReturn {
                        try interpreter.iteratorClose(record)
                    } else if interpreter.catchValue(for: abrupt) != nil {
                        try interpreter.iteratorClose(record, afterThrow: true)
                    }
                } catch { abrupt = error }
            }
            throw abrupt
        }
    }

    private func store(
        _ value: JSValue,
        in pattern: JSPattern,
        _ reference: JSReference?,
        using interpreter: JSInterpreter,
        scope: JSScope
    ) throws {
        if case .target = pattern {
            try interpreter.store(value, in: pattern, reference, mode: mode, scope: scope)
        } else {
            try enter(pattern, value, using: interpreter)
        }
    }
}
