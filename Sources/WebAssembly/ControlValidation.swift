// Core validation algorithm with definite initialization for non-defaultable locals.
// https://webassembly.github.io/spec/core/appendix/algorithm.html
struct InstructionValidator {
    typealias Value = WebAssemblyValueType
    typealias Instruction = WebAssemblyInstruction
    typealias Failure = WebAssemblyValidationError

    struct Frame {
        enum Kind: Equatable {
            case function, block, loop, ifThen, `else`
            case tryTable([TryCatchClause])
        }

        let kind: Kind
        let signature: WebAssemblyFunctionType
        let opening: Int
        let height: Int
        var unreachable = false
        var initialized: [UInt32] = []

        var label: [Value] { kind == .loop ? signature.parameters : signature.results }
    }

    let context: ValidationContext
    let body: WebAssemblyFunctionBody
    var budget: WebAssemblyValidationLimits
    var reader: BinaryReader
    var instructions: [Instruction] = []
    var localSlots: [UInt32: UInt32] = [:]
    var referencedLocals: [Value] = []
    var initialized: Set<UInt32> = []
    var controls: [Frame] = []
    // nil represents the unknown value type in stack-polymorphic code.
    var operands: [Value?] = []
    var maxOperandDepth = 0
    var maxLabelDepth = 0

    mutating func validate(results: [Value]) throws {
        let signature = WebAssemblyFunctionType(parameters: [], results: results)
        controls.append(Frame(kind: .function, signature: signature, opening: 0, height: 0))
        while !controls.isEmpty {
            if instructions.count.isMultiple(of: 1024), reader.isCancelled() { throw CancellationError() }
            guard !reader.isAtEnd else { throw Failure.missingEnd }
            guard budget.maximumInstructions > 0 else { throw Failure.instructionLimit }
            budget.maximumInstructions -= 1
            let opcode = try reader.readByte(or: .truncatedSectionContents)
            let decoded = try instruction(opcode)
            instructions.append(decoded)
        }
        guard reader.isAtEnd else { throw Failure.trailingInstructions }
    }

    mutating func pop() throws -> Value? {
        let frame = controls[controls.count - 1]
        if operands.count > frame.height { return operands.removeLast() }
        guard frame.unreachable else { throw Failure.stackUnderflow }
        return nil
    }

    mutating func pop(_ expected: Value) throws {
        if let actual = try pop(), !context.definitions.accepts(expected, actual) {
            throw Failure.typeMismatch
        }
    }

    mutating func push(_ value: Value?) throws {
        guard operands.count < budget.maximumOperands else { throw Failure.operandLimit }
        operands.append(value)
        if operands.count > maxOperandDepth { maxOperandDepth = operands.count }
    }

    // A tiny call, block or branch can reuse a very large type vector many times.
    mutating func charge(_ count: Int) throws {
        guard count <= budget.maximumSignatureValues else { throw Failure.signatureLimit }
        budget.maximumSignatureValues -= count
    }

    mutating func consume(_ types: [Value]) throws {
        try charge(types.count)
        for type in types.reversed() { try pop(type) }
    }

    mutating func produce(_ types: [Value]) throws {
        try charge(types.count)
        for type in types { try push(type) }
    }

    mutating func unreachable() {
        let index = controls.count - 1
        operands.removeLast(operands.count - controls[index].height)
        controls[index].unreachable = true
    }

    mutating func open(_ kind: Frame.Kind) throws -> Instruction {
        guard controls.count <= budget.maximumNesting else { throw Failure.nestingLimit }
        let type = try readBlockType()
        if kind == .ifThen { try pop(.i32) }
        try consume(type.parameters)
        controls.append(
            Frame(kind: kind, signature: type, opening: instructions.count, height: operands.count)
        )
        if controls.count - 1 > maxLabelDepth { maxLabelDepth = controls.count - 1 }
        try produce(type.parameters)
        // Patched with the delimiter index when this block closes.
        return .nop
    }

