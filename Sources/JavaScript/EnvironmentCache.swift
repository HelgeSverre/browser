/// Where the uses of one name in one place of the source found its binding.
///
/// The distance and slot belong to the layout of the record that the search starts from, as
/// `JSIdentifier` has them for evaluated code. A record that compiled code created keeps each
/// name in one slot, which is read directly. In any other record the slot's name is
/// checked on every use.
///
/// The compiler knows where the names of the function's own records are, and fills the cache for them.
/// The cache is plain memory and holds nothing alive. Layouts are only compared.
struct JSEnvironmentCache {
    /// Empty for a name that is too long or not ASCII. Every use looks it up in the general way, except
    /// for reads of a property of the global object.
    let name: PackedASCII
    /// The starting layout from which the name is in a record with fixed slots.
    fileprivate(set) var fixedStart: UnsafeMutableRawPointer?
    fileprivate var startLayout: UnsafeMutableRawPointer?
    fileprivate(set) var targetLayout: UnsafeMutableRawPointer?
    /// The starting layout from which the name is known to need the general lookup.
    fileprivate var generalLayout: UnsafeMutableRawPointer?
    fileprivate var epoch: UInt64 = 0
    fileprivate var generalEpoch: UInt64 = 0
    fileprivate(set) var distance: Int32 = 0
    fileprivate(set) var slot: Int32 = -1
    /// Where the global object has the property, if the general lookup reaches it.
    fileprivate var globalPlace = JSRememberedSlot()
    /// Where the global object has the property as writable data, for an assignment.
    fileprivate var globalWritePlace = JSRememberedSlot()
    fileprivate var isGlobal = false
    /// The starting layout from which the name is an import. A layout below a module belongs to that
    /// module alone.
    fileprivate var importLayout: UnsafeMutableRawPointer?
    /// The record of the module that has the variable, which the importing one holds, and the slot there.
    fileprivate var importedRecord: UnsafeMutableRawPointer?
    fileprivate var importedSlot: Int32 = 0
    /// The payload of the private name for which the places below apply, if the name is one. The shapes
    /// of these places hold the private name, so its address belongs to no other.
    fileprivate var privateName = UInt64.max

    init(_ name: PackedASCII?) { self.name = name ?? PackedASCII() }

    /// The cache of a name in a slot of `target`, whose records are always `distance` links above those of
    /// `start`.
    init(_ name: PackedASCII, from start: JSLayoutToken, to target: JSLayoutToken, distance: Int, slot: Int) {
        self.name = name
        fixedStart = Unmanaged.passUnretained(start).toOpaque()
        targetLayout = Unmanaged.passUnretained(target).toOpaque()
        self.distance = Int32(distance)
        self.slot = Int32(slot)
    }

    /// Compile-time-verified byte offsets for JIT fixed-binding and global-slot cache checks.
    static var jitLayoutOffsets:
        (
            fixedStart: Int,
            targetLayout: Int,
            generalLayout: Int,
            generalEpoch: Int,
            distance: Int,
            slot: Int,
            globalPlaceShape: Int,
            globalPlaceSlot: Int,
            globalWritePlaceShape: Int,
            globalWritePlaceSlot: Int,
            isGlobal: Int,
            privateName: Int
        )
    {
        let globalPlace = MemoryLayout<JSEnvironmentCache>.offset(of: \.globalPlace)!
        let globalWritePlace = MemoryLayout<JSEnvironmentCache>.offset(of: \.globalWritePlace)!
        let slotShape = MemoryLayout<JSRememberedSlot>.offset(of: \.shape)!
        let slotIndex = MemoryLayout<JSRememberedSlot>.offset(of: \.slot)!
        return (
            fixedStart: MemoryLayout<JSEnvironmentCache>.offset(of: \.fixedStart)!,
            targetLayout: MemoryLayout<JSEnvironmentCache>.offset(of: \.targetLayout)!,
            generalLayout: MemoryLayout<JSEnvironmentCache>.offset(of: \.generalLayout)!,
            generalEpoch: MemoryLayout<JSEnvironmentCache>.offset(of: \.generalEpoch)!,
            distance: MemoryLayout<JSEnvironmentCache>.offset(of: \.distance)!,
            slot: MemoryLayout<JSEnvironmentCache>.offset(of: \.slot)!,
            globalPlaceShape: globalPlace + slotShape,
            globalPlaceSlot: globalPlace + slotIndex,
            globalWritePlaceShape: globalWritePlace + slotShape,
            globalWritePlaceSlot: globalWritePlace + slotIndex,
            isGlobal: MemoryLayout<JSEnvironmentCache>.offset(of: \.isGlobal)!,
            privateName: MemoryLayout<JSEnvironmentCache>.offset(of: \.privateName)!
        )
    }
}

