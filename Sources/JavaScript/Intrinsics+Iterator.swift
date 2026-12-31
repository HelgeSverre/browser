import Darwin

private enum JSIteratorKeys {
    static let next: JSShapeKey = .string("next")
    static let returnKey: JSShapeKey = .string("return")
}

/// Thread-local free list of `JSIteratorHelper` objects and remembered prototype slot caches so
/// short-lived iterator-helper pipelines reuse helper instances and avoid per-stage property lookups.
private final class JSIteratorHelperPool {
    private static let maxEntries = 16
    private static let key: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key) { raw in
            Unmanaged<JSIteratorHelperPool>.fromOpaque(raw).release()
        }
        return key
    }()

    private var entries: [JSIteratorHelper] = []
    var helperNextSlot = JSRememberedSlot()
    var helperReturnSlot = JSRememberedSlot()

    init() { entries.reserveCapacity(Self.maxEntries) }

    @inline(__always)
    func pop() -> JSIteratorHelper? { entries.popLast() }

    @inline(__always)
    func push(_ helper: JSIteratorHelper) {
        guard entries.count < Self.maxEntries else { return }
        entries.append(helper)
    }

    @inline(__always)
    static func current() -> JSIteratorHelperPool {
        if let raw = pthread_getspecific(key) {
            return Unmanaged<JSIteratorHelperPool>.fromOpaque(raw).takeUnretainedValue()
        }
        let pool = JSIteratorHelperPool()
        pthread_setspecific(key, Unmanaged.passRetained(pool).toOpaque())
        return pool
    }
}

/// The internal slots of an `Iterator Helper` object, which stand in for the suspended
/// generator that the specification describes.
final class JSIteratorHelper: JSReferenceHolder {
    enum State {
        case suspendedStart
        case suspendedYield
        case executing
        case completed
    }

    enum Kind {
        case map
        case filter
        case take
        case drop
        case flatMap
        case chunks
        case windows(allowsPartial: Bool)
        case concat
        case zip(ZipMode)
    }

    enum ZipMode: String {
        case shortest
        case longest
        case strict
    }

    /// Cached classification of `sourceObject`/`sourceNext` captured at helper creation time.
    enum SourceKind {
        case generic
        case helper(JSIteratorHelper)
        case iteration(JSIterationState)
    }

    var kind: Kind
    var state = State.suspendedStart
    /// Inline single source for `map`, `filter`, `take`, `drop`, `flatMap`, `chunks`, and `windows`,
    /// avoiding a `JSIteratorRecord` object and `[JSIteratorRecord]` array allocation per stage.
    var sourceObject: JSObject?
    var sourceNext = JSValue.undefined
    var sourceDone = false
    var sourceKind = SourceKind.generic
    /// Underlying iterators for `zip`, or the active inner iterator of `flatMap` and `concat`.
    /// A record that is done needs no closing.
    var records: [JSIteratorRecord]
    /// The mapper or predicate.
    var callback = JSValue.undefined
    var counter = 0.0
    /// The remaining elements of `take` and `drop`, or the size of `chunks` and `windows`.
    var limit = 0.0
    /// The collected elements of `chunks` and `windows`.
    var buffer: [JSValue] = []
    /// The iterables of `concat` and their `Symbol.iterator` methods.
    var iterables: [JSValue] = []
    var openMethods: [JSValue] = []
    /// What an exhausted iterator of a `longest` zip contributes.
    var padding: [JSValue] = []
    /// The property names of `zipKeyed` results. Nil for arrays.
    var keys: [JSPropertyKey]?

    init(_ kind: Kind, records: [JSIteratorRecord]) {
        self.kind = kind
        self.records = records
    }

    init(
        _ kind: Kind,
        source: JSObject,
        next: JSValue,
        sourceKind: SourceKind
    ) {
        self.kind = kind
        self.sourceObject = source
        self.sourceNext = next
        self.sourceKind = sourceKind
        self.records = []
    }

    @inline(__always)
    static func take(
        _ kind: Kind,
        source: JSObject,
        next: JSValue,
        sourceKind: SourceKind
    ) -> JSIteratorHelper {
        if let reused = JSIteratorHelperPool.current().pop() {
            reused.kind = kind
            reused.state = .suspendedStart
            reused.sourceObject = source
            reused.sourceNext = next
            reused.sourceDone = false
            reused.sourceKind = sourceKind
            reused.callback = .undefined
            reused.counter = 0.0
            reused.limit = 0.0
            return reused
        }
        return JSIteratorHelper(kind, source: source, next: next, sourceKind: sourceKind)
    }

    @inline(__always)
    static func recycle(_ helper: consuming JSIteratorHelper) {
        helper.complete()
        JSIteratorHelperPool.current().push(helper)
    }

    func complete() {
        state = .completed
        sourceObject = nil
        sourceNext = .undefined
        sourceDone = true
        sourceKind = .generic
        records = []
        callback = .undefined
        buffer = []
        iterables = []
        openMethods = []
        padding = []
        keys = nil
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        records.claimStorage()
        buffer.claimStorage()
        iterables.claimStorage()
        openMethods.claimStorage()
        padding.claimStorage()
        graph.visit(sourceObject)
        graph.visit(sourceNext)
        for record in records { graph.visit(record: record) }
        graph.visit(callback)
        for value in buffer { graph.visit(value) }
        for value in iterables { graph.visit(value) }
        for value in openMethods { graph.visit(value) }
        for value in padding { graph.visit(value) }
    }
}

/// Direct-call bodies for `%IteratorHelperPrototype%.next` and hot `Iterator.prototype` stages.
private enum JSIteratorHelperDirect {
    @inline(__always)
    static func isOriginalHelperNext(_ object: JSObject) -> Bool {
        guard let direct = object.asFunction?.native?.direct else { return false }
        return unsafeBitCast(direct, to: UnsafeRawPointer.self)
            == unsafeBitCast(next, to: UnsafeRawPointer.self)
    }

    @inline(__always)
    static func originalHelperNext(_ interpreter: JSInterpreter) -> JSObject? {
        let proto = interpreter.iteratorHelperPrototype
        guard !proto.isProxy else { return nil }
        let pool = JSIteratorHelperPool.current()
        if let ptr = proto.valuePointer(at: pool.helperNextSlot), ptr.isObject {
            let fn = ptr.knownObject.takeUnretainedValue()
            return isOriginalHelperNext(fn) ? fn : nil
        }
        guard
            case .object(let fn)? = interpreter.data(
                of: proto,
                JSIteratorKeys.next,
                &pool.helperNextSlot
            ),
            isOriginalHelperNext(fn)
        else { return nil }
        return fn
    }

    @inline(__always)
    static func hasOriginalHelperReturn(_ interpreter: JSInterpreter) -> Bool {
        let proto = interpreter.iteratorHelperPrototype
        guard !proto.isProxy else { return false }
        let pool = JSIteratorHelperPool.current()
        if let ptr = proto.valuePointer(at: pool.helperReturnSlot), ptr.isObject {
            return ptr.knownObject._withUnsafeGuaranteedRef { isOriginalHelperReturn($0) }
        }
        guard
            case .object(let fn)? = interpreter.data(
                of: proto,
                JSIteratorKeys.returnKey,
                &pool.helperReturnSlot
            )
        else { return false }
        return isOriginalHelperReturn(fn)
    }

    @inline(__always)
    private static func resolveDirectSource(
        _ receiver: UnsafePointer<JSValue>,
        _ interpreter: JSInterpreter
    ) -> (JSObject, JSValue, JSIteratorHelper.SourceKind)? {
        guard receiver.isObject else { return nil }
        return receiver.knownObject._withUnsafeGuaranteedRef { object in
            guard object.shape.isEmptyRoot, !object.isProxy else { return nil }
            if let helper = object.iteratorHelper,
                object.prototypeRef?.toOpaque()
                    == Unmanaged.passUnretained(interpreter.iteratorHelperPrototype).toOpaque(),
                let nextFn = originalHelperNext(interpreter)
            {
                return (object, .object(nextFn), .helper(helper))
            }
            if case .iteration(let state) = object.builtinSlots,
                !state.isCollection, state.text == nil,
                object.prototypeRef?.toOpaque()
                    == Unmanaged.passUnretained(interpreter.arrayIteratorPrototypeObject).toOpaque(),
                let nextFn = interpreter.originalArrayIteratorNext
            {
                return (object, .object(nextFn), .iteration(state))
            }
            return nil
        }
    }

