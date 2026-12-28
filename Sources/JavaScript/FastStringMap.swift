import Foundation

/// A packed ASCII key for the engine's short identifier and property names.
/// It avoids retaining a Swift String and hashing its bytes on every lookup.
struct PackedASCII {
    var word0: UInt64 = 0
    var word1: UInt64 = 0
    var length: UInt8 = 0
    /// 0 empty, 1 occupied, 2 tombstone.
    var state: UInt8 = 0

    @inline(__always)
    var hash: Int {
        var value = word0 ^ (word1 &* 0x9e37_79b9_7f4a_7c15) ^ (UInt64(length) &* 0xbf58_476d_1ce4_e5b9)
        value ^= value >> 33
        value &*= 0xff51_afd7_ed55_8ccd
        value ^= value >> 33
        return Int(truncatingIfNeeded: value)
    }
}

protocol FastStringKey: Hashable {
    var packedASCII: PackedASCII? { get }
    var fastKeyHash: UInt32 { get }
    static func unpackPackedASCII(_ packed: PackedASCII) -> Self
}

protocol FastMapStoredValue {
    static var fastMapEmpty: Self { get }
}

extension PackedASCII {
    /// Canonical spelling of a non-negative integer, such as an index, without allocating a string.
    /// Nil when it takes more than 16 digits.
    @inline(__always)
    static func integer(_ value: Int, radix: UInt64 = 10) -> PackedASCII? {
        guard value >= 0 else { return nil }
        var rest = UInt64(bitPattern: Int64(value))
        var packed = PackedASCII(state: 1)
        repeat {
            guard packed.length < 16 else { return nil }
            let digit = rest % radix
            // The last digit comes first, and each one before it moves it up.
            packed.prepend(UInt8(truncatingIfNeeded: digit < 10 ? 48 + digit : 87 + digit))
            rest /= radix
        } while rest > 0
        return packed
    }

    /// Puts `byte` in front of the text, which has room for it.
    @inline(__always)
    mutating func prepend(_ byte: UInt8) {
        word1 = word1 << 8 | word0 >> 56
        word0 = word0 << 8 | UInt64(byte)
        length &+= 1
    }

    @inline(__always)
    static func unpackString(word0: UInt64, word1: UInt64, length: UInt8) -> String {
        var words = (word0.littleEndian, word1.littleEndian)
        return withUnsafeBytes(of: &words) { raw in
            String(decoding: raw.prefix(Int(length)), as: UTF8.self)
        }
    }

    static let length: PackedASCII = "length".packedASCII!
    static let prototype: PackedASCII = "prototype".packedASCII!

    /// Whether the text could be an array index.
    @inline(__always)
    var startsWithDigit: Bool { 48...57 ~= word0 & 0xFF }
    /// Whether the text could be a canonical number, such as `-0`, `Infinity` or `NaN`.
    @inline(__always)
    var mayBeNumeric: Bool {
        switch UInt8(truncatingIfNeeded: word0) {
        case 48...57, UInt8(ascii: "-"), UInt8(ascii: "I"), UInt8(ascii: "N"): true
        default: false
        }
    }
}

