/// What `JSInterpreter.execute` leaves to other functions. They run once for an instruction and find its
/// operands in the frame, so a call passes two pointers and the loop needs no room for the values.
extension JSInterpreter {
    /// Records which instruction runs, before anything can throw or run a script.
    @inline(__always)
    func begin(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) -> JSOpcode {
        frame.pointee.instruction = pc
        if executionState.pointee.hasUnwinding { endUnwinding() }
        return unsafeBitCast(UInt8(truncatingIfNeeded: pc.pointee), to: JSOpcode.self)
    }

    @inline(__always)
    func register(_ index: Int, _ frame: JSFramePointer, _ pc: UnsafePointer<Int32>)
        -> UnsafeMutablePointer<JSValue>
    {
        pc.register(index, UnsafeMutableRawPointer(frame.pointee.registers))
    }

    /// The right operand of an instruction in one of its two forms.
    @inline(__always)
    func rightOperand(
        _ index: Int,
        isNumber: Bool,
        _ frame: JSFramePointer,
        _ pc: UnsafePointer<Int32>
    ) -> UnsafePointer<JSValue> {
        guard isNumber else { return UnsafePointer(register(index, frame, pc)) }
        return pc.constant(index, UnsafeRawPointer(bytecode(of: frame).constants))
    }

    @inline(__always)
    func bytecode(of frame: JSFramePointer) -> JSBytecode {
        unsafeDowncast(frame.pointee.code.takeUnretainedValue(), to: JSBytecode.self)
    }

    /// The text of a constant that is a string.
    @inline(__always)
    func text(_ index: Int, _ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) -> JSString {
        guard case .string(let text) = rightOperand(index, isNumber: true, frame, pc).pointee else {
            preconditionFailure("the constant is a string")
        }
        return text
    }

    private static let prototypePacked = "prototype".packedASCII.unsafelyUnwrapped

    /// Fast path for `instanceof` when `constructor` inherits `Function.prototype[Symbol.hasInstance]`
    /// directly without proxies, bound functions, or own/inherited symbol overrides.
    /// Returns `1` for true, `0` for false, or `-1` when the general slow path must run.
    @inline(__always)
    func tryOrdinaryInstanceOf(_ value: JSObject, _ constructor: JSObject) -> Int8 {
        // Lazy properties are strictly string keys (length/name/prototype/stack), never symbols.
        guard !constructor.isProxy, constructor.isCallable, constructor.hostProperties?.value == nil,
            !constructor.shape.flags.contains(.hasSymbols)
        else { return -1 }
        if let native = constructor.asFunction?.native, case .bound = native.callee { return -1 }
        // Verify prototype chain up to Function.prototype has no Symbol.hasInstance override or proxy.
        var meta = constructor.prototypeRef?.takeUnretainedValue()
        var metaRemaining = 8
        while let current = meta {
            if current === functionPrototype { break }
            guard metaRemaining > 0, !current.isProxy, current.hostProperties?.value == nil,
                !current.shape.flags.contains(.hasSymbols)
            else { return -1 }
            metaRemaining -= 1
            meta = current.prototypeRef?.takeUnretainedValue()
        }
        guard meta === functionPrototype, !functionPrototype.isProxy,
            case .object(let expected)? = constructor.ownData(packed: Self.prototypePacked)
        else { return -1 }
        var current = value.prototypeRef?.takeUnretainedValue()
        var remaining = 128
        if value.isProxy { return -1 }
        while let candidate = current {
            if candidate === expected { return 1 }
            guard remaining > 0, !candidate.isProxy else { return -1 }
            remaining -= 1
            current = candidate.prototypeRef?.takeUnretainedValue()
        }
        return 0
    }

    /// An instruction that stores the result of a binary operator.
    @inline(never)
    func applyBinary(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        let (operation, isNumber) = begin(frame, pc).binaryOperator
        try applyBinary(
            operation,
            register(2, frame, pc),
            rightOperand(3, isNumber: isNumber, frame, pc),
            into: register(1, frame, pc)
        )
    }

