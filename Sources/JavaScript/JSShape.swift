import Synchronization

struct JSPropertyAttributes: OptionSet, Hashable {
    let rawValue: UInt8

    /// Clear on accessors. On a property of the embedding application it says whether a script may
    /// redefine the property, not whether the application accepts a new value.
    static let writable = Self(rawValue: 1)
    static let enumerable = Self(rawValue: 2)
    static let configurable = Self(rawValue: 4)
    /// The property has two slots, the getter and then the setter. Each is an object or undefined.
    static let accessor = Self(rawValue: 8)
    /// The slot holds the index of an accessor that the embedding application supplies.
    static let host = Self(rawValue: 16)
    /// The value has not been created, and the slot holds undefined.
    static let lazy = Self(rawValue: 32)
    /// The entry of a deleted key, which only a dictionary has.
    static let removed = Self(rawValue: 64)

    static let plain: Self = [.writable, .enumerable, .configurable]

    var slotWidth: UInt32 { contains(.accessor) ? 2 : 1 }
    /// Whether the slot holds the value of a data property.
    @inline(__always)
    var isData: Bool { isDisjoint(with: [.accessor, .host, .lazy, .removed]) }

    /// The attributes after an object with the property gets an integrity level. The value of a
    /// property of the embedding application is not frozen, because the application can change it.
    func restricted(by integrity: JSIntegrity) -> Self {
        switch integrity {
        case .preventExtensions: self
        case .seal: subtracting(.configurable)
        case .freeze: subtracting(contains(.host) ? .configurable : [.configurable, .writable])
        }
    }
}

// Concrete versions of what `OptionSet` supplies. Without optimization the generic ones go through
// protocol witnesses, and each access to a property uses several of them.
extension JSPropertyAttributes {
    static func == (left: Self, right: Self) -> Bool { left.rawValue == right.rawValue }
    @inline(__always)
    func contains(_ other: Self) -> Bool { rawValue & other.rawValue == other.rawValue }
    @inline(__always)
    func isDisjoint(with other: Self) -> Bool { rawValue & other.rawValue == 0 }
    @inline(__always)
    func subtracting(_ other: Self) -> Self { Self(rawValue: rawValue & ~other.rawValue) }
    @inline(__always)
    mutating func insert(_ other: Self) { self = Self(rawValue: rawValue | other.rawValue) }
}

enum JSShapeKey: Hashable {
    case string(JSString)
    case symbol(JSSymbol)
    case privateName(JSPrivateName)

    @inline(__always)
    func isString(_ packed: PackedASCII) -> Bool {
        guard case .string(let name) = self else { return false }
        if let words = name.packedWords {
            return words.length == packed.length && words.word0 == packed.word0
                && words.word1 == packed.word1
        }
        guard Int(packed.length) > JSString.maxInlineASCII, let other = name.packedASCII else { return false }
        return other.length == packed.length && other.word0 == packed.word0 && other.word1 == packed.word1
    }
}

struct JSShapeProperty {
    var slot: UInt32
    /// Creation order within the object.
    var sequence: Int32
    var attributes: JSPropertyAttributes
}

/// Where a property key came from. Fixed names come from source code or the engine. Data names come
/// from computed keys or parsed data, so there can be a new one for every object.
enum JSKeyOrigin { case fixed, data }

enum JSIntegrity { case preventExtensions, seal, freeze }

enum JSTransition: Hashable {
    case add(JSShapeKey, JSPropertyAttributes)
    case configure(index: Int32, JSPropertyAttributes)
    case integrity(JSIntegrity)
}

/// How an object treats keys that are integers. `ordinary` covers every kind that is not listed: they
/// store integer keys as properties under the decimal spelling.
enum JSKindClass: UInt8, CaseIterable { case ordinary, function, array, string, arguments, typedArray }

/// Issues process-unique 32-bit numbers. A number is never issued twice: after the last one, the
/// counter returns 0 for ever.
final class JSShapeIDCounter: Sendable {
    private let last: Atomic<UInt64>

    /// The first number is the one after `last`.
    init(last: UInt32 = 0) { self.last = Atomic(UInt64(last)) }

    /// Never returns `UInt32.max`, which an empty cache entry holds.
    func next() -> UInt32 {
        let value = last.wrappingAdd(1, ordering: .relaxed).newValue
        return value < UInt64(UInt32.max) ? UInt32(value) : 0
    }
}

enum JSShapeIDs {
    static let shapes = JSShapeIDCounter()
    static let generations = JSShapeIDCounter()
    static let tables = JSShapeIDCounter()

    /// An identity for a shape, or 0 when none is left.
    static func next() -> UInt32 { shapes.next() }
    /// A number for the state of a shape table between two prunes, or 0 when none is left.
    static func nextGeneration() -> UInt32 { generations.next() }
    /// A number for a shape table, or 0 when none is left.
    static func nextTable() -> UInt32 { tables.next() }
}

/// The properties of a lineage of shapes or of one dictionary.
///
/// Each shape of a lineage sees the entries below its own count, so entries are only appended, and
/// removed again when no shape sees them.
final class JSPropertyTable {
    /// Apart from `properties`, so that reading a property never copies a key.
    private(set) var keys = ContiguousArray<JSShapeKey>()
    private(set) var properties = ContiguousArray<JSShapeProperty>()
    /// The index of each key. Short names are found without hashing a string.
    private var strings = FastStringMap<JSString, Int32>()
    private var others: [JSShapeKey: Int32] = [:]
    private var nameCount: Int32 = 0
    private var symbolCount: Int32 = 0
    /// The properties with the attribute `lazy`.
    private var lazyCount: Int32 = 0
    /// The properties whose attributes are not `plain`.
    private var otherThanPlainCount: Int32 = 0

