import Darwin

/// The length of an array, and the values of its dense prefix in index order.
///
/// The values are in plain memory that belongs to this value alone, so nothing counts references to it and
/// using it checks nothing. Copying a list of values always copies the values.
///
/// Removing from the front only leaves a gap there, so a long queue does not move its elements each time
/// one leaves.
struct JSDenseElements: ~Copyable {
    /// What the first slot of the storage holds instead of a value.
    private struct Header {
        /// The number of elements.
        var count: UInt32
        /// The number of slots without a value in front of them.
        var vacant: UInt32
        /// The number of values that the storage has room for.
        var capacity: UInt32
        /// The class of a slot buffer, or 0 for memory from the system.
        var sizeClass: UInt8
    }

    /// Nil as long as there has been no element.
    private var storage: UnsafeMutablePointer<JSValue>?
    /// ECMAScript limits the length of an array to 2^32 - 1.
    private var storedLength: UInt32

    /// The elements of an array that is `length` long and has none of them.
    @inline(__always)
    init(holes length: Int = 0) {
        storage = nil
        storedLength = UInt32(truncatingIfNeeded: length)
    }

    /// Verified byte offsets of `JSDenseElements` and its `Header` for JIT bounds checks and loads.
    static var jitLayoutOffsets:
        (
            storage: Int,
            storedLength: Int,
            headerCount: Int,
            headerVacant: Int,
            headerCapacity: Int,
            headerSizeClass: Int
        )
    {
        var sample = JSDenseElements(holes: 0)
        let (storage, storedLength) = withUnsafeMutablePointer(to: &sample) { basePtr -> (Int, Int) in
            let base = UnsafeRawPointer(basePtr)
            let storageOffset = withUnsafeMutablePointer(to: &basePtr.pointee.storage) {
                UnsafeRawPointer($0) - base
            }
            let lengthOffset = withUnsafeMutablePointer(to: &basePtr.pointee.storedLength) {
                UnsafeRawPointer($0) - base
            }
            return (storageOffset, lengthOffset)
        }
        return (
            storage: storage,
            storedLength: storedLength,
            headerCount: MemoryLayout<Header>.offset(of: \.count)!,
            headerVacant: MemoryLayout<Header>.offset(of: \.vacant)!,
            headerCapacity: MemoryLayout<Header>.offset(of: \.capacity)!,
            headerSizeClass: MemoryLayout<Header>.offset(of: \.sizeClass)!
        )
    }

    private init(storage: UnsafeMutablePointer<JSValue>?, length: UInt32) {
        self.storage = storage
        storedLength = length
    }

    deinit {
        if let storage { Self.free(storage, count: Self.header(storage).pointee.count) }
    }

    /// Releases the elements and their storage, for the destruction of the object.
    @inline(__always)
    mutating func destroy() {
        guard let storage else { return }
        self.storage = nil
        Self.free(storage, count: Self.header(storage).pointee.count)
    }

    /// Takes everything out and leaves holes. The caller releases it when the object is consistent again,
    /// because that can run code which uses the object.
    mutating func take() -> JSDenseElements {
        let taken = JSDenseElements(storage: storage, length: storedLength)
        storage = nil
        return taken
    }

    // MARK: Storage

    @_transparent
    private static func header(_ storage: UnsafeMutablePointer<JSValue>) -> UnsafeMutablePointer<Header> {
        UnsafeMutableRawPointer(storage).assumingMemoryBound(to: Header.self)
    }

    /// Returns storage without elements.
    @inline(__always)
    private static func roundedElementCapacity(_ capacity: Int) -> Int {
        guard capacity <= JSThreadHeap.maxCachedElementCapacity else { return capacity }
        var rounded = 16
        while rounded < capacity { rounded &<<= 1 }
        return rounded
    }