    /// The comparison of an instruction, before a negated form negates it.
    @inline(never)
    func compareValues(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> Bool {
        let opcode = begin(frame, pc)
        let (operation, isNumber) = opcode.binaryOperator
        let left = opcode.storesResult ? 2 : 1
        let result = try applyBinary(
            operation,
            register(left, frame, pc).pointee,
            rightOperand(left + 1, isNumber: isNumber, frame, pc).pointee
        )
        return JSInterpreter.toBoolean(result)
    }

    /// An instruction that stores the result of a unary operator.
    @inline(never)
    func applyUnary(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        let opcode = begin(frame, pc)
        let operand = register(2, frame, pc).pointee
        let result: JSValue
        switch opcode {
        case .toNumeric: result = try toNumeric(operand)
        case .toNumber: result = .number(try toNumber(operand))
        case .negate: result = try applyUnary(.minus, to: operand)
        case .bitwiseNot: result = try applyUnary(.bitwiseNot, to: operand)
        case .typeOf: result = .string(JSInterpreter.typeName(of: operand))
        default: preconditionFailure("\(opcode) has no unary operator")
        }
        register(1, frame, pc).store(result)
    }

    /// An instruction that adds or subtracts one.
    @inline(never)
    func updateRegister(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        switch begin(frame, pc) {
        case .increment: _ = try update(register(1, frame, pc), by: 1)
        case .decrement: _ = try update(register(1, frame, pc), by: -1)
        case .postIncrement: register(1, frame, pc).store(try update(register(2, frame, pc), by: 1))
        case .postDecrement: register(1, frame, pc).store(try update(register(2, frame, pc), by: -1))
        case let opcode: preconditionFailure("\(opcode) updates no register")
        }
    }

    /// The charge of a loop that reaches the next poll or the end of the budget.
    @inline(never)
    func chargeLoop(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        try step(count: Int(pc[2]))
    }

    @inline(never)
    func throwNameError(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> Never {
        let opcode = begin(frame, pc)
        let name = text(1, frame, pc)
        if opcode == .throwReferenceError { throw JSError.reference(name.text) }
        if opcode == .throwConstantAssignment {
            throw JSError.type("assignment to constant variable '\(name.text)'")
        }
        throw JSError.reference("cannot access '\(name.text)' before initialization")
    }

    @inline(never)
    func newObjectFast(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) {
        _ = begin(frame, pc)
        let object: JSObject
        if let pooled = realm.takeOrdinaryObject(
            prototype: objectPrototype,
            shape: realm.shapes.root(.ordinary)
        ) {
            realm.add(pooled)
            object = pooled
        } else {
            object = makeObject()
        }
        let reserved = Int(pc[2])
        if reserved > 0 { object.reserveSlots(reserved) }
        let target = register(1, frame, pc)
        if !target.isPlain { target.end() }
        target.initialize(to: .object(object))
    }

    @inline(never)
    func newArrayFast(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) {
        _ = begin(frame, pc)
        let array: JSObject
        if let pooled = realm.takeArrayObject(
            prototype: arrayPrototype,
            shape: realm.shapes.root(.array)
        ) {
            realm.add(pooled)
            array = pooled
        } else {
            array = makeArray()
        }
        let count = Int(pc[3])
        if count > 0 {
            let window = register(2, frame, pc)
            array.moveElements(from: window, count: count)
            for index in 0..<count { (window + index).setUndefined() }
        }
        let target = register(1, frame, pc)
        if !target.isPlain { target.end() }
        target.initialize(to: .object(array))
    }

    @inline(never)
    func newObjectFromPlanFast(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) {
        _ = begin(frame, pc)
        let plan = bytecode(of: frame).plans[pc[4]]
        let window = register(2, frame, pc)
        let count = plan.pointee.count
        let slotClass = plan.pointee.slotClass
        let slots = JSSlotBuffer.allocate(slotClass)
        if count <= 4 {
            for index in 0..<count {
                let source = window + index
                let destination = slots + index
                if source.isPlain {
                    destination.words.pointee = source.words.pointee
                } else {
                    destination.moveInitialize(from: source, count: 1)
                    source.setUndefined()
                }
            }
        } else {
            slots.moveInitialize(from: window, count: count)
            for index in 0..<count { (window + index).setUndefined() }
        }
        let object: JSObject
        if let shape = plan.pointee.shape.shape(in: realm.shapes) {
            if let pooled = realm.takeOrdinaryObject(
                prototype: objectPrototype,
                shape: shape,
                slots: slots,
                slotClass: slotClass
            ) {
                realm.add(pooled)
                object = pooled
            } else {
                object = makeObject(shape: shape, slots, slotClass)
            }
        } else {
            object = makeObject()
            plan.pointee.shape.define(slots, on: object)
            JSSlotBuffer.free(slots, slotClass)
        }
        if !plan.pointee.methods.isEmpty {
            for index in plan.pointee.methods {
                if case .object(let method) = object.storedValues[index] { method.homeObject = object }
            }
        }
        let target = register(1, frame, pc)
        if !target.isPlain { target.end() }
        target.initialize(to: .object(object))
    }

    @inline(never)
    func appendSpreadFast(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        let target = register(1, frame, pc)
        let source = register(2, frame, pc)
        if target.isObject, source.isObject,
            let array = pristineArray(source.pointee, reading: 0),
            array.elements.isComplete
        {
            let copied = target.knownObject._withUnsafeGuaranteedRef { literal -> Bool in
                guard literal.kind == .array, literal.elements.isComplete else { return false }
                literal.appendElements(of: array, from: 0, count: array.elements.count)
                return true
            }
            if copied { return }
        }
        try appendSpread(frame, pc)
    }
}

extension JSOpcode {
    /// Whether the first operand of a comparison is the register for its result.
    fileprivate var storesResult: Bool {
        switch self {
        case .less, .greater, .lessOrEqual, .greaterOrEqual: true
        default: false
        }
    }

    /// The operator of an instruction for two operands, and whether the right one is a number constant.
    fileprivate var binaryOperator: (JSBinaryOperator, isNumber: Bool) {
        switch self {
        case .add: (.add, false)
        case .subtract: (.subtract, false)
        case .multiply: (.multiply, false)
        case .divide: (.divide, false)
        case .remainder: (.remainder, false)
        case .power: (.power, false)
        case .bitwiseAnd: (.bitwiseAnd, false)
        case .bitwiseOr: (.bitwiseOr, false)
        case .bitwiseXor: (.bitwiseXor, false)
        case .leftShift: (.leftShift, false)
        case .rightShift: (.rightShift, false)
        case .unsignedRightShift: (.unsignedRightShift, false)
        case .addNumber: (.add, true)
        case .subtractNumber: (.subtract, true)
        case .multiplyNumber: (.multiply, true)
        case .divideNumber: (.divide, true)
        case .remainderNumber: (.remainder, true)
        case .bitwiseAndNumber: (.bitwiseAnd, true)
        case .bitwiseOrNumber: (.bitwiseOr, true)
        case .bitwiseXorNumber: (.bitwiseXor, true)
        case .leftShiftNumber: (.leftShift, true)
        case .rightShiftNumber: (.rightShift, true)
        case .unsignedRightShiftNumber: (.unsignedRightShift, true)
        case .less, .jumpIfLess, .jumpIfNotLess: (.lessThan, false)
        case .greater, .jumpIfGreater, .jumpIfNotGreater: (.greaterThan, false)
        case .lessOrEqual, .jumpIfLessOrEqual, .jumpIfNotLessOrEqual: (.lessThanOrEqual, false)
        case .greaterOrEqual, .jumpIfGreaterOrEqual, .jumpIfNotGreaterOrEqual: (.greaterThanOrEqual, false)
        case .jumpIfLessNumber, .jumpIfNotLessNumber: (.lessThan, true)
        case .jumpIfGreaterNumber, .jumpIfNotGreaterNumber: (.greaterThan, true)
        case .jumpIfLessOrEqualNumber, .jumpIfNotLessOrEqualNumber: (.lessThanOrEqual, true)
        case .jumpIfGreaterOrEqualNumber, .jumpIfNotGreaterOrEqualNumber: (.greaterThanOrEqual, true)
        case .looselyEqual: (.looselyEqual, false)
        case .looselyNotEqual: (.looselyNotEqual, false)
        case .instanceOf: (.instanceOf, false)
        case .isIn: (.inOperator, false)
        default: preconditionFailure("\(self) has no binary operator")
        }
    }
}
