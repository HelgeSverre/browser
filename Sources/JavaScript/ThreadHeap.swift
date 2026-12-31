import Foundation

/// A fixed-cap, non-ARC LIFO pool backed by raw `Unmanaged` storage so push/pop avoid Swift Array
/// copy-on-write checks, bridging checks, and per-element retain/release traffic.
struct RawObjectPool<Value: AnyObject>: ~Copyable {
    private var entries: UnsafeMutablePointer<Unmanaged<Value>>?
    private var capacity = 0
    private(set) var count = 0
    private let maxCount: Int

    init(maxCount: Int) {
        self.maxCount = maxCount
    }

    deinit {
        guard let entries else { return }
        for index in 0..<count {
            (entries + index).pointee.release()
        }
        entries.deallocate()
    }

    @inline(__always)
    var isFull: Bool { count >= maxCount }

    @inline(__always)
    mutating func pop() -> Value? {
        popUnmanaged()?.takeRetainedValue()
    }

    @inline(__always)
    mutating func popUnmanaged() -> Unmanaged<Value>? {
        guard count > 0 else { return nil }
        count &-= 1
        return (entries.unsafelyUnwrapped + count).pointee
    }

    @inline(__always)
    mutating func push(_ value: consuming Value) {
        pushUnmanaged(.passRetained(value))
    }

    @inline(__always)
    mutating func pushUnmanaged(_ value: Unmanaged<Value>) {
        guard count < maxCount else { return value.release() }
        if count == capacity { grow() }
        (entries.unsafelyUnwrapped + count).initialize(to: value)
        count &+= 1
    }

    @inline(never)
    private mutating func grow() {
        let newCapacity = min(maxCount, max(64, capacity * 2))
        let buffer = UnsafeMutablePointer<Unmanaged<Value>>.allocate(capacity: newCapacity)
        if let entries {
            buffer.moveInitialize(from: entries, count: count)
            entries.deallocate()
        }
        entries = buffer
        capacity = newCapacity
    }

    mutating func clear() {
        guard let taken = entries else { return }
        let takenCount = count
        entries = nil
        capacity = 0
        count = 0
        for index in 0..<takenCount {
            (taken + index).pointee.release()
        }
        taken.deallocate()
    }
}

/// Releases a graph of script objects without one native stack frame per link.
///
/// Swift destroys a stored property by releasing its contents, so dropping the head of a chain
/// such as `{next: {next: …}}` nests one `deinit` inside another for every link and exhausts the
/// stack of the thread that drops it. An object or a scope that is destroyed instead passes on every
/// value that dies with it and can hold others. The first one destroyed on a thread releases the
/// values that were passed on, and whatever is destroyed meanwhile only passes on more of them, so
/// the depth stays constant. Other values are released in place.
final class JSThreadHeap {
    /// Each holds one reference, the last one unless another thread interferes.
    private var objects = ContiguousArray<Unmanaged<JSObject>>()
    private var symbols = ContiguousArray<Unmanaged<JSSymbol>>()
    private var scopes = ContiguousArray<Unmanaged<JSScope>>()
    /// Records move whole. They release their contents at the depth of the loop that releases them.
    private var targets: [JSFunction.Target] = []
    private var extras: [JSObjectExtra] = []
    private var builtins: [JSObject.BuiltinSlots] = []
    private var scopePool = RawObjectPool<JSScope>(maxCount: 4096)
    private var weakKeyBatches: [ContiguousArray<Unmanaged<JSObject>>] = []
    private var freeElementBuffers: [(capacity: Int, pointer: UnsafeMutablePointer<JSValue>)] = []
    private var isDraining = false
    private var hasDiscarded = false

    /// Caps for thread-local weak-key batching and large dense element buffer reuse.
    static let maxCachedElementCapacity = 1024
    private static let maxCachedElementBuffers = 8
    private static let maxCachedWeakKeyBatches = 4

    /// The entries that the queues keep room for between two uses.
    private static let keptCapacity = 256

