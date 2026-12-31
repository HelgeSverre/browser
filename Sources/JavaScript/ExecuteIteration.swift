/// The instructions for `for…of`, `for…in` and patterns, as far as `JSInterpreter.execute` leaves them
/// to other functions.
///
/// An iteration is two registers. They hold the iterator and its `next` method. For an array that
/// nothing can see being iterated they hold the array and the index of its next element instead, and no
/// iterator object exists. The same goes for a string and the index of its next code unit. The index is
/// in the bits of a number, not its value, which no script reads. A `Map`, a `Set` or a typed array can
/// stand for its iterator in the same way.
/// The first register is `undefined` once the iteration has ended or failed, and then nothing closes it.
extension JSInterpreter {
    @inline(never)
    func getIterator(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let source = register(2, frame, pc)
        if source.isObject {
            let state = executionState
            let isPristine = source.knownObject._withUnsafeGuaranteedRef { array -> Bool in
                guard array.kind == .array, !array.isProxy, !array.hasStoredSymbols,
                    array.prototypeRef?.toOpaque() == Unmanaged.passUnretained(arrayPrototype).toOpaque(),
                    let arrayValues,
                    let initialArrayIteratorNext,
                    let methodPtr = arrayPrototype.valuePointer(at: state.pointee.arrayIterator),
                    methodPtr.isObject,
                    methodPtr.knownObject.toOpaque() == Unmanaged.passUnretained(arrayValues).toOpaque(),
                    let nextPtr = arrayIteratorPrototypeObject.valuePointer(
                        at: state.pointee.arrayIteratorNext
                    ),
                    nextPtr.isObject,
                    nextPtr.knownObject.toOpaque()
                        == Unmanaged.passUnretained(initialArrayIteratorNext).toOpaque()
                else { return false }
                return true
            }
            if isPristine {
                let target = register(1, frame, pc)
                (target + 1).store(.number(Double(bitPattern: 0)))
                target.store(source.pointee)
                return
            }
        }
        try beginIteration(of: source.pointee, register(1, frame, pc))
    }

    /// Starts an iteration of any value, with the method that its iterator comes from if that is known.
    func beginIteration(
        of source: JSValue,
        method: JSValue? = nil,
        _ registers: UnsafeMutablePointer<JSValue>
    ) throws {
        if let array = pristineArray(source, reading: 0) {
            (registers + 1).store(.number(Double(bitPattern: 0)))
            return registers.store(.object(array))
        }
        if case .string = source, stringIteration.isIntact {
            (registers + 1).store(.number(Double(bitPattern: 0)))
            return registers.store(source)
        }
        if method == nil, case .object(let generator) = source, let next = plainNext(of: generator) {
            (registers + 1).store(next)
            return registers.store(source)
        }
        if JSInterpreter.isNullish(source) { throw JSError.type("\(source.description) is not iterable") }
        let method = try method ?? getValue(source, .symbol(symbols.iterator))
        if case .object(let object) = source, case .object(let method) = method, object.builtinSlots != nil,
            iteratesDirectly(object, with: method)
        {
            (registers + 1).store(.number(Double(bitPattern: 0)))
            return registers.store(source)
        }
        let (iterator, next) = try openIterator(source, method: method)
        // A number here stands for an array or a string. A call of either one throws the same error.
        if case .number = next { (registers + 1).store(.undefined) } else { (registers + 1).store(next) }
        registers.store(.object(iterator))
    }

    /// The next value of an iteration, or nil if there is none. Then, and after an error, it has ended.
    @inline(__always)
    func nextValue(of registers: UnsafeMutablePointer<JSValue>) throws -> JSValue? {
        switch try nextStep(of: registers, reusing: nil) {
        case .done: return nil
        case .value(let value): return value
        case .reused: preconditionFailure("unused reuse")
        }
    }