extension String: FastStringKey {
    @inline(__always)
    var packedASCII: PackedASCII? {
        let utf8 = self.utf8
        let count = utf8.count
        guard count > 0, count <= 16 else { return nil }
        var word0: UInt64 = 0
        var word1: UInt64 = 0
        var contiguous = false
        utf8.withContiguousStorageIfAvailable { buffer in
            contiguous = true
            let base = UnsafeRawPointer(buffer.baseAddress!)
            if count >= 8 {
                word0 = UInt64(littleEndian: base.loadUnaligned(as: UInt64.self))
                let remaining = count - 8
                if remaining == 8 {
                    word1 = UInt64(littleEndian: base.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
                } else if remaining > 0 {
                    let offset = base.advanced(by: 8)
                    var value: UInt64 = 0
                    if remaining >= 4 {
                        value = UInt64(UInt32(littleEndian: offset.loadUnaligned(as: UInt32.self)))
                        if remaining > 4 {
                            for index in 4..<remaining {
                                value |= UInt64(buffer[8 + index]) << UInt64(index &* 8)
                            }
                        }
                    } else {
                        for index in 0..<remaining {
                            value |= UInt64(buffer[8 + index]) << UInt64(index &* 8)
                        }
                    }
                    word1 = value
                }
            } else if count >= 4 {
                word0 = UInt64(UInt32(littleEndian: base.loadUnaligned(as: UInt32.self)))
                for index in 4..<count {
                    word0 |= UInt64(buffer[index]) << UInt64(index &* 8)
                }
            } else {
                for index in 0..<count {
                    word0 |= UInt64(buffer[index]) << UInt64(index &* 8)
                }
            }
        }
        if !contiguous {
            var index = 0
            for byte in utf8 {
                guard byte < 128 else { return nil }
                if index < 8 {
                    word0 |= UInt64(byte) << UInt64(index &* 8)
                } else {
                    word1 |= UInt64(byte) << UInt64((index - 8) &* 8)
                }
                index += 1
            }
        }
        guard (word0 & 0x8080_8080_8080_8080) == 0, (word1 & 0x8080_8080_8080_8080) == 0 else {
            return nil
        }
        return PackedASCII(word0: word0, word1: word1, length: UInt8(count), state: 1)
    }

    static func unpackPackedASCII(_ packed: PackedASCII) -> String {
        PackedASCII.unpackString(word0: packed.word0, word1: packed.word1, length: packed.length)
    }

    var fastKeyHash: UInt32 {
        var text = self
        return text.withUTF8 { bytes in
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            for byte in bytes {
                hash ^= UInt64(byte)
                hash &*= 0x1000_0000_1b3
            }
            return UInt32(truncatingIfNeeded: hash ^ (hash >> 32))
        }
    }
}

extension FastStringMap: Sendable where Key: Sendable, Value: Sendable {}

extension Int: FastMapStoredValue {
    static var fastMapEmpty: Int { 0 }
}

extension Int32: FastMapStoredValue {
    static var fastMapEmpty: Int32 { 0 }
}

/// A copy-on-write string map with inline storage for short ASCII keys and a
/// dictionary fallback for longer or non-ASCII keys.
///
/// The short-key table is backed by a single COW-managed allocation holding both
/// keys and values, so empty maps carry a single nil pointer, insertions allocate
/// once, probes avoid array bounds checks, and unique mutations perform a single
/// `isKnownUniquelyReferenced` check instead of separate checks per array.
struct FastStringMap<Key: FastStringKey, Value: FastMapStoredValue>: ExpressibleByDictionaryLiteral {
    private final class ShortTable: @unchecked Sendable {
        let capacity: Int
        var count = 0
        var tombstones = 0
        /// Two-bit Bloom filter over key hashes so absent probes reject without touching `slots`.
        var bloom: UInt64 = 0
        private let buffer: UnsafeMutableRawPointer
        let slots: UnsafeMutablePointer<PackedASCII>
        let values: UnsafeMutablePointer<Value>

        private static var alignment: Int {
            max(MemoryLayout<PackedASCII>.alignment, MemoryLayout<Value>.alignment)
        }

        @inline(__always)
        private static func valuesOffset(for capacity: Int) -> Int {
            let slotsBytes = capacity * MemoryLayout<PackedASCII>.stride
            let align = MemoryLayout<Value>.alignment
            return (slotsBytes + align - 1) & ~(align - 1)
        }

        init(capacity: Int) {
            self.capacity = capacity
            let vOffset = Self.valuesOffset(for: capacity)
            let totalBytes = vOffset + capacity * MemoryLayout<Value>.stride
            let raw = UnsafeMutableRawPointer.allocate(byteCount: totalBytes, alignment: Self.alignment)
            self.buffer = raw
            let slotsPtr = raw.initializeMemory(
                as: PackedASCII.self,
                repeating: PackedASCII(),
                count: capacity
            )
            let valuesPtr = raw.advanced(by: vOffset).initializeMemory(
                as: Value.self,
                repeating: .fastMapEmpty,
                count: capacity
            )
            self.slots = slotsPtr
            self.values = valuesPtr
        }

