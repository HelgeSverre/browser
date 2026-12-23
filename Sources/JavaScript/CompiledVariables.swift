/// A name in an environment record, resolved from the frame's current record.
///
/// The distance and slot are cached against the layout of the starting record, as
/// `JSIdentifier` does for evaluated code. A record that compiled code created keeps each
/// name in one bucket, which is read directly. In any other record the slot's key is
/// checked on every use.
final class JSEnvironmentName {
    private struct Cache {
        /// The starting layout from which the name is in a record with fixed buckets.
        var fixedStart: UnsafeMutableRawPointer?
        var startLayout: UnsafeMutableRawPointer?
        var targetLayout: UnsafeMutableRawPointer?
        var distance = 0
        var slot = -1
        var epoch: UInt64 = 0
        /// The starting layout from which the name is known to need the general lookup.
        var generalLayout: UnsafeMutableRawPointer?
        var generalEpoch: UInt64 = 0
        /// The slot of the global object's property when no environment record has the name.
        var globalSlot = -1
    }

    let identifier: JSIdentifier
    private let packed: PackedASCII
    private let cache: UnsafeMutablePointer<Cache>

    init(_ name: String) {
        identifier = JSIdentifier(name)
        packed = identifier.packed ?? PackedASCII()
        cache = .allocate(capacity: 1)
        cache.initialize(to: Cache())
    }

    deinit { cache.deallocate() }

    /// The initialized binding, or nil when the general lookup has to decide.
    @inline(__always)
    func binding(_ interpreter: JSInterpreter, _ frame: JSFramePointer) -> UnsafeMutablePointer<
        JSScope.Binding
    >? {
        if let fixedStart = cache.pointee.fixedStart,
            let binding = JSScope.fixedBinding(
                from: frame.pointee.scope,
                startLayout: fixedStart,
                distance: cache.pointee.distance,
                targetLayout: cache.pointee.targetLayout.unsafelyUnwrapped,
                slot: cache.pointee.slot
            ), binding.pointee.initialized
        {
            assert(isInFixedBucket(binding, frame))
            return binding
        }
        return checkedBinding(interpreter, frame)
    }

    /// Whether the cached bucket of the cached record holds this name at `binding`.
    private func isInFixedBucket(_ binding: UnsafeMutablePointer<JSScope.Binding>, _ frame: JSFramePointer)
        -> Bool
    {
        var record = frame.pointee.environment
        for _ in 0..<cache.pointee.distance {
            guard let parent = record.parent else { return false }
            record = parent
        }
        return record.bindings.slotIndex(for: packed) == cache.pointee.slot
            && record.bindings.bindingPointer(slot: cache.pointee.slot, expecting: packed) == binding
    }

    /// The binding of a record whose buckets are not fixed, or that has to be resolved.
    private func checkedBinding(_ interpreter: JSInterpreter, _ frame: JSFramePointer)
        -> UnsafeMutablePointer<JSScope.Binding>?
    {
        var current = Unmanaged.passUnretained(frame.pointee.environment)
        guard let startLayout = cache.pointee.startLayout, cache.pointee.epoch == interpreter.bindingEpoch,
            current._withUnsafeGuaranteedRef({ $0.layoutID }) == startLayout
        else {
            if let generalLayout = cache.pointee.generalLayout,
                cache.pointee.generalEpoch == interpreter.bindingEpoch,
                current._withUnsafeGuaranteedRef({ $0.layoutID }) == generalLayout
            {
                return nil
            }
            return resolve(interpreter, frame)
        }
        for _ in 0..<cache.pointee.distance {
            guard let parent = current._withUnsafeGuaranteedRef({ $0.parentRaw }) else {
                return resolve(interpreter, frame)
            }
            current = Unmanaged<JSScope>.fromOpaque(parent)
        }
        return current._withUnsafeGuaranteedRef { scope in
            guard scope.layoutID == cache.pointee.targetLayout,
                let binding = scope.bindings.bindingPointer(slot: cache.pointee.slot, expecting: packed)
            else { return resolve(interpreter, frame) }
            return binding
        }
    }