    /// The most entries of a dictionary without an index of its keys.
    private static let maximumUnindexedEntries = 8
    /// Whether `strings` and `others` hold the keys. A lineage always has them, because many objects
    /// share it. In a small dictionary they would take more memory than the keys, so a lookup goes
    /// through the entries, none of which belongs to a deleted key.
    private var isIndexed = true

    // The rest changes in a dictionary only.

    /// Single slots and pairs of adjacent slots that no property uses.
    private var freeSlots: [UInt32] = []
    private var freePairs: [UInt32] = []
    /// Entries of deleted keys.
    private(set) var removed: Int32 = 0
    private var nextSequence: Int32 = 0
    /// Sequences below this one can belong to properties that have not been added.
    private var reservedSequences: Int32 = 0
    /// Whether the entries are in creation order.
    private(set) var isOrdered = true

    fileprivate init() {}

    /// Copies the first `count` entries of a table that a lineage shares.
    fileprivate init(copying other: JSPropertyTable, count: Int, forDictionary: Bool = false) {
        isIndexed = !forDictionary || count > Self.maximumUnindexedEntries
        if count == other.keys.count {
            keys = other.keys
            properties = other.properties
            if isIndexed {
                strings = other.strings
                others = other.others
            }
            nameCount = other.nameCount
            symbolCount = other.symbolCount
            lazyCount = other.lazyCount
            otherThanPlainCount = other.otherThanPlainCount
            return
        }
        keys.reserveCapacity(count + 1)
        properties.reserveCapacity(count + 1)
        for index in 0..<count { append(other.keys[index], other.properties[index]) }
    }

    @inline(__always)
    func index(packed: PackedASCII) -> Int? {
        if isIndexed { return strings.lookupPacked(packed).map(Int.init) }
        return search(packed)
    }

    @inline(__always)
    func index(of key: JSShapeKey) -> Int? {
        if isIndexed {
            if case .string(let name) = key { return strings[name].map(Int.init) }
            return others[key].map(Int.init)
        }
        return search(key)
    }

    /// The entry of a short name in a dictionary without an index.
    private func search(_ packed: PackedASCII) -> Int? {
        assert(removed == 0, "a deleted key is still an entry")
        return keys.withUnsafeBufferPointer { keys in
            var index = 0
            while index < keys.count {
                if keys[index].isString(packed) { return index }
                index += 1
            }
            return nil
        }
    }

    private func search(_ key: JSShapeKey) -> Int? {
        if case .string(let name) = key, let packed = name.packedASCII { return search(packed) }
        return keys.withUnsafeBufferPointer { keys in
            var index = 0
            while index < keys.count {
                if keys[index] == key { return index }
                index += 1
            }
            return nil
        }
    }

    fileprivate var hasNames: Bool { nameCount > 0 }
    fileprivate var hasSymbols: Bool { symbolCount > 0 }
    fileprivate var hasPrivateNames: Bool { keys.count > Int(removed + nameCount + symbolCount) }
    fileprivate var hasLazy: Bool { lazyCount > 0 }
    fileprivate var allPlain: Bool { otherThanPlainCount == 0 }

    fileprivate func append(_ key: JSShapeKey, _ property: JSShapeProperty) {
        if !isIndexed, keys.count == Self.maximumUnindexedEntries {
            isIndexed = true
            for (index, key) in keys.enumerated() { setIndex(index, of: key) }
        }
        setIndex(keys.count, of: key)
        adjustCounts(for: key, by: 1)
        keys.append(key)
        properties.append(property)
        adjustCounts(for: property.attributes, by: 1)
    }

    /// Appends a plain string-keyed property when `packed` is already extracted (dictionary fast path).
    fileprivate func appendPlainString(
        _ name: JSString,
        packed: PackedASCII,
        _ property: JSShapeProperty
    ) {
        let index = keys.count
        if !isIndexed, index == Self.maximumUnindexedEntries {
            isIndexed = true
            for (existingIndex, existingKey) in keys.enumerated() {
                setIndex(existingIndex, of: existingKey)
            }
        }
        if isIndexed { strings.setPacked(packed, Int32(index)) }
        nameCount += 1
        keys.append(.string(name))
        properties.append(property)
    }

    private func adjustCounts(for key: JSShapeKey, by change: Int32) {
        switch key {
        case .string: nameCount += change
        case .symbol: symbolCount += change
        case .privateName: break
        }
    }

    private func adjustCounts(for attributes: JSPropertyAttributes, by change: Int32) {
        if attributes.contains(.lazy) { lazyCount += change }
        if attributes != .plain { otherThanPlainCount += change }
    }

    private func setAttributes(_ attributes: JSPropertyAttributes, at index: Int) {
        adjustCounts(for: properties[index].attributes, by: -1)
        properties[index].attributes = attributes
        adjustCounts(for: attributes, by: 1)
    }

    private func setIndex(_ index: Int?, of key: JSShapeKey) {
        guard isIndexed else { return }
        let index = index.map(Int32.init)
        if case .string(let name) = key { strings[name] = index } else { others[key] = index }
    }

    private func forget(_ key: JSShapeKey) {
        setIndex(nil, of: key)
        adjustCounts(for: key, by: -1)
    }

    /// Removes the entries from `count` on.
    fileprivate func truncate(to count: Int) {
        while keys.count > count {
            forget(keys.removeLast())
            adjustCounts(for: properties.removeLast().attributes, by: -1)
        }
    }

