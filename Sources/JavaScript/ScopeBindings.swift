/// The short ASCII names that a record binds. The position of a name is the slot of its binding.
///
/// All records of one layout share one list. A record that adds or removes a name first takes a copy
/// for itself.
final class JSBindingNames {
    /// The slots in use, which include those of removed names until they are used again.
    private(set) var count = 0
    private var removedCount = 0
    private var capacity: Int
    private var names: UnsafeMutablePointer<PackedASCII>
    /// One more than a slot, or 0, by the hash of the name. Nil while the list is short enough to be
    /// searched from its start.
    private var buckets: UnsafeMutablePointer<UInt32>?
    private var bucketCount = 0
    /// The buckets that are not 0. Those of removed names stay, so that a search goes past them.
    private var usedBucketCount = 0

    private static var searchedCapacity: Int { 8 }

    init(capacity: Int) {
        var rounded = 4
        while rounded < capacity { rounded *= 2 }
        self.capacity = rounded
        names = .allocate(capacity: rounded)
        if rounded > Self.searchedCapacity { rebuildBuckets() }
    }

    deinit {
        names.deallocate()
        buckets?.deallocate()
    }

    /// Length marker for a slot owned by a long/non-ASCII name in `JSBindings.longSlots`.
    private static var longSlotMarker: PackedASCII { PackedASCII(word0: 0, word1: 0, length: 255, state: 0) }
    /// The number of slots occupied by long names.
    private var longCount = 0

    var isEmpty: Bool { count == removedCount + longCount }

    /// Whether the name in a slot is `packed`. A removed name leaves an empty one, which is no key.
    @inline(__always)
    func holds(_ packed: PackedASCII, at slot: Int) -> Bool {
        let name = names + slot
        return name.pointee.word0 == packed.word0 && name.pointee.word1 == packed.word1
            && name.pointee.length == packed.length
    }

    @inline(__always)
    func slot(of packed: PackedASCII) -> Int? {
        guard buckets == nil else { return hashedSlot(of: packed) }
        var slot = 0
        while slot < count {
            if holds(packed, at: slot) { return slot }
            slot += 1
        }
        return nil
    }

    private func hashedSlot(of packed: PackedASCII) -> Int? {
        let buckets = buckets.unsafelyUnwrapped
        var index = packed.hash & (bucketCount - 1)
        while buckets[index] != 0 {
            let slot = Int(buckets[index]) - 1
            if holds(packed, at: slot) { return slot }
            index = (index + 1) & (bucketCount - 1)
        }
        return nil
    }

    /// Adds a name that is not in the list and returns its slot.
    func add(_ packed: PackedASCII) -> Int {
        var slot = count
        if removedCount > 0 {
            slot = 0
            while names[slot].length != 0 { slot += 1 }
            removedCount -= 1
            names[slot] = packed
        } else {
            if count == capacity { grow() }
            (names + slot).initialize(to: packed)
            count += 1
        }
        if buckets != nil {
            if (usedBucketCount + 1) * 4 > bucketCount * 3 { rebuildBuckets() } else { fillBucket(slot) }
        }
        return slot
    }

    /// Reserves a slot for a long or non-ASCII name without indexing it as packed ASCII.
    func addLongSlot() -> Int {
        var slot = count
        if removedCount > 0 {
            slot = 0
            while names[slot].length != 0 { slot += 1 }
            removedCount -= 1
            names[slot] = Self.longSlotMarker
        } else {
            if count == capacity { grow() }
            (names + slot).initialize(to: Self.longSlotMarker)
            count += 1
        }
        longCount += 1
        return slot
    }

    func remove(at slot: Int) {
        if names[slot].length == Self.longSlotMarker.length { longCount -= 1 }
        names[slot] = PackedASCII()
        removedCount += 1
    }

    func removeAll() {
        count = 0
        removedCount = 0
        longCount = 0
        usedBucketCount = 0
        buckets?.update(repeating: 0, count: bucketCount)
    }

