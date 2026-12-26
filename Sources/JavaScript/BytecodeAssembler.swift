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
    private var numbers: [UInt64: Int] = [:]
    private var strings: [JSString: Int] = [:]
    private var tables = JSCodeTables()
    private var names: [JSString: Int] = [:]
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

    /// Most functions fill the first buffers of these lists. Growing them from nothing would take longer
    /// than writing the instructions.
    init() {
        words.reserveCapacity(120)
        labels.reserveCapacity(12)
        positions.reserveCapacity(12)
        jumps.reserveCapacity(10)
    }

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
                (.update, .register(let register)), (.window, .register(let register)),
                (.pair, .register(let register)):
                words.append(JSBytecode.operand(ofValue: register))
            case (.constant, .constant(let value)), (.number, .constant(let value)):
                words.append(JSBytecode.operand(ofValue: self.index(of: value)))
            case (.jump, .label(let label)), (.backJump, .label(let label)):
                jumps.append((words.count, instruction, label.index))
                words.append(0)
            case (.cost, .cost(let count)), (.count, .count(let count)),
                (.arguments, .arguments(let count)):
                words.append(Int32(count))
            case (.name, .name(let text, let packed)):
                let index = names[text] ?? tables.names.count
                if index == tables.names.count {
                    if index == 0 {
                        names.reserveCapacity(12)
                        tables.names.reserveCapacity(12)
                    }
                    names[text] = index
                    tables.names.append(JSPropertyName(text: text, packed: packed ?? text.packedASCII))
                }
                words.append(Int32(index))
            case (.property, .property(let property)): append(property, to: \.properties)
            case (.plan, .plan(let plan)): append(plan, to: \.plans)
            case (.function, .function(let node)): append(node, to: \.functions)
            case (.pattern, .pattern(let pattern)): append(pattern, to: \.patterns)
            case (.expression, .expression(let expression)): append(expression, to: \.expressions)
            case (.template, .template(let site)): append(site, to: \.templates)
            case (.block, .block(let block)): append(block, to: \.blocks)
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
            default: preconditionFailure("operand \(index) of \(opcode) is a \(kinds[index])")
            }
        }
    }

    private mutating func append<Element>(
        _ element: Element,
        to table: WritableKeyPath<JSCodeTables, [Element]>
    ) {
        words.append(Int32(tables[keyPath: table].count))
        tables[keyPath: table].append(element)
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
        if index == next {
            if index == 0 { constants.reserveCapacity(8) }
            constants.append(value)
        }
        return index
    }

    consuming func finish(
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