    static let next: JSDirectBody = { arguments, _, result, interpreter in
        let receiver = arguments.assumingMemoryBound(to: JSValue.self) - 1
        guard receiver.isObject else { return false }
        return receiver.knownObject._withUnsafeGuaranteedRef { object in
            guard let helper = object.iteratorHelper, helper.state == .completed else { return false }
            return Unmanaged<JSInterpreter>.fromOpaque(interpreter)._withUnsafeGuaranteedRef {
                JSDirect.store($0.iteratorResult(.undefined, done: true), in: result)
            }
        }
    }

    /// Marker for `%IteratorHelperPrototype%.return` (distinct body prevents linker ICF with `next`).
    static let returnMethod: JSDirectBody = { _, _, _, _ in false }

    @inline(__always)
    static func isOriginalHelperReturn(_ object: JSObject) -> Bool {
        guard let direct = object.asFunction?.native?.direct else { return false }
        return unsafeBitCast(direct, to: UnsafeRawPointer.self)
            == unsafeBitCast(returnMethod, to: UnsafeRawPointer.self)
    }

    @inline(__always)
    private static func makeCallbackHelper(
        _ kind: JSIteratorHelper.Kind,
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ result: UnsafeMutableRawPointer,
        _ interpreter: UnsafeRawPointer
    ) -> Bool {
        guard count > 0 else { return false }
        let argPtr = arguments.assumingMemoryBound(to: JSValue.self)
        guard argPtr.isObject, JSInterpreter.isCallable(argPtr.pointee) else { return false }
        let receiver = argPtr - 1
        return Unmanaged<JSInterpreter>.fromOpaque(interpreter)._withUnsafeGuaranteedRef { interpreter in
            guard let (source, nextFn, sourceKind) = resolveDirectSource(receiver, interpreter) else {
                return false
            }
            let helper = JSIteratorHelper.take(kind, source: source, next: nextFn, sourceKind: sourceKind)
            helper.callback = argPtr.pointee
            let object: JSObject
            if let pooled = interpreter.realm.takeOrdinaryObject(
                prototype: interpreter.iteratorHelperPrototype,
                shape: interpreter.realm.shapes.root(.ordinary)
            ) {
                interpreter.realm.add(pooled)
                object = pooled
            } else {
                object = interpreter.makeObject(prototype: interpreter.iteratorHelperPrototype)
            }
            object.iteratorHelper = helper
            return JSDirect.store(.object(object), in: result)
        }
    }

    @inline(__always)
    private static func makeLimitHelper(
        _ kind: JSIteratorHelper.Kind,
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ result: UnsafeMutableRawPointer,
        _ interpreter: UnsafeRawPointer
    ) -> Bool {
        guard count > 0 else { return false }
        let argPtr = arguments.assumingMemoryBound(to: JSValue.self)
        guard case .number(let limit) = argPtr.pointee,
            limit.isFinite, limit >= 0,
            limit == limit.rounded(.towardZero),
            limit <= JSInterpreter.maximumSafeInteger
        else { return false }
        let receiver = argPtr - 1
        return Unmanaged<JSInterpreter>.fromOpaque(interpreter)._withUnsafeGuaranteedRef { interpreter in
            guard let (source, nextFn, sourceKind) = resolveDirectSource(receiver, interpreter) else {
                return false
            }
            let helper = JSIteratorHelper.take(kind, source: source, next: nextFn, sourceKind: sourceKind)
            helper.limit = limit == 0 ? 0 : limit
            let object: JSObject
            if let pooled = interpreter.realm.takeOrdinaryObject(
                prototype: interpreter.iteratorHelperPrototype,
                shape: interpreter.realm.shapes.root(.ordinary)
            ) {
                interpreter.realm.add(pooled)
                object = pooled
            } else {
                object = interpreter.makeObject(prototype: interpreter.iteratorHelperPrototype)
            }
            object.iteratorHelper = helper
            return JSDirect.store(.object(object), in: result)
        }
    }

    static let map: JSDirectBody = { arguments, count, result, interpreter in
        makeCallbackHelper(.map, arguments, count, result, interpreter)
    }
    static let filter: JSDirectBody = { arguments, count, result, interpreter in
        makeCallbackHelper(.filter, arguments, count, result, interpreter)
    }
    static let take: JSDirectBody = { arguments, count, result, interpreter in
        makeLimitHelper(.take, arguments, count, result, interpreter)
    }
    static let drop: JSDirectBody = { arguments, count, result, interpreter in
        makeLimitHelper(.drop, arguments, count, result, interpreter)
    }
}

extension JSInterpreter {
    // MARK: Abstract operations

    @inline(__always)
    private func isOriginalIteratorHelperNext(_ next: JSValue) -> Bool {
        guard case .object(let object) = next else { return false }
        return JSIteratorHelperDirect.isOriginalHelperNext(object)
    }

    @inline(__always)
    private func classifySource(_ iterator: JSObject, _ next: JSValue) -> JSIteratorHelper.SourceKind {
        if let helper = iterator.iteratorHelper, isOriginalIteratorHelperNext(next) {
            return .helper(helper)
        }
        if case .iteration(let state) = iterator.builtinSlots, isOriginalNext(next, of: state) {
            return .iteration(state)
        }
        return .generic
    }

    @inline(__always)
    private func advanceInlineHelper(_ srcHelper: JSIteratorHelper) throws -> JSValue? {
        try step()
        switch srcHelper.state {
        case .executing:
            throw JSError.type("the iterator helper is already running")
        case .completed:
            return nil
        case .suspendedStart, .suspendedYield:
            break
        }
        srcHelper.state = .executing
        do {
            guard let value = try advance(srcHelper) else {
                srcHelper.complete()
                return nil
            }
            srcHelper.state = .suspendedYield
            return value
        } catch {
            srcHelper.complete()
            throw error
        }
    }

    /// Pulls the next value from a helper's inline source without allocating `{ value, done }` or
    /// re-checking `next` identity per step.
    @inline(__always)
    private func stepSource(of helper: JSIteratorHelper) throws -> JSValue? {
        switch helper.sourceKind {
        case .helper(let srcHelper):
            do {
                let value = try advanceInlineHelper(srcHelper)
                if value == nil { helper.sourceDone = true }
                return value
            } catch {
                helper.sourceDone = true
                throw error
            }
        case .iteration(let state):
            try step()
            do {
                let value = try nextValue(of: state)
                if value == nil { helper.sourceDone = true }
                return value
            } catch {
                helper.sourceDone = true
                throw error
            }
        case .generic:
            guard let sourceObject = helper.sourceObject else {
                helper.sourceDone = true
                return nil
            }
            let record = JSIteratorRecord(iterator: sourceObject, next: helper.sourceNext)
            do {
                let value = try helperStep(record)
                if value == nil { helper.sourceDone = true }
                return value
            } catch {
                helper.sourceDone = true
                throw error
            }
        }
    }

    @inline(__always)
    private func skipSource(of helper: JSIteratorHelper) throws -> Bool {
        switch helper.sourceKind {
        case .helper:
            return try stepSource(of: helper) != nil
        case .iteration(let state) where state.isCollection || (state.target?.isPlainArray == true):
            return try stepSource(of: helper) != nil
        default:
            guard let sourceObject = helper.sourceObject else {
                helper.sourceDone = true
                return false
            }
            let record = JSIteratorRecord(iterator: sourceObject, next: helper.sourceNext)
            do {
                let hasMore = try helperSkip(record)
                if !hasMore { helper.sourceDone = true }
                return hasMore
            } catch {
                helper.sourceDone = true
                throw error
            }
        }
    }