    private static func allocate(_ capacity: Int) -> UnsafeMutablePointer<JSValue> {
        let slots = capacity + 1
        guard slots <= JSSlotBuffer.capacity(of: JSSlotBuffer.largestKeptClass) else {
            let allocCapacity = roundedElementCapacity(capacity)
            let storage: UnsafeMutablePointer<JSValue>
            if let cached = JSThreadHeap.unretained._withUnsafeGuaranteedRef({
                $0.takeElementBuffer(capacity: allocCapacity)
            }) {
                storage = cached
            } else {
                guard let memory = malloc((allocCapacity + 1) * MemoryLayout<JSValue>.stride) else {
                    fatalError("no memory for the elements of an array")
                }
                storage = memory.assumingMemoryBound(to: JSValue.self)
            }
            header(storage).pointee = Header(
                count: 0,
                vacant: 0,
                capacity: UInt32(clamping: allocCapacity),
                sizeClass: 0
            )
            return storage
        }
        let sizeClass = JSSlotBuffer.sizeClass(for: slots)
        let storage = JSSlotBuffer.allocate(sizeClass)
        header(storage).pointee = Header(
            count: 0,
            vacant: 0,
            capacity: UInt32(truncatingIfNeeded: JSSlotBuffer.capacity(of: sizeClass) &- 1),
            sizeClass: sizeClass
        )
        return storage
    }

    /// Releases the first `count` elements and gives up the storage.
    private static func free(_ storage: UnsafeMutablePointer<JSValue>, count: UInt32) {
        let header = header(storage).pointee
        let values = storage + 1 + Int(header.vacant)
        let n = Int(count)
        if n > 1 {
            freeValuesBatched(values, count: n)
        } else {
            values.deinitializeRegisters(count: n)
        }
        if header.sizeClass != 0 {
            JSSlotBuffer.free(storage, header.sizeClass)
        } else if !JSThreadHeap.unretained._withUnsafeGuaranteedRef({
            $0.keepElementBuffer(storage, capacity: Int(header.capacity))
        }) {
            Darwin.free(storage)
        }
    }

    /// Destroys element slots while batching weak-keyed objects so `JSWeakKeys.lock` is acquired once per
    /// chunk instead of once per object.
    private static func freeValuesBatched(_ values: UnsafeMutablePointer<JSValue>, count: Int) {
        let chunkLimit = 512
        var weakKeys: ContiguousArray<Unmanaged<JSObject>> = []
        var borrowedBatch = false
        var heap: JSThreadHeap?
        @inline(__always)
        func flushWeakKeys() {
            weakKeys.withUnsafeBufferPointer { JSWeakKeys.end($0) }
            for index in 0..<weakKeys.count { weakKeys[index].release() }
            weakKeys.removeAll(keepingCapacity: true)
        }
        for index in 0..<count {
            let slot = values + index
            if slot.holdsPlainData { continue }
            if slot.isObject, slot.knownObject._withUnsafeGuaranteedRef({ $0.isWeakKey }) {
                if !borrowedBatch {
                    let resolved = JSThreadHeap.unretained.takeUnretainedValue()
                    heap = resolved
                    weakKeys = resolved.takeWeakKeyBatch()
                    borrowedBatch = true
                }
                weakKeys.append(slot.knownObject)
                if weakKeys.count == chunkLimit { flushWeakKeys() }
            } else {
                slot.deinitialize(count: 1)
            }
        }
        if borrowedBatch {
            if !weakKeys.isEmpty { flushWeakKeys() }
            heap?.returnWeakKeyBatch(weakKeys)
        }
    }

    /// Makes room for `added` elements behind the last one.
    @inline(never)
    private mutating func grow(by added: Int) {
        guard let storage else {
            // An array that gets one element often gets more.
            self.storage = Self.allocate(added == 1 ? 3 : added)
            return
        }
        let old = Self.header(storage).pointee
        let (count, vacant) = (Int(old.count), Int(old.vacant))
        // Moving the elements to the front waits until at least as many slots are vacant as elements
        // move, which spreads the cost over the removals.
        if vacant >= count, count + added <= Int(old.capacity) {
            (storage + 1).moveInitialize(from: storage + 1 + vacant, count: count)
            Self.header(storage).pointee.vacant = 0
            return
        }
        let capacity = max(count + added, count + max(count / 2, 4))
        if old.sizeClass == 0, vacant == 0, capacity > JSThreadHeap.maxCachedElementCapacity {
            guard let memory = realloc(storage, (capacity + 1) * MemoryLayout<JSValue>.stride) else {
                fatalError("no memory for the elements of an array")
            }
            let moved = memory.assumingMemoryBound(to: JSValue.self)
            Self.header(moved).pointee.capacity = UInt32(clamping: capacity)
            self.storage = moved
            return
        }
        let larger = Self.allocate(capacity)
        (larger + 1).moveInitialize(from: storage + 1 + vacant, count: count)
        Self.header(larger).pointee.count = old.count
        Self.header(storage).pointee.vacant = 0
        Self.free(storage, count: 0)
        self.storage = larger
    }