        deinit {
            values.deinitialize(count: capacity)
            buffer.deallocate()
        }

        @inline(__always)
        private static func bloomBits(_ hash: UInt64) -> UInt64 {
            (UInt64(1) << (hash & 63)) | (UInt64(1) << ((hash >> 6) & 63))
        }

        @inline(__always)
        func find(_ packed: PackedASCII) -> Int? {
            let rawHash = UInt64(bitPattern: Int64(packed.hash))
            let bits = Self.bloomBits(rawHash)
            if (bloom & bits) != bits { return nil }
            let mask = capacity - 1
            var index = Int(truncatingIfNeeded: rawHash) & mask
            let slots = self.slots
            while true {
                let slot = slots[index]
                if slot.state == 0 { return nil }
                if slot.state == 1, slot.length == packed.length, slot.word0 == packed.word0,
                    slot.word1 == packed.word1
                {
                    return index
                }
                index = (index + 1) & mask
            }
        }

        /// Finds an existing slot for `packed` or allocates the first available
        /// empty/tombstone slot and returns `(index, inserted)`.
        @inline(__always)
        func reserveSlot(for packed: PackedASCII) -> (index: Int, inserted: Bool) {
            let rawHash = UInt64(bitPattern: Int64(packed.hash))
            let mask = capacity - 1
            var index = Int(truncatingIfNeeded: rawHash) & mask
            var firstTombstone = -1
            let slots = self.slots
            while true {
                let slot = slots[index]
                if slot.state == 0 {
                    let target = firstTombstone >= 0 ? firstTombstone : index
                    if firstTombstone >= 0 { tombstones -= 1 }
                    var stored = packed
                    stored.state = 1
                    slots[target] = stored
                    bloom |= Self.bloomBits(rawHash)
                    count += 1
                    return (target, true)
                }
                if slot.state == 2 {
                    if firstTombstone < 0 { firstTombstone = index }
                } else if slot.length == packed.length, slot.word0 == packed.word0,
                    slot.word1 == packed.word1
                {
                    return (index, false)
                }
                index = (index + 1) & mask
            }
        }

        @inline(__always)
        func insertFreshSlot(_ packed: PackedASCII) -> Int {
            let rawHash = UInt64(bitPattern: Int64(packed.hash))
            let mask = capacity - 1
            var index = Int(truncatingIfNeeded: rawHash) & mask
            let slots = self.slots
            while slots[index].state != 0 {
                index = (index + 1) & mask
            }
            var stored = packed
            stored.state = 1
            slots[index] = stored
            bloom |= Self.bloomBits(rawHash)
            count += 1
            return index
        }

        func copy() -> ShortTable {
            let clone = ShortTable(capacity: capacity)
            clone.count = count
            clone.tombstones = tombstones
            clone.bloom = bloom
            for index in 0..<capacity {
                let slot = slots[index]
                clone.slots[index] = slot
                if slot.state == 1 {
                    clone.values[index] = values[index]
                }
            }
            return clone
        }
    }

    private struct LongEntry {
        var key: Key?
        var value: Value
        var hash: UInt32
        /// 0 empty, 1 occupied, 2 tombstone.
        var state: UInt8
    }

    private final class LongTable: @unchecked Sendable {
        var capacity: Int
        var count = 0
        var tombstones = 0
        let entries: UnsafeMutablePointer<LongEntry>

        init(capacity: Int) {
            self.capacity = capacity
            let entries = UnsafeMutablePointer<LongEntry>.allocate(capacity: capacity)
            entries.initialize(
                repeating: LongEntry(key: nil, value: .fastMapEmpty, hash: 0, state: 0),
                count: capacity
            )
            self.entries = entries
        }