    /// Each thread owns one heap. An object can be destroyed on whichever thread drops its last
    /// reference, and a heap is never shared.
    private static let key: pthread_key_t? = {
        var key = pthread_key_t()
        let status = pthread_key_create(&key) { Unmanaged<JSThreadHeap>.fromOpaque($0).release() }
        return status == 0 ? key : nil
    }()

    /// The heap of this thread, which keeps it until the thread ends.
    static var current: JSThreadHeap {
        guard let key else { return fallback }
        if let raw = pthread_getspecific(key) {
            return Unmanaged<JSThreadHeap>.fromOpaque(raw).takeUnretainedValue()
        }
        let heap = JSThreadHeap()
        let retained = Unmanaged.passRetained(heap)
        guard pthread_setspecific(key, retained.toOpaque()) == 0 else {
            retained.release()
            return fallback
        }
        return heap
    }

    // A process can exhaust its pthread keys. Do not read an uninitialized
    // key or fall back to recursive destruction when that happens.
    private static var fallback: JSThreadHeap {
        let dictionary = Thread.current.threadDictionary
        let name = "JavaScript.JSThreadHeap"
        if let existing = dictionary[name] as? JSThreadHeap { return existing }
        let heap = JSThreadHeap()
        dictionary[name] = heap
        return heap
    }

    /// The same heap without a reference count, for access to its free slots.
    @inline(__always)
    static var unretained: Unmanaged<JSThreadHeap> {
        if let key, let raw = pthread_getspecific(key) { return .fromOpaque(raw) }
        return .passUnretained(current)
    }

    // MARK: Free slots

    /// Slot buffers without values. The first word of each points to the next one.
    private struct FreeSlots {
        /// Script often drops thousands of objects together and then creates as many. More buffers than
        /// this go back to the system, so that a large graph does not pin its memory.
        static var maximumCount: Int { 4096 }

        var first: UnsafeMutableRawPointer?
        var count = 0
    }
    /// By size class. Raw memory, so that no access is checked at run time.
    private let freeSlots: UnsafeMutablePointer<FreeSlots> = {
        let count = Int(JSSlotBuffer.largestKeptClass) + 1
        let lists = UnsafeMutablePointer<FreeSlots>.allocate(capacity: count)
        lists.initialize(repeating: FreeSlots(), count: count)
        return lists
    }()

    deinit {
        for sizeClass in 1...JSSlotBuffer.largestKeptClass {
            while let slots = take(sizeClass) { Darwin.free(slots) }
        }
        for entry in freeElementBuffers { Darwin.free(entry.pointer) }
        freeSlots.deallocate()
    }

    @inline(__always)
    func takeWeakKeyBatch() -> ContiguousArray<Unmanaged<JSObject>> {
        weakKeyBatches.popLast() ?? []
    }

    @inline(__always)
    func returnWeakKeyBatch(_ batch: consuming ContiguousArray<Unmanaged<JSObject>>) {
        guard weakKeyBatches.count < Self.maxCachedWeakKeyBatches else { return }
        batch.removeAll(keepingCapacity: true)
        weakKeyBatches.append(batch)
    }

    @inline(__always)
    func takeElementBuffer(capacity: Int) -> UnsafeMutablePointer<JSValue>? {
        guard capacity <= Self.maxCachedElementCapacity, !freeElementBuffers.isEmpty else { return nil }
        for index in stride(from: freeElementBuffers.count - 1, through: 0, by: -1)
        where freeElementBuffers[index].capacity == capacity {
            return freeElementBuffers.remove(at: index).pointer
        }
        return nil
    }

    @inline(__always)
    func keepElementBuffer(_ pointer: UnsafeMutablePointer<JSValue>, capacity: Int) -> Bool {
        guard capacity > 0, capacity <= Self.maxCachedElementCapacity,
            freeElementBuffers.count < Self.maxCachedElementBuffers
        else { return false }
        freeElementBuffers.append((capacity, pointer))
        return true
    }

