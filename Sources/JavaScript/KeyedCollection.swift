import Darwin

/// Finds values by the SameValueZero comparison, reading them where they are.
enum JSValueKey {
    /// Hashes 128 bits. The result is never 0, which stands for a deleted entry.
    @inline(__always)
    static func mix(_ first: UInt64, _ second: UInt64 = 0x9E37_79B9_7F4A_7C15) -> UInt32 {
        let product = (first ^ 0xA076_1D64_78BD_642F).multipliedFullWidth(by: second ^ 0xE703_7ED1_A0B4_28DB)
        let hash = UInt32(truncatingIfNeeded: product.high ^ product.low)
        return hash == 0 ? 1 : hash
    }

    /// Values that are the same key have the same hash.
    @inline(__always)
    static func hash(_ value: UnsafePointer<JSValue>) -> UInt32 {
        if value.isNumber {
            // Both zeros are one key, and all NaNs are another.
            let number = value.number
            return mix(number == 0 ? 0 : number == number ? number.bitPattern : 1)
        }
        if value.isObject { return mix(UInt64(UInt(bitPattern: value.knownObject.toOpaque()))) }
        return hashOther(value.pointee)
    }

    @inline(never)
    private static func hashOther(_ value: JSValue) -> UInt32 {
        switch value {
        case .string(let text): return text.keyHash
        case .symbol(let symbol):
            return mix(UInt64(UInt(bitPattern: Unmanaged.passUnretained(symbol).toOpaque())))
        case .bigInt(let number): return mix(UInt64(bitPattern: Int64(number.hashValue)))
        case .boolean(let flag): return flag ? 2 : 3
        case .undefined: return 4
        case .null: return 5
        case .number, .object: preconditionFailure("handled where the value is")
        }
    }

    /// Whether two values with the same hash are the same key.
    @inline(__always)
    static func areSame(_ left: UnsafePointer<JSValue>, _ right: UnsafePointer<JSValue>) -> Bool {
        if left.words.pointee.isSame(as: right.words.pointee) { return true }
        if left.isObject || right.isObject { return false }
        return areSameOther(left.pointee, right.pointee)
    }

    @inline(never)
    private static func areSameOther(_ left: JSValue, _ right: JSValue) -> Bool {
        JSInterpreter.sameValueZero(left, right)
    }
}

/// The `[[MapData]]` or `[[SetData]]` of a collection, in insertion order.
///
/// The entries are in one block of memory in the order of their insertion. It starts with the values, one
/// for each entry of a `Set` and the key and the value for each of a `Map`. After them come the hashes, which
/// are 0 for a deleted entry. A small collection is searched from start to end. A larger one also has a table
/// of buckets behind the hashes, with the entries of each bucket in a chain.
///
/// An iteration keeps a position, which is the number of entries inserted before that one since the
/// collection exists. It stays right when entries move together to fill the gaps of deleted ones, so
/// nothing has to know the iterations of a collection.
final class JSCollection {
    let isSet: Bool
    /// The number of entries that are not deleted.
    private(set) var count = 0
    /// The slots before this one have no entry.
    private var first = 0
    /// The slots from this one on are free.
    private var used = 0
    private var capacity = 0
    private var values: UnsafeMutablePointer<JSValue>?
    /// For each slot. The next entry in the chain of its bucket follows for each slot, and then the buckets.
    /// Both count entries from 1.
    private var hashes = UnsafeMutablePointer<UInt32>(bitPattern: 4).unsafelyUnwrapped
    /// One less than the number of buckets, or 0 without any.
    private var bucketMask = 0
    /// The class of a slot buffer, or 0 for memory from the system.
    private var sizeClass: UInt8 = 0
    /// The position after that of the last slot in use.
    private var endPosition = 0
    /// The position of each slot, once they are not consecutive.
    private var positions: UnsafeMutablePointer<Int>?

    /// Whether an entry has or had an object. A collection without one cannot be part of a reference cycle.
    private(set) var holdsObjects = false
    /// The `Map` or `Set` for as long as it exists. The realm has to find it once there is an object.
    var owner: Unmanaged<JSObject>?

    init(isSet: Bool) { self.isSet = isSet }

    deinit { free() }

    @inline(never)
    private func noteObject() {
        holdsObjects = true
        owner?._withUnsafeGuaranteedRef { $0.registerInRealm() }
    }

    // MARK: Storage

    @inline(__always)
    private var valuesPerEntry: Int { isSet ? 1 : 2 }