    func copy() -> JSBindingNames {
        let copy = JSBindingNames(capacity: capacity)
        copy.names.initialize(from: names, count: count)
        copy.count = count
        copy.removedCount = removedCount
        copy.longCount = longCount
        if copy.buckets != nil { copy.rebuildBuckets() }
        return copy
    }

    func forEach(_ body: (PackedASCII) -> Void) {
        for slot in 0..<count
        where names[slot].length != 0 && names[slot].length != Self.longSlotMarker.length {
            body(names[slot])
        }
    }

    private func grow() {
        let larger = UnsafeMutablePointer<PackedASCII>.allocate(capacity: capacity * 2)
        larger.moveInitialize(from: names, count: count)
        names.deallocate()
        names = larger
        capacity *= 2
        if capacity > Self.searchedCapacity { rebuildBuckets() }
    }

    /// Enters every name again, in at least two buckets for each slot.
    private func rebuildBuckets() {
        if bucketCount < capacity * 2 {
            buckets?.deallocate()
            bucketCount = capacity * 2
            buckets = .allocate(capacity: bucketCount)
            buckets?.initialize(repeating: 0, count: bucketCount)
        } else {
            buckets?.update(repeating: 0, count: bucketCount)
        }
        usedBucketCount = 0
        for slot in 0..<count
        where names[slot].length != 0 && names[slot].length != Self.longSlotMarker.length {
            fillBucket(slot)
        }
    }

    private func fillBucket(_ slot: Int) {
        let buckets = buckets.unsafelyUnwrapped
        var index = names[slot].hash & (bucketCount - 1)
        while buckets[index] != 0 { index = (index + 1) & (bucketCount - 1) }
        buckets[index] = UInt32(slot + 1)
        usedBucketCount += 1
    }
}

/// The bindings of one record, in a buffer of its own. The names come from a list that other records
/// can share.
///
/// A name that is not short ASCII text keeps its slot index in `longSlots` and its binding in `values`,
/// so fixed-layout scopes can read every binding by slot regardless of name length.
struct JSBindings: ~Copyable {
    typealias Binding = JSScope.Binding

    /// Another record can start with the same list, which neither of them changes from then on.
    private(set) var names: JSBindingNames?
    private var values: UnsafeMutablePointer<Binding>?
    private var longSlots: [JSString: Int] = [:]
    /// The slots, each of which has an initialized value.
    private var slotCount: UInt32 = 0
    private var sizeClass: UInt8 = 0
    /// Whether the names are still those that the layout of the record stands for, each in its slot.
    private(set) var isFixed = false

    init() {}

    /// Verified byte offsets of `JSBindings` stored fields for JIT fixed-layout variable access.
    static var jitLayoutOffsets: (values: Int, isFixed: Int) {
        var sample = JSBindings()
        return withUnsafeMutablePointer(to: &sample) { basePtr in
            let base = UnsafeRawPointer(basePtr)
            let valuesOffset = withUnsafeMutablePointer(to: &basePtr.pointee.values) {
                UnsafeRawPointer($0) - base
            }
            let isFixedOffset = withUnsafeMutablePointer(to: &basePtr.pointee.isFixed) {
                UnsafeRawPointer($0) - base
            }
            return (values: valuesOffset, isFixed: isFixedOffset)
        }
    }

    deinit {
        if let values { Self.destroy(values, sizeClass, count: Int(slotCount)) }
    }

    // MARK: Storage

    /// A binding takes as much room as a value, so both use the same free buffers.
    @inline(__always)
    private static func allocate(_ sizeClass: UInt8) -> UnsafeMutablePointer<Binding> {
        assert(MemoryLayout<Binding>.stride == MemoryLayout<JSValue>.stride)
        return UnsafeMutableRawPointer(JSSlotBuffer.allocate(sizeClass))
            .bindMemory(to: Binding.self, capacity: JSSlotBuffer.capacity(of: sizeClass))
    }