    /// Gives an entry new attributes. A property that needs a different number of slots moves to
    /// those that `allocate` returns.
    fileprivate func configure(_ index: Int, _ attributes: JSPropertyAttributes, allocate: () -> UInt32) {
        if attributes.slotWidth != properties[index].attributes.slotWidth {
            properties[index].slot = allocate()
        }
        setAttributes(attributes, at: index)
    }

    /// Private names keep their attributes: integrity levels do not apply to them.
    fileprivate func apply(_ integrity: JSIntegrity) {
        guard integrity != .preventExtensions else { return }
        for index in keys.indices {
            if case .privateName = keys[index] { continue }
            setAttributes(properties[index].attributes.restricted(by: integrity), at: index)
        }
    }

    // MARK: Dictionaries

    /// Prepares a copy for use by one dictionary with `slotCount` slots.
    fileprivate func beginDictionary(slotCount: UInt32) {
        nextSequence = Int32(keys.count)
        if slotCount <= 64 {
            var used: UInt64 = 0
            for property in properties {
                let start = property.slot
                let width = property.attributes.slotWidth
                used |= UInt64(width == 2 ? 3 : 1) << UInt64(start)
            }
            var slot: UInt32 = 0
            while slot < slotCount {
                if (used & (1 << UInt64(slot))) != 0 {
                    slot += 1
                } else if slot + 1 < slotCount, (used & (1 << UInt64(slot + 1))) == 0 {
                    freePairs.append(slot)
                    slot += 2
                } else {
                    freeSlots.append(slot)
                    slot += 1
                }
            }
            return
        }
        var used = [Bool](repeating: false, count: Int(slotCount))
        for property in properties {
            for slot in property.slot..<(property.slot + property.attributes.slotWidth) {
                used[Int(slot)] = true
            }
        }
        var slot = 0
        while slot < used.count {
            if used[slot] {
                slot += 1
            } else if slot + 1 < used.count, !used[slot + 1] {
                freePairs.append(UInt32(slot))
                slot += 2
            } else {
                freeSlots.append(UInt32(slot))
                slot += 1
            }
        }
    }

    /// Takes slots that a deleted property left, or new ones after `slotCount`.
    ///
    /// A pair is split only when there is no single slot, and slots are given back as they were
    /// taken. Slots therefore stay in proportion to the most properties held at a time.
    fileprivate func takeSlots(_ width: UInt32, slotCount: inout UInt32) -> UInt32 {
        if width == 1, !freeSlots.isEmpty { return freeSlots.removeLast() }
        if !freePairs.isEmpty {
            let slot = freePairs.removeLast()
            if width == 1 { freeSlots.append(slot + 1) }
            return slot
        }
        defer { slotCount += width }
        return slotCount
    }

    fileprivate func releaseSlots(of property: JSShapeProperty) {
        if property.attributes.slotWidth == 2 {
            freePairs.append(property.slot)
        } else {
            freeSlots.append(property.slot)
        }
    }

    fileprivate func takeSequence() -> Int32 {
        defer { nextSequence += 1 }
        return nextSequence
    }

    fileprivate func reserveSequences(_ count: Int) -> Int32 {
        defer {
            nextSequence += Int32(count)
            reservedSequences = nextSequence
        }
        return nextSequence
    }

    fileprivate func noteLateSequence(_ sequence: Int32) {
        if let last = properties.last, last.sequence > sequence { isOrdered = false }
    }

    fileprivate func remove(_ index: Int, packed: PackedASCII? = nil) {
        if let packed {
            if isIndexed { strings.setPacked(packed, nil) }
            nameCount -= 1
        } else {
            forget(keys[index])
        }
        keys[index] = .string(.empty)
        let attributes = properties[index].attributes
        if attributes != .plain { adjustCounts(for: attributes, by: -1) }
        properties[index].attributes = .removed
        removed += 1
        // Each pass over many entries is paid for by the deletions since the one before it.
        if !isIndexed || (removed >= 8 && Int(removed) * 2 > keys.count) { compact() }
    }

    /// Drops the entries of deleted keys and closes the gaps in the sequences after the reserved
    /// ones, so that a dictionary whose keys come and go never runs out of sequences.
    private func compact() {
        var count = 0
        nextSequence = reservedSequences
        for index in keys.indices where !properties[index].attributes.contains(.removed) {
            var property = properties[index]
            if property.sequence >= reservedSequences { property.sequence = takeSequence() }
            properties[count] = property
            if index != count {
                keys[count] = keys[index]
                setIndex(count, of: keys[count])
            }
            count += 1
        }
        keys.removeSubrange(count...)
        properties.removeSubrange(count...)
        removed = 0
    }
}

/// The keys of an object, with the attributes and the slot of each.
///
/// Objects that gain the same keys in the same order share one shape, and a shared shape never
/// changes. An object that is used like a map has a dictionary instead: a shape of its own, which
/// changes in place.
final class JSShape {
    struct Flags: OptionSet {
        let rawValue: UInt16
        static let dictionary = Self(rawValue: 1)
        static let nonExtensible = Self(rawValue: 2)
        /// Stays set in a dictionary after the last index is deleted.
        static let mayHoldIndexKeys = Self(rawValue: 4)
        static let hasNames = Self(rawValue: 8)
        static let hasSymbols = Self(rawValue: 16)
        static let hasPrivateNames = Self(rawValue: 32)
        static let hasLazy = Self(rawValue: 64)
        /// A cache relies on this dictionary not holding some key.
        static let absenceObserved = Self(rawValue: 128)
        /// Every property is a writable, enumerable and configurable data property.
        static let allPlain = Self(rawValue: 256)
        /// The start for objects without a realm. All threads share it, so it is never written.
        static let isDetachedRoot = Self(rawValue: 512)
    }