    @inline(__always)
    private var links: UnsafeMutablePointer<UInt32> { hashes + capacity }

    @inline(__always)
    private var buckets: UnsafeMutablePointer<UInt32> { hashes + 2 &* capacity }

    /// Slot buffers of 8 and 12 values hold 6 and 9 Set entries (1 value + 4-byte hash each),
    /// and a 12-value buffer holds 5 Map entries (2 values + 4-byte hash each).
    private static let smallSetCapacities = (one: 6, two: 9)
    private static let smallMapCapacity = 5

    /// Small buffer cache for `sizeClass == 0` storage (up to 1024 entries) to avoid
    /// `malloc`/`madvise` kernel churn for short-lived `Map`/`Set` instances.
    private struct BufferCache {
        var lock = os_unfair_lock()
        var mapBuffers: [(capacity: Int, pointer: UnsafeMutableRawPointer)] = []
        var setBuffers: [(capacity: Int, pointer: UnsafeMutableRawPointer)] = []
    }

    nonisolated(unsafe) private static let bufferCache: UnsafeMutablePointer<BufferCache> = {
        let cache = UnsafeMutablePointer<BufferCache>.allocate(capacity: 1)
        cache.initialize(to: BufferCache())
        return cache
    }()

    private static let maxCachedBufferCapacity = 1024
    private static let maxCachedBuffersPerKind = 8

    private static func takeBuffer(capacity: Int, byteCount: Int, isSet: Bool) -> UnsafeMutablePointer<
        JSValue
    > {
        if capacity <= maxCachedBufferCapacity {
            os_unfair_lock_lock(&bufferCache.pointee.lock)
            let list = isSet ? bufferCache.pointee.setBuffers : bufferCache.pointee.mapBuffers
            for index in stride(from: list.count - 1, through: 0, by: -1)
            where list[index].capacity == capacity {
                let pointer =
                    isSet
                    ? bufferCache.pointee.setBuffers.remove(at: index).pointer
                    : bufferCache.pointee.mapBuffers.remove(at: index).pointer
                os_unfair_lock_unlock(&bufferCache.pointee.lock)
                return pointer.assumingMemoryBound(to: JSValue.self)
            }
            os_unfair_lock_unlock(&bufferCache.pointee.lock)
        }
        guard let memory = malloc(byteCount) else {
            fatalError("no memory for the entries of a collection")
        }
        return memory.assumingMemoryBound(to: JSValue.self)
    }

    private static func recycleBuffer(_ pointer: UnsafeMutableRawPointer, capacity: Int, isSet: Bool) {
        if capacity > 0, capacity <= maxCachedBufferCapacity {
            os_unfair_lock_lock(&bufferCache.pointee.lock)
            if isSet, bufferCache.pointee.setBuffers.count < maxCachedBuffersPerKind {
                bufferCache.pointee.setBuffers.append((capacity, pointer))
                os_unfair_lock_unlock(&bufferCache.pointee.lock)
                return
            }
            if !isSet, bufferCache.pointee.mapBuffers.count < maxCachedBuffersPerKind {
                bufferCache.pointee.mapBuffers.append((capacity, pointer))
                os_unfair_lock_unlock(&bufferCache.pointee.lock)
                return
            }
            os_unfair_lock_unlock(&bufferCache.pointee.lock)
        }
        Darwin.free(pointer)
    }

    /// Creates empty storage for at least `needed` entries.
    private func allocate(_ needed: Int) {
        let bytesPerEntry = valuesPerEntry * MemoryLayout<JSValue>.stride
        used = 0
        first = 0
        count = 0
        bucketMask = 0
        let smallLimit = isSet ? Self.smallSetCapacities.two : Self.smallMapCapacity
        if needed <= smallLimit {
            capacity =
                isSet
                ? (needed > Self.smallSetCapacities.one
                    ? Self.smallSetCapacities.two : Self.smallSetCapacities.one)
                : Self.smallMapCapacity
            let hashBytes = capacity * MemoryLayout<UInt32>.stride
            let hashSlots = (hashBytes + MemoryLayout<JSValue>.stride - 1) / MemoryLayout<JSValue>.stride
            sizeClass = JSSlotBuffer.sizeClass(for: capacity * valuesPerEntry + hashSlots)
            assert(
                JSSlotBuffer.capacity(of: sizeClass) * MemoryLayout<JSValue>.stride
                    >= capacity * (bytesPerEntry + MemoryLayout<UInt32>.stride)
            )
            values = JSSlotBuffer.allocate(sizeClass)
        } else {
            capacity = 16
            while capacity < needed { capacity *= 2 }
            sizeClass = 0
            bucketMask = capacity - 1
            values = Self.takeBuffer(
                capacity: capacity,
                byteCount: capacity * (bytesPerEntry + 3 * MemoryLayout<UInt32>.stride),
                isSet: isSet
            )
        }
        hashes = (UnsafeMutableRawPointer(values.unsafelyUnwrapped) + capacity * bytesPerEntry)
            .assumingMemoryBound(to: UInt32.self)
        if bucketMask != 0 { buckets.initialize(repeating: 0, count: capacity) }
    }

