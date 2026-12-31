import Foundation

/// The functions of `Map` and `Set` that other built-ins call or go around, and whether a script has
/// replaced them.
final class JSCollectionIntrinsics {
    final class Kind {
        let prototype: JSObject
        let iteratorPrototype: JSObject
        /// The `entries` of `Map` and the `values` of `Set`, which iterate the collection itself.
        let iterate: JSObject
        /// The `set` of `Map` and the `add` of `Set`.
        let adder: JSObject
        let next: JSObject
        fileprivate var adderGuard: JSPropertyGuard
        fileprivate var nextGuard: JSPropertyGuard
        /// The `size`, `has` and `keys` of `Set`.
        fileprivate var membersGuard: JSPropertyGuard?

        fileprivate init(
            prototype: JSObject,
            iteratorPrototype: JSObject,
            iterate: JSObject,
            adder: JSObject,
            next: JSObject,
            members: [JSPropertyKey]
        ) {
            self.prototype = prototype
            self.iteratorPrototype = iteratorPrototype
            self.iterate = iterate
            self.adder = adder
            self.next = next
            adderGuard = JSPropertyGuard(prototype, [members.isEmpty ? "set" : "add"])
            nextGuard = JSPropertyGuard(iteratorPrototype, ["next"])
            membersGuard = members.isEmpty ? nil : JSPropertyGuard(prototype, members)
        }
    }

    fileprivate(set) var map: Kind?
    fileprivate(set) var set: Kind?

    /// Lets go of everything that the realm owns.
    func release() {
        map = nil
        set = nil
    }

    /// Whether iterators of the collections of a realm still take their results from the entries.
    fileprivate func iteratorIsIntact(isSet: Bool) -> Bool {
        (isSet ? set?.nextGuard.holds() : map?.nextGuard.holds()) ?? false
    }

    /// The entries of a `Set` that uses the original members, which are then what those members say.
    @inline(__always)
    fileprivate func entries(of set: JSObject) -> JSCollection? {
        guard let ref = set.collectionRef else { return nil }
        let collection = ref._withUnsafeGuaranteedRef { $0 }
        guard collection.isSet, let kind = self.set,
            set.prototype === kind.prototype, set.shape.isEmptyRoot,
            kind.membersGuard != nil && kind.membersGuard!.holds() && kind.nextGuard.holds()
        else { return nil }
        return collection
    }
}

/// The bodies of the methods of collections for arguments in registers.
private enum JSKeyedDirect {
    @inline(__always)
    static func receiver(_ arguments: UnsafeRawPointer) -> UnsafePointer<JSValue> {
        arguments.assumingMemoryBound(to: JSValue.self) - 1
    }

    /// Calls `body` with the entries of the receiver if it is a `Set` or a `Map`, and with the first argument.
    @inline(__always)
    static func withCollection(
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        isSet: Bool,
        _ body: (JSCollection, UnsafePointer<JSValue>) -> Bool
    ) -> Bool {
        let receiver = receiver(arguments)
        guard count > 0, receiver.isObject else { return false }
        return receiver.knownObject._withUnsafeGuaranteedRef { object in
            guard let ref = object.collectionRef else { return false }
            return ref._withUnsafeGuaranteedRef { collection in
                guard collection.isSet == isSet else { return false }
                return body(collection, arguments.assumingMemoryBound(to: JSValue.self))
            }
        }
    }

    @inline(__always)
    static func has(
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ result: UnsafeMutableRawPointer,
        isSet: Bool
    ) -> Bool {
        withCollection(arguments, count, isSet: isSet) { collection, key in
            result.assumingMemoryBound(to: JSValue.self).setBoolean(collection.contains(key))
            return true
        }
    }

    @inline(__always)
    static func delete(
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ result: UnsafeMutableRawPointer,
        isSet: Bool
    ) -> Bool {
        withCollection(arguments, count, isSet: isSet) { collection, key in
            result.assumingMemoryBound(to: JSValue.self).setBoolean(collection.remove(key))
            return true
        }
    }