    /// The next step of an iteration, optionally reusing a uniquely owned 2-element entry tuple.
    func nextStep(
        of registers: UnsafeMutablePointer<JSValue>,
        reusing reuse: UnsafeMutablePointer<JSValue>?
    ) throws -> JSIterationStep {
        guard registers.isObject else {
            guard case .string(let text) = registers.pointee, case .number(let position) = registers[1] else {
                return .done
            }
            guard let value = try nextCharacter(of: text, at: position, registers) else { return .done }
            return .value(value)
        }
        do {
            try step()
            let outcome: JSIterationStep = try registers.knownObject._withUnsafeGuaranteedRef {
                iterator -> JSIterationStep in
                if case .number(let position) = registers[1] {
                    guard iterator.kind == .array else {
                        var index = Int(truncatingIfNeeded: position.bitPattern)
                        let step = try nextStep(ofBuiltin: iterator, at: &index, reusing: reuse)
                        (registers + 1).initialize(to: .number(Double(bitPattern: UInt64(index))))
                        return step
                    }
                    let index = Int(truncatingIfNeeded: position.bitPattern)
                    guard index < iterator.arrayLength else { return .done }
                    (registers + 1).initialize(to: .number(Double(bitPattern: UInt64(index + 1))))
                    if index < iterator.elements.count { return .value(iterator.elements[index]) }
                    // A hole takes what the prototypes have for it.
                    return .value(try get(iterator, String(index)))
                }
                if let coroutine = resumable(iterator, registers + 1) {
                    let (value, outcome) = try resume(coroutine, .next, .undefined)
                    if outcome == .value { return .value(value) }
                    if outcome == .result {
                        return try iteratorStepValue(value).map(JSIterationStep.value) ?? .done
                    }
                    return .done
                }
                if case .iteration(let state) = iterator.builtinSlots,
                    isOriginalNext(registers[1], of: state)
                {
                    return try nextStep(of: state, reusing: reuse)
                }
                if case .regExpIteration(let state) = iterator.builtinSlots,
                    let nextFn = regExpIntrinsics.iteratorNext,
                    (registers + 1).isObject,
                    (registers + 1).knownObject.toOpaque() == Unmanaged.passUnretained(nextFn).toOpaque(),
                    let pattern = plainPattern(state.matcher),
                    regExpIntrinsics.execIsIntact
                {
                    if state.isDone { return .done }
                    let step = try nextMatch(state, pattern, reusing: reuse)
                    if case .done = step {
                        state.isDone = true
                    } else if !state.isGlobal {
                        state.isDone = true
                    }
                    return step
                }
                var result = JSValue.undefined
                if (registers + 1).isObject {
                    let nextRef = (registers + 1).knownObject
                    if let code = nextRef._withUnsafeGuaranteedRef({ $0.enteredCode }) {
                        try withUnsafeMutablePointer(to: &result) { ptr in
                            ptr.deinitialize(count: 1)
                            do {
                                try runNoArgs(
                                    code,
                                    function: nextRef,
                                    this: registers.knownObject,
                                    into: ptr
                                )
                            } catch {
                                ptr.initialize(to: .undefined)
                                throw error
                            }
                        }
                    } else {
                        result = try callBack(registers[1], this: registers.pointee, count: 0) { _ in
                            .undefined
                        }
                    }
                } else {
                    result = try callBack(registers[1], this: registers.pointee, count: 0) { _ in .undefined }
                }
                let value = try withUnsafeMutablePointer(to: &result) { ptr in
                    let value = try stepValue(of: ptr)
                    ptr.end()
                    return value
                }
                return value.map(JSIterationStep.value) ?? .done
            }
            if case .done = outcome { registers.store(.undefined) }
            return outcome
        } catch {
            registers.store(.undefined)
            throw error
        }
    }

    /// Reads `done` and `value` from an iterator result without retaining the result object.
    @inline(__always)
    private func stepValue(of result: UnsafePointer<JSValue>) throws -> JSValue? {
        guard result.isObject else {
            throw JSError.type("an iterator result must be an object")
        }
        return try result.knownObject._withUnsafeGuaranteedRef { object in
            let state = executionState
            if let donePtr = object.valuePointer(at: state.pointee.iteratorDone) {
                if case .boolean(let flag) = donePtr.pointee {
                    if flag { return nil }
                } else if JSInterpreter.toBoolean(donePtr.pointee) {
                    return nil
                }
            } else {
                let done =
                    try data(of: object, .string("done"), &state.pointee.iteratorDone) ?? get(object, "done")
                if JSInterpreter.toBoolean(done) { return nil }
            }
            if let valuePtr = object.valuePointer(at: state.pointee.iteratorValue) {
                return valuePtr.pointee
            }
            return try data(of: object, .string("value"), &state.pointee.iteratorValue)
                ?? get(object, "value")
        }
    }