    @inline(__always)
    private static func free(_ values: UnsafeMutablePointer<Binding>, _ sizeClass: UInt8) {
        let values = UnsafeMutableRawPointer(values)
            .bindMemory(to: JSValue.self, capacity: JSSlotBuffer.capacity(of: sizeClass))
        JSSlotBuffer.free(values, sizeClass)
    }

    @inline(__always)
    private static func destroy(_ values: UnsafeMutablePointer<Binding>, _ sizeClass: UInt8, count: Int) {
        for slot in 0..<count where !(values + slot).valueStorage.holdsPlainData {
            (values + slot).deinitialize(count: 1)
        }
        free(values, sizeClass)
    }

    @inline(__always)
    private func slot(of packed: PackedASCII) -> Int? {
        guard slotCount > 0, let names = names.map(Unmanaged.passUnretained) else { return nil }
        return names._withUnsafeGuaranteedRef { $0.slot(of: packed) }
    }

    /// The binding in a slot that has been found before, if it still has the name.
    @inline(__always)
    private func binding(at slot: Int, expecting packed: PackedASCII) -> UnsafeMutablePointer<Binding>? {
        guard slot >= 0, slot < Int(slotCount), let names = names.map(Unmanaged.passUnretained),
            names._withUnsafeGuaranteedRef({ $0.holds(packed, at: slot) })
        else { return nil }
        return values.unsafelyUnwrapped + slot
    }

    @inline(__always)
    private func binding(of packed: PackedASCII) -> UnsafeMutablePointer<Binding>? {
        slot(of: packed).map { values.unsafelyUnwrapped + $0 }
    }

    @inline(__always)
    private func binding(ofLong name: JSString) -> UnsafeMutablePointer<Binding>? {
        guard !longSlots.isEmpty, let slot = longSlots[name] else { return nil }
        return values.unsafelyUnwrapped + slot
    }

    /// The binding of a name that is added if it is missing, with the value `undefined`.
    @inline(__always)
    private mutating func requiredBinding(of packed: PackedASCII) -> UnsafeMutablePointer<Binding> {
        binding(of: packed) ?? add(packed)
    }

    @inline(__always)
    private mutating func requiredBinding(ofLong name: JSString) -> UnsafeMutablePointer<Binding> {
        binding(ofLong: name) ?? addLong(name)
    }

    @inline(never)
    private mutating func add(_ packed: PackedASCII) -> UnsafeMutablePointer<Binding> {
        makeNamesUnique()
        let slot = names.unsafelyUnwrapped.add(packed)
        if slot == Int(slotCount) {
            reserveSlots(slot + 1)
            (values.unsafelyUnwrapped + slot).initialize(to: Binding(value: .undefined))
            slotCount += 1
        }
        return values.unsafelyUnwrapped + slot
    }

    @inline(never)
    private mutating func addLong(_ name: JSString) -> UnsafeMutablePointer<Binding> {
        makeNamesUnique()
        let slot = names.unsafelyUnwrapped.addLongSlot()
        if slot == Int(slotCount) {
            reserveSlots(slot + 1)
            (values.unsafelyUnwrapped + slot).initialize(to: Binding(value: .undefined))
            slotCount += 1
        }
        longSlots[name] = slot
        return values.unsafelyUnwrapped + slot
    }

    /// Prepares for a change of the names, which the layout does not describe from then on.
    private mutating func makeNamesUnique() {
        isFixed = false
        if slotCount == 0 { names = nil }
        if names == nil {
            names = JSBindingNames(capacity: JSSlotBuffer.capacity(of: sizeClass))
        } else if !isKnownUniquelyReferenced(&names) {
            names = names.unsafelyUnwrapped.copy()
        }
    }

    private mutating func reserveSlots(_ count: Int) {
        guard count > JSSlotBuffer.capacity(of: sizeClass) else { return }
        let largerClass = JSSlotBuffer.sizeClass(for: count)
        let larger = Self.allocate(largerClass)
        if let values {
            larger.moveInitialize(from: values, count: Int(slotCount))
            Self.free(values, sizeClass)
        }
        values = larger
        sizeClass = largerClass
    }

