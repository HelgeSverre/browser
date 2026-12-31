/// Cycle-collector-safe state machine driving `Array.fromAsync`.
private final class JSArrayFromAsync: JSReferenceHolder {
    enum Mode {
        case iterable(JSIteratorRecord)
        case arrayLike(source: JSObject, length: Double)
    }

    let promise: JSObject
    var mode: Mode?
    var result: JSObject?
    var mapper: JSValue?
    var thisArg: JSValue
    var index = 0.0
    var pendingRejection: JSValue?

    init(
        promise: JSObject,
        mode: Mode,
        result: JSObject?,
        mapper: JSValue?,
        thisArg: JSValue
    ) {
        self.promise = promise
        self.mode = mode
        self.result = result
        self.mapper = mapper
        self.thisArg = thisArg
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(promise)
        switch mode {
        case .iterable(let record): graph.visit(record: record)
        case .arrayLike(let source, _): graph.visit(source)
        case nil: break
        }
        graph.visit(result)
        graph.visit(mapper)
        graph.visit(thisArg)
        graph.visit(pendingRejection)
    }

    func start(using interpreter: JSInterpreter) throws {
        switch mode {
        case .iterable: try stepIterable(interpreter)
        case .arrayLike: try stepArrayLike(interpreter)
        case nil: break
        }
    }

    private func clear() {
        mode = nil
        result = nil
        mapper = nil
        thisArg = .undefined
        pendingRejection = nil
    }

    private func resolve(with value: JSValue, using interpreter: JSInterpreter) throws {
        clear()
        try interpreter.resolvePromise(promise, with: value)
    }

    private func reject(with reason: JSValue, using interpreter: JSInterpreter) throws {
        clear()
        try interpreter.rejectPromise(promise, reason: reason)
    }

    private func fail(with error: Error, using interpreter: JSInterpreter) throws {
        guard let reason = interpreter.catchValue(for: error) else {
            clear()
            throw error
        }
        try reject(with: reason, using: interpreter)
    }

    private func failClosingIterator(with error: Error, using interpreter: JSInterpreter) throws {
        guard let reason = interpreter.catchValue(for: error) else {
            clear()
            throw error
        }
        try closeAndReject(reason, using: interpreter)
    }

    func closeAndReject(_ reason: JSValue, using interpreter: JSInterpreter) throws {
        guard case .iterable(let record) = mode else {
            try reject(with: reason, using: interpreter)
            return
        }
        pendingRejection = reason
        do {
            guard let returnMethod = try interpreter.getMethod(.object(record.iterator), .string("return"))
            else {
                try reject(with: reason, using: interpreter)
                return
            }
            let returnResult = try interpreter.call(returnMethod, this: .object(record.iterator), [])
            try interpreter.awaitValue(returnResult, capturing: self) { state, interpreter, awaited in
                try state.afterIteratorClose(awaited, using: interpreter)
            }
        } catch {
            guard interpreter.catchValue(for: error) != nil else {
                clear()
                throw error
            }
            try reject(with: reason, using: interpreter)
        }
    }

    private func afterIteratorClose(_ awaited: Result<JSValue, Error>, using interpreter: JSInterpreter)
        throws
    {
        let reason = pendingRejection ?? .undefined
        if case .failure(let error) = awaited, interpreter.catchValue(for: error) == nil {
            clear()
            throw error
        }
        try reject(with: reason, using: interpreter)
    }

    private func stepIterable(_ interpreter: JSInterpreter) throws {
        guard case .iterable(let record) = mode else { return }
        if index >= JSInterpreter.maximumSafeInteger {
            let error: JSValue = .object(
                interpreter.makeError("TypeError", "Array.fromAsync result exceeds maximum safe integer")
            )
            try closeAndReject(error, using: interpreter)
            return
        }
        do {
            try interpreter.step()
            let nextResult = try interpreter.call(record.next, this: .object(record.iterator), [])
            try interpreter.awaitValue(nextResult, capturing: self) { state, interpreter, awaited in
                try state.afterIteratorNext(awaited, using: interpreter)
            }
        } catch {
            try fail(with: error, using: interpreter)
        }
    }

    private func afterIteratorNext(_ awaited: Result<JSValue, Error>, using interpreter: JSInterpreter) throws
    {
        guard case .iterable = mode, let result else { return }
        let nextValue: JSValue
        do {
            guard case .object(let nextObject) = try awaited.get() else {
                throw JSError.type("an iterator result must be an object")
            }
            if JSInterpreter.toBoolean(try interpreter.get(nextObject, "done")) {
                try interpreter.setLength(result, index)
                try resolve(with: .object(result), using: interpreter)
                return
            }
            nextValue = try interpreter.get(nextObject, "value")
        } catch {
            try fail(with: error, using: interpreter)
            return
        }
        if let mapper {
            do {
                let mapped = try interpreter.call(mapper, this: thisArg, [nextValue, .number(index)])
                try interpreter.awaitValue(mapped, capturing: self) { state, interpreter, awaited in
                    try state.afterIterableMapped(awaited, using: interpreter)
                }
            } catch {
                try failClosingIterator(with: error, using: interpreter)
            }
        } else {
            try defineIterableElement(nextValue, using: interpreter)
        }
    }

    private func afterIterableMapped(_ awaited: Result<JSValue, Error>, using interpreter: JSInterpreter)
        throws
    {
        do {
            try defineIterableElement(try awaited.get(), using: interpreter)
        } catch {
            try failClosingIterator(with: error, using: interpreter)
        }
    }

    private func defineIterableElement(_ value: JSValue, using interpreter: JSInterpreter) throws {
        guard let result else { return }
        do {
            try interpreter.createDataProperty(result, interpreter.arrayKey(index), value)
        } catch {
            try failClosingIterator(with: error, using: interpreter)
            return
        }
        index += 1
        try stepIterable(interpreter)
    }