    static let mapHas: JSDirectBody = { arguments, count, result, _ in
        has(arguments, count, result, isSet: false)
    }
    static let setHas: JSDirectBody = { arguments, count, result, _ in
        has(arguments, count, result, isSet: true)
    }
    static let mapDelete: JSDirectBody = { arguments, count, result, _ in
        delete(arguments, count, result, isSet: false)
    }
    static let setDelete: JSDirectBody = { arguments, count, result, _ in
        delete(arguments, count, result, isSet: true)
    }
    static let mapGet: JSDirectBody = { arguments, count, result, _ in
        withCollection(arguments, count, isSet: false) { collection, key in
            let result = result.assumingMemoryBound(to: JSValue.self)
            let found =
                key.isObject
                ? collection.value(forObject: key)
                : key.isNumber
                    ? collection.value(forNumber: key)
                    : key.words.pointee.isInlineString
                        ? collection.value(forInlineString: key)
                        : collection.value(for: key)
            if let value = found {
                result.initializeCopy(of: value)
            } else {
                result.setUndefined()
            }
            return true
        }
    }
    static let mapSet: JSDirectBody = { arguments, count, result, _ in
        guard count > 1 else { return false }
        return withCollection(arguments, count, isSet: false) { collection, key in
            if key.isObject {
                collection.setObjectKey(key, key + 1)
            } else if key.isNumber {
                collection.setNumberKey(key, key + 1)
            } else if key.words.pointee.isInlineString {
                collection.setInlineStringKey(key, key + 1)
            } else {
                collection.set(key, key + 1)
            }
            result.assumingMemoryBound(to: JSValue.self).initializeCopy(of: receiver(arguments))
            return true
        }
    }
    static let setAdd: JSDirectBody = { arguments, count, result, _ in
        withCollection(arguments, count, isSet: true) { collection, key in
            if key.isNumber {
                collection.addNumber(key)
            } else {
                collection.add(key)
            }
            result.assumingMemoryBound(to: JSValue.self).initializeCopy(of: receiver(arguments))
            return true
        }
    }

    @inline(__always)
    static func size(_ arguments: UnsafeRawPointer, _ result: UnsafeMutableRawPointer, isSet: Bool) -> Bool {
        let receiver = receiver(arguments)
        guard receiver.isObject else { return false }
        return receiver.knownObject._withUnsafeGuaranteedRef { object in
            guard let ref = object.collectionRef else { return false }
            return ref._withUnsafeGuaranteedRef { collection in
                guard collection.isSet == isSet else { return false }
                result.assumingMemoryBound(to: JSValue.self).setNumber(Double(collection.count))
                return true
            }
        }
    }

    /// Calls `body` with the interpreter and the entries of the receiver and of the argument if both are of
    /// `Set` and use its original members.
    @inline(__always)
    private static func withSets(
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ interpreter: UnsafeRawPointer,
        _ body: (JSInterpreter, JSCollection, JSCollection) -> Bool
    ) -> Bool {
        withCollection(arguments, count, isSet: true) { set, argument in
            guard argument.isObject else { return false }
            return Unmanaged<JSInterpreter>.fromOpaque(interpreter)._withUnsafeGuaranteedRef { interpreter in
                argument.knownObject._withUnsafeGuaranteedRef { object in
                    guard let other = interpreter.collectionIntrinsics.entries(of: object),
                        JSArrayDirect.takeSteps(interpreter, for: set.count + other.count)
                    else { return false }
                    return body(interpreter, set, other)
                }
            }
        }
    }

    /// A method that combines two sets to a new one.
    @inline(__always)
    private static func combine(
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ result: UnsafeMutableRawPointer,
        _ interpreter: UnsafeRawPointer,
        _ operation: (JSInterpreter, JSCollection, JSCollection) -> JSCollection
    ) -> Bool {
        withSets(arguments, count, interpreter) { interpreter, set, other in
            JSDirect.store(interpreter.makeSet(operation(interpreter, set, other)), in: result)
        }
    }

