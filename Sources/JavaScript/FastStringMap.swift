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
        /// The layout whose names this table holds in the buckets every table of that layout
        /// gives them. Nil once a name has been added or removed since.
        var fixedLayout: UnsafeMutableRawPointer?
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
        func find(_ packed: PackedASCII) -> Int? {
            let mask = capacity - 1
            var index = packed.hash & mask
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
            let mask = capacity - 1
            var index = packed.hash & mask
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
            let mask = capacity - 1
            var index = packed.hash & mask
            let slots = self.slots
            while slots[index].state != 0 {
                index = (index + 1) & mask
            }
            var stored = packed
            stored.state = 1
            slots[index] = stored
            count += 1
            return index
        }

        func copy() -> ShortTable {
            let clone = ShortTable(capacity: capacity)
            clone.count = count
            clone.tombstones = tombstones
            clone.fixedLayout = fixedLayout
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

    private var table: ShortTable?
    private var long = [Key: Value]()
    /// Monotonic counter bumped on structural mutations (insert, delete, rehash,
    /// full-value replacement, `removeAll`). Not bumped by in-place data updates.
    private(set) var structureVersion: UInt64 = 0

    init() {}

    init(dictionaryLiteral elements: (Key, Value)...) {
        self.init()
        for (key, value) in elements { self[key] = value }
    }

    var count: Int { (table?.count ?? 0) + long.count }
    var isEmpty: Bool { (table?.count ?? 0) == 0 && long.isEmpty }

    @inline(__always)
    private func find(_ packed: PackedASCII) -> Int? {
        table?.find(packed)
    }

    @inline(__always)
    private mutating func ensureUniqueTable() {
        if table != nil && !isKnownUniquelyReferenced(&table) {
            table = table!.copy()
        }
    }

    @inline(__always)
    func lookupPacked(_ packed: PackedASCII) -> Value? {
        guard let table, let index = table.find(packed) else { return nil }
        return table.values[index]
    }

    @inline(__always)
    func slotIndex(for packed: PackedASCII) -> Int? {
        table?.find(packed)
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
        structureVersion &+= 1
    }

    mutating func setPacked(_ packed: PackedASCII, _ value: Value?) {
        guard let value else {
            guard table != nil, let index = table!.find(packed) else { return }
            ensureUniqueTable()
            table!.fixedLayout = nil
            table!.slots[index].state = 2
            table!.values[index] = .fastMapEmpty
            table!.count -= 1
            table!.tombstones += 1
            structureVersion &+= 1
            return
        }
        if table != nil, let index = table!.find(packed) {
            ensureUniqueTable()
            table!.values[index] = value
            structureVersion &+= 1
            return
        }
        insertAbsent(packed, value)
    }

    /// Inserts a key that the caller has established is absent.
    mutating func insertAbsent(_ packed: PackedASCII, _ value: Value) {
        let index = reserveAbsentSlot(packed)
        table!.values[index] = value
    }

    /// Finds `packed` or inserts a new entry initialized to `.fastMapEmpty`.
    @inline(__always)
    private mutating func ensurePackedSlot(_ packed: PackedASCII) -> Int {
        if table != nil, let index = table!.find(packed) {
            ensureUniqueTable()
            return index
        }
        return reserveAbsentSlot(packed)
    }

    /// Occupies a slot for an absent key, growing or rehashing first when needed.
    @inline(__always)
    private mutating func reserveAbsentSlot(_ packed: PackedASCII) -> Int {
        structureVersion &+= 1
        guard table != nil else {
            // A single binding or property needs only one occupied bucket
            // and one empty bucket to terminate probes.
            let newTable = ShortTable(capacity: 2)
            table = newTable
            return newTable.insertFreshSlot(packed)
        }
        let capacity = table!.capacity
        let liveCount = table!.count
        // Three quarters full keeps an empty bucket at every capacity and lets
        // objects with three properties stay in four buckets.
        if (liveCount + table!.tombstones + 1) * 4 > capacity * 3 {
            // Grow once, or just clear tombstones if the live entries still fit.
            let grow = (liveCount + 1) * 2 > capacity
            rehash(to: grow ? capacity << 1 : capacity)
        } else {
            ensureUniqueTable()
        }
        table!.fixedLayout = nil
        return table!.reserveSlot(for: packed).index
    }

    @inline(__always)
    subscript(key: Key) -> Value? {
        get {
            if let packed = key.packedASCII { return lookupPacked(packed) }
            return long[key]
        }
        set {
            if let packed = key.packedASCII {
                setPacked(packed, newValue)
            } else if let newValue {
                long[key] = newValue
                structureVersion &+= 1
            } else if long.removeValue(forKey: key) != nil {
                structureVersion &+= 1
            }
        }
    }

    /// Mutates an existing value in place. Returns false when the key is absent.
    @inline(__always)
    mutating func withValue(_ key: Key, _ body: (inout Value) throws -> Void) rethrows -> Bool {
        if let packed = key.packedASCII {
            guard table != nil, let index = table!.find(packed) else { return false }
            ensureUniqueTable()
            try body(&table!.values[index])
            return true
        }
        guard var value = long[key] else { return false }
        try body(&value)
        long[key] = value
        return true
    }

    /// Reads a stored value in place without copying the containing struct.
    @inline(__always)
    func withValueRead<T>(_ key: Key, _ body: (UnsafePointer<Value>) throws -> T) rethrows -> T? {
        if let packed = key.packedASCII {
            guard let table, let index = table.find(packed) else { return nil }
            return try body(table.values.advanced(by: index))
        }
        guard var value = long[key] else { return nil }
        return try withUnsafePointer(to: &value) { try body($0) }
    }

    /// Reads or mutates a stored value in place and returns a result, without
    /// copying the containing struct. Returns nil when the key is absent.
    @inline(__always)
    mutating func withValueResult<T>(_ key: Key, _ body: (inout Value) throws -> T) rethrows -> T? {
        if let packed = key.packedASCII {
            guard table != nil, let index = table!.find(packed) else { return nil }
            ensureUniqueTable()
            return try body(&table!.values[index])
        }
        guard var value = long[key] else { return nil }
        let result = try body(&value)
        long[key] = value
        return result
    }

    @inline(__always)
    func withValueRead<T>(packed: PackedASCII, _ body: (UnsafePointer<Value>) throws -> T) rethrows -> T? {
        guard let table, let index = table.find(packed) else { return nil }
        return try body(table.values.advanced(by: index))
    }

    @inline(__always)
    func containsPacked(_ packed: PackedASCII) -> Bool { table?.find(packed) != nil }

    @inline(__always)
    mutating func withValueResult<T>(packed: PackedASCII, _ body: (inout Value) throws -> T) rethrows -> T? {
        guard table != nil, let index = table!.find(packed) else { return nil }
        ensureUniqueTable()
        return try body(&table!.values[index])
    }

    @inline(__always)
    func containsKey(_ key: Key) -> Bool {
        if let packed = key.packedASCII { return table?.find(packed) != nil }
        return long.index(forKey: key) != nil
    }

    mutating func removeAll(keepingCapacity: Bool) {
        if keepingCapacity, table != nil {
            ensureUniqueTable()
            let t = table!
            t.fixedLayout = nil
            for index in 0..<t.capacity {
                t.slots[index].state = 0
                t.values[index] = .fastMapEmpty
            }
            t.count = 0
            t.tombstones = 0
            long.removeAll(keepingCapacity: true)
        } else {
            table = nil
            long = [:]
        }
        structureVersion &+= 1
    }

    mutating func reserveCapacity(_ minimum: Int) {
        guard minimum > 1 else { return }
        var capacity = max(table?.capacity ?? 0, 4)
        while capacity * 3 < minimum * 4 { capacity <<= 1 }
        if table == nil || capacity > table!.capacity {
            rehash(to: capacity)
        }
    }

    mutating func claimStorage() {
        ensureUniqueTable()
        long.claimStorage()
    }

    var keys: [Key] {
        var result: [Key] = []
        result.reserveCapacity(count)
        if let table {
            for index in 0..<table.capacity where table.slots[index].state == 1 {
                result.append(Key.unpackPackedASCII(table.slots[index]))
            }
        }
        result.append(contentsOf: long.keys)
        return result
    }

    var values: [Value] {
        var result: [Value] = []
        result.reserveCapacity(count)
        if let table {
            for index in 0..<table.capacity where table.slots[index].state == 1 {
                result.append(table.values[index])
            }
        }
        result.append(contentsOf: long.values)
        return result
    }

    var entries: [(key: Key, value: Value)] {
        var result: [(key: Key, value: Value)] = []
        result.reserveCapacity(count)
        if let table {
            for index in 0..<table.capacity where table.slots[index].state == 1 {
                result.append((Key.unpackPackedASCII(table.slots[index]), table.values[index]))
            }
        }
        result.append(contentsOf: long)
        return result
    }

    @inline(__always)
    func allSatisfy(_ predicate: (UnsafePointer<Value>) -> Bool) -> Bool {
        if let table {
            for index in 0..<table.capacity where table.slots[index].state == 1 {
                if !predicate(table.values.advanced(by: index)) { return false }
            }
        }
        for value in long.values {
            var copy = value
            if !withUnsafePointer(to: &copy, predicate) { return false }
        }
        return true
    }

    func forEachValue(_ body: (Value) -> Void) {
        if let table {
            for index in 0..<table.capacity where table.slots[index].state == 1 {
                body(table.values[index])
            }
        }
        for value in long.values { body(value) }
    }

    func forEachEntry(_ body: (Key, Value) throws -> Void) rethrows {
        if let table {
            for index in 0..<table.capacity where table.slots[index].state == 1 {
                try body(Key.unpackPackedASCII(table.slots[index]), table.values[index])
            }
        }
        for (key, value) in long {
            try body(key, value)
        }
    }
}