    /// Process-unique. Caches must not use a shape with the identity 0.
    private(set) var id: UInt32
    /// The number of the shape table that this belongs to. 0 for dictionaries and detached roots,
    /// which belong to none.
    fileprivate let owner: UInt32
    let table: JSPropertyTable
    /// The entries of `table` that belong to this shape, deleted keys of a dictionary included.
    private(set) var count: UInt32
    private(set) var slotCount: UInt32
    private(set) var flags: Flags
    let kindClass: JSKindClass
    /// The realm of the objects with this shape. Nil for detached roots and for the dictionary of an
    /// object that has not entered a realm yet.
    ///
    /// The realm holds its shapes in turn until it closes its shape table. An object that outlives the
    /// table keeps the realm through its shape, so a later realm can never be taken for the same one.
    fileprivate(set) var realm: JSRealm?
    /// Transitions since the root.
    let depth: UInt16
    /// Identities this dictionary has had. Stops at 255.
    private(set) var observations: UInt8 = 0
    /// Refused observations since this dictionary lost its identity. Stops at 255.
    private(set) var quietLookups: UInt8 = 0
    /// Incremented whenever a dictionary mutates, letting `for…in` skip per-key lookups when unchanged.
    private(set) var mutationVersion: UInt32 = 0
    /// Strong, so an object that outlives the shape table keeps every shape it can return to.
    let parent: JSShape?
    let transition: JSTransition?
    /// The origin of the key that made this shape, `fixed` if no key did.
    private let origin: JSKeyOrigin

    // The shape table owns the children and removes a child here before it lets go of it. After the
    // table has closed these references can dangle, and nothing reads them.
    private var childCount: UInt32 = 0
    /// The children made for a key of origin `data`.
    fileprivate private(set) var dataChildCount: UInt32 = 0
    /// The only child, or the one that was used last.
    private var lastChild: Unmanaged<JSShape>?
    /// Every child, once there have been two.
    private var children: JSShapeChildren?

    fileprivate init(
        id: UInt32,
        owner: UInt32,
        table: JSPropertyTable,
        slotCount: UInt32,
        flags: Flags,
        kindClass: JSKindClass,
        realm: JSRealm?,
        parent: JSShape? = nil,
        transition: JSTransition? = nil,
        origin: JSKeyOrigin = .fixed
    ) {
        self.id = id
        self.owner = owner
        self.table = table
        self.count = UInt32(table.keys.count)
        self.slotCount = slotCount
        self.flags = flags
        self.kindClass = kindClass
        self.realm = realm
        self.depth = parent.map { $0.depth + 1 } ?? 0
        self.parent = parent
        self.transition = transition
        self.origin = origin
    }

    var isDictionary: Bool { flags.contains(.dictionary) }
    /// Whether this is a shared shape that describes a new object without properties.
    var isEmptyRoot: Bool { count == 0 && depth == 0 && !isDictionary }
    var propertyCount: Int { Int(count) - Int(table.removed) }

    @inline(__always)
    func index(of key: JSShapeKey) -> Int? {
        guard count > 0, let index = table.index(of: key), index < Int(count) else { return nil }
        return index
    }

    @inline(__always)
    func index(packed: PackedASCII) -> Int? {
        guard count > 0, let index = table.index(packed: packed), index < Int(count) else { return nil }
        return index
    }

    @inline(__always)
    func property(at index: Int) -> JSShapeProperty {
        assert(index < Int(count), "the entry belongs to another shape")
        return table.properties[index]
    }

    func key(at index: Int) -> JSShapeKey {
        assert(index < Int(count), "the entry belongs to another shape")
        return table.keys[index]
    }

    /// Visits the properties in creation order. The body can change the shape, which does not affect
    /// the properties visited.
    func forEachProperty(_ body: (JSShapeKey, JSShapeProperty) throws -> Void) rethrows {
        let keys = table.keys
        let properties = table.properties
        let visible = 0..<Int(count)
        if table.isOrdered {
            for index in visible where !properties[index].attributes.contains(.removed) {
                try body(keys[index], properties[index])
            }
            return
        }
        for index in visible.sorted(by: { properties[$0].sequence < properties[$1].sequence })
        where !properties[index].attributes.contains(.removed) {
            try body(keys[index], properties[index])
        }
    }

    /// Whether the integrity level already holds, so that setting it changes nothing.
    func has(_ integrity: JSIntegrity) -> Bool {
        guard flags.contains(.nonExtensible) else { return false }
        guard integrity != .preventExtensions else { return true }
        return (0..<Int(count)).allSatisfy { index in
            if case .privateName = table.keys[index] { return true }
            let attributes = table.properties[index].attributes
            return attributes.restricted(by: integrity) == attributes
        }
    }

    /// The shape without the property at `index`, if that is the one added last. Otherwise nil, and
    /// the object needs a dictionary to delete the property.
    func parent(removing index: Int) -> JSShape? {
        guard index == Int(count) - 1, case .add = transition else { return nil }
        return parent
    }