/// What the instructions of one function that use a name from one record share.
struct JSEnvironmentSite {
    /// The first field, so that a pointer to the site is one to the cache.
    var cache: JSEnvironmentCache
    let identifier: JSIdentifier
}

extension UnsafeMutablePointer<JSEnvironmentCache> {
    /// The initialized binding of the name, or nil when the general lookup has to decide. `scope` is
    /// the current record, from `JSScope.reference`.
    @inline(__always)
    func binding(from scope: UnsafeMutableRawPointer, _ interpreter: JSInterpreter)
        -> UnsafeMutablePointer<JSScope.Binding>?
    {
        if let fixedStart = pointee.fixedStart,
            let binding = JSScope.fixedBinding(
                from: scope,
                startLayout: fixedStart,
                distance: Int(pointee.distance),
                targetLayout: pointee.targetLayout.unsafelyUnwrapped,
                slot: Int(pointee.slot)
            ), binding.pointee.initialized
        {
            assert(isInFixedSlot(binding, from: scope))
            return binding
        }
        return checkedBinding(from: scope, interpreter)
    }

    /// The variable that an import stands for, if it is known and has a value, after `binding` has returned
    /// nil. It is only for reading, because an import cannot be assigned.
    @inline(__always)
    func importedBinding(from scope: UnsafeMutableRawPointer) -> UnsafeMutablePointer<JSScope.Binding>? {
        guard let layout = pointee.importLayout, JSScope.layoutID(of: scope) == layout,
            let record = pointee.importedRecord
        else { return nil }
        return Unmanaged<JSScope>.fromOpaque(record)._withUnsafeGuaranteedRef {
            guard $0.hasFixedLayout else { return nil }
            let binding = $0.bindings.fixedBinding(at: Int(pointee.importedSlot))
            return binding.pointee.isReadable ? binding : nil
        }
    }

    /// Storage of the live value of a cached import binding, for `JSInterpreter.execute`.
    @_transparent
    func importedStorage(from scope: UnsafeMutableRawPointer) -> UnsafePointer<JSValue>? {
        importedBinding(from: scope).map { UnsafePointer($0.valueStorage) }
    }

    private func rememberImport(from start: JSScope, in module: JSScope, named localName: String) {
        guard var target = module.importedBinding(named: localName) else { return }
        // An imported name can be exported again under another one.
        while let next = target.scope.importedBinding(named: target.name) { target = next }
        let record = target.scope
        guard record.hasFixedLayout,
            let slot = record.bindings.slotIndex(for: JSString(target.name), packed: target.name.packedASCII),
            let known = Int32(exactly: slot)
        else { return }
        pointee.importLayout = start.layoutID
        pointee.importedRecord = Unmanaged.passUnretained(record).toOpaque()
        pointee.importedSlot = known
    }

    /// Whether the cached slot of the cached record holds this name at `binding`.
    private func isInFixedSlot(
        _ binding: UnsafeMutablePointer<JSScope.Binding>,
        from scope: UnsafeMutableRawPointer
    ) -> Bool {
        var record = JSScope.record(of: scope)
        for _ in 0..<pointee.distance {
            guard let parent = record.parent else { return false }
            record = parent
        }
        return record.bindings.readableBinding(at: Int(pointee.slot), expecting: pointee.name) == binding
    }

