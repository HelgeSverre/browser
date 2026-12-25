extension JSInterpreter {
    /// Runs the `JSBytecode` of a frame and returns the value of its function.
    ///
    /// The common case of each instruction is here and works on numbers and other plain values. All
    /// else is in the functions of `ExecuteSlowPaths.swift`, which find their operands through the
    /// instruction. A local `JSValue`, array or `defer` here would cost every instruction, because it
    /// makes the compiler keep more state on the native stack and count references.
    @inline(never)
    func execute(_ frame: JSFramePointer) throws -> JSValue {
        let state = executionState
        let registers = UnsafeMutableRawPointer(frame.pointee.registers)
        let constants: UnsafeRawPointer
        var pc: UnsafePointer<Int32>
        let entrySteps: Int
        // Whoever pushed the frame keeps the code.
        (constants, pc, entrySteps) = frame.pointee.code._withUnsafeGuaranteedRef { code in
            let code = unsafeDowncast(code, to: JSBytecode.self)
            return (UnsafeRawPointer(code.constants), UnsafePointer(code.words), code.entrySteps)
        }
        let remaining = state.pointee.stepsRemaining
        if remaining & 63 >= entrySteps {
            state.pointee.stepsRemaining = remaining &- entrySteps
        } else {
            try chargeEntry(frame, pc)
        }
        while true {
            // `JSBytecode.defect` accepts no other byte, and the operands of each case are the ones that
            // `JSOpcode.format` lists.
            switch unsafeBitCast(UInt8(truncatingIfNeeded: pc.pointee), to: JSOpcode.self) {
            // MARK: Moves
            case .loadConstant:
                try pc.register(1, registers).copy(pc.constant(2, constants))
                pc += 3
            case .loadUndefined:
                try pc.register(1, registers).storeUndefined()
                pc += 2
            case .loadNull:
                try pc.register(1, registers).storeNull()
                pc += 2
            case .loadTrue:
                try pc.register(1, registers).storeBoolean(true)
                pc += 2
            case .loadFalse:
                try pc.register(1, registers).storeBoolean(false)
                pc += 2
            case .move:
                try pc.register(1, registers).copy(UnsafePointer(pc.register(2, registers)))
                pc += 3
            case .throwUninitialized, .throwConstantAssignment: try throwNameError(frame, pc)

            // MARK: Arithmetic
            case .add:
                try combine(.add, pc, registers, frame)
                pc += 4
            case .subtract:
                try combine(.subtract, pc, registers, frame)
                pc += 4
            case .multiply:
                try combine(.multiply, pc, registers, frame)
                pc += 4
            case .divide:
                try combine(.divide, pc, registers, frame)
                pc += 4
            case .remainder:
                try combine(.remainder, pc, registers, frame)
                pc += 4
            case .bitwiseAnd:
                try combine(.bitwiseAnd, pc, registers, frame)
                pc += 4
            case .bitwiseOr:
                try combine(.bitwiseOr, pc, registers, frame)
                pc += 4
            case .bitwiseXor:
                try combine(.bitwiseXor, pc, registers, frame)
                pc += 4
            case .leftShift:
                try combine(.leftShift, pc, registers, frame)
                pc += 4
            case .rightShift:
                try combine(.rightShift, pc, registers, frame)
                pc += 4
            case .unsignedRightShift:
                try combine(.unsignedRightShift, pc, registers, frame)
                pc += 4
            case .power, .instanceOf, .isIn:
                try applyBinary(frame, pc)
                pc += 4
            case .addNumber:
                try combineNumber(.add, pc, registers, constants, frame)
                pc += 4
            case .subtractNumber:
                try combineNumber(.subtract, pc, registers, constants, frame)
                pc += 4
            case .multiplyNumber:
                try combineNumber(.multiply, pc, registers, constants, frame)
                pc += 4
            case .divideNumber:
                try combineNumber(.divide, pc, registers, constants, frame)
                pc += 4
            case .remainderNumber:
                try combineNumber(.remainder, pc, registers, constants, frame)
                pc += 4
            case .bitwiseAndNumber:
                try combineNumber(.bitwiseAnd, pc, registers, constants, frame)
                pc += 4
            case .bitwiseOrNumber:
                try combineNumber(.bitwiseOr, pc, registers, constants, frame)
                pc += 4
            case .bitwiseXorNumber:
                try combineNumber(.bitwiseXor, pc, registers, constants, frame)
                pc += 4
            case .leftShiftNumber:
                try combineNumber(.leftShift, pc, registers, constants, frame)
                pc += 4
            case .rightShiftNumber:
                try combineNumber(.rightShift, pc, registers, constants, frame)
                pc += 4
            case .unsignedRightShiftNumber:
                try combineNumber(.unsignedRightShift, pc, registers, constants, frame)
                pc += 4
            case .negate:
                if pc.register(2, registers).isNumber {
                    let number = pc.register(2, registers).number
                    try pc.register(1, registers).storeNumber(-number)
                } else {
                    try applyUnary(frame, pc)
                }
                pc += 3
            case .bitwiseNot:
                if pc.register(2, registers).isNumber {
                    let number = pc.register(2, registers).number
                    try pc.register(1, registers).storeNumber(Double(~JSNumber.toInt32(number)))
                } else {
                    try applyUnary(frame, pc)
                }
                pc += 3
            case .not:
                let truth = try pc.register(2, registers).isTruthy
                try pc.register(1, registers).storeBoolean(!truth)
                pc += 3
            case .typeOf:
                try applyUnary(frame, pc)
                pc += 3
            case .toNumber, .toNumeric:
                if pc.register(2, registers).isNumber {
                    let number = pc.register(2, registers).number
                    try pc.register(1, registers).storeNumber(number)
                } else {
                    try applyUnary(frame, pc)
                }
                pc += 3
            case .increment:
                if pc.register(1, registers).isNumber {
                    let number = pc.register(1, registers).number
                    pc.register(1, registers).words.pointee.payload = number + 1
                } else {
                    try updateRegister(frame, pc)
                }
                pc += 2
            case .decrement:
                if pc.register(1, registers).isNumber {
                    let number = pc.register(1, registers).number
                    pc.register(1, registers).words.pointee.payload = number - 1
                } else {
                    try updateRegister(frame, pc)
                }
                pc += 2
            case .postIncrement:
                if pc.register(2, registers).isNumber {
                    let number = pc.register(2, registers).number
                    pc.register(2, registers).words.pointee.payload = number + 1
                    try pc.register(1, registers).storeNumber(number)
                } else {
                    try updateRegister(frame, pc)
                }
                pc += 3
            case .postDecrement:
                if pc.register(2, registers).isNumber {
                    let number = pc.register(2, registers).number
                    pc.register(2, registers).words.pointee.payload = number - 1
                    try pc.register(1, registers).storeNumber(number)
                } else {
                    try updateRegister(frame, pc)
                }
                pc += 3

            // MARK: Comparison
            case .less:
                let result = try compare(.less, pc, 2, registers, frame)
                try pc.register(1, registers).storeBoolean(result)
                pc += 4
            case .greater:
                let result = try compare(.greater, pc, 2, registers, frame)
                try pc.register(1, registers).storeBoolean(result)
                pc += 4
            case .lessOrEqual:
                let result = try compare(.lessOrEqual, pc, 2, registers, frame)
                try pc.register(1, registers).storeBoolean(result)
                pc += 4
            case .greaterOrEqual:
                let result = try compare(.greaterOrEqual, pc, 2, registers, frame)
                try pc.register(1, registers).storeBoolean(result)
                pc += 4
            case .strictlyEqual:
                let result = try pc.register(2, registers).isStrictlyEqual(
                    UnsafePointer(pc.register(3, registers))
                )
                try pc.register(1, registers).storeBoolean(result)
                pc += 4
            case .strictlyNotEqual:
                let result = try pc.register(2, registers).isStrictlyEqual(
                    UnsafePointer(pc.register(3, registers))
                )
                try pc.register(1, registers).storeBoolean(!result)
                pc += 4
            case .looselyEqual, .looselyNotEqual:
                try applyBinary(frame, pc)
                pc += 4

            // MARK: Branches
            case .jump: pc += Int(pc[1])
            case .jumpIfTrue: pc += try pc.register(1, registers).isTruthy ? Int(pc[2]) : 3
            case .jumpIfFalse: pc += try pc.register(1, registers).isTruthy ? 3 : Int(pc[2])
            case .jumpIfNullish: pc += pc.register(1, registers).isNullish ? Int(pc[2]) : 3
            case .jumpIfNotNullish: pc += pc.register(1, registers).isNullish ? 3 : Int(pc[2])
            case .jumpIfLess: pc += try compare(.less, pc, 1, registers, frame) ? Int(pc[3]) : 4
            case .jumpIfNotLess: pc += try compare(.less, pc, 1, registers, frame) ? 4 : Int(pc[3])
            case .jumpIfGreater: pc += try compare(.greater, pc, 1, registers, frame) ? Int(pc[3]) : 4
            case .jumpIfNotGreater: pc += try compare(.greater, pc, 1, registers, frame) ? 4 : Int(pc[3])
            case .jumpIfLessOrEqual:
                pc += try compare(.lessOrEqual, pc, 1, registers, frame) ? Int(pc[3]) : 4
            case .jumpIfNotLessOrEqual:
                pc += try compare(.lessOrEqual, pc, 1, registers, frame) ? 4 : Int(pc[3])
            case .jumpIfGreaterOrEqual:
                pc += try compare(.greaterOrEqual, pc, 1, registers, frame) ? Int(pc[3]) : 4
            case .jumpIfNotGreaterOrEqual:
                pc += try compare(.greaterOrEqual, pc, 1, registers, frame) ? 4 : Int(pc[3])
            case .jumpIfStrictlyEqual:
                pc +=
                    try pc.register(1, registers).isStrictlyEqual(UnsafePointer(pc.register(2, registers)))
                    ? Int(pc[3]) : 4
            case .jumpIfStrictlyNotEqual:
                pc +=
                    try pc.register(1, registers).isStrictlyEqual(UnsafePointer(pc.register(2, registers)))
                    ? 4 : Int(pc[3])
            case .jumpIfLessNumber:
                pc += try compareNumber(.less, pc, registers, constants, frame) ? Int(pc[3]) : 4
            case .jumpIfNotLessNumber:
                pc += try compareNumber(.less, pc, registers, constants, frame) ? 4 : Int(pc[3])
            case .jumpIfGreaterNumber:
                pc += try compareNumber(.greater, pc, registers, constants, frame) ? Int(pc[3]) : 4
            case .jumpIfNotGreaterNumber:
                pc += try compareNumber(.greater, pc, registers, constants, frame) ? 4 : Int(pc[3])
            case .jumpIfLessOrEqualNumber:
                pc += try compareNumber(.lessOrEqual, pc, registers, constants, frame) ? Int(pc[3]) : 4
            case .jumpIfNotLessOrEqualNumber:
                pc += try compareNumber(.lessOrEqual, pc, registers, constants, frame) ? 4 : Int(pc[3])
            case .jumpIfGreaterOrEqualNumber:
                pc += try compareNumber(.greaterOrEqual, pc, registers, constants, frame) ? Int(pc[3]) : 4
            case .jumpIfNotGreaterOrEqualNumber:
                pc += try compareNumber(.greaterOrEqual, pc, registers, constants, frame) ? 4 : Int(pc[3])
            case .jumpIfStrictlyEqualNumber:
                pc +=
                    try pc.register(1, registers).isStrictlyEqual(pc.constant(2, constants)) ? Int(pc[3]) : 4
            case .jumpIfStrictlyNotEqualNumber:
                pc +=
                    try pc.register(1, registers).isStrictlyEqual(pc.constant(2, constants)) ? 4 : Int(pc[3])
            case .loop:
                let remaining = state.pointee.stepsRemaining
                let steps = Int(pc[2])
                if remaining & 63 >= steps {
                    state.pointee.stepsRemaining = remaining &- steps
                } else {
                    try chargeLoop(frame, pc)
                }
                pc += Int(pc[1])

            // MARK: Completion
            case .return: return try pc.register(1, registers).take()
            case .throw: try throwValue(frame, pc)
            }
        }
    }

    // MARK: Operands that are numbers

    // These and the helpers below are transparent, because the compiler stops inlining other functions
    // into one as long as `execute`.

    @_transparent
    private func combine(
        _ operation: JSNumericOperation,
        _ pc: UnsafePointer<Int32>,
        _ registers: UnsafeMutableRawPointer,
        _ frame: JSFramePointer
    ) throws {
        let left = pc.register(2, registers)
        let right = pc.register(3, registers)
        if left.isNumber, right.isNumber {
            try pc.register(1, registers).storeNumber(operation.apply(left.number, right.number))
        } else {
            try applyBinary(frame, pc)
        }
    }

    @_transparent
    private func combineNumber(
        _ operation: JSNumericOperation,
        _ pc: UnsafePointer<Int32>,
        _ registers: UnsafeMutableRawPointer,
        _ constants: UnsafeRawPointer,
        _ frame: JSFramePointer
    ) throws {
        let left = pc.register(2, registers)
        if left.isNumber {
            let right = pc.constant(3, constants)
            try pc.register(1, registers).storeNumber(operation.apply(left.number, right.number))
        } else {
            try applyBinary(frame, pc)
        }
    }

    /// `left` is the position of the left operand, which the right one follows.
    @_transparent
    private func compare(
        _ comparison: JSNumericComparison,
        _ pc: UnsafePointer<Int32>,
        _ left: Int,
        _ registers: UnsafeMutableRawPointer,
        _ frame: JSFramePointer
    ) throws -> Bool {
        let first = pc.register(left, registers)
        let second = pc.register(left &+ 1, registers)
        if first.isNumber, second.isNumber { return comparison.compare(first.number, second.number) }
        return try compareValues(frame, pc)
    }

    @_transparent
    private func compareNumber(
        _ comparison: JSNumericComparison,
        _ pc: UnsafePointer<Int32>,
        _ registers: UnsafeMutableRawPointer,
        _ constants: UnsafeRawPointer,
        _ frame: JSFramePointer
    ) throws -> Bool {
        let left = pc.register(1, registers)
        if left.isNumber { return comparison.compare(left.number, pc.constant(2, constants).number) }
        return try compareValues(frame, pc)
    }
}