    /// The identity a cache can store, or nil if it must not fill now.
    ///
    /// A dictionary gets an identity only when a cache asks, and loses it when it changes in a way
    /// that a cache can notice. Each loss makes the next identity wait for one more lookup, so a
    /// dictionary that keeps changing does not use up identities and one that settles is cached.
    ///
    /// - Parameter absence: The cache relies on a key that the shape does not hold.
    func observedID(absence: Bool, ids: JSShapeIDCounter = JSShapeIDs.shapes) -> UInt32? {
        guard !flags.contains(.isDetachedRoot) else { return nil }
        guard isDictionary else { return id == 0 ? nil : id }
        if id == 0 {
            guard quietLookups >= observations else {
                quietLookups += 1
                return nil
            }
            id = ids.next()
            guard id != 0 else { return nil }
            if observations < .max { observations += 1 }
        }
        if absence { flags.insert(.absenceObserved) }
        return id
    }

    // MARK: Transitions

    /// Whether no other shape has added a key to the table after this one.
    fileprivate var isTip: Bool { Int(count) == table.keys.count }

    fileprivate func child(for transition: JSTransition) -> JSShape? {
        if let last = lastChild?.takeUnretainedValue(), last.transition == transition { return last }
        guard let child = children?[transition] else { return nil }
        lastChild = .passUnretained(child)
        return child
    }

    fileprivate func insert(_ child: JSShape, for transition: JSTransition) {
        if childCount > 0, children == nil {
            let children = JSShapeChildren()
            if let only = lastChild?.takeUnretainedValue(), let transition = only.transition {
                children[transition] = only
            }
            self.children = children
        }
        children?[transition] = child
        lastChild = .passUnretained(child)
        childCount += 1
        if child.origin == .data { dataChildCount += 1 }
    }

    fileprivate func remove(_ child: JSShape, for transition: JSTransition) {
        if lastChild?.toOpaque() == Unmanaged.passUnretained(child).toOpaque() { lastChild = nil }
        children?[transition] = nil
        childCount -= 1
        if child.origin == .data { dataChildCount -= 1 }
        if childCount == 0 { children = nil }
    }

    // MARK: Dictionaries

    /// Makes the dictionary of an object without a realm one of `realm`.
    func enter(_ realm: JSRealm) {
        assert(isDictionary && self.realm == nil, "a shape keeps its realm")
        self.realm = realm
    }

    /// Adds a key that the dictionary does not hold and returns its slots.
    ///
    /// - Parameter sequence: A sequence from `reserveSequences`, for a property that takes the place
    ///   in creation order that was kept for it.
    @discardableResult
    func add(
        _ key: JSShapeKey,
        _ attributes: JSPropertyAttributes,
        sequence: Int32? = nil
    ) -> JSShapeProperty {
        assert(isDictionary, "a shared shape does not change")
        assert(index(of: key) == nil, "the key is present")
        if flags.contains(.absenceObserved) { loseIdentity() }
        if let sequence { table.noteLateSequence(sequence) }
        let property = JSShapeProperty(
            slot: table.takeSlots(attributes.slotWidth, slotCount: &slotCount),
            sequence: sequence ?? table.takeSequence(),
            attributes: attributes
        )
        table.append(key, property)
        count += 1
        mutationVersion &+= 1
        flags.note(key, attributes)
        return property
    }

    /// Adds a plain string-keyed property when `packed` is already known.
    @discardableResult
    func addPlainString(_ name: JSString, packed: PackedASCII) -> JSShapeProperty {
        assert(isDictionary, "a shared shape does not change")
        assert(index(packed: packed) == nil, "the key is present")
        if flags.contains(.absenceObserved) { loseIdentity() }
        let property = JSShapeProperty(
            slot: table.takeSlots(1, slotCount: &slotCount),
            sequence: table.takeSequence(),
            attributes: .plain
        )
        table.appendPlainString(name, packed: packed, property)
        count += 1
        mutationVersion &+= 1
        flags.insert(.hasNames)
        if packed.startsWithDigit, JSObject.arrayIndex(name) != nil { flags.insert(.mayHoldIndexKeys) }
        return property
    }

    /// Changes the attributes of a property and returns its slots, which are others if the property
    /// changed between data and accessor. The owner then clears the slots it had.
    @discardableResult
    func configure(_ index: Int, _ attributes: JSPropertyAttributes) -> JSShapeProperty {
        assert(isDictionary, "a shared shape does not change")
        let previous = table.properties[index]
        guard previous.attributes != attributes else { return previous }
        loseIdentity()
        table.configure(index, attributes) {
            table.takeSlots(attributes.slotWidth, slotCount: &slotCount)
        }
        let property = table.properties[index]
        if property.slot != previous.slot { table.releaseSlots(of: previous) }
        mutationVersion &+= 1
        flags.noteAttributes(of: table)
        return property
    }

    /// Deletes a property and returns what it was. The owner clears its slots, which a later
    /// property can take. Indexes from before the call are no longer valid.
    @discardableResult
    func remove(_ index: Int, packed: PackedASCII? = nil) -> JSShapeProperty {
        assert(isDictionary, "a shared shape does not change")
        let property = table.properties[index]
        let removedKey = table.keys[index]
        loseIdentity()
        table.releaseSlots(of: property)
        table.remove(index, packed: packed)
        count = UInt32(table.keys.count)
        mutationVersion &+= 1
        switch removedKey {
        case .string: if !table.hasNames { flags.remove(.hasNames) }
        case .symbol: if !table.hasSymbols { flags.remove(.hasSymbols) }
        case .privateName: if !table.hasPrivateNames { flags.remove(.hasPrivateNames) }
        }
        if property.attributes != .plain { flags.noteAttributes(of: table) }
        return property
    }

    func apply(_ integrity: JSIntegrity) {
        assert(isDictionary, "a shared shape does not change")
        guard !has(integrity) else { return }
        loseIdentity()
        flags.insert(.nonExtensible)
        table.apply(integrity)
        mutationVersion &+= 1
        flags.noteAttributes(of: table)
    }