    /// A method that compares two sets.
    @inline(__always)
    private static func compare(
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ result: UnsafeMutableRawPointer,
        _ interpreter: UnsafeRawPointer,
        _ operation: (JSCollection, JSCollection) -> Bool
    ) -> Bool {
        withSets(arguments, count, interpreter) { _, set, other in
            JSDirect.store(.boolean(operation(set, other)), in: result)
        }
    }

    static let union: JSDirectBody = { arguments, count, result, interpreter in
        combine(arguments, count, result, interpreter) { interpreter, set, other in
            set.union(other, into: interpreter.realm.takeCollection(isSet: true))
        }
    }
    static let intersection: JSDirectBody = { arguments, count, result, interpreter in
        combine(arguments, count, result, interpreter) { interpreter, set, other in
            set.intersection(other, into: interpreter.realm.takeCollection(isSet: true))
        }
    }
    static let difference: JSDirectBody = { arguments, count, result, interpreter in
        combine(arguments, count, result, interpreter) { interpreter, set, other in
            set.difference(other, into: interpreter.realm.takeCollection(isSet: true))
        }
    }
    static let symmetricDifference: JSDirectBody = { arguments, count, result, interpreter in
        combine(arguments, count, result, interpreter) { _, set, other in
            set.symmetricDifference(other)
        }
    }
    static let isSubsetOf: JSDirectBody = { arguments, count, result, interpreter in
        compare(arguments, count, result, interpreter) { $0.isSubset(of: $1) }
    }
    static let isSupersetOf: JSDirectBody = { arguments, count, result, interpreter in
        compare(arguments, count, result, interpreter) { $1.isSubset(of: $0) }
    }
    static let isDisjointFrom: JSDirectBody = { arguments, count, result, interpreter in
        compare(arguments, count, result, interpreter) { $0.isDisjoint(from: $1) }
    }

    /// The bodies of the constructors, for no argument or an array whose iteration no script can see.
    static let newMap: JSDirectBody = { arguments, count, result, interpreter in
        construct(arguments, count, result, interpreter, isSet: false)
    }
    static let newSet: JSDirectBody = { arguments, count, result, interpreter in
        construct(arguments, count, result, interpreter, isSet: true)
    }

    @inline(__always)
    private static func construct(
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ result: UnsafeMutableRawPointer,
        _ interpreter: UnsafeRawPointer,
        isSet: Bool
    ) -> Bool {
        let source = arguments.assumingMemoryBound(to: JSValue.self)
        return Unmanaged<JSInterpreter>.fromOpaque(interpreter)._withUnsafeGuaranteedRef { interpreter in
            let intrinsics = interpreter.collectionIntrinsics
            guard let kind = isSet ? intrinsics.set : intrinsics.map else { return false }
            let collection: JSCollection
            if count > 0, source.isObject {
                guard kind.adderGuard.holds(),
                    let array = interpreter.pristineArray(source.pointee, reading: .max)
                else { return false }
                let elements = array.elements.buffer
                guard array.elements.isComplete else { return false }
                collection = interpreter.realm.takeCollection(
                    isSet: isSet,
                    initialCapacity: elements.count
                )
                if !elements.isEmpty, !fill(collection, from: array, interpreter) {
                    let heap = JSThreadHeap.unretained.takeUnretainedValue()
                    interpreter.realm.recycleCollectionUnmanaged(.passRetained(collection), in: heap)
                    heap.drainIfNeeded()
                    return false
                }
            } else if count > 0, !JSInterpreter.isNullish(source.pointee) {
                return false
            } else {
                collection = interpreter.realm.takeCollection(isSet: isSet)
            }
            let object = interpreter.makeObject(prototype: kind.prototype)
            object.collection = collection
            return JSDirect.store(.object(object), in: result)
        }
    }

