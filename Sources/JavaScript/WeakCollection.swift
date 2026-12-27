import Darwin
import Synchronization

/// Which weak collections have an entry for an object or a symbol, for the whole process.
///
/// A key ends when its last reference goes, on whichever thread that happens, and takes its entries with
/// it. So there never is an entry whose key is gone, and nothing has to look for one. While there are few
/// collections with entries, each of them is asked for a key that ends. For more of them a table has the
/// collections of each key. A lock protects all this and the entries of all weak collections.
enum JSWeakKeys {
    /// Stands for a collection in the table, and outlives it for as long as the table mentions it.
    struct Owner {
        /// Nil when the collection is gone or empty.
        var collection: Unmanaged<JSWeakCollection>?
        /// The number of lines of the table.
        var lines = 0
    }

    private struct Line {
        /// The address of the key, or 0.
        var key: UInt
        var owner: UnsafeMutablePointer<Owner>
    }

    /// With more collections than this there is a table.
    private static let fewOwners = 6

    /// A table of lines in which each is at the first free place from the one that its key chooses. One key
    /// has a line for each collection.
    private struct Table {
        var lines = UnsafeMutablePointer<Line>(bitPattern: 8).unsafelyUnwrapped
        var capacity = 0
        var count = 0
        /// The collections with entries, as long as the table has no lines for them.
        var owners: [UnsafeMutablePointer<Owner>] = []
        /// The number of collections with entries.
        var ownerCount = 0
        var hasLines = false
    }

    nonisolated(unsafe) private static let table: UnsafeMutablePointer<Table> = {
        let table = UnsafeMutablePointer<Table>.allocate(capacity: 1)
        table.initialize(to: Table())
        return table
    }()

    nonisolated(unsafe) fileprivate static let lock: UnsafeMutablePointer<os_unfair_lock> = {
        let lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        return lock
    }()

    @inline(__always)
    static func place(_ key: UInt, in capacity: Int) -> Int {
        Int(JSValueKey.mix(UInt64(key))) & (capacity &- 1)
    }

    /// A collection that is about to have its first entry. The caller has the lock.
    fileprivate static func open(_ collection: JSWeakCollection) -> UnsafeMutablePointer<Owner> {
        let owner = UnsafeMutablePointer<Owner>.allocate(capacity: 1)
        owner.initialize(to: Owner(collection: .passUnretained(collection)))
        table.pointee.ownerCount += 1
        guard !table.pointee.hasLines else { return owner }
        table.pointee.owners.append(owner)
        guard table.pointee.owners.count > fewOwners else { return owner }
        table.pointee.hasLines = true
        for owner in table.pointee.owners {
            owner.pointee.collection?._withUnsafeGuaranteedRef { collection in
                collection.forEachKey { insert($0, owner) }
            }
        }
        table.pointee.owners = []
        return owner
    }

    /// Notes that a collection has an entry for a key. The caller has the lock.
    @inline(__always)
    static func insert(_ key: UInt, _ owner: UnsafeMutablePointer<Owner>) {
        if table.pointee.hasLines { addLine(key, owner) }
    }

    private static func addLine(_ key: UInt, _ owner: UnsafeMutablePointer<Owner>) {
        let table = table
        if table.pointee.count * 4 >= table.pointee.capacity * 3 { grow() }
        var place = place(key, in: table.pointee.capacity)
        while table.pointee.lines[place].key != 0 { place = (place &+ 1) & (table.pointee.capacity &- 1) }
        table.pointee.lines[place] = Line(key: key, owner: owner)
        table.pointee.count += 1
        owner.pointee.lines += 1
    }

    private static func grow() {
        let old = table.pointee
        var count = 0
        for index in 0..<old.capacity where old.lines[index].key != 0 {
            // A collection that is gone has left its lines here.
            if old.lines[index].owner.pointee.collection == nil {
                releaseLine(of: old.lines[index].owner)
                old.lines[index].key = 0
            } else {
                count += 1
            }
        }
        var capacity = 64
        while capacity < count * 2 { capacity *= 2 }
        let lines = UnsafeMutableRawPointer.allocate(
            byteCount: capacity * MemoryLayout<Line>.stride,
            alignment: MemoryLayout<Line>.alignment
        )
        lines.initializeMemory(as: UInt8.self, repeating: 0, count: capacity * MemoryLayout<Line>.stride)
        let new = lines.assumingMemoryBound(to: Line.self)
        for index in 0..<old.capacity where old.lines[index].key != 0 {
            var place = place(old.lines[index].key, in: capacity)
            while new[place].key != 0 { place = (place &+ 1) & (capacity &- 1) }
            new[place] = old.lines[index]
        }
        if old.capacity > 0 { old.lines.deallocate() }
        table.pointee.lines = new
        table.pointee.capacity = capacity
        table.pointee.count = count
    }

