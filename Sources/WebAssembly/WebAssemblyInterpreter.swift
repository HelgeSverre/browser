/// Guest calls use explicit activation records. Locals occupy the bottom of
/// each activation's region of the value stack, followed by operands.
struct WebAssemblyInterpreter {
    private struct Frame {
        let instance: WebAssemblyInstance
        let instructions: [WebAssemblyInstruction]
        let base: Int
        let labelBase: Int
        let callerStackLimit: Int
        let resultCount: Int
        var pc = 0
    }

    private struct Label {
        let height: Int
        let arity: Int
        let destination: Int
        let repeats: Bool
    }

    let limits: WebAssemblyExecutionLimits
    let budget: WebAssemblyExecutionBudget
    private var frames: [Frame] = []
    private var labels: [Label] = []
    private var stack: [WebAssemblyValue] = []
    private var stackLimit: Int

    init(limits: WebAssemblyExecutionLimits, budget: WebAssemblyExecutionBudget) {
        self.limits = limits
        self.budget = budget
        stackLimit = limits.maximumStackValues
    }

    mutating func run(_ function: WebAssemblyFunction, arguments: [WebAssemblyValue]) throws
        -> [WebAssemblyValue]
    {
        try budget.consume(0)
        stack = arguments
        try enter(function)
        while var frame = frames.popLast() {
            try execute(&frame)
        }
        return stack
    }

    // Keep the current activation local until a call suspends it.
    private mutating func execute(_ frame: inout Frame) throws {
        while true {
            try budget.step()
            let instruction = frame.instructions[frame.pc]
            frame.pc += 1
            switch instruction {
            case .unreachable: throw WebAssemblyTrap.unreachable
            case .nop: break
            case .drop: stack.removeLast()
            case .select:
                let condition = try stack.popI32()
                let second = stack.removeLast()
                if condition == 0 { stack[stack.count - 1] = second }
            case .refIsNull:
                let null = stack.removeLast().isNull
                stack.append(.i32(null ? 1 : 0))
            case .nonNull: if stack.last!.isNull { throw WebAssemblyTrap.nullReference }
            case .referenceEqual:
                let b = stack.removeLast()
                let a = stack.removeLast()
                stack.append(.i32(a == b || (a.isNull && b.isNull) ? 1 : 0))
            case .branchNull(let depth, let whenNull):
                let null = stack.last!.isNull
                if null { stack.removeLast() }
                if null == whenNull && !branch(depth, frame: &frame) { return leave(frame) }
            case .callReference(let tail):
                guard case .function(let function?) = stack.removeLast() else {
                    throw WebAssemblyTrap.nullReference
                }
                return try call(function, from: frame, tail: tail)
            case .gc(let op):
                if op.opcode == 24 || op.opcode == 25 {
                    let value = stack.last!
                    let matches =
                        value.isNull
                        ? op.target.defaultable
                        : value.matches(op.target, in: frame.instance.module.declarations.definitions)
                    if matches == (op.opcode == 24) && !branch(op.auxiliary, frame: &frame) {
                        return leave(frame)
                    }
                } else {
                    try stack.gc(op, instance: frame.instance, budget: budget)
                }
            case .constant(let expression):
                stack.append(try frame.instance.evaluate(expression, budget: budget))
            case .globalSet(let index): try frame.instance.globals[Int(index)].set(stack.removeLast())
            case .localGet(let index): stack.append(stack[frame.base + Int(index)])
            case .localSet(let index): stack[frame.base + Int(index)] = stack.removeLast()
            case .localTee(let index): stack[frame.base + Int(index)] = stack[stack.count - 1]
            case .call(let index, let tail):
                return try call(frame.instance.function(index), from: frame, tail: tail)
            case .block(let parameters, let results, let end):
                open(parameters, results, destination: Int(end) + 1)
            case .loop(let parameters, _, _):
                open(parameters, parameters, destination: frame.pc, repeats: true)
            case .ifThen(let parameters, let results, let alternate):
                let condition = try stack.popI32()
                let delimiter = Int(alternate)
                if case .else(let end) = frame.instructions[delimiter] {
                    open(parameters, results, destination: Int(end) + 1)
                    if condition == 0 { frame.pc = delimiter + 1 }
                } else if condition == 0 {
                    frame.pc = delimiter + 1
                } else {
                    open(parameters, results, destination: delimiter + 1)
                }
            case .else(let end):
                labels.removeLast()
                frame.pc = Int(end) + 1
            case .end:
                if labels.count == frame.labelBase { return leave(frame) }
                labels.removeLast()
            case .return: return leave(frame)
            case .branch(let depth):
                if !branch(depth, frame: &frame) { return leave(frame) }
            case .branchIf(let depth):
                if try stack.popI32() != 0, !branch(depth, frame: &frame) { return leave(frame) }
            case .branchTable(let depths, let fallback):
                let index = Int(UInt32(bitPattern: try stack.popI32()))
                let depth = index < depths.count ? depths[index] : fallback
                if !branch(depth, frame: &frame) { return leave(frame) }
            case .vector(let op): try stack.vector(op)
            case .wideArithmetic(let opcode): try stack.wideArithmetic(opcode)
            case .numeric(let opcode): try stack.numeric(opcode)
            case .saturatingConversion(let opcode): try stack.saturatingConversion(opcode)
            case .callIndirect(let type, let table, let tail):
                let target = try frame.instance.storage.indirectFunction(
                    table: table,
                    index: stack.popAddress(),
                    type: frame.instance.module.declarations.functionTypes[Int(type)],
                    expected: type,
                    declarations: frame.instance.module.declarations
                )
                return try call(target, from: frame, tail: tail)
            default:
                try frame.instance.storage.execute(instruction, stack: &stack, budget: budget)
            }
            guard stack.count <= stackLimit, labels.count <= limits.maximumStackValues else {
                throw WebAssemblyTrap.stackOverflow
            }
        }
    }