    /// Adds the elements of an array. Returns false if that takes the general body.
    @inline(__always)
    private static func fill(_ collection: JSCollection, from array: JSObject, _ interpreter: JSInterpreter)
        -> Bool
    {
        let elements = array.elements.buffer
        guard array.elements.isComplete, JSArrayDirect.takeSteps(interpreter, for: elements.count * 8),
            let first = elements.baseAddress
        else { return array.elements.isComplete && elements.isEmpty }
        if collection.isSet {
            collection.addSetElements(from: first, count: elements.count)
            return true
        }
        collection.reserveCapacity(elements.count)
        for index in 0..<elements.count {
            guard (first + index).isObject else { return false }
            let isEntry = (first + index).knownObject._withUnsafeGuaranteedRef { entry in
                guard entry.hasDenseElements(upTo: 2) else { return false }
                collection.set(entry.elements.storage(at: 0), entry.elements.storage(at: 1))
                return true
            }
            guard isEntry else { return false }
        }
        return true
    }

    static let mapSize: JSDirectBody = { arguments, _, result, _ in size(arguments, result, isSet: false) }
    static let setSize: JSDirectBody = { arguments, _, result, _ in size(arguments, result, isSet: true) }

    /// Calls `body` with a weak collection and the first argument.
    @inline(__always)
    static func withWeak(
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        isSet: Bool,
        _ body: (JSWeakCollection, UnsafePointer<JSValue>) -> Bool
    ) -> Bool {
        let receiver = receiver(arguments)
        guard count > 0, receiver.isObject else { return false }
        return receiver.knownObject._withUnsafeGuaranteedRef { object in
            guard let ref = object.weakCollectionRef else { return false }
            return ref._withUnsafeGuaranteedRef { collection in
                guard collection.isSet == isSet else { return false }
                return body(collection, arguments.assumingMemoryBound(to: JSValue.self))
            }
        }
    }

    static let weakMapHas: JSDirectBody = { arguments, count, result, _ in
        withWeak(arguments, count, isSet: false) { collection, key in
            let found = key.isObject ? collection.containsObject(key.knownObject) : collection.contains(key)
            result.assumingMemoryBound(to: JSValue.self).setBoolean(found)
            return true
        }
    }
    static let weakSetHas: JSDirectBody = { arguments, count, result, _ in
        withWeak(arguments, count, isSet: true) { collection, key in
            let found = key.isObject ? collection.containsObject(key.knownObject) : collection.contains(key)
            result.assumingMemoryBound(to: JSValue.self).setBoolean(found)
            return true
        }
    }
    static let weakMapGet: JSDirectBody = { arguments, count, result, _ in
        withWeak(arguments, count, isSet: false) { collection, key in
            let result = result.assumingMemoryBound(to: JSValue.self)
            let found =
                key.isObject
                ? collection.copyValue(forObject: key.knownObject, to: result)
                : collection.copyValue(for: key, to: result)
            if !found { result.setUndefined() }
            return true
        }
    }

    /// Only for an object as the key. A symbol may be one that a weak collection refuses.
    static let weakMapSet: JSDirectBody = { arguments, count, result, _ in
        guard count > 1 else { return false }
        return withWeak(arguments, count, isSet: false) { collection, key in
            guard key.isObject else { return false }
            collection.setObject(key.knownObject, key + 1)
            result.assumingMemoryBound(to: JSValue.self).initializeCopy(of: receiver(arguments))
            return true
        }
    }
    static let weakSetAdd: JSDirectBody = { arguments, count, result, _ in
        withWeak(arguments, count, isSet: true) { collection, key in
            guard key.isObject else { return false }
            collection.setObject(key.knownObject, key)
            result.assumingMemoryBound(to: JSValue.self).initializeCopy(of: receiver(arguments))
            return true
        }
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
            collection.isSet == isSet
        else { throw JSError.type("\(method) requires a \(isSet ? "WeakSet" : "WeakMap")") }
        return collection
    }

    /// `CanBeHeldWeakly`: objects and symbols that are not in the global registry.
    func canBeHeldWeakly(_ value: JSValue) -> Bool {
        switch value {
        case .object: return true
        case .symbol(let symbol): return !symbol.isRegistered
        default: return false
        }
    }