    mutating func openTryTable() throws -> Instruction {
        guard controls.count <= budget.maximumNesting else { throw Failure.nestingLimit }
        let type = try readBlockType()
        let clauses: [TryCatchClause] = try reader.readVector(limits: context.limits) { reader in
            let byte = try reader.readByte(or: .truncatedSectionContents)
            guard let kind = TryCatchClause.Kind(rawValue: byte) else {
                throw Failure.unsupportedInstruction(opcode: byte, offset: reader.offset - 1)
            }
            let tag =
                (kind == .catch || kind == .catchRef)
                ? try reader.readUnsignedLEB32()
                : 0
            let depth = try reader.readUnsignedLEB32()
            return TryCatchClause(kind: kind, tag: tag, labelDepth: depth)
        }
        try charge(clauses.count)
        // Catch clause labels resolve in the enclosing scope before pushing the try_table frame.
        for clause in clauses {
            let target = try label(clause.labelDepth)
            let expected: [Value]
            switch clause.kind {
            case .catch:
                expected = try context.tag(clause.tag).parameters
            case .catchRef:
                expected = try context.tag(clause.tag).parameters + [.ref(.exception)]
            case .catchAll:
                expected = []
            case .catchAllRef:
                expected = [.ref(.exception)]
            }
            guard target.count == expected.count,
                zip(target, expected).allSatisfy({ context.definitions.accepts($0, $1) })
            else { throw Failure.typeMismatch }
        }
        try consume(type.parameters)
        controls.append(
            Frame(
                kind: .tryTable(clauses),
                signature: type,
                opening: instructions.count,
                height: operands.count
            )
        )
        if controls.count - 1 > maxLabelDepth { maxLabelDepth = controls.count - 1 }
        try produce(type.parameters)
        return .nop
    }

    private mutating func readBlockType() throws -> WebAssemblyFunctionType {
        let first = try reader.readByte(or: .truncatedSectionContents)
        if first == 0x40 { return .init(parameters: [], results: []) }
        if first & 0xc0 == 0x40 {
            let value = try reader.readValueType(firstByte: first)
            try value.checkTypeIndex(count: context.types.count)
            return .init(parameters: [], results: [value])
        }
        let index = try reader.readSignedLEB33(firstByte: first)
        guard let type = UInt32(exactly: index) else { throw Failure.invalidBlockType }
        return try context.type(type)
    }

    mutating func close(isElse: Bool) throws -> Instruction {
        let frame = controls[controls.count - 1]
        guard !isElse || frame.kind == .ifThen else { throw Failure.unexpectedElse }
        let type = frame.signature
        try consume(type.results)
        guard operands.count == frame.height else { throw Failure.extraOperands }
        for local in frame.initialized { initialized.remove(local) }
        controls.removeLast()

        let p = UInt32(type.parameters.count)
        let r = UInt32(type.results.count)
        // Each instruction occupies at least one byte of a u32-sized function body.
        let delimiter = UInt32(instructions.count)
        switch frame.kind {
        case .function: return .end
        case .block: instructions[frame.opening] = .block(parameters: p, results: r, end: delimiter)
        case .loop: instructions[frame.opening] = .loop(parameters: p, results: r, end: delimiter)
        case .ifThen:
            instructions[frame.opening] = .ifThen(parameters: p, results: r, alternate: delimiter)
            if isElse {
                controls.append(
                    Frame(kind: .else, signature: type, opening: instructions.count, height: frame.height)
                )
                try produce(type.parameters)
                return .nop
            }
            // The absent arm is an empty instruction sequence.
            guard type.results.elementsEqual(type.parameters, by: { context.definitions.accepts($0, $1) })
            else { throw Failure.missingElse }
        case .else: instructions[frame.opening] = .else(end: delimiter)
        case .tryTable(let clauses):
            instructions[frame.opening] = .tryTable(
                parameters: p,
                results: r,
                end: delimiter,
                catches: clauses
            )
        }
        try produce(type.results)
        return .end
    }

    func label(_ depth: UInt32) throws -> [Value] {
        guard depth < controls.count else { throw Failure.invalidLabel(depth) }
        return controls[controls.count - 1 - Int(depth)].label
    }

    mutating func branch(conditional: Bool) throws -> Instruction {
        let depth = try reader.readUnsignedLEB32()
        let types = try label(depth)
        if conditional { try pop(.i32) }
        try consume(types)
        if conditional {
            try produce(types)
            return .branchIf(depth)
        }
        unreachable()
        return .branch(depth)
    }

    mutating func branchTable() throws -> Instruction {
        let targets = try reader.readVector(limits: context.limits) { try $0.readUnsignedLEB32() }
        let fallback = try reader.readUnsignedLEB32()
        let types = try label(fallback)
        try pop(.i32)
        // Check each target against the same actual stack, including unknowns.
        let available = operands.count - controls[controls.count - 1].height
        for depth in targets {
            let target = try label(depth)
            guard target.count == types.count else { throw Failure.inconsistentBranchArity }
            try charge(target.count)
            for offset in 0..<min(available, target.count) {
                if let actual = operands[operands.count - 1 - offset],
                    !context.definitions.accepts(target[target.count - 1 - offset], actual)
                {
                    throw Failure.typeMismatch
                }
            }
        }
        try consume(types)
        unreachable()
        return .branchTable(targets, fallback: fallback)
    }
}