    /// A buffer without values, or nil if there is none to use again.
    @inline(__always)
    static func takeSlots(_ sizeClass: UInt8) -> UnsafeMutablePointer<JSValue>? {
        unretained._withUnsafeGuaranteedRef { $0.take(sizeClass) }
    }

    /// Keeps a buffer without values for `takeSlots`. Returns false if there are enough of them.
    @inline(__always)
    static func keepSlots(_ slots: UnsafeMutablePointer<JSValue>, _ sizeClass: UInt8) -> Bool {
        unretained._withUnsafeGuaranteedRef { $0.keep(slots, sizeClass) }
    }

    @inline(__always)
    func keepSlots(_ slots: UnsafeMutablePointer<JSValue>, _ sizeClass: UInt8) -> Bool {
        keep(slots, sizeClass)
    }

    /// A recycled, empty `JSScope`, or nil if the pool is empty.
    @inline(__always)
    static func takeScope() -> JSScope? {
        unretained._withUnsafeGuaranteedRef { $0.scopePool.pop() }
    }

    @inline(__always)
    static func takeScopeUnmanaged() -> Unmanaged<JSScope>? {
        unretained._withUnsafeGuaranteedRef { $0.scopePool.popUnmanaged() }
    }

    /// Resets and keeps a uniquely referenced `JSScope` for reuse instead of freeing it.
    @inline(__always)
    static func keepScope(_ scope: consuming JSScope) {
        keepScopeUnmanaged(.passRetained(scope))
    }

    /// Zero-ARC version taking ownership of `scope` directly.
    @inline(__always)
    static func keepScopeUnmanaged(_ scope: Unmanaged<JSScope>) {
        unretained._withUnsafeGuaranteedRef { heap in
            heap.keepScopeUnmanagedNoDrain(scope)
            heap.drainIfNeeded()
        }
    }

    /// Resets and pools `scope` on `self` without a TLS lookup or draining `self`; callers in a
    /// batch sweep call `drainIfNeeded()` once after the loop.
    @inline(__always)
    func keepScopeUnmanagedNoDrain(_ scope: Unmanaged<JSScope>) {
        guard !scopePool.isFull else { return scope.release() }
        let (depth, parent) = scope._withUnsafeGuaranteedRef { ($0.depth, $0.resetForPool(self)) }
        if let parent {
            // Shallow scope chains cannot overflow the native stack, so skip the uniqueness check.
            if depth > 64 && parent.isOnlyReference {
                discard(parent)
            } else {
                parent.release()
            }
        }
        if !scopePool.isFull {
            scopePool.pushUnmanaged(scope)
        } else {
            scope.release()
        }
    }

    @inline(__always)
    private func take(_ sizeClass: UInt8) -> UnsafeMutablePointer<JSValue>? {
        let list = freeSlots + Int(sizeClass)
        guard let first = list.pointee.first else { return nil }
        list.pointee.first = first.load(as: UnsafeMutableRawPointer?.self)
        list.pointee.count &-= 1
        return first.assumingMemoryBound(to: JSValue.self)
    }

    @inline(__always)
    private func keep(_ slots: UnsafeMutablePointer<JSValue>, _ sizeClass: UInt8) -> Bool {
        let list = freeSlots + Int(sizeClass)
        guard list.pointee.count < FreeSlots.maximumCount else { return false }
        let raw = UnsafeMutableRawPointer(slots)
        raw.storeBytes(of: list.pointee.first, as: UnsafeMutableRawPointer?.self)
        list.pointee.first = raw
        list.pointee.count &+= 1
        return true
    }

    // MARK: Passing on

    /// Releases an object now or in `drain`. The caller gives up its reference.
    func discard(_ object: Unmanaged<JSObject>) {
        if object.isOnlyReference {
            objects.append(object)
            hasDiscarded = true
        } else {
            object.release()
        }
    }