    /// The binding of a record whose slots are not fixed, or that has to be resolved.
    private func checkedBinding(from scope: UnsafeMutableRawPointer, _ interpreter: JSInterpreter)
        -> UnsafeMutablePointer<JSScope.Binding>?
    {
        if let layout = pointee.importLayout, JSScope.layoutID(of: scope) == layout { return nil }
        var current = Unmanaged<JSScope>.fromOpaque(scope)
        guard let startLayout = pointee.startLayout, pointee.epoch == interpreter.bindingEpoch,
            current._withUnsafeGuaranteedRef({ $0.layoutID }) == startLayout
        else {
            if let generalLayout = pointee.generalLayout,
                pointee.generalEpoch == interpreter.bindingEpoch,
                current._withUnsafeGuaranteedRef({ $0.layoutID }) == generalLayout
            {
                return nil
            }
            return resolve(from: scope, interpreter)
        }
        var remaining = pointee.distance
        while remaining > 0 {
            guard let parent = current._withUnsafeGuaranteedRef({ $0.parentRaw }) else {
                return resolve(from: scope, interpreter)
            }
            current = Unmanaged<JSScope>.fromOpaque(parent)
            remaining -= 1
        }
        return current._withUnsafeGuaranteedRef { record in
            guard record.layoutID == pointee.targetLayout,
                let binding = record.bindings.readableBinding(
                    at: Int(pointee.slot),
                    expecting: pointee.name
                )
            else { return resolve(from: scope, interpreter) }
            return binding
        }
    }

    /// The shape and slot that the global object had for the name, after `binding` has returned nil or
    /// would. Nil unless the lookup from a record of this layout ends at the global object.
    @_transparent
    func globalPlace(from scope: UnsafeMutableRawPointer, epoch: UInt64) -> JSRememberedSlot? {
        guard pointee.isGlobal, let generalLayout = pointee.generalLayout, pointee.generalEpoch == epoch,
            JSScope.layoutID(of: scope) == generalLayout
        else { return nil }
        return pointee.globalPlace
    }

    /// The shape and slot at which the global object had the name as writable data, under the conditions
    /// of `globalPlace`.
    @_transparent
    func globalWritePlace(from scope: UnsafeMutableRawPointer, epoch: UInt64) -> JSRememberedSlot? {
        guard pointee.isGlobal, let generalLayout = pointee.generalLayout, pointee.generalEpoch == epoch,
            JSScope.layoutID(of: scope) == generalLayout
        else { return nil }
        return pointee.globalWritePlace
    }

    /// Assigns the own writable data property of the global object that the name refers to, after
    /// `binding` has returned nil. Returns false, with nothing done, when the general assignment has to
    /// decide.
    @inline(__always)
    func storeGlobal(_ value: JSValue, from scope: UnsafeMutableRawPointer, _ interpreter: JSInterpreter)
        -> Bool
    {
        guard pointee.name.length > 0,
            let place = globalWritePlace(from: scope, epoch: interpreter.bindingEpoch)
        else { return false }
        let object = interpreter.globalObject
        let name = JSString.unpackPackedASCII(pointee.name)
        if object.shapeID == place.shape {
            object.replaceCachedData(at: place.slot, of: name, value)
            return true
        }
        guard let located = interpreter.locateWritableData(object, name, pointee.name) else { return false }
        pointee.globalWritePlace = located
        object.replaceCachedData(at: located.slot, of: name, value)
        return true
    }

    // For a private name the places are those of its element on the object that had it last. No private
    // name is a property of the global object.

    /// Where objects of one shape have the data that belongs to the private name in `binding`. It matches
    /// no object if other names were in the record before.
    @_transparent
    func privatePlace(_ binding: UnsafeMutablePointer<JSScope.Binding>) -> JSRememberedSlot {
        guard binding.privateName == pointee.privateName else { return JSRememberedSlot() }
        return pointee.globalPlace
    }

    /// The same for a private field, which an assignment can change.
    @_transparent
    func privateFieldPlace(_ binding: UnsafeMutablePointer<JSScope.Binding>) -> JSRememberedSlot {
        guard binding.privateName == pointee.privateName else { return JSRememberedSlot() }
        return pointee.globalWritePlace
    }

    /// Remembers where an object has the data that belongs to a private name.
    func remember(_ place: JSRememberedSlot, of name: JSPrivateName, isField: Bool) {
        withUnsafePointer(to: JSValue.symbol(name.symbol)) {
            pointee.privateName = $0.words.pointee.payload.bitPattern
        }
        pointee.globalPlace = place
        pointee.globalWritePlace = isField ? place : JSRememberedSlot()
    }

