extension JSContext {
    /// A live host collection can grow even when its callback is entirely native.
    package func hostIterationStep() throws {
        try interpreter.step()
    }

    /// The bytes that a string can have. A host operation that builds a longer one throws a RangeError.
    package var maximumStringSize: Int { JSInterpreter.maximumMaterializedBytes }

    /// Web IDL sequence conversion needs to distinguish a missing iterator from
    /// an invalid iterator, and must read the method only once.
    package func forEachIterable(_ value: JSValue, _ body: (JSValue) throws -> Void) throws -> Bool {
        try requireLive()
        guard case .object = value else { return false }
        let method = try interpreter.getValue(value, .symbol(interpreter.symbols.iterator))
        guard !JSInterpreter.isNullish(method) else { return false }
        let record = try interpreter.getIterator(value, method: method)
        try interpreter.closingOnThrow(record) {
            while let item = try interpreter.iteratorStep(record) { try body(item) }
        }
        return true
    }

    /// Visit own enumerable properties in order, allowing each conversion to
    /// change the properties that come after it.
    package func forEachRecordEntry(
        _ object: JSObject,
        validatingKey validate: (String) throws -> Void,
        _ body: (String, JSValue) throws -> Void
    ) throws {
        try requireLive()
        for key in try interpreter.ownPropertyKeys(object) {
            try interpreter.step()
            guard try interpreter.getOwnProperty(object, key)?.enumerable == true else { continue }
            let name = try interpreter.toString(key.value)
            // A failed key conversion must not invoke the property's getter.
            try validate(name)
            try body(name, interpreter.get(object, key))
        }
    }

    package func makeHostIteratorPrototype(_ name: String) -> JSHostInterface {
        let parent = interpreter.prototype(of: interpreter.arrayIteratorPrototypeObject)
        let prototype = interpreter.makeObject(prototype: parent)
        interpreter.defineTag(prototype, name)
        return JSHostInterface(prototype: prototype, interpreter: interpreter)
    }

    package func makeHostAsyncIteratorPrototype(_ name: String) -> JSHostInterface {
        let prototype = interpreter.makeObject(prototype: interpreter.asyncIteratorPrototype)
        interpreter.defineTag(prototype, name)
        return JSHostInterface(prototype: prototype, interpreter: interpreter)
    }

    package func installIterator(on prototype: JSObject, method: String) {
        if let value = prototype[method] {
            prototype.defineOwn(.symbol(interpreter.symbols.iterator), .hidden(value))
        }
    }

    package func installAsyncIterator(on prototype: JSObject, method: String) {
        if let value = prototype[method] {
            prototype.defineOwn(.symbol(interpreter.symbols.asyncIterator), .hidden(value))
        }
    }

    package func asyncIterator(for value: JSValue) throws -> JSHostAsyncIterator {
        try requireLive()
        let record = try interpreter.withActivation {
            try interpreter.getAsyncIterator(value)
        }
        return JSHostAsyncIterator(record: record, interpreter: interpreter)
    }
}

/// Host handle for an ECMAScript async iterator record (or async-from-sync adapter).
package final class JSHostAsyncIterator: JSReferenceHolder {
    private let record: JSIteratorRecord
    private weak var interpreter: JSInterpreter?

    init(record: JSIteratorRecord, interpreter: JSInterpreter) {
        self.record = record
        self.interpreter = interpreter
    }

    package func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(record: record)
    }

    package func next() throws -> JSValue {
        guard let interpreter else { throw JSError.host("Context closed") }
        return try interpreter.withActivation {
            guard let result = try interpreter.invokeIterator(record, operation: .next, arguments: []) else {
                throw JSError.type("Iterator next method is missing")
            }
            return result
        }
    }

    package func `return`(_ value: JSValue) throws -> (hasMethod: Bool, result: JSValue) {
        guard let interpreter else { throw JSError.host("Context closed") }
        return try interpreter.withActivation {
            guard let result = try interpreter.invokeIterator(record, operation: .return, arguments: [value])
            else {
                return (false, .undefined)
            }
            return (true, result)
        }
    }
}