    private static func release(
        _ values: UnsafeMutablePointer<JSValue>,
        _ sizeClass: UInt8,
        capacity: Int,
        isSet: Bool
    ) {
        if sizeClass != 0 {
            JSSlotBuffer.free(values, sizeClass)
        } else {
            recycleBuffer(UnsafeMutableRawPointer(values), capacity: capacity, isSet: isSet)
        }
    }

    /// Releases all entries and the storage. The collection is empty before the first one is released.
    private func free() {
        guard let values else { return }
        let (hashes, used, sizeClass, oldCapacity) = (hashes, used, sizeClass, capacity)
        self.values = nil
        self.used = 0
        first = 0
        count = 0
        capacity = 0
        bucketMask = 0
        positions?.deallocate()
        positions = nil
        for slot in 0..<used where hashes[slot] != 0 {
            (values + slot &* valuesPerEntry).deinitializeRegisters(count: valuesPerEntry)
        }
        Self.release(values, sizeClass, capacity: oldCapacity, isSet: isSet)
    }

    /// Makes room for another entry: by closing the gaps if there are many, or else in larger storage.
    @inline(never)
    private func makeRoom() {
        let needed = count + count / 4 + 1
        rebuild(capacity: needed <= used ? needed : (used < 32 ? used * 4 : used * 2))
    }

    /// Moves the entries together, to storage for at least `capacity`.
    private func rebuild(capacity needed: Int) {
        guard let values else { return allocate(needed) }
        let (hashes, used, sizeClass, oldCapacity) = (hashes, used, sizeClass, capacity)
        let (oldFirst, oldCount, oldPositions) = (first, count, positions)
        let firstPosition = endPosition - used
        allocate(needed)
        guard let moved = self.values else { return }
        count = oldCount
        positions = nil
        // Closing a single gap at the front leaves the positions consecutive.
        if oldPositions != nil || oldFirst + oldCount != used {
            positions = .allocate(capacity: capacity)
        }
        var slot = 0
        for old in oldFirst..<used where hashes[old] != 0 {
            (moved + slot &* valuesPerEntry).moveInitialize(
                from: values + old &* valuesPerEntry,
                count: valuesPerEntry
            )
            self.hashes[slot] = hashes[old]
            link(slot, hashes[old])
            positions?[slot] = oldPositions?[old] ?? firstPosition + old
            slot += 1
        }
        self.used = slot
        oldPositions?.deallocate()
        Self.release(values, sizeClass, capacity: oldCapacity, isSet: isSet)
    }

    @inline(__always)
    private func link(_ slot: Int, _ hash: UInt32) {
        guard bucketMask != 0 else { return }
        let bucket = buckets + (Int(truncatingIfNeeded: hash) & bucketMask)
        links[slot] = bucket.pointee
        bucket.pointee = UInt32(truncatingIfNeeded: slot &+ 1)
    }

    func reserveCapacity(_ needed: Int) {
        if needed > capacity { rebuild(capacity: needed) }
    }

    // MARK: Entries

    /// Returns the slot of a key, or a negative number.
    @inline(__always)
    private func find(_ key: UnsafePointer<JSValue>, _ hash: UInt32) -> Int {
        guard let values else { return -1 }
        if bucketMask == 0 {
            var slot = first
            while slot < used {
                if hashes[slot] == hash, JSValueKey.areSame(values + slot &* valuesPerEntry, key) {
                    return slot
                }
                slot &+= 1
            }
            return -1
        }
        var next = buckets[Int(truncatingIfNeeded: hash) & bucketMask]
        while next != 0 {
            let slot = Int(next) &- 1
            if hashes[slot] == hash, JSValueKey.areSame(values + slot &* valuesPerEntry, key) { return slot }
            next = links[slot]
        }
        return -1
    }