    func discard(_ symbol: Unmanaged<JSSymbol>) {
        if symbol.isOnlyReference {
            symbols.append(symbol)
            hasDiscarded = true
        } else {
            symbol.release()
        }
    }

    func discard(_ scope: Unmanaged<JSScope>) {
        if scope.isOnlyReference {
            scopes.append(scope)
            hasDiscarded = true
        } else {
            scope.release()
        }
    }

    func discard(_ target: consuming JSFunction.Target) {
        targets.append(target)
        hasDiscarded = true
    }

    func discard(_ extra: consuming JSObjectExtra) {
        extras.append(extra)
        hasDiscarded = true
    }

    func discard(_ builtin: consuming JSObject.BuiltinSlots) {
        builtins.append(builtin)
        hasDiscarded = true
    }

    /// Takes an object out of a value that is about to be released, if releasing it there could nest. The
    /// value of a weak collection can itself be a key that ends another value.
    @inline(__always)
    func takeObject(from value: inout JSValue, ofWeakCollection: Bool = false) {
        // Move the owned reference out directly so passing it on costs no retain/release pair.
        if case .object = value {
            let taken = withUnsafePointer(to: &value) { $0.knownObject }
            let isDeep = taken._withUnsafeGuaranteedRef {
                !$0.isShallow || (ofWeakCollection && $0.isWeakKey)
            }
            guard isDeep else { return }
            withUnsafeMutablePointer(to: &value) { $0.setUndefined() }
            discard(taken)
        } else if ofWeakCollection, case .symbol = value {
            let taken: Unmanaged<JSSymbol>
            do {
                guard case .symbol(let symbol) = value, symbol.isWeakKey.load(ordering: .relaxed) else {
                    return
                }
                taken = .passRetained(symbol)
            }
            value = .undefined
            discard(taken)
        }
    }

    func takeObject(from reference: inout JSObject?) {
        let taken: Unmanaged<JSObject>
        do {
            guard let object = reference, !object.isShallow else { return }
            taken = .passRetained(object)
        }
        reference = nil
        discard(taken)
    }

    func takeScope(from reference: inout JSScope?) {
        guard let taken = reference.map(Unmanaged.passRetained) else { return }
        reference = nil
        discard(taken)
    }

    /// Releases values that have been taken away from where they were.
    static func release(_ values: consuming [JSValue], ofWeakCollection: Bool = false) {
        guard !values.isEmpty else { return }
        let heap = current
        for index in values.indices {
            heap.takeObject(from: &values[index], ofWeakCollection: ofWeakCollection)
        }
        heap.drain()
    }

    /// Drains queued discards only if any exist.
    @inline(__always)
    func drainIfNeeded() {
        guard hasDiscarded else { return }
        drain()
    }

    /// Releases what was passed on, unless a caller of this one does so.
    func drain() {
        guard !isDraining else { return }
        isDraining = true
        // Releasing an entry can add entries of any kind.
        while true {
            if let object = objects.popLast() {
                object.release()
            } else if let symbol = symbols.popLast() {
                symbol.release()
            } else if let scope = scopes.popLast() {
                scope.release()
            } else if targets.popLast() == nil, extras.popLast() == nil, builtins.popLast() == nil {
                break
            }
        }
        // A wide graph must not pin its queue for the lifetime of the thread.
        if objects.capacity > Self.keptCapacity { objects = [] }
        if symbols.capacity > Self.keptCapacity { symbols = [] }
        if scopes.capacity > Self.keptCapacity { scopes = [] }
        if targets.capacity > Self.keptCapacity { targets = [] }
        if extras.capacity > Self.keptCapacity { extras = [] }
        if builtins.capacity > Self.keptCapacity { builtins = [] }
        hasDiscarded = false
        isDraining = false
    }
}

extension Unmanaged {
    /// Whether nothing else keeps the instance alive. Counts no reference of its own.
    @inline(__always)
    var isOnlyReference: Bool {
        var reference = self
        return withUnsafeMutablePointer(to: &reference) { pointer in
            // Both types are one pointer to the instance.
            pointer.withMemoryRebound(to: Instance.self, capacity: 1) {
                isKnownUniquelyReferenced(&$0.pointee)
            }
        }
    }
}

