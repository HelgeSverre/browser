/// The instructions for names in environment records, as far as `JSInterpreter.execute` leaves them to
/// other functions, and for the records themselves.
extension JSInterpreter {
    // MARK: Variables

    @inline(__always)
    private func variable(_ index: Int, _ frame: JSFramePointer, _ pc: UnsafePointer<Int32>)
        -> UnsafeMutablePointer<JSEnvironmentSite>
    {
        bytecode(of: frame).variables.element(at: pc[index])
    }

    @inline(never)
    func getVariable(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let variable = variable(2, frame, pc)
        let scopeRaw = frame.pointee.scope
        if JSScope.record(of: scopeRaw).isWith {
            switch fastWithReadOrParent(variable, scopeRaw: scopeRaw) {
            case .found(let value): return register(1, frame, pc).store(value)
            case .miss: break
            }
            let value = try readIdentifier(variable.pointee.identifier, in: JSScope.record(of: scopeRaw))
            return register(1, frame, pc).store(value)
        }
        if let binding = variable.cache.binding(from: scopeRaw, self) {
            return register(1, frame, pc).store(binding.pointee.value)
        }
        if let binding = variable.cache.importedBinding(from: scopeRaw) {
            return register(1, frame, pc).store(binding.pointee.value)
        }
        if let value = variable.cache.globalValue(from: scopeRaw, self) {
            return register(1, frame, pc).store(value)
        }
        let value = try readIdentifier(variable.pointee.identifier, in: JSScope.record(of: scopeRaw))
        register(1, frame, pc).store(value)
    }

    @inline(never)
    func getCallVariable(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let variable = variable(3, frame, pc)
        let function = register(1, frame, pc)
        let receiver = register(2, frame, pc)
        let scope = frame.pointee.environment
        if !scope.isWith {
            if let binding = variable.cache.binding(from: frame.pointee.scope, self) {
                receiver.store(.undefined)
                return function.store(binding.pointee.value)
            }
            if let binding = variable.cache.importedBinding(from: frame.pointee.scope) {
                receiver.store(.undefined)
                return function.store(binding.pointee.value)
            }
            if let value = variable.cache.globalValue(from: frame.pointee.scope, self) {
                receiver.store(.undefined)
                return function.store(value)
            }
        }
        let resolved = try resolveIdentifier(variable.pointee.identifier, in: scope)
        receiver.store(resolved.withObject.map(JSValue.object) ?? .undefined)
        function.store(resolved.value)
    }

    private enum FastWithRead {
        case found(JSValue)
        case miss
    }

    private static let unscopableShapeMask =
        JSShape.Flags.hasSymbols.rawValue | JSShape.Flags.hasLazy.rawValue

    /// True when `object` is a plain non-proxy object with pristine `Object.prototype` and no own or
    /// inherited symbols or lazy properties, so `Symbol.unscopables` is guaranteed to be `undefined`.
    @inline(__always)
    private func isSimpleWithObject(_ object: JSObject) -> Bool {
        let shape = object.shape
        guard !object.isProxy, object.storesIntegerNames, object.hostProperties == nil,
            shape.flags.rawValue & Self.unscopableShapeMask == 0
        else { return false }
        let proto = objectPrototype
        guard object.prototypeRef?.takeUnretainedValue() === proto else { return false }
        let protoShape = proto.shape
        return !proto.isProxy && proto.hostProperties == nil && proto.prototypeRef == nil
            && protoShape.flags.rawValue & Self.unscopableShapeMask == 0
    }

    /// Single-lookup read fast path for `with` scopes with a simple object (zero retains on object/scope).
    /// Also checks an immediate declarative parent scope when the key is absent on both `object` and
    /// `Object.prototype`.
    @inline(__always)
    private func fastWithReadOrParent(
        _ variable: UnsafeMutablePointer<JSEnvironmentSite>,
        scopeRaw: UnsafeMutableRawPointer
    ) -> FastWithRead {
        let packed = variable.cache.pointee.name
        guard packed.length > 0 else { return .miss }
        return Unmanaged<JSScope>.fromOpaque(scopeRaw)._withUnsafeGuaranteedRef { scope in
            guard let objectRaw = scope.objectRaw else { return .miss }
            return Unmanaged<JSObject>.fromOpaque(objectRaw)._withUnsafeGuaranteedRef { object in
                guard isSimpleWithObject(object) else { return .miss }
                let shape = object.shape
                if let index = shape.index(packed: packed) {
                    let property = shape.property(at: index)
                    if property.attributes.isData {
                        return .found(object.cachedValue(at: property.slot))
                    }
                    return .miss
                }
                guard objectPrototype.shape.index(packed: packed) == nil, let parentRaw = scope.parentRaw
                else {
                    return .miss
                }
                return Unmanaged<JSScope>.fromOpaque(parentRaw)._withUnsafeGuaranteedRef { parent in
                    guard parent.objectRaw == nil,
                        case .value(let value) = parent.bindingLookup(named: variable.pointee.identifier)
                    else { return .miss }
                    return .found(value)
                }
            }
        }
    }