/// The operands of an instruction, by their position in it. The opcode has position 0.
extension UnsafePointer<Int32> {
    @_transparent
    func register(_ index: Int, _ registers: UnsafeMutableRawPointer) -> UnsafeMutablePointer<JSValue> {
        (registers + Int(self[index])).assumingMemoryBound(to: JSValue.self)
    }

    @_transparent
    func constant(_ index: Int, _ constants: UnsafeRawPointer) -> UnsafePointer<JSValue> {
        (constants + Int(self[index])).assumingMemoryBound(to: JSValue.self)
    }
}

extension UnsafePointer<JSValue> {
    @_transparent
    fileprivate var words: UnsafePointer<JSValueWords> {
        UnsafeRawPointer(self).assumingMemoryBound(to: JSValueWords.self)
    }

    /// If this is false, the function for the other cases still has to look at the value.
    @_transparent
    fileprivate var isNumber: Bool { words.pointee.tag == JSValueWords.numberTag }

    /// The value, which is known to be a number.
    @_transparent
    fileprivate var number: Double { words.pointee.payload }

    @_transparent
    fileprivate var isNumberOrBoolean: Bool { words.pointee.tag < JSValueWords.otherTags }

    /// Whether the value holds no reference, so that it can be overwritten without releasing it and
    /// copied part by part.
    @_transparent
    fileprivate var isPlain: Bool { words.pointee.isPlain }
}

