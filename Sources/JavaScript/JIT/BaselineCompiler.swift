#if arch(arm64) && os(macOS)

    /// Compiles a `JSBytecode` function into native ARM64 machine code inside a `JSJITCodePool`.
    ///
    /// This is a pure baseline template JIT: no live JavaScript values are carried in CPU registers
    /// across bytecode instruction boundaries. Every bytecode instruction boundary has an entry in
    /// `offsets` so execution can enter at the function start, resume after a callee returns, jump
    /// to an exception handler, or OSR directly into a hot loop header.
    ///
    /// ## Pinned Register Convention
    /// - `x19`: `ExecutionState*`
    /// - `x20`: `JSFrame*`
    /// - `x21`: `frame->registers` (`JSValue*`)
    /// - `x22`: `code->constants` (`JSValue*`)
    /// - `x23`: `code->readCaches` (`JSReadCache*`)
    /// - `x24`: `code->words` (`Int32*`)
    /// - `x25`: `outFrame` (`UnsafeMutableRawPointer?*`)
    /// - `x26`: `outPC` (`UnsafePointer<Int32>?*`)
    /// - `x27`: `code->writeCaches` (`JSWriteCache*`)
    /// - `x28`: `runtime` (`JSJITRuntime*`)
    ///
    /// Scratch registers are strictly `x0`–`x15` and `d0`–`d2` (`x18` is never touched).
    enum JSBaselineCompiler {
        struct CompiledFunction {
            let entry: UnsafeRawPointer
            let offsets: UnsafeMutablePointer<UInt32>
            let codeBytes: Int
        }

        enum CompileOutcome {
            case compiled(CompiledFunction)
            case skipped
            case failed
        }

        /// Whether `opcode` has a native ARM64 fast path in the baseline compiler (as opposed to
        /// always falling back to `JSJITRuntime.performOne`).
        static func hasNativeFastPath(_ opcode: JSOpcode) -> Bool {
            switch opcode {
            case .loadUndefined, .loadNull, .loadTrue, .loadFalse, .loadConstant, .move,
                .add, .addNumber, .subtract, .subtractNumber, .multiply, .multiplyNumber,
                .divide, .divideNumber, .remainder, .remainderNumber, .power,
                .negate, .toNumber, .toNumeric,
                .increment, .decrement, .postIncrement, .postDecrement, .not,
                .bitwiseAnd, .bitwiseAndNumber, .bitwiseOr, .bitwiseOrNumber,
                .bitwiseXor, .bitwiseXorNumber,
                .leftShift, .leftShiftNumber, .rightShift, .rightShiftNumber,
                .unsignedRightShift, .unsignedRightShiftNumber, .bitwiseNot,
                .less, .greater, .lessOrEqual, .greaterOrEqual, .strictlyEqual, .strictlyNotEqual,
                .jump, .jumpIfTrue, .jumpIfFalse, .jumpIfNullish, .jumpIfNotNullish,
                .jumpIfNotUndefined,
                .jumpIfLess, .jumpIfNotLess, .jumpIfGreater, .jumpIfNotGreater,
                .jumpIfLessOrEqual, .jumpIfNotLessOrEqual,
                .jumpIfGreaterOrEqual, .jumpIfNotGreaterOrEqual,
                .jumpIfStrictlyEqual, .jumpIfStrictlyNotEqual,
                .jumpIfLessNumber, .jumpIfNotLessNumber, .jumpIfGreaterNumber, .jumpIfNotGreaterNumber,
                .jumpIfLessOrEqualNumber, .jumpIfNotLessOrEqualNumber,
                .jumpIfGreaterOrEqualNumber, .jumpIfNotGreaterOrEqualNumber,
                .jumpIfStrictlyEqualNumber, .jumpIfStrictlyNotEqualNumber,
                .switchInteger, .loop,
                .getVariable, .setVariable, .getCallVariable,
                .resolveVariable, .resolveAndGetVariable, .setResolvedVariable,
                .incrementVariable, .postIncrementVariable, .decrementVariable, .postDecrementVariable,
                .getNamed, .getLength, .setNamed, .getElement, .setElement,
                .iteratorNext, .iteratorValue, .iteratorClose,
                .requireObject, .checkThis, .endFinally,
                .call, .callMethod, .callNamed, .applyElements, .return:
                return true
            default:
                return false
            }
        }

        /// Computes weighted native opcode coverage, weighting instructions inside backward-branch
        /// loop ranges 4× vs non-loop instructions 1×.
        static func weightedNativeCoverage(of instructions: [JSInstruction]) -> (
            nativeWeight: Int, totalWeight: Int
        ) {
            var loopRanges: [ClosedRange<Int>] = []
            for insn in instructions {
                for operand in insn.operands where operand.kind == .backJump {
                    let target = insn.start + Int(operand.word)
                    if target <= insn.start {
                        loopRanges.append(target...insn.start)
                    }
                }
            }
            var nativeWeight = 0
            var totalWeight = 0
            for insn in instructions {
                let inLoop = loopRanges.contains { $0.contains(insn.start) }
                let weight = inLoop ? 4 : 1
                totalWeight &+= weight
                if hasNativeFastPath(insn.opcode) {
                    nativeWeight &+= weight
                }
            }
            return (nativeWeight, totalWeight)
        }

        /// Minimum weighted native coverage percentage required to compile a function in `.auto` mode.
        static let autoEligibilityPercent = 60

        private struct DirtySpill {
            enum Source {
                case fp(ARM64FPReg)
                case int32Signed(ARM64Reg)
                case int32Unsigned(ARM64Reg)
            }
            let regOffset: Int
            let source: Source
            let writeTag: Bool
            let promotedFPReg: ARM64FPReg?
        }

        private struct PromotedSpill {
            let regOffset: Int
            let fpReg: ARM64FPReg
        }

        private struct SlowStub {
            let label: ARM64Assembler.Label
            let wordIndex: Int
            var continueWordIndex: Int?
            var continueLabel: ARM64Assembler.Label?
            let dirtySpills: [DirtySpill]
            let promotedSpills: [PromotedSpill]
        }

        private struct ChargeLoopStub {
            let label: ARM64Assembler.Label
            let wordIndex: Int
            let steps: Int
            let targetLabel: ARM64Assembler.Label
            let promotedSpills: [PromotedSpill]
        }

        private struct ClearDstStub {
            let label: ARM64Assembler.Label
            let returnLabel: ARM64Assembler.Label
            let dstOffset: Int
            let liveFPs: [ARM64FPReg]
            let liveGPRs: [ARM64Reg]
        }

        private struct PromotedReg {
            let regOffset: Int
            let fpReg: ARM64FPReg
            let isWritten: Bool
        }

        private struct PromotedConst {
            /// Constant pool byte offset, or `nil` for the synthesized `1.0` constant.
            let constOffset: Int?
            let bits: UInt64
            let fpReg: ARM64FPReg
        }

        private struct PromotedLoop {
            let headerIndex: Int
            let loopIndex: Int
            let headerWord: Int
            let loopWord: Int
            let promotedRegs: [PromotedReg]
            let promotedConsts: [PromotedConst]
            let writableSpills: [PromotedSpill]
        }

        private struct CallSlowStub {
            let label: ARM64Assembler.Label
            let wordIndex: Int
            let nextWord: Int?
            let doneLabel: ARM64Assembler.Label
            let reloadLabel: ARM64Assembler.Label?
            let promotedSpills: [PromotedSpill]
            let helperOffset: Int
        }

        private struct PromotedReloadStub {
            let label: ARM64Assembler.Label
            let doneLabel: ARM64Assembler.Label
        }

        private struct ActivePromotedLoop {
            let loop: PromotedLoop
            let bodyLabel: ARM64Assembler.Label
            let promotedLabels: [Int: ARM64Assembler.Label]
            var exitSpillLabels: [Int: ARM64Assembler.Label] = [:]
            var exitSpillOrder: [Int] = []
            var reloadStubs: [PromotedReloadStub] = []

            func promotedReg(for regOffset: Int) -> ARM64FPReg? {
                for entry in loop.promotedRegs where entry.regOffset == regOffset {
                    return entry.fpReg
                }
                return nil
            }

            func promotedConst(forBits bits: UInt64) -> ARM64FPReg? {
                for entry in loop.promotedConsts where entry.bits == bits {
                    return entry.fpReg
                }
                return nil
            }
        }

        private enum Int32CacheKind: Equatable {
            /// Low 32 bits hold signed Int32 (`Double` materializes via 32-bit `scvtf d, w`).
            case signed
            /// Full 64-bit reg holds zero-extended UInt32 (`Double` via 64-bit `scvtf d, x`).
            case unsigned
        }

        private struct FPCacheSlot {
            var regOffset: Int = -1
            var dirty: Bool = false
            var lastUse: Int = 0
        }

        private struct Int32CacheSlot {
            var regOffset: Int = -1
            var kind: Int32CacheKind = .signed
            /// True when the low 32 bits equal the exact signed Int32 JS number (safe for `switchInteger`).
            var exactInt32: Bool = false
            /// True when this Int32 register is newer than the FP home (promoted `d8..d15` or memory).
            var dirty: Bool = false
            var lastUse: Int = 0
        }

        private struct BlockCache {
            static let fpCount = 8
            static let int32Count = 6

            var fpSlots: [FPCacheSlot] = Array(repeating: FPCacheSlot(), count: fpCount)
            var int32Slots: [Int32CacheSlot] = Array(repeating: Int32CacheSlot(), count: int32Count)
            var knownPlain: UInt64 = 0
            var knownNumber: UInt64 = 0
            var tagInMemoryNumber: UInt64 = 0
            var clock: Int = 0

            static func fpReg(for slot: Int) -> ARM64FPReg { ARM64FPReg.d(16 + slot) }
            static func int32Reg(for slot: Int) -> ARM64Reg { ARM64Reg.x(3 + slot) }

            @inline(__always)
            static func bit(for regOffset: Int) -> UInt64 {
                guard regOffset >= 0, (regOffset & 15) == 0 else { return 0 }
                let idx = regOffset >> 4
                guard idx < 64 else { return 0 }
                return UInt64(1) << idx
            }

            var isEmpty: Bool {
                if knownPlain != 0 || knownNumber != 0 || tagInMemoryNumber != 0 { return false }
                for slot in fpSlots where slot.regOffset >= 0 { return false }
                for slot in int32Slots where slot.regOffset >= 0 { return false }
                return true
            }

            mutating func clearAll() {
                for i in 0..<Self.fpCount {
                    fpSlots[i].regOffset = -1
                    fpSlots[i].dirty = false
                }
                for i in 0..<Self.int32Count {
                    int32Slots[i].regOffset = -1
                    int32Slots[i].dirty = false
                    int32Slots[i].exactInt32 = false
                }
                knownPlain = 0
                knownNumber = 0
                tagInMemoryNumber = 0
            }

            func fpSlotIndex(for regOffset: Int) -> Int? {
                for i in 0..<Self.fpCount where fpSlots[i].regOffset == regOffset { return i }
                return nil
            }

            func int32SlotIndex(for regOffset: Int) -> Int? {
                for i in 0..<Self.int32Count where int32Slots[i].regOffset == regOffset { return i }
                return nil
            }

            func isKnownPlain(_ regOffset: Int) -> Bool {
                let b = Self.bit(for: regOffset)
                return b != 0 && (knownPlain & b) != 0
            }

            func isKnownNumber(_ regOffset: Int) -> Bool {
                let b = Self.bit(for: regOffset)
                return b != 0 && (knownNumber & b) != 0
            }

            func isTagInMemoryNumber(_ regOffset: Int) -> Bool {
                let b = Self.bit(for: regOffset)
                return b != 0 && (tagInMemoryNumber & b) != 0
            }

            mutating func markPlain(_ regOffset: Int) {
                knownPlain |= Self.bit(for: regOffset)
            }

            mutating func markNumber(_ regOffset: Int, tagInMemory: Bool) {
                let b = Self.bit(for: regOffset)
                knownPlain |= b
                knownNumber |= b
                if tagInMemory { tagInMemoryNumber |= b }
            }

            mutating func clearNumberStatus(_ regOffset: Int) {
                let b = Self.bit(for: regOffset)
                knownNumber &= ~b
                tagInMemoryNumber &= ~b
            }

            mutating func discardReg(_ regOffset: Int) {
                if let i = fpSlotIndex(for: regOffset) {
                    fpSlots[i].regOffset = -1
                    fpSlots[i].dirty = false
                }
                if let i = int32SlotIndex(for: regOffset) {
                    int32Slots[i].regOffset = -1
                    int32Slots[i].dirty = false
                    int32Slots[i].exactInt32 = false
                }
            }

            func liveFPs() -> [ARM64FPReg] {
                var out: [ARM64FPReg] = []
                for i in 0..<Self.fpCount where fpSlots[i].regOffset >= 0 {
                    out.append(Self.fpReg(for: i))
                }
                return out
            }

            func liveGPRs() -> [ARM64Reg] {
                var out: [ARM64Reg] = []
                for i in 0..<Self.int32Count where int32Slots[i].regOffset >= 0 {
                    out.append(Self.int32Reg(for: i))
                }
                return out
            }
        }

        private enum BinaryFPKind {
            case add, subtract, multiply, divide
        }

        private enum BinaryBitwiseKind {
            case and, or, xor, leftShift, rightShift, unsignedRightShift
        }

        /// Compiles `code` and emits the resulting ARM64 machine code into `pool` (bypassing
        /// `.auto` eligibility filtering). Returns `nil` on decode or allocation failure.
        static func compile(_ code: JSBytecode, into pool: JSJITCodePool) -> CompiledFunction? {
            switch compile(code, checkEligibility: false, pool: { pool }) {
            case .compiled(let fn): return fn
            case .skipped, .failed: return nil
            }
        }

        /// Compiles `code`, optionally enforcing the `.auto` weighted native coverage threshold
        /// before allocating executable memory from `pool`.
        static func compile(
            _ code: JSBytecode,
            checkEligibility: Bool,
            pool: () -> JSJITCodePool
        ) -> CompileOutcome {
            guard code.wordCount > 0 else { return .failed }

            // Decode every bytecode instruction up front so all jump targets can be validated and
            // assigned labels before emission begins.
            var instructions: [JSInstruction] = []
            instructions.reserveCapacity(code.wordCount / 3 + 1)
            var wordToIndex: [Int: Int] = [:]
            wordToIndex.reserveCapacity(code.wordCount / 3 + 1)

            var cursor = 0
            while cursor < code.wordCount {
                guard let insn = code.instruction(at: cursor) else { return .failed }
                wordToIndex[cursor] = instructions.count
                instructions.append(insn)
                cursor = insn.end
            }
            guard cursor == code.wordCount, !instructions.isEmpty else { return .failed }

            if checkEligibility {
                // Dynamic `with` scopes, direct `eval`, and class-definition boilerplate always
                // execute through runtime helpers; skip in `.auto` to avoid compile + deopt churn.
                if instructions.contains(where: {
                    $0.opcode == .pushWith || $0.opcode == .beginClass
                }) {
                    code.callCount = UInt32.max
                    return .skipped
                }
                if code.entry.isGenerator || code.entry.isAsyncGenerator {
                    // Generators suspend/resume through C/interpreter paths; only compile in `.auto`
                    // if there is a loop body free of yield/suspend opcodes.
                    var hasSuspendFreeLoop = false
                    for idx in instructions.indices where instructions[idx].opcode == .loop {
                        let headerWord = instructions[idx].start + Int(instructions[idx].operands[0].word)
                        if let headerIdx = wordToIndex[headerWord], headerIdx < idx {
                            var suspends = false
                            for k in headerIdx...idx {
                                switch instructions[k].opcode {
                                case .yield, .yieldStar, .yieldAsync, .delegate, .await:
                                    suspends = true
                                default:
                                    break
                                }
                                if suspends { break }
                            }
                            if !suspends {
                                hasSuspendFreeLoop = true
                                break
                            }
                        }
                    }
                    if !hasSuspendFreeLoop {
                        code.callCount = UInt32.max
                        return .skipped
                    }
                }
                if code.entry.isAsync && instructions.contains(where: { $0.opcode == .await }) {
                    // Async functions that suspend on every call or every loop iteration bounce
                    // between JIT and interpreter and deopt. Keep compiling only when at least one
                    // loop has either no `.await` or only conditionally-skipped `.await` (e.g.
                    // periodic yields inside a tight compute loop).
                    var hasHotSyncLoop = false
                    for idx in instructions.indices where instructions[idx].opcode == .loop {
                        let headerWord = instructions[idx].start + Int(instructions[idx].operands[0].word)
                        if let headerIdx = wordToIndex[headerWord], headerIdx < idx {
                            var hasUnconditionalAwait = false
                            for k in headerIdx...idx where instructions[k].opcode == .await {
                                let awaitWord = instructions[k].start
                                var skippedByBranch = false
                                for b in headerIdx..<k {
                                    for operand in instructions[b].operands where operand.kind == .jump {
                                        let target = instructions[b].start + Int(operand.word)
                                        if target > awaitWord && target <= instructions[idx].start {
                                            skippedByBranch = true
                                            break
                                        }
                                    }
                                    if skippedByBranch { break }
                                }
                                if !skippedByBranch {
                                    hasUnconditionalAwait = true
                                    break
                                }
                            }
                            if !hasUnconditionalAwait {
                                hasHotSyncLoop = true
                                break
                            }
                        }
                    }
                    if !hasHotSyncLoop {
                        code.callCount = UInt32.max
                        return .skipped
                    }
                }
                // Explicit resource disposal (`using`) executes through runtime helpers on every
                // iteration; skip when every loop disposes resources.
                if instructions.contains(where: {
                    $0.opcode == .getDisposer || $0.opcode == .dispose
                }) {
                    var hasNonDisposeLoop = false
                    var sawLoop = false
                    for idx in instructions.indices where instructions[idx].opcode == .loop {
                        sawLoop = true
                        let headerWord = instructions[idx].start + Int(instructions[idx].operands[0].word)
                        if let headerIdx = wordToIndex[headerWord], headerIdx < idx {
                            var hasDispose = false
                            for k in headerIdx...idx {
                                if instructions[k].opcode == .getDisposer
                                    || instructions[k].opcode == .dispose
                                {
                                    hasDispose = true
                                    break
                                }
                            }
                            if !hasDispose {
                                hasNonDisposeLoop = true
                                break
                            }
                        }
                    }
                    if !sawLoop || !hasNonDisposeLoop {
                        code.callCount = UInt32.max
                        return .skipped
                    }
                }
                // Loops that unconditionally throw on every iteration always unwind through
                // `performOne` / `recover` and immediately deopt; skip when every loop does so.
                if instructions.contains(where: { $0.opcode == .throw }) {
                    var hasNonThrowLoop = false
                    var sawLoop = false
                    for idx in instructions.indices where instructions[idx].opcode == .loop {
                        sawLoop = true
                        let headerWord = instructions[idx].start + Int(instructions[idx].operands[0].word)
                        if let headerIdx = wordToIndex[headerWord], headerIdx < idx {
                            var hasUnconditionalThrow = false
                            for k in headerIdx...idx where instructions[k].opcode == .throw {
                                let throwWord = instructions[k].start
                                var skippedByBranch = false
                                for b in headerIdx..<k {
                                    for operand in instructions[b].operands where operand.kind == .jump {
                                        let target = instructions[b].start + Int(operand.word)
                                        if target > throwWord && target <= instructions[idx].start {
                                            skippedByBranch = true
                                            break
                                        }
                                    }
                                    if skippedByBranch { break }
                                }
                                if !skippedByBranch {
                                    hasUnconditionalThrow = true
                                    break
                                }
                            }
                            if !hasUnconditionalThrow {
                                hasNonThrowLoop = true
                                break
                            }
                        }
                    }
                    if sawLoop && !hasNonThrowLoop {
                        code.callCount = UInt32.max
                        return .skipped
                    }
                }
                let (nativeWeight, totalWeight) = weightedNativeCoverage(of: instructions)
                if totalWeight == 0 || nativeWeight * 100 < totalWeight * autoEligibilityPercent {
                    code.callCount = UInt32.max
                    return .skipped
                }
            }

            // Verify every direct jump/backJump operand lands on a valid instruction boundary.
            for insn in instructions {
                for operand in insn.operands {
                    if operand.kind == .jump || operand.kind == .backJump {
                        let target = insn.start + Int(operand.word)
                        guard wordToIndex[target] != nil else {
                            code.callCount = UInt32.max
                            return .failed
                        }
                    }
                }
            }

            var emitter = Emitter(
                code: code,
                instructions: instructions,
                wordToIndex: wordToIndex
            )
            let machineWords = emitter.emitAll()
            guard let entry = pool().emit(machineWords) else {
                emitter.offsets.deallocate()
                code.callCount = UInt32.max
                return .failed
            }
            code.jitUsesCalleeSavedFP = !emitter.promotedLoopsByHeader.isEmpty || emitter.hasDirectJSCall
            code.jitIsSmallLeaf = !emitter.hasLoops && !emitter.hasAnyCall && instructions.count <= 24
            return .compiled(
                CompiledFunction(
                    entry: entry,
                    offsets: emitter.offsets,
                    codeBytes: machineWords.count * MemoryLayout<UInt32>.stride
                )
            )
        }

        private struct Emitter {
            let code: JSBytecode
            let instructions: [JSInstruction]
            let wordToIndex: [Int: Int]
            let offsets: UnsafeMutablePointer<UInt32>
            let jitOffsets = JSJITOffsets.shared
            let performOneOffset = MemoryLayout<JSJITRuntime>.offset(of: \.performOne)!
            let copyValueSlowOffset = MemoryLayout<JSJITRuntime>.offset(of: \.copyValueSlow)!
            let chargeLoopOffset = MemoryLayout<JSJITRuntime>.offset(of: \.chargeLoop)!
            let callDirectOffset = MemoryLayout<JSJITRuntime>.offset(of: \.callDirect)!
            let compileIfHotOffset = MemoryLayout<JSJITRuntime>.offset(of: \.compileIfHot)!
            let clearValueOffset = MemoryLayout<JSJITRuntime>.offset(of: \.clearValue)!
            let clearFrameRegistersOffset = MemoryLayout<JSJITRuntime>.offset(of: \.clearFrameRegisters)!
            let newObjectOffset = MemoryLayout<JSJITRuntime>.offset(of: \.newObject)!
            let newArrayOffset = MemoryLayout<JSJITRuntime>.offset(of: \.newArray)!
            let newObjectFromPlanOffset = MemoryLayout<JSJITRuntime>.offset(of: \.newObjectFromPlan)!
            let newFunctionOffset = MemoryLayout<JSJITRuntime>.offset(of: \.newFunction)!
            let pushScopeOffset = MemoryLayout<JSJITRuntime>.offset(of: \.pushScope)!
            let popScopeOffset = MemoryLayout<JSJITRuntime>.offset(of: \.popScope)!
            let copyScopeOffset = MemoryLayout<JSJITRuntime>.offset(of: \.copyScope)!
            let leaveScopesOffset = MemoryLayout<JSJITRuntime>.offset(of: \.leaveScopes)!
            let templateObjectOffset = MemoryLayout<JSJITRuntime>.offset(of: \.templateObject)!
            let appendSubstitutionOffset = MemoryLayout<JSJITRuntime>.offset(of: \.appendSubstitution)!
            let getIteratorOffset = MemoryLayout<JSJITRuntime>.offset(of: \.getIterator)!
            let iteratorCloseOffset = MemoryLayout<JSJITRuntime>.offset(of: \.iteratorClose)!
            let stringLengthOffset = MemoryLayout<JSJITRuntime>.offset(of: \.stringLength)!
            let getArgumentsElementOffset = MemoryLayout<JSJITRuntime>.offset(of: \.getArgumentsElement)!
            let appendSpreadOffset = MemoryLayout<JSJITRuntime>.offset(of: \.appendSpread)!
            let appendElementsOffset = MemoryLayout<JSJITRuntime>.offset(of: \.appendElements)!
            let forInStartOffset = MemoryLayout<JSJITRuntime>.offset(of: \.forInStart)!
            let forInNextOffset = MemoryLayout<JSJITRuntime>.offset(of: \.forInNext)!
            let getNamedSlowOffset = MemoryLayout<JSJITRuntime>.offset(of: \.getNamedSlow)!
            let callSlowOffset = MemoryLayout<JSJITRuntime>.offset(of: \.callSlow)!

            /// Hardware AArch64 `b.cond`/`cbz`/`cbnz` displacement is ±1 MiB (±262,144 instructions).
            /// Functions above 4,000 bytecode words use long branches (`b.cond !cond, skip; b target`)
            /// and periodic slow-stub flushing so no conditional branch can ever exceed ±1 MiB.
            let useLongBranches: Bool
            let hasLoops: Bool
            let hasDirectJSCall: Bool
            let hasAnyCall: Bool
            let hasScopeOpcodes: Bool
            let hasSetStrict: Bool

            var asm: ARM64Assembler
            var insnLabels: [ARM64Assembler.Label] = []
            let epilogueFalse: ARM64Assembler.Label
            let epilogueTrue: ARM64Assembler.Label
            var slowStubs: [SlowStub] = []
            var chargeLoopStubs: [ChargeLoopStub] = []
            var clearDstStubs: [ClearDstStub] = []
            var callSlowStubs: [CallSlowStub] = []
            var lastStubFlushWord = 0

            let blockStarts: Set<Int>
            let promotedLoopsByHeader: [Int: PromotedLoop]
            var blockCache = BlockCache()
            var cachingEnabled = true
            var activeLoop: ActivePromotedLoop? = nil

            // Fixed byte length of `emitPrologue()` (23 ARM64 instructions = 92 bytes), which is
            // always the native offset of bytecode word 0 for direct JIT-to-JIT calls.
            static let prologueByteSize = 92

            // Pinned register aliases.
            static let rState = ARM64Reg.x19
            static let rFrame = ARM64Reg.x20
            static let rRegs = ARM64Reg.x21
            static let rConsts = ARM64Reg.x22
            static let rReadCaches = ARM64Reg.x23
            static let rWords = ARM64Reg.x24
            static let rOutFrame = ARM64Reg.x25
            static let rOutPC = ARM64Reg.x26
            static let rWriteCaches = ARM64Reg.x27
            static let rRuntime = ARM64Reg.x28

            init(
                code: JSBytecode,
                instructions: [JSInstruction],
                wordToIndex: [Int: Int]
            ) {
                self.code = code
                self.instructions = instructions
                self.wordToIndex = wordToIndex
                self.useLongBranches = code.wordCount > 4_000
                var foundLoops = false
                var foundDirectJSCall = false
                var foundAnyCall = false
                var foundScopes = code.environment != nil
                var foundSetStrict = false
                for insn in instructions {
                    switch insn.opcode {
                    case .loop:
                        foundLoops = true
                    case .call, .callMethod, .callNamed, .applyElements, .callWithSpread:
                        foundDirectJSCall = true
                        foundAnyCall = true
                    case .applyElementsTo, .construct, .constructWithSpread,
                        .superCall, .superCallWithSpread:
                        foundAnyCall = true
                    case .pushScope, .pushWith:
                        foundScopes = true
                    case .setStrict:
                        foundSetStrict = true
                    default:
                        break
                    }
                }
                self.hasLoops = foundLoops
                self.hasDirectJSCall = foundDirectJSCall
                self.hasAnyCall = foundAnyCall
                self.hasScopeOpcodes = foundScopes
                self.hasSetStrict = foundSetStrict
                self.offsets = UnsafeMutablePointer<UInt32>.allocate(capacity: code.wordCount)
                self.offsets.initialize(repeating: UInt32.max, count: code.wordCount)
                self.asm = ARM64Assembler(capacity: max(64, instructions.count * 12))
                self.epilogueFalse = self.asm.makeLabel()
                self.epilogueTrue = self.asm.makeLabel()
                self.insnLabels.reserveCapacity(instructions.count)
                for _ in instructions {
                    self.insnLabels.append(self.asm.makeLabel())
                }
                self.blockStarts = Self.computeBlockStarts(code: code, instructions: instructions)
                self.promotedLoopsByHeader = Self.findPromotedLoops(
                    code: code,
                    instructions: instructions,
                    wordToIndex: wordToIndex
                )
            }

            private func label(forWord word: Int) -> ARM64Assembler.Label {
                insnLabels[wordToIndex[word]!]
            }

            /// Resolves a jump/branch/switch target word, routing exits out of an active promoted
            /// loop through per-target spill stubs that write dirty `d8..d15` back to `[x21 + r]`.
            private mutating func targetLabel(forWord targetWord: Int) -> ARM64Assembler.Label {
                guard var active = activeLoop else {
                    return label(forWord: targetWord)
                }
                if let idx = wordToIndex[targetWord],
                    idx >= active.loop.headerIndex && idx <= active.loop.loopIndex
                {
                    return active.promotedLabels[idx]!
                }
                if let existing = active.exitSpillLabels[targetWord] {
                    return existing
                }
                let spill = asm.makeLabel()
                active.exitSpillLabels[targetWord] = spill
                active.exitSpillOrder.append(targetWord)
                activeLoop = active
                return spill
            }

            mutating func emitAll() -> [UInt32] {
                emitPrologue()
                precondition(
                    asm.byteOffset == Self.prologueByteSize,
                    "JIT prologue size changed from \(Self.prologueByteSize) to \(asm.byteOffset)"
                )
                var index = 0
                while index < instructions.count {
                    if let loop = promotedLoopsByHeader[index] {
                        emitPromotedLoop(loop)
                        index = loop.loopIndex + 1
                        maybeFlushLongBranchStubs()
                        continue
                    }

                    let insn = instructions[index]
                    if blockStarts.contains(insn.start) {
                        flushAndInvalidateBlockCache()
                    }
                    asm.bind(insnLabels[index])
                    if blockCache.isEmpty {
                        offsets[insn.start] = UInt32(asm.byteOffset)
                    }
                    let slowStart = slowStubs.count
                    emitInstruction(insn, index: index)
                    if !blockCache.isEmpty && slowStubs.count > slowStart {
                        // A slow stub that calls `performOne` clobbers volatile `d16..d23`/`x3..x8`
                        // and may change types; if the next instruction expects live volatile cache
                        // state, exit via `epilogueTrue` instead of jumping into cached code.
                        for s in slowStart..<slowStubs.count {
                            slowStubs[s].continueWordIndex = nil
                            slowStubs[s].continueLabel = nil
                        }
                    }

                    maybeFlushLongBranchStubs()
                    index += 1
                }
                // Defensive fallthrough guard after the final bytecode instruction.
                flushAndInvalidateBlockCache()
                asm.b(epilogueFalse)
                flushSlowStubs()
                emitEpilogue()
                return asm.finish()
            }

            private mutating func maybeFlushLongBranchStubs() {
                if useLongBranches
                    && (!slowStubs.isEmpty || !chargeLoopStubs.isEmpty || !clearDstStubs.isEmpty
                        || !callSlowStubs.isEmpty)
                    && (asm.wordCount - lastStubFlushWord) > 30_000
                {
                    let skip = asm.makeLabel()
                    asm.b(skip)
                    flushSlowStubs()
                    asm.bind(skip)
                    lastStubFlushWord = asm.wordCount
                }
            }

            private mutating func addPromotedReloadStub(doneLabel: ARM64Assembler.Label)
                -> ARM64Assembler.Label
            {
                let label = asm.makeLabel()
                activeLoop!.reloadStubs.append(PromotedReloadStub(label: label, doneLabel: doneLabel))
                return label
            }

            private mutating func emitLoadPromotedRegisters(_ loop: PromotedLoop) {
                for reg in loop.promotedRegs {
                    loadFP(reg.fpReg, base: Self.rRegs, offset: reg.regOffset)
                }
                for c in loop.promotedConsts {
                    if let constOffset = c.constOffset {
                        loadFP(c.fpReg, base: Self.rConsts, offset: constOffset)
                    } else {
                        asm.movz(.x9, 0x3FF0, shift: 48)
                        asm.fmov(c.fpReg, .x9)
                    }
                }
            }

            private mutating func emitPromotedLoop(_ loop: PromotedLoop) {
                flushAndInvalidateBlockCache()

                let unpromotedHeaderLabel = asm.makeLabel()
                let bodyLabel = asm.makeLabel()

                // Entry guard & load stub: recorded at `insnLabels[headerIndex]` and `offsets[headerWord]`
                // so normal entry, OSR entry, and unpromoted back-edges all type-check before loading.
                asm.bind(insnLabels[loop.headerIndex])
                offsets[loop.headerWord] = UInt32(asm.byteOffset)

                for reg in loop.promotedRegs {
                    load8(.x9, base: Self.rRegs, offset: reg.regOffset + tagOffset)
                    asm.cmp(.x9, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                    emitBranch(.ne, to: unpromotedHeaderLabel)
                }
                emitLoadPromotedRegisters(loop)

                // Promoted loop body (`.loop` back-edge jumps straight here, skipping the entry guard).
                var promotedLabels: [Int: ARM64Assembler.Label] = [:]
                promotedLabels.reserveCapacity(loop.loopIndex - loop.headerIndex + 1)
                promotedLabels[loop.headerIndex] = bodyLabel
                for i in (loop.headerIndex + 1)...loop.loopIndex {
                    promotedLabels[i] = asm.makeLabel()
                }
                activeLoop = ActivePromotedLoop(
                    loop: loop,
                    bodyLabel: bodyLabel,
                    promotedLabels: promotedLabels
                )
                cachingEnabled = true
                blockCache.clearAll()

                for i in loop.headerIndex...loop.loopIndex {
                    let insn = instructions[i]
                    if i == loop.headerIndex {
                        asm.bind(bodyLabel)
                    } else {
                        if blockStarts.contains(insn.start) {
                            flushAndInvalidateBlockCache()
                        }
                        asm.bind(promotedLabels[i]!)
                    }
                    emitInstruction(insn, index: i)
                }
                blockCache.clearAll()

                // Emit per-exit spill stubs and post-call reload stubs for this promoted loop.
                if let active = activeLoop {
                    for targetWord in active.exitSpillOrder {
                        let spillLabel = active.exitSpillLabels[targetWord]!
                        asm.bind(spillLabel)
                        emitSpillPromotedRegisters(loop.writableSpills)
                        asm.b(label(forWord: targetWord))
                    }
                    for reload in active.reloadStubs {
                        asm.bind(reload.label)
                        emitLoadPromotedRegisters(loop)
                        asm.b(reload.doneLabel)
                    }
                }
                activeLoop = nil

                // Unpromoted fallback copy: every instruction has a valid `offsets[w]` and empty
                // volatile cache, so promoted slow stubs can resume here safely after `performOne`.
                cachingEnabled = false
                blockCache.clearAll()
                for i in loop.headerIndex...loop.loopIndex {
                    let insn = instructions[i]
                    if i == loop.headerIndex {
                        asm.bind(unpromotedHeaderLabel)
                    } else {
                        asm.bind(insnLabels[i])
                        offsets[insn.start] = UInt32(asm.byteOffset)
                    }
                    emitInstruction(insn, index: i)
                }
                cachingEnabled = true
                blockCache.clearAll()
            }

            // MARK: - Prologue & Epilogue

            private mutating func emitPrologue() {
                // 160-byte 16-byte-aligned stack frame saving fp/lr + x19..x28 + d8..d15.
                // Uniform across all compiled functions so direct JIT-to-JIT calls share one frame.
                asm.stp(.fp, .lr, base: .sp, offset: -160, mode: .preIndex)
                asm.mov(.fp, .sp)
                asm.stp(.x19, .x20, base: .sp, offset: 16)
                asm.stp(.x21, .x22, base: .sp, offset: 32)
                asm.stp(.x23, .x24, base: .sp, offset: 48)
                asm.stp(.x25, .x26, base: .sp, offset: 64)
                asm.stp(.x27, .x28, base: .sp, offset: 80)
                asm.stp(.d8, .d9, base: .sp, offset: 96)
                asm.stp(.d10, .d11, base: .sp, offset: 112)
                asm.stp(.d12, .d13, base: .sp, offset: 128)
                asm.stp(.d14, .d15, base: .sp, offset: 144)

                asm.mov(Self.rState, .x0)
                asm.mov(Self.rFrame, .x1)
                asm.mov(Self.rOutFrame, .x3)
                asm.mov(Self.rOutPC, .x4)
                asm.mov(Self.rRuntime, .x5)

                asm.ldr(Self.rRegs, base: Self.rFrame, offset: jitOffsets.frame.registers)
                asm.ldr(.x9, base: Self.rFrame, offset: jitOffsets.frame.code)
                asm.ldr(Self.rConsts, base: .x9, offset: jitOffsets.bytecode.constants)
                asm.ldr(Self.rReadCaches, base: .x9, offset: jitOffsets.bytecode.readCaches)
                asm.ldr(Self.rWords, base: .x9, offset: jitOffsets.bytecode.words)
                asm.ldr(Self.rWriteCaches, base: .x9, offset: jitOffsets.bytecode.writeCaches)

                // Jump directly to entry or mid-function resume/OSR native address in x2.
                asm.br(.x2)
            }

            private mutating func emitEpilogue() {
                let common = asm.makeLabel()
                asm.bind(epilogueFalse)
                asm.movz(.x0, 0, width: .w32)
                asm.b(common)

                asm.bind(epilogueTrue)
                asm.movz(.x0, 1, width: .w32)

                asm.bind(common)
                asm.ldp(.d14, .d15, base: .sp, offset: 144)
                asm.ldp(.d12, .d13, base: .sp, offset: 128)
                asm.ldp(.d10, .d11, base: .sp, offset: 112)
                asm.ldp(.d8, .d9, base: .sp, offset: 96)
                asm.ldp(.x27, .x28, base: .sp, offset: 80)
                asm.ldp(.x25, .x26, base: .sp, offset: 64)
                asm.ldp(.x23, .x24, base: .sp, offset: 48)
                asm.ldp(.x21, .x22, base: .sp, offset: 32)
                asm.ldp(.x19, .x20, base: .sp, offset: 16)
                asm.ldp(.fp, .lr, base: .sp, offset: 160, mode: .postIndex)
                asm.ret()
            }

            // MARK: - Basic-Block & Promoted Loop Analysis

            private static func computeBlockStarts(
                code: JSBytecode,
                instructions: [JSInstruction]
            ) -> Set<Int> {
                var starts: Set<Int> = [0]
                for insn in instructions {
                    for operand in insn.operands {
                        if operand.kind == .jump || operand.kind == .backJump {
                            starts.insert(insn.start + Int(operand.word))
                        }
                    }
                    if insn.opcode == .switchInteger {
                        let tableOffset = Int(insn.operands[1].word)
                        if tableOffset >= 0 && tableOffset + 3 <= code.jumpTables.count {
                            let table = code.jumpTables.start + tableOffset
                            let entryCount = Int(table[1])
                            if entryCount >= 0 && tableOffset + 3 + entryCount <= code.jumpTables.count {
                                starts.insert(insn.start + Int(table[2]))
                                for idx in 0..<entryCount {
                                    starts.insert(insn.start + Int(table[3 + idx]))
                                }
                            }
                        }
                    } else if insn.opcode == .switchNumber {
                        let tableOffset = Int(insn.operands[1].word)
                        if tableOffset >= 0 && tableOffset + 2 <= code.jumpTables.count {
                            let table = code.jumpTables.start + tableOffset
                            let entryCount = Int(table[0])
                            if entryCount >= 0 && tableOffset + 2 + entryCount * 3 <= code.jumpTables.count {
                                starts.insert(insn.start + Int(table[1]))
                                for idx in 0..<entryCount {
                                    starts.insert(insn.start + Int(table[2 + idx * 3 + 2]))
                                }
                            }
                        }
                    }
                }
                for h in 0..<code.handlers.count {
                    starts.insert(Int(code.handlers.start[h].target))
                }
                return starts
            }

            private static func isPromotedLoopSafeOpcode(_ opcode: JSOpcode) -> Bool {
                switch opcode {
                case .loadUndefined, .loadNull, .loadTrue, .loadFalse, .loadConstant, .move,
                    .add, .addNumber, .subtract, .subtractNumber, .multiply, .multiplyNumber,
                    .divide, .divideNumber, .remainder, .remainderNumber, .power,
                    .negate, .toNumber, .toNumeric,
                    .increment, .decrement, .postIncrement, .postDecrement, .not,
                    .bitwiseAnd, .bitwiseAndNumber, .bitwiseOr, .bitwiseOrNumber,
                    .bitwiseXor, .bitwiseXorNumber,
                    .leftShift, .leftShiftNumber, .rightShift, .rightShiftNumber,
                    .unsignedRightShift, .unsignedRightShiftNumber, .bitwiseNot,
                    .less, .greater, .lessOrEqual, .greaterOrEqual, .strictlyEqual, .strictlyNotEqual,
                    .jump, .jumpIfTrue, .jumpIfFalse, .jumpIfNullish, .jumpIfNotNullish,
                    .jumpIfNotUndefined,
                    .jumpIfLess, .jumpIfNotLess, .jumpIfGreater, .jumpIfNotGreater,
                    .jumpIfLessOrEqual, .jumpIfNotLessOrEqual,
                    .jumpIfGreaterOrEqual, .jumpIfNotGreaterOrEqual,
                    .jumpIfStrictlyEqual, .jumpIfStrictlyNotEqual,
                    .jumpIfLessNumber, .jumpIfNotLessNumber, .jumpIfGreaterNumber, .jumpIfNotGreaterNumber,
                    .jumpIfLessOrEqualNumber, .jumpIfNotLessOrEqualNumber,
                    .jumpIfGreaterOrEqualNumber, .jumpIfNotGreaterOrEqualNumber,
                    .jumpIfStrictlyEqualNumber, .jumpIfStrictlyNotEqualNumber,
                    .switchInteger, .loop, .return,
                    .getVariable, .setVariable, .getCallVariable,
                    .getNamed, .getLength, .setNamed, .getElement, .setElement,
                    .iteratorNext,
                    .call, .callMethod, .callNamed, .applyElements:
                    return true
                default:
                    return false
                }
            }

            private static func constantNumberBits(
                of constOffset: Int,
                in code: JSBytecode,
                stride: Int
            ) -> UInt64? {
                guard constOffset >= 0, constOffset % stride == 0 else { return nil }
                let idx = constOffset / stride
                guard idx < code.constantCount else { return nil }
                let words = (code.constants + idx).words.pointee
                guard words.tag == JSValueWords.numberTag else { return nil }
                return words.payload.bitPattern
            }

            private static func findPromotedLoops(
                code: JSBytecode,
                instructions: [JSInstruction],
                wordToIndex: [Int: Int]
            ) -> [Int: PromotedLoop] {
                let stride = JSJITOffsets.shared.valueWords.stride
                var result: [Int: PromotedLoop] = [:]
                var claimedIndices: Set<Int> = []

                // Collect all jump/switch targets per instruction for external-entry checking.
                var jumpTargetsByInsn: [[Int]] = Array(repeating: [], count: instructions.count)
                for (idx, insn) in instructions.enumerated() {
                    var targets: [Int] = []
                    for op in insn.operands where op.kind == .jump || op.kind == .backJump {
                        targets.append(insn.start + Int(op.word))
                    }
                    if insn.opcode == .switchInteger {
                        let tableOffset = Int(insn.operands[1].word)
                        if tableOffset >= 0 && tableOffset + 3 <= code.jumpTables.count {
                            let table = code.jumpTables.start + tableOffset
                            let count = Int(table[1])
                            if count >= 0 && tableOffset + 3 + count <= code.jumpTables.count {
                                targets.append(insn.start + Int(table[2]))
                                for i in 0..<count { targets.append(insn.start + Int(table[3 + i])) }
                            }
                        }
                    } else if insn.opcode == .switchNumber {
                        let tableOffset = Int(insn.operands[1].word)
                        if tableOffset >= 0 && tableOffset + 2 <= code.jumpTables.count {
                            let table = code.jumpTables.start + tableOffset
                            let count = Int(table[0])
                            if count >= 0 && tableOffset + 2 + count * 3 <= code.jumpTables.count {
                                targets.append(insn.start + Int(table[1]))
                                for i in 0..<count { targets.append(insn.start + Int(table[2 + i * 3 + 2])) }
                            }
                        }
                    }
                    jumpTargetsByInsn[idx] = targets
                }

                for loopIndex in instructions.indices {
                    let loopInsn = instructions[loopIndex]
                    guard loopInsn.opcode == .loop else { continue }
                    let headerWord = loopInsn.start + Int(loopInsn.operands[0].word)
                    guard let headerIndex = wordToIndex[headerWord],
                        headerIndex < loopIndex,
                        loopIndex - headerIndex <= 256  // Cap duplicated code size for very large loops.
                    else { continue }
                    let loopWord = loopInsn.start

                    // Innermost, non-overlapping, and all opcodes whitelisted.
                    var valid = true
                    for i in headerIndex...loopIndex {
                        if claimedIndices.contains(i) {
                            valid = false
                            break
                        }
                        let op = instructions[i].opcode
                        if i < loopIndex && op == .loop {
                            valid = false
                            break
                        }
                        if !isPromotedLoopSafeOpcode(op) {
                            valid = false
                            break
                        }
                    }
                    guard valid else { continue }

                    // No mid-body exception handlers (outer try/finally spanning the entire loop is fine).
                    for h in 0..<code.handlers.count {
                        let handler = code.handlers.start[h]
                        let target = Int(handler.target)
                        let hStart = Int(handler.start)
                        if (target >= headerWord && target <= loopWord)
                            || (hStart > headerWord && hStart <= loopWord)
                        {
                            valid = false
                            break
                        }
                    }
                    guard valid else { continue }

                    // No external jump/switch may land strictly inside `(headerWord ... loopWord]`.
                    outerCheck: for idx in instructions.indices {
                        if idx >= headerIndex && idx <= loopIndex { continue }
                        for t in jumpTargetsByInsn[idx] {
                            if t > headerWord && t <= loopWord {
                                valid = false
                                break outerCheck
                            }
                        }
                    }
                    guard valid else { continue }

                    // Score candidate virtual registers and numeric constants inside the loop.
                    var reads: [Int: Int] = [:]
                    var writes: [Int: Int] = [:]
                    var disqualified: Set<Int> = []
                    var constCounts: [UInt64: (count: Int, offset: Int?)] = [:]
                    var minCallWindow = Int.max

                    func recordRead(_ r: Int) {
                        if r < 0 || (r & 15) != 0 {
                            disqualified.insert(r)
                            return
                        }
                        reads[r, default: 0] += 1
                    }
                    func recordWrite(_ r: Int, numeric: Bool) {
                        if r < 0 || (r & 15) != 0 || !numeric {
                            disqualified.insert(r)
                            return
                        }
                        writes[r, default: 0] += 1
                    }
                    func recordConst(offset: Int?, bits: UInt64) {
                        if var existing = constCounts[bits] {
                            existing.count += 1
                            if existing.offset == nil && offset != nil { existing.offset = offset }
                            constCounts[bits] = existing
                        } else {
                            constCounts[bits] = (1, offset)
                        }
                    }

                    let oneBits: UInt64 = (1.0 as Double).bitPattern

                    for i in headerIndex...loopIndex {
                        let insn = instructions[i]
                        switch insn.opcode {
                        case .loadUndefined, .loadNull, .loadTrue, .loadFalse:
                            recordWrite(Int(insn.operands[0].word), numeric: false)
                        case .loadConstant:
                            let dst = Int(insn.operands[0].word)
                            let cOff = Int(insn.operands[1].word)
                            if let bits = constantNumberBits(of: cOff, in: code, stride: stride) {
                                recordWrite(dst, numeric: true)
                                recordConst(offset: cOff, bits: bits)
                            } else {
                                recordWrite(dst, numeric: false)
                            }
                        case .move:
                            recordWrite(Int(insn.operands[0].word), numeric: true)
                            recordRead(Int(insn.operands[1].word))
                        case .add, .subtract, .multiply, .divide, .remainder, .power,
                            .bitwiseAnd, .bitwiseOr, .bitwiseXor,
                            .leftShift, .rightShift, .unsignedRightShift:
                            recordWrite(Int(insn.operands[0].word), numeric: true)
                            recordRead(Int(insn.operands[1].word))
                            recordRead(Int(insn.operands[2].word))
                        case .addNumber, .subtractNumber, .multiplyNumber, .divideNumber:
                            recordWrite(Int(insn.operands[0].word), numeric: true)
                            recordRead(Int(insn.operands[1].word))
                            let cOff = Int(insn.operands[2].word)
                            if let bits = constantNumberBits(of: cOff, in: code, stride: stride) {
                                recordConst(offset: cOff, bits: bits)
                            }
                        case .remainderNumber, .bitwiseAndNumber, .bitwiseOrNumber, .bitwiseXorNumber,
                            .leftShiftNumber, .rightShiftNumber, .unsignedRightShiftNumber:
                            recordWrite(Int(insn.operands[0].word), numeric: true)
                            recordRead(Int(insn.operands[1].word))
                        case .negate, .toNumber, .toNumeric, .bitwiseNot:
                            recordWrite(Int(insn.operands[0].word), numeric: true)
                            recordRead(Int(insn.operands[1].word))
                        case .increment, .decrement:
                            let r = Int(insn.operands[0].word)
                            recordRead(r)
                            recordWrite(r, numeric: true)
                            recordConst(offset: nil, bits: oneBits)
                        case .postIncrement, .postDecrement:
                            let dst = Int(insn.operands[0].word)
                            let target = Int(insn.operands[1].word)
                            recordRead(target)
                            recordWrite(target, numeric: true)
                            recordWrite(dst, numeric: true)
                            recordConst(offset: nil, bits: oneBits)
                        case .not:
                            recordWrite(Int(insn.operands[0].word), numeric: false)
                            recordRead(Int(insn.operands[1].word))
                        case .less, .greater, .lessOrEqual, .greaterOrEqual,
                            .strictlyEqual, .strictlyNotEqual:
                            recordWrite(Int(insn.operands[0].word), numeric: false)
                            recordRead(Int(insn.operands[1].word))
                            recordRead(Int(insn.operands[2].word))
                        case .jumpIfTrue, .jumpIfFalse, .jumpIfNullish, .jumpIfNotNullish,
                            .jumpIfNotUndefined, .switchInteger, .return:
                            recordRead(Int(insn.operands[0].word))
                        case .jumpIfLess, .jumpIfNotLess, .jumpIfGreater, .jumpIfNotGreater,
                            .jumpIfLessOrEqual, .jumpIfNotLessOrEqual,
                            .jumpIfGreaterOrEqual, .jumpIfNotGreaterOrEqual,
                            .jumpIfStrictlyEqual, .jumpIfStrictlyNotEqual:
                            recordRead(Int(insn.operands[0].word))
                            recordRead(Int(insn.operands[1].word))
                        case .jumpIfLessNumber, .jumpIfNotLessNumber,
                            .jumpIfGreaterNumber, .jumpIfNotGreaterNumber,
                            .jumpIfLessOrEqualNumber, .jumpIfNotLessOrEqualNumber,
                            .jumpIfGreaterOrEqualNumber, .jumpIfNotGreaterOrEqualNumber,
                            .jumpIfStrictlyEqualNumber, .jumpIfStrictlyNotEqualNumber:
                            let lhs = Int(insn.operands[0].word)
                            let cOff = Int(insn.operands[1].word)
                            if let bits = constantNumberBits(of: cOff, in: code, stride: stride) {
                                recordRead(lhs)
                                recordConst(offset: cOff, bits: bits)
                            } else {
                                disqualified.insert(lhs)
                            }
                        case .getVariable:
                            disqualified.insert(Int(insn.operands[0].word))
                        case .getCallVariable:
                            disqualified.insert(Int(insn.operands[0].word))
                            disqualified.insert(Int(insn.operands[1].word))
                        case .setVariable:
                            recordRead(Int(insn.operands[1].word))
                        case .getNamed, .getLength:
                            recordWrite(Int(insn.operands[0].word), numeric: false)
                            disqualified.insert(Int(insn.operands[1].word))
                        case .setNamed:
                            disqualified.insert(Int(insn.operands[0].word))
                            recordRead(Int(insn.operands[2].word))
                        case .getElement:
                            recordWrite(Int(insn.operands[0].word), numeric: false)
                            disqualified.insert(Int(insn.operands[1].word))
                            recordRead(Int(insn.operands[2].word))
                        case .setElement:
                            disqualified.insert(Int(insn.operands[0].word))
                            recordRead(Int(insn.operands[1].word))
                            recordRead(Int(insn.operands[2].word))
                        case .iteratorNext:
                            disqualified.insert(Int(insn.operands[0].word))
                            let pair = Int(insn.operands[1].word)
                            disqualified.insert(pair)
                            disqualified.insert(pair + stride)
                        case .call, .callMethod, .callNamed, .applyElements:
                            disqualified.insert(Int(insn.operands[0].word))
                            let w = Int(insn.operands[1].word)
                            if w < minCallWindow { minCallWindow = w }
                        case .jump, .loop:
                            break
                        default:
                            break
                        }
                    }

                    let allRegs = Set(reads.keys).union(writes.keys)
                        .subtracting(disqualified)
                        .filter { $0 < minCallWindow }
                    var scored: [(reg: Int, score: Int, written: Bool)] = []
                    for r in allRegs {
                        let rd = reads[r, default: 0]
                        let wr = writes[r, default: 0]
                        guard rd + wr >= 2 || wr >= 1 else { continue }
                        let score = rd + wr * 2 + (rd > 0 && wr > 0 ? 4 : 0)
                        scored.append((r, score, wr > 0))
                    }
                    guard !scored.isEmpty else { continue }
                    scored.sort { a, b in
                        a.score != b.score ? a.score > b.score : a.reg < b.reg
                    }
                    let chosenRegs = Array(scored.prefix(6))
                    var promotedRegs: [PromotedReg] = []
                    var writableSpills: [PromotedSpill] = []
                    for (idx, item) in chosenRegs.enumerated() {
                        let fp = ARM64FPReg.d(8 + idx)
                        promotedRegs.append(
                            PromotedReg(regOffset: item.reg, fpReg: fp, isWritten: item.written)
                        )
                        if item.written {
                            writableSpills.append(PromotedSpill(regOffset: item.reg, fpReg: fp))
                        }
                    }

                    let constBudget = min(2, 8 - promotedRegs.count)
                    var promotedConsts: [PromotedConst] = []
                    if constBudget > 0 {
                        let sortedConsts = constCounts.sorted { a, b in
                            a.value.count != b.value.count ? a.value.count > b.value.count : a.key < b.key
                        }
                        for (idx, entry) in sortedConsts.prefix(constBudget).enumerated() {
                            let fp = ARM64FPReg.d(8 + promotedRegs.count + idx)
                            promotedConsts.append(
                                PromotedConst(constOffset: entry.value.offset, bits: entry.key, fpReg: fp)
                            )
                        }
                    }

                    for i in headerIndex...loopIndex { claimedIndices.insert(i) }
                    result[headerIndex] = PromotedLoop(
                        headerIndex: headerIndex,
                        loopIndex: loopIndex,
                        headerWord: headerWord,
                        loopWord: loopWord,
                        promotedRegs: promotedRegs,
                        promotedConsts: promotedConsts,
                        writableSpills: writableSpills
                    )
                }
                return result
            }

            /// Returns true if `regOffset` is read by a subsequent instruction in the same straight-line
            /// basic block before being overwritten or hitting a cache barrier.
            private func isReadLaterInBlock(_ regOffset: Int, after insnIndex: Int) -> Bool {
                guard cachingEnabled else { return false }
                var k = insnIndex + 1
                while k < instructions.count {
                    let insn = instructions[k]
                    if blockStarts.contains(insn.start) { return false }
                    switch insn.opcode {
                    case .add, .subtract, .multiply, .divide, .remainder, .power,
                        .bitwiseAnd, .bitwiseOr, .bitwiseXor,
                        .leftShift, .rightShift, .unsignedRightShift,
                        .less, .greater, .lessOrEqual, .greaterOrEqual,
                        .strictlyEqual, .strictlyNotEqual:
                        if Int(insn.operands[1].word) == regOffset || Int(insn.operands[2].word) == regOffset
                        {
                            return true
                        }
                        if Int(insn.operands[0].word) == regOffset { return false }
                    case .addNumber, .subtractNumber, .multiplyNumber, .divideNumber, .remainderNumber,
                        .bitwiseAndNumber, .bitwiseOrNumber, .bitwiseXorNumber,
                        .leftShiftNumber, .rightShiftNumber, .unsignedRightShiftNumber,
                        .negate, .toNumber, .toNumeric, .bitwiseNot, .not, .move:
                        if Int(insn.operands[1].word) == regOffset { return true }
                        if Int(insn.operands[0].word) == regOffset { return false }
                    case .increment, .decrement:
                        if Int(insn.operands[0].word) == regOffset { return true }
                    case .postIncrement, .postDecrement:
                        if Int(insn.operands[1].word) == regOffset { return true }
                        if Int(insn.operands[0].word) == regOffset { return false }
                    case .loadUndefined, .loadNull, .loadTrue, .loadFalse, .loadConstant:
                        if Int(insn.operands[0].word) == regOffset { return false }
                    case .jumpIfTrue, .jumpIfFalse, .jumpIfNullish, .jumpIfNotNullish,
                        .jumpIfNotUndefined, .switchInteger, .return:
                        return Int(insn.operands[0].word) == regOffset
                    case .jumpIfLess, .jumpIfNotLess, .jumpIfGreater, .jumpIfNotGreater,
                        .jumpIfLessOrEqual, .jumpIfNotLessOrEqual,
                        .jumpIfGreaterOrEqual, .jumpIfNotGreaterOrEqual,
                        .jumpIfStrictlyEqual, .jumpIfStrictlyNotEqual:
                        if Int(insn.operands[0].word) == regOffset || Int(insn.operands[1].word) == regOffset
                        {
                            return true
                        }
                    case .jumpIfLessNumber, .jumpIfNotLessNumber,
                        .jumpIfGreaterNumber, .jumpIfNotGreaterNumber,
                        .jumpIfLessOrEqualNumber, .jumpIfNotLessOrEqualNumber,
                        .jumpIfGreaterOrEqualNumber, .jumpIfNotGreaterOrEqualNumber,
                        .jumpIfStrictlyEqualNumber, .jumpIfStrictlyNotEqualNumber:
                        if Int(insn.operands[0].word) == regOffset { return true }
                    default:
                        return false
                    }
                    k += 1
                }
                return false
            }

            // MARK: - BlockCache & Promoted Register Helpers

            private func promotedFPReg(for regOffset: Int) -> ARM64FPReg? {
                activeLoop?.promotedReg(for: regOffset)
            }

            private func promotedConstFPReg(forBits bits: UInt64) -> ARM64FPReg? {
                activeLoop?.promotedConst(forBits: bits)
            }

            private func isKnownPlain(_ regOffset: Int) -> Bool {
                promotedFPReg(for: regOffset) != nil || blockCache.isKnownPlain(regOffset)
            }

            private func isKnownNumber(_ regOffset: Int) -> Bool {
                promotedFPReg(for: regOffset) != nil || blockCache.isKnownNumber(regOffset)
            }

            private func captureDirtySpills() -> [DirtySpill] {
                var spills: [DirtySpill] = []
                for i in 0..<BlockCache.int32Count {
                    let slot = blockCache.int32Slots[i]
                    if slot.regOffset >= 0 && slot.dirty {
                        let pReg = promotedFPReg(for: slot.regOffset)
                        let src: DirtySpill.Source =
                            slot.kind == .signed
                            ? .int32Signed(BlockCache.int32Reg(for: i))
                            : .int32Unsigned(BlockCache.int32Reg(for: i))
                        spills.append(
                            DirtySpill(
                                regOffset: slot.regOffset,
                                source: src,
                                writeTag: !blockCache.isTagInMemoryNumber(slot.regOffset),
                                promotedFPReg: pReg
                            )
                        )
                    }
                }
                for i in 0..<BlockCache.fpCount {
                    let slot = blockCache.fpSlots[i]
                    if slot.regOffset >= 0 && slot.dirty {
                        spills.append(
                            DirtySpill(
                                regOffset: slot.regOffset,
                                source: .fp(BlockCache.fpReg(for: i)),
                                writeTag: !blockCache.isTagInMemoryNumber(slot.regOffset),
                                promotedFPReg: nil
                            )
                        )
                    }
                }
                return spills
            }

            private mutating func emitSpillPromotedRegisters(_ spills: [PromotedSpill]) {
                for p in spills {
                    storeFP(p.fpReg, base: Self.rRegs, offset: p.regOffset)
                }
            }

            /// Flushes all dirty entries in `blockCache` to their home locations (promoted `d8..d15`
            /// or `[x21 + r]`), keeping clean entries live in `blockCache`.
            private mutating func flushDirtyBlockCache() {
                for i in 0..<BlockCache.int32Count
                where blockCache.int32Slots[i].regOffset >= 0
                    && blockCache.int32Slots[i].dirty
                {
                    let regOffset = blockCache.int32Slots[i].regOffset
                    let kind = blockCache.int32Slots[i].kind
                    let xReg = BlockCache.int32Reg(for: i)
                    let width: ARM64Width = kind == .signed ? .w32 : .x64
                    if let pReg = promotedFPReg(for: regOffset) {
                        asm.scvtf(pReg, xReg, width: width)
                    } else {
                        asm.scvtf(.d0, xReg, width: width)
                        storeNumber(
                            .d0,
                            base: Self.rRegs,
                            offset: regOffset,
                            writeTag: !blockCache.isTagInMemoryNumber(regOffset)
                        )
                        blockCache.markNumber(regOffset, tagInMemory: true)
                    }
                    blockCache.int32Slots[i].dirty = false
                }
                for i in 0..<BlockCache.fpCount
                where blockCache.fpSlots[i].regOffset >= 0
                    && blockCache.fpSlots[i].dirty
                {
                    let regOffset = blockCache.fpSlots[i].regOffset
                    let dReg = BlockCache.fpReg(for: i)
                    storeNumber(
                        dReg,
                        base: Self.rRegs,
                        offset: regOffset,
                        writeTag: !blockCache.isTagInMemoryNumber(regOffset)
                    )
                    blockCache.markNumber(regOffset, tagInMemory: true)
                    blockCache.fpSlots[i].dirty = false
                }
            }

            /// Flushes all dirty entries and clears the entire volatile `blockCache`.
            private mutating func flushAndInvalidateBlockCache() {
                flushDirtyBlockCache()
                blockCache.clearAll()
            }

            /// Allocates (or reuses) a volatile FP cache slot (`d16..d23`) for `regOffset`, spilling
            /// the LRU victim if full while never evicting `pin1` or `pin2`.
            private mutating func allocFPSlot(
                for regOffset: Int,
                pin1: ARM64FPReg? = nil,
                pin2: ARM64FPReg? = nil
            ) -> Int {
                if let existing = blockCache.fpSlotIndex(for: regOffset) {
                    blockCache.clock += 1
                    blockCache.fpSlots[existing].lastUse = blockCache.clock
                    return existing
                }
                for i in 0..<BlockCache.fpCount where blockCache.fpSlots[i].regOffset < 0 {
                    blockCache.clock += 1
                    blockCache.fpSlots[i] = FPCacheSlot(
                        regOffset: regOffset,
                        dirty: false,
                        lastUse: blockCache.clock
                    )
                    return i
                }
                var victim = -1
                var bestAge = Int.max
                for i in 0..<BlockCache.fpCount {
                    let fp = BlockCache.fpReg(for: i)
                    if fp == pin1 || fp == pin2 { continue }
                    if blockCache.fpSlots[i].lastUse < bestAge {
                        bestAge = blockCache.fpSlots[i].lastUse
                        victim = i
                    }
                }
                if blockCache.fpSlots[victim].dirty {
                    let oldReg = blockCache.fpSlots[victim].regOffset
                    storeNumber(
                        BlockCache.fpReg(for: victim),
                        base: Self.rRegs,
                        offset: oldReg,
                        writeTag: !blockCache.isTagInMemoryNumber(oldReg)
                    )
                    blockCache.markNumber(oldReg, tagInMemory: true)
                }
                blockCache.clock += 1
                blockCache.fpSlots[victim] = FPCacheSlot(
                    regOffset: regOffset,
                    dirty: false,
                    lastUse: blockCache.clock
                )
                return victim
            }

            /// Allocates (or reuses) a volatile Int32 cache slot (`x3..x8`) for `regOffset`, flushing
            /// the LRU victim if full while never evicting `pin1` or `pin2`.
            private mutating func allocInt32Slot(
                for regOffset: Int,
                pin1: ARM64Reg? = nil,
                pin2: ARM64Reg? = nil
            ) -> Int {
                if let existing = blockCache.int32SlotIndex(for: regOffset) {
                    blockCache.clock += 1
                    blockCache.int32Slots[existing].lastUse = blockCache.clock
                    return existing
                }
                for i in 0..<BlockCache.int32Count where blockCache.int32Slots[i].regOffset < 0 {
                    blockCache.clock += 1
                    blockCache.int32Slots[i] = Int32CacheSlot(
                        regOffset: regOffset,
                        kind: .signed,
                        exactInt32: false,
                        dirty: false,
                        lastUse: blockCache.clock
                    )
                    return i
                }
                var victim = -1
                var bestAge = Int.max
                for i in 0..<BlockCache.int32Count {
                    let reg = BlockCache.int32Reg(for: i)
                    if reg == pin1 || reg == pin2 { continue }
                    if blockCache.int32Slots[i].lastUse < bestAge {
                        bestAge = blockCache.int32Slots[i].lastUse
                        victim = i
                    }
                }
                if blockCache.int32Slots[victim].dirty {
                    let oldReg = blockCache.int32Slots[victim].regOffset
                    let width: ARM64Width = blockCache.int32Slots[victim].kind == .signed ? .w32 : .x64
                    let xReg = BlockCache.int32Reg(for: victim)
                    if let pReg = promotedFPReg(for: oldReg) {
                        asm.scvtf(pReg, xReg, width: width)
                    } else {
                        asm.scvtf(.d0, xReg, width: width)
                        storeNumber(
                            .d0,
                            base: Self.rRegs,
                            offset: oldReg,
                            writeTag: !blockCache.isTagInMemoryNumber(oldReg)
                        )
                        blockCache.markNumber(oldReg, tagInMemory: true)
                    }
                }
                blockCache.clock += 1
                blockCache.int32Slots[victim] = Int32CacheSlot(
                    regOffset: regOffset,
                    kind: .signed,
                    exactInt32: false,
                    dirty: false,
                    lastUse: blockCache.clock
                )
                return victim
            }

            /// Guards that `regOffset` holds a number (skipped if already promoted or `knownNumber`).
            private mutating func guardRegIsNumber(
                _ regOffset: Int,
                scratch: ARM64Reg = .x9,
                slow: ARM64Assembler.Label
            ) {
                if isKnownNumber(regOffset) { return }
                guardIsNumber(base: Self.rRegs, offset: regOffset, scratch: scratch, slow: slow)
                if cachingEnabled {
                    blockCache.markNumber(regOffset, tagInMemory: true)
                }
            }

            /// Returns a `d`-register holding `regOffset`'s IEEE-754 Double value (assuming already
            /// guarded as a number). Materializes from a dirty Int32 shadow if needed, or loads from
            /// memory (caching into `d16..d23` if `cacheIfLoaded` and `cachingEnabled`).
            private mutating func loadNumberFP(
                _ regOffset: Int,
                scratch: ARM64FPReg,
                pin: ARM64FPReg? = nil,
                cacheIfLoaded: Bool = true
            ) -> ARM64FPReg {
                // 1. Check dirty Int32 shadow first!
                if let iSlot = blockCache.int32SlotIndex(for: regOffset),
                    blockCache.int32Slots[iSlot].dirty
                {
                    let xReg = BlockCache.int32Reg(for: iSlot)
                    let width: ARM64Width = blockCache.int32Slots[iSlot].kind == .signed ? .w32 : .x64
                    if let pReg = promotedFPReg(for: regOffset) {
                        asm.scvtf(pReg, xReg, width: width)
                        blockCache.int32Slots[iSlot].dirty = false
                        return pReg
                    }
                    if cachingEnabled && cacheIfLoaded {
                        let fSlot = allocFPSlot(for: regOffset, pin1: pin)
                        let dReg = BlockCache.fpReg(for: fSlot)
                        asm.scvtf(dReg, xReg, width: width)
                        blockCache.fpSlots[fSlot].dirty = true
                        blockCache.int32Slots[iSlot].dirty = false
                        return dReg
                    }
                    asm.scvtf(scratch, xReg, width: width)
                    return scratch
                }

                // 2. Promoted loop register (`d8..d15`).
                if let pReg = promotedFPReg(for: regOffset) {
                    return pReg
                }

                // 3. Volatile FP cache hit (`d16..d23`).
                if let fSlot = blockCache.fpSlotIndex(for: regOffset) {
                    blockCache.clock += 1
                    blockCache.fpSlots[fSlot].lastUse = blockCache.clock
                    return BlockCache.fpReg(for: fSlot)
                }

                // 4. Load from `[rRegs + regOffset]`.
                if cachingEnabled && cacheIfLoaded {
                    let fSlot = allocFPSlot(for: regOffset, pin1: pin)
                    let dReg = BlockCache.fpReg(for: fSlot)
                    loadFP(dReg, base: Self.rRegs, offset: regOffset)
                    return dReg
                }
                loadFP(scratch, base: Self.rRegs, offset: regOffset)
                return scratch
            }

            /// Returns a `d`-register holding the numeric constant at `constOffset` (using a promoted
            /// constant register `d8..d15` when available, else loading into `scratch`).
            private mutating func loadConstFP(_ constOffset: Int, into scratch: ARM64FPReg) -> ARM64FPReg {
                if let bits = Self.constantNumberBits(
                    of: constOffset,
                    in: code,
                    stride: jitOffsets.valueWords.stride
                ), let pReg = promotedConstFPReg(forBits: bits) {
                    return pReg
                }
                loadFP(scratch, base: Self.rConsts, offset: constOffset)
                return scratch
            }

            /// Returns a `d`-register holding `1.0` (reusing promoted constant if available).
            private mutating func loadOneFP(into scratch: ARM64FPReg) -> ARM64FPReg {
                if let pReg = promotedConstFPReg(forBits: (1.0 as Double).bitPattern) {
                    return pReg
                }
                asm.movz(.x9, 0x3FF0, shift: 48)
                asm.fmov(scratch, .x9)
                return scratch
            }

            /// Chooses the target `d`-register for an FP result written to `dst`, without modifying
            /// `blockCache` yet (call `commitFPResult` after emitting the FP instruction!).
            private mutating func prepareFPResult(
                dst: Int,
                index: Int,
                pin1: ARM64FPReg?,
                pin2: ARM64FPReg?
            ) -> (reg: ARM64FPReg, cacheSlot: Int?) {
                if let pReg = promotedFPReg(for: dst) {
                    return (pReg, nil)
                }
                if cachingEnabled && isReadLaterInBlock(dst, after: index) {
                    let slot = allocFPSlot(for: dst, pin1: pin1, pin2: pin2)
                    return (BlockCache.fpReg(for: slot), slot)
                }
                return (.d0, nil)
            }

            /// Commits an FP result written into `prepared.reg` for `dst`.
            private mutating func commitFPResult(
                dst: Int,
                prepared: (reg: ARM64FPReg, cacheSlot: Int?)
            ) {
                // Any previous Int32 shadow for `dst` is now stale.
                if let iSlot = blockCache.int32SlotIndex(for: dst) {
                    blockCache.int32Slots[iSlot].regOffset = -1
                    blockCache.int32Slots[iSlot].dirty = false
                    blockCache.int32Slots[iSlot].exactInt32 = false
                }
                if promotedFPReg(for: dst) != nil {
                    return
                }
                if let slot = prepared.cacheSlot {
                    blockCache.fpSlots[slot].dirty = true
                    blockCache.markNumber(dst, tagInMemory: false)
                } else {
                    if let fSlot = blockCache.fpSlotIndex(for: dst) {
                        blockCache.fpSlots[fSlot].regOffset = -1
                        blockCache.fpSlots[fSlot].dirty = false
                    }
                    let needTag = !blockCache.isTagInMemoryNumber(dst)
                    storeNumber(prepared.reg, base: Self.rRegs, offset: dst, writeTag: needTag)
                    if cachingEnabled {
                        blockCache.markNumber(dst, tagInMemory: true)
                    }
                }
            }

            /// Returns a GPR whose low 32 bits hold exact `ToInt32(regOffset)` (branching to `slow` if
            /// `regOffset` is not an exact Int64 Double). NEVER evicts any cache slot (safe before
            /// subsequent `slow` branches).
            private mutating func loadInt32Raw(
                _ regOffset: Int,
                scratch: ARM64Reg,
                slow: ARM64Assembler.Label
            ) -> (reg: ARM64Reg, wasCached: Bool) {
                if let iSlot = blockCache.int32SlotIndex(for: regOffset) {
                    blockCache.clock += 1
                    blockCache.int32Slots[iSlot].lastUse = blockCache.clock
                    return (BlockCache.int32Reg(for: iSlot), true)
                }
                let dReg = loadNumberFP(regOffset, scratch: .d0, cacheIfLoaded: false)
                asm.fcvtzs(scratch, dReg, width: .x64)
                asm.cmn(scratch, imm12: 1, width: .x64)
                emitBranch(.vs, to: slow)
                asm.scvtf(.d2, scratch, width: .x64)
                asm.fcmp(dReg, .d2)
                emitBranch(.ne, to: slow)
                return (scratch, false)
            }

            /// Optionally caches a freshly converted `ToInt32` value from `srcReg` into `x3..x8`.
            /// MUST only be called AFTER all `slow` branches of the current instruction have passed!
            private mutating func cacheConvertedInt32(
                _ regOffset: Int,
                from srcReg: ARM64Reg,
                pin1: ARM64Reg? = nil,
                pin2: ARM64Reg? = nil
            ) -> ARM64Reg {
                guard cachingEnabled else { return srcReg }
                let iSlot = allocInt32Slot(for: regOffset, pin1: pin1, pin2: pin2)
                let dstX = BlockCache.int32Reg(for: iSlot)
                if dstX != srcReg {
                    asm.mov(dstX, srcReg)
                }
                blockCache.int32Slots[iSlot].kind = .signed
                blockCache.int32Slots[iSlot].exactInt32 = false
                blockCache.int32Slots[iSlot].dirty = false
                return dstX
            }

            /// Ensures `[rRegs + offset]` is plain without clobbering any live volatile cache regs.
            /// Uses an out-of-line stub that saves/restores live volatile regs around `clearValue`.
            private mutating func ensurePlainDstPreservingCache(
                offset: Int,
                extraLiveGPRs: [ARM64Reg] = []
            ) {
                if isKnownPlain(offset) { return }
                let liveFPs = blockCache.liveFPs()
                var liveGPRs = blockCache.liveGPRs()
                for g in extraLiveGPRs where !liveGPRs.contains(g) {
                    liveGPRs.append(g)
                }
                let stubLabel = asm.makeLabel()
                let doneLabel = asm.makeLabel()
                load8(.x9, base: Self.rRegs, offset: offset + tagOffset)
                asm.add(.x10, .x9, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(.x10, bitmask: 0x80, width: .w32)
                emitBranch(.ne, to: stubLabel)
                asm.bind(doneLabel)
                clearDstStubs.append(
                    ClearDstStub(
                        label: stubLabel,
                        returnLabel: doneLabel,
                        dstOffset: offset,
                        liveFPs: liveFPs,
                        liveGPRs: liveGPRs
                    )
                )
                if cachingEnabled {
                    blockCache.markPlain(offset)
                }
            }

            // MARK: - Slow Path & performOne Fallback

            private mutating func addSlowStub(
                wordIndex: Int,
                continueWordIndex: Int?
            ) -> ARM64Assembler.Label {
                let label = asm.makeLabel()
                // In both normal and promoted mode, `self.label(forWord:)` points to the unpromoted
                // instruction boundary (which has empty cache in promoted-loop fallback copies).
                let nextLabel = continueWordIndex.map { self.label(forWord: $0) }
                slowStubs.append(
                    SlowStub(
                        label: label,
                        wordIndex: wordIndex,
                        continueWordIndex: continueWordIndex,
                        continueLabel: nextLabel,
                        dirtySpills: captureDirtySpills(),
                        promotedSpills: activeLoop?.loop.writableSpills ?? []
                    )
                )
                return label
            }

            private mutating func addCallSlowStub(
                wordIndex: Int,
                nextWord: Int?,
                doneLabel: ARM64Assembler.Label,
                reloadLabel: ARM64Assembler.Label?,
                helperOffset: Int? = nil
            ) -> ARM64Assembler.Label {
                let label = asm.makeLabel()
                callSlowStubs.append(
                    CallSlowStub(
                        label: label,
                        wordIndex: wordIndex,
                        nextWord: nextWord,
                        doneLabel: doneLabel,
                        reloadLabel: reloadLabel,
                        promotedSpills: activeLoop?.loop.writableSpills ?? [],
                        helperOffset: helperOffset ?? callSlowOffset
                    )
                )
                return label
            }

            private mutating func emitCallSlowDispatch(_ stub: CallSlowStub) {
                let fr = jitOffsets.frame
                let bc = jitOffsets.bytecode

                emitSpillPromotedRegisters(stub.promotedSpills)
                asm.mov(.x0, Self.rState)
                asm.mov(.x1, Self.rFrame)
                emitAddress(
                    into: .x2,
                    base: Self.rWords,
                    offset: stub.wordIndex * MemoryLayout<Int32>.stride
                )
                asm.mov(.x3, Self.rOutFrame)
                asm.mov(.x4, Self.rOutPC)
                asm.ldr(.x9, base: Self.rRuntime, offset: stub.helperOffset)
                asm.blr(.x9)

                emitCBZ(.x0, width: .w32, to: epilogueFalse)

                // If caller deopted during the call, exit to `executeJITLoop`.
                asm.ldr(.x9, base: Self.rFrame, offset: fr.code)
                asm.ldr(.x9, base: .x9, offset: bc.jitEntry)
                emitCBZ(.x9, width: .x64, to: epilogueTrue)

                let checkCallee = asm.makeLabel()
                asm.ldr(.x1, base: Self.rOutFrame, offset: 0)
                asm.ldr(.x2, base: Self.rOutPC, offset: 0)
                asm.cmp(.x1, Self.rFrame)
                asm.b(.ne, checkCallee)

                // Same frame: continue in-place at `doneLabel` iff `outPC == nextWord` (not a catch handler).
                if let nextWord = stub.nextWord {
                    emitAddress(
                        into: .x11,
                        base: Self.rWords,
                        offset: nextWord * MemoryLayout<Int32>.stride
                    )
                    asm.cmp(.x2, .x11)
                    emitBranch(.ne, to: epilogueTrue)
                    asm.b(stub.doneLabel)
                } else {
                    asm.b(epilogueTrue)
                }

                // Different frame: if it is a freshly pushed JIT-compiled callee (`caller == rFrame`
                // and `outPC == calleeCode.words`), stay in this trampoline and branch straight in.
                asm.bind(checkCallee)
                load64(.x9, base: .x1, offset: fr.caller)
                asm.cmp(.x9, Self.rFrame)
                emitBranch(.ne, to: epilogueTrue)
                load64(.x3, base: .x1, offset: fr.code)
                load64(.x4, base: .x3, offset: bc.jitEntry)
                emitCBZ(.x4, width: .x64, to: epilogueTrue)
                load64(.x5, base: .x3, offset: bc.words)
                asm.cmp(.x2, .x5)
                emitBranch(.ne, to: epilogueTrue)

                // If this function advertises `jitUsesCalleeSavedFP == false` (no promoted loops
                // and no direct call opcodes, e.g. a leaf with `.getNamed`), never jump directly
                // into a getter that uses `d8..d15` inside the same trampoline: exiting via
                // `epilogueTrue` preserves any promoted caller's `d8..d15` safely.
                if promotedLoopsByHeader.isEmpty && !hasDirectJSCall {
                    load8(.x12, base: .x3, offset: bc.jitUsesCalleeSavedFP)
                    emitCBNZ(.x12, width: .w32, to: epilogueTrue)
                }

                if useLongBranches {
                    store64(.xzr, base: .x1, offset: fr.callerNativeResume)
                } else if let reloadLabel = stub.reloadLabel {
                    let keepDone = asm.makeLabel()
                    asm.adr(.x11, stub.doneLabel)
                    load8(.x12, base: .x3, offset: bc.jitUsesCalleeSavedFP)
                    asm.cbz(.x12, keepDone, width: .w32)
                    asm.adr(.x11, reloadLabel)
                    asm.bind(keepDone)
                    store64(.x11, base: .x1, offset: fr.callerNativeResume)
                } else {
                    asm.adr(.x11, stub.doneLabel)
                    store64(.x11, base: .x1, offset: fr.callerNativeResume)
                }

                asm.mov(Self.rFrame, .x1)
                load64(Self.rRegs, base: .x1, offset: fr.registers)
                load64(Self.rConsts, base: .x3, offset: bc.constants)
                load64(Self.rReadCaches, base: .x3, offset: bc.readCaches)
                asm.mov(Self.rWords, .x5)
                load64(Self.rWriteCaches, base: .x3, offset: bc.writeCaches)
                asm.add(.x12, .x4, imm12: UInt32(Self.prologueByteSize))
                asm.br(.x12)
            }

            private mutating func addChargeLoopStub(
                wordIndex: Int,
                steps: Int,
                targetLabel: ARM64Assembler.Label,
                promotedSpills: [PromotedSpill] = []
            ) -> ARM64Assembler.Label {
                let label = asm.makeLabel()
                chargeLoopStubs.append(
                    ChargeLoopStub(
                        label: label,
                        wordIndex: wordIndex,
                        steps: steps,
                        targetLabel: targetLabel,
                        promotedSpills: promotedSpills
                    )
                )
                return label
            }

            private mutating func flushSlowStubs() {
                for stub in slowStubs {
                    asm.bind(stub.label)
                    for spill in stub.dirtySpills {
                        switch spill.source {
                        case .fp(let dReg):
                            storeNumber(
                                dReg,
                                base: Self.rRegs,
                                offset: spill.regOffset,
                                writeTag: spill.writeTag
                            )
                        case .int32Signed(let xReg):
                            if let pReg = spill.promotedFPReg {
                                asm.scvtf(pReg, xReg, width: .w32)
                            } else {
                                asm.scvtf(.d0, xReg, width: .w32)
                                storeNumber(
                                    .d0,
                                    base: Self.rRegs,
                                    offset: spill.regOffset,
                                    writeTag: spill.writeTag
                                )
                            }
                        case .int32Unsigned(let xReg):
                            if let pReg = spill.promotedFPReg {
                                asm.scvtf(pReg, xReg, width: .x64)
                            } else {
                                asm.scvtf(.d0, xReg, width: .x64)
                                storeNumber(
                                    .d0,
                                    base: Self.rRegs,
                                    offset: spill.regOffset,
                                    writeTag: spill.writeTag
                                )
                            }
                        }
                    }
                    emitSpillPromotedRegisters(stub.promotedSpills)
                    emitPerformOneCall(
                        wordIndex: stub.wordIndex,
                        continueWordIndex: stub.continueWordIndex,
                        continueLabel: stub.continueLabel,
                        fallthroughOnContinue: false
                    )
                }
                slowStubs.removeAll(keepingCapacity: true)
                for stub in chargeLoopStubs {
                    asm.bind(stub.label)
                    emitSpillPromotedRegisters(stub.promotedSpills)
                    emitChargeLoopCall(
                        wordIndex: stub.wordIndex,
                        steps: stub.steps,
                        targetLabel: stub.targetLabel
                    )
                }
                chargeLoopStubs.removeAll(keepingCapacity: true)
                for stub in clearDstStubs {
                    asm.bind(stub.label)
                    // Inline strings hold no heap reference; skip saving live regs and `clearValue`.
                    let needClear = asm.makeLabel()
                    asm.cmp(.x9, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                    asm.b(.ne, needClear)
                    load8(.x10, base: Self.rRegs, offset: stub.dstOffset + highOffset + 1)
                    asm.and(.x10, .x10, bitmask: 0xC0, width: .w32)
                    asm.cmp(.x10, imm12: 0x40, width: .w32)
                    asm.b(.eq, needClear)
                    asm.b(stub.returnLabel)
                    asm.bind(needClear)
                    let fpPairs = (stub.liveFPs.count + 1) / 2
                    let gprPairs = (stub.liveGPRs.count + 1) / 2
                    let stackBytes = (fpPairs + gprPairs) * 16
                    if stackBytes > 0 {
                        asm.sub(.sp, .sp, imm12: UInt32(stackBytes))
                        var off = 0
                        var idx = 0
                        while idx < stub.liveFPs.count {
                            if idx + 1 < stub.liveFPs.count {
                                asm.stp(stub.liveFPs[idx], stub.liveFPs[idx + 1], base: .sp, offset: off)
                            } else {
                                asm.str(stub.liveFPs[idx], base: .sp, offset: off)
                            }
                            off += 16
                            idx += 2
                        }
                        idx = 0
                        while idx < stub.liveGPRs.count {
                            if idx + 1 < stub.liveGPRs.count {
                                asm.stp(stub.liveGPRs[idx], stub.liveGPRs[idx + 1], base: .sp, offset: off)
                            } else {
                                asm.str(stub.liveGPRs[idx], base: .sp, offset: off)
                            }
                            off += 16
                            idx += 2
                        }
                    }
                    emitAddress(into: .x0, base: Self.rRegs, offset: stub.dstOffset)
                    asm.ldr(.x9, base: Self.rRuntime, offset: clearValueOffset)
                    asm.blr(.x9)
                    if stackBytes > 0 {
                        var off = 0
                        var idx = 0
                        while idx < stub.liveFPs.count {
                            if idx + 1 < stub.liveFPs.count {
                                asm.ldp(stub.liveFPs[idx], stub.liveFPs[idx + 1], base: .sp, offset: off)
                            } else {
                                asm.ldr(stub.liveFPs[idx], base: .sp, offset: off)
                            }
                            off += 16
                            idx += 2
                        }
                        idx = 0
                        while idx < stub.liveGPRs.count {
                            if idx + 1 < stub.liveGPRs.count {
                                asm.ldp(stub.liveGPRs[idx], stub.liveGPRs[idx + 1], base: .sp, offset: off)
                            } else {
                                asm.ldr(stub.liveGPRs[idx], base: .sp, offset: off)
                            }
                            off += 16
                            idx += 2
                        }
                        asm.add(.sp, .sp, imm12: UInt32(stackBytes))
                    }
                    asm.b(stub.returnLabel)
                }
                clearDstStubs.removeAll(keepingCapacity: true)
                for stub in callSlowStubs {
                    asm.bind(stub.label)
                    emitCallSlowDispatch(stub)
                }
                callSlowStubs.removeAll(keepingCapacity: true)
            }

            private mutating func emitChargeLoopCall(
                wordIndex: Int,
                steps: Int,
                targetLabel: ARM64Assembler.Label
            ) {
                asm.mov(.x0, Self.rState)
                asm.mov(.x1, Self.rFrame)
                emitAddress(into: .x2, base: Self.rWords, offset: wordIndex * MemoryLayout<Int32>.stride)
                asm.movImmediate(.x3, Int64(steps))
                asm.mov(.x4, Self.rOutFrame)
                asm.mov(.x5, Self.rOutPC)
                asm.ldr(.x9, base: Self.rRuntime, offset: chargeLoopOffset)
                asm.blr(.x9)

                emitCBNZ(.x0, width: .w32, to: targetLabel)
                asm.ldr(.x9, base: Self.rOutFrame, offset: 0)
                emitCBZ(.x9, width: .x64, to: epilogueFalse)
                asm.b(epilogueTrue)
            }

            private mutating func emitPerformOneCall(
                wordIndex: Int,
                continueWordIndex: Int?,
                continueLabel: ARM64Assembler.Label?,
                fallthroughOnContinue: Bool
            ) {
                asm.mov(.x0, Self.rState)
                asm.mov(.x1, Self.rFrame)
                emitAddress(into: .x2, base: Self.rWords, offset: wordIndex * MemoryLayout<Int32>.stride)
                asm.mov(.x3, Self.rOutFrame)
                asm.mov(.x4, Self.rOutPC)
                asm.ldr(.x9, base: Self.rRuntime, offset: performOneOffset)
                asm.blr(.x9)

                emitCBZ(.x0, width: .w32, to: epilogueFalse)

                if let continueWordIndex {
                    // If `.auto` fallback-rate deoptimization cleared `code.jitEntry`, exit
                    // immediately to `executeJITLoop` so the threaded interpreter takes over.
                    asm.ldr(.x9, base: Self.rFrame, offset: jitOffsets.frame.code)
                    asm.ldr(.x9, base: .x9, offset: jitOffsets.bytecode.jitEntry)
                    emitCBZ(.x9, width: .x64, to: epilogueTrue)

                    asm.ldr(.x9, base: Self.rOutFrame, offset: 0)
                    asm.cmp(.x9, Self.rFrame)
                    emitBranch(.ne, to: epilogueTrue)
                    asm.ldr(.x10, base: Self.rOutPC, offset: 0)
                    emitAddress(
                        into: .x11,
                        base: Self.rWords,
                        offset: continueWordIndex * MemoryLayout<Int32>.stride
                    )
                    asm.cmp(.x10, .x11)
                    emitBranch(.ne, to: epilogueTrue)
                    if !fallthroughOnContinue, let continueLabel {
                        asm.b(continueLabel)
                    }
                } else {
                    asm.b(epilogueTrue)
                }
            }

            // MARK: - Branch & Addressing Helpers

            private mutating func emitBranch(_ cond: ARM64Cond, to target: ARM64Assembler.Label) {
                if useLongBranches {
                    let skip = asm.makeLabel()
                    asm.b(cond.inverted, skip)
                    asm.b(target)
                    asm.bind(skip)
                } else {
                    asm.b(cond, target)
                }
            }

            private mutating func emitCBZ(
                _ reg: ARM64Reg,
                width: ARM64Width = .x64,
                to target: ARM64Assembler.Label
            ) {
                if useLongBranches {
                    let skip = asm.makeLabel()
                    asm.cbnz(reg, skip, width: width)
                    asm.b(target)
                    asm.bind(skip)
                } else {
                    asm.cbz(reg, target, width: width)
                }
            }

            private mutating func emitCBNZ(
                _ reg: ARM64Reg,
                width: ARM64Width = .x64,
                to target: ARM64Assembler.Label
            ) {
                if useLongBranches {
                    let skip = asm.makeLabel()
                    asm.cbz(reg, skip, width: width)
                    asm.b(target)
                    asm.bind(skip)
                } else {
                    asm.cbnz(reg, target, width: width)
                }
            }

            /// Computes `dst = base + offset` for any signed byte offset.
            private mutating func emitAddress(into dst: ARM64Reg, base: ARM64Reg, offset: Int) {
                if offset == 0 {
                    if dst != base { asm.mov(dst, base) }
                } else if offset > 0 && offset <= 0xFFF {
                    asm.add(dst, base, imm12: UInt32(offset))
                } else if offset < 0 && -offset <= 0xFFF {
                    asm.sub(dst, base, imm12: UInt32(-offset))
                } else {
                    asm.movImmediate(dst, Int64(offset))
                    asm.add(dst, base, dst)
                }
            }

            /// Loads a 64-bit GPR from `[base + offset]`, using `x15` as address scratch if out of immediate range.
            private mutating func load64(_ dst: ARM64Reg, base: ARM64Reg, offset: Int) {
                if offset >= 0 && offset % 8 == 0 && (offset / 8) <= 0xFFF {
                    asm.ldr(dst, base: base, offset: offset, width: .x64)
                } else if (-256...255).contains(offset) {
                    asm.ldur(dst, base: base, offset: offset, width: .x64)
                } else {
                    emitAddress(into: .x15, base: base, offset: offset)
                    asm.ldr(dst, base: .x15, offset: 0, width: .x64)
                }
            }

            /// Stores a 64-bit GPR to `[base + offset]`, using `x15` as address scratch if out of immediate range.
            private mutating func store64(_ src: ARM64Reg, base: ARM64Reg, offset: Int) {
                if offset >= 0 && offset % 8 == 0 && (offset / 8) <= 0xFFF {
                    asm.str(src, base: base, offset: offset, width: .x64)
                } else if (-256...255).contains(offset) {
                    asm.stur(src, base: base, offset: offset, width: .x64)
                } else {
                    emitAddress(into: .x15, base: base, offset: offset)
                    asm.str(src, base: .x15, offset: 0, width: .x64)
                }
            }

            /// Loads a 32-bit GPR from `[base + offset]`, using `x15` as address scratch if out of immediate range.
            private mutating func load32(_ dst: ARM64Reg, base: ARM64Reg, offset: Int) {
                if offset >= 0 && offset % 4 == 0 && (offset / 4) <= 0xFFF {
                    asm.ldr(dst, base: base, offset: offset, width: .w32)
                } else if (-256...255).contains(offset) {
                    asm.ldur(dst, base: base, offset: offset, width: .w32)
                } else {
                    emitAddress(into: .x15, base: base, offset: offset)
                    asm.ldr(dst, base: .x15, offset: 0, width: .w32)
                }
            }

            /// Stores a 32-bit GPR to `[base + offset]`, using `x15` as address scratch if out of immediate range.
            private mutating func store32(_ src: ARM64Reg, base: ARM64Reg, offset: Int) {
                if offset >= 0 && offset % 4 == 0 && (offset / 4) <= 0xFFF {
                    asm.str(src, base: base, offset: offset, width: .w32)
                } else if (-256...255).contains(offset) {
                    asm.stur(src, base: base, offset: offset, width: .w32)
                } else {
                    emitAddress(into: .x15, base: base, offset: offset)
                    asm.str(src, base: .x15, offset: 0, width: .w32)
                }
            }

            /// Loads a 16-bit halfword from `[base + offset]`, using `x15` as address scratch if out of range.
            private mutating func load16(_ dst: ARM64Reg, base: ARM64Reg, offset: Int) {
                if offset >= 0 && offset % 2 == 0 && (offset / 2) <= 0xFFF {
                    asm.ldrh(dst, base: base, offset: offset)
                } else if (-256...255).contains(offset) {
                    asm.ldurh(dst, base: base, offset: offset)
                } else {
                    emitAddress(into: .x15, base: base, offset: offset)
                    asm.ldrh(dst, base: .x15, offset: 0)
                }
            }

            /// Stores a 16-bit halfword to `[base + offset]`, using `x15` as address scratch if out of range.
            private mutating func store16(_ src: ARM64Reg, base: ARM64Reg, offset: Int) {
                if offset >= 0 && offset % 2 == 0 && (offset / 2) <= 0xFFF {
                    asm.strh(src, base: base, offset: offset)
                } else if (-256...255).contains(offset) {
                    asm.sturh(src, base: base, offset: offset)
                } else {
                    emitAddress(into: .x15, base: base, offset: offset)
                    asm.strh(src, base: .x15, offset: 0)
                }
            }

            /// Loads an unsigned byte from `[base + offset]`, using `x15` as address scratch if out of range.
            private mutating func load8(_ dst: ARM64Reg, base: ARM64Reg, offset: Int) {
                if offset >= 0 && offset <= 0xFFF {
                    asm.ldrb(dst, base: base, offset: offset)
                } else if (-256...255).contains(offset) {
                    asm.ldurb(dst, base: base, offset: offset)
                } else {
                    emitAddress(into: .x15, base: base, offset: offset)
                    asm.ldrb(dst, base: .x15, offset: 0)
                }
            }

            /// Stores a byte to `[base + offset]`, using `x15` as address scratch if out of range.
            private mutating func store8(_ src: ARM64Reg, base: ARM64Reg, offset: Int) {
                if offset >= 0 && offset <= 0xFFF {
                    asm.strb(src, base: base, offset: offset)
                } else if (-256...255).contains(offset) {
                    asm.sturb(src, base: base, offset: offset)
                } else {
                    emitAddress(into: .x15, base: base, offset: offset)
                    asm.strb(src, base: .x15, offset: 0)
                }
            }

            /// Loads a 64-bit double from `[base + offset]`, using `x15` as address scratch if out of range.
            private mutating func loadFP(_ dst: ARM64FPReg, base: ARM64Reg, offset: Int) {
                if offset >= 0 && offset % 8 == 0 && (offset / 8) <= 0xFFF {
                    asm.ldr(dst, base: base, offset: offset)
                } else if (-256...255).contains(offset) {
                    asm.ldur(dst, base: base, offset: offset)
                } else {
                    emitAddress(into: .x15, base: base, offset: offset)
                    asm.ldr(dst, base: .x15, offset: 0)
                }
            }

            /// Stores a 64-bit double to `[base + offset]`, using `x15` as address scratch if out of range.
            private mutating func storeFP(_ src: ARM64FPReg, base: ARM64Reg, offset: Int) {
                if offset >= 0 && offset % 8 == 0 && (offset / 8) <= 0xFFF {
                    asm.str(src, base: base, offset: offset)
                } else if (-256...255).contains(offset) {
                    asm.stur(src, base: base, offset: offset)
                } else {
                    emitAddress(into: .x15, base: base, offset: offset)
                    asm.str(src, base: .x15, offset: 0)
                }
            }

            // MARK: - JSValue Tag Checks & Stores

            private var tagOffset: Int { jitOffsets.valueWords.tag }
            private var upperOffset: Int { jitOffsets.valueWords.upper }
            private var highOffset: Int { jitOffsets.valueWords.high }

            /// Branches to `slow` if the tag byte in `tagReg` is not `JSValueWords.numberTag`.
            private mutating func guardTagIsNumber(_ tagReg: ARM64Reg, slow: ARM64Assembler.Label) {
                asm.cmp(tagReg, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                emitBranch(.ne, to: slow)
            }

            /// Branches to `slow` if `[base + offset]` is not a number.
            private mutating func guardIsNumber(
                base: ARM64Reg,
                offset: Int,
                scratch: ARM64Reg = .x9,
                slow: ARM64Assembler.Label
            ) {
                load8(scratch, base: base, offset: offset + tagOffset)
                guardTagIsNumber(scratch, slow: slow)
            }

            /// Branches to `slow` if the tag byte in `tagReg` is not plain (`Int8(bitPattern: tag &+ 0x40) < 0`).
            /// Clobbers `tmp`.
            private mutating func guardTagIsPlain(
                _ tagReg: ARM64Reg,
                tmp: ARM64Reg = .x14,
                slow: ARM64Assembler.Label
            ) {
                asm.add(tmp, tagReg, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(tmp, bitmask: 0x80, width: .w32)
                emitBranch(.ne, to: slow)
            }

            /// Branches to `slow` if `[base + offset]` does not hold a plain value.
            private mutating func guardIsPlain(
                base: ARM64Reg,
                offset: Int,
                scratch: ARM64Reg = .x9,
                tmp: ARM64Reg = .x14,
                slow: ARM64Assembler.Label
            ) {
                load8(scratch, base: base, offset: offset + tagOffset)
                guardTagIsPlain(scratch, tmp: tmp, slow: slow)
            }

            /// Branches to `slow` if `[base + offset]` is neither plain nor an inline string.
            private mutating func guardIsReferenceFree(
                base: ARM64Reg,
                offset: Int,
                scratch: ARM64Reg = .x9,
                tmp: ARM64Reg = .x14,
                slow: ARM64Assembler.Label
            ) {
                let ok = asm.makeLabel()
                load8(scratch, base: base, offset: offset + tagOffset)
                asm.add(tmp, scratch, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(tmp, bitmask: 0x80, width: .w32)
                asm.b(.eq, ok)
                asm.cmp(scratch, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                emitBranch(.ne, to: slow)
                load8(tmp, base: base, offset: offset + highOffset + 1)
                asm.and(tmp, tmp, bitmask: 0xC0, width: .w32)
                asm.cmp(tmp, imm12: 0x40, width: .w32)
                emitBranch(.eq, to: slow)
                asm.bind(ok)
            }

            /// Ensures `[rRegs + offset]` holds a reference-free value, clearing any object/heap string
            /// in-place via `JSJITRuntime.clearValue` so numeric/literal ops never exit to `performOne`
            /// when overwriting a recycled call-window or temporary register.
            /// Clobbers caller-saved registers if the slow clear runs.
            private mutating func ensurePlainDst(offset: Int) {
                let slowClear = asm.makeLabel()
                let done = asm.makeLabel()
                load8(.x9, base: Self.rRegs, offset: offset + tagOffset)
                asm.add(.x10, .x9, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(.x10, bitmask: 0x80, width: .w32)
                asm.b(.eq, done)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                asm.b(.ne, slowClear)
                load8(.x10, base: Self.rRegs, offset: offset + highOffset + 1)
                asm.and(.x10, .x10, bitmask: 0xC0, width: .w32)
                asm.cmp(.x10, imm12: 0x40, width: .w32)
                asm.b(.ne, done)
                asm.bind(slowClear)
                emitAddress(into: .x0, base: Self.rRegs, offset: offset)
                asm.ldr(.x9, base: Self.rRuntime, offset: clearValueOffset)
                asm.blr(.x9)
                asm.bind(done)
            }

            /// Writes `dVal` as a number to `[base + offset]` (which must already hold a plain value).
            private mutating func storeNumber(
                _ dVal: ARM64FPReg,
                base: ARM64Reg,
                offset: Int,
                writeTag: Bool = true
            ) {
                storeFP(dVal, base: base, offset: offset)
                if writeTag {
                    asm.movz(.x9, UInt16(JSValueWords.numberTag), width: .w32)
                    store8(.x9, base: base, offset: offset + tagOffset)
                }
            }

            /// Writes boolean `valReg` (0 or 1 in `x`-reg) to `[base + offset]` (must hold a plain value).
            private mutating func storeBoolean(_ valReg: ARM64Reg, base: ARM64Reg, offset: Int) {
                store64(valReg, base: base, offset: offset)
                store8(.xzr, base: base, offset: offset + tagOffset)
            }

            /// Writes constant boolean `value` to `[base + offset]` (must hold a plain value).
            private mutating func storeBooleanConstant(_ value: Bool, base: ARM64Reg, offset: Int) {
                if value {
                    asm.movz(.x9, 1)
                    store64(.x9, base: base, offset: offset)
                } else {
                    store64(.xzr, base: base, offset: offset)
                }
                store8(.xzr, base: base, offset: offset + tagOffset)
            }

            /// Writes `undefined` to `[base + offset]` (must hold a plain JSValue register).
            private mutating func storeUndefined(base: ARM64Reg, offset: Int) {
                asm.movz(.x9, 0x00C0, shift: 48)
                if offset >= -512 && offset <= 504 && (offset & 7) == 0 {
                    asm.stp(.xzr, .x9, base: base, offset: offset)
                } else {
                    emitAddress(into: .x15, base: base, offset: offset)
                    asm.stp(.xzr, .x9, base: .x15, offset: 0)
                }
            }

            /// Writes `null` to `[base + offset]` (must hold a plain JSValue register).
            private mutating func storeNull(base: ARM64Reg, offset: Int) {
                asm.movz(.x9, 1)
                asm.movz(.x10, 0x00C0, shift: 48)
                if offset >= -512 && offset <= 504 && (offset & 7) == 0 {
                    asm.stp(.x9, .x10, base: base, offset: offset)
                } else {
                    emitAddress(into: .x15, base: base, offset: offset)
                    asm.stp(.x9, .x10, base: .x15, offset: 0)
                }
            }

            /// Copies all 15 bytes of a `JSValue` from `[srcBase + srcOffset]` to `[dstBase + dstOffset]`.
            /// Uses `x11`–`x13` (and `x15` for large offsets) and preserves `x0`–`x10`.
            private mutating func copy15Bytes(
                srcBase: ARM64Reg,
                srcOffset: Int,
                dstBase: ARM64Reg,
                dstOffset: Int,
                knownTagReg: ARM64Reg? = nil
            ) {
                load64(.x11, base: srcBase, offset: srcOffset)
                load32(.x12, base: srcBase, offset: srcOffset + upperOffset)
                load16(.x13, base: srcBase, offset: srcOffset + highOffset)
                let tagReg: ARM64Reg
                if let knownTagReg {
                    tagReg = knownTagReg
                } else {
                    load8(.x14, base: srcBase, offset: srcOffset + tagOffset)
                    tagReg = .x14
                }
                store64(.x11, base: dstBase, offset: dstOffset)
                store32(.x12, base: dstBase, offset: dstOffset + upperOffset)
                store16(.x13, base: dstBase, offset: dstOffset + highOffset)
                store8(tagReg, base: dstBase, offset: dstOffset + tagOffset)
            }

            /// Calls `JSJITRuntime.copyValueSlow(dst, src)` in-place without leaving JIT.
            private mutating func emitCopyValueSlowCall(
                dstBase: ARM64Reg,
                dstOffset: Int,
                srcBase: ARM64Reg,
                srcOffset: Int
            ) {
                if dstBase == .x1 && srcBase == .x0 {
                    asm.mov(.x2, .x0)
                    emitAddress(into: .x0, base: .x1, offset: dstOffset)
                    emitAddress(into: .x1, base: .x2, offset: srcOffset)
                } else if srcBase == .x0 {
                    emitAddress(into: .x1, base: srcBase, offset: srcOffset)
                    emitAddress(into: .x0, base: dstBase, offset: dstOffset)
                } else {
                    emitAddress(into: .x0, base: dstBase, offset: dstOffset)
                    emitAddress(into: .x1, base: srcBase, offset: srcOffset)
                }
                asm.ldr(.x9, base: Self.rRuntime, offset: copyValueSlowOffset)
                asm.blr(.x9)
            }

            /// Copies a reference-free value (plain or inline string) into a reference-free destination,
            /// performs a no-op when both source and destination already hold the exact same object
            /// reference, or calls `copyValueSlow` in-place without leaving JIT. Preserves byte 15 of
            /// `dst` (safe for `JSScope.Binding`).
            private mutating func emitCopyValue(
                srcBase: ARM64Reg,
                srcOffset: Int,
                dstBase: ARM64Reg,
                dstOffset: Int
            ) {
                let checkSrc = asm.makeLabel()
                let dstNotPlain = asm.makeLabel()
                let srcNotPlain = asm.makeLabel()
                let fastCopy = asm.makeLabel()
                let checkSameObject = asm.makeLabel()
                let slowCopy = asm.makeLabel()
                let done = asm.makeLabel()

                load8(.x9, base: dstBase, offset: dstOffset + tagOffset)
                load8(.x10, base: srcBase, offset: srcOffset + tagOffset)
                asm.add(.x11, .x9, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(.x11, bitmask: 0x80, width: .w32)
                asm.b(.ne, dstNotPlain)

                asm.bind(checkSrc)
                // Destination is reference-free: fast path handles plain or inline-string source.
                asm.add(.x11, .x10, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(.x11, bitmask: 0x80, width: .w32)
                asm.b(.ne, srcNotPlain)

                asm.bind(fastCopy)
                copy15Bytes(
                    srcBase: srcBase,
                    srcOffset: srcOffset,
                    dstBase: dstBase,
                    dstOffset: dstOffset,
                    knownTagReg: .x10
                )
                asm.b(done)

                // Source is non-plain (dst is already reference-free): allow inline strings.
                asm.bind(srcNotPlain)
                asm.cmp(.x10, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                asm.b(.ne, slowCopy)
                load8(.x11, base: srcBase, offset: srcOffset + highOffset + 1)
                asm.and(.x11, .x11, bitmask: 0xC0, width: .w32)
                asm.cmp(.x11, imm12: 0x40, width: .w32)
                asm.b(.ne, fastCopy)
                asm.b(slowCopy)

                // Destination is non-plain: allow inline-string dst, or fast no-op on same JSObject.
                asm.bind(dstNotPlain)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                asm.b(.ne, checkSameObject)
                load8(.x11, base: dstBase, offset: dstOffset + highOffset + 1)
                asm.and(.x11, .x11, bitmask: 0xC0, width: .w32)
                asm.cmp(.x11, imm12: 0x40, width: .w32)
                asm.b(.ne, checkSrc)
                asm.b(slowCopy)

                asm.bind(checkSameObject)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                asm.b(.ne, slowCopy)
                asm.cmp(.x10, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                asm.b(.ne, slowCopy)
                load64(.x11, base: dstBase, offset: dstOffset)
                load64(.x12, base: srcBase, offset: srcOffset)
                asm.cmp(.x11, .x12)
                asm.b(.eq, done)

                asm.bind(slowCopy)
                emitCopyValueSlowCall(
                    dstBase: dstBase,
                    dstOffset: dstOffset,
                    srcBase: srcBase,
                    srcOffset: srcOffset
                )

                asm.bind(done)
            }

            // MARK: - Instruction Dispatch

            private mutating func emitInstruction(_ insn: JSInstruction, index: Int) {
                let nextWord: Int? =
                    (insn.opcode.format.continues && insn.end < code.wordCount)
                    ? insn.end
                    : nil

                switch insn.opcode {
                // MARK: Moves & Literals
                case .loadUndefined:
                    let dst = Int(insn.operands[0].word)
                    blockCache.discardReg(dst)
                    blockCache.clearNumberStatus(dst)
                    ensurePlainDstPreservingCache(offset: dst)
                    storeUndefined(base: Self.rRegs, offset: dst)

                case .loadNull:
                    let dst = Int(insn.operands[0].word)
                    blockCache.discardReg(dst)
                    blockCache.clearNumberStatus(dst)
                    ensurePlainDstPreservingCache(offset: dst)
                    storeNull(base: Self.rRegs, offset: dst)

                case .loadTrue:
                    let dst = Int(insn.operands[0].word)
                    blockCache.discardReg(dst)
                    blockCache.clearNumberStatus(dst)
                    ensurePlainDstPreservingCache(offset: dst)
                    storeBooleanConstant(true, base: Self.rRegs, offset: dst)

                case .loadFalse:
                    let dst = Int(insn.operands[0].word)
                    blockCache.discardReg(dst)
                    blockCache.clearNumberStatus(dst)
                    ensurePlainDstPreservingCache(offset: dst)
                    storeBooleanConstant(false, base: Self.rRegs, offset: dst)

                case .loadConstant:
                    emitLoadConstant(insn, index: index, nextWord: nextWord)

                case .move:
                    emitMove(insn, index: index, nextWord: nextWord)

                // MARK: Numeric Arithmetic
                case .add:
                    emitBinaryFP(.add, insn: insn, index: index, rhsIsConst: false, nextWord: nextWord)
                case .addNumber:
                    emitBinaryFP(.add, insn: insn, index: index, rhsIsConst: true, nextWord: nextWord)
                case .subtract:
                    emitBinaryFP(.subtract, insn: insn, index: index, rhsIsConst: false, nextWord: nextWord)
                case .subtractNumber:
                    emitBinaryFP(.subtract, insn: insn, index: index, rhsIsConst: true, nextWord: nextWord)
                case .multiply:
                    emitBinaryFP(.multiply, insn: insn, index: index, rhsIsConst: false, nextWord: nextWord)
                case .multiplyNumber:
                    emitBinaryFP(.multiply, insn: insn, index: index, rhsIsConst: true, nextWord: nextWord)
                case .divide:
                    emitBinaryFP(.divide, insn: insn, index: index, rhsIsConst: false, nextWord: nextWord)
                case .divideNumber:
                    emitBinaryFP(.divide, insn: insn, index: index, rhsIsConst: true, nextWord: nextWord)
                case .remainder:
                    emitRemainder(insn: insn, index: index, rhsIsConst: false, nextWord: nextWord)
                case .remainderNumber:
                    emitRemainder(insn: insn, index: index, rhsIsConst: true, nextWord: nextWord)
                case .power:
                    emitPower(insn, index: index, nextWord: nextWord)

                case .negate:
                    emitNegate(insn, index: index, nextWord: nextWord)
                case .toNumber, .toNumeric:
                    emitToNumber(insn, index: index, nextWord: nextWord)
                case .increment:
                    emitIncDec(insn, index: index, isIncrement: true, post: false, nextWord: nextWord)
                case .decrement:
                    emitIncDec(insn, index: index, isIncrement: false, post: false, nextWord: nextWord)
                case .postIncrement:
                    emitIncDec(insn, index: index, isIncrement: true, post: true, nextWord: nextWord)
                case .postDecrement:
                    emitIncDec(insn, index: index, isIncrement: false, post: true, nextWord: nextWord)
                case .not:
                    emitNot(insn, nextWord: nextWord)

                // MARK: Bitwise & Shifts
                case .bitwiseAnd:
                    emitBinaryBitwise(.and, insn: insn, index: index, rhsIsConst: false, nextWord: nextWord)
                case .bitwiseAndNumber:
                    emitBinaryBitwise(.and, insn: insn, index: index, rhsIsConst: true, nextWord: nextWord)
                case .bitwiseOr:
                    emitBinaryBitwise(.or, insn: insn, index: index, rhsIsConst: false, nextWord: nextWord)
                case .bitwiseOrNumber:
                    emitBinaryBitwise(.or, insn: insn, index: index, rhsIsConst: true, nextWord: nextWord)
                case .bitwiseXor:
                    emitBinaryBitwise(.xor, insn: insn, index: index, rhsIsConst: false, nextWord: nextWord)
                case .bitwiseXorNumber:
                    emitBinaryBitwise(.xor, insn: insn, index: index, rhsIsConst: true, nextWord: nextWord)
                case .leftShift:
                    emitBinaryBitwise(
                        .leftShift,
                        insn: insn,
                        index: index,
                        rhsIsConst: false,
                        nextWord: nextWord
                    )
                case .leftShiftNumber:
                    emitBinaryBitwise(
                        .leftShift,
                        insn: insn,
                        index: index,
                        rhsIsConst: true,
                        nextWord: nextWord
                    )
                case .rightShift:
                    emitBinaryBitwise(
                        .rightShift,
                        insn: insn,
                        index: index,
                        rhsIsConst: false,
                        nextWord: nextWord
                    )
                case .rightShiftNumber:
                    emitBinaryBitwise(
                        .rightShift,
                        insn: insn,
                        index: index,
                        rhsIsConst: true,
                        nextWord: nextWord
                    )
                case .unsignedRightShift:
                    emitBinaryBitwise(
                        .unsignedRightShift,
                        insn: insn,
                        index: index,
                        rhsIsConst: false,
                        nextWord: nextWord
                    )
                case .unsignedRightShiftNumber:
                    emitBinaryBitwise(
                        .unsignedRightShift,
                        insn: insn,
                        index: index,
                        rhsIsConst: true,
                        nextWord: nextWord
                    )
                case .bitwiseNot:
                    emitBitwiseNot(insn, index: index, nextWord: nextWord)

                // MARK: Comparisons
                case .less:
                    emitCompare(cond: .mi, insn: insn, nextWord: nextWord)
                case .greater:
                    emitCompare(cond: .gt, insn: insn, nextWord: nextWord)
                case .lessOrEqual:
                    emitCompare(cond: .ls, insn: insn, nextWord: nextWord)
                case .greaterOrEqual:
                    emitCompare(cond: .ge, insn: insn, nextWord: nextWord)
                case .strictlyEqual:
                    emitCompare(cond: .eq, insn: insn, nextWord: nextWord)
                case .strictlyNotEqual:
                    emitCompare(cond: .ne, insn: insn, nextWord: nextWord)

                // MARK: Branches
                case .jump:
                    flushAndInvalidateBlockCache()
                    let targetWord = insn.start + Int(insn.operands[0].word)
                    asm.b(targetLabel(forWord: targetWord))

                case .jumpIfTrue:
                    emitJumpIfTruth(insn, jumpOnTrue: true, nextWord: nextWord)
                case .jumpIfFalse:
                    emitJumpIfTruth(insn, jumpOnTrue: false, nextWord: nextWord)

                case .jumpIfNullish:
                    emitJumpIfNullish(insn, jumpOnNullish: true)
                case .jumpIfNotNullish:
                    emitJumpIfNullish(insn, jumpOnNullish: false)
                case .jumpIfNotUndefined:
                    emitJumpIfNotUndefined(insn)

                // NaN-safe ARM64 fcmp condition codes:
                //   <  = .mi, !(<)  = .pl
                //   <= = .ls, !(<=) = .hi
                //   >  = .gt, !(>)  = .le
                //   >= = .ge, !(>=) = .lt
                //   == = .eq, !=    = .ne
                case .jumpIfLess:
                    emitCompareJump(cond: .mi, insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .jumpIfNotLess:
                    emitCompareJump(cond: .pl, insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .jumpIfGreater:
                    emitCompareJump(cond: .gt, insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .jumpIfNotGreater:
                    emitCompareJump(cond: .le, insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .jumpIfLessOrEqual:
                    emitCompareJump(cond: .ls, insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .jumpIfNotLessOrEqual:
                    emitCompareJump(cond: .hi, insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .jumpIfGreaterOrEqual:
                    emitCompareJump(cond: .ge, insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .jumpIfNotGreaterOrEqual:
                    emitCompareJump(cond: .lt, insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .jumpIfStrictlyEqual:
                    emitCompareJump(cond: .eq, insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .jumpIfStrictlyNotEqual:
                    emitCompareJump(cond: .ne, insn: insn, rhsIsConst: false, nextWord: nextWord)

                case .jumpIfLessNumber:
                    emitCompareJump(cond: .mi, insn: insn, rhsIsConst: true, nextWord: nextWord)
                case .jumpIfNotLessNumber:
                    emitCompareJump(cond: .pl, insn: insn, rhsIsConst: true, nextWord: nextWord)
                case .jumpIfGreaterNumber:
                    emitCompareJump(cond: .gt, insn: insn, rhsIsConst: true, nextWord: nextWord)
                case .jumpIfNotGreaterNumber:
                    emitCompareJump(cond: .le, insn: insn, rhsIsConst: true, nextWord: nextWord)
                case .jumpIfLessOrEqualNumber:
                    emitCompareJump(cond: .ls, insn: insn, rhsIsConst: true, nextWord: nextWord)
                case .jumpIfNotLessOrEqualNumber:
                    emitCompareJump(cond: .hi, insn: insn, rhsIsConst: true, nextWord: nextWord)
                case .jumpIfGreaterOrEqualNumber:
                    emitCompareJump(cond: .ge, insn: insn, rhsIsConst: true, nextWord: nextWord)
                case .jumpIfNotGreaterOrEqualNumber:
                    emitCompareJump(cond: .lt, insn: insn, rhsIsConst: true, nextWord: nextWord)
                case .jumpIfStrictlyEqualNumber:
                    emitCompareJump(cond: .eq, insn: insn, rhsIsConst: true, nextWord: nextWord)
                case .jumpIfStrictlyNotEqualNumber:
                    emitCompareJump(cond: .ne, insn: insn, rhsIsConst: true, nextWord: nextWord)

                // MARK: Switches & Loops
                case .switchInteger:
                    emitSwitchInteger(insn)
                case .loop:
                    emitLoop(insn)

                // MARK: Variables
                case .getVariable:
                    flushAndInvalidateBlockCache()
                    emitGetVariable(insn, nextWord: nextWord)
                case .setVariable:
                    flushAndInvalidateBlockCache()
                    emitSetVariable(insn, nextWord: nextWord)
                case .getCallVariable:
                    flushAndInvalidateBlockCache()
                    emitGetCallVariable(insn, nextWord: nextWord)
                case .resolveVariable:
                    flushAndInvalidateBlockCache()
                    emitResolveVariable(insn, nextWord: nextWord)
                case .resolveAndGetVariable:
                    flushAndInvalidateBlockCache()
                    emitResolveAndGetVariable(insn, nextWord: nextWord)
                case .setResolvedVariable:
                    flushAndInvalidateBlockCache()
                    emitSetResolvedVariable(insn, nextWord: nextWord)
                case .incrementVariable:
                    flushAndInvalidateBlockCache()
                    emitUpdateVariable(insn, isIncrement: true, post: false, nextWord: nextWord)
                case .postIncrementVariable:
                    flushAndInvalidateBlockCache()
                    emitUpdateVariable(insn, isIncrement: true, post: true, nextWord: nextWord)
                case .decrementVariable:
                    flushAndInvalidateBlockCache()
                    emitUpdateVariable(insn, isIncrement: false, post: false, nextWord: nextWord)
                case .postDecrementVariable:
                    flushAndInvalidateBlockCache()
                    emitUpdateVariable(insn, isIncrement: false, post: true, nextWord: nextWord)

                // MARK: Property & Array ICs
                case .getNamed:
                    flushAndInvalidateBlockCache()
                    emitGetNamed(insn, nextWord: nextWord)
                case .getLength:
                    flushAndInvalidateBlockCache()
                    emitGetLength(insn, nextWord: nextWord)
                case .setNamed:
                    flushAndInvalidateBlockCache()
                    emitSetNamed(insn, nextWord: nextWord)
                case .getElement:
                    flushAndInvalidateBlockCache()
                    emitGetElement(insn, nextWord: nextWord)
                case .setElement:
                    flushAndInvalidateBlockCache()
                    emitSetElement(insn, nextWord: nextWord)
                case .iteratorNext, .iteratorValue:
                    flushAndInvalidateBlockCache()
                    emitIteratorArrayStep(insn, nextWord: nextWord)
                case .iteratorClose:
                    flushAndInvalidateBlockCache()
                    emitIteratorClose(insn)
                case .getIterator:
                    flushAndInvalidateBlockCache()
                    emitTryPCHelper(insn, helperOffset: getIteratorOffset)
                case .forInStart:
                    flushAndInvalidateBlockCache()
                    emitTryPCHelper(insn, helperOffset: forInStartOffset)
                case .forInNext:
                    flushAndInvalidateBlockCache()
                    emitForInNext(insn)
                case .requireObject:
                    flushAndInvalidateBlockCache()
                    emitRequireObject(insn, nextWord: nextWord)
                case .checkThis:
                    flushAndInvalidateBlockCache()
                    emitCheckThis(insn, nextWord: nextWord)
                case .endFinally:
                    flushAndInvalidateBlockCache()
                    emitEndFinally(insn, nextWord: nextWord)

                // MARK: Literals & Scopes (in-place direct C-ABI helpers)
                case .newObject:
                    flushAndInvalidateBlockCache()
                    emitVoidPCHelper(insn, helperOffset: newObjectOffset)
                case .newArray:
                    flushAndInvalidateBlockCache()
                    emitVoidPCHelper(insn, helperOffset: newArrayOffset)
                case .appendElements:
                    flushAndInvalidateBlockCache()
                    emitVoidPCHelper(insn, helperOffset: appendElementsOffset)
                case .appendSpread:
                    flushAndInvalidateBlockCache()
                    emitTryPCHelper(insn, helperOffset: appendSpreadOffset)
                case .newObjectFromPlan:
                    flushAndInvalidateBlockCache()
                    emitVoidPCHelper(insn, helperOffset: newObjectFromPlanOffset)
                case .newFunction:
                    flushAndInvalidateBlockCache()
                    emitVoidPCHelper(insn, helperOffset: newFunctionOffset)
                case .pushScope:
                    flushAndInvalidateBlockCache()
                    emitVoidPCHelper(insn, helperOffset: pushScopeOffset)
                case .popScope:
                    flushAndInvalidateBlockCache()
                    emitVoidFrameHelper(helperOffset: popScopeOffset)
                case .copyScope:
                    flushAndInvalidateBlockCache()
                    emitVoidFrameHelper(helperOffset: copyScopeOffset)
                case .templateObject:
                    flushAndInvalidateBlockCache()
                    emitVoidPCHelper(insn, helperOffset: templateObjectOffset)
                case .appendSubstitution:
                    flushAndInvalidateBlockCache()
                    emitTryPCHelper(insn, helperOffset: appendSubstitutionOffset)

                // MARK: Calls & Return
                case .call:
                    flushAndInvalidateBlockCache()
                    emitCall(insn, isMethod: false, nextWord: nextWord)
                case .callMethod:
                    flushAndInvalidateBlockCache()
                    emitCall(insn, isMethod: true, nextWord: nextWord)
                case .callNamed:
                    flushAndInvalidateBlockCache()
                    emitCallNamed(insn, nextWord: nextWord)
                case .applyElements:
                    flushAndInvalidateBlockCache()
                    emitApplyElements(insn, nextWord: nextWord)
                case .callWithSpread:
                    flushAndInvalidateBlockCache()
                    emitCallWithSpread(insn, nextWord: nextWord)
                case .return:
                    emitReturn(insn)

                // MARK: Fallback for all other opcodes
                default:
                    flushAndInvalidateBlockCache()
                    emitPerformOneCall(
                        wordIndex: insn.start,
                        continueWordIndex: nextWord,
                        continueLabel: nil,
                        fallthroughOnContinue: true
                    )
                }
            }

            // MARK: - Instruction Emitters

            private mutating func emitLoadConstant(_ insn: JSInstruction, index: Int, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let constOffset = Int(insn.operands[1].word)
                let stride = jitOffsets.valueWords.stride
                let constIndex = constOffset / stride
                if constOffset >= 0 && constOffset % stride == 0 && constIndex < code.constantCount {
                    let constantWords = (code.constants + constIndex).words.pointee
                    if constantWords.tag == JSValueWords.numberTag {
                        ensurePlainDstPreservingCache(offset: dst)
                        let prepared = prepareFPResult(dst: dst, index: index, pin1: nil, pin2: nil)
                        if let pConst = promotedConstFPReg(forBits: constantWords.payload.bitPattern) {
                            if prepared.reg != pConst {
                                asm.fmov(prepared.reg, pConst)
                            }
                        } else {
                            loadFP(prepared.reg, base: Self.rConsts, offset: constOffset)
                        }
                        commitFPResult(dst: dst, prepared: prepared)
                        return
                    }
                    if constantWords.isPlain {
                        blockCache.discardReg(dst)
                        blockCache.clearNumberStatus(dst)
                        ensurePlainDstPreservingCache(offset: dst)
                        if constantWords.tag < JSValueWords.otherTags {
                            load64(.x11, base: Self.rConsts, offset: constOffset)
                            store64(.x11, base: Self.rRegs, offset: dst)
                            if constantWords.tag == 0 {
                                store8(.xzr, base: Self.rRegs, offset: dst + tagOffset)
                            } else {
                                asm.movz(.x12, UInt16(constantWords.tag), width: .w32)
                                store8(.x12, base: Self.rRegs, offset: dst + tagOffset)
                            }
                        } else {
                            copy15Bytes(
                                srcBase: Self.rConsts,
                                srcOffset: constOffset,
                                dstBase: Self.rRegs,
                                dstOffset: dst
                            )
                        }
                        return
                    }
                }
                flushAndInvalidateBlockCache()
                emitCopyValue(
                    srcBase: Self.rConsts,
                    srcOffset: constOffset,
                    dstBase: Self.rRegs,
                    dstOffset: dst
                )
            }

            private mutating func emitMove(_ insn: JSInstruction, index: Int, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let src = Int(insn.operands[1].word)
                if dst == src { return }

                // Fast path when `src` is known numeric (promoted or in BlockCache).
                if isKnownNumber(src) {
                    ensurePlainDstPreservingCache(offset: dst)
                    let dSrc = loadNumberFP(src, scratch: .d0, cacheIfLoaded: false)
                    let prepared = prepareFPResult(dst: dst, index: index, pin1: dSrc, pin2: nil)
                    if prepared.reg != dSrc {
                        asm.fmov(prepared.reg, dSrc)
                    }
                    commitFPResult(dst: dst, prepared: prepared)
                    return
                }

                // Promoted destination with unverified source: guard source is number or bail out.
                if let pDst = promotedFPReg(for: dst) {
                    let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                    guardIsNumber(base: Self.rRegs, offset: src, slow: slow)
                    loadFP(pDst, base: Self.rRegs, offset: src)
                    if let iSlot = blockCache.int32SlotIndex(for: dst) {
                        blockCache.int32Slots[iSlot].regOffset = -1
                        blockCache.int32Slots[iSlot].dirty = false
                        blockCache.int32Slots[iSlot].exactInt32 = false
                    }
                    return
                }

                flushAndInvalidateBlockCache()
                emitCopyValue(
                    srcBase: Self.rRegs,
                    srcOffset: src,
                    dstBase: Self.rRegs,
                    dstOffset: dst
                )
            }

            private mutating func emitBinaryFP(
                _ kind: BinaryFPKind,
                insn: JSInstruction,
                index: Int,
                rhsIsConst: Bool,
                nextWord: Int?
            ) {
                let dst = Int(insn.operands[0].word)
                let lhs = Int(insn.operands[1].word)
                let rhs = Int(insn.operands[2].word)
                let needSlow = !isKnownNumber(lhs) || (!rhsIsConst && !isKnownNumber(rhs))
                let slow = needSlow ? addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord) : nil

                if let slow {
                    guardRegIsNumber(lhs, slow: slow)
                    if !rhsIsConst {
                        guardRegIsNumber(rhs, slow: slow)
                    }
                }
                // All slow branches have passed: safe to ensure dst is plain and allocate cache slots.
                if dst != lhs && (rhsIsConst || dst != rhs) {
                    ensurePlainDstPreservingCache(offset: dst)
                }

                let cacheLhs = cachingEnabled && dst != lhs && isReadLaterInBlock(lhs, after: index)
                let dLhs = loadNumberFP(lhs, scratch: .d0, pin: nil, cacheIfLoaded: cacheLhs)
                let dRhs: ARM64FPReg
                if rhsIsConst {
                    dRhs = loadConstFP(rhs, into: .d1)
                } else {
                    let cacheRhs = cachingEnabled && dst != rhs && isReadLaterInBlock(rhs, after: index)
                    dRhs = loadNumberFP(rhs, scratch: .d1, pin: dLhs, cacheIfLoaded: cacheRhs)
                }
                let prepared = prepareFPResult(dst: dst, index: index, pin1: dLhs, pin2: dRhs)
                switch kind {
                case .add: asm.fadd(prepared.reg, dLhs, dRhs)
                case .subtract: asm.fsub(prepared.reg, dLhs, dRhs)
                case .multiply: asm.fmul(prepared.reg, dLhs, dRhs)
                case .divide: asm.fdiv(prepared.reg, dLhs, dRhs)
                }
                commitFPResult(dst: dst, prepared: prepared)
            }

            private mutating func emitRemainder(
                insn: JSInstruction,
                index: Int,
                rhsIsConst: Bool,
                nextWord: Int?
            ) {
                let dst = Int(insn.operands[0].word)
                let lhs = Int(insn.operands[1].word)
                let rhs = Int(insn.operands[2].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)

                guardRegIsNumber(lhs, slow: slow)
                if !rhsIsConst {
                    guardRegIsNumber(rhs, slow: slow)
                }

                let dLhs = loadNumberFP(lhs, scratch: .d0, cacheIfLoaded: false)
                asm.fcvtzs(.x0, dLhs, width: .w32)
                asm.cmp(.x0, imm12: 0, width: .w32)
                emitBranch(.le, to: slow)
                asm.scvtf(.d2, .x0, width: .w32)
                asm.fcmp(dLhs, .d2)
                emitBranch(.ne, to: slow)

                if rhsIsConst {
                    let stride = jitOffsets.valueWords.stride
                    let constIndex = rhs / stride
                    if rhs >= 0 && rhs % stride == 0 && constIndex < code.constantCount,
                        let divisor = Int32(exactly: (code.constants + constIndex).words.pointee.payload),
                        divisor > 0
                    {
                        asm.movImmediate(.x1, UInt64(UInt32(bitPattern: divisor)))
                    } else {
                        loadFP(.d1, base: Self.rConsts, offset: rhs)
                        asm.fcvtzs(.x1, .d1, width: .w32)
                        asm.cmp(.x1, imm12: 0, width: .w32)
                        emitBranch(.le, to: slow)
                        asm.scvtf(.d2, .x1, width: .w32)
                        asm.fcmp(.d1, .d2)
                        emitBranch(.ne, to: slow)
                    }
                } else {
                    let dRhs = loadNumberFP(rhs, scratch: .d1, cacheIfLoaded: false)
                    asm.fcvtzs(.x1, dRhs, width: .w32)
                    asm.cmp(.x1, imm12: 0, width: .w32)
                    emitBranch(.le, to: slow)
                    asm.scvtf(.d2, .x1, width: .w32)
                    asm.fcmp(dRhs, .d2)
                    emitBranch(.ne, to: slow)
                }

                // All slow branches have passed: compute positive integer remainder.
                asm.udiv(.x2, .x0, .x1, width: .w32)
                asm.msub(.x0, .x2, .x1, .x0, width: .w32)
                if dst != lhs && (rhsIsConst || dst != rhs) {
                    ensurePlainDstPreservingCache(offset: dst, extraLiveGPRs: [.x0])
                }
                let prepared = prepareFPResult(dst: dst, index: index, pin1: nil, pin2: nil)
                asm.scvtf(prepared.reg, .x0, width: .w32)
                commitFPResult(dst: dst, prepared: prepared)
            }

            private mutating func emitPower(_ insn: JSInstruction, index: Int, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let lhs = Int(insn.operands[1].word)
                let rhs = Int(insn.operands[2].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)

                guardRegIsNumber(lhs, slow: slow)
                guardRegIsNumber(rhs, slow: slow)
                if dst != lhs && dst != rhs && !isKnownPlain(dst) {
                    guardIsPlain(base: Self.rRegs, offset: dst, slow: slow)
                    if cachingEnabled { blockCache.markPlain(dst) }
                }

                // Fast paths for exact exponents 1.0 (`x ** 1 === x`), 2.0 (`x ** 2 === x * x`),
                // and ±0.0 (`x ** ±0 === 1.0`). All three match ECMA-262 for NaN, ±0, and ±Infinity.
                let dLhs = loadNumberFP(lhs, scratch: .d0, cacheIfLoaded: false)
                let dRhs = loadNumberFP(rhs, scratch: .d1, pin: dLhs, cacheIfLoaded: false)

                let checkTwo = asm.makeLabel()
                let checkZero = asm.makeLabel()
                let done = asm.makeLabel()

                let dOne = loadOneFP(into: .d2)
                asm.fcmp(dRhs, dOne)
                asm.b(.ne, checkTwo)
                if dLhs != .d0 { asm.fmov(.d0, dLhs) }
                asm.b(done)

                asm.bind(checkTwo)
                asm.movz(.x9, 0x4000, shift: 48)  // IEEE-754 2.0
                asm.fmov(.d2, .x9)
                asm.fcmp(dRhs, .d2)
                asm.b(.ne, checkZero)
                asm.fmul(.d0, dLhs, dLhs)
                asm.b(done)

                asm.bind(checkZero)
                asm.fcmpZero(dRhs)
                emitBranch(.ne, to: slow)
                let dOneZero = loadOneFP(into: .d0)
                if dOneZero != .d0 { asm.fmov(.d0, dOneZero) }

                asm.bind(done)
                let prepared = prepareFPResult(dst: dst, index: index, pin1: nil, pin2: nil)
                if prepared.reg != .d0 {
                    asm.fmov(prepared.reg, .d0)
                }
                commitFPResult(dst: dst, prepared: prepared)
            }

            private mutating func emitNegate(_ insn: JSInstruction, index: Int, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let src = Int(insn.operands[1].word)
                if !isKnownNumber(src) {
                    let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                    guardRegIsNumber(src, slow: slow)
                }
                if dst != src {
                    ensurePlainDstPreservingCache(offset: dst)
                }
                let cacheSrc = cachingEnabled && dst != src && isReadLaterInBlock(src, after: index)
                let dSrc = loadNumberFP(src, scratch: .d0, cacheIfLoaded: cacheSrc)
                let prepared = prepareFPResult(dst: dst, index: index, pin1: dSrc, pin2: nil)
                asm.fneg(prepared.reg, dSrc)
                commitFPResult(dst: dst, prepared: prepared)
            }

            private mutating func emitToNumber(_ insn: JSInstruction, index: Int, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let src = Int(insn.operands[1].word)
                if !isKnownNumber(src) {
                    let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                    guardRegIsNumber(src, slow: slow)
                }
                if dst != src {
                    ensurePlainDstPreservingCache(offset: dst)
                    let cacheSrc = cachingEnabled && isReadLaterInBlock(src, after: index)
                    let dSrc = loadNumberFP(src, scratch: .d0, cacheIfLoaded: cacheSrc)
                    let prepared = prepareFPResult(dst: dst, index: index, pin1: dSrc, pin2: nil)
                    if prepared.reg != dSrc {
                        asm.fmov(prepared.reg, dSrc)
                    }
                    commitFPResult(dst: dst, prepared: prepared)
                }
            }

            private mutating func emitIncDec(
                _ insn: JSInstruction,
                index: Int,
                isIncrement: Bool,
                post: Bool,
                nextWord: Int?
            ) {
                let dst = Int(insn.operands[0].word)
                let target = post ? Int(insn.operands[1].word) : dst
                if !isKnownNumber(target) {
                    let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                    guardRegIsNumber(target, slow: slow)
                }

                // `x = x++` / `x = x--`: once `x` is verified numeric, the result is its unchanged old value.
                if post && dst == target {
                    return
                }
                if post && dst != target {
                    ensurePlainDstPreservingCache(offset: dst)
                }

                let dOld = loadNumberFP(target, scratch: .d0, cacheIfLoaded: false)
                let dOne = loadOneFP(into: .d1)

                if post {
                    // Save old value in `.d2` before updating `target`, then commit both.
                    asm.fmov(.d2, dOld)
                    let targetPrepared = prepareFPResult(
                        dst: target,
                        index: index,
                        pin1: dOld,
                        pin2: dOne
                    )
                    if isIncrement {
                        asm.fadd(targetPrepared.reg, dOld, dOne)
                    } else {
                        asm.fsub(targetPrepared.reg, dOld, dOne)
                    }
                    commitFPResult(dst: target, prepared: targetPrepared)

                    let dstPrepared = prepareFPResult(
                        dst: dst,
                        index: index,
                        pin1: targetPrepared.reg,
                        pin2: nil
                    )
                    asm.fmov(dstPrepared.reg, .d2)
                    commitFPResult(dst: dst, prepared: dstPrepared)
                } else {
                    let targetPrepared = prepareFPResult(
                        dst: target,
                        index: index,
                        pin1: dOld,
                        pin2: dOne
                    )
                    if isIncrement {
                        asm.fadd(targetPrepared.reg, dOld, dOne)
                    } else {
                        asm.fsub(targetPrepared.reg, dOld, dOne)
                    }
                    commitFPResult(dst: target, prepared: targetPrepared)
                }
            }

            private mutating func emitNot(_ insn: JSInstruction, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let src = Int(insn.operands[1].word)

                if isKnownNumber(src) {
                    let dSrc = loadNumberFP(src, scratch: .d0, cacheIfLoaded: false)
                    if dst != src {
                        ensurePlainDstPreservingCache(offset: dst)
                    }
                    blockCache.discardReg(dst)
                    blockCache.clearNumberStatus(dst)
                    let isFalsy = asm.makeLabel()
                    let done = asm.makeLabel()
                    asm.fcmpZero(dSrc)
                    asm.b(.eq, isFalsy)
                    asm.b(.vs, isFalsy)
                    storeBooleanConstant(false, base: Self.rRegs, offset: dst)
                    asm.b(done)
                    asm.bind(isFalsy)
                    storeBooleanConstant(true, base: Self.rRegs, offset: dst)
                    asm.bind(done)
                    return
                }

                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                let checkBool = asm.makeLabel()
                let checkNullish = asm.makeLabel()
                let isFalsy = asm.makeLabel()
                let isTruthy = asm.makeLabel()
                let done = asm.makeLabel()

                if !isKnownPlain(dst) {
                    guardIsPlain(base: Self.rRegs, offset: dst, slow: slow)
                }

                load8(.x9, base: Self.rRegs, offset: src + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                asm.b(.ne, checkBool)

                loadFP(.d0, base: Self.rRegs, offset: src)
                asm.fcmpZero(.d0)
                asm.b(.eq, isFalsy)
                asm.b(.vs, isFalsy)
                asm.b(isTruthy)

                asm.bind(checkBool)
                asm.cbnz(.x9, checkNullish, width: .w32)
                load8(.x10, base: Self.rRegs, offset: src)
                asm.cbz(.x10, isFalsy, width: .w32)
                asm.b(isTruthy)

                asm.bind(checkNullish)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.undefinedTag), width: .w32)
                emitBranch(.lo, to: slow)

                asm.bind(isFalsy)
                storeBooleanConstant(true, base: Self.rRegs, offset: dst)
                asm.b(done)

                asm.bind(isTruthy)
                storeBooleanConstant(false, base: Self.rRegs, offset: dst)

                asm.bind(done)
                blockCache.discardReg(dst)
                blockCache.clearNumberStatus(dst)
                if cachingEnabled { blockCache.markPlain(dst) }
            }

            private mutating func emitBinaryBitwise(
                _ kind: BinaryBitwiseKind,
                insn: JSInstruction,
                index: Int,
                rhsIsConst: Bool,
                nextWord: Int?
            ) {
                let dst = Int(insn.operands[0].word)
                let lhs = Int(insn.operands[1].word)
                let rhs = Int(insn.operands[2].word)

                // Check whether RHS is a compile-time known constant integer.
                var constInt: Int32? = nil
                if rhsIsConst {
                    let stride = jitOffsets.valueWords.stride
                    let constIndex = rhs / stride
                    if rhs >= 0 && rhs % stride == 0 && constIndex < code.constantCount {
                        constInt = JSNumber.toInt32((code.constants + constIndex).words.pointee.payload)
                    }
                }

                let lhsCachedInt = blockCache.int32SlotIndex(for: lhs) != nil
                let rhsCachedInt =
                    rhsIsConst ? (constInt != nil) : (blockCache.int32SlotIndex(for: rhs) != nil)
                let needSlow = !lhsCachedInt || !rhsCachedInt
                let slow = needSlow ? addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord) : nil

                // Step 1: All type & exact-Int64 guards BEFORE any cache mutation or eviction.
                if let slow {
                    guardRegIsNumber(lhs, slow: slow)
                    if !rhsIsConst {
                        guardRegIsNumber(rhs, slow: slow)
                    }
                }

                let lhsRes: (reg: ARM64Reg, wasCached: Bool)
                if let slow {
                    lhsRes = loadInt32Raw(lhs, scratch: .x0, slow: slow)
                } else {
                    let iSlot = blockCache.int32SlotIndex(for: lhs)!
                    blockCache.clock += 1
                    blockCache.int32Slots[iSlot].lastUse = blockCache.clock
                    lhsRes = (BlockCache.int32Reg(for: iSlot), true)
                }

                var rhsReg: ARM64Reg = .x1
                var rhsWasCached = true
                if !rhsIsConst {
                    if let slow {
                        let r = loadInt32Raw(rhs, scratch: .x1, slow: slow)
                        rhsReg = r.reg
                        rhsWasCached = r.wasCached
                    } else {
                        let iSlot = blockCache.int32SlotIndex(for: rhs)!
                        blockCache.clock += 1
                        blockCache.int32Slots[iSlot].lastUse = blockCache.clock
                        rhsReg = BlockCache.int32Reg(for: iSlot)
                        rhsWasCached = true
                    }
                } else if constInt == nil {
                    // Fallback for out-of-range constant offset (defensive).
                    loadFP(.d1, base: Self.rConsts, offset: rhs)
                    asm.fcvtzs(.x1, .d1, width: .x64)
                    asm.cmn(.x1, imm12: 1, width: .x64)
                    emitBranch(.vs, to: slow!)
                    asm.scvtf(.d2, .x1, width: .x64)
                    asm.fcmp(.d1, .d2)
                    emitBranch(.ne, to: slow!)
                }

                // Step 2: All slow branches have passed! Safe to ensure plain dst & allocate Int32 cache.
                var extraLive: [ARM64Reg] = []
                if !lhsRes.wasCached { extraLive.append(lhsRes.reg) }
                if !rhsIsConst && !rhsWasCached { extraLive.append(rhsReg) }
                if dst != lhs && (rhsIsConst || dst != rhs) {
                    ensurePlainDstPreservingCache(offset: dst, extraLiveGPRs: extraLive)
                }

                var finalLhs = lhsRes.reg
                if !lhsRes.wasCached && cachingEnabled && dst != lhs && isReadLaterInBlock(lhs, after: index)
                {
                    finalLhs = cacheConvertedInt32(lhs, from: lhsRes.reg, pin1: rhsReg)
                }
                var finalRhs = rhsReg
                if !rhsIsConst && !rhsWasCached && cachingEnabled && dst != rhs && rhs != lhs
                    && isReadLaterInBlock(rhs, after: index)
                {
                    finalRhs = cacheConvertedInt32(rhs, from: rhsReg, pin1: finalLhs)
                }

                // Choose destination GPR: keep in `x3..x8` if read later in this basic block!
                let keepInInt32Cache = cachingEnabled && isReadLaterInBlock(dst, after: index)
                let dstSlot: Int? =
                    keepInInt32Cache
                    ? allocInt32Slot(for: dst, pin1: finalLhs, pin2: rhsIsConst ? nil : finalRhs)
                    : nil
                let dstReg: ARM64Reg = dstSlot.map { BlockCache.int32Reg(for: $0) } ?? .x0

                // Emit the bitwise/shift operation (using immediate encodings whenever possible).
                if let cInt = constInt {
                    let bits = UInt64(UInt32(bitPattern: cInt))
                    switch kind {
                    case .and:
                        if ARM64Assembler.encodeLogicalImmediate(bits, width: .w32) != nil {
                            asm.and(dstReg, finalLhs, bitmask: bits, width: .w32)
                        } else {
                            asm.movImmediate(.x1, bits)
                            asm.and(dstReg, finalLhs, .x1, width: .w32)
                        }
                    case .or:
                        if ARM64Assembler.encodeLogicalImmediate(bits, width: .w32) != nil {
                            asm.orr(dstReg, finalLhs, bitmask: bits, width: .w32)
                        } else {
                            asm.movImmediate(.x1, bits)
                            asm.orr(dstReg, finalLhs, .x1, width: .w32)
                        }
                    case .xor:
                        if ARM64Assembler.encodeLogicalImmediate(bits, width: .w32) != nil {
                            asm.eor(dstReg, finalLhs, bitmask: bits, width: .w32)
                        } else {
                            asm.movImmediate(.x1, bits)
                            asm.eor(dstReg, finalLhs, .x1, width: .w32)
                        }
                    case .leftShift:
                        let shift = Int(UInt32(bitPattern: cInt) & 31)
                        if shift == 0 {
                            asm.mov(dstReg, finalLhs, width: .w32)
                        } else {
                            asm.lsl(dstReg, finalLhs, shift: shift, width: .w32)
                        }
                    case .rightShift:
                        let shift = Int(UInt32(bitPattern: cInt) & 31)
                        if shift == 0 {
                            asm.mov(dstReg, finalLhs, width: .w32)
                        } else {
                            asm.asr(dstReg, finalLhs, shift: shift, width: .w32)
                        }
                    case .unsignedRightShift:
                        let shift = Int(UInt32(bitPattern: cInt) & 31)
                        if shift == 0 {
                            // Writing 32-bit `dstReg` always zero-extends to 64 bits (range 0...0xFFFF_FFFF).
                            asm.mov(dstReg, finalLhs, width: .w32)
                        } else {
                            asm.lsr(dstReg, finalLhs, shift: shift, width: .w32)
                        }
                    }
                } else {
                    switch kind {
                    case .and: asm.and(dstReg, finalLhs, finalRhs, width: .w32)
                    case .or: asm.orr(dstReg, finalLhs, finalRhs, width: .w32)
                    case .xor: asm.eor(dstReg, finalLhs, finalRhs, width: .w32)
                    case .leftShift: asm.lsl(dstReg, finalLhs, finalRhs, width: .w32)
                    case .rightShift: asm.asr(dstReg, finalLhs, finalRhs, width: .w32)
                    case .unsignedRightShift: asm.lsr(dstReg, finalLhs, finalRhs, width: .w32)
                    }
                }

                // Commit result: invalidate any stale volatile FP cache for `dst`.
                if let fSlot = blockCache.fpSlotIndex(for: dst) {
                    blockCache.fpSlots[fSlot].regOffset = -1
                    blockCache.fpSlots[fSlot].dirty = false
                }
                let resultKind: Int32CacheKind = kind == .unsignedRightShift ? .unsigned : .signed
                let scvtfWidth: ARM64Width = kind == .unsignedRightShift ? .x64 : .w32
                if let slot = dstSlot {
                    blockCache.int32Slots[slot].kind = resultKind
                    blockCache.int32Slots[slot].exactInt32 = (kind != .unsignedRightShift)
                    blockCache.int32Slots[slot].dirty = true
                    blockCache.markNumber(dst, tagInMemory: false)
                } else {
                    if let iSlot = blockCache.int32SlotIndex(for: dst) {
                        blockCache.int32Slots[iSlot].regOffset = -1
                        blockCache.int32Slots[iSlot].dirty = false
                        blockCache.int32Slots[iSlot].exactInt32 = false
                    }
                    if let pReg = promotedFPReg(for: dst) {
                        asm.scvtf(pReg, dstReg, width: scvtfWidth)
                    } else {
                        asm.scvtf(.d0, dstReg, width: scvtfWidth)
                        let needTag = !blockCache.isTagInMemoryNumber(dst)
                        storeNumber(.d0, base: Self.rRegs, offset: dst, writeTag: needTag)
                        if cachingEnabled {
                            blockCache.markNumber(dst, tagInMemory: true)
                        }
                    }
                }
            }

            private mutating func emitBitwiseNot(_ insn: JSInstruction, index: Int, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let src = Int(insn.operands[1].word)
                let srcCached = blockCache.int32SlotIndex(for: src) != nil
                let slow = srcCached ? nil : addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)

                if let slow {
                    guardRegIsNumber(src, slow: slow)
                }
                let srcRes: (reg: ARM64Reg, wasCached: Bool)
                if let slow {
                    srcRes = loadInt32Raw(src, scratch: .x0, slow: slow)
                } else {
                    let iSlot = blockCache.int32SlotIndex(for: src)!
                    blockCache.clock += 1
                    blockCache.int32Slots[iSlot].lastUse = blockCache.clock
                    srcRes = (BlockCache.int32Reg(for: iSlot), true)
                }

                if dst != src {
                    ensurePlainDstPreservingCache(
                        offset: dst,
                        extraLiveGPRs: srcRes.wasCached ? [] : [srcRes.reg]
                    )
                }
                var finalSrc = srcRes.reg
                if !srcRes.wasCached && cachingEnabled && dst != src && isReadLaterInBlock(src, after: index)
                {
                    finalSrc = cacheConvertedInt32(src, from: srcRes.reg)
                }

                let keepInInt32Cache = cachingEnabled && isReadLaterInBlock(dst, after: index)
                let dstSlot: Int? = keepInInt32Cache ? allocInt32Slot(for: dst, pin1: finalSrc) : nil
                let dstReg: ARM64Reg = dstSlot.map { BlockCache.int32Reg(for: $0) } ?? .x0

                asm.mvn(dstReg, finalSrc, width: .w32)

                if let fSlot = blockCache.fpSlotIndex(for: dst) {
                    blockCache.fpSlots[fSlot].regOffset = -1
                    blockCache.fpSlots[fSlot].dirty = false
                }
                if let slot = dstSlot {
                    blockCache.int32Slots[slot].kind = .signed
                    blockCache.int32Slots[slot].exactInt32 = true
                    blockCache.int32Slots[slot].dirty = true
                    blockCache.markNumber(dst, tagInMemory: false)
                } else {
                    if let iSlot = blockCache.int32SlotIndex(for: dst) {
                        blockCache.int32Slots[iSlot].regOffset = -1
                        blockCache.int32Slots[iSlot].dirty = false
                        blockCache.int32Slots[iSlot].exactInt32 = false
                    }
                    if let pReg = promotedFPReg(for: dst) {
                        asm.scvtf(pReg, dstReg, width: .w32)
                    } else {
                        asm.scvtf(.d0, dstReg, width: .w32)
                        let needTag = !blockCache.isTagInMemoryNumber(dst)
                        storeNumber(.d0, base: Self.rRegs, offset: dst, writeTag: needTag)
                        if cachingEnabled {
                            blockCache.markNumber(dst, tagInMemory: true)
                        }
                    }
                }
            }

            private mutating func emitCompare(
                cond: ARM64Cond,
                insn: JSInstruction,
                nextWord: Int?
            ) {
                let dst = Int(insn.operands[0].word)
                let lhs = Int(insn.operands[1].word)
                let rhs = Int(insn.operands[2].word)

                if (cond == .eq || cond == .ne) && (!isKnownNumber(lhs) || !isKnownNumber(rhs)) {
                    let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                    let checkString = asm.makeLabel()
                    let storeRes = asm.makeLabel()
                    let notEqual = asm.makeLabel()

                    load8(.x9, base: Self.rRegs, offset: lhs + tagOffset)
                    asm.cmp(.x9, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                    asm.b(.ne, checkString)
                    if !isKnownNumber(rhs) {
                        guardIsNumber(base: Self.rRegs, offset: rhs, scratch: .x10, slow: slow)
                    }
                    let dLhs = loadNumberFP(lhs, scratch: .d0, cacheIfLoaded: false)
                    let dRhs = loadNumberFP(rhs, scratch: .d1, pin: dLhs, cacheIfLoaded: false)
                    asm.fcmp(dLhs, dRhs)
                    asm.cset(.x0, cond)
                    asm.b(storeRes)

                    // Inline-string strict equality (`tag == 0x60 && (high & 0xC000) != 0x4000`).
                    asm.bind(checkString)
                    asm.cmp(.x9, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                    emitBranch(.ne, to: slow)
                    load16(.x10, base: Self.rRegs, offset: lhs + highOffset)
                    asm.and(.x11, .x10, bitmask: 0xC000, width: .w32)
                    asm.movz(.x12, 0x4000, width: .w32)
                    asm.cmp(.x11, .x12, width: .w32)
                    emitBranch(.eq, to: slow)

                    load8(.x11, base: Self.rRegs, offset: rhs + tagOffset)
                    asm.cmp(.x11, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                    asm.b(.ne, notEqual)
                    load16(.x11, base: Self.rRegs, offset: rhs + highOffset)
                    asm.cmp(.x10, .x11, width: .w32)
                    asm.b(.ne, notEqual)
                    load64(.x10, base: Self.rRegs, offset: lhs)
                    load64(.x11, base: Self.rRegs, offset: rhs)
                    asm.cmp(.x10, .x11)
                    asm.b(.ne, notEqual)
                    load32(.x10, base: Self.rRegs, offset: lhs + upperOffset)
                    load32(.x11, base: Self.rRegs, offset: rhs + upperOffset)
                    asm.cmp(.x10, .x11, width: .w32)
                    asm.cset(.x0, cond)
                    asm.b(storeRes)

                    asm.bind(notEqual)
                    asm.movz(.x0, cond == .ne ? 1 : 0, width: .w32)

                    asm.bind(storeRes)
                    if dst != lhs && dst != rhs {
                        ensurePlainDstPreservingCache(offset: dst, extraLiveGPRs: [.x0])
                    } else {
                        ensurePlainDstPreservingCache(offset: dst, extraLiveGPRs: [.x0])
                    }
                    blockCache.discardReg(dst)
                    blockCache.clearNumberStatus(dst)
                    if cachingEnabled { blockCache.markPlain(dst) }
                    storeBoolean(.x0, base: Self.rRegs, offset: dst)
                    return
                }

                if !isKnownNumber(lhs) || !isKnownNumber(rhs) {
                    let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                    guardRegIsNumber(lhs, slow: slow)
                    guardRegIsNumber(rhs, slow: slow)
                }
                if dst != lhs && dst != rhs {
                    ensurePlainDstPreservingCache(offset: dst)
                }
                let dLhs = loadNumberFP(lhs, scratch: .d0, cacheIfLoaded: false)
                let dRhs = loadNumberFP(rhs, scratch: .d1, pin: dLhs, cacheIfLoaded: false)
                asm.fcmp(dLhs, dRhs)
                asm.cset(.x0, cond)
                blockCache.discardReg(dst)
                blockCache.clearNumberStatus(dst)
                if cachingEnabled { blockCache.markPlain(dst) }
                storeBoolean(.x0, base: Self.rRegs, offset: dst)
            }

            private mutating func emitJumpIfTruth(
                _ insn: JSInstruction,
                jumpOnTrue: Bool,
                nextWord: Int?
            ) {
                flushDirtyBlockCache()
                let src = Int(insn.operands[0].word)
                let targetWord = insn.start + Int(insn.operands[1].word)
                let target = targetLabel(forWord: targetWord)

                if isKnownNumber(src) {
                    let dSrc = loadNumberFP(src, scratch: .d0, cacheIfLoaded: false)
                    asm.fcmpZero(dSrc)
                    if jumpOnTrue {
                        let fallthroughLabel = asm.makeLabel()
                        asm.b(.eq, fallthroughLabel)
                        asm.b(.vs, fallthroughLabel)
                        asm.b(target)
                        asm.bind(fallthroughLabel)
                    } else {
                        emitBranch(.eq, to: target)
                        emitBranch(.vs, to: target)
                    }
                    return
                }

                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                let checkBool = asm.makeLabel()
                let checkNullish = asm.makeLabel()
                let fallthroughLabel = asm.makeLabel()

                load8(.x9, base: Self.rRegs, offset: src + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                asm.b(.ne, checkBool)

                loadFP(.d0, base: Self.rRegs, offset: src)
                asm.fcmpZero(.d0)
                if jumpOnTrue {
                    asm.b(.eq, fallthroughLabel)
                    asm.b(.vs, fallthroughLabel)
                    asm.b(target)
                } else {
                    emitBranch(.eq, to: target)
                    emitBranch(.vs, to: target)
                    asm.b(fallthroughLabel)
                }

                asm.bind(checkBool)
                asm.cbnz(.x9, checkNullish, width: .w32)
                load8(.x10, base: Self.rRegs, offset: src)
                if jumpOnTrue {
                    emitCBNZ(.x10, width: .w32, to: target)
                } else {
                    emitCBZ(.x10, width: .w32, to: target)
                }
                asm.b(fallthroughLabel)

                asm.bind(checkNullish)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.undefinedTag), width: .w32)
                emitBranch(.lo, to: slow)
                if !jumpOnTrue {
                    asm.b(target)
                }

                asm.bind(fallthroughLabel)
            }

            private mutating func emitJumpIfNullish(_ insn: JSInstruction, jumpOnNullish: Bool) {
                flushDirtyBlockCache()
                let src = Int(insn.operands[0].word)
                let targetWord = insn.start + Int(insn.operands[1].word)
                let target = targetLabel(forWord: targetWord)

                if isKnownNumber(src) {
                    if !jumpOnNullish {
                        asm.b(target)
                    }
                    return
                }

                load8(.x9, base: Self.rRegs, offset: src + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.undefinedTag), width: .w32)
                emitBranch(jumpOnNullish ? .hs : .lo, to: target)
            }

            private mutating func emitJumpIfNotUndefined(_ insn: JSInstruction) {
                flushDirtyBlockCache()
                let src = Int(insn.operands[0].word)
                let targetWord = insn.start + Int(insn.operands[1].word)
                let target = targetLabel(forWord: targetWord)

                if isKnownNumber(src) {
                    asm.b(target)
                    return
                }

                load8(.x9, base: Self.rRegs, offset: src + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.undefinedTag), width: .w32)
                emitBranch(.ne, to: target)
                load64(.x10, base: Self.rRegs, offset: src)
                emitCBNZ(.x10, width: .x64, to: target)
            }

            private mutating func emitCompareJump(
                cond: ARM64Cond,
                insn: JSInstruction,
                rhsIsConst: Bool,
                nextWord: Int?
            ) {
                flushDirtyBlockCache()
                let lhs = Int(insn.operands[0].word)
                let rhs = Int(insn.operands[1].word)
                let targetWord = insn.start + Int(insn.operands[2].word)
                let target = targetLabel(forWord: targetWord)
                let rhsBase = rhsIsConst ? Self.rConsts : Self.rRegs

                // Fast path when both operands are already known numbers (promoted or BlockCache).
                let rhsKnownNumericConst =
                    rhsIsConst
                    && Self.constantNumberBits(
                        of: rhs,
                        in: code,
                        stride: jitOffsets.valueWords.stride
                    ) != nil
                if isKnownNumber(lhs) && (rhsKnownNumericConst || (!rhsIsConst && isKnownNumber(rhs))) {
                    let dLhs = loadNumberFP(lhs, scratch: .d0, cacheIfLoaded: false)
                    let dRhs =
                        rhsIsConst
                        ? loadConstFP(rhs, into: .d1)
                        : loadNumberFP(rhs, scratch: .d1, pin: dLhs, cacheIfLoaded: false)
                    asm.fcmp(dLhs, dRhs)
                    emitBranch(cond, to: target)
                    return
                }

                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)

                if cond == .eq || cond == .ne {
                    let checkString = asm.makeLabel()
                    let done = asm.makeLabel()

                    if isKnownNumber(lhs) {
                        if !rhsIsConst {
                            guardIsNumber(base: Self.rRegs, offset: rhs, scratch: .x10, slow: slow)
                        }
                        let dLhs = loadNumberFP(lhs, scratch: .d0, cacheIfLoaded: false)
                        let dRhs =
                            rhsIsConst
                            ? loadConstFP(rhs, into: .d1)
                            : loadNumberFP(rhs, scratch: .d1, pin: dLhs, cacheIfLoaded: false)
                        asm.fcmp(dLhs, dRhs)
                        emitBranch(cond, to: target)
                        return
                    }

                    load8(.x9, base: Self.rRegs, offset: lhs + tagOffset)
                    asm.cmp(.x9, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                    asm.b(.ne, checkString)
                    if !rhsIsConst && !isKnownNumber(rhs) {
                        guardIsNumber(base: Self.rRegs, offset: rhs, scratch: .x10, slow: slow)
                    }
                    loadFP(.d0, base: Self.rRegs, offset: lhs)
                    let dRhs =
                        rhsIsConst
                        ? loadConstFP(rhs, into: .d1)
                        : loadNumberFP(rhs, scratch: .d1, pin: .d0, cacheIfLoaded: false)
                    asm.fcmp(.d0, dRhs)
                    emitBranch(cond, to: target)
                    asm.b(done)

                    // Inline-string strict equality fast path (`tag == 0x60 && (high & 0xC000) != 0x4000`).
                    asm.bind(checkString)
                    asm.cmp(.x9, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                    emitBranch(.ne, to: slow)
                    load16(.x10, base: Self.rRegs, offset: lhs + highOffset)
                    asm.and(.x11, .x10, bitmask: 0xC000, width: .w32)
                    asm.movz(.x12, 0x4000, width: .w32)
                    asm.cmp(.x11, .x12, width: .w32)
                    emitBranch(.eq, to: slow)

                    let notEqualTarget = cond == .ne ? target : done
                    load8(.x11, base: rhsBase, offset: rhs + tagOffset)
                    asm.cmp(.x11, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                    emitBranch(.ne, to: notEqualTarget)
                    load16(.x11, base: rhsBase, offset: rhs + highOffset)
                    asm.cmp(.x10, .x11, width: .w32)
                    emitBranch(.ne, to: notEqualTarget)
                    load64(.x10, base: Self.rRegs, offset: lhs)
                    load64(.x11, base: rhsBase, offset: rhs)
                    asm.cmp(.x10, .x11)
                    emitBranch(.ne, to: notEqualTarget)
                    load32(.x10, base: Self.rRegs, offset: lhs + upperOffset)
                    load32(.x11, base: rhsBase, offset: rhs + upperOffset)
                    asm.cmp(.x10, .x11, width: .w32)
                    emitBranch(cond, to: target)

                    asm.bind(done)
                    return
                }

                if !isKnownNumber(lhs) {
                    guardIsNumber(base: Self.rRegs, offset: lhs, slow: slow)
                }
                if !rhsIsConst && !isKnownNumber(rhs) {
                    guardIsNumber(base: Self.rRegs, offset: rhs, slow: slow)
                }
                let dLhs = loadNumberFP(lhs, scratch: .d0, cacheIfLoaded: false)
                let dRhs =
                    rhsIsConst
                    ? loadConstFP(rhs, into: .d1)
                    : loadNumberFP(rhs, scratch: .d1, pin: dLhs, cacheIfLoaded: false)
                asm.fcmp(dLhs, dRhs)
                emitBranch(cond, to: target)
            }

            private mutating func emitSwitchInteger(_ insn: JSInstruction) {
                flushDirtyBlockCache()
                let src = Int(insn.operands[0].word)
                let tableOffset = Int(insn.operands[1].word)
                guard tableOffset >= 0, tableOffset + 3 <= code.jumpTables.count else {
                    blockCache.clearAll()
                    if let active = activeLoop {
                        emitSpillPromotedRegisters(active.loop.writableSpills)
                    }
                    emitPerformOneCall(
                        wordIndex: insn.start,
                        continueWordIndex: nil,
                        continueLabel: nil,
                        fallthroughOnContinue: false
                    )
                    return
                }
                let table = code.jumpTables.start + tableOffset
                let minVal = table[0]
                let entryCount = Int(table[1])
                let defaultWord = insn.start + Int(table[2])
                guard entryCount >= 0,
                    tableOffset + 3 + entryCount <= code.jumpTables.count,
                    wordToIndex[defaultWord] != nil
                else {
                    blockCache.clearAll()
                    if let active = activeLoop {
                        emitSpillPromotedRegisters(active.loop.writableSpills)
                    }
                    emitPerformOneCall(
                        wordIndex: insn.start,
                        continueWordIndex: nil,
                        continueLabel: nil,
                        fallthroughOnContinue: false
                    )
                    return
                }
                var targets: [ARM64Assembler.Label] = []
                targets.reserveCapacity(entryCount)
                for idx in 0..<entryCount {
                    let targetWord = insn.start + Int(table[3 + idx])
                    guard wordToIndex[targetWord] != nil else {
                        blockCache.clearAll()
                        if let active = activeLoop {
                            emitSpillPromotedRegisters(active.loop.writableSpills)
                        }
                        emitPerformOneCall(
                            wordIndex: insn.start,
                            continueWordIndex: nil,
                            continueLabel: nil,
                            fallthroughOnContinue: false
                        )
                        return
                    }
                    targets.append(targetLabel(forWord: targetWord))
                }

                let defaultLabel = targetLabel(forWord: defaultWord)
                if entryCount == 0 {
                    blockCache.clearAll()
                    asm.b(defaultLabel)
                    return
                }

                if let iSlot = blockCache.int32SlotIndex(for: src),
                    blockCache.int32Slots[iSlot].exactInt32
                {
                    // Exact signed Int32 already in GPR (e.g. `switch (i & 7)`): skip tag/FP/fcmp!
                    asm.mov(.x0, BlockCache.int32Reg(for: iSlot), width: .w32)
                } else {
                    if !isKnownNumber(src) {
                        load8(.x9, base: Self.rRegs, offset: src + tagOffset)
                        asm.cmp(.x9, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                        emitBranch(.ne, to: defaultLabel)
                    }
                    let dSrc = loadNumberFP(src, scratch: .d0, cacheIfLoaded: false)
                    asm.fcvtzs(.x0, dSrc, width: .w32)
                    asm.scvtf(.d1, .x0, width: .w32)
                    asm.fcmp(dSrc, .d1)
                    emitBranch(.ne, to: defaultLabel)
                }

                blockCache.clearAll()

                // Wrapping 32-bit `index = integer &- minVal`; writing w0 zero-extends x0.
                if minVal > 0 && minVal <= 0xFFF {
                    asm.sub(.x0, .x0, imm12: UInt32(minVal), width: .w32)
                } else if minVal < 0 && -Int64(minVal) <= 0xFFF {
                    asm.add(.x0, .x0, imm12: UInt32(-Int64(minVal)), width: .w32)
                } else if minVal != 0 {
                    asm.movImmediate(.x1, UInt64(UInt32(bitPattern: minVal)))
                    asm.sub(.x0, .x0, .x1, width: .w32)
                }

                if entryCount <= 0xFFF {
                    asm.cmp(.x0, imm12: UInt32(entryCount), width: .w32)
                } else {
                    asm.movImmediate(.x1, UInt64(UInt32(entryCount)))
                    asm.cmp(.x0, .x1, width: .w32)
                }
                emitBranch(.hs, to: defaultLabel)

                let tableStart = asm.makeLabel()
                asm.adr(.x9, tableStart)
                asm.add(.x9, .x9, .x0, shift: .lsl, amount: 2)
                asm.br(.x9)
                asm.bind(tableStart)
                for target in targets {
                    asm.b(target)
                }
            }

            private mutating func emitLoop(_ insn: JSInstruction) {
                flushAndInvalidateBlockCache()
                let targetWord = insn.start + Int(insn.operands[0].word)
                let steps = Int(insn.operands[1].word)
                let target = targetLabel(forWord: targetWord)
                let promotedSpills = activeLoop?.loop.writableSpills ?? []

                // A single loop iteration costing >= 64 steps always triggers a periodic poll.
                if steps <= 0 || steps > 63 {
                    emitSpillPromotedRegisters(promotedSpills)
                    emitChargeLoopCall(
                        wordIndex: insn.start,
                        steps: steps,
                        targetLabel: target
                    )
                    return
                }

                let slow = addChargeLoopStub(
                    wordIndex: insn.start,
                    steps: steps,
                    targetLabel: target,
                    promotedSpills: promotedSpills
                )
                asm.ldr(.x9, base: Self.rState, offset: jitOffsets.executionState.stepsRemaining)
                asm.and(.x10, .x9, bitmask: 63)
                asm.cmp(.x10, imm12: UInt32(steps))
                emitBranch(.lo, to: slow)
                asm.sub(.x9, .x9, imm12: UInt32(steps))
                asm.str(.x9, base: Self.rState, offset: jitOffsets.executionState.stepsRemaining)
                asm.b(target)
            }

            // MARK: - Variables

            /// Resolves a `JSEnvironmentCache` fixed-layout binding into `x4`, or branches to `miss`.
            /// Expects `x0` to hold `JSEnvironmentCache*` (preserved). Clobbers `x1`–`x5`.
            private mutating func emitFixedBindingLookup(miss: ARM64Assembler.Label) {
                let env = jitOffsets.environmentCache
                let scope = jitOffsets.scope
                let checkTarget = asm.makeLabel()
                let walkLoop = asm.makeLabel()

                load64(.x1, base: .x0, offset: env.fixedStart)
                emitCBZ(.x1, width: .x64, to: miss)
                load64(.x2, base: Self.rFrame, offset: jitOffsets.frame.scope)
                load32(.x3, base: .x0, offset: env.distance)
                asm.cmp(.x3, imm12: 0, width: .w32)
                asm.b(.le, checkTarget)

                // distance > 0: verify start layout and walk `distance` parent links.
                load64(.x4, base: .x2, offset: scope.layoutID)
                asm.cmp(.x4, .x1)
                emitBranch(.ne, to: miss)

                asm.bind(walkLoop)
                load64(.x2, base: .x2, offset: scope.parentRef)
                emitCBZ(.x2, width: .x64, to: miss)
                asm.subs(.x3, .x3, imm12: 1, width: .w32)
                asm.b(.gt, walkLoop)

                asm.bind(checkTarget)
                load64(.x4, base: .x2, offset: scope.layoutID)
                load64(.x5, base: .x0, offset: env.targetLayout)
                asm.cmp(.x4, .x5)
                emitBranch(.ne, to: miss)
                load8(.x4, base: .x2, offset: scope.bindingsIsFixed)
                emitCBZ(.x4, width: .w32, to: miss)
                load64(.x4, base: .x2, offset: scope.bindingsValues)
                emitCBZ(.x4, width: .x64, to: miss)
                load32(.x5, base: .x0, offset: env.slot)
                asm.add(.x4, .x4, .x5, shift: .lsl, amount: 4)
            }

            /// Resolves a `JSEnvironmentCache` cached global-object slot into `x4`, or branches to `miss`.
            /// Expects `x0` to hold `JSEnvironmentCache*` (preserved). Clobbers `x1`–`x5`.
            private mutating func emitGlobalSlotLookup(isWrite: Bool, miss: ARM64Assembler.Label) {
                let env = jitOffsets.environmentCache
                let scope = jitOffsets.scope
                let state = jitOffsets.executionState
                let obj = jitOffsets.object

                load8(.x1, base: .x0, offset: env.isGlobal)
                emitCBZ(.x1, width: .w32, to: miss)
                load64(.x1, base: .x0, offset: env.generalLayout)
                emitCBZ(.x1, width: .x64, to: miss)
                load64(.x2, base: .x0, offset: env.generalEpoch)
                load64(.x3, base: Self.rState, offset: state.bindingEpoch)
                asm.cmp(.x2, .x3)
                emitBranch(.ne, to: miss)
                load64(.x2, base: Self.rFrame, offset: jitOffsets.frame.scope)
                load64(.x3, base: .x2, offset: scope.layoutID)
                asm.cmp(.x1, .x3)
                emitBranch(.ne, to: miss)
                load64(.x2, base: Self.rState, offset: state.globalObject)
                load32(.x3, base: .x2, offset: obj.shapeID)
                load32(.x5, base: .x0, offset: isWrite ? env.globalWritePlaceShape : env.globalPlaceShape)
                asm.cmp(.x3, .x5, width: .w32)
                emitBranch(.ne, to: miss)
                load32(.x5, base: .x0, offset: isWrite ? env.globalWritePlaceSlot : env.globalPlaceSlot)
                load64(.x4, base: .x2, offset: obj.slots)
                asm.add(.x4, .x4, .x5, shift: .lsl, amount: 4)
            }

            private mutating func emitGetVariable(_ insn: JSInstruction, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let varOffset = Int(insn.operands[1].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                let tryGlobal = asm.makeLabel()
                let copyValue = asm.makeLabel()

                let cachePtr = UnsafeRawPointer(code.variables.start) + varOffset
                asm.movImmediate(.x0, cachePtr)

                emitFixedBindingLookup(miss: tryGlobal)
                load8(.x9, base: .x4, offset: jitOffsets.binding.flags)
                asm.tst(.x9, bitmask: UInt64(JSScope.Binding.Flags.initialized.rawValue), width: .w32)
                emitBranch(.eq, to: slow)
                asm.b(copyValue)

                asm.bind(tryGlobal)
                emitGlobalSlotLookup(isWrite: false, miss: slow)

                asm.bind(copyValue)
                emitCopyValue(
                    srcBase: .x4,
                    srcOffset: 0,
                    dstBase: Self.rRegs,
                    dstOffset: dst
                )
            }

            private mutating func emitSetVariable(_ insn: JSInstruction, nextWord: Int?) {
                let varOffset = Int(insn.operands[0].word)
                let src = Int(insn.operands[1].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                let tryGlobal = asm.makeLabel()
                let done = asm.makeLabel()

                let cachePtr = UnsafeRawPointer(code.variables.start) + varOffset
                asm.movImmediate(.x0, cachePtr)

                emitFixedBindingLookup(miss: tryGlobal)
                // Writable iff initialized (bit 0) AND mutable (bit 1) -> `(flags & 3) == 3`.
                load8(.x9, base: .x4, offset: jitOffsets.binding.flags)
                asm.and(.x9, .x9, bitmask: 3, width: .w32)
                asm.cmp(.x9, imm12: 3, width: .w32)
                emitBranch(.ne, to: slow)
                emitCopyValue(
                    srcBase: Self.rRegs,
                    srcOffset: src,
                    dstBase: .x4,
                    dstOffset: 0
                )
                asm.b(done)

                asm.bind(tryGlobal)
                // Global write fast path: plain source over plain global slot (matches `runSetVariable`).
                load8(.x10, base: Self.rRegs, offset: src + tagOffset)
                guardTagIsPlain(.x10, tmp: .x11, slow: slow)
                emitGlobalSlotLookup(isWrite: true, miss: slow)
                load8(.x9, base: .x4, offset: tagOffset)
                guardTagIsPlain(.x9, tmp: .x11, slow: slow)
                copy15Bytes(
                    srcBase: Self.rRegs,
                    srcOffset: src,
                    dstBase: .x4,
                    dstOffset: 0,
                    knownTagReg: .x10
                )

                asm.bind(done)
            }

            private mutating func emitGetCallVariable(_ insn: JSInstruction, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let receiver = Int(insn.operands[1].word)
                let varOffset = Int(insn.operands[2].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                let tryGlobal = asm.makeLabel()
                let copyValue = asm.makeLabel()

                guardIsReferenceFree(base: Self.rRegs, offset: receiver, slow: slow)
                let cachePtr = UnsafeRawPointer(code.variables.start) + varOffset
                asm.movImmediate(.x0, cachePtr)

                emitFixedBindingLookup(miss: tryGlobal)
                load8(.x9, base: .x4, offset: jitOffsets.binding.flags)
                asm.tst(.x9, bitmask: UInt64(JSScope.Binding.Flags.initialized.rawValue), width: .w32)
                emitBranch(.eq, to: slow)
                asm.b(copyValue)

                asm.bind(tryGlobal)
                emitGlobalSlotLookup(isWrite: false, miss: slow)

                asm.bind(copyValue)
                storeUndefined(base: Self.rRegs, offset: receiver)
                emitCopyValue(
                    srcBase: .x4,
                    srcOffset: 0,
                    dstBase: Self.rRegs,
                    dstOffset: dst
                )
            }

            private mutating func emitResolveVariable(_ insn: JSInstruction, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let varOffset = Int(insn.operands[1].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                let tryGlobal = asm.makeLabel()
                let done = asm.makeLabel()

                let cachePtr = UnsafeRawPointer(code.variables.start) + varOffset
                asm.movImmediate(.x0, cachePtr)

                emitFixedBindingLookup(miss: tryGlobal)
                load8(.x9, base: .x4, offset: jitOffsets.binding.flags)
                asm.tst(.x9, bitmask: UInt64(JSScope.Binding.Flags.initialized.rawValue), width: .w32)
                emitBranch(.eq, to: slow)
                ensurePlainDst(offset: dst)
                storeNull(base: Self.rRegs, offset: dst)
                asm.b(done)

                asm.bind(tryGlobal)
                emitGlobalSlotLookup(isWrite: false, miss: slow)
                ensurePlainDst(offset: dst)
                storeBooleanConstant(true, base: Self.rRegs, offset: dst)

                asm.bind(done)
            }

            private mutating func emitResolveAndGetVariable(_ insn: JSInstruction, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let ref = Int(insn.operands[1].word)
                let varOffset = Int(insn.operands[2].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                let tryGlobal = asm.makeLabel()
                let copyValue = asm.makeLabel()

                guardIsPlain(base: Self.rRegs, offset: ref, slow: slow)
                let cachePtr = UnsafeRawPointer(code.variables.start) + varOffset
                asm.movImmediate(.x0, cachePtr)

                emitFixedBindingLookup(miss: tryGlobal)
                load8(.x9, base: .x4, offset: jitOffsets.binding.flags)
                asm.tst(.x9, bitmask: UInt64(JSScope.Binding.Flags.initialized.rawValue), width: .w32)
                emitBranch(.eq, to: slow)
                storeNull(base: Self.rRegs, offset: ref)
                asm.b(copyValue)

                asm.bind(tryGlobal)
                emitGlobalSlotLookup(isWrite: false, miss: slow)
                storeBooleanConstant(true, base: Self.rRegs, offset: ref)

                asm.bind(copyValue)
                emitCopyValue(
                    srcBase: .x4,
                    srcOffset: 0,
                    dstBase: Self.rRegs,
                    dstOffset: dst
                )
            }

            private mutating func emitSetResolvedVariable(_ insn: JSInstruction, nextWord: Int?) {
                let varOffset = Int(insn.operands[0].word)
                let ref = Int(insn.operands[1].word)
                let src = Int(insn.operands[2].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                let tryGlobal = asm.makeLabel()
                let done = asm.makeLabel()

                let cachePtr = UnsafeRawPointer(code.variables.start) + varOffset
                asm.movImmediate(.x0, cachePtr)

                // `ref.isNullish` (`tag >= undefinedTag`) selects the fixed lexical binding;
                // `ref.isBoolean` (`tag == booleanTag`) selects the cached global write slot.
                load8(.x9, base: Self.rRegs, offset: ref + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.undefinedTag), width: .w32)
                asm.b(.lo, tryGlobal)

                emitFixedBindingLookup(miss: slow)
                load8(.x9, base: .x4, offset: jitOffsets.binding.flags)
                asm.and(.x9, .x9, bitmask: 3, width: .w32)
                asm.cmp(.x9, imm12: 3, width: .w32)
                emitBranch(.ne, to: slow)
                emitCopyValue(
                    srcBase: Self.rRegs,
                    srcOffset: src,
                    dstBase: .x4,
                    dstOffset: 0
                )
                asm.b(done)

                asm.bind(tryGlobal)
                emitCBNZ(.x9, width: .w32, to: slow)
                load8(.x10, base: Self.rRegs, offset: src + tagOffset)
                guardTagIsPlain(.x10, tmp: .x11, slow: slow)
                emitGlobalSlotLookup(isWrite: true, miss: slow)
                load8(.x9, base: .x4, offset: tagOffset)
                guardTagIsPlain(.x9, tmp: .x11, slow: slow)
                copy15Bytes(
                    srcBase: Self.rRegs,
                    srcOffset: src,
                    dstBase: .x4,
                    dstOffset: 0,
                    knownTagReg: .x10
                )

                asm.bind(done)
            }

            private mutating func emitUpdateVariable(
                _ insn: JSInstruction,
                isIncrement: Bool,
                post: Bool,
                nextWord: Int?
            ) {
                let dst = Int(insn.operands[0].word)
                let varOffset = Int(insn.operands[1].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                let tryGlobal = asm.makeLabel()
                let haveStorage = asm.makeLabel()

                let cachePtr = UnsafeRawPointer(code.variables.start) + varOffset
                asm.movImmediate(.x0, cachePtr)

                emitFixedBindingLookup(miss: tryGlobal)
                // Writable iff initialized (bit 0) AND mutable (bit 1) -> `(flags & 3) == 3`.
                load8(.x9, base: .x4, offset: jitOffsets.binding.flags)
                asm.and(.x9, .x9, bitmask: 3, width: .w32)
                asm.cmp(.x9, imm12: 3, width: .w32)
                emitBranch(.ne, to: slow)
                asm.b(haveStorage)

                asm.bind(tryGlobal)
                emitGlobalSlotLookup(isWrite: true, miss: slow)

                asm.bind(haveStorage)
                guardIsNumber(base: .x4, offset: 0, scratch: .x9, slow: slow)
                guardIsPlain(base: Self.rRegs, offset: dst, scratch: .x9, tmp: .x10, slow: slow)

                loadFP(.d0, base: .x4, offset: 0)
                // IEEE-754 double 1.0 == 0x3FF0_0000_0000_0000.
                asm.movz(.x9, 0x3FF0, shift: 48)
                asm.fmov(.d1, .x9)
                if isIncrement {
                    asm.fadd(.d2, .d0, .d1)
                } else {
                    asm.fsub(.d2, .d0, .d1)
                }
                // Update only the 8-byte payload in `.x4` (preserving `numberTag` and binding flags).
                storeFP(.d2, base: .x4, offset: 0)
                storeNumber(post ? .d0 : .d2, base: Self.rRegs, offset: dst, writeTag: true)
            }

            // MARK: - Property & Dense Array ICs

            private mutating func emitGetNamed(_ insn: JSInstruction, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let obj = Int(insn.operands[1].word)
                let cacheOffset = Int(insn.operands[3].word)
                let rc = jitOffsets.readCache
                let objOffsets = jitOffsets.object

                let checkInherited = asm.makeLabel()
                let depthZero = asm.makeLabel()
                let hopLoop = asm.makeLabel()
                let loadFromHolder = asm.makeLabel()
                let handleAbsent = asm.makeLabel()
                let haveSlot = asm.makeLabel()
                let done = asm.makeLabel()
                let reloadLabel = activeLoop != nil ? addPromotedReloadStub(doneLabel: done) : nil
                let slow = addCallSlowStub(
                    wordIndex: insn.start,
                    nextWord: nextWord,
                    doneLabel: done,
                    reloadLabel: reloadLabel,
                    helperOffset: getNamedSlowOffset
                )

                // Guard receiver is a JSObject.
                load8(.x9, base: Self.rRegs, offset: obj + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                emitBranch(.ne, to: slow)

                // Compare object.shapeID against readCache.ownShape.
                load64(.x0, base: Self.rRegs, offset: obj)
                load32(.x1, base: .x0, offset: objOffsets.shapeID)
                load32(.x2, base: Self.rReadCaches, offset: cacheOffset + rc.ownShape)
                asm.cmp(.x1, .x2, width: .w32)
                asm.b(.ne, checkInherited)

                // Load own slot address: object.slots + (ownSlot << 4).
                load32(.x3, base: Self.rReadCaches, offset: cacheOffset + rc.ownSlot)
                load64(.x4, base: .x0, offset: objOffsets.slots)
                asm.add(.x4, .x4, .x3, shift: .lsl, amount: 4)
                asm.b(haveSlot)

                // Polymorphic inherited-data or absent hit on `readCache.first` + `readCache.more`.
                let polyLoop = asm.makeLabel()
                let matchedEntry = asm.makeLabel()
                asm.bind(checkInherited)
                emitAddress(into: .x8, base: Self.rReadCaches, offset: cacheOffset + rc.first)
                load32(.x2, base: .x8, offset: rc.entryReceiver)
                asm.cmp(.x1, .x2, width: .w32)
                asm.b(.eq, matchedEntry)

                load8(.x3, base: Self.rReadCaches, offset: cacheOffset + rc.count)
                asm.subs(.x3, .x3, imm12: 1, width: .w32)
                emitBranch(.le, to: slow)
                load64(.x8, base: Self.rReadCaches, offset: cacheOffset + rc.more)
                emitCBZ(.x8, width: .x64, to: slow)
                asm.bind(polyLoop)
                load32(.x2, base: .x8, offset: rc.entryReceiver)
                asm.cmp(.x1, .x2, width: .w32)
                asm.b(.eq, matchedEntry)
                asm.add(.x8, .x8, imm12: UInt32(rc.entryStride))
                asm.subs(.x3, .x3, imm12: 1, width: .w32)
                asm.b(.gt, polyLoop)
                asm.b(slow)

                asm.bind(matchedEntry)
                load8(.x9, base: .x8, offset: rc.entryKind)
                asm.cmp(.x9, imm12: UInt32(JSReadEntry.Kind.data.rawValue), width: .w32)
                let kindOk = asm.makeLabel()
                asm.b(.eq, kindOk)
                asm.cmp(.x9, imm12: UInt32(JSReadEntry.Kind.absent.rawValue), width: .w32)
                emitBranch(.ne, to: slow)
                asm.bind(kindOk)
                load8(.x3, base: .x8, offset: rc.entryDepth)
                asm.cbz(.x3, depthZero, width: .w32)

                asm.mov(.x5, .x0)
                emitAddress(into: .x6, base: .x8, offset: rc.entryHops)
                asm.bind(hopLoop)
                load64(.x5, base: .x5, offset: objOffsets.prototypeRef)
                emitCBZ(.x5, width: .x64, to: slow)
                load32(.x2, base: .x5, offset: objOffsets.shapeID)
                load32(.x7, base: .x6, offset: 0)
                asm.cmp(.x2, .x7, width: .w32)
                emitBranch(.ne, to: slow)
                asm.add(.x6, .x6, imm12: 4)
                asm.subs(.x3, .x3, imm12: 1, width: .w32)
                asm.b(.ne, hopLoop)
                asm.b(loadFromHolder)

                asm.bind(depthZero)
                asm.mov(.x5, .x0)

                asm.bind(loadFromHolder)
                asm.cmp(.x9, imm12: UInt32(JSReadEntry.Kind.absent.rawValue), width: .w32)
                asm.b(.eq, handleAbsent)
                load32(.x3, base: .x8, offset: rc.entrySlot)
                load64(.x4, base: .x5, offset: objOffsets.slots)
                asm.add(.x4, .x4, .x3, shift: .lsl, amount: 4)

                // Copy value into dst (using copyValueSlow in-place for objects/strings/BigInts).
                asm.bind(haveSlot)
                emitCopyValue(
                    srcBase: .x4,
                    srcOffset: 0,
                    dstBase: Self.rRegs,
                    dstOffset: dst
                )
                asm.b(done)

                // Cached absent property: require chain end (`end.prototypeRef == nil`), then write `undefined`.
                asm.bind(handleAbsent)
                load64(.x2, base: .x5, offset: objOffsets.prototypeRef)
                emitCBNZ(.x2, width: .x64, to: slow)
                ensurePlainDst(offset: dst)
                storeUndefined(base: Self.rRegs, offset: dst)

                asm.bind(done)
            }

            private mutating func emitGetLength(_ insn: JSInstruction, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let obj = Int(insn.operands[1].word)
                let cacheOffset = Int(insn.operands[3].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                let checkString = asm.makeLabel()
                let notArray = asm.makeLabel()
                let storeLen = asm.makeLabel()
                let nonPlainDst = asm.makeLabel()
                let done = asm.makeLabel()

                load8(.x9, base: Self.rRegs, offset: obj + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                asm.b(.ne, checkString)

                load64(.x0, base: Self.rRegs, offset: obj)
                load8(.x1, base: .x0, offset: jitOffsets.object.kind)
                asm.cmp(.x1, imm12: UInt32(jitOffsets.object.kindArray), width: .w32)
                asm.b(.ne, notArray)

                // Dense/sparse array length lives in `elements.storedLength` (UInt32).
                load32(
                    .x2,
                    base: .x0,
                    offset: jitOffsets.object.elements + jitOffsets.denseElements.storedLength
                )
                asm.scvtf(.d0, .x2, width: .x64)
                asm.b(storeLen)

                // String `.length` via direct in-place C helper (no `performOne` / no false deopt).
                asm.bind(checkString)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                emitBranch(.ne, to: slow)
                emitAddress(into: .x0, base: Self.rRegs, offset: obj)
                asm.ldr(.x9, base: Self.rRuntime, offset: stringLengthOffset)
                asm.blr(.x9)
                asm.scvtf(.d0, .x0, width: .x64)

                asm.bind(storeLen)
                load8(.x9, base: Self.rRegs, offset: dst + tagOffset)
                asm.add(.x10, .x9, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(.x10, bitmask: 0x80, width: .w32)
                asm.b(.ne, nonPlainDst)
                storeNumber(.d0, base: Self.rRegs, offset: dst, writeTag: true)
                asm.b(done)

                // Common when `dst == obj` (e.g. overwriting the array/string register with its length).
                asm.bind(nonPlainDst)
                asm.sub(.sp, .sp, imm12: 16)
                asm.str(.d0, base: .sp, offset: 0)
                asm.str(.xzr, base: .sp, offset: 8)
                asm.movz(.x9, UInt16(JSValueWords.numberTag), width: .w32)
                asm.strb(.x9, base: .sp, offset: tagOffset)
                emitAddress(into: .x0, base: Self.rRegs, offset: dst)
                asm.mov(.x1, .sp)
                asm.ldr(.x9, base: Self.rRuntime, offset: copyValueSlowOffset)
                asm.blr(.x9)
                asm.add(.sp, .sp, imm12: 16)
                asm.b(done)

                // Non-array object: check monomorphic own-data readCache hit.
                asm.bind(notArray)
                load32(.x1, base: .x0, offset: jitOffsets.object.shapeID)
                load32(.x2, base: Self.rReadCaches, offset: cacheOffset + jitOffsets.readCache.ownShape)
                asm.cmp(.x1, .x2, width: .w32)
                emitBranch(.ne, to: slow)
                load32(.x3, base: Self.rReadCaches, offset: cacheOffset + jitOffsets.readCache.ownSlot)
                load64(.x4, base: .x0, offset: jitOffsets.object.slots)
                asm.add(.x4, .x4, .x3, shift: .lsl, amount: 4)
                emitCopyValue(
                    srcBase: .x4,
                    srcOffset: 0,
                    dstBase: Self.rRegs,
                    dstOffset: dst
                )

                asm.bind(done)
            }

            private mutating func emitSetNamed(_ insn: JSInstruction, nextWord: Int?) {
                let obj = Int(insn.operands[0].word)
                let src = Int(insn.operands[2].word)
                let cacheOffset = Int(insn.operands[3].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)

                // Guard receiver is a JSObject and source value is plain.
                load8(.x9, base: Self.rRegs, offset: obj + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                emitBranch(.ne, to: slow)

                let promotedSrc = promotedFPReg(for: src)
                if promotedSrc == nil {
                    guardIsReferenceFree(
                        base: Self.rRegs,
                        offset: src,
                        scratch: .x10,
                        tmp: .x11,
                        slow: slow
                    )
                }

                // Compare object.shapeID against writeCache.ownShape.
                load64(.x0, base: Self.rRegs, offset: obj)
                load32(.x1, base: .x0, offset: jitOffsets.object.shapeID)
                load32(.x2, base: Self.rWriteCaches, offset: cacheOffset + jitOffsets.writeCache.ownShape)
                asm.cmp(.x1, .x2, width: .w32)
                emitBranch(.ne, to: slow)

                // Load slot address and guard existing slot holds a reference-free value.
                load32(.x3, base: Self.rWriteCaches, offset: cacheOffset + jitOffsets.writeCache.ownSlot)
                load64(.x4, base: .x0, offset: jitOffsets.object.slots)
                asm.add(.x4, .x4, .x3, shift: .lsl, amount: 4)
                guardIsReferenceFree(base: .x4, offset: 0, scratch: .x9, tmp: .x11, slow: slow)

                // Overwrite plain slot with plain source (no refcounting or cycle registration needed).
                if let pSrc = promotedSrc {
                    storeNumber(pSrc, base: .x4, offset: 0, writeTag: true)
                } else {
                    copy15Bytes(
                        srcBase: Self.rRegs,
                        srcOffset: src,
                        dstBase: .x4,
                        dstOffset: 0,
                        knownTagReg: .x10
                    )
                }
            }

            /// Guards `obj` is a dense `JSObject.Kind.array` and `key` is an exact non-negative Int32
            /// `< header.count`, producing the array `JSObject*` in `x0` and element `JSValue*` in `x4`.
            private mutating func emitDenseArrayElementAddress(
                obj: Int,
                key: Int,
                slow: ARM64Assembler.Label
            ) {
                load8(.x9, base: Self.rRegs, offset: obj + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                emitBranch(.ne, to: slow)
                let promotedKey = promotedFPReg(for: key)
                if promotedKey == nil {
                    guardIsNumber(base: Self.rRegs, offset: key, scratch: .x9, slow: slow)
                }

                load64(.x0, base: Self.rRegs, offset: obj)
                load8(.x1, base: .x0, offset: jitOffsets.object.kind)
                asm.cmp(.x1, imm12: UInt32(jitOffsets.object.kindArray), width: .w32)
                emitBranch(.ne, to: slow)

                // Exact non-negative Int32 index (matches `Execute.swift` `arrayElement`/`storeArrayElement`).
                let dKey: ARM64FPReg
                if let pKey = promotedKey {
                    dKey = pKey
                } else {
                    loadFP(.d0, base: Self.rRegs, offset: key)
                    dKey = .d0
                }
                asm.fcvtzs(.x1, dKey, width: .w32)
                asm.cmp(.x1, imm12: 0, width: .w32)
                emitBranch(.lt, to: slow)
                asm.scvtf(.d1, .x1, width: .w32)
                asm.fcmp(dKey, .d1)
                emitBranch(.ne, to: slow)

                // storage != nil && index < header.count
                load64(
                    .x2,
                    base: .x0,
                    offset: jitOffsets.object.elements + jitOffsets.denseElements.storage
                )
                emitCBZ(.x2, width: .x64, to: slow)
                load32(.x3, base: .x2, offset: jitOffsets.denseElements.headerCount)
                asm.cmp(.x1, .x3, width: .w32)
                emitBranch(.hs, to: slow)

                // element = storage + (1 + header.vacant + index) * 16
                load32(.x3, base: .x2, offset: jitOffsets.denseElements.headerVacant)
                asm.add(.x1, .x1, .x3)
                asm.add(.x1, .x1, imm12: 1)
                asm.add(.x4, .x2, .x1, shift: .lsl, amount: 4)
            }

            private mutating func emitGetElement(_ insn: JSInstruction, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let obj = Int(insn.operands[1].word)
                let key = Int(insn.operands[2].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                let tryArguments = asm.makeLabel()
                let done = asm.makeLabel()

                emitDenseArrayElementAddress(obj: obj, key: key, slow: tryArguments)
                emitCopyValue(
                    srcBase: .x4,
                    srcOffset: 0,
                    dstBase: Self.rRegs,
                    dstOffset: dst
                )
                asm.b(done)

                // Fast in-place `arguments[i]` lookup without entering `performOne`.
                asm.bind(tryArguments)
                load8(.x9, base: Self.rRegs, offset: obj + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                emitBranch(.ne, to: slow)
                if !isKnownNumber(key) {
                    load8(.x9, base: Self.rRegs, offset: key + tagOffset)
                    guardTagIsNumber(.x9, slow: slow)
                }
                let dKey = loadNumberFP(key, scratch: .d0, cacheIfLoaded: false)
                if dKey != .d0 { asm.fmov(.d0, dKey) }
                emitAddress(into: .x0, base: Self.rRegs, offset: obj)
                emitAddress(into: .x1, base: Self.rRegs, offset: dst)
                asm.ldr(.x9, base: Self.rRuntime, offset: getArgumentsElementOffset)
                asm.blr(.x9)
                emitCBZ(.x0, width: .w32, to: slow)

                asm.bind(done)
            }

            private mutating func emitSetElement(_ insn: JSInstruction, nextWord: Int?) {
                let obj = Int(insn.operands[0].word)
                let key = Int(insn.operands[1].word)
                let src = Int(insn.operands[2].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                let done = asm.makeLabel()

                emitDenseArrayElementAddress(obj: obj, key: key, slow: slow)

                if let pSrc = promotedFPReg(for: src) {
                    let doSlowCopy = asm.makeLabel()
                    load8(.x9, base: .x4, offset: tagOffset)
                    asm.add(.x11, .x9, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                    asm.tst(.x11, bitmask: 0x80, width: .w32)
                    asm.b(.ne, doSlowCopy)
                    storeNumber(pSrc, base: .x4, offset: 0, writeTag: true)
                    asm.b(done)

                    asm.bind(doSlowCopy)
                    storeFP(pSrc, base: Self.rRegs, offset: src)
                    emitCopyValueSlowCall(
                        dstBase: .x4,
                        dstOffset: 0,
                        srcBase: Self.rRegs,
                        srcOffset: src
                    )
                    asm.bind(done)
                    return
                }

                let nonPlainStore = asm.makeLabel()
                let doSlowCopy = asm.makeLabel()

                load8(.x10, base: Self.rRegs, offset: src + tagOffset)
                load8(.x9, base: .x4, offset: tagOffset)
                asm.add(.x11, .x10, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(.x11, bitmask: 0x80, width: .w32)
                asm.b(.ne, nonPlainStore)
                asm.add(.x11, .x9, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(.x11, bitmask: 0x80, width: .w32)
                asm.b(.ne, doSlowCopy)

                // Plain source over plain element: direct 15-byte store.
                copy15Bytes(
                    srcBase: Self.rRegs,
                    srcOffset: src,
                    dstBase: .x4,
                    dstOffset: 0,
                    knownTagReg: .x10
                )
                asm.b(done)

                // If storing a JSObject, require `holdsObjects` to already be set so cycle registration
                // is never skipped; otherwise fall back to `performOne` to run `beginHoldingObjects()`.
                asm.bind(nonPlainStore)
                asm.cmp(.x10, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                asm.b(.ne, doSlowCopy)
                load16(.x11, base: .x0, offset: jitOffsets.object.flags)
                asm.tst(.x11, bitmask: UInt64(JSObject.Flags.holdsObjects.rawValue), width: .w32)
                emitBranch(.eq, to: slow)

                asm.bind(doSlowCopy)
                emitCopyValueSlowCall(
                    dstBase: .x4,
                    dstOffset: 0,
                    srcBase: Self.rRegs,
                    srcOffset: src
                )

                asm.bind(done)
            }

            /// Fast dense-array `for..of` / destructuring step matching `Execute.swift`'s `arrayStep`
            /// and `ExecuteIteration.swift`'s end-of-array termination, routing 64-step polls to
            /// `chargeLoop` so loops over arrays never trigger false `performOne` deopts.
            private mutating func emitIteratorArrayStep(_ insn: JSInstruction, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let pair = Int(insn.operands[1].word)
                let isLoop = insn.opcode == .iteratorNext
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                let promotedSpills = activeLoop?.loop.writableSpills ?? []

                let checkEnd = asm.makeLabel()
                let elemStepCharged = asm.makeLabel()
                let elemReady = asm.makeLabel()
                let endStepCharged = asm.makeLabel()
                let done = asm.makeLabel()

                // `pair` holds the array object, `pair + 16` holds the raw Int index in a number payload.
                load8(.x9, base: Self.rRegs, offset: pair + 16 + tagOffset)
                guardTagIsNumber(.x9, slow: slow)
                load8(.x9, base: Self.rRegs, offset: pair + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                emitBranch(.ne, to: slow)

                load64(.x0, base: Self.rRegs, offset: pair)
                load8(.x9, base: .x0, offset: jitOffsets.object.kind)
                asm.cmp(.x9, imm12: UInt32(jitOffsets.object.kindArray), width: .w32)
                emitBranch(.ne, to: slow)

                load64(.x1, base: Self.rRegs, offset: pair + 16)
                load64(
                    .x2,
                    base: .x0,
                    offset: jitOffsets.object.elements + jitOffsets.denseElements.storage
                )
                asm.cbz(.x2, checkEnd)
                load32(.x3, base: .x2, offset: jitOffsets.denseElements.headerCount)
                asm.cmp(.x1, .x3)
                asm.b(.hs, checkEnd)

                // Dense element available: charge 1 step (routing 64-step poll to `chargeLoop`).
                let elemChargeStub = addChargeLoopStub(
                    wordIndex: insn.start,
                    steps: 1,
                    targetLabel: elemStepCharged,
                    promotedSpills: promotedSpills
                )
                load64(.x5, base: Self.rState, offset: jitOffsets.executionState.stepsRemaining)
                asm.and(.x6, .x5, bitmask: 63)
                emitCBZ(.x6, width: .x64, to: elemChargeStub)
                asm.sub(.x5, .x5, imm12: 1)
                store64(.x5, base: Self.rState, offset: jitOffsets.executionState.stepsRemaining)
                asm.b(elemReady)

                asm.bind(elemStepCharged)
                load64(.x0, base: Self.rRegs, offset: pair)
                load64(.x1, base: Self.rRegs, offset: pair + 16)
                load64(
                    .x2,
                    base: .x0,
                    offset: jitOffsets.object.elements + jitOffsets.denseElements.storage
                )

                asm.bind(elemReady)
                // Element address: `storage + (1 + header.vacant + index) * 16`.
                load32(.x3, base: .x2, offset: jitOffsets.denseElements.headerVacant)
                asm.add(.x3, .x1, .x3)
                asm.add(.x3, .x3, imm12: 1)
                asm.add(.x4, .x2, .x3, shift: .lsl, amount: 4)

                // Advance index and copy element into `dst`.
                asm.add(.x1, .x1, imm12: 1)
                store64(.x1, base: Self.rRegs, offset: pair + 16)
                emitCopyValue(
                    srcBase: .x4,
                    srcOffset: 0,
                    dstBase: Self.rRegs,
                    dstOffset: dst
                )
                asm.b(done)

                // End-of-array termination (`index >= storedLength`); sparse holes fall back to `slow`.
                asm.bind(checkEnd)
                load32(
                    .x3,
                    base: .x0,
                    offset: jitOffsets.object.elements + jitOffsets.denseElements.storedLength
                )
                asm.cmp(.x1, .x3)
                emitBranch(.lo, to: slow)

                let endChargeStub = addChargeLoopStub(
                    wordIndex: insn.start,
                    steps: 1,
                    targetLabel: endStepCharged,
                    promotedSpills: promotedSpills
                )
                load64(.x5, base: Self.rState, offset: jitOffsets.executionState.stepsRemaining)
                asm.and(.x6, .x5, bitmask: 63)
                emitCBZ(.x6, width: .x64, to: endChargeStub)
                asm.sub(.x5, .x5, imm12: 1)
                store64(.x5, base: Self.rState, offset: jitOffsets.executionState.stepsRemaining)

                asm.bind(endStepCharged)
                // Clear `pair` (`registers.store(.undefined)`), releasing the iterated array reference.
                emitAddress(into: .x0, base: Self.rRegs, offset: pair)
                asm.ldr(.x9, base: Self.rRuntime, offset: clearValueOffset)
                asm.blr(.x9)

                if isLoop {
                    let exitWord = insn.start + Int(insn.operands[2].word)
                    asm.b(targetLabel(forWord: exitWord))
                } else {
                    ensurePlainDst(offset: dst)
                    storeUndefined(base: Self.rRegs, offset: dst)
                }

                asm.bind(done)
            }

            // MARK: - In-Place Direct C-ABI Helpers & Guard Opcodes

            private mutating func emitVoidPCHelper(_ insn: JSInstruction, helperOffset: Int) {
                asm.mov(.x0, Self.rState)
                asm.mov(.x1, Self.rFrame)
                emitAddress(
                    into: .x2,
                    base: Self.rWords,
                    offset: insn.start * MemoryLayout<Int32>.stride
                )
                asm.ldr(.x9, base: Self.rRuntime, offset: helperOffset)
                asm.blr(.x9)
            }

            private mutating func emitVoidFrameHelper(helperOffset: Int) {
                asm.mov(.x0, Self.rState)
                asm.mov(.x1, Self.rFrame)
                asm.ldr(.x9, base: Self.rRuntime, offset: helperOffset)
                asm.blr(.x9)
            }

            private mutating func emitTryPCHelper(_ insn: JSInstruction, helperOffset: Int) {
                let ok = asm.makeLabel()
                asm.mov(.x0, Self.rState)
                asm.mov(.x1, Self.rFrame)
                emitAddress(
                    into: .x2,
                    base: Self.rWords,
                    offset: insn.start * MemoryLayout<Int32>.stride
                )
                asm.mov(.x3, Self.rOutFrame)
                asm.mov(.x4, Self.rOutPC)
                asm.ldr(.x9, base: Self.rRuntime, offset: helperOffset)
                asm.blr(.x9)
                asm.cbnz(.x0, ok, width: .w32)
                asm.ldr(.x9, base: Self.rOutFrame, offset: 0)
                emitCBZ(.x9, width: .x64, to: epilogueFalse)
                asm.b(epilogueTrue)
                asm.bind(ok)
            }

            private mutating func emitForInNext(_ insn: JSInstruction) {
                let exitWord = insn.start + Int(insn.operands[2].word)
                let done = asm.makeLabel()
                let notContinue = asm.makeLabel()
                asm.mov(.x0, Self.rState)
                asm.mov(.x1, Self.rFrame)
                emitAddress(
                    into: .x2,
                    base: Self.rWords,
                    offset: insn.start * MemoryLayout<Int32>.stride
                )
                asm.mov(.x3, Self.rOutFrame)
                asm.mov(.x4, Self.rOutPC)
                asm.ldr(.x9, base: Self.rRuntime, offset: forInNextOffset)
                asm.blr(.x9)
                // Return value in w0 (Int8): 1 = continue, 0 = exit loop, -1 = threw/error.
                asm.cmp(.x0, imm12: 1, width: .w32)
                asm.b(.eq, done)
                asm.cbz(.x0, notContinue, width: .w32)
                asm.ldr(.x9, base: Self.rOutFrame, offset: 0)
                emitCBZ(.x9, width: .x64, to: epilogueFalse)
                asm.b(epilogueTrue)
                asm.bind(notContinue)
                asm.b(targetLabel(forWord: exitWord))
                asm.bind(done)
            }

            private mutating func emitIteratorClose(_ insn: JSInstruction) {
                let pair = Int(insn.operands[0].word)
                let done = asm.makeLabel()
                // Fast no-op when iteration already ended (`pair` holds `undefined`).
                load8(.x9, base: Self.rRegs, offset: pair + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.undefinedTag), width: .w32)
                let doClose = asm.makeLabel()
                asm.b(.ne, doClose)
                load64(.x10, base: Self.rRegs, offset: pair)
                asm.cbz(.x10, done)
                asm.bind(doClose)
                emitTryPCHelper(insn, helperOffset: iteratorCloseOffset)
                asm.bind(done)
            }

            private mutating func emitRequireObject(_ insn: JSInstruction, nextWord: Int?) {
                let src = Int(insn.operands[0].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                // Both `undefined` and `null` share `JSValueWords.undefinedTag` (0xC0).
                load8(.x9, base: Self.rRegs, offset: src + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.undefinedTag), width: .w32)
                emitBranch(.eq, to: slow)
            }

            private mutating func emitCheckThis(_ insn: JSInstruction, nextWord: Int?) {
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                let thisOffset = JSBytecode.thisRegister * MemoryLayout<JSValue>.stride
                load8(.x9, base: Self.rRegs, offset: thisOffset + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                emitBranch(.ne, to: slow)
            }

            private mutating func emitEndFinally(_ insn: JSInstruction, nextWord: Int?) {
                let completion = Int(insn.operands[0].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                load8(.x9, base: Self.rRegs, offset: completion + tagOffset)
                guardTagIsNumber(.x9, slow: slow)
                load64(.x10, base: Self.rRegs, offset: completion)
                // `JSExceptionHandler.thrownCompletion == 1.0` (`0x3FF0_0000_0000_0000`).
                asm.movz(.x11, 0x3FF0, shift: 48)
                asm.cmp(.x10, .x11)
                emitBranch(.eq, to: slow)
            }

            // MARK: - Calls & Return

            private mutating func emitCall(_ insn: JSInstruction, isMethod: Bool, nextWord: Int?) {
                let done = asm.makeLabel()
                let reloadLabel = activeLoop != nil ? addPromotedReloadStub(doneLabel: done) : nil
                let slow = addCallSlowStub(
                    wordIndex: insn.start,
                    nextWord: nextWord,
                    doneLabel: done,
                    reloadLabel: reloadLabel
                )
                emitCallDispatch(
                    insn: insn,
                    result: Int(insn.operands[0].word),
                    window: Int(insn.operands[1].word),
                    argCount: Int(insn.operands[2].word),
                    isMethod: isMethod,
                    callerStep: UInt8(JSBytecode.callLength),
                    calleePreloadedInX0: false,
                    allowForwardingCall: true,
                    done: done,
                    reloadLabel: reloadLabel,
                    slow: slow
                )
            }

            private mutating func emitApplyElements(_ insn: JSInstruction, nextWord: Int?) {
                let result = Int(insn.operands[0].word)
                let window = Int(insn.operands[1].word)
                let count = Int(insn.operands[2].word)
                let done = asm.makeLabel()
                let reloadLabel = activeLoop != nil ? addPromotedReloadStub(doneLabel: done) : nil
                let slow = addCallSlowStub(
                    wordIndex: insn.start,
                    nextWord: nextWord,
                    doneLabel: done,
                    reloadLabel: reloadLabel
                )
                guard count >= 1 else {
                    asm.b(slow)
                    asm.bind(done)
                    return
                }
                let obj = jitOffsets.object
                let fn = jitOffsets.function

                // Fast path when `window[0]` is `Function.prototype.apply` (`forwarding == .apply`):
                // `window[1]` is the target function, `window[2]` is `this`, `window[3..]` are elements.
                load8(.x9, base: Self.rRegs, offset: window + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                emitBranch(.ne, to: slow)
                load64(.x0, base: Self.rRegs, offset: window)
                load8(.x1, base: .x0, offset: obj.kind)
                asm.cmp(.x1, imm12: UInt32(obj.kindFunction), width: .w32)
                emitBranch(.ne, to: slow)
                load8(.x1, base: .x0, offset: fn.forwarding)
                asm.cmp(.x1, imm12: UInt32(JSFunction.Forwarding.apply.rawValue), width: .w32)
                emitBranch(.ne, to: slow)

                emitCallDispatch(
                    insn: insn,
                    result: result,
                    window: window + MemoryLayout<JSValue>.stride,
                    argCount: count - 1,
                    isMethod: true,
                    callerStep: UInt8(JSBytecode.callLength),
                    calleePreloadedInX0: false,
                    allowForwardingCall: false,
                    done: done,
                    reloadLabel: reloadLabel,
                    slow: slow
                )
            }

            private mutating func emitCallWithSpread(_ insn: JSInstruction, nextWord: Int?) {
                let done = asm.makeLabel()
                let reloadLabel = activeLoop != nil ? addPromotedReloadStub(doneLabel: done) : nil
                let stub = CallSlowStub(
                    label: asm.makeLabel(),
                    wordIndex: insn.start,
                    nextWord: nextWord,
                    doneLabel: done,
                    reloadLabel: reloadLabel,
                    promotedSpills: activeLoop?.loop.writableSpills ?? [],
                    helperOffset: callSlowOffset
                )
                emitCallSlowDispatch(stub)
                asm.bind(done)
            }

            private mutating func emitCallNamed(_ insn: JSInstruction, nextWord: Int?) {
                let result = Int(insn.operands[0].word)
                let window = Int(insn.operands[1].word)
                let argCount = Int(insn.operands[2].word)
                let cacheOffset = Int(insn.operands[4].word)
                let done = asm.makeLabel()
                let reloadLabel = activeLoop != nil ? addPromotedReloadStub(doneLabel: done) : nil
                let slow = addCallSlowStub(
                    wordIndex: insn.start,
                    nextWord: nextWord,
                    doneLabel: done,
                    reloadLabel: reloadLabel
                )
                let rc = jitOffsets.readCache
                let obj = jitOffsets.object

                let checkInherited = asm.makeLabel()
                let depthZero = asm.makeLabel()
                let hopLoop = asm.makeLabel()
                let loadFromHolder = asm.makeLabel()
                let haveMethodSlot = asm.makeLabel()
                let updateWindow = asm.makeLabel()
                let haveCallee = asm.makeLabel()

                // Receiver lives in `window + 1` (byte offset `window + 16`).
                load8(.x9, base: Self.rRegs, offset: window + 16 + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                emitBranch(.ne, to: slow)

                load64(.x0, base: Self.rRegs, offset: window + 16)
                load32(.x1, base: .x0, offset: obj.shapeID)
                load32(.x2, base: Self.rReadCaches, offset: cacheOffset + rc.ownShape)
                asm.cmp(.x1, .x2, width: .w32)
                asm.b(.ne, checkInherited)

                // Monomorphic own-data hit (e.g. `Math.sqrt`, `Math.abs`).
                load32(.x3, base: Self.rReadCaches, offset: cacheOffset + rc.ownSlot)
                load64(.x4, base: .x0, offset: obj.slots)
                asm.add(.x4, .x4, .x3, shift: .lsl, amount: 4)
                asm.b(haveMethodSlot)

                // Polymorphic inherited-data hit on `readCache.first` + `readCache.more`
                // (e.g. `Array.prototype.push`, polymorphic class method calls).
                let polyLoop = asm.makeLabel()
                let matchedEntry = asm.makeLabel()
                asm.bind(checkInherited)
                emitAddress(into: .x8, base: Self.rReadCaches, offset: cacheOffset + rc.first)
                load32(.x2, base: .x8, offset: rc.entryReceiver)
                asm.cmp(.x1, .x2, width: .w32)
                asm.b(.eq, matchedEntry)

                load8(.x3, base: Self.rReadCaches, offset: cacheOffset + rc.count)
                asm.subs(.x3, .x3, imm12: 1, width: .w32)
                emitBranch(.le, to: slow)
                load64(.x8, base: Self.rReadCaches, offset: cacheOffset + rc.more)
                emitCBZ(.x8, width: .x64, to: slow)
                asm.bind(polyLoop)
                load32(.x2, base: .x8, offset: rc.entryReceiver)
                asm.cmp(.x1, .x2, width: .w32)
                asm.b(.eq, matchedEntry)
                asm.add(.x8, .x8, imm12: UInt32(rc.entryStride))
                asm.subs(.x3, .x3, imm12: 1, width: .w32)
                asm.b(.gt, polyLoop)
                asm.b(slow)

                asm.bind(matchedEntry)
                load8(.x2, base: .x8, offset: rc.entryKind)
                asm.cmp(.x2, imm12: UInt32(JSReadEntry.Kind.data.rawValue), width: .w32)
                emitBranch(.ne, to: slow)
                load8(.x3, base: .x8, offset: rc.entryDepth)
                asm.cbz(.x3, depthZero, width: .w32)

                asm.mov(.x5, .x0)
                emitAddress(into: .x6, base: .x8, offset: rc.entryHops)
                asm.bind(hopLoop)
                load64(.x5, base: .x5, offset: obj.prototypeRef)
                emitCBZ(.x5, width: .x64, to: slow)
                load32(.x2, base: .x5, offset: obj.shapeID)
                load32(.x7, base: .x6, offset: 0)
                asm.cmp(.x2, .x7, width: .w32)
                emitBranch(.ne, to: slow)
                asm.add(.x6, .x6, imm12: 4)
                asm.subs(.x3, .x3, imm12: 1, width: .w32)
                asm.b(.ne, hopLoop)
                asm.b(loadFromHolder)

                asm.bind(depthZero)
                asm.mov(.x5, .x0)

                asm.bind(loadFromHolder)
                load32(.x3, base: .x8, offset: rc.entrySlot)
                load64(.x4, base: .x5, offset: obj.slots)
                asm.add(.x4, .x4, .x3, shift: .lsl, amount: 4)

                // Method slot in `x4`: require `.object`, reuse `window[0]` when same callee.
                asm.bind(haveMethodSlot)
                load8(.x9, base: .x4, offset: tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                emitBranch(.ne, to: slow)
                load64(.x0, base: .x4, offset: 0)

                load8(.x9, base: Self.rRegs, offset: window + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                asm.b(.ne, updateWindow)
                load64(.x10, base: Self.rRegs, offset: window)
                asm.cmp(.x10, .x0)
                asm.b(.eq, haveCallee)

                asm.bind(updateWindow)
                emitCopyValueSlowCall(
                    dstBase: Self.rRegs,
                    dstOffset: window,
                    srcBase: .x4,
                    srcOffset: 0
                )
                load64(.x0, base: Self.rRegs, offset: window)

                asm.bind(haveCallee)
                emitCallDispatch(
                    insn: insn,
                    result: result,
                    window: window,
                    argCount: argCount,
                    isMethod: true,
                    callerStep: UInt8(JSBytecode.callNamedLength),
                    calleePreloadedInX0: true,
                    allowForwardingCall: true,
                    done: done,
                    reloadLabel: reloadLabel,
                    slow: slow
                )
            }

            private mutating func emitFrameHeaderStore(
                base: ARM64Reg,
                callerStep: UInt8,
                knownStrict: Bool?
            ) {
                let fr = jitOffsets.frame
                let state = jitOffsets.executionState
                let canFuse =
                    fr.scopeDepth % 8 == 0
                    && fr.flags == fr.scopeDepth + 4
                    && fr.callerIsStrict == fr.scopeDepth + 6
                    && fr.callerStep == fr.scopeDepth + 7
                if canFuse, let strictVal = knownStrict {
                    let packed: UInt64 =
                        (UInt64(strictVal ? 1 : 0) << 48) | (UInt64(callerStep) << 56)
                    asm.movz(.x12, UInt16(packed >> 48), shift: 48)
                    store64(.x12, base: base, offset: fr.scopeDepth)
                } else {
                    store32(.xzr, base: base, offset: fr.scopeDepth)
                    store16(.xzr, base: base, offset: fr.flags)
                    if let strictVal = knownStrict {
                        asm.movz(.x12, strictVal ? 1 : 0, width: .w32)
                    } else {
                        load8(.x12, base: Self.rState, offset: state.strict)
                    }
                    store8(.x12, base: base, offset: fr.callerIsStrict)
                    asm.movz(.x12, UInt16(callerStep), width: .w32)
                    store8(.x12, base: base, offset: fr.callerStep)
                }
            }

            /// Emits the general plain JIT-to-JIT JS function call push & jump sequence.
            /// Expects: `x0 = calleeObj`, `x1 = calleeCode`, `x2 = jitEntry`.
            private mutating func emitPlainJITCallPush(
                insn: JSInstruction,
                result: Int,
                window: Int,
                argCount: Int,
                isMethod: Bool,
                callerStep: UInt8,
                done: ARM64Assembler.Label,
                reloadLabel: ARM64Assembler.Label?,
                slow: ARM64Assembler.Label
            ) {
                let state = jitOffsets.executionState
                let fs = jitOffsets.frameStack
                let fr = jitOffsets.frame
                let bc = jitOffsets.bytecode
                let fn = jitOffsets.function

                load8(.x3, base: .x1, offset: bc.isCalledPlainly)
                if isMethod {
                    let plainOk = asm.makeLabel()
                    asm.cbnz(.x3, plainOk, width: .w32)
                    load8(.x3, base: .x1, offset: bc.isCalledPlainlyOnObjects)
                    emitCBZ(.x3, width: .w32, to: slow)
                    load8(.x3, base: Self.rRegs, offset: window + 16 + tagOffset)
                    asm.cmp(.x3, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                    emitBranch(.ne, to: slow)
                    asm.bind(plainOk)
                } else {
                    emitCBZ(.x3, width: .w32, to: slow)
                    guardIsPlain(base: Self.rRegs, offset: window + 16, scratch: .x3, tmp: .x4, slow: slow)
                }

                // depth < maximumCallDepth
                load64(.x3, base: Self.rState, offset: state.callDepth)
                load64(.x4, base: Self.rState, offset: state.maximumCallDepth)
                asm.cmp(.x3, .x4)
                emitBranch(.ge, to: slow)

                // argCount <= registerCount
                load64(.x4, base: .x1, offset: bc.registerCount)
                asm.movImmediate(.x5, Int64(argCount))
                asm.cmp(.x5, .x4)
                emitBranch(.gt, to: slow)

                // frameStack.holdsRegisters(upTo: end) && frameStack.openFrame != nil
                emitAddress(into: .x7, base: Self.rRegs, offset: window + 32)
                asm.add(.x8, .x7, .x4, shift: .lsl, amount: 4)
                load64(.x9, base: Self.rState, offset: state.frameStack + fs.registersEnd)
                asm.cmp(.x8, .x9)
                emitBranch(.hi, to: slow)

                load64(.x9, base: Self.rState, offset: state.frameStack + fs.framesTop)
                load64(.x10, base: Self.rState, offset: state.frameStack + fs.framesEnd)
                asm.sub(.x10, .x10, .x9)
                asm.cmp(.x10, imm12: UInt32(fr.stride))
                emitBranch(.le, to: slow)

                // Spill promoted loop registers before any poll or callee jump so an exception,
                // deopt, or trampoline exit leaves memory up to date while `d8..d15` remain hot.
                if let active = activeLoop {
                    emitSpillPromotedRegisters(active.loop.writableSpills)
                }

                // Live: x0=calleeObj, x1=calleeCode, x2=jitEntry, x3=depth, x4=registerCount,
                //       x7=calleeRegs, x8=end, x9=entered.
                load64(.x10, base: Self.rState, offset: state.frameStack + fs.registersTop)
                load64(.x11, base: .x1, offset: bc.parameterCount)
                asm.movImmediate(.x12, Int64(argCount))
                asm.cmp(.x12, .x11)
                asm.csel(.x11, .x12, .x11, .lt)
                asm.add(.x11, .x7, .x11, shift: .lsl, amount: 4)
                asm.cmp(.x10, .x8)
                asm.csel(.x12, .x10, .x8, .lo)

                // Check step poll boundary first so the 98.5% fast path fuses the plain-register
                // check and `undefined` initialization into a single pass over `[x11, end)`.
                let chargeSlow = asm.makeLabel()
                let registersReady = asm.makeLabel()
                load64(.x5, base: .x1, offset: bc.entrySteps)
                asm.add(.x5, .x5, imm12: 2)
                load64(.x6, base: Self.rState, offset: state.stepsRemaining)
                asm.and(.x13, .x6, bitmask: 63)
                asm.cmp(.x13, .x5)
                asm.b(.lo, chargeSlow)

                // Fast path (`remaining & 63 >= steps`): single fused pass over `[x11, used)` and
                // `[used, end)`. Skip both loops completely when `x11 >= x8`.
                asm.movz(.x14, 0x00C0, shift: 48)
                let fastFresh = asm.makeLabel()
                let fastDone = asm.makeLabel()
                asm.cmp(.x11, .x8)
                asm.b(.hs, fastDone)
                asm.cmp(.x11, .x12)
                asm.b(.hs, fastFresh)
                let fastUsedLoop = asm.makeLabel()
                asm.bind(fastUsedLoop)
                guardIsReferenceFree(base: .x11, offset: 0, scratch: .x13, tmp: .x15, slow: slow)
                asm.stp(.xzr, .x14, base: .x11, offset: 0)
                asm.add(.x11, .x11, imm12: 16)
                asm.cmp(.x11, .x12)
                asm.b(.lo, fastUsedLoop)

                asm.bind(fastFresh)
                asm.cmp(.x11, .x8)
                asm.b(.hs, fastDone)
                let fastFreshLoop = asm.makeLabel()
                asm.bind(fastFreshLoop)
                asm.stp(.xzr, .x14, base: .x11, offset: 0)
                asm.add(.x11, .x11, imm12: 16)
                asm.cmp(.x11, .x8)
                asm.b(.lo, fastFreshLoop)

                asm.bind(fastDone)
                asm.sub(.x6, .x6, .x5)
                store64(.x6, base: Self.rState, offset: state.stepsRemaining)
                asm.b(registersReady)

                // Periodic 64-step poll path (~1.5% of calls): verify `[x11, used)` is reference-free
                // without mutating before `chargeLoop`, then initialize `[x11, end)`.
                asm.bind(chargeSlow)
                let slowCheckDone = asm.makeLabel()
                let slowCheckLoop = asm.makeLabel()
                asm.mov(.x13, .x11)
                asm.cmp(.x13, .x12)
                asm.b(.hs, slowCheckDone)
                asm.bind(slowCheckLoop)
                guardIsReferenceFree(base: .x13, offset: 0, scratch: .x14, tmp: .x15, slow: slow)
                asm.add(.x13, .x13, imm12: 16)
                asm.cmp(.x13, .x12)
                asm.b(.lo, slowCheckLoop)
                asm.bind(slowCheckDone)

                asm.mov(.x0, Self.rState)
                asm.mov(.x1, Self.rFrame)
                emitAddress(
                    into: .x2,
                    base: Self.rWords,
                    offset: insn.start * MemoryLayout<Int32>.stride
                )
                asm.mov(.x3, .x5)
                asm.mov(.x4, Self.rOutFrame)
                asm.mov(.x5, Self.rOutPC)
                asm.ldr(.x9, base: Self.rRuntime, offset: chargeLoopOffset)
                asm.blr(.x9)
                let chargeOk = asm.makeLabel()
                asm.cbnz(.x0, chargeOk, width: .w32)
                asm.ldr(.x9, base: Self.rOutFrame, offset: 0)
                emitCBZ(.x9, width: .x64, to: epilogueFalse)
                asm.b(epilogueTrue)

                asm.bind(chargeOk)
                load64(.x0, base: Self.rRegs, offset: window)
                load64(.x1, base: .x0, offset: fn.code)
                load64(.x2, base: .x1, offset: bc.jitEntry)
                load64(.x3, base: Self.rState, offset: state.callDepth)
                load64(.x4, base: .x1, offset: bc.registerCount)
                emitAddress(into: .x7, base: Self.rRegs, offset: window + 32)
                asm.add(.x8, .x7, .x4, shift: .lsl, amount: 4)
                load64(.x9, base: Self.rState, offset: state.frameStack + fs.framesTop)
                load64(.x10, base: Self.rState, offset: state.frameStack + fs.registersTop)
                load64(.x11, base: .x1, offset: bc.parameterCount)
                asm.movImmediate(.x12, Int64(argCount))
                asm.cmp(.x12, .x11)
                asm.csel(.x11, .x12, .x11, .lt)
                asm.add(.x11, .x7, .x11, shift: .lsl, amount: 4)

                asm.movz(.x14, 0x00C0, shift: 48)
                let slowInitLoop = asm.makeLabel()
                asm.cmp(.x11, .x8)
                asm.b(.hs, registersReady)
                asm.bind(slowInitLoop)
                asm.stp(.xzr, .x14, base: .x11, offset: 0)
                asm.add(.x11, .x11, imm12: 16)
                asm.cmp(.x11, .x8)
                asm.b(.lo, slowInitLoop)

                asm.bind(registersReady)

                // Commit caller pc, non-method undefined receiver, and frameStack.top.
                emitAddress(
                    into: .x11,
                    base: Self.rWords,
                    offset: insn.start * MemoryLayout<Int32>.stride
                )
                store64(.x11, base: Self.rFrame, offset: fr.instruction)
                if !isMethod {
                    emitAddress(into: .x15, base: Self.rRegs, offset: window + 16)
                    asm.stp(.xzr, .x14, base: .x15, offset: 0)
                }
                asm.cmp(.x10, .x8)
                asm.csel(.x11, .x8, .x10, .lo)
                store64(.x11, base: Self.rState, offset: state.frameStack + fs.registersTop)

                // Push `JSFrame` at `entered` (`x9`).
                store64(.x7, base: .x9, offset: fr.registers)
                load64(.x11, base: .x0, offset: fn.closureRef)
                store64(.x11, base: .x9, offset: fr.scope)
                load64(.x11, base: .x1, offset: bc.words)
                store64(.x11, base: .x9, offset: fr.instruction)
                emitFrameHeaderStore(
                    base: .x9,
                    callerStep: callerStep,
                    knownStrict: hasSetStrict ? nil : code.strict
                )
                store64(.x10, base: .x9, offset: fr.callerTop)
                emitAddress(into: .x12, base: Self.rRegs, offset: result)
                store64(.x12, base: .x9, offset: fr.result)
                store64(.x1, base: .x9, offset: fr.code)
                store64(Self.rFrame, base: .x9, offset: fr.caller)
                load64(.x12, base: Self.rState, offset: state.sourceDepth)
                store64(.x12, base: .x9, offset: fr.sourceDepth)

                // Direct JIT-to-JIT return address: stay in promoted loop if callee preserves `d8..d15`,
                // else route return through `reloadLabel` to restore `d8..d15` from memory.
                if let reloadLabel {
                    let keepDone = asm.makeLabel()
                    asm.adr(.x12, done)
                    load8(.x13, base: .x1, offset: bc.jitUsesCalleeSavedFP)
                    asm.cbz(.x13, keepDone, width: .w32)
                    asm.adr(.x12, reloadLabel)
                    asm.bind(keepDone)
                    store64(.x12, base: .x9, offset: fr.callerNativeResume)
                } else {
                    asm.adr(.x12, done)
                    store64(.x12, base: .x9, offset: fr.callerNativeResume)
                }

                // Update `ExecutionState` for entered frame.
                asm.add(.x12, .x9, imm12: UInt32(fr.stride))
                store64(.x12, base: Self.rState, offset: state.frameStack + fs.framesTop)
                asm.add(.x3, .x3, imm12: 1)
                store64(.x3, base: Self.rState, offset: state.callDepth)
                load8(.x12, base: .x1, offset: bc.strict)
                store8(.x12, base: Self.rState, offset: state.strict)
                store64(.x9, base: Self.rState, offset: state.frame)

                // Switch pinned registers to callee and jump straight to callee's word-0 native code.
                asm.mov(Self.rFrame, .x9)
                asm.mov(Self.rRegs, .x7)
                load64(Self.rConsts, base: .x1, offset: bc.constants)
                load64(Self.rReadCaches, base: .x1, offset: bc.readCaches)
                asm.mov(Self.rWords, .x11)
                load64(Self.rWriteCaches, base: .x1, offset: bc.writeCaches)

                asm.add(.x12, .x2, imm12: UInt32(Self.prologueByteSize))
                asm.br(.x12)
            }

            private mutating func emitCallDispatch(
                insn: JSInstruction,
                result: Int,
                window: Int,
                argCount: Int,
                isMethod: Bool,
                callerStep: UInt8,
                calleePreloadedInX0: Bool,
                allowForwardingCall: Bool,
                done: ARM64Assembler.Label,
                reloadLabel: ARM64Assembler.Label?,
                slow: ARM64Assembler.Label
            ) {
                let state = jitOffsets.executionState
                let fs = jitOffsets.frameStack
                let fr = jitOffsets.frame
                let bc = jitOffsets.bytecode
                let fn = jitOffsets.function
                let obj = jitOffsets.object

                let tryDirectBuiltin = asm.makeLabel()
                let haveJitEntry = asm.makeLabel()
                let callDirectHelper = asm.makeLabel()

                if !calleePreloadedInX0 {
                    load8(.x9, base: Self.rRegs, offset: window + tagOffset)
                    asm.cmp(.x9, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                    emitBranch(.ne, to: slow)
                    load64(.x0, base: Self.rRegs, offset: window)
                }

                // Direct self-recursion fast path (`calleeObj == rRegs[-2]` or `calleeCode == currentCode`):
                // checks identical closure pointer first (skipping `obj.kind`, `fn.code`, `fr.code` loads),
                // unrolls small fresh register clears, fuses the 8-byte frame header, records
                // `callerNativeResume`, and branches directly with PC-relative `b insnLabels[0]`.
                let selfEntrySteps = code.entrySteps + 2
                if !isMethod && code.isCalledPlainly && argCount <= code.registerCount
                    && selfEntrySteps > 0 && selfEntrySteps <= 63
                {
                    let notSelfObj = asm.makeLabel()
                    let selfCheckTail = asm.makeLabel()
                    let notSelfCall = asm.makeLabel()

                    load64(
                        .x9,
                        base: Self.rRegs,
                        offset: JSBytecode.functionRegister * MemoryLayout<JSValue>.stride
                    )
                    asm.cmp(.x0, .x9)
                    asm.b(.ne, notSelfObj)

                    // Same JSFunction closure object: `x1 = rFrame.code` and scope matches `rFrame.scope`
                    // whenever `!hasScopeOpcodes`.
                    load64(.x1, base: Self.rFrame, offset: fr.code)
                    asm.b(selfCheckTail)

                    asm.bind(notSelfObj)
                    load8(.x1, base: .x0, offset: obj.kind)
                    asm.cmp(.x1, imm12: UInt32(obj.kindFunction), width: .w32)
                    emitBranch(.ne, to: slow)
                    load64(.x1, base: .x0, offset: fn.code)
                    asm.cbz(.x1, tryDirectBuiltin)
                    load64(.x9, base: Self.rFrame, offset: fr.code)
                    asm.cmp(.x1, .x9)
                    asm.b(.ne, notSelfCall)

                    asm.bind(selfCheckTail)
                    guardIsReferenceFree(
                        base: Self.rRegs,
                        offset: window + 16,
                        scratch: .x3,
                        tmp: .x4,
                        slow: slow
                    )
                    load64(.x3, base: Self.rState, offset: state.callDepth)
                    load64(.x4, base: Self.rState, offset: state.maximumCallDepth)
                    asm.cmp(.x3, .x4)
                    emitBranch(.ge, to: slow)

                    emitAddress(into: .x7, base: Self.rRegs, offset: window + 32)
                    let selfRegBytes = code.registerCount * MemoryLayout<JSValue>.stride
                    emitAddress(into: .x8, base: .x7, offset: selfRegBytes)
                    load64(.x9, base: Self.rState, offset: state.frameStack + fs.registersEnd)
                    asm.cmp(.x8, .x9)
                    emitBranch(.hi, to: slow)

                    load64(.x9, base: Self.rState, offset: state.frameStack + fs.framesTop)
                    load64(.x10, base: Self.rState, offset: state.frameStack + fs.framesEnd)
                    asm.sub(.x10, .x10, .x9)
                    asm.cmp(.x10, imm12: UInt32(fr.stride))
                    emitBranch(.le, to: slow)

                    // Fall back to general path on the ~1.5% periodic 64-step poll boundary.
                    load64(.x6, base: Self.rState, offset: state.stepsRemaining)
                    asm.and(.x13, .x6, bitmask: 63)
                    asm.cmp(.x13, imm12: UInt32(selfEntrySteps))
                    asm.b(.lo, notSelfCall)

                    if let active = activeLoop {
                        emitSpillPromotedRegisters(active.loop.writableSpills)
                    }

                    load64(.x10, base: Self.rState, offset: state.frameStack + fs.registersTop)
                    asm.movz(.x14, 0x00C0, shift: 48)
                    let initStartIdx = min(argCount, code.parameterCount)
                    let clearCount = code.registerCount - initStartIdx
                    if clearCount > 0 {
                        emitAddress(
                            into: .x11,
                            base: .x7,
                            offset: initStartIdx * MemoryLayout<JSValue>.stride
                        )
                        let selfInitDone = asm.makeLabel()
                        if clearCount <= 6 {
                            // Fast unrolled path when `frameStack.top <= calleeRegs + initStartIdx`
                            // (growing deeper on the register stack: all slots are fresh).
                            let selfHasUsed = asm.makeLabel()
                            asm.cmp(.x10, .x11)
                            asm.b(.hi, selfHasUsed)
                            for idx in initStartIdx..<code.registerCount {
                                asm.stp(.xzr, .x14, base: .x7, offset: idx * MemoryLayout<JSValue>.stride)
                            }
                            asm.b(selfInitDone)

                            asm.bind(selfHasUsed)
                        }
                        asm.cmp(.x10, .x8)
                        asm.csel(.x12, .x10, .x8, .lo)
                        let selfFresh = asm.makeLabel()
                        asm.cmp(.x11, .x12)
                        asm.b(.hs, selfFresh)
                        let selfUsedLoop = asm.makeLabel()
                        asm.bind(selfUsedLoop)
                        guardIsReferenceFree(base: .x11, offset: 0, scratch: .x13, tmp: .x15, slow: slow)
                        asm.stp(.xzr, .x14, base: .x11, offset: 0)
                        asm.add(.x11, .x11, imm12: 16)
                        asm.cmp(.x11, .x12)
                        asm.b(.lo, selfUsedLoop)

                        asm.bind(selfFresh)
                        asm.cmp(.x11, .x8)
                        asm.b(.hs, selfInitDone)
                        let selfFreshLoop = asm.makeLabel()
                        asm.bind(selfFreshLoop)
                        asm.stp(.xzr, .x14, base: .x11, offset: 0)
                        asm.add(.x11, .x11, imm12: 16)
                        asm.cmp(.x11, .x8)
                        asm.b(.lo, selfFreshLoop)
                        asm.bind(selfInitDone)
                    }

                    asm.sub(.x6, .x6, imm12: UInt32(selfEntrySteps))
                    store64(.x6, base: Self.rState, offset: state.stepsRemaining)
                    emitAddress(
                        into: .x11,
                        base: Self.rWords,
                        offset: insn.start * MemoryLayout<Int32>.stride
                    )
                    store64(.x11, base: Self.rFrame, offset: fr.instruction)
                    emitAddress(into: .x15, base: Self.rRegs, offset: window + 16)
                    asm.stp(.xzr, .x14, base: .x15, offset: 0)
                    asm.cmp(.x10, .x8)
                    asm.csel(.x11, .x8, .x10, .lo)
                    store64(.x11, base: Self.rState, offset: state.frameStack + fs.registersTop)

                    store64(.x7, base: .x9, offset: fr.registers)
                    load64(.x11, base: .x0, offset: fn.closureRef)
                    store64(.x11, base: .x9, offset: fr.scope)
                    store64(Self.rWords, base: .x9, offset: fr.instruction)
                    emitFrameHeaderStore(
                        base: .x9,
                        callerStep: callerStep,
                        knownStrict: hasSetStrict ? nil : code.strict
                    )
                    store64(.x10, base: .x9, offset: fr.callerTop)
                    emitAddress(into: .x12, base: Self.rRegs, offset: result)
                    store64(.x12, base: .x9, offset: fr.result)
                    store64(.x1, base: .x9, offset: fr.code)
                    store64(Self.rFrame, base: .x9, offset: fr.caller)
                    load64(.x12, base: Self.rState, offset: state.sourceDepth)
                    store64(.x12, base: .x9, offset: fr.sourceDepth)

                    // Direct return address (always `reloadLabel` if in promoted loop since self uses `d8..d15`).
                    asm.adr(.x12, reloadLabel ?? done)
                    store64(.x12, base: .x9, offset: fr.callerNativeResume)

                    asm.add(.x12, .x9, imm12: UInt32(fr.stride))
                    store64(.x12, base: Self.rState, offset: state.frameStack + fs.framesTop)
                    asm.add(.x3, .x3, imm12: 1)
                    store64(.x3, base: Self.rState, offset: state.callDepth)
                    store64(.x9, base: Self.rState, offset: state.frame)

                    // Pinned table registers (rConsts, rReadCaches, rWords, rWriteCaches) already match!
                    asm.mov(Self.rFrame, .x9)
                    asm.mov(Self.rRegs, .x7)
                    asm.b(insnLabels[0])

                    asm.bind(notSelfCall)
                } else {
                    // Require `calleeObj.kind == .function`.
                    load8(.x1, base: .x0, offset: obj.kind)
                    asm.cmp(.x1, imm12: UInt32(obj.kindFunction), width: .w32)
                    emitBranch(.ne, to: slow)

                    // Load `calleeObj.code`; nil means native/uncompiled function (check direct built-in).
                    load64(.x1, base: .x0, offset: fn.code)
                    asm.cbz(.x1, tryDirectBuiltin)
                }

                // MARK: Direct JIT-to-JIT JS Function Call (`x0 = calleeObj`, `x1 = calleeCode`)
                load64(.x2, base: .x1, offset: bc.jitEntry)
                asm.cbnz(.x2, haveJitEntry)

                // Callee not yet JIT-compiled: compile in-place if hot (`callCount + 1 >= threshold`).
                load8(.x3, base: .x1, offset: bc.jitAttempted)
                emitCBNZ(.x3, width: .w32, to: slow)
                load32(.x3, base: Self.rState, offset: state.jitThreshold)
                asm.cmn(.x3, imm12: 1, width: .w32)
                emitBranch(.eq, to: slow)
                load32(.x4, base: .x1, offset: bc.callCount)
                asm.add(.x4, .x4, imm12: 1, width: .w32)
                asm.cmp(.x4, .x3, width: .w32)
                emitBranch(.lo, to: slow)

                asm.mov(.x0, Self.rState)
                // x1 already holds `calleeCode`.
                asm.ldr(.x9, base: Self.rRuntime, offset: compileIfHotOffset)
                asm.blr(.x9)
                emitCBZ(.x0, width: .x64, to: slow)
                asm.mov(.x2, .x0)
                load64(.x0, base: Self.rRegs, offset: window)
                load64(.x1, base: .x0, offset: fn.code)

                asm.bind(haveJitEntry)
                emitPlainJITCallPush(
                    insn: insn,
                    result: result,
                    window: window,
                    argCount: argCount,
                    isMethod: isMethod,
                    callerStep: callerStep,
                    done: done,
                    reloadLabel: reloadLabel,
                    slow: slow
                )

                // MARK: Direct Built-In Call & `Function.prototype.call` Forwarding (`code == nil`)
                asm.bind(tryDirectBuiltin)
                load8(.x2, base: .x0, offset: fn.isNative)
                emitCBZ(.x2, width: .w32, to: slow)

                if allowForwardingCall && argCount > 0 {
                    let notForwardCall = asm.makeLabel()
                    load8(.x2, base: .x0, offset: fn.forwarding)
                    asm.cmp(.x2, imm12: UInt32(JSFunction.Forwarding.call.rawValue), width: .w32)
                    asm.b(.ne, notForwardCall)

                    // `fn.call(thisArg, ...args)`: receiver (`window + 16`) is the target function,
                    // `window + 32` is its receiver, and `window + 48..` are its `argCount - 1` args.
                    let fwdWindow = window + MemoryLayout<JSValue>.stride
                    load8(.x9, base: Self.rRegs, offset: fwdWindow + tagOffset)
                    asm.cmp(.x9, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                    emitBranch(.ne, to: slow)
                    load64(.x0, base: Self.rRegs, offset: fwdWindow)
                    load8(.x1, base: .x0, offset: obj.kind)
                    asm.cmp(.x1, imm12: UInt32(obj.kindFunction), width: .w32)
                    emitBranch(.ne, to: slow)
                    load64(.x1, base: .x0, offset: fn.code)
                    emitCBZ(.x1, width: .x64, to: slow)
                    load64(.x2, base: .x1, offset: bc.jitEntry)
                    emitCBZ(.x2, width: .x64, to: slow)
                    emitPlainJITCallPush(
                        insn: insn,
                        result: result,
                        window: fwdWindow,
                        argCount: argCount - 1,
                        isMethod: true,
                        callerStep: callerStep,
                        done: done,
                        reloadLabel: reloadLabel,
                        slow: slow
                    )

                    asm.bind(notForwardCall)
                }

                load64(.x10, base: .x0, offset: fn.nativeDirect)
                emitCBZ(.x10, width: .x64, to: slow)

                // Inline `callDirectly` fast path; direct C built-ins preserve `d8..d15` per AAPCS64.
                load64(.x11, base: Self.rState, offset: state.stepsRemaining)
                asm.cmp(.x11, imm12: 2)
                emitBranch(.lt, to: slow)

                if !isMethod {
                    guardIsPlain(
                        base: Self.rRegs,
                        offset: window + 16,
                        scratch: .x9,
                        tmp: .x12,
                        slow: callDirectHelper
                    )
                }
                guardIsPlain(
                    base: Self.rRegs,
                    offset: result,
                    scratch: .x9,
                    tmp: .x12,
                    slow: callDirectHelper
                )
                if !isMethod {
                    emitAddress(into: .x15, base: Self.rRegs, offset: window + 16)
                    asm.movz(.x14, 0x00C0, shift: 48)
                    asm.stp(.xzr, .x14, base: .x15, offset: 0)
                }

                emitAddress(into: .x0, base: Self.rRegs, offset: window + 32)
                asm.movImmediate(.x1, Int64(argCount))
                emitAddress(into: .x2, base: Self.rRegs, offset: result)
                load64(.x3, base: Self.rState, offset: state.interpreter)
                asm.blr(.x10)
                emitCBZ(.x0, width: .w32, to: slow)

                let directChargePoll = addChargeLoopStub(
                    wordIndex: insn.start,
                    steps: 2,
                    targetLabel: done,
                    promotedSpills: activeLoop?.loop.writableSpills ?? []
                )
                load64(.x11, base: Self.rState, offset: state.stepsRemaining)
                asm.and(.x12, .x11, bitmask: 63)
                asm.cmp(.x12, imm12: 2)
                emitBranch(.lo, to: directChargePoll)
                asm.sub(.x11, .x11, imm12: 2)
                store64(.x11, base: Self.rState, offset: state.stepsRemaining)
                asm.b(done)

                // Non-plain result or receiver: invoke `JSJITRuntime.callDirect` in-place.
                asm.bind(callDirectHelper)
                if !allowForwardingCall {
                    // Forwarded window differs from the bytecode instruction's window operand.
                    asm.b(slow)
                } else {
                    asm.mov(.x0, Self.rState)
                    emitAddress(
                        into: .x1,
                        base: Self.rWords,
                        offset: insn.start * MemoryLayout<Int32>.stride
                    )
                    asm.mov(.x2, Self.rRegs)
                    asm.ldr(.x9, base: Self.rRuntime, offset: callDirectOffset)
                    asm.blr(.x9)
                    emitCBZ(.x0, width: .w32, to: slow)
                }

                asm.bind(done)
            }

            private mutating func emitReturn(_ insn: JSInstruction) {
                let src = Int(insn.operands[0].word)

                // Check if `src` is a known number already in an FP register (promoted `d8..d15` or
                // volatile `d16..d23`, or dirty Int32 shadow) so leaf numeric returns (`add(a, b)`)
                // can write straight to `[frame.result]` without a round-trip through `[rRegs + src]`.
                var directReturnFP: ARM64FPReg? = nil
                if let iSlot = blockCache.int32SlotIndex(for: src), blockCache.int32Slots[iSlot].dirty {
                    let xReg = BlockCache.int32Reg(for: iSlot)
                    let width: ARM64Width = blockCache.int32Slots[iSlot].kind == .signed ? .w32 : .x64
                    if let pReg = promotedFPReg(for: src) {
                        asm.scvtf(pReg, xReg, width: width)
                        blockCache.int32Slots[iSlot].dirty = false
                        directReturnFP = pReg
                    } else {
                        let fSlot = allocFPSlot(for: src)
                        let dReg = BlockCache.fpReg(for: fSlot)
                        asm.scvtf(dReg, xReg, width: width)
                        blockCache.fpSlots[fSlot].dirty = true
                        blockCache.int32Slots[iSlot].dirty = false
                        directReturnFP = dReg
                    }
                } else if let pReg = promotedFPReg(for: src) {
                    directReturnFP = pReg
                } else if let fSlot = blockCache.fpSlotIndex(for: src) {
                    directReturnFP = BlockCache.fpReg(for: fSlot)
                }

                // Snapshot dirty state for `slow` (which flushes `src` and promoted regs before `performOne`).
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nil)
                let fr = jitOffsets.frame
                let state = jitOffsets.executionState
                let fs = jitOffsets.frameStack
                let bc = jitOffsets.bytecode

                // Handle `flags == 0` (normal call) and `flags == .isGetter` (128) natively;
                // entry/constructor/setter frames fall back to `performOne`.
                let normalFlags = asm.makeLabel()
                let getterNoDirectFP = asm.makeLabel()
                let flushThenClearResultOnly = asm.makeLabel()
                let flushThenClearFrameRegs = asm.makeLabel()
                let clearResultOnly = asm.makeLabel()
                let clearFrameRegs = asm.makeLabel()
                let regsCleared = asm.makeLabel()
                let moveDone = asm.makeLabel()

                load16(.x0, base: Self.rFrame, offset: fr.flags)
                asm.cbz(.x0, normalFlags, width: .w32)
                asm.cmp(.x0, imm12: UInt32(JSFrame.Flags.isGetter.rawValue), width: .w32)
                emitBranch(.ne, to: slow)

                // Getter frame (`flags == .isGetter`): flush cached `src`, leave scopes if any,
                // and release its own window above caller's registers (`functionRegister` & `thisRegister`).
                if let dRet = directReturnFP {
                    storeNumber(dRet, base: Self.rRegs, offset: src, writeTag: true)
                }
                if hasScopeOpcodes {
                    let getterScopesDone = asm.makeLabel()
                    load32(.x0, base: Self.rFrame, offset: fr.scopeDepth)
                    asm.cbz(.x0, getterScopesDone, width: .w32)
                    asm.mov(.x0, Self.rState)
                    asm.mov(.x1, Self.rFrame)
                    asm.ldr(.x9, base: Self.rRuntime, offset: leaveScopesOffset)
                    asm.blr(.x9)
                    asm.bind(getterScopesDone)
                }
                emitAddress(
                    into: .x0,
                    base: Self.rRegs,
                    offset: JSBytecode.functionRegister * MemoryLayout<JSValue>.stride
                )
                asm.ldr(.x9, base: Self.rRuntime, offset: clearValueOffset)
                asm.blr(.x9)
                emitAddress(
                    into: .x0,
                    base: Self.rRegs,
                    offset: JSBytecode.thisRegister * MemoryLayout<JSValue>.stride
                )
                asm.ldr(.x9, base: Self.rRuntime, offset: clearValueOffset)
                asm.blr(.x9)
                asm.b(getterNoDirectFP)

                asm.bind(normalFlags)
                // Handle `scopeDepth > 0` natively by calling `leaveScopes(state, frame)` in-place.
                if hasScopeOpcodes {
                    if let dRet = directReturnFP {
                        storeNumber(dRet, base: Self.rRegs, offset: src, writeTag: true)
                        directReturnFP = nil
                    }
                    let scopesDone = asm.makeLabel()
                    load32(.x0, base: Self.rFrame, offset: fr.scopeDepth)
                    asm.cbz(.x0, scopesDone, width: .w32)
                    asm.mov(.x0, Self.rState)
                    asm.mov(.x1, Self.rFrame)
                    asm.ldr(.x9, base: Self.rRuntime, offset: leaveScopesOffset)
                    asm.blr(.x9)
                    asm.bind(scopesDone)
                }

                let regCount = code.registerCount
                if let dRet = directReturnFP, isKnownPlain(src) {
                    // Normal path with cached FP return value: check frame regs & result, and if
                    // all plain store `dRet` straight into `[result]`.
                    load64(.x1, base: Self.rFrame, offset: fr.result)
                    emitAddress(into: .x2, base: Self.rRegs, offset: src)
                    if regCount <= 8 {
                        var hasAnyCheck = false
                        for idx in 0..<regCount {
                            let regOffset = idx * MemoryLayout<JSValue>.stride
                            if regOffset == src { continue }
                            if isKnownPlain(regOffset) { continue }
                            if !hasAnyCheck {
                                load8(.x4, base: Self.rRegs, offset: regOffset + tagOffset)
                                asm.add(.x4, .x4, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                                hasAnyCheck = true
                            } else {
                                load8(.x5, base: Self.rRegs, offset: regOffset + tagOffset)
                                asm.add(.x5, .x5, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                                asm.orr(.x4, .x4, .x5, width: .w32)
                            }
                        }
                        if hasAnyCheck {
                            asm.tst(.x4, bitmask: 0x80, width: .w32)
                            asm.b(.ne, flushThenClearFrameRegs)
                        }
                    } else {
                        let checkLoop = asm.makeLabel()
                        let checkNext = asm.makeLabel()
                        asm.mov(.x3, Self.rRegs)
                        emitAddress(
                            into: .x4,
                            base: Self.rRegs,
                            offset: regCount * MemoryLayout<JSValue>.stride
                        )
                        asm.bind(checkLoop)
                        asm.cmp(.x3, .x2)
                        asm.b(.eq, checkNext)
                        asm.ldrb(.x5, base: .x3, offset: tagOffset)
                        asm.add(.x6, .x5, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                        asm.tst(.x6, bitmask: 0x80, width: .w32)
                        asm.b(.eq, checkNext)
                        asm.cmp(.x5, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                        asm.b(.ne, flushThenClearFrameRegs)
                        asm.ldrb(.x6, base: .x3, offset: highOffset + 1)
                        asm.and(.x6, .x6, bitmask: 0xC0, width: .w32)
                        asm.cmp(.x6, imm12: 0x40, width: .w32)
                        asm.b(.eq, flushThenClearFrameRegs)
                        asm.bind(checkNext)
                        asm.add(.x3, .x3, imm12: 16)
                        asm.cmp(.x3, .x4)
                        asm.b(.lo, checkLoop)
                    }
                    let directRetPlain = asm.makeLabel()
                    load8(.x3, base: .x1, offset: tagOffset)
                    asm.add(.x4, .x3, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                    asm.tst(.x4, bitmask: 0x80, width: .w32)
                    asm.b(.eq, directRetPlain)
                    asm.cmp(.x3, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                    asm.b(.ne, flushThenClearResultOnly)
                    load8(.x4, base: .x1, offset: highOffset + 1)
                    asm.and(.x4, .x4, bitmask: 0xC0, width: .w32)
                    asm.cmp(.x4, imm12: 0x40, width: .w32)
                    asm.b(.eq, flushThenClearResultOnly)
                    asm.bind(directRetPlain)
                    storeNumber(dRet, base: .x1, offset: 0, writeTag: true)
                    load64(.x0, base: Self.rFrame, offset: fr.caller)
                    asm.b(moveDone)
                }

                // Memory-based return path (getter returns, non-FP returns, or `hasScopeOpcodes`).
                asm.bind(getterNoDirectFP)
                load64(.x1, base: Self.rFrame, offset: fr.result)
                emitAddress(into: .x2, base: Self.rRegs, offset: src)

                if regCount <= 8 {
                    var hasAnyCheck = false
                    for idx in 0..<regCount {
                        let regOffset = idx * MemoryLayout<JSValue>.stride
                        if regOffset == src { continue }
                        if isKnownPlain(regOffset) { continue }
                        if !hasAnyCheck {
                            load8(.x4, base: Self.rRegs, offset: regOffset + tagOffset)
                            asm.add(.x4, .x4, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                            hasAnyCheck = true
                        } else {
                            load8(.x5, base: Self.rRegs, offset: regOffset + tagOffset)
                            asm.add(.x5, .x5, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                            asm.orr(.x4, .x4, .x5, width: .w32)
                        }
                    }
                    if hasAnyCheck {
                        asm.tst(.x4, bitmask: 0x80, width: .w32)
                        asm.b(.ne, clearFrameRegs)
                    }
                } else {
                    let checkLoop = asm.makeLabel()
                    let checkNext = asm.makeLabel()
                    asm.mov(.x3, Self.rRegs)
                    emitAddress(into: .x4, base: Self.rRegs, offset: regCount * MemoryLayout<JSValue>.stride)
                    asm.bind(checkLoop)
                    asm.cmp(.x3, .x2)
                    asm.b(.eq, checkNext)
                    asm.ldrb(.x5, base: .x3, offset: tagOffset)
                    asm.add(.x6, .x5, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                    asm.tst(.x6, bitmask: 0x80, width: .w32)
                    asm.b(.eq, checkNext)
                    asm.cmp(.x5, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                    asm.b(.ne, clearFrameRegs)
                    asm.ldrb(.x6, base: .x3, offset: highOffset + 1)
                    asm.and(.x6, .x6, bitmask: 0xC0, width: .w32)
                    asm.cmp(.x6, imm12: 0x40, width: .w32)
                    asm.b(.eq, clearFrameRegs)
                    asm.bind(checkNext)
                    asm.add(.x3, .x3, imm12: 16)
                    asm.cmp(.x3, .x4)
                    asm.b(.lo, checkLoop)
                }

                // Frame registers are all reference-free; check `result` alone.
                load8(.x3, base: .x1, offset: tagOffset)
                asm.add(.x4, .x3, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(.x4, bitmask: 0x80, width: .w32)
                asm.b(.eq, regsCleared)
                asm.cmp(.x3, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                asm.b(.ne, clearResultOnly)
                load8(.x4, base: .x1, offset: highOffset + 1)
                asm.and(.x4, .x4, bitmask: 0xC0, width: .w32)
                asm.cmp(.x4, imm12: 0x40, width: .w32)
                asm.b(.ne, regsCleared)
                asm.b(clearResultOnly)

                // Only `result` is non-plain: flush `dRet` if coming from cached FP path, then clear `result`.
                asm.bind(flushThenClearResultOnly)
                if let dRet = directReturnFP {
                    storeNumber(dRet, base: Self.rRegs, offset: src, writeTag: true)
                }
                asm.bind(clearResultOnly)
                asm.mov(.x0, .x1)
                asm.ldr(.x9, base: Self.rRuntime, offset: clearValueOffset)
                asm.blr(.x9)
                load64(.x1, base: Self.rFrame, offset: fr.result)
                emitAddress(into: .x2, base: Self.rRegs, offset: src)
                asm.b(regsCleared)

                // At least one frame register is non-plain: flush `dRet` if coming from cached FP path,
                // then clear non-plain `result` (if needed) and release non-plain frame registers.
                asm.bind(flushThenClearFrameRegs)
                if let dRet = directReturnFP {
                    storeNumber(dRet, base: Self.rRegs, offset: src, writeTag: true)
                }
                asm.bind(clearFrameRegs)
                let resultAlreadyPlain = asm.makeLabel()
                let clearResultBeforeFrame = asm.makeLabel()
                load8(.x3, base: .x1, offset: tagOffset)
                asm.add(.x4, .x3, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(.x4, bitmask: 0x80, width: .w32)
                asm.b(.eq, resultAlreadyPlain)
                asm.cmp(.x3, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                asm.b(.ne, clearResultBeforeFrame)
                load8(.x4, base: .x1, offset: highOffset + 1)
                asm.and(.x4, .x4, bitmask: 0xC0, width: .w32)
                asm.cmp(.x4, imm12: 0x40, width: .w32)
                asm.b(.ne, resultAlreadyPlain)
                asm.bind(clearResultBeforeFrame)
                asm.mov(.x0, .x1)
                asm.ldr(.x9, base: Self.rRuntime, offset: clearValueOffset)
                asm.blr(.x9)
                emitAddress(into: .x2, base: Self.rRegs, offset: src)
                asm.bind(resultAlreadyPlain)
                asm.mov(.x0, Self.rRegs)
                asm.movImmediate(.x1, Int64(regCount))
                // x2 holds `source` (`rRegs + src`).
                asm.ldr(.x9, base: Self.rRuntime, offset: clearFrameRegistersOffset)
                asm.blr(.x9)
                load64(.x1, base: Self.rFrame, offset: fr.result)
                emitAddress(into: .x2, base: Self.rRegs, offset: src)

                asm.bind(regsCleared)
                load64(.x0, base: Self.rFrame, offset: fr.caller)

                // Move `source` -> `result` in 2 instructions (`JSValue` slots are 16-byte aligned,
                // never `JSScope.Binding`), then clear `source` to `undefined`.
                asm.ldp(.x11, .x12, base: .x2, offset: 0)
                asm.stp(.x11, .x12, base: .x1, offset: 0)
                asm.movz(.x14, 0x00C0, shift: 48)
                asm.stp(.xzr, .x14, base: .x2, offset: 0)

                asm.bind(moveDone)
                blockCache.clearAll()

                // Start loading `callerNativeResume` and `callerCode.jitEntry` early so they
                // overlap with popping `JSFrame` and restoring `ExecutionState`.
                let returnToInterpreter = asm.makeLabel()
                let lookupOffset = asm.makeLabel()
                let fastSelfReturn = hasDirectJSCall ? asm.makeLabel() : nil

                load64(.x10, base: Self.rFrame, offset: fr.callerNativeResume)
                load64(.x6, base: .x0, offset: fr.code)
                if hasDirectJSCall {
                    load64(.x15, base: Self.rFrame, offset: fr.code)
                }
                load64(.x7, base: .x6, offset: bc.jitEntry)

                load64(.x12, base: Self.rFrame, offset: fr.callerTop)
                load64(.x13, base: Self.rState, offset: state.callDepth)
                load8(.x14, base: Self.rFrame, offset: fr.callerIsStrict)
                store64(.x12, base: Self.rState, offset: state.frameStack + fs.registersTop)
                asm.sub(.x13, .x13, imm12: 1)
                store64(.x13, base: Self.rState, offset: state.callDepth)
                store8(.x14, base: Self.rState, offset: state.strict)
                store64(.x0, base: Self.rState, offset: state.frame)
                store64(Self.rFrame, base: Self.rState, offset: state.frameStack + fs.framesTop)

                // Guard against caller deoptimization (`callerCode.jitEntry == nil`).
                asm.cbz(.x7, returnToInterpreter)
                asm.cbz(.x10, lookupOffset)

                // Direct JIT-to-JIT return via `callerNativeResume` (zero pointer-chase!).
                if let fastSelfReturn {
                    asm.cmp(.x6, .x15)
                    asm.b(.eq, fastSelfReturn)
                }

                asm.mov(Self.rFrame, .x0)
                load64(Self.rRegs, base: .x0, offset: fr.registers)
                load64(Self.rConsts, base: .x6, offset: bc.constants)
                load64(Self.rReadCaches, base: .x6, offset: bc.readCaches)
                load64(Self.rWords, base: .x6, offset: bc.words)
                load64(Self.rWriteCaches, base: .x6, offset: bc.writeCaches)
                asm.br(.x10)

                if let fastSelfReturn {
                    asm.bind(fastSelfReturn)
                    asm.mov(Self.rFrame, .x0)
                    load64(Self.rRegs, base: .x0, offset: fr.registers)
                    asm.br(.x10)
                }

                // Fallback when `callerNativeResume == nil` (e.g. non-JIT push or trampoline re-entry):
                // resolve native resume address from `callerCode.jitOffsets`.
                asm.bind(lookupOffset)
                load8(.x3, base: Self.rFrame, offset: fr.callerStep)
                load64(.x4, base: .x0, offset: fr.instruction)
                asm.add(.x5, .x4, .x3, shift: .lsl, amount: 2)
                load64(.x8, base: .x6, offset: bc.words)
                load64(.x11, base: .x6, offset: bc.jitOffsets)
                asm.sub(.x9, .x5, .x8)
                asm.ldr(.x10, base: .x11, index: .x9, extend: .lsl, scaled: false, width: .w32)
                asm.cmn(.x10, imm12: 1, width: .w32)
                asm.b(.eq, returnToInterpreter)

                asm.mov(Self.rFrame, .x0)
                load64(Self.rRegs, base: .x0, offset: fr.registers)
                load64(Self.rConsts, base: .x6, offset: bc.constants)
                load64(Self.rReadCaches, base: .x6, offset: bc.readCaches)
                asm.mov(Self.rWords, .x8)
                load64(Self.rWriteCaches, base: .x6, offset: bc.writeCaches)
                asm.add(.x10, .x7, .x10)
                asm.br(.x10)

                // Caller is interpreted: compute `(caller, callerResumePC)` and hand back to `executeJITLoop`.
                asm.bind(returnToInterpreter)
                load8(.x3, base: Self.rFrame, offset: fr.callerStep)
                load64(.x4, base: .x0, offset: fr.instruction)
                asm.add(.x5, .x4, .x3, shift: .lsl, amount: 2)
                store64(.x0, base: Self.rOutFrame, offset: 0)
                store64(.x5, base: Self.rOutPC, offset: 0)
                asm.b(epilogueTrue)
            }
        }
    }

#else

    /// Minimal stub on platforms without Apple Silicon ARM64 JIT support.
    enum JSBaselineCompiler {
        struct CompiledFunction {
            let entry: UnsafeRawPointer
            let offsets: UnsafeMutablePointer<UInt32>
            let codeBytes: Int
        }

        enum CompileOutcome {
            case compiled(CompiledFunction)
            case skipped
            case failed
        }

        static func hasNativeFastPath(_ opcode: JSOpcode) -> Bool { false }

        static func compile(_ code: JSBytecode, into pool: JSJITCodePool) -> CompiledFunction? {
            nil
        }

        static func compile(
            _ code: JSBytecode,
            checkEligibility: Bool,
            pool: () -> JSJITCodePool
        ) -> CompileOutcome {
            .failed
        }
    }

#endif
