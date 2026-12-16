/// Guest calls use explicit activation records. Locals occupy the bottom of
/// each activation's region of the value stack, followed by operands.
struct WebAssemblyInterpreter {
    private struct Frame {
        let instance: WebAssemblyInstance
        let instructions: [WebAssemblyInstruction]
        let base: Int
        let labelBase: Int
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
    var budget: WebAssemblyExecutionBudget
    private var frames: [Frame] = []
    private var labels: [Label] = []
    private var stack: [WebAssemblyValue] = []

    init(limits: WebAssemblyExecutionLimits, budget: WebAssemblyExecutionBudget) {
        self.limits = limits
        self.budget = budget
    }

    mutating func run(_ function: WebAssemblyFunction, arguments: [WebAssemblyValue]) throws
        -> [WebAssemblyValue]
    {
        stack = arguments
        try enter(function)
        while !frames.isEmpty {
            try budget.consume()
            let current = frames.count - 1
            let frame = frames[current]
            frames[current].pc += 1
            let instruction = frame.instructions[frame.pc]
            switch instruction {
            case .unreachable: throw WebAssemblyTrap.unreachable
            case .nop: break
            case .drop: stack.removeLast()
            case .select:
                let condition = try stack.popI32()
                let second = stack.removeLast()
                if condition == 0 { stack[stack.count - 1] = second }
            case .refIsNull:
                switch stack.removeLast() {
                case .external(nil), .function(nil): stack.append(.i32(1))
                default: stack.append(.i32(0))
                }
            case .constant(let expression): stack.append(frame.instance.evaluate(expression))
            case .globalSet(let index): try frame.instance.globals[Int(index)].set(stack.removeLast())
            case .localGet(let index): stack.append(stack[frame.base + Int(index)])
            case .localSet(let index): stack[frame.base + Int(index)] = stack.removeLast()
            case .localTee(let index): stack[frame.base + Int(index)] = stack[stack.count - 1]
            case .call(let index): try enter(frame.instance.function(index))
            case .block(let parameters, let results, let end):
                open(parameters, results, destination: Int(end) + 1)
            case .loop(let parameters, _, _):
                open(parameters, parameters, destination: frame.pc + 1, repeats: true)
            case .ifThen(let parameters, let results, let alternate):
                let condition = try stack.popI32()
                let delimiter = Int(alternate)
                if case .else(let end) = frame.instructions[delimiter] {
                    open(parameters, results, destination: Int(end) + 1)
                    if condition == 0 { frames[current].pc = delimiter + 1 }
                } else if condition == 0 {
                    frames[current].pc = delimiter + 1
                } else {
                    open(parameters, results, destination: delimiter + 1)
                }
            case .else(let end):
                labels.removeLast()
                frames[current].pc = Int(end) + 1
            case .end:
                if labels.count == frame.labelBase { leave(frame) } else { labels.removeLast() }
            case .return: leave(frame)
            case .branch(let depth): branch(depth, frame: frame)
            case .branchIf(let depth):
                if try stack.popI32() != 0 { branch(depth, frame: frame) }
            case .branchTable(let depths, let fallback):
                let index = Int(UInt32(bitPattern: try stack.popI32()))
                branch(index < depths.count ? depths[index] : fallback, frame: frame)
            case .numeric(let opcode): try stack.numeric(opcode)
            case .saturatingConversion(let opcode): try stack.saturatingConversion(opcode)
            case .callIndirect(let type, let table):
                let target = try frame.instance.storage.indirectFunction(
                    table: table,
                    index: stack.popI32(),
                    type: frame.instance.module.declarations.functionTypes[Int(type)]
                )
                try enter(target)
            default:
                try frame.instance.storage.execute(instruction, stack: &stack, budget: &budget)
            }
            guard stack.count <= limits.maximumStackValues, labels.count <= limits.maximumStackValues else {
                throw WebAssemblyTrap.stackOverflow
            }
        }
        return stack
    }

    private mutating func enter(_ function: WebAssemblyFunction) throws {
        guard frames.count < limits.maximumCallDepth else { throw WebAssemblyTrap.callDepthExceeded }
        guard stack.count <= limits.maximumStackValues else { throw WebAssemblyTrap.stackOverflow }
        let base = stack.count - function.type.parameters.count
        switch function.body {
        case .host:
            try budget.consume(1 + function.type.parameters.count / 256 + function.type.results.count / 256)
            let arguments = Array(stack[base...])
            stack.removeLast(arguments.count)
            let results = try function.call(arguments)
            guard results.count <= limits.maximumStackValues - base else {
                throw WebAssemblyTrap.stackOverflow
            }
            stack.append(contentsOf: results)
        case .guest(let instance, let index):
            let functionBody = instance.module.functions[index]
            let count = Int(functionBody.body.localCount)
            guard count <= limits.maximumStackValues - stack.count else {
                throw WebAssemblyTrap.stackOverflow
            }
            for run in functionBody.body.locals {
                try budget.consume(1 + Int(run.count) / 256)
                let initial = try WebAssemblyValue(zero: run.type)
                stack.append(contentsOf: repeatElement(initial, count: Int(run.count)))
            }
            frames.append(
                Frame(
                    instance: instance,
                    instructions: functionBody.instructions,
                    base: base,
                    labelBase: labels.count,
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

    private mutating func leave(_ frame: Frame) {
        stack.removeSubrange(frame.base..<(stack.count - frame.resultCount))
        labels.removeLast(labels.count - frame.labelBase)
        frames.removeLast()
    }

    private mutating func branch(_ depth: UInt32, frame: Frame) {
        let index = labels.count - 1 - Int(depth)
        if index < frame.labelBase {
            leave(frame)
            return
        }
        let label = labels[index]
        stack.removeSubrange(label.height..<(stack.count - label.arity))
        labels.removeLast(Int(depth) + (label.repeats ? 0 : 1))
        frames[frames.count - 1].pc = label.destination
    }
}

extension WebAssemblyValue {
    fileprivate init(zero type: WebAssemblyValueType) throws {
        switch type {
        case .i32: self = .i32(0)
        case .i64: self = .i64(0)
        case .f32: self = .f32(0)
        case .f64: self = .f64(0)
        case .reference(let reference):
            self = reference.heapType == .function ? .function(nil) : .external(nil)
        case .v128: throw WebAssemblyTrap.typeMismatch
        }
    }
}
