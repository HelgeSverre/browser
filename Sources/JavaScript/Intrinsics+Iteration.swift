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
    /// The UTF-16 code units of an iterated string.
    var units: [UInt16]?
    var index = 0
    let kind: Kind
    /// The iterated Map or Set. Cleared once the iterator is exhausted.
    var collection: JSCollection?
    var isCollection = false
    var isSetIteration = false

    init(target: JSObject?, units: [UInt16]? = nil, kind: Kind) {
        self.target = target
        self.units = units
        self.kind = kind
    }
}

extension JSInterpreter {
    func iteratorResult(_ value: JSValue, done: Bool) -> JSValue {
        let slotClass = JSSlotBuffer.sizeClass(for: 2)
        let slots = JSSlotBuffer.allocate(slotClass)
        slots.initialize(to: value)
        (slots + 1).initialize(to: .boolean(done))
        return .object(makeObject(shape: realm.shapes.iteratorResult, slots, slotClass))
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
            guard case .object(let object) = this, let state = object.iteration, state.units == nil,
                !state.isCollection
            else {
                throw JSError.type("next requires an Array Iterator")
            }
            guard let target = state.target else { return interpreter.iteratorResult(.undefined, done: true) }
            let index = state.index
            let length: Double
            if let view = target.typedArray {
                try view.requireInBounds()
                length = Double(view.length)
            } else {
                length = try interpreter.lengthOfArrayLike(target)
            }
            guard Double(index) < length else {
                state.target = nil
                return interpreter.iteratorResult(.undefined, done: true)
            }
            state.index = index + 1
            switch state.kind {
            case .keys: return interpreter.iteratorResult(.number(Double(index)), done: false)
            case .values:
                return interpreter.iteratorResult(
                    try interpreter.readElement(of: target, Double(index)),
                    done: false
                )
            case .entries:
                let entry = interpreter.makeArray([
                    .number(Double(index)), try interpreter.readElement(of: target, Double(index)),
                ])
                return interpreter.iteratorResult(.object(entry), done: false)
            }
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
        typedArrayPrototype.defineOwn("values", .hidden(.object(typedValues)))
        symbolMethod(typedArrayPrototype, symbols.iterator, typedValues)

        let stringIteratorPrototype = makeObject(prototype: iteratorPrototype)
        method(stringIteratorPrototype, "next", 0) { interpreter, this, _, _ in
            guard case .object(let object) = this, let state = object.iteration, let units = state.units
            else { throw JSError.type("next requires a String Iterator") }
            guard state.index < units.count else {
                return interpreter.iteratorResult(.undefined, done: true)
            }
            var length = 1
            if UTF16.isLeadSurrogate(units[state.index]), state.index + 1 < units.count,
                UTF16.isTrailSurrogate(units[state.index + 1])
            {
                length = 2
            }
            let text = JSString(utf16: units[state.index..<state.index + length])
            state.index += length
            return interpreter.iteratorResult(.string(text), done: false)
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
                    units: try interpreter.toJSString(this).utf16,
                    kind: .values
                )
                return .object(iterator)
            }
        )
    }
}