    /// Keeps places in creation order for properties that are added later, and returns the first. The
    /// owner has these properties from now on, so a cache may no longer rely on their absence.
    func reserveSequences(_ count: Int) -> Int32 {
        assert(isDictionary, "a shared shape does not change")
        if flags.contains(.absenceObserved) { loseIdentity() }
        mutationVersion &+= 1
        return table.reserveSequences(count)
    }

    private func loseIdentity() {
        guard id != 0 else { return }
        id = 0
        quietLookups = 0
        flags.remove(.absenceObserved)
    }
}

// Concrete for the reason given at `JSPropertyAttributes`.
extension JSShape.Flags {
    static func == (left: Self, right: Self) -> Bool { left.rawValue == right.rawValue }
    @inline(__always)
    func contains(_ other: Self) -> Bool { rawValue & other.rawValue == other.rawValue }
    @inline(__always)
    mutating func insert(_ other: Self) { self = Self(rawValue: rawValue | other.rawValue) }
    @inline(__always)
    mutating func remove(_ other: Self) { self = Self(rawValue: rawValue & ~other.rawValue) }
}

extension JSShape.Flags {
    fileprivate mutating func set(_ flag: Self, _ value: Bool) {
        if value { insert(flag) } else { remove(flag) }
    }

    fileprivate mutating func note(_ key: JSShapeKey, _ attributes: JSPropertyAttributes) {
        switch key {
        case .string(let name):
            insert(.hasNames)
            if JSObject.arrayIndex(name) != nil { insert(.mayHoldIndexKeys) }
        case .symbol: insert(.hasSymbols)
        case .privateName: insert(.hasPrivateNames)
        }
        if attributes != .plain { remove(.allPlain) }
        if attributes.contains(.lazy) { insert(.hasLazy) }
    }

    /// Replaces what the flags say about attributes, for a table whose every entry is visible.
    fileprivate mutating func noteAttributes(of table: JSPropertyTable) {
        set(.allPlain, table.allPlain)
        set(.hasLazy, table.hasLazy)
    }
}

private struct JSShapeRef: FastMapStoredValue {
    static var fastMapEmpty: Self { Self(shape: nil) }
    var shape: Unmanaged<JSShape>?
}

/// The children of a shape that has several. Holds none of them.
private final class JSShapeChildren {
    /// Transitions that add a plain property with a string key.
    private var plainAdds = FastStringMap<JSString, JSShapeRef>()
    private var others: [JSTransition: Unmanaged<JSShape>] = [:]

    subscript(_ transition: JSTransition) -> JSShape? {
        get {
            if case .add(.string(let name), .plain) = transition {
                return plainAdds[name]?.shape?.takeUnretainedValue()
            }
            return others[transition]?.takeUnretainedValue()
        }
        set {
            let shape = newValue.map(Unmanaged.passUnretained)
            if case .add(.string(let name), .plain) = transition {
                plainAdds[name] = shape.map { JSShapeRef(shape: $0) }
            } else {
                others[transition] = shape
            }
        }
    }
}

/// The shared shapes of one realm. Only the script thread uses it.
final class JSShapeTable {
    /// The thresholds choose between a shared shape and a dictionary. No operation fails at them.
    static let maximumSharedProperties = 128
    static let maximumSharedPropertiesWithIndexKey = 16
    static let maximumSharedPropertiesWithDataKey = 32
    /// Counts only the children made for data keys. Those made for keys from source code do not show
    /// that objects are used like maps.
    static let maximumChildrenForDataKey = 64
    /// Also bounds how deep the release of a shape nests.
    static let maximumDepth = 256
    /// The fewest new or refused shapes between two prunes that `child(of:_:origin:)` starts.
    static let minimumPruneInterval = 4096

    private static let detachedFlags: JSShape.Flags = [.allPlain, .isDetachedRoot]
    /// Starts for objects without a realm, by kind class.
    nonisolated(unsafe) static let detachedRoots: [JSShape] = JSKindClass.allCases.map {
        JSShape(
            id: 0,
            owner: 0,
            table: JSPropertyTable(),
            slotCount: 0,
            flags: detachedFlags,
            kindClass: $0,
            realm: nil
        )
    }
    nonisolated(unsafe) static let detachedFunctionRoot = makeFunctionRoot(
        id: 0,
        owner: 0,
        flags: detachedFlags,
        realm: nil,
        constructs: false
    )
    nonisolated(unsafe) static let detachedConstructorRoot = makeFunctionRoot(
        id: 0,
        owner: 0,
        flags: detachedFlags,
        realm: nil,
        constructs: true
    )

    private enum Fixed: Int, CaseIterable { case iteratorResult, matchResult, regExp }

    /// Every shape with a parent. A parent precedes its children. Nil only during a prune.
    private var all: [JSShape?] = []
    /// The start of every kind class, by its raw value. Empty once the table has closed.
    private var roots: [JSShape] = []
    private var openFunctionRoot: JSShape?
    private var openConstructorRoot: JSShape?
    /// The realm that owns this table. Nil only for a table that is used on its own.
    private unowned(unsafe) var realm: JSRealm?
    private var fixedShapes = [JSShape?](repeating: nil, count: Fixed.allCases.count)
    private(set) var isOpen = true
    /// New shapes, and data keys that were refused one because their parent had too many children.
    private var requestsSincePrune = 0
    private var pruneInterval = JSShapeTable.minimumPruneInterval
    private let ids: JSShapeIDCounter
    private let generations: JSShapeIDCounter
    /// The owner of the shapes of this table.
    private let number: UInt32