    mutating func reserveCapacity(_ capacity: Int) {
        guard capacity > count else { return }
        if let storage {
            let header = Self.header(storage).pointee
            if Int(header.vacant) + capacity <= Int(header.capacity) { return }
        }
        grow(by: capacity - count)
    }

    // MARK: Reading

    /// The number of elements in the dense prefix.
    var count: Int {
        @inline(__always) get {
            guard let storage else { return 0 }
            return Int(Self.header(storage).pointee.count)
        }
    }
    var isEmpty: Bool { @inline(__always) get { count == 0 } }

    /// The length of the array, which is at least `count`. Shortening it takes `truncate(to:)`.
    var length: Int {
        @inline(__always) get { Int(storedLength) }
        set {
            assert(newValue >= count, "an element is beyond the length")
            storedLength = UInt32(newValue)
        }
    }

    /// Whether the elements are the whole array.
    @inline(__always)
    var isComplete: Bool { count == length }

    /// The first element, for an array that has one.
    @inline(__always)
    private var first: UnsafeMutablePointer<JSValue> {
        let storage = storage.unsafelyUnwrapped
        return storage + (1 &+ Int(Self.header(storage).pointee.vacant))
    }

    /// The elements in place, until something changes them.
    @inline(__always)
    var buffer: UnsafeBufferPointer<JSValue> {
        guard storage != nil else { return UnsafeBufferPointer(start: nil, count: 0) }
        return UnsafeBufferPointer(start: first, count: count)
    }

    /// The elements as an array of their own.
    var values: [JSValue] { buffer.copies }

    subscript(index: Int) -> JSValue {
        @inline(__always) get { storage(at: index).pointee }
    }

    /// The storage of an element that exists, until something changes the elements.
    @inline(__always)
    func storage(at index: Int) -> UnsafePointer<JSValue> {
        assert(index >= 0 && index < count)
        return UnsafePointer(first + index)
    }