    /// Makes room for `count` bindings.
    mutating func reserveCapacity(_ count: Int) { reserveSlots(count) }

    /// Gives an empty record copies of other bindings, in the same slots.
    @inline(__always)
    mutating func copy(_ other: borrowing JSBindings) {
        assert(isEmpty)
        let count = Int(other.slotCount)
        if count > 0 {
            if count > JSSlotBuffer.capacity(of: sizeClass) {
                if let values { Self.free(values, sizeClass) }
                sizeClass = other.sizeClass
                values = Self.allocate(sizeClass)
            }
            let target = values.unsafelyUnwrapped
            let source = other.values.unsafelyUnwrapped
            // Copy all 16 bytes (JSValue + Binding.Flags) directly when the slot holds no reference.
            if count == 1, source.valueStorage.holdsPlainData {
                UnsafeMutableRawPointer(target).copyMemory(
                    from: UnsafeRawPointer(source),
                    byteCount: MemoryLayout<Binding>.stride
                )
            } else {
                for slot in 0..<count {
                    let src = source + slot
                    if src.valueStorage.holdsPlainData {
                        UnsafeMutableRawPointer(target + slot).copyMemory(
                            from: UnsafeRawPointer(src),
                            byteCount: MemoryLayout<Binding>.stride
                        )
                    } else {
                        (target + slot).initialize(to: src.pointee)
                    }
                }
            }
        }
        if names !== other.names { names = other.names }
        slotCount = other.slotCount
        if !other.longSlots.isEmpty { longSlots = other.longSlots }
        isFixed = other.isFixed
    }

    /// Gives an empty record a value `undefined` for each of these names.
    mutating func declare(_ shared: JSBindingNames) {
        assert(isEmpty)
        let count = shared.count
        reserveSlots(count)
        values?.initialize(repeating: Binding(value: .undefined), count: count)
        if names !== shared { names = shared }
        slotCount = UInt32(count)
    }

    /// Declares that the names are those of the layout of the record. A record that copies these bindings
    /// has them in the same slots.
    mutating func fix() { isFixed = true }

    /// Single-pass reset for a uniquely owned scope being returned to `JSThreadHeap.scopePool`.
    /// Moves deep object references into `heap`, clears non-plain slots, and keeps the slot buffer.
    @inline(__always)
    mutating func resetForPool(_ heap: JSThreadHeap) {
        let wasFixed = isFixed
        isFixed = false
        let count = Int(slotCount)
        if count > 0 {
            slotCount = 0
            let values = values.unsafelyUnwrapped
            for slot in 0..<count {
                let entry = values + slot
                if !entry.valueStorage.holdsPlainData {
                    heap.takeObject(from: &entry.pointee.value)
                    if !entry.valueStorage.holdsPlainData {
                        entry.deinitialize(count: 1)
                    }
                }
            }
        }
        if names != nil && !wasFixed {
            if isKnownUniquelyReferenced(&names) {
                names.unsafelyUnwrapped.removeAll()
            } else {
                names = nil
            }
        }
        if !longSlots.isEmpty { longSlots.removeAll(keepingCapacity: true) }
    }

    /// Gives up every binding. The room for them stays.
    mutating func removeAll() {
        isFixed = false
        let count = Int(slotCount)
        slotCount = 0
        if let values {
            for slot in 0..<count where !(values + slot).valueStorage.holdsPlainData {
                (values + slot).deinitialize(count: 1)
            }
        }
        if names != nil {
            if isKnownUniquelyReferenced(&names) {
                names.unsafelyUnwrapped.removeAll()
            } else {
                names = nil
            }
        }
        if !longSlots.isEmpty { longSlots.removeAll(keepingCapacity: true) }
    }

    /// Gives every binding the state of a new variable and keeps the names.
    mutating func resetValues() {
        if let values {
            for slot in 0..<Int(slotCount) { values[slot] = Binding(value: .undefined) }
        }
    }

    // MARK: Enumeration

    var isEmpty: Bool { slotCount == 0 || (names?.isEmpty != false && longSlots.isEmpty) }

