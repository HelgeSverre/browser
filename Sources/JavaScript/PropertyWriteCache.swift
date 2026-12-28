/// What an assignment to one name does to receivers of one shape.
///
/// Like `JSReadEntry`, an entry holds identities and a slot, so nothing has to clear it. It also names
/// the shape that a new property leads to, without holding it.
struct JSWriteEntry: JSCacheEntry {
    enum Kind: UInt8 {
        case none
        /// The receiver has the property in a slot, as writable data.
        case ownData
        /// The receiver gains the property. The last prototype holds writable data under the name, or no
        /// prototype holds anything and the last one has none itself.
        case add
        /// The slot of the last object holds the getter, and the next slot the setter.
        case setter
    }

    private static let hopsOffset = 20

    /// The shape after the property is added. It is alive while `generation` is still that of the shape
    /// table, which is a number that no other table has.
    var next: Unmanaged<JSShape>?
    var generation: UInt32 = 0
    var receiver: UInt32 = .max
    var slot: UInt32 = 0
    var hops: JSShapeHops = (0, 0, 0, 0, 0)
    var kind = Kind.none
    var depth: UInt8 = 0
    /// The chain must end after the last of `hops`.
    var endsChain = false

    var ownDataSlot: UInt32? { kind == .ownData ? slot : nil }

    /// The first of `hops`.
    @inline(__always)
    static func hops(of entry: UnsafePointer<JSWriteEntry>) -> UnsafePointer<UInt32> {
        assert(MemoryLayout<JSWriteEntry>.offset(of: \.hops) == hopsOffset)
        return (UnsafeRawPointer(entry) + hopsOffset).assumingMemoryBound(to: UInt32.self)
    }
}

/// What the assignments of one site do. A site that needs more than this holds takes the general path.
typealias JSWriteCache = JSSiteCache<JSWriteEntry>

/// What came of an assignment that had to be decided without running code.
private enum JSAssignmentOutcome {
    case done
    /// The caller calls this setter.
    case setter(JSValue)
    /// Nothing has changed, and the ordinary property machinery must decide.
    case undecided
}

extension JSObject {
    /// Adds a property if the first entry of a site does that for the shape of this object.
    @inline(__always)
    func addProperty(
        _ value: JSValue,
        by cache: UnsafeMutablePointer<JSWriteCache>,
        _ generation: UInt32
    ) -> Bool {
        JSWriteCache.whenFirst(cache, isOf: shapeID) { entry in
            guard entry.pointee.kind == .add,
                entry.pointee.generation == generation, let next = entry.pointee.next,
                let end = end(of: JSWriteEntry.hops(of: entry), depth: entry.pointee.depth),
                !entry.pointee.endsChain || end._withUnsafeGuaranteedRef({ $0.prototypeRef == nil })
            else { return false }
            next._withUnsafeGuaranteedRef { appendCached(value, reaching: $0) }
            return true
        }
    }

    /// Assigns a property as an entry for the shape of this object says, or returns nil if the entry
    /// does not apply.
    @inline(__always)
    fileprivate func assign(
        _ name: JSString,
        _ value: JSValue,
        by entry: UnsafePointer<JSWriteEntry>,
        _ generation: UInt32
    ) -> JSAssignmentOutcome? {
        guard let end = end(of: JSWriteEntry.hops(of: entry), depth: entry.pointee.depth) else { return nil }
        switch entry.pointee.kind {
        case .ownData:
            replaceCachedData(at: entry.pointee.slot, of: name, value)
            return .done
        case .add:
            guard entry.pointee.generation == generation, let next = entry.pointee.next,
                !entry.pointee.endsChain || end._withUnsafeGuaranteedRef({ $0.prototypeRef == nil })
            else { return nil }
            next._withUnsafeGuaranteedRef { appendCachedData(name, value, reaching: $0) }
            return .done
        case .setter:
            let setter = end._withUnsafeGuaranteedRef { $0.cachedSetter(at: entry.pointee.slot, of: name) }
            guard case .object = setter else { return .undecided }
            return .setter(setter)
        case .none: return nil
        }
    }
}

extension JSSiteCache<JSWriteEntry> {
    /// The setter of a cached accessor entry matching `object`, or nil if no cached setter entry applies
    /// (or if the accessor has no setter).
    @inline(__always)
    static func findSetter(_ cache: UnsafeMutablePointer<JSWriteCache>, of object: Unmanaged<JSObject>)
        -> Unmanaged<JSObject>?
    {
        object._withUnsafeGuaranteedRef { object in
            let shapeID = object.shapeID
            return firstMatch(cache, shapeID) { entry in
                guard entry.pointee.kind == .setter else { return nil }
                let depth = entry.pointee.depth
                let end: Unmanaged<JSObject>
                if depth == 0 {
                    end = Unmanaged.passUnretained(object)
                } else {
                    guard let reached = object.end(of: JSWriteEntry.hops(of: entry), depth: depth) else {
                        return nil
                    }
                    end = reached
                }
                let setter = end._withUnsafeGuaranteedRef { $0.cachedStorage(at: entry.pointee.slot + 1) }
                guard setter.isObject else { return nil }
                return setter.knownObject
            }
        }
    }
}

extension JSInterpreter {