    @inline(never)
    private func closeSource(of helper: JSIteratorHelper, afterThrow: Bool) throws {
        guard let sourceObject = helper.sourceObject, !helper.sourceDone else { return }
        helper.sourceDone = true
        let record = JSIteratorRecord(iterator: sourceObject, next: helper.sourceNext)
        try iteratorClose(record, afterThrow: afterThrow)
    }

    /// Pulls the next value from a helper, coroutine, or built-in collection/array iterator without
    /// allocating an intermediate `{ value, done }` result object or dispatching through JS `call`.
    /// Falls back to `iteratorStep(_:)` for custom or monkey-patched iterators.
    @inline(__always)
    private func helperStep(_ record: JSIteratorRecord) throws -> JSValue? {
        if case .object(let next) = record.next {
            if let helper = record.iterator.iteratorHelper,
                JSIteratorHelperDirect.isOriginalHelperNext(next)
            {
                do {
                    let value = try advanceInlineHelper(helper)
                    if value == nil { record.done = true }
                    return value
                } catch {
                    record.done = true
                    throw error
                }
            }
            if case .iteration(let state) = record.iterator.builtinSlots,
                isOriginalNext(record.next, of: state)
            {
                try step()
                do {
                    let value = try nextValue(of: state)
                    if value == nil { record.done = true }
                    return value
                } catch {
                    record.done = true
                    throw error
                }
            }
            if let coroutine = resumable(record.iterator, next) {
                try step()
                do {
                    let (yielded, outcome) = try resume(coroutine, .next, .undefined)
                    let value: JSValue?
                    if outcome == .value {
                        value = yielded
                    } else if outcome == .result {
                        value = try iteratorStepValue(yielded)
                    } else {
                        value = nil
                    }
                    if value == nil { record.done = true }
                    return value
                } catch {
                    record.done = true
                    throw error
                }
            }
        }
        return try iteratorStep(record)
    }

    /// Skips one element without reading `value` for custom/sparse iterators.
    @inline(__always)
    private func helperSkip(_ record: JSIteratorRecord) throws -> Bool {
        if record.iterator.iteratorHelper != nil, isOriginalIteratorHelperNext(record.next) {
            return try helperStep(record) != nil
        }
        if case .iteration(let state) = record.iterator.builtinSlots,
            isOriginalNext(record.next, of: state),
            state.isCollection || (state.target?.isPlainArray == true)
        {
            return try helperStep(record) != nil
        }
        return try iteratorSkip(record)
    }

    /// Fast `GetIteratorDirect` that avoids prototype chain lookups for pristine helpers and array iterators.
    @inline(__always)
    private func iteratorDirect(_ iterator: JSObject) throws -> JSIteratorRecord {
        if iterator.shape.isEmptyRoot, !iterator.isProxy {
            if iterator.iteratorHelper != nil,
                iterator.prototypeRef?.toOpaque()
                    == Unmanaged.passUnretained(iteratorHelperPrototype).toOpaque(),
                let nextFn = JSIteratorHelperDirect.originalHelperNext(self)
            {
                return JSIteratorRecord(iterator: iterator, next: .object(nextFn))
            }
            if case .iteration(let state) = iterator.builtinSlots,
                !state.isCollection, state.text == nil,
                iterator.prototypeRef?.toOpaque()
                    == Unmanaged.passUnretained(arrayIteratorPrototypeObject).toOpaque(),
                let nextFn = originalArrayIteratorNext
            {
                return JSIteratorRecord(iterator: iterator, next: .object(nextFn))
            }
        }
        return JSIteratorRecord(iterator: iterator, next: try get(iterator, "next"))
    }

    /// `GetIteratorFlattenable`.
    private func flattenableIterator(_ value: JSValue, acceptsStrings: Bool = false) throws
        -> JSIteratorRecord
    {
        switch value {
        case .object: break
        case .string where acceptsStrings: break
        default: throw JSError.type("\(value.description) is not an iterator or iterable object")
        }
        let method = try getMethod(value, .symbol(symbols.iterator))
        let iterator = try method.map { try call($0, this: value, []) } ?? value
        guard case .object(let object) = iterator else { throw JSError.type("an iterator must be an object") }
        return try iteratorDirect(object)
    }

    /// `IteratorStep` without reading the value. Returns false once the iterator is exhausted.
    private func iteratorSkip(_ record: JSIteratorRecord) throws -> Bool {
        do {
            try step()
            guard case .object(let result) = try call(record.next, this: .object(record.iterator), []) else {
                throw JSError.type("an iterator result must be an object")
            }
            if JSInterpreter.toBoolean(try get(result, "done")) { record.done = true }
            return !record.done
        } catch {
            record.done = true
            throw error
        }
    }

    /// `IteratorCloseAll`. The first error survives, starting with `error`.
    private func closeIterators(_ records: [JSIteratorRecord], after error: Error? = nil) throws {
        if let error, catchValue(for: error) == nil { throw error }
        var failure = error
        for record in records.reversed() where !record.done {
            do {
                try iteratorClose(record, afterThrow: failure != nil)
            } catch {
                guard catchValue(for: error) != nil else { throw error }
                failure = error
            }
        }
        if let failure { throw failure }
    }

    /// `IfAbruptCloseIterators`.
    private func closingAllOnThrow<T>(
        _ records: @autoclosure () -> [JSIteratorRecord],
        _ body: () throws -> T
    ) throws -> T {
        do {
            return try body()
        } catch {
            try closeIterators(records(), after: error)
            throw error
        }
    }

    /// `GetOptionsObject`. Nil stands for the empty object of an omitted argument.
    func optionsObject(_ value: JSValue) throws -> JSObject? {
        switch value {
        case .undefined: return nil
        case .object(let options): return options
        default: throw JSError.type("options must be an object")
        }
    }

    /// `GetStringOption` without coercion.
    func stringOption(_ options: JSObject?, _ name: String, _ allowed: [String]) throws -> String {
        guard let options else { return allowed[0] }
        switch try get(options, name) {
        case .undefined: return allowed[0]
        case .string(let value) where allowed.contains(value.text): return value.text
        default:
            throw JSError.type(
                "option '\(name)' must be one of \(allowed.map { "'\($0)'" }.joined(separator: ", "))"
            )
        }
    }

    // MARK: Helpers

    private func makeIteratorHelper(_ helper: JSIteratorHelper) -> JSValue {
        let object: JSObject
        if let pooled = realm.takeOrdinaryObject(
            prototype: iteratorHelperPrototype,
            shape: realm.shapes.root(.ordinary)
        ) {
            realm.add(pooled)
            object = pooled
        } else {
            object = makeObject(prototype: iteratorHelperPrototype)
        }
        object.iteratorHelper = helper
        return .object(object)
    }

    private func resumeIteratorHelper(_ helper: JSIteratorHelper) throws -> JSValue {
        switch helper.state {
        case .executing: throw JSError.type("the iterator helper is already running")
        case .completed: return iteratorResult(.undefined, done: true)
        case .suspendedStart, .suspendedYield: break
        }
        helper.state = .executing
        do {
            guard let value = try advance(helper) else {
                helper.complete()
                return iteratorResult(.undefined, done: true)
            }
            helper.state = .suspendedYield
            return iteratorResult(value, done: false)
        } catch {
            helper.complete()
            throw error
        }
    }

    private func returnIteratorHelper(_ helper: JSIteratorHelper) throws -> JSValue {
        switch helper.state {
        case .executing: throw JSError.type("the iterator helper is already running")
        case .completed: break
        case .suspendedStart, .suspendedYield:
            // Closing runs scripts. They see a completed helper before the first step and a
            // running one after it.
            var records: [JSIteratorRecord] = []
            if let sourceObject = helper.sourceObject, !helper.sourceDone {
                records.append(JSIteratorRecord(iterator: sourceObject, next: helper.sourceNext))
            }
            if !helper.records.isEmpty { records.append(contentsOf: helper.records) }
            let started = helper.state == .suspendedYield
            helper.complete()
            if started { helper.state = .executing }
            defer { helper.state = .completed }
            try closeIterators(records)
        }
        return iteratorResult(.undefined, done: true)
    }

