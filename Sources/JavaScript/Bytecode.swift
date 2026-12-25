/// The operation of a bytecode instruction.
///
/// `format` lists the operands of each one in order. The assembler, the disassembler and the verifier
/// follow it, so an instruction is described there and nowhere else. A register comes first where one
/// receives a result.
///
/// The loop reads the byte of an instruction as a case without a check. That is valid because the raw
/// values count up from 0 and the verifier accepts no other byte.
enum JSOpcode: UInt8, CaseIterable {
    // MARK: Moves
    case loadConstant
    case loadUndefined
    case loadNull
    case loadTrue
    case loadFalse
    case move
    /// Throws the ReferenceError for the use of a name before its declaration.
    case throwUninitialized
    /// Throws the TypeError for the assignment of a constant.
    case throwConstantAssignment

    // MARK: Arithmetic
    case add
    case subtract
    case multiply
    case divide
    case remainder
    case power
    case bitwiseAnd
    case bitwiseOr
    case bitwiseXor
    case leftShift
    case rightShift
    case unsignedRightShift

    // The same with a number on the right.
    case addNumber
    case subtractNumber
    case multiplyNumber
    case divideNumber
    case remainderNumber
    case bitwiseAndNumber
    case bitwiseOrNumber
    case bitwiseXorNumber
    case leftShiftNumber
    case rightShiftNumber
    case unsignedRightShiftNumber

    case negate
    case bitwiseNot
    case not
    case typeOf
    case toNumber
    case toNumeric
    /// Adds or subtracts one, after `toNumeric`, in place.
    case increment
    case decrement
    /// The same, and stores the converted old value in the first register. If both are the same
    /// register, it keeps the old value.
    case postIncrement
    case postDecrement

    // MARK: Comparison
    case less
    case greater
    case lessOrEqual
    case greaterOrEqual
    case strictlyEqual
    case strictlyNotEqual
    case looselyEqual
    case looselyNotEqual
    case instanceOf
    case isIn

    // MARK: Branches
    case jump
    case jumpIfTrue
    case jumpIfFalse
    case jumpIfNullish
    case jumpIfNotNullish
    // Any comparison with NaN is false, so the negated forms jump where the opposite operator does not.
    case jumpIfLess
    case jumpIfNotLess
    case jumpIfGreater
    case jumpIfNotGreater
    case jumpIfLessOrEqual
    case jumpIfNotLessOrEqual
    case jumpIfGreaterOrEqual
    case jumpIfNotGreaterOrEqual
    case jumpIfStrictlyEqual
    case jumpIfStrictlyNotEqual

    // The same with a number on the right.
    case jumpIfLessNumber
    case jumpIfNotLessNumber
    case jumpIfGreaterNumber
    case jumpIfNotGreaterNumber
    case jumpIfLessOrEqualNumber
    case jumpIfNotLessOrEqualNumber
    case jumpIfGreaterOrEqualNumber
    case jumpIfNotGreaterOrEqualNumber
    case jumpIfStrictlyEqualNumber
    case jumpIfStrictlyNotEqualNumber

    /// Jumps back and charges the steps of one iteration. Nothing else jumps back, so no code runs
    /// for ever without charging.
    case loop

    // MARK: Completion
    case `return`
    case `throw`
}

/// What the word of an operand means.
enum JSOperandKind {
    /// A register that the instruction reads, as its distance from register 0 in bytes.
    case source
    /// A register that it writes. It reads its sources first, so they can be the same register.
    case destination
    /// A register that it reads and then writes.
    case update
    /// A constant, as its distance from the first one in bytes.
    case constant
    /// The same for a constant that is a number.
    case number
    /// The distance to a later instruction in words, from the start of this one.
    case jump
    /// The same to an earlier instruction, or to this one.
    case backJump
    /// A positive number of steps to charge.
    case cost
}

extension JSOpcode {
    struct Format {
        let operands: [JSOperandKind]
        /// Whether the next instruction can run after this one.
        let continues: Bool

        fileprivate init(_ operands: JSOperandKind..., continues: Bool = true) {
            self.operands = operands
            self.continues = continues
        }

        /// The words of an instruction, with the one of the opcode.
        var length: Int { 1 + operands.count }
    }

    var format: Format { Self.formats[Int(rawValue)] }

    private static let formats = allCases.map(\.describedFormat)