    /// Assigns a named property of an object through the cache of a site. `name` is not an index and no
    /// other canonical number.
    ///
    /// The caller keeps the object alive until a setter runs. Out of line, and with the search in other
    /// functions, so that recursive setters reserve little stack space.
    @inline(never)
    func writeNamed(
        _ object: JSObject,
        _ name: JSString,
        _ packed: PackedASCII?,
        _ value: JSValue,
        _ cache: UnsafeMutablePointer<JSWriteCache>
    ) throws {
        if let proxy = object.proxy {
            let accepted = try set(proxy: proxy, .string(name), value, receiver: .object(object))
            if !accepted, strict { throw JSError.type("cannot assign to read-only property '\(name)'") }
            return
        }
        let generation = realm.shapes.generation.pointee
        let match = JSWriteCache.firstMatch(cache, object.shapeID) {
            object.assign(name, value, by: $0, generation)
        }
        switch match ?? assignUncached(object, name, packed, value, cache) {
        case .done: return
        case .setter(let setter):
            if case .object(let function) = setter {
                try callSetter(function, receiver: .object(object), value)
            } else {
                try put(.object(object), .string(name), value)
            }
        case .undecided: try put(.object(object), .string(name), value)
        }
    }

    @inline(never)
    private func assignUncached(
        _ object: JSObject,
        _ name: JSString,
        _ packed: PackedASCII?,
        _ value: JSValue,
        _ cache: UnsafeMutablePointer<JSWriteCache>
    ) -> JSAssignmentOutcome {
        if cache.pointee.isFull {
            cache.pointee.noteMiss()
            if cache.pointee.isFull {
                return assignOrdinaryData(object, name, packed: packed, value) ? .done : .undecided
            }
        }
        let (outcome, entry) = locateAndAssign(object, name, packed, value)
        if entry.kind != .none { cache.pointee.add(entry) }
        return outcome
    }

    /// Where `object` stores its own writable data property `name`, for every object of the shape that it
    /// has. Nil if it has no such property or its shape names no place.
    func locateWritableData(_ object: JSObject, _ name: JSString, _ packed: PackedASCII?) -> JSRememberedSlot?
    {
        executionState.pointee.cacheMisses &+= 1
        guard object.storesName(packed), let property = object.createdProperty(name, packed) else {
            return nil
        }
        let attributes = property.attributes
        guard attributes.isData, attributes.isDisjoint(with: [.host, .lazy]), attributes.contains(.writable),
            let shape = object.observedShapeID(absence: false)
        else { return nil }
        return JSRememberedSlot(shape: shape, slot: property.slot)
    }

    /// Assigns a property without a cache. The entry, unless its kind is `none`, does the same for
    /// other objects of the shape that this one had.
    private func locateAndAssign(
        _ object: JSObject,
        _ name: JSString,
        _ packed: PackedASCII?,
        _ value: JSValue
    ) -> (JSAssignmentOutcome, JSWriteEntry) {
        executionState.pointee.cacheMisses &+= 1
        var holder = object
        var depth = 0
        while true {
            guard holder.storesName(packed) else { return (.undecided, JSWriteEntry()) }
            if let property = holder.createdProperty(name, packed) {
                let attributes = property.attributes
                guard attributes.isDisjoint(with: [.host, .lazy]) else { return (.undecided, JSWriteEntry()) }
                if attributes.contains(.accessor) {
                    let setter = holder.cachedSetter(at: property.slot, of: name)
                    guard case .object = setter else { return (.undecided, JSWriteEntry()) }
                    return (.setter(setter), entry(object, .setter, slot: property.slot, depth: depth))
                }
                guard attributes.contains(.writable) else { return (.undecided, JSWriteEntry()) }
                guard depth == 0 else {
                    return add(name, value, to: object, depth: depth, endsChain: false)
                }
                object.replaceCachedData(at: property.slot, of: name, value)
                return (.done, entry(object, .ownData, slot: property.slot, depth: 0))
            }
            guard let next = prototype(of: holder) else {
                return add(name, value, to: object, depth: depth, endsChain: true)
            }
            holder = next
            depth += 1
        }
    }

    /// Adds a property that no object up to the one `depth` prototypes above objects to.
    private func add(_ name: JSString, _ value: JSValue, to object: JSObject, depth: Int, endsChain: Bool)
        -> (JSAssignmentOutcome, JSWriteEntry)
    {
        guard object.extensible else { return (.undecided, JSWriteEntry()) }
        // Another realm can free the shapes of its objects while the generation here stays the same, and
        // each dictionary goes its own way.
        guard object.realm === realm, !object.shape.isDictionary else {
            object.appendData(name, value)
            return (.done, JSWriteEntry())
        }
        var entry = entry(object, .add, slot: 0, depth: depth, endsChain: endsChain)
        object.appendData(name, value)
        // Adding can free shapes, so the number is read afterwards.
        entry.generation = realm.shapes.generation.pointee
        guard entry.generation != 0, !object.shape.isDictionary else { return (.done, JSWriteEntry()) }
        entry.next = .passUnretained(object.shape)
        return (.done, entry)
    }

    /// An entry for a lookup that ended `depth` prototypes above `object`. Its kind is `none` if one of
    /// the objects must not be cached, or not now.
    private func entry(
        _ object: JSObject,
        _ kind: JSWriteEntry.Kind,
        slot: UInt32,
        depth: Int,
        endsChain: Bool = false
    ) -> JSWriteEntry {
        guard let receiver = object.observedShapeID(absence: kind == .add || depth > 0),
            let hops = observedHops(of: object, depth: depth, endLacksName: endsChain)
        else { return JSWriteEntry() }
        return JSWriteEntry(
            receiver: receiver,
            slot: slot,
            hops: hops,
            kind: kind,
            depth: UInt8(depth),
            endsChain: endsChain
        )
    }
}