extension UnsafeMutablePointer<JSValue> {
    @_transparent
    fileprivate var words: UnsafeMutablePointer<JSValueWords> {
        UnsafeMutableRawPointer(self).assumingMemoryBound(to: JSValueWords.self)
    }

    @_transparent
    fileprivate var isNumber: Bool { UnsafePointer(self).isNumber }

    @_transparent
    fileprivate var number: Double { UnsafePointer(self).number }

    @_transparent
    fileprivate var isNumberOrBoolean: Bool { UnsafePointer(self).isNumberOrBoolean }

    @_transparent
    fileprivate var isPlain: Bool { UnsafePointer(self).isPlain }

    @_transparent
    fileprivate func storeNumber(_ number: Double) throws {
        if isPlain {
            words.pointee.payload = number
            words.pointee.tag = JSValueWords.numberTag
        } else {
            try replace(withNumber: number)
        }
    }

    @_transparent
    fileprivate func storeBoolean(_ value: Bool) throws {
        if isPlain {
            words.pointee.payload = Double(bitPattern: value ? 1 : 0)
            words.pointee.tag = JSValueWords.booleanTag
        } else {
            try replace(withBoolean: value)
        }
    }

    @_transparent
    fileprivate func storeUndefined() throws {
        if isPlain { initialize(to: .undefined) } else { try replaceWithUndefined() }
    }