    /// Runs a helper to its next yield. Returns nil at its end.
    private func advance(_ helper: JSIteratorHelper) throws -> JSValue? {
        switch helper.kind {
        case .map:
            guard let value = try stepSource(of: helper) else { return nil }
            do {
                return try callHelper(helper, value)
            } catch {
                if !helper.sourceDone, catchValue(for: error) != nil {
                    try closeSource(of: helper, afterThrow: true)
                }
                throw error
            }
        case .filter:
            while let value = try stepSource(of: helper) {
                let selected: JSValue
                do {
                    selected = try callHelper(helper, value)
                } catch {
                    if !helper.sourceDone, catchValue(for: error) != nil {
                        try closeSource(of: helper, afterThrow: true)
                    }
                    throw error
                }
                if JSInterpreter.toBoolean(selected) { return value }
            }
            return nil
        case .take:
            guard helper.limit > 0 else {
                try closeSource(of: helper, afterThrow: false)
                return nil
            }
            helper.limit -= 1
            return try stepSource(of: helper)
        case .drop:
            while helper.limit > 0 {
                helper.limit -= 1
                guard try skipSource(of: helper) else { return nil }
            }
            return try stepSource(of: helper)
        case .flatMap:
            while true {
                if let inner = helper.records.first {
                    do {
                        if let value = try helperStep(inner) { return value }
                    } catch {
                        if !helper.sourceDone, catchValue(for: error) != nil {
                            try closeSource(of: helper, afterThrow: true)
                        }
                        throw error
                    }
                    helper.records.removeLast()
                }
                guard let value = try stepSource(of: helper) else { return nil }
                do {
                    let inner = try flattenableIterator(try callHelper(helper, value))
                    helper.records.append(inner)
                } catch {
                    if !helper.sourceDone, catchValue(for: error) != nil {
                        try closeSource(of: helper, afterThrow: true)
                    }
                    throw error
                }
            }
        case .chunks: return try advanceChunks(helper)
        case .windows(let allowsPartial): return try advanceWindows(helper, allowsPartial: allowsPartial)
        case .concat:
            while true {
                if let inner = helper.records.first {
                    if let value = try helperStep(inner) { return value }
                    helper.records = []
                }
                let index = Int(helper.counter)
                guard index < helper.iterables.count else { return nil }
                helper.counter += 1
                let opened = try call(helper.openMethods[index], this: helper.iterables[index], [])
                guard case .object(let iterator) = opened else {
                    throw JSError.type("an iterator must be an object")
                }
                helper.records = [try iteratorDirect(iterator)]
            }
        case .zip(let mode): return try advanceZip(helper, mode)
        }
    }

    @inline(__always)
    private func callHelper(_ helper: JSIteratorHelper, _ value: JSValue) throws -> JSValue {
        let counter = helper.counter
        helper.counter = counter + 1
        return try callBack(helper.callback, this: .undefined, count: 2) { index in
            index == 0 ? value : .number(counter)
        }
    }

    private func advanceChunks(_ helper: JSIteratorHelper) throws -> JSValue? {
        // The previous step already yielded what remained of the source.
        if helper.sourceDone { return nil }
        while let value = try stepSource(of: helper) {
            helper.buffer.append(value)
            if Double(helper.buffer.count) == helper.limit { return takeChunk(helper) }
        }
        return helper.buffer.isEmpty ? nil : takeChunk(helper)
    }

    private func takeChunk(_ helper: JSIteratorHelper) -> JSValue {
        let chunk = helper.buffer
        helper.buffer = []
        return .object(makeArray(chunk))
    }

    private func advanceWindows(_ helper: JSIteratorHelper, allowsPartial: Bool) throws -> JSValue? {
        if helper.sourceDone { return nil }
        while let value = try stepSource(of: helper) {
            if Double(helper.buffer.count) == helper.limit { helper.buffer.removeFirst() }
            helper.buffer.append(value)
            if Double(helper.buffer.count) == helper.limit { return .object(makeArray(helper.buffer)) }
        }
        guard allowsPartial, !helper.buffer.isEmpty, Double(helper.buffer.count) < helper.limit else {
            return nil
        }
        return takeChunk(helper)
    }

    /// One round of `IteratorZip`. A record that is done has left the open iterators.
    private func advanceZip(_ helper: JSIteratorHelper, _ mode: JSIteratorHelper.ZipMode) throws -> JSValue? {
        let records = helper.records
        guard !records.isEmpty else { return nil }
        var results: [JSValue] = []
        results.reserveCapacity(records.count)
        for (index, record) in records.enumerated() {
            if record.done {
                results.append(helper.padding[index])
                continue
            }
            if let value = try closingAllOnThrow(records, { try helperStep(record) }) {
                results.append(value)
                continue
            }
            switch mode {
            case .shortest:
                try closeIterators(records)
                return nil
            case .strict:
                try closingAllOnThrow(records) {
                    let mismatch = JSError.type("zipped iterators have different lengths")
                    guard index == 0 else { throw mismatch }
                    for other in records.dropFirst() {
                        if try helperSkip(other) { throw mismatch }
                    }
                }
                return nil
            case .longest:
                if records.allSatisfy(\.done) { return nil }
                results.append(helper.padding[index])
            }
        }
        guard let keys = helper.keys else { return .object(makeArray(results)) }
        let object = makeObject(prototype: nil)
        for (key, value) in zip(keys, results) { try createDataProperty(object, key, value, origin: .data) }
        return .object(object)
    }

    // MARK: Installation

    func installIterator() {
        let prototype = iteratorPrototype
        let constructor = constructor("Iterator", 0, prototype: prototype) { interpreter, _, _, newTarget in
            guard let newTarget, newTarget !== interpreter.iteratorConstructor else {
                throw JSError.type("Iterator is an abstract constructor")
            }
            return .object(
                interpreter.makeObject(
                    prototype: try interpreter.prototype(
                        forNew: newTarget,
                        default: interpreter.iteratorPrototype
                    )
                )
            )
        }
        iteratorConstructor = constructor
        installIteratorObjectPrototypes()
        installIteratorConstructorMethods(constructor)
        installIteratorHelperMethods(prototype)
        installIteratorConsumers(prototype)

        // Web compatibility requires these two to be accessors that assignment through an
        // inheriting object can shadow.
        installShadowableAccessor("constructor", name: "constructor") { interpreter in
            interpreter.iteratorConstructor.map(JSValue.object) ?? .undefined
        }
        installShadowableAccessor(.symbol(symbols.toStringTag), name: "[Symbol.toStringTag]") { _ in
            .string("Iterator")
        }
    }

    private func installShadowableAccessor(
        _ key: JSPropertyKey,
        name: String,
        _ value: @escaping (JSInterpreter) -> JSValue
    ) {
        let get = makeBuiltin("get \(name)", 0) { interpreter, _, _, _ in value(interpreter) }
        // `SetterThatIgnoresPrototypeProperties`.
        let set = makeBuiltin("set \(name)", 1) { interpreter, this, arguments, _ in
            let object = try interpreter.requireObject(this, "Iterator.prototype.\(name)")
            guard object !== interpreter.iteratorPrototype else {
                throw JSError.type("cannot assign to read-only property '\(name)'")
            }
            if try interpreter.getOwnProperty(object, key) == nil {
                try interpreter.createDataProperty(object, key, arguments.at(0))
            } else if try !interpreter.set(object, key, arguments.at(0), receiver: this) {
                throw JSError.type("cannot assign to read-only property '\(name)'")
            }
            return .undefined
        }
        iteratorPrototype.defineOwn(
            key,
            JSProperty(slot: .accessor(getter: get, setter: set), writable: false, enumerable: false)
        )
    }