    private static func releaseLine(of owner: UnsafeMutablePointer<Owner>) {
        owner.pointee.lines -= 1
        if owner.pointee.lines == 0, owner.pointee.collection == nil { owner.deallocate() }
    }

    /// Removes the line at `place`, and moves others back that it had displaced.
    private static func removeLine(at place: Int) {
        let (lines, mask) = (table.pointee.lines, table.pointee.capacity - 1)
        var hole = place
        var next = (hole + 1) & mask
        while lines[next].key != 0 {
            let home = Self.place(lines[next].key, in: mask + 1)
            if (next &- home) & mask >= (next &- hole) & mask {
                lines[hole] = lines[next]
                hole = next
            }
            next = (next + 1) & mask
        }
        lines[hole].key = 0
        table.pointee.count -= 1
        // The storage for very many keys goes with them.
        if table.pointee.count == 0, table.pointee.capacity > 1024 { freeLines() }
    }

    private static func freeLines() {
        guard table.pointee.capacity > 0 else { return }
        table.pointee.lines.deallocate()
        table.pointee.capacity = 0
        table.pointee.count = 0
    }

    /// Notes that a collection has lost its entry for a key. The caller has the lock.
    static func remove(_ key: UInt, _ owner: UnsafeMutablePointer<Owner>) {
        guard table.pointee.count > 0 else { return }
        var place = place(key, in: table.pointee.capacity)
        while table.pointee.lines[place].key != 0 {
            let line = table.pointee.lines[place]
            if line.key == key, line.owner == owner {
                removeLine(at: place)
                return releaseLine(of: owner)
            }
            place = (place + 1) & (table.pointee.capacity - 1)
        }
    }

    /// Removes all table lines for `key` into `values`. The caller has the lock.
    private static func removeLines(of key: UInt, into values: inout [JSValue]) {
        var place = place(key, in: table.pointee.capacity)
        while table.pointee.count > 0, table.pointee.lines[place].key != 0 {
            let line = table.pointee.lines[place]
            guard line.key == key else {
                place = (place + 1) & (table.pointee.capacity - 1)
                continue
            }
            removeLine(at: place)
            if let collection = line.owner.pointee.collection {
                collection._withUnsafeGuaranteedRef { $0.takeValue(of: key, into: &values) }
            }
            releaseLine(of: line.owner)
        }
    }

    /// Takes the entries for a key that is about to be destroyed out of all collections. Returns their
    /// values, apart from numbers and the like, which the caller releases.
    static func end(_ key: UnsafeMutableRawPointer) -> [JSValue] {
        let key = UInt(bitPattern: key)
        var values: [JSValue] = []
        os_unfair_lock_lock(lock)
        if table.pointee.ownerCount > 0 {
            if !table.pointee.hasLines {
                table.pointee.owners.withUnsafeBufferPointer { owners in
                    for index in 0..<owners.count {
                        owners[index].pointee.collection?._withUnsafeGuaranteedRef {
                            $0.takeValue(of: key, into: &values)
                        }
                    }
                }
            } else if table.pointee.count > 0 {
                removeLines(of: key, into: &values)
            }
        }
        os_unfair_lock_unlock(lock)
        return values
    }