        deinit {
            entries.deinitialize(count: capacity)
            entries.deallocate()
        }

        @inline(__always)
        func find(_ key: Key, hash: UInt32) -> Int? {
            let mask = capacity - 1
            var index = Int(hash) & mask
            let entries = self.entries
            while true {
                let state = entries[index].state
                if state == 0 { return nil }
                if state == 1, entries[index].hash == hash, entries[index].key == key {
                    return index
                }
                index = (index + 1) & mask
            }
        }

        @inline(__always)
        func reserveSlot(for key: Key, hash: UInt32) -> (index: Int, inserted: Bool) {
            let mask = capacity - 1
            var index = Int(hash) & mask
            var firstTombstone = -1
            let entries = self.entries
            while true {
                let state = entries[index].state
                if state == 0 {
                    let target = firstTombstone >= 0 ? firstTombstone : index
                    if firstTombstone >= 0 { tombstones -= 1 }
                    entries[target].key = key
                    entries[target].hash = hash
                    entries[target].state = 1
                    count += 1
                    return (target, true)
                }
                if state == 2 {
                    if firstTombstone < 0 { firstTombstone = index }
                } else if entries[index].hash == hash, entries[index].key == key {
                    return (index, false)
                }
                index = (index + 1) & mask
            }
        }

        @inline(__always)
        func insertFreshSlot(_ key: Key, value: Value, hash: UInt32) {
            let mask = capacity - 1
            var index = Int(hash) & mask
            let entries = self.entries
            while entries[index].state != 0 {
                index = (index + 1) & mask
            }
            entries[index] = LongEntry(key: key, value: value, hash: hash, state: 1)
            count += 1
        }

        func copy() -> LongTable {
            let clone = LongTable(capacity: capacity)
            clone.count = count
            clone.tombstones = tombstones
            for index in 0..<capacity where entries[index].state != 0 {
                clone.entries[index] = entries[index]
            }
            return clone
        }
    }

    private var table: ShortTable?
    private var longTable: LongTable?
    init() {}

    init(dictionaryLiteral elements: (Key, Value)...) {
        self.init()
        for (key, value) in elements { self[key] = value }
    }

    var count: Int { (table?.count ?? 0) + (longTable?.count ?? 0) }
    var isEmpty: Bool { (table?.count ?? 0) == 0 && (longTable?.count ?? 0) == 0 }

    @inline(__always)
    private mutating func ensureUniqueTable() {
        if table != nil && !isKnownUniquelyReferenced(&table) {
            table = table!.copy()
        }
    }

    @inline(__always)
    private mutating func ensureUniqueLongTable() {
        if longTable != nil && !isKnownUniquelyReferenced(&longTable) {
            longTable = longTable!.copy()
        }
    }

    @inline(__always)
    func lookupPacked(_ packed: PackedASCII) -> Value? {
        guard let table, let index = table.find(packed) else { return nil }
        return table.values[index]
    }

    @inline(__always)
    private func lookupLong(_ key: Key) -> Value? {
        guard let longTable, let index = longTable.find(key, hash: key.fastKeyHash) else { return nil }
        return longTable.entries[index].value
    }

    private mutating func rehashLong(to capacity: Int) {
        let newTable = LongTable(capacity: capacity)
        if let old = longTable {
            for index in 0..<old.capacity where old.entries[index].state == 1 {
                if let key = old.entries[index].key {
                    newTable.insertFreshSlot(
                        key,
                        value: old.entries[index].value,
                        hash: old.entries[index].hash
                    )
                }
            }
        }
        longTable = newTable
    }