    /// Adds an entry for a key that has none, and returns its values. The caller initializes the second one
    /// of a `Map`.
    @inline(__always)
    private func append(_ key: UnsafePointer<JSValue>, _ hash: UInt32) -> UnsafeMutablePointer<JSValue> {
        if used == capacity { makeRoom() }
        let slot = used
        let entry = values.unsafelyUnwrapped + slot &* valuesPerEntry
        if key.isNumber {
            // A negative zero becomes the positive one.
            let number = key.number
            entry.setNumber(number == 0 ? 0 : number)
        } else {
            entry.initializeCopy(of: key)
            if key.isObject, !holdsObjects { noteObject() }
        }
        hashes[slot] = hash
        link(slot, hash)
        positions?[slot] = endPosition
        endPosition &+= 1
        used = slot &+ 1
        count &+= 1
        return entry
    }

    @inline(__always)
    func contains(_ key: UnsafePointer<JSValue>) -> Bool { find(key, JSValueKey.hash(key)) >= 0 }

    /// The value of an entry, until something changes the collection.
    @inline(__always)
    func value(for key: UnsafePointer<JSValue>) -> UnsafePointer<JSValue>? {
        let slot = find(key, JSValueKey.hash(key))
        return slot < 0 ? nil : value(at: slot)
    }

    /// Adds a value to a `Set` that lacks it.
    @inline(__always)
    func add(_ value: UnsafePointer<JSValue>) {
        let hash = JSValueKey.hash(value)
        if find(value, hash) < 0 { _ = append(value, hash) }
    }

    @inline(__always)
    func set(_ key: UnsafePointer<JSValue>, _ value: UnsafePointer<JSValue>) {
        let hash = JSValueKey.hash(key)
        let slot = find(key, hash)
        if value.isObject, !holdsObjects { noteObject() }
        if slot >= 0 {
            (values.unsafelyUnwrapped + (slot &* 2 &+ 1)).store(value.pointee)
        } else {
            (append(key, hash) + 1).initializeCopy(of: value)
        }
    }

    /// Returns false if there is no such entry.
    func remove(_ key: UnsafePointer<JSValue>) -> Bool {
        let hash = JSValueKey.hash(key)
        let slot = find(key, hash)
        guard slot >= 0, let values else { return false }
        if bucketMask != 0 {
            var link = buckets + (Int(truncatingIfNeeded: hash) & bucketMask)
            while Int(link.pointee) != slot + 1 { link = links + (Int(link.pointee) - 1) }
            link.pointee = links[slot]
        }
        hashes[slot] = 0
        count -= 1
        // Releasing the values can run code that uses the collection.
        let entry = values + slot * valuesPerEntry
        let removedKey = entry.move()
        let removedValue = isSet ? JSValue.undefined : (entry + 1).move()
        if count == 0 {
            used = 0
            first = 0
            positions?.deallocate()
            positions = nil
        } else {
            while hashes[first] == 0 { first += 1 }
        }
        withExtendedLifetime((removedKey, removedValue)) {}
        return true
    }

    func removeAll() { free() }

    func value(for key: JSValue) -> JSValue? {
        withUnsafePointer(to: key) { value(for: $0)?.pointee }
    }

    func contains(_ key: JSValue) -> Bool { withUnsafePointer(to: key) { contains($0) } }

    func add(_ value: JSValue) { withUnsafePointer(to: value) { add($0) } }

    func set(_ key: JSValue, _ value: JSValue) {
        withUnsafePointer(to: key) { key in withUnsafePointer(to: value) { set(key, $0) } }
    }

    func remove(_ key: JSValue) -> Bool { withUnsafePointer(to: key) { remove($0) } }

    func copy() -> JSCollection {
        let copy = JSCollection(isSet: isSet)
        guard count > 0, let values else { return copy }
        copy.allocate(count)
        copy.holdsObjects = holdsObjects
        for slot in first..<used where hashes[slot] != 0 {
            let entry = values + slot &* valuesPerEntry
            let copied = copy.append(entry, hashes[slot])
            if !isSet { (copied + 1).initializeCopy(of: entry + 1) }
        }
        return copy
    }

    // MARK: Combining

    /// Calls `body` with each entry and its hash until it returns false.
    @inline(__always)
    private func forEach(_ body: (UnsafePointer<JSValue>, UInt32) -> Bool) {
        guard let values else { return }
        for slot in first..<used where hashes[slot] != 0 {
            guard body(values + slot &* valuesPerEntry, hashes[slot]) else { return }
        }
    }

