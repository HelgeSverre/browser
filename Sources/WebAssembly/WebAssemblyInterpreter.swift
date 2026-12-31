/// Guest calls use explicit activation records over an unboxed `UInt64` value stack.
/// Reference and `v128` values live in a lazily allocated parallel side buffer so
/// pure scalar execution avoids ARC traffic, COW checks, and per-slot boxing.
struct WebAssemblyInterpreter {
    private struct Frame {
        let instance: WebAssemblyInstance
        let compiled: CompiledFunction
        let base: Int
        let labelBase: Int
        let callerStackLimit: Int
        let resultCount: Int
        var pc: Int
    }

    private struct FastFrame: BitwiseCopyable {
        let instance: Unmanaged<WebAssemblyInstance>
        let compiled: Unmanaged<CompiledFunction>
        let code: UnsafePointer<CompiledInstruction>
        let base: Int
        let labelBase: Int
        let callerStackLimit: Int
        let resultCount: Int
        let pc: Int
    }

    private struct Label: BitwiseCopyable {
        let height: Int
        let arity: Int
        let destination: Int
        let repeats: Bool
        let tryTable: Int

        init(height: Int, arity: Int, destination: Int, repeats: Bool, tryTable: Int = -1) {
            self.height = height
            self.arity = arity
            self.destination = destination
            self.repeats = repeats
            self.tryTable = tryTable
        }
    }

    private enum LoopAction {
        case done
        case switchInstance(Frame)
        case hostCall(Frame, WebAssemblyFunction)
        case tailHostCall(WebAssemblyFunction)
        case cold(Frame, CompiledOpcode, CompiledInstruction)
    }

    let limits: WebAssemblyExecutionLimits
    let budget: WebAssemblyExecutionBudget
    private var stackLimit: Int

    private var bits: UnsafeMutablePointer<UInt64>
    private var side: UnsafeMutablePointer<WebAssemblyValue?>?
    private var stackCapacity: Int
    private var sp = 0

    private var labels: UnsafeMutablePointer<Label>
    private var labelCapacity: Int
    private var labelCount = 0

    private var fastFrames: UnsafeMutablePointer<FastFrame>
    private var frameCapacity: Int
    private var frameCount = 0
    /// Retains caller instances across cross-instance calls and tail calls until frames unwind.
    private var pinnedInstances: [(instance: WebAssemblyInstance, minDepth: Int)] = []

    init(limits: WebAssemblyExecutionLimits, budget: WebAssemblyExecutionBudget) {
        self.limits = limits
        self.budget = budget
        stackLimit = limits.maximumStackValues
        stackCapacity = 1024
        bits = .allocate(capacity: 1024)
        labelCapacity = 64
        labels = .allocate(capacity: 64)
        frameCapacity = 64
        fastFrames = .allocate(capacity: 64)
    }

    private mutating func releaseBuffers() {
        if let side {
            side.deinitialize(count: stackCapacity)
            side.deallocate()
            self.side = nil
        }
        bits.deallocate()
        labels.deallocate()
        fastFrames.deallocate()
        pinnedInstances.removeAll(keepingCapacity: false)
    }

    private mutating func pinInstance(_ instance: WebAssemblyInstance, minDepth: Int) {
        if pinnedInstances.contains(where: { $0.instance === instance && $0.minDepth <= minDepth }) {
            return
        }
        pinnedInstances.append((instance: instance, minDepth: minDepth))
    }

    private mutating func pinCallerIfPresent(_ instance: WebAssemblyInstance) {
        for i in 0..<frameCount where fastFrames[i].instance.takeUnretainedValue() === instance {
            pinInstance(instance, minDepth: i)
            return
        }
    }

    private mutating func unpinAbove(depth: Int) {
        if !pinnedInstances.isEmpty {
            pinnedInstances.removeAll { $0.minDepth >= depth }
        }
    }

    private mutating func growStack(minimum: Int) {
        let newCapacity = max(stackCapacity * 2, minimum)
        let newBits = UnsafeMutablePointer<UInt64>.allocate(capacity: newCapacity)
        newBits.moveInitialize(from: bits, count: sp)
        bits.deallocate()
        bits = newBits
        if let oldSide = side {
            let newSide = UnsafeMutablePointer<WebAssemblyValue?>.allocate(capacity: newCapacity)
            newSide.moveInitialize(from: oldSide, count: sp)
            newSide.advanced(by: sp).initialize(repeating: nil, count: newCapacity - sp)
            oldSide.advanced(by: sp).deinitialize(count: stackCapacity - sp)
            oldSide.deallocate()
            side = newSide
        }
        stackCapacity = newCapacity
    }

    @inline(__always)
    private mutating func ensureStack(_ count: Int) {
        if count > stackCapacity { growStack(minimum: count) }
    }

    private mutating func ensureSide() -> UnsafeMutablePointer<WebAssemblyValue?> {
        if let side { return side }
        let buffer = UnsafeMutablePointer<WebAssemblyValue?>.allocate(capacity: stackCapacity)
        buffer.initialize(repeating: nil, count: stackCapacity)
        side = buffer
        return buffer
    }

    private mutating func growLabels(minimum: Int) {
        let newCapacity = max(labelCapacity * 2, minimum)
        let newLabels = UnsafeMutablePointer<Label>.allocate(capacity: newCapacity)
        newLabels.moveInitialize(from: labels, count: labelCount)
        labels.deallocate()
        labels = newLabels
        labelCapacity = newCapacity
    }

    @inline(__always)
    private mutating func ensureLabels(_ count: Int) {
        if count > labelCapacity { growLabels(minimum: count) }
    }

    private mutating func growFrames(minimum: Int) {
        let newCapacity = max(frameCapacity * 2, minimum)
        let newFrames = UnsafeMutablePointer<FastFrame>.allocate(capacity: newCapacity)
        newFrames.moveInitialize(from: fastFrames, count: frameCount)
        fastFrames.deallocate()
        fastFrames = newFrames
        frameCapacity = newCapacity
    }

    @inline(__always)
    private mutating func ensureFrames(_ count: Int) {
        if count > frameCapacity { growFrames(minimum: count) }
    }

    @inline(__always)
    private mutating func pushValue(_ value: WebAssemblyValue) {
        ensureStack(sp + 1)
        switch value {
        case .i32(let n):
            bits[sp] = UInt64(UInt32(bitPattern: n))
        case .i64(let n):
            bits[sp] = UInt64(bitPattern: n)
        case .f32(let n):
            bits[sp] = UInt64(n)
        case .f64(let n):
            bits[sp] = n
        case .v128, .function, .external, .gc, .i31, .any, .exception:
            let sideBuffer = ensureSide()
            bits[sp] = 0
            sideBuffer[sp] = value
        }
        sp += 1
    }

    @inline(__always)
    private mutating func readValue(at index: Int, type: WebAssemblyValueType) -> WebAssemblyValue {
        switch type {
        case .i32: .i32(Int32(truncatingIfNeeded: bits[index]))
        case .i64: .i64(Int64(bitPattern: bits[index]))
        case .f32: .f32(UInt32(truncatingIfNeeded: bits[index]))
        case .f64: .f64(bits[index])
        case .v128, .reference: side![index]!
        }
    }

    @inline(__always)
    private mutating func popValue(type: WebAssemblyValueType) -> WebAssemblyValue {
        sp -= 1
        switch type {
        case .i32: return .i32(Int32(truncatingIfNeeded: bits[sp]))
        case .i64: return .i64(Int64(bitPattern: bits[sp]))
        case .f32: return .f32(UInt32(truncatingIfNeeded: bits[sp]))
        case .f64: return .f64(bits[sp])
        case .v128, .reference:
            let sideBuffer = side!
            let value = sideBuffer[sp]!
            sideBuffer[sp] = nil
            return value
        }
    }

    @inline(__always)
    private mutating func popAddress(wide: Bool, offset: UInt64 = 0) throws -> Int {
        sp -= 1
        let raw = bits[sp]
        let base = wide ? Int(clamping: raw) : Int(UInt32(truncatingIfNeeded: raw))
        guard offset <= UInt64(Int.max - base) else { throw WebAssemblyTrap.memoryOutOfBounds }
        return base + Int(offset)
    }

    mutating func run(_ function: WebAssemblyFunction, arguments: [WebAssemblyValue]) throws
        -> [WebAssemblyValue]
    {
        defer { releaseBuffers() }
        try budget.consume(0)
        if arguments.count > stackCapacity { growStack(minimum: arguments.count) }
        for arg in arguments {
            pushValue(arg)
        }
        switch function.body {
        case .host:
            try invokeHost(function)
        case .guest(let instance, let index):
            let initial = try enterGuest(
                instance: instance,
                functionIndex: index,
                parameterCount: function.type.parameters.count,
                resultCount: function.type.results.count
            )
            try drive(initial)
        case .stored:
            throw WebAssemblyTrap.uninitializedElement
        }
        let resultTypes = function.type.results
        var results: [WebAssemblyValue] = []
        results.reserveCapacity(resultTypes.count)
        for i in 0..<resultTypes.count {
            results.append(readValue(at: i, type: resultTypes[i]))
        }
        return results
    }

    private mutating func invokeHost(_ function: WebAssemblyFunction) throws {
        guard frameCount < limits.maximumCallDepth else { throw WebAssemblyTrap.callDepthExceeded }
        let paramCount = function.type.parameters.count
        let resultCount = function.type.results.count
        try budget.consume(1 + paramCount / 256 + resultCount / 256)
        let base = sp - paramCount
        var arguments: [WebAssemblyValue] = []
        arguments.reserveCapacity(paramCount)
        for i in 0..<paramCount {
            arguments.append(readValue(at: base + i, type: function.type.parameters[i]))
        }
        if let sideBuffer = side {
            for i in base..<sp { sideBuffer[i] = nil }
        }
        sp = base
        let results = try function.call(arguments)
        guard results.count <= stackLimit - sp else {
            throw WebAssemblyTrap.stackOverflow
        }
        ensureStack(sp + results.count)
        for value in results {
            pushValue(value)
        }
    }

    private mutating func enterGuest(
        instance: WebAssemblyInstance,
        functionIndex: Int,
        parameterCount: Int,
        resultCount: Int,
        hasFuel: Bool,
        fuelRemaining: inout Int,
        pollRemaining: inout Int
    ) throws -> Frame {
        guard frameCount < limits.maximumCallDepth else { throw WebAssemblyTrap.callDepthExceeded }
        guard sp <= stackLimit else { throw WebAssemblyTrap.stackOverflow }
        let base = sp - parameterCount
        let functionBody = instance.module.functions[functionIndex]
        let compiled = functionBody.compiled
        let count = compiled.localCount
        guard count <= stackLimit - sp else {
            throw WebAssemblyTrap.stackOverflow
        }
        let callerStackLimit = stackLimit
        stackLimit -= count - compiled.referencedLocalCount
        let fuelCost = compiled.localFuelCost
        if fuelCost > 0 {
            if hasFuel {
                guard fuelRemaining >= fuelCost else {
                    fuelRemaining = 0
                    budget.fuel = 0
                    throw WebAssemblyTrap.fuelExhausted
                }
                fuelRemaining -= fuelCost
            }
            pollRemaining -= fuelCost
            if pollRemaining <= 0 {
                pollRemaining = 256 - ((-pollRemaining) & 255)
                if budget.isCancelled() {
                    budget.fuel = hasFuel ? fuelRemaining : nil
                    budget.pollCounter = UInt8(truncatingIfNeeded: 256 - pollRemaining)
                    throw WebAssemblyTrap.cancelled
                }
            }
        }
        let refLocalCount = compiled.referencedLocalCount
        if refLocalCount > 0 {
            ensureStack(sp + refLocalCount)
            if compiled.hasNonScalarLocals {
                let types = instance.module.declarations.definitions
                let sideBuffer = ensureSide()
                for type in functionBody.referencedLocals {
                    switch type {
                    case .i32, .i64, .f32, .f64:
                        bits[sp] = 0
                    case .reference(let reference):
                        bits[sp] = 0
                        sideBuffer[sp] = .null(reference.heapType, types: types)
                    case .v128:
                        bits[sp] = 0
                        sideBuffer[sp] = .v128(0)
                    }
                    sp += 1
                }
            } else {
                for i in 0..<refLocalCount {
                    bits[sp + i] = 0
                }
                sp += refLocalCount
            }
        }
        return Frame(
            instance: instance,
            compiled: compiled,
            base: base,
            labelBase: labelCount,
            callerStackLimit: callerStackLimit,
            resultCount: resultCount,
            pc: 0
        )
    }

    private mutating func enterGuest(
        instance: WebAssemblyInstance,
        functionIndex: Int,
        parameterCount: Int,
        resultCount: Int
    ) throws -> Frame {
        let hasFuel = budget.fuel != nil
        var fuelRemaining = budget.fuel ?? 0
        var pollRemaining = 256 - Int(budget.pollCounter)
        defer {
            budget.fuel = hasFuel ? fuelRemaining : nil
            budget.pollCounter = UInt8(truncatingIfNeeded: 256 - min(max(pollRemaining, 1), 256))
        }
        return try enterGuest(
            instance: instance,
            functionIndex: functionIndex,
            parameterCount: parameterCount,
            resultCount: resultCount,
            hasFuel: hasFuel,
            fuelRemaining: &fuelRemaining,
            pollRemaining: &pollRemaining
        )
    }

    private mutating func drive(_ initial: Frame) throws {
        var current = initial
        while true {
            let action: LoopAction
            if let memory = current.instance.storage.primaryMemory {
                action = try memory.withUnsafeMutableRawBytes { memBase, memCount in
                    try executeLoop(
                        starting: current,
                        memBase: memBase,
                        memCount: memCount,
                        pageSize: memory.pageSize
                    )
                }
            } else {
                action = try executeLoop(starting: current, memBase: nil, memCount: 0)
            }
            switch action {
            case .done:
                return
            case .switchInstance(let next):
                current = next
            case .hostCall(let resume, let host):
                do {
                    try invokeHost(host)
                    current = resume
                } catch let thrown as WebAssemblyThrownException {
                    guard let resumed = try unwind(thrown.exception, from: resume) else { return }
                    current = resumed
                }
            case .tailHostCall(let host):
                try invokeHost(host)
                return
            case .cold(let resume, let opcode, let instr):
                guard let next = try executeCold(resume, opcode: opcode, instr: instr) else { return }
                current = next
            }
        }
    }

    // Keep self inout here. A borrowing call from the dispatch loop copies
    // the interpreter and retains its buffers on every native backedge.
    @inline(__always)
    private mutating func flushSteps(
        pc: Int,
        blockStart: inout Int,
        hasFuel: Bool,
        fuelRemaining: inout Int,
        pollRemaining: inout Int
    ) throws {
        let steps = pc - blockStart
        blockStart = pc
        if hasFuel {
            guard fuelRemaining >= steps else {
                fuelRemaining = 0
                budget.fuel = 0
                throw WebAssemblyTrap.fuelExhausted
            }
            fuelRemaining -= steps
        }
        pollRemaining -= steps
        if pollRemaining <= 0 {
            pollRemaining = 256 - ((-pollRemaining) & 255)
            if budget.isCancelled() {
                budget.fuel = hasFuel ? fuelRemaining : nil
                budget.pollCounter = UInt8(truncatingIfNeeded: 256 - pollRemaining)
                throw WebAssemblyTrap.cancelled
            }
        }
    }

    @inline(__always)
    private static func leaveValues(
        bits: UnsafeMutablePointer<UInt64>,
        side: UnsafeMutablePointer<WebAssemblyValue?>?,
        base: Int,
        sp: inout Int,
        count: Int
    ) {
        let src = sp - count
        if base != src {
            if let sideBuffer = side {
                for i in 0..<count {
                    bits[base + i] = bits[src + i]
                    sideBuffer[base + i] = sideBuffer[src + i]
                }
                for i in (base + count)..<sp {
                    sideBuffer[i] = nil
                }
            } else {
                for i in 0..<count {
                    bits[base + i] = bits[src + i]
                }
            }
        }
        sp = base + count
    }