extension FastStringMap where Value == JSProperty {
    @inline(__always)
    func hasOnlyPrimitiveData() -> Bool {
        allSatisfy { pointer in
            guard case .data(let value) = pointer.pointee.slot else { return false }
            if case .object = value { return false }
            return true
        }
    }

    /// Reads a `.data` property value directly from the slot buffer without
    /// copying the containing `JSProperty`.
    @inline(__always)
    func packedDataValue(_ packed: PackedASCII) -> JSValue? {
        guard let table, let index = table.find(packed) else { return nil }
        if case .data(let value) = table.values[index].slot { return value }
        return nil
    }

    /// Updates a writable `.data` property value directly inside the slot buffer
    /// without copying the containing `JSProperty` or bumping `structureVersion`.
    @inline(__always)
    mutating func setPackedDataValue(_ packed: PackedASCII, _ value: JSValue) -> Bool {
        guard table != nil, let index = table!.find(packed) else { return false }
        guard case .data = table!.values[index].slot, table!.values[index].writable else { return false }
        ensureUniqueTable()
        table!.values[index].slot = .data(value)
        return true
    }

    /// Reads a `.data` property value at a previously resolved slot index.
    @inline(__always)
    func readDataValue(atSlot slot: Int) -> JSValue? {
        guard let table, slot >= 0, slot < table.capacity, table.slots[slot].state == 1 else { return nil }
        if case .data(let value) = table.values[slot].slot { return value }
        return nil
    }

