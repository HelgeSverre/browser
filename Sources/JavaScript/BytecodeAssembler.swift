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

    /// A `JSEnvironmentSite` that several instructions can name.
    struct Variable {
        fileprivate let index: Int
    }

    enum Operand {
        case register(Int)
        case constant(JSValue)
        case label(Label)
        case cost(Int)
        case count(Int)
        case arguments(Int)
        case name(JSString, PackedASCII?)
        case property(JSPropertyNode)
        case plan(JSObjectPlan)
        case function(JSFunctionNode)
        case pattern(JSRegExpState)
        case expression(JSExpression)
        case template(JSTemplateSite)
        case block(JSBlockEnvironment)
        case variable(Variable)
        /// A cache that belongs to this instruction.
        case cache
        /// The clause for each integer from `low` on, or nil for the integers without one.
        case integerTable(low: Int32, [Label?], otherwise: Label)
        /// The clause for each of some numbers, none of which is NaN or there twice.
        case numberTable([(number: Double, clause: Label)], otherwise: Label)
    }

    private var words: [Int32] = []
    private var constants: [JSValue] = []
    // Where a value or a name is among those that the code has. Most functions have so few that comparing
    // each of them takes less time than a table, which starts with the first one after `searchLimit`.
    private static let searchLimit = 12
    private var numbers: [UInt64: Int] = [:]
    private var strings = FastStringMap<JSString, Int>()
    private var tables = JSCodeTables()
    private var names = FastStringMap<JSString, Int>()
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
    /// The same for the words of `tables.jumpTables`.
    private var tableJumps: [(word: Int, instruction: Int, label: Int)] = []
    private var handlers: [(handler: JSExceptionHandler, start: Label, end: Label, target: Label?)] = []

    // Most functions that need one of these lists fill its first buffer. Growing it from nothing would
    // take longer than writing the instructions.

    init() { words.reserveCapacity(120) }

    mutating func makeLabel() -> Label {
        if labels.isEmpty { labels.reserveCapacity(12) }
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

    mutating func makeVariable(_ site: JSEnvironmentSite) -> Variable {
        tables.variables.append(site)
        return Variable(index: tables.variables.count - 1)
    }

    /// Makes an error that leaves the instructions from `start` up to `end` run a handler. One for code
    /// inside of another one has to be added first.
    mutating func addHandler(
        _ kind: JSExceptionHandler.Kind,
        from start: Label,
        to end: Label,
        target: Label? = nil,
        register: Int,
        scopeDepth: Int
    ) {
        let handler = JSExceptionHandler(
            start: 0,
            end: 0,
            target: 0,
            register: JSBytecode.operand(ofValue: register),
            scopeDepth: Int32(scopeDepth),
            kind: kind
        )
        handlers.append((handler, start, end, target))
    }

    /// Names what the next instruction calls.
    mutating func describeCallee(_ syntax: JSExpression) {
        if tables.callees.isEmpty { tables.callees.reserveCapacity(8) }
        tables.callees.append(JSCallee(word: words.count, syntax: syntax))
    }

    // Fixed-arity overloads avoid variadic array allocation and loop overhead on hot emit paths.

    @inline(__always)
    private mutating func beginInstruction(_ opcode: JSOpcode) -> Int {
        let instruction = words.count
        if position?.identity != emittedPosition {
            if positions.isEmpty { positions.reserveCapacity(12) }
            positions.append(JSPositionEntry(word: instruction, position: position?.position))
            emittedPosition = position?.identity
        }
        words.append(Int32(opcode.rawValue))
        return instruction
    }

    @inline(__always)
    mutating func emit(_ opcode: JSOpcode) {
        precondition(opcode.format.operands.isEmpty, "\(opcode) has \(opcode.format.operands.count) operands")
        _ = beginInstruction(opcode)
    }

    @inline(__always)
    mutating func emit(_ opcode: JSOpcode, _ op0: Operand) {
        let kinds = opcode.format.operands
        precondition(kinds.count == 1, "\(opcode) has \(kinds.count) operands")
        let instruction = beginInstruction(opcode)
        emitOperand(op0, expected: kinds[0], index: 0, opcode: opcode, instruction: instruction)
    }

    @inline(__always)
    mutating func emit(_ opcode: JSOpcode, _ op0: Operand, _ op1: Operand) {
        let kinds = opcode.format.operands
        precondition(kinds.count == 2, "\(opcode) has \(kinds.count) operands")
        let instruction = beginInstruction(opcode)
        emitOperand(op0, expected: kinds[0], index: 0, opcode: opcode, instruction: instruction)
        emitOperand(op1, expected: kinds[1], index: 1, opcode: opcode, instruction: instruction)
    }

    @inline(__always)
    mutating func emit(_ opcode: JSOpcode, _ op0: Operand, _ op1: Operand, _ op2: Operand) {
        let kinds = opcode.format.operands
        precondition(kinds.count == 3, "\(opcode) has \(kinds.count) operands")
        let instruction = beginInstruction(opcode)
        emitOperand(op0, expected: kinds[0], index: 0, opcode: opcode, instruction: instruction)
        emitOperand(op1, expected: kinds[1], index: 1, opcode: opcode, instruction: instruction)
        emitOperand(op2, expected: kinds[2], index: 2, opcode: opcode, instruction: instruction)
    }

    @inline(__always)
    mutating func emit(
        _ opcode: JSOpcode,
        _ op0: Operand,
        _ op1: Operand,
        _ op2: Operand,
        _ op3: Operand
    ) {
        let kinds = opcode.format.operands
        precondition(kinds.count == 4, "\(opcode) has \(kinds.count) operands")
        let instruction = beginInstruction(opcode)
        emitOperand(op0, expected: kinds[0], index: 0, opcode: opcode, instruction: instruction)
        emitOperand(op1, expected: kinds[1], index: 1, opcode: opcode, instruction: instruction)
        emitOperand(op2, expected: kinds[2], index: 2, opcode: opcode, instruction: instruction)
        emitOperand(op3, expected: kinds[3], index: 3, opcode: opcode, instruction: instruction)
    }

    @inline(__always)
    mutating func emit(
        _ opcode: JSOpcode,
        _ op0: Operand,
        _ op1: Operand,
        _ op2: Operand,
        _ op3: Operand,
        _ op4: Operand
    ) {
        let kinds = opcode.format.operands
        precondition(kinds.count == 5, "\(opcode) has \(kinds.count) operands")
        let instruction = beginInstruction(opcode)
        emitOperand(op0, expected: kinds[0], index: 0, opcode: opcode, instruction: instruction)
        emitOperand(op1, expected: kinds[1], index: 1, opcode: opcode, instruction: instruction)
        emitOperand(op2, expected: kinds[2], index: 2, opcode: opcode, instruction: instruction)
        emitOperand(op3, expected: kinds[3], index: 3, opcode: opcode, instruction: instruction)
        emitOperand(op4, expected: kinds[4], index: 4, opcode: opcode, instruction: instruction)
    }

    @inline(__always)
    private mutating func emitOperand(
        _ operand: Operand,
        expected: JSOperandKind,
        index: Int,
        opcode: JSOpcode,
        instruction: Int
    ) {
        switch (expected, operand) {
        case (.source, .register(let register)), (.destination, .register(let register)),
            (.update, .register(let register)), (.window, .register(let register)),
            (.pair, .register(let register)):
            words.append(JSBytecode.operand(ofValue: register))
        case (.constant, .constant(let value)), (.number, .constant(let value)):
            words.append(JSBytecode.operand(ofValue: self.index(of: value)))
        case (.jump, .label(let label)), (.backJump, .label(let label)):
            if jumps.isEmpty { jumps.reserveCapacity(10) }
            jumps.append((words.count, instruction, label.index))
            words.append(0)
        case (.cost, .cost(let count)), (.count, .count(let count)),
            (.arguments, .arguments(let count)):
            words.append(Int32(count))
        case (.name, .name(let text, let packed)):
            words.append(Int32(self.index(of: text, packed)))
        case (.property, .property(let property)):
            words.append(Int32(tables.properties.count))
            tables.properties.append(property)
        case (.plan, .plan(let plan)):
            words.append(Int32(tables.plans.count))
            tables.plans.append(plan)
        case (.function, .function(let node)):
            words.append(Int32(tables.functions.count))
            tables.functions.append(node)
        case (.pattern, .pattern(let pattern)):
            words.append(Int32(tables.patterns.count))
            tables.patterns.append(pattern)
        case (.expression, .expression(let expression)):
            words.append(Int32(tables.expressions.count))
            tables.expressions.append(expression)
        case (.template, .template(let site)):
            words.append(Int32(tables.templates.count))
            tables.templates.append(site)
        case (.block, .block(let block)):
            words.append(Int32(tables.blocks.count))
            tables.blocks.append(block)
        case (.variable, .variable(let variable)):
            words.append(Int32(variable.index * MemoryLayout<JSEnvironmentSite>.stride))
        case (.table, .integerTable(let low, let clauses, let otherwise)):
            words.append(Int32(tables.jumpTables.count))
            tables.jumpTables += [low, Int32(clauses.count)]
            for clause in [otherwise] + clauses.map({ $0 ?? otherwise }) {
                tableJumps.append((tables.jumpTables.count, instruction, clause.index))
                tables.jumpTables.append(0)
            }
        case (.table, .numberTable(let entries, let otherwise)):
            words.append(Int32(tables.jumpTables.count))
            tables.jumpTables.append(Int32(entries.count))
            tableJumps.append((tables.jumpTables.count, instruction, otherwise.index))
            tables.jumpTables.append(0)
            for entry in entries.sorted(by: { $0.number < $1.number }) {
                // The two zeros are one number.
                let bits = (entry.number == 0 ? 0 : entry.number).bitPattern
                tables.jumpTables.append(Int32(truncatingIfNeeded: bits))
                tables.jumpTables.append(Int32(truncatingIfNeeded: bits >> 32))
                tableJumps.append((tables.jumpTables.count, instruction, entry.clause.index))
                tables.jumpTables.append(0)
            }
        case (.readCache, .cache):
            words.append(Int32(tables.readCacheCount * MemoryLayout<JSReadCache>.stride))
            tables.readCacheCount += 1
        case (.writeCache, .cache):
            words.append(Int32(tables.writeCacheCount * MemoryLayout<JSWriteCache>.stride))
            tables.writeCacheCount += 1
        default: preconditionFailure("operand \(index) of \(opcode) is a \(expected)")
        }
    }

    /// Equal numbers and strings share a constant. The two zeros are different numbers.
    private mutating func index(of value: JSValue) -> Int {
        let next = constants.count
        if next < Self.searchLimit {
            for index in 0..<next where Self.areSame(constants[index], value) { return index }
        } else {
            if next == Self.searchLimit {
                numbers.reserveCapacity(Self.searchLimit)
                for index in 0..<next { remember(constants[index], at: index) }
            }
            switch value {
            case .number(let number): if let index = numbers[number.bitPattern] { return index }
            case .string(let text): if let index = strings[text] { return index - 1 }
            default: break
            }
            remember(value, at: next)
        }
        if next == 0 { constants.reserveCapacity(12) }
        constants.append(value)
        return next
    }

    private static func areSame(_ left: JSValue, _ right: JSValue) -> Bool {
        switch (left, right) {
        case (.number(let left), .number(let right)): left.bitPattern == right.bitPattern
        case (.string(let left), .string(let right)): left == right
        default: false
        }
    }

    private mutating func remember(_ constant: JSValue, at index: Int) {
        switch constant {
        case .number(let number): numbers[number.bitPattern] = index
        case .string(let text): strings[text] = index + 1
        default: break
        }
    }

    private mutating func index(of name: JSString, _ packed: PackedASCII?) -> Int {
        let next = tables.names.count
        let resolvedPacked = packed ?? name.packedASCII
        if next < Self.searchLimit {
            if let resolvedPacked {
                for index in 0..<next {
                    if let existing = tables.names[index].packed,
                        existing.length == resolvedPacked.length,
                        existing.word0 == resolvedPacked.word0,
                        existing.word1 == resolvedPacked.word1
                    {
                        return index
                    }
                }
            } else {
                for index in 0..<next where tables.names[index].text == name { return index }
            }
        } else {
            if next == Self.searchLimit {
                for index in 0..<next {
                    let entry = tables.names[index]
                    if let entryPacked = entry.packed {
                        names.setPacked(entryPacked, index + 1)
                    } else {
                        names[entry.text] = index + 1
                    }
                }
            }
            if let resolvedPacked {
                if let index = names.lookupPacked(resolvedPacked) { return index - 1 }
                names.setPacked(resolvedPacked, next + 1)
            } else {
                if let index = names[name] { return index - 1 }
                names[name] = next + 1
            }
        }
        if next == 0 { tables.names.reserveCapacity(Self.searchLimit) }
        tables.names.append(JSPropertyName(text: name, packed: resolvedPacked))
        return next
    }

    /// Makes the code of the instructions, after which this is of no more use. It is not consuming, because
    /// that would copy the lists of an assembler that a compiler has.
    mutating func finish(
        name: String?,
        strict: Bool,
        referrer: JSDynamicImportReferrer?,
        registerCount: Int,
        parameterCount: Int,
        needsReceiver: Bool = false,
        environment: JSFunctionEnvironment? = nil,
        entry: JSBytecodeEntry = JSBytecodeEntry(),
        entrySteps: Int = 1
    ) -> JSBytecode {
        for jump in jumps {
            guard let target = labels[jump.label] else { preconditionFailure("a jump has no target") }
            words[jump.operand] = Int32(target - jump.instruction)
        }
        for jump in tableJumps {
            guard let target = labels[jump.label] else { preconditionFailure("a jump has no target") }
            tables.jumpTables[jump.word] = Int32(target - jump.instruction)
        }
        for entry in handlers {
            guard let start = labels[entry.start.index], let end = labels[entry.end.index] else {
                preconditionFailure("a handler has no range")
            }
            var handler = entry.handler
            handler.start = Int32(start)
            handler.end = Int32(end)
            if let target = entry.target {
                guard let word = labels[target.index] else { preconditionFailure("a handler has no target") }
                handler.target = Int32(word)
            }
            // No error can leave a range without an instruction.
            if start < end { tables.handlers.append(handler) }
        }
        let code = JSBytecode(
            name: name,
            strict: strict,
            referrer: referrer,
            words: words,
            constants: constants,
            tables: tables,
            positions: positions,
            registerCount: registerCount,
            parameterCount: parameterCount,
            needsReceiver: needsReceiver,
            environment: environment,
            entry: entry,
            entrySteps: entrySteps
        )
        assert(code.defect == nil, "\(code.defect ?? "")\n\(code.disassembly)")
        return code
    }
}