    private func installIteratorObjectPrototypes() {
        iteratorHelperPrototype = makeObject(prototype: iteratorPrototype)
        func helper(_ this: JSValue, _ name: String) throws -> JSIteratorHelper {
            guard case .object(let object) = this, let helper = object.iteratorHelper else {
                throw JSError.type("\(name) requires an Iterator Helper")
            }
            return helper
        }
        method(iteratorHelperPrototype, "next", 0, direct: JSIteratorHelperDirect.next) {
            interpreter,
            this,
            _,
            _ in
            try interpreter.resumeIteratorHelper(try helper(this, "next"))
        }
        method(iteratorHelperPrototype, "return", 0, direct: JSIteratorHelperDirect.returnMethod) {
            interpreter,
            this,
            _,
            _ in
            try interpreter.returnIteratorHelper(try helper(this, "return"))
        }
        defineTag(iteratorHelperPrototype, "Iterator Helper")

        wrappedIteratorPrototype = makeObject(prototype: iteratorPrototype)
        func wrapped(_ this: JSValue, _ name: String) throws -> JSIteratorRecord {
            guard case .object(let object) = this, let record = object.wrappedIterator else {
                throw JSError.type("\(name) requires a wrapped iterator")
            }
            return record
        }
        method(wrappedIteratorPrototype, "next", 0) { interpreter, this, _, _ in
            let record = try wrapped(this, "next")
            return try interpreter.call(record.next, this: .object(record.iterator), [])
        }
        method(wrappedIteratorPrototype, "return", 0) { interpreter, this, _, _ in
            let iterator = JSValue.object(try wrapped(this, "return").iterator)
            guard let method = try interpreter.getMethod(iterator, "return") else {
                return interpreter.iteratorResult(.undefined, done: true)
            }
            return try interpreter.call(method, this: iterator, [])
        }
    }

    private func installIteratorConstructorMethods(_ constructor: JSObject) {
        method(constructor, "from", 1) { interpreter, _, arguments, _ in
            let record = try interpreter.flattenableIterator(arguments.at(0), acceptsStrings: true)
            if let constructor = interpreter.iteratorConstructor,
                try interpreter.ordinaryHasInstance(constructor, .object(record.iterator))
            {
                return .object(record.iterator)
            }
            let wrapper = interpreter.makeObject(prototype: interpreter.wrappedIteratorPrototype)
            wrapper.wrappedIterator = record
            return .object(wrapper)
        }
        method(constructor, "concat", 0) { interpreter, _, arguments, _ in
            let helper = JSIteratorHelper(.concat, records: [])
            for item in arguments {
                _ = try interpreter.requireObject(item, "Iterator.concat")
                guard let method = try interpreter.getMethod(item, .symbol(interpreter.symbols.iterator))
                else {
                    throw JSError.type("value is not iterable")
                }
                helper.iterables.append(item)
                helper.openMethods.append(method)
            }
            return interpreter.makeIteratorHelper(helper)
        }
        method(constructor, "zip", 1) { interpreter, _, arguments, _ in
            let iterables = try interpreter.requireObject(arguments.at(0), "Iterator.zip")
            let (mode, paddingOption) = try interpreter.zipOptions(arguments.at(1))
            var records: [JSIteratorRecord] = []
            let input = try interpreter.getIterator(.object(iterables))
            while let next = try interpreter.closingAllOnThrow(
                records,
                { try interpreter.iteratorStep(input) }
            ) {
                let record = try interpreter.closingAllOnThrow([input] + records) {
                    try interpreter.flattenableIterator(next)
                }
                records.append(record)
            }
            let helper = JSIteratorHelper(.zip(mode), records: records)
            helper.padding = Array(repeating: .undefined, count: records.count)
            if let paddingOption {
                try interpreter.closingAllOnThrow(records) {
                    let values = try interpreter.getIterator(.object(paddingOption))
                    for index in records.indices {
                        guard let value = try interpreter.iteratorStep(values) else { break }
                        helper.padding[index] = value
                    }
                    if !values.done { try interpreter.iteratorClose(values) }
                }
            }
            return interpreter.makeIteratorHelper(helper)
        }
        method(constructor, "zipKeyed", 1) { interpreter, _, arguments, _ in
            let iterables = try interpreter.requireObject(arguments.at(0), "Iterator.zipKeyed")
            let (mode, paddingOption) = try interpreter.zipOptions(arguments.at(1))
            var records: [JSIteratorRecord] = []
            var keys: [JSPropertyKey] = []
            for key in try interpreter.ownPropertyKeys(iterables) {
                try interpreter.closingAllOnThrow(records) {
                    guard try interpreter.getOwnProperty(iterables, key)?.enumerable == true else { return }
                    let value = try interpreter.get(iterables, key)
                    if case .undefined = value { return }
                    keys.append(key)
                    records.append(try interpreter.flattenableIterator(value))
                }
            }
            let helper = JSIteratorHelper(.zip(mode), records: records)
            helper.keys = keys
            helper.padding = Array(repeating: .undefined, count: records.count)
            if let paddingOption {
                try interpreter.closingAllOnThrow(records) {
                    for (index, key) in keys.enumerated() {
                        helper.padding[index] = try interpreter.get(paddingOption, key)
                    }
                }
            }
            return interpreter.makeIteratorHelper(helper)
        }
    }

    private func zipOptions(_ value: JSValue) throws -> (JSIteratorHelper.ZipMode, padding: JSObject?) {
        let options = try optionsObject(value)
        let name = try stringOption(options, "mode", ["shortest", "longest", "strict"])
        let mode = JSIteratorHelper.ZipMode(rawValue: name) ?? .shortest
        guard mode == .longest, let options else { return (mode, nil) }
        switch try get(options, "padding") {
        case .undefined: return (mode, nil)
        case .object(let padding): return (mode, padding)
        default: throw JSError.type("option 'padding' must be an object")
        }
    }

    /// Validates the arguments of a method on `Iterator.prototype`, closing the receiver when
    /// they are invalid, and then reads its `next` method.
    @inline(__always)
    private func iterated<T>(
        _ this: JSValue,
        _ name: String,
        _ validate: () throws -> T
    ) throws -> (JSIteratorRecord, T) {
        let object = try requireObject(this, "Iterator.prototype.\(name)")
        let argument: T
        do {
            argument = try validate()
        } catch {
            if catchValue(for: error) != nil {
                try iteratorClose(JSIteratorRecord(iterator: object, next: .undefined), afterThrow: true)
            }
            throw error
        }
        return (try iteratorDirect(object), argument)
    }

    private func installIteratorHelperMethods(_ prototype: JSObject) {
        for (name, kind, direct) in [
            ("map", JSIteratorHelper.Kind.map, JSIteratorHelperDirect.map as JSDirectBody?),
            ("filter", .filter, JSIteratorHelperDirect.filter),
            ("flatMap", .flatMap, nil),
        ] {
            method(prototype, name, 1, direct: direct) { interpreter, this, arguments, _ in
                let (record, callback) = try interpreter.iterated(this, name) {
                    try interpreter.requireCallable(arguments.at(0), "Iterator.prototype.\(name)")
                }
                let helper = JSIteratorHelper(
                    kind,
                    source: record.iterator,
                    next: record.next,
                    sourceKind: interpreter.classifySource(record.iterator, record.next)
                )
                helper.callback = callback
                return interpreter.makeIteratorHelper(helper)
            }
        }
        for (name, kind, direct) in [
            ("take", JSIteratorHelper.Kind.take, JSIteratorHelperDirect.take as JSDirectBody?),
            ("drop", .drop, JSIteratorHelperDirect.drop),
        ] {
            method(prototype, name, 1, direct: direct) { interpreter, this, arguments, _ in
                let (record, limit) = try interpreter.iterated(this, name) {
                    let limit = try interpreter.toNumber(arguments.at(0))
                    let integer = JSNumber.toIntegerOrInfinity(limit)
                    guard !limit.isNaN, integer >= 0, !limit.isFinite || limit <= Self.maximumSafeInteger
                    else {
                        throw JSError.range("Iterator.prototype.\(name) requires a non-negative limit")
                    }
                    return integer
                }
                let helper = JSIteratorHelper(
                    kind,
                    source: record.iterator,
                    next: record.next,
                    sourceKind: interpreter.classifySource(record.iterator, record.next)
                )
                helper.limit = limit
                return interpreter.makeIteratorHelper(helper)
            }
        }
        func size(_ value: JSValue, _ name: String) throws -> Double {
            guard case .number(let size) = value, size.isFinite, size == size.rounded(.towardZero) else {
                throw JSError.type("Iterator.prototype.\(name) requires an integer size")
            }
            guard size >= 1, size <= 4_294_967_295 else {
                throw JSError.range("Iterator.prototype.\(name) requires a size from 1 to 4294967295")
            }
            return size
        }
        method(prototype, "chunks", 1) { interpreter, this, arguments, _ in
            let (record, limit) = try interpreter.iterated(this, "chunks") {
                try size(arguments.at(0), "chunks")
            }
            let helper = JSIteratorHelper(
                .chunks,
                source: record.iterator,
                next: record.next,
                sourceKind: interpreter.classifySource(record.iterator, record.next)
            )
            helper.limit = limit
            return interpreter.makeIteratorHelper(helper)
        }
        method(prototype, "windows", 1) { interpreter, this, arguments, _ in
            let (record, (limit, allowsPartial)) = try interpreter.iterated(this, "windows") {
                let size = try size(arguments.at(0), "windows")
                switch arguments.at(1) {
                case .undefined, .string("only-full"): return (size, false)
                case .string("allow-partial"): return (size, true)
                default: throw JSError.type("undersized must be 'only-full' or 'allow-partial'")
                }
            }
            let helper = JSIteratorHelper(
                .windows(allowsPartial: allowsPartial),
                source: record.iterator,
                next: record.next,
                sourceKind: interpreter.classifySource(record.iterator, record.next)
            )
            helper.limit = limit
            return interpreter.makeIteratorHelper(helper)
        }
    }

