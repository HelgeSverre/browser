enum JSBindingLookup {
    case missing
    case value(JSValue)
    case uninitialized
    case imported
}

/// An environment record.
///
/// Every lookup of a name reads these fields. No access to one runs script or outlives the access, so
/// debug builds need no run-time check of them either.
final class JSScope {
    struct Binding {
        struct Flags: OptionSet {
            let rawValue: UInt8
            static let initialized = Flags(rawValue: 1)
            static let mutable = Flags(rawValue: 2)
            /// Assigning to an immutable binding without this flag throws only in strict code.
            static let throwsOnAssignment = Flags(rawValue: 4)
            /// A `let` or `const` binding, which a `var` declared by `eval` must not redeclare.
            static let lexical = Flags(rawValue: 8)
            /// A binding created by non-strict `eval`, which `delete` removes.
            static let deletable = Flags(rawValue: 16)
            /// `imports` has the binding of another module that this name stands for.
            static let imported = Flags(rawValue: 32)

            /// The flags of a `let` and a `const` binding that has its value.
            static let initializedLet = Flags(rawValue: 1 | 2 | 4 | 8)
            static let initializedConstant = Flags(rawValue: 1 | 4 | 8)

            /// The flags that decide whether a script can read or assign the binding.
            static let reading = Flags(rawValue: 1 | 32)
            static let writing = Flags(rawValue: 1 | 2 | 32)
            static let assignable = Flags(rawValue: 1 | 2)

            // As for the flags of an object, for every use of a variable.
            @inline(__always)
            func contains(_ flag: Flags) -> Bool { rawValue & flag.rawValue == flag.rawValue }

            /// Whether of `mask` exactly `flags` are set.
            @inline(__always)
            func has(_ flags: Flags, of mask: Flags) -> Bool { rawValue & mask.rawValue == flags.rawValue }
        }

        var value: JSValue
        /// Shares the padding of the value.
        var flags: Flags

        @inline(__always)
        init(
            value: JSValue,
            initialized: Bool = true,
            mutable: Bool = true,
            throwsOnAssignment: Bool = true,
            lexical: Bool = false,
            deletable: Bool = false
        ) {
            self.value = value
            var bits: UInt8 = 0
            if initialized { bits |= Flags.initialized.rawValue }
            if mutable { bits |= Flags.mutable.rawValue }
            if throwsOnAssignment { bits |= Flags.throwsOnAssignment.rawValue }
            if lexical { bits |= Flags.lexical.rawValue }
            if deletable { bits |= Flags.deletable.rawValue }
            flags = Flags(rawValue: bits)
        }

        @inline(__always) var initialized: Bool { flags.contains(.initialized) }
        @inline(__always) var mutable: Bool { flags.contains(.mutable) }
        /// Whether `value` is the value of the name.
        @inline(__always) var isReadable: Bool {
            flags.has(.initialized, of: .reading)
        }
        /// Whether an assignment may just replace `value`.
        @inline(__always) var isWritable: Bool {
            flags.has(.assignable, of: .writing)
        }
    }

    /// The binding of another module's environment that an import reads each time.
    struct ImportTarget {
        let scope: JSScope
        let name: String
    }

    private struct Flags {
        var rawValue: UInt16
        static let isRegistered = Flags(rawValue: 1)
        static let hasDynamicLayout = Flags(rawValue: 2)
        static let hasWith = Flags(rawValue: 4)
        static let isWith = Flags(rawValue: 8)
        static let isVarScope = Flags(rawValue: 16)
        static let isCatchParameter = Flags(rawValue: 32)
        static let awaitsSuper = Flags(rawValue: 64)
        /// `extra` has the binding object.
        static let hasObject = Flags(rawValue: 128)

        @inline(__always)
        func contains(_ flag: Flags) -> Bool { rawValue & flag.rawValue != 0 }

