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

    /// Fast 64-bit Fibonacci mix for IEEE-754 numbers. Both zeros map to 1 and all NaNs map to 2.
    @inline(__always)
    static func hashNumber(_ number: Double) -> UInt32 {
        if number == 0 { return 1 }
        if number != number { return 2 }
        let bits = number.bitPattern
        let hash = UInt32(truncatingIfNeeded: ((bits ^ (bits >> 32)) &* 0x9E37_79B9_7F4A_7C15) >> 32)
        return hash == 0 ? 3 : hash
    }

    /// Values that are the same key have the same hash.
    @inline(__always)
    static func hash(_ value: UnsafePointer<JSValue>) -> UInt32 {
        if value.isNumber { return hashNumber(value.number) }
        if value.isObject {
            let bits = UInt64(UInt(bitPattern: value.knownObject.toOpaque()))
            let hash = UInt32(truncatingIfNeeded: ((bits ^ (bits >> 4)) &* 0x9E37_79B9_7F4A_7C15) >> 32)
            return hash == 0 ? 1 : hash
        }
        let words = value.words.pointee
        if words.isInlineString {
            return mix(words.payload.bitPattern, UInt64(words.upper) | (UInt64(words.high) << 32))
        }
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
        let leftWords = left.words.pointee
        let rightWords = right.words.pointee
        if leftWords.isSame(as: rightWords) { return true }
        if left.isObject || right.isObject || leftWords.isInlineString
            || rightWords.isInlineString
        {
            return false
        }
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
    /// Whether an entry has or had any reference-counted value (object, string, symbol, BigInt).
    private var holdsNonPlain = false
    /// The `Map` or `Set` for as long as it exists. The realm has to find it once there is an object.
    var owner: Unmanaged<JSObject>?

    init(isSet: Bool, initialCapacity: Int = 0) {
        self.isSet = isSet
        if initialCapacity > 0 { allocate(initialCapacity) }
    }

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

    /// Resets this collection so a uniquely owned instance can enter its realm's pool, keeping small
    /// `JSSlotBuffer` storage attached for zero-allocation reuse.
    @inline(__always)
    func resetForPool(_ heap: JSThreadHeap, recycleInto realm: JSRealm?) {
        owner = nil
        let hadNonPlain = holdsNonPlain
        holdsObjects = false
        holdsNonPlain = false
        positions?.deallocate()
        positions = nil
        if let values {
            if hadNonPlain {
                let hashes = self.hashes
                let used = self.used
                let stride = valuesPerEntry
                for slot in 0..<used where hashes[slot] != 0 {
                    let base = values + slot &* stride
                    for offset in 0..<stride {
                        let item = base + offset
                        if item.holdsPlainData { continue }
                        if item.isObject {
                            let taken = item.knownObject
                            if taken._withUnsafeGuaranteedRef({ !$0.isShallow }) {
                                item.setUndefined()
                                heap.discard(taken)
                                continue
                            }
                            if let realm,
                                taken._withUnsafeGuaranteedRef({ $0.isPoolable && $0.realm === realm }),
                                taken.isOnlyReference
                            {
                                item.setUndefined()
                                realm.recycleShallow(taken, in: heap)
                                continue
                            }
                        }
                        item.deinitialize(count: 1)
                    }
                }
            }
            used = 0
            first = 0
            count = 0
            endPosition = 0
            if sizeClass == 0 {
                let (oldCapacity, oldValues) = (capacity, values)
                self.values = nil
                capacity = 0
                bucketMask = 0
                hashes = UnsafeMutablePointer<UInt32>(bitPattern: 4).unsafelyUnwrapped
                Self.release(oldValues, 0, capacity: oldCapacity, isSet: isSet)
            }
        }
    }

    /// Prepares a pooled collection for reuse with room for at least `initialCapacity` entries.
    @inline(__always)
    func prepareForReuse(initialCapacity: Int = 0) {
        assert(
            owner == nil && count == 0 && used == 0 && first == 0 && !holdsObjects && !holdsNonPlain
                && positions == nil
        )
        if initialCapacity > capacity {
            if let values {
                let (oldCapacity, oldSizeClass) = (capacity, sizeClass)
                self.values = nil
                capacity = 0
                bucketMask = 0
                Self.release(values, oldSizeClass, capacity: oldCapacity, isSet: isSet)
            }
            allocate(initialCapacity)
        } else if values == nil, initialCapacity > 0 {
            allocate(initialCapacity)
        }
    }

    /// Releases all entries and the storage. The collection is empty before the first one is released.
    private func free() {
        guard let values else { return }
        let (hashes, used, sizeClass, oldCapacity, hadNonPlain) = (
            hashes, used, sizeClass, capacity, holdsNonPlain
        )
        self.values = nil
        self.used = 0
        first = 0
        count = 0
        capacity = 0
        bucketMask = 0
        positions?.deallocate()
        positions = nil
        if hadNonPlain {
            for slot in 0..<used where hashes[slot] != 0 {
                (values + slot &* valuesPerEntry).deinitializeRegisters(count: valuesPerEntry)
            }
        }
        Self.release(values, sizeClass, capacity: oldCapacity, isSet: isSet)
    }

    /// Makes room for another entry: by closing the gaps if there are many, or else in larger storage.
    @inline(never)
    private func makeRoom() {
        let needed = count + count / 4 + 1
        rebuild(capacity: needed <= used ? needed : (used < 512 ? used * 4 : used * 2))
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
        if oldPositions == nil, oldFirst == 0, oldCount == used {
            moved.moveInitialize(from: values, count: oldCount &* valuesPerEntry)
            let dstHashes = self.hashes
            dstHashes.initialize(from: hashes, count: oldCount)
            if bucketMask != 0 {
                let mask = bucketMask
                let dstBuckets = buckets
                let dstLinks = links
                for index in 0..<oldCount {
                    let hash = dstHashes[index]
                    let bucket = dstBuckets + (Int(truncatingIfNeeded: hash) & mask)
                    dstLinks[index] = bucket.pointee
                    bucket.pointee = UInt32(truncatingIfNeeded: index &+ 1)
                }
            }
            slot = oldCount
        } else {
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
            if key.isObject {
                let target = key.words.pointee
                while slot < used {
                    if hashes[slot] == hash,
                        (values + slot &* valuesPerEntry).words.pointee.isSame(as: target)
                    {
                        return slot
                    }
                    slot &+= 1
                }
                return -1
            }
            while slot < used {
                if hashes[slot] == hash, JSValueKey.areSame(values + slot &* valuesPerEntry, key) {
                    return slot
                }
                slot &+= 1
            }
            return -1
        }
        var next = buckets[Int(truncatingIfNeeded: hash) & bucketMask]
        if key.isObject {
            let target = key.words.pointee
            while next != 0 {
                let slot = Int(next) &- 1
                if hashes[slot] == hash, (values + slot &* valuesPerEntry).words.pointee.isSame(as: target) {
                    return slot
                }
                next = links[slot]
            }
            return -1
        }
        if key.isNumber {
            let number = key.number
            if number == number, number != 0 {
                let target = key.words.pointee
                while next != 0 {
                    let slot = Int(next) &- 1
                    if hashes[slot] == hash,
                        (values + slot &* valuesPerEntry).words.pointee.isSame(as: target)
                    {
                        return slot
                    }
                    next = links[slot]
                }
                return -1
            }
        }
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
            if !key.isPlain {
                holdsNonPlain = true
                if key.isObject, !holdsObjects { noteObject() }
            }
        }
        hashes[slot] = hash
        link(slot, hash)
        positions?[slot] = endPosition
        endPosition &+= 1
        used = slot &+ 1
        count &+= 1
        return entry
    }

    /// Bulk-adds elements from a dense array buffer into an empty or small `Set`.
    @inline(__always)
    func addSetElements(from elements: UnsafePointer<JSValue>, count elementCount: Int) {
        assert(isSet)
        guard elementCount > 0 else { return }
        if used == 0, elementCount > capacity { allocate(elementCount) }
        if used == 0, elementCount <= Self.smallSetCapacities.two, bucketMask == 0, positions == nil {
            let dstValues = values.unsafelyUnwrapped
            let dstHashes = hashes
            var written = 0
            var nonPlain = holdsNonPlain
            var objects = holdsObjects
            for index in 0..<elementCount {
                let item = elements + index
                let hash = JSValueKey.hash(item)
                var duplicate = false
                var slot = 0
                while slot < written {
                    if dstHashes[slot] == hash, JSValueKey.areSame(dstValues + slot, item) {
                        duplicate = true
                        break
                    }
                    slot &+= 1
                }
                if duplicate { continue }
                let entry = dstValues + written
                if item.isNumber {
                    let number = item.number
                    entry.setNumber(number == 0 ? 0 : number)
                } else {
                    entry.initializeCopy(of: item)
                    if !item.isPlain {
                        nonPlain = true
                        if item.isObject { objects = true }
                    }
                }
                dstHashes[written] = hash
                written &+= 1
            }
            used = written
            count = written
            endPosition = written
            holdsNonPlain = nonPlain
            if objects, !holdsObjects { noteObject() }
            return
        }
        reserveCapacity(elementCount)
        for index in 0..<elementCount { add(elements + index) }
    }

    /// Single-lookup helper for `Map.groupBy`: appends `value` to the existing bucket array for `key`,
    /// or calls `makeBucket()` to create and insert a new bucket array.
    @inline(__always)
    func appendToGroup(
        _ key: UnsafePointer<JSValue>,
        _ value: UnsafePointer<JSValue>,
        makeBucket: () -> JSObject
    ) {
        let hash = JSValueKey.hash(key)
        let slot = find(key, hash)
        if slot >= 0 {
            let existing = values.unsafelyUnwrapped + (slot &* 2 &+ 1)
            if existing.isObject {
                existing.knownObject._withUnsafeGuaranteedRef { $0.appendElement(value.pointee) }
            }
            return
        }
        let bucket = makeBucket()
        bucket.appendElement(value.pointee)
        holdsNonPlain = true
        if !holdsObjects { noteObject() }
        (append(key, hash) + 1).initialize(to: .object(bucket))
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

    /// The value of a number key, until something changes the collection.
    @inline(__always)
    func value(forNumber key: UnsafePointer<JSValue>) -> UnsafePointer<JSValue>? {
        let number = key.number
        let hash = JSValueKey.hashNumber(number)
        if number == number {
            guard let values else { return nil }
            let canonical = number == 0 ? 0.0 : number
            let slot: Int
            if bucketMask == 0 {
                var index = first
                var found = -1
                while index < used {
                    if hashes[index] == hash {
                        let candidate = values + index &* 2
                        if candidate.isNumber, candidate.number == canonical {
                            found = index
                            break
                        }
                    }
                    index &+= 1
                }
                slot = found
            } else {
                var next = buckets[Int(truncatingIfNeeded: hash) & bucketMask]
                var found = -1
                while next != 0 {
                    let index = Int(next) &- 1
                    if hashes[index] == hash {
                        let candidate = values + index &* 2
                        if candidate.isNumber, candidate.number == canonical {
                            found = index
                            break
                        }
                    }
                    next = links[index]
                }
                slot = found
            }
            return slot < 0 ? nil : UnsafePointer(values + (slot &* 2 &+ 1))
        }
        let slot = find(key, hash)
        return slot < 0 ? nil : value(at: slot)
    }

    /// Inserts or updates a number key entry without generic key-tag branching.
    @inline(__always)
    func setNumberKey(_ key: UnsafePointer<JSValue>, _ value: UnsafePointer<JSValue>) {
        let number = key.number
        let hash = JSValueKey.hashNumber(number)
        let slot: Int
        if number == number, let values {
            let canonical = number == 0 ? 0.0 : number
            if bucketMask == 0 {
                var index = first
                var found = -1
                while index < used {
                    if hashes[index] == hash {
                        let candidate = values + index &* 2
                        if candidate.isNumber, candidate.number == canonical {
                            found = index
                            break
                        }
                    }
                    index &+= 1
                }
                slot = found
            } else {
                var next = buckets[Int(truncatingIfNeeded: hash) & bucketMask]
                var found = -1
                while next != 0 {
                    let index = Int(next) &- 1
                    if hashes[index] == hash {
                        let candidate = values + index &* 2
                        if candidate.isNumber, candidate.number == canonical {
                            found = index
                            break
                        }
                    }
                    next = links[index]
                }
                slot = found
            }
        } else {
            slot = find(key, hash)
        }
        if slot >= 0 {
            let valuePtr = values.unsafelyUnwrapped + (slot &* 2 &+ 1)
            if value.isPlain, valuePtr.holdsPlainData {
                valuePtr.words.pointee = value.words.pointee
            } else {
                if !value.isPlain {
                    holdsNonPlain = true
                    if value.isObject, !holdsObjects { noteObject() }
                }
                valuePtr.store(value.pointee)
            }
            return
        }
        if !value.isPlain {
            holdsNonPlain = true
            if value.isObject, !holdsObjects { noteObject() }
        }
        if used == capacity { makeRoom() }
        let newSlot = used
        let entry = values.unsafelyUnwrapped + newSlot &* 2
        entry.setNumber(number == 0 ? 0 : number)
        hashes[newSlot] = hash
        link(newSlot, hash)
        positions?[newSlot] = endPosition
        endPosition &+= 1
        used = newSlot &+ 1
        count &+= 1
        (entry + 1).initializeCopy(of: value)
    }

    /// Adds a number value to a `Set` that lacks it without generic key-tag branching.
    @inline(__always)
    func addNumber(_ value: UnsafePointer<JSValue>) {
        let number = value.number
        let hash = JSValueKey.hashNumber(number)
        if number == number {
            let canonical = number == 0 ? 0.0 : number
            if let values {
                if bucketMask == 0 {
                    var index = first
                    while index < used {
                        if hashes[index] == hash {
                            let candidate = values + index
                            if candidate.isNumber, candidate.number == canonical { return }
                        }
                        index &+= 1
                    }
                } else {
                    var next = buckets[Int(truncatingIfNeeded: hash) & bucketMask]
                    while next != 0 {
                        let index = Int(next) &- 1
                        if hashes[index] == hash {
                            let candidate = values + index
                            if candidate.isNumber, candidate.number == canonical { return }
                        }
                        next = links[index]
                    }
                }
            }
            if used == capacity { makeRoom() }
            let newSlot = used
            (values.unsafelyUnwrapped + newSlot).setNumber(canonical)
            hashes[newSlot] = hash
            link(newSlot, hash)
            positions?[newSlot] = endPosition
            endPosition &+= 1
            used = newSlot &+ 1
            count &+= 1
            return
        }
        if find(value, hash) < 0 { _ = append(value, hash) }
    }

    /// The value of an object key, until something changes the collection.
    @inline(__always)
    func value(forObject key: UnsafePointer<JSValue>) -> UnsafePointer<JSValue>? {
        guard let values else { return nil }
        let bits = UInt64(UInt(bitPattern: key.knownObject.toOpaque()))
        let rawHash = UInt32(truncatingIfNeeded: ((bits ^ (bits >> 4)) &* 0x9E37_79B9_7F4A_7C15) >> 32)
        let hash = rawHash == 0 ? 1 : rawHash
        let target = key.words.pointee
        let slot: Int
        if bucketMask == 0 {
            var index = first
            var found = -1
            while index < used {
                if hashes[index] == hash, (values + index &* 2).words.pointee.isSame(as: target) {
                    found = index
                    break
                }
                index &+= 1
            }
            slot = found
        } else {
            var next = buckets[Int(truncatingIfNeeded: hash) & bucketMask]
            var found = -1
            while next != 0 {
                let index = Int(next) &- 1
                if hashes[index] == hash, (values + index &* 2).words.pointee.isSame(as: target) {
                    found = index
                    break
                }
                next = links[index]
            }
            slot = found
        }
        return slot < 0 ? nil : UnsafePointer(values + (slot &* 2 &+ 1))
    }

    /// Inserts or updates an object key entry without generic key-tag branching.
    @inline(__always)
    func setObjectKey(_ key: UnsafePointer<JSValue>, _ value: UnsafePointer<JSValue>) {
        let bits = UInt64(UInt(bitPattern: key.knownObject.toOpaque()))
        let rawHash = UInt32(truncatingIfNeeded: ((bits ^ (bits >> 4)) &* 0x9E37_79B9_7F4A_7C15) >> 32)
        let hash = rawHash == 0 ? 1 : rawHash
        let target = key.words.pointee
        var slot = -1
        if let values {
            if bucketMask == 0 {
                var index = first
                while index < used {
                    if hashes[index] == hash, (values + index &* 2).words.pointee.isSame(as: target) {
                        slot = index
                        break
                    }
                    index &+= 1
                }
            } else {
                var next = buckets[Int(truncatingIfNeeded: hash) & bucketMask]
                while next != 0 {
                    let index = Int(next) &- 1
                    if hashes[index] == hash, (values + index &* 2).words.pointee.isSame(as: target) {
                        slot = index
                        break
                    }
                    next = links[index]
                }
            }
        }
        if slot >= 0 {
            let valuePtr = values.unsafelyUnwrapped + (slot &* 2 &+ 1)
            if value.isPlain, valuePtr.holdsPlainData {
                valuePtr.words.pointee = value.words.pointee
            } else {
                if !value.isPlain {
                    holdsNonPlain = true
                    if value.isObject, !holdsObjects { noteObject() }
                }
                valuePtr.store(value.pointee)
            }
            return
        }
        if !value.isPlain { holdsNonPlain = true }
        if used == capacity { makeRoom() }
        let newSlot = used
        let entry = values.unsafelyUnwrapped + newSlot &* 2
        _ = key.knownObject.retain()
        entry.words.pointee = target
        holdsNonPlain = true
        if !holdsObjects { noteObject() }
        hashes[newSlot] = hash
        link(newSlot, hash)
        positions?[newSlot] = endPosition
        endPosition &+= 1
        used = newSlot &+ 1
        count &+= 1
        (entry + 1).initializeCopy(of: value)
    }

    /// The value of an inline-string key, until something changes the collection.
    @inline(__always)
    func value(forInlineString key: UnsafePointer<JSValue>) -> UnsafePointer<JSValue>? {
        guard let values else { return nil }
        let target = key.words.pointee
        let hash = JSValueKey.mix(
            target.payload.bitPattern,
            UInt64(target.upper) | (UInt64(target.high) << 32)
        )
        let slot: Int
        if bucketMask == 0 {
            var index = first
            var found = -1
            while index < used {
                if hashes[index] == hash, (values + index &* 2).words.pointee.isSame(as: target) {
                    found = index
                    break
                }
                index &+= 1
            }
            slot = found
        } else {
            var next = buckets[Int(truncatingIfNeeded: hash) & bucketMask]
            var found = -1
            while next != 0 {
                let index = Int(next) &- 1
                if hashes[index] == hash, (values + index &* 2).words.pointee.isSame(as: target) {
                    found = index
                    break
                }
                next = links[index]
            }
            slot = found
        }
        return slot < 0 ? nil : UnsafePointer(values + (slot &* 2 &+ 1))
    }

    /// Inserts or updates an inline-string key entry without generic key-tag branching or ARC.
    @inline(__always)
    func setInlineStringKey(_ key: UnsafePointer<JSValue>, _ value: UnsafePointer<JSValue>) {
        let target = key.words.pointee
        let hash = JSValueKey.mix(
            target.payload.bitPattern,
            UInt64(target.upper) | (UInt64(target.high) << 32)
        )
        var slot = -1
        if let values {
            if bucketMask == 0 {
                var index = first
                while index < used {
                    if hashes[index] == hash, (values + index &* 2).words.pointee.isSame(as: target) {
                        slot = index
                        break
                    }
                    index &+= 1
                }
            } else {
                var next = buckets[Int(truncatingIfNeeded: hash) & bucketMask]
                while next != 0 {
                    let index = Int(next) &- 1
                    if hashes[index] == hash, (values + index &* 2).words.pointee.isSame(as: target) {
                        slot = index
                        break
                    }
                    next = links[index]
                }
            }
        }
        if slot >= 0 {
            let valuePtr = values.unsafelyUnwrapped + (slot &* 2 &+ 1)
            if value.isPlain, valuePtr.holdsPlainData {
                valuePtr.words.pointee = value.words.pointee
            } else {
                if !value.isPlain {
                    holdsNonPlain = true
                    if value.isObject, !holdsObjects { noteObject() }
                }
                valuePtr.store(value.pointee)
            }
            return
        }
        if !value.isPlain {
            holdsNonPlain = true
            if value.isObject, !holdsObjects { noteObject() }
        }
        if used == capacity { makeRoom() }
        let newSlot = used
        let entry = values.unsafelyUnwrapped + newSlot &* 2
        entry.words.pointee = target
        hashes[newSlot] = hash
        link(newSlot, hash)
        positions?[newSlot] = endPosition
        endPosition &+= 1
        used = newSlot &+ 1
        count &+= 1
        (entry + 1).initializeCopy(of: value)
    }

    @inline(__always)
    func set(_ key: UnsafePointer<JSValue>, _ value: UnsafePointer<JSValue>) {
        let hash = JSValueKey.hash(key)
        let slot = find(key, hash)
        if slot >= 0 {
            let valuePtr = values.unsafelyUnwrapped + (slot &* 2 &+ 1)
            if value.isPlain, valuePtr.holdsPlainData {
                valuePtr.words.pointee = value.words.pointee
            } else {
                if !value.isPlain {
                    holdsNonPlain = true
                    if value.isObject, !holdsObjects { noteObject() }
                }
                valuePtr.store(value.pointee)
            }
        } else {
            if !value.isPlain {
                holdsNonPlain = true
                if value.isObject, !holdsObjects { noteObject() }
            }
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
        copy.holdsNonPlain = holdsNonPlain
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
    func union(_ other: JSCollection, into target: JSCollection? = nil) -> JSCollection {
        let combined = count &+ other.count
        if bucketMask == 0, other.bucketMask == 0, positions == nil, other.positions == nil,
            first == 0, other.first == 0, count == used, other.count == other.used,
            combined <= Self.smallSetCapacities.two
        {
            let initial = max(count, other.count)
            let result = target ?? JSCollection(isSet: true, initialCapacity: initial)
            if target != nil { result.prepareForReuse(initialCapacity: initial) }
            guard combined > 0 else { return result }
            var dstValues = result.values.unsafelyUnwrapped
            var dstHashes = result.hashes
            var dstCapacity = result.capacity
            var written = count
            if let srcValues = values, written > 0 {
                if !holdsNonPlain {
                    dstValues.words.update(from: srcValues.words, count: written)
                } else {
                    for slot in 0..<written { (dstValues + slot).initializeCopy(of: srcValues + slot) }
                }
                dstHashes.initialize(from: hashes, count: written)
            }
            let baseCount = written
            var nonPlain = holdsNonPlain
            var objects = holdsObjects
            if let otherValues = other.values, other.used > 0 {
                let otherHashes = other.hashes
                for otherSlot in 0..<other.used {
                    let hash = otherHashes[otherSlot]
                    let key = otherValues + otherSlot
                    var found = false
                    var index = 0
                    while index < baseCount {
                        if dstHashes[index] == hash, JSValueKey.areSame(dstValues + index, key) {
                            found = true
                            break
                        }
                        index &+= 1
                    }
                    if found { continue }
                    if written == dstCapacity {
                        result.used = written
                        result.count = written
                        result.endPosition = written
                        result.holdsNonPlain = nonPlain
                        if objects { result.holdsObjects = true }
                        result.rebuild(capacity: combined)
                        dstValues = result.values.unsafelyUnwrapped
                        dstHashes = result.hashes
                        dstCapacity = result.capacity
                    }
                    if !other.holdsNonPlain {
                        (dstValues + written).words.pointee = key.words.pointee
                    } else {
                        (dstValues + written).initializeCopy(of: key)
                        if !key.isPlain {
                            nonPlain = true
                            if key.isObject { objects = true }
                        }
                    }
                    dstHashes[written] = hash
                    if result.bucketMask != 0 { result.link(written, hash) }
                    written &+= 1
                }
            }
            result.used = written
            result.count = written
            result.endPosition = written
            result.holdsNonPlain = nonPlain
            if objects { result.holdsObjects = true }
            return result
        }
        let needed = combined <= Self.smallSetCapacities.two ? combined : max(count, other.count)
        let result = target ?? JSCollection(isSet: true, initialCapacity: needed)
        if target != nil { result.prepareForReuse(initialCapacity: needed) }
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
    func intersection(_ other: JSCollection, into target: JSCollection? = nil) -> JSCollection {
        let (smaller, larger) = count <= other.count ? (self, other) : (other, self)
        if smaller.count == 0 { return target ?? JSCollection(isSet: true) }
        if smaller.bucketMask == 0, larger.bucketMask == 0, smaller.positions == nil,
            larger.positions == nil, smaller.first == 0, larger.first == 0,
            smaller.count == smaller.used, larger.count == larger.used,
            smaller.count <= Self.smallSetCapacities.two,
            let smallValues = smaller.values, let largeValues = larger.values
        {
            let result = target ?? JSCollection(isSet: true, initialCapacity: smaller.count)
            if target != nil { result.prepareForReuse(initialCapacity: smaller.count) }
            let dstValues = result.values.unsafelyUnwrapped
            let dstHashes = result.hashes
            let smallHashes = smaller.hashes
            let largeHashes = larger.hashes
            let largeCount = larger.used
            var written = 0
            var nonPlain = false
            var objects = false
            for smallSlot in 0..<smaller.used {
                let hash = smallHashes[smallSlot]
                let key = smallValues + smallSlot
                var largeSlot = 0
                while largeSlot < largeCount {
                    if largeHashes[largeSlot] == hash, JSValueKey.areSame(largeValues + largeSlot, key) {
                        if !smaller.holdsNonPlain {
                            (dstValues + written).words.pointee = key.words.pointee
                        } else {
                            (dstValues + written).initializeCopy(of: key)
                            if !key.isPlain {
                                nonPlain = true
                                if key.isObject { objects = true }
                            }
                        }
                        dstHashes[written] = hash
                        written &+= 1
                        break
                    }
                    largeSlot &+= 1
                }
            }
            result.used = written
            result.count = written
            result.endPosition = written
            result.holdsNonPlain = nonPlain
            if objects { result.holdsObjects = true }
            return result
        }
        let needed = smaller.count <= Self.smallSetCapacities.two ? smaller.count : 0
        let result = target ?? JSCollection(isSet: true, initialCapacity: needed)
        if target != nil { result.prepareForReuse(initialCapacity: needed) }
        smaller.forEach { key, hash in
            if larger.find(key, hash) >= 0 { _ = result.append(key, hash) }
            return true
        }
        return result
    }

    /// The entries of this set that the other one lacks.
    func difference(_ other: JSCollection, into target: JSCollection? = nil) -> JSCollection {
        if count == 0 { return target ?? JSCollection(isSet: true) }
        if bucketMask == 0, other.bucketMask == 0, positions == nil, other.positions == nil,
            first == 0, other.first == 0, count == used, other.count == other.used,
            count <= Self.smallSetCapacities.two, let srcValues = values
        {
            let result = target ?? JSCollection(isSet: true, initialCapacity: count)
            if target != nil { result.prepareForReuse(initialCapacity: count) }
            let dstValues = result.values.unsafelyUnwrapped
            let dstHashes = result.hashes
            let srcHashes = hashes
            let otherValues = other.values
            let otherHashes = other.hashes
            let otherCount = other.used
            var written = 0
            var nonPlain = false
            var objects = false
            for srcSlot in 0..<used {
                let hash = srcHashes[srcSlot]
                let key = srcValues + srcSlot
                var found = false
                if let otherValues {
                    var otherSlot = 0
                    while otherSlot < otherCount {
                        if otherHashes[otherSlot] == hash, JSValueKey.areSame(otherValues + otherSlot, key) {
                            found = true
                            break
                        }
                        otherSlot &+= 1
                    }
                }
                if !found {
                    if !holdsNonPlain {
                        (dstValues + written).words.pointee = key.words.pointee
                    } else {
                        (dstValues + written).initializeCopy(of: key)
                        if !key.isPlain {
                            nonPlain = true
                            if key.isObject { objects = true }
                        }
                    }
                    dstHashes[written] = hash
                    written &+= 1
                }
            }
            result.used = written
            result.count = written
            result.endPosition = written
            result.holdsNonPlain = nonPlain
            if objects { result.holdsObjects = true }
            return result
        }
        let needed = count <= Self.smallSetCapacities.two ? count : 0
        let result = target ?? JSCollection(isSet: true, initialCapacity: needed)
        if target != nil { result.prepareForReuse(initialCapacity: needed) }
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
        if count == 0 { return true }
        if bucketMask == 0, other.bucketMask == 0, positions == nil, other.positions == nil,
            first == 0, other.first == 0, count == used, other.count == other.used,
            let srcValues = values, let otherValues = other.values
        {
            let srcHashes = hashes
            let otherHashes = other.hashes
            let otherCount = other.used
            for srcSlot in 0..<used {
                let hash = srcHashes[srcSlot]
                let key = srcValues + srcSlot
                var found = false
                var otherSlot = 0
                while otherSlot < otherCount {
                    if otherHashes[otherSlot] == hash, JSValueKey.areSame(otherValues + otherSlot, key) {
                        found = true
                        break
                    }
                    otherSlot &+= 1
                }
                if !found { return false }
            }
            return true
        }
        var isSubset = true
        forEach { key, hash in
            isSubset = other.find(key, hash) >= 0
            return isSubset
        }
        return isSubset
    }

    func isDisjoint(from other: JSCollection) -> Bool {
        let (smaller, larger) = count <= other.count ? (self, other) : (other, self)
        if smaller.count == 0 { return true }
        if smaller.bucketMask == 0, larger.bucketMask == 0, smaller.positions == nil,
            larger.positions == nil, smaller.first == 0, larger.first == 0,
            smaller.count == smaller.used, larger.count == larger.used,
            let smallValues = smaller.values, let largeValues = larger.values
        {
            let smallHashes = smaller.hashes
            let largeHashes = larger.hashes
            let largeCount = larger.used
            for smallSlot in 0..<smaller.used {
                let hash = smallHashes[smallSlot]
                let key = smallValues + smallSlot
                var largeSlot = 0
                while largeSlot < largeCount {
                    if largeHashes[largeSlot] == hash, JSValueKey.areSame(largeValues + largeSlot, key) {
                        return false
                    }
                    largeSlot &+= 1
                }
            }
            return true
        }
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
