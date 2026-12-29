/// The identities of the first prototypes of an object. Those that a cache entry does not use are 0.
typealias JSShapeHops = (UInt32, UInt32, UInt32, UInt32, UInt32)

/// What the cache of a site remembers about receivers of one shape.
protocol JSCacheEntry {
    init()
    var receiver: UInt32 { get }
    /// The identities of the first `depth` prototypes.
    var hops: JSShapeHops { get }
    var depth: UInt8 { get }
    /// The slot, if the receiver itself has the property and it is plain data.
    var ownDataSlot: UInt32? { get }
}

extension JSCacheEntry {
    /// Whether both apply to the same objects.
    fileprivate func matchesObjects(of other: Self) -> Bool {
        receiver == other.receiver && depth == other.depth && hops == other.hops
    }
}

/// Where a read of one name found the property for receivers of one shape.
///
/// An entry holds identities of shapes and a slot, never an object or a value. It applies while the
/// receiver and every object up to the holder have the identities, so nothing has to clear it when
/// objects change: an object that changes in a way that matters gets another identity.
struct JSReadEntry: JSCacheEntry {
    enum Kind: UInt8 {
        case none
        /// The slot of the last object holds the value.
        case data
        /// The slot of the last object holds the getter, or undefined without one.
        case getter
        /// No object of the chain has the property, and the last one has no prototype.
        case absent
    }

    private static let hopsOffset = 8

    var receiver: UInt32 = .max
    var slot: UInt32 = 0
    var hops: JSShapeHops = (0, 0, 0, 0, 0)
    var kind = Kind.none
    var depth: UInt8 = 0

    var ownDataSlot: UInt32? { kind == .data && depth == 0 ? slot : nil }

    /// The first of `hops`.
    @inline(__always)
    static func hops(of entry: UnsafePointer<JSReadEntry>) -> UnsafePointer<UInt32> {
        assert(MemoryLayout<JSReadEntry>.offset(of: \.hops) == hopsOffset)
        return (UnsafeRawPointer(entry) + hopsOffset).assumingMemoryBound(to: UInt32.self)
    }
}

/// What one site in the source has learned about the objects it reads or assigns a property of.
///
/// Own data properties of one shape, which most sites use, take one comparison. Four other entries
/// serve the rest.
struct JSSiteCache<Entry: JSCacheEntry> {
    static var maximumEntries: Int { 4 }

    var ownShape: UInt32 = .max
    var ownSlot: UInt32 = 0
    /// The entries after the first, allocated when there is a second one.
    private var more: UnsafeMutablePointer<Entry>?
    private var first = Entry()
    private var count: UInt8 = 0
    /// Uses that found the cache full, modulo 256.
    private var misses: UInt8 = 0

    var isFull: Bool { Int(count) == Self.maximumEntries }
    /// Whether the cache holds any entry beyond the fast monomorphic own-data slot.
    @_transparent var hasEntries: Bool { count > 0 }
    /// Whether the cache has allocated overflow entries beyond `first`.
    @_transparent var hasMore: Bool { more != nil }

    /// Compile-time byte offset of the inline `first` cache entry for JIT inherited-data lookup.
    static var jitFirstOffset: Int { MemoryLayout<Self>.offset(of: \.first)! }

    /// Snapshots cached entries for Tier-2 polymorphic speculation when the cache has not
    /// overflowed (`misses == 0`).
    func snapshotOverflowEntries() -> (entries: [Entry], overflowed: Bool) {
        if misses != 0 { return ([], true) }
        var result: [Entry] = []
        let n = Int(count)
        guard n > 0 else { return (result, false) }
        result.reserveCapacity(n)
        result.append(first)
        if let more, n > 1 {
            for idx in 0..<(n - 1) {
                result.append(more[idx])
            }
        }
        return (result, false)
    }

    /// The result of `body` for the entry that was added first, if it is one of a shape.
    @inline(__always)
    static func whenFirst(
        _ cache: UnsafeMutablePointer<Self>,
        isOf shapeID: UInt32,
        _ body: (UnsafePointer<Entry>) -> Bool
    ) -> Bool {
        cache.pointee.first.receiver == shapeID && withUnsafePointer(to: &cache.pointee.first, body)
    }