    private struct FusedStage {
        enum Op {
            case map
            case filter
            case take
            case drop
        }
        let op: Op
        let helper: Unmanaged<JSIteratorHelper>
        var limit: Double
        var counter: Double
        let fn: Unmanaged<JSObject>?
        let codeRef: Unmanaged<JSBytecode>?
        let closureRaw: UnsafeMutableRawPointer?
        let codeWords: UnsafePointer<Int32>?
        let calleeStrict: Bool
        let entrySteps: Int
        let takesAll: Bool
        let paramCount: Int
        let registerCount: Int
    }

    private struct FusedCallback {
        let fn: Unmanaged<JSObject>
        let codeRef: Unmanaged<JSBytecode>
        let closureRaw: UnsafeMutableRawPointer
        let codeWords: UnsafePointer<Int32>
        let calleeStrict: Bool
        let entrySteps: Int
        let takesAll: Bool
        let paramCount: Int
        let registerCount: Int
    }

    @inline(__always)
    private func resolveFusedCallback(_ value: JSValue) throws -> FusedCallback? {
        guard case .object(let fn) = value else { return nil }
        let codeRef: Unmanaged<JSBytecode>?
        if let entered = fn.enteredCode {
            codeRef = entered
        } else if let node = fn.asFunction?.node, node.kind == .normal {
            codeRef = try enterableCode(of: fn)
        } else {
            return nil
        }
        guard let codeRef else { return nil }
        return codeRef._withUnsafeGuaranteedRef { code -> FusedCallback? in
            guard code.isCalledPlainly else { return nil }
            return FusedCallback(
                fn: .passUnretained(fn),
                codeRef: codeRef,
                closureRaw: fn.closureToEnter,
                codeWords: UnsafePointer(code.words),
                calleeStrict: code.strict,
                entrySteps: code.entrySteps,
                takesAll: code.entry.takesEveryArgument,
                paramCount: code.parameterCount,
                registerCount: code.registerCount
            )
        }
    }

    /// Recycles a uniquely-owned intermediate helper or array iterator object back into its pools.
    @inline(__always)
    private func recycleIntermediateSource(_ source: inout JSObject?) {
        guard var obj = source else { return }
        source = nil
        guard realm.allowsObjectPooling, isKnownUniquelyReferenced(&obj) else { return }
        if var helper = obj.iteratorHelper {
            obj.clearBuiltinSlots()
            if isKnownUniquelyReferenced(&helper) { JSIteratorHelper.recycle(helper) }
        } else if var state = obj.iteration {
            obj.clearBuiltinSlots()
            if isKnownUniquelyReferenced(&state) { JSIterationState.recycle(state) }
        }
        realm.recycle(obj)
    }

