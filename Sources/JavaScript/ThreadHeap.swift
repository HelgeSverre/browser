import Foundation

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
    private var scopes = ContiguousArray<Unmanaged<JSScope>>()
    /// Records move whole. They release their contents at the depth of the loop that releases them.
    private var targets: [JSFunction.Target] = []
    private var extras: [JSObjectExtra] = []
    private var builtins: [JSObject.BuiltinSlots] = []
    private var isDraining = false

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
    private static var unretained: Unmanaged<JSThreadHeap> {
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
            while let slots = take(sizeClass) { slots.deallocate() }
        }
        freeSlots.deallocate()
        for count in 0...JSDenseElements.largestKeptCount {
            while takeElements(count) != nil {}
            freeElements[count].arrays.deallocate()
        }
        freeElements.deallocate()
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
    private func take(_ sizeClass: UInt8) -> UnsafeMutablePointer<JSValue>? {
        let list = freeSlots + Int(sizeClass)
        guard let first = list.pointee.first else { return nil }
        list.pointee.first = first.load(as: UnsafeMutableRawPointer?.self)
        list.pointee.count -= 1
        return first.assumingMemoryBound(to: JSValue.self)
    }

    @inline(__always)
    private func keep(_ slots: UnsafeMutablePointer<JSValue>, _ sizeClass: UInt8) -> Bool {
        let list = freeSlots + Int(sizeClass)
        guard list.pointee.count < FreeSlots.maximumCount else { return false }
        let raw = UnsafeMutableRawPointer(slots)
        raw.storeBytes(of: list.pointee.first, as: UnsafeMutableRawPointer?.self)
        list.pointee.first = raw
        list.pointee.count += 1
        return true
    }

    // MARK: Free elements

    /// Storage of short arrays whose elements all are `undefined`.
    private struct FreeElements {
        static var maximumCount: Int { 256 }

        let arrays = UnsafeMutablePointer<[JSValue]>.allocate(capacity: maximumCount)
        var count = 0
        /// The number of arrays worth keeping. It grows each time one is missed, so that nothing is kept
        /// for a script that does not use them again.
        var wanted = 0
    }
    /// By the number of elements.
    private let freeElements: UnsafeMutablePointer<FreeElements> = {
        let count = JSDenseElements.largestKeptCount + 1
        let lists = UnsafeMutablePointer<FreeElements>.allocate(capacity: count)
        for index in 0..<count { (lists + index).initialize(to: FreeElements()) }
        return lists
    }()

    /// An array of `count` times `undefined` that nothing else refers to, or nil if there is none to use
    /// again.
    @inline(__always)
    static func takeElements(_ count: Int) -> [JSValue]? {
        unretained._withUnsafeGuaranteedRef { $0.takeElements(count) }
    }

    /// Takes the storage of a short array for `takeElements` if that wants more, and releases the elements.
    @inline(__always)
    static func keepElements(_ values: inout [JSValue]) {
        let list = unretained._withUnsafeGuaranteedRef { $0.freeElements } + values.count
        guard list.pointee.count < list.pointee.wanted else { return }
        keepElements(&values, in: list)
    }

    private static func keepElements(_ values: inout [JSValue], in list: UnsafeMutablePointer<FreeElements>) {
        values.withUnsafeMutableBufferPointer { for index in $0.indices { $0[index] = .undefined } }
        // Releasing the elements can have kept others.
        guard list.pointee.count < list.pointee.wanted else { return }
        let kept = list.pointee.arrays + list.pointee.count
        kept.initialize(to: [])
        swap(&kept.pointee, &values)
        list.pointee.count += 1
    }

    @inline(__always)
    private func takeElements(_ count: Int) -> [JSValue]? {
        let list = freeElements + count
        guard list.pointee.count > 0 else {
            list.pointee.wanted = min(list.pointee.wanted * 2 + 1, FreeElements.maximumCount)
            return nil
        }
        list.pointee.count -= 1
        return (list.pointee.arrays + list.pointee.count).move()
    }

    // MARK: Passing on

    /// Releases an object now or in `drain`. The caller gives up its reference.
    func discard(_ object: Unmanaged<JSObject>) {
        if object.isOnlyReference { objects.append(object) } else { object.release() }
    }

    func discard(_ scope: Unmanaged<JSScope>) {
        if scope.isOnlyReference { scopes.append(scope) } else { scope.release() }
    }

    func discard(_ target: consuming JSFunction.Target) { targets.append(target) }

    func discard(_ extra: consuming JSObjectExtra) { extras.append(extra) }

    func discard(_ builtin: consuming JSObject.BuiltinSlots) { builtins.append(builtin) }

    /// Takes an object out of a value that is about to be released, if releasing it there could nest.
    @inline(__always)
    func takeObject(from value: inout JSValue) {
        let taken: Unmanaged<JSObject>
        // The binding holds a reference of its own, which has to be gone when the others are counted.
        do {
            guard case .object(let object) = value, !object.isShallow else { return }
            taken = .passRetained(object)
        }
        value = .undefined
        discard(taken)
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

    /// Releases what was passed on, unless a caller of this one does so.
    func drain() {
        guard !isDraining else { return }
        isDraining = true
        // Releasing an entry can add entries of any kind.
        while true {
            if let object = objects.popLast() {
                object.release()
            } else if let scope = scopes.popLast() {
                scope.release()
            } else if targets.popLast() == nil, extras.popLast() == nil, builtins.popLast() == nil {
                break
            }
        }
        // A wide graph must not pin its queue for the lifetime of the thread.
        if objects.capacity > Self.keptCapacity { objects = [] }
        if scopes.capacity > Self.keptCapacity { scopes = [] }
        if targets.capacity > Self.keptCapacity { targets = [] }
        if extras.capacity > Self.keptCapacity { extras = [] }
        if builtins.capacity > Self.keptCapacity { builtins = [] }
        isDraining = false
    }
}

extension Unmanaged {
    /// Whether nothing else keeps the instance alive. Counts no reference of its own.
    @inline(__always)
    fileprivate var isOnlyReference: Bool {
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
    /// prototype and the closure of a function that a script defines.
    @inline(__always)
    fileprivate var isShallow: Bool {
        !holdsObjects && builtinSlots == nil && extra?.holdsNoReferences != false
            && asFunction?.isNative != true
    }

    /// Releases everything the object holds. Only its `deinit` calls this.
    @inline(__always)
    func destroyContents() {
        if isShallow {
            assertHoldsNoObject()
            destroyStoredValues()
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
            forEachStoredValue { heap.takeObject(from: &$0) }
        } else {
            assertHoldsNoObject()
        }
        destroyStoredValues()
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
        if let prototype = takePrototype() { heap.discard(prototype) }
        heap.drain()
    }

    private func assertHoldsNoObject() {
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