    /// Changes whenever shapes are freed. An unmanaged shape is valid while the number that was read
    /// with it is still here. At 0 nothing may keep one.
    let generation: UnsafeMutablePointer<UInt32>

    init(ids: JSShapeIDCounter = JSShapeIDs.shapes, generations: JSShapeIDCounter = JSShapeIDs.generations) {
        self.ids = ids
        self.generations = generations
        number = JSShapeIDs.nextTable()
        generation = .allocate(capacity: 1)
        generation.initialize(to: generations.next())
        roots = JSKindClass.allCases.map { makeRoot($0) }
        openFunctionRoot = makeFunctionRoot(constructs: false)
        openConstructorRoot = makeFunctionRoot(constructs: true)
    }

    /// Makes this the table of `realm`, before it has any other shape.
    func enter(_ realm: JSRealm) {
        assert(all.isEmpty)
        self.realm = realm
        for root in roots { root.realm = realm }
        openFunctionRoot?.realm = realm
        openConstructorRoot?.realm = realm
    }

    deinit {
        close()
        generation.deallocate()
    }

    /// The shapes other than roots.
    var count: Int { all.count }

    /// The start of an object without properties.
    ///
    /// Once the table has closed, each call makes a shape that is listed nowhere, so that also an object
    /// from then on belongs to the realm.
    func root(_ kindClass: JSKindClass) -> JSShape {
        isOpen ? roots[Int(kindClass.rawValue)] : makeRoot(kindClass)
    }

    /// The start of a function whose `length` and `name` have not been created.
    var functionRoot: JSShape { openFunctionRoot ?? makeFunctionRoot(constructs: false) }

    /// The start of a function that also has a `prototype` which has not been created.
    var constructorRoot: JSShape { openConstructorRoot ?? makeFunctionRoot(constructs: true) }

    private func makeRoot(_ kindClass: JSKindClass) -> JSShape {
        JSShape(
            id: rootID(),
            owner: number,
            table: JSPropertyTable(),
            slotCount: 0,
            flags: .allPlain,
            kindClass: kindClass,
            realm: realm
        )
    }

    private func makeFunctionRoot(constructs: Bool) -> JSShape {
        Self.makeFunctionRoot(
            id: rootID(),
            owner: number,
            flags: .allPlain,
            realm: realm,
            constructs: constructs
        )
    }

    /// A cache never sees an object that enters the realm after the table has closed.
    private func rootID() -> UInt32 { isOpen ? ids.next() : 0 }

    static func detachedRoot(_ kindClass: JSKindClass) -> JSShape { detachedRoots[Int(kindClass.rawValue)] }

    /// The start that matches a detached one.
    func root(matching detached: JSShape) -> JSShape {
        if detached === Self.detachedFunctionRoot { return functionRoot }
        if detached === Self.detachedConstructorRoot { return constructorRoot }
        return root(detached.kindClass)
    }

    /// `value` and `done`.
    var iteratorResult: JSShape {
        fixed(.iteratorResult, .ordinary, ["value": .plain, "done": .plain])
    }

    /// `index`, `input` and `groups`, on an array.
    var matchResult: JSShape {
        fixed(.matchResult, .array, ["index": .plain, "input": .plain, "groups": .plain])
    }

    /// `lastIndex`.
    var regExp: JSShape { fixed(.regExp, .ordinary, ["lastIndex": .writable]) }

    private func fixed(
        _ name: Fixed,
        _ kindClass: JSKindClass,
        _ properties: @autoclosure () -> KeyValuePairs<JSString, JSPropertyAttributes>
    ) -> JSShape {
        if let shape = fixedShapes[name.rawValue] { return shape }
        let shape = properties().reduce(root(kindClass)) { adding(.string($1.key), $1.value, to: $0) }
        // One object owns a dictionary, so only a shared shape is kept.
        if !shape.isDictionary { fixedShapes[name.rawValue] = shape }
        return shape
    }

    /// The shape after a transition, or nil if the object needs a dictionary for it.
    ///
    /// An object gets its shapes from the table of its own realm, whichever realm runs the script. A
    /// shape of another table is refused, because it would keep a reference to a child that this
    /// table can free.
    ///
    /// This can prune, so the caller holds a strong reference to `shape`.
    func child(of shape: JSShape, _ transition: JSTransition, origin: JSKeyOrigin = .fixed) -> JSShape? {
        guard isOpen, shape.owner != 0, shape.owner == number else { return nil }
        switch transition {
        case .add(let key, _):
            assert(shape.index(of: key) == nil, "the key is present")
            guard sharesAdding(key, to: shape, origin: origin) else { return nil }
        case .configure(let index, let attributes):
            if shape.property(at: Int(index)).attributes == attributes { return shape }
        case .integrity(let integrity):
            if shape.has(integrity) { return shape }
        }
        if let existing = shape.child(for: transition) { return existing }
        guard shape.depth < Self.maximumDepth else { return nil }
        if requestsSincePrune >= pruneInterval { prune() }
        // A refusal counts too, so that children which nothing uses do not refuse keys for ever.
        requestsSincePrune += 1
        if case .add = transition, origin == .data,
            shape.dataChildCount >= Self.maximumChildrenForDataKey
        {
            return nil
        }
        let child = makeChild(of: shape, transition, origin: origin)
        shape.insert(child, for: transition)
        all.append(child)
        return child
    }

