/// The length of an array, and the values of its dense prefix in index order.
///
/// Removing from the front only marks slots as vacant, so a long queue does not move its elements
/// each time one leaves. Vacant slots hold `undefined` and keep no script value alive.
///
/// Only an array without holes at its end has vacant slots. All slots beyond its length are vacant
/// ones at the front, so no count of them is kept: every object has room for this value.
struct JSDenseElements: RandomAccessCollection, MutableCollection {
    private var slots: [JSValue]
    /// ECMAScript limits the length of an array to 2^32 - 1.
    private var storedLength: UInt32

    init(_ values: [JSValue] = []) {
        slots = values
        storedLength = UInt32(values.count)
    }

    /// The elements of an array that is `length` long and has none of them.
    init(holes length: Int) {
        slots = []
        storedLength = UInt32(length)
    }

    /// The length of the array, which is at least `count`. Shortening it takes `truncate(to:)`.
    var length: Int {
        @inline(__always) get { Int(storedLength) }
        set {
            assert(newValue >= count, "an element is beyond the length")
            if newValue != length { dropVacantSlots() }
            storedLength = UInt32(newValue)
        }
    }

    @inline(__always)
    private var vacant: Int { Swift.max(slots.count &- length, 0) }

    var startIndex: Int { 0 }
    var endIndex: Int { count }
    /// The number of elements in the dense prefix.
    var count: Int { @inline(__always) get { Swift.min(slots.count, length) } }
    var isEmpty: Bool { @inline(__always) get { count == 0 } }
    /// Whether the elements are the whole array.
    @inline(__always)
    var isComplete: Bool { slots.count >= length }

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

    /// The storage of an element that exists, until something changes the elements.
    @inline(__always)
    func storage(at index: Int) -> UnsafePointer<JSValue> {
        assert(index < count)
        return slots.withUnsafeBufferPointer { $0.baseAddress.unsafelyUnwrapped + (vacant &+ index) }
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

    /// The text of the elements with `separator` between them. Nil if one needs a conversion that a script can
    /// observe, or if there is much of it.
    func joined(by separator: JSString) -> JSString? {
        guard count <= 1024 else { return nil }
        return JSTextBuffer.build { result in
            for index in 0..<count {
                if index > 0 { result.append(contentsOf: separator) }
                switch storage(at: index).pointee {
                case .string(let text): result.append(contentsOf: text)
                case .number(let number): result.append(number)
                case .boolean(let flag): result.append(contentsOf: flag ? "true" : "false")
                case .undefined, .null: break
                default: return nil
                }
                guard result.count <= 1 << 20 else { return nil }
            }
            return result.string
        }
    }

    /// Adds an element behind the last one. The array gets longer if it had no hole there.
    @inline(__always)
    mutating func append(_ value: JSValue) {
        if slots.count >= length {
            if slots.count > length { reclaimVacantSlots(for: 1) }
            storedLength += 1
        }
        slots.append(value)
    }

    mutating func append(contentsOf values: some Collection<JSValue>) {
        if slots.count > length { reclaimVacantSlots(for: values.count) }
        storedLength = UInt32(Swift.max(length, count + values.count))
        slots.append(contentsOf: values)
    }

    /// Moves the elements to the front instead of growing the storage. It waits until at least as
    /// many slots are vacant as elements move, which spreads the cost over the removals.
    @inline(never)
    private mutating func reclaimVacantSlots(for added: Int) {
        guard slots.capacity - slots.count < added, vacant >= count else { return }
        dropVacantSlots()
    }

    private mutating func dropVacantSlots() {
        if vacant != 0 { slots.removeSubrange(..<vacant) }
    }

    /// Removes and returns the last element of an array without a hole behind it, which gets shorter.
    mutating func popLast() -> JSValue? {
        assert(isComplete)
        guard !isEmpty else { return nil }
        storedLength -= 1
        return slots.removeLast()
    }

    /// Removes and returns the first element of an array that is complete and not empty. The array
    /// gets shorter.
    mutating func removeFirst() -> JSValue {
        assert(isComplete)
        var first = JSValue.undefined
        swap(&first, &slots[vacant])
        storedLength -= 1
        clearIfEmpty()
        return first
    }

    private mutating func clearIfEmpty() {
        if storedLength == 0, !slots.isEmpty { slots.removeAll(keepingCapacity: true) }
    }

    /// Removes the elements from `index` on, which leaves holes: the length stays the same.
    mutating func removeElements(from index: Int) {
        dropVacantSlots()
        slots.removeSubrange(index...)
    }

    /// Shortens the array, together with its dense prefix.
    mutating func truncate(to newLength: Int) {
        assert(newLength <= length)
        if newLength < count { slots.removeSubrange((vacant + newLength)...) }
        storedLength = UInt32(newLength)
        clearIfEmpty()
    }

    /// Replaces the elements in `range`, moving those behind it. The length changes with the number of
    /// elements, which takes an array that is complete. At the front, the elements behind the range stay
    /// in place when the vacant slots have room for `values`.
    mutating func replaceSubrange(_ range: Range<Int>, with values: some Collection<JSValue>) {
        let added = values.count
        assert(range.count == added || isComplete)
        let newLength = UInt32(length + added - range.count)
        let first: Int
        if range.count == added {
            first = vacant + range.lowerBound
        } else if range.lowerBound == 0, vacant + range.count >= added {
            first = vacant + range.count - added
            if first > vacant { for slot in vacant..<first { slots[slot] = .undefined } }
        } else {
            slots.replaceSubrange((vacant + range.lowerBound)..<(vacant + range.upperBound), with: values)
            storedLength = newLength
            return
        }
        var slot = first
        for value in values {
            slots[slot] = value
            slot += 1
        }
        storedLength = newLength
        clearIfEmpty()
    }

    mutating func reverse() {
        let first = vacant
        slots.withUnsafeMutableBufferPointer { $0[first...].reverse() }
    }

    /// The number of elements up to which the storage of an array is used again.
    static let largestKeptCount = 6

    /// Gives up short storage for use by another array, for the destruction of the object.
    @inline(__always)
    mutating func destroy() {
        // Storage with more room than its elements need would stay larger than what takes it.
        if !slots.isEmpty, slots.count <= Self.largestKeptCount, slots.capacity <= Self.largestKeptCount + 2 {
            JSThreadHeap.keepElements(&slots)
        }
    }

    /// Visits every element, in storage that no other value shares. The vacant slots, which hold
    /// `undefined`, are visited as well.
    mutating func forEachSlot(_ body: (inout JSValue) -> Void) {
        guard !slots.isEmpty else { return }
        slots.withUnsafeMutableBufferPointer { for index in $0.indices { body(&$0[index]) } }
    }
}

extension [JSValue] {
    /// The results of `value` for the numbers below `count`. Short arrays use storage of others again.
    @inline(__always)
    init(count: Int, _ value: (Int) -> JSValue) {
        if count <= JSDenseElements.largestKeptCount, var kept = JSThreadHeap.takeElements(count) {
            kept.withUnsafeMutableBufferPointer { values in
                let values = values.baseAddress.unsafelyUnwrapped
                // An `undefined` needs no release.
                for index in 0..<count { (values + index).initialize(to: value(index)) }
            }
            self = kept
            return
        }
        self.init(unsafeUninitializedCapacity: count) { values, initialized in
            for index in 0..<count {
                (values.baseAddress.unsafelyUnwrapped + index).initialize(to: value(index))
            }
            initialized = count
        }
    }
}

extension JSObject {
    /// Whether elements `0..<end` exist as plain data in `elements`, so that reading them runs no script.
    func hasDenseElements(upTo end: Double) -> Bool {
        kind == .array && !isProxy && end <= Double(elements.count)
    }

