import Foundation

/// A value as a dictionary key under the SameValueZero comparison.
enum JSCollectionKey: Hashable {
    case undefined
    case null
    case boolean(Bool)
    case number(Double)
    case bigInt(JSBigInt)
    case nan
    case string(JSString)
    case reference(ObjectIdentifier)

    init(_ value: JSValue) {
        switch value {
        case .undefined: self = .undefined
        case .null: self = .null
        case .boolean(let flag): self = .boolean(flag)
        case .number(let number): self = number.isNaN ? .nan : .number(number == 0 ? 0 : number)
        case .bigInt(let value): self = .bigInt(value)
        case .string(let text): self = .string(text)
        case .object(let object): self = .reference(ObjectIdentifier(object))
        case .symbol(let symbol): self = .reference(ObjectIdentifier(symbol))
        }
    }
}

/// The `[[MapData]]` or `[[SetData]]` of a collection, in insertion order.
final class JSCollection {
    /// Deleted entries stay as nil so that live iterators keep their position.
    fileprivate var entries: [(key: JSValue, value: JSValue)?] = []
    private var positions: [JSCollectionKey: Int] = [:]
    let isSet: Bool

    init(isSet: Bool) { self.isSet = isSet }

    var count: Int { positions.count }

    var liveEntries: [(key: JSValue, value: JSValue)] {
        entries.compactMap { $0 }
    }

    func value(for key: JSValue) -> JSValue? {
        positions[JSCollectionKey(key)].flatMap { entries[$0]?.value }
    }

    func contains(_ key: JSValue) -> Bool {
        positions[JSCollectionKey(key)] != nil
    }

    func add(_ value: JSValue) {
        let lookup = JSCollectionKey(value)
        guard positions[lookup] == nil else { return }
        let stored = JSInterpreter.canonicalizeKeyedCollectionKey(value)
        positions[lookup] = entries.count
        entries.append((stored, stored))
    }

    func copy() -> JSCollection {
        let duplicate = JSCollection(isSet: isSet)
        duplicate.entries.reserveCapacity(positions.count)
        duplicate.positions.reserveCapacity(positions.count)
        for case let entry? in entries {
            duplicate.positions[JSCollectionKey(entry.key)] = duplicate.entries.count
            duplicate.entries.append(entry)
        }
        return duplicate
    }

    func set(_ key: JSValue, _ value: JSValue) {
        let lookup = JSCollectionKey(key)
        if let position = positions[lookup] {
            entries[position]?.value = value
            return
        }
        let stored = JSInterpreter.canonicalizeKeyedCollectionKey(key)
        positions[lookup] = entries.count
        entries.append((stored, value))
    }

    func remove(_ key: JSValue) -> Bool {
        guard let position = positions.removeValue(forKey: JSCollectionKey(key)) else { return false }
        entries[position] = nil
        return true
    }

    func removeAll() {
        positions = [:]
        for index in entries.indices { entries[index] = nil }
    }
}

extension JSCollection: JSReferenceHolder {
    func visitReferences(_ graph: inout JSReferenceGraph) {
        entries.claimStorage()
        for case let entry? in entries {
            graph.visit(entry.key)
            graph.visit(entry.value)
        }
    }
}

/// The `[[WeakMapData]]` or `[[WeakSetData]]` of a weak collection.
final class JSWeakCollection {
    private struct Entry {
        weak var key: AnyObject?
        var value: JSValue
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    private var purgeThreshold = 64

    private static func reference(_ key: JSValue) -> AnyObject? {
        switch key {
        case .object(let object): object
        case .symbol(let symbol): symbol
        default: nil
        }
    }

    func value(for key: JSValue) -> JSValue? {
        guard let reference = JSWeakCollection.reference(key),
            let entry = entries[ObjectIdentifier(reference)], entry.key === reference
        else { return nil }
        return entry.value
    }

    func set(_ key: JSValue, _ value: JSValue) {
        guard let reference = JSWeakCollection.reference(key) else { return }
        entries[ObjectIdentifier(reference)] = Entry(key: reference, value: value)
        if entries.count > purgeThreshold {
            entries = entries.filter { $0.value.key != nil }
            purgeThreshold = max(64, entries.count * 2)
        }
    }

