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

    let kind: Kind
    var state = State.suspendedStart
    /// The underlying iterators, followed by the inner iterator of `flatMap` and `concat`.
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

    func complete() {
        state = .completed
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
        for record in records { graph.visit(record: record) }
        graph.visit(callback)
        for value in buffer { graph.visit(value) }
        for value in iterables { graph.visit(value) }
        for value in openMethods { graph.visit(value) }
        for value in padding { graph.visit(value) }
    }
}

extension JSInterpreter {
    // MARK: Abstract operations

    /// `GetIteratorDirect`.
    private func iteratorDirect(_ iterator: JSObject) throws -> JSIteratorRecord {
        JSIteratorRecord(iterator: iterator, next: try get(iterator, "next"))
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
        let object = makeObject(prototype: iteratorHelperPrototype)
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
            let records = helper.records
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
            let source = helper.records[0]
            guard let value = try iteratorStep(source) else { return nil }
            return try closingOnThrow(source) { try callHelper(helper, value) }
        case .filter:
            let source = helper.records[0]
            while let value = try iteratorStep(source) {
                let selected = try closingOnThrow(source) { try callHelper(helper, value) }
                if JSInterpreter.toBoolean(selected) { return value }
            }
            return nil
        case .take:
            let source = helper.records[0]
            guard helper.limit > 0 else {
                try iteratorClose(source)
                return nil
            }
            helper.limit -= 1
            return try iteratorStep(source)
        case .drop:
            let source = helper.records[0]
            while helper.limit > 0 {
                helper.limit -= 1
                guard try iteratorSkip(source) else { return nil }
            }
            return try iteratorStep(source)
        case .flatMap:
            let source = helper.records[0]
            while true {
                if helper.records.count == 2 {
                    let inner = helper.records[1]
                    if let value = try closingOnThrow(source, { try iteratorStep(inner) }) { return value }
                    helper.records.removeLast()
                }
                guard let value = try iteratorStep(source) else { return nil }
                let inner = try closingOnThrow(source) {
                    try flattenableIterator(try callHelper(helper, value))
                }
                helper.records.append(inner)
            }
        case .chunks: return try advanceChunks(helper)
        case .windows(let allowsPartial): return try advanceWindows(helper, allowsPartial: allowsPartial)
        case .concat:
            while true {
                if let inner = helper.records.first {
                    if let value = try iteratorStep(inner) { return value }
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

    private func callHelper(_ helper: JSIteratorHelper, _ value: JSValue) throws -> JSValue {
        let counter = helper.counter
        helper.counter = counter + 1
        return try call(helper.callback, this: .undefined, [value, .number(counter)])
    }

    private func advanceChunks(_ helper: JSIteratorHelper) throws -> JSValue? {
        let source = helper.records[0]
        // The previous step already yielded what remained of the source.
        if source.done { return nil }
        while let value = try iteratorStep(source) {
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
        let source = helper.records[0]
        if source.done { return nil }
        while let value = try iteratorStep(source) {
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
            if let value = try closingAllOnThrow(records, { try iteratorStep(record) }) {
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
                        if try iteratorSkip(other) { throw mismatch }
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
        method(iteratorHelperPrototype, "next", 0) { interpreter, this, _, _ in
            try interpreter.resumeIteratorHelper(try helper(this, "next"))
        }
        method(iteratorHelperPrototype, "return", 0) { interpreter, this, _, _ in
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
    private func iterated<T>(
        _ this: JSValue,
        _ name: String,
        _ validate: () throws -> T
    ) throws -> (JSIteratorRecord, T) {
        let object = try requireObject(this, "Iterator.prototype.\(name)")
        let argument = try closingOnThrow(JSIteratorRecord(iterator: object, next: .undefined), validate)
        return (try iteratorDirect(object), argument)
    }

    private func installIteratorHelperMethods(_ prototype: JSObject) {
        for (name, kind) in [("map", JSIteratorHelper.Kind.map), ("filter", .filter), ("flatMap", .flatMap)] {
            method(prototype, name, 1) { interpreter, this, arguments, _ in
                let (record, callback) = try interpreter.iterated(this, name) {
                    try interpreter.requireCallable(arguments.at(0), "Iterator.prototype.\(name)")
                }
                let helper = JSIteratorHelper(kind, records: [record])
                helper.callback = callback
                return interpreter.makeIteratorHelper(helper)
            }
        }
        for (name, kind) in [("take", JSIteratorHelper.Kind.take), ("drop", .drop)] {
            method(prototype, name, 1) { interpreter, this, arguments, _ in
                let (record, limit) = try interpreter.iterated(this, name) {
                    let limit = try interpreter.toNumber(arguments.at(0))
                    let integer = JSNumber.toIntegerOrInfinity(limit)
                    guard !limit.isNaN, integer >= 0, !limit.isFinite || limit <= Self.maximumSafeInteger
                    else {
                        throw JSError.range("Iterator.prototype.\(name) requires a non-negative limit")
                    }
                    return integer
                }
                let helper = JSIteratorHelper(kind, records: [record])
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
            let helper = JSIteratorHelper(.chunks, records: [record])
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
            let helper = JSIteratorHelper(.windows(allowsPartial: allowsPartial), records: [record])
            helper.limit = limit
            return interpreter.makeIteratorHelper(helper)
        }
    }

    private func installIteratorConsumers(_ prototype: JSObject) {
        /// Calls the function argument for each value until `body` returns a result.
        func consumer(
            _ name: String,
            exhausted: JSValue,
            _ body: @escaping (_ value: JSValue, _ result: JSValue) -> JSValue?
        ) {
            method(prototype, name, 1) { interpreter, this, arguments, _ in
                let (record, callback) = try interpreter.iterated(this, name) {
                    try interpreter.requireCallable(arguments.at(0), "Iterator.prototype.\(name)")
                }
                var counter = 0.0
                while let value = try interpreter.iteratorStep(record) {
                    let result = try interpreter.closingOnThrow(record) {
                        try interpreter.call(callback, this: .undefined, [value, .number(counter)])
                    }
                    if let outcome = body(value, result) {
                        try interpreter.iteratorClose(record)
                        return outcome
                    }
                    counter += 1
                }
                return exhausted
            }
        }
        consumer("forEach", exhausted: .undefined) { _, _ in nil }
        consumer("some", exhausted: .boolean(false)) { _, result in
            JSInterpreter.toBoolean(result) ? .boolean(true) : nil
        }
        consumer("every", exhausted: .boolean(true)) { _, result in
            JSInterpreter.toBoolean(result) ? nil : .boolean(false)
        }
        consumer("find", exhausted: .undefined) { value, result in
            JSInterpreter.toBoolean(result) ? value : nil
        }
        method(prototype, "reduce", 1) { interpreter, this, arguments, _ in
            let (record, callback) = try interpreter.iterated(this, "reduce") {
                try interpreter.requireCallable(arguments.at(0), "Iterator.prototype.reduce")
            }
            var counter = 0.0
            var accumulator: JSValue
            if arguments.count > 1 {
                accumulator = arguments[1]
            } else {
                guard let first = try interpreter.iteratorStep(record) else {
                    throw JSError.type("reduce of an empty iterator with no initial value")
                }
                accumulator = first
                counter = 1
            }
            while let value = try interpreter.iteratorStep(record) {
                accumulator = try interpreter.closingOnThrow(record) {
                    try interpreter.call(callback, this: .undefined, [accumulator, value, .number(counter)])
                }
                counter += 1
            }
            return accumulator
        }
        method(prototype, "toArray", 0) { interpreter, this, _, _ in
            let record = try interpreter.iteratorDirect(
                try interpreter.requireObject(this, "Iterator.prototype.toArray")
            )
            var values: [JSValue] = []
            while let value = try interpreter.iteratorStep(record) { values.append(value) }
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
            while let value = try interpreter.iteratorStep(record) {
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
            while let value = try interpreter.iteratorStep(record) {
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