    /// Whether `CreateDataProperty` for `count` indexes from `position` on only extends `elements`.
    func acceptsDenseElements(_ count: Double, at position: Double) -> Bool {
        kind == .array && !isProxy && extensible && lengthWritable && !hasStoredNames
            && position == Double(elements.count) && position + count <= 4_294_967_295
    }

}

/// Array operations on dense elements. Each returns false without side effects when script could
/// observe the difference from the property operations that the specification describes, and charges
/// the steps that those would take.
extension JSInterpreter {
    /// Whether no setter or read-only property of a prototype can intercept new elements of `array`.
    /// Otherwise `OrdinarySet` has to decide.
    private func storesNewElementsPlainly(_ array: JSObject) -> Bool {
        array.extensible && array.prototype === arrayPrototype
            && arrayPrototype.prototype === objectPrototype && objectPrototype.prototype == nil
            && arrayPrototype.elements.isEmpty && !arrayPrototype.mayHoldIndexKeys
            && objectPrototype.storesEveryNamedProperty && !objectPrototype.mayHoldIndexKeys
    }

    /// Whether `count` new elements can simply be stored at the end of `array`.
    func appendsPlainly(_ count: Int, to array: JSObject) -> Bool {
        array.isPlainArray && array.arrayLength + count <= Int(UInt32.max) && storesNewElementsPlainly(array)
    }

    func appendElements(_ values: [JSValue], to array: JSObject) -> Bool {
        guard appendsPlainly(values.count, to: array) else { return false }
        array.appendElements(values)
        return true
    }

    /// `array.push(value)` without an argument list.
    func appendElement(_ value: JSValue, to array: JSObject) -> Bool {
        guard appendsPlainly(1, to: array) else { return false }
        array.appendElement(value)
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
        array.replaceElements(Int(start)..<Int(start + count), with: items)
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
        target.appendElements(source.elements.values(in: Int(start)..<Int(start + count)))
        return true
    }

    /// Copies `count` elements of `array` over others of its own.
    func copyElements(within array: JSObject, from start: Double, to target: Double, count: Double) throws
        -> Bool
    {
        guard count > 0, array.hasDenseElements(upTo: max(start, target) + count) else { return false }
        try step(count: Int(count))
        let values = Array(array.elements.values(in: Int(start)..<Int(start + count)))
        array.replaceElements(Int(target)..<Int(target + count), with: values)
        return true
    }

    func reverseElements(of array: JSObject) throws -> Bool {
        guard array.isPlainArray else { return false }
        try step(count: array.arrayLength / 2)
        array.reverseElements()
        return true
    }

    /// Stores `value` at the indexes from `start` up to `end`.
    func fillElements(of array: JSObject, from start: Double, to end: Double, with value: JSValue) throws
        -> Bool
    {
        guard start < end,
            array.hasDenseElements(upTo: end)
                || array.hasDenseElements(upTo: start) && !array.hasStoredNames
                    && end <= Double(array.arrayLength) && storesNewElementsPlainly(array)
        else { return false }
        var index = Int(start)
        // The length of an array does not bound its storage, so it grows only as far as the steps allow.
        while index < Int(end) {
            let next = min(index + 4096, Int(end))
            try step(count: next - index)
            while index < next, array.replaceElement(at: index, with: value) { index += 1 }
            array.appendElements(repeatElement(value, count: next - index))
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
