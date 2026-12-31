import Darwin
import Foundation

/// Thread-local free list of `JSIterationState` objects so short-lived array/string/collection
/// iterators (e.g. `arr.values()`, `arr.entries()`) reuse state objects instead of malloc/free.
private final class JSIterationStatePool {
    private static let maxEntries = 16
    private static let key: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key) { raw in
            Unmanaged<JSIterationStatePool>.fromOpaque(raw).release()
        }
        return key
    }()

    private var entries: [JSIterationState] = []

    init() { entries.reserveCapacity(Self.maxEntries) }

    @inline(__always)
    func pop() -> JSIterationState? { entries.popLast() }

    @inline(__always)
    func push(_ state: JSIterationState) {
        guard entries.count < Self.maxEntries else { return }
        entries.append(state)
    }

    @inline(__always)
    static func current() -> JSIterationStatePool {
        if let raw = pthread_getspecific(key) {
            return Unmanaged<JSIterationStatePool>.fromOpaque(raw).takeUnretainedValue()
        }
        let pool = JSIterationStatePool()
        pthread_setspecific(key, Unmanaged.passRetained(pool).toOpaque())
        return pool
    }
}

/// The internal slots of an Array Iterator or String Iterator object.
final class JSIterationState {
    enum Kind {
        case keys
        case values
        case entries
    }

    /// The iterated array-like. Cleared once the iterator is exhausted.
    var target: JSObject?
    /// An iterated string.
    var text: JSString?
    var index = 0
    var kind: Kind
    /// The iterated Map or Set. Cleared once the iterator is exhausted.
    var collection: JSCollection?
    var isCollection = false
    var isSetIteration = false

    init(target: JSObject?, text: JSString? = nil, kind: Kind) {
        self.target = target
        self.text = text
        self.kind = kind
    }

    @inline(__always)
    static func take(target: JSObject?, text: JSString? = nil, kind: Kind) -> JSIterationState {
        if let reused = JSIterationStatePool.current().pop() {
            reused.target = target
            reused.text = text
            reused.index = 0
            reused.kind = kind
            reused.collection = nil
            reused.isCollection = false
            reused.isSetIteration = false
            return reused
        }
        return JSIterationState(target: target, text: text, kind: kind)
    }

    @inline(__always)
    static func recycle(_ state: consuming JSIterationState) {
        state.target = nil
        state.text = nil
        state.index = 0
        state.collection = nil
        state.isCollection = false
        state.isSetIteration = false
        JSIterationStatePool.current().push(state)
    }
}

/// Direct-call bodies for `Array.prototype.{values,keys,entries}` avoiding slow builtin dispatch
/// and reusing pooled ordinary objects and `JSIterationState` instances.
private enum JSArrayIteratorDirect {
    @inline(__always)
    private static func make(
        _ kind: JSIterationState.Kind,
        _ arguments: UnsafeRawPointer,
        _ result: UnsafeMutableRawPointer,
        _ interpreter: UnsafeRawPointer
    ) -> Bool {
        let receiver = arguments.assumingMemoryBound(to: JSValue.self) - 1
        guard receiver.isObject else { return false }
        let target = receiver.knownObject.takeUnretainedValue()
        return Unmanaged<JSInterpreter>.fromOpaque(interpreter)._withUnsafeGuaranteedRef { interpreter in
            let proto = interpreter.arrayIteratorPrototypeObject
            let iterator: JSObject
            if let pooled = interpreter.realm.takeOrdinaryObject(
                prototype: proto,
                shape: interpreter.realm.shapes.root(.ordinary)
            ) {
                interpreter.realm.add(pooled)
                iterator = pooled
            } else {
                iterator = interpreter.makeObject(prototype: proto)
            }
            iterator.iteration = JSIterationState.take(target: target, kind: kind)
            return JSDirect.store(.object(iterator), in: result)
        }
    }

    static let values: JSDirectBody = { arguments, _, result, interpreter in
        make(.values, arguments, result, interpreter)
    }
    static let keys: JSDirectBody = { arguments, _, result, interpreter in
        make(.keys, arguments, result, interpreter)
    }
    static let entries: JSDirectBody = { arguments, _, result, interpreter in
        make(.entries, arguments, result, interpreter)
    }
}