    /// Whether the name refers to an own data property of the global object, after `binding` has returned
    /// nil.
    @inline(__always)
    func refersToGlobalData(from scope: UnsafeMutableRawPointer, _ interpreter: JSInterpreter) -> Bool {
        guard pointee.name.length > 0,
            let place = globalPlace(from: scope, epoch: interpreter.bindingEpoch)
        else { return false }
        return interpreter.globalObject.shapeID == place.shape || globalValue(from: scope, interpreter) != nil
    }

    /// The own data property of the global object that the name refers to, after `binding`
    /// has returned nil. Nil when the general lookup has to decide.
    @inline(__always)
    func globalValue(from scope: UnsafeMutableRawPointer, _ interpreter: JSInterpreter) -> JSValue? {
        guard pointee.isGlobal, let generalLayout = pointee.generalLayout,
            pointee.generalEpoch == interpreter.bindingEpoch,
            JSScope.layoutID(of: scope) == generalLayout
        else { return nil }
        let name = pointee.name.length > 0 ? JSString.unpackPackedASCII(pointee.name) : longName
        return interpreter.data(of: interpreter.globalObject, .string(name), &pointee.globalPlace)
    }

    /// The identifier of the site that starts with this cache.
    private var identifier: JSIdentifier {
        UnsafeMutableRawPointer(self).assumingMemoryBound(to: JSEnvironmentSite.self).pointee.identifier
    }

    /// The name when it is not in the cache itself.
    private var longName: JSString {
        @inline(never) get {
            let identifier = identifier
            return identifier.longKey ?? JSString(identifier.name)
        }
    }

    @inline(never)
    private func resolve(from scope: UnsafeMutableRawPointer, _ interpreter: JSInterpreter)
        -> UnsafeMutablePointer<JSScope.Binding>?
    {
        pointee.startLayout = nil
        pointee.fixedStart = nil
        let start = JSScope.record(of: scope)
        guard let layout = start.layoutID, !start.hasDynamicLayout, !start.hasWith else { return nil }
        var current = start
        var steps: Int32 = 0
        while true {
            if current.hasDynamicLayout { return nil }
            if current.objectRaw != nil {
                pointee.generalLayout = layout
                pointee.generalEpoch = interpreter.bindingEpoch
                pointee.isGlobal = current === interpreter.globalObjectScope
                return nil
            }
            if pointee.name.length == 0 {
                switch current.bindingLookup(named: identifier) {
                case .missing: break
                case .imported:
                    rememberImport(from: start, in: current, named: identifier.name)
                    return nil
                case .value, .uninitialized:
                    return nil
                }
            } else if let index = current.bindings.slotIndex(for: pointee.name) {
                guard let target = current.layoutID, let slot = Int32(exactly: index),
                    let binding = current.bindings.readableBinding(at: index, expecting: pointee.name)
                else {
                    rememberImport(
                        from: start,
                        in: current,
                        named: JSString.unpackPackedASCII(pointee.name).text
                    )
                    return nil
                }
                pointee.startLayout = layout
                pointee.targetLayout = target
                pointee.distance = steps
                pointee.slot = slot
                pointee.epoch = interpreter.bindingEpoch
                // No record below one with fixed slots can gain or lose a name.
                if current.hasFixedLayout { pointee.fixedStart = layout }
                return binding
            }
            guard let parent = current.parent else { return nil }
            current = parent
            steps += 1
        }
    }
}

extension UnsafeMutablePointer<JSScope.Binding> {
    /// The storage of the value, which is the first field of a binding.
    @inline(__always)
    var valueStorage: UnsafeMutablePointer<JSValue> {
        assert(MemoryLayout<JSScope.Binding>.offset(of: \.value) == 0)
        return UnsafeMutableRawPointer(self).assumingMemoryBound(to: JSValue.self)
    }

    /// The payload of the value, which is a private name once the record has its names.
    @_transparent
    fileprivate var privateName: UInt64 {
        UnsafePointer(valueStorage).words.pointee.payload.bitPattern
    }
}