    func remove(_ key: JSValue) -> Bool {
        guard value(for: key) != nil, let reference = JSWeakCollection.reference(key) else { return false }
        entries[ObjectIdentifier(reference)] = nil
        return true
    }

    func removeAll() { entries = [:] }

    /// Drops the entry of a key that nothing can present again.
    func removeEntry(for key: AnyObject) { entries[ObjectIdentifier(key)] = nil }
}

extension JSWeakCollection: JSReferenceHolder {
    /// Each value is reachable only while this collection and the entry's key both are.
    func visitReferences(_ graph: inout JSReferenceGraph) {
        if entries.values.contains(where: { $0.key == nil }) {
            entries = entries.filter { $0.value.key != nil }
        } else {
            entries.claimStorage()
        }
        for entry in entries.values { graph.visit(entry.value, heldFor: entry.key) }
    }
}

extension JSInterpreter {
    private func collection(_ this: JSValue, isSet: Bool, _ method: String) throws -> JSCollection {
        guard case .object(let object) = this, let collection = object.collection, collection.isSet == isSet
        else { throw JSError.type("\(method) requires a \(isSet ? "Set" : "Map")") }
        return collection
    }

    private func weakCollection(_ this: JSValue, isSet: Bool, _ method: String) throws -> JSWeakCollection {
        guard case .object(let object) = this, let collection = object.weakCollection,
            object.weakCollectionIsSet == isSet
        else { throw JSError.type("\(method) requires a \(isSet ? "WeakSet" : "WeakMap")") }
        return collection
    }

    /// `CanBeHeldWeakly`: objects and symbols that are not in the global registry.
    func canBeHeldWeakly(_ value: JSValue) -> Bool {
        switch value {
        case .object: return true
        case .symbol(let symbol): return symbol.label.map { symbolRegistry[$0] !== symbol } ?? true
        default: return false
        }
    }

    /// Fills a new collection from the iterable given to its constructor through its `adder` method.
    private func populate(_ target: JSObject, from iterable: JSValue, adder name: String, pairs: Bool) throws
    {
        if JSInterpreter.isNullish(iterable) { return }
        let adder = try get(target, name)
        guard JSInterpreter.isCallable(adder) else { throw JSError.type("'\(name)' is not a function") }
        let record = try getIterator(iterable)
        while let item = try iteratorStep(record) {
            do {
                if pairs {
                    guard case .object(let entry) = item else {
                        throw JSError.type("an iterator value is not an entry object")
                    }
                    _ = try call(adder, this: .object(target), [try get(entry, "0"), try get(entry, "1")])
                } else {
                    _ = try call(adder, this: .object(target), [item])
                }
            } catch {
                if catchValue(for: error) != nil { try iteratorClose(record, afterThrow: true) }
                throw error
            }
        }
    }