    private func stepArrayLike(_ interpreter: JSInterpreter) throws {
        guard case .arrayLike(let source, let length) = mode, let result else { return }
        do {
            guard index < length else {
                try interpreter.setLength(result, length)
                try resolve(with: .object(result), using: interpreter)
                return
            }
            try interpreter.step()
            let kValue = try interpreter.get(source, interpreter.arrayKey(index))
            try interpreter.awaitValue(kValue, capturing: self) { state, interpreter, awaited in
                try state.afterArrayLikeValue(awaited, using: interpreter)
            }
        } catch {
            try fail(with: error, using: interpreter)
        }
    }

    private func afterArrayLikeValue(_ awaited: Result<JSValue, Error>, using interpreter: JSInterpreter)
        throws
    {
        guard case .arrayLike = mode else { return }
        do {
            let kValue = try awaited.get()
            if let mapper {
                let mapped = try interpreter.call(mapper, this: thisArg, [kValue, .number(index)])
                try interpreter.awaitValue(mapped, capturing: self) { state, interpreter, awaited in
                    try state.afterArrayLikeMapped(awaited, using: interpreter)
                }
            } else {
                try defineArrayLikeElement(kValue, using: interpreter)
            }
        } catch {
            try fail(with: error, using: interpreter)
        }
    }

    private func afterArrayLikeMapped(_ awaited: Result<JSValue, Error>, using interpreter: JSInterpreter)
        throws
    {
        do {
            try defineArrayLikeElement(try awaited.get(), using: interpreter)
        } catch {
            try fail(with: error, using: interpreter)
        }
    }

    private func defineArrayLikeElement(_ value: JSValue, using interpreter: JSInterpreter) throws {
        guard let result else { return }
        do {
            try interpreter.createDataProperty(result, interpreter.arrayKey(index), value)
        } catch {
            try fail(with: error, using: interpreter)
            return
        }
        index += 1
        try stepArrayLike(interpreter)
    }
}

/// Array construction, species and the methods that copy, fill, flatten or search from the end.
extension JSInterpreter {
    static let maximumSafeInteger = 9_007_199_254_740_991.0

    /// `ArrayCreate`.
    func arrayCreate(_ length: Double) throws -> JSObject {
        guard length <= 4_294_967_295 else { throw JSError.range("invalid array length") }
        let array = makeArray()
        array.arrayLength = Int(length)
        return array
    }

    /// `ArraySpeciesCreate`.
    func arraySpeciesCreate(_ original: JSObject, _ length: Double) throws -> JSObject {
        if original.isUnmodifiedArray(arrayPrototype), arrayIntrinsics.speciesIsIntact {
            return try arrayCreate(length)
        }
        guard try isArray(.object(original)) else { return try arrayCreate(length) }
        var constructor = try get(original, "constructor")
        if case .object(let object) = constructor {
            // Only the other realm's intrinsic Array selects the local default
            // before the species read. A subclass or script proxy still observes it.
            if let proxy = object.proxy, let original = proxy.viewed, let view = proxy.realmView {
                let owner = try view.access().interpreter
                if owner !== self, original === owner.arrayIntrinsics.array { return try arrayCreate(length) }
            }
            constructor = try get(object, .symbol(symbols.species))
            if case .null = constructor { constructor = .undefined }
        }
        if case .undefined = constructor { return try arrayCreate(length) }
        guard case .object(let species) = constructor, JSInterpreter.isConstructor(species) else {
            throw JSError.type("the array species is not a constructor")
        }
        return try constructObject(species, [.number(length)])
    }

    func constructObject(_ constructor: JSObject, _ arguments: [JSValue]) throws -> JSObject {
        guard case .object(let result) = try construct(constructor, arguments) else {
            throw JSError.type("the constructor did not return an object")
        }
        return result
    }

    /// Creates the result of `Array.from` or `Array.of` with the receiver when it is a constructor.
    private func arrayFromConstructor(_ this: JSValue, length: Double?) throws -> JSObject {
        if case .object(let constructor) = this, constructor === arrayIntrinsics.array {
            return try arrayCreate(length ?? 0)
        }
        guard case .object(let constructor) = this, JSInterpreter.isConstructor(constructor) else {
            return try arrayCreate(length ?? 0)
        }
        return try constructObject(constructor, length.map { [.number($0)] } ?? [])
    }

    /// The `from` methods validate the optional mapper before looking up the iterator.
    func arrayFromMapper(
        _ arguments: UnsafeBufferPointer<JSValue>,
        operation: String
    ) throws -> (JSValue, Double) throws -> JSValue {
        let mapper = arguments.at(1)
        if case .undefined = mapper { return { value, _ in value } }
        _ = try requireCallable(mapper, operation)
        let thisArg = arguments.at(2)
        return { value, index in
            try self.callBack(mapper, this: thisArg, count: 2) { $0 == 0 ? value : .number(index) }
        }
    }

    /// `IsConcatSpreadable`.
    func isConcatSpreadable(_ value: JSValue) throws -> JSObject? {
        guard case .object(let object) = value else { return nil }
        let spreadable = try get(object, .symbol(symbols.isConcatSpreadable))
        if case .undefined = spreadable { return try isArray(value) ? object : nil }
        return JSInterpreter.toBoolean(spreadable) ? object : nil
    }

    /// `FlattenIntoArray`. Returns the next free index of `target`.
    private func flatten(
        into target: JSObject,
        _ source: JSObject,
        length: Double,
        at start: Double,
        depth: Double,
        nesting: Int = 0,
        mapper: (callback: JSValue, this: JSValue)? = nil
    ) throws -> Double {
        guard nesting < limits.maximumCallDepth else { throw JSError.range("array nesting is too deep") }
        var position = start
        var index = 0.0
        while index < length {
            try step()
            defer { index += 1 }
            let rawElement: JSValue
            if source.hasDenseElements(upTo: index + 1) {
                rawElement = source.elements[Int(index)]
            } else if let present = try elementIfPresent(of: source, at: index) {
                rawElement = present
            } else {
                continue
            }
            var element = rawElement
            if let mapper {
                element = try callBack(mapper.callback, this: mapper.this, element, index, source)
            }
            if depth > 0, case .object(let inner) = element,
                inner.kind == .array ? !inner.isProxy : try isArray(element)
            {
                if depth == 1, inner.kind == .array, inner !== target, inner.elements.isComplete,
                    !inner.isProxy, !inner.hasStoredNames
                {
                    let count = inner.elements.count
                    try step(count: count)
                    if target.acceptsDenseElements(Double(count), at: position) {
                        target.appendElements(of: inner, from: 0, count: count)
                        position += Double(count)
                        continue
                    }
                }
                position = try flatten(
                    into: target,
                    inner,
                    length: try lengthOfArrayLike(inner),
                    at: position,
                    depth: depth - 1,
                    nesting: nesting + 1
                )
            } else {
                guard position < JSInterpreter.maximumSafeInteger else {
                    throw JSError.type("the flattened array is too long")
                }
                try createElement(position, of: target, element)
                position += 1
            }
        }
        return position
    }

