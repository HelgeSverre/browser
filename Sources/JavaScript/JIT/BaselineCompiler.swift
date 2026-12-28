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
                .divide, .divideNumber, .remainder, .remainderNumber,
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
                .iteratorNext, .iteratorValue,
                .call, .callMethod, .callNamed, .return:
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

        private struct SlowStub {
            let label: ARM64Assembler.Label
            let wordIndex: Int
            let continueWordIndex: Int?
            let continueLabel: ARM64Assembler.Label?
        }

        private struct ChargeLoopStub {
            let label: ARM64Assembler.Label
            let wordIndex: Int
            let steps: Int
            let targetLabel: ARM64Assembler.Label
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
                let (nativeWeight, totalWeight) = weightedNativeCoverage(of: instructions)
                if totalWeight == 0 || nativeWeight * 100 < totalWeight * autoEligibilityPercent {
                    return .skipped
                }
            }

            // Verify every direct jump/backJump operand lands on a valid instruction boundary.
            for insn in instructions {
                for operand in insn.operands {
                    if operand.kind == .jump || operand.kind == .backJump {
                        let target = insn.start + Int(operand.word)
                        guard wordToIndex[target] != nil else { return .failed }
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
                return .failed
            }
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

            /// Hardware AArch64 `b.cond`/`cbz`/`cbnz` displacement is ±1 MiB (±262,144 instructions).
            /// Functions above 4,000 bytecode words use long branches (`b.cond !cond, skip; b target`)
            /// and periodic slow-stub flushing so no conditional branch can ever exceed ±1 MiB.
            let useLongBranches: Bool

            var asm: ARM64Assembler
            var insnLabels: [ARM64Assembler.Label] = []
            let epilogueFalse: ARM64Assembler.Label
            let epilogueTrue: ARM64Assembler.Label
            var slowStubs: [SlowStub] = []
            var chargeLoopStubs: [ChargeLoopStub] = []
            var lastStubFlushWord = 0

            // Fixed byte length of `emitPrologue()` (19 ARM64 instructions = 76 bytes), which is
            // always the native offset of bytecode word 0 for direct JIT-to-JIT calls.
            static let prologueByteSize = 76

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
                self.offsets = UnsafeMutablePointer<UInt32>.allocate(capacity: code.wordCount)
                self.offsets.initialize(repeating: UInt32.max, count: code.wordCount)
                self.asm = ARM64Assembler(capacity: max(64, instructions.count * 12))
                self.epilogueFalse = self.asm.makeLabel()
                self.epilogueTrue = self.asm.makeLabel()
                self.insnLabels.reserveCapacity(instructions.count)
                for _ in instructions {
                    self.insnLabels.append(self.asm.makeLabel())
                }
            }

            private func label(forWord word: Int) -> ARM64Assembler.Label {
                insnLabels[wordToIndex[word]!]
            }

            mutating func emitAll() -> [UInt32] {
                emitPrologue()
                precondition(
                    asm.byteOffset == Self.prologueByteSize,
                    "JIT prologue size changed from \(Self.prologueByteSize) to \(asm.byteOffset)"
                )
                for index in instructions.indices {
                    let insn = instructions[index]
                    asm.bind(insnLabels[index])
                    offsets[insn.start] = UInt32(asm.byteOffset)
                    emitInstruction(insn, index: index)

                    if useLongBranches && (!slowStubs.isEmpty || !chargeLoopStubs.isEmpty)
                        && (asm.wordCount - lastStubFlushWord) > 30_000
                    {
                        let skip = asm.makeLabel()
                        asm.b(skip)
                        flushSlowStubs()
                        asm.bind(skip)
                        lastStubFlushWord = asm.wordCount
                    }
                }
                // Defensive fallthrough guard after the final bytecode instruction.
                asm.b(epilogueFalse)
                flushSlowStubs()
                emitEpilogue()
                return asm.finish()
            }

            // MARK: - Prologue & Epilogue

            private mutating func emitPrologue() {
                // 96-byte 16-byte-aligned stack frame saving fp/lr + x19..x28.
                asm.stp(.fp, .lr, base: .sp, offset: -96, mode: .preIndex)
                asm.mov(.fp, .sp)
                asm.stp(.x19, .x20, base: .sp, offset: 16)
                asm.stp(.x21, .x22, base: .sp, offset: 32)
                asm.stp(.x23, .x24, base: .sp, offset: 48)
                asm.stp(.x25, .x26, base: .sp, offset: 64)
                asm.stp(.x27, .x28, base: .sp, offset: 80)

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
                asm.ldp(.x27, .x28, base: .sp, offset: 80)
                asm.ldp(.x25, .x26, base: .sp, offset: 64)
                asm.ldp(.x23, .x24, base: .sp, offset: 48)
                asm.ldp(.x21, .x22, base: .sp, offset: 32)
                asm.ldp(.x19, .x20, base: .sp, offset: 16)
                asm.ldp(.fp, .lr, base: .sp, offset: 96, mode: .postIndex)
                asm.ret()
            }

            // MARK: - Slow Path & performOne Fallback

            private mutating func addSlowStub(
                wordIndex: Int,
                continueWordIndex: Int?
            ) -> ARM64Assembler.Label {
                let label = asm.makeLabel()
                let nextLabel = continueWordIndex.map { self.label(forWord: $0) }
                slowStubs.append(
                    SlowStub(
                        label: label,
                        wordIndex: wordIndex,
                        continueWordIndex: continueWordIndex,
                        continueLabel: nextLabel
                    )
                )
                return label
            }

            private mutating func addChargeLoopStub(
                wordIndex: Int,
                steps: Int,
                targetLabel: ARM64Assembler.Label
            ) -> ARM64Assembler.Label {
                let label = asm.makeLabel()
                chargeLoopStubs.append(
                    ChargeLoopStub(
                        label: label,
                        wordIndex: wordIndex,
                        steps: steps,
                        targetLabel: targetLabel
                    )
                )
                return label
            }

            private mutating func flushSlowStubs() {
                for stub in slowStubs {
                    asm.bind(stub.label)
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
                    emitChargeLoopCall(
                        wordIndex: stub.wordIndex,
                        steps: stub.steps,
                        targetLabel: stub.targetLabel
                    )
                }
                chargeLoopStubs.removeAll(keepingCapacity: true)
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

            /// Ensures `[rRegs + offset]` holds a plain value, clearing any object/string in-place
            /// via `JSJITRuntime.clearValue` so numeric/literal ops never exit to `performOne` when
            /// overwriting a recycled call-window or temporary register.
            /// Clobbers caller-saved registers if the slow clear runs.
            private mutating func ensurePlainDst(offset: Int) {
                let done = asm.makeLabel()
                load8(.x9, base: Self.rRegs, offset: offset + tagOffset)
                asm.add(.x10, .x9, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(.x10, bitmask: 0x80, width: .w32)
                asm.b(.eq, done)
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

            /// Writes `undefined` to `[base + offset]` (must hold a plain value). Never touches byte 15.
            private mutating func storeUndefined(base: ARM64Reg, offset: Int) {
                store64(.xzr, base: base, offset: offset)
                store32(.xzr, base: base, offset: offset + upperOffset)
                store16(.xzr, base: base, offset: offset + highOffset)
                asm.movz(.x9, UInt16(JSValueWords.undefinedTag), width: .w32)
                store8(.x9, base: base, offset: offset + tagOffset)
            }

            /// Writes `null` to `[base + offset]` (must hold a plain value). Never touches byte 15.
            private mutating func storeNull(base: ARM64Reg, offset: Int) {
                asm.movz(.x9, 1)
                store64(.x9, base: base, offset: offset)
                store32(.xzr, base: base, offset: offset + upperOffset)
                store16(.xzr, base: base, offset: offset + highOffset)
                asm.movz(.x9, UInt16(JSValueWords.undefinedTag), width: .w32)
                store8(.x9, base: base, offset: offset + tagOffset)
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

            /// Copies a plain value into a plain destination, performs a no-op when both source and
            /// destination already hold the exact same object reference, or calls `copyValueSlow`
            /// in-place without leaving JIT. Preserves byte 15 of `dst` (safe for `JSScope.Binding`).
            private mutating func emitCopyValue(
                srcBase: ARM64Reg,
                srcOffset: Int,
                dstBase: ARM64Reg,
                dstOffset: Int
            ) {
                let dstNotPlain = asm.makeLabel()
                let slowCopy = asm.makeLabel()
                let done = asm.makeLabel()

                load8(.x9, base: dstBase, offset: dstOffset + tagOffset)
                load8(.x10, base: srcBase, offset: srcOffset + tagOffset)
                asm.add(.x11, .x9, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(.x11, bitmask: 0x80, width: .w32)
                asm.b(.ne, dstNotPlain)

                // Destination is plain: fast path requires source to also be plain.
                asm.add(.x11, .x10, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(.x11, bitmask: 0x80, width: .w32)
                asm.b(.ne, slowCopy)
                copy15Bytes(
                    srcBase: srcBase,
                    srcOffset: srcOffset,
                    dstBase: dstBase,
                    dstOffset: dstOffset,
                    knownTagReg: .x10
                )
                asm.b(done)

                // Destination is non-plain: fast no-op if both are the exact same JSObject.
                asm.bind(dstNotPlain)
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
                    ensurePlainDst(offset: dst)
                    storeUndefined(base: Self.rRegs, offset: dst)

                case .loadNull:
                    let dst = Int(insn.operands[0].word)
                    ensurePlainDst(offset: dst)
                    storeNull(base: Self.rRegs, offset: dst)

                case .loadTrue:
                    let dst = Int(insn.operands[0].word)
                    ensurePlainDst(offset: dst)
                    storeBooleanConstant(true, base: Self.rRegs, offset: dst)

                case .loadFalse:
                    let dst = Int(insn.operands[0].word)
                    ensurePlainDst(offset: dst)
                    storeBooleanConstant(false, base: Self.rRegs, offset: dst)

                case .loadConstant:
                    emitLoadConstant(insn, nextWord: nextWord)

                case .move:
                    let dst = Int(insn.operands[0].word)
                    let src = Int(insn.operands[1].word)
                    if dst != src {
                        emitCopyValue(
                            srcBase: Self.rRegs,
                            srcOffset: src,
                            dstBase: Self.rRegs,
                            dstOffset: dst
                        )
                    }

                // MARK: Numeric Arithmetic
                case .add:
                    emitBinaryFP(.add, insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .addNumber:
                    emitBinaryFP(.add, insn: insn, rhsIsConst: true, nextWord: nextWord)
                case .subtract:
                    emitBinaryFP(.subtract, insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .subtractNumber:
                    emitBinaryFP(.subtract, insn: insn, rhsIsConst: true, nextWord: nextWord)
                case .multiply:
                    emitBinaryFP(.multiply, insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .multiplyNumber:
                    emitBinaryFP(.multiply, insn: insn, rhsIsConst: true, nextWord: nextWord)
                case .divide:
                    emitBinaryFP(.divide, insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .divideNumber:
                    emitBinaryFP(.divide, insn: insn, rhsIsConst: true, nextWord: nextWord)
                case .remainder:
                    emitRemainder(insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .remainderNumber:
                    emitRemainder(insn: insn, rhsIsConst: true, nextWord: nextWord)

                case .negate:
                    emitNegate(insn, nextWord: nextWord)
                case .toNumber, .toNumeric:
                    emitToNumber(insn, nextWord: nextWord)
                case .increment:
                    emitIncDec(insn, isIncrement: true, post: false, nextWord: nextWord)
                case .decrement:
                    emitIncDec(insn, isIncrement: false, post: false, nextWord: nextWord)
                case .postIncrement:
                    emitIncDec(insn, isIncrement: true, post: true, nextWord: nextWord)
                case .postDecrement:
                    emitIncDec(insn, isIncrement: false, post: true, nextWord: nextWord)
                case .not:
                    emitNot(insn, nextWord: nextWord)

                // MARK: Bitwise & Shifts
                case .bitwiseAnd:
                    emitBinaryBitwise(.and, insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .bitwiseAndNumber:
                    emitBinaryBitwise(.and, insn: insn, rhsIsConst: true, nextWord: nextWord)
                case .bitwiseOr:
                    emitBinaryBitwise(.or, insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .bitwiseOrNumber:
                    emitBinaryBitwise(.or, insn: insn, rhsIsConst: true, nextWord: nextWord)
                case .bitwiseXor:
                    emitBinaryBitwise(.xor, insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .bitwiseXorNumber:
                    emitBinaryBitwise(.xor, insn: insn, rhsIsConst: true, nextWord: nextWord)
                case .leftShift:
                    emitBinaryBitwise(.leftShift, insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .leftShiftNumber:
                    emitBinaryBitwise(.leftShift, insn: insn, rhsIsConst: true, nextWord: nextWord)
                case .rightShift:
                    emitBinaryBitwise(.rightShift, insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .rightShiftNumber:
                    emitBinaryBitwise(.rightShift, insn: insn, rhsIsConst: true, nextWord: nextWord)
                case .unsignedRightShift:
                    emitBinaryBitwise(.unsignedRightShift, insn: insn, rhsIsConst: false, nextWord: nextWord)
                case .unsignedRightShiftNumber:
                    emitBinaryBitwise(.unsignedRightShift, insn: insn, rhsIsConst: true, nextWord: nextWord)
                case .bitwiseNot:
                    emitBitwiseNot(insn, nextWord: nextWord)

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
                    let targetWord = insn.start + Int(insn.operands[0].word)
                    asm.b(label(forWord: targetWord))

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
                    emitGetVariable(insn, nextWord: nextWord)
                case .setVariable:
                    emitSetVariable(insn, nextWord: nextWord)
                case .getCallVariable:
                    emitGetCallVariable(insn, nextWord: nextWord)
                case .resolveVariable:
                    emitResolveVariable(insn, nextWord: nextWord)
                case .resolveAndGetVariable:
                    emitResolveAndGetVariable(insn, nextWord: nextWord)
                case .setResolvedVariable:
                    emitSetResolvedVariable(insn, nextWord: nextWord)
                case .incrementVariable:
                    emitUpdateVariable(insn, isIncrement: true, post: false, nextWord: nextWord)
                case .postIncrementVariable:
                    emitUpdateVariable(insn, isIncrement: true, post: true, nextWord: nextWord)
                case .decrementVariable:
                    emitUpdateVariable(insn, isIncrement: false, post: false, nextWord: nextWord)
                case .postDecrementVariable:
                    emitUpdateVariable(insn, isIncrement: false, post: true, nextWord: nextWord)

                // MARK: Property & Array ICs
                case .getNamed:
                    emitGetNamed(insn, nextWord: nextWord)
                case .getLength:
                    emitGetLength(insn, nextWord: nextWord)
                case .setNamed:
                    emitSetNamed(insn, nextWord: nextWord)
                case .getElement:
                    emitGetElement(insn, nextWord: nextWord)
                case .setElement:
                    emitSetElement(insn, nextWord: nextWord)
                case .iteratorNext, .iteratorValue:
                    emitIteratorArrayStep(insn, nextWord: nextWord)

                // MARK: Calls & Return
                case .call:
                    emitCall(insn, isMethod: false, nextWord: nextWord)
                case .callMethod:
                    emitCall(insn, isMethod: true, nextWord: nextWord)
                case .callNamed:
                    emitCallNamed(insn, nextWord: nextWord)
                case .return:
                    emitReturn(insn)

                // MARK: Fallback for all other opcodes
                default:
                    emitPerformOneCall(
                        wordIndex: insn.start,
                        continueWordIndex: nextWord,
                        continueLabel: nil,
                        fallthroughOnContinue: true
                    )
                }
            }

            // MARK: - Instruction Emitters

            private mutating func emitLoadConstant(_ insn: JSInstruction, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let constOffset = Int(insn.operands[1].word)
                let stride = jitOffsets.valueWords.stride
                let constIndex = constOffset / stride
                if constOffset >= 0 && constOffset % stride == 0 && constIndex < code.constantCount {
                    let constantWords = (code.constants + constIndex).words.pointee
                    if constantWords.isPlain {
                        let slowCopy = asm.makeLabel()
                        let done = asm.makeLabel()
                        load8(.x9, base: Self.rRegs, offset: dst + tagOffset)
                        asm.add(.x10, .x9, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                        asm.tst(.x10, bitmask: 0x80, width: .w32)
                        asm.b(.ne, slowCopy)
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
                        asm.b(done)
                        asm.bind(slowCopy)
                        emitCopyValueSlowCall(
                            dstBase: Self.rRegs,
                            dstOffset: dst,
                            srcBase: Self.rConsts,
                            srcOffset: constOffset
                        )
                        asm.bind(done)
                        return
                    }
                }
                emitCopyValue(
                    srcBase: Self.rConsts,
                    srcOffset: constOffset,
                    dstBase: Self.rRegs,
                    dstOffset: dst
                )
            }

            private mutating func emitBinaryFP(
                _ kind: BinaryFPKind,
                insn: JSInstruction,
                rhsIsConst: Bool,
                nextWord: Int?
            ) {
                let dst = Int(insn.operands[0].word)
                let lhs = Int(insn.operands[1].word)
                let rhs = Int(insn.operands[2].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)

                guardIsNumber(base: Self.rRegs, offset: lhs, slow: slow)
                if !rhsIsConst {
                    guardIsNumber(base: Self.rRegs, offset: rhs, slow: slow)
                }
                let dstKnownNumber = (dst == lhs) || (!rhsIsConst && dst == rhs)
                if !dstKnownNumber {
                    ensurePlainDst(offset: dst)
                }

                loadFP(.d0, base: Self.rRegs, offset: lhs)
                if rhsIsConst {
                    loadFP(.d1, base: Self.rConsts, offset: rhs)
                } else {
                    loadFP(.d1, base: Self.rRegs, offset: rhs)
                }
                switch kind {
                case .add: asm.fadd(.d0, .d0, .d1)
                case .subtract: asm.fsub(.d0, .d0, .d1)
                case .multiply: asm.fmul(.d0, .d0, .d1)
                case .divide: asm.fdiv(.d0, .d0, .d1)
                }
                storeNumber(.d0, base: Self.rRegs, offset: dst, writeTag: !dstKnownNumber)
            }

            private mutating func emitRemainder(
                insn: JSInstruction,
                rhsIsConst: Bool,
                nextWord: Int?
            ) {
                let dst = Int(insn.operands[0].word)
                let lhs = Int(insn.operands[1].word)
                let rhs = Int(insn.operands[2].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)

                guardIsNumber(base: Self.rRegs, offset: lhs, slow: slow)
                if !rhsIsConst {
                    guardIsNumber(base: Self.rRegs, offset: rhs, slow: slow)
                }
                let dstKnownNumber = (dst == lhs) || (!rhsIsConst && dst == rhs)
                if !dstKnownNumber {
                    ensurePlainDst(offset: dst)
                }

                loadFP(.d0, base: Self.rRegs, offset: lhs)
                asm.fcvtzs(.x0, .d0, width: .w32)
                asm.cmp(.x0, imm12: 0, width: .w32)
                emitBranch(.le, to: slow)
                asm.scvtf(.d2, .x0, width: .w32)
                asm.fcmp(.d0, .d2)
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
                    loadFP(.d1, base: Self.rRegs, offset: rhs)
                    asm.fcvtzs(.x1, .d1, width: .w32)
                    asm.cmp(.x1, imm12: 0, width: .w32)
                    emitBranch(.le, to: slow)
                    asm.scvtf(.d2, .x1, width: .w32)
                    asm.fcmp(.d1, .d2)
                    emitBranch(.ne, to: slow)
                }

                asm.udiv(.x2, .x0, .x1, width: .w32)
                asm.msub(.x0, .x2, .x1, .x0, width: .w32)
                asm.scvtf(.d0, .x0, width: .w32)
                storeNumber(.d0, base: Self.rRegs, offset: dst, writeTag: !dstKnownNumber)
            }

            private mutating func emitNegate(_ insn: JSInstruction, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let src = Int(insn.operands[1].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)

                guardIsNumber(base: Self.rRegs, offset: src, slow: slow)
                if dst != src {
                    ensurePlainDst(offset: dst)
                }
                loadFP(.d0, base: Self.rRegs, offset: src)
                asm.fneg(.d0, .d0)
                storeNumber(.d0, base: Self.rRegs, offset: dst, writeTag: dst != src)
            }

            private mutating func emitToNumber(_ insn: JSInstruction, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let src = Int(insn.operands[1].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)

                guardIsNumber(base: Self.rRegs, offset: src, slow: slow)
                if dst != src {
                    ensurePlainDst(offset: dst)
                    loadFP(.d0, base: Self.rRegs, offset: src)
                    storeNumber(.d0, base: Self.rRegs, offset: dst, writeTag: true)
                }
            }

            private mutating func emitIncDec(
                _ insn: JSInstruction,
                isIncrement: Bool,
                post: Bool,
                nextWord: Int?
            ) {
                let dst = Int(insn.operands[0].word)
                let target = post ? Int(insn.operands[1].word) : dst
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)

                guardIsNumber(base: Self.rRegs, offset: target, slow: slow)
                if post && dst != target {
                    ensurePlainDst(offset: dst)
                }

                loadFP(.d0, base: Self.rRegs, offset: target)
                // IEEE-754 double 1.0 == 0x3FF0_0000_0000_0000.
                asm.movz(.x9, 0x3FF0, shift: 48)
                asm.fmov(.d1, .x9)

                if post {
                    if isIncrement {
                        asm.fadd(.d2, .d0, .d1)
                    } else {
                        asm.fsub(.d2, .d0, .d1)
                    }
                    // Write updated value to target first, then old value to dst (matches `x = x++` semantics
                    // when dst == target: dst keeps the old value).
                    storeFP(.d2, base: Self.rRegs, offset: target)
                    storeNumber(.d0, base: Self.rRegs, offset: dst, writeTag: dst != target)
                } else {
                    if isIncrement {
                        asm.fadd(.d0, .d0, .d1)
                    } else {
                        asm.fsub(.d0, .d0, .d1)
                    }
                    storeFP(.d0, base: Self.rRegs, offset: target)
                }
            }

            private mutating func emitNot(_ insn: JSInstruction, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let src = Int(insn.operands[1].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)

                let checkBool = asm.makeLabel()
                let checkNullish = asm.makeLabel()
                let isFalsy = asm.makeLabel()
                let isTruthy = asm.makeLabel()
                let done = asm.makeLabel()

                // Check destination is plain before writing (safe to check early: if src is non-plain,
                // both go to performOne anyway).
                guardIsPlain(base: Self.rRegs, offset: dst, slow: slow)

                load8(.x9, base: Self.rRegs, offset: src + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                asm.b(.ne, checkBool)

                // Number: falsy iff == 0.0 (Z=1) or NaN (V=1).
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
                // Undefined / null -> falsy, falls through to isFalsy.

                asm.bind(isFalsy)
                storeBooleanConstant(true, base: Self.rRegs, offset: dst)
                asm.b(done)

                asm.bind(isTruthy)
                storeBooleanConstant(false, base: Self.rRegs, offset: dst)

                asm.bind(done)
            }

            private mutating func emitBinaryBitwise(
                _ kind: BinaryBitwiseKind,
                insn: JSInstruction,
                rhsIsConst: Bool,
                nextWord: Int?
            ) {
                let dst = Int(insn.operands[0].word)
                let lhs = Int(insn.operands[1].word)
                let rhs = Int(insn.operands[2].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)

                guardIsNumber(base: Self.rRegs, offset: lhs, slow: slow)
                if !rhsIsConst {
                    guardIsNumber(base: Self.rRegs, offset: rhs, slow: slow)
                }
                let dstKnownNumber = (dst == lhs) || (!rhsIsConst && dst == rhs)
                if !dstKnownNumber {
                    ensurePlainDst(offset: dst)
                }

                // Exact Int64 double fast path for lhs: covers all Int32, UInt32, and overflowing
                // sums/products in `[-2^63, 2^63 - 1024]` (`cmn x0, #1; b.vs slow` rejects Int64.max
                // saturation from `>= 2^63` / `+Infinity`). The low 32 bits (`w0`) are exact ToInt32.
                loadFP(.d0, base: Self.rRegs, offset: lhs)
                asm.fcvtzs(.x0, .d0, width: .x64)
                asm.cmn(.x0, imm12: 1, width: .x64)
                emitBranch(.vs, to: slow)
                asm.scvtf(.d2, .x0, width: .x64)
                asm.fcmp(.d0, .d2)
                emitBranch(.ne, to: slow)

                if rhsIsConst {
                    let stride = jitOffsets.valueWords.stride
                    let constIndex = rhs / stride
                    if rhs >= 0 && rhs % stride == 0 && constIndex < code.constantCount {
                        let cInt = JSNumber.toInt32((code.constants + constIndex).words.pointee.payload)
                        asm.movImmediate(.x1, UInt64(UInt32(bitPattern: cInt)))
                    } else {
                        loadFP(.d1, base: Self.rConsts, offset: rhs)
                        asm.fcvtzs(.x1, .d1, width: .x64)
                        asm.cmn(.x1, imm12: 1, width: .x64)
                        emitBranch(.vs, to: slow)
                        asm.scvtf(.d2, .x1, width: .x64)
                        asm.fcmp(.d1, .d2)
                        emitBranch(.ne, to: slow)
                    }
                } else {
                    loadFP(.d1, base: Self.rRegs, offset: rhs)
                    asm.fcvtzs(.x1, .d1, width: .x64)
                    asm.cmn(.x1, imm12: 1, width: .x64)
                    emitBranch(.vs, to: slow)
                    asm.scvtf(.d2, .x1, width: .x64)
                    asm.fcmp(.d1, .d2)
                    emitBranch(.ne, to: slow)
                }

                switch kind {
                case .and:
                    asm.and(.x0, .x0, .x1, width: .w32)
                    asm.scvtf(.d0, .x0, width: .w32)
                case .or:
                    asm.orr(.x0, .x0, .x1, width: .w32)
                    asm.scvtf(.d0, .x0, width: .w32)
                case .xor:
                    asm.eor(.x0, .x0, .x1, width: .w32)
                    asm.scvtf(.d0, .x0, width: .w32)
                case .leftShift:
                    // AArch64 32-bit lslv/asrv/lsrv automatically masks shift count modulo 32.
                    asm.lsl(.x0, .x0, .x1, width: .w32)
                    asm.scvtf(.d0, .x0, width: .w32)
                case .rightShift:
                    asm.asr(.x0, .x0, .x1, width: .w32)
                    asm.scvtf(.d0, .x0, width: .w32)
                case .unsignedRightShift:
                    // 32-bit lsrv zero-extends w0 into x0 (range 0...0xFFFF_FFFF), so signed 64-bit
                    // scvtf converts the unsigned 32-bit result to IEEE-754 Double exactly.
                    asm.lsr(.x0, .x0, .x1, width: .w32)
                    asm.scvtf(.d0, .x0, width: .x64)
                }
                storeNumber(.d0, base: Self.rRegs, offset: dst, writeTag: !dstKnownNumber)
            }

            private mutating func emitBitwiseNot(_ insn: JSInstruction, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let src = Int(insn.operands[1].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)

                guardIsNumber(base: Self.rRegs, offset: src, slow: slow)
                if dst != src {
                    ensurePlainDst(offset: dst)
                }
                loadFP(.d0, base: Self.rRegs, offset: src)
                asm.fcvtzs(.x0, .d0, width: .x64)
                asm.cmn(.x0, imm12: 1, width: .x64)
                emitBranch(.vs, to: slow)
                asm.scvtf(.d2, .x0, width: .x64)
                asm.fcmp(.d0, .d2)
                emitBranch(.ne, to: slow)

                asm.mvn(.x0, .x0, width: .w32)
                asm.scvtf(.d0, .x0, width: .w32)
                storeNumber(.d0, base: Self.rRegs, offset: dst, writeTag: dst != src)
            }

            private mutating func emitCompare(
                cond: ARM64Cond,
                insn: JSInstruction,
                nextWord: Int?
            ) {
                let dst = Int(insn.operands[0].word)
                let lhs = Int(insn.operands[1].word)
                let rhs = Int(insn.operands[2].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)

                guardIsNumber(base: Self.rRegs, offset: lhs, slow: slow)
                guardIsNumber(base: Self.rRegs, offset: rhs, slow: slow)
                if dst != lhs && dst != rhs {
                    ensurePlainDst(offset: dst)
                }
                loadFP(.d0, base: Self.rRegs, offset: lhs)
                loadFP(.d1, base: Self.rRegs, offset: rhs)
                asm.fcmp(.d0, .d1)
                asm.cset(.x0, cond)
                storeBoolean(.x0, base: Self.rRegs, offset: dst)
            }

            private mutating func emitJumpIfTruth(
                _ insn: JSInstruction,
                jumpOnTrue: Bool,
                nextWord: Int?
            ) {
                let src = Int(insn.operands[0].word)
                let targetWord = insn.start + Int(insn.operands[1].word)
                let targetLabel = label(forWord: targetWord)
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
                    asm.b(targetLabel)
                } else {
                    emitBranch(.eq, to: targetLabel)
                    emitBranch(.vs, to: targetLabel)
                    asm.b(fallthroughLabel)
                }

                asm.bind(checkBool)
                asm.cbnz(.x9, checkNullish, width: .w32)
                load8(.x10, base: Self.rRegs, offset: src)
                if jumpOnTrue {
                    emitCBNZ(.x10, width: .w32, to: targetLabel)
                } else {
                    emitCBZ(.x10, width: .w32, to: targetLabel)
                }
                asm.b(fallthroughLabel)

                asm.bind(checkNullish)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.undefinedTag), width: .w32)
                emitBranch(.lo, to: slow)
                if !jumpOnTrue {
                    asm.b(targetLabel)
                }

                asm.bind(fallthroughLabel)
            }

            private mutating func emitJumpIfNullish(_ insn: JSInstruction, jumpOnNullish: Bool) {
                let src = Int(insn.operands[0].word)
                let targetWord = insn.start + Int(insn.operands[1].word)
                let targetLabel = label(forWord: targetWord)

                load8(.x9, base: Self.rRegs, offset: src + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.undefinedTag), width: .w32)
                emitBranch(jumpOnNullish ? .hs : .lo, to: targetLabel)
            }

            private mutating func emitJumpIfNotUndefined(_ insn: JSInstruction) {
                let src = Int(insn.operands[0].word)
                let targetWord = insn.start + Int(insn.operands[1].word)
                let targetLabel = label(forWord: targetWord)

                load8(.x9, base: Self.rRegs, offset: src + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.undefinedTag), width: .w32)
                emitBranch(.ne, to: targetLabel)
                load64(.x10, base: Self.rRegs, offset: src)
                emitCBNZ(.x10, width: .x64, to: targetLabel)
            }

            private mutating func emitCompareJump(
                cond: ARM64Cond,
                insn: JSInstruction,
                rhsIsConst: Bool,
                nextWord: Int?
            ) {
                let lhs = Int(insn.operands[0].word)
                let rhs = Int(insn.operands[1].word)
                let targetWord = insn.start + Int(insn.operands[2].word)
                let targetLabel = label(forWord: targetWord)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                let rhsBase = rhsIsConst ? Self.rConsts : Self.rRegs

                if cond == .eq || cond == .ne {
                    let checkString = asm.makeLabel()
                    let done = asm.makeLabel()

                    load8(.x9, base: Self.rRegs, offset: lhs + tagOffset)
                    asm.cmp(.x9, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                    asm.b(.ne, checkString)
                    if !rhsIsConst {
                        guardIsNumber(base: Self.rRegs, offset: rhs, scratch: .x10, slow: slow)
                    }
                    loadFP(.d0, base: Self.rRegs, offset: lhs)
                    loadFP(.d1, base: rhsBase, offset: rhs)
                    asm.fcmp(.d0, .d1)
                    emitBranch(cond, to: targetLabel)
                    asm.b(done)

                    // Inline-string strict equality fast path (`tag == 0x60 && (high & 0xC000) != 0x4000`).
                    // Inline strings have canonical 15-byte representations and never equal heap strings or
                    // non-strings, so exact 15-byte equality is sufficient whenever `lhs` is an inline string.
                    asm.bind(checkString)
                    asm.cmp(.x9, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                    emitBranch(.ne, to: slow)
                    load16(.x10, base: Self.rRegs, offset: lhs + highOffset)
                    asm.and(.x11, .x10, bitmask: 0xC000, width: .w32)
                    asm.movz(.x12, 0x4000, width: .w32)
                    asm.cmp(.x11, .x12, width: .w32)
                    emitBranch(.eq, to: slow)

                    let notEqualTarget = cond == .ne ? targetLabel : done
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
                    emitBranch(cond, to: targetLabel)

                    asm.bind(done)
                    return
                }

                guardIsNumber(base: Self.rRegs, offset: lhs, slow: slow)
                if !rhsIsConst {
                    guardIsNumber(base: Self.rRegs, offset: rhs, slow: slow)
                }
                loadFP(.d0, base: Self.rRegs, offset: lhs)
                loadFP(.d1, base: rhsBase, offset: rhs)
                asm.fcmp(.d0, .d1)
                emitBranch(cond, to: targetLabel)
            }

            private mutating func emitSwitchInteger(_ insn: JSInstruction) {
                let src = Int(insn.operands[0].word)
                let tableOffset = Int(insn.operands[1].word)
                guard tableOffset >= 0, tableOffset + 3 <= code.jumpTables.count else {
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
                    guard let targetIndex = wordToIndex[targetWord] else {
                        emitPerformOneCall(
                            wordIndex: insn.start,
                            continueWordIndex: nil,
                            continueLabel: nil,
                            fallthroughOnContinue: false
                        )
                        return
                    }
                    targets.append(insnLabels[targetIndex])
                }

                let defaultLabel = label(forWord: defaultWord)
                if entryCount == 0 {
                    asm.b(defaultLabel)
                    return
                }

                // Non-numbers always jump to default (matches `switchDistance`).
                load8(.x9, base: Self.rRegs, offset: src + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                emitBranch(.ne, to: defaultLabel)

                // Exact Int32 conversion (handles -0.0 == 0, rejects NaN/Infinity/fractions).
                loadFP(.d0, base: Self.rRegs, offset: src)
                asm.fcvtzs(.x0, .d0, width: .w32)
                asm.scvtf(.d1, .x0, width: .w32)
                asm.fcmp(.d0, .d1)
                emitBranch(.ne, to: defaultLabel)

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
                let targetWord = insn.start + Int(insn.operands[0].word)
                let steps = Int(insn.operands[1].word)
                let targetLabel = label(forWord: targetWord)

                // A single loop iteration costing >= 64 steps always triggers a periodic poll.
                if steps <= 0 || steps > 63 {
                    emitChargeLoopCall(
                        wordIndex: insn.start,
                        steps: steps,
                        targetLabel: targetLabel
                    )
                    return
                }

                let slow = addChargeLoopStub(
                    wordIndex: insn.start,
                    steps: steps,
                    targetLabel: targetLabel
                )
                asm.ldr(.x9, base: Self.rState, offset: jitOffsets.executionState.stepsRemaining)
                asm.and(.x10, .x9, bitmask: 63)
                asm.cmp(.x10, imm12: UInt32(steps))
                emitBranch(.lo, to: slow)
                asm.sub(.x9, .x9, imm12: UInt32(steps))
                asm.str(.x9, base: Self.rState, offset: jitOffsets.executionState.stepsRemaining)
                asm.b(targetLabel)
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

                guardIsPlain(base: Self.rRegs, offset: receiver, slow: slow)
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
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                let rc = jitOffsets.readCache
                let objOffsets = jitOffsets.object

                let checkInherited = asm.makeLabel()
                let depthZero = asm.makeLabel()
                let hopLoop = asm.makeLabel()
                let loadFromHolder = asm.makeLabel()
                let handleAbsent = asm.makeLabel()
                let haveSlot = asm.makeLabel()
                let done = asm.makeLabel()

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

                // Monomorphic inherited-data or absent hit on `readCache.first`.
                asm.bind(checkInherited)
                emitAddress(into: .x8, base: Self.rReadCaches, offset: cacheOffset + rc.first)
                load32(.x2, base: .x8, offset: rc.entryReceiver)
                asm.cmp(.x1, .x2, width: .w32)
                emitBranch(.ne, to: slow)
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
                let notArray = asm.makeLabel()
                let nonPlainDst = asm.makeLabel()
                let done = asm.makeLabel()

                load8(.x9, base: Self.rRegs, offset: obj + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                emitBranch(.ne, to: slow)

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

                load8(.x9, base: Self.rRegs, offset: dst + tagOffset)
                asm.add(.x10, .x9, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(.x10, bitmask: 0x80, width: .w32)
                asm.b(.ne, nonPlainDst)
                storeNumber(.d0, base: Self.rRegs, offset: dst, writeTag: true)
                asm.b(done)

                // Common when `dst == obj` (e.g. overwriting the array register with its length).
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

                load8(.x10, base: Self.rRegs, offset: src + tagOffset)
                guardTagIsPlain(.x10, tmp: .x11, slow: slow)

                // Compare object.shapeID against writeCache.ownShape.
                load64(.x0, base: Self.rRegs, offset: obj)
                load32(.x1, base: .x0, offset: jitOffsets.object.shapeID)
                load32(.x2, base: Self.rWriteCaches, offset: cacheOffset + jitOffsets.writeCache.ownShape)
                asm.cmp(.x1, .x2, width: .w32)
                emitBranch(.ne, to: slow)

                // Load slot address and guard existing slot holds a plain value.
                load32(.x3, base: Self.rWriteCaches, offset: cacheOffset + jitOffsets.writeCache.ownSlot)
                load64(.x4, base: .x0, offset: jitOffsets.object.slots)
                asm.add(.x4, .x4, .x3, shift: .lsl, amount: 4)
                load8(.x9, base: .x4, offset: tagOffset)
                guardTagIsPlain(.x9, tmp: .x11, slow: slow)

                // Overwrite plain slot with plain source (no refcounting or cycle registration needed).
                copy15Bytes(
                    srcBase: Self.rRegs,
                    srcOffset: src,
                    dstBase: .x4,
                    dstOffset: 0,
                    knownTagReg: .x10
                )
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
                guardIsNumber(base: Self.rRegs, offset: key, scratch: .x9, slow: slow)

                load64(.x0, base: Self.rRegs, offset: obj)
                load8(.x1, base: .x0, offset: jitOffsets.object.kind)
                asm.cmp(.x1, imm12: UInt32(jitOffsets.object.kindArray), width: .w32)
                emitBranch(.ne, to: slow)

                // Exact non-negative Int32 index (matches `Execute.swift` `arrayElement`/`storeArrayElement`).
                loadFP(.d0, base: Self.rRegs, offset: key)
                asm.fcvtzs(.x1, .d0, width: .w32)
                asm.cmp(.x1, imm12: 0, width: .w32)
                emitBranch(.lt, to: slow)
                asm.scvtf(.d1, .x1, width: .w32)
                asm.fcmp(.d0, .d1)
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

                emitDenseArrayElementAddress(obj: obj, key: key, slow: slow)
                emitCopyValue(
                    srcBase: .x4,
                    srcOffset: 0,
                    dstBase: Self.rRegs,
                    dstOffset: dst
                )
            }

            private mutating func emitSetElement(_ insn: JSInstruction, nextWord: Int?) {
                let obj = Int(insn.operands[0].word)
                let key = Int(insn.operands[1].word)
                let src = Int(insn.operands[2].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                let nonPlainStore = asm.makeLabel()
                let doSlowCopy = asm.makeLabel()
                let done = asm.makeLabel()

                emitDenseArrayElementAddress(obj: obj, key: key, slow: slow)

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

            /// Fast dense-array `for..of` / destructuring step matching `Execute.swift`'s `arrayStep`.
            private mutating func emitIteratorArrayStep(_ insn: JSInstruction, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let pair = Int(insn.operands[1].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)

                // `pair` holds the array object, `pair + 16` holds the raw Int index in a number payload.
                load8(.x9, base: Self.rRegs, offset: pair + 16 + tagOffset)
                guardTagIsNumber(.x9, slow: slow)
                load8(.x9, base: Self.rRegs, offset: pair + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                emitBranch(.ne, to: slow)

                load64(.x5, base: Self.rState, offset: jitOffsets.executionState.stepsRemaining)
                asm.and(.x6, .x5, bitmask: 63)
                emitCBZ(.x6, width: .x64, to: slow)

                load64(.x0, base: Self.rRegs, offset: pair)
                load64(.x1, base: Self.rRegs, offset: pair + 16)
                load64(
                    .x2,
                    base: .x0,
                    offset: jitOffsets.object.elements + jitOffsets.denseElements.storage
                )
                emitCBZ(.x2, width: .x64, to: slow)
                load32(.x3, base: .x2, offset: jitOffsets.denseElements.headerCount)
                asm.cmp(.x1, .x3)
                emitBranch(.hs, to: slow)

                // Element address: `storage + (1 + header.vacant + index) * 16`.
                load32(.x3, base: .x2, offset: jitOffsets.denseElements.headerVacant)
                asm.add(.x3, .x1, .x3)
                asm.add(.x3, .x3, imm12: 1)
                asm.add(.x4, .x2, .x3, shift: .lsl, amount: 4)

                // Commit step charge and advance index.
                asm.sub(.x5, .x5, imm12: 1)
                store64(.x5, base: Self.rState, offset: jitOffsets.executionState.stepsRemaining)
                asm.add(.x1, .x1, imm12: 1)
                store64(.x1, base: Self.rRegs, offset: pair + 16)

                emitCopyValue(
                    srcBase: .x4,
                    srcOffset: 0,
                    dstBase: Self.rRegs,
                    dstOffset: dst
                )
            }

            // MARK: - Calls & Return

            private mutating func emitCall(_ insn: JSInstruction, isMethod: Bool, nextWord: Int?) {
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                emitCallDispatch(
                    insn: insn,
                    isMethod: isMethod,
                    callerStep: UInt8(JSBytecode.callLength),
                    calleePreloadedInX0: false,
                    slow: slow
                )
            }

            private mutating func emitCallNamed(_ insn: JSInstruction, nextWord: Int?) {
                let window = Int(insn.operands[1].word)
                let cacheOffset = Int(insn.operands[4].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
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

                // Monomorphic inherited-data hit on `readCache.first` (e.g. `Array.prototype.push`).
                asm.bind(checkInherited)
                emitAddress(into: .x8, base: Self.rReadCaches, offset: cacheOffset + rc.first)
                load32(.x2, base: .x8, offset: rc.entryReceiver)
                asm.cmp(.x1, .x2, width: .w32)
                emitBranch(.ne, to: slow)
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
                    isMethod: true,
                    callerStep: UInt8(JSBytecode.callNamedLength),
                    calleePreloadedInX0: true,
                    slow: slow
                )
            }

            private mutating func emitCallDispatch(
                insn: JSInstruction,
                isMethod: Bool,
                callerStep: UInt8,
                calleePreloadedInX0: Bool,
                slow: ARM64Assembler.Label
            ) {
                let result = Int(insn.operands[0].word)
                let window = Int(insn.operands[1].word)
                let argCount = Int(insn.operands[2].word)

                let state = jitOffsets.executionState
                let fs = jitOffsets.frameStack
                let fr = jitOffsets.frame
                let bc = jitOffsets.bytecode
                let fn = jitOffsets.function
                let obj = jitOffsets.object

                let tryDirectBuiltin = asm.makeLabel()
                let haveJitEntry = asm.makeLabel()
                let callDirectHelper = asm.makeLabel()
                let done = asm.makeLabel()

                if !calleePreloadedInX0 {
                    load8(.x9, base: Self.rRegs, offset: window + tagOffset)
                    asm.cmp(.x9, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                    emitBranch(.ne, to: slow)
                    load64(.x0, base: Self.rRegs, offset: window)
                }

                // Require `calleeObj.kind == .function`.
                load8(.x1, base: .x0, offset: obj.kind)
                asm.cmp(.x1, imm12: UInt32(obj.kindFunction), width: .w32)
                emitBranch(.ne, to: slow)

                // Load `calleeObj.code`; nil means native/uncompiled function (check direct built-in).
                load64(.x1, base: .x0, offset: fn.code)
                asm.cbz(.x1, tryDirectBuiltin)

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
                // Live: x0 = calleeObj, x1 = calleeCode, x2 = jitEntry.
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
                asm.ldrb(.x13, base: .x11, offset: tagOffset)
                guardTagIsPlain(.x13, tmp: .x15, slow: slow)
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

                // Periodic 64-step poll path (~1.5% of calls): verify `[x11, used)` is plain
                // without mutating before `chargeLoop`, then initialize `[x11, end)`.
                asm.bind(chargeSlow)
                let slowCheckDone = asm.makeLabel()
                let slowCheckLoop = asm.makeLabel()
                asm.mov(.x13, .x11)
                asm.cmp(.x13, .x12)
                asm.b(.hs, slowCheckDone)
                asm.bind(slowCheckLoop)
                asm.ldrb(.x14, base: .x13, offset: tagOffset)
                guardTagIsPlain(.x14, tmp: .x15, slow: slow)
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
                store32(.xzr, base: .x9, offset: fr.scopeDepth)
                store16(.xzr, base: .x9, offset: fr.flags)
                load8(.x12, base: Self.rState, offset: state.strict)
                store8(.x12, base: .x9, offset: fr.callerIsStrict)
                asm.movz(.x12, UInt16(callerStep), width: .w32)
                store8(.x12, base: .x9, offset: fr.callerStep)
                store64(.x10, base: .x9, offset: fr.callerTop)
                emitAddress(into: .x12, base: Self.rRegs, offset: result)
                store64(.x12, base: .x9, offset: fr.result)
                store64(.x1, base: .x9, offset: fr.code)
                store64(Self.rFrame, base: .x9, offset: fr.caller)
                load64(.x12, base: Self.rState, offset: state.sourceDepth)
                store64(.x12, base: .x9, offset: fr.sourceDepth)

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

                // MARK: Direct Built-In Call (`code == nil`)
                asm.bind(tryDirectBuiltin)
                load8(.x2, base: .x0, offset: fn.isNative)
                emitCBZ(.x2, width: .w32, to: slow)
                load64(.x10, base: .x0, offset: fn.nativeDirect)
                emitCBZ(.x10, width: .x64, to: slow)

                // Inline `callDirectly` fast path; guard `remaining >= 2` up front so budget
                // exhaustion never runs `direct`, and route periodic 64-step polls to `chargeLoop`
                // instead of `performOne` (preserving `jitFastTicks` and avoiding bogus slow calls).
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
                    targetLabel: done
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

                asm.bind(done)
            }

            private mutating func emitReturn(_ insn: JSInstruction) {
                let src = Int(insn.operands[0].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nil)
                let fr = jitOffsets.frame
                let state = jitOffsets.executionState
                let fs = jitOffsets.frameStack
                let bc = jitOffsets.bytecode

                // Mirror `runReturn` guards: `scopeDepth == 0`, `flags == 0`.
                // Non-plain `result` (common when `result == window[0]`) and non-plain local/window
                // registers are released in-place via `clearFrameRegisters` without leaving JIT.
                load32(.x0, base: Self.rFrame, offset: fr.scopeDepth)
                emitCBNZ(.x0, width: .w32, to: slow)
                load16(.x0, base: Self.rFrame, offset: fr.flags)
                emitCBNZ(.x0, width: .w32, to: slow)

                let clearRegs = asm.makeLabel()
                let regsCleared = asm.makeLabel()

                load64(.x1, base: Self.rFrame, offset: fr.result)
                emitAddress(into: .x2, base: Self.rRegs, offset: src)

                let regCount = code.registerCount
                if regCount <= 8 {
                    // Combine `(tag + otherTags)` across `result` and every frame register != `src`
                    // with a single bit-7 test (zero loop overhead and one branch).
                    load8(.x3, base: .x1, offset: tagOffset)
                    asm.add(.x4, .x3, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                    for idx in 0..<regCount {
                        let regOffset = idx * MemoryLayout<JSValue>.stride
                        if regOffset == src { continue }
                        load8(.x5, base: Self.rRegs, offset: regOffset + tagOffset)
                        asm.add(.x5, .x5, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                        asm.orr(.x4, .x4, .x5, width: .w32)
                    }
                    asm.tst(.x4, bitmask: 0x80, width: .w32)
                    asm.b(.ne, clearRegs)
                } else {
                    load8(.x3, base: .x1, offset: tagOffset)
                    asm.add(.x4, .x3, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                    asm.tst(.x4, bitmask: 0x80, width: .w32)
                    asm.b(.ne, clearRegs)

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
                    asm.b(.ne, clearRegs)
                    asm.bind(checkNext)
                    asm.add(.x3, .x3, imm12: 16)
                    asm.cmp(.x3, .x4)
                    asm.b(.lo, checkLoop)
                }
                asm.b(regsCleared)

                // Release non-plain `result` and/or frame registers in-place without leaving JIT.
                asm.bind(clearRegs)
                asm.mov(.x3, .x1)  // result
                asm.mov(.x0, Self.rRegs)
                asm.movImmediate(.x1, Int64(regCount))
                // x2 already holds `source` (`rRegs + src`).
                asm.ldr(.x9, base: Self.rRuntime, offset: clearFrameRegistersOffset)
                asm.blr(.x9)
                // Reload `result` (`x1`) and `source` (`x2`) after C call.
                load64(.x1, base: Self.rFrame, offset: fr.result)
                emitAddress(into: .x2, base: Self.rRegs, offset: src)

                asm.bind(regsCleared)

                // Start loading caller frame metadata early so the `br x10` chain overlaps with
                // value move and `ExecutionState` pop stores.
                load64(.x0, base: Self.rFrame, offset: fr.caller)
                load8(.x3, base: Self.rFrame, offset: fr.callerStep)

                // Move `source` -> `result` without refcounting, then clear `source` to `undefined`.
                copy15Bytes(srcBase: .x2, srcOffset: 0, dstBase: .x1, dstOffset: 0)
                asm.movz(.x14, 0x00C0, shift: 48)
                asm.stp(.xzr, .x14, base: .x2, offset: 0)

                // Load caller PC and code early, then pop `JSFrame` and restore `ExecutionState`.
                let returnToInterpreter = asm.makeLabel()
                load64(.x4, base: .x0, offset: fr.instruction)
                load64(.x6, base: .x0, offset: fr.code)
                asm.add(.x5, .x4, .x3, shift: .lsl, amount: 2)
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

                asm.cbz(.x7, returnToInterpreter)

                // Caller is JIT-compiled: look up native resume offset and `br` directly.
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

                // Caller is interpreted: hand `(caller, callerResumePC)` back to `executeJITLoop`.
                asm.bind(returnToInterpreter)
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