    @inline(__always)
    private func nextCharacter(
        of text: JSString,
        at position: Double,
        _ registers: UnsafeMutablePointer<JSValue>
    ) throws -> JSValue? {
        var index = Int(truncatingIfNeeded: position.bitPattern)
        do {
            try step()
        } catch {
            registers.store(.undefined)
            throw error
        }
        guard let character = text.character(startingAt: &index) else {
            registers.store(.undefined)
            return nil
        }
        (registers + 1).initialize(to: .number(Double(bitPattern: UInt64(index))))
        return .string(character)
    }

    /// Calls a zero-argument JS `next()` method directly into `target`, returning `true` if `done`.
    @inline(__always)
    private func callCustomNextInto(
        _ code: Unmanaged<JSBytecode>,
        function: Unmanaged<JSObject>,
        this: Unmanaged<JSObject>,
        into target: UnsafeMutablePointer<JSValue>
    ) throws -> Bool {
        let execState = executionState
        var result = JSValue.undefined
        return try withUnsafeMutablePointer(to: &result) { ptr -> Bool in
            ptr.deinitialize(count: 1)
            do {
                try runNoArgs(code, function: function, this: this, into: ptr)
            } catch {
                ptr.initialize(to: .undefined)
                throw error
            }
            guard ptr.isObject else {
                ptr.end()
                throw JSError.type("an iterator result must be an object")
            }
            let done = try ptr.knownObject._withUnsafeGuaranteedRef { object -> Bool in
                if let donePtr = object.valuePointer(at: execState.pointee.iteratorDone) {
                    if case .boolean(let flag) = donePtr.pointee {
                        if flag { return true }
                    } else if JSInterpreter.toBoolean(donePtr.pointee) {
                        return true
                    }
                } else {
                    let value =
                        try data(of: object, .string("done"), &execState.pointee.iteratorDone)
                        ?? get(object, "done")
                    if JSInterpreter.toBoolean(value) { return true }
                }
                if let valuePtr = object.valuePointer(at: execState.pointee.iteratorValue) {
                    if valuePtr.isPlain && target.isPlain {
                        target.words.pointee = valuePtr.words.pointee
                    } else {
                        target.store(valuePtr.pointee)
                    }
                } else {
                    let value =
                        try data(of: object, .string("value"), &execState.pointee.iteratorValue)
                        ?? get(object, "value")
                    target.store(value)
                }
                return false
            }
            ptr.end()
            return done
        }
    }