    @_transparent
    fileprivate func storeNull() throws {
        if isPlain { initialize(to: .null) } else { try replaceWithNull() }
    }

    // The functions that follow never throw. They are declared to, because the loop would otherwise
    // save the register for errors around the call in every instruction that contains one, also when
    // it skips the call.

    @inline(never)
    private func replace(withNumber number: Double) throws { store(.number(number)) }

    @inline(never)
    private func replace(withBoolean value: Bool) throws { store(.boolean(value)) }

    @inline(never)
    private func replaceWithUndefined() throws { store(.undefined) }

    @inline(never)
    private func replaceWithNull() throws { store(.null) }

    @inline(never)
    private func replace(withCopyOf source: UnsafePointer<JSValue>) throws { store(source.pointee) }

    /// Copies a register or constant, which can be this one.
    @_transparent
    fileprivate func copy(_ source: UnsafePointer<JSValue>) throws {
        if source.isPlain, isPlain {
            words.pointee = source.words.pointee
        } else {
            try replace(withCopyOf: source)
        }
    }

    @_transparent
    fileprivate var isTruthy: Bool {
        get throws {
            if isNumber { return number != 0 && number == number }
            return try isTruthyValue
        }
    }

    @inline(never)
    private var isTruthyValue: Bool { get throws { JSInterpreter.toBoolean(pointee) } }

    @_transparent
    fileprivate var isNullish: Bool { isPlain && !isNumberOrBoolean }

    @_transparent
    fileprivate func isStrictlyEqual(_ other: UnsafePointer<JSValue>) throws -> Bool {
        if isNumber, other.isNumber { return number == other.number }
        return try isStrictlyEqualValue(other)
    }

    @inline(never)
    private func isStrictlyEqualValue(_ other: UnsafePointer<JSValue>) throws -> Bool {
        JSInterpreter.isStrictlyEqual(pointee, other.pointee)
    }

    /// Moves the value out and leaves `undefined` in the register.
    @inline(never)
    fileprivate func take() throws -> JSValue {
        let value = move()
        initialize(to: .undefined)
        return value
    }
}