    /// Fills a new collection from the iterable given to its constructor through its `adder` method.
    private func populate(_ target: JSObject, from iterable: JSValue, isSet: Bool) throws {
        if JSInterpreter.isNullish(iterable) { return }
        let name = isSet ? "add" : "set"
        let adder = try get(target, name)
        guard JSInterpreter.isCallable(adder), case .object(let function) = adder else {
            throw JSError.type("'\(name)' is not a function")
        }
        // The original method does nothing that a script can see.
        let intrinsics = isSet ? collectionIntrinsics.set : collectionIntrinsics.map
        let collection = function === intrinsics?.adder ? target.collection : nil
        try forEachValue(of: iterable) { item in
            if isSet {
                if let collection { return collection.add(item) }
                _ = try call(adder, this: .object(target), [item])
                return
            }
            guard case .object(let entry) = item else {
                throw JSError.type("an iterator value is not an entry object")
            }
            let key: JSValue
            let value: JSValue
            if entry.hasDenseElements(upTo: 2) {
                (key, value) = (entry.elements[0], entry.elements[1])
            } else {
                key = try get(entry, "0")
                value = try get(entry, "1")
            }
            if let collection { return collection.set(key, value) }
            _ = try call(adder, this: .object(target), [key, value])
        }
    }

    /// Whether iterating a value with this method takes the entries of a collection in order, and nothing
    /// that a script can see.
    func iteratesCollection(_ object: JSObject, with method: JSObject) -> Bool {
        guard case .collection(let collection) = object.builtinSlots else { return false }
        let intrinsics = collection.isSet ? collectionIntrinsics.set : collectionIntrinsics.map
        return method === intrinsics?.iterate
            && collectionIntrinsics.iteratorIsIntact(isSet: collection.isSet)
    }

    /// An iterator for the entries of a collection from `position` on.
    func makeCollectionIterator(_ collection: JSCollection, _ kind: JSIterationState.Kind, from position: Int)
        -> JSObject
    {
        let intrinsics = collection.isSet ? collectionIntrinsics.set : collectionIntrinsics.map
        let iterator = makeObject(prototype: intrinsics?.iteratorPrototype)
        let state = JSIterationState(target: nil, kind: kind)
        state.collection = collection
        state.isCollection = true
        state.isSetIteration = collection.isSet
        state.index = position
        iterator.iteration = state
        return iterator
    }

    /// What an iterator returns for the next entry of a collection, or nil at the end.
    @inline(__always)
    func nextEntry(of collection: JSCollection, _ kind: JSIterationState.Kind, at position: inout Int)
        -> JSValue?
    {
        switch nextEntryStep(of: collection, kind, at: &position, reusing: nil) {
        case .done: return nil
        case .value(let value): return value
        case .reused: preconditionFailure("unused reuse")
        }
    }