    /// Removes weak entries for every object in `keys` whose reference in the caller's batch is the only
    /// one. Checking uniqueness under `JSWeakKeys.lock` prevents racing with `tryRetain` in cycle
    /// collection, and clearing `isWeakKey` lets each object's subsequent `deinit` skip locking again.
    static func end(_ keys: UnsafeBufferPointer<Unmanaged<JSObject>>) {
        guard !keys.isEmpty else { return }
        var values: [JSValue] = []
        withUnsafeTemporaryAllocation(of: UInt.self, capacity: keys.count) { dying in
            var dyingCount = 0
            os_unfair_lock_lock(lock)
            for index in 0..<keys.count {
                let ref = keys[index]
                guard ref.isOnlyReference else { continue }
                ref._withUnsafeGuaranteedRef { $0.isWeakKey = false }
                dying[dyingCount] = UInt(bitPattern: ref.toOpaque())
                dyingCount += 1
            }
            if dyingCount > 0, table.pointee.ownerCount > 0 {
                if !table.pointee.hasLines {
                    table.pointee.owners.withUnsafeBufferPointer { owners in
                        for ownerIndex in 0..<owners.count {
                            guard let collection = owners[ownerIndex].pointee.collection else { continue }
                            collection._withUnsafeGuaranteedRef { collection in
                                guard collection.count > 0 else { return }
                                for keyIndex in 0..<dyingCount {
                                    collection.takeValue(of: dying[keyIndex], into: &values)
                                    if collection.count == 0 { break }
                                }
                            }
                        }
                    }
                } else {
                    for keyIndex in 0..<dyingCount where table.pointee.count > 0 {
                        removeLines(of: dying[keyIndex], into: &values)
                    }
                }
            }
            os_unfair_lock_unlock(lock)
        }
        JSThreadHeap.release(values, ofWeakCollection: true)
    }

    /// Forgets a collection that is gone or empty.
    static func close(_ owner: UnsafeMutablePointer<Owner>) {
        os_unfair_lock_lock(lock)
        owner.pointee.collection = nil
        table.pointee.ownerCount -= 1
        if !table.pointee.hasLines {
            table.pointee.owners.removeAll { $0 == owner }
            owner.deallocate()
        } else if table.pointee.ownerCount > 0 {
            if owner.pointee.lines == 0 { owner.deallocate() }
        } else {
            // Nothing has an entry, so every line is that of a collection that is gone.
            if owner.pointee.lines == 0 { owner.deallocate() }
            for place in 0..<table.pointee.capacity where table.pointee.lines[place].key != 0 {
                releaseLine(of: table.pointee.lines[place].owner)
            }
            freeLines()
            table.pointee.hasLines = false
        }
        os_unfair_lock_unlock(lock)
    }
}

/// The `[[WeakMapData]]` or `[[WeakSetData]]` of a weak collection.
///
/// It has the addresses of its keys and no reference to them. `JSWeakKeys` removes the entry of a key that
/// ends before anything else can have its address.
final class JSWeakCollection {
    let isSet: Bool
    /// The addresses of the keys, each at the first free place from the one that its hash chooses. 0 is free.
    private var keys = UnsafeMutablePointer<UInt>(bitPattern: 8).unsafelyUnwrapped
    /// The values of a `WeakMap` in the places of their keys.
    private var values = UnsafeMutablePointer<JSValue>(bitPattern: 8).unsafelyUnwrapped
    private var capacity = 0
    fileprivate var count = 0
    private var owner: UnsafeMutablePointer<JSWeakKeys.Owner>?
    private let lock = JSWeakKeys.lock

    /// Whether a value is or was an object. Without one the collection cannot be part of a reference cycle.
    private(set) var holdsObjects = false
    /// The `WeakMap` or `WeakSet` for as long as it exists. The realm has to find it once there is an object.
    var holder: Unmanaged<JSObject>?

    init(isSet: Bool) { self.isSet = isSet }

    deinit { removeAll() }

    /// The address of an object or a symbol, or 0.
    @inline(__always)
    private static func address(_ key: UnsafePointer<JSValue>) -> UInt {
        if key.isObject { return UInt(bitPattern: key.knownObject.toOpaque()) }
        guard case .symbol(let symbol) = key.pointee else { return 0 }
        return UInt(bitPattern: Unmanaged.passUnretained(symbol).toOpaque())
    }

    /// Returns the place of a key, or a negative number.
    @inline(__always)
    private func find(_ key: UInt) -> Int {
        guard count > 0, key != 0 else { return -1 }
        var place = JSWeakKeys.place(key, in: capacity)
        while keys[place] != 0 {
            if keys[place] == key { return place }
            place = (place &+ 1) & (capacity &- 1)
        }
        return -1
    }

