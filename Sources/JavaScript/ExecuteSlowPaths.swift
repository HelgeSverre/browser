/// What `JSInterpreter.execute` leaves to other functions. They run once for an instruction and find its
/// operands in the frame, so a call passes two pointers and the loop needs no room for the values.
extension JSInterpreter {
    /// Records which instruction runs, before anything can throw or run a script.
    @inline(__always)
    func begin(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) -> JSOpcode {
        frame.pointee.instruction = pc
        // An error that a function caught in the meantime is over.
        if executionState.pointee.hasUnwinding { sourceStack?.unwinding = nil }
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

    /// The charge of a call that reaches the next poll or the end of the budget.
    @inline(never)
    func chargeEntry(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        try step(count: bytecode(of: frame).entrySteps)
    }

    /// The charge of a loop that reaches the next poll or the end of the budget.
    @inline(never)
    func chargeLoop(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws {
        _ = begin(frame, pc)
        try step(count: Int(pc[2]))
    }

    @inline(never)
    func throwValue(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> Never {
        _ = begin(frame, pc)
        throw JSThrow(value: register(1, frame, pc).pointee)
    }

    @inline(never)
    func throwNameError(_ frame: JSFramePointer, _ pc: UnsafePointer<Int32>) throws -> Never {
        let opcode = begin(frame, pc)
        let name = text(1, frame, pc)
        if opcode == .throwConstantAssignment {
            throw JSError.type("assignment to constant variable '\(name.text)'")
        }
        throw JSError.reference("cannot access '\(name.text)' before initialization")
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