    private func sharesAdding(_ key: JSShapeKey, to shape: JSShape, origin: JSKeyOrigin) -> Bool {
        if shape.count >= Self.maximumSharedProperties { return false }
        if origin == .data, shape.count >= Self.maximumSharedPropertiesWithDataKey { return false }
        if shape.count >= Self.maximumSharedPropertiesWithIndexKey, case .string(let name) = key,
            JSObject.arrayIndex(name) != nil
        {
            return false
        }
        return true
    }

    private func makeChild(of shape: JSShape, _ transition: JSTransition, origin: JSKeyOrigin) -> JSShape {
        var flags = shape.flags
        var slotCount = shape.slotCount
        let table: JSPropertyTable
        if case .add = transition, shape.isTip {
            table = shape.table
        } else {
            table = JSPropertyTable(copying: shape.table, count: Int(shape.count))
        }
        switch transition {
        case .add(let key, let attributes):
            table.append(
                key,
                JSShapeProperty(slot: slotCount, sequence: Int32(shape.count), attributes: attributes)
            )
            slotCount += attributes.slotWidth
            flags.note(key, attributes)
        case .configure(let index, let attributes):
            table.configure(Int(index), attributes) {
                defer { slotCount += attributes.slotWidth }
                return slotCount
            }
            flags.noteAttributes(of: table)
        case .integrity(let integrity):
            table.apply(integrity)
            flags.insert(.nonExtensible)
            flags.noteAttributes(of: table)
        }
        return JSShape(
            id: ids.next(),
            owner: number,
            table: table,
            slotCount: slotCount,
            flags: flags,
            kindClass: shape.kindClass,
            realm: shape.realm,
            parent: shape,
            transition: transition,
            origin: origin
        )
    }

    /// The shape of an object after it gains a key: the same one if it is a dictionary, else a child
    /// or a new dictionary. The key is the last entry of the result.
    func adding(
        _ key: JSShapeKey,
        _ attributes: JSPropertyAttributes,
        to shape: JSShape,
        origin: JSKeyOrigin = .fixed
    ) -> JSShape {
        if let child = child(of: shape, .add(key, attributes), origin: origin) { return child }
        let dictionary = shape.isDictionary ? shape : Self.makeDictionary(from: shape)
        dictionary.add(key, attributes)
        return dictionary
    }

    /// A dictionary for one object, with the properties and slots of a shared shape. Needs no table,
    /// so an object without a realm can have one.
    static func makeDictionary(from shape: JSShape) -> JSShape {
        assert(!shape.isDictionary, "the object has a dictionary")
        let table = JSPropertyTable(copying: shape.table, count: Int(shape.count), forDictionary: true)
        table.beginDictionary(slotCount: shape.slotCount)
        return JSShape(
            id: 0,
            owner: 0,
            table: table,
            slotCount: shape.slotCount,
            flags: shape.flags.subtracting(.isDetachedRoot).union(.dictionary),
            kindClass: shape.kindClass,
            realm: shape.realm
        )
    }

    private static func makeFunctionRoot(
        id: UInt32,
        owner: UInt32,
        flags: JSShape.Flags,
        realm: JSRealm?,
        constructs: Bool
    ) -> JSShape {
        let table = JSPropertyTable()
        var flags = flags
        var properties: [(JSString, JSPropertyAttributes)] = [
            ("length", [.configurable, .lazy]), ("name", [.configurable, .lazy]),
        ]
        if constructs { properties.append(("prototype", [.writable, .lazy])) }
        for (index, (name, attributes)) in properties.enumerated() {
            table.append(
                .string(name),
                JSShapeProperty(slot: UInt32(index), sequence: Int32(index), attributes: attributes)
            )
            flags.note(.string(name), attributes)
        }
        return JSShape(
            id: id,
            owner: owner,
            table: table,
            slotCount: UInt32(properties.count),
            flags: flags,
            kindClass: .function,
            realm: realm
        )
    }

    /// Returns strong references to all currently live shapes whose IDs are in `ids`.
    /// Used by the Tier-2 JIT to pin guarded shapes so GC pruning does not discard shapes that
    /// compiled machine code is actively specializing on.
    func lookupShapes(ids: Set<UInt32>) -> [JSShape] {
        guard !ids.isEmpty else { return [] }
        var found: [JSShape] = []
        found.reserveCapacity(ids.count)
        for shape in all {
            if let shape, ids.contains(shape.id) {
                found.append(shape)
            }
        }
        return found
    }

    /// Frees the shapes that no object, child or fixed shape uses.
    func prune() {
        var freed = false
        // Children come after their parents, so a whole unused branch goes in one pass.
        for index in all.indices.reversed() where isKnownUniquelyReferenced(&all[index]) {
            if let shape = all[index], let parent = shape.parent, let transition = shape.transition {
                parent.remove(shape, for: transition)
                // A longer shape on the same table would be a descendant and keep this one.
                if parent.table === shape.table { shape.table.truncate(to: Int(parent.count)) }
            }
            all[index] = nil
            freed = true
        }
        if freed {
            all.removeAll { $0 == nil }
            generation.pointee = generations.next()
        }
        requestsSincePrune = 0
        pruneInterval = max(Self.minimumPruneInterval, all.count)
    }

    /// Lets go of every shape. Objects keep the shapes they have, and use dictionaries from now on.
    ///
    /// The shapes hold the realm, so it is freed only after this.
    func close() {
        guard isOpen else { return }
        isOpen = false
        generation.pointee = 0
        fixedShapes = fixedShapes.map { _ in nil }
        // From the last, so that the release of a child does not release its parent in turn.
        while !all.isEmpty { all.removeLast() }
        roots = []
        openFunctionRoot = nil
        openConstructorRoot = nil
    }
}