    /// The entries of two sets, with those of this one first.
    func union(_ other: JSCollection) -> JSCollection {
        let result = JSCollection(isSet: true)
        let combined = count &+ other.count
        result.reserveCapacity(combined <= Self.smallSetCapacities.two ? combined : max(count, other.count))
        forEach { key, hash in
            _ = result.append(key, hash)
            return true
        }
        other.forEach { key, hash in
            if result.find(key, hash) < 0 { _ = result.append(key, hash) }
            return true
        }
        return result
    }

    /// The entries that both sets have, in the order of the smaller one.
    func intersection(_ other: JSCollection) -> JSCollection {
        let (smaller, larger) = count <= other.count ? (self, other) : (other, self)
        let result = JSCollection(isSet: true)
        if smaller.count <= Self.smallSetCapacities.two, smaller.count > 0 {
            result.reserveCapacity(smaller.count)
        }
        smaller.forEach { key, hash in
            if larger.find(key, hash) >= 0 { _ = result.append(key, hash) }
            return true
        }
        return result
    }

    /// The entries of this set that the other one lacks.
    func difference(_ other: JSCollection) -> JSCollection {
        let result = JSCollection(isSet: true)
        if count <= Self.smallSetCapacities.two, count > 0 { result.reserveCapacity(count) }
        forEach { key, hash in
            if other.find(key, hash) < 0 { _ = result.append(key, hash) }
            return true
        }
        return result
    }

    /// The entries that only one of two sets has, with those of this one first.
    func symmetricDifference(_ other: JSCollection) -> JSCollection {
        let result = difference(other)
        other.forEach { key, hash in
            if find(key, hash) < 0 { _ = result.append(key, hash) }
            return true
        }
        return result
    }

    func isSubset(of other: JSCollection) -> Bool {
        guard count <= other.count else { return false }
        var isSubset = true
        forEach { key, hash in
            isSubset = other.find(key, hash) >= 0
            return isSubset
        }
        return isSubset
    }

    func isDisjoint(from other: JSCollection) -> Bool {
        let (smaller, larger) = count <= other.count ? (self, other) : (other, self)
        var isDisjoint = true
        smaller.forEach { key, hash in
            isDisjoint = larger.find(key, hash) < 0
            return isDisjoint
        }
        return isDisjoint
    }

    // MARK: Iteration

    /// Advances `position` past the next entry and returns its slot, or nil at the end. An iteration starts
    /// at 0, and meets the entries that are added before it ends.
    @inline(__always)
    func next(_ position: inout Int) -> Int? {
        var slot = max(first, positions == nil ? position &- (endPosition &- used) : findSlot(position))
        while slot < used {
            if hashes[slot] != 0 {
                position = 1 &+ (positions?[slot] ?? (endPosition &- used &+ slot))
                return slot
            }
            slot &+= 1
        }
        return nil
    }

    /// The first slot at or behind a position.
    private func findSlot(_ position: Int) -> Int {
        guard let positions else { return 0 }
        var (low, high) = (0, used)
        while low < high {
            let middle = (low + high) / 2
            if positions[middle] < position { low = middle + 1 } else { high = middle }
        }
        return low
    }

    @inline(__always)
    func key(at slot: Int) -> UnsafePointer<JSValue> {
        assert(slot < used && hashes[slot] != 0)
        return UnsafePointer(values.unsafelyUnwrapped + slot &* valuesPerEntry)
    }

    /// The value of an entry of a `Map`. That of an entry of a `Set` is its key.
    @inline(__always)
    func value(at slot: Int) -> UnsafePointer<JSValue> {
        assert(slot < used && hashes[slot] != 0)
        return UnsafePointer(values.unsafelyUnwrapped + (isSet ? slot : slot &* 2 &+ 1))
    }

    var liveEntries: [(key: JSValue, value: JSValue)] {
        var entries: [(key: JSValue, value: JSValue)] = []
        entries.reserveCapacity(count)
        var position = 0
        while let slot = next(&position) { entries.append((key(at: slot).pointee, value(at: slot).pointee)) }
        return entries
    }
}

extension JSCollection: JSReferenceHolder {
    func visitReferences(_ graph: inout JSReferenceGraph) {
        var position = 0
        while let slot = next(&position) {
            graph.visit(key(at: slot).pointee)
            if !isSet { graph.visit(value(at: slot).pointee) }
        }
    }
}