    /// The result of `body` for the first entry of a shape for which it is not nil.
    @inline(__always)
    static func firstMatch<Result>(
        _ cache: UnsafeMutablePointer<Self>,
        _ shapeID: UInt32,
        _ body: (UnsafePointer<Entry>) -> Result?
    ) -> Result? {
        if cache.pointee.first.receiver == shapeID,
            let result = withUnsafePointer(to: &cache.pointee.first, body)
        {
            return result
        }
        guard let more = cache.pointee.more else { return nil }
        for index in 0..<Int(cache.pointee.count) - 1 where more[index].receiver == shapeID {
            if let result = body(more + index) { return result }
        }
        return nil
    }

    /// Adds an entry, in place of the one for the same objects if there is one.
    mutating func add(_ entry: Entry) {
        if let slot = entry.ownDataSlot, ownShape == .max || ownShape == entry.receiver {
            (ownShape, ownSlot) = (entry.receiver, slot)
            return
        }
        if count > 0, first.matchesObjects(of: entry) {
            first = entry
            return
        }
        if let more {
            for index in 0..<Int(count) - 1 where more[index].matchesObjects(of: entry) {
                more[index] = entry
                return
            }
        }
        // The host can run scripts, and with them the same site, while it creates a value.
        guard !isFull else { return }
        if count == 0 {
            first = entry
        } else {
            let more = more ?? .allocate(capacity: Self.maximumEntries - 1)
            (more + Int(count) - 1).initialize(to: entry)
            self.more = more
        }
        count += 1
    }

    /// Counts a use that no entry of a full cache applied to. Every so often this empties the cache,
    /// because the shapes of its entries can be gone while the site meets others.
    mutating func noteMiss() {
        misses &+= 1
        if misses == 0 { removeAll() }
    }

    mutating func removeAll() {
        more?.deallocate()
        self = JSSiteCache()
    }
}

/// The places where the reads of one site found their property. A site that needs more than this holds
/// goes through `JSLookupCache`.
typealias JSReadCache = JSSiteCache<JSReadEntry>

/// The result of matching an object against a `JSReadCache` entry without falling back to a lookup.
struct JSReadHit {
    let kind: JSReadEntry.Kind
    let holder: Unmanaged<JSObject>
    let slot: UInt32
}

extension JSSiteCache<JSReadEntry> {
    /// The storage of the data property that the first entry of a cache finds for an object, on the
    /// object or on one of its prototypes, for a use that ends before any other code runs. Nil if the
    /// entry is for other objects or for another kind of property.
    @inline(__always)
    static func inheritedData(_ cache: UnsafeMutablePointer<Self>, of object: Unmanaged<JSObject>)
        -> UnsafeMutablePointer<JSValue>?
    {
        object._withUnsafeGuaranteedRef { object in
            guard cache.pointee.first.receiver == object.shapeID, cache.pointee.first.kind == .data else {
                return nil
            }
            return withUnsafePointer(to: &cache.pointee.first) { entry in
                object.end(of: JSReadEntry.hops(of: entry), depth: entry.pointee.depth)?
                    ._withUnsafeGuaranteedRef { $0.cachedStorage(at: entry.pointee.slot) }
            }
        }
    }

    /// Whether the first entry of a cache proves that the property is absent on `object` and its chain.
    @inline(__always)
    static func isFirstAbsent(_ cache: UnsafeMutablePointer<Self>, of object: Unmanaged<JSObject>) -> Bool {
        object._withUnsafeGuaranteedRef { object in
            guard cache.pointee.first.receiver == object.shapeID, cache.pointee.first.kind == .absent else {
                return false
            }
            return withUnsafePointer(to: &cache.pointee.first) { entry in
                guard let end = object.end(of: JSReadEntry.hops(of: entry), depth: entry.pointee.depth) else {
                    return false
                }
                return end._withUnsafeGuaranteedRef { $0.prototypeRef == nil }
            }
        }
    }