    /// Single-lookup resolve fast path for `with` scopes with a simple object (zero retains on object/scope).
    /// Returns `0` for an own property on the `with` object, `1` for an immediate declarative parent
    /// binding when absent on both `object` and `Object.prototype`, or `nil` for the slow path.
    @inline(__always)
    private func fastWithResolve(
        _ variable: UnsafeMutablePointer<JSEnvironmentSite>,
        scopeRaw: UnsafeMutableRawPointer
    ) -> Double? {
        let packed = variable.cache.pointee.name
        guard packed.length > 0 else { return nil }
        return Unmanaged<JSScope>.fromOpaque(scopeRaw)._withUnsafeGuaranteedRef { scope in
            guard let objectRaw = scope.objectRaw else { return nil }
            return Unmanaged<JSObject>.fromOpaque(objectRaw)._withUnsafeGuaranteedRef { object in
                guard isSimpleWithObject(object) else { return nil }
                if object.shape.index(packed: packed) != nil { return 0 }
                guard objectPrototype.shape.index(packed: packed) == nil, let parentRaw = scope.parentRaw
                else {
                    return nil
                }
                return Unmanaged<JSScope>.fromOpaque(parentRaw)._withUnsafeGuaranteedRef { parent in
                    guard parent.objectRaw == nil,
                        parent.bindingExists(named: variable.pointee.identifier)
                    else { return nil }
                    return 1
                }
            }
        }
    }

    @inline(never)
    func typeOfVariable(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let variable = variable(2, frame, pc)
        let identifier = variable.pointee.identifier
        let value: JSValue
        if let binding = variable.cache.binding(from: frame.pointee.scope, self) {
            value = binding.pointee.value
        } else if let binding = variable.cache.importedBinding(from: frame.pointee.scope) {
            value = binding.pointee.value
        } else if let holder = try lookup(identifier, in: frame.pointee.environment) {
            value = try readBinding(identifier, in: holder)
        } else {
            value = .undefined
        }
        register(1, frame, pc).store(.string(JSInterpreter.typeName(of: value)))
    }

    @inline(never)
    func setVariable(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let variable = variable(1, frame, pc)
        let holder = try resolve(variable, frame)
        try write(register(2, frame, pc).pointee, to: variable, holder, frame)
    }

    /// Where an assignment found a name: null if the cache of the variable knows it, true if it is a data
    /// property of the global object itself, the number of links to the record that has it, or undefined
    /// without one. It holds no reference to the record.
    ///
    /// No record comes or goes between the instructions of one assignment.
    private func resolve(_ variable: UnsafeMutablePointer<JSEnvironmentSite>, _ frame: JSFramePointer) throws
        -> JSValue
    {
        let scopeRaw = frame.pointee.scope
        if JSScope.record(of: scopeRaw).isWith {
            if let distance = fastWithResolve(variable, scopeRaw: scopeRaw) { return .number(distance) }
            guard let holder = try lookupRaw(variable.pointee.identifier, in: JSScope.record(of: scopeRaw))
            else {
                return .undefined
            }
            var distance = 0
            var current = scopeRaw
            while current != holder {
                guard let parent = JSScope.record(of: current).parentRaw else { return .undefined }
                current = parent
                distance += 1
            }
            return .number(Double(distance))
        }
        if variable.cache.binding(from: scopeRaw, self) != nil { return .null }
        if variable.cache.refersToGlobalData(from: scopeRaw, self) { return .boolean(true) }
        guard let holder = try lookupRaw(variable.pointee.identifier, in: JSScope.record(of: scopeRaw)) else {
            return .undefined
        }
        var distance = 0
        var current = scopeRaw
        while current != holder {
            guard let parent = JSScope.record(of: current).parentRaw else { return .undefined }
            current = parent
            distance += 1
        }
        return .number(Double(distance))
    }