    /// The `.data` property value at a resolved slot, if the slot still holds `packed`.
    @inline(__always)
    func dataValue(slot: Int, expecting packed: PackedASCII) -> JSValue? {
        guard let table, slot >= 0, slot < table.capacity else { return nil }
        let entry = table.slots + slot
        guard entry.pointee.state == 1, entry.pointee.length == packed.length,
            entry.pointee.word0 == packed.word0, entry.pointee.word1 == packed.word1,
            case .data(let value) = table.values[slot].slot
        else { return nil }
        return value
    }

    /// Writes a writable `.data` property value at a previously resolved slot index.
    @inline(__always)
    mutating func writeDataValue(atSlot slot: Int, _ value: JSValue) -> Bool {
        guard table != nil, slot >= 0, slot < table!.capacity, table!.slots[slot].state == 1 else {
            return false
        }
        guard case .data = table!.values[slot].slot, table!.values[slot].writable else { return false }
        ensureUniqueTable()
        table!.values[slot].slot = .data(value)
        return true
    }
}

extension FastStringMap where Key == JSString, Value == JSScope.Binding {
    @inline(__always)
    private static func key(for identifier: JSIdentifier) -> JSString {
        identifier.longKey ?? JSString(identifier.name)
    }

    /// Moves a value into an existing or new binding slot without copying the
    /// value, leaving the slot's previous value in `value` for the caller to release.
    @inline(__always)
    mutating func bindValue(named identifier: JSIdentifier, _ value: inout JSValue) {
        if let packed = identifier.packed {
            let index = ensurePackedSlot(packed)
            swap(&table!.values[index].value, &value)
            return
        }
        let key = Self.key(for: identifier)
        var binding = long[key] ?? .fastMapEmpty
        swap(&binding.value, &value)
        long[key] = binding
    }