    /// Stores the next value of a loop or of an array pattern. Returns the frame to go on in, which is
    /// that of a generator if it is one that has the value.
    @inline(never)
    func iteratorNext(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> JSFramePointer {
        let isLoop = begin(frame, pc) == .iteratorNext
        let registers = register(2, frame, pc)
        let target = register(1, frame, pc)
        if let coroutineRef = resumableUnretained(registers),
            !coroutineRef._withUnsafeGuaranteedRef({ $0.hasDelegate })
        {
            do {
                try step()
                return try enterSimpleGenerator(coroutineRef, result: target)
            } catch {
                registers.store(.undefined)
                throw error
            }
        }
        if registers.isObject, !(registers + 1).isNumber, (registers + 1).isObject {
            let nextRef = (registers + 1).knownObject
            // Fast path for built-in Array/Collection iterators (e.g. `arr.entries()`).
            if let iterationState = registers.knownObject._withUnsafeGuaranteedRef({
                object -> JSIterationState? in
                guard case .iteration(let state) = object.builtinSlots else { return nil }
                return state
            }), isOriginalNext(registers[1], of: iterationState) {
                let isDone: Bool
                do {
                    try step()
                    switch try nextStep(of: iterationState, reusing: isLoop ? target : nil) {
                    case .done:
                        registers.store(.undefined)
                        if !isLoop { target.store(.undefined) }
                        isDone = true
                    case .value(let value):
                        target.store(value)
                        isDone = false
                    case .reused:
                        isDone = false
                    }
                } catch {
                    registers.store(.undefined)
                    throw error
                }
                frame.pointee.instruction = pc + (isLoop ? isDone ? Int(pc[3]) : 4 : 3)
                return frame
            }
            // Fast path for custom iterators whose `next` is a JS function.
            if let code = nextRef._withUnsafeGuaranteedRef({ $0.enteredCode }),
                registers.knownObject._withUnsafeGuaranteedRef({ $0.builtinSlots == nil })
            {
                let isDone: Bool
                do {
                    try step()
                    isDone = try callCustomNextInto(
                        code,
                        function: nextRef,
                        this: registers.knownObject,
                        into: target
                    )
                    if isDone {
                        registers.store(.undefined)
                        if !isLoop { target.store(.undefined) }
                    }
                } catch {
                    registers.store(.undefined)
                    throw error
                }
                frame.pointee.instruction = pc + (isLoop ? isDone ? Int(pc[3]) : 4 : 3)
                return frame
            }
        }
        let step = try nextStep(of: registers, reusing: isLoop ? target : nil)
        let isDone: Bool
        switch step {
        case .done:
            if !isLoop { target.store(.undefined) }
            isDone = true
        case .value(let value):
            target.store(value)
            isDone = false
        case .reused:
            isDone = false
        }
        frame.pointee.instruction = pc + (isLoop ? isDone ? Int(pc[3]) : 4 : 3)
        return frame
    }

    @inline(never)
    func iteratorRest(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let registers = register(2, frame, pc)
        if case .object(let iterator) = registers.pointee, case .number(let position) = registers[1],
            iterator.kind == .array, !iterator.isProxy, iterator.elements.isComplete
        {
            let index = Int(truncatingIfNeeded: position.bitPattern)
            let length = iterator.arrayLength
            let remaining = length > index ? length - index : 0
            do {
                try step(count: remaining + 1)
            } catch {
                registers.store(.undefined)
                throw error
            }
            let rest = makeArray()
            if remaining > 0 { rest.appendElements(of: iterator, from: index, count: remaining) }
            registers.store(.undefined)
            register(1, frame, pc).store(.object(rest))
            return
        }
        var values: [JSValue] = []
        while let value = try nextValue(of: registers) { values.append(value) }
        register(1, frame, pc).store(.object(makeArray(values)))
    }

    @inline(never)
    func iteratorClose(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        try closeIteration(register(1, frame, pc), afterThrow: false)
    }

    /// Calls `return` of an iteration that has not ended. After an error, what `return` does wrong is
    /// ignored, so that the error stays the one that the script sees.
    func closeIteration(_ registers: UnsafeMutablePointer<JSValue>, afterThrow: Bool) throws {
        guard registers.isObject else {
            if case .string(let text) = registers.pointee, let prototype = stringIteration.prototype {
                let next = registers[1]
                registers.store(.undefined)
                // A script can have given the iterators of strings a `return`, which gets a real one.
                let iterator = makeObject(prototype: prototype)
                let state = JSIterationState(target: nil, text: text, kind: .values)
                if case .number(let position) = next {
                    state.index = Int(truncatingIfNeeded: position.bitPattern)
                }
                iterator.iteration = state
                return try iteratorClose(
                    JSIteratorRecord(iterator: iterator, next: next),
                    afterThrow: afterThrow
                )
            }
            return
        }
        if (registers + 1).isNumber {
            let needsRealIterator = registers.knownObject._withUnsafeGuaranteedRef { object in
                object.kind != .array && object.collection != nil || !arrayIteratorsHaveNoReturn
            }
            guard needsRealIterator else {
                registers.store(.undefined)
                return
            }
        }
        let next = registers[1]
        guard case .object(var iterator) = registers.pointee else { return }
        // An error of `return` finds the iteration ended and does not close it again.
        registers.store(.undefined)
        if case .number(let position) = next {
            let index = Int(truncatingIfNeeded: position.bitPattern)
            if let collection = iterator.collection {
                iterator = makeCollectionIterator(
                    collection,
                    collection.isSet ? .values : .entries,
                    from: index
                )
            } else {
                // A script has given the iterators of arrays a `return`, which gets a real one.
                iterator = arrayIterator(of: iterator, at: position)
            }
        }
        try iteratorClose(JSIteratorRecord(iterator: iterator, next: next), afterThrow: afterThrow)
    }

    // MARK: Iterations that wait

    @inline(never)
    func getAsyncIterator(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let registers = register(1, frame, pc)
        let (iterator, next) = try openAsyncIterator(register(2, frame, pc).pointee)
        (registers + 1).store(next)
        registers.store(.object(iterator))
    }

    /// Calls a method of the iterator in two registers. Returns nil if it does not have the method.
    private func callAsync(
        _ registers: UnsafeMutablePointer<JSValue>,
        _ operation: JSIteratorOperation,
        _ arguments: [JSValue]
    ) throws -> JSValue? {
        guard case .object(let iterator) = registers.pointee else { return nil }
        if let source = iterator.synchronousIterator {
            return try arguments.withUnsafeBufferPointer {
                try asyncFromSync(source, operation: operation, arguments: $0)
            }
        }
        let method = operation == .next ? registers[1] : try get(iterator, operation.rawValue)
        if operation != .next, JSInterpreter.isNullish(method) { return nil }
        return try call(method, this: .object(iterator), arguments)
    }

    @inline(never)
    func asyncNext(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        try step()
        register(1, frame, pc).store(try callAsync(register(2, frame, pc), .next, []) ?? .undefined)
    }

    /// Returns false if the iterator has no further value.
    @inline(never)
    func iteratorResult(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> Bool {
        _ = begin(frame, pc)
        let target = register(1, frame, pc)
        guard case .object(let object) = target.pointee else {
            throw JSError.type("an iterator result must be an object")
        }
        let state = executionState
        let done = try data(of: object, .string("done"), &state.pointee.iteratorDone) ?? get(object, "done")
        let isDone = JSInterpreter.toBoolean(done)
        if isDone, pc[2] == 0 { return false }
        target.store(
            try data(of: object, .string("value"), &state.pointee.iteratorValue) ?? get(object, "value")
        )
        return !isDone
    }

    /// Returns false if the iterator has no `return`.
    @inline(never)
    func asyncClose(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> Bool {
        _ = begin(frame, pc)
        guard let answer = try callAsync(register(2, frame, pc), .return, []) else { return false }
        register(1, frame, pc).store(answer)
        return true
    }

    @inline(never)
    func checkClosed(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        guard register(1, frame, pc).isObject else {
            throw JSError.type("an iterator result must be an object")
        }
        if pc[2] == 1 { throw JSError.type("delegate has no throw method") }
    }

    /// Returns false if the iterator that an async generator delegates to does not have the method.
    @inline(never)
    func delegate(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> Bool {
        _ = begin(frame, pc)
        let slot = register(1, frame, pc)
        guard case .number(let number) = register(3, frame, pc).pointee else { return false }
        try step()
        let operation = JSIteratorOperation(delegation: number)
        guard let answer = try callAsync(register(2, frame, pc), operation, [slot.pointee]) else {
            return false
        }
        slot.store(answer)
        return true
    }

    /// The object for an iteration that has gone without one. `position` is that of its second register.
    func arrayIterator(of array: JSObject, at position: Double) -> JSObject {
        let iterator = makeObject(prototype: arrayIteratorPrototypeObject)
        let state = JSIterationState(target: array, kind: .values)
        state.index = Int(truncatingIfNeeded: position.bitPattern)
        iterator.iteration = state
        return iterator
    }

    /// Whether the iterator of an array inherits no `return`, which is so until a script adds one to the
    /// three objects that it inherits from. Their shapes are remembered, as a cache for the absence of a
    /// name remembers them.
    var arrayIteratorsHaveNoReturn: Bool {
        let first = arrayIteratorPrototypeObject
        let known = executionState.pointee.returnlessIterators
        if first.shapeID == known.receiver,
            let middle = first.prototypeRef,
            middle._withUnsafeGuaranteedRef({ $0.shapeID }) == known.hops.0,
            let last = middle._withUnsafeGuaranteedRef({ $0.prototypeRef }),
            last._withUnsafeGuaranteedRef({ $0.shapeID }) == known.hops.1,
            last._withUnsafeGuaranteedRef({ $0.prototypeRef == nil })
        {
            return true
        }
        func hasNone(_ object: JSObject, before parent: JSObject?) -> Bool {
            !object.isProxy && object.prototype === parent && object.ownProperty(.string("return")) == nil
        }
        guard hasNone(first, before: iteratorPrototype), hasNone(iteratorPrototype, before: objectPrototype),
            hasNone(objectPrototype, before: nil)
        else { return false }
        if let receiver = first.observedShapeID(absence: true),
            let hops = observedHops(of: first, depth: 2, endLacksName: true)
        {
            executionState.pointee.returnlessIterators = (receiver, hops)
        }
        return true
    }

    // MARK: Property names

    @inline(never)
    func forInStart(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        if let spare = enumerationCache.spare, let names = spare.enumeration {
            enumerationCache.spare = nil
            try names.start(register(2, frame, pc).pointee, using: self)
            register(1, frame, pc).store(.object(spare))
            return
        }
        let names = try JSPropertyEnumeration(register(2, frame, pc).pointee, using: self)
        let holder = makeObject(prototype: nil)
        holder.enumeration = names
        register(1, frame, pc).store(.object(holder))
    }

    /// Stores the next name. Returns false if there is none.
    @inline(never)
    func forInNext(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> Bool {
        _ = begin(frame, pc)
        let holder = register(2, frame, pc)
        guard holder.isObject,
            let names = holder.knownObject._withUnsafeGuaranteedRef({ $0.enumeration }),
            let name = try names.next(using: self)
        else {
            // No script can reach the object.
            if holder.isObject { enumerationCache.spare = holder.knownObject.takeUnretainedValue() }
            holder.store(.undefined)
            return false
        }
        register(1, frame, pc).store(name)
        return true
    }

    // MARK: Patterns

    @inline(never)
    func requireObject(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let value = register(1, frame, pc).pointee
        guard JSInterpreter.isNullish(value) else { return }
        if pc[2] == 0 { throw JSError.type("cannot destructure \(value.description)") }
        throw JSError.type("cannot set a property of \(value.description)")
    }

    @inline(never)
    func restObject(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let keys = register(3, frame, pc)
        let count = Int(pc[4])
        if count == 0 {
            let rest = makeObject()
            try copyDataProperties(
                from: register(2, frame, pc).pointee,
                to: rest,
                excluding: UnsafeBufferPointer<JSPropertyKey>(start: nil, count: 0)
            )
            register(1, frame, pc).store(.object(rest))
            return
        }
        if count <= 8 {
            let rest = makeObject()
            try withUnsafeTemporaryAllocation(of: JSPropertyKey.self, capacity: count) { buffer in
                let start = buffer.baseAddress.unsafelyUnwrapped
                var initialized = 0
                defer { start.deinitialize(count: initialized) }
                for index in 0..<count {
                    let key: JSPropertyKey
                    if case .string(let text) = keys[index] {
                        key = .string(text)
                    } else {
                        key = try toPropertyKey(keys[index])
                    }
                    (start + index).initialize(to: key)
                    initialized += 1
                }
                try copyDataProperties(
                    from: register(2, frame, pc).pointee,
                    to: rest,
                    excluding: UnsafeBufferPointer(start: start, count: count)
                )
            }
            register(1, frame, pc).store(.object(rest))
            return
        }
        var used: Set<JSPropertyKey> = []
        used.reserveCapacity(count)
        for index in 0..<count { used.insert(try toPropertyKey(keys[index])) }
        let rest = makeObject()
        try copyDataProperties(from: register(2, frame, pc).pointee, to: rest, excluding: used)
        register(1, frame, pc).store(.object(rest))
    }
}

extension JSIteratorOperation {
    /// The number that stands for the operation in a register of a delegation.
    var delegation: Double {
        switch self {
        case .next: 0
        case .return: 1
        case .throw: 2
        }
    }

    fileprivate init(delegation: Double) {
        self = delegation == 0 ? .next : delegation == 1 ? .return : .throw
    }
}

extension UnsafePointer<Int32> {
    /// How far the `switch` instruction here jumps for a value. `tables` are those of its code.
    @inline(__always)
    func switchDistance(_ subject: UnsafeMutablePointer<JSValue>, _ tables: UnsafePointer<Int32>) -> Int {
        let table = tables + Int(self[2])
        if UInt8(truncatingIfNeeded: pointee) == JSOpcode.switchInteger.rawValue {
            guard subject.isNumber else { return Int(table[2]) }
            let number = subject.number
            // The zeros are one integer. Anything that is no integer in the table differs from all of
            // them.
            let integer = JSNumber.toInt32(number)
            let index = integer &- table[0]
            guard Double(integer) == number, UInt32(bitPattern: index) < UInt32(bitPattern: table[1]) else {
                return Int(table[2])
            }
            return Int(table[3 + Int(index)])
        }
        guard subject.isNumber else { return Int(table[1]) }
        let number = subject.number
        let entries = table + 2
        var low = 0
        var high = Int(table[0])
        while low < high {
            let middle = (low &+ high) >> 1
            if entries.number(middle) < number { low = middle &+ 1 } else { high = middle }
        }
        guard low < Int(table[0]), entries.number(low) == number else { return Int(table[1]) }
        return Int(entries[low &* 3 &+ 2])
    }

    /// The number of an entry of a `switchNumber` table.
    @inline(__always)
    private func number(_ index: Int) -> Double {
        let low = UInt64(UInt32(bitPattern: self[index &* 3]))
        let high = UInt64(UInt32(bitPattern: self[index &* 3 &+ 1]))
        return Double(bitPattern: low | high << 32)
    }
}
