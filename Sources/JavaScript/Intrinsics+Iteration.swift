import Foundation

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
    let text: JSString?
    var index = 0
    let kind: Kind
    /// The iterated Map or Set. Cleared once the iterator is exhausted.
    var collection: JSCollection?
    var isCollection = false
    var isSetIteration = false

    init(target: JSObject?, text: JSString? = nil, kind: Kind) {
        self.target = target
        self.text = text
        self.kind = kind
    }
}

extension JSInterpreter {
    func iteratorResult(_ value: JSValue, done: Bool) -> JSValue {
        let slotClass = JSSlotBuffer.sizeClass(for: 2)
        let slots = JSSlotBuffer.allocate(slotClass)
        slots.initialize(to: value)
        (slots + 1).initialize(to: .boolean(done))
        let shape = realm.shapes.iteratorResult
        if let pooled = realm.takeOrdinaryObject(
            prototype: objectPrototype,
            shape: shape,
            slots: slots,
            slotClass: slotClass
        ) {
            realm.add(pooled)
            return .object(pooled)
        }
        let object = JSObject(prototype: objectPrototype, shape: shape, slots, slotClass)
        realm.add(object)
        return .object(object)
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
        switch object.builtinSlots {
        case .collection(let collection):
            return nextEntry(of: collection, collection.isSet ? .values : .entries, at: &index)
        case .typedArray(let view):
            try view.requireInBounds()
            guard index < view.length else { return nil }
            index += 1
            return try readElement(of: object, Double(index - 1))
        default: return nil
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

    /// The next value of the iterator of an array or a collection, or nil at the end.
    func nextValue(of state: JSIterationState) throws -> JSValue? {
        if state.isCollection {
            guard let collection = state.collection else { return nil }
            let value = nextEntry(of: collection, state.kind, at: &state.index)
            if value == nil { state.collection = nil }
            return value
        }
        guard let target = state.target else { return nil }
        let index = state.index
        let length: Double
        if let view = target.typedArray {
            try view.requireInBounds()
            length = Double(view.length)
        } else {
            length = try lengthOfArrayLike(target)
        }
        guard Double(index) < length else {
            state.target = nil
            return nil
        }
        state.index = index + 1
        if state.kind == .keys { return .number(Double(index)) }
        let isDense = target.hasDenseElements(upTo: Double(index + 1))
        let value = isDense ? target.elements[index] : try readElement(of: target, Double(index))
        if state.kind == .values { return value }
        return .object(makeArray(count: 2) { $0 == 0 ? .number(Double(index)) : value })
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
        generatorFunctionPrototype = makeObject(prototype: functionPrototype)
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

        func arrayIterator(_ name: String, _ kind: JSIterationState.Kind, typed: Bool = false) -> JSObject {
            makeBuiltin(name, 0) { interpreter, this, _, _ in
                let target = try interpreter.toObject(this)
                if typed {
                    guard let view = target.typedArray, !view.isOutOfBounds else {
                        throw JSError.type(
                            "TypedArray.prototype.\(name) requires a typed array within its buffer"
                        )
                    }
                }
                let iterator = interpreter.makeObject(prototype: arrayIteratorPrototype)
                iterator.iteration = JSIterationState(target: target, kind: kind)
                return .object(iterator)
            }
        }
        let values = arrayIterator("values", .values)
        arrayValues = values
        arrayPrototype.defineOwn("values", .hidden(.object(values)))
        arrayPrototype.defineOwn("keys", .hidden(.object(arrayIterator("keys", .keys))))
        arrayPrototype.defineOwn("entries", .hidden(.object(arrayIterator("entries", .entries))))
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