    /// Matches `object` against `first` and any polymorphic overflow entries in `more`.
    @inline(__always)
    static func findEntry(_ cache: UnsafeMutablePointer<Self>, of object: Unmanaged<JSObject>) -> JSReadHit? {
        object._withUnsafeGuaranteedRef { object in
            let shapeID = object.shapeID
            return firstMatch(cache, shapeID) { entry in
                let kind = entry.pointee.kind
                guard kind != .none else { return nil }
                let depth = entry.pointee.depth
                let end: Unmanaged<JSObject>
                if depth == 0 {
                    end = Unmanaged.passUnretained(object)
                } else {
                    guard let reached = object.end(of: JSReadEntry.hops(of: entry), depth: depth) else {
                        return nil
                    }
                    end = reached
                }
                if kind == .absent, end._withUnsafeGuaranteedRef({ $0.prototypeRef != nil }) { return nil }
                return JSReadHit(kind: kind, holder: end, slot: entry.pointee.slot)
            }
        }
    }

    /// The storage of a cached data property across `ownShape`, `first`, and polymorphic overflow entries.
    @inline(__always)
    static func findData(_ cache: UnsafeMutablePointer<Self>, of object: Unmanaged<JSObject>)
        -> UnsafeMutablePointer<JSValue>?
    {
        object._withUnsafeGuaranteedRef { object in
            let shapeID = object.shapeID
            if shapeID == cache.pointee.ownShape { return object.cachedStorage(at: cache.pointee.ownSlot) }
            return firstMatch(cache, shapeID) { entry in
                guard entry.pointee.kind == .data else { return nil }
                let depth = entry.pointee.depth
                let end: Unmanaged<JSObject>
                if depth == 0 {
                    end = Unmanaged.passUnretained(object)
                } else {
                    guard let reached = object.end(of: JSReadEntry.hops(of: entry), depth: depth) else {
                        return nil
                    }
                    end = reached
                }
                return end._withUnsafeGuaranteedRef { $0.cachedStorage(at: entry.pointee.slot) }
            }
        }
    }
}

/// Places of properties by shape and name, for reads without a cache of their own and for sites that
/// read more shapes than theirs holds. Each line holds the last read that belongs on it.
struct JSLookupCache {
    struct Line {
        var name = PackedASCII()
        var entry = JSReadEntry()
    }

    private static let count = 512
    private let lines: UnsafeMutablePointer<Line>

    init() {
        lines = .allocate(capacity: Self.count)
        lines.initialize(repeating: Line(), count: Self.count)
    }

    func deallocate() { lines.deallocate() }

    /// The line for a name of `object`. Objects of one shape can have different prototypes, so the
    /// shape of the prototype also chooses.
    @inline(__always)
    func line(_ name: PackedASCII, of object: JSObject) -> UnsafeMutablePointer<Line> {
        let own = object.shapeID &* 0x9E37_79B1
        let inherited = (object.prototype?.shapeID ?? 0) &* 0x85EB_CA77
        return lines + ((name.hash ^ Int((own ^ inherited) >> 16)) & (Self.count - 1))
    }
}

/// Where objects of one shape have a data property that the engine looks up again and again.
struct JSRememberedSlot {
    var shape: UInt32 = .max
    var slot: UInt32 = 0
}

/// What looking up a name on an object and its prototypes came to.
enum JSFoundProperty {
    /// The value of a data property, or undefined without a property.
    case value(JSValue)
    /// A getter, or undefined for an accessor without one.
    case getter(JSValue)
    /// The lookup has reached this object, and the ordinary property machinery must decide from there.
    case undecided(Unmanaged<JSObject>)
}

extension JSObject {
    /// Raw result of looking up a symbol property directly in `shape.table` without copying
    /// `JSShapeKey` or constructing `JSProperty` or retaining `JSValue`.
    struct SymbolSlot {
        enum Kind: UInt8 { case absent, data, getter, undecided }
        let kind: Kind
        let slot: UInt32
        static let absent = SymbolSlot(kind: .absent, slot: 0)
        static let undecided = SymbolSlot(kind: .undecided, slot: 0)
    }

    /// Looks up an own symbol property directly in `shape.table`, avoiding `JSShapeKey` enum copies,
    /// ARC churn, and `JSProperty` construction.
    @inline(__always)
    func ownSymbolSlot(_ symbol: JSSymbol) -> SymbolSlot {
        guard hasStoredSymbols else { return .absent }
        guard !isProxy else { return .undecided }
        let visible = Int(shape.count)
        let target = Unmanaged.passUnretained(symbol).toOpaque()
        let table = shape.table
        return table.keys.withUnsafeBufferPointer { keys in
            table.properties.withUnsafeBufferPointer { properties in
                let count = min(visible, keys.count)
                var index = 0
                while index < count {
                    if case .symbol(let candidate) = keys[index],
                        Unmanaged.passUnretained(candidate).toOpaque() == target
                    {
                        let property = properties[index]
                        let attributes = property.attributes
                        if attributes.contains(.removed) { return .absent }
                        if attributes.isData { return SymbolSlot(kind: .data, slot: property.slot) }
                        if attributes.contains(.accessor) {
                            return SymbolSlot(kind: .getter, slot: property.slot)
                        }
                        return .undecided
                    }
                    index &+= 1
                }
                return .absent
            }
        }
    }