    /// Reads every element of an array-like into a list. Holes read as `undefined`.
    private func elements(of object: JSObject, length: Double, reversed: Bool = false) throws -> [JSValue] {
        guard length <= 4_294_967_295 else { throw JSError.range("invalid array length") }
        if object.hasDenseElements(upTo: length), !reversed {
            try step(count: Int(length))
            return UnsafeBufferPointer(rebasing: object.elements.buffer[..<Int(length)]).copies
        }
        var values: [JSValue] = []
        var index = 0.0
        while index < length {
            try step()
            values.append(try element(of: object, at: reversed ? length - 1 - index : index))
            index += 1
        }
        return values
    }

    func installArrayAdditions(_ array: JSObject) {
        let arrayPrototype = arrayPrototype
        defineSpeciesGetter(on: array)
        arrayIntrinsics.install(array, arrayPrototype, objectPrototype)

        method(array, "of", 0) { interpreter, this, arguments, _ in
            let result = try interpreter.arrayFromConstructor(this, length: Double(arguments.count))
            for (index, value) in arguments.enumerated() {
                try interpreter.createDataProperty(result, String(index), value)
            }
            try interpreter.setLength(result, Double(arguments.count))
            return .object(result)
        }
        method(array, "from", 1) { interpreter, this, arguments, _ in
            let items = arguments.at(0)
            let mapper = arguments.at(1)
            let hasMapper: Bool
            if case .undefined = mapper {
                hasMapper = false
            } else {
                _ = try interpreter.requireCallable(mapper, "Array.from")
                hasMapper = true
            }
            let thisArg = arguments.at(2)
            let iteratorMethod = try interpreter.getValue(items, .symbol(interpreter.symbols.iterator))
            if !JSInterpreter.isNullish(iteratorMethod) {
                _ = try interpreter.requireCallable(iteratorMethod, "Array.from")
                let result = try interpreter.arrayFromConstructor(this, length: nil)
                var index = 0.0
                if hasMapper {
                    try interpreter.withCallbackSession(mapper, this: thisArg, maxArguments: 2) { session in
                        try interpreter.forEachValue(of: items, method: iteratorMethod) { value in
                            let resultSlot = try session.invoke(2) { args, used in
                                if used > 0 { args.initialize(to: value) }
                                if used > 1 { (args + 1).setNumber(index) }
                            }
                            if result.acceptsDenseElements(1, at: index) {
                                result.moveElements(from: resultSlot, count: 1)
                                resultSlot.setUndefined()
                            } else {
                                try interpreter.createElement(index, of: result, resultSlot.take())
                            }
                            index += 1
                        }
                    }
                } else {
                    try interpreter.forEachValue(of: items, method: iteratorMethod) { value in
                        if result.acceptsDenseElements(1, at: index) {
                            result.appendElement(value)
                        } else {
                            try interpreter.createElement(index, of: result, value)
                        }
                        index += 1
                    }
                }
                try interpreter.setLength(result, index)
                return .object(result)
            }
            let source = try interpreter.toObject(items)
            let length = try interpreter.lengthOfArrayLike(source)
            let isDefaultArrayCtor: Bool
            if case .object(let constructor) = this {
                isDefaultArrayCtor =
                    constructor === interpreter.arrayIntrinsics.array
                    || !JSInterpreter.isConstructor(constructor)
            } else {
                isDefaultArrayCtor = true
            }
            let result: JSObject
            if isDefaultArrayCtor {
                guard length <= 4_294_967_295 else { throw JSError.range("invalid array length") }
                result = interpreter.makeArray()
                if length > 0, length <= 65_536 { result.reserveElements(Int(length)) }
            } else {
                result = try interpreter.arrayFromConstructor(this, length: length)
            }

            let objProto = interpreter.objectPrototype
            let isPlainEmptySource =
                length <= 4_294_967_295
                && source.kind == .ordinary && !source.isProxy && source.hostProperties == nil
                && source.elements.isEmpty && !source.mayHoldIndexKeys
                && (source.prototype == nil
                    || (source.prototype === objProto && objProto.prototype == nil
                        && objProto.hostProperties == nil && objProto.elements.isEmpty
                        && !objProto.mayHoldIndexKeys))
            let sourceProto = source.prototype

            if hasMapper {
                try interpreter.withCallbackSession(mapper, this: thisArg, maxArguments: 2) { session in
                    if isDefaultArrayCtor, length <= 4_294_967_295 {
                        let count = Int(length)
                        var index = 0
                        while index < count {
                            try interpreter.step()
                            let resultSlot: UnsafeMutablePointer<JSValue>
                            if isPlainEmptySource, source.elements.isEmpty, !source.mayHoldIndexKeys,
                                source.prototype === sourceProto,
                                sourceProto == nil
                                    || (objProto.prototype == nil && objProto.elements.isEmpty
                                        && !objProto.mayHoldIndexKeys)
                            {
                                // `args[0]` is already `.undefined` from `reserve` / `runLeaving`.
                                resultSlot = try session.invoke(2) { args, used in
                                    if used > 1 { (args + 1).setNumber(Double(index)) }
                                }
                            } else if source.kind == .array, !source.isProxy,
                                index < source.elements.count, source.elements.isComplete
                            {
                                let elemPtr = source.elements.storage(at: index)
                                resultSlot = try session.invoke(2) { args, used in
                                    if used > 0 { args.initializeCopy(of: elemPtr) }
                                    if used > 1 { (args + 1).setNumber(Double(index)) }
                                }
                            } else {
                                let dIndex = Double(index)
                                let elem = try interpreter.element(of: source, at: dIndex)
                                resultSlot = try session.invoke(2) { args, used in
                                    if used > 0 { args.initialize(to: elem) }
                                    if used > 1 { (args + 1).setNumber(dIndex) }
                                }
                            }
                            result.moveElements(from: resultSlot, count: 1)
                            resultSlot.setUndefined()
                            index &+= 1
                        }
                        return
                    }
                    var index = 0.0
                    while index < length {
                        try interpreter.step()
                        let elem = try interpreter.element(of: source, at: index)
                        let resultSlot = try session.invoke(2) { args, used in
                            if used > 0 { args.initialize(to: elem) }
                            if used > 1 { (args + 1).setNumber(index) }
                        }
                        if result.acceptsDenseElements(1, at: index) {
                            result.moveElements(from: resultSlot, count: 1)
                            resultSlot.setUndefined()
                        } else {
                            try interpreter.createElement(index, of: result, resultSlot.take())
                        }
                        index += 1
                    }
                }
            } else {
                var index = 0.0
                while index < length {
                    try interpreter.step()
                    let value = try interpreter.element(of: source, at: index)
                    try interpreter.createElement(index, of: result, value)
                    index += 1
                }
            }
            if !isDefaultArrayCtor { try interpreter.setLength(result, length) }
            return .object(result)
        }
        method(array, "fromAsync", 1) { interpreter, this, arguments, _ in
            let capability = interpreter.newPromiseCapability()
            do {
                let mapper: JSValue?
                let mapArg = arguments.at(1)
                if case .undefined = mapArg {
                    mapper = nil
                } else {
                    _ = try interpreter.requireCallable(mapArg, "Array.fromAsync")
                    mapper = mapArg
                }
                let thisArg = arguments.at(2)
                let asyncItems = arguments.at(0)
                let usingAsyncIterator = try interpreter.getMethod(
                    asyncItems,
                    .symbol(interpreter.symbols.asyncIterator)
                )
                let usingSyncIterator =
                    usingAsyncIterator == nil
                    ? try interpreter.getMethod(asyncItems, .symbol(interpreter.symbols.iterator))
                    : nil
                let iteratorRecord: JSIteratorRecord?
                if let usingAsyncIterator {
                    iteratorRecord = try interpreter.getIterator(asyncItems, method: usingAsyncIterator)
                } else if let usingSyncIterator {
                    iteratorRecord = interpreter.createAsyncFromSyncIterator(
                        try interpreter.getIterator(asyncItems, method: usingSyncIterator)
                    )
                } else {
                    iteratorRecord = nil
                }
                let state: JSArrayFromAsync
                if let iteratorRecord {
                    let result: JSObject
                    do {
                        result = try interpreter.arrayFromConstructor(this, length: nil)
                    } catch {
                        guard let reason = interpreter.catchValue(for: error) else { throw error }
                        let closing = JSArrayFromAsync(
                            promise: capability.promise,
                            mode: .iterable(iteratorRecord),
                            result: nil,
                            mapper: nil,
                            thisArg: .undefined
                        )
                        try closing.closeAndReject(reason, using: interpreter)
                        return .object(capability.promise)
                    }
                    state = JSArrayFromAsync(
                        promise: capability.promise,
                        mode: .iterable(iteratorRecord),
                        result: result,
                        mapper: mapper,
                        thisArg: thisArg
                    )
                } else {
                    let arrayLike = try interpreter.toObject(asyncItems)
                    let length = try interpreter.lengthOfArrayLike(arrayLike)
                    let result = try interpreter.arrayFromConstructor(this, length: length)
                    state = JSArrayFromAsync(
                        promise: capability.promise,
                        mode: .arrayLike(source: arrayLike, length: length),
                        result: result,
                        mapper: mapper,
                        thisArg: thisArg
                    )
                }
                try state.start(using: interpreter)
            } catch {
                guard let reason = interpreter.catchValue(for: error) else { throw error }
                try interpreter.rejectPromise(capability.promise, reason: reason)
            }
            return .object(capability.promise)
        }

        method(arrayPrototype, "at", 1, direct: JSArrayDirect.at) { interpreter, this, arguments, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            let relative = try interpreter.toIntegerOrInfinity(arguments.at(0))
            let index = relative >= 0 ? relative : length + relative
            guard index >= 0, index < length else { return .undefined }
            return try interpreter.element(of: object, at: index)
        }
        method(arrayPrototype, "fill", 1, direct: JSArrayDirect.fill) { interpreter, this, arguments, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            var index = try interpreter.relativeIndex(arguments.at(1), length: length, fallback: 0)
            let end = try interpreter.relativeIndex(arguments.at(2), length: length, fallback: length)
            if try interpreter.fillElements(of: object, from: index, to: end, with: arguments.at(0)) {
                return .object(object)
            }
            while index < end {
                try interpreter.step()
                try interpreter.setOrThrow(object, interpreter.arrayKey(index), arguments.at(0))
                index += 1
            }
            return .object(object)
        }
        method(arrayPrototype, "copyWithin", 2, direct: JSArrayDirect.copyWithin) {
            interpreter,
            this,
            arguments,
            _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            let target = try interpreter.relativeIndex(arguments.at(0), length: length, fallback: 0)
            let start = try interpreter.relativeIndex(arguments.at(1), length: length, fallback: 0)
            let end = try interpreter.relativeIndex(arguments.at(2), length: length, fallback: length)
            var count = min(end - start, length - target)
            if try interpreter.copyElements(within: object, from: start, to: target, count: count) {
                return .object(object)
            }
            // Overlapping ranges copy from the end, so no element is overwritten before it is read.
            let backward = start < target && target < start + count
            var (from, to) = backward ? (start + count - 1, target + count - 1) : (start, target)
            while count > 0 {
                try interpreter.step()
                let destination = interpreter.arrayKey(to)
                if let value = try interpreter.elementIfPresent(of: object, at: from) {
                    try interpreter.setOrThrow(object, destination, value)
                } else {
                    try interpreter.deleteOrThrow(object, destination)
                }
                from += backward ? -1 : 1
                to += backward ? -1 : 1
                count -= 1
            }
            return .object(object)
        }
        method(arrayPrototype, "flat", 0, direct: JSArrayDirect.flat) { interpreter, this, arguments, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            var depth = 1.0
            if case .undefined = arguments.at(0) {
            } else {
                depth = max(try interpreter.toIntegerOrInfinity(arguments[0]), 0)
            }
            let result = try interpreter.arraySpeciesCreate(object, 0)
            _ = try interpreter.flatten(into: result, object, length: length, at: 0, depth: depth)
            return .object(result)
        }
        method(arrayPrototype, "flatMap", 1) { interpreter, this, arguments, _ in
            let object: JSObject
            let length: Double
            let isFastDenseSource: Bool
            if case .object(let array) = this, array.kind == .array, !array.isProxy,
                array.elements.isComplete
            {
                object = array
                length = Double(array.elements.count)
                isFastDenseSource = true
            } else {
                object = try interpreter.toObject(this)
                length = try interpreter.lengthOfArrayLike(object)
                isFastDenseSource = false
            }
            let callback = try interpreter.requireCallable(arguments.at(0), "Array.prototype.flatMap")
            let isFreshOrdinaryTarget =
                object.isUnmodifiedArray(interpreter.arrayPrototype)
                && interpreter.arrayIntrinsics.speciesIsIntact
            let result =
                isFreshOrdinaryTarget
                ? interpreter.makeArray()
                : try interpreter.arraySpeciesCreate(object, 0)
            if isFreshOrdinaryTarget, isFastDenseSource, length > 0, length <= 4096 {
                result.reserveElements(Int(length))
            }
            let thisArg = arguments.at(1)
            var position = 0.0
            try interpreter.withCallbackSession(callback, this: thisArg, maxArguments: 3) { session in
                if isFastDenseSource {
                    let count = Int(length)
                    var index = 0
                    while index < count {
                        try interpreter.step()
                        let currentIndex = index
                        index &+= 1
                        let resultSlot: UnsafeMutablePointer<JSValue>
                        if currentIndex < object.elements.count, object.elements.isComplete {
                            let elemPtr = object.elements.storage(at: currentIndex)
                            resultSlot = try session.invoke(3) { args, used in
                                if used > 0 { args.initializeCopy(of: elemPtr) }
                                if used > 1 { (args + 1).setNumber(Double(currentIndex)) }
                                if used > 2 { (args + 2).initialize(to: .object(object)) }
                            }
                        } else if let present = try interpreter.elementIfPresent(
                            of: object,
                            at: Double(currentIndex)
                        ) {
                            resultSlot = try session.invoke(3) { args, used in
                                if used > 0 { args.initialize(to: present) }
                                if used > 1 { (args + 1).setNumber(Double(currentIndex)) }
                                if used > 2 { (args + 2).initialize(to: .object(object)) }
                            }
                        } else {
                            continue
                        }
                        if resultSlot.isObject {
                            let innerRef = resultSlot.knownObject
                            let isFastPlainInner = innerRef._withUnsafeGuaranteedRef { inner in
                                inner.kind == .array && inner !== result && inner.elements.isComplete
                                    && !inner.isProxy && !inner.hasStoredNames
                            }
                            if isFastPlainInner {
                                let innerCount = innerRef._withUnsafeGuaranteedRef { $0.elements.count }
                                try interpreter.step(count: innerCount)
                                if isFreshOrdinaryTarget
                                    || result.acceptsDenseElements(Double(innerCount), at: position)
                                {
                                    guard position + Double(innerCount) <= 4_294_967_295 else {
                                        let inner = innerRef.takeUnretainedValue()
                                        resultSlot.setUndefined()
                                        position = try interpreter.flatten(
                                            into: result,
                                            inner,
                                            length: Double(innerCount),
                                            at: position,
                                            depth: 0,
                                            nesting: 1
                                        )
                                        innerRef.release()
                                        continue
                                    }
                                    resultSlot.setUndefined()
                                    innerRef._withUnsafeGuaranteedRef {
                                        result.appendElements(of: $0, from: 0, count: innerCount)
                                    }
                                    position += Double(innerCount)
                                    if innerRef.isOnlyReference, interpreter.realm.allowsObjectPooling,
                                        innerRef._withUnsafeGuaranteedRef({
                                            $0.isPoolable && $0.realm === interpreter.realm
                                        })
                                    {
                                        interpreter.realm.recycleUnmanaged(innerRef)
                                    } else {
                                        innerRef.release()
                                    }
                                    continue
                                }
                            }
                            let element = resultSlot.take()
                            if case .object(let inner) = element,
                                inner.kind == .array ? !inner.isProxy : try interpreter.isArray(element)
                            {
                                position = try interpreter.flatten(
                                    into: result,
                                    inner,
                                    length: try interpreter.lengthOfArrayLike(inner),
                                    at: position,
                                    depth: 0,
                                    nesting: 1
                                )
                            } else {
                                guard position < JSInterpreter.maximumSafeInteger else {
                                    throw JSError.type("the flattened array is too long")
                                }
                                try interpreter.createElement(position, of: result, element)
                                position += 1
                            }
                        } else {
                            guard position < JSInterpreter.maximumSafeInteger else {
                                throw JSError.type("the flattened array is too long")
                            }
                            if isFreshOrdinaryTarget || result.acceptsDenseElements(1, at: position) {
                                result.moveElements(from: resultSlot, count: 1)
                                resultSlot.setUndefined()
                            } else {
                                try interpreter.createElement(position, of: result, resultSlot.take())
                            }
                            position += 1
                        }
                    }
                    return
                }
                position = try interpreter.flatten(
                    into: result,
                    object,
                    length: length,
                    at: 0,
                    depth: 1,
                    mapper: (callback, thisArg)
                )
            }
            return .object(result)
        }
        for (name, returnsIndex) in [("findLast", false), ("findLastIndex", true)] {
            method(arrayPrototype, name, 1) { interpreter, this, arguments, _ in
                let object: JSObject
                let length: Double
                if case .object(let array) = this, array.kind == .array, !array.isProxy,
                    array.elements.isComplete
                {
                    object = array
                    length = Double(array.elements.count)
                } else {
                    object = try interpreter.toObject(this)
                    length = try interpreter.lengthOfArrayLike(object)
                }
                var index = length - 1
                let callback = try interpreter.requireCallable(arguments.at(0), "Array.prototype.\(name)")
                var found: JSValue?
                try interpreter.withCallback(callback, this: arguments.at(1), maxArguments: 3) { invoke in
                    while index >= 0 {
                        try interpreter.step()
                        let value =
                            object.hasDenseElements(upTo: index + 1)
                            ? object.elements[Int(index)]
                            : try interpreter.element(of: object, at: index)
                        let result = try invoke(3) { args, used in
                            if used > 0 { args.store(value) }
                            if used > 1 { (args + 1).store(.number(index)) }
                            if used > 2 { (args + 2).store(.object(object)) }
                        }
                        if JSInterpreter.toBoolean(result) {
                            found = returnsIndex ? .number(index) : value
                            return
                        }
                        index -= 1
                    }
                }
                return found ?? (returnsIndex ? .number(-1) : .undefined)
            }
        }
        method(arrayPrototype, "toLocaleString", 0) { interpreter, this, _, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            var result = ""
            var index = 0.0
            while index < length {
                try interpreter.step()
                if index > 0 { result += "," }
                let element = try interpreter.get(object, interpreter.arrayKey(index))
                if !JSInterpreter.isNullish(element) {
                    let convert = try interpreter.getValue(element, "toLocaleString")
                    result += try interpreter.toString(try interpreter.call(convert, this: element, []))
                }
                guard result.utf8.count <= JSInterpreter.maximumMaterializedBytes else {
                    throw JSError.range("invalid string length")
                }
                index += 1
            }
            return .string(result)
        }

        // The methods that return a changed copy and leave the receiver alone.
        method(arrayPrototype, "toReversed", 0, direct: JSArrayDirect.toReversed) { interpreter, this, _, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            var values = try interpreter.elements(of: object, length: length, reversed: true)
            let copy = interpreter.makeArray()
            copy.moveElements(from: &values)
            return .object(copy)
        }
        method(arrayPrototype, "toSorted", 1) { interpreter, this, arguments, _ in
            let comparator = arguments.at(0)
            let hasComparator: Bool
            if case .undefined = comparator {
                hasComparator = false
            } else {
                _ = try interpreter.requireCallable(comparator, "Array.prototype.toSorted")
                hasComparator = true
            }
            let sorted = interpreter.makeArray()
            if case .object(let array) = this, array.kind == .array, !array.isProxy,
                array.elements.isComplete
            {
                let count = array.elements.count
                try interpreter.step(count: count)
                sorted.appendElements(of: array, from: 0, count: count)
                if hasComparator, count > 1, count <= 8 {
                    let buffer = sorted.elements.mutableBuffer
                    var hasUndefined = false
                    for index in 0..<count {
                        if case .undefined = buffer[index] {
                            hasUndefined = true
                            break
                        }
                    }
                    if !hasUndefined {
                        try interpreter.withCallback(comparator, this: .undefined, maxArguments: 2) {
                            invoke in
                            for index in 1..<count {
                                let item = buffer[index]
                                var place = index
                                while place > 0 {
                                    try interpreter.step()
                                    let left = buffer[place - 1]
                                    let result = try invoke(2) { args, used in
                                        if used > 0 { args.store(item) }
                                        if used > 1 { (args + 1).store(left) }
                                    }
                                    let precedes =
                                        if case .number(let number) = result {
                                            number < 0
                                        } else {
                                            try interpreter.toNumber(result) < 0
                                        }
                                    guard precedes else { break }
                                    buffer[place] = left
                                    place -= 1
                                }
                                buffer[place] = item
                            }
                        }
                        return .object(sorted)
                    }
                }
            } else {
                let object = try interpreter.toObject(this)
                let length = try interpreter.lengthOfArrayLike(object)
                if object.hasDenseElements(upTo: length) {
                    try interpreter.step(count: Int(length))
                    sorted.appendElements(of: object, from: 0, count: Int(length))
                } else {
                    var values = try interpreter.elements(of: object, length: length)
                    sorted.moveElements(from: &values)
                }
            }
            // No script can reach the array yet.
            try interpreter.sort(sorted.elements.mutableBuffer, comparator: comparator)
            return .object(sorted)
        }
        method(arrayPrototype, "toSpliced", 2, direct: JSArrayDirect.toSpliced) {
            interpreter,
            this,
            arguments,
            _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            let start = try interpreter.relativeIndex(arguments.at(0), length: length, fallback: 0)
            var skipCount = 0.0
            if arguments.count == 1 {
                skipCount = length - start
            } else if arguments.count > 1 {
                skipCount = min(max(try interpreter.toIntegerOrInfinity(arguments[1]), 0), length - start)
            }
            let items = Array(arguments.dropFirst(2))
            let newLength = length + Double(items.count) - skipCount
            guard newLength <= JSInterpreter.maximumSafeInteger else {
                throw JSError.type("the spliced array is too long")
            }
            guard newLength <= 4_294_967_295 else { throw JSError.range("invalid array length") }
            var values: [JSValue] = []
            var index = 0.0
            while index < start {
                try interpreter.step()
                values.append(try interpreter.element(of: object, at: index))
                index += 1
            }
            values += items
            index = start + skipCount
            while index < length {
                try interpreter.step()
                values.append(try interpreter.element(of: object, at: index))
                index += 1
            }
            return .object(interpreter.makeArray(values))
        }
        method(arrayPrototype, "with", 2, direct: JSArrayDirect.with) { interpreter, this, arguments, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            let relative = try interpreter.toIntegerOrInfinity(arguments.at(0))
            let index = relative >= 0 ? relative : length + relative
            guard index >= 0, index < length else { throw JSError.range("invalid array index") }
            guard length <= 4_294_967_295 else { throw JSError.range("invalid array length") }
            var values: [JSValue] = []
            var position = 0.0
            while position < length {
                try interpreter.step()
                values.append(
                    position == index
                        ? arguments.at(1) : try interpreter.element(of: object, at: position)
                )
                position += 1
            }
            return .object(interpreter.makeArray(values))
        }

        let unscopables = makeObject(prototype: nil)
        for name in [
            "at", "copyWithin", "entries", "fill", "find", "findIndex", "findLast", "findLastIndex", "flat",
            "flatMap", "includes", "keys", "toReversed", "toSorted", "toSpliced", "values",
        ] {
            unscopables.defineOwn(name, JSProperty(slot: .data(.boolean(true))))
        }
        arrayPrototype.defineOwn(
            .symbol(symbols.unscopables),
            JSProperty(slot: .data(.object(unscopables)), writable: false, enumerable: false)
        )
    }