    /// Runs a linear `map`/`filter`/`take`/`drop` helper chain over a plain array iterator in a
    /// single flat loop sharing one `frameStack` frame and window. Returns `nil` when the receiver
    /// does not qualify for the fused path.
    private func tryFusedReduce(
        _ receiver: JSObject,
        callbackValue: JSValue,
        initialAccumulator: JSValue?
    ) throws -> JSValue? {
        guard receiver.shape.isEmptyRoot, !receiver.isProxy,
            receiver.prototypeRef?.toOpaque()
                == Unmanaged.passUnretained(iteratorHelperPrototype).toOpaque(),
            let rootHelper = receiver.iteratorHelper,
            JSIteratorHelperDirect.originalHelperNext(self) != nil,
            JSIteratorHelperDirect.hasOriginalHelperReturn(self),
            arrayIteratorsHaveNoReturn,
            let reduceCB = try resolveFusedCallback(callbackValue)
        else { return nil }

        // Pass 1: validate and count linear chain of suspended map/filter/take/drop helpers.
        var stageCount = 0
        var scan: JSIteratorHelper? = rootHelper
        var arrayState: JSIterationState?
        var takeZero = false
        while let helper = scan {
            guard helper.state == .suspendedStart || helper.state == .suspendedYield else { return nil }
            switch helper.kind {
            case .map, .filter: break
            case .take: if helper.limit <= 0 { takeZero = true }
            case .drop: break
            default: return nil
            }
            if let sourceObj = helper.sourceObject, !sourceObj.shape.isEmptyRoot || sourceObj.isProxy {
                return nil
            }
            stageCount &+= 1
            switch helper.sourceKind {
            case .helper(let nextHelper):
                scan = nextHelper
            case .iteration(let state):
                guard !state.isCollection, state.text == nil, state.kind == .values,
                    let target = state.target, target.isPlainArray,
                    let sourceObj = helper.sourceObject,
                    sourceObj.prototypeRef?.toOpaque()
                        == Unmanaged.passUnretained(arrayIteratorPrototypeObject).toOpaque()
                else { return nil }
                arrayState = state
                scan = nil
            case .generic:
                return nil
            }
        }
        guard let state = arrayState, let array = state.target, stageCount > 0 else { return nil }

        let execState = executionState
        let callerDepth = execState.pointee.callDepth
        guard callerDepth < limits.maximumCallDepth else { return nil }

        return try withUnsafeTemporaryAllocation(of: FusedStage.self, capacity: stageCount) {
            stagesBuffer -> JSValue? in
            let stages = stagesBuffer.baseAddress.unsafelyUnwrapped
            var maxRegisterCount = max(3, reduceCB.registerCount)
            var fillIdx = stageCount
            var current: JSIteratorHelper? = rootHelper
            while let helper = current {
                fillIdx &-= 1
                switch helper.kind {
                case .map:
                    guard let cb = try resolveFusedCallback(helper.callback) else { return nil }
                    maxRegisterCount = max(maxRegisterCount, cb.registerCount)
                    (stages + fillIdx).initialize(
                        to: FusedStage(
                            op: .map,
                            helper: .passUnretained(helper),
                            limit: 0,
                            counter: helper.counter,
                            fn: cb.fn,
                            codeRef: cb.codeRef,
                            closureRaw: cb.closureRaw,
                            codeWords: cb.codeWords,
                            calleeStrict: cb.calleeStrict,
                            entrySteps: cb.entrySteps,
                            takesAll: cb.takesAll,
                            paramCount: cb.paramCount,
                            registerCount: cb.registerCount
                        )
                    )
                case .filter:
                    guard let cb = try resolveFusedCallback(helper.callback) else { return nil }
                    maxRegisterCount = max(maxRegisterCount, cb.registerCount)
                    (stages + fillIdx).initialize(
                        to: FusedStage(
                            op: .filter,
                            helper: .passUnretained(helper),
                            limit: 0,
                            counter: helper.counter,
                            fn: cb.fn,
                            codeRef: cb.codeRef,
                            closureRaw: cb.closureRaw,
                            codeWords: cb.codeWords,
                            calleeStrict: cb.calleeStrict,
                            entrySteps: cb.entrySteps,
                            takesAll: cb.takesAll,
                            paramCount: cb.paramCount,
                            registerCount: cb.registerCount
                        )
                    )
                case .take:
                    (stages + fillIdx).initialize(
                        to: FusedStage(
                            op: .take,
                            helper: .passUnretained(helper),
                            limit: helper.limit,
                            counter: 0,
                            fn: nil,
                            codeRef: nil,
                            closureRaw: nil,
                            codeWords: nil,
                            calleeStrict: false,
                            entrySteps: 0,
                            takesAll: false,
                            paramCount: 0,
                            registerCount: 0
                        )
                    )
                case .drop:
                    (stages + fillIdx).initialize(
                        to: FusedStage(
                            op: .drop,
                            helper: .passUnretained(helper),
                            limit: helper.limit,
                            counter: 0,
                            fn: nil,
                            codeRef: nil,
                            closureRaw: nil,
                            codeWords: nil,
                            calleeStrict: false,
                            entrySteps: 0,
                            takesAll: false,
                            paramCount: 0,
                            registerCount: 0
                        )
                    )
                default:
                    return nil
                }
                if case .helper(let nextHelper) = helper.sourceKind {
                    current = nextHelper
                } else {
                    current = nil
                }
            }

            try checkStack()

            // Mark all helpers executing for re-entrancy protection.
            for index in 0..<stageCount {
                stages[index].helper._withUnsafeGuaranteedRef { $0.state = .executing }
            }

            func completeAll() {
                state.target = nil
                // Complete from outer to inner, deferring each recycle by one iteration so
                // `stages[idx - 1]`'s wrapper and `JSIteratorHelper` stay strongly retained until
                // after its `complete()` finishes.
                var nextToRecycle: JSObject? = nil
                var idx = stageCount
                while idx > 0 {
                    idx &-= 1
                    let src = stages[idx].helper._withUnsafeGuaranteedRef { helper -> JSObject? in
                        let s = helper.sourceObject
                        helper.complete()
                        return s
                    }
                    recycleIntermediateSource(&nextToRecycle)
                    nextToRecycle = src
                }
                recycleIntermediateSource(&nextToRecycle)
            }

            if takeZero {
                completeAll()
                if let initialAccumulator { return initialAccumulator }
                throw JSError.type("reduce of an empty iterator with no initial value")
            }

            let caller = execState.pointee.frame
            let callerStrict = execState.pointee.strict
            let sourceDepth = caller?.pointee.sourceDepth ?? 0
            let registersOffset = 2 &- JSBytecode.functionRegister
            let totalSize = registersOffset &+ maxRegisterCount
            let reserved: UnsafeMutablePointer<JSValue>
            let frame: JSFramePointer
            do {
                reserved = try execState.pointee.frameStack.reserve(totalSize)
                do {
                    frame = try execState.pointee.frameStack.push()
                    execState.pointee.frameStack.leave(frame)
                } catch {
                    execState.pointee.frameStack.release(reserved, count: totalSize)
                    throw error
                }
            } catch {
                completeAll()
                throw error
            }
            let resultSlot = reserved
            let window = reserved + 2
            let arguments = reserved + registersOffset
            let callerTop = reserved + totalSize
            defer { execState.pointee.frameStack.release(reserved, count: totalSize) }

            var hasAccumulator = initialAccumulator != nil
            var accumulator = initialAccumulator ?? .undefined
            var reduceCounter = hasAccumulator ? 0.0 : 1.0
            var anyTakeExhausted = false

            @inline(__always)
            func invokeStage(
                _ fn: Unmanaged<JSObject>,
                _ codeRef: Unmanaged<JSBytecode>,
                _ codeWords: UnsafePointer<Int32>,
                _ closureRaw: UnsafeMutableRawPointer,
                _ calleeStrict: Bool,
                _ entrySteps: Int,
                _ used: Int,
                _ registerCount: Int
            ) throws {
                var r = used
                while r < registerCount {
                    if !(arguments + r).isPlain {
                        (arguments + r).end()
                    } else {
                        (arguments + r).setUndefined()
                    }
                    r &+= 1
                }
                window.store(.object(fn.takeUnretainedValue()))
                execState.pointee.frameStack.enter(frame)
                frame.start(
                    codeRef,
                    at: codeWords,
                    registers: arguments,
                    scope: closureRaw,
                    flags: .isEntry,
                    callerIsStrict: callerStrict,
                    callerStep: 4,
                    callerTop: callerTop,
                    result: resultSlot,
                    caller: caller,
                    sourceDepth: sourceDepth
                )
                execState.pointee.callDepth = callerDepth &+ 1
                execState.pointee.strict = calleeStrict
                execState.pointee.frame = frame
                do {
                    try charge(entrySteps)
                    try execute(frame)
                } catch {
                    snapshotUnwinding()
                    unwind(to: caller)
                    throw error
                }
            }

            @inline(__always)
            func storePlainOrAny(_ slot: UnsafeMutablePointer<JSValue>, _ value: JSValue) {
                if slot.isPlain, case .number(let n) = value {
                    slot.setNumber(n)
                } else {
                    slot.store(value)
                }
            }

            @inline(__always)
            func takeSlotValue(_ slot: UnsafeMutablePointer<JSValue>) -> JSValue {
                if slot.isPlain {
                    let value = slot.pointee
                    slot.setUndefined()
                    return value
                }
                return slot.take()
            }

            do {
                var elementIndex = state.index
                outer: while true {
                    if anyTakeExhausted { break outer }
                    try step()
                    let isPlain = array.isPlainArray
                    let len = isPlain ? array.arrayLength : Int(try lengthOfArrayLike(array))
                    guard elementIndex < len else { break }
                    var value: JSValue
                    if isPlain, elementIndex < array.elements.count {
                        value = array.elements[elementIndex]
                    } else {
                        value = try readElement(of: array, Double(elementIndex))
                    }
                    elementIndex &+= 1
                    state.index = elementIndex

                    var stageIdx = 0
                    while stageIdx < stageCount {
                        switch stages[stageIdx].op {
                        case .map:
                            let fn = stages[stageIdx].fn.unsafelyUnwrapped
                            let codeRef = stages[stageIdx].codeRef.unsafelyUnwrapped
                            let codeWords = stages[stageIdx].codeWords.unsafelyUnwrapped
                            let closureRaw = stages[stageIdx].closureRaw.unsafelyUnwrapped
                            let used =
                                stages[stageIdx].takesAll ? 2 : min(2, stages[stageIdx].paramCount)
                            if used > 0 { storePlainOrAny(arguments, value) }
                            if used > 1 {
                                if (arguments + 1).isPlain {
                                    (arguments + 1).setNumber(stages[stageIdx].counter)
                                } else {
                                    (arguments + 1).store(.number(stages[stageIdx].counter))
                                }
                            }
                            stages[stageIdx].counter += 1
                            try invokeStage(
                                fn,
                                codeRef,
                                codeWords,
                                closureRaw,
                                stages[stageIdx].calleeStrict,
                                stages[stageIdx].entrySteps,
                                used,
                                stages[stageIdx].registerCount
                            )
                            value = takeSlotValue(resultSlot)
                        case .filter:
                            let fn = stages[stageIdx].fn.unsafelyUnwrapped
                            let codeRef = stages[stageIdx].codeRef.unsafelyUnwrapped
                            let codeWords = stages[stageIdx].codeWords.unsafelyUnwrapped
                            let closureRaw = stages[stageIdx].closureRaw.unsafelyUnwrapped
                            let used =
                                stages[stageIdx].takesAll ? 2 : min(2, stages[stageIdx].paramCount)
                            if used > 0 { storePlainOrAny(arguments, value) }
                            if used > 1 {
                                if (arguments + 1).isPlain {
                                    (arguments + 1).setNumber(stages[stageIdx].counter)
                                } else {
                                    (arguments + 1).store(.number(stages[stageIdx].counter))
                                }
                            }
                            stages[stageIdx].counter += 1
                            try invokeStage(
                                fn,
                                codeRef,
                                codeWords,
                                closureRaw,
                                stages[stageIdx].calleeStrict,
                                stages[stageIdx].entrySteps,
                                used,
                                stages[stageIdx].registerCount
                            )
                            let accepted =
                                resultSlot.plainTruth ?? JSInterpreter.toBoolean(resultSlot.pointee)
                            if !resultSlot.isPlain { resultSlot.end() }
                            if !accepted { continue outer }
                        case .drop:
                            if stages[stageIdx].limit > 0 {
                                stages[stageIdx].limit -= 1
                                continue outer
                            }
                        case .take:
                            if stages[stageIdx].limit <= 0 {
                                break outer
                            }
                            stages[stageIdx].limit -= 1
                            if stages[stageIdx].limit <= 0 { anyTakeExhausted = true }
                        }
                        stageIdx &+= 1
                    }

                    if !hasAccumulator {
                        accumulator = value
                        hasAccumulator = true
                    } else {
                        let used = reduceCB.takesAll ? 3 : min(3, reduceCB.paramCount)
                        let currentAcc = accumulator
                        accumulator = .undefined
                        if used > 0 { storePlainOrAny(arguments, currentAcc) }
                        if used > 1 { storePlainOrAny(arguments + 1, value) }
                        if used > 2 {
                            if (arguments + 2).isPlain {
                                (arguments + 2).setNumber(reduceCounter)
                            } else {
                                (arguments + 2).store(.number(reduceCounter))
                            }
                        }
                        reduceCounter += 1
                        try invokeStage(
                            reduceCB.fn,
                            reduceCB.codeRef,
                            reduceCB.codeWords,
                            reduceCB.closureRaw,
                            reduceCB.calleeStrict,
                            reduceCB.entrySteps,
                            used,
                            reduceCB.registerCount
                        )
                        accumulator = takeSlotValue(resultSlot)
                    }
                }
            } catch {
                completeAll()
                throw error
            }

            completeAll()
            guard hasAccumulator else {
                throw JSError.type("reduce of an empty iterator with no initial value")
            }
            return accumulator
        }
    }