    @inline(__always)
    private static func branchTo(
        depth: Int,
        labelBase: Int,
        labels: UnsafeMutablePointer<Label>,
        labelCount: inout Int,
        bits: UnsafeMutablePointer<UInt64>,
        side: UnsafeMutablePointer<WebAssemblyValue?>?,
        sp: inout Int,
        pc: inout Int
    ) -> Bool {
        let index = labelCount - 1 - depth
        guard index >= labelBase else { return false }
        let label = labels[index]
        let arity = label.arity
        if arity == 0 {
            if let sideBuffer = side {
                for i in label.height..<sp { sideBuffer[i] = nil }
            }
            sp = label.height
        } else {
            leaveValues(bits: bits, side: side, base: label.height, sp: &sp, count: arity)
        }
        labelCount -= depth + (label.repeats ? 0 : 1)
        pc = label.destination
        return true
    }

    @inline(__always)
    private static func load32(_ memory: UnsafeMutableRawPointer, at offset: UInt64) -> UInt64 {
        UInt64(UInt32(littleEndian: memory.loadUnaligned(fromByteOffset: Int(offset), as: UInt32.self)))
    }

    /// Inner interpreter loop. Keep every hot cursor in a plain local variable
    /// without nested closures capturing mutable state so the compiler can
    /// pin them in hardware registers for the entire execution.
    private mutating func executeLoop(
        starting initialFrame: Frame,
        memBase: UnsafeMutableRawPointer?,
        memCount: Int,
        pageSize: Int = WebAssemblyMemoryInstance.pageSize
    ) throws -> LoopAction {
        let hasFuel = budget.fuel != nil
        var fuelRemaining = budget.fuel ?? 0
        var pollRemaining = 256 - Int(budget.pollCounter)
        let maxCallDepth = limits.maximumCallDepth
        let maxStackValues = limits.maximumStackValues
        let isCancelled = budget.isCancelled

        let instance = initialFrame.instance
        let directCalls = instance.directCallTable
        var compiled = initialFrame.compiled
        var code = compiled.base
        var base = initialFrame.base
        var labelBase = initialFrame.labelBase
        var callerStackLimit = initialFrame.callerStackLimit
        var resultCount = initialFrame.resultCount
        var pc = initialFrame.pc
        var blockStart = pc

        // Mirror struct fields into locals; flush back only on exit or slow calls.
        var sp = self.sp
        var labelCount = self.labelCount
        var frameCount = self.frameCount
        var stackLimit = self.stackLimit
        var bits = self.bits
        var side = self.side
        var labels = self.labels
        var fastFrames = self.fastFrames
        var stackCapacity = self.stackCapacity
        var labelCapacity = self.labelCapacity
        var frameCapacity = self.frameCapacity

        defer {
            self.sp = sp
            self.labelCount = labelCount
            self.frameCount = frameCount
            self.stackLimit = stackLimit
            budget.fuel = hasFuel ? fuelRemaining : nil
            budget.pollCounter = UInt8(truncatingIfNeeded: 256 - min(max(pollRemaining, 1), 256))
        }

        var checkStackLimit =
            compiled.maxOperandDepth > stackLimit - sp
            || compiled.maxLabelDepth > maxStackValues - labelCount
        if compiled.maxOperandDepth <= stackLimit - sp {
            let need = sp + compiled.maxOperandDepth
            if need > stackCapacity {
                self.sp = sp
                growStack(minimum: need)
                bits = self.bits
                side = self.side
                stackCapacity = self.stackCapacity
            }
        }
        if compiled.maxLabelDepth <= maxStackValues - labelCount {
            let need = labelCount + compiled.maxLabelDepth
            if need > labelCapacity {
                self.labelCount = labelCount
                growLabels(minimum: need)
                labels = self.labels
                labelCapacity = self.labelCapacity
            }
        }

        let memLimit1 = memCount &- 1
        let memLimit2 = memCount &- 2
        let memLimit4 = memCount &- 4
        let memLimit8 = memCount &- 8

        while true {
            let instr = code[pc]
            pc &+= 1

            switch instr.opcode {
            case CompiledOpcode.nop.rawValue:
                break

            case CompiledOpcode.binaryLocals.rawValue, CompiledOpcode.load32Local.rawValue:
                // The validated peak includes the original pushes. On failure, execute each
                // instruction normally so traps and fuel are charged at the exact step.
                if !checkStackLimit && side == nil {
                    let lhs = UInt32(truncatingIfNeeded: bits[base &+ Int(instr.a)])
                    if instr.opcode == CompiledOpcode.load32Local.rawValue {
                        // Both the address and the validated memory32 offset fit in 32 bits.
                        let effective = UInt64(lhs) &+ instr.b
                        guard memLimit4 >= 0, effective <= UInt64(memLimit4) else { fallthrough }
                        bits[sp] = Self.load32(memBase!, at: effective)
                        sp &+= 1
                        pc &+= 1
                        continue
                    }
                    let rhs = UInt32(truncatingIfNeeded: bits[base &+ Int(truncatingIfNeeded: instr.b)])
                    let result: UInt32
                    switch instr.aux {
                    case CompiledOpcode.i32Add.rawValue: result = lhs &+ rhs
                    case CompiledOpcode.i32Sub.rawValue: result = lhs &- rhs
                    case CompiledOpcode.i32Mul.rawValue: result = lhs &* rhs
                    case CompiledOpcode.f32Add.rawValue:
                        result = (Float(bitPattern: lhs) + Float(bitPattern: rhs)).bitPattern
                    case CompiledOpcode.f32Sub.rawValue:
                        result = (Float(bitPattern: lhs) - Float(bitPattern: rhs)).bitPattern
                    case CompiledOpcode.f32Mul.rawValue:
                        result = (Float(bitPattern: lhs) * Float(bitPattern: rhs)).bitPattern
                    default: preconditionFailure("Unexpected binary operation on locals")
                    }
                    bits[sp] = UInt64(result)
                    sp &+= 1
                    pc &+= 2
                    continue
                }
                fallthrough

            case CompiledOpcode.localGet.rawValue:
                if checkStackLimit {
                    guard sp < stackLimit else {
                        try flushSteps(
                            pc: pc,
                            blockStart: &blockStart,
                            hasFuel: hasFuel,
                            fuelRemaining: &fuelRemaining,
                            pollRemaining: &pollRemaining
                        )
                        throw WebAssemblyTrap.stackOverflow
                    }
                    if sp &+ 1 > stackCapacity {
                        self.sp = sp
                        growStack(minimum: sp &+ 1)
                        bits = self.bits
                        side = self.side
                        stackCapacity = self.stackCapacity
                    }
                }
                let src = base &+ Int(instr.a)
                bits[sp] = bits[src]
                if let sideBuffer = side { sideBuffer[sp] = sideBuffer[src] }
                sp &+= 1

            case CompiledOpcode.localSet.rawValue:
                sp &-= 1
                let dst = base &+ Int(instr.a)
                bits[dst] = bits[sp]
                if let sideBuffer = side {
                    sideBuffer[dst] = sideBuffer[sp]
                    sideBuffer[sp] = nil
                }

            case CompiledOpcode.localTee.rawValue:
                let dst = base &+ Int(instr.a)
                bits[dst] = bits[sp &- 1]
                if let sideBuffer = side { sideBuffer[dst] = sideBuffer[sp &- 1] }

            case CompiledOpcode.i32Const.rawValue,
                CompiledOpcode.i64Const.rawValue,
                CompiledOpcode.f32Const.rawValue,
                CompiledOpcode.f64Const.rawValue:
                if checkStackLimit {
                    guard sp < stackLimit else {
                        try flushSteps(
                            pc: pc,
                            blockStart: &blockStart,
                            hasFuel: hasFuel,
                            fuelRemaining: &fuelRemaining,
                            pollRemaining: &pollRemaining
                        )
                        throw WebAssemblyTrap.stackOverflow
                    }
                    if sp &+ 1 > stackCapacity {
                        self.sp = sp
                        growStack(minimum: sp &+ 1)
                        bits = self.bits
                        side = self.side
                        stackCapacity = self.stackCapacity
                    }
                }
                bits[sp] = instr.b
                sp &+= 1

            case CompiledOpcode.drop.rawValue:
                sp &-= 1
                if let sideBuffer = side { sideBuffer[sp] = nil }

            case CompiledOpcode.select.rawValue:
                sp &-= 2
                let cond = UInt32(truncatingIfNeeded: bits[sp &+ 1])
                if cond == 0 {
                    bits[sp &- 1] = bits[sp]
                    if let sideBuffer = side { sideBuffer[sp &- 1] = sideBuffer[sp] }
                }
                if let sideBuffer = side {
                    sideBuffer[sp] = nil
                    sideBuffer[sp &+ 1] = nil
                }

            // MARK: Linear memory loads
            case CompiledOpcode.i32Load.rawValue, CompiledOpcode.f32Load.rawValue:
                let rawAddr = bits[sp &- 1]
                let addr = instr.aux == 0 ? (rawAddr & 0xFFFF_FFFF) : rawAddr
                let (effective, overflow) = addr.addingReportingOverflow(instr.b)
                if instr.a != 0 || memLimit4 < 0 || overflow || effective > UInt64(memLimit4) {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    if instr.a == 0 { throw WebAssemblyTrap.memoryOutOfBounds }
                    return .cold(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        CompiledOpcode(rawValue: instr.opcode)!,
                        instr
                    )
                }
                bits[sp &- 1] = Self.load32(memBase!, at: effective)

            case CompiledOpcode.i64Load.rawValue, CompiledOpcode.f64Load.rawValue:
                let rawAddr = bits[sp &- 1]
                let addr = instr.aux == 0 ? (rawAddr & 0xFFFF_FFFF) : rawAddr
                let (effective, overflow) = addr.addingReportingOverflow(instr.b)
                if instr.a != 0 || memLimit8 < 0 || overflow || effective > UInt64(memLimit8) {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    if instr.a == 0 { throw WebAssemblyTrap.memoryOutOfBounds }
                    return .cold(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        CompiledOpcode(rawValue: instr.opcode)!,
                        instr
                    )
                }
                bits[sp &- 1] = UInt64(
                    littleEndian: memBase!.loadUnaligned(fromByteOffset: Int(effective), as: UInt64.self)
                )

            case CompiledOpcode.i32Load8S.rawValue:
                let rawAddr = bits[sp - 1]
                let addr = instr.aux == 0 ? (rawAddr & 0xFFFF_FFFF) : rawAddr
                let (effective, overflow) = addr.addingReportingOverflow(instr.b)
                if instr.a != 0 || memLimit1 < 0 || overflow || effective > UInt64(memLimit1) {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    if instr.a == 0 { throw WebAssemblyTrap.memoryOutOfBounds }
                    return .cold(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        .i32Load8S,
                        instr
                    )
                }
                let v = Int32(Int8(bitPattern: memBase!.load(fromByteOffset: Int(effective), as: UInt8.self)))
                bits[sp - 1] = UInt64(UInt32(bitPattern: v))

            case CompiledOpcode.i32Load8U.rawValue:
                let rawAddr = bits[sp - 1]
                let addr = instr.aux == 0 ? (rawAddr & 0xFFFF_FFFF) : rawAddr
                let (effective, overflow) = addr.addingReportingOverflow(instr.b)
                if instr.a != 0 || memLimit1 < 0 || overflow || effective > UInt64(memLimit1) {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    if instr.a == 0 { throw WebAssemblyTrap.memoryOutOfBounds }
                    return .cold(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        .i32Load8U,
                        instr
                    )
                }
                bits[sp - 1] = UInt64(memBase!.load(fromByteOffset: Int(effective), as: UInt8.self))

            case CompiledOpcode.i32Load16S.rawValue:
                let rawAddr = bits[sp - 1]
                let addr = instr.aux == 0 ? (rawAddr & 0xFFFF_FFFF) : rawAddr
                let (effective, overflow) = addr.addingReportingOverflow(instr.b)
                if instr.a != 0 || memLimit2 < 0 || overflow || effective > UInt64(memLimit2) {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    if instr.a == 0 { throw WebAssemblyTrap.memoryOutOfBounds }
                    return .cold(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        .i32Load16S,
                        instr
                    )
                }
                let raw = Int16(
                    littleEndian: memBase!.loadUnaligned(fromByteOffset: Int(effective), as: Int16.self)
                )
                bits[sp - 1] = UInt64(UInt32(bitPattern: Int32(raw)))

            case CompiledOpcode.i32Load16U.rawValue:
                let rawAddr = bits[sp - 1]
                let addr = instr.aux == 0 ? (rawAddr & 0xFFFF_FFFF) : rawAddr
                let (effective, overflow) = addr.addingReportingOverflow(instr.b)
                if instr.a != 0 || memLimit2 < 0 || overflow || effective > UInt64(memLimit2) {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    if instr.a == 0 { throw WebAssemblyTrap.memoryOutOfBounds }
                    return .cold(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        .i32Load16U,
                        instr
                    )
                }
                let raw = UInt16(
                    littleEndian: memBase!.loadUnaligned(fromByteOffset: Int(effective), as: UInt16.self)
                )
                bits[sp - 1] = UInt64(raw)

            case CompiledOpcode.i64Load8S.rawValue:
                let rawAddr = bits[sp - 1]
                let addr = instr.aux == 0 ? (rawAddr & 0xFFFF_FFFF) : rawAddr
                let (effective, overflow) = addr.addingReportingOverflow(instr.b)
                if instr.a != 0 || memLimit1 < 0 || overflow || effective > UInt64(memLimit1) {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    if instr.a == 0 { throw WebAssemblyTrap.memoryOutOfBounds }
                    return .cold(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        .i64Load8S,
                        instr
                    )
                }
                let v = Int64(Int8(bitPattern: memBase!.load(fromByteOffset: Int(effective), as: UInt8.self)))
                bits[sp - 1] = UInt64(bitPattern: v)

            case CompiledOpcode.i64Load8U.rawValue:
                let rawAddr = bits[sp - 1]
                let addr = instr.aux == 0 ? (rawAddr & 0xFFFF_FFFF) : rawAddr
                let (effective, overflow) = addr.addingReportingOverflow(instr.b)
                if instr.a != 0 || memLimit1 < 0 || overflow || effective > UInt64(memLimit1) {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    if instr.a == 0 { throw WebAssemblyTrap.memoryOutOfBounds }
                    return .cold(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        .i64Load8U,
                        instr
                    )
                }
                bits[sp - 1] = UInt64(memBase!.load(fromByteOffset: Int(effective), as: UInt8.self))

            case CompiledOpcode.i64Load16S.rawValue:
                let rawAddr = bits[sp - 1]
                let addr = instr.aux == 0 ? (rawAddr & 0xFFFF_FFFF) : rawAddr
                let (effective, overflow) = addr.addingReportingOverflow(instr.b)
                if instr.a != 0 || memLimit2 < 0 || overflow || effective > UInt64(memLimit2) {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    if instr.a == 0 { throw WebAssemblyTrap.memoryOutOfBounds }
                    return .cold(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        .i64Load16S,
                        instr
                    )
                }
                let raw = Int16(
                    littleEndian: memBase!.loadUnaligned(fromByteOffset: Int(effective), as: Int16.self)
                )
                bits[sp - 1] = UInt64(bitPattern: Int64(raw))

            case CompiledOpcode.i64Load16U.rawValue:
                let rawAddr = bits[sp - 1]
                let addr = instr.aux == 0 ? (rawAddr & 0xFFFF_FFFF) : rawAddr
                let (effective, overflow) = addr.addingReportingOverflow(instr.b)
                if instr.a != 0 || memLimit2 < 0 || overflow || effective > UInt64(memLimit2) {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    if instr.a == 0 { throw WebAssemblyTrap.memoryOutOfBounds }
                    return .cold(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        .i64Load16U,
                        instr
                    )
                }
                let raw = UInt16(
                    littleEndian: memBase!.loadUnaligned(fromByteOffset: Int(effective), as: UInt16.self)
                )
                bits[sp - 1] = UInt64(raw)

            case CompiledOpcode.i64Load32S.rawValue:
                let rawAddr = bits[sp - 1]
                let addr = instr.aux == 0 ? (rawAddr & 0xFFFF_FFFF) : rawAddr
                let (effective, overflow) = addr.addingReportingOverflow(instr.b)
                if instr.a != 0 || memLimit4 < 0 || overflow || effective > UInt64(memLimit4) {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    if instr.a == 0 { throw WebAssemblyTrap.memoryOutOfBounds }
                    return .cold(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        .i64Load32S,
                        instr
                    )
                }
                let raw = Int32(
                    littleEndian: memBase!.loadUnaligned(fromByteOffset: Int(effective), as: Int32.self)
                )
                bits[sp - 1] = UInt64(bitPattern: Int64(raw))

            case CompiledOpcode.i64Load32U.rawValue:
                let rawAddr = bits[sp - 1]
                let addr = instr.aux == 0 ? (rawAddr & 0xFFFF_FFFF) : rawAddr
                let (effective, overflow) = addr.addingReportingOverflow(instr.b)
                if instr.a != 0 || memLimit4 < 0 || overflow || effective > UInt64(memLimit4) {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    if instr.a == 0 { throw WebAssemblyTrap.memoryOutOfBounds }
                    return .cold(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        .i64Load32U,
                        instr
                    )
                }
                bits[sp - 1] = Self.load32(memBase!, at: effective)

            // MARK: Linear memory stores
            case CompiledOpcode.i32Store.rawValue, CompiledOpcode.f32Store.rawValue:
                let rawAddr = bits[sp &- 2]
                let addr = instr.aux == 0 ? (rawAddr & 0xFFFF_FFFF) : rawAddr
                let (effective, overflow) = addr.addingReportingOverflow(instr.b)
                if instr.a != 0 || memLimit4 < 0 || overflow || effective > UInt64(memLimit4) {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    if instr.a == 0 { throw WebAssemblyTrap.memoryOutOfBounds }
                    return .cold(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        CompiledOpcode(rawValue: instr.opcode)!,
                        instr
                    )
                }
                if hasFuel {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: true,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                }
                let value = UInt32(truncatingIfNeeded: bits[sp &- 1]).littleEndian
                memBase!.storeBytes(of: value, toByteOffset: Int(effective), as: UInt32.self)
                sp &-= 2

            case CompiledOpcode.i64Store.rawValue, CompiledOpcode.f64Store.rawValue:
                let rawAddr = bits[sp &- 2]
                let addr = instr.aux == 0 ? (rawAddr & 0xFFFF_FFFF) : rawAddr
                let (effective, overflow) = addr.addingReportingOverflow(instr.b)
                if instr.a != 0 || memLimit8 < 0 || overflow || effective > UInt64(memLimit8) {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    if instr.a == 0 { throw WebAssemblyTrap.memoryOutOfBounds }
                    return .cold(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        CompiledOpcode(rawValue: instr.opcode)!,
                        instr
                    )
                }
                if hasFuel {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: true,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                }
                memBase!.storeBytes(
                    of: bits[sp &- 1].littleEndian,
                    toByteOffset: Int(effective),
                    as: UInt64.self
                )
                sp &-= 2

            case CompiledOpcode.i32Store8.rawValue, CompiledOpcode.i64Store8.rawValue:
                let rawAddr = bits[sp - 2]
                let addr = instr.aux == 0 ? (rawAddr & 0xFFFF_FFFF) : rawAddr
                let (effective, overflow) = addr.addingReportingOverflow(instr.b)
                if instr.a != 0 || memLimit1 < 0 || overflow || effective > UInt64(memLimit1) {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    if instr.a == 0 { throw WebAssemblyTrap.memoryOutOfBounds }
                    return .cold(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        CompiledOpcode(rawValue: instr.opcode)!,
                        instr
                    )
                }
                if hasFuel {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: true,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                }
                memBase!.storeBytes(
                    of: UInt8(truncatingIfNeeded: bits[sp - 1]),
                    toByteOffset: Int(effective),
                    as: UInt8.self
                )
                sp -= 2

            case CompiledOpcode.i32Store16.rawValue, CompiledOpcode.i64Store16.rawValue:
                let rawAddr = bits[sp - 2]
                let addr = instr.aux == 0 ? (rawAddr & 0xFFFF_FFFF) : rawAddr
                let (effective, overflow) = addr.addingReportingOverflow(instr.b)
                if instr.a != 0 || memLimit2 < 0 || overflow || effective > UInt64(memLimit2) {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    if instr.a == 0 { throw WebAssemblyTrap.memoryOutOfBounds }
                    return .cold(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        CompiledOpcode(rawValue: instr.opcode)!,
                        instr
                    )
                }
                if hasFuel {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: true,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                }
                let value = UInt16(truncatingIfNeeded: bits[sp - 1]).littleEndian
                memBase!.storeBytes(of: value, toByteOffset: Int(effective), as: UInt16.self)
                sp -= 2

            case CompiledOpcode.i64Store32.rawValue:
                let rawAddr = bits[sp - 2]
                let addr = instr.aux == 0 ? (rawAddr & 0xFFFF_FFFF) : rawAddr
                let (effective, overflow) = addr.addingReportingOverflow(instr.b)
                if instr.a != 0 || memLimit4 < 0 || overflow || effective > UInt64(memLimit4) {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    if instr.a == 0 { throw WebAssemblyTrap.memoryOutOfBounds }
                    return .cold(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        .i64Store32,
                        instr
                    )
                }
                if hasFuel {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: true,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                }
                let value = UInt32(truncatingIfNeeded: bits[sp - 1]).littleEndian
                memBase!.storeBytes(of: value, toByteOffset: Int(effective), as: UInt32.self)
                sp -= 2

            // MARK: Control flow
            case CompiledOpcode.block.rawValue:
                if checkStackLimit {
                    guard labelCount < maxStackValues else {
                        try flushSteps(
                            pc: pc,
                            blockStart: &blockStart,
                            hasFuel: hasFuel,
                            fuelRemaining: &fuelRemaining,
                            pollRemaining: &pollRemaining
                        )
                        throw WebAssemblyTrap.stackOverflow
                    }
                    if labelCount + 1 > labelCapacity {
                        self.labelCount = labelCount
                        growLabels(minimum: labelCount + 1)
                        labels = self.labels
                        labelCapacity = self.labelCapacity
                    }
                }
                let params = Int(UInt32(truncatingIfNeeded: instr.b))
                let results = Int(UInt32(truncatingIfNeeded: instr.b >> 32))
                labels[labelCount] = Label(
                    height: sp - params,
                    arity: results,
                    destination: Int(instr.a) + 1,
                    repeats: false
                )
                labelCount += 1

            case CompiledOpcode.tryTable.rawValue:
                if checkStackLimit {
                    guard labelCount < maxStackValues else {
                        try flushSteps(
                            pc: pc,
                            blockStart: &blockStart,
                            hasFuel: hasFuel,
                            fuelRemaining: &fuelRemaining,
                            pollRemaining: &pollRemaining
                        )
                        throw WebAssemblyTrap.stackOverflow
                    }
                    if labelCount + 1 > labelCapacity {
                        self.labelCount = labelCount
                        growLabels(minimum: labelCount + 1)
                        labels = self.labels
                        labelCapacity = self.labelCapacity
                    }
                }
                let table = compiled.tryTables[Int(instr.a)]
                labels[labelCount] = Label(
                    height: sp - Int(table.parameters),
                    arity: Int(table.results),
                    destination: Int(table.end) + 1,
                    repeats: false,
                    tryTable: Int(instr.a)
                )
                labelCount += 1

            case CompiledOpcode.loop.rawValue:
                if checkStackLimit {
                    guard labelCount < maxStackValues else {
                        try flushSteps(
                            pc: pc,
                            blockStart: &blockStart,
                            hasFuel: hasFuel,
                            fuelRemaining: &fuelRemaining,
                            pollRemaining: &pollRemaining
                        )
                        throw WebAssemblyTrap.stackOverflow
                    }
                    if labelCount + 1 > labelCapacity {
                        self.labelCount = labelCount
                        growLabels(minimum: labelCount + 1)
                        labels = self.labels
                        labelCapacity = self.labelCapacity
                    }
                }
                let params = Int(UInt32(truncatingIfNeeded: instr.b))
                labels[labelCount] = Label(
                    height: sp - params,
                    arity: params,
                    destination: pc,
                    repeats: true
                )
                labelCount += 1
                // A zero-parameter, stack-neutral loop can run one iteration at a time
                // without materializing its operands. Keep the regular label for end.
                if params == 0, !checkStackLimit, !hasFuel, side == nil,
                    let cache = instance.scalarLoops, let memBase,
                    instance.storage.primaryMemory?.isShared == false,
                    let run = cache.iteration(code: code + pc, count: Int(instr.a) - pc, locals: sp - base)
                {
                    let start = pc
                    while true {
                        let result = run(bits + base, memBase, memCount)
                        if result == Int.min { break }  // Guard failed before the iteration began.
                        if result == 0 {
                            pc = Int(instr.a)
                            break
                        }
                        // A negative result encodes the trapping instruction. Otherwise
                        // poll at the taken backedge, exactly as for interpreted br_if.
                        try flushSteps(
                            pc: result < 0 ? start - result : Int(instr.a),
                            blockStart: &blockStart,
                            hasFuel: hasFuel,
                            fuelRemaining: &fuelRemaining,
                            pollRemaining: &pollRemaining
                        )
                        if result < 0 { throw WebAssemblyTrap.memoryOutOfBounds }
                        blockStart = start
                    }
                }

            case CompiledOpcode.ifThen.rawValue:
                sp -= 1
                let cond = UInt32(truncatingIfNeeded: bits[sp])
                let delimiter = Int(instr.a)
                if instr.aux != 0 {
                    let endPC = Int(code[delimiter].a)
                    if checkStackLimit {
                        guard labelCount < maxStackValues else {
                            try flushSteps(
                                pc: pc,
                                blockStart: &blockStart,
                                hasFuel: hasFuel,
                                fuelRemaining: &fuelRemaining,
                                pollRemaining: &pollRemaining
                            )
                            throw WebAssemblyTrap.stackOverflow
                        }
                        if labelCount + 1 > labelCapacity {
                            self.labelCount = labelCount
                            growLabels(minimum: labelCount + 1)
                            labels = self.labels
                            labelCapacity = self.labelCapacity
                        }
                    }
                    let params = Int(UInt32(truncatingIfNeeded: instr.b))
                    let results = Int(UInt32(truncatingIfNeeded: instr.b >> 32))
                    labels[labelCount] = Label(
                        height: sp - params,
                        arity: results,
                        destination: endPC + 1,
                        repeats: false
                    )
                    labelCount += 1
                    if cond == 0 {
                        try flushSteps(
                            pc: pc,
                            blockStart: &blockStart,
                            hasFuel: hasFuel,
                            fuelRemaining: &fuelRemaining,
                            pollRemaining: &pollRemaining
                        )
                        pc = delimiter + 1
                        blockStart = pc
                    }
                } else if cond == 0 {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    pc = delimiter + 1
                    blockStart = pc
                } else {
                    if checkStackLimit {
                        guard labelCount < maxStackValues else {
                            try flushSteps(
                                pc: pc,
                                blockStart: &blockStart,
                                hasFuel: hasFuel,
                                fuelRemaining: &fuelRemaining,
                                pollRemaining: &pollRemaining
                            )
                            throw WebAssemblyTrap.stackOverflow
                        }
                        if labelCount + 1 > labelCapacity {
                            self.labelCount = labelCount
                            growLabels(minimum: labelCount + 1)
                            labels = self.labels
                            labelCapacity = self.labelCapacity
                        }
                    }
                    let params = Int(UInt32(truncatingIfNeeded: instr.b))
                    let results = Int(UInt32(truncatingIfNeeded: instr.b >> 32))
                    labels[labelCount] = Label(
                        height: sp - params,
                        arity: results,
                        destination: delimiter + 1,
                        repeats: false
                    )
                    labelCount += 1
                }

            case CompiledOpcode.else.rawValue:
                try flushSteps(
                    pc: pc,
                    blockStart: &blockStart,
                    hasFuel: hasFuel,
                    fuelRemaining: &fuelRemaining,
                    pollRemaining: &pollRemaining
                )
                labelCount -= 1
                pc = Int(instr.a) + 1
                blockStart = pc

            case CompiledOpcode.end.rawValue:
                if labelCount == labelBase {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    stackLimit = callerStackLimit
                    Self.leaveValues(bits: bits, side: side, base: base, sp: &sp, count: resultCount)
                    labelCount = labelBase
                    if frameCount == 0 { return .done }
                    frameCount -= 1
                    let caller = fastFrames[frameCount]
                    let callerInstance = caller.instance.takeUnretainedValue()
                    if callerInstance === instance {
                        compiled = caller.compiled.takeUnretainedValue()
                        code = caller.code
                        base = caller.base
                        labelBase = caller.labelBase
                        callerStackLimit = caller.callerStackLimit
                        resultCount = caller.resultCount
                        pc = caller.pc
                        blockStart = pc
                        checkStackLimit =
                            compiled.maxOperandDepth > stackLimit - sp
                            || compiled.maxLabelDepth > maxStackValues - labelCount
                        if compiled.maxOperandDepth <= stackLimit - sp {
                            let need = sp + compiled.maxOperandDepth
                            if need > stackCapacity {
                                self.sp = sp
                                growStack(minimum: need)
                                bits = self.bits
                                side = self.side
                                stackCapacity = self.stackCapacity
                            }
                        }
                        if compiled.maxLabelDepth <= maxStackValues - labelCount {
                            let need = labelCount + compiled.maxLabelDepth
                            if need > labelCapacity {
                                self.labelCount = labelCount
                                growLabels(minimum: need)
                                labels = self.labels
                                labelCapacity = self.labelCapacity
                            }
                        }
                    } else {
                        unpinAbove(depth: frameCount)
                        return .switchInstance(
                            Frame(
                                instance: callerInstance,
                                compiled: caller.compiled.takeUnretainedValue(),
                                base: caller.base,
                                labelBase: caller.labelBase,
                                callerStackLimit: caller.callerStackLimit,
                                resultCount: caller.resultCount,
                                pc: caller.pc
                            )
                        )
                    }
                } else {
                    labelCount -= 1
                }

            case CompiledOpcode.return.rawValue:
                try flushSteps(
                    pc: pc,
                    blockStart: &blockStart,
                    hasFuel: hasFuel,
                    fuelRemaining: &fuelRemaining,
                    pollRemaining: &pollRemaining
                )
                stackLimit = callerStackLimit
                Self.leaveValues(bits: bits, side: side, base: base, sp: &sp, count: resultCount)
                labelCount = labelBase
                if frameCount == 0 { return .done }
                frameCount -= 1
                let caller = fastFrames[frameCount]
                let callerInstance = caller.instance.takeUnretainedValue()
                if callerInstance === instance {
                    compiled = caller.compiled.takeUnretainedValue()
                    code = caller.code
                    base = caller.base
                    labelBase = caller.labelBase
                    callerStackLimit = caller.callerStackLimit
                    resultCount = caller.resultCount
                    pc = caller.pc
                    blockStart = pc
                    checkStackLimit =
                        compiled.maxOperandDepth > stackLimit - sp
                        || compiled.maxLabelDepth > maxStackValues - labelCount
                    if compiled.maxOperandDepth <= stackLimit - sp {
                        let need = sp + compiled.maxOperandDepth
                        if need > stackCapacity {
                            self.sp = sp
                            growStack(minimum: need)
                            bits = self.bits
                            side = self.side
                            stackCapacity = self.stackCapacity
                        }
                    }
                    if compiled.maxLabelDepth <= maxStackValues - labelCount {
                        let need = labelCount + compiled.maxLabelDepth
                        if need > labelCapacity {
                            self.labelCount = labelCount
                            growLabels(minimum: need)
                            labels = self.labels
                            labelCapacity = self.labelCapacity
                        }
                    }
                } else {
                    unpinAbove(depth: frameCount)
                    return .switchInstance(
                        Frame(
                            instance: callerInstance,
                            compiled: caller.compiled.takeUnretainedValue(),
                            base: caller.base,
                            labelBase: caller.labelBase,
                            callerStackLimit: caller.callerStackLimit,
                            resultCount: caller.resultCount,
                            pc: caller.pc
                        )
                    )
                }

            case CompiledOpcode.branch.rawValue:
                try flushSteps(
                    pc: pc,
                    blockStart: &blockStart,
                    hasFuel: hasFuel,
                    fuelRemaining: &fuelRemaining,
                    pollRemaining: &pollRemaining
                )
                if !Self.branchTo(
                    depth: Int(instr.a),
                    labelBase: labelBase,
                    labels: labels,
                    labelCount: &labelCount,
                    bits: bits,
                    side: side,
                    sp: &sp,
                    pc: &pc
                ) {
                    stackLimit = callerStackLimit
                    Self.leaveValues(bits: bits, side: side, base: base, sp: &sp, count: resultCount)
                    labelCount = labelBase
                    if frameCount == 0 { return .done }
                    frameCount -= 1
                    let caller = fastFrames[frameCount]
                    let callerInstance = caller.instance.takeUnretainedValue()
                    if callerInstance === instance {
                        compiled = caller.compiled.takeUnretainedValue()
                        code = caller.code
                        base = caller.base
                        labelBase = caller.labelBase
                        callerStackLimit = caller.callerStackLimit
                        resultCount = caller.resultCount
                        pc = caller.pc
                        blockStart = pc
                        checkStackLimit =
                            compiled.maxOperandDepth > stackLimit - sp
                            || compiled.maxLabelDepth > maxStackValues - labelCount
                        if compiled.maxOperandDepth <= stackLimit - sp {
                            let need = sp + compiled.maxOperandDepth
                            if need > stackCapacity {
                                self.sp = sp
                                growStack(minimum: need)
                                bits = self.bits
                                side = self.side
                                stackCapacity = self.stackCapacity
                            }
                        }
                        if compiled.maxLabelDepth <= maxStackValues - labelCount {
                            let need = labelCount + compiled.maxLabelDepth
                            if need > labelCapacity {
                                self.labelCount = labelCount
                                growLabels(minimum: need)
                                labels = self.labels
                                labelCapacity = self.labelCapacity
                            }
                        }
                    } else {
                        unpinAbove(depth: frameCount)
                        return .switchInstance(
                            Frame(
                                instance: callerInstance,
                                compiled: caller.compiled.takeUnretainedValue(),
                                base: caller.base,
                                labelBase: caller.labelBase,
                                callerStackLimit: caller.callerStackLimit,
                                resultCount: caller.resultCount,
                                pc: caller.pc
                            )
                        )
                    }
                } else {
                    blockStart = pc
                }

            case CompiledOpcode.branchIf.rawValue:
                sp &-= 1
                if UInt32(truncatingIfNeeded: bits[sp]) != 0 {
                    let steps = pc &- blockStart
                    if hasFuel {
                        guard fuelRemaining >= steps else {
                            fuelRemaining = 0
                            budget.fuel = 0
                            throw WebAssemblyTrap.fuelExhausted
                        }
                        fuelRemaining &-= steps
                    }
                    pollRemaining &-= steps
                    if pollRemaining <= 0 {
                        pollRemaining = 256 &- ((-pollRemaining) & 255)
                        if isCancelled() {
                            budget.fuel = hasFuel ? fuelRemaining : nil
                            budget.pollCounter = UInt8(truncatingIfNeeded: 256 &- pollRemaining)
                            throw WebAssemblyTrap.cancelled
                        }
                    }
                    let depth = Int(instr.a)
                    if depth == 0, labelCount &- 1 >= labelBase {
                        let label = labels[labelCount &- 1]
                        if label.repeats, label.arity == 0, side == nil {
                            sp = label.height
                            pc = label.destination
                            blockStart = pc
                            continue
                        }
                    }
                    if !Self.branchTo(
                        depth: depth,
                        labelBase: labelBase,
                        labels: labels,
                        labelCount: &labelCount,
                        bits: bits,
                        side: side,
                        sp: &sp,
                        pc: &pc
                    ) {
                        stackLimit = callerStackLimit
                        Self.leaveValues(bits: bits, side: side, base: base, sp: &sp, count: resultCount)
                        labelCount = labelBase
                        if frameCount == 0 { return .done }
                        frameCount -= 1
                        let caller = fastFrames[frameCount]
                        let callerInstance = caller.instance.takeUnretainedValue()
                        if callerInstance === instance {
                            compiled = caller.compiled.takeUnretainedValue()
                            code = caller.code
                            base = caller.base
                            labelBase = caller.labelBase
                            callerStackLimit = caller.callerStackLimit
                            resultCount = caller.resultCount
                            pc = caller.pc
                            blockStart = pc
                            checkStackLimit =
                                compiled.maxOperandDepth > stackLimit - sp
                                || compiled.maxLabelDepth > maxStackValues - labelCount
                            if compiled.maxOperandDepth <= stackLimit - sp {
                                let need = sp + compiled.maxOperandDepth
                                if need > stackCapacity {
                                    self.sp = sp
                                    growStack(minimum: need)
                                    bits = self.bits
                                    side = self.side
                                    stackCapacity = self.stackCapacity
                                }
                            }
                            if compiled.maxLabelDepth <= maxStackValues - labelCount {
                                let need = labelCount + compiled.maxLabelDepth
                                if need > labelCapacity {
                                    self.labelCount = labelCount
                                    growLabels(minimum: need)
                                    labels = self.labels
                                    labelCapacity = self.labelCapacity
                                }
                            }
                        } else {
                            unpinAbove(depth: frameCount)
                            return .switchInstance(
                                Frame(
                                    instance: callerInstance,
                                    compiled: caller.compiled.takeUnretainedValue(),
                                    base: caller.base,
                                    labelBase: caller.labelBase,
                                    callerStackLimit: caller.callerStackLimit,
                                    resultCount: caller.resultCount,
                                    pc: caller.pc
                                )
                            )
                        }
                    } else {
                        blockStart = pc
                    }
                }

            case CompiledOpcode.branchTable.rawValue:
                try flushSteps(
                    pc: pc,
                    blockStart: &blockStart,
                    hasFuel: hasFuel,
                    fuelRemaining: &fuelRemaining,
                    pollRemaining: &pollRemaining
                )
                sp -= 1
                let tableIndex = Int(UInt32(truncatingIfNeeded: bits[sp]))
                let depths = compiled.branchTables[Int(instr.a)]
                let depth = tableIndex < depths.count ? Int(depths[tableIndex]) : Int(instr.b)
                if !Self.branchTo(
                    depth: depth,
                    labelBase: labelBase,
                    labels: labels,
                    labelCount: &labelCount,
                    bits: bits,
                    side: side,
                    sp: &sp,
                    pc: &pc
                ) {
                    stackLimit = callerStackLimit
                    Self.leaveValues(bits: bits, side: side, base: base, sp: &sp, count: resultCount)
                    labelCount = labelBase
                    if frameCount == 0 { return .done }
                    frameCount -= 1
                    let caller = fastFrames[frameCount]
                    let callerInstance = caller.instance.takeUnretainedValue()
                    if callerInstance === instance {
                        compiled = caller.compiled.takeUnretainedValue()
                        code = caller.code
                        base = caller.base
                        labelBase = caller.labelBase
                        callerStackLimit = caller.callerStackLimit
                        resultCount = caller.resultCount
                        pc = caller.pc
                        blockStart = pc
                        checkStackLimit =
                            compiled.maxOperandDepth > stackLimit - sp
                            || compiled.maxLabelDepth > maxStackValues - labelCount
                        if compiled.maxOperandDepth <= stackLimit - sp {
                            let need = sp + compiled.maxOperandDepth
                            if need > stackCapacity {
                                self.sp = sp
                                growStack(minimum: need)
                                bits = self.bits
                                side = self.side
                                stackCapacity = self.stackCapacity
                            }
                        }
                        if compiled.maxLabelDepth <= maxStackValues - labelCount {
                            let need = labelCount + compiled.maxLabelDepth
                            if need > labelCapacity {
                                self.labelCount = labelCount
                                growLabels(minimum: need)
                                labels = self.labels
                                labelCapacity = self.labelCapacity
                            }
                        }
                    } else {
                        unpinAbove(depth: frameCount)
                        return .switchInstance(
                            Frame(
                                instance: callerInstance,
                                compiled: caller.compiled.takeUnretainedValue(),
                                base: caller.base,
                                labelBase: caller.labelBase,
                                callerStackLimit: caller.callerStackLimit,
                                resultCount: caller.resultCount,
                                pc: caller.pc
                            )
                        )
                    }
                } else {
                    blockStart = pc
                }

            case CompiledOpcode.unreachable.rawValue:
                try flushSteps(
                    pc: pc,
                    blockStart: &blockStart,
                    hasFuel: hasFuel,
                    fuelRemaining: &fuelRemaining,
                    pollRemaining: &pollRemaining
                )
                throw WebAssemblyTrap.unreachable

            // MARK: Direct calls (zero ARC fast path for same-instance scalar calls)
            case CompiledOpcode.call.rawValue:
                let steps = pc - blockStart
                if hasFuel {
                    guard fuelRemaining >= steps else {
                        fuelRemaining = 0
                        budget.fuel = 0
                        throw WebAssemblyTrap.fuelExhausted
                    }
                    fuelRemaining -= steps
                }
                pollRemaining -= steps
                if pollRemaining <= 0 {
                    pollRemaining = 256 - ((-pollRemaining) & 255)
                    if isCancelled() {
                        budget.fuel = hasFuel ? fuelRemaining : nil
                        budget.pollCounter = UInt8(truncatingIfNeeded: 256 - pollRemaining)
                        throw WebAssemblyTrap.cancelled
                    }
                }
                let entry = directCalls![Int(instr.a)]
                if entry.flags == DirectCallEntry.sameInstanceFlag {
                    guard frameCount + 1 < maxCallDepth else { throw WebAssemblyTrap.callDepthExceeded }
                    guard entry.localCount <= stackLimit - sp else { throw WebAssemblyTrap.stackOverflow }
                    let fuelCost = entry.localFuelCost
                    if fuelCost > 0 {
                        if hasFuel {
                            guard fuelRemaining >= fuelCost else {
                                fuelRemaining = 0
                                budget.fuel = 0
                                throw WebAssemblyTrap.fuelExhausted
                            }
                            fuelRemaining -= fuelCost
                        }
                        pollRemaining -= fuelCost
                        if pollRemaining <= 0 {
                            pollRemaining = 256 - ((-pollRemaining) & 255)
                            if isCancelled() {
                                budget.fuel = hasFuel ? fuelRemaining : nil
                                budget.pollCounter = UInt8(truncatingIfNeeded: 256 - pollRemaining)
                                throw WebAssemblyTrap.cancelled
                            }
                        }
                    }
                    if frameCount + 1 > frameCapacity {
                        self.frameCount = frameCount
                        growFrames(minimum: frameCount + 1)
                        fastFrames = self.fastFrames
                        frameCapacity = self.frameCapacity
                    }
                    fastFrames[frameCount] = FastFrame(
                        instance: Unmanaged.passUnretained(instance),
                        compiled: Unmanaged.passUnretained(compiled),
                        code: code,
                        base: base,
                        labelBase: labelBase,
                        callerStackLimit: callerStackLimit,
                        resultCount: resultCount,
                        pc: pc
                    )
                    frameCount += 1
                    let newBase = sp - entry.paramCount
                    let refLocals = entry.referencedLocalCount
                    if refLocals > 0 {
                        if sp + refLocals > stackCapacity {
                            self.sp = sp
                            growStack(minimum: sp + refLocals)
                            bits = self.bits
                            side = self.side
                            stackCapacity = self.stackCapacity
                        }
                        for i in 0..<refLocals { bits[sp + i] = 0 }
                        sp += refLocals
                    }
                    callerStackLimit = stackLimit
                    stackLimit -= entry.localCount - refLocals
                    compiled = entry.compiled!.takeUnretainedValue()
                    code = entry.code!
                    base = newBase
                    labelBase = labelCount
                    resultCount = entry.resultCount
                    pc = 0
                    blockStart = 0
                    checkStackLimit =
                        entry.maxOperandDepth > stackLimit - sp
                        || entry.maxLabelDepth > maxStackValues - labelCount
                    if entry.maxOperandDepth <= stackLimit - sp {
                        let need = sp + entry.maxOperandDepth
                        if need > stackCapacity {
                            self.sp = sp
                            growStack(minimum: need)
                            bits = self.bits
                            side = self.side
                            stackCapacity = self.stackCapacity
                        }
                    }
                    if entry.maxLabelDepth <= maxStackValues - labelCount {
                        let need = labelCount + entry.maxLabelDepth
                        if need > labelCapacity {
                            self.labelCount = labelCount
                            growLabels(minimum: need)
                            labels = self.labels
                            labelCapacity = self.labelCapacity
                        }
                    }
                    continue
                }
                let resolved = instance.resolveCall(instr.a)
                if let host = resolved.host {
                    guard frameCount + 1 < maxCallDepth else { throw WebAssemblyTrap.callDepthExceeded }
                    return .hostCall(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        host
                    )
                }
                if frameCount + 1 > frameCapacity {
                    self.frameCount = frameCount
                    growFrames(minimum: frameCount + 1)
                    fastFrames = self.fastFrames
                    frameCapacity = self.frameCapacity
                }
                guard frameCount + 1 < maxCallDepth else { throw WebAssemblyTrap.callDepthExceeded }
                let sameInstance = resolved.instance === instance
                fastFrames[frameCount] = FastFrame(
                    instance: Unmanaged.passUnretained(instance),
                    compiled: Unmanaged.passUnretained(compiled),
                    code: code,
                    base: base,
                    labelBase: labelBase,
                    callerStackLimit: callerStackLimit,
                    resultCount: resultCount,
                    pc: pc
                )
                frameCount += 1
                if !sameInstance { pinInstance(instance, minDepth: frameCount - 1) }
                self.sp = sp
                self.labelCount = labelCount
                self.frameCount = frameCount
                self.stackLimit = stackLimit
                let calleeType = resolved.instance.definedFunctionType(at: resolved.functionIndex)
                let next = try enterGuest(
                    instance: resolved.instance,
                    functionIndex: resolved.functionIndex,
                    parameterCount: calleeType.parameters.count,
                    resultCount: calleeType.results.count,
                    hasFuel: hasFuel,
                    fuelRemaining: &fuelRemaining,
                    pollRemaining: &pollRemaining
                )
                sp = self.sp
                labelCount = self.labelCount
                frameCount = self.frameCount
                stackLimit = self.stackLimit
                bits = self.bits
                side = self.side
                labels = self.labels
                stackCapacity = self.stackCapacity
                labelCapacity = self.labelCapacity
                if !sameInstance { return .switchInstance(next) }
                compiled = next.compiled
                code = compiled.base
                base = next.base
                labelBase = next.labelBase
                callerStackLimit = next.callerStackLimit
                resultCount = next.resultCount
                pc = 0
                blockStart = 0
                checkStackLimit =
                    compiled.maxOperandDepth > stackLimit - sp
                    || compiled.maxLabelDepth > maxStackValues - labelCount
                if compiled.maxOperandDepth <= stackLimit - sp {
                    let need = sp + compiled.maxOperandDepth
                    if need > stackCapacity {
                        self.sp = sp
                        growStack(minimum: need)
                        bits = self.bits
                        side = self.side
                        stackCapacity = self.stackCapacity
                    }
                }
                if compiled.maxLabelDepth <= maxStackValues - labelCount {
                    let need = labelCount + compiled.maxLabelDepth
                    if need > labelCapacity {
                        self.labelCount = labelCount
                        growLabels(minimum: need)
                        labels = self.labels
                        labelCapacity = self.labelCapacity
                    }
                }

            case CompiledOpcode.returnCall.rawValue:
                try flushSteps(
                    pc: pc,
                    blockStart: &blockStart,
                    hasFuel: hasFuel,
                    fuelRemaining: &fuelRemaining,
                    pollRemaining: &pollRemaining
                )
                let resolved = instance.resolveCall(instr.a)
                if let host = resolved.host {
                    stackLimit = callerStackLimit
                    Self.leaveValues(
                        bits: bits,
                        side: side,
                        base: base,
                        sp: &sp,
                        count: host.type.parameters.count
                    )
                    labelCount = labelBase
                    if frameCount == 0 {
                        return .tailHostCall(host)
                    }
                    frameCount -= 1
                    let caller = fastFrames[frameCount]
                    let callerInstance = caller.instance.takeUnretainedValue()
                    let callerCompiled = caller.compiled.takeUnretainedValue()
                    unpinAbove(depth: frameCount)
                    return .hostCall(
                        Frame(
                            instance: callerInstance,
                            compiled: callerCompiled,
                            base: caller.base,
                            labelBase: caller.labelBase,
                            callerStackLimit: caller.callerStackLimit,
                            resultCount: caller.resultCount,
                            pc: caller.pc
                        ),
                        host
                    )
                }
                let calleeType = resolved.instance.definedFunctionType(at: resolved.functionIndex)
                stackLimit = callerStackLimit
                Self.leaveValues(
                    bits: bits,
                    side: side,
                    base: base,
                    sp: &sp,
                    count: calleeType.parameters.count
                )
                labelCount = labelBase
                if resolved.instance !== instance { pinCallerIfPresent(instance) }
                self.sp = sp
                self.labelCount = labelCount
                self.frameCount = frameCount
                self.stackLimit = stackLimit
                let next = try enterGuest(
                    instance: resolved.instance,
                    functionIndex: resolved.functionIndex,
                    parameterCount: calleeType.parameters.count,
                    resultCount: calleeType.results.count,
                    hasFuel: hasFuel,
                    fuelRemaining: &fuelRemaining,
                    pollRemaining: &pollRemaining
                )
                sp = self.sp
                labelCount = self.labelCount
                frameCount = self.frameCount
                stackLimit = self.stackLimit
                bits = self.bits
                side = self.side
                labels = self.labels
                stackCapacity = self.stackCapacity
                labelCapacity = self.labelCapacity
                if next.instance !== instance { return .switchInstance(next) }
                compiled = next.compiled
                code = compiled.base
                base = next.base
                labelBase = next.labelBase
                callerStackLimit = next.callerStackLimit
                resultCount = next.resultCount
                pc = 0
                blockStart = 0
                checkStackLimit =
                    compiled.maxOperandDepth > stackLimit - sp
                    || compiled.maxLabelDepth > maxStackValues - labelCount
                if compiled.maxOperandDepth <= stackLimit - sp {
                    let need = sp + compiled.maxOperandDepth
                    if need > stackCapacity {
                        self.sp = sp
                        growStack(minimum: need)
                        bits = self.bits
                        side = self.side
                        stackCapacity = self.stackCapacity
                    }
                }
                if compiled.maxLabelDepth <= maxStackValues - labelCount {
                    let need = labelCount + compiled.maxLabelDepth
                    if need > labelCapacity {
                        self.labelCount = labelCount
                        growLabels(minimum: need)
                        labels = self.labels
                        labelCapacity = self.labelCapacity
                    }
                }

            case CompiledOpcode.callIndirect.rawValue, CompiledOpcode.returnCallIndirect.rawValue:
                try flushSteps(
                    pc: pc,
                    blockStart: &blockStart,
                    hasFuel: hasFuel,
                    fuelRemaining: &fuelRemaining,
                    pollRemaining: &pollRemaining
                )
                let tableIndex = UInt32(truncatingIfNeeded: instr.b)
                let table = instance.storage.table(at: tableIndex)
                self.sp = sp
                let index = try popAddress(wide: table.uses64BitAddresses)
                sp = self.sp
                let target = try instance.storage.indirectFunction(
                    table: tableIndex,
                    index: index,
                    type: instance.module.declarations.functionTypes[Int(instr.a)],
                    expected: instr.a,
                    declarations: instance.module.declarations
                )
                let tail = instr.opcode == CompiledOpcode.returnCallIndirect.rawValue
                if tail {
                    stackLimit = callerStackLimit
                    Self.leaveValues(
                        bits: bits,
                        side: side,
                        base: base,
                        sp: &sp,
                        count: target.type.parameters.count
                    )
                    labelCount = labelBase
                }
                switch target.body {
                case .host:
                    if tail {
                        if frameCount == 0 {
                            return .tailHostCall(target)
                        }
                        frameCount -= 1
                        let caller = fastFrames[frameCount]
                        let callerInstance = caller.instance.takeUnretainedValue()
                        let callerCompiled = caller.compiled.takeUnretainedValue()
                        unpinAbove(depth: frameCount)
                        return .hostCall(
                            Frame(
                                instance: callerInstance,
                                compiled: callerCompiled,
                                base: caller.base,
                                labelBase: caller.labelBase,
                                callerStackLimit: caller.callerStackLimit,
                                resultCount: caller.resultCount,
                                pc: caller.pc
                            ),
                            target
                        )
                    }
                    guard frameCount + 1 < maxCallDepth else { throw WebAssemblyTrap.callDepthExceeded }
                    return .hostCall(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        target
                    )
                case .guest(let targetInstance, let targetIndex):
                    let sameInstance = targetInstance === instance
                    if !tail {
                        guard frameCount + 1 < maxCallDepth else { throw WebAssemblyTrap.callDepthExceeded }
                        if frameCount + 1 > frameCapacity {
                            self.frameCount = frameCount
                            growFrames(minimum: frameCount + 1)
                            fastFrames = self.fastFrames
                            frameCapacity = self.frameCapacity
                        }
                        fastFrames[frameCount] = FastFrame(
                            instance: Unmanaged.passUnretained(instance),
                            compiled: Unmanaged.passUnretained(compiled),
                            code: code,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        )
                        frameCount += 1
                        if !sameInstance { pinInstance(instance, minDepth: frameCount - 1) }
                    } else if !sameInstance {
                        pinCallerIfPresent(instance)
                    }
                    self.sp = sp
                    self.labelCount = labelCount
                    self.frameCount = frameCount
                    self.stackLimit = stackLimit
                    let next = try enterGuest(
                        instance: targetInstance,
                        functionIndex: targetIndex,
                        parameterCount: target.type.parameters.count,
                        resultCount: target.type.results.count,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    sp = self.sp
                    labelCount = self.labelCount
                    frameCount = self.frameCount
                    stackLimit = self.stackLimit
                    bits = self.bits
                    side = self.side
                    labels = self.labels
                    stackCapacity = self.stackCapacity
                    labelCapacity = self.labelCapacity
                    if !sameInstance { return .switchInstance(next) }
                    compiled = next.compiled
                    code = compiled.base
                    base = next.base
                    labelBase = next.labelBase
                    callerStackLimit = next.callerStackLimit
                    resultCount = next.resultCount
                    pc = 0
                    blockStart = 0
                    checkStackLimit =
                        compiled.maxOperandDepth > stackLimit - sp
                        || compiled.maxLabelDepth > maxStackValues - labelCount
                    if compiled.maxOperandDepth <= stackLimit - sp {
                        let need = sp + compiled.maxOperandDepth
                        if need > stackCapacity {
                            self.sp = sp
                            growStack(minimum: need)
                            bits = self.bits
                            side = self.side
                            stackCapacity = self.stackCapacity
                        }
                    }
                    if compiled.maxLabelDepth <= maxStackValues - labelCount {
                        let need = labelCount + compiled.maxLabelDepth
                        if need > labelCapacity {
                            self.labelCount = labelCount
                            growLabels(minimum: need)
                            labels = self.labels
                            labelCapacity = self.labelCapacity
                        }
                    }
                case .stored:
                    throw WebAssemblyTrap.uninitializedElement
                }

            case CompiledOpcode.callReference.rawValue:
                try flushSteps(
                    pc: pc,
                    blockStart: &blockStart,
                    hasFuel: hasFuel,
                    fuelRemaining: &fuelRemaining,
                    pollRemaining: &pollRemaining
                )
                sp -= 1
                let sideBuffer = side!
                let refValue = sideBuffer[sp]
                sideBuffer[sp] = nil
                guard case .function(let target?) = refValue else {
                    throw WebAssemblyTrap.nullReference
                }
                let tail = instr.aux != 0
                if tail {
                    stackLimit = callerStackLimit
                    Self.leaveValues(
                        bits: bits,
                        side: side,
                        base: base,
                        sp: &sp,
                        count: target.type.parameters.count
                    )
                    labelCount = labelBase
                }
                switch target.body {
                case .host:
                    if tail {
                        if frameCount == 0 {
                            return .tailHostCall(target)
                        }
                        frameCount -= 1
                        let caller = fastFrames[frameCount]
                        let callerInstance = caller.instance.takeUnretainedValue()
                        let callerCompiled = caller.compiled.takeUnretainedValue()
                        unpinAbove(depth: frameCount)
                        return .hostCall(
                            Frame(
                                instance: callerInstance,
                                compiled: callerCompiled,
                                base: caller.base,
                                labelBase: caller.labelBase,
                                callerStackLimit: caller.callerStackLimit,
                                resultCount: caller.resultCount,
                                pc: caller.pc
                            ),
                            target
                        )
                    }
                    guard frameCount + 1 < maxCallDepth else { throw WebAssemblyTrap.callDepthExceeded }
                    return .hostCall(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        target
                    )
                case .guest(let targetInstance, let targetIndex):
                    let sameInstance = targetInstance === instance
                    if !tail {
                        guard frameCount + 1 < maxCallDepth else { throw WebAssemblyTrap.callDepthExceeded }
                        if frameCount + 1 > frameCapacity {
                            self.frameCount = frameCount
                            growFrames(minimum: frameCount + 1)
                            fastFrames = self.fastFrames
                            frameCapacity = self.frameCapacity
                        }
                        fastFrames[frameCount] = FastFrame(
                            instance: Unmanaged.passUnretained(instance),
                            compiled: Unmanaged.passUnretained(compiled),
                            code: code,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        )
                        frameCount += 1
                        if !sameInstance { pinInstance(instance, minDepth: frameCount - 1) }
                    } else if !sameInstance {
                        pinCallerIfPresent(instance)
                    }
                    self.sp = sp
                    self.labelCount = labelCount
                    self.frameCount = frameCount
                    self.stackLimit = stackLimit
                    let next = try enterGuest(
                        instance: targetInstance,
                        functionIndex: targetIndex,
                        parameterCount: target.type.parameters.count,
                        resultCount: target.type.results.count,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    sp = self.sp
                    labelCount = self.labelCount
                    frameCount = self.frameCount
                    stackLimit = self.stackLimit
                    bits = self.bits
                    side = self.side
                    labels = self.labels
                    stackCapacity = self.stackCapacity
                    labelCapacity = self.labelCapacity
                    if !sameInstance { return .switchInstance(next) }
                    compiled = next.compiled
                    code = compiled.base
                    base = next.base
                    labelBase = next.labelBase
                    callerStackLimit = next.callerStackLimit
                    resultCount = next.resultCount
                    pc = 0
                    blockStart = 0
                    checkStackLimit =
                        compiled.maxOperandDepth > stackLimit - sp
                        || compiled.maxLabelDepth > maxStackValues - labelCount
                    if compiled.maxOperandDepth <= stackLimit - sp {
                        let need = sp + compiled.maxOperandDepth
                        if need > stackCapacity {
                            self.sp = sp
                            growStack(minimum: need)
                            bits = self.bits
                            side = self.side
                            stackCapacity = self.stackCapacity
                        }
                    }
                    if compiled.maxLabelDepth <= maxStackValues - labelCount {
                        let need = labelCount + compiled.maxLabelDepth
                        if need > labelCapacity {
                            self.labelCount = labelCount
                            growLabels(minimum: need)
                            labels = self.labels
                            labelCapacity = self.labelCapacity
                        }
                    }
                case .stored:
                    throw WebAssemblyTrap.uninitializedElement
                }

            // MARK: Globals & memory.size
            case CompiledOpcode.globalGet.rawValue:
                if checkStackLimit {
                    guard sp < stackLimit else {
                        try flushSteps(
                            pc: pc,
                            blockStart: &blockStart,
                            hasFuel: hasFuel,
                            fuelRemaining: &fuelRemaining,
                            pollRemaining: &pollRemaining
                        )
                        throw WebAssemblyTrap.stackOverflow
                    }
                }
                let value = instance.globals[Int(instr.a)].value
                self.sp = sp
                pushValue(value)
                sp = self.sp
                bits = self.bits
                side = self.side
                stackCapacity = self.stackCapacity

            case CompiledOpcode.globalSet.rawValue:
                try flushSteps(
                    pc: pc,
                    blockStart: &blockStart,
                    hasFuel: hasFuel,
                    fuelRemaining: &fuelRemaining,
                    pollRemaining: &pollRemaining
                )
                let global = instance.globals[Int(instr.a)]
                self.sp = sp
                let value = popValue(type: global.type.value)
                sp = self.sp
                try global.set(value)

            case CompiledOpcode.memorySize.rawValue:
                if checkStackLimit {
                    guard sp < stackLimit else {
                        try flushSteps(
                            pc: pc,
                            blockStart: &blockStart,
                            hasFuel: hasFuel,
                            fuelRemaining: &fuelRemaining,
                            pollRemaining: &pollRemaining
                        )
                        throw WebAssemblyTrap.stackOverflow
                    }
                    if sp + 1 > stackCapacity {
                        self.sp = sp
                        growStack(minimum: sp + 1)
                        bits = self.bits
                        side = self.side
                        stackCapacity = self.stackCapacity
                    }
                }
                if instr.a == 0 {
                    bits[sp] = UInt64(memCount / pageSize)
                    sp += 1
                } else {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    return .cold(
                        Frame(
                            instance: instance,
                            compiled: compiled,
                            base: base,
                            labelBase: labelBase,
                            callerStackLimit: callerStackLimit,
                            resultCount: resultCount,
                            pc: pc
                        ),
                        .memorySize,
                        instr
                    )
                }

            // MARK: References & cold ops
            case CompiledOpcode.refFunction.rawValue:
                if checkStackLimit {
                    guard sp < stackLimit else {
                        try flushSteps(
                            pc: pc,
                            blockStart: &blockStart,
                            hasFuel: hasFuel,
                            fuelRemaining: &fuelRemaining,
                            pollRemaining: &pollRemaining
                        )
                        throw WebAssemblyTrap.stackOverflow
                    }
                }
                self.sp = sp
                pushValue(.function(instance.function(instr.a)))
                sp = self.sp
                bits = self.bits
                side = self.side
                stackCapacity = self.stackCapacity

            case CompiledOpcode.refIsNull.rawValue:
                let sideBuffer = side!
                let isNull = sideBuffer[sp - 1]!.isNull
                sideBuffer[sp - 1] = nil
                bits[sp - 1] = isNull ? 1 : 0

            case CompiledOpcode.nonNull.rawValue:
                if side![sp - 1]!.isNull {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    throw WebAssemblyTrap.nullReference
                }

            case CompiledOpcode.referenceEqual.rawValue:
                let sideBuffer = side!
                sp -= 1
                let b = sideBuffer[sp]!
                sideBuffer[sp] = nil
                let a = sideBuffer[sp - 1]!
                sideBuffer[sp - 1] = nil
                bits[sp - 1] = (a == b || (a.isNull && b.isNull)) ? 1 : 0

            case CompiledOpcode.branchNull.rawValue:
                let sideBuffer = side!
                let isNull = sideBuffer[sp - 1]!.isNull
                if isNull {
                    sp -= 1
                    sideBuffer[sp] = nil
                }
                if isNull == (instr.aux != 0) {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    if !Self.branchTo(
                        depth: Int(instr.a),
                        labelBase: labelBase,
                        labels: labels,
                        labelCount: &labelCount,
                        bits: bits,
                        side: side,
                        sp: &sp,
                        pc: &pc
                    ) {
                        stackLimit = callerStackLimit
                        Self.leaveValues(bits: bits, side: side, base: base, sp: &sp, count: resultCount)
                        labelCount = labelBase
                        if frameCount == 0 { return .done }
                        frameCount -= 1
                        let caller = fastFrames[frameCount]
                        let callerInstance = caller.instance.takeUnretainedValue()
                        if callerInstance === instance {
                            compiled = caller.compiled.takeUnretainedValue()
                            code = caller.code
                            base = caller.base
                            labelBase = caller.labelBase
                            callerStackLimit = caller.callerStackLimit
                            resultCount = caller.resultCount
                            pc = caller.pc
                            blockStart = pc
                            checkStackLimit =
                                compiled.maxOperandDepth > stackLimit - sp
                                || compiled.maxLabelDepth > maxStackValues - labelCount
                            if compiled.maxOperandDepth <= stackLimit - sp {
                                let need = sp + compiled.maxOperandDepth
                                if need > stackCapacity {
                                    self.sp = sp
                                    growStack(minimum: need)
                                    bits = self.bits
                                    side = self.side
                                    stackCapacity = self.stackCapacity
                                }
                            }
                            if compiled.maxLabelDepth <= maxStackValues - labelCount {
                                let need = labelCount + compiled.maxLabelDepth
                                if need > labelCapacity {
                                    self.labelCount = labelCount
                                    growLabels(minimum: need)
                                    labels = self.labels
                                    labelCapacity = self.labelCapacity
                                }
                            }
                        } else {
                            unpinAbove(depth: frameCount)
                            return .switchInstance(
                                Frame(
                                    instance: callerInstance,
                                    compiled: caller.compiled.takeUnretainedValue(),
                                    base: caller.base,
                                    labelBase: caller.labelBase,
                                    callerStackLimit: caller.callerStackLimit,
                                    resultCount: caller.resultCount,
                                    pc: caller.pc
                                )
                            )
                        }
                    } else {
                        blockStart = pc
                    }
                }

            case CompiledOpcode.gcBranch.rawValue:
                let gcOp = compiled.gcOps[Int(instr.a)]
                let value = side![sp - 1]!
                let matches =
                    value.isNull
                    ? gcOp.target.defaultable
                    : value.matches(gcOp.target, in: instance.module.declarations.definitions)
                if matches == (instr.aux != 0) {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    if !Self.branchTo(
                        depth: Int(gcOp.auxiliary),
                        labelBase: labelBase,
                        labels: labels,
                        labelCount: &labelCount,
                        bits: bits,
                        side: side,
                        sp: &sp,
                        pc: &pc
                    ) {
                        stackLimit = callerStackLimit
                        Self.leaveValues(bits: bits, side: side, base: base, sp: &sp, count: resultCount)
                        labelCount = labelBase
                        if frameCount == 0 { return .done }
                        frameCount -= 1
                        let caller = fastFrames[frameCount]
                        let callerInstance = caller.instance.takeUnretainedValue()
                        if callerInstance === instance {
                            compiled = caller.compiled.takeUnretainedValue()
                            code = caller.code
                            base = caller.base
                            labelBase = caller.labelBase
                            callerStackLimit = caller.callerStackLimit
                            resultCount = caller.resultCount
                            pc = caller.pc
                            blockStart = pc
                            checkStackLimit =
                                compiled.maxOperandDepth > stackLimit - sp
                                || compiled.maxLabelDepth > maxStackValues - labelCount
                            if compiled.maxOperandDepth <= stackLimit - sp {
                                let need = sp + compiled.maxOperandDepth
                                if need > stackCapacity {
                                    self.sp = sp
                                    growStack(minimum: need)
                                    bits = self.bits
                                    side = self.side
                                    stackCapacity = self.stackCapacity
                                }
                            }
                            if compiled.maxLabelDepth <= maxStackValues - labelCount {
                                let need = labelCount + compiled.maxLabelDepth
                                if need > labelCapacity {
                                    self.labelCount = labelCount
                                    growLabels(minimum: need)
                                    labels = self.labels
                                    labelCapacity = self.labelCapacity
                                }
                            }
                        } else {
                            unpinAbove(depth: frameCount)
                            return .switchInstance(
                                Frame(
                                    instance: callerInstance,
                                    compiled: caller.compiled.takeUnretainedValue(),
                                    base: caller.base,
                                    labelBase: caller.labelBase,
                                    callerStackLimit: caller.callerStackLimit,
                                    resultCount: caller.resultCount,
                                    pc: caller.pc
                                )
                            )
                        }
                    } else {
                        blockStart = pc
                    }
                }

            case CompiledOpcode.constant.rawValue,
                CompiledOpcode.gc.rawValue,
                CompiledOpcode.vector.rawValue,
                CompiledOpcode.vectorMemory.rawValue,
                CompiledOpcode.atomic.rawValue,
                CompiledOpcode.saturatingConversion.rawValue,
                CompiledOpcode.wideArithmetic.rawValue,
                CompiledOpcode.throwTag.rawValue,
                CompiledOpcode.throwRef.rawValue,
                CompiledOpcode.cold.rawValue:
                try flushSteps(
                    pc: pc,
                    blockStart: &blockStart,
                    hasFuel: hasFuel,
                    fuelRemaining: &fuelRemaining,
                    pollRemaining: &pollRemaining
                )
                // Vector arithmetic never calls out or touches linear memory.
                // Keep the current frame and the memory borrow across these instructions.
                if instr.opcode == CompiledOpcode.vector.rawValue {
                    // At least one operand becomes one result. A splat can create
                    // the side buffer, but the stack cannot grow.
                    self.sp = sp
                    let result = try compiled.vectorOps[Int(instr.a)].evaluate { popValue(type: $0) }
                    pushValue(result)
                    sp = self.sp
                    side = self.side
                    continue
                }
                if instr.opcode == CompiledOpcode.constant.rawValue,
                    case .v128(let value) = compiled.constants[Int(instr.a)]
                {
                    guard sp < stackLimit else { throw WebAssemblyTrap.stackOverflow }
                    self.sp = sp
                    pushValue(.v128(value))
                    sp = self.sp
                    bits = self.bits
                    side = self.side
                    stackCapacity = self.stackCapacity
                    continue
                }
                return .cold(
                    Frame(
                        instance: instance,
                        compiled: compiled,
                        base: base,
                        labelBase: labelBase,
                        callerStackLimit: callerStackLimit,
                        resultCount: resultCount,
                        pc: pc
                    ),
                    CompiledOpcode(rawValue: instr.opcode)!,
                    instr
                )

            // MARK: i32 comparisons
            case CompiledOpcode.i32Eqz.rawValue:
                bits[sp - 1] = UInt32(truncatingIfNeeded: bits[sp - 1]) == 0 ? 1 : 0
            case CompiledOpcode.i32Eq.rawValue:
                sp -= 1
                bits[sp - 1] =
                    UInt32(truncatingIfNeeded: bits[sp - 1]) == UInt32(truncatingIfNeeded: bits[sp]) ? 1 : 0
            case CompiledOpcode.i32Ne.rawValue:
                sp -= 1
                bits[sp - 1] =
                    UInt32(truncatingIfNeeded: bits[sp - 1]) != UInt32(truncatingIfNeeded: bits[sp]) ? 1 : 0
            case CompiledOpcode.i32LtS.rawValue:
                sp -= 1
                bits[sp - 1] =
                    Int32(truncatingIfNeeded: bits[sp - 1]) < Int32(truncatingIfNeeded: bits[sp]) ? 1 : 0
            case CompiledOpcode.i32LtU.rawValue:
                sp -= 1
                bits[sp - 1] =
                    UInt32(truncatingIfNeeded: bits[sp - 1]) < UInt32(truncatingIfNeeded: bits[sp]) ? 1 : 0
            case CompiledOpcode.i32GtS.rawValue:
                sp -= 1
                bits[sp - 1] =
                    Int32(truncatingIfNeeded: bits[sp - 1]) > Int32(truncatingIfNeeded: bits[sp]) ? 1 : 0
            case CompiledOpcode.i32GtU.rawValue:
                sp -= 1
                bits[sp - 1] =
                    UInt32(truncatingIfNeeded: bits[sp - 1]) > UInt32(truncatingIfNeeded: bits[sp]) ? 1 : 0
            case CompiledOpcode.i32LeS.rawValue:
                sp -= 1
                bits[sp - 1] =
                    Int32(truncatingIfNeeded: bits[sp - 1]) <= Int32(truncatingIfNeeded: bits[sp]) ? 1 : 0
            case CompiledOpcode.i32LeU.rawValue:
                sp -= 1
                bits[sp - 1] =
                    UInt32(truncatingIfNeeded: bits[sp - 1]) <= UInt32(truncatingIfNeeded: bits[sp]) ? 1 : 0
            case CompiledOpcode.i32GeS.rawValue:
                sp -= 1
                bits[sp - 1] =
                    Int32(truncatingIfNeeded: bits[sp - 1]) >= Int32(truncatingIfNeeded: bits[sp]) ? 1 : 0
            case CompiledOpcode.i32GeU.rawValue:
                sp -= 1
                bits[sp - 1] =
                    UInt32(truncatingIfNeeded: bits[sp - 1]) >= UInt32(truncatingIfNeeded: bits[sp]) ? 1 : 0

            // MARK: i64 comparisons
            case CompiledOpcode.i64Eqz.rawValue:
                bits[sp - 1] = bits[sp - 1] == 0 ? 1 : 0
            case CompiledOpcode.i64Eq.rawValue:
                sp -= 1
                bits[sp - 1] = bits[sp - 1] == bits[sp] ? 1 : 0
            case CompiledOpcode.i64Ne.rawValue:
                sp -= 1
                bits[sp - 1] = bits[sp - 1] != bits[sp] ? 1 : 0
            case CompiledOpcode.i64LtS.rawValue:
                sp -= 1
                bits[sp - 1] = Int64(bitPattern: bits[sp - 1]) < Int64(bitPattern: bits[sp]) ? 1 : 0
            case CompiledOpcode.i64LtU.rawValue:
                sp -= 1
                bits[sp - 1] = bits[sp - 1] < bits[sp] ? 1 : 0
            case CompiledOpcode.i64GtS.rawValue:
                sp -= 1
                bits[sp - 1] = Int64(bitPattern: bits[sp - 1]) > Int64(bitPattern: bits[sp]) ? 1 : 0
            case CompiledOpcode.i64GtU.rawValue:
                sp -= 1
                bits[sp - 1] = bits[sp - 1] > bits[sp] ? 1 : 0
            case CompiledOpcode.i64LeS.rawValue:
                sp -= 1
                bits[sp - 1] = Int64(bitPattern: bits[sp - 1]) <= Int64(bitPattern: bits[sp]) ? 1 : 0
            case CompiledOpcode.i64LeU.rawValue:
                sp -= 1
                bits[sp - 1] = bits[sp - 1] <= bits[sp] ? 1 : 0
            case CompiledOpcode.i64GeS.rawValue:
                sp -= 1
                bits[sp - 1] = Int64(bitPattern: bits[sp - 1]) >= Int64(bitPattern: bits[sp]) ? 1 : 0
            case CompiledOpcode.i64GeU.rawValue:
                sp -= 1
                bits[sp - 1] = bits[sp - 1] >= bits[sp] ? 1 : 0

            // MARK: f32 comparisons
            case CompiledOpcode.f32Eq.rawValue:
                sp -= 1
                bits[sp - 1] =
                    Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1]))
                        == Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp])) ? 1 : 0
            case CompiledOpcode.f32Ne.rawValue:
                sp -= 1
                bits[sp - 1] =
                    Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1]))
                        != Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp])) ? 1 : 0
            case CompiledOpcode.f32Lt.rawValue:
                sp -= 1
                bits[sp - 1] =
                    Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1]))
                        < Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp])) ? 1 : 0
            case CompiledOpcode.f32Gt.rawValue:
                sp -= 1
                bits[sp - 1] =
                    Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1]))
                        > Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp])) ? 1 : 0
            case CompiledOpcode.f32Le.rawValue:
                sp -= 1
                bits[sp - 1] =
                    Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1]))
                        <= Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp])) ? 1 : 0
            case CompiledOpcode.f32Ge.rawValue:
                sp -= 1
                bits[sp - 1] =
                    Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1]))
                        >= Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp])) ? 1 : 0

            // MARK: f64 comparisons
            case CompiledOpcode.f64Eq.rawValue:
                sp -= 1
                bits[sp - 1] = Double(bitPattern: bits[sp - 1]) == Double(bitPattern: bits[sp]) ? 1 : 0
            case CompiledOpcode.f64Ne.rawValue:
                sp -= 1
                bits[sp - 1] = Double(bitPattern: bits[sp - 1]) != Double(bitPattern: bits[sp]) ? 1 : 0
            case CompiledOpcode.f64Lt.rawValue:
                sp -= 1
                bits[sp - 1] = Double(bitPattern: bits[sp - 1]) < Double(bitPattern: bits[sp]) ? 1 : 0
            case CompiledOpcode.f64Gt.rawValue:
                sp -= 1
                bits[sp - 1] = Double(bitPattern: bits[sp - 1]) > Double(bitPattern: bits[sp]) ? 1 : 0
            case CompiledOpcode.f64Le.rawValue:
                sp -= 1
                bits[sp - 1] = Double(bitPattern: bits[sp - 1]) <= Double(bitPattern: bits[sp]) ? 1 : 0
            case CompiledOpcode.f64Ge.rawValue:
                sp -= 1
                bits[sp - 1] = Double(bitPattern: bits[sp - 1]) >= Double(bitPattern: bits[sp]) ? 1 : 0

            // MARK: i32 arithmetic & bitwise
            case CompiledOpcode.i32Clz.rawValue:
                bits[sp - 1] = UInt64(UInt32(truncatingIfNeeded: bits[sp - 1]).leadingZeroBitCount)
            case CompiledOpcode.i32Ctz.rawValue:
                bits[sp - 1] = UInt64(UInt32(truncatingIfNeeded: bits[sp - 1]).trailingZeroBitCount)
            case CompiledOpcode.i32Popcnt.rawValue:
                bits[sp - 1] = UInt64(UInt32(truncatingIfNeeded: bits[sp - 1]).nonzeroBitCount)
            case CompiledOpcode.i32Add.rawValue:
                sp &-= 1
                bits[sp &- 1] = UInt64(
                    UInt32(truncatingIfNeeded: bits[sp &- 1]) &+ UInt32(truncatingIfNeeded: bits[sp])
                )
            case CompiledOpcode.i32Sub.rawValue:
                sp &-= 1
                bits[sp &- 1] = UInt64(
                    UInt32(truncatingIfNeeded: bits[sp &- 1]) &- UInt32(truncatingIfNeeded: bits[sp])
                )
            case CompiledOpcode.i32Mul.rawValue:
                sp &-= 1
                bits[sp &- 1] = UInt64(
                    UInt32(truncatingIfNeeded: bits[sp &- 1]) &* UInt32(truncatingIfNeeded: bits[sp])
                )
            case CompiledOpcode.i32DivS.rawValue:
                sp -= 1
                let rhs = Int32(truncatingIfNeeded: bits[sp])
                let lhs = Int32(truncatingIfNeeded: bits[sp - 1])
                guard rhs != 0 else {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    throw WebAssemblyTrap.integerDivideByZero
                }
                guard lhs != .min || rhs != -1 else {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    throw WebAssemblyTrap.integerOverflow
                }
                bits[sp - 1] = UInt64(UInt32(bitPattern: lhs / rhs))
            case CompiledOpcode.i32DivU.rawValue:
                sp -= 1
                let rhs = UInt32(truncatingIfNeeded: bits[sp])
                let lhs = UInt32(truncatingIfNeeded: bits[sp - 1])
                guard rhs != 0 else {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    throw WebAssemblyTrap.integerDivideByZero
                }
                bits[sp - 1] = UInt64(lhs / rhs)
            case CompiledOpcode.i32RemS.rawValue:
                sp -= 1
                let rhs = Int32(truncatingIfNeeded: bits[sp])
                let lhs = Int32(truncatingIfNeeded: bits[sp - 1])
                guard rhs != 0 else {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    throw WebAssemblyTrap.integerDivideByZero
                }
                bits[sp - 1] = UInt64(UInt32(bitPattern: rhs == -1 ? 0 : lhs % rhs))
            case CompiledOpcode.i32RemU.rawValue:
                sp -= 1
                let rhs = UInt32(truncatingIfNeeded: bits[sp])
                let lhs = UInt32(truncatingIfNeeded: bits[sp - 1])
                guard rhs != 0 else {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    throw WebAssemblyTrap.integerDivideByZero
                }
                bits[sp - 1] = UInt64(lhs % rhs)
            case CompiledOpcode.i32And.rawValue:
                sp &-= 1
                bits[sp &- 1] = UInt64(
                    UInt32(truncatingIfNeeded: bits[sp &- 1]) & UInt32(truncatingIfNeeded: bits[sp])
                )
            case CompiledOpcode.i32Or.rawValue:
                sp &-= 1
                bits[sp &- 1] = UInt64(
                    UInt32(truncatingIfNeeded: bits[sp &- 1]) | UInt32(truncatingIfNeeded: bits[sp])
                )
            case CompiledOpcode.i32Xor.rawValue:
                sp &-= 1
                bits[sp &- 1] = UInt64(
                    UInt32(truncatingIfNeeded: bits[sp &- 1]) ^ UInt32(truncatingIfNeeded: bits[sp])
                )
            case CompiledOpcode.i32Shl.rawValue:
                sp &-= 1
                bits[sp &- 1] = UInt64(
                    UInt32(truncatingIfNeeded: bits[sp &- 1]) &<< UInt32(truncatingIfNeeded: bits[sp])
                )
            case CompiledOpcode.i32ShrS.rawValue:
                sp &-= 1
                bits[sp &- 1] = UInt64(
                    UInt32(
                        bitPattern: Int32(truncatingIfNeeded: bits[sp &- 1])
                            &>> Int32(truncatingIfNeeded: bits[sp])
                    )
                )
            case CompiledOpcode.i32ShrU.rawValue:
                sp &-= 1
                bits[sp &- 1] = UInt64(
                    UInt32(truncatingIfNeeded: bits[sp &- 1]) &>> UInt32(truncatingIfNeeded: bits[sp])
                )
            case CompiledOpcode.i32Rotl.rawValue:
                sp -= 1
                let lhs = UInt32(truncatingIfNeeded: bits[sp - 1])
                let rhs = UInt32(truncatingIfNeeded: bits[sp])
                bits[sp - 1] = UInt64((lhs &<< rhs) | (lhs &>> (0 &- rhs)))
            case CompiledOpcode.i32Rotr.rawValue:
                sp -= 1
                let lhs = UInt32(truncatingIfNeeded: bits[sp - 1])
                let rhs = UInt32(truncatingIfNeeded: bits[sp])
                bits[sp - 1] = UInt64((lhs &>> rhs) | (lhs &<< (0 &- rhs)))

            // MARK: i64 arithmetic & bitwise
            case CompiledOpcode.i64Clz.rawValue:
                bits[sp - 1] = UInt64(bits[sp - 1].leadingZeroBitCount)
            case CompiledOpcode.i64Ctz.rawValue:
                bits[sp - 1] = UInt64(bits[sp - 1].trailingZeroBitCount)
            case CompiledOpcode.i64Popcnt.rawValue:
                bits[sp - 1] = UInt64(bits[sp - 1].nonzeroBitCount)
            case CompiledOpcode.i64Add.rawValue:
                sp -= 1
                bits[sp - 1] = bits[sp - 1] &+ bits[sp]
            case CompiledOpcode.i64Sub.rawValue:
                sp -= 1
                bits[sp - 1] = bits[sp - 1] &- bits[sp]
            case CompiledOpcode.i64Mul.rawValue:
                sp -= 1
                bits[sp - 1] = bits[sp - 1] &* bits[sp]
            case CompiledOpcode.i64DivS.rawValue:
                sp -= 1
                let rhs = Int64(bitPattern: bits[sp])
                let lhs = Int64(bitPattern: bits[sp - 1])
                guard rhs != 0 else {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    throw WebAssemblyTrap.integerDivideByZero
                }
                guard lhs != .min || rhs != -1 else {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    throw WebAssemblyTrap.integerOverflow
                }
                bits[sp - 1] = UInt64(bitPattern: lhs / rhs)
            case CompiledOpcode.i64DivU.rawValue:
                sp -= 1
                let rhs = bits[sp]
                guard rhs != 0 else {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    throw WebAssemblyTrap.integerDivideByZero
                }
                bits[sp - 1] = bits[sp - 1] / rhs
            case CompiledOpcode.i64RemS.rawValue:
                sp -= 1
                let rhs = Int64(bitPattern: bits[sp])
                let lhs = Int64(bitPattern: bits[sp - 1])
                guard rhs != 0 else {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    throw WebAssemblyTrap.integerDivideByZero
                }
                bits[sp - 1] = UInt64(bitPattern: rhs == -1 ? 0 : lhs % rhs)
            case CompiledOpcode.i64RemU.rawValue:
                sp -= 1
                let rhs = bits[sp]
                guard rhs != 0 else {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    throw WebAssemblyTrap.integerDivideByZero
                }
                bits[sp - 1] = bits[sp - 1] % rhs
            case CompiledOpcode.i64And.rawValue:
                sp -= 1
                bits[sp - 1] &= bits[sp]
            case CompiledOpcode.i64Or.rawValue:
                sp -= 1
                bits[sp - 1] |= bits[sp]
            case CompiledOpcode.i64Xor.rawValue:
                sp -= 1
                bits[sp - 1] ^= bits[sp]
            case CompiledOpcode.i64Shl.rawValue:
                sp -= 1
                bits[sp - 1] = bits[sp - 1] &<< bits[sp]
            case CompiledOpcode.i64ShrS.rawValue:
                sp -= 1
                bits[sp - 1] = UInt64(
                    bitPattern: Int64(bitPattern: bits[sp - 1]) &>> Int64(bitPattern: bits[sp])
                )
            case CompiledOpcode.i64ShrU.rawValue:
                sp -= 1
                bits[sp - 1] = bits[sp - 1] &>> bits[sp]
            case CompiledOpcode.i64Rotl.rawValue:
                sp -= 1
                let lhs = bits[sp - 1]
                let rhs = bits[sp]
                bits[sp - 1] = (lhs &<< rhs) | (lhs &>> (0 &- rhs))
            case CompiledOpcode.i64Rotr.rawValue:
                sp -= 1
                let lhs = bits[sp - 1]
                let rhs = bits[sp]
                bits[sp - 1] = (lhs &>> rhs) | (lhs &<< (0 &- rhs))

            // MARK: f32 unary & binary
            case CompiledOpcode.f32Abs.rawValue:
                bits[sp - 1] = UInt64(
                    Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1])).magnitude.bitPattern
                )
            case CompiledOpcode.f32Neg.rawValue:
                bits[sp - 1] = UInt64(
                    (-Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1]))).bitPattern
                )
            case CompiledOpcode.f32Ceil.rawValue:
                bits[sp - 1] = UInt64(
                    Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1])).rounded(.up).bitPattern
                )
            case CompiledOpcode.f32Floor.rawValue:
                bits[sp - 1] = UInt64(
                    Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1])).rounded(.down).bitPattern
                )
            case CompiledOpcode.f32Trunc.rawValue:
                bits[sp - 1] = UInt64(
                    Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1])).rounded(.towardZero)
                        .bitPattern
                )
            case CompiledOpcode.f32Nearest.rawValue:
                bits[sp - 1] = UInt64(
                    Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1])).rounded(.toNearestOrEven)
                        .bitPattern
                )
            case CompiledOpcode.f32Sqrt.rawValue:
                bits[sp - 1] = UInt64(
                    Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1])).squareRoot().bitPattern
                )
            case CompiledOpcode.f32Add.rawValue:
                sp &-= 1
                bits[sp &- 1] = UInt64(
                    (Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp &- 1]))
                        + Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp]))).bitPattern
                )
            case CompiledOpcode.f32Sub.rawValue:
                sp &-= 1
                bits[sp &- 1] = UInt64(
                    (Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp &- 1]))
                        - Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp]))).bitPattern
                )
            case CompiledOpcode.f32Mul.rawValue:
                sp &-= 1
                bits[sp &- 1] = UInt64(
                    (Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp &- 1]))
                        * Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp]))).bitPattern
                )
            case CompiledOpcode.f32Div.rawValue:
                sp &-= 1
                bits[sp &- 1] = UInt64(
                    (Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp &- 1]))
                        / Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp]))).bitPattern
                )
            case CompiledOpcode.f32Min.rawValue:
                sp -= 1
                let a = Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1]))
                let b = Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp]))
                let r: Float
                if a.isNaN || b.isNaN {
                    r = .nan
                } else if a == b {
                    r = a.sign == .minus ? a : b
                } else {
                    r = a < b ? a : b
                }
                bits[sp - 1] = UInt64(r.bitPattern)
            case CompiledOpcode.f32Max.rawValue:
                sp -= 1
                let a = Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1]))
                let b = Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp]))
                let r: Float
                if a.isNaN || b.isNaN {
                    r = .nan
                } else if a == b {
                    r = a.sign == .plus ? a : b
                } else {
                    r = a > b ? a : b
                }
                bits[sp - 1] = UInt64(r.bitPattern)
            case CompiledOpcode.f32Copysign.rawValue:
                sp -= 1
                let a = Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1]))
                let b = Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp]))
                bits[sp - 1] = UInt64(Float(signOf: b, magnitudeOf: a).bitPattern)

            // MARK: f64 unary & binary
            case CompiledOpcode.f64Abs.rawValue:
                bits[sp - 1] = Double(bitPattern: bits[sp - 1]).magnitude.bitPattern
            case CompiledOpcode.f64Neg.rawValue:
                bits[sp - 1] = (-Double(bitPattern: bits[sp - 1])).bitPattern
            case CompiledOpcode.f64Ceil.rawValue:
                bits[sp - 1] = Double(bitPattern: bits[sp - 1]).rounded(.up).bitPattern
            case CompiledOpcode.f64Floor.rawValue:
                bits[sp - 1] = Double(bitPattern: bits[sp - 1]).rounded(.down).bitPattern
            case CompiledOpcode.f64Trunc.rawValue:
                bits[sp - 1] = Double(bitPattern: bits[sp - 1]).rounded(.towardZero).bitPattern
            case CompiledOpcode.f64Nearest.rawValue:
                bits[sp - 1] = Double(bitPattern: bits[sp - 1]).rounded(.toNearestOrEven).bitPattern
            case CompiledOpcode.f64Sqrt.rawValue:
                bits[sp - 1] = Double(bitPattern: bits[sp - 1]).squareRoot().bitPattern
            case CompiledOpcode.f64Add.rawValue:
                sp &-= 1
                bits[sp &- 1] = (Double(bitPattern: bits[sp &- 1]) + Double(bitPattern: bits[sp])).bitPattern
            case CompiledOpcode.f64Sub.rawValue:
                sp &-= 1
                bits[sp &- 1] = (Double(bitPattern: bits[sp &- 1]) - Double(bitPattern: bits[sp])).bitPattern
            case CompiledOpcode.f64Mul.rawValue:
                sp &-= 1
                bits[sp &- 1] = (Double(bitPattern: bits[sp &- 1]) * Double(bitPattern: bits[sp])).bitPattern
            case CompiledOpcode.f64Div.rawValue:
                sp &-= 1
                bits[sp &- 1] = (Double(bitPattern: bits[sp &- 1]) / Double(bitPattern: bits[sp])).bitPattern
            case CompiledOpcode.f64Min.rawValue:
                sp -= 1
                let a = Double(bitPattern: bits[sp - 1])
                let b = Double(bitPattern: bits[sp])
                let r: Double
                if a.isNaN || b.isNaN {
                    r = .nan
                } else if a == b {
                    r = a.sign == .minus ? a : b
                } else {
                    r = a < b ? a : b
                }
                bits[sp - 1] = r.bitPattern
            case CompiledOpcode.f64Max.rawValue:
                sp -= 1
                let a = Double(bitPattern: bits[sp - 1])
                let b = Double(bitPattern: bits[sp])
                let r: Double
                if a.isNaN || b.isNaN {
                    r = .nan
                } else if a == b {
                    r = a.sign == .plus ? a : b
                } else {
                    r = a > b ? a : b
                }
                bits[sp - 1] = r.bitPattern
            case CompiledOpcode.f64Copysign.rawValue:
                sp -= 1
                let a = Double(bitPattern: bits[sp - 1])
                let b = Double(bitPattern: bits[sp])
                bits[sp - 1] = Double(signOf: b, magnitudeOf: a).bitPattern

            // MARK: Conversions
            case CompiledOpcode.i32WrapI64.rawValue:
                bits[sp - 1] = UInt64(UInt32(truncatingIfNeeded: bits[sp - 1]))
            case CompiledOpcode.i32TruncF32S.rawValue:
                let v = Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1])))
                do {
                    let r: Int32 = try v.truncated(saturating: false)
                    bits[sp - 1] = UInt64(UInt32(bitPattern: r))
                } catch let error as WebAssemblyTrap {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    throw error
                }
            case CompiledOpcode.i32TruncF32U.rawValue:
                let v = Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1])))
                do {
                    let r: UInt32 = try v.truncated(saturating: false)
                    bits[sp - 1] = UInt64(r)
                } catch let error as WebAssemblyTrap {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    throw error
                }
            case CompiledOpcode.i32TruncF64S.rawValue:
                let v = Double(bitPattern: bits[sp - 1])
                do {
                    let r: Int32 = try v.truncated(saturating: false)
                    bits[sp - 1] = UInt64(UInt32(bitPattern: r))
                } catch let error as WebAssemblyTrap {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    throw error
                }
            case CompiledOpcode.i32TruncF64U.rawValue:
                let v = Double(bitPattern: bits[sp - 1])
                do {
                    let r: UInt32 = try v.truncated(saturating: false)
                    bits[sp - 1] = UInt64(r)
                } catch let error as WebAssemblyTrap {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    throw error
                }
            case CompiledOpcode.i64ExtendI32S.rawValue:
                bits[sp - 1] = UInt64(bitPattern: Int64(Int32(truncatingIfNeeded: bits[sp - 1])))
            case CompiledOpcode.i64ExtendI32U.rawValue:
                bits[sp - 1] = UInt64(UInt32(truncatingIfNeeded: bits[sp - 1]))
            case CompiledOpcode.i64TruncF32S.rawValue:
                let v = Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1])))
                do {
                    let r: Int64 = try v.truncated(saturating: false)
                    bits[sp - 1] = UInt64(bitPattern: r)
                } catch let error as WebAssemblyTrap {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    throw error
                }
            case CompiledOpcode.i64TruncF32U.rawValue:
                let v = Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1])))
                do {
                    let r: UInt64 = try v.truncated(saturating: false)
                    bits[sp - 1] = r
                } catch let error as WebAssemblyTrap {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    throw error
                }
            case CompiledOpcode.i64TruncF64S.rawValue:
                let v = Double(bitPattern: bits[sp - 1])
                do {
                    let r: Int64 = try v.truncated(saturating: false)
                    bits[sp - 1] = UInt64(bitPattern: r)
                } catch let error as WebAssemblyTrap {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    throw error
                }
            case CompiledOpcode.i64TruncF64U.rawValue:
                let v = Double(bitPattern: bits[sp - 1])
                do {
                    let r: UInt64 = try v.truncated(saturating: false)
                    bits[sp - 1] = r
                } catch let error as WebAssemblyTrap {
                    try flushSteps(
                        pc: pc,
                        blockStart: &blockStart,
                        hasFuel: hasFuel,
                        fuelRemaining: &fuelRemaining,
                        pollRemaining: &pollRemaining
                    )
                    throw error
                }
            case CompiledOpcode.f32ConvertI32S.rawValue:
                bits[sp - 1] = UInt64(Float(Int32(truncatingIfNeeded: bits[sp - 1])).bitPattern)
            case CompiledOpcode.f32ConvertI32U.rawValue:
                bits[sp - 1] = UInt64(Float(UInt32(truncatingIfNeeded: bits[sp - 1])).bitPattern)
            case CompiledOpcode.f32ConvertI64S.rawValue:
                bits[sp - 1] = UInt64(Float(Int64(bitPattern: bits[sp - 1])).bitPattern)
            case CompiledOpcode.f32ConvertI64U.rawValue:
                bits[sp - 1] = UInt64(Float(bits[sp - 1]).bitPattern)
            case CompiledOpcode.f32DemoteF64.rawValue:
                bits[sp - 1] = UInt64(Float(Double(bitPattern: bits[sp - 1])).bitPattern)
            case CompiledOpcode.f64ConvertI32S.rawValue:
                bits[sp - 1] = Double(Int32(truncatingIfNeeded: bits[sp - 1])).bitPattern
            case CompiledOpcode.f64ConvertI32U.rawValue:
                bits[sp - 1] = Double(UInt32(truncatingIfNeeded: bits[sp - 1])).bitPattern
            case CompiledOpcode.f64ConvertI64S.rawValue:
                bits[sp - 1] = Double(Int64(bitPattern: bits[sp - 1])).bitPattern
            case CompiledOpcode.f64ConvertI64U.rawValue:
                bits[sp - 1] = Double(bits[sp - 1]).bitPattern
            case CompiledOpcode.f64PromoteF32.rawValue:
                bits[sp - 1] = Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1]))).bitPattern
            case CompiledOpcode.i32ReinterpretF32.rawValue:
                bits[sp - 1] = UInt64(UInt32(truncatingIfNeeded: bits[sp - 1]))
            case CompiledOpcode.i64ReinterpretF64.rawValue:
                break
            case CompiledOpcode.f32ReinterpretI32.rawValue:
                bits[sp - 1] = UInt64(UInt32(truncatingIfNeeded: bits[sp - 1]))
            case CompiledOpcode.f64ReinterpretI64.rawValue:
                break
            case CompiledOpcode.i32Extend8S.rawValue:
                bits[sp - 1] = UInt64(UInt32(bitPattern: Int32(Int8(truncatingIfNeeded: bits[sp - 1]))))
            case CompiledOpcode.i32Extend16S.rawValue:
                bits[sp - 1] = UInt64(UInt32(bitPattern: Int32(Int16(truncatingIfNeeded: bits[sp - 1]))))
            case CompiledOpcode.i64Extend8S.rawValue:
                bits[sp - 1] = UInt64(bitPattern: Int64(Int8(truncatingIfNeeded: bits[sp - 1])))
            case CompiledOpcode.i64Extend16S.rawValue:
                bits[sp - 1] = UInt64(bitPattern: Int64(Int16(truncatingIfNeeded: bits[sp - 1])))
            case CompiledOpcode.i64Extend32S.rawValue:
                bits[sp - 1] = UInt64(bitPattern: Int64(Int32(truncatingIfNeeded: bits[sp - 1])))
            default:
                try flushSteps(
                    pc: pc,
                    blockStart: &blockStart,
                    hasFuel: hasFuel,
                    fuelRemaining: &fuelRemaining,
                    pollRemaining: &pollRemaining
                )
                throw WebAssemblyTrap.unreachable
            }
        }
    }

    // MARK: Cold instruction handlers (called outside the memory buffer closure)

    private mutating func executeCold(
        _ frame: Frame,
        opcode: CompiledOpcode,
        instr: CompiledInstruction
    ) throws -> Frame? {
        let instance = frame.instance
        let compiled = frame.compiled

        switch opcode {
        case .throwTag:
            let tag = instance.tag(instr.a)
            var values = [WebAssemblyValue](repeating: .i32(0), count: tag.parameters.count)
            for i in stride(from: tag.parameters.count - 1, through: 0, by: -1) {
                values[i] = popValue(type: tag.parameters[i])
            }
            return try unwind(WebAssemblyException(tag: tag, values: values), from: frame)

        case .throwRef:
            guard case .exception(let exception?) = popValue(type: .nullable(.exception)) else {
                throw WebAssemblyTrap.nullReference
            }
            return try unwind(exception, from: frame)

        case .constant:
            let expression = compiled.constants[Int(instr.a)]
            let value = try instance.evaluate(expression, budget: budget)
            guard sp < stackLimit else { throw WebAssemblyTrap.stackOverflow }
            pushValue(value)

        case .saturatingConversion:
            let sub = instr.a
            guard sub <= 7 else { throw WebAssemblyTrap.typeMismatch }
            let value =
                sub & 2 == 0
                ? Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits[sp - 1])))
                : Double(bitPattern: bits[sp - 1])
            switch sub {
            case 0, 2:
                let r: Int32 = try value.truncated(saturating: true)
                bits[sp - 1] = UInt64(UInt32(bitPattern: r))
            case 1, 3:
                let r: UInt32 = try value.truncated(saturating: true)
                bits[sp - 1] = UInt64(r)
            case 4, 6:
                let r: Int64 = try value.truncated(saturating: true)
                bits[sp - 1] = UInt64(bitPattern: r)
            default:
                let r: UInt64 = try value.truncated(saturating: true)
                bits[sp - 1] = r
            }

        case .wideArithmetic:
            let sub = instr.a
            var tmp: [WebAssemblyValue] = []
            let count = sub < 21 ? 4 : 2
            tmp.reserveCapacity(count)
            let start = sp - count
            for i in 0..<count {
                tmp.append(.i64(Int64(bitPattern: bits[start + i])))
            }
            sp = start
            try tmp.wideArithmetic(sub)
            guard sp + tmp.count <= stackLimit else { throw WebAssemblyTrap.stackOverflow }
            for value in tmp { pushValue(value) }

        case .vectorMemory:
            let raw = compiled.coldInstructions[Int(instr.a)]
            guard case .vectorMemory(let sub, _, _, let memIndex) = raw else {
                throw WebAssemblyTrap.typeMismatch
            }
            let wide = instance.storage.memory(at: memIndex).uses64BitAddresses
            let addrType: WebAssemblyValueType = wide ? .i64 : .i32
            let types: [WebAssemblyValueType]
            if sub == 11 || (0x54...0x5b).contains(sub) {
                types = [addrType, .v128]
            } else {
                types = [addrType]
            }
            try runStorageWithOperands(raw, types: types, instance: instance)

        case .atomic:
            let sub = UInt8(truncatingIfNeeded: instr.aux)
            if sub == 0x03 { break }
            let memory = instance.storage.memory(at: instr.a)
            let types = WebAssemblyMemoryInstance.atomicOperandTypes(
                for: sub,
                addressType: memory.uses64BitAddresses ? .i64 : .i32
            )
            let raw = WebAssemblyInstruction.atomic(opcode: sub, offset: instr.b, memory: instr.a)
            try runStorageWithOperands(raw, types: types, instance: instance)

        case .gc:
            try executeGC(compiled.gcOps[Int(instr.a)], instance: instance)

        case .memorySize:
            let raw = WebAssemblyInstruction.memorySize(instr.a)
            try runStorageWithOperands(raw, types: [], instance: instance)

        case .i32Load, .i64Load, .f32Load, .f64Load,
            .i32Load8S, .i32Load8U, .i32Load16S, .i32Load16U,
            .i64Load8S, .i64Load8U, .i64Load16S, .i64Load16U, .i64Load32S, .i64Load32U:
            let memory = instance.storage.memory(at: instr.a)
            let wide = memory.uses64BitAddresses
            let rawOpcode = memoryOpcodeByte(for: opcode)
            var tmp: [WebAssemblyValue] = [popValue(type: wide ? .i64 : .i32)]
            try memory.access(rawOpcode, offset: instr.b, stack: &tmp)
            for value in tmp { pushValue(value) }

        case .i32Store, .i64Store, .f32Store, .f64Store,
            .i32Store8, .i32Store16, .i64Store8, .i64Store16, .i64Store32:
            let memory = instance.storage.memory(at: instr.a)
            let wide = memory.uses64BitAddresses
            let rawOpcode = memoryOpcodeByte(for: opcode)
            let valueType = storeValueType(for: opcode)
            let val = popValue(type: valueType)
            let addr = popValue(type: wide ? .i64 : .i32)
            var tmp: [WebAssemblyValue] = [addr, val]
            try memory.access(rawOpcode, offset: instr.b, stack: &tmp)

        case .cold:
            let raw = compiled.coldInstructions[Int(instr.a)]
            try executeColdStorage(raw, instance: instance)

        default:
            throw WebAssemblyTrap.typeMismatch
        }
        return frame
    }

    /// Unwinds active `try_table` handlers across frames for `exception`.
    /// Returns the resumed frame, `nil` when a catch returned from the outermost frame,
    /// or rethrows `WebAssemblyThrownException` when uncaught.
    private mutating func unwind(_ exception: WebAssemblyException, from current: Frame) throws -> Frame? {
        var searchTop = labelCount
        var k = frameCount
        while k >= 0 {
            let curInstance: WebAssemblyInstance
            let curCompiled: CompiledFunction
            let curBase: Int
            let curLabelBase: Int
            let curCallerStackLimit: Int
            let curResultCount: Int
            if k == frameCount {
                curInstance = current.instance
                curCompiled = current.compiled
                curBase = current.base
                curLabelBase = current.labelBase
                curCallerStackLimit = current.callerStackLimit
                curResultCount = current.resultCount
            } else {
                let f = fastFrames[k]
                curInstance = f.instance.takeUnretainedValue()
                curCompiled = f.compiled.takeUnretainedValue()
                curBase = f.base
                curLabelBase = f.labelBase
                curCallerStackLimit = f.callerStackLimit
                curResultCount = f.resultCount
            }

            if searchTop > curLabelBase {
                for li in stride(from: searchTop - 1, through: curLabelBase, by: -1) {
                    let tryIndex = labels[li].tryTable
                    guard tryIndex >= 0 else { continue }
                    for clause in curCompiled.tryTables[tryIndex].catches {
                        let pushed: [WebAssemblyValue]
                        switch clause.kind {
                        case 0:
                            guard curInstance.tag(clause.tag) === exception.tag else { continue }
                            pushed = exception.values
                        case 1:
                            guard curInstance.tag(clause.tag) === exception.tag else { continue }
                            pushed = exception.values + [.exception(exception)]
                        case 2:
                            pushed = []
                        case 3:
                            pushed = [.exception(exception)]
                        default:
                            continue
                        }

                        let oldSp = sp
                        let targetIndex = li - 1 - Int(clause.labelDepth)
                        if targetIndex >= curLabelBase {
                            frameCount = k
                            unpinAbove(depth: k)
                            stackLimit =
                                curCallerStackLimit
                                - (curCompiled.localCount - curCompiled.referencedLocalCount)
                            let target = labels[targetIndex]
                            guard target.height + pushed.count <= stackLimit else {
                                throw WebAssemblyTrap.stackOverflow
                            }
                            if let sideBuffer = side, target.height < oldSp {
                                for i in target.height..<oldSp { sideBuffer[i] = nil }
                            }
                            sp = target.height
                            for value in pushed { pushValue(value) }
                            labelCount = target.repeats ? targetIndex + 1 : targetIndex
                            return Frame(
                                instance: curInstance,
                                compiled: curCompiled,
                                base: curBase,
                                labelBase: curLabelBase,
                                callerStackLimit: curCallerStackLimit,
                                resultCount: curResultCount,
                                pc: target.destination
                            )
                        }

                        // Depth targets the enclosing function body itself: return caught values.
                        stackLimit = curCallerStackLimit
                        guard curBase + pushed.count <= stackLimit else {
                            throw WebAssemblyTrap.stackOverflow
                        }
                        if let sideBuffer = side, curBase < oldSp {
                            for i in curBase..<oldSp { sideBuffer[i] = nil }
                        }
                        sp = curBase
                        for value in pushed { pushValue(value) }
                        labelCount = curLabelBase
                        if k == 0 {
                            frameCount = 0
                            unpinAbove(depth: 0)
                            return nil
                        }
                        // Retain caller before unpinning so pinnedInstances cannot release it first.
                        frameCount = k - 1
                        let caller = fastFrames[frameCount]
                        let callerInstance = caller.instance.takeUnretainedValue()
                        let callerCompiled = caller.compiled.takeUnretainedValue()
                        unpinAbove(depth: frameCount)
                        return Frame(
                            instance: callerInstance,
                            compiled: callerCompiled,
                            base: caller.base,
                            labelBase: caller.labelBase,
                            callerStackLimit: caller.callerStackLimit,
                            resultCount: caller.resultCount,
                            pc: caller.pc
                        )
                    }
                }
            }
            searchTop = curLabelBase
            k -= 1
        }
        throw WebAssemblyThrownException(exception: exception)
    }

    private mutating func runStorageWithOperands(
        _ instruction: WebAssemblyInstruction,
        types: [WebAssemblyValueType],
        instance: WebAssemblyInstance
    ) throws {
        var tmp: [WebAssemblyValue] = []
        tmp.reserveCapacity(types.count)
        let start = sp - types.count
        for i in 0..<types.count {
            tmp.append(readValue(at: start + i, type: types[i]))
        }
        if let sideBuffer = side {
            for i in start..<sp { sideBuffer[i] = nil }
        }
        sp = start
        try instance.storage.execute(instruction, stack: &tmp, budget: budget)
        guard tmp.count <= stackLimit - sp else { throw WebAssemblyTrap.stackOverflow }
        ensureStack(sp + tmp.count)
        for value in tmp { pushValue(value) }
    }

    private mutating func executeColdStorage(
        _ instruction: WebAssemblyInstruction,
        instance: WebAssemblyInstance
    ) throws {
        func memAddr(_ index: UInt32) -> WebAssemblyValueType {
            instance.storage.memory(at: index).uses64BitAddresses ? .i64 : .i32
        }
        func tblAddr(_ index: UInt32) -> WebAssemblyValueType {
            instance.storage.table(at: index).uses64BitAddresses ? .i64 : .i32
        }
        let ref: WebAssemblyValueType = .nullable(.any)
        let types: [WebAssemblyValueType]
        switch instruction {
        case .memorySize:
            types = []
        case .memoryGrow(let idx):
            types = [memAddr(idx)]
        case .memoryInit(_, let mem):
            types = [memAddr(mem), .i32, .i32]
        case .dataDrop:
            types = []
        case .memoryCopy(let dst, let src):
            let d = memAddr(dst)
            let s = memAddr(src)
            types = [d, s, d == s ? d : .i32]
        case .memoryFill(let mem):
            let d = memAddr(mem)
            types = [d, .i32, d]
        case .tableGet(let tbl):
            types = [tblAddr(tbl)]
        case .tableSet(let tbl):
            types = [tblAddr(tbl), ref]
        case .tableSize:
            types = []
        case .tableGrow(let tbl):
            types = [ref, tblAddr(tbl)]
        case .tableFill(let tbl):
            let d = tblAddr(tbl)
            types = [d, ref, d]
        case .tableInit(_, let tbl):
            types = [tblAddr(tbl), .i32, .i32]
        case .elementDrop:
            types = []
        case .tableCopy(let dst, let src):
            let d = tblAddr(dst)
            let s = tblAddr(src)
            types = [d, s, d == s ? d : .i32]
        default:
            throw WebAssemblyTrap.typeMismatch
        }
        try runStorageWithOperands(instruction, types: types, instance: instance)
    }

    private mutating func executeGC(_ op: GCOperation, instance: WebAssemblyInstance) throws {
        let definitions = instance.module.declarations.definitions
        let index = Int(op.index)
        let aux = Int(op.auxiliary)
        let ref: WebAssemblyValueType = .nullable(.any)
        let types: [WebAssemblyValueType]
        switch op.opcode {
        case 0:
            types = definitions[index].fields.map(\.value)
        case 1:
            types = []
        case 2...4:
            types = [ref]
        case 5:
            types = [ref, definitions[index].fields[aux].value]
        case 6:
            types = [definitions[index].fields[0].value, .i32]
        case 7:
            types = [.i32]
        case 8:
            types = Array(repeating: definitions[index].fields[0].value, count: aux)
        case 9, 10:
            types = [.i32, .i32]
        case 11...13:
            types = [ref, .i32]
        case 14:
            types = [ref, .i32, definitions[index].fields[0].value]
        case 15:
            types = [ref]
        case 16:
            types = [ref, .i32, definitions[index].fields[0].value, .i32]
        case 17:
            types = [ref, .i32, ref, .i32, .i32]
        case 18, 19:
            types = [ref, .i32, .i32, .i32]
        case 20...23, 26, 27, 29, 30:
            types = [ref]
        case 28:
            types = [.i32]
        default:
            throw WebAssemblyTrap.typeMismatch
        }
        var tmp: [WebAssemblyValue] = []
        tmp.reserveCapacity(types.count)
        let start = sp - types.count
        for i in 0..<types.count {
            tmp.append(readValue(at: start + i, type: types[i]))
        }
        if let sideBuffer = side {
            for i in start..<sp { sideBuffer[i] = nil }
        }
        sp = start
        try tmp.gc(op, instance: instance, budget: budget)
        guard tmp.count <= stackLimit - sp else { throw WebAssemblyTrap.stackOverflow }
        ensureStack(sp + tmp.count)
        for value in tmp { pushValue(value) }
    }

    private func memoryOpcodeByte(for op: CompiledOpcode) -> UInt8 {
        switch op {
        case .i32Load: 0x28
        case .i64Load: 0x29
        case .f32Load: 0x2a
        case .f64Load: 0x2b
        case .i32Load8S: 0x2c
        case .i32Load8U: 0x2d
        case .i32Load16S: 0x2e
        case .i32Load16U: 0x2f
        case .i64Load8S: 0x30
        case .i64Load8U: 0x31
        case .i64Load16S: 0x32
        case .i64Load16U: 0x33
        case .i64Load32S: 0x34
        case .i64Load32U: 0x35
        case .i32Store: 0x36
        case .i64Store: 0x37
        case .f32Store: 0x38
        case .f64Store: 0x39
        case .i32Store8: 0x3a
        case .i32Store16: 0x3b
        case .i64Store8: 0x3c
        case .i64Store16: 0x3d
        case .i64Store32: 0x3e
        default: 0x28
        }
    }

    private func storeValueType(for op: CompiledOpcode) -> WebAssemblyValueType {
        switch op {
        case .i32Store, .i32Store8, .i32Store16: .i32
        case .i64Store, .i64Store8, .i64Store16, .i64Store32: .i64
        case .f32Store: .f32
        case .f64Store: .f64
        default: .i32
        }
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