extension JSObject {
    /// Whether destroying the object destroys no other script value in place. It passes on its
    /// prototype, the closure of a function that a script defines and the values of weak collections.
    @inline(__always)
    var isShallow: Bool {
        !holdsObjects && !holdsRecord && extra?.holdsNoReferences != false
            && asFunction?.isNative != true
    }

    /// Releases everything the object holds. Only its `deinit` calls this.
    @inline(__always)
    func destroyContents() {
        leaveCollection()
        if isShallow {
            assertHoldsNoObject()
            destroyStoredValues()
            clearBuiltinSlots()
            if isWeakKey { endWeakEntries(JSThreadHeap.current) }
            guard let last = takeLastOwners() else { return }
            let heap = JSThreadHeap.current
            if let prototype = last.prototype { heap.discard(prototype) }
            if let closure = last.closure { heap.discard(closure) }
            heap.drain()
        } else {
            passOnContents()
        }
    }

    /// Releases the prototype and the target of a function that a script defines, but returns those
    /// that this could destroy. Nil if there are none.
    @inline(__always)
    private func takeLastOwners() -> (prototype: Unmanaged<JSObject>?, closure: Unmanaged<JSScope>?)? {
        var prototype = takePrototype()
        if let reference = prototype,
            reference._withUnsafeGuaranteedRef({ $0.isIntrinsicPrototype }) || !reference.isOnlyReference
        {
            reference.release()
            prototype = nil
        }
        var closure = asFunction?.takeClosure()
        if let reference = closure, !reference.isOnlyReference {
            reference.release()
            closure = nil
        }
        return prototype == nil && closure == nil ? nil : (prototype, closure)
    }

    @inline(never)
    private func passOnContents() {
        let heap = JSThreadHeap.current
        if holdsObjects {
            passOnAndDestroyStoredValues(heap)
        } else {
            assertHoldsNoObject()
            destroyStoredValues()
        }
        if isWeakKey { endWeakEntries(heap) }
        if let function = asFunction {
            if function.isNative {
                if let target = function.takeTarget() { heap.discard(target) }
            } else if let closure = function.takeClosure() {
                heap.discard(closure)
            }
        }
        if let extra, !extra.holdsNoReferences { heap.discard(extra) }
        extra = nil
        if let builtinSlots { heap.discard(builtinSlots) }
        clearBuiltinSlots()
        if let prototype = takePrototype() {
            if prototype._withUnsafeGuaranteedRef({ $0.isIntrinsicPrototype }) || !prototype.isOnlyReference {
                prototype.release()
            } else {
                heap.discard(prototype)
            }
        }
        heap.drain()
    }

    /// Passes on the values that weak collections have for the object.
    private func endWeakEntries(_ heap: JSThreadHeap) {
        var values = JSWeakKeys.end(Unmanaged.passUnretained(self).toOpaque())
        guard !values.isEmpty else { return }
        for index in values.indices { heap.takeObject(from: &values[index], ofWeakCollection: true) }
        heap.drain()
    }

    func assertHoldsNoObject() {
        assert(
            {
                var found = false
                forEachStoredValue { if case .object = $0 { found = true } }
                return !found
            }(),
            "the object does not know that it holds another one"
        )
    }
}

extension JSScope {
    /// Releases every reference the record holds. Only its `deinit` calls this.
    func destroyContents() {
        let isDeep = holdsValue { !$0.isShallow }
        var parent = takeParent()
        if let reference = parent, !reference.isOnlyReference {
            reference.release()
            parent = nil
        }
        // Otherwise the fields release what is left in place.
        guard isDeep || parent != nil else { return }
        let heap = JSThreadHeap.current
        if isDeep { takeReferences(heap) }
        if let parent { heap.discard(parent) }
        heap.drain()
    }
}