    /// `GroupBy`: the values of an iterable in an array for each key that the callback returns, under the
    /// keys that `key` makes of them.
    private func groups(
        _ arguments: UnsafeBufferPointer<JSValue>,
        _ operation: String,
        key: (JSValue) throws -> JSValue
    ) throws -> JSCollection {
        let items = arguments.at(0)
        if JSInterpreter.isNullish(items) { throw JSError.type("\(operation) requires an iterable") }
        let callback = try requireCallable(arguments.at(1), operation)
        let groups = realm.takeCollection(isSet: false)
        var index = 0.0
        try withCallbackSession(callback, this: .undefined, maxArguments: 2) { session in
            if let array = pristineArray(items, reading: .max), array.elements.isComplete {
                var offset = 0
                while offset < array.arrayLength {
                    try step()
                    let value =
                        offset < array.elements.count && array.elements.isComplete && !array.isProxy
                        ? array.elements[offset]
                        : try element(of: array, at: Double(offset))
                    let resultSlot = try session.invoke(2) { args, used in
                        if used > 0 { args.initialize(to: value) }
                        if used > 1 { (args + 1).setNumber(Double(offset)) }
                    }
                    var group = try key(resultSlot.take())
                    var itemValue = value
                    withUnsafePointer(to: &group) { keyPtr in
                        withUnsafePointer(to: &itemValue) { valuePtr in
                            groups.appendToGroup(keyPtr, valuePtr) { makePooledArray() }
                        }
                    }
                    offset += 1
                }
                return
            }
            try forEachValue(of: items) { value in
                let resultSlot = try session.invoke(2) { args, used in
                    if used > 0 { args.initialize(to: value) }
                    if used > 1 { (args + 1).setNumber(index) }
                }
                var group = try key(resultSlot.take())
                var itemValue = value
                withUnsafePointer(to: &group) { keyPtr in
                    withUnsafePointer(to: &itemValue) { valuePtr in
                        groups.appendToGroup(keyPtr, valuePtr) { makePooledArray() }
                    }
                }
                index += 1
            }
        }
        return groups
    }

