/// The values of an array's dense prefix, in index order.
///
/// Removing from the front only marks slots as vacant, so a long queue does not move its elements
/// each time one leaves. Vacant slots hold `undefined` and keep no script value alive.
struct JSDenseElements: RandomAccessCollection, MutableCollection {
    private var slots: [JSValue]
    /// The number of vacant slots before the first element, in half a word: every object holds this value.
    private var vacantCount: UInt32 = 0
    private var vacant: Int { @inline(__always) get { Int(vacantCount) } }

    init(_ values: [JSValue] = []) { slots = values }

    var startIndex: Int { 0 }
    var endIndex: Int { count }
    var count: Int { @inline(__always) get { slots.count &- vacant } }
    var isEmpty: Bool { @inline(__always) get { count == 0 } }

    /// The elements as an array of their own.
    var values: [JSValue] { vacant == 0 ? slots : Array(slots[vacant...]) }

    subscript(index: Int) -> JSValue {
        @inline(__always) get {
            assert(index >= 0)
            return slots[vacant &+ index]
        }
        @inline(__always) _modify {
            assert(index >= 0)
            yield &slots[vacant &+ index]
        }
    }

    /// The elements in `range`. They share storage with this value until one of the two changes.
    func values(in range: Range<Int>) -> ArraySlice<JSValue> {
        slots[(vacant + range.lowerBound)..<(vacant + range.upperBound)]
    }

    /// Returns false when `index` is out of range.
    @inline(__always)
    mutating func replace(at index: Int, with value: JSValue) -> Bool {
        guard index < count else { return false }
        self[index] = value
        return true
    }

    mutating func reserveCapacity(_ capacity: Int) { slots.reserveCapacity(vacant + capacity) }

    @inline(__always)
    mutating func append(_ value: JSValue) {
        if vacant != 0 { reclaimVacantSlots(for: 1) }
        slots.append(value)
    }

    mutating func append(contentsOf values: some Collection<JSValue>) {
        if vacant != 0 { reclaimVacantSlots(for: values.count) }
        slots.append(contentsOf: values)
    }

    /// Moves the elements to the front instead of growing the storage. It waits until at least as
    /// many slots are vacant as elements move, which spreads the cost over the removals.
    @inline(never)
    private mutating func reclaimVacantSlots(for added: Int) {
        guard slots.capacity - slots.count < added, vacant >= count else { return }
        slots.removeSubrange(..<vacant)
        vacantCount = 0
    }

    mutating func popLast() -> JSValue? { isEmpty ? nil : slots.removeLast() }

    mutating func removeLast() { slots.removeLast() }

    /// Removes and returns the first element of a list that is not empty.
    mutating func removeFirst() -> JSValue {
        var first = JSValue.undefined
        swap(&first, &slots[vacant])
        vacate(1)
        return first
    }

    /// Counts `added` more slots, which hold `undefined`, as vacant. A negative number returns slots to use.
    private mutating func vacate(_ added: Int) {
        let total = vacant + added
        if total == slots.count {
            slots.removeAll(keepingCapacity: true)
            vacantCount = 0
        } else if let total = UInt32(exactly: total) {
            vacantCount = total
        } else {
            slots.removeSubrange(..<total)
            vacantCount = 0
        }
    }

    mutating func removeSubrange(_ range: PartialRangeFrom<Int>) {
        slots.removeSubrange((vacant + range.lowerBound)...)
    }

    /// Replaces the elements in `range`, moving those behind it. At the front, the elements behind the
    /// range stay in place when the vacant slots have room for `values`.
    mutating func replaceSubrange(_ range: Range<Int>, with values: some Collection<JSValue>) {
        let added = values.count
        let first: Int
        if range.count == added {
            first = vacant + range.lowerBound
        } else if range.lowerBound == 0, vacant + range.count >= added {
            first = vacant + range.count - added
            if first > vacant { for slot in vacant..<first { slots[slot] = .undefined } }
        } else {
            slots.replaceSubrange((vacant + range.lowerBound)..<(vacant + range.upperBound), with: values)
            return
        }
        var slot = first
        for value in values {
            slots[slot] = value
            slot += 1
        }
        if range.lowerBound == 0 { vacate(first - vacant) }
    }

    mutating func reverse() {
        let first = vacant
        slots.withUnsafeMutableBufferPointer { $0[first...].reverse() }
    }

    /// Gives the elements storage that no other value shares.
    mutating func claimStorage() { slots.claimStorage() }
}

extension JSObject {
    /// Whether elements `0..<end` exist as plain data in `elements`, so that reading them runs no script.
    func hasDenseElements(upTo end: Double) -> Bool {
        kind == .array && proxy == nil && end <= Double(elements.count)
    }

    /// Whether `CreateDataProperty` for `count` indexes from `position` on only extends `elements`.
    func acceptsDenseElements(_ count: Double, at position: Double) -> Bool {
        kind == .array && proxy == nil && extensible && lengthWritable && storage.isEmpty
            && position == Double(elements.count) && position + count <= 4_294_967_295
    }

    func appendDenseElements(_ values: some Collection<JSValue>) {
        elements.append(contentsOf: values)
        arrayLength = max(arrayLength, elements.count)
    }
}

