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
        /// Small buffer cache keyed by power-of-two capacity (up to 1024 entries) to avoid
        /// `malloc`/`madvise` kernel churn for short-lived `WeakMap`/`WeakSet` instances.
        /// When `isZeroed` is true, the keys region is already all zeros so `takeBuffer` skips `memset`.
        var freeMapBuffers: [(capacity: Int, pointer: UnsafeMutableRawPointer, isZeroed: Bool)] = []
        var freeSetBuffers: [(capacity: Int, pointer: UnsafeMutableRawPointer, isZeroed: Bool)] = []
        /// Reusable `Owner` records to avoid `malloc`/`free` per weak collection lifetime.
        var freeOwners: [UnsafeMutablePointer<Owner>] = []
        /// Reusable scratch buffers for `JSWeakKeys.end(_:)` to avoid `malloc`/`free` per batch death.
        var dyingKeys: UnsafeMutablePointer<UInt>?
        var dyingHashes: UnsafeMutablePointer<UInt32>?
        var dyingCapacity = 0
        /// Reusable scratch buffer for surviving entries during bulk `takeValues` compaction.
        var compactKeys: UnsafeMutablePointer<UInt>?
        var compactValues: UnsafeMutablePointer<JSValue>?
        var compactCapacity = 0
    }

    /// Ensures the scratch buffers for `dying` keys and hashes can hold at least `needed` items.
    /// Caller holds `lock`.
    private static func ensureDyingScratch(_ needed: Int) {
        guard needed > table.pointee.dyingCapacity else { return }
        var capacity = max(64, table.pointee.dyingCapacity)
        while capacity < needed { capacity *= 2 }
        table.pointee.dyingKeys?.deallocate()
        table.pointee.dyingHashes?.deallocate()
        table.pointee.dyingKeys = .allocate(capacity: capacity)
        table.pointee.dyingHashes = .allocate(capacity: capacity)
        table.pointee.dyingCapacity = capacity
    }

    /// Ensures the scratch buffers for bulk `takeValues` compaction can hold at least `needed` items.
    /// Caller holds `lock`.
    fileprivate static func ensureCompactScratch(_ needed: Int) -> (
        UnsafeMutablePointer<UInt>, UnsafeMutablePointer<JSValue>
    ) {
        if needed > table.pointee.compactCapacity {
            var capacity = max(64, table.pointee.compactCapacity)
            while capacity < needed { capacity *= 2 }
            table.pointee.compactKeys?.deallocate()
            table.pointee.compactValues?.deallocate()
            table.pointee.compactKeys = .allocate(capacity: capacity)
            table.pointee.compactValues = .allocate(capacity: capacity)
            table.pointee.compactCapacity = capacity
        }
        return (table.pointee.compactKeys.unsafelyUnwrapped, table.pointee.compactValues.unsafelyUnwrapped)
    }

    private static let maxCachedBufferCapacity = 1024
    private static let maxCachedBuffersPerKind = 8

    /// Allocates or reuses a storage buffer whose keys region is zeroed. Caller holds `lock`.
    fileprivate static func takeBuffer(capacity: Int, isSet: Bool) -> UnsafeMutableRawPointer {
        if capacity <= maxCachedBufferCapacity {
            let list = isSet ? table.pointee.freeSetBuffers : table.pointee.freeMapBuffers
            for index in stride(from: list.count - 1, through: 0, by: -1)
            where list[index].capacity == capacity {
                let entry =
                    isSet
                    ? table.pointee.freeSetBuffers.remove(at: index)
                    : table.pointee.freeMapBuffers.remove(at: index)
                if !entry.isZeroed {
                    let keyOffset = isSet ? 0 : capacity * MemoryLayout<JSValue>.stride
                    memset(entry.pointer + keyOffset, 0, capacity * MemoryLayout<UInt>.stride)
                }
                return entry.pointer
            }
        }
        let bytesPerEntry =
            isSet ? MemoryLayout<UInt>.stride : (MemoryLayout<JSValue>.stride + MemoryLayout<UInt>.stride)
        guard let allocated = malloc(capacity * bytesPerEntry) else {
            fatalError("no memory for weak collection storage")
        }
        let keyOffset = isSet ? 0 : capacity * MemoryLayout<JSValue>.stride
        memset(allocated + keyOffset, 0, capacity * MemoryLayout<UInt>.stride)
        return allocated
    }

    /// Returns a buffer to the small reuse cache or frees it. Caller holds `lock`.
    fileprivate static func recycleBuffer(
        _ pointer: UnsafeMutableRawPointer,
        capacity: Int,
        isSet: Bool,
        isZeroed: Bool = false
    ) {
        if capacity > 0, capacity <= maxCachedBufferCapacity {
            if isSet, table.pointee.freeSetBuffers.count < maxCachedBuffersPerKind {
                table.pointee.freeSetBuffers.append((capacity, pointer, isZeroed))
                return
            }
            if !isSet, table.pointee.freeMapBuffers.count < maxCachedBuffersPerKind {
                table.pointee.freeMapBuffers.append((capacity, pointer, isZeroed))
                return
            }
        }
        Darwin.free(pointer)
    }

    private static let maxCachedOwners = 64

    /// Caller holds `lock`.
    @inline(__always)
    private static func takeOwner(_ collection: JSWeakCollection) -> UnsafeMutablePointer<Owner> {
        if let owner = table.pointee.freeOwners.popLast() {
            owner.pointee = Owner(collection: .passUnretained(collection))
            return owner
        }
        let owner = UnsafeMutablePointer<Owner>.allocate(capacity: 1)
        owner.initialize(to: Owner(collection: .passUnretained(collection)))
        return owner
    }

    /// Caller holds `lock`.
    @inline(__always)
    private static func recycleOwner(_ owner: UnsafeMutablePointer<Owner>) {
        if table.pointee.freeOwners.count < maxCachedOwners {
            owner.pointee.collection = nil
            owner.pointee.lines = 0
            table.pointee.freeOwners.append(owner)
        } else {
            owner.deallocate()
        }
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
    static func hash(_ key: UInt) -> UInt32 {
        let x = UInt64(key)
        return UInt32(truncatingIfNeeded: ((x ^ (x >> 16)) &* 0x9E37_79B9_7F4A_7C15) >> 32)
    }

    @inline(__always)
    static func place(_ key: UInt, in capacity: Int) -> Int {
        Int(hash(key)) & (capacity &- 1)
    }

    /// A collection that is about to have its first entry. The caller has the lock.
    fileprivate static func open(_ collection: JSWeakCollection) -> UnsafeMutablePointer<Owner> {
        let owner = takeOwner(collection)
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
        if owner.pointee.lines == 0, owner.pointee.collection == nil { recycleOwner(owner) }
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
        os_unfair_lock_lock(lock)
        ensureDyingScratch(keys.count)
        let dyingBase = table.pointee.dyingKeys.unsafelyUnwrapped
        var dyingCount = 0
        for index in 0..<keys.count {
            let ref = keys[index]
            guard ref.isOnlyReference else { continue }
            ref._withUnsafeGuaranteedRef { $0.isWeakKey = false }
            dyingBase[dyingCount] = UInt(bitPattern: ref.toOpaque())
            dyingCount += 1
        }
        if dyingCount > 0, table.pointee.ownerCount > 0 {
            if !table.pointee.hasLines {
                let hashBase = table.pointee.dyingHashes.unsafelyUnwrapped
                for keyIndex in 0..<dyingCount {
                    hashBase[keyIndex] = hash(dyingBase[keyIndex])
                }
                table.pointee.owners.withUnsafeBufferPointer { owners in
                    for ownerIndex in 0..<owners.count {
                        guard let collection = owners[ownerIndex].pointee.collection else { continue }
                        collection._withUnsafeGuaranteedRef { collection in
                            guard collection.count > 0 else { return }
                            collection.takeValues(
                                of: dyingBase,
                                hashes: hashBase,
                                count: dyingCount,
                                into: &values
                            )
                        }
                    }
                }
            } else {
                for keyIndex in 0..<dyingCount where table.pointee.count > 0 {
                    removeLines(of: dyingBase[keyIndex], into: &values)
                }
            }
        }
        os_unfair_lock_unlock(lock)
        if !values.isEmpty { JSThreadHeap.release(values, ofWeakCollection: true) }
    }

    /// Forgets a collection that is gone or empty and recycles its buffer under the same lock.
    static func closeAndRecycle(
        _ owner: UnsafeMutablePointer<Owner>,
        buffer: UnsafeMutableRawPointer,
        capacity: Int,
        isSet: Bool,
        isZeroed: Bool
    ) {
        os_unfair_lock_lock(lock)
        closeLocked(owner)
        recycleBuffer(buffer, capacity: capacity, isSet: isSet, isZeroed: isZeroed)
        os_unfair_lock_unlock(lock)
    }

    /// Forgets a collection that is gone or empty.
    static func close(_ owner: UnsafeMutablePointer<Owner>) {
        os_unfair_lock_lock(lock)
        closeLocked(owner)
        os_unfair_lock_unlock(lock)
    }

    @inline(__always)
    private static func closeLocked(_ owner: UnsafeMutablePointer<Owner>) {
        owner.pointee.collection = nil
        table.pointee.ownerCount -= 1
        if !table.pointee.hasLines {
            table.pointee.owners.removeAll { $0 == owner }
            recycleOwner(owner)
        } else if table.pointee.ownerCount > 0 {
            if owner.pointee.lines == 0 { recycleOwner(owner) }
        } else {
            // Nothing has an entry, so every line is that of a collection that is gone.
            if owner.pointee.lines == 0 { recycleOwner(owner) }
            for place in 0..<table.pointee.capacity where table.pointee.lines[place].key != 0 {
                releaseLine(of: table.pointee.lines[place].owner)
            }
            freeLines()
            table.pointee.hasLines = false
        }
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
    private var capacityMask = 0
    private var growThreshold = 0
    fileprivate var count = 0
    private var owner: UnsafeMutablePointer<JSWeakKeys.Owner>?

    /// Whether a value is or was an object. Without one the collection cannot be part of a reference cycle.
    private(set) var holdsObjects = false
    /// Whether any value ever held a heap reference (object, string, or heap BigInt).
    private var hasRefValues = false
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

    @inline(__always)
    private func find(_ key: UInt, hash: UInt32) -> Int {
        guard count > 0, key != 0 else { return -1 }
        let mask = capacityMask
        var place = Int(hash) & mask
        while keys[place] != 0 {
            if keys[place] == key { return place }
            place = (place &+ 1) & mask
        }
        return -1
    }

    /// Returns the place of a key, or a negative number.
    @inline(__always)
    private func find(_ key: UInt) -> Int {
        find(key, hash: JSWeakKeys.hash(key))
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
    func containsObject(_ key: Unmanaged<JSObject>) -> Bool {
        guard key._withUnsafeGuaranteedRef({ $0.isWeakKey }) else { return false }
        let address = UInt(bitPattern: key.toOpaque())
        let lock = JSWeakKeys.lock
        os_unfair_lock_lock(lock)
        let found = find(address) >= 0
        os_unfair_lock_unlock(lock)
        return found
    }

    @inline(__always)
    func contains(_ key: UnsafePointer<JSValue>) -> Bool {
        guard Self.isMarkedWeakKey(key) else { return false }
        let address = Self.address(key)
        let lock = JSWeakKeys.lock
        os_unfair_lock_lock(lock)
        let found = find(address) >= 0
        os_unfair_lock_unlock(lock)
        return found
    }

    @inline(__always)
    func copyValue(forObject key: Unmanaged<JSObject>, to result: UnsafeMutablePointer<JSValue>) -> Bool {
        guard key._withUnsafeGuaranteedRef({ $0.isWeakKey }) else { return false }
        let address = UInt(bitPattern: key.toOpaque())
        let lock = JSWeakKeys.lock
        os_unfair_lock_lock(lock)
        let place = find(address)
        guard place >= 0 else {
            os_unfair_lock_unlock(lock)
            return false
        }
        result.initializeCopy(of: values + place)
        os_unfair_lock_unlock(lock)
        return true
    }

    /// Stores a copy of the value of a `WeakMap` in memory without one. Returns false if there is none.
    @inline(__always)
    func copyValue(for key: UnsafePointer<JSValue>, to result: UnsafeMutablePointer<JSValue>) -> Bool {
        guard Self.isMarkedWeakKey(key) else { return false }
        let address = Self.address(key)
        let lock = JSWeakKeys.lock
        os_unfair_lock_lock(lock)
        let place = find(address)
        guard place >= 0 else {
            os_unfair_lock_unlock(lock)
            return false
        }
        result.initializeCopy(of: values + place)
        os_unfair_lock_unlock(lock)
        return true
    }

    /// Fast path for inserting or updating an object key (already known to be a `JSObject`).
    @inline(__always)
    func setObject(_ key: Unmanaged<JSObject>, _ value: UnsafePointer<JSValue>) {
        let address = UInt(bitPattern: key.toOpaque())
        key._withUnsafeGuaranteedRef {
            if !$0.isWeakKey { $0.isWeakKey = true }
        }
        if isSet {
            addSetAddress(address)
        } else {
            setMapAddress(address, value)
        }
    }

    @inline(__always)
    private func setMapAddress(_ address: UInt, _ value: UnsafePointer<JSValue>) {
        let hash = JSWeakKeys.hash(address)
        let lock = JSWeakKeys.lock
        os_unfair_lock_lock(lock)
        var place = -1
        var existing = false
        if count > 0 {
            let mask = capacityMask
            var probe = Int(hash) & mask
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
        let isPlain = value.holdsPlainData
        if existing {
            if isPlain && !hasRefValues {
                (values + place).initialize(to: value.pointee)
                os_unfair_lock_unlock(lock)
                return
            }
            var previous = JSValue.undefined
            swap(&previous, &values[place])
            if !isPlain { hasRefValues = true }
            (values + place).initializeCopy(of: value)
            os_unfair_lock_unlock(lock)
            if value.isObject, !holdsObjects {
                holdsObjects = true
                holder?._withUnsafeGuaranteedRef { $0.registerInRealm() }
            }
            withExtendedLifetime(previous) {}
            return
        }
        let owner = currentOwner()
        if count >= growThreshold {
            grow()
            place = -1
        }
        if place < 0 {
            let mask = capacityMask
            place = Int(hash) & mask
            while keys[place] != 0 { place = (place &+ 1) & mask }
        }
        keys[place] = address
        count &+= 1
        JSWeakKeys.insert(address, owner)
        if isPlain {
            (values + place).initialize(to: value.pointee)
            os_unfair_lock_unlock(lock)
            return
        }
        hasRefValues = true
        (values + place).initializeCopy(of: value)
        os_unfair_lock_unlock(lock)
        if value.isObject, !holdsObjects {
            holdsObjects = true
            holder?._withUnsafeGuaranteedRef { $0.registerInRealm() }
        }
    }

    @inline(__always)
    private func addSetAddress(_ address: UInt) {
        let hash = JSWeakKeys.hash(address)
        let lock = JSWeakKeys.lock
        os_unfair_lock_lock(lock)
        var place = -1
        if count > 0 {
            let mask = capacityMask
            var probe = Int(hash) & mask
            while true {
                let stored = keys[probe]
                if stored == address {
                    os_unfair_lock_unlock(lock)
                    return
                }
                if stored == 0 {
                    place = probe
                    break
                }
                probe = (probe &+ 1) & mask
            }
        }
        let owner = currentOwner()
        if count >= growThreshold {
            grow()
            let mask = capacityMask
            place = Int(hash) & mask
            while keys[place] != 0 { place = (place &+ 1) & mask }
        } else if place < 0 {
            let mask = capacityMask
            place = Int(hash) & mask
            while keys[place] != 0 { place = (place &+ 1) & mask }
        }
        keys[place] = address
        count &+= 1
        JSWeakKeys.insert(address, owner)
        os_unfair_lock_unlock(lock)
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
        setAddress(address, value)
    }

    @inline(__always)
    private func setAddress(_ address: UInt, _ value: UnsafePointer<JSValue>) {
        var previous = JSValue.undefined
        let hash = JSWeakKeys.hash(address)
        let lock = JSWeakKeys.lock
        os_unfair_lock_lock(lock)
        var place = -1
        var existing = false
        if count > 0 {
            let mask = capacityMask
            var probe = Int(hash) & mask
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
            if count >= growThreshold {
                grow()
                place = -1
            }
            if place < 0 {
                let mask = capacityMask
                place = Int(hash) & mask
                while keys[place] != 0 { place = (place &+ 1) & mask }
            }
            keys[place] = address
            count &+= 1
            JSWeakKeys.insert(address, owner)
        }
        if !isSet {
            if !hasRefValues, !value.holdsPlainData { hasRefValues = true }
            (values + place).initializeCopy(of: value)
        }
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
        if oldCapacity == 0 {
            capacity = 16
        } else {
            capacity = oldCapacity < 256 ? oldCapacity * 4 : oldCapacity * 2
        }
        capacityMask = capacity &- 1
        growThreshold = (capacity * 3) >> 2
        let allocated = JSWeakKeys.takeBuffer(capacity: capacity, isSet: isSet)
        if isSet {
            keys = allocated.assumingMemoryBound(to: UInt.self)
        } else {
            values = allocated.assumingMemoryBound(to: JSValue.self)
            keys = (allocated + capacity * MemoryLayout<JSValue>.stride).assumingMemoryBound(to: UInt.self)
        }
        guard oldCapacity > 0 else { return }
        let mask = capacity &- 1
        let newKeys = keys
        if isSet {
            for old in 0..<oldCapacity {
                let key = oldKeys[old]
                guard key != 0 else { continue }
                var place = Int(JSWeakKeys.hash(key)) & mask
                while newKeys[place] != 0 { place = (place &+ 1) & mask }
                newKeys[place] = key
            }
            JSWeakKeys.recycleBuffer(UnsafeMutableRawPointer(oldKeys), capacity: oldCapacity, isSet: true)
        } else if !hasRefValues {
            let newRaw = UnsafeMutableRawPointer(values).assumingMemoryBound(
                to: (UInt64, UInt64).self
            )
            let oldRaw = UnsafeRawPointer(oldValues).assumingMemoryBound(to: (UInt64, UInt64).self)
            for old in 0..<oldCapacity {
                let key = oldKeys[old]
                guard key != 0 else { continue }
                var place = Int(JSWeakKeys.hash(key)) & mask
                while newKeys[place] != 0 { place = (place &+ 1) & mask }
                newKeys[place] = key
                newRaw[place] = oldRaw[old]
            }
            JSWeakKeys.recycleBuffer(UnsafeMutableRawPointer(oldValues), capacity: oldCapacity, isSet: false)
        } else {
            let newValues = values
            for old in 0..<oldCapacity {
                let key = oldKeys[old]
                guard key != 0 else { continue }
                var place = Int(JSWeakKeys.hash(key)) & mask
                while newKeys[place] != 0 { place = (place &+ 1) & mask }
                newKeys[place] = key
                (newValues + place).moveInitialize(from: oldValues + old, count: 1)
            }
            JSWeakKeys.recycleBuffer(UnsafeMutableRawPointer(oldValues), capacity: oldCapacity, isSet: false)
        }
    }

    /// Takes out the value at a place, frees the place and moves other entries back that it had displaced.
    @inline(__always)
    private func removeEntry(at place: Int) {
        if count == 1 {
            keys[place] = 0
            count = 0
            return
        }
        let mask = capacity &- 1
        var next = (place &+ 1) & mask
        if keys[next] == 0 {
            keys[place] = 0
            count &-= 1
            return
        }
        var hole = place
        while keys[next] != 0 {
            let home = JSWeakKeys.place(keys[next], in: capacity)
            if (next &- home) & mask >= (next &- hole) & mask {
                keys[hole] = keys[next]
                if !isSet { (values + hole).moveInitialize(from: values + next, count: 1) }
                hole = next
            }
            next = (next &+ 1) & mask
        }
        keys[hole] = 0
        count &-= 1
    }

    private func take(at place: Int) -> JSValue {
        let taken = isSet ? JSValue.undefined : (values + place).move()
        removeEntry(at: place)
        return taken
    }

    /// Removes a batch of dying keys with hoisted locals. Caller holds `lock`.
    fileprivate func takeValues(
        of dying: UnsafePointer<UInt>,
        hashes: UnsafePointer<UInt32>,
        count dyingCount: Int,
        into removed: inout [JSValue]
    ) {
        let keys = self.keys
        let values = self.values
        let capacity = self.capacity
        let mask = capacity &- 1
        let isSet = self.isSet
        let needsRelease = !isSet && hasRefValues
        var live = self.count
        if dyingCount >= 8, dyingCount &* 4 >= live {
            // Tombstone (1 is never a valid aligned object/symbol address) so we avoid per-key
            // backshift cascades and can clear the whole table in one memset when all entries die.
            let tombstone: UInt = 1
            var removedCount = 0
            for keyIndex in 0..<dyingCount {
                if removedCount == live { break }
                let key = dying[keyIndex]
                var place = Int(hashes[keyIndex]) & mask
                while true {
                    let stored = keys[place]
                    if stored == 0 { break }
                    if stored == key {
                        keys[place] = tombstone
                        if needsRelease {
                            let slot = values + place
                            if !slot.isPlain { removed.append(slot.move()) }
                        }
                        removedCount &+= 1
                        break
                    }
                    place = (place &+ 1) & mask
                }
            }
            guard removedCount > 0 else { return }
            let remaining = live &- removedCount
            if remaining == 0 {
                memset(keys, 0, capacity * MemoryLayout<UInt>.stride)
                self.count = 0
                return
            }
            let (savedKeys, savedValues) = JSWeakKeys.ensureCompactScratch(remaining)
            let rawValues = UnsafeMutableRawPointer(values).assumingMemoryBound(to: (UInt64, UInt64).self)
            let rawSavedValues = UnsafeMutableRawPointer(savedValues).assumingMemoryBound(
                to: (UInt64, UInt64).self
            )
            var saved = 0
            for slot in 0..<capacity {
                let stored = keys[slot]
                if stored > tombstone {
                    savedKeys[saved] = stored
                    if needsRelease {
                        (savedValues + saved).moveInitialize(from: values + slot, count: 1)
                    } else if !isSet {
                        rawSavedValues[saved] = rawValues[slot]
                    }
                    saved &+= 1
                }
            }
            memset(keys, 0, capacity * MemoryLayout<UInt>.stride)
            for index in 0..<saved {
                let key = savedKeys[index]
                var place = Int(JSWeakKeys.hash(key)) & mask
                while keys[place] != 0 { place = (place &+ 1) & mask }
                keys[place] = key
                if needsRelease {
                    (values + place).moveInitialize(from: savedValues + index, count: 1)
                } else if !isSet {
                    rawValues[place] = rawSavedValues[index]
                }
            }
            self.count = remaining
            return
        }
        let rawValues = UnsafeMutableRawPointer(values).assumingMemoryBound(to: (UInt64, UInt64).self)
        for keyIndex in 0..<dyingCount {
            if live == 0 { break }
            let key = dying[keyIndex]
            var place = Int(hashes[keyIndex]) & mask
            while true {
                let stored = keys[place]
                if stored == 0 {
                    place = -1
                    break
                }
                if stored == key { break }
                place = (place &+ 1) & mask
            }
            guard place >= 0 else { continue }
            if needsRelease {
                let slot = values + place
                if !slot.isPlain { removed.append(slot.move()) }
            }
            if live == 1 {
                keys[place] = 0
                live = 0
                break
            }
            var next = (place &+ 1) & mask
            if keys[next] == 0 {
                keys[place] = 0
                live &-= 1
                continue
            }
            var hole = place
            while true {
                let nextKey = keys[next]
                if nextKey == 0 { break }
                let home = Int(JSWeakKeys.hash(nextKey)) & mask
                if (next &- home) & mask >= (next &- hole) & mask {
                    keys[hole] = nextKey
                    if needsRelease {
                        (values + hole).moveInitialize(from: values + next, count: 1)
                    } else if !isSet {
                        rawValues[hole] = rawValues[next]
                    }
                    hole = next
                }
                next = (next &+ 1) & mask
            }
            keys[hole] = 0
            live &-= 1
        }
        self.count = live
    }

    /// Removes the entry of a key that ends. The caller has the lock.
    @inline(__always)
    fileprivate func takeValue(of key: UInt, hash: UInt32, into removed: inout [JSValue]) {
        let place = find(key, hash: hash)
        guard place >= 0 else { return }
        if !isSet {
            let slot = values + place
            if !slot.isPlain { removed.append(slot.move()) }
        }
        removeEntry(at: place)
    }

    /// Removes the entry of a key that ends. The caller has the lock.
    fileprivate func takeValue(of key: UInt, into removed: inout [JSValue]) {
        takeValue(of: key, hash: JSWeakKeys.hash(key), into: &removed)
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
        let lock = JSWeakKeys.lock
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
        // Detach `owner` from `JSWeakKeys` before mutating or releasing storage so concurrent
        // `JSWeakKeys.end(_:)` calls can never observe zeroed `capacity` or deinitialized `values`.
        let (keys, values, capacity, oldCount, hadObjects) = (keys, values, capacity, count, holdsObjects)
        let buffer = isSet ? UnsafeMutableRawPointer(keys) : UnsafeMutableRawPointer(values)
        if !isSet, oldCount > 0, hasRefValues {
            JSWeakKeys.close(owner)
            self.owner = nil
            self.capacity = 0
            count = 0
            if hadObjects {
                let heap = JSThreadHeap.current
                for place in 0..<capacity where keys[place] != 0 {
                    let value = values + place
                    heap.takeObject(from: &value.pointee, ofWeakCollection: true)
                    value.deinitialize(count: 1)
                }
                let lock = JSWeakKeys.lock
                os_unfair_lock_lock(lock)
                JSWeakKeys.recycleBuffer(buffer, capacity: capacity, isSet: false)
                os_unfair_lock_unlock(lock)
                heap.drain()
                return
            }
            for place in 0..<capacity where keys[place] != 0 {
                let value = values + place
                if !value.isPlain { value.deinitialize(count: 1) }
            }
            let lock = JSWeakKeys.lock
            os_unfair_lock_lock(lock)
            JSWeakKeys.recycleBuffer(buffer, capacity: capacity, isSet: false)
            os_unfair_lock_unlock(lock)
            return
        }
        JSWeakKeys.closeAndRecycle(
            owner,
            buffer: buffer,
            capacity: capacity,
            isSet: isSet,
            isZeroed: oldCount == 0
        )
        self.owner = nil
        self.capacity = 0
        capacityMask = 0
        growThreshold = 0
        count = 0
    }
}

/// Retains an object unless its destruction has begun on another thread.
@_silgen_name("swift_tryRetain")
private func tryRetain(_ object: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer?

extension JSWeakCollection: JSReferenceHolder {
    /// Each value is reachable only while this collection and the entry's key both are.
    func visitReferences(_ graph: inout JSReferenceGraph) {
        var entries: [(key: Unmanaged<AnyObject>, value: JSValue)] = []
        let lock = JSWeakKeys.lock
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