    private mutating func setLong(_ key: Key, _ value: Value?) {
        let hash = key.fastKeyHash
        guard let value else {
            guard let longTable, let index = longTable.find(key, hash: hash) else { return }
            ensureUniqueLongTable()
            self.longTable!.entries[index].key = nil
            self.longTable!.entries[index].value = .fastMapEmpty
            self.longTable!.entries[index].state = 2
            self.longTable!.count -= 1
            self.longTable!.tombstones += 1
            return
        }
        guard longTable != nil else {
            let newTable = LongTable(capacity: 2)
            newTable.insertFreshSlot(key, value: value, hash: hash)
            longTable = newTable
            return
        }
        let capacity = longTable!.capacity
        let liveCount = longTable!.count
        if (liveCount + longTable!.tombstones + 1) * 4 <= capacity * 3 {
            ensureUniqueLongTable()
            let index = self.longTable!.reserveSlot(for: key, hash: hash).index
            self.longTable!.entries[index].value = value
            return
        }
        if let index = longTable!.find(key, hash: hash) {
            ensureUniqueLongTable()
            self.longTable!.entries[index].value = value
            return
        }
        let grow = (liveCount + 1) * 2 > capacity
        rehashLong(to: grow ? capacity << 1 : capacity)
        self.longTable!.insertFreshSlot(key, value: value, hash: hash)
    }

    private mutating func rehash(to capacity: Int) {
        let newTable = ShortTable(capacity: capacity)
        if table != nil {
            let unique = isKnownUniquelyReferenced(&table)
            let old = table!
            for index in 0..<old.capacity where old.slots[index].state == 1 {
                let target = newTable.insertFreshSlot(old.slots[index])
                if unique {
                    swap(&newTable.values[target], &old.values[index])
                } else {
                    newTable.values[target] = old.values[index]
                }
            }
        }
        table = newTable
    }

    mutating func setPacked(_ packed: PackedASCII, _ value: Value?) {
        guard let value else {
            guard table != nil, let index = table!.find(packed) else { return }
            ensureUniqueTable()
            table!.slots[index].state = 2
            table!.values[index] = .fastMapEmpty
            table!.count -= 1
            table!.tombstones += 1
            return
        }
        guard table != nil else {
            // A single binding or property needs only one occupied bucket
            // and one empty bucket to terminate probes.
            let newTable = ShortTable(capacity: 2)
            let index = newTable.insertFreshSlot(packed)
            newTable.values[index] = value
            table = newTable
            return
        }
        let capacity = table!.capacity
        let liveCount = table!.count
        // Three quarters full keeps an empty bucket at every capacity and lets
        // objects with three properties stay in four buckets.
        if (liveCount + table!.tombstones + 1) * 4 <= capacity * 3 {
            ensureUniqueTable()
            let index = table!.reserveSlot(for: packed).index
            table!.values[index] = value
            return
        }
        if let index = table!.find(packed) {
            ensureUniqueTable()
            table!.values[index] = value
            return
        }
        // Grow once, or just clear tombstones if the live entries still fit.
        let grow = (liveCount + 1) * 2 > capacity
        rehash(to: grow ? capacity << 1 : capacity)
        let index = table!.insertFreshSlot(packed)
        table!.values[index] = value
    }

    @inline(__always)
    subscript(key: Key) -> Value? {
        get {
            if let packed = key.packedASCII { return lookupPacked(packed) }
            return lookupLong(key)
        }
        set {
            if let packed = key.packedASCII {
                setPacked(packed, newValue)
            } else {
                setLong(key, newValue)
            }
        }
    }

    mutating func reserveCapacity(_ minimum: Int) {
        guard minimum > 1 else { return }
        var capacity = max(table?.capacity ?? 0, 4)
        while capacity * 3 < minimum * 4 { capacity <<= 1 }
        if table == nil || capacity > table!.capacity {
            rehash(to: capacity)
        }
    }
}

extension FastStringMap where Key == JSString {
    @inline(__always)
    subscript(_ name: String) -> Value? {
        get {
            if let packed = name.packedASCII { return lookupPacked(packed) }
            return lookupLong(JSString(name))
        }
        set {
            if let packed = name.packedASCII {
                setPacked(packed, newValue)
            } else {
                setLong(JSString(name), newValue)
            }
        }
    }
}