    private func installIteratorConsumers(_ prototype: JSObject) {
        /// Calls the function argument for each value until `body` returns a result.
        func consumer(
            _ name: String,
            exhausted: JSValue,
            stopsOnFirst: Bool,
            _ truth: @escaping (_ value: JSValue, _ accepted: Bool) -> JSValue?
        ) {
            method(prototype, name, 1) { interpreter, this, arguments, _ in
                let (record, callback) = try interpreter.iterated(this, name) {
                    try interpreter.requireCallable(arguments.at(0), "Iterator.prototype.\(name)")
                }
                var counter = 0.0
                var earlyOutcome: JSValue?
                try interpreter.withCallbackSession(callback, this: .undefined, maxArguments: 2) {
                    session in
                    while let value = try interpreter.helperStep(record) {
                        let accepted = try interpreter.closingOnThrow(record) {
                            let resultSlot = try session.invoke(2) { args, used in
                                if used > 0 { args.initialize(to: value) }
                                if used > 1 { (args + 1).setNumber(counter) }
                            }
                            let flag =
                                resultSlot.plainTruth ?? JSInterpreter.toBoolean(resultSlot.pointee)
                            if !resultSlot.isPlain { resultSlot.end() }
                            return flag
                        }
                        if stopsOnFirst, let outcome = truth(value, accepted) {
                            try interpreter.iteratorClose(record)
                            earlyOutcome = outcome
                            return
                        }
                        counter += 1
                    }
                }
                return earlyOutcome ?? exhausted
            }
        }
        consumer("forEach", exhausted: .undefined, stopsOnFirst: false) { _, _ in nil }
        consumer("some", exhausted: .boolean(false), stopsOnFirst: true) { _, accepted in
            accepted ? .boolean(true) : nil
        }
        consumer("every", exhausted: .boolean(true), stopsOnFirst: true) { _, accepted in
            accepted ? nil : .boolean(false)
        }
        consumer("find", exhausted: .undefined, stopsOnFirst: true) { value, accepted in
            accepted ? value : nil
        }
        method(prototype, "reduce", 1) { interpreter, this, arguments, _ in
            if case .object(let object) = this, object.iteratorHelper != nil,
                let fused = try interpreter.tryFusedReduce(
                    object,
                    callbackValue: arguments.at(0),
                    initialAccumulator: arguments.count > 1 ? arguments[1] : nil
                )
            {
                return fused
            }
            let (record, callback) = try interpreter.iterated(this, "reduce") {
                try interpreter.requireCallable(arguments.at(0), "Iterator.prototype.reduce")
            }
            var counter = 0.0
            var accumulator: JSValue
            if arguments.count > 1 {
                accumulator = arguments[1]
            } else {
                guard let first = try interpreter.helperStep(record) else {
                    throw JSError.type("reduce of an empty iterator with no initial value")
                }
                accumulator = first
                counter = 1
            }
            try interpreter.withCallbackSession(callback, this: .undefined, maxArguments: 3) { session in
                while let value = try interpreter.helperStep(record) {
                    let currentAcc = accumulator
                    accumulator = .undefined
                    accumulator = try interpreter.closingOnThrow(record) {
                        let resultSlot = try session.invoke(3) { args, used in
                            if used > 0 { args.initialize(to: currentAcc) }
                            if used > 1 { (args + 1).initialize(to: value) }
                            if used > 2 { (args + 2).setNumber(counter) }
                        }
                        return resultSlot.take()
                    }
                    counter += 1
                }
            }
            return accumulator
        }
        method(prototype, "toArray", 0) { interpreter, this, _, _ in
            let record = try interpreter.iteratorDirect(
                try interpreter.requireObject(this, "Iterator.prototype.toArray")
            )
            var values: [JSValue] = []
            while let value = try interpreter.helperStep(record) { values.append(value) }
            return .object(interpreter.makeArray(values))
        }
        method(prototype, "includes", 1) { interpreter, this, arguments, _ in
            let (record, skipped) = try interpreter.iterated(this, "includes") {
                if case .undefined = arguments.at(1) { return 0.0 }
                guard case .number(let count) = arguments.at(1), !count.isNaN,
                    count == count.rounded(.towardZero)
                else { throw JSError.type("skippedElements must be an integer or infinite") }
                guard count >= 0, !count.isFinite || count <= Self.maximumSafeInteger else {
                    throw JSError.range("skippedElements must not be negative")
                }
                return count
            }
            var remaining = skipped
            while let value = try interpreter.helperStep(record) {
                if remaining > 0 {
                    remaining -= 1
                } else if JSInterpreter.sameValueZero(value, arguments.at(0)) {
                    try interpreter.iteratorClose(record)
                    return .boolean(true)
                }
            }
            return .boolean(false)
        }
        method(prototype, "join", 1) { interpreter, this, arguments, _ in
            let (record, separator) = try interpreter.iterated(this, "join") {
                if case .undefined = arguments.at(0) { return JSString(",") }
                return try interpreter.toJSString(arguments.at(0))
            }
            var parts: [JSString] = []
            var size = 0
            while let value = try interpreter.helperStep(record) {
                try interpreter.closingOnThrow(record) {
                    let part =
                        JSInterpreter.isNullish(value) ? JSString("") : try interpreter.toJSString(value)
                    size += part.byteCount + (parts.isEmpty ? 0 : separator.byteCount)
                    guard size <= Self.maximumMaterializedBytes else {
                        throw JSError.range("invalid string length")
                    }
                    parts.append(part)
                }
            }
            return JSTextBuffer.build { result in
                for (index, part) in parts.enumerated() {
                    if index > 0 { result.append(contentsOf: separator) }
                    result.append(contentsOf: part)
                }
                return .string(result.string)
            }
        }
    }
}