    @inline(__always)
    private static func isMarkedWeakKey(_ key: UnsafePointer<JSValue>) -> Bool {
        if key.isObject {
            return key.knownObject._withUnsafeGuaranteedRef { $0.isWeakKey }
        }
        guard case .symbol(let symbol) = key.pointee else { return false }
        return symbol.isWeakKey.load(ordering: .relaxed)
    }

    @inline(__always)
    func contains(_ key: UnsafePointer<JSValue>) -> Bool {
        guard Self.isMarkedWeakKey(key) else { return false }
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return find(Self.address(key)) >= 0
    }

    /// Stores a copy of the value of a `WeakMap` in memory without one. Returns false if there is none.
    @inline(__always)
    func copyValue(for key: UnsafePointer<JSValue>, to result: UnsafeMutablePointer<JSValue>) -> Bool {
        guard Self.isMarkedWeakKey(key) else { return false }
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let place = find(Self.address(key))
        guard place >= 0 else { return false }
        result.initializeCopy(of: values + place)
        return true
    }

    /// Adds an entry or gives it another value, which a `WeakSet` ignores.
    func set(_ key: UnsafePointer<JSValue>, _ value: UnsafePointer<JSValue>) {
        let address = Self.address(key)
        guard address != 0 else { return }
        if key.isObject {
            key.knownObject._withUnsafeGuaranteedRef {
                if !$0.isWeakKey { $0.isWeakKey = true }
            }
        } else if case .symbol(let symbol) = key.pointee {
            if !symbol.isWeakKey.load(ordering: .relaxed) {
                symbol.isWeakKey.store(true, ordering: .relaxed)
            }
        }
        var previous = JSValue.undefined
        os_unfair_lock_lock(lock)
        var place = -1
        var existing = false
        if count > 0 {
            let mask = capacity &- 1
            var probe = JSWeakKeys.place(address, in: capacity)
            while true {
                let stored = keys[probe]
                if stored == address {
                    place = probe
                    existing = true
                    break
                }
                if stored == 0 {
                    place = probe
                    break
                }
                probe = (probe &+ 1) & mask
            }
        }
        if existing {
            if !isSet { swap(&previous, &values[place]) }
        } else {
            let owner = currentOwner()
            if count * 4 >= capacity * 3 {
                grow()
                place = -1
            }
            if place < 0 {
                let mask = capacity &- 1
                place = JSWeakKeys.place(address, in: capacity)
                while keys[place] != 0 { place = (place &+ 1) & mask }
            }
            keys[place] = address
            count += 1
            JSWeakKeys.insert(address, owner)
        }
        if !isSet { (values + place).initializeCopy(of: value) }
        os_unfair_lock_unlock(lock)
        if !isSet, value.isObject, !holdsObjects {
            holdsObjects = true
            holder?._withUnsafeGuaranteedRef { $0.registerInRealm() }
        }
        withExtendedLifetime(previous) {}
    }

    private func currentOwner() -> UnsafeMutablePointer<JSWeakKeys.Owner> {
        if let owner { return owner }
        let new = JSWeakKeys.open(self)
        owner = new
        return new
    }

    /// Calls `body` with the address of each key. The caller has the lock.
    fileprivate func forEachKey(_ body: (UInt) -> Void) {
        for place in 0..<capacity where keys[place] != 0 { body(keys[place]) }
    }

    private func grow() {
        let (oldKeys, oldValues, oldCapacity) = (keys, values, capacity)
        capacity = max(16, capacity * 2)
        if isSet {
            guard let allocated = calloc(capacity, MemoryLayout<UInt>.stride) else {
                fatalError("no memory for weak collection keys")
            }
            keys = allocated.assumingMemoryBound(to: UInt.self)
        } else {
            // Single allocation: values first (16-byte aligned), zeroed keys immediately after.
            let bytesPerEntry = MemoryLayout<JSValue>.stride + MemoryLayout<UInt>.stride
            guard let allocated = calloc(capacity, bytesPerEntry) else {
                fatalError("no memory for weak collection storage")
            }
            values = allocated.assumingMemoryBound(to: JSValue.self)
            keys = (allocated + capacity * MemoryLayout<JSValue>.stride).assumingMemoryBound(to: UInt.self)
        }
        let mask = capacity &- 1
        for old in 0..<oldCapacity where oldKeys[old] != 0 {
            var place = JSWeakKeys.place(oldKeys[old], in: capacity)
            while keys[place] != 0 { place = (place &+ 1) & mask }
            keys[place] = oldKeys[old]
            if !isSet { (values + place).moveInitialize(from: oldValues + old, count: 1) }
        }
        if oldCapacity > 0 {
            Darwin.free(isSet ? UnsafeMutableRawPointer(oldKeys) : UnsafeMutableRawPointer(oldValues))
        }
    }

