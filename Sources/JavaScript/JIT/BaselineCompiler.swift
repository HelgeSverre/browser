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
        }

        private struct SlowStub {
            let label: ARM64Assembler.Label
            let wordIndex: Int
            let continueWordIndex: Int?
            let continueLabel: ARM64Assembler.Label?
        }

        private enum BinaryFPKind {
            case add, subtract, multiply, divide
        }

        private enum BinaryBitwiseKind {
            case and, or, xor, leftShift, rightShift, unsignedRightShift
        }

        /// Compiles `code` and emits the resulting ARM64 machine code into `pool`.
        /// Returns `nil` if `code` cannot be decoded or `pool` cannot allocate executable memory.
        static func compile(_ code: JSBytecode, into pool: JSJITCodePool) -> CompiledFunction? {
            guard code.wordCount > 0 else { return nil }

            // Decode every bytecode instruction up front so all jump targets can be validated and
            // assigned labels before emission begins.
            var instructions: [JSInstruction] = []
            instructions.reserveCapacity(code.wordCount / 3 + 1)
            var wordToIndex: [Int: Int] = [:]
            wordToIndex.reserveCapacity(code.wordCount / 3 + 1)

            var cursor = 0
            while cursor < code.wordCount {
                guard let insn = code.instruction(at: cursor) else { return nil }
                wordToIndex[cursor] = instructions.count
                instructions.append(insn)
                cursor = insn.end
            }
            guard cursor == code.wordCount, !instructions.isEmpty else { return nil }

            // Verify every direct jump/backJump operand lands on a valid instruction boundary.
            for insn in instructions {
                for operand in insn.operands {
                    if operand.kind == .jump || operand.kind == .backJump {
                        let target = insn.start + Int(operand.word)
                        guard wordToIndex[target] != nil else { return nil }
                    }
                }
            }

            var emitter = Emitter(
                code: code,
                instructions: instructions,
                wordToIndex: wordToIndex
            )
            let machineWords = emitter.emitAll()
            guard let entry = pool.emit(machineWords) else {
                emitter.offsets.deallocate()
                return nil
            }
            return CompiledFunction(entry: entry, offsets: emitter.offsets)
        }

        private struct Emitter {
            let code: JSBytecode
            let instructions: [JSInstruction]
            let wordToIndex: [Int: Int]
            let offsets: UnsafeMutablePointer<UInt32>
            let jitOffsets = JSJITOffsets.shared
            let performOneOffset = MemoryLayout<JSJITRuntime>.offset(of: \.performOne)!

            /// Hardware AArch64 `b.cond`/`cbz`/`cbnz` displacement is ±1 MiB (±262,144 instructions).
            /// Functions above 4,000 bytecode words use long branches (`b.cond !cond, skip; b target`)
            /// and periodic slow-stub flushing so no conditional branch can ever exceed ±1 MiB.
            let useLongBranches: Bool

            var asm: ARM64Assembler
            var insnLabels: [ARM64Assembler.Label] = []
            let epilogueFalse: ARM64Assembler.Label
            let epilogueTrue: ARM64Assembler.Label
            var slowStubs: [SlowStub] = []
            var lastStubFlushWord = 0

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
                for index in instructions.indices {
                    let insn = instructions[index]
                    asm.bind(insnLabels[index])
                    offsets[insn.start] = UInt32(asm.byteOffset)
                    emitInstruction(insn, index: index)

                    if useLongBranches && !slowStubs.isEmpty && (asm.wordCount - lastStubFlushWord) > 30_000 {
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

            /// Copies a plain value into a plain destination, or performs a no-op when both source and
            /// destination already hold the exact same object reference; otherwise branches to `slow`.
            /// Preserves `x4` (safe when `srcBase == .x4`).
            private mutating func emitCopyValue(
                srcBase: ARM64Reg,
                srcOffset: Int,
                dstBase: ARM64Reg,
                dstOffset: Int,
                slow: ARM64Assembler.Label
            ) {
                let dstNotPlain = asm.makeLabel()
                let done = asm.makeLabel()

                load8(.x9, base: dstBase, offset: dstOffset + tagOffset)
                load8(.x10, base: srcBase, offset: srcOffset + tagOffset)
                asm.add(.x11, .x9, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(.x11, bitmask: 0x80, width: .w32)
                asm.b(.ne, dstNotPlain)

                // Destination is plain: fast path requires source to also be plain.
                guardTagIsPlain(.x10, tmp: .x11, slow: slow)
                copy15Bytes(
                    srcBase: srcBase,
                    srcOffset: srcOffset,
                    dstBase: dstBase,
                    dstOffset: dstOffset,
                    knownTagReg: .x10
                )
                asm.b(done)

                // Destination is non-plain: fast no-op only if both are the exact same JSObject.
                asm.bind(dstNotPlain)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                emitBranch(.ne, to: slow)
                asm.cmp(.x10, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                emitBranch(.ne, to: slow)
                load64(.x11, base: dstBase, offset: dstOffset)
                load64(.x12, base: srcBase, offset: srcOffset)
                asm.cmp(.x11, .x12)
                emitBranch(.ne, to: slow)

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
                    let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                    guardIsPlain(base: Self.rRegs, offset: dst, slow: slow)
                    storeUndefined(base: Self.rRegs, offset: dst)

                case .loadNull:
                    let dst = Int(insn.operands[0].word)
                    let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                    guardIsPlain(base: Self.rRegs, offset: dst, slow: slow)
                    storeNull(base: Self.rRegs, offset: dst)

                case .loadTrue:
                    let dst = Int(insn.operands[0].word)
                    let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                    guardIsPlain(base: Self.rRegs, offset: dst, slow: slow)
                    storeBooleanConstant(true, base: Self.rRegs, offset: dst)

                case .loadFalse:
                    let dst = Int(insn.operands[0].word)
                    let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                    guardIsPlain(base: Self.rRegs, offset: dst, slow: slow)
                    storeBooleanConstant(false, base: Self.rRegs, offset: dst)

                case .loadConstant:
                    emitLoadConstant(insn, nextWord: nextWord)

                case .move:
                    let dst = Int(insn.operands[0].word)
                    let src = Int(insn.operands[1].word)
                    if dst != src {
                        let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                        emitCopyValue(
                            srcBase: Self.rRegs,
                            srcOffset: src,
                            dstBase: Self.rRegs,
                            dstOffset: dst,
                            slow: slow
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

                // MARK: Loops
                case .loop:
                    emitLoop(insn)

                // MARK: Property ICs
                case .getNamed:
                    emitGetNamed(insn, nextWord: nextWord)
                case .setNamed:
                    emitSetNamed(insn, nextWord: nextWord)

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
                        let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                        guardIsPlain(base: Self.rRegs, offset: dst, slow: slow)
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
                // Non-plain constant (e.g. string or BigInt): fall back directly to performOne.
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)
                emitCopyValue(
                    srcBase: Self.rConsts,
                    srcOffset: constOffset,
                    dstBase: Self.rRegs,
                    dstOffset: dst,
                    slow: slow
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
                    guardIsPlain(base: Self.rRegs, offset: dst, slow: slow)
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
                    guardIsPlain(base: Self.rRegs, offset: dst, slow: slow)
                }

                loadFP(.d0, base: Self.rRegs, offset: lhs)
                asm.fcvtzs(.x0, .d0, width: .w32)
                asm.cmp(.x0, imm12: 0, width: .w32)
                emitBranch(.le, to: slow)
                asm.scvtf(.d2, .x0, width: .w32)
                asm.fcmp(.d0, .d2)
                emitBranch(.ne, to: slow)

                if rhsIsConst {
                    loadFP(.d1, base: Self.rConsts, offset: rhs)
                } else {
                    loadFP(.d1, base: Self.rRegs, offset: rhs)
                }
                asm.fcvtzs(.x1, .d1, width: .w32)
                asm.cmp(.x1, imm12: 0, width: .w32)
                emitBranch(.le, to: slow)
                asm.scvtf(.d2, .x1, width: .w32)
                asm.fcmp(.d1, .d2)
                emitBranch(.ne, to: slow)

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
                    guardIsPlain(base: Self.rRegs, offset: dst, slow: slow)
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
                    guardIsPlain(base: Self.rRegs, offset: dst, slow: slow)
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
                    guardIsPlain(base: Self.rRegs, offset: dst, slow: slow)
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
                    guardIsPlain(base: Self.rRegs, offset: dst, slow: slow)
                }

                // Exact Int32 double fast path for lhs: fcvtzs w0, d0; scvtf d2, w0; fcmp d0, d2; b.ne slow.
                loadFP(.d0, base: Self.rRegs, offset: lhs)
                asm.fcvtzs(.x0, .d0, width: .w32)
                asm.scvtf(.d2, .x0, width: .w32)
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
                        asm.fcvtzs(.x1, .d1, width: .w32)
                        asm.scvtf(.d2, .x1, width: .w32)
                        asm.fcmp(.d1, .d2)
                        emitBranch(.ne, to: slow)
                    }
                } else {
                    loadFP(.d1, base: Self.rRegs, offset: rhs)
                    asm.fcvtzs(.x1, .d1, width: .w32)
                    asm.scvtf(.d2, .x1, width: .w32)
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
                    guardIsPlain(base: Self.rRegs, offset: dst, slow: slow)
                }
                loadFP(.d0, base: Self.rRegs, offset: src)
                asm.fcvtzs(.x0, .d0, width: .w32)
                asm.scvtf(.d2, .x0, width: .w32)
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
                    guardIsPlain(base: Self.rRegs, offset: dst, slow: slow)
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

                guardIsNumber(base: Self.rRegs, offset: lhs, slow: slow)
                if !rhsIsConst {
                    guardIsNumber(base: Self.rRegs, offset: rhs, slow: slow)
                }
                loadFP(.d0, base: Self.rRegs, offset: lhs)
                if rhsIsConst {
                    loadFP(.d1, base: Self.rConsts, offset: rhs)
                } else {
                    loadFP(.d1, base: Self.rRegs, offset: rhs)
                }
                asm.fcmp(.d0, .d1)
                emitBranch(cond, to: targetLabel)
            }

            private mutating func emitLoop(_ insn: JSInstruction) {
                let targetWord = insn.start + Int(insn.operands[0].word)
                let steps = Int(insn.operands[1].word)
                let targetLabel = label(forWord: targetWord)

                // A single loop iteration costing >= 64 steps always triggers a periodic poll.
                if steps <= 0 || steps > 63 {
                    emitPerformOneCall(
                        wordIndex: insn.start,
                        continueWordIndex: targetWord,
                        continueLabel: targetLabel,
                        fallthroughOnContinue: false
                    )
                    return
                }

                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: targetWord)
                asm.ldr(.x9, base: Self.rState, offset: jitOffsets.executionState.stepsRemaining)
                asm.and(.x10, .x9, bitmask: 63)
                asm.cmp(.x10, imm12: UInt32(steps))
                emitBranch(.lo, to: slow)
                asm.sub(.x9, .x9, imm12: UInt32(steps))
                asm.str(.x9, base: Self.rState, offset: jitOffsets.executionState.stepsRemaining)
                asm.b(targetLabel)
            }

            private mutating func emitGetNamed(_ insn: JSInstruction, nextWord: Int?) {
                let dst = Int(insn.operands[0].word)
                let obj = Int(insn.operands[1].word)
                let cacheOffset = Int(insn.operands[3].word)
                let slow = addSlowStub(wordIndex: insn.start, continueWordIndex: nextWord)

                // Guard receiver is a JSObject.
                load8(.x9, base: Self.rRegs, offset: obj + tagOffset)
                asm.cmp(.x9, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                emitBranch(.ne, to: slow)

                // Compare object.shapeID against readCache.ownShape.
                load64(.x0, base: Self.rRegs, offset: obj)
                load32(.x1, base: .x0, offset: jitOffsets.object.shapeID)
                load32(.x2, base: Self.rReadCaches, offset: cacheOffset + jitOffsets.readCache.ownShape)
                asm.cmp(.x1, .x2, width: .w32)
                emitBranch(.ne, to: slow)

                // Load slot address: object.slots + (ownSlot << 4).
                load32(.x3, base: Self.rReadCaches, offset: cacheOffset + jitOffsets.readCache.ownSlot)
                load64(.x4, base: .x0, offset: jitOffsets.object.slots)
                asm.add(.x4, .x4, .x3, shift: .lsl, amount: 4)

                // Copy plain value into plain dst (or same-object no-op); otherwise fall back.
                emitCopyValue(
                    srcBase: .x4,
                    srcOffset: 0,
                    dstBase: Self.rRegs,
                    dstOffset: dst,
                    slow: slow
                )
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
        }
    }

#else

    /// Minimal stub on platforms without Apple Silicon ARM64 JIT support.
    enum JSBaselineCompiler {
        struct CompiledFunction {
            let entry: UnsafeRawPointer
            let offsets: UnsafeMutablePointer<UInt32>
        }

        static func compile(_ code: JSBytecode, into pool: JSJITCodePool) -> CompiledFunction? {
            nil
        }
    }

#endif