    /// What an iterator returns for the next entry of a collection, reusing a uniquely owned 2-element
    /// tuple array when iterating `.entries`.
    @inline(__always)
    func nextEntryStep(
        of collection: JSCollection,
        _ kind: JSIterationState.Kind,
        at position: inout Int,
        reusing reuse: UnsafeMutablePointer<JSValue>?
    ) -> JSIterationStep {
        guard let slot = collection.next(&position) else { return .done }
        switch kind {
        case .keys: return .value(collection.key(at: slot).pointee)
        case .values: return .value(collection.value(at: slot).pointee)
        case .entries:
            let key = collection.key(at: slot).pointee
            let value = collection.value(at: slot).pointee
            if let tuple = reusableEntryTuple(reuse) {
                fillEntryTuple(tuple, key, value)
                return .reused
            }
            return .value(.object(makeArray(count: 2) { $0 == 0 ? key : value }))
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
                try interpreter.populate(object, from: arguments.at(0), isSet: isSet)
                return .object(object)
            }
            constructor.asFunction?.native?.directConstruct =
                isSet ? JSKeyedDirect.newSet : JSKeyedDirect.newMap
            defineSpeciesGetter(on: constructor)
            defineTag(prototype, name)

            if isSet {
                method(prototype, "add", 1, direct: JSKeyedDirect.setAdd) { interpreter, this, arguments, _ in
                    let collection = try interpreter.collection(this, isSet: true, "Set.prototype.add")
                    collection.add(arguments.at(0))
                    return this
                }
                installSetMethods(on: prototype)
            } else {
                method(prototype, "get", 1, direct: JSKeyedDirect.mapGet) { interpreter, this, arguments, _ in
                    try interpreter.collection(this, isSet: false, "Map.prototype.get").value(
                        for: arguments.at(0)
                    ) ?? .undefined
                }
                method(prototype, "set", 2, direct: JSKeyedDirect.mapSet) { interpreter, this, arguments, _ in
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
            method(prototype, "has", 1, direct: isSet ? JSKeyedDirect.setHas : JSKeyedDirect.mapHas) {
                interpreter,
                this,
                arguments,
                _ in
                .boolean(
                    try interpreter.collection(this, isSet: isSet, "\(name).prototype.has").contains(
                        arguments.at(0)
                    )
                )
            }
            method(
                prototype,
                "delete",
                1,
                direct: isSet ? JSKeyedDirect.setDelete : JSKeyedDirect.mapDelete
            ) { interpreter, this, arguments, _ in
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
            size.asFunction?.native?.direct = isSet ? JSKeyedDirect.setSize : JSKeyedDirect.mapSize
            prototype.defineOwn(
                "size",
                JSProperty(slot: .accessor(getter: size, setter: nil), writable: false, enumerable: false)
            )
            method(prototype, "forEach", 1) { interpreter, this, arguments, _ in
                let collection = try interpreter.collection(this, isSet: isSet, "\(name).prototype.forEach")
                let callback = arguments.at(0)
                guard JSInterpreter.isCallable(callback) else {
                    throw JSError.type("\(name).prototype.forEach requires a function")
                }
                let thisArg = arguments.at(1)
                try interpreter.withCallbackSession(callback, this: thisArg, maxArguments: 3) { session in
                    var position = 0
                    while let slot = collection.next(&position) {
                        try interpreter.step()
                        let keyPtr = collection.key(at: slot)
                        let valuePtr = collection.value(at: slot)
                        let resultSlot = try session.invoke(3) { args, used in
                            if used > 0 { args.initializeCopy(of: valuePtr) }
                            if used > 1 { (args + 1).initializeCopy(of: keyPtr) }
                            if used > 2 { (args + 2).initialize(to: this) }
                        }
                        if !resultSlot.isPlain { resultSlot.end() }
                    }
                }
                return .undefined
            }

            let collectionIteratorPrototype = makeObject(prototype: iteratorPrototype)
            method(collectionIteratorPrototype, "next", 0) { interpreter, this, _, _ in
                guard case .object(let object) = this, let state = object.iteration,
                    state.isCollection, state.isSetIteration == isSet
                else { throw JSError.type("next requires a \(name) Iterator") }
                try interpreter.step()
                let value = try interpreter.nextValue(of: state)
                return interpreter.iteratorResult(value ?? .undefined, done: value == nil)
            }
            defineTag(collectionIteratorPrototype, "\(name) Iterator")

            func iterator(_ method: String, _ kind: JSIterationState.Kind) -> JSObject {
                makeBuiltin(method, 0) { interpreter, this, _, _ in
                    let collection = try interpreter.collection(
                        this,
                        isSet: isSet,
                        "\(name).prototype.\(method)"
                    )
                    return .object(interpreter.makeCollectionIterator(collection, kind, from: 0))
                }
            }
            let entries = iterator("entries", .entries)
            let values = iterator("values", .values)
            prototype.defineOwn("entries", .hidden(.object(entries)))
            prototype.defineOwn("values", .hidden(.object(values)))
            prototype.defineOwn("keys", .hidden(.object(isSet ? values : iterator("keys", .keys))))
            prototype.defineOwn(.symbol(symbols.iterator), .hidden(.object(isSet ? values : entries)))
            guard case .data(.object(let adder))? = prototype.ownProperty(isSet ? "add" : "set")?.slot,
                case .data(.object(let next))? = collectionIteratorPrototype.ownProperty("next")?.slot
            else { preconditionFailure("the realm lacks a method of its collections") }
            let kind = JSCollectionIntrinsics.Kind(
                prototype: prototype,
                iteratorPrototype: collectionIteratorPrototype,
                iterate: isSet ? values : entries,
                adder: adder,
                next: next,
                members: isSet ? ["size", "has", "keys"] : []
            )
            if isSet { collectionIntrinsics.set = kind } else { collectionIntrinsics.map = kind }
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
                object.weakCollection = JSWeakCollection(isSet: isSet)
                try interpreter.populate(object, from: arguments.at(0), isSet: isSet)
                return .object(object)
            }
            defineTag(prototype, name)
            method(
                prototype,
                isSet ? "add" : "set",
                isSet ? 1 : 2,
                direct: isSet ? JSKeyedDirect.weakSetAdd : JSKeyedDirect.weakMapSet
            ) { interpreter, this, arguments, _ in
                let collection = try interpreter.weakCollection(this, isSet: isSet, "\(name).prototype.set")
                guard interpreter.canBeHeldWeakly(arguments.at(0)) else {
                    throw JSError.type("invalid value used as a weak collection key")
                }
                collection.set(arguments.at(0), isSet ? .undefined : arguments.at(1))
                return this
            }
            if !isSet {
                method(prototype, "get", 1, direct: JSKeyedDirect.weakMapGet) {
                    interpreter,
                    this,
                    arguments,
                    _ in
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
            method(prototype, "has", 1, direct: isSet ? JSKeyedDirect.weakSetHas : JSKeyedDirect.weakMapHas) {
                interpreter,
                this,
                arguments,
                _ in
                .boolean(
                    try interpreter.weakCollection(this, isSet: isSet, "\(name).prototype.has").contains(
                        arguments.at(0)
                    )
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

    fileprivate func makeSet(_ data: JSCollection) -> JSValue {
        let result = makeObject(prototype: setPrototype)
        result.collection = data
        return .object(result)
    }

    /// Calls `body` with the keys of the other set until it returns false, which closes their iterator.
    private func forEachKey(of other: JSSetRecord, _ body: (JSValue) throws -> Bool) throws {
        let iterator = try getIterator(.object(other.setObject), method: other.keys)
        while let next = try iteratorStep(iterator) {
            guard try body(next) else { return try iteratorClose(iterator) }
        }
    }

    /// Calls `body` with each key of a collection and whether the other set has it, until it returns false.
    private func forEachKey(
        of collection: JSCollection,
        in other: JSSetRecord,
        _ body: (JSValue, Bool) -> Bool
    ) throws {
        var position = 0
        while let slot = collection.next(&position) {
            try step()
            let key = collection.key(at: slot).pointee
            let isInOther = JSInterpreter.toBoolean(
                try call(other.has, this: .object(other.setObject), [key])
            )
            guard body(key, isInOther) else { return }
        }
    }

    private func installSetMethods(on prototype: JSObject) {
        /// `original` is for another set whose members are the original ones, and `body` for any other
        /// object.
        func setMethod(
            _ name: String,
            _ direct: @escaping JSDirectBody,
            _ original: @escaping (JSInterpreter, JSCollection, JSCollection) -> JSValue,
            _ body: @escaping (JSInterpreter, JSCollection, JSSetRecord) throws -> JSValue
        ) {
            let operation = "Set.prototype.\(name)"
            method(prototype, name, 1, direct: direct) { interpreter, this, arguments, _ in
                let set = try interpreter.collection(this, isSet: true, operation)
                if case .object(let object) = arguments.at(0),
                    let entries = interpreter.collectionIntrinsics.entries(of: object)
                {
                    try interpreter.step(count: set.count + entries.count)
                    return original(interpreter, set, entries)
                }
                return try body(interpreter, set, try interpreter.getSetRecord(arguments.at(0), operation))
            }
        }
        setMethod("union", JSKeyedDirect.union) { interpreter, set, other in
            interpreter.makeSet(set.union(other, into: interpreter.realm.takeCollection(isSet: true)))
        } _: { interpreter, set, other in
            let keys = try interpreter.getIterator(.object(other.setObject), method: other.keys)
            let result = set.copy()
            while let next = try interpreter.iteratorStep(keys) { result.add(next) }
            return interpreter.makeSet(result)
        }
        setMethod("intersection", JSKeyedDirect.intersection) { interpreter, set, other in
            interpreter.makeSet(set.intersection(other, into: interpreter.realm.takeCollection(isSet: true)))
        } _: { interpreter, set, other in
            let result = JSCollection(isSet: true)
            if Double(set.count) <= other.size {
                try interpreter.forEachKey(of: set, in: other) { key, isInOther in
                    if isInOther { result.add(key) }
                    return true
                }
            } else {
                try interpreter.forEachKey(of: other) { key in
                    if set.contains(key) { result.add(key) }
                    return true
                }
            }
            return interpreter.makeSet(result)
        }
        setMethod("difference", JSKeyedDirect.difference) { interpreter, set, other in
            interpreter.makeSet(set.difference(other, into: interpreter.realm.takeCollection(isSet: true)))
        } _: { interpreter, set, other in
            let result = set.copy()
            if Double(set.count) <= other.size {
                try interpreter.forEachKey(of: result, in: other) { key, isInOther in
                    if isInOther { _ = result.remove(key) }
                    return true
                }
            } else {
                try interpreter.forEachKey(of: other) { key in
                    _ = result.remove(key)
                    return true
                }
            }
            return interpreter.makeSet(result)
        }
        setMethod("symmetricDifference", JSKeyedDirect.symmetricDifference) { interpreter, set, other in
            interpreter.makeSet(set.symmetricDifference(other))
        } _: { interpreter, set, other in
            let keys = try interpreter.getIterator(.object(other.setObject), method: other.keys)
            let result = set.copy()
            while let key = try interpreter.iteratorStep(keys) {
                if set.contains(key) { _ = result.remove(key) } else { result.add(key) }
            }
            return interpreter.makeSet(result)
        }
        setMethod("isSubsetOf", JSKeyedDirect.isSubsetOf) { _, set, other in
            .boolean(set.isSubset(of: other))
        } _: { interpreter, set, other in
            if Double(set.count) > other.size { return .boolean(false) }
            var isSubset = true
            try interpreter.forEachKey(of: set, in: other) { _, isInOther in
                isSubset = isInOther
                return isInOther
            }
            return .boolean(isSubset)
        }
        setMethod("isSupersetOf", JSKeyedDirect.isSupersetOf) { _, set, other in
            .boolean(other.isSubset(of: set))
        } _: { interpreter, set, other in
            if Double(set.count) < other.size { return .boolean(false) }
            var isSuperset = true
            try interpreter.forEachKey(of: other) { key in
                isSuperset = set.contains(key)
                return isSuperset
            }
            return .boolean(isSuperset)
        }
        setMethod("isDisjointFrom", JSKeyedDirect.isDisjointFrom) { _, set, other in
            .boolean(set.isDisjoint(from: other))
        } _: { interpreter, set, other in
            var isDisjoint = true
            if Double(set.count) <= other.size {
                try interpreter.forEachKey(of: set, in: other) { _, isInOther in
                    isDisjoint = !isInOther
                    return isDisjoint
                }
            } else {
                try interpreter.forEachKey(of: other) { key in
                    isDisjoint = !set.contains(key)
                    return isDisjoint
                }
            }
            return .boolean(isDisjoint)
        }
    }
}