    @inline(__always)
    mutating func bindValue(packed: PackedASCII?, name: String, _ value: inout JSValue) {
        if let packed {
            let index = ensurePackedSlot(packed)
            swap(&table!.values[index].value, &value)
            return
        }
        bindValue(named: name, &value)
    }

    @inline(__always)
    mutating func bindValue(named name: String, _ value: inout JSValue) {
        var binding = self[name] ?? .fastMapEmpty
        swap(&binding.value, &value)
        self[name] = binding
    }

    @inline(__always)
    mutating func bindLexical(
        packed: PackedASCII?,
        name: String,
        mutable: Bool,
        _ value: inout JSValue
    ) {
        if let packed {
            let index = ensurePackedSlot(packed)
            let slot = table!.values.advanced(by: index)
            swap(&slot.pointee.value, &value)
            slot.pointee.initialized = true
            slot.pointee.mutable = mutable
            slot.pointee.throwsOnAssignment = true
            slot.pointee.lexical = true
            slot.pointee.deletable = false
            slot.pointee.imported = nil
            return
        }
        var binding = self[name] ?? .fastMapEmpty
        swap(&binding.value, &value)
        binding.initialized = true
        binding.mutable = mutable
        binding.throwsOnAssignment = true
        binding.lexical = true
        binding.deletable = false
        binding.imported = nil
        self[name] = binding
    }

    @inline(__always)
    func lookupBinding(named name: String) -> JSBindingLookup {
        if let packed = name.packedASCII {
            guard let table, let index = table.find(packed) else { return .missing }
            return Self.inspectBindingLookup(table.values.advanced(by: index))
        }
        guard var binding = long[JSString(name)] else { return .missing }
        return Self.inspectBindingLookup(&binding)
    }

    @inline(__always)
    private static func inspectBindingLookup(_ binding: UnsafePointer<JSScope.Binding>) -> JSBindingLookup {
        if binding.pointee.imported != nil { return .imported }
        guard binding.pointee.initialized else { return .uninitialized }
        return .value(binding.pointee.value)
    }

    @inline(__always)
    private static func inspectBindingLookup(_ binding: inout JSScope.Binding) -> JSBindingLookup {
        if binding.imported != nil { return .imported }
        guard binding.initialized else { return .uninitialized }
        return .value(binding.value)
    }

    @inline(__always)
    func lookupBinding(named identifier: JSIdentifier) -> JSBindingLookup {
        if let packed = identifier.packed {
            guard let table, let index = table.find(packed) else { return .missing }
            return Self.inspectBindingLookup(table.values.advanced(by: index))
        }
        guard var binding = long[Self.key(for: identifier)] else { return .missing }
        return Self.inspectBindingLookup(&binding)
    }

    @inline(__always)
    func cachedValue(slot: Int, expecting packed: PackedASCII) -> JSValue? {
        guard let table, slot >= 0, slot < table.capacity else { return nil }
        let entry = table.slots[slot]
        guard entry.state == 1, entry.length == packed.length, entry.word0 == packed.word0,
            entry.word1 == packed.word1
        else { return nil }
        return Self.readCachedBinding(table.values.advanced(by: slot))
    }

    @inline(__always)
    private static func readCachedBinding(_ binding: UnsafePointer<JSScope.Binding>) -> JSValue? {
        guard binding.pointee.imported == nil, binding.pointee.initialized else { return nil }
        return binding.pointee.value
    }

    @inline(__always)
    func withCachedBinding<T>(
        slot: Int,
        expecting packed: PackedASCII,
        _ body: (UnsafePointer<JSScope.Binding>) -> T
    ) -> T? {
        guard let table, slot >= 0, slot < table.capacity else { return nil }
        let entry = table.slots[slot]
        guard entry.state == 1, entry.length == packed.length, entry.word0 == packed.word0,
            entry.word1 == packed.word1
        else { return nil }
        let binding = table.values.advanced(by: slot)
        guard binding.pointee.imported == nil, binding.pointee.initialized else { return nil }
        return body(binding)
    }

    /// The number of buckets for `count` names, as `reserveCapacity` chooses it for a new map.
    static func capacity(forNames count: Int) -> Int {
        var capacity = 4
        while capacity * 3 < count * 4 { capacity <<= 1 }
        return capacity
    }