extension JSInterpreter {
    func iteratorResult(_ value: JSValue, done: Bool) -> JSValue {
        let slotClass = JSSlotBuffer.sizeClass(for: 2)
        let shape = realm.shapes.iteratorResult
        if let (ref, slots) = realm.takeOrdinaryObjectWithSlotsUnmanaged(
            prototype: objectPrototype,
            shape: shape,
            slotClass: slotClass
        ) {
            slots.initialize(to: value)
            (slots + 1).initialize(to: .boolean(done))
            let hasObjects: Bool
            if case .object = value { hasObjects = true } else { hasObjects = false }
            realm.addPooledOrdinary(ref, hasObjects: hasObjects)
            return .object(ref.takeRetainedValue())
        }
        let slots = JSSlotBuffer.allocate(slotClass)
        slots.initialize(to: value)
        (slots + 1).initialize(to: .boolean(done))
        let object = JSObject(prototype: objectPrototype, shape: shape, slots, slotClass)
        realm.add(object)
        return .object(object)
    }

    /// Writes `{ value, done }` directly into `target`, recycling any uniquely-owned previous
    /// iterator result in `target` before popping from the realm's slot pool.
    @inline(__always)
    func storeIteratorResult(
        _ value: JSValue,
        done: Bool,
        into target: UnsafeMutablePointer<JSValue>
    ) {
        if !target.isPlain { target.end() }
        let slotClass = JSSlotBuffer.sizeClass(for: 2)
        let shape = realm.shapes.iteratorResult
        if let (ref, slots) = realm.takeOrdinaryObjectWithSlotsUnmanaged(
            prototype: objectPrototype,
            shape: shape,
            slotClass: slotClass
        ) {
            slots.initialize(to: value)
            (slots + 1).initialize(to: .boolean(done))
            let hasObjects: Bool
            if case .object = value { hasObjects = true } else { hasObjects = false }
            realm.addPooledOrdinary(ref, hasObjects: hasObjects)
            target.initialize(to: .object(ref.takeRetainedValue()))
            return
        }
        let slots = JSSlotBuffer.allocate(slotClass)
        slots.initialize(to: value)
        (slots + 1).initialize(to: .boolean(done))
        let object = JSObject(prototype: objectPrototype, shape: shape, slots, slotClass)
        realm.add(object)
        target.initialize(to: .object(object))
    }

    /// Whether iterating an object with this method takes its values in order, and nothing that a script
    /// can see.
    func iteratesDirectly(_ object: JSObject, with method: JSObject) -> Bool {
        if case .typedArray(let view) = object.builtinSlots {
            return method === typedArrayValues && !view.isOutOfBounds && originalArrayIteratorNext != nil
        }
        return iteratesCollection(object, with: method)
    }

    /// `%ArrayIteratorPrototype%.next`, unless a script has replaced it.
    var originalArrayIteratorNext: JSObject? {
        guard
            case .object(let next)? = data(
                of: arrayIteratorPrototypeObject,
                .string("next"),
                &executionState.pointee.arrayIteratorNext
            ), next === initialArrayIteratorNext
        else { return nil }
        return next
    }

    /// The next value of a typed array or a collection that stands for its iterator, or nil at the end.
    func nextValue(ofBuiltin object: JSObject, at index: inout Int) throws -> JSValue? {
        switch try nextStep(ofBuiltin: object, at: &index, reusing: nil) {
        case .done: return nil
        case .value(let value): return value
        case .reused: preconditionFailure("unused reuse")
        }
    }

    /// The next step of a typed array or collection standing for its iterator, reusing `reuse` when
    /// it is a uniquely owned pristine 2-element array for Map entries.
    @inline(__always)
    func nextStep(
        ofBuiltin object: JSObject,
        at index: inout Int,
        reusing reuse: UnsafeMutablePointer<JSValue>?
    ) throws -> JSIterationStep {
        switch object.builtinSlots {
        case .collection(let collection):
            return nextEntryStep(
                of: collection,
                collection.isSet ? .values : .entries,
                at: &index,
                reusing: reuse
            )
        case .typedArray(let view):
            try view.requireInBounds()
            guard index < view.length else { return .done }
            index += 1
            return .value(try readElement(of: object, Double(index - 1)))
        default: return .done
        }
    }

    /// Whether calling `next` on the iterator with this state does what `nextValue(of:)` does.
    @inline(__always)
    func isOriginalNext(_ next: JSValue, of state: JSIterationState) -> Bool {
        guard case .object(let next) = next else { return false }
        if state.isCollection {
            return next
                === (state.isSetIteration ? collectionIntrinsics.set?.next : collectionIntrinsics.map?.next)
        }
        return state.text == nil && next === initialArrayIteratorNext
    }