    /// Direct `Map.groupBy` fast path that passes `session.resultSlot` directly to `appendToGroup`
    /// without key conversion closures or copying `JSValue` by value.
    private func mapGroups(_ arguments: UnsafeBufferPointer<JSValue>) throws -> JSCollection {
        let items = arguments.at(0)
        if JSInterpreter.isNullish(items) { throw JSError.type("Map.groupBy requires an iterable") }
        let callback = try requireCallable(arguments.at(1), "Map.groupBy")
        guard let array = pristineArray(items, reading: .max), array.elements.isComplete else {
            return try groups(arguments, "Map.groupBy") { $0 }
        }
        let groups = realm.takeCollection(isSet: false)
        try withCallbackSession(callback, this: .undefined, maxArguments: 2) { session in
            var offset = 0
            while offset < array.arrayLength {
                try step()
                let isFast =
                    offset < array.elements.count && array.elements.isComplete && !array.isProxy
                if isFast {
                    let elemPtr = array.elements.storage(at: offset)
                    if elemPtr.words.pointee.isReferenceFree {
                        var savedWords = elemPtr.words.pointee
                        let resultSlot = try session.invoke(2) { args, used in
                            if used > 0 { args.words.pointee = savedWords }
                            if used > 1 { (args + 1).setNumber(Double(offset)) }
                        }
                        withUnsafePointer(to: &savedWords) { wordsPtr in
                            wordsPtr.withMemoryRebound(to: JSValue.self, capacity: 1) { valuePtr in
                                groups.appendToGroup(resultSlot, valuePtr) { makePooledArray() }
                            }
                        }
                        if !resultSlot.words.pointee.isReferenceFree { resultSlot.end() }
                        offset += 1
                        continue
                    }
                }
                let value =
                    isFast
                    ? array.elements[offset]
                    : try element(of: array, at: Double(offset))
                let resultSlot = try session.invoke(2) { args, used in
                    if used > 0 { args.initialize(to: value) }
                    if used > 1 { (args + 1).setNumber(Double(offset)) }
                }
                var itemValue = value
                withUnsafePointer(to: &itemValue) { valuePtr in
                    groups.appendToGroup(resultSlot, valuePtr) { makePooledArray() }
                }
                if !resultSlot.words.pointee.isReferenceFree { resultSlot.end() }
                offset += 1
            }
        }
        return groups
    }