        @inline(__always)
        mutating func set(_ flag: Flags, _ value: Bool) {
            if value { rawValue |= flag.rawValue } else { rawValue &= ~flag.rawValue }
        }
    }

    /// What a call gives the environment of its function. The record is private to its environment, which
    /// reports what it holds.
    private final class Activation {
        var thisValue: JSValue?
        var function: JSObject?
        var newTarget: JSObject?
    }

    /// What only few environments hold. Private like the activation.
    private final class Extra {
        var object: JSObject?
        var resources: [JSDisposableResource] = []
        var importMeta: JSObject?
        var imports: [JSString: ImportTarget] = [:]
    }

    @exclusivity(unchecked) var bindings = JSBindings()
    @exclusivity(unchecked) private var flags = Flags.hasDynamicLayout
    /// The position that a cycle pass gave this record. It says nothing about any other pass.
    @exclusivity(unchecked) var graphPosition: Int32 = 0
    /// Number of parent links to the root scope. Memory holds fewer records than 32 bits can count.
    @exclusivity(unchecked) private(set) var depth: Int32 = 0
    /// Holds one reference, which walks up the chain do not count again.
    @exclusivity(unchecked) private var parentRef: Unmanaged<JSScope>?
    /// Raw pointer to the enclosing var scope, set when a scope becomes a var scope.
    @exclusivity(unchecked) var varScopeRaw: UnsafeMutableRawPointer?
    /// Non-owning token for a fixed, eval-free binding layout.
    @exclusivity(unchecked) var layoutID: UnsafeMutableRawPointer?
    @exclusivity(unchecked) private var activation: Activation?
    @exclusivity(unchecked) private var extra: Extra?

    init(parent: JSScope?) {
        if let parent { enter(parent) }
    }

    /// Runtime-probed byte offsets of hot `JSScope` stored fields for JIT fixed-binding and global walks.
    static func jitFieldOffsets() -> (
        parentRef: Int,
        layoutID: Int,
        bindingsValues: Int,
        bindingsIsFixed: Int
    ) {
        let probe = JSScope(parent: nil)
        let base = UnsafeRawPointer(Unmanaged.passUnretained(probe).toOpaque())
        let parentRef = withUnsafeMutablePointer(to: &probe.parentRef) { UnsafeRawPointer($0) - base }
        let layoutID = withUnsafeMutablePointer(to: &probe.layoutID) { UnsafeRawPointer($0) - base }
        let bindingsBase = withUnsafeMutablePointer(to: &probe.bindings) { UnsafeRawPointer($0) - base }
        let bindingsLayout = JSBindings.jitLayoutOffsets
        return (
            parentRef: parentRef,
            layoutID: layoutID,
            bindingsValues: bindingsBase + bindingsLayout.values,
            bindingsIsFixed: bindingsBase + bindingsLayout.isFixed
        )
    }

    deinit { destroyContents() }

    /// Makes the record one inside `parent`.
    @inline(__always)
    func enter(_ parent: JSScope?) {
        self.parent = parent
        hasWith = parent?.hasWith ?? false
        varScopeRaw = parent?.varScopeRaw
        depth = parent.map { $0.depth + 1 } ?? 0
    }

    // MARK: Enclosing records

    var parent: JSScope? {
        @inline(__always) get { parentRef?.takeUnretainedValue() }
        @inline(__always) set {
            let previous = parentRef
            parentRef = newValue.map(Unmanaged.passRetained)
            previous?.release()
        }
    }
    /// The parent as a non-owning pointer, so that scope walks do not retain and release.
    var parentRaw: UnsafeMutableRawPointer? {
        @inline(__always) get { parentRef?.toOpaque() }
    }
    var scopeDepth: Int {
        @inline(__always) get { Int(depth) }
    }

    /// The record as the pointer that a compiled frame keeps.
    var reference: UnsafeMutableRawPointer {
        @inline(__always) get { Unmanaged.passUnretained(self).toOpaque() }
    }

