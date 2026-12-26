/// Properties of an object that script can change, and the functions that they start with.
struct JSPropertyGuard {
    private struct Entry {
        let key: JSPropertyKey
        let isAccessor: Bool
        let function: JSObject
        var slot: UInt32 = 0
    }

    private let holder: JSObject
    private var entries: [Entry] = []
    /// The shape of the holder for which the slots are right.
    private var shapeID: UInt32 = 0

    /// Guards properties of `holder` as they are now.
    init(_ holder: JSObject, _ keys: [JSPropertyKey]) {
        self.holder = holder
        for key in keys {
            switch holder.ownProperty(key)?.slot {
            case .data(.object(let function)):
                entries.append(Entry(key: key, isAccessor: false, function: function))
            case .accessor(let getter?, _):
                entries.append(Entry(key: key, isAccessor: true, function: getter))
            default: preconditionFailure("the realm lacks a function")
            }
        }
    }

    /// Whether the first `count` properties, or all of them, still have their functions.
    @inline(__always)
    mutating func holds(_ count: Int = .max) -> Bool {
        if holder.shapeID != shapeID || shapeID == 0 {
            guard findSlots() else { return false }
        }
        return entries.withUnsafeBufferPointer { entries in
            for index in 0..<min(count, entries.count) {
                let value = holder.cachedStorage(at: entries[index].slot)
                guard value.isObject,
                    value.knownObject.toOpaque()
                        == Unmanaged.passUnretained(entries[index].function).toOpaque()
                else { return false }
            }
            return true
        }
    }

    /// False if a property is gone, or changed between data and accessor.
    @inline(never)
    private mutating func findSlots() -> Bool {
        shapeID = 0
        for index in entries.indices {
            guard let property = holder.exposedProperty(JSShapeKey(entries[index].key)),
                entries[index].isAccessor
                    ? property.attributes.contains(.accessor) : property.attributes.isData
            else { return false }
            entries[index].slot = property.slot
        }
        guard let shapeID = holder.observedShapeID(absence: false) else {
            // The slots are right, but a cache must not remember them.
            return holder.shape.isDictionary
        }
        self.shapeID = shapeID
        return true
    }
}

/// What the iteration of a string needs to know: whether a script has changed how it works.
final class JSStringIteration {
    private var method: JSPropertyGuard?
    private var next: JSPropertyGuard?
    /// `%StringIteratorPrototype%`.
    private(set) var prototype: JSObject?

    /// Notes the functions of a realm before any script runs.
    func install(_ strings: JSObject, _ prototype: JSObject) {
        self.prototype = prototype
        method = JSPropertyGuard(strings, [.symbol(JSWellKnownSymbols.shared.iterator)])
        next = JSPropertyGuard(prototype, ["next"])
    }

    /// Lets go of everything that the realm owns.
    func release() {
        prototype = nil
        method = nil
        next = nil
    }

    /// Whether the characters of a string are what iterating it gives.
    var isIntact: Bool { (method?.holds() ?? false) && (next?.holds() ?? false) }
}

/// Some objects, each of which is the prototype of the one before, and a property that none of them has.
struct JSAbsenceGuard {
    private let holders: [JSObject]
    private let key: JSPropertyKey
    /// The shapes for which none of them has it.
    private var shapes: [UInt32]

    /// The last object must have no prototype.
    init(_ holders: [JSObject], _ key: JSPropertyKey) {
        self.holders = holders
        self.key = key
        shapes = Array(repeating: 0, count: holders.count)
    }

    /// Whether the objects still have each other for prototypes and none of them has the property.
    @inline(__always)
    mutating func holds() -> Bool {
        for index in holders.indices {
            guard holders[index].prototype === (index + 1 < holders.count ? holders[index + 1] : nil) else {
                return false
            }
            if holders[index].shapeID != shapes[index] || shapes[index] == 0 {
                guard lacksKey(index) else { return false }
            }
        }
        return true
    }

    @inline(never)
    private mutating func lacksKey(_ index: Int) -> Bool {
        let holder = holders[index]
        guard !holder.isProxy, holder.ownProperty(key) == nil else { return false }
        shapes[index] = holder.observedShapeID(absence: true) ?? 0
        return true
    }
}