    /// The bindings, and the slots of removed names.
    var count: Int { Int(slotCount) }

    var keys: [JSString] {
        guard slotCount > 0 else { return [] }
        var keys = Array(longSlots.keys)
        names?.forEach { keys.append(.unpackPackedASCII($0)) }
        return keys
    }

    /// Whether any active slot currently holds a `JSObject` value (zero retain/release).
    @inline(__always)
    var containsAnyObject: Bool {
        guard slotCount > 0, let values else { return false }
        for slot in 0..<Int(slotCount) {
            if (values + slot).valueStorage.isObject { return true }
        }
        return false
    }

    /// Whether a value is an object that `body` accepts.
    @inline(__always)
    func containsObject(where body: (JSObject) -> Bool) -> Bool {
        if let values {
            for slot in 0..<Int(slotCount) {
                if case .object(let object) = values[slot].value, body(object) { return true }
            }
        }
        return false
    }

    /// Whether a short name has a symbol as its value.
    var holdsSymbol: Bool {
        guard let values else { return false }
        for slot in 0..<Int(slotCount) { if case .symbol = values[slot].value { return true } }
        return false
    }

    /// Visits the storage of every value, that of removed names included.
    mutating func forEachStoredValue(_ body: (inout JSValue) -> Void) {
        if let values { for slot in 0..<Int(slotCount) { body(&values[slot].value) } }
    }

    /// Gives the dictionary storage that no other record shares. Slots are never shared.
    mutating func claimStorage() { longSlots.claimStorage() }

    // MARK: Access by name

    @inline(__always)
    private static func key(for identifier: JSIdentifier) -> JSString {
        identifier.longKey ?? JSString(identifier.name)
    }

    subscript(name: String) -> Binding? {
        get {
            if let packed = name.packedASCII { return binding(of: packed)?.pointee }
            return binding(ofLong: JSString(name))?.pointee
        }
        set { set(newValue, packed: name.packedASCII, long: JSString(name)) }
    }

    @inline(__always)
    subscript(identifier: JSIdentifier) -> Binding? {
        get {
            if let packed = identifier.packed { return binding(of: packed)?.pointee }
            return binding(ofLong: Self.key(for: identifier))?.pointee
        }
        set { set(newValue, packed: identifier.packed, long: Self.key(for: identifier)) }
    }

    @inline(__always)
    mutating func set(_ binding: Binding?, packed: PackedASCII?, long name: @autoclosure () -> JSString) {
        guard let packed else {
            let name = name()
            if let binding {
                requiredBinding(ofLong: name).pointee = binding
            } else {
                removeLong(name)
            }
            return
        }
        if let binding {
            requiredBinding(of: packed).pointee = binding
        } else {
            remove(packed)
        }
    }

    private mutating func remove(_ packed: PackedASCII) {
        guard let slot = slot(of: packed) else { return }
        makeNamesUnique()
        names.unsafelyUnwrapped.remove(at: slot)
        values.unsafelyUnwrapped[slot] = Binding(value: .undefined)
    }

    private mutating func removeLong(_ name: JSString) {
        guard let slot = longSlots.removeValue(forKey: name) else { return }
        makeNamesUnique()
        names.unsafelyUnwrapped.remove(at: slot)
        values.unsafelyUnwrapped[slot] = Binding(value: .undefined)
    }

    @inline(__always)
    func contains(packed: PackedASCII?, long name: @autoclosure () -> JSString) -> Bool {
        if let packed { return slot(of: packed) != nil }
        return !longSlots.isEmpty && longSlots[name()] != nil
    }

    @inline(__always)
    func contains(_ identifier: JSIdentifier) -> Bool {
        contains(packed: identifier.packed, long: Self.key(for: identifier))
    }

    /// Changes a binding in place. Returns false when the name is missing.
    @inline(__always)
    mutating func update(
        packed: PackedASCII?,
        long name: @autoclosure () -> JSString,
        _ body: (inout Binding) throws -> Void
    ) rethrows -> Bool {
        let binding = if let packed { binding(of: packed) } else { binding(ofLong: name()) }
        guard let binding else { return false }
        try body(&binding.pointee)
        return true
    }