    private mutating func call(_ target: WebAssemblyFunction, from frame: Frame, tail: Bool) throws {
        if tail { leave(frame, keeping: target.type.parameters.count) } else { frames.append(frame) }
        try enter(target)
    }

    private mutating func enter(_ function: WebAssemblyFunction) throws {
        guard frames.count < limits.maximumCallDepth else { throw WebAssemblyTrap.callDepthExceeded }
        guard stack.count <= stackLimit else { throw WebAssemblyTrap.stackOverflow }
        let base = stack.count - function.type.parameters.count
        switch function.body {
        case .host:
            try budget.consume(1 + function.type.parameters.count / 256 + function.type.results.count / 256)
            let arguments = Array(stack[base...])
            stack.removeLast(arguments.count)
            let results = try function.call(arguments)
            guard results.count <= stackLimit - base else {
                throw WebAssemblyTrap.stackOverflow
            }
            stack.append(contentsOf: results)
        case .guest(let instance, let index):
            let functionBody = instance.module.functions[index]
            let count = Int(functionBody.body.localCount)
            guard count <= stackLimit - stack.count else {
                throw WebAssemblyTrap.stackOverflow
            }
            // Explicit stack and fuel budgets still count all declared locals, including unused ones.
            let callerStackLimit = stackLimit
            stackLimit -= count - functionBody.referencedLocals.count
            for run in functionBody.body.locals {
                try budget.consume(1 + Int(run.count) / 256)
            }
            for type in functionBody.referencedLocals {
                stack.append(
                    try WebAssemblyValue(zero: type, types: instance.module.declarations.definitions)
                )
            }
            frames.append(
                Frame(
                    instance: instance,
                    instructions: functionBody.instructions,
                    base: base,
                    labelBase: labels.count,
                    callerStackLimit: callerStackLimit,
                    resultCount: function.type.results.count
                )
            )
        case .stored: throw WebAssemblyTrap.uninitializedElement
        }
    }

    private mutating func open(
        _ parameters: UInt32,
        _ results: UInt32,
        destination: Int,
        repeats: Bool = false
    ) {
        labels.append(
            Label(
                height: stack.count - Int(parameters),
                arity: Int(results),
                destination: destination,
                repeats: repeats
            )
        )
    }

    private mutating func leave(_ frame: Frame, keeping count: Int? = nil) {
        stackLimit = frame.callerStackLimit
        stack.removeSubrange(frame.base..<(stack.count - (count ?? frame.resultCount)))
        labels.removeLast(labels.count - frame.labelBase)
    }

    private mutating func branch(_ depth: UInt32, frame: inout Frame) -> Bool {
        let index = labels.count - 1 - Int(depth)
        guard index >= frame.labelBase else { return false }
        let label = labels[index]
        stack.removeSubrange(label.height..<(stack.count - label.arity))
        labels.removeLast(Int(depth) + (label.repeats ? 0 : 1))
        frame.pc = label.destination
        return true
    }
}

extension WebAssemblyValue {
    init(zero type: WebAssemblyValueType, types: [GCType]) throws {
        switch type {
        case .i32: self = .i32(0)
        case .i64: self = .i64(0)
        case .f32: self = .f32(0)
        case .f64: self = .f64(0)
        case .reference(let reference):
            self = .null(reference.heapType, types: types)
        case .v128: self = .v128(0)
        }
    }
}