    /// The record of a result of `resolve`, or nil.
    private func holder(
        _ reference: JSValue,
        _ variable: UnsafeMutablePointer<JSEnvironmentSite>,
        _ frame: JSFramePointer
    ) throws -> UnsafeMutableRawPointer? {
        switch reference {
        case .number(let distance):
            var current = Optional(frame.pointee.scope)
            for _ in 0..<Int(distance) { current = current.flatMap { JSScope.record(of: $0).parentRaw } }
            return current
        case .null: return try lookupRaw(variable.pointee.identifier, in: frame.pointee.environment)
        case .boolean: return globalObjectScope.reference
        default: return nil
        }
    }

    private func read(
        _ variable: UnsafeMutablePointer<JSEnvironmentSite>,
        _ reference: JSValue,
        _ frame: JSFramePointer
    ) throws -> JSValue {
        let identifier = variable.pointee.identifier
        if case .null = reference, let binding = variable.cache.binding(from: frame.pointee.scope, self) {
            return binding.pointee.value
        }
        // The property can be gone since the name was found, and then the record of the global object
        // decides.
        if case .boolean = reference, let value = variable.cache.globalValue(from: frame.pointee.scope, self)
        {
            return value
        }
        if case .number(let distance) = reference {
            let scopeRaw = frame.pointee.scope
            let packed = variable.cache.pointee.name
            if distance == 0, packed.length > 0,
                let value = Unmanaged<JSScope>.fromOpaque(scopeRaw)._withUnsafeGuaranteedRef({
                    scope -> JSValue? in
                    guard scope.isWith, let objectRaw = scope.objectRaw else { return nil }
                    return Unmanaged<JSObject>.fromOpaque(objectRaw)._withUnsafeGuaranteedRef { object in
                        guard isSimpleWithObject(object) else { return nil }
                        let shape = object.shape
                        guard let index = shape.index(packed: packed) else { return nil }
                        let property = shape.property(at: index)
                        guard property.attributes.isData else { return nil }
                        return object.cachedValue(at: property.slot)
                    }
                })
            {
                return value
            }
            if distance == 1,
                let value = Unmanaged<JSScope>.fromOpaque(scopeRaw)._withUnsafeGuaranteedRef({
                    scope -> JSValue? in
                    guard scope.isWith, let parentRaw = scope.parentRaw else { return nil }
                    return Unmanaged<JSScope>.fromOpaque(parentRaw)._withUnsafeGuaranteedRef { parent in
                        guard parent.objectRaw == nil,
                            case .value(let value) = parent.bindingLookup(named: identifier)
                        else { return nil }
                        return value
                    }
                })
            {
                return value
            }
        }
        guard let holder = try holder(reference, variable, frame) else {
            throw JSError.reference("'\(identifier.name)' is not defined")
        }
        return try readBindingForAssignment(identifier, in: JSScope.record(of: holder))
    }

    private func write(
        _ value: JSValue,
        to variable: UnsafeMutablePointer<JSEnvironmentSite>,
        _ reference: JSValue,
        _ frame: JSFramePointer
    ) throws {
        if case .null = reference, let binding = variable.cache.binding(from: frame.pointee.scope, self),
            binding.pointee.mutable
        {
            binding.pointee.value = value
            return
        }
        if case .boolean = reference, variable.cache.storeGlobal(value, from: frame.pointee.scope, self) {
            return
        }
        if case .number(let distance) = reference {
            let scopeRaw = frame.pointee.scope
            let packed = variable.cache.pointee.name
            if distance == 0, packed.length > 0,
                Unmanaged<JSScope>.fromOpaque(scopeRaw)._withUnsafeGuaranteedRef({ scope -> Bool in
                    guard scope.isWith, let objectRaw = scope.objectRaw else { return false }
                    return Unmanaged<JSObject>.fromOpaque(objectRaw)._withUnsafeGuaranteedRef { object in
                        guard isSimpleWithObject(object) else { return false }
                        let shape = object.shape
                        guard let index = shape.index(packed: packed) else { return false }
                        let property = shape.property(at: index)
                        guard property.attributes.isData, property.attributes.contains(.writable),
                            case .string(let key) = shape.key(at: index)
                        else { return false }
                        object.replaceCachedData(at: property.slot, of: key, value)
                        return true
                    }
                })
            {
                return
            }
            if distance == 1, packed.length > 0,
                Unmanaged<JSScope>.fromOpaque(scopeRaw)._withUnsafeGuaranteedRef({ scope -> Bool in
                    guard scope.isWith, let parentRaw = scope.parentRaw else { return false }
                    return Unmanaged<JSScope>.fromOpaque(parentRaw)._withUnsafeGuaranteedRef { parent in
                        guard parent.objectRaw == nil else { return false }
                        var written = false
                        _ = parent.withBinding(
                            packed: packed,
                            name: variable.pointee.identifier.name
                        ) { binding in
                            guard binding.initialized, binding.mutable else { return }
                            binding.value = value
                            written = true
                        }
                        return written
                    }
                })
            {
                return
            }
        }
        let holder = try holder(reference, variable, frame)
        try writeBinding(variable.pointee.identifier, value, inRaw: holder)
    }