/// Array operations on dense elements. Each returns false without side effects when script could
/// observe the difference from the property operations that the specification describes, and charges
/// the steps that those would take.
extension JSInterpreter {
    /// Whether no setter or read-only property of a prototype can intercept new elements of `array`.
    /// Otherwise `OrdinarySet` has to decide.
    private func storesNewElementsPlainly(_ array: JSObject) -> Bool {
        guard array.extensible,
            array.prototype === arrayPrototype, arrayPrototype.prototype === objectPrototype,
            arrayPrototype.elements.isEmpty, objectPrototype.storesEveryNamedProperty,
            objectPrototype.prototype == nil
        else { return false }
        let versions = IndexFreeStorage(
            array: arrayPrototype.storage.structureVersion,
            object: objectPrototype.storage.structureVersion
        )
        if indexFreeStorage != versions {
            for prototype in [arrayPrototype, objectPrototype] {
                if prototype.storage.keys.contains(where: { JSObject.arrayIndex($0) != nil }) { return false }
            }
            indexFreeStorage = versions
        }
        return true
    }

    /// Whether `count` new elements can simply be stored at the end of `array`.
    private func appendsPlainly(_ count: Int, to array: JSObject) -> Bool {
        array.isPlainArray && array.arrayLength + count <= Int(UInt32.max) && storesNewElementsPlainly(array)
    }

    func appendElements(_ values: [JSValue], to array: JSObject) -> Bool {
        guard appendsPlainly(values.count, to: array) else { return false }
        array.elements.append(contentsOf: values)
        array.arrayLength += values.count
        return true
    }

    /// `array.push(value)` without an argument list.
    func appendElement(_ value: JSValue, to array: JSObject) -> Bool {
        guard appendsPlainly(1, to: array) else { return false }
        array.elements.append(value)
        array.arrayLength += 1
        return true
    }

    /// Replaces `count` elements from `start` on with `items`, as `splice` and `unshift` do. `length` is the
    /// length that the caller has read; script may have changed the array since.
    func replaceElements(
        of array: JSObject,
        length: Double,
        from start: Double,
        count: Double,
        with items: [JSValue]
    ) throws -> Bool {
        let growth = items.count - Int(count)
        guard array.isPlainArray, Double(array.arrayLength) == length,
            growth <= 0 || appendsPlainly(growth, to: array)
        else { return false }
        if growth != 0 { try step(count: Int(length - start - count) + max(-growth, 0)) }
        array.elements.replaceSubrange(Int(start)..<Int(start + count), with: items)
        array.arrayLength += growth
        return true
    }

    /// Defines `count` elements of `source` from `start` on as new elements of `target`.
    func copyElements(
        of source: JSObject,
        from start: Double,
        count: Double,
        to target: JSObject,
        at position: Double
    ) throws -> Bool {
        guard count > 0, source.hasDenseElements(upTo: start + count),
            target.acceptsDenseElements(count, at: position)
        else { return false }
        try step(count: Int(count))
        target.appendDenseElements(source.elements.values(in: Int(start)..<Int(start + count)))
        return true
    }

    /// Copies `count` elements of `array` over others of its own.
    func copyElements(within array: JSObject, from start: Double, to target: Double, count: Double) throws
        -> Bool
    {
        guard count > 0, array.hasDenseElements(upTo: max(start, target) + count) else { return false }
        try step(count: Int(count))
        let values = Array(array.elements.values(in: Int(start)..<Int(start + count)))
        array.elements.replaceSubrange(Int(target)..<Int(target + count), with: values)
        return true
    }

    func reverseElements(of array: JSObject) throws -> Bool {
        guard array.isPlainArray else { return false }
        try step(count: array.arrayLength / 2)
        array.elements.reverse()
        return true
    }

    /// Stores `value` at the indexes from `start` up to `end`.
    func fillElements(of array: JSObject, from start: Double, to end: Double, with value: JSValue) throws
        -> Bool
    {
        guard start < end,
            array.hasDenseElements(upTo: end)
                || array.hasDenseElements(upTo: start) && array.storage.isEmpty
                    && end <= Double(array.arrayLength) && storesNewElementsPlainly(array)
        else { return false }
        var index = Int(start)
        // The length of an array does not bound its storage, so it grows only as far as the steps allow.
        while index < Int(end) {
            let next = min(index + 4096, Int(end))
            try step(count: next - index)
            while index < next, array.elements.replace(at: index, with: value) { index += 1 }
            array.elements.append(contentsOf: repeatElement(value, count: next - index))
            index = next
        }
        return true
    }

    /// `HasProperty` and `Get` for an index of an array-like. Nil when the property is absent.
    func elementIfPresent(of object: JSObject, at index: Double) throws -> JSValue? {
        if let value = try fastArrayLikeElement(object, index: Int(index)) { return value }
        let name = arrayKey(index)
        return try hasProperty(object, name) ? try get(object, name) : nil
    }

    /// `Get` for an index of an array-like.
    func element(of object: JSObject, at index: Double) throws -> JSValue {
        if let value = try fastArrayLikeElement(object, index: Int(index)) { return value }
        return try get(object, arrayKey(index))
    }
}