    /// The object that `depth` prototypes with the identities `hops` lead to, or nil if the chain is
    /// another one.
    @inline(__always)
    func end(of hops: UnsafePointer<UInt32>, depth: UInt8) -> Unmanaged<JSObject>? {
        var object = Unmanaged.passUnretained(self)
        var hop = hops
        var remaining = depth
        while remaining > 0 {
            guard let next = object._withUnsafeGuaranteedRef({ $0.prototypeRef }),
                next._withUnsafeGuaranteedRef({ $0.shapeID }) == hop.pointee
            else { return nil }
            object = next
            hop += 1
            remaining -= 1
        }
        return object
    }

    /// What an entry for the shape of this object finds, or nil if it does not apply.
    @inline(__always)
    fileprivate func found(by entry: UnsafePointer<JSReadEntry>, _ name: JSString) -> JSFoundProperty? {
        guard let end = end(of: JSReadEntry.hops(of: entry), depth: entry.pointee.depth) else { return nil }
        return end._withUnsafeGuaranteedRef { holder in
            switch entry.pointee.kind {
            case .data: return .value(holder.cachedValue(at: entry.pointee.slot, of: name))
            case .getter: return .getter(holder.cachedValue(at: entry.pointee.slot, of: name))
            case .absent: return holder.prototypeRef == nil ? .value(.undefined) : nil
            case .none: return nil
            }
        }
    }

    /// The value at a remembered place, or nil if the place belongs to another shape.
    @inline(__always)
    func value(at place: JSRememberedSlot) -> JSValue? {
        shapeID == place.shape ? cachedValue(at: place.slot) : nil
    }

    /// The storage pointer at a remembered place, or nil if the place belongs to another shape.
    /// Valid only until any code that can mutate this object runs.
    @inline(__always)
    func valuePointer(at place: JSRememberedSlot) -> UnsafePointer<JSValue>? {
        shapeID == place.shape ? UnsafePointer(cachedStorage(at: place.slot)) : nil
    }
}

extension JSInterpreter {
    /// Reads a named property of an object through the cache of a site. `name` is not an index and
    /// no other canonical number.
    ///
    /// The caller keeps the object alive until a getter runs. Out of line, and with the search in
    /// other functions, so that recursive getters reserve little stack space.
    @inline(never)
    func readNamed(
        _ object: JSObject,
        _ name: JSString,
        _ packed: PackedASCII?,
        _ cache: UnsafeMutablePointer<JSReadCache>
    ) throws -> JSValue {
        if let proxy = object.proxy {
            return try get(proxy: proxy, .string(name), receiver: .object(object))
        }
        switch lookUp(object, name, packed, cache) {
        case .value(let value): return value
        case .getter(let getter): return try callGetter(getter, receiver: .object(object))
        case .undecided(let holder):
            return try get(
                holder.takeUnretainedValue(),
                .string(name),
                receiver: .object(object),
                packed: packed
            )
        }
    }

    /// Reads a named property that a primitive value inherits from `prototype`.
    @inline(never)
    func readNamed(
        of receiver: JSValue,
        from prototype: JSObject,
        _ name: JSString,
        _ packed: PackedASCII?,
        _ cache: UnsafeMutablePointer<JSReadCache>
    ) throws -> JSValue {
        if prototype.shapeID == cache.pointee.ownShape {
            return prototype.cachedValue(at: cache.pointee.ownSlot, of: name)
        }
        return try finish(lookUp(prototype, name, packed, cache), name, packed, receiver: receiver)
    }

    /// Reads a named property of an object through the cache that all sites share.
    @inline(never)
    func getNamed(
        _ object: JSObject,
        _ name: JSString,
        packed: PackedASCII,
        receiver: JSValue
    ) throws -> JSValue {
        if object.kind == .array, Self.packedEqual(packed, .length), !object.isProxy {
            return .number(Double(object.arrayLength))
        }
        return try finish(lookUp(object, name, packed), name, packed, receiver: receiver)
    }