    @inline(never)
    func resolveVariable(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        register(1, frame, pc).store(try resolve(variable(2, frame, pc), frame))
    }

    @inline(never)
    func resolveAndGetVariable(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let variable = variable(3, frame, pc)
        let reference = try resolve(variable, frame)
        register(2, frame, pc).store(reference)
        register(1, frame, pc).store(try read(variable, reference, frame))
    }

    @inline(never)
    func setResolvedVariable(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let reference = register(2, frame, pc).pointee
        try write(register(3, frame, pc).pointee, to: variable(1, frame, pc), reference, frame)
    }

    /// An instruction that adds or subtracts one.
    @inline(never)
    func updateVariable(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        let opcode = begin(frame, pc)
        let variable = variable(2, frame, pc)
        let keepsOld = opcode == .postIncrementVariable || opcode == .postDecrementVariable
        let delta: Double = opcode == .incrementVariable || opcode == .postIncrementVariable ? 1 : -1
        if let binding = variable.cache.binding(from: frame.pointee.scope, self), binding.pointee.mutable,
            case .number(let old) = binding.pointee.value
        {
            binding.pointee.value = .number(old + delta)
            return register(1, frame, pc).store(.number(keepsOld ? old : old + delta))
        }
        let reference = try resolve(variable, frame)
        let (old, new) = try updated(try read(variable, reference, frame), by: delta)
        try write(new, to: variable, reference, frame)
        register(1, frame, pc).store(keepsOld ? old : new)
    }

    @inline(never)
    func initializeVariable(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        let value = register(2, frame, pc).pointee
        _ = frame.pointee.environment.withBinding(named: variable(1, frame, pc).pointee.identifier) {
            $0.value = value
            $0.flags = JSScope.Binding.Flags(
                rawValue: $0.flags.rawValue | JSScope.Binding.Flags.initialized.rawValue
            )
        }
    }

    @inline(never)
    func hoistFunction(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        let name = bytecode(of: frame).names[pc[1]].pointee.text.text
        varScope(of: frame.pointee.environment).declare(name, register(2, frame, pc).pointee)
    }

    @inline(never)
    func hoistGlobalFunction(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let name = JSPropertyKey.string(bytecode(of: frame).names[pc[1]].pointee.text)
        _ = try set(globalObject, name, register(2, frame, pc).pointee, receiver: .object(globalObject))
    }

    @inline(never)
    func deleteVariable(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let identifier = variable(2, frame, pc).pointee.identifier
        let deleted = try deleteIdentifier(identifier, in: frame.pointee.environment)
        register(1, frame, pc).store(.boolean(deleted))
    }

    /// An instruction that reads what an outer function or the module provides.
    @inline(never)
    func getOuterValue(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        let opcode = begin(frame, pc)
        let scope = frame.pointee.environment
        let value: JSValue
        switch opcode {
        case .getOuterThis: value = try thisValue(in: scope)
        case .getOuterNewTarget: value = newTarget(in: scope)
        default: value = try importMeta(in: scope)
        }
        register(1, frame, pc).store(value)
    }

    /// Fails where a derived constructor uses `this` that it does not have yet.
    @inline(never)
    func checkThis(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        guard !(frame.pointee.registers + JSBytecode.thisRegister).isObject else { return }
        throw JSInterpreter.missingThis
    }

    // MARK: Records

    // A frame holds one reference to its innermost record while `scopeDepth` is not zero. The record
    // around the function belongs to the function.

    @inline(__always)
    func makePooledScope(_ environment: JSBlockEnvironment, parent: JSScope) -> JSScope {
        let scope: JSScope
        if let recycled = JSThreadHeap.takeScope() {
            recycled.enter(parent)
            scope = recycled
        } else {
            scope = makeScope(parent: parent)
        }
        setStaticLayout(scope, environment.layout)
        scope.install(environment.names)
        if environment.holdsVariables {
            scope.isVarScope = true
            scope.varScopeRaw = scope.reference
        }
        return scope
    }