    @inline(__always)
    mutating func update(_ identifier: JSIdentifier, _ body: (inout Binding) throws -> Void) rethrows -> Bool
    {
        try update(packed: identifier.packed, long: Self.key(for: identifier), body)
    }

    /// Exchanges the value of a binding, which is added if it is missing. The caller releases the value
    /// that the binding had.
    @inline(__always)
    mutating func exchange(
        packed: PackedASCII?,
        long name: @autoclosure () -> JSString,
        _ value: inout JSValue
    ) {
        if let packed {
            swap(&requiredBinding(of: packed).pointee.value, &value)
            return
        }
        swap(&requiredBinding(ofLong: name()).pointee.value, &value)
    }

    @inline(__always)
    mutating func exchange(_ identifier: JSIdentifier, _ value: inout JSValue) {
        exchange(packed: identifier.packed, long: Self.key(for: identifier), &value)
    }

    /// Initializes a `let` or `const` binding. The caller releases the value that it had.
    @inline(__always)
    mutating func initializeLexical(
        packed: PackedASCII?,
        long name: @autoclosure () -> JSString,
        mutable: Bool,
        _ value: inout JSValue
    ) {
        let binding = if let packed { requiredBinding(of: packed) } else { requiredBinding(ofLong: name()) }
        swap(&binding.pointee.value, &value)
        binding.pointee.flags = mutable ? .initializedLet : .initializedConstant
    }

    @inline(__always)
    private static func lookup(_ binding: UnsafeMutablePointer<Binding>?) -> JSBindingLookup {
        guard let binding else { return .missing }
        if binding.pointee.isReadable { return .value(binding.pointee.value) }
        return binding.pointee.flags.contains(.imported) ? .imported : .uninitialized
    }

    @inline(__always)
    func lookup(packed: PackedASCII?, long name: @autoclosure () -> JSString) -> JSBindingLookup {
        if let packed { return Self.lookup(binding(of: packed)) }
        return Self.lookup(binding(ofLong: name()))
    }

    @inline(__always)
    func lookup(_ identifier: JSIdentifier) -> JSBindingLookup {
        lookup(packed: identifier.packed, long: Self.key(for: identifier))
    }

    // MARK: Access by slot

    @inline(__always)
    func slotIndex(for packed: PackedASCII) -> Int? { slot(of: packed) }

    @inline(__always)
    func slotIndex(for name: JSString, packed: PackedASCII?) -> Int? {
        if let packed { return slot(of: packed) }
        return longSlots[name]
    }

    @inline(__always)
    func holds(_ packed: PackedASCII, at slot: Int) -> Bool { binding(at: slot, expecting: packed) != nil }

    @inline(__always)
    func lookup(_ packed: PackedASCII, at slot: Int) -> JSBindingLookup {
        Self.lookup(binding(at: slot, expecting: packed))
    }

    /// The initialized binding in a slot, or nil when the slot holds something else. It stays there until
    /// a name is added.
    @inline(__always)
    func readableBinding(at slot: Int, expecting packed: PackedASCII) -> UnsafeMutablePointer<Binding>? {
        guard let binding = binding(at: slot, expecting: packed), binding.pointee.isReadable else {
            return nil
        }
        return binding
    }

    /// The same for a binding that an assignment can change.
    @inline(__always)
    func writableBinding(at slot: Int, expecting packed: PackedASCII) -> UnsafeMutablePointer<Binding>? {
        guard let binding = binding(at: slot, expecting: packed), binding.pointee.isWritable else {
            return nil
        }
        return binding
    }

    /// The binding in a slot of a record that has the names of its layout.
    @inline(__always)
    func fixedBinding(at slot: Int) -> UnsafeMutablePointer<Binding> {
        assert(isFixed && slot < Int(slotCount))
        return values.unsafelyUnwrapped + slot
    }
}