    private var describedFormat: Format {
        switch self {
        case .loadConstant: Format(.destination, .constant)
        case .loadUndefined, .loadNull, .loadTrue, .loadFalse: Format(.destination)
        case .move: Format(.destination, .source)
        case .throwUninitialized, .throwConstantAssignment: Format(.constant, continues: false)
        case .add, .subtract, .multiply, .divide, .remainder, .power, .bitwiseAnd, .bitwiseOr, .bitwiseXor,
            .leftShift, .rightShift, .unsignedRightShift, .less, .greater, .lessOrEqual, .greaterOrEqual,
            .strictlyEqual, .strictlyNotEqual, .looselyEqual, .looselyNotEqual, .instanceOf, .isIn:
            Format(.destination, .source, .source)
        case .addNumber, .subtractNumber, .multiplyNumber, .divideNumber, .remainderNumber,
            .bitwiseAndNumber, .bitwiseOrNumber, .bitwiseXorNumber, .leftShiftNumber, .rightShiftNumber,
            .unsignedRightShiftNumber:
            Format(.destination, .source, .number)
        case .negate, .bitwiseNot, .not, .typeOf, .toNumber, .toNumeric: Format(.destination, .source)
        case .increment, .decrement: Format(.update)
        case .postIncrement, .postDecrement: Format(.destination, .update)
        case .jump: Format(.jump, continues: false)
        case .jumpIfTrue, .jumpIfFalse, .jumpIfNullish, .jumpIfNotNullish: Format(.source, .jump)
        case .jumpIfLess, .jumpIfNotLess, .jumpIfGreater, .jumpIfNotGreater, .jumpIfLessOrEqual,
            .jumpIfNotLessOrEqual, .jumpIfGreaterOrEqual, .jumpIfNotGreaterOrEqual, .jumpIfStrictlyEqual,
            .jumpIfStrictlyNotEqual:
            Format(.source, .source, .jump)
        case .jumpIfLessNumber, .jumpIfNotLessNumber, .jumpIfGreaterNumber, .jumpIfNotGreaterNumber,
            .jumpIfLessOrEqualNumber, .jumpIfNotLessOrEqualNumber, .jumpIfGreaterOrEqualNumber,
            .jumpIfNotGreaterOrEqualNumber, .jumpIfStrictlyEqualNumber, .jumpIfStrictlyNotEqualNumber:
            Format(.source, .number, .jump)
        case .loop: Format(.backJump, .cost, continues: false)
        case .return, .throw: Format(.source, continues: false)
        }
    }
}

/// A function body as a flat list of instructions.
///
/// An instruction is a word with the opcode in its low byte, and one word for each operand. The rest
/// of the first word is zero. All of it is plain memory at a fixed address, so running code counts no
/// references for it.
final class JSBytecode: JSCode {
    let words: UnsafeMutablePointer<Int32>
    let wordCount: Int
    /// Primitive values. An object would escape the collection of cycles here.
    let constants: UnsafeMutablePointer<JSValue>
    let constantCount: Int
    /// The source position of each instruction, in ascending order of `word`.
    let positions: [JSPositionEntry]

    /// The registers in front of register 0. The first one is reserved for the function.
    static let thisRegister = -1
    static let functionRegister = -2

    init(
        name: String?,
        strict: Bool,
        referrer: JSDynamicImportReferrer?,
        words: [Int32],
        constants: [JSValue],
        positions: [JSPositionEntry] = [],
        registerCount: Int,
        parameterCount: Int,
        leadingRegisterCount: Int = -JSBytecode.functionRegister,
        needsReceiver: Bool = false,
        entrySteps: Int = 1
    ) {
        wordCount = words.count
        self.words = .allocate(capacity: max(words.count, 1))
        for index in words.indices { (self.words + index).initialize(to: words[index]) }
        constantCount = constants.count
        self.constants = .allocate(capacity: max(constants.count, 1))
        for index in constants.indices { (self.constants + index).initialize(to: constants[index]) }
        self.positions = positions
        super.init(
            isBytecode: true,
            name: name,
            strict: strict,
            referrer: referrer,
            parameterCount: parameterCount,
            registerCount: registerCount,
            leadingRegisterCount: leadingRegisterCount,
            resultRegister: 0,
            needsArguments: false,
            needsReceiver: needsReceiver,
            entrySteps: entrySteps
        )
    }

    deinit {
        words.deallocate()
        constants.deinitialize(count: constantCount)
        constants.deallocate()
    }

    /// The operand word of a register or constant.
    static func operand(ofValue index: Int) -> Int32 {
        Int32(index * MemoryLayout<JSValue>.stride)
    }

    /// The register or constant of an operand word, or nil if the word points between two of them.
    static func value(ofOperand word: Int32) -> Int? {
        let (index, rest) = Int(word).quotientAndRemainder(dividingBy: MemoryLayout<JSValue>.stride)
        return rest == 0 ? index : nil
    }

    /// Where the source has the statement or call of an instruction.
    func position(of instruction: UnsafePointer<Int32>?) -> JSSourcePosition? {
        guard let instruction else { return nil }
        let word = instruction - UnsafePointer(words)
        // The entry in front of the first one that starts later.
        var low = 0
        var high = positions.count
        while low < high {
            let middle = (low + high) / 2
            if positions[middle].word <= word { low = middle + 1 } else { high = middle }
        }
        return low == 0 ? nil : positions[low - 1].position
    }
}

/// The source position of the instructions from `word` up to the next entry.
struct JSPositionEntry {
    let word: Int
    let position: JSSourcePosition?
}

/// An instruction in the words of a function, for code that inspects them.
struct JSInstruction {
    let start: Int
    let opcode: JSOpcode
    let operands: [(kind: JSOperandKind, word: Int32)]

    /// The first word of the next instruction.
    var end: Int { start + opcode.format.length }
}

extension JSBytecode {
    /// The instruction at a word, or nil if that is no opcode or the code ends too early.
    func instruction(at start: Int) -> JSInstruction? {
        guard start < wordCount, let byte = UInt8(exactly: words[start]),
            let opcode = JSOpcode(rawValue: byte), start + opcode.format.length <= wordCount
        else { return nil }
        let operands = opcode.format.operands.enumerated().map { ($1, words[start + 1 + $0]) }
        return JSInstruction(start: start, opcode: opcode, operands: operands)
    }
}