    /// Returns the uniquely owned, pristine 2-element array currently held in `reuse`, if safe to
    /// overwrite in place for an `.entries` loop step.
    @inline(__always)
    func reusableEntryTuple(_ reuse: UnsafeMutablePointer<JSValue>?) -> JSObject? {
        guard let reuse, reuse.isObject else { return nil }
        let ref = reuse.knownObject
        guard ref.isOnlyReference else { return nil }
        return ref._withUnsafeGuaranteedRef { object in
            guard object.kind == .array, !object.isProxy, !object.isWeakKey,
                !object.hasStoredNames, object.lengthWritable, object.extensible,
                object.prototypeRef?.toOpaque() == Unmanaged.passUnretained(arrayPrototype).toOpaque(),
                object.shape.isEmptyRoot,
                object.elements.isComplete, object.elements.count == 2,
                object.arrayLength == 2
            else { return nil }
            return object
        }
    }

    /// Overwrites a uniquely owned 2-element tuple array in place.
    @inline(__always)
    func fillEntryTuple(_ tuple: JSObject, _ first: JSValue, _ second: JSValue) {
        let buffer = tuple.elements.mutableBuffer
        let storage = buffer.baseAddress.unsafelyUnwrapped
        let firstPlain: Bool
        switch first {
        case .number, .boolean, .undefined, .null: firstPlain = true
        default: firstPlain = false
        }
        let secondPlain: Bool
        switch second {
        case .number, .boolean, .undefined, .null: secondPlain = true
        default: secondPlain = false
        }
        if firstPlain, storage.isPlain {
            storage.initialize(to: first)
        } else {
            storage.store(first)
        }
        if secondPlain, (storage + 1).isPlain {
            (storage + 1).initialize(to: second)
        } else {
            (storage + 1).store(second)
        }
        if !firstPlain || !secondPlain {
            tuple.noteStored(UnsafeBufferPointer(start: storage, count: 2))
        }
    }

    /// Outcome of stepping an iterator in a loop where the previous entry tuple may be reused.
    enum JSIterationStep {
        case done
        case value(JSValue)
        case reused
    }

    /// The next value of the iterator of an array or a collection, or nil at the end.
    @inline(__always)
    func nextValue(of state: JSIterationState) throws -> JSValue? {
        switch try nextStep(of: state, reusing: nil) {
        case .done: return nil
        case .value(let value): return value
        case .reused: preconditionFailure("unused reuse")
        }
    }

    /// The next step of an array or collection iterator, reusing `reuse` when it is an unshared
    /// pristine 2-element array for `.entries` iteration.
    @inline(__always)
    func nextStep(of state: JSIterationState, reusing reuse: UnsafeMutablePointer<JSValue>?) throws
        -> JSIterationStep
    {
        if state.isCollection {
            guard let collection = state.collection else { return .done }
            let step = nextEntryStep(of: collection, state.kind, at: &state.index, reusing: reuse)
            if case .done = step { state.collection = nil }
            return step
        }
        guard let target = state.target else { return .done }
        let index = state.index
        if target.isPlainArray {
            let length = target.elements.count
            guard index < target.arrayLength else {
                state.target = nil
                return .done
            }
            state.index = index &+ 1
            if state.kind == .keys { return .value(.number(Double(index))) }
            let value = index < length ? target.elements[index] : try readElement(of: target, Double(index))
            if state.kind == .values { return .value(value) }
            if index < length, let tuple = reusableEntryTuple(reuse) {
                fillEntryTuple(tuple, .number(Double(index)), value)
                return .reused
            }
            return .value(.object(makeArray(count: 2) { $0 == 0 ? .number(Double(index)) : value }))
        }
        let length: Double
        if let view = target.typedArray {
            try view.requireInBounds()
            length = Double(view.length)
        } else {
            length = try lengthOfArrayLike(target)
        }
        guard Double(index) < length else {
            state.target = nil
            return .done
        }
        state.index = index + 1
        if state.kind == .keys { return .value(.number(Double(index))) }
        let isDense = target.hasDenseElements(upTo: Double(index + 1))
        let value = isDense ? target.elements[index] : try readElement(of: target, Double(index))
        if state.kind == .values { return .value(value) }
        if isDense, let tuple = reusableEntryTuple(reuse) {
            fillEntryTuple(tuple, .number(Double(index)), value)
            return .reused
        }
        return .value(.object(makeArray(count: 2) { $0 == 0 ? .number(Double(index)) : value }))
    }

