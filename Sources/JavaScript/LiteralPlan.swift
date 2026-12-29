/// The shape of the objects that one literal in the source creates.
///
/// Only a literal that does nothing but add plain properties under different fixed names has a plan. An
/// object can then be created with all of its values at once.
struct JSLiteralPlan {
    private let keys: [JSString]
    /// Alive while `generation` is still that of the shape table, which is a number that no other table
    /// has.
    private var shape: Unmanaged<JSShape>?
    private var generation: UInt32 = 0

    /// Cached shape ID from the most recent instantiation (valid while the shape table generation matches).
    var cachedShapeID: UInt32? {
        guard generation != 0, let shape else { return nil }
        return shape._withUnsafeGuaranteedRef { $0.id }
    }

    /// Property names of this object literal plan in slot order.
    var propertyKeys: [JSString] { keys }

    /// Nil if the literal needs its properties defined one by one.
    init?(_ properties: [JSPropertyNode]) {
        guard properties.count <= JSShapeTable.maximumSharedProperties else { return nil }
        var keys: [JSString] = []
        var seen = Set<JSString>()
        for property in properties {
            guard property.kind == .value, case .fixed(let name) = property.key, seen.insert(name).inserted,
                JSObject.arrayIndex(name) == nil
            else { return nil }
            keys.append(name)
        }
        self.keys = keys
    }

    /// The shape with a slot for each key, in the order of the keys. Nil if the table refuses one.
    @inline(__always)
    mutating func shape(in shapes: JSShapeTable) -> JSShape? {
        if let shape, generation == shapes.generation.pointee { return shape.takeUnretainedValue() }
        return makeShape(in: shapes)
    }

    @inline(never)
    private mutating func makeShape(in shapes: JSShapeTable) -> JSShape? {
        var next = shapes.root(.ordinary)
        for key in keys {
            guard let child = shapes.child(of: next, .add(.string(key), .plain)) else { return nil }
            next = child
        }
        // Making the shapes can free others, so the number is read afterwards. At 0 nothing is kept.
        generation = shapes.generation.pointee
        shape = generation == 0 ? nil : .passUnretained(next)
        return next
    }

    /// Adds the values one by one to an object that has stored nothing, and moves them out of `values`.
    func define(_ values: UnsafeMutablePointer<JSValue>, on object: JSObject) {
        object.reserveSlots(keys.count)
        for (index, key) in keys.enumerated() { object.appendData(key, (values + index).move()) }
    }
}