    func installKeyedCollections() {
        let iteratorPrototype = prototype(of: arrayIteratorPrototypeObject) ?? objectPrototype

        func install(isSet: Bool) {
            let name = isSet ? "Set" : "Map"
            let prototype = makeObject()
            if isSet { setPrototype = prototype } else { mapPrototype = prototype }
            let constructor = constructor(name, 0, prototype: prototype) {
                interpreter,
                _,
                arguments,
                newTarget in
                guard let newTarget else { throw JSError.type("\(name) requires 'new'") }
                let object = interpreter.makeObject(
                    prototype: try interpreter.prototype(forNew: newTarget, default: prototype)
                )
                object.collection = JSCollection(isSet: isSet)
                try interpreter.populate(
                    object,
                    from: arguments.at(0),
                    adder: isSet ? "add" : "set",
                    pairs: !isSet
                )
                return .object(object)
            }
            defineSpeciesGetter(on: constructor)
            defineTag(prototype, name)

            if isSet {
                method(prototype, "add", 1) { interpreter, this, arguments, _ in
                    let collection = try interpreter.collection(this, isSet: true, "Set.prototype.add")
                    collection.add(arguments.at(0))
                    return this
                }
                installSetMethods(on: prototype)
            } else {
                method(prototype, "get", 1) { interpreter, this, arguments, _ in
                    try interpreter.collection(this, isSet: false, "Map.prototype.get").value(
                        for: arguments.at(0)
                    ) ?? .undefined
                }
                method(prototype, "set", 2) { interpreter, this, arguments, _ in
                    try interpreter.collection(this, isSet: false, "Map.prototype.set").set(
                        arguments.at(0),
                        arguments.at(1)
                    )
                    return this
                }
                method(prototype, "getOrInsert", 2) { interpreter, this, arguments, _ in
                    let map = try interpreter.collection(this, isSet: false, "Map.prototype.getOrInsert")
                    let key = JSInterpreter.canonicalizeKeyedCollectionKey(arguments.at(0))
                    if let existing = map.value(for: key) { return existing }
                    let value = arguments.at(1)
                    map.set(key, value)
                    return value
                }
                method(prototype, "getOrInsertComputed", 2) { interpreter, this, arguments, _ in
                    let map = try interpreter.collection(
                        this,
                        isSet: false,
                        "Map.prototype.getOrInsertComputed"
                    )
                    let callback = try interpreter.requireCallable(
                        arguments.at(1),
                        "Map.prototype.getOrInsertComputed"
                    )
                    let key = JSInterpreter.canonicalizeKeyedCollectionKey(arguments.at(0))
                    if let existing = map.value(for: key) { return existing }
                    let value = try interpreter.call(callback, this: .undefined, [key])
                    map.set(key, value)
                    return value
                }
            }
            method(prototype, "has", 1) { interpreter, this, arguments, _ in
                .boolean(
                    try interpreter.collection(this, isSet: isSet, "\(name).prototype.has").value(
                        for: arguments.at(0)
                    ) != nil
                )
            }
            method(prototype, "delete", 1) { interpreter, this, arguments, _ in
                .boolean(
                    try interpreter.collection(this, isSet: isSet, "\(name).prototype.delete").remove(
                        arguments.at(0)
                    )
                )
            }
            method(prototype, "clear", 0) { interpreter, this, _, _ in
                try interpreter.collection(this, isSet: isSet, "\(name).prototype.clear").removeAll()
                return .undefined
            }
            let size = getter(prototype, "size") { interpreter, this, _, _ in
                .number(
                    Double(try interpreter.collection(this, isSet: isSet, "\(name).prototype.size").count)
                )
            }
            prototype.defineOwn(
                "size",
                JSProperty(slot: .accessor(getter: size, setter: nil), writable: false, enumerable: false)
            )
            method(prototype, "forEach", 1) { interpreter, this, arguments, _ in
                let collection = try interpreter.collection(this, isSet: isSet, "\(name).prototype.forEach")
                guard JSInterpreter.isCallable(arguments.at(0)) else {
                    throw JSError.type("\(name).prototype.forEach requires a function")
                }
                var index = 0
                while index < collection.entries.count {
                    try interpreter.step()
                    if let entry = collection.entries[index] {
                        _ = try interpreter.call(
                            arguments.at(0),
                            this: arguments.at(1),
                            [entry.value, entry.key, this]
                        )
                    }
                    index += 1
                }
                return .undefined
            }

            let collectionIteratorPrototype = makeObject(prototype: iteratorPrototype)
            method(collectionIteratorPrototype, "next", 0) { interpreter, this, _, _ in
                guard case .object(let object) = this, let state = object.iteration,
                    state.isCollection, state.isSetIteration == isSet
                else { throw JSError.type("next requires a \(name) Iterator") }
                while let collection = state.collection, state.index < collection.entries.count {
                    try interpreter.step()
                    defer { state.index += 1 }
                    guard let entry = collection.entries[state.index] else { continue }
                    switch state.kind {
                    case .keys: return interpreter.iteratorResult(entry.key, done: false)
                    case .values: return interpreter.iteratorResult(entry.value, done: false)
                    case .entries:
                        let pair = interpreter.makeArray([entry.key, entry.value])
                        return interpreter.iteratorResult(.object(pair), done: false)
                    }
                }
                state.collection = nil
                return interpreter.iteratorResult(.undefined, done: true)
            }
            defineTag(collectionIteratorPrototype, "\(name) Iterator")

            func iterator(_ method: String, _ kind: JSIterationState.Kind) -> JSObject {
                makeBuiltin(method, 0) { interpreter, this, _, _ in
                    let collection = try interpreter.collection(
                        this,
                        isSet: isSet,
                        "\(name).prototype.\(method)"
                    )
                    let iterator = interpreter.makeObject(prototype: collectionIteratorPrototype)
                    let state = JSIterationState(target: nil, kind: kind)
                    state.collection = collection
                    state.isCollection = true
                    state.isSetIteration = isSet
                    iterator.iteration = state
                    return .object(iterator)
                }
            }
            let entries = iterator("entries", .entries)
            let values = iterator("values", .values)
            prototype.defineOwn("entries", .hidden(.object(entries)))
            prototype.defineOwn("values", .hidden(.object(values)))
            prototype.defineOwn("keys", .hidden(.object(isSet ? values : iterator("keys", .keys))))
            prototype.defineOwn(.symbol(symbols.iterator), .hidden(.object(isSet ? values : entries)))
        }
        install(isSet: false)
        install(isSet: true)

        func installWeak(isSet: Bool) {
            let name = isSet ? "WeakSet" : "WeakMap"
            let prototype = makeObject()
            constructor(name, 0, prototype: prototype) { interpreter, _, arguments, newTarget in
                guard let newTarget else { throw JSError.type("\(name) requires 'new'") }
                let object = interpreter.makeObject(
                    prototype: try interpreter.prototype(forNew: newTarget, default: prototype)
                )
                object.weakCollection = JSWeakCollection()
                object.weakCollectionIsSet = isSet
                try interpreter.populate(
                    object,
                    from: arguments.at(0),
                    adder: isSet ? "add" : "set",
                    pairs: !isSet
                )
                return .object(object)
            }
            defineTag(prototype, name)
            method(prototype, isSet ? "add" : "set", isSet ? 1 : 2) { interpreter, this, arguments, _ in
                let collection = try interpreter.weakCollection(this, isSet: isSet, "\(name).prototype.set")
                guard interpreter.canBeHeldWeakly(arguments.at(0)) else {
                    throw JSError.type("invalid value used as a weak collection key")
                }
                collection.set(arguments.at(0), isSet ? .undefined : arguments.at(1))
                return this
            }
            if !isSet {
                method(prototype, "get", 1) { interpreter, this, arguments, _ in
                    try interpreter.weakCollection(this, isSet: false, "WeakMap.prototype.get").value(
                        for: arguments.at(0)
                    ) ?? .undefined
                }
                method(prototype, "getOrInsert", 2) { interpreter, this, arguments, _ in
                    let map = try interpreter.weakCollection(
                        this,
                        isSet: false,
                        "WeakMap.prototype.getOrInsert"
                    )
                    let key = arguments.at(0)
                    guard interpreter.canBeHeldWeakly(key) else {
                        throw JSError.type("invalid value used as a weak collection key")
                    }
                    if let existing = map.value(for: key) { return existing }
                    let value = arguments.at(1)
                    map.set(key, value)
                    return value
                }
                method(prototype, "getOrInsertComputed", 2) { interpreter, this, arguments, _ in
                    let map = try interpreter.weakCollection(
                        this,
                        isSet: false,
                        "WeakMap.prototype.getOrInsertComputed"
                    )
                    let key = arguments.at(0)
                    guard interpreter.canBeHeldWeakly(key) else {
                        throw JSError.type("invalid value used as a weak collection key")
                    }
                    let callback = try interpreter.requireCallable(
                        arguments.at(1),
                        "WeakMap.prototype.getOrInsertComputed"
                    )
                    if let existing = map.value(for: key) { return existing }
                    let value = try interpreter.call(callback, this: .undefined, [key])
                    map.set(key, value)
                    return value
                }
            }
            method(prototype, "has", 1) { interpreter, this, arguments, _ in
                .boolean(
                    try interpreter.weakCollection(this, isSet: isSet, "\(name).prototype.has").value(
                        for: arguments.at(0)
                    ) != nil
                )
            }
            method(prototype, "delete", 1) { interpreter, this, arguments, _ in
                .boolean(
                    try interpreter.weakCollection(this, isSet: isSet, "\(name).prototype.delete").remove(
                        arguments.at(0)
                    )
                )
            }
        }
        installWeak(isSet: false)
        installWeak(isSet: true)
    }

