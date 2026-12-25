/// Writes the instructions of a function.
///
/// Memory is the only limit. A function with more words or registers than an operand can count would
/// need gigabytes for its code or its frame.
struct JSBytecodeAssembler {
    /// A place in the code that jumps can name before it is known.
    struct Label {
        fileprivate let index: Int
    }

    /// A source position that nested ones interrupt.
    struct Position {
        fileprivate let identity: Int
        fileprivate let position: JSSourcePosition
    }

    enum Operand {
        case register(Int)
        case constant(JSValue)
        case label(Label)
        case cost(Int)
    }

    private var words: [Int32] = []
    private var constants: [JSValue] = []
    private var numbers: [UInt64: Int] = [:]
    private var strings: [JSString: Int] = [:]
    /// The word of each label, or nil before it is bound.
    private var labels: [Int?] = []
    /// The source position of the instructions that follow.
    var position: Position?
    private var positions: [JSPositionEntry] = []
    private var positionCount = 0
    /// The position of the last instruction.
    private var emittedPosition: Int?
    /// The operands that wait for the word of their label.
    private var jumps: [(operand: Int, instruction: Int, label: Int)] = []

    mutating func makeLabel() -> Label {
        labels.append(nil)
        return Label(index: labels.count - 1)
    }

    /// Makes `label` name the next instruction.
    mutating func bind(_ label: Label) {
        precondition(labels[label.index] == nil, "a label has one place")
        labels[label.index] = words.count
    }

    mutating func makePosition(_ position: JSSourcePosition) -> Position {
        positionCount += 1
        return Position(identity: positionCount, position: position)
    }

    mutating func emit(_ opcode: JSOpcode, _ operands: Operand...) {
        let kinds = opcode.format.operands
        precondition(operands.count == kinds.count, "\(opcode) has \(kinds.count) operands")
        let instruction = words.count
        if position?.identity != emittedPosition {
            positions.append(JSPositionEntry(word: instruction, position: position?.position))
            emittedPosition = position?.identity
        }
        words.append(Int32(opcode.rawValue))
        for index in kinds.indices {
            switch (kinds[index], operands[index]) {
            case (.source, .register(let register)), (.destination, .register(let register)),
                (.update, .register(let register)):
                words.append(JSBytecode.operand(ofValue: register))
            case (.constant, .constant(let value)), (.number, .constant(let value)):
                words.append(JSBytecode.operand(ofValue: self.index(of: value)))
            case (.jump, .label(let label)), (.backJump, .label(let label)):
                jumps.append((words.count, instruction, label.index))
                words.append(0)
            case (.cost, .cost(let steps)): words.append(Int32(steps))
            default: preconditionFailure("operand \(index) of \(opcode) is a \(kinds[index])")
            }
        }
    }

    /// Equal numbers and strings share a constant. The two zeros are different numbers.
    private mutating func index(of value: JSValue) -> Int {
        let next = constants.count
        let index: Int
        switch value {
        case .number(let number):
            index = numbers[number.bitPattern] ?? next
            numbers[number.bitPattern] = index
        case .string(let text):
            index = strings[text] ?? next
            strings[text] = index
        default: index = next
        }
        if index == next { constants.append(value) }
        return index
    }

    consuming func finish(
        name: String?,
        strict: Bool,
        referrer: JSDynamicImportReferrer?,
        registerCount: Int,
        parameterCount: Int,
        leadingRegisterCount: Int = -JSBytecode.functionRegister,
        needsReceiver: Bool = false,
        entrySteps: Int = 1
    ) -> JSBytecode {
        for jump in jumps {
            guard let target = labels[jump.label] else { preconditionFailure("a jump has no target") }
            words[jump.operand] = Int32(target - jump.instruction)
        }
        let code = JSBytecode(
            name: name,
            strict: strict,
            referrer: referrer,
            words: words,
            constants: constants,
            positions: positions,
            registerCount: registerCount,
            parameterCount: parameterCount,
            leadingRegisterCount: leadingRegisterCount,
            needsReceiver: needsReceiver,
            entrySteps: entrySteps
        )
        assert(code.defect == nil, "\(code.defect ?? "")\n\(code.disassembly)")
        return code
    }
}