    /// The own data property of the global object that the name refers to, after `binding`
    /// has returned nil. Nil when the general lookup has to decide.
    @inline(__always)
    func globalValue(_ interpreter: JSInterpreter, _ frame: JSFramePointer) -> JSValue? {
        guard cache.pointee.globalSlot >= 0, let generalLayout = cache.pointee.generalLayout,
            cache.pointee.generalEpoch == interpreter.bindingEpoch,
            JSScope.layoutID(of: frame.pointee.scope) == generalLayout
        else { return nil }
        if let value = interpreter.globalObject.storage.dataValue(
            slot: cache.pointee.globalSlot,
            expecting: packed
        ) {
            return value
        }
        // The property table has changed, or the property is not plain data.
        cache.pointee.generalLayout = nil
        return nil
    }

    @inline(never)
    private func resolve(_ interpreter: JSInterpreter, _ frame: JSFramePointer) -> UnsafeMutablePointer<
        JSScope.Binding
    >? {
        cache.pointee.startLayout = nil
        cache.pointee.fixedStart = nil
        guard let packed = identifier.packed else { return nil }
        let start = frame.pointee.environment
        guard let layout = start.layoutID, !start.hasDynamicLayout, !start.hasWith else { return nil }
        var current = start
        var steps = 0
        while true {
            if current.hasDynamicLayout { return nil }
            if current.objectRaw != nil {
                cache.pointee.generalLayout = layout
                cache.pointee.generalEpoch = interpreter.bindingEpoch
                let isGlobal = current === interpreter.globalObjectScope
                cache.pointee.globalSlot =
                    isGlobal ? interpreter.globalObject.storage.slotIndex(for: packed) ?? -1 : -1
                return nil
            }
            if let index = current.bindings.slotIndex(for: packed) {
                guard let target = current.layoutID,
                    let binding = current.bindings.bindingPointer(slot: index, expecting: packed)
                else { return nil }
                cache.pointee.startLayout = layout
                cache.pointee.targetLayout = target
                cache.pointee.distance = steps
                cache.pointee.slot = index
                cache.pointee.epoch = interpreter.bindingEpoch
                // No record below one with fixed buckets can gain or lose a name.
                if current.hasFixedLayout(target) { cache.pointee.fixedStart = layout }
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
}

/// A variable that an assignment, an update or a pattern can name.
class JSCompiledVariable {
    /// Resolves the reference before its new value is computed. Only an environment
    /// lookup can observe the difference.
    func resolve(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> UnsafeMutableRawPointer? {
        nil
    }

    func read(
        _ interpreter: JSInterpreter,
        _ frame: JSFramePointer,
        _ holder: UnsafeMutableRawPointer?
    ) throws -> JSValue {
        preconditionFailure("abstract variable")
    }

    func write(
        _ value: JSValue,
        _ interpreter: JSInterpreter,
        _ frame: JSFramePointer,
        _ holder: UnsafeMutableRawPointer?
    ) throws {
        preconditionFailure("abstract variable")
    }
}

final class JSRegisterVariable: JSCompiledVariable {
    let index: Int
    /// The name of a constant, which every assignment rejects.
    let constant: String?

    init(_ index: Int, constant: String?) {
        self.index = index
        self.constant = constant
    }

    override func read(
        _ interpreter: JSInterpreter,
        _ frame: JSFramePointer,
        _ holder: UnsafeMutableRawPointer?
    ) throws -> JSValue {
        frame.pointee.registers[index]
    }

    override func write(
        _ value: JSValue,
        _ interpreter: JSInterpreter,
        _ frame: JSFramePointer,
        _ holder: UnsafeMutableRawPointer?
    ) throws {
        if let constant { throw JSError.type("assignment to constant variable '\(constant)'") }
        (frame.pointee.registers + index).store(value)
    }
}

/// A lexical name used in its own function before its declaration has run.
final class JSUninitializedVariable: JSCompiledVariable {
    let name: String

    init(_ name: String) { self.name = name }

    override func read(
        _ interpreter: JSInterpreter,
        _ frame: JSFramePointer,
        _ holder: UnsafeMutableRawPointer?
    ) throws -> JSValue {
        throw JSError.reference("cannot access '\(name)' before initialization")
    }

    override func write(
        _ value: JSValue,
        _ interpreter: JSInterpreter,
        _ frame: JSFramePointer,
        _ holder: UnsafeMutableRawPointer?
    ) throws {
        throw JSError.reference("cannot access '\(name)' before initialization")
    }
}

final class JSEnvironmentVariable: JSCompiledVariable {
    /// Marks a reference that the cached binding resolves.
    fileprivate static var cached: UnsafeMutableRawPointer? { UnsafeMutableRawPointer(bitPattern: 8) }
    let name: JSEnvironmentName

    init(_ name: String) { self.name = JSEnvironmentName(name) }

    @inline(__always)
    override func resolve(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws
        -> UnsafeMutableRawPointer?
    {
        if name.binding(interpreter, frame) != nil { return Self.cached }
        return try lookup(interpreter, frame)
    }

    @inline(never)
    private func lookup(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws
        -> UnsafeMutableRawPointer?
    {
        try interpreter.lookupRaw(name.identifier, in: frame.pointee.environment)
    }

    override func read(
        _ interpreter: JSInterpreter,
        _ frame: JSFramePointer,
        _ holder: UnsafeMutableRawPointer?
    ) throws -> JSValue {
        var holder = holder
        if holder == Self.cached {
            if let binding = name.binding(interpreter, frame) { return binding.pointee.value }
            holder = try lookup(interpreter, frame)
        }
        guard let holder else {
            throw JSError.reference("'\(name.identifier.name)' is not defined")
        }
        return try interpreter.readBindingForAssignment(
            name.identifier,
            in: Unmanaged<JSScope>.fromOpaque(holder).takeUnretainedValue()
        )
    }

    override func write(
        _ value: JSValue,
        _ interpreter: JSInterpreter,
        _ frame: JSFramePointer,
        _ holder: UnsafeMutableRawPointer?
    ) throws {
        var holder = holder
        if holder == Self.cached {
            if let binding = name.binding(interpreter, frame), binding.pointee.mutable {
                binding.pointee.value = value
                return
            }
            holder = try lookup(interpreter, frame)
        }
        try interpreter.writeBinding(name.identifier, value, inRaw: holder)
    }
}

// MARK: Reads

final class JSConstant: JSCompiledExpression {
    let constant: JSValue

    init(_ constant: JSValue) { self.constant = constant }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue { constant }

    override func number(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> Double? {
        if case .number(let number) = constant { return number }
        return interpreter.operand(constant)
    }

    override func discard(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws {}

    override func plainNumber(_ interpreter: JSInterpreter, _ frame: JSFramePointer) -> Double? {
        if case .number(let number) = constant { return number }
        return nil
    }
}

final class JSRegisterRead: JSCompiledExpression {
    let index: Int

    init(_ index: Int) { self.index = index }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        frame.pointee.registers[index]
    }

    override func number(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> Double? {
        if case .number(let number) = frame.pointee.registers[index] { return number }
        return interpreter.operand(frame.pointee.registers[index])
    }

    override func test(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> Bool {
        if case .boolean(let value) = frame.pointee.registers[index] { return value }
        return JSInterpreter.toBoolean(frame.pointee.registers[index])
    }

    override func discard(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws {}

    override func storage(_ interpreter: JSInterpreter, _ frame: JSFramePointer) -> UnsafeMutablePointer<
        JSValue
    >? {
        frame.pointee.registers + index
    }

    override func plainNumber(_ interpreter: JSInterpreter, _ frame: JSFramePointer) -> Double? {
        if case .number(let number) = frame.pointee.registers[index] { return number }
        return nil
    }
}

final class JSUninitializedRead: JSCompiledExpression {
    let name: String

    init(_ name: String) { self.name = name }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        throw JSError.reference("cannot access '\(name)' before initialization")
    }
}

final class JSEnvironmentRead: JSCompiledExpression {
    let name: JSEnvironmentName

    init(_ name: String) { self.name = JSEnvironmentName(name) }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        if let binding = name.binding(interpreter, frame) { return binding.pointee.value }
        if let value = name.globalValue(interpreter, frame) { return value }
        return try interpreter.readIdentifier(name.identifier, in: frame.pointee.environment)
    }

    @inline(__always)
    override func number(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> Double? {
        if let binding = name.binding(interpreter, frame), case .number(let number) = binding.pointee.value {
            return number
        }
        return interpreter.operand(try value(interpreter, frame))
    }

    override func test(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> Bool {
        if let binding = name.binding(interpreter, frame), case .boolean(let value) = binding.pointee.value {
            return value
        }
        return JSInterpreter.toBoolean(try value(interpreter, frame))
    }

    @inline(__always)
    override func storage(_ interpreter: JSInterpreter, _ frame: JSFramePointer) -> UnsafeMutablePointer<
        JSValue
    >? {
        name.binding(interpreter, frame)?.valueStorage
    }

    @inline(__always)
    override func plainNumber(_ interpreter: JSInterpreter, _ frame: JSFramePointer) -> Double? {
        if let binding = name.binding(interpreter, frame), case .number(let number) = binding.pointee.value {
            return number
        }
        return nil
    }
}

/// `typeof name`, which accepts a name that is not defined.
final class JSTypeofName: JSCompiledExpression {
    let name: JSEnvironmentName

    init(_ name: String) { self.name = JSEnvironmentName(name) }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        if let binding = name.binding(interpreter, frame) {
            return .string(JSInterpreter.typeName(of: binding.pointee.value))
        }
        guard let holder = try interpreter.lookup(name.identifier, in: frame.pointee.environment) else {
            return .string("undefined")
        }
        return .string(JSInterpreter.typeName(of: try interpreter.readBinding(name.identifier, in: holder)))
    }
}

final class JSEnvironmentThis: JSCompiledExpression {
    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        try interpreter.thisValue(in: frame.pointee.environment)
    }
}

/// Syntax that stays with the syntax-tree evaluator. Every name it uses has an environment binding.
final class JSEvaluatedExpression: JSCompiledExpression {
    let expression: JSExpression

    init(_ expression: JSExpression) { self.expression = expression }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        try interpreter.evaluate(expression, in: frame.pointee.environment)
    }
}

/// A long operand chain checks the native stack at intervals.
final class JSStackCheck: JSCompiledExpression {
    let operand: JSCompiledExpression

    init(_ operand: JSCompiledExpression) { self.operand = operand }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        try interpreter.checkStack()
        return try operand.value(interpreter, frame)
    }
}

// MARK: Writes

final class JSRegisterAssignment: JSCompiledExpression {
    let index: Int
    let operand: JSCompiledExpression

    init(_ index: Int, _ operand: JSCompiledExpression) {
        self.index = index
        self.operand = operand
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        let value = try operand.value(interpreter, frame)
        (frame.pointee.registers + index).store(value)
        return value
    }

    override func discard(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws {
        (frame.pointee.registers + index).store(try operand.value(interpreter, frame))
    }
}

final class JSVariableAssignment: JSCompiledExpression {
    let variable: JSCompiledVariable
    let operand: JSCompiledExpression

    init(_ variable: JSCompiledVariable, _ operand: JSCompiledExpression) {
        self.variable = variable
        self.operand = operand
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        let holder = try variable.resolve(interpreter, frame)
        let value = try operand.value(interpreter, frame)
        try variable.write(value, interpreter, frame, holder)
        return value
    }
}

/// `name = value` for a name in an environment record.
final class JSEnvironmentAssignment: JSCompiledExpression {
    let variable: JSEnvironmentVariable
    let operand: JSCompiledExpression

    init(_ variable: JSEnvironmentVariable, _ operand: JSCompiledExpression) {
        self.variable = variable
        self.operand = operand
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        let holder = try variable.resolve(interpreter, frame)
        let value = try operand.value(interpreter, frame)
        try variable.write(value, interpreter, frame, holder)
        return value
    }

    override func discard(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws {
        let holder = try variable.resolve(interpreter, frame)
        try variable.write(try operand.value(interpreter, frame), interpreter, frame, holder)
    }
}

/// `register op= value` for a register that is not a constant.
final class JSRegisterCompoundAssignment: JSCompiledExpression {
    let index: Int
    let numeric: JSNumericOperation?
    let operation: JSBinaryOperator
    let operand: JSCompiledExpression

    init(_ index: Int, _ operation: JSBinaryOperator, _ operand: JSCompiledExpression) {
        self.index = index
        numeric = JSNumericOperation(operation)
        self.operation = operation
        self.operand = operand
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        let value = try result(interpreter, frame)
        // The operand can have assigned the register.
        (frame.pointee.registers + index).store(value)
        return value
    }

    override func discard(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws {
        (frame.pointee.registers + index).store(try result(interpreter, frame))
    }

    @inline(__always)
    private func result(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        if let numeric, case .number(let x) = frame.pointee.registers[index] {
            if let y = try operand.number(interpreter, frame) { return .number(numeric.apply(x, y)) }
            return try interpreter.applyBinary(operation, .number(x), interpreter.takeOperand())
        }
        let existing = frame.pointee.registers[index]
        let operand = try operand.value(interpreter, frame)
        return try interpreter.applyBinary(operation, existing, operand)
    }
}

/// `name op= value` for a name in an environment record.
final class JSEnvironmentCompoundAssignment: JSCompiledExpression {
    let variable: JSEnvironmentVariable
    let numeric: JSNumericOperation?
    let operation: JSBinaryOperator
    let operand: JSCompiledExpression

    init(_ variable: JSEnvironmentVariable, _ operation: JSBinaryOperator, _ operand: JSCompiledExpression) {
        self.variable = variable
        numeric = JSNumericOperation(operation)
        self.operation = operation
        self.operand = operand
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        if let numeric, let binding = variable.name.binding(interpreter, frame),
            case .number(let x) = binding.pointee.value
        {
            // The binding is found again, because the operand can run code.
            let value: JSValue
            if let y = try operand.number(interpreter, frame) {
                value = .number(numeric.apply(x, y))
            } else {
                value = try interpreter.applyBinary(operation, .number(x), interpreter.takeOperand())
            }
            try variable.write(value, interpreter, frame, JSEnvironmentVariable.cached)
            return value
        }
        let holder = try variable.resolve(interpreter, frame)
        let existing = try variable.read(interpreter, frame, holder)
        let operand = try operand.value(interpreter, frame)
        let value = try interpreter.applyBinary(operation, existing, operand)
        try variable.write(value, interpreter, frame, holder)
        return value
    }
}

final class JSVariableCompoundAssignment: JSCompiledExpression {
    let variable: JSCompiledVariable
    let operation: JSBinaryOperator
    let operand: JSCompiledExpression

    init(_ variable: JSCompiledVariable, _ operation: JSBinaryOperator, _ operand: JSCompiledExpression) {
        self.variable = variable
        self.operation = operation
        self.operand = operand
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        let holder = try variable.resolve(interpreter, frame)
        let existing = try variable.read(interpreter, frame, holder)
        let operand = try operand.value(interpreter, frame)
        let value = try interpreter.applyBinary(operation, existing, operand)
        try variable.write(value, interpreter, frame, holder)
        return value
    }
}

final class JSVariableLogicalAssignment: JSCompiledExpression {
    let variable: JSCompiledVariable
    let operation: JSAssignmentOperator
    let operand: JSCompiledExpression

    init(_ variable: JSCompiledVariable, _ operation: JSAssignmentOperator, _ operand: JSCompiledExpression) {
        self.variable = variable
        self.operation = operation
        self.operand = operand
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        let holder = try variable.resolve(interpreter, frame)
        let existing = try variable.read(interpreter, frame, holder)
        guard operation.assigns(over: existing) else { return existing }
        let value = try operand.value(interpreter, frame)
        try variable.write(value, interpreter, frame, holder)
        return value
    }
}

extension JSAssignmentOperator {
    /// Whether a logical assignment replaces the existing value.
    @inline(__always)
    func assigns(over existing: JSValue) -> Bool {
        switch self {
        case .logicalAndAssign: return JSInterpreter.toBoolean(existing)
        case .logicalOrAssign: return !JSInterpreter.toBoolean(existing)
        default: return JSInterpreter.isNullish(existing)
        }
    }
}

extension JSInterpreter {
    /// The old and new values of `++` or `--`, after `ToNumeric`.
    @inline(__always)
    func updated(_ value: JSValue, by delta: Double) throws -> (old: JSValue, new: JSValue) {
        if case .number(let number) = value { return (value, .number(number + delta)) }
        return try updatedSlowly(value, by: delta)
    }

    @inline(never)
    private func updatedSlowly(_ value: JSValue, by delta: Double) throws -> (old: JSValue, new: JSValue) {
        let old = try toNumeric(value)
        if case .bigInt(let integer) = old {
            return (old, .bigInt(try integer.adding(delta > 0 ? .one : -.one)))
        }
        return (old, .number(try toNumber(old) + delta))
    }
}

final class JSRegisterUpdate: JSCompiledExpression {
    let index: Int
    let delta: Double
    let prefix: Bool

    init(_ index: Int, delta: Double, prefix: Bool) {
        self.index = index
        self.delta = delta
        self.prefix = prefix
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        if case .number(let number) = frame.pointee.registers[index] {
            (frame.pointee.registers + index).store(.number(number + delta))
            return .number(prefix ? number + delta : number)
        }
        let (old, new) = try interpreter.updated(frame.pointee.registers[index], by: delta)
        (frame.pointee.registers + index).store(new)
        return prefix ? new : old
    }

    override func plainNumber(_ interpreter: JSInterpreter, _ frame: JSFramePointer) -> Double? {
        guard case .number(let number) = frame.pointee.registers[index] else { return nil }
        (frame.pointee.registers + index).initialize(to: .number(number + delta))
        return prefix ? number + delta : number
    }
}

final class JSEnvironmentUpdate: JSCompiledExpression {
    let variable: JSEnvironmentVariable
    let delta: Double
    let prefix: Bool

    init(_ variable: JSEnvironmentVariable, delta: Double, prefix: Bool) {
        self.variable = variable
        self.delta = delta
        self.prefix = prefix
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        if let binding = variable.name.binding(interpreter, frame), binding.pointee.mutable,
            case .number(let number) = binding.pointee.value
        {
            binding.pointee.value = .number(number + delta)
            return .number(prefix ? number + delta : number)
        }
        let holder = try variable.resolve(interpreter, frame)
        let (old, new) = try interpreter.updated(try variable.read(interpreter, frame, holder), by: delta)
        try variable.write(new, interpreter, frame, holder)
        return prefix ? new : old
    }

    @inline(__always)
    override func plainNumber(_ interpreter: JSInterpreter, _ frame: JSFramePointer) -> Double? {
        guard let binding = variable.name.binding(interpreter, frame), binding.pointee.mutable,
            case .number(let number) = binding.pointee.value
        else { return nil }
        binding.pointee.value = .number(number + delta)
        return prefix ? number + delta : number
    }
}

/// How a node reaches one of its operands. An operand that reads a variable, updates one in an
/// environment record or is a number is evaluated in place, which saves a dynamic call for the
/// operands that most nodes have. The node keeps the operand itself, and with it these
/// references.
enum JSOperand {
    case register(Int)
    case environment(Unmanaged<JSEnvironmentRead>)
    case update(Unmanaged<JSEnvironmentUpdate>)
    case constant(Double)
    case other(Unmanaged<JSCompiledExpression>)

    init(_ node: JSCompiledExpression) {
        if let read = node as? JSRegisterRead {
            self = .register(read.index)
        } else if let read = node as? JSEnvironmentRead {
            self = .environment(.passUnretained(read))
        } else if let update = node as? JSEnvironmentUpdate {
            self = .update(.passUnretained(update))
        } else if let constant = node as? JSConstant, case .number(let number) = constant.constant {
            self = .constant(number)
        } else {
            self = .other(.passUnretained(node))
        }
    }

    /// As `JSCompiledExpression.value`.
    @inline(__always)
    func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        switch self {
        case .register(let index): return frame.pointee.registers[index]
        case .environment(let read):
            return try read._withUnsafeGuaranteedRef { try $0.value(interpreter, frame) }
        case .update(let update):
            return try update._withUnsafeGuaranteedRef { try $0.value(interpreter, frame) }
        case .constant(let number): return .number(number)
        case .other(let node): return try node._withUnsafeGuaranteedRef { try $0.value(interpreter, frame) }
        }
    }

    /// As `JSCompiledExpression.storage`.
    @inline(__always)
    func storage(_ interpreter: JSInterpreter, _ frame: JSFramePointer) -> UnsafeMutablePointer<JSValue>? {
        switch self {
        case .register(let index): return frame.pointee.registers + index
        case .environment(let read): return read._withUnsafeGuaranteedRef { $0.storage(interpreter, frame) }
        case .update, .constant: return nil
        case .other(let node): return node._withUnsafeGuaranteedRef { $0.storage(interpreter, frame) }
        }
    }

    /// As `JSCompiledExpression.plainNumber`.
    @inline(__always)
    func plainNumber(_ interpreter: JSInterpreter, _ frame: JSFramePointer) -> Double? {
        switch self {
        case .register(let index):
            if case .number(let number) = frame.pointee.registers[index] { return number }
            return nil
        case .environment(let read):
            return read._withUnsafeGuaranteedRef { $0.plainNumber(interpreter, frame) }
        case .update(let update):
            return update._withUnsafeGuaranteedRef { $0.plainNumber(interpreter, frame) }
        case .constant(let number): return number
        case .other(let node): return node._withUnsafeGuaranteedRef { $0.plainNumber(interpreter, frame) }
        }
    }

    /// As `JSCompiledExpression.number`.
    @inline(__always)
    func number(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> Double? {
        switch self {
        case .register(let index):
            if case .number(let number) = frame.pointee.registers[index] { return number }
            return interpreter.operand(frame.pointee.registers[index])
        case .environment(let read):
            return try read._withUnsafeGuaranteedRef { try $0.number(interpreter, frame) }
        case .update(let update):
            return try update._withUnsafeGuaranteedRef { try $0.number(interpreter, frame) }
        case .constant(let number): return number
        case .other(let node): return try node._withUnsafeGuaranteedRef { try $0.number(interpreter, frame) }
        }
    }
}

final class JSVariableUpdate: JSCompiledExpression {
    let variable: JSCompiledVariable
    let delta: Double
    let prefix: Bool

    init(_ variable: JSCompiledVariable, delta: Double, prefix: Bool) {
        self.variable = variable
        self.delta = delta
        self.prefix = prefix
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        let holder = try variable.resolve(interpreter, frame)
        let (old, new) = try interpreter.updated(try variable.read(interpreter, frame, holder), by: delta)
        try variable.write(new, interpreter, frame, holder)
        return prefix ? new : old
    }
}

/// Gives a declared name its first value.
enum JSInitialization {
    case register(Int)
    /// A `let` or `const` binding of the frame's current environment.
    case lexical(JSIdentifier, mutable: Bool)
    /// A parameter or catch parameter of the frame's current environment.
    case parameter(JSIdentifier)

    @inline(__always)
    func store(_ value: JSValue, _ frame: JSFramePointer) {
        switch self {
        case .register(let index): (frame.pointee.registers + index).store(value)
        case .lexical(let identifier, let mutable):
            var value = value
            frame.pointee.environment.bindLexical(
                packed: identifier.packed,
                name: identifier.name,
                mutable: mutable,
                &value
            )
        case .parameter(let identifier):
            frame.pointee.environment.setBinding(named: identifier, JSScope.Binding(value: value))
        }
    }
}