    private struct JSSetRecord {
        let setObject: JSObject
        let size: Double
        let has: JSValue
        let keys: JSValue
    }

    /// `CanonicalizeKeyedCollectionKey`: `-0` becomes `+0`.
    static func canonicalizeKeyedCollectionKey(_ key: JSValue) -> JSValue {
        if case .number(let number) = key, number == 0 { return .number(0) }
        return key
    }

    /// `GetSetRecord(obj)`.
    private func getSetRecord(_ value: JSValue, _ operation: String) throws -> JSSetRecord {
        let object = try requireObject(value, operation)
        let rawSize = try get(object, "size")
        let numSize = try toNumber(rawSize)
        if numSize.isNaN { throw JSError.type("\(operation) requires a numeric size") }
        let intSize = JSNumber.toIntegerOrInfinity(numSize)
        if intSize < 0 { throw JSError.range("\(operation) requires a non-negative size") }
        let has = try get(object, "has")
        guard JSInterpreter.isCallable(has) else {
            throw JSError.type("\(operation) requires a callable 'has' property")
        }
        let keys = try get(object, "keys")
        guard JSInterpreter.isCallable(keys) else {
            throw JSError.type("\(operation) requires a callable 'keys' property")
        }
        return JSSetRecord(setObject: object, size: intSize, has: has, keys: keys)
    }