    /// Takes out the value at a place, frees the place and moves other entries back that it had displaced.
    private func take(at place: Int) -> JSValue {
        let taken = isSet ? JSValue.undefined : (values + place).move()
        let mask = capacity - 1
        var hole = place
        var next = (hole + 1) & mask
        while keys[next] != 0 {
            let home = JSWeakKeys.place(keys[next], in: capacity)
            if (next &- home) & mask >= (next &- hole) & mask {
                keys[hole] = keys[next]
                if !isSet { (values + hole).moveInitialize(from: values + next, count: 1) }
                hole = next
            }
            next = (next + 1) & mask
        }
        keys[hole] = 0
        count -= 1
        return taken
    }

    /// Removes the entry of a key that ends. The caller has the lock.
    fileprivate func takeValue(of key: UInt, into removed: inout [JSValue]) {
        let place = find(key)
        guard place >= 0 else { return }
        let value = take(at: place)
        if !withUnsafePointer(to: value, { $0.isPlain }) { removed.append(value) }
    }

    func contains(_ key: JSValue) -> Bool { withUnsafePointer(to: key) { contains($0) } }

    func value(for key: JSValue) -> JSValue? {
        var value = JSValue.undefined
        return withUnsafePointer(to: key) { copyValue(for: $0, to: &value) } ? value : nil
    }

    func set(_ key: JSValue, _ value: JSValue) {
        withUnsafePointer(to: key) { key in withUnsafePointer(to: value) { set(key, $0) } }
    }

    /// Returns false if there is no such entry.
    func remove(_ key: JSValue) -> Bool { remove(withUnsafePointer(to: key) { Self.address($0) }) }

    private func remove(_ key: UInt) -> Bool {
        os_unfair_lock_lock(lock)
        let place = find(key)
        guard place >= 0, let owner else {
            os_unfair_lock_unlock(lock)
            return false
        }
        let value = take(at: place)
        JSWeakKeys.remove(key, owner)
        os_unfair_lock_unlock(lock)
        withExtendedLifetime(value) {}
        return true
    }

    /// Drops the entry of a key that nothing can present again.
    func removeEntry(for key: AnyObject) {
        _ = remove(UInt(bitPattern: Unmanaged.passUnretained(key).toOpaque()))
    }

    func removeAll() {
        guard let owner else { return }
        JSWeakKeys.close(owner)
        self.owner = nil
        let (keys, values, capacity) = (keys, values, capacity)
        self.capacity = 0
        count = 0
        if !isSet {
            let heap = JSThreadHeap.current
            for place in 0..<capacity where keys[place] != 0 {
                let value = values + place
                heap.takeObject(from: &value.pointee, ofWeakCollection: true)
                value.deinitialize(count: 1)
            }
            Darwin.free(values)
            heap.drain()
        } else {
            Darwin.free(keys)
        }
    }
}

/// Retains an object unless its destruction has begun on another thread.
@_silgen_name("swift_tryRetain")
private func tryRetain(_ object: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer?

extension JSWeakCollection: JSReferenceHolder {
    /// Each value is reachable only while this collection and the entry's key both are.
    func visitReferences(_ graph: inout JSReferenceGraph) {
        var entries: [(key: Unmanaged<AnyObject>, value: JSValue)] = []
        os_unfair_lock_lock(lock)
        entries.reserveCapacity(count)
        for place in 0..<capacity {
            guard let address = UnsafeMutableRawPointer(bitPattern: keys[place]),
                let key = tryRetain(address)
            else { continue }
            entries.append((.fromOpaque(key), isSet ? .undefined : values[place]))
        }
        os_unfair_lock_unlock(lock)
        for entry in entries { graph.visit(entry.value, heldFor: entry.key.takeRetainedValue()) }
    }
}
