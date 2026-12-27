import Foundation

enum JSIteratorOperation: String { case next, `throw`, `return` }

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
        case .let, .const, .using, .awaitUsing: self = .lexical(mutable: kind == .let)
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
            if let value = try interpreter.fastGetElement(base, key) { return value }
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
            if try interpreter.fastPutElement(base, key, value) != nil { return }
            try interpreter.put(base, interpreter.propertyKey(key, of: base), value, origin: .data)
        case .privateProperty(let base, let name): try interpreter.privateSet(base, name, value)
        case .superProperty(let reference):
            try interpreter.putSuper(reference, interpreter.toPropertyKey(reference.key), value)
        }
    }
}

extension JSInterpreter {
    // MARK: Iteration protocol

    func getIterator(_ value: JSValue) throws -> JSIteratorRecord {
        if case .object(let generator) = value, let next = plainNext(of: generator) {
            return JSIteratorRecord(iterator: generator, next: next)
        }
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

    /// The iterator of a value and its `next` method, without a record for them.
    func openIterator(_ value: JSValue) throws -> (iterator: JSObject, next: JSValue) {
        if case .object(let generator) = value, let next = plainNext(of: generator) {
            return (generator, next)
        }
        if JSInterpreter.isNullish(value) { throw JSError.type("\(value.description) is not iterable") }
        return try openIterator(value, method: try getValue(value, .symbol(symbols.iterator)))
    }

    func openIterator(_ value: JSValue, method: JSValue) throws -> (iterator: JSObject, next: JSValue) {
        guard JSInterpreter.isCallable(method) else { throw JSError.type("value is not iterable") }
        guard case .object(let iterator) = try call(method, this: value, []) else {
            throw JSError.type("an iterator must be an object")
        }
        return (iterator, try get(iterator, "next"))
    }

    /// The next method is cached. Abrupt resumptions look up their methods on each call.
    func invokeIterator(
        _ record: JSIteratorRecord,
        operation: JSIteratorOperation,
        arguments: [JSValue]
    ) throws -> JSValue? {
        let method: JSValue
        if operation == .next {
            method = record.next
        } else {
            method = try get(record.iterator, operation.rawValue)
            if JSInterpreter.isNullish(method) { return nil }
        }
        return try call(method, this: .object(record.iterator), arguments)
    }

    /// `GetMethod(V, P)`.
    func getMethod(_ value: JSValue, _ key: JSPropertyKey) throws -> JSValue? {
        let method = try getValue(value, key)
        if JSInterpreter.isNullish(method) { return nil }
        guard JSInterpreter.isCallable(method) else {
            throw JSError.type("property '\(key)' is not a function")
        }
        return method
    }

    /// `CreateAsyncFromSyncIterator`.
    func createAsyncFromSyncIterator(_ record: JSIteratorRecord) -> JSIteratorRecord {
        let adapter = makeObject(prototype: nil)
        func wrap(_ operation: JSIteratorOperation) -> JSValue {
            .object(
                makeBuiltin(operation.rawValue, 1, capturing: record) { record, interpreter, arguments in
                    try interpreter.asyncFromSync(record, operation: operation, arguments: arguments)
                }
            )
        }
        adapter.defineOwn("return", .hidden(wrap(.return)))
        adapter.defineOwn("throw", .hidden(wrap(.throw)))
        return JSIteratorRecord(iterator: adapter, next: wrap(.next))
    }

    /// GetIterator with the async hint. A synchronous source needs an adapter that
    /// preserves the difference between next() and next(undefined).
    func getAsyncIterator(_ value: JSValue) throws -> JSIteratorRecord {
        if let method = try getMethod(value, .symbol(symbols.asyncIterator)) {
            return try getIterator(value, method: method)
        }
        return createAsyncFromSyncIterator(try getIterator(value))
    }

    /// The same without a record. For a synchronous source the object has the iterator behind it, and
    /// there is no `next` method.
    func openAsyncIterator(_ value: JSValue) throws -> (iterator: JSObject, next: JSValue) {
        if let method = try getMethod(value, .symbol(symbols.asyncIterator)) {
            let record = try getIterator(value, method: method)
            return (record.iterator, record.next)
        }
        let source = makeObject(prototype: nil)
        source.synchronousIterator = try getIterator(value)
        return (source, .undefined)
    }

    /// AsyncFromSyncIteratorContinuation awaits the value even for a final result.
    /// Only a failed non-final yield closes the underlying synchronous iterator.
    func asyncFromSync(
        _ record: JSIteratorRecord,
        operation: JSIteratorOperation,
        arguments: UnsafeBufferPointer<JSValue>
    ) throws -> JSValue {
        let promise = makePromise()
        do {
            guard
                let result = try invokeIterator(
                    record,
                    operation: operation,
                    arguments: arguments.isEmpty ? [] : Array(arguments)
                )
            else {
                if operation == .throw {
                    try iteratorClose(record)
                    throw JSError.type("delegate has no throw method")
                }
                try resolvePromise(promise, with: iteratorResult(arguments.at(0), done: true))
                return .object(promise)
            }
            guard case .object(let object) = result else {
                throw JSError.type("an iterator result must be an object")
            }
            let done = JSInterpreter.toBoolean(try get(object, "done"))
            let value = try get(object, "value")
            let closes = !done && operation != .return
            let step = JSUnwrappedStep(promise: promise, isDone: done, iterator: closes ? record : nil)
            if closes {
                try closingOnThrow(record) { try react(to: value, .unwrap(step)) }
            } else {
                try react(to: value, .unwrap(step))
            }
        } catch {
            guard let reason = catchValue(for: error) else { throw error }
            try rejectPromise(promise, reason: reason)
        }
        return .object(promise)
    }

    func iteratorStepValue(_ result: JSValue) throws -> JSValue? {
        guard case .object(let object) = result else {
            throw JSError.type("an iterator result must be an object")
        }
        // The results of one iterator usually have one shape, with both properties as data of their own.
        let state = executionState
        let done = try data(of: object, .string("done"), &state.pointee.iteratorDone) ?? get(object, "done")
        if JSInterpreter.toBoolean(done) { return nil }
        return try data(of: object, .string("value"), &state.pointee.iteratorValue) ?? get(object, "value")
    }

    /// `IteratorStepValue`. Returns nil once the iterator is exhausted.
    func iteratorStep(_ record: JSIteratorRecord) throws -> JSValue? {
        do {
            try step()
            let value: JSValue?
            if case .object(let next) = record.next, let coroutine = resumable(record.iterator, next) {
                let (yielded, outcome) = try resume(coroutine, .next, .undefined)
                if outcome == .value {
                    value = yielded
                } else if outcome == .result {
                    value = try iteratorStepValue(yielded)
                } else {
                    value = nil
                }
            } else if case .iteration(let state) = record.iterator.builtinSlots,
                isOriginalNext(record.next, of: state)
            {
                value = try nextValue(of: state)
            } else {
                value = try iteratorStepValue(call(record.next, this: .object(record.iterator), []))
            }
            if value == nil { record.done = true }
            return value
        } catch {
            record.done = true
            throw error
        }
    }

    func iteratorReturn(_ record: JSIteratorRecord) throws -> JSValue? {
        record.done = true
        return try invokeIterator(record, operation: .return, arguments: [])
    }

    /// `IteratorClose`. After a throw, failures of `return` are ignored so the original error survives.
    func iteratorClose(_ record: JSIteratorRecord, afterThrow: Bool = false) throws {
        do {
            guard let result = try iteratorReturn(record) else { return }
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
        if let array = pristineArray(value, reading: .max) {
            try step(count: array.elements.count)
            return array.elements.values
        }
        if case .string(let text) = value, stringIteration.isIntact {
            try step(count: text.length)
            var index = 0
            var characters: [JSValue] = []
            characters.reserveCapacity(text.length)
            while let character = text.character(startingAt: &index) { characters.append(.string(character)) }
            return characters
        }
        var values: [JSValue] = []
        try forEachValue(of: value) { values.append($0) }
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
        if excluded.isEmpty, target.shareStored(of: source) {
            return try step(count: target.shape.propertyCount)
        }
        for key in try ownPropertyKeys(source) where !excluded.contains(key) {
            try step()
            guard try getOwnProperty(source, key)?.enumerable == true else { continue }
            target.defineOwn(key, JSProperty(slot: .data(try get(source, key))), origin: .data)
        }
    }

    /// `CopyDataProperties` with excluded keys in a temporary buffer.
    func copyDataProperties(
        from value: JSValue,
        to target: JSObject,
        excluding excluded: UnsafeBufferPointer<JSPropertyKey>
    ) throws {
        if JSInterpreter.isNullish(value) { return }
        let source = try toObject(value)
        if let count = target.copyStored(of: source, excluding: excluded) {
            return try step(count: count)
        }
        let excludedSet = Set(excluded)
        for key in try ownPropertyKeys(source) where !excludedSet.contains(key) {
            try step()
            guard try getOwnProperty(source, key)?.enumerable == true else { continue }
            target.defineOwn(key, JSProperty(slot: .data(try get(source, key))), origin: .data)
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
            guard case .target(.identifier(let identifier)) = pattern else { return }
            switch mode {
            case .assign, .variable:
                try writeBinding(identifier, value, in: try lookup(identifier, in: scope))
            case .lexical(let mutable):
                scope.bindings[identifier.name] = JSScope.Binding(
                    value: value,
                    mutable: mutable,
                    lexical: true
                )
            case .parameter: scope.bindings[identifier.name] = JSScope.Binding(value: value)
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
        case .identifier(let identifier):
            return .ready(.binding(identifier.name, try interpreter.lookup(identifier, in: scope)))
        case .member(let object, let key, _):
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
            guard let receiver = memberBase, let operand else {
                memberBase = try interpreter.thisValue(in: scope)
                return .evaluate(key)
            }
            memberBase = nil
            let reference = try interpreter.superReference(receiver: receiver, key: operand, in: scope)
            return .ready(.superProperty(reference))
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