    @inline(__always)
    private func finish(
        _ found: JSFoundProperty,
        _ name: JSString,
        _ packed: PackedASCII?,
        receiver: JSValue
    ) throws -> JSValue {
        switch found {
        case .value(let value): return value
        case .getter(let getter): return try callGetter(getter, receiver: receiver)
        case .undecided(let holder):
            return try get(holder.takeUnretainedValue(), .string(name), receiver: receiver, packed: packed)
        }
    }

    struct SymbolChainSlot {
        let kind: JSObject.SymbolSlot.Kind
        let holder: Unmanaged<JSObject>?
        let slot: UInt32
        static var absent: SymbolChainSlot { SymbolChainSlot(kind: .absent, holder: nil, slot: 0) }
    }

    /// Walks `object` and its prototype chain looking for `symbol` without retaining `JSObject` or
    /// copying `JSValue`. Caller keeps `object` alive until reading `holder`'s slot.
    @inline(__always)
    func lookupSymbolSlot(_ object: JSObject, _ symbol: JSSymbol) -> SymbolChainSlot {
        var current = Unmanaged.passUnretained(object)
        while true {
            let result = current._withUnsafeGuaranteedRef {
                holder -> (JSObject.SymbolSlot, Unmanaged<JSObject>?) in
                if holder.isProxy { return (.undecided, nil) }
                let found = holder.ownSymbolSlot(symbol)
                if found.kind != .absent { return (found, nil) }
                if let next = holder.prototypeRef { return (found, next) }
                return (found, nil)
            }
            switch result.0.kind {
            case .absent:
                guard let next = result.1 else { return .absent }
                current = next
            case .data, .getter, .undecided:
                return SymbolChainSlot(kind: result.0.kind, holder: current, slot: result.0.slot)
            }
        }
    }

    /// Reads a symbol property of an object and its prototype chain without `JSShapeKey` / `JSProperty`
    /// overhead. Falls back to `get` for proxies, host accessors, or lazy properties.
    @inline(__always)
    func readSymbol(_ object: JSObject, _ symbol: JSSymbol, receiver: JSValue) throws -> JSValue {
        let found = lookupSymbolSlot(object, symbol)
        switch found.kind {
        case .absent: return .undefined
        case .data:
            return found.holder.unsafelyUnwrapped._withUnsafeGuaranteedRef { $0.cachedValue(at: found.slot) }
        case .getter:
            let getter = found.holder.unsafelyUnwrapped._withUnsafeGuaranteedRef {
                $0.cachedValue(at: found.slot)
            }
            return try callGetter(getter, receiver: receiver)
        case .undecided:
            return try get(
                found.holder.unsafelyUnwrapped.takeUnretainedValue(),
                .symbol(symbol),
                receiver: receiver
            )
        }
    }

    private func callGetter(_ getter: JSValue, receiver: JSValue) throws -> JSValue {
        guard case .object(let getter) = getter else { return .undefined }
        return try callAccessor(getter, receiver: receiver)
    }

    @inline(__always)
    private func lookUp(
        _ object: JSObject,
        _ name: JSString,
        _ packed: PackedASCII?,
        _ cache: UnsafeMutablePointer<JSReadCache>
    ) -> JSFoundProperty {
        if object.isProxy { return .undecided(.passUnretained(object)) }
        let match = JSReadCache.firstMatch(cache, object.shapeID) { object.found(by: $0, name) }
        return match ?? lookUpUncached(object, name, packed, cache)
    }

    @inline(never)
    private func lookUpUncached(
        _ object: JSObject,
        _ name: JSString,
        _ packed: PackedASCII?,
        _ cache: UnsafeMutablePointer<JSReadCache>
    ) -> JSFoundProperty {
        if cache.pointee.isFull {
            cache.pointee.noteMiss()
            if cache.pointee.isFull {
                if let packed { return lookUp(object, name, packed) }
                return locate(object, name, packed).found
            }
        }
        let (found, entry) = locate(object, name, packed)
        if entry.kind != .none { cache.pointee.add(entry) }
        return found
    }