    /// Calls `body` with each value of an iterable, and closes the iterator if it throws something that a
    /// script could catch.
    func forEachValue(
        of iterable: JSValue,
        method: JSValue? = nil,
        _ body: (JSValue) throws -> Void
    ) throws {
        try withUnsafeTemporaryAllocation(of: JSValue.self, capacity: 2) { buffer in
            let registers = buffer.baseAddress.unsafelyUnwrapped
            registers.initialize(repeating: .undefined, count: 2)
            defer { registers.deinitialize(count: 2) }
            try beginIteration(of: iterable, method: method, registers)
            while let value = try nextValue(of: registers) {
                do {
                    try body(value)
                } catch {
                    if catchValue(for: error) != nil { try closeIteration(registers, afterThrow: true) }
                    throw error
                }
            }
        }
    }

    private func symbolMethod(_ object: JSObject, _ symbol: JSSymbol, _ function: JSObject) {
        object.defineOwn(.symbol(symbol), .hidden(.object(function)))
    }

    private func installGenerator(
        _ generatorPrototype: JSObject,
        function generatorFunctionPrototype: JSObject,
        isAsync: Bool
    ) {
        generatorFunctionPrototype.defineOwn(
            "prototype",
            JSProperty(slot: .data(.object(generatorPrototype)), writable: false, enumerable: false)
        )
        generatorPrototype.defineOwn(
            "constructor",
            JSProperty(slot: .data(.object(generatorFunctionPrototype)), writable: false, enumerable: false)
        )
        defineTag(generatorFunctionPrototype, isAsync ? "AsyncGeneratorFunction" : "GeneratorFunction")
        defineTag(generatorPrototype, isAsync ? "AsyncGenerator" : "Generator")
        let next = method(generatorPrototype, "next", 1) { interpreter, this, arguments, _ in
            try interpreter.resumeGenerator(this, kind: .next, arguments: arguments, isAsync: isAsync)
        }
        let end = method(generatorPrototype, "return", 1) { interpreter, this, arguments, _ in
            try interpreter.resumeGenerator(this, kind: .return, arguments: arguments, isAsync: isAsync)
        }
        let fail = method(generatorPrototype, "throw", 1) { interpreter, this, arguments, _ in
            try interpreter.resumeGenerator(this, kind: .throw, arguments: arguments, isAsync: isAsync)
        }
        if isAsync { return }
        next.forwarding = .resume
        end.forwarding = .resumeWithReturn
        fail.forwarding = .resumeWithThrow
    }