    private func makeSet(_ data: JSCollection, prototype: JSObject) -> JSValue {
        let result = makeObject(prototype: prototype)
        result.collection = data
        return .object(result)
    }

    private func installSetMethods(on prototype: JSObject) {
        method(prototype, "union", 1) { interpreter, this, arguments, _ in
            let set = try interpreter.collection(this, isSet: true, "Set.prototype.union")
            let other = try interpreter.getSetRecord(arguments.at(0), "Set.prototype.union")
            let keysIter = try interpreter.getIterator(.object(other.setObject), method: other.keys)
            let result = set.copy()
            while let next = try interpreter.iteratorStep(keysIter) {
                result.add(next)
            }
            return interpreter.makeSet(result, prototype: prototype)
        }
        method(prototype, "intersection", 1) { interpreter, this, arguments, _ in
            let set = try interpreter.collection(this, isSet: true, "Set.prototype.intersection")
            let other = try interpreter.getSetRecord(arguments.at(0), "Set.prototype.intersection")
            let result = JSCollection(isSet: true)
            let thisSize = Double(set.count)
            if thisSize <= other.size {
                var index = 0
                while index < set.entries.count {
                    try interpreter.step()
                    let entry = set.entries[index]
                    index += 1
                    guard let entry else { continue }
                    let inOther = JSInterpreter.toBoolean(
                        try interpreter.call(other.has, this: .object(other.setObject), [entry.key])
                    )
                    if inOther { result.add(entry.key) }
                }
            } else {
                let keysIter = try interpreter.getIterator(.object(other.setObject), method: other.keys)
                while let next = try interpreter.iteratorStep(keysIter) {
                    let canonical = JSInterpreter.canonicalizeKeyedCollectionKey(next)
                    if set.contains(canonical) { result.add(canonical) }
                }
            }
            return interpreter.makeSet(result, prototype: prototype)
        }
        method(prototype, "difference", 1) { interpreter, this, arguments, _ in
            let set = try interpreter.collection(this, isSet: true, "Set.prototype.difference")
            let other = try interpreter.getSetRecord(arguments.at(0), "Set.prototype.difference")
            let result = set.copy()
            let thisSize = Double(set.count)
            if thisSize <= other.size {
                var index = 0
                while index < result.entries.count {
                    try interpreter.step()
                    let entry = result.entries[index]
                    index += 1
                    guard let entry else { continue }
                    let inOther = JSInterpreter.toBoolean(
                        try interpreter.call(other.has, this: .object(other.setObject), [entry.key])
                    )
                    if inOther { _ = result.remove(entry.key) }
                }
            } else {
                let keysIter = try interpreter.getIterator(.object(other.setObject), method: other.keys)
                while let next = try interpreter.iteratorStep(keysIter) {
                    let canonical = JSInterpreter.canonicalizeKeyedCollectionKey(next)
                    _ = result.remove(canonical)
                }
            }
            return interpreter.makeSet(result, prototype: prototype)
        }
        method(prototype, "symmetricDifference", 1) { interpreter, this, arguments, _ in
            let set = try interpreter.collection(this, isSet: true, "Set.prototype.symmetricDifference")
            let other = try interpreter.getSetRecord(arguments.at(0), "Set.prototype.symmetricDifference")
            let keysIter = try interpreter.getIterator(.object(other.setObject), method: other.keys)
            let result = set.copy()
            while let next = try interpreter.iteratorStep(keysIter) {
                let canonical = JSInterpreter.canonicalizeKeyedCollectionKey(next)
                let inResult = result.contains(canonical)
                if set.contains(canonical) {
                    if inResult { _ = result.remove(canonical) }
                } else if !inResult {
                    result.add(canonical)
                }
            }
            return interpreter.makeSet(result, prototype: prototype)
        }
        method(prototype, "isSubsetOf", 1) { interpreter, this, arguments, _ in
            let set = try interpreter.collection(this, isSet: true, "Set.prototype.isSubsetOf")
            let other = try interpreter.getSetRecord(arguments.at(0), "Set.prototype.isSubsetOf")
            let thisSize = Double(set.count)
            if thisSize > other.size { return .boolean(false) }
            var index = 0
            while index < set.entries.count {
                try interpreter.step()
                let entry = set.entries[index]
                index += 1
                guard let entry else { continue }
                let inOther = JSInterpreter.toBoolean(
                    try interpreter.call(other.has, this: .object(other.setObject), [entry.key])
                )
                if !inOther { return .boolean(false) }
            }
            return .boolean(true)
        }
        method(prototype, "isSupersetOf", 1) { interpreter, this, arguments, _ in
            let set = try interpreter.collection(this, isSet: true, "Set.prototype.isSupersetOf")
            let other = try interpreter.getSetRecord(arguments.at(0), "Set.prototype.isSupersetOf")
            let thisSize = Double(set.count)
            if thisSize < other.size { return .boolean(false) }
            let keysIter = try interpreter.getIterator(.object(other.setObject), method: other.keys)
            while let next = try interpreter.iteratorStep(keysIter) {
                if !set.contains(next) {
                    try interpreter.iteratorClose(keysIter)
                    return .boolean(false)
                }
            }
            return .boolean(true)
        }
        method(prototype, "isDisjointFrom", 1) { interpreter, this, arguments, _ in
            let set = try interpreter.collection(this, isSet: true, "Set.prototype.isDisjointFrom")
            let other = try interpreter.getSetRecord(arguments.at(0), "Set.prototype.isDisjointFrom")
            let thisSize = Double(set.count)
            if thisSize <= other.size {
                var index = 0
                while index < set.entries.count {
                    try interpreter.step()
                    let entry = set.entries[index]
                    index += 1
                    guard let entry else { continue }
                    let inOther = JSInterpreter.toBoolean(
                        try interpreter.call(other.has, this: .object(other.setObject), [entry.key])
                    )
                    if inOther { return .boolean(false) }
                }
            } else {
                let keysIter = try interpreter.getIterator(.object(other.setObject), method: other.keys)
                while let next = try interpreter.iteratorStep(keysIter) {
                    if set.contains(next) {
                        try interpreter.iteratorClose(keysIter)
                        return .boolean(false)
                    }
                }
            }
            return .boolean(true)
        }
    }
}