    /// Looks a name up through the cache that all sites share.
    private func lookUp(_ object: JSObject, _ name: JSString, _ packed: PackedASCII) -> JSFoundProperty {
        let line = lookupCache.line(packed, of: object)
        if line.pointee.entry.receiver == object.shapeID, Self.packedEqual(line.pointee.name, packed),
            let found = withUnsafePointer(to: &line.pointee.entry, { object.found(by: $0, name) })
        {
            return found
        }
        let (found, entry) = locate(object, name, packed)
        if entry.kind != .none {
            // The objects can have received their identities just now.
            lookupCache.line(packed, of: object).pointee = JSLookupCache.Line(name: packed, entry: entry)
        }
        return found
    }

    /// Looks a name up without a cache. The entry, unless its kind is `none`, finds the same again.
    @inline(never)
    private func locate(_ object: JSObject, _ name: JSString, _ packed: PackedASCII?) -> (
        found: JSFoundProperty, entry: JSReadEntry
    ) {
        executionState.pointee.cacheMisses &+= 1
        var holder = object
        var depth = 0
        while true {
            guard holder.storesName(packed) else { return (.undecided(.passUnretained(holder)), .init()) }
            if let property = holder.createdProperty(name, packed) {
                guard property.attributes.isDisjoint(with: [.host, .lazy]) else {
                    return (.undecided(.passUnretained(holder)), .init())
                }
                let kind = property.attributes.contains(.accessor) ? JSReadEntry.Kind.getter : .data
                let value = holder.cachedValue(at: property.slot, of: name)
                return (
                    kind == .getter ? .getter(value) : .value(value),
                    entry(object, kind, slot: property.slot, depth: depth)
                )
            }
            guard let next = prototype(of: holder) else {
                return (.value(.undefined), entry(object, .absent, slot: 0, depth: depth))
            }
            holder = next
            depth += 1
        }
    }

    /// An entry for a property that ends the lookup `depth` prototypes above `object`. Its kind is
    /// `none` if one of the objects must not be cached, or not now.
    private func entry(_ object: JSObject, _ kind: JSReadEntry.Kind, slot: UInt32, depth: Int)
        -> JSReadEntry
    {
        guard let receiver = object.observedShapeID(absence: depth > 0 || kind == .absent),
            let hops = observedHops(of: object, depth: depth, endLacksName: kind == .absent)
        else { return JSReadEntry() }
        return JSReadEntry(receiver: receiver, slot: slot, hops: hops, kind: kind, depth: UInt8(depth))
    }

    /// The identities of the first `depth` prototypes of an object for a cache entry, or nil if there
    /// must be none. Every prototype before the last lacks the name that is looked up.
    func observedHops(of object: JSObject, depth: Int, endLacksName: Bool) -> JSShapeHops? {
        // As many as fit. Longer chains are not cached.
        guard depth <= 5 else { return nil }
        var hops: JSShapeHops = (0, 0, 0, 0, 0)
        var holder = object
        for index in 0..<depth {
            guard let next = holder.prototype,
                let id = next.observedShapeID(absence: index < depth - 1 || endLacksName)
            else { return nil }
            withUnsafeMutableBytes(of: &hops) { $0.bindMemory(to: UInt32.self)[index] = id }
            holder = next
        }
        return hops
    }

    // MARK: Remembered places

    /// Finds an own data property, and the place to remember for `value(at:)`. The place matches no
    /// object if the property must not be cached now.
    @inline(never)
    func locateData(_ object: JSObject, _ key: JSShapeKey) -> (value: JSValue, place: JSRememberedSlot)? {
        executionState.pointee.cacheMisses &+= 1
        guard let property = object.exposedProperty(key), property.attributes.isData else { return nil }
        let shape = object.observedShapeID(absence: false) ?? .max
        return (
            object.cachedValue(at: property.slot),
            JSRememberedSlot(shape: shape, slot: property.slot)
        )
    }

    /// The value of an own data property, whose place is kept at `place`.
    @inline(__always)
    func data(
        of object: JSObject,
        _ key: @autoclosure () -> JSShapeKey,
        _ place: UnsafeMutablePointer<JSRememberedSlot>
    ) -> JSValue? {
        if let value = object.value(at: place.pointee) { return value }
        guard let located = locateData(object, key()) else { return nil }
        place.pointee = located.place
        return located.value
    }
}