    /// Fills an empty map with the bindings of `layout`, whose names are distinct and packed.
    ///
    /// The table has `capacity` buckets whatever the map held before, so every map of one
    /// layout stores a name in the same bucket.
    mutating func install(
        _ names: [JSEnvironmentLayout.Name],
        capacity: Int,
        layout: UnsafeMutableRawPointer
    ) {
        let target: ShortTable
        if let existing = table, existing.capacity == capacity, existing.count == 0,
            existing.tombstones == 0, isKnownUniquelyReferenced(&table)
        {
            target = existing
        } else {
            target = ShortTable(capacity: capacity)
            table = target
        }
        for index in 0..<names.count {
            let slot = target.insertFreshSlot(names[index].packed)
            target.values[slot] = names[index].initial
        }
        target.fixedLayout = layout
        structureVersion &+= 1
    }

    /// The layout whose names the table holds in fixed buckets, with the values of the table.
    var fixedStorage: (layout: UnsafeMutableRawPointer?, values: UnsafeMutablePointer<JSScope.Binding>?) {
        guard let table, let layout = table.fixedLayout else { return (nil, nil) }
        return (layout, table.values)
    }

    /// The initialized binding at a resolved slot, or nil when the slot holds something else.
    /// Writing through the pointer requires a table that no other map shares.
    @inline(__always)
    func bindingPointer(slot: Int, expecting packed: PackedASCII) -> UnsafeMutablePointer<
        JSScope.Binding
    >? {
        guard let table = table.map(Unmanaged.passUnretained) else { return nil }
        return table._withUnsafeGuaranteedRef { table in
            guard slot >= 0, slot < table.capacity else { return nil }
            let entry = table.slots + slot
            guard entry.pointee.state == 1, entry.pointee.length == packed.length,
                entry.pointee.word0 == packed.word0, entry.pointee.word1 == packed.word1
            else { return nil }
            let binding = table.values + slot
            guard binding.pointee.initialized, binding.pointee.imported == nil else { return nil }
            return binding
        }
    }

    @inline(__always)
    mutating func writeCachedValue(slot: Int, expecting packed: PackedASCII, _ value: JSValue) -> Bool {
        guard table != nil, slot >= 0, slot < table!.capacity else { return false }
        let entry = table!.slots[slot]
        guard entry.state == 1, entry.length == packed.length, entry.word0 == packed.word0,
            entry.word1 == packed.word1
        else { return false }
        guard table!.values[slot].imported == nil, table!.values[slot].initialized,
            table!.values[slot].mutable
        else { return false }
        ensureUniqueTable()
        table!.values[slot].value = value
        return true
    }

    @inline(__always)
    mutating func incrementCachedValue(
        slot: Int,
        expecting packed: PackedASCII,
        delta: Double,
        prefix: Bool
    ) -> JSValue? {
        guard table != nil, slot >= 0, slot < table!.capacity else { return nil }
        let entry = table!.slots[slot]
        guard entry.state == 1, entry.length == packed.length, entry.word0 == packed.word0,
            entry.word1 == packed.word1
        else { return nil }
        guard table!.values[slot].imported == nil, table!.values[slot].initialized,
            table!.values[slot].mutable, case .number(let old) = table!.values[slot].value
        else { return nil }
        ensureUniqueTable()
        let newValue = JSValue.number(old + delta)
        table!.values[slot].value = newValue
        return prefix ? newValue : .number(old)
    }

    @inline(__always)
    func lookupBinding(named identifier: JSIdentifier, slot: Int) -> JSBindingLookup {
        guard let table, let packed = identifier.packed, slot >= 0, slot < table.capacity else {
            return .missing
        }
        let entry = table.slots[slot]
        guard entry.state == 1, entry.length == packed.length, entry.word0 == packed.word0,
            entry.word1 == packed.word1
        else { return .missing }
        return Self.inspectBindingLookup(table.values.advanced(by: slot))
    }

    @inline(__always)
    func hasBinding(named identifier: JSIdentifier, slot: Int) -> Bool {
        guard let table, let packed = identifier.packed, slot >= 0, slot < table.capacity else {
            return false
        }
        let entry = table.slots[slot]
        return entry.state == 1 && entry.length == packed.length && entry.word0 == packed.word0
            && entry.word1 == packed.word1
    }