    /// Enters the record of a function that needs one.
    @inline(never)
    func enterEnvironment(_ frame: JSFramePointer, newTarget: JSObject?) {
        guard let environment = bytecode(of: frame).environment else { return }
        let scope = makePooledScope(environment.pointee.block, parent: frame.pointee.environment)
        scope.isVarScope = true
        scope.varScopeRaw = scope.reference
        if bytecode(of: frame).entry.isDerived {
            scope.awaitsSuper = true
        } else if environment.pointee.holdsReceiver {
            scope.thisValue = frame.pointee.registers[JSBytecode.thisRegister]
        }
        if environment.pointee.holdsFunction {
            if case .object(let function) = frame.pointee.registers[JSBytecode.functionRegister] {
                scope.function = function
            }
            scope.newTarget = newTarget
        }
        enter(scope, frame)
    }

    @inline(__always)
    private func enter(_ scope: JSScope, _ frame: JSFramePointer) {
        // The new record holds the one around it.
        if frame.pointee.scopeDepth > 0 { Unmanaged<JSScope>.fromOpaque(frame.pointee.scope).release() }
        frame.pointee.scope = Unmanaged.passRetained(scope).toOpaque()
        frame.pointee.scopeDepth += 1
    }

    @inline(never)
    func pushScope(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        let block = bytecode(of: frame).blocks[pc[1]]
        enter(makePooledScope(block.pointee, parent: frame.pointee.environment), frame)
    }

    @inline(never)
    func pushWith(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        let operand = register(1, frame, pc)
        let target: JSObject
        if let object = operand.unretainedObject {
            target = object.takeUnretainedValue()
        } else {
            target = try toObject(operand.pointee)
        }
        let scope: JSScope
        if let recycled = JSThreadHeap.takeScope() {
            recycled.enter(JSScope.record(of: frame.pointee.scope))
            scope = recycled
        } else {
            scope = makeScope(parent: JSScope.record(of: frame.pointee.scope))
        }
        scope.object = target
        scope.isWith = true
        scope.hasWith = true
        enter(scope, frame)
    }

    @inline(never)
    func popScope(_ frame: JSFramePointer) throws { leaveScope(frame) }

    @inline(__always)
    private func leaveScope(_ frame: JSFramePointer) {
        let scope = Unmanaged<JSScope>.fromOpaque(frame.pointee.scope)
        frame.pointee.scopeDepth -= 1
        // Closing the context empties the records of functions that still run.
        let parentRaw = scope._withUnsafeGuaranteedRef { $0.parentRaw } ?? globalObjectScope.reference
        frame.pointee.scope = parentRaw
        if frame.pointee.scopeDepth > 0 { _ = Unmanaged<JSScope>.fromOpaque(parentRaw).retain() }
        if scope._withUnsafeGuaranteedRef({ !$0.registeredInRealm && $0.resources.isEmpty }),
            scope.isOnlyReference
        {
            JSThreadHeap.keepScopeUnmanaged(scope)
        } else {
            scope.release()
        }
    }

    @inline(never)
    func copyScope(_ frame: JSFramePointer) throws {
        let scope = frame.pointee.environment
        // Nothing else can reach a record that is not registered.
        guard scope.registeredInRealm else { return }
        let copyRef: Unmanaged<JSScope>
        if let recycled = JSThreadHeap.takeScopeUnmanaged() {
            recycled._withUnsafeGuaranteedRef { $0.enter(scope.parent) }
            copyRef = recycled
        } else {
            copyRef = .passRetained(makeScope(parent: scope.parent))
        }
        copyRef._withUnsafeGuaranteedRef { copy in
            copy.layoutID = scope.layoutID
            copy.hasDynamicLayout = scope.hasDynamicLayout
            copy.copyBindings(of: scope)
        }
        frame.pointee.scope = copyRef.toOpaque()
        Unmanaged.passUnretained(scope).release()
    }

    /// Leaves the records of a function that ends, wherever it does.
    @inline(never)
    func leaveScopes(_ frame: JSFramePointer) {
        while frame.pointee.scopeDepth > 0 { leaveScope(frame) }
    }

    /// Leaves the records that a function has entered since it had `depth` of them.
    func leaveScopes(_ frame: JSFramePointer, downTo depth: Int32) {
        while frame.pointee.scopeDepth > depth { leaveScope(frame) }
    }
}

extension UnsafeMutablePointer<JSEnvironmentSite> {
    @inline(__always)
    var cache: UnsafeMutablePointer<JSEnvironmentCache> {
        UnsafeMutableRawPointer(self).assumingMemoryBound(to: JSEnvironmentCache.self)
    }
}