    /// The record of a pointer from `reference`.
    @inline(__always)
    static func record(of reference: UnsafeMutableRawPointer) -> JSScope {
        Unmanaged<JSScope>.fromOpaque(reference).takeUnretainedValue()
    }

    /// The layout of the record of a pointer from `reference`.
    @inline(__always)
    static func layoutID(of reference: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer? {
        Unmanaged<JSScope>.fromOpaque(reference)._withUnsafeGuaranteedRef { $0.layoutID }
    }

    // MARK: State

    var registeredInRealm: Bool {
        get { flags.contains(.isRegistered) }
        set { flags.set(.isRegistered, newValue) }
    }
    /// True when this scope or an enclosing scope has a dynamic or untracked binding layout.
    var hasDynamicLayout: Bool {
        @inline(__always) get { flags.contains(.hasDynamicLayout) }
        @inline(__always) set { flags.set(.hasDynamicLayout, newValue) }
    }
    /// Whether this scope or an enclosing scope is a `with` environment.
    var hasWith: Bool {
        @inline(__always) get { flags.contains(.hasWith) }
        @inline(__always) set { flags.set(.hasWith, newValue) }
    }
    var isWith: Bool {
        get { flags.contains(.isWith) }
        set { flags.set(.isWith, newValue) }
    }
    /// `var` declarations are hoisted to the nearest scope that has this set.
    var isVarScope: Bool {
        @inline(__always) get { flags.contains(.isVarScope) }
        @inline(__always) set { flags.set(.isVarScope, newValue) }
    }
    /// Set for the scope of a `catch` parameter, which a `var` declared by `eval` may redeclare.
    var isCatchParameter: Bool {
        get { flags.contains(.isCatchParameter) }
        set { flags.set(.isCatchParameter, newValue) }
    }
    /// Set for a derived constructor, whose `this` is unavailable until `super` returns.
    var awaitsSuper: Bool {
        get { flags.contains(.awaitsSuper) }
        set { flags.set(.awaitsSuper, newValue) }
    }

    // MARK: Calls

    /// The `this` value of a function or script. Arrow functions and blocks leave it unset.
    var thisValue: JSValue? {
        get { activation?.thisValue }
        set { activation(toStore: newValue != nil)?.thisValue = newValue }
    }
    /// The function this scope was created to call. Arrow functions and blocks leave it unset, and so
    /// do functions that cannot observe it.
    var function: JSObject? {
        get { activation?.function }
        set { activation(toStore: newValue != nil)?.function = newValue }
    }
    /// The `new.target` of the call.
    var newTarget: JSObject? {
        get { activation?.newTarget }
        set { activation(toStore: newValue != nil)?.newTarget = newValue }
    }

    @inline(__always)
    private func activation(toStore isPresent: Bool) -> Activation? {
        if activation == nil, isPresent { activation = Activation() }
        return activation
    }

    // MARK: Rare contents

    /// The binding object of an object environment record: the global object or a `with` target.
    var object: JSObject? {
        get { extra?.object }
        set {
            extra(toStore: newValue != nil)?.object = newValue
            flags.set(.hasObject, newValue != nil)
        }
    }
    /// The same as a non-owning pointer, for allocation-free scope walks.
    var objectRaw: UnsafeMutableRawPointer? {
        @inline(__always) get {
            guard flags.contains(.hasObject) else { return nil }
            return extra?.object.map { Unmanaged.passUnretained($0).toOpaque() }
        }
    }
    @inline(__always)
    var hasResources: Bool { extra?.resources.isEmpty == false }
    var resources: [JSDisposableResource] {
        _read {
            if let extra { yield extra.resources } else { yield[] }
        }
        _modify { yield &ensureExtra().resources }
    }
    /// The host-created object exposed by `import.meta` in a module scope.
    var importMeta: JSObject? {
        get { extra?.importMeta }
        set { extra(toStore: newValue != nil)?.importMeta = newValue }
    }

    private func extra(toStore isPresent: Bool) -> Extra? { isPresent ? ensureExtra() : extra }

    private func ensureExtra() -> Extra {
        if let extra { return extra }
        let created = Extra()
        extra = created
        return created
    }

    // MARK: Bindings

    func declare(_ name: String, _ value: JSValue) {
        let packed = name.packedASCII
        let binding = Binding(value: value)
        bindings.set(binding, packed: packed, long: JSString(name))
    }

    @inline(__always) func declare(_ identifier: JSIdentifier, _ value: JSValue) {
        if !bindings.update(identifier, { $0.value = value }) {
            bindings[identifier] = Binding(value: value)
        }
    }

    /// Moves a value into an existing or new binding without copying it, and leaves the previous one
    /// for the caller to release.
    @inline(__always) func bindValue(named identifier: JSIdentifier, _ value: inout JSValue) {
        bindings.exchange(identifier, &value)
    }

    @inline(__always) func bindValue(packed: PackedASCII?, name: String, _ value: inout JSValue) {
        bindings.exchange(packed: packed, long: JSString(name), &value)
    }

    @inline(__always) func bindLexical(
        packed: PackedASCII?,
        name: String,
        mutable: Bool,
        _ value: inout JSValue
    ) {
        bindings.initializeLexical(packed: packed, long: JSString(name), mutable: mutable, &value)
    }

    @inline(__always) func binding(named name: String) -> Binding? { bindings[name] }
    /// Makes `name` stand for a binding of another module.
    func declareImport(_ name: String, of target: ImportTarget) {
        var binding = Binding(value: .undefined, mutable: false)
        binding.flags.insert(.imported)
        bindings[name] = binding
        ensureExtra().imports[JSString(name)] = target
    }
    /// The target of a binding with the flag `imported`.
    func importedBinding(named name: String) -> ImportTarget? { extra?.imports[JSString(name)] }
    func importedBinding(named identifier: JSIdentifier) -> ImportTarget? {
        extra?.imports[identifier.longKey ?? JSString(identifier.name)]
    }
    @inline(__always) func bindingLookup(named name: String) -> JSBindingLookup {
        bindings.lookup(packed: name.packedASCII, long: JSString(name))
    }
    @inline(__always) func bindingLookup(named identifier: JSIdentifier) -> JSBindingLookup {
        bindings.lookup(identifier)
    }
    @inline(__always) func bindingLookup(named identifier: JSIdentifier, slot: Int) -> JSBindingLookup {
        guard let packed = identifier.packed else { return .missing }
        return bindings.lookup(packed, at: slot)
    }
    @inline(__always) func hasBinding(named identifier: JSIdentifier, slot: Int) -> Bool {
        guard let packed = identifier.packed else { return false }
        return bindings.holds(packed, at: slot)
    }
    @inline(__always) func cachedBindingValue(slot: Int, identifier: JSIdentifier) -> JSValue? {
        cachedBinding(slot: slot, identifier: identifier)?.pointee.value
    }
    /// The initialized binding in a slot, if it still has the name.
    @inline(__always)
    func cachedBinding(slot: Int, identifier: JSIdentifier) -> UnsafeMutablePointer<Binding>? {
        guard let packed = identifier.packed else { return nil }
        return bindings.readableBinding(at: slot, expecting: packed)
    }
    @inline(__always) func writeCachedBinding(slot: Int, identifier: JSIdentifier, _ value: JSValue) -> Bool {
        guard let packed = identifier.packed,
            let binding = bindings.writableBinding(at: slot, expecting: packed)
        else { return false }
        binding.pointee.value = value
        return true
    }
    @inline(__always) func incrementCachedBinding(
        slot: Int,
        identifier: JSIdentifier,
        delta: Double,
        prefix: Bool
    ) -> JSValue? {
        guard let packed = identifier.packed,
            let binding = bindings.writableBinding(at: slot, expecting: packed),
            case .number(let old) = binding.pointee.value
        else { return nil }
        let new = JSValue.number(old + delta)
        binding.pointee.value = new
        return prefix ? new : .number(old)
    }
    /// The slot is -1 for a name that has none.
    @inline(__always) func bindingLookupAndSlot(named identifier: JSIdentifier) -> (JSBindingLookup, Int) {
        guard let packed = identifier.packed else { return (bindings.lookup(identifier), -1) }
        guard let slot = bindings.slotIndex(for: packed) else { return (.missing, -1) }
        return (bindings.lookup(packed, at: slot), slot)
    }
    @inline(__always) func containsBindingAndSlot(named identifier: JSIdentifier) -> (Bool, Int) {
        guard let packed = identifier.packed else { return (bindings.contains(identifier), -1) }
        guard let slot = bindings.slotIndex(for: packed) else { return (false, -1) }
        return (true, slot)
    }
    @inline(__always) func bindingExists(named identifier: JSIdentifier) -> Bool {
        bindings.contains(identifier)
    }
    @inline(__always) func bindingExists(named name: String) -> Bool {
        bindings.contains(packed: name.packedASCII, long: JSString(name))
    }
    @inline(__always) func withBinding(named identifier: JSIdentifier, _ body: (inout Binding) throws -> Void)
        rethrows -> Bool
    {
        try bindings.update(identifier, body)
    }
    @inline(__always) func setBinding(named name: String, _ binding: Binding?) { bindings[name] = binding }
    @inline(__always) func setBinding(named identifier: JSIdentifier, _ binding: Binding?) {
        bindings[identifier] = binding
    }
    @inline(__always) func setBinding(packed: PackedASCII?, name: String, _ binding: Binding?) {
        bindings.set(binding, packed: packed, long: JSString(name))
    }
    @inline(__always) func withBinding(
        packed: PackedASCII?,
        name: String,
        _ body: (inout Binding) throws -> Void
    ) rethrows -> Bool {
        try bindings.update(packed: packed, long: JSString(name), body)
    }

    /// Declares the bindings of `layout` in this record, which holds none yet. A layout with fixed slots
    /// has to be the one that `layoutID` stands for.
    @inline(__always)
    func install(_ layout: JSEnvironmentLayout) {
        bindings.copy(layout.bindings)
        // They have the first slots of the layout.
        for (slot, name) in layout.privateNames.enumerated() {
            bindings.fixedBinding(at: slot).pointee =
                Binding(value: .symbol(JSPrivateName(name.text).symbol), mutable: false)
        }
    }

    /// The private name that this record of a class body holds under an identifier for one.
    func privateName(_ identifier: JSIdentifier) -> JSPrivateName? {
        guard case .symbol(let symbol)? = bindings[identifier]?.value else { return nil }
        return JSPrivateName(of: symbol)
    }

    /// The private names of this record of a class body.
    var privateNames: [JSPrivateName] {
        guard bindings.holdsSymbol else { return [] }
        return bindings.keys.compactMap { key in
            guard key.text.hasPrefix(JSIdentifier.privatePrefix),
                case .symbol(let symbol)? = bindings[key.text]?.value
            else { return nil }
            return JSPrivateName(of: symbol)
        }
    }

    /// Makes the layout stand for the names that the record has now. Only a record that shares its layout
    /// with no other one can do this again after it has got more names, which leave the others in place.
    func fixLayout() { bindings.fix() }

    /// Whether the bindings are those of the layout, each in the slot that the layout gives it.
    var hasFixedLayout: Bool { bindings.isFixed }

    /// Takes over the bindings of `other`, a record of the same layout, in a buffer of its own.
    @inline(__always)
    func copyBindings(of other: JSScope) {
        assert(layoutID == other.layoutID)
        bindings.copy(other.bindings)
    }

    /// The binding in a slot of the record `distance` links above the one of `start`, a pointer from
    /// `reference`.
    ///
    /// A record of `startLayout` fixes the layout of each record above it. Nil when a record
    /// on the way is another one, or when the bindings of the target have changed since they
    /// were declared.
    @inline(__always)
    static func fixedBinding(
        from start: UnsafeMutableRawPointer,
        startLayout: UnsafeMutableRawPointer,
        distance: Int,
        targetLayout: UnsafeMutableRawPointer,
        slot: Int
    ) -> UnsafeMutablePointer<Binding>? {
        var record = Unmanaged<JSScope>.fromOpaque(start)
        if distance > 0 {
            guard record._withUnsafeGuaranteedRef({ $0.layoutID }) == startLayout else { return nil }
            var remaining = distance
            repeat {
                guard let parent = record._withUnsafeGuaranteedRef({ $0.parentRef }) else { return nil }
                record = parent
                remaining -= 1
            } while remaining > 0
        }
        // The layout of the target is the starting one when the name is in the starting record.
        return record._withUnsafeGuaranteedRef { target in
            guard target.layoutID == targetLayout, target.bindings.isFixed else { return nil }
            return target.bindings.fixedBinding(at: slot)
        }
    }

    // MARK: Reuse and release

    /// Empties a record that nothing else refers to. It keeps the room for bindings, and with
    /// `keepingNames` also the names, for another call of the same function.
    func reset(keepingNames: Bool) {
        if keepingNames { bindings.resetValues() } else { bindings.removeAll() }
        parent = nil
        varScopeRaw = nil
        layoutID = nil
        depth = 0
        graphPosition = 0
        flags = .hasDynamicLayout
        extra = nil
        if let activation {
            activation.thisValue = nil
            activation.function = nil
            activation.newTarget = nil
        }
    }

    /// Whether this scope can possibly be an isolated star-shaped closure cycle candidate.
    @inline(__always)
    var canFormIsolatedClosureCycle: Bool {
        registeredInRealm && extra == nil && activation == nil && !isWith && bindings.containsAnyObject
    }

    /// Breaks an isolated star-shaped closure cycle where this registered scope's sole external
    /// strong references are plain script closures stored in its own bindings whose `closure` points
    /// back to this scope. `callerRetains` accounts for temporary snapshot retains held by the caller.
    /// Returns true if the cycle was proven unreachable and broken.
    func tryBreakIsolatedClosureCycle(in realm: JSRealm, heap: JSThreadHeap, callerRetains: Int = 0) -> Bool {
        guard canFormIsolatedClosureCycle else { return false }
        let scopeRef = Unmanaged.passUnretained(self)
        let scopeOpaque = scopeRef.toOpaque()
        let bindingCount = bindings.count
        var externalRefs = 0
        var hasExternalRefs = false
        var firstFn: Unmanaged<JSFunction>?
        var firstCount = 0
        var secondFn: Unmanaged<JSFunction>?
        var secondCount = 0
        var overflow: [(fn: Unmanaged<JSFunction>, count: Int)] = []
        var distinctCount = 0
        var aborted = false
        bindings.forEachStoredValue { value in
            guard !aborted, case .object(let object) = value, object.kind == .function else { return }
            let fn = unsafeDowncast(object, to: JSFunction.self)
            guard !fn.isNative, fn.closureRef?.toOpaque() == scopeOpaque else { return }
            guard object.extra == nil, object.builtinSlots == nil, object.hasNoStoredValues,
                !object.isWeakKey
            else { return }
            if !hasExternalRefs {
                hasExternalRefs = true
                externalRefs =
                    JSRealm.rawScopeRetainCount(scopeRef) - (JSRealm.singleScopeRetainCount - 1) - 1
                    - callerRetains
                guard externalRefs > 0, externalRefs <= bindingCount else {
                    aborted = true
                    return
                }
            }
            let fnRef = Unmanaged.passUnretained(fn)
            let fnOpaque = fnRef.toOpaque()
            if let first = firstFn, first.toOpaque() == fnOpaque {
                firstCount += 1
                return
            }
            if let second = secondFn, second.toOpaque() == fnOpaque {
                secondCount += 1
                return
            }
            if !overflow.isEmpty {
                for index in overflow.indices where overflow[index].fn.toOpaque() == fnOpaque {
                    overflow[index].count += 1
                    return
                }
            }
            distinctCount += 1
            if distinctCount > externalRefs {
                aborted = true
                return
            }
            if firstFn == nil {
                firstFn = fnRef
                firstCount = 1
            } else if secondFn == nil {
                secondFn = fnRef
                secondCount = 1
            } else {
                if overflow.isEmpty { overflow.reserveCapacity(externalRefs - 2) }
                overflow.append((fnRef, 1))
            }
        }
        guard !aborted, hasExternalRefs, distinctCount == externalRefs, let firstFn else { return false }
        let objectBaseline = JSRealm.singleObjectRetainCount - 1
        let firstExpected =
            objectBaseline
            + (firstFn._withUnsafeGuaranteedRef { $0.isRegistered } ? 1 : 0)
            + firstCount
        guard JSRealm.rawObjectRetainCount(firstFn) == firstExpected else { return false }
        if distinctCount == 1 {
            // Retain the closure before clearing `self.bindings` so it is not released prematurely.
            let ref = firstFn.retain()
            let refs = ref._withUnsafeGuaranteedRef { $0.takeScriptTarget() }
            refs.node?.release()
            refs.closure?.release()
            releaseReferences()
            Self.releaseOrRecycleClosure(ref, in: realm)
            return true
        }
        guard let secondFn else { return false }
        let secondExpected =
            objectBaseline
            + (secondFn._withUnsafeGuaranteedRef { $0.isRegistered } ? 1 : 0)
            + secondCount
        guard JSRealm.rawObjectRetainCount(secondFn) == secondExpected else { return false }
        if distinctCount == 2 {
            let ref1 = firstFn.retain()
            let ref2 = secondFn.retain()
            let refs1 = ref1._withUnsafeGuaranteedRef { $0.takeScriptTarget() }
            refs1.node?.release()
            refs1.closure?.release()
            let refs2 = ref2._withUnsafeGuaranteedRef { $0.takeScriptTarget() }
            refs2.node?.release()
            refs2.closure?.release()
            releaseReferences()
            Self.releaseOrRecycleClosure(ref1, in: realm)
            Self.releaseOrRecycleClosure(ref2, in: realm)
            return true
        }
        for entry in overflow {
            let expected =
                objectBaseline
                + (entry.fn._withUnsafeGuaranteedRef { $0.isRegistered } ? 1 : 0)
                + entry.count
            guard JSRealm.rawObjectRetainCount(entry.fn) == expected else { return false }
        }
        // Retain each closure before clearing `self.bindings` so none is released prematurely.
        var retained: [Unmanaged<JSFunction>] = []
        retained.reserveCapacity(distinctCount)
        retained.append(firstFn.retain())
        retained.append(secondFn.retain())
        for entry in overflow {
            retained.append(entry.fn.retain())
        }
        for fn in retained {
            let refs = fn._withUnsafeGuaranteedRef { $0.takeScriptTarget() }
            refs.node?.release()
            refs.closure?.release()
        }
        releaseReferences()
        for fn in retained {
            Self.releaseOrRecycleClosure(fn, in: realm)
        }
        return true
    }

    @inline(__always)
    private static func releaseOrRecycleClosure(_ fn: Unmanaged<JSFunction>, in realm: JSRealm) {
        let objRef = Unmanaged<JSObject>.fromOpaque(fn.toOpaque())
        if realm.allowsObjectPooling,
            objRef._withUnsafeGuaranteedRef({ $0.isPoolable && $0.realm === realm }),
            objRef.isOnlyReference
        {
            realm.recycleUnmanaged(objRef)
        } else {
            fn.release()
        }
    }

    func releaseReferences() {
        bindings.removeAll()
        let previous = (activation, extra)
        activation = nil
        extra = nil
        flags.set(.hasObject, false)
        parent = nil
        withExtendedLifetime(previous) {}
    }

    /// Whether a binding or a private record holds an object that `isDeep` accepts, or can hold one.
    @inline(__always)
    func holdsValue(where isDeep: (JSObject) -> Bool) -> Bool {
        if let extra,
            extra.object != nil || extra.importMeta != nil || !extra.imports.isEmpty
                || !extra.resources.isEmpty
        {
            return true
        }
        if let activation {
            if case .object(let object) = activation.thisValue, isDeep(object) { return true }
            if let function = activation.function, isDeep(function) { return true }
            if let newTarget = activation.newTarget, isDeep(newTarget) { return true }
        }
        return bindings.containsObject(where: isDeep)
    }

    /// Gives up the reference to the parent, for the destruction of the record.
    @inline(__always)
    func takeParent() -> Unmanaged<JSScope>? {
        defer { parentRef = nil }
        return parentRef
    }

    /// Resets a uniquely owned record for `JSThreadHeap.scopePool` and returns its parent reference.
    @inline(__always)
    func resetForPool(_ heap: JSThreadHeap) -> Unmanaged<JSScope>? {
        let takenParent = takeParent()
        bindings.resetForPool(heap)
        if let activation {
            heap.takeObject(from: &activation.function)
            heap.takeObject(from: &activation.newTarget)
            if var value = activation.thisValue {
                activation.thisValue = nil
                heap.takeObject(from: &value)
            }
            activation.function = nil
            activation.newTarget = nil
        }
        if extra != nil {
            takeExtraReferences(heap)
            // Keep the empty `Extra` container so pooled `with` scopes avoid reallocating it.
        }
        varScopeRaw = nil
        layoutID = nil
        depth = 0
        graphPosition = 0
        flags = .hasDynamicLayout
        return takenParent
    }

    /// Passes on what the bindings and the private records hold, for the destruction of the record.
    func takeReferences(_ heap: JSThreadHeap) {
        bindings.forEachStoredValue { heap.takeObject(from: &$0) }
        if let activation {
            heap.takeObject(from: &activation.function)
            heap.takeObject(from: &activation.newTarget)
            if var value = activation.thisValue {
                activation.thisValue = nil
                heap.takeObject(from: &value)
            }
        }
        if extra != nil { takeExtraReferences(heap) }
    }

    private func takeExtraReferences(_ heap: JSThreadHeap) {
        guard let extra else { return }
        heap.takeObject(from: &extra.object)
        heap.takeObject(from: &extra.importMeta)
        if !extra.imports.isEmpty {
            var scopes = extra.imports.values.map { Optional($0.scope) }
            extra.imports = [:]
            for index in scopes.indices { heap.takeScope(from: &scopes[index]) }
        }
        if !extra.resources.isEmpty {
            var values = extra.resources.flatMap { [$0.value, $0.method ?? .undefined] }
            extra.resources = []
            for index in values.indices { heap.takeObject(from: &values[index]) }
        }
    }
}

extension JSScope: JSReferenceHolder {
    package var referenceKind: JSReferenceKind { .scope }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(parent)
        bindings.claimStorage()
        bindings.forEachStoredValue { graph.visit($0) }
        if let activation {
            graph.visit(activation.thisValue)
            graph.visit(activation.function)
            graph.visit(activation.newTarget)
        }
        guard let extra else { return }
        graph.visit(extra.object)
        graph.visit(extra.importMeta)
        extra.imports.claimStorage()
        for target in extra.imports.values { graph.visit(target.scope) }
        extra.resources.claimStorage()
        for resource in extra.resources {
            graph.visit(resource.value)
            graph.visit(resource.method)
        }
    }
}