    func installIteration() {
        iteratorPrototype = makeObject()
        let identity = makeBuiltin("[Symbol.iterator]", 0) { _, this, _, _ in this }
        symbolMethod(iteratorPrototype, symbols.iterator, identity)
        iteratorIdentity = identity
        symbolMethod(
            iteratorPrototype,
            symbols.dispose,
            makeBuiltin("[Symbol.dispose]", 0) { interpreter, this, _, _ in
                let method = try interpreter.getValue(this, "return")
                if !Self.isNullish(method) { _ = try interpreter.call(method, this: this, []) }
                return .undefined
            }
        )

        let generatorPrototype = makeObject(prototype: iteratorPrototype)
        generatorPrototypeObject = generatorPrototype
        installGenerator(generatorPrototype, function: generatorFunctionPrototype, isAsync: false)
        symbolMethod(
            asyncIteratorPrototype,
            symbols.asyncIterator,
            makeBuiltin("[Symbol.asyncIterator]", 0) { _, this, _, _ in this }
        )
        symbolMethod(
            asyncIteratorPrototype,
            symbols.asyncDispose,
            makeBuiltin("[Symbol.asyncDispose]", 0) { interpreter, this, _, _ in
                let capability = interpreter.newPromiseCapability()
                do {
                    let method = try interpreter.getValue(this, "return")
                    if Self.isNullish(method) {
                        try interpreter.fulfillPromise(capability.promise, value: .undefined)
                    } else {
                        let result = try interpreter.call(method, this: this, [])
                        let unwrap = interpreter.makeBuiltin("", 1) { _, _, _, _ in .undefined }
                        try interpreter.performPromiseThen(
                            interpreter.promiseResolve(result),
                            onFulfilled: .object(unwrap),
                            onRejected: .undefined,
                            capability: capability
                        )
                    }
                } catch {
                    guard let reason = interpreter.catchValue(for: error) else { throw error }
                    try interpreter.rejectPromise(capability.promise, reason: reason)
                }
                return .object(capability.promise)
            }
        )
        installGenerator(
            asyncGeneratorPrototypeObject,
            function: asyncGeneratorFunctionPrototype,
            isAsync: true
        )

        let arrayIteratorPrototype = makeObject(prototype: iteratorPrototype)
        arrayIteratorPrototypeObject = arrayIteratorPrototype
        method(arrayIteratorPrototype, "next", 0) { interpreter, this, _, _ in
            guard case .object(let object) = this, let state = object.iteration, state.text == nil,
                !state.isCollection
            else {
                throw JSError.type("next requires an Array Iterator")
            }
            let value = try interpreter.nextValue(of: state)
            return interpreter.iteratorResult(value ?? .undefined, done: value == nil)
        }
        defineTag(arrayIteratorPrototype, "Array Iterator")

        func arrayIterator(
            _ name: String,
            _ kind: JSIterationState.Kind,
            typed: Bool = false,
            direct: JSDirectBody? = nil
        ) -> JSObject {
            let fn = makeBuiltin(name, 0) { interpreter, this, _, _ in
                let target = try interpreter.toObject(this)
                if typed {
                    guard let view = target.typedArray, !view.isOutOfBounds else {
                        throw JSError.type(
                            "TypedArray.prototype.\(name) requires a typed array within its buffer"
                        )
                    }
                }
                let iterator: JSObject
                if let pooled = interpreter.realm.takeOrdinaryObject(
                    prototype: arrayIteratorPrototype,
                    shape: interpreter.realm.shapes.root(.ordinary)
                ) {
                    interpreter.realm.add(pooled)
                    iterator = pooled
                } else {
                    iterator = interpreter.makeObject(prototype: arrayIteratorPrototype)
                }
                iterator.iteration = JSIterationState.take(target: target, kind: kind)
                return .object(iterator)
            }
            if let direct { fn.native?.direct = direct }
            return fn
        }
        let values = arrayIterator("values", .values, direct: JSArrayIteratorDirect.values)
        arrayValues = values
        arrayPrototype.defineOwn("values", .hidden(.object(values)))
        arrayPrototype.defineOwn(
            "keys",
            .hidden(.object(arrayIterator("keys", .keys, direct: JSArrayIteratorDirect.keys)))
        )
        arrayPrototype.defineOwn(
            "entries",
            .hidden(.object(arrayIterator("entries", .entries, direct: JSArrayIteratorDirect.entries)))
        )
        symbolMethod(arrayPrototype, symbols.iterator, values)

        let typedValues = arrayIterator("values", .values, typed: true)
        typedArrayValues = typedValues
        typedArrayPrototype.defineOwn("values", .hidden(.object(typedValues)))
        symbolMethod(typedArrayPrototype, symbols.iterator, typedValues)

        let stringIteratorPrototype = makeObject(prototype: iteratorPrototype)
        method(stringIteratorPrototype, "next", 0) { interpreter, this, _, _ in
            guard case .object(let object) = this, let state = object.iteration, let text = state.text
            else { throw JSError.type("next requires a String Iterator") }
            guard let character = text.character(startingAt: &state.index) else {
                return interpreter.iteratorResult(.undefined, done: true)
            }
            return interpreter.iteratorResult(.string(character), done: false)
        }
        defineTag(stringIteratorPrototype, "String Iterator")
        symbolMethod(
            stringPrototype,
            symbols.iterator,
            makeBuiltin("[Symbol.iterator]", 0) { interpreter, this, _, _ in
                if JSInterpreter.isNullish(this) {
                    throw JSError.type("String.prototype[Symbol.iterator] requires a value")
                }
                let iterator = interpreter.makeObject(prototype: stringIteratorPrototype)
                iterator.iteration = JSIterationState(
                    target: nil,
                    text: try interpreter.toJSString(this),
                    kind: .values
                )
                return .object(iterator)
            }
        )
        stringIteration.install(stringPrototype, stringIteratorPrototype)
    }
}