    /// The text of the elements with `separator` between them. Nil if one needs a conversion that a script can
    /// observe, or if there is much of it.
    func joined(by separator: JSString) -> JSString? {
        let elements = buffer
        guard elements.count <= 1024 else { return nil }
        return JSTextBuffer.build { result in
            for index in 0..<elements.count {
                if index > 0 { result.append(contentsOf: separator) }
                switch elements[index] {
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

    // MARK: Changing

    /// Returns false when `index` is out of range.
    @inline(__always)
    mutating func replace(at index: Int, with value: JSValue) -> Bool {
        guard index < count else { return false }
        (first + index).store(value)
        return true
    }

    /// Adds `added` elements behind the last one, which the caller initializes at once. The array gets longer
    /// if it had no hole there.
    @inline(__always)
    mutating func extend(by added: Int) -> UnsafeMutablePointer<JSValue> {
        if storage == nil || !hasRoom(for: added) { grow(by: added) }
        let storage = storage.unsafelyUnwrapped
        let header = Self.header(storage)
        let count = Int(header.pointee.count)
        header.pointee.count = UInt32(truncatingIfNeeded: count &+ added)
        storedLength = max(storedLength, header.pointee.count)
        return storage + (1 &+ Int(header.pointee.vacant) &+ count)
    }

    @inline(__always)
    private func hasRoom(for added: Int) -> Bool {
        let header = Self.header(storage.unsafelyUnwrapped)
        return Int(header.pointee.vacant) &+ Int(header.pointee.count) &+ added
            <= Int(header.pointee.capacity)
    }

    /// Adds an element behind the last one. The array gets longer if it had no hole there.
    @inline(__always)
    mutating func append(_ value: JSValue) { extend(by: 1).initialize(to: value) }

    /// Removes and returns the last element of an array without a hole behind it, which gets shorter.
    mutating func popLast() -> JSValue? {
        assert(isComplete)
        let count = count
        guard count > 0 else { return nil }
        let value = (first + (count - 1)).move()
        setCount(count - 1)
        return value
    }

    /// Removes and returns the first element of an array that is complete and not empty. The array
    /// gets shorter.
    mutating func removeFirst() -> JSValue {
        assert(isComplete && !isEmpty)
        let value = first.move()
        let count = count
        Self.header(storage.unsafelyUnwrapped).pointee.vacant += 1
        setCount(count - 1)
        return value
    }

    /// Notes the number of elements of an array that is complete.
    @inline(__always)
    private mutating func setCount(_ count: Int) {
        storedLength = UInt32(truncatingIfNeeded: count)
        guard let storage else { return }
        Self.header(storage).pointee.count = storedLength
        if count == 0 { Self.header(storage).pointee.vacant = 0 }
    }

    /// Removes the elements from `index` on, which leaves holes: the length stays the same.
    mutating func removeElements(from index: Int) {
        let count = count
        guard index < count, let storage else { return }
        let removed = first + index
        Self.header(storage).pointee.count = UInt32(index)
        if index == 0 { Self.header(storage).pointee.vacant = 0 }
        Self.release(removed, count: count - index)
    }

    /// Shortens the array, together with its dense prefix.
    mutating func truncate(to newLength: Int) {
        assert(newLength <= length)
        storedLength = UInt32(newLength)
        removeElements(from: newLength)
    }

    /// Releases values in slots that no longer count as used. Releasing one can run code that uses the
    /// array, so they are all moved away first.
    private static func release(_ values: UnsafeMutablePointer<JSValue>, count: Int) {
        var index = 0
        while index < count, (values + index).isPlain { index += 1 }
        guard index < count else { return }
        let moved = allocate(count - index)
        (moved + 1).moveInitialize(from: values + index, count: count - index)
        free(moved, count: UInt32(count - index))
    }

    /// Moves the elements in `range` to `removed` and puts `added` slots in their place, which the caller
    /// initializes at once. The length changes with the number of elements, which takes an array that is
    /// complete. The shorter of the two sides moves where there is room.
    mutating func replace(
        _ range: Range<Int>,
        movingTo removed: UnsafeMutablePointer<JSValue>?,
        adding added: Int
    ) -> UnsafeMutablePointer<JSValue> {
        assert(range.count == added || isComplete)
        assert(range.isEmpty || removed != nil)
        let growth = added - range.count
        if !range.isEmpty, let removed {
            removed.moveInitialize(from: first + range.lowerBound, count: range.count)
        }
        if growth == 0 {
            return storage == nil ? extend(by: 0) : first + range.lowerBound
        }
        let tail = count - range.upperBound
        let newCount = count + growth
        if range.lowerBound < tail, let storage, Int(Self.header(storage).pointee.vacant) >= growth {
            let start = first
            (start - growth).moveInitialize(from: start, count: range.lowerBound)
            Self.header(storage).pointee.vacant =
                UInt32(Int(Self.header(storage).pointee.vacant) - growth)
        } else {
            if growth > 0, storage == nil || !hasRoom(for: growth) { grow(by: growth) }
            let end = first + range.upperBound
            (end + growth).moveInitialize(from: end, count: tail)
        }
        setCount(newCount)
        return first + range.lowerBound
    }

    mutating func reverse() {
        guard !isEmpty else { return }
        var low = first
        var high = low + (count - 1)
        while low < high {
            swap(&low.words.pointee, &high.words.pointee)
            low += 1
            high -= 1
        }
    }

    /// The elements in place, for code that replaces some of them and gives none another place.
    @inline(__always)
    var mutableBuffer: UnsafeMutableBufferPointer<JSValue> {
        guard storage != nil else { return UnsafeMutableBufferPointer(start: nil, count: 0) }
        return UnsafeMutableBufferPointer(start: first, count: count)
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
        values.withUnsafeBufferPointer { appendElements($0, to: array) }
    }

    func appendElements(_ values: UnsafeBufferPointer<JSValue>, to array: JSObject) -> Bool {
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
        try items.withUnsafeBufferPointer {
            try replaceElements(of: array, length: length, from: start, count: count, with: $0)
        }
    }

    func replaceElements(
        of array: JSObject,
        length: Double,
        from start: Double,
        count: Double,
        with items: UnsafeBufferPointer<JSValue>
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
        target.appendElements(of: source, from: Int(start), count: Int(count))
        return true
    }

    /// Copies `count` elements of `array` over others of its own.
    func copyElements(within array: JSObject, from start: Double, to target: Double, count: Double) throws
        -> Bool
    {
        guard count > 0, array.hasDenseElements(upTo: max(start, target) + count) else { return false }
        try step(count: Int(count))
        array.copyElements(from: Int(start), to: Int(target), count: Int(count))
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
            array.addElements(next - index) { _ in value }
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