    @inline(__always)
    func lookupBindingAndSlot(named identifier: JSIdentifier) -> (JSBindingLookup, Int) {
        if let packed = identifier.packed {
            guard let table, let index = table.find(packed) else { return (.missing, -1) }
            return (Self.inspectBindingLookup(table.values.advanced(by: index)), index)
        }
        return (lookupBinding(named: identifier), -1)
    }

    @inline(__always)
    func containsBindingAndSlot(named identifier: JSIdentifier) -> (Bool, Int) {
        if let packed = identifier.packed {
            guard let table, let index = table.find(packed) else { return (false, -1) }
            return (true, index)
        }
        return (containsBinding(named: identifier), -1)
    }

    @inline(__always)
    func containsBinding(named name: String) -> Bool {
        if let packed = name.packedASCII { return table?.find(packed) != nil }
        return long.index(forKey: JSString(name)) != nil
    }

    @inline(__always)
    mutating func withValue(packed: PackedASCII, _ body: (inout JSScope.Binding) throws -> Void) rethrows
        -> Bool
    {
        guard table != nil, let index = table!.find(packed) else { return false }
        ensureUniqueTable()
        try body(&table!.values[index])
        return true
    }

    @inline(__always)
    mutating func setBinding(packed: PackedASCII?, name: String, _ binding: JSScope.Binding?) {
        if let packed {
            setPacked(packed, binding)
        } else {
            self[name] = binding
        }
    }

    @inline(__always)
    subscript(_ identifier: JSIdentifier) -> JSScope.Binding? {
        get {
            if let packed = identifier.packed { return lookupPacked(packed) }
            return long[Self.key(for: identifier)]
        }
        set {
            if let packed = identifier.packed {
                setPacked(packed, newValue)
            } else {
                long[Self.key(for: identifier)] = newValue
            }
        }
    }

    @inline(__always)
    func containsBinding(named identifier: JSIdentifier) -> Bool {
        if let packed = identifier.packed { return table?.find(packed) != nil }
        return long.index(forKey: Self.key(for: identifier)) != nil
    }

    @inline(__always)
    mutating func withValue(named identifier: JSIdentifier, _ body: (inout JSScope.Binding) throws -> Void)
        rethrows -> Bool
    {
        if let packed = identifier.packed {
            guard table != nil, let index = table!.find(packed) else { return false }
            ensureUniqueTable()
            try body(&table!.values[index])
            return true
        }
        let key = Self.key(for: identifier)
        guard var value = long[key] else { return false }
        try body(&value)
        long[key] = value
        return true
    }

    /// Resets existing bindings to the default var state while preserving the
    /// table's keys and capacity for the next call.
    mutating func resetBindingValues() {
        if table != nil {
            ensureUniqueTable()
            let t = table!
            for index in 0..<t.capacity where t.slots[index].state == 1 {
                t.values[index] = .fastMapEmpty
            }
        }
        for key in long.keys {
            long[key] = .fastMapEmpty
        }
    }
}

extension FastStringMap where Key == JSString {
    @inline(__always)
    func withValueRead<T>(_ name: String, _ body: (UnsafePointer<Value>) throws -> T) rethrows -> T? {
        if let packed = name.packedASCII {
            guard let table, let index = table.find(packed) else { return nil }
            return try body(table.values.advanced(by: index))
        }
        guard var value = long[JSString(name)] else { return nil }
        return try withUnsafePointer(to: &value) { try body($0) }
    }

    @inline(__always)
    mutating func withValueResult<T>(_ name: String, _ body: (inout Value) throws -> T) rethrows -> T? {
        if let packed = name.packedASCII {
            guard table != nil, let index = table!.find(packed) else { return nil }
            ensureUniqueTable()
            return try body(&table!.values[index])
        }
        let key = JSString(name)
        guard var value = long[key] else { return nil }
        let result = try body(&value)
        long[key] = value
        return result
    }

    @inline(__always)
    subscript(_ name: String) -> Value? {
        get {
            if let packed = name.packedASCII { return lookupPacked(packed) }
            return long[JSString(name)]
        }
        set {
            if let packed = name.packedASCII {
                setPacked(packed, newValue)
            } else if let newValue {
                long[JSString(name)] = newValue
                structureVersion &+= 1
            } else if long.removeValue(forKey: JSString(name)) != nil {
                structureVersion &+= 1
            }
        }
    }
}
