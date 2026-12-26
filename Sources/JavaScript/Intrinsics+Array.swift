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
        guard try isArray(.object(original)) else { return try arrayCreate(length) }
        var constructor = try get(original, "constructor")
        if case .object(let object) = constructor {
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
        guard case .object(let constructor) = this, JSInterpreter.isConstructor(constructor) else {
            return try arrayCreate(length ?? 0)
        }
        return try constructObject(constructor, length.map { [.number($0)] } ?? [])
    }

    /// Both `from` methods validate the optional mapper before looking up the iterator.
    func arrayFromMapper(_ arguments: [JSValue], operation: String) throws -> (JSValue, Double) throws ->
        JSValue
    {
        let mapper = arguments.at(1)
        if case .undefined = mapper { return { value, _ in value } }
        _ = try requireCallable(mapper, operation)
        let thisArg = arguments.at(2)
        return { value, index in try self.call(mapper, this: thisArg, [value, .number(index)]) }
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
            let key = arrayKey(index)
            defer { index += 1 }
            guard try hasProperty(source, key) else { continue }
            var element = try get(source, key)
            if let mapper {
                element = try call(
                    mapper.callback,
                    this: mapper.this,
                    [element, .number(index), .object(source)]
                )
            }
            if depth > 0, case .object(let inner) = element, try isArray(element) {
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
                try createDataProperty(target, arrayKey(position), element)
                position += 1
            }
        }
        return position
    }

    /// Reads every element of an array-like into a list. Holes read as `undefined`.
    private func elements(of object: JSObject, length: Double, reversed: Bool = false) throws -> [JSValue] {
        guard length <= 4_294_967_295 else { throw JSError.range("invalid array length") }
        var values: [JSValue] = []
        var index = 0.0
        while index < length {
            try step()
            values.append(try get(object, arrayKey(reversed ? length - 1 - index : index)))
            index += 1
        }
        return values
    }

    func installArrayAdditions(_ array: JSObject) {
        let arrayPrototype = arrayPrototype
        defineSpeciesGetter(on: array)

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
            let mapped = try interpreter.arrayFromMapper(arguments, operation: "Array.from")
            let iteratorMethod = try interpreter.getValue(items, .symbol(interpreter.symbols.iterator))
            if !JSInterpreter.isNullish(iteratorMethod) {
                _ = try interpreter.requireCallable(iteratorMethod, "Array.from")
                let result = try interpreter.arrayFromConstructor(this, length: nil)
                let record = try interpreter.getIterator(items, method: iteratorMethod)
                var index = 0.0
                while let next = try interpreter.iteratorStep(record) {
                    try interpreter.closingOnThrow(record) {
                        try interpreter.createDataProperty(
                            result,
                            interpreter.arrayKey(index),
                            try mapped(next, index)
                        )
                    }
                    index += 1
                }
                try interpreter.setLength(result, index)
                return .object(result)
            }
            let source = try interpreter.toObject(items)
            let length = try interpreter.lengthOfArrayLike(source)
            let result = try interpreter.arrayFromConstructor(this, length: length)
            var index = 0.0
            while index < length {
                try interpreter.step()
                let key = interpreter.arrayKey(index)
                try interpreter.createDataProperty(
                    result,
                    key,
                    try mapped(try interpreter.get(source, key), index)
                )
                index += 1
            }
            try interpreter.setLength(result, length)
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

        method(arrayPrototype, "at", 1) { interpreter, this, arguments, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            let relative = try interpreter.toIntegerOrInfinity(arguments.at(0))
            let index = relative >= 0 ? relative : length + relative
            guard index >= 0, index < length else { return .undefined }
            return try interpreter.get(object, interpreter.arrayKey(index))
        }
        method(arrayPrototype, "fill", 1) { interpreter, this, arguments, _ in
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
        method(arrayPrototype, "copyWithin", 2) { interpreter, this, arguments, _ in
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
                let (source, destination) = (interpreter.arrayKey(from), interpreter.arrayKey(to))
                if try interpreter.hasProperty(object, source) {
                    try interpreter.setOrThrow(object, destination, try interpreter.get(object, source))
                } else {
                    try interpreter.deleteOrThrow(object, destination)
                }
                from += backward ? -1 : 1
                to += backward ? -1 : 1
                count -= 1
            }
            return .object(object)
        }
        method(arrayPrototype, "flat", 0) { interpreter, this, arguments, _ in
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
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            let callback = try interpreter.requireCallable(arguments.at(0), "Array.prototype.flatMap")
            let result = try interpreter.arraySpeciesCreate(object, 0)
            _ = try interpreter.flatten(
                into: result,
                object,
                length: length,
                at: 0,
                depth: 1,
                mapper: (callback, arguments.at(1))
            )
            return .object(result)
        }
        for (name, returnsIndex) in [("findLast", false), ("findLastIndex", true)] {
            method(arrayPrototype, name, 1) { interpreter, this, arguments, _ in
                let object = try interpreter.toObject(this)
                var index = try interpreter.lengthOfArrayLike(object) - 1
                let callback = try interpreter.requireCallable(arguments.at(0), "Array.prototype.\(name)")
                while index >= 0 {
                    try interpreter.step()
                    let value = try interpreter.get(object, interpreter.arrayKey(index))
                    let result = try interpreter.callBack(
                        callback,
                        this: arguments.at(1),
                        value,
                        index,
                        object
                    )
                    if JSInterpreter.toBoolean(result) { return returnsIndex ? .number(index) : value }
                    index -= 1
                }
                return returnsIndex ? .number(-1) : .undefined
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
        method(arrayPrototype, "toReversed", 0) { interpreter, this, _, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            return .object(
                interpreter.makeArray(try interpreter.elements(of: object, length: length, reversed: true))
            )
        }
        method(arrayPrototype, "toSorted", 1) { interpreter, this, arguments, _ in
            let comparator = arguments.at(0)
            if case .undefined = comparator {
            } else {
                _ = try interpreter.requireCallable(comparator, "Array.prototype.toSorted")
            }
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            let values = try interpreter.elements(of: object, length: length)
            return .object(
                interpreter.makeArray(try interpreter.sortedValues(values, comparator: comparator))
            )
        }
        method(arrayPrototype, "toSpliced", 2) { interpreter, this, arguments, _ in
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
                values.append(try interpreter.get(object, interpreter.arrayKey(index)))
                index += 1
            }
            values += items
            index = start + skipCount
            while index < length {
                try interpreter.step()
                values.append(try interpreter.get(object, interpreter.arrayKey(index)))
                index += 1
            }
            return .object(interpreter.makeArray(values))
        }
        method(arrayPrototype, "with", 2) { interpreter, this, arguments, _ in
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
                        ? arguments.at(1) : try interpreter.get(object, interpreter.arrayKey(position))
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

    /// `Object.groupBy` and `Map.groupBy`.
    func installGrouping() {
        func groups(
            _ interpreter: JSInterpreter,
            _ arguments: [JSValue],
            _ operation: String,
            key: (JSValue) throws -> JSValue
        ) throws -> [(key: JSValue, values: [JSValue])] {
            let items = arguments.at(0)
            if JSInterpreter.isNullish(items) { throw JSError.type("\(operation) requires an iterable") }
            let callback = try interpreter.requireCallable(arguments.at(1), operation)
            let record = try interpreter.getIterator(items)
            var result: [(key: JSValue, values: [JSValue])] = []
            var positions: [JSCollectionKey: Int] = [:]
            var index = 0.0
            while let value = try interpreter.iteratorStep(record) {
                let group = try interpreter.closingOnThrow(record) {
                    try key(try interpreter.call(callback, this: .undefined, [value, .number(index)]))
                }
                let lookup = JSCollectionKey(group)
                if let position = positions[lookup] {
                    result[position].values.append(value)
                } else {
                    positions[lookup] = result.count
                    result.append((group, [value]))
                }
                index += 1
            }
            return result
        }
        if case .object(let object) = try? get(globalObject, "Object") {
            method(object, "groupBy", 2) { interpreter, _, arguments, _ in
                let grouped = try groups(interpreter, arguments, "Object.groupBy") { value in
                    switch try interpreter.toPropertyKey(value) {
                    case .string(let name): return .string(name)
                    case .symbol(let symbol): return .symbol(symbol)
                    }
                }
                let result = interpreter.makeObject(prototype: nil)
                for group in grouped {
                    let key = try interpreter.toPropertyKey(group.key)
                    try interpreter.createDataProperty(
                        result,
                        key,
                        .object(interpreter.makeArray(group.values)),
                        origin: .data
                    )
                }
                return .object(result)
            }
        }
        if case .object(let map) = try? get(globalObject, "Map"),
            case .object(let prototype) = try? get(map, "prototype"),
            case .object(let setter) = try? get(prototype, "set")
        {
            method(map, "groupBy", 2) { interpreter, _, arguments, _ in
                let grouped = try groups(interpreter, arguments, "Map.groupBy") { value in
                    if case .number(let number) = value, number == 0 { return .number(0) }
                    return value
                }
                let result = try interpreter.constructObject(map, [])
                for group in grouped {
                    _ = try interpreter.call(
                        .object(setter),
                        this: .object(result),
                        [group.key, .object(interpreter.makeArray(group.values))]
                    )
                }
                return .object(result)
            }
        }
    }
}