    /// Direct `Object.groupBy` fast path that populates the null-prototype result object without an
    /// intermediate `JSCollection` or second key conversion pass.
    private func objectGroups(_ arguments: UnsafeBufferPointer<JSValue>) throws -> JSObject {
        let items = arguments.at(0)
        if JSInterpreter.isNullish(items) { throw JSError.type("Object.groupBy requires an iterable") }
        let callback = try requireCallable(arguments.at(1), "Object.groupBy")
        guard let array = pristineArray(items, reading: .max), array.elements.isComplete else {
            let groups = try groups(arguments, "Object.groupBy") { value in
                switch try toPropertyKey(value) {
                case .string(let name): return .string(name)
                case .symbol(let symbol): return .symbol(symbol)
                }
            }
            let result = makeObject(prototype: nil)
            var position = 0
            while let group = groups.next(&position) {
                result.defineOwn(
                    try toPropertyKey(groups.key(at: group).pointee),
                    JSProperty(slot: .data(groups.value(at: group).pointee)),
                    origin: .data
                )
            }
            return result
        }
        let result = makeObject(prototype: nil)
        try withCallbackSession(callback, this: .undefined, maxArguments: 2) { session in
            var lastPacked0: PackedASCII?
            var lastBucket0: Unmanaged<JSObject>?
            var lastPacked1: PackedASCII?
            var lastBucket1: Unmanaged<JSObject>?
            var offset = 0
            while offset < array.arrayLength {
                try step()
                let value: JSValue
                let resultSlot: UnsafeMutablePointer<JSValue>
                if offset < array.elements.count && array.elements.isComplete && !array.isProxy {
                    let elemPtr = array.elements.storage(at: offset)
                    if elemPtr.words.pointee.isReferenceFree {
                        let savedWords = elemPtr.words.pointee
                        resultSlot = try session.invoke(2) { args, used in
                            if used > 0 { args.words.pointee = savedWords }
                            if used > 1 { (args + 1).setNumber(Double(offset)) }
                        }
                        var copy = savedWords
                        value = withUnsafePointer(to: &copy) {
                            $0.withMemoryRebound(to: JSValue.self, capacity: 1) { $0.pointee }
                        }
                    } else {
                        let elem = elemPtr.pointee
                        value = elem
                        resultSlot = try session.invoke(2) { args, used in
                            if used > 0 { args.initialize(to: elem) }
                            if used > 1 { (args + 1).setNumber(Double(offset)) }
                        }
                    }
                } else {
                    let elem = try element(of: array, at: Double(offset))
                    value = elem
                    resultSlot = try session.invoke(2) { args, used in
                        if used > 0 { args.initialize(to: elem) }
                        if used > 1 { (args + 1).setNumber(Double(offset)) }
                    }
                }
                if let packed = resultSlot.words.pointee.inlinePackedASCII {
                    if let cached = lastPacked0,
                        cached.word0 == packed.word0 && cached.word1 == packed.word1
                            && cached.length == packed.length,
                        let bucket = lastBucket0
                    {
                        bucket._withUnsafeGuaranteedRef { $0.appendElement(value) }
                        offset += 1
                        continue
                    }
                    if let cached = lastPacked1,
                        cached.word0 == packed.word0 && cached.word1 == packed.word1
                            && cached.length == packed.length,
                        let bucket = lastBucket1
                    {
                        bucket._withUnsafeGuaranteedRef { $0.appendElement(value) }
                        offset += 1
                        continue
                    }
                    if let existingIndex = result.shape.index(packed: packed) {
                        let slot = result.shape.property(at: existingIndex).slot
                        if case .object(let bucket) = result.cachedValue(at: slot) {
                            bucket.appendElement(value)
                            if lastPacked0 == nil {
                                lastPacked0 = packed
                                lastBucket0 = .passUnretained(bucket)
                            } else if lastPacked1 == nil {
                                lastPacked1 = packed
                                lastBucket1 = .passUnretained(bucket)
                            }
                            offset += 1
                            continue
                        }
                    }
                }
                let rawKey = resultSlot.take()
                let key: JSPropertyKey
                let packed: PackedASCII?
                if case .string(let name) = rawKey {
                    key = .string(name)
                    packed = name.packedASCII
                } else {
                    key = try toPropertyKey(rawKey)
                    packed = if case .string(let name) = key { name.packedASCII } else { nil }
                }
                if let packed {
                    if let cached = lastPacked0,
                        cached.word0 == packed.word0 && cached.word1 == packed.word1
                            && cached.length == packed.length,
                        let bucket = lastBucket0
                    {
                        bucket._withUnsafeGuaranteedRef { $0.appendElement(value) }
                        offset += 1
                        continue
                    }
                    if let cached = lastPacked1,
                        cached.word0 == packed.word0 && cached.word1 == packed.word1
                            && cached.length == packed.length,
                        let bucket = lastBucket1
                    {
                        bucket._withUnsafeGuaranteedRef { $0.appendElement(value) }
                        offset += 1
                        continue
                    }
                }
                if let packed, let existingIndex = result.shape.index(packed: packed) {
                    let slot = result.shape.property(at: existingIndex).slot
                    if case .object(let bucket) = result.cachedValue(at: slot) {
                        bucket.appendElement(value)
                    }
                } else if case .string(let name) = key,
                    packed != nil
                        ? (result.extensible && !result.shape.isDictionary)
                        : result.canAppendData(name, nil),
                    (packed.map { !$0.startsWithDigit } ?? false) || JSObject.arrayIndex(name) == nil
                {
                    let bucket = makePooledArray()
                    bucket.appendElement(value)
                    result.appendData(name, .object(bucket), origin: .data)
                    if let packed {
                        if lastPacked0 == nil {
                            lastPacked0 = packed
                            lastBucket0 = .passUnretained(bucket)
                        } else if lastPacked1 == nil {
                            lastPacked1 = packed
                            lastBucket1 = .passUnretained(bucket)
                        }
                    }
                } else if case .data(.object(let bucket))? = result.ownProperty(key)?.slot {
                    bucket.appendElement(value)
                } else {
                    let bucket = makePooledArray()
                    bucket.appendElement(value)
                    result.defineOwn(key, JSProperty(slot: .data(.object(bucket))), origin: .data)
                }
                offset += 1
            }
        }
        return result
    }

    /// `Object.groupBy` and `Map.groupBy`.
    func installGrouping() {
        if case .object(let object) = try? get(globalObject, "Object") {
            method(object, "groupBy", 2) { interpreter, _, arguments, _ in
                .object(try interpreter.objectGroups(arguments))
            }
        }
        if case .object(let map) = try? get(globalObject, "Map") {
            method(map, "groupBy", 2) { interpreter, _, arguments, _ in
                let groups = try interpreter.mapGroups(arguments)
                let result = interpreter.makeObject(prototype: interpreter.mapPrototype)
                result.collection = groups
                return .object(result)
            }
        }
    }
}
