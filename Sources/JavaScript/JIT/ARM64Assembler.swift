#if arch(arm64)

    /// A general-purpose AArch64 register (`x0`–`x30`), the zero register (`xzr`), or the stack
    /// pointer (`sp`).
    ///
    /// In A64 encodings, register number 31 means either `sp` or `xzr` depending on the instruction.
    /// Representing them as distinct values lets the assembler choose the right encoding for `mov` and
    /// reject invalid operands with a precondition failure instead of silently encoding the wrong
    /// register.
    struct ARM64Reg: Equatable, Hashable, Sendable {
        /// `0...30` for `x0`–`x30`, `31` for `xzr`, `32` for `sp`.
        let rawValue: UInt8

        /// The 5-bit register number used in instruction encodings (`0...31`).
        @inline(__always)
        var encoding: UInt32 {
            rawValue == 32 ? 31 : UInt32(rawValue)
        }

        @inline(__always)
        var isSP: Bool { rawValue == 32 }

        @inline(__always)
        var isZR: Bool { rawValue == 31 }

        @inline(__always)
        var isGPR: Bool { rawValue <= 30 }

        static let x0 = ARM64Reg(rawValue: 0)
        static let x1 = ARM64Reg(rawValue: 1)
        static let x2 = ARM64Reg(rawValue: 2)
        static let x3 = ARM64Reg(rawValue: 3)
        static let x4 = ARM64Reg(rawValue: 4)
        static let x5 = ARM64Reg(rawValue: 5)
        static let x6 = ARM64Reg(rawValue: 6)
        static let x7 = ARM64Reg(rawValue: 7)
        static let x8 = ARM64Reg(rawValue: 8)
        static let x9 = ARM64Reg(rawValue: 9)
        static let x10 = ARM64Reg(rawValue: 10)
        static let x11 = ARM64Reg(rawValue: 11)
        static let x12 = ARM64Reg(rawValue: 12)
        static let x13 = ARM64Reg(rawValue: 13)
        static let x14 = ARM64Reg(rawValue: 14)
        static let x15 = ARM64Reg(rawValue: 15)
        static let x16 = ARM64Reg(rawValue: 16)
        static let x17 = ARM64Reg(rawValue: 17)
        static let x18 = ARM64Reg(rawValue: 18)
        static let x19 = ARM64Reg(rawValue: 19)
        static let x20 = ARM64Reg(rawValue: 20)
        static let x21 = ARM64Reg(rawValue: 21)
        static let x22 = ARM64Reg(rawValue: 22)
        static let x23 = ARM64Reg(rawValue: 23)
        static let x24 = ARM64Reg(rawValue: 24)
        static let x25 = ARM64Reg(rawValue: 25)
        static let x26 = ARM64Reg(rawValue: 26)
        static let x27 = ARM64Reg(rawValue: 27)
        static let x28 = ARM64Reg(rawValue: 28)
        static let x29 = ARM64Reg(rawValue: 29)
        static let x30 = ARM64Reg(rawValue: 30)

        /// Frame pointer (`x29`).
        static let fp = x29
        /// Link register (`x30`).
        static let lr = x30
        /// Zero register (`xzr` / `wzr`).
        static let xzr = ARM64Reg(rawValue: 31)
        /// Stack pointer (`sp` / `wsp`).
        static let sp = ARM64Reg(rawValue: 32)

        /// Returns general-purpose register `x0`–`x30` by index.
        static func x(_ index: Int) -> ARM64Reg {
            precondition((0...30).contains(index), "ARM64 GPR index \(index) out of range 0...30")
            return ARM64Reg(rawValue: UInt8(index))
        }
    }

    /// An AArch64 64-bit scalar floating-point register (`d0`–`d31`).
    struct ARM64FPReg: Equatable, Hashable, Sendable {
        let rawValue: UInt8

        @inline(__always)
        var encoding: UInt32 { UInt32(rawValue) }

        static let d0 = ARM64FPReg(rawValue: 0)
        static let d1 = ARM64FPReg(rawValue: 1)
        static let d2 = ARM64FPReg(rawValue: 2)
        static let d3 = ARM64FPReg(rawValue: 3)
        static let d4 = ARM64FPReg(rawValue: 4)
        static let d5 = ARM64FPReg(rawValue: 5)
        static let d6 = ARM64FPReg(rawValue: 6)
        static let d7 = ARM64FPReg(rawValue: 7)
        static let d8 = ARM64FPReg(rawValue: 8)
        static let d9 = ARM64FPReg(rawValue: 9)
        static let d10 = ARM64FPReg(rawValue: 10)
        static let d11 = ARM64FPReg(rawValue: 11)
        static let d12 = ARM64FPReg(rawValue: 12)
        static let d13 = ARM64FPReg(rawValue: 13)
        static let d14 = ARM64FPReg(rawValue: 14)
        static let d15 = ARM64FPReg(rawValue: 15)
        static let d16 = ARM64FPReg(rawValue: 16)
        static let d17 = ARM64FPReg(rawValue: 17)
        static let d18 = ARM64FPReg(rawValue: 18)
        static let d19 = ARM64FPReg(rawValue: 19)
        static let d20 = ARM64FPReg(rawValue: 20)
        static let d21 = ARM64FPReg(rawValue: 21)
        static let d22 = ARM64FPReg(rawValue: 22)
        static let d23 = ARM64FPReg(rawValue: 23)
        static let d24 = ARM64FPReg(rawValue: 24)
        static let d25 = ARM64FPReg(rawValue: 25)
        static let d26 = ARM64FPReg(rawValue: 26)
        static let d27 = ARM64FPReg(rawValue: 27)
        static let d28 = ARM64FPReg(rawValue: 28)
        static let d29 = ARM64FPReg(rawValue: 29)
        static let d30 = ARM64FPReg(rawValue: 30)
        static let d31 = ARM64FPReg(rawValue: 31)

        /// Returns floating-point register `d0`–`d31` by index.
        static func d(_ index: Int) -> ARM64FPReg {
            precondition((0...31).contains(index), "ARM64 FP register index \(index) out of range 0...31")
            return ARM64FPReg(rawValue: UInt8(index))
        }
    }

    /// An AArch64 condition code.
    enum ARM64Cond: UInt32, Equatable, Hashable, Sendable {
        case eq = 0x0
        case ne = 0x1
        case cs = 0x2
        case cc = 0x3
        case mi = 0x4
        case pl = 0x5
        case vs = 0x6
        case vc = 0x7
        case hi = 0x8
        case ls = 0x9
        case ge = 0xA
        case lt = 0xB
        case gt = 0xC
        case le = 0xD
        case al = 0xE

        /// Unsigned higher or same (alias of `cs`).
        static let hs: ARM64Cond = .cs
        /// Unsigned lower (alias of `cc`).
        static let lo: ARM64Cond = .cc

        /// The logically negated condition code.
        var inverted: ARM64Cond {
            precondition(self != .al, "ARM64Cond.al cannot be inverted")
            return ARM64Cond(rawValue: rawValue ^ 1)!
        }
    }

    /// Operand width for integer AArch64 instructions.
    enum ARM64Width: Equatable, Hashable, Sendable {
        case w32
        case x64

        @inline(__always)
        var sfBit: UInt32 { self == .x64 ? 1 : 0 }

        @inline(__always)
        var bitWidth: Int { self == .x64 ? 64 : 32 }
    }

    /// Shift kind for shifted-register ALU instructions.
    enum ARM64Shift: UInt32, Equatable, Hashable, Sendable {
        case lsl = 0b00
        case lsr = 0b01
        case asr = 0b10
        case ror = 0b11
    }

    /// Index extension mode for register-offset loads and stores.
    enum ARM64IndexExtend: UInt32, Equatable, Hashable, Sendable {
        case uxtw = 0b010
        case lsl = 0b011
        case sxtw = 0b110
        case sxtx = 0b111
    }

    /// Addressing mode for `ldp` / `stp`.
    enum ARM64PairMode: UInt32, Equatable, Hashable, Sendable {
        case postIndex = 0b01
        case signedOffset = 0b10
        case preIndex = 0b11
    }

    /// A bit-exact AArch64 machine code assembler with label binding and range validation.
    struct ARM64Assembler {
        /// A target location in the emitted instruction stream.
        struct Label: Equatable, Hashable, Sendable {
            fileprivate let index: Int
        }

        private enum FixupKind {
            case branch26
            case branch19
            case branch14
            case adr21
        }

        private struct Fixup {
            let instructionIndex: Int32
            let next: Int32
            let kind: FixupKind
        }

        private var words: [UInt32] = []
        /// Bound instruction index per label, or `-1` while unbound.
        private var labels: [Int32] = []
        /// Head index into `fixups` per label, or `-1` when empty.
        private var fixupHeads: [Int32] = []
        private var fixups: [Fixup] = []
        private var unresolvedFixupCount = 0

        init(capacity: Int = 64, labelCapacity: Int = 0, fixupCapacity: Int = 0) {
            words.reserveCapacity(capacity)
            if labelCapacity > 0 {
                labels.reserveCapacity(labelCapacity)
                fixupHeads.reserveCapacity(labelCapacity)
            }
            if fixupCapacity > 0 {
                fixups.reserveCapacity(fixupCapacity)
            }
        }

        /// The number of 32-bit instructions emitted so far.
        var wordCount: Int { words.count }

        /// The byte offset of the next instruction to be emitted.
        var byteOffset: Int { words.count * MemoryLayout<UInt32>.stride }

        /// Appends a raw 32-bit instruction word directly.
        @inline(__always)
        mutating func emitWord(_ word: UInt32) {
            words.append(word)
        }

        /// Creates an unbound label for forward or backward branches.
        @inline(__always)
        mutating func makeLabel() -> Label {
            let index = labels.count
            labels.append(-1)
            fixupHeads.append(-1)
            return Label(index: index)
        }

        @inline(__always)
        private mutating func addFixup(instructionIndex: Int, labelIndex: Int, kind: FixupKind) {
            let head = fixupHeads[labelIndex]
            fixupHeads[labelIndex] = Int32(fixups.count)
            fixups.append(
                Fixup(instructionIndex: Int32(instructionIndex), next: head, kind: kind)
            )
            unresolvedFixupCount += 1
        }

        /// Binds `label` to the current instruction position and patches any forward branches to it.
        mutating func bind(_ label: Label) {
            precondition(
                label.index >= 0 && label.index < labels.count,
                "Label index \(label.index) does not belong to this assembler"
            )
            precondition(labels[label.index] < 0, "Label \(label.index) is already bound")
            let targetIndex = words.count
            labels[label.index] = Int32(targetIndex)

            var cursor = Int(fixupHeads[label.index])
            fixupHeads[label.index] = -1
            while cursor >= 0 {
                let fixup = fixups[cursor]
                patch(fixup, targetIndex: targetIndex)
                unresolvedFixupCount -= 1
                cursor = Int(fixup.next)
            }
        }

        /// Verifies that all referenced labels have been bound and returns the assembled code words.
        func finish() -> [UInt32] {
            precondition(
                unresolvedFixupCount == 0,
                "Unresolved branch fixups remain for \(unresolvedFixupCount) instruction(s)"
            )
            return words
        }

        // MARK: - Operand validation

        @inline(__always)
        private func requireNotSP(_ reg: ARM64Reg, _ role: StaticString = "operand") {
            precondition(!reg.isSP, "SP is not valid as \(role)")
        }

        @inline(__always)
        private func requireNotZR(_ reg: ARM64Reg, _ role: StaticString = "operand") {
            precondition(!reg.isZR, "XZR is not valid as \(role)")
        }

        // MARK: - Moves & Immediates

        /// `mov dst, src` (register to register, supporting `sp` via `add #0` and GPRs via `orr`).
        mutating func mov(_ dst: ARM64Reg, _ src: ARM64Reg, width: ARM64Width = .x64) {
            if dst.isSP || src.isSP {
                precondition(!dst.isZR && !src.isZR, "Cannot encode mov between SP and XZR")
                add(dst, src, imm12: 0, width: width)
            } else {
                orr(dst, .xzr, src, width: width)
            }
        }

        /// `movz dst, #imm16{, lsl #shift}`
        mutating func movz(
            _ dst: ARM64Reg,
            _ imm16: UInt16,
            shift: Int = 0,
            width: ARM64Width = .x64
        ) {
            requireNotSP(dst, "movz destination")
            let hw = encodeWideShift(shift, width: width)
            emitWord((width.sfBit << 31) | 0x5280_0000 | (hw << 21) | (UInt32(imm16) << 5) | dst.encoding)
        }

        /// `movk dst, #imm16{, lsl #shift}`
        mutating func movk(
            _ dst: ARM64Reg,
            _ imm16: UInt16,
            shift: Int = 0,
            width: ARM64Width = .x64
        ) {
            requireNotSP(dst, "movk destination")
            let hw = encodeWideShift(shift, width: width)
            emitWord((width.sfBit << 31) | 0x7280_0000 | (hw << 21) | (UInt32(imm16) << 5) | dst.encoding)
        }

        /// `movn dst, #imm16{, lsl #shift}`
        mutating func movn(
            _ dst: ARM64Reg,
            _ imm16: UInt16,
            shift: Int = 0,
            width: ARM64Width = .x64
        ) {
            requireNotSP(dst, "movn destination")
            let hw = encodeWideShift(shift, width: width)
            emitWord((width.sfBit << 31) | 0x1280_0000 | (hw << 21) | (UInt32(imm16) << 5) | dst.encoding)
        }

        /// Loads an arbitrary 64-bit constant into `dst` using the minimal 1–4 instruction `movz`/`movn`/`movk` sequence.
        mutating func movImmediate(_ dst: ARM64Reg, _ value: UInt64) {
            requireNotSP(dst, "movImmediate destination")
            let chunks: (UInt16, UInt16, UInt16, UInt16) = (
                UInt16(truncatingIfNeeded: value),
                UInt16(truncatingIfNeeded: value >> 16),
                UInt16(truncatingIfNeeded: value >> 32),
                UInt16(truncatingIfNeeded: value >> 48)
            )
            let list = [chunks.0, chunks.1, chunks.2, chunks.3]
            var zeroCount = 0
            var onesCount = 0
            for chunk in list {
                if chunk == 0x0000 { zeroCount += 1 }
                if chunk == 0xFFFF { onesCount += 1 }
            }
            if zeroCount == 4 {
                movz(dst, 0, shift: 0)
                return
            }
            if onesCount == 4 {
                movn(dst, 0, shift: 0)
                return
            }
            if onesCount > zeroCount {
                var emittedFirst = false
                for index in 0..<4 {
                    let chunk = list[index]
                    if chunk == 0xFFFF { continue }
                    if !emittedFirst {
                        movn(dst, ~chunk, shift: index * 16)
                        emittedFirst = true
                    } else {
                        movk(dst, chunk, shift: index * 16)
                    }
                }
            } else {
                var emittedFirst = false
                for index in 0..<4 {
                    let chunk = list[index]
                    if chunk == 0x0000 { continue }
                    if !emittedFirst {
                        movz(dst, chunk, shift: index * 16)
                        emittedFirst = true
                    } else {
                        movk(dst, chunk, shift: index * 16)
                    }
                }
            }
        }

        /// Loads a signed 64-bit immediate into `dst`.
        mutating func movImmediate(_ dst: ARM64Reg, _ value: Int64) {
            movImmediate(dst, UInt64(bitPattern: value))
        }

        /// Loads a raw pointer address into `dst`.
        mutating func movImmediate(_ dst: ARM64Reg, _ pointer: UnsafeRawPointer) {
            movImmediate(dst, UInt64(UInt(bitPattern: pointer)))
        }

        /// `adr dst, #byteOffset` (signed 21-bit PC-relative byte offset, ±1 MiB).
        mutating func adr(_ dst: ARM64Reg, byteOffset: Int32) {
            requireNotSP(dst, "adr destination")
            emitWord(encodeAdr(dst: dst, byteOffset: Int(byteOffset)))
        }

        /// `adr dst, label` (PC-relative address of `label`, ±1 MiB).
        mutating func adr(_ dst: ARM64Reg, _ label: Label) {
            requireNotSP(dst, "adr destination")
            if let target = resolveLabel(label) {
                let byteDelta = (target - words.count) * MemoryLayout<UInt32>.stride
                emitWord(encodeAdr(dst: dst, byteOffset: byteDelta))
            } else {
                let index = words.count
                emitWord(0x1000_0000 | dst.encoding)
                addFixup(instructionIndex: index, labelIndex: label.index, kind: .adr21)
            }
        }

        private func encodeWideShift(_ shift: Int, width: ARM64Width) -> UInt32 {
            let valid =
                width == .x64
                ? (shift == 0 || shift == 16 || shift == 32 || shift == 48)
                : (shift == 0 || shift == 16)
            precondition(valid, "Invalid move-wide shift \(shift) for \(width)")
            return UInt32(shift / 16)
        }

        private func encodeAdr(dst: ARM64Reg, byteOffset: Int) -> UInt32 {
            let minOffset = -(1 << 20)
            let maxOffset = (1 << 20) - 1
            precondition(
                (minOffset...maxOffset).contains(byteOffset),
                "adr byte offset \(byteOffset) out of signed 21-bit range"
            )
            let raw = UInt32(bitPattern: Int32(byteOffset))
            let immlo = (raw & 0x3) << 29
            let immhi = ((raw >> 2) & 0x7_FFFF) << 5
            return 0x1000_0000 | immlo | immhi | dst.encoding
        }

        // MARK: - Integer ALU: Add / Sub

        /// `add dst, lhs, #imm12{, lsl #12}`
        mutating func add(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            imm12: UInt32,
            shift12: Bool = false,
            width: ARM64Width = .x64
        ) {
            emitAddSubImmediate(
                base: 0x1100_0000,
                setsFlags: false,
                dst: dst,
                lhs: lhs,
                imm12: imm12,
                shift12: shift12,
                width: width
            )
        }

        /// `adds dst, lhs, #imm12{, lsl #12}`
        mutating func adds(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            imm12: UInt32,
            shift12: Bool = false,
            width: ARM64Width = .x64
        ) {
            emitAddSubImmediate(
                base: 0x3100_0000,
                setsFlags: true,
                dst: dst,
                lhs: lhs,
                imm12: imm12,
                shift12: shift12,
                width: width
            )
        }

        /// `sub dst, lhs, #imm12{, lsl #12}`
        mutating func sub(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            imm12: UInt32,
            shift12: Bool = false,
            width: ARM64Width = .x64
        ) {
            emitAddSubImmediate(
                base: 0x5100_0000,
                setsFlags: false,
                dst: dst,
                lhs: lhs,
                imm12: imm12,
                shift12: shift12,
                width: width
            )
        }

        /// `subs dst, lhs, #imm12{, lsl #12}`
        mutating func subs(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            imm12: UInt32,
            shift12: Bool = false,
            width: ARM64Width = .x64
        ) {
            emitAddSubImmediate(
                base: 0x7100_0000,
                setsFlags: true,
                dst: dst,
                lhs: lhs,
                imm12: imm12,
                shift12: shift12,
                width: width
            )
        }

        /// `add dst, lhs, rhs{, shift #amount}`
        mutating func add(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            shift: ARM64Shift = .lsl,
            amount: Int = 0,
            width: ARM64Width = .x64
        ) {
            emitAddSubRegister(
                base: 0x0B00_0000,
                setsFlags: false,
                dst: dst,
                lhs: lhs,
                rhs: rhs,
                shift: shift,
                amount: amount,
                width: width
            )
        }

        /// `adds dst, lhs, rhs{, shift #amount}`
        mutating func adds(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            shift: ARM64Shift = .lsl,
            amount: Int = 0,
            width: ARM64Width = .x64
        ) {
            emitAddSubRegister(
                base: 0x2B00_0000,
                setsFlags: true,
                dst: dst,
                lhs: lhs,
                rhs: rhs,
                shift: shift,
                amount: amount,
                width: width
            )
        }

        /// `sub dst, lhs, rhs{, shift #amount}`
        mutating func sub(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            shift: ARM64Shift = .lsl,
            amount: Int = 0,
            width: ARM64Width = .x64
        ) {
            emitAddSubRegister(
                base: 0x4B00_0000,
                setsFlags: false,
                dst: dst,
                lhs: lhs,
                rhs: rhs,
                shift: shift,
                amount: amount,
                width: width
            )
        }

        /// `subs dst, lhs, rhs{, shift #amount}`
        mutating func subs(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            shift: ARM64Shift = .lsl,
            amount: Int = 0,
            width: ARM64Width = .x64
        ) {
            emitAddSubRegister(
                base: 0x6B00_0000,
                setsFlags: true,
                dst: dst,
                lhs: lhs,
                rhs: rhs,
                shift: shift,
                amount: amount,
                width: width
            )
        }

        /// `cmp lhs, #imm12{, lsl #12}`
        mutating func cmp(
            _ lhs: ARM64Reg,
            imm12: UInt32,
            shift12: Bool = false,
            width: ARM64Width = .x64
        ) {
            subs(.xzr, lhs, imm12: imm12, shift12: shift12, width: width)
        }

        /// `cmp lhs, rhs{, shift #amount}`
        mutating func cmp(
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            shift: ARM64Shift = .lsl,
            amount: Int = 0,
            width: ARM64Width = .x64
        ) {
            subs(.xzr, lhs, rhs, shift: shift, amount: amount, width: width)
        }

        /// `cmn lhs, #imm12{, lsl #12}`
        mutating func cmn(
            _ lhs: ARM64Reg,
            imm12: UInt32,
            shift12: Bool = false,
            width: ARM64Width = .x64
        ) {
            adds(.xzr, lhs, imm12: imm12, shift12: shift12, width: width)
        }

        /// `cmn lhs, rhs{, shift #amount}`
        mutating func cmn(
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            shift: ARM64Shift = .lsl,
            amount: Int = 0,
            width: ARM64Width = .x64
        ) {
            adds(.xzr, lhs, rhs, shift: shift, amount: amount, width: width)
        }

        /// `neg dst, src{, shift #amount}`
        mutating func neg(
            _ dst: ARM64Reg,
            _ src: ARM64Reg,
            shift: ARM64Shift = .lsl,
            amount: Int = 0,
            width: ARM64Width = .x64
        ) {
            sub(dst, .xzr, src, shift: shift, amount: amount, width: width)
        }

        /// `negs dst, src{, shift #amount}`
        mutating func negs(
            _ dst: ARM64Reg,
            _ src: ARM64Reg,
            shift: ARM64Shift = .lsl,
            amount: Int = 0,
            width: ARM64Width = .x64
        ) {
            subs(dst, .xzr, src, shift: shift, amount: amount, width: width)
        }

        private mutating func emitAddSubImmediate(
            base: UInt32,
            setsFlags: Bool,
            dst: ARM64Reg,
            lhs: ARM64Reg,
            imm12: UInt32,
            shift12: Bool,
            width: ARM64Width
        ) {
            requireNotZR(lhs, "add/sub immediate lhs")
            if setsFlags {
                requireNotSP(dst, "adds/subs immediate destination")
            } else {
                requireNotZR(dst, "add/sub immediate destination")
            }
            precondition(imm12 <= 0xFFF, "imm12 \(imm12) out of range 0...4095")
            let sh: UInt32 = shift12 ? (1 << 22) : 0
            emitWord((width.sfBit << 31) | base | sh | (imm12 << 10) | (lhs.encoding << 5) | dst.encoding)
        }

        private mutating func emitAddSubRegister(
            base: UInt32,
            setsFlags: Bool,
            dst: ARM64Reg,
            lhs: ARM64Reg,
            rhs: ARM64Reg,
            shift: ARM64Shift,
            amount: Int,
            width: ARM64Width
        ) {
            precondition(shift != .ror, "ROR shift is not valid for add/sub shifted register")
            requireNotSP(rhs, "add/sub rhs")
            if dst.isSP || lhs.isSP {
                precondition(
                    shift == .lsl && (0...4).contains(amount),
                    "SP operand in add/sub register requires lsl #0...#4"
                )
                requireNotZR(lhs, "add/sub extended lhs")
                if setsFlags {
                    requireNotSP(dst, "adds/subs destination")
                } else {
                    requireNotZR(dst, "add/sub extended destination")
                }
                // ADD/SUB/ADDS/SUBS (extended register): UXTX (011) for 64-bit, UXTW (010) for 32-bit.
                let option: UInt32 = width == .x64 ? 0b011 : 0b010
                emitWord(
                    (width.sfBit << 31) | base | 0x0020_0000 | (rhs.encoding << 16)
                        | (option << 13) | (UInt32(amount) << 10) | (lhs.encoding << 5) | dst.encoding
                )
                return
            }
            precondition(
                (0..<width.bitWidth).contains(amount),
                "Shift amount \(amount) out of range 0..<\(width.bitWidth)"
            )
            emitWord(
                (width.sfBit << 31) | base | (shift.rawValue << 22) | (rhs.encoding << 16)
                    | (UInt32(amount) << 10) | (lhs.encoding << 5) | dst.encoding
            )
        }

        // MARK: - Integer ALU: Multiply & Divide

        /// `mul dst, lhs, rhs` (`dst = lhs * rhs`).
        mutating func mul(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            width: ARM64Width = .x64
        ) {
            madd(dst, lhs, rhs, .xzr, width: width)
        }

        /// `madd dst, lhs, rhs, addend` (`dst = addend + lhs * rhs`).
        mutating func madd(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            _ addend: ARM64Reg,
            width: ARM64Width = .x64
        ) {
            requireNotSP(dst, "madd destination")
            requireNotSP(lhs, "madd lhs")
            requireNotSP(rhs, "madd rhs")
            requireNotSP(addend, "madd addend")
            emitWord(
                (width.sfBit << 31) | 0x1B00_0000 | (rhs.encoding << 16) | (addend.encoding << 10)
                    | (lhs.encoding << 5) | dst.encoding
            )
        }

        /// `msub dst, lhs, rhs, minuend` (`dst = minuend - lhs * rhs`).
        mutating func msub(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            _ minuend: ARM64Reg,
            width: ARM64Width = .x64
        ) {
            requireNotSP(dst, "msub destination")
            requireNotSP(lhs, "msub lhs")
            requireNotSP(rhs, "msub rhs")
            requireNotSP(minuend, "msub minuend")
            emitWord(
                (width.sfBit << 31) | 0x1B00_8000 | (rhs.encoding << 16) | (minuend.encoding << 10)
                    | (lhs.encoding << 5) | dst.encoding
            )
        }

        /// `smull dst, lhs, rhs` (`Xd = SignExtend(Wn) * SignExtend(Wm)`, encoded as `smaddl Xd, Wn, Wm, Xzr`).
        mutating func smull(_ dst: ARM64Reg, _ lhs: ARM64Reg, _ rhs: ARM64Reg) {
            requireNotSP(dst, "smull destination")
            requireNotSP(lhs, "smull lhs")
            requireNotSP(rhs, "smull rhs")
            emitWord(0x9B20_7C00 | (rhs.encoding << 16) | (lhs.encoding << 5) | dst.encoding)
        }

        /// `umull dst, lhs, rhs` (`Xd = ZeroExtend(Wn) * ZeroExtend(Wm)`, encoded as `umaddl Xd, Wn, Wm, Xzr`).
        mutating func umull(_ dst: ARM64Reg, _ lhs: ARM64Reg, _ rhs: ARM64Reg) {
            requireNotSP(dst, "umull destination")
            requireNotSP(lhs, "umull lhs")
            requireNotSP(rhs, "umull rhs")
            emitWord(0x9BA0_7C00 | (rhs.encoding << 16) | (lhs.encoding << 5) | dst.encoding)
        }

        /// `clz dst, src` (count leading zero bits).
        mutating func clz(_ dst: ARM64Reg, _ src: ARM64Reg, width: ARM64Width = .x64) {
            requireNotSP(dst, "clz destination")
            requireNotSP(src, "clz source")
            emitWord((width.sfBit << 31) | 0x5AC0_1000 | (src.encoding << 5) | dst.encoding)
        }

        /// `udiv dst, lhs, rhs` (unsigned integer division, truncating toward zero).
        mutating func udiv(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            width: ARM64Width = .x64
        ) {
            requireNotSP(dst, "udiv destination")
            requireNotSP(lhs, "udiv lhs")
            requireNotSP(rhs, "udiv rhs")
            emitWord(
                (width.sfBit << 31) | 0x1AC0_0800 | (rhs.encoding << 16) | (lhs.encoding << 5) | dst.encoding
            )
        }

        /// `sdiv dst, lhs, rhs` (signed integer division, truncating toward zero).
        mutating func sdiv(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            width: ARM64Width = .x64
        ) {
            requireNotSP(dst, "sdiv destination")
            requireNotSP(lhs, "sdiv lhs")
            requireNotSP(rhs, "sdiv rhs")
            emitWord(
                (width.sfBit << 31) | 0x1AC0_0C00 | (rhs.encoding << 16) | (lhs.encoding << 5) | dst.encoding
            )
        }

        // MARK: - Integer ALU: Bitwise Logical

        /// `and dst, lhs, rhs{, shift #amount}`
        mutating func and(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            shift: ARM64Shift = .lsl,
            amount: Int = 0,
            width: ARM64Width = .x64
        ) {
            emitLogicalRegister(
                base: 0x0A00_0000,
                dst: dst,
                lhs: lhs,
                rhs: rhs,
                shift: shift,
                amount: amount,
                width: width
            )
        }

        /// `bic dst, lhs, rhs{, shift #amount}` (`dst = lhs & ~rhs`).
        mutating func bic(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            shift: ARM64Shift = .lsl,
            amount: Int = 0,
            width: ARM64Width = .x64
        ) {
            emitLogicalRegister(
                base: 0x0A20_0000,
                dst: dst,
                lhs: lhs,
                rhs: rhs,
                shift: shift,
                amount: amount,
                width: width
            )
        }

        /// `orr dst, lhs, rhs{, shift #amount}`
        mutating func orr(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            shift: ARM64Shift = .lsl,
            amount: Int = 0,
            width: ARM64Width = .x64
        ) {
            emitLogicalRegister(
                base: 0x2A00_0000,
                dst: dst,
                lhs: lhs,
                rhs: rhs,
                shift: shift,
                amount: amount,
                width: width
            )
        }

        /// `orn dst, lhs, rhs{, shift #amount}` (`dst = lhs | ~rhs`).
        mutating func orn(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            shift: ARM64Shift = .lsl,
            amount: Int = 0,
            width: ARM64Width = .x64
        ) {
            emitLogicalRegister(
                base: 0x2A20_0000,
                dst: dst,
                lhs: lhs,
                rhs: rhs,
                shift: shift,
                amount: amount,
                width: width
            )
        }

        /// `eor dst, lhs, rhs{, shift #amount}`
        mutating func eor(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            shift: ARM64Shift = .lsl,
            amount: Int = 0,
            width: ARM64Width = .x64
        ) {
            emitLogicalRegister(
                base: 0x4A00_0000,
                dst: dst,
                lhs: lhs,
                rhs: rhs,
                shift: shift,
                amount: amount,
                width: width
            )
        }

        /// `ands dst, lhs, rhs{, shift #amount}`
        mutating func ands(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            shift: ARM64Shift = .lsl,
            amount: Int = 0,
            width: ARM64Width = .x64
        ) {
            emitLogicalRegister(
                base: 0x6A00_0000,
                dst: dst,
                lhs: lhs,
                rhs: rhs,
                shift: shift,
                amount: amount,
                width: width
            )
        }

        /// `tst lhs, rhs{, shift #amount}` (sets flags from `lhs & rhs`).
        mutating func tst(
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            shift: ARM64Shift = .lsl,
            amount: Int = 0,
            width: ARM64Width = .x64
        ) {
            ands(.xzr, lhs, rhs, shift: shift, amount: amount, width: width)
        }

        /// `mvn dst, src{, shift #amount}` (`dst = ~src`).
        mutating func mvn(
            _ dst: ARM64Reg,
            _ src: ARM64Reg,
            shift: ARM64Shift = .lsl,
            amount: Int = 0,
            width: ARM64Width = .x64
        ) {
            orn(dst, .xzr, src, shift: shift, amount: amount, width: width)
        }

        /// `and dst, lhs, #bitmask` (A64 logical bitmask immediate).
        mutating func and(_ dst: ARM64Reg, _ lhs: ARM64Reg, bitmask: UInt64, width: ARM64Width = .x64) {
            emitLogicalImmediate(
                base: 0x1200_0000,
                setsFlags: false,
                dst: dst,
                lhs: lhs,
                bitmask: bitmask,
                width: width
            )
        }

        /// `orr dst, lhs, #bitmask` (A64 logical bitmask immediate).
        mutating func orr(_ dst: ARM64Reg, _ lhs: ARM64Reg, bitmask: UInt64, width: ARM64Width = .x64) {
            emitLogicalImmediate(
                base: 0x3200_0000,
                setsFlags: false,
                dst: dst,
                lhs: lhs,
                bitmask: bitmask,
                width: width
            )
        }

        /// `eor dst, lhs, #bitmask` (A64 logical bitmask immediate).
        mutating func eor(_ dst: ARM64Reg, _ lhs: ARM64Reg, bitmask: UInt64, width: ARM64Width = .x64) {
            emitLogicalImmediate(
                base: 0x5200_0000,
                setsFlags: false,
                dst: dst,
                lhs: lhs,
                bitmask: bitmask,
                width: width
            )
        }

        /// `tst lhs, #bitmask` (A64 logical bitmask immediate; sets flags from `lhs & bitmask`).
        mutating func tst(_ lhs: ARM64Reg, bitmask: UInt64, width: ARM64Width = .x64) {
            emitLogicalImmediate(
                base: 0x7200_0000,
                setsFlags: true,
                dst: .xzr,
                lhs: lhs,
                bitmask: bitmask,
                width: width
            )
        }

        /// Encodes a value as an A64 `(N, immr, imms)` logical bitmask immediate, or returns `nil`
        /// if the value is not representable as a repeating rotated run of 1-bits.
        static func encodeLogicalImmediate(
            _ value: UInt64,
            width: ARM64Width = .x64
        ) -> (n: UInt32, immr: UInt32, imms: UInt32)? {
            let regBits = width.bitWidth
            var v = width == .x64 ? value : (value & 0xFFFF_FFFF)
            let allOnes: UInt64 = width == .x64 ? ~0 : 0xFFFF_FFFF
            guard v != 0 && v != allOnes else { return nil }
            if width == .w32 {
                // Replicate low 32 bits into high 32 bits for uniform element-size folding.
                v |= v << 32
            }

            // Find the smallest repeating element size in {2, 4, 8, 16, 32, 64}.
            var size = regBits
            while size > 2 {
                let half = size / 2
                let mask: UInt64 = (1 << half) - 1
                if (v & mask) == ((v >> half) & mask) {
                    size = half
                } else {
                    break
                }
            }

            let elemMask: UInt64 = size == 64 ? ~0 : ((1 << size) - 1)
            let elem = v & elemMask
            let ones = elem.nonzeroBitCount
            guard ones > 0 && ones < size else { return nil }

            // Check that the 1-bits form a single contiguous run (possibly wrapping across bit size-1 -> 0).
            // Rotate `elem` right so the run starts at bit 0, then verify it equals (1 << ones) - 1.
            let rotation: Int
            if (elem & 1) == 0 {
                // Run does not wrap around bit 0; it starts at trailingZeroBitCount.
                rotation = elem.trailingZeroBitCount
            } else {
                // Bit 0 is 1; if all 0-bits are contiguous above the low 1-bits, candidate equals size
                // (no wrap, starts at bit 0) or the bit position where the wrapped 1-run starts.
                let inverted = (~elem) & elemMask
                let candidate = inverted.trailingZeroBitCount + inverted.nonzeroBitCount
                rotation = candidate == size ? 0 : candidate
            }

            let rotated: UInt64
            if rotation == 0 {
                rotated = elem
            } else {
                rotated = ((elem >> rotation) | (elem << (size - rotation))) & elemMask
            }
            let expected: UInt64 = (1 << ones) - 1
            guard rotated == expected else { return nil }

            let immr = UInt32((size - rotation) % size)
            let n: UInt32
            let imms: UInt32
            if size == 64 {
                n = 1
                imms = UInt32(ones - 1)
            } else {
                n = 0
                imms = UInt32(((~(size * 2 - 1)) & 0x3F) | (ones - 1))
            }
            return (n, immr, imms)
        }

        private mutating func emitLogicalRegister(
            base: UInt32,
            dst: ARM64Reg,
            lhs: ARM64Reg,
            rhs: ARM64Reg,
            shift: ARM64Shift,
            amount: Int,
            width: ARM64Width
        ) {
            requireNotSP(dst, "logical destination")
            requireNotSP(lhs, "logical lhs")
            requireNotSP(rhs, "logical rhs")
            precondition(
                (0..<width.bitWidth).contains(amount),
                "Shift amount \(amount) out of range 0..<\(width.bitWidth)"
            )
            emitWord(
                (width.sfBit << 31) | base | (shift.rawValue << 22) | (rhs.encoding << 16)
                    | (UInt32(amount) << 10) | (lhs.encoding << 5) | dst.encoding
            )
        }

        private mutating func emitLogicalImmediate(
            base: UInt32,
            setsFlags: Bool,
            dst: ARM64Reg,
            lhs: ARM64Reg,
            bitmask: UInt64,
            width: ARM64Width
        ) {
            requireNotSP(lhs, "logical immediate lhs")
            if setsFlags {
                requireNotSP(dst, "ands/tst immediate destination")
            } else {
                requireNotZR(dst, "logical immediate destination")
            }
            guard let encoded = Self.encodeLogicalImmediate(bitmask, width: width) else {
                preconditionFailure(
                    "Value 0x\(String(bitmask, radix: 16)) is not a valid \(width) A64 bitmask immediate"
                )
            }
            emitWord(
                (width.sfBit << 31) | base | (encoded.n << 22) | (encoded.immr << 16)
                    | (encoded.imms << 10) | (lhs.encoding << 5) | dst.encoding
            )
        }

        // MARK: - Integer ALU: Shifts, Bitfields & Extensions

        /// `lsl dst, lhs, rhs` (variable logical shift left: `lslv`).
        mutating func lsl(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            width: ARM64Width = .x64
        ) {
            emitShiftRegister(op2: 0b00, dst: dst, lhs: lhs, rhs: rhs, width: width)
        }

        /// `lsr dst, lhs, rhs` (variable logical shift right: `lsrv`).
        mutating func lsr(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            width: ARM64Width = .x64
        ) {
            emitShiftRegister(op2: 0b01, dst: dst, lhs: lhs, rhs: rhs, width: width)
        }

        /// `asr dst, lhs, rhs` (variable arithmetic shift right: `asrv`).
        mutating func asr(
            _ dst: ARM64Reg,
            _ lhs: ARM64Reg,
            _ rhs: ARM64Reg,
            width: ARM64Width = .x64
        ) {
            emitShiftRegister(op2: 0b10, dst: dst, lhs: lhs, rhs: rhs, width: width)
        }

        /// `lsl dst, src, #shift` (encoded via `ubfm`).
        mutating func lsl(
            _ dst: ARM64Reg,
            _ src: ARM64Reg,
            shift: Int,
            width: ARM64Width = .x64
        ) {
            let bits = width.bitWidth
            precondition((0..<bits).contains(shift), "lsl shift \(shift) out of range 0..<\(bits)")
            let immr = (bits - shift) % bits
            let imms = bits - 1 - shift
            ubfm(dst, src, immr: immr, imms: imms, width: width)
        }

        /// `lsr dst, src, #shift` (encoded via `ubfm`).
        mutating func lsr(
            _ dst: ARM64Reg,
            _ src: ARM64Reg,
            shift: Int,
            width: ARM64Width = .x64
        ) {
            let bits = width.bitWidth
            precondition((0..<bits).contains(shift), "lsr shift \(shift) out of range 0..<\(bits)")
            ubfm(dst, src, immr: shift, imms: bits - 1, width: width)
        }

        /// `asr dst, src, #shift` (encoded via `sbfm`).
        mutating func asr(
            _ dst: ARM64Reg,
            _ src: ARM64Reg,
            shift: Int,
            width: ARM64Width = .x64
        ) {
            let bits = width.bitWidth
            precondition((0..<bits).contains(shift), "asr shift \(shift) out of range 0..<\(bits)")
            sbfm(dst, src, immr: shift, imms: bits - 1, width: width)
        }

        /// `sbfm dst, src, #immr, #imms`
        mutating func sbfm(
            _ dst: ARM64Reg,
            _ src: ARM64Reg,
            immr: Int,
            imms: Int,
            width: ARM64Width = .x64
        ) {
            emitBitfield(base: 0x1300_0000, dst: dst, src: src, immr: immr, imms: imms, width: width)
        }

        /// `ubfm dst, src, #immr, #imms`
        mutating func ubfm(
            _ dst: ARM64Reg,
            _ src: ARM64Reg,
            immr: Int,
            imms: Int,
            width: ARM64Width = .x64
        ) {
            emitBitfield(base: 0x5300_0000, dst: dst, src: src, immr: immr, imms: imms, width: width)
        }

        /// `sxtb dst, src` (sign-extend low 8 bits to 64 or 32 bits).
        mutating func sxtb(_ dst: ARM64Reg, _ src: ARM64Reg, width: ARM64Width = .x64) {
            sbfm(dst, src, immr: 0, imms: 7, width: width)
        }

        /// `sxth dst, src` (sign-extend low 16 bits to 64 or 32 bits).
        mutating func sxth(_ dst: ARM64Reg, _ src: ARM64Reg, width: ARM64Width = .x64) {
            sbfm(dst, src, immr: 0, imms: 15, width: width)
        }

        /// `sxtw dst, src` (sign-extend low 32 bits to 64 bits).
        mutating func sxtw(_ dst: ARM64Reg, _ src: ARM64Reg) {
            sbfm(dst, src, immr: 0, imms: 31, width: .x64)
        }

        /// `uxtb dst, src` (zero-extend low 8 bits; clears upper 56 bits of `Xd`).
        mutating func uxtb(_ dst: ARM64Reg, _ src: ARM64Reg) {
            ubfm(dst, src, immr: 0, imms: 7, width: .w32)
        }

        /// `uxth dst, src` (zero-extend low 16 bits; clears upper 48 bits of `Xd`).
        mutating func uxth(_ dst: ARM64Reg, _ src: ARM64Reg) {
            ubfm(dst, src, immr: 0, imms: 15, width: .w32)
        }

        private mutating func emitShiftRegister(
            op2: UInt32,
            dst: ARM64Reg,
            lhs: ARM64Reg,
            rhs: ARM64Reg,
            width: ARM64Width
        ) {
            requireNotSP(dst, "shift destination")
            requireNotSP(lhs, "shift lhs")
            requireNotSP(rhs, "shift rhs")
            emitWord(
                (width.sfBit << 31) | 0x1AC0_2000 | (rhs.encoding << 16) | (op2 << 10)
                    | (lhs.encoding << 5) | dst.encoding
            )
        }

        private mutating func emitBitfield(
            base: UInt32,
            dst: ARM64Reg,
            src: ARM64Reg,
            immr: Int,
            imms: Int,
            width: ARM64Width
        ) {
            requireNotSP(dst, "bitfield destination")
            requireNotSP(src, "bitfield source")
            let bits = width.bitWidth
            precondition((0..<bits).contains(immr), "bitfield immr \(immr) out of range 0..<\(bits)")
            precondition((0..<bits).contains(imms), "bitfield imms \(imms) out of range 0..<\(bits)")
            let sf = width.sfBit
            emitWord(
                (sf << 31) | base | (sf << 22) | (UInt32(immr) << 16) | (UInt32(imms) << 10)
                    | (src.encoding << 5) | dst.encoding
            )
        }

        // MARK: - Integer ALU: Conditional Select

        /// `csel dst, ifTrue, ifFalse, cond`
        mutating func csel(
            _ dst: ARM64Reg,
            _ ifTrue: ARM64Reg,
            _ ifFalse: ARM64Reg,
            _ cond: ARM64Cond,
            width: ARM64Width = .x64
        ) {
            requireNotSP(dst, "csel destination")
            requireNotSP(ifTrue, "csel true source")
            requireNotSP(ifFalse, "csel false source")
            emitWord(
                (width.sfBit << 31) | 0x1A80_0000 | (ifFalse.encoding << 16) | (cond.rawValue << 12)
                    | (ifTrue.encoding << 5) | dst.encoding
            )
        }

        /// `csinc dst, ifTrue, ifFalse, cond` (`dst = cond ? ifTrue : ifFalse + 1`).
        mutating func csinc(
            _ dst: ARM64Reg,
            _ ifTrue: ARM64Reg,
            _ ifFalse: ARM64Reg,
            _ cond: ARM64Cond,
            width: ARM64Width = .x64
        ) {
            requireNotSP(dst, "csinc destination")
            requireNotSP(ifTrue, "csinc true source")
            requireNotSP(ifFalse, "csinc false source")
            emitWord(
                (width.sfBit << 31) | 0x1A80_0400 | (ifFalse.encoding << 16) | (cond.rawValue << 12)
                    | (ifTrue.encoding << 5) | dst.encoding
            )
        }

        /// `cset dst, cond` (`dst = cond ? 1 : 0`).
        mutating func cset(_ dst: ARM64Reg, _ cond: ARM64Cond, width: ARM64Width = .x64) {
            csinc(dst, .xzr, .xzr, cond.inverted, width: width)
        }

        // MARK: - IEEE-754 Double Floating-Point (D0–D31)

        /// `fmov dst, src` (FPR to FPR, 64-bit double).
        mutating func fmov(_ dst: ARM64FPReg, _ src: ARM64FPReg) {
            emitWord(0x1E60_4000 | (src.encoding << 5) | dst.encoding)
        }

        /// `fmov dst, src` (GPR 64-bit bits to FPR double).
        mutating func fmov(_ dst: ARM64FPReg, _ src: ARM64Reg) {
            requireNotSP(src, "fmov GPR source")
            emitWord(0x9E67_0000 | (src.encoding << 5) | dst.encoding)
        }

        /// `fmov dst, src` (FPR double bits to 64-bit GPR).
        mutating func fmov(_ dst: ARM64Reg, _ src: ARM64FPReg) {
            requireNotSP(dst, "fmov GPR destination")
            emitWord(0x9E66_0000 | (src.encoding << 5) | dst.encoding)
        }

        /// `fadd dst, lhs, rhs` (double).
        mutating func fadd(_ dst: ARM64FPReg, _ lhs: ARM64FPReg, _ rhs: ARM64FPReg) {
            emitWord(0x1E60_2800 | (rhs.encoding << 16) | (lhs.encoding << 5) | dst.encoding)
        }

        /// `fsub dst, lhs, rhs` (double).
        mutating func fsub(_ dst: ARM64FPReg, _ lhs: ARM64FPReg, _ rhs: ARM64FPReg) {
            emitWord(0x1E60_3800 | (rhs.encoding << 16) | (lhs.encoding << 5) | dst.encoding)
        }

        /// `fmul dst, lhs, rhs` (double).
        mutating func fmul(_ dst: ARM64FPReg, _ lhs: ARM64FPReg, _ rhs: ARM64FPReg) {
            emitWord(0x1E60_0800 | (rhs.encoding << 16) | (lhs.encoding << 5) | dst.encoding)
        }

        /// `fdiv dst, lhs, rhs` (double).
        mutating func fdiv(_ dst: ARM64FPReg, _ lhs: ARM64FPReg, _ rhs: ARM64FPReg) {
            emitWord(0x1E60_1800 | (rhs.encoding << 16) | (lhs.encoding << 5) | dst.encoding)
        }

        /// `fabs dst, src` (double).
        mutating func fabs(_ dst: ARM64FPReg, _ src: ARM64FPReg) {
            emitWord(0x1E60_C000 | (src.encoding << 5) | dst.encoding)
        }

        /// `fneg dst, src` (double).
        mutating func fneg(_ dst: ARM64FPReg, _ src: ARM64FPReg) {
            emitWord(0x1E61_4000 | (src.encoding << 5) | dst.encoding)
        }

        /// `fsqrt dst, src` (double).
        mutating func fsqrt(_ dst: ARM64FPReg, _ src: ARM64FPReg) {
            emitWord(0x1E61_C000 | (src.encoding << 5) | dst.encoding)
        }

        /// `frintz dst, src` (double round to integral toward zero).
        mutating func frintz(_ dst: ARM64FPReg, _ src: ARM64FPReg) {
            emitWord(0x1E65_C000 | (src.encoding << 5) | dst.encoding)
        }

        /// `frintp dst, src` (double round to integral toward +infinity / ceil).
        mutating func frintp(_ dst: ARM64FPReg, _ src: ARM64FPReg) {
            emitWord(0x1E64_C000 | (src.encoding << 5) | dst.encoding)
        }

        /// `frintm dst, src` (double round to integral toward -infinity / floor).
        mutating func frintm(_ dst: ARM64FPReg, _ src: ARM64FPReg) {
            emitWord(0x1E65_4000 | (src.encoding << 5) | dst.encoding)
        }

        /// `fcvt Sd, Dn` (convert IEEE-754 double to single precision).
        mutating func fcvtDoubleToSingle(_ dst: ARM64FPReg, _ src: ARM64FPReg) {
            emitWord(0x1E62_4000 | (src.encoding << 5) | dst.encoding)
        }

        /// `fcvt Dd, Sn` (convert IEEE-754 single to double precision).
        mutating func fcvtSingleToDouble(_ dst: ARM64FPReg, _ src: ARM64FPReg) {
            emitWord(0x1E22_C000 | (src.encoding << 5) | dst.encoding)
        }

        /// `fjcvtzs Wd, Dn` (ARMv8.3 JavaScript double to Int32 conversion; sets Z=1 iff exact Int32 and not -0.0).
        mutating func fjcvtzs(_ dst: ARM64Reg, _ src: ARM64FPReg) {
            requireNotSP(dst, "fjcvtzs destination")
            emitWord(0x1E7E_0000 | (src.encoding << 5) | dst.encoding)
        }

        /// `fcmp lhs, rhs` (double).
        mutating func fcmp(_ lhs: ARM64FPReg, _ rhs: ARM64FPReg) {
            emitWord(0x1E60_2000 | (rhs.encoding << 16) | (lhs.encoding << 5))
        }

        /// `fcmp src, #0.0` (double).
        mutating func fcmpZero(_ src: ARM64FPReg) {
            emitWord(0x1E60_2008 | (src.encoding << 5))
        }

        /// `scvtf dst, src` (signed 32-bit or 64-bit integer to double).
        mutating func scvtf(_ dst: ARM64FPReg, _ src: ARM64Reg, width: ARM64Width = .x64) {
            requireNotSP(src, "scvtf integer source")
            emitWord((width.sfBit << 31) | 0x1E62_0000 | (src.encoding << 5) | dst.encoding)
        }

        /// `fcvtzs dst, src` (double to signed 32-bit or 64-bit integer, truncating toward zero).
        mutating func fcvtzs(_ dst: ARM64Reg, _ src: ARM64FPReg, width: ARM64Width = .x64) {
            requireNotSP(dst, "fcvtzs integer destination")
            emitWord((width.sfBit << 31) | 0x1E78_0000 | (src.encoding << 5) | dst.encoding)
        }

        /// `fcvtzu dst, src` (double to unsigned 32-bit or 64-bit integer, truncating toward zero).
        mutating func fcvtzu(_ dst: ARM64Reg, _ src: ARM64FPReg, width: ARM64Width = .x64) {
            requireNotSP(dst, "fcvtzu integer destination")
            emitWord((width.sfBit << 31) | 0x1E79_0000 | (src.encoding << 5) | dst.encoding)
        }

        // MARK: - Loads & Stores: Unsigned Scaled Offset

        /// `ldr dst, [base, #offset]` (64-bit or 32-bit unsigned scaled offset).
        mutating func ldr(_ dst: ARM64Reg, base: ARM64Reg, offset: Int = 0, width: ARM64Width = .x64) {
            let baseOp: UInt32 = width == .x64 ? 0xF940_0000 : 0xB940_0000
            let scale = width == .x64 ? 8 : 4
            emitUnsignedLoadStore(baseOp: baseOp, rt: dst, base: base, offset: offset, scale: scale)
        }

        /// `str src, [base, #offset]` (64-bit or 32-bit unsigned scaled offset).
        mutating func str(_ src: ARM64Reg, base: ARM64Reg, offset: Int = 0, width: ARM64Width = .x64) {
            let baseOp: UInt32 = width == .x64 ? 0xF900_0000 : 0xB900_0000
            let scale = width == .x64 ? 8 : 4
            emitUnsignedLoadStore(baseOp: baseOp, rt: src, base: base, offset: offset, scale: scale)
        }

        /// `ldrb dst, [base, #offset]` (zero-extending byte load).
        mutating func ldrb(_ dst: ARM64Reg, base: ARM64Reg, offset: Int = 0) {
            emitUnsignedLoadStore(baseOp: 0x3940_0000, rt: dst, base: base, offset: offset, scale: 1)
        }

        /// `strb src, [base, #offset]` (byte store).
        mutating func strb(_ src: ARM64Reg, base: ARM64Reg, offset: Int = 0) {
            emitUnsignedLoadStore(baseOp: 0x3900_0000, rt: src, base: base, offset: offset, scale: 1)
        }

        /// `ldrh dst, [base, #offset]` (zero-extending 16-bit load).
        mutating func ldrh(_ dst: ARM64Reg, base: ARM64Reg, offset: Int = 0) {
            emitUnsignedLoadStore(baseOp: 0x7940_0000, rt: dst, base: base, offset: offset, scale: 2)
        }

        /// `strh src, [base, #offset]` (16-bit store).
        mutating func strh(_ src: ARM64Reg, base: ARM64Reg, offset: Int = 0) {
            emitUnsignedLoadStore(baseOp: 0x7900_0000, rt: src, base: base, offset: offset, scale: 2)
        }

        /// `ldrsb dst, [base, #offset]` (sign-extending byte load to 64 or 32 bits).
        mutating func ldrsb(_ dst: ARM64Reg, base: ARM64Reg, offset: Int = 0, width: ARM64Width = .x64) {
            let baseOp: UInt32 = width == .x64 ? 0x3980_0000 : 0x39C0_0000
            emitUnsignedLoadStore(baseOp: baseOp, rt: dst, base: base, offset: offset, scale: 1)
        }

        /// `ldrsh dst, [base, #offset]` (sign-extending 16-bit load to 64 or 32 bits).
        mutating func ldrsh(_ dst: ARM64Reg, base: ARM64Reg, offset: Int = 0, width: ARM64Width = .x64) {
            let baseOp: UInt32 = width == .x64 ? 0x7980_0000 : 0x79C0_0000
            emitUnsignedLoadStore(baseOp: baseOp, rt: dst, base: base, offset: offset, scale: 2)
        }

        /// `ldrsw dst, [base, #offset]` (sign-extending 32-bit load to 64 bits).
        mutating func ldrsw(_ dst: ARM64Reg, base: ARM64Reg, offset: Int = 0) {
            emitUnsignedLoadStore(baseOp: 0xB980_0000, rt: dst, base: base, offset: offset, scale: 4)
        }

        /// `ldr dst, [base, #offset]` (64-bit double unsigned scaled offset).
        mutating func ldr(_ dst: ARM64FPReg, base: ARM64Reg, offset: Int = 0) {
            emitUnsignedFPLoadStore(baseOp: 0xFD40_0000, rt: dst, base: base, offset: offset)
        }

        /// `str src, [base, #offset]` (64-bit double unsigned scaled offset).
        mutating func str(_ src: ARM64FPReg, base: ARM64Reg, offset: Int = 0) {
            emitUnsignedFPLoadStore(baseOp: 0xFD00_0000, rt: src, base: base, offset: offset)
        }

        private mutating func emitUnsignedLoadStore(
            baseOp: UInt32,
            rt: ARM64Reg,
            base: ARM64Reg,
            offset: Int,
            scale: Int
        ) {
            requireNotSP(rt, "load/store data register")
            requireNotZR(base, "load/store base register")
            precondition(
                offset >= 0 && offset % scale == 0 && (offset / scale) <= 0xFFF,
                "Unsigned load/store offset \(offset) invalid for scale \(scale) (max \(0xFFF * scale))"
            )
            let imm12 = UInt32(offset / scale)
            emitWord(baseOp | (imm12 << 10) | (base.encoding << 5) | rt.encoding)
        }

        private mutating func emitUnsignedFPLoadStore(
            baseOp: UInt32,
            rt: ARM64FPReg,
            base: ARM64Reg,
            offset: Int
        ) {
            requireNotZR(base, "FP load/store base register")
            precondition(
                offset >= 0 && offset % 8 == 0 && (offset / 8) <= 0xFFF,
                "Unsigned FP load/store offset \(offset) invalid for scale 8 (max \(0xFFF * 8))"
            )
            let imm12 = UInt32(offset / 8)
            emitWord(baseOp | (imm12 << 10) | (base.encoding << 5) | rt.encoding)
        }

        // MARK: - Loads & Stores: Register Offset

        /// `ldr dst, [base, index{, extend #shift}]` (64-bit or 32-bit register offset).
        mutating func ldr(
            _ dst: ARM64Reg,
            base: ARM64Reg,
            index: ARM64Reg,
            extend: ARM64IndexExtend = .lsl,
            scaled: Bool = false,
            width: ARM64Width = .x64
        ) {
            let baseOp: UInt32 = width == .x64 ? 0xF860_0800 : 0xB860_0800
            emitRegisterLoadStore(
                baseOp: baseOp,
                rt: dst,
                base: base,
                index: index,
                extend: extend,
                scaled: scaled
            )
        }

        /// `str src, [base, index{, extend #shift}]` (64-bit or 32-bit register offset).
        mutating func str(
            _ src: ARM64Reg,
            base: ARM64Reg,
            index: ARM64Reg,
            extend: ARM64IndexExtend = .lsl,
            scaled: Bool = false,
            width: ARM64Width = .x64
        ) {
            let baseOp: UInt32 = width == .x64 ? 0xF820_0800 : 0xB820_0800
            emitRegisterLoadStore(
                baseOp: baseOp,
                rt: src,
                base: base,
                index: index,
                extend: extend,
                scaled: scaled
            )
        }

        /// `ldrb dst, [base, index{, extend}]`
        mutating func ldrb(
            _ dst: ARM64Reg,
            base: ARM64Reg,
            index: ARM64Reg,
            extend: ARM64IndexExtend = .lsl
        ) {
            emitRegisterLoadStore(
                baseOp: 0x3860_0800,
                rt: dst,
                base: base,
                index: index,
                extend: extend,
                scaled: false
            )
        }

        /// `strb src, [base, index{, extend}]`
        mutating func strb(
            _ src: ARM64Reg,
            base: ARM64Reg,
            index: ARM64Reg,
            extend: ARM64IndexExtend = .lsl
        ) {
            emitRegisterLoadStore(
                baseOp: 0x3820_0800,
                rt: src,
                base: base,
                index: index,
                extend: extend,
                scaled: false
            )
        }

        /// `ldrh dst, [base, index{, extend #shift}]`
        mutating func ldrh(
            _ dst: ARM64Reg,
            base: ARM64Reg,
            index: ARM64Reg,
            extend: ARM64IndexExtend = .lsl,
            scaled: Bool = false
        ) {
            emitRegisterLoadStore(
                baseOp: 0x7860_0800,
                rt: dst,
                base: base,
                index: index,
                extend: extend,
                scaled: scaled
            )
        }

        /// `strh src, [base, index{, extend #shift}]`
        mutating func strh(
            _ src: ARM64Reg,
            base: ARM64Reg,
            index: ARM64Reg,
            extend: ARM64IndexExtend = .lsl,
            scaled: Bool = false
        ) {
            emitRegisterLoadStore(
                baseOp: 0x7820_0800,
                rt: src,
                base: base,
                index: index,
                extend: extend,
                scaled: scaled
            )
        }

        /// `ldrsb dst, [base, index{, extend}]`
        mutating func ldrsb(
            _ dst: ARM64Reg,
            base: ARM64Reg,
            index: ARM64Reg,
            extend: ARM64IndexExtend = .lsl,
            width: ARM64Width = .x64
        ) {
            let baseOp: UInt32 = width == .x64 ? 0x38A0_0800 : 0x38E0_0800
            emitRegisterLoadStore(
                baseOp: baseOp,
                rt: dst,
                base: base,
                index: index,
                extend: extend,
                scaled: false
            )
        }

        /// `ldrsh dst, [base, index{, extend #shift}]`
        mutating func ldrsh(
            _ dst: ARM64Reg,
            base: ARM64Reg,
            index: ARM64Reg,
            extend: ARM64IndexExtend = .lsl,
            scaled: Bool = false,
            width: ARM64Width = .x64
        ) {
            let baseOp: UInt32 = width == .x64 ? 0x78A0_0800 : 0x78E0_0800
            emitRegisterLoadStore(
                baseOp: baseOp,
                rt: dst,
                base: base,
                index: index,
                extend: extend,
                scaled: scaled
            )
        }

        /// `ldrsw dst, [base, index{, extend #shift}]`
        mutating func ldrsw(
            _ dst: ARM64Reg,
            base: ARM64Reg,
            index: ARM64Reg,
            extend: ARM64IndexExtend = .lsl,
            scaled: Bool = false
        ) {
            emitRegisterLoadStore(
                baseOp: 0xB8A0_0800,
                rt: dst,
                base: base,
                index: index,
                extend: extend,
                scaled: scaled
            )
        }

        /// `ldr dst, [base, index{, extend #shift}]` (64-bit double register offset).
        mutating func ldr(
            _ dst: ARM64FPReg,
            base: ARM64Reg,
            index: ARM64Reg,
            extend: ARM64IndexExtend = .lsl,
            scaled: Bool = false
        ) {
            requireNotZR(base, "FP load base register")
            requireNotSP(index, "FP load index register")
            let sBit: UInt32 = scaled ? (1 << 12) : 0
            emitWord(
                0xFC60_0800 | (index.encoding << 16) | (extend.rawValue << 13) | sBit | (base.encoding << 5)
                    | dst.encoding
            )
        }

        /// `ldr Sd, [base, index{, extend #shift}]` (32-bit single-precision register offset).
        mutating func ldrSingle(
            _ dst: ARM64FPReg,
            base: ARM64Reg,
            index: ARM64Reg,
            extend: ARM64IndexExtend = .lsl,
            scaled: Bool = false
        ) {
            requireNotZR(base, "FP32 load base register")
            requireNotSP(index, "FP32 load index register")
            let sBit: UInt32 = scaled ? (1 << 12) : 0
            emitWord(
                0xBC60_0800 | (index.encoding << 16) | (extend.rawValue << 13) | sBit | (base.encoding << 5)
                    | dst.encoding
            )
        }

        /// `str Ss, [base, index{, extend #shift}]` (32-bit single-precision register offset).
        mutating func strSingle(
            _ src: ARM64FPReg,
            base: ARM64Reg,
            index: ARM64Reg,
            extend: ARM64IndexExtend = .lsl,
            scaled: Bool = false
        ) {
            requireNotZR(base, "FP32 store base register")
            requireNotSP(index, "FP32 store index register")
            let sBit: UInt32 = scaled ? (1 << 12) : 0
            emitWord(
                0xBC20_0800 | (index.encoding << 16) | (extend.rawValue << 13) | sBit | (base.encoding << 5)
                    | src.encoding
            )
        }

        /// `str src, [base, index{, extend #shift}]` (64-bit double register offset).
        mutating func str(
            _ src: ARM64FPReg,
            base: ARM64Reg,
            index: ARM64Reg,
            extend: ARM64IndexExtend = .lsl,
            scaled: Bool = false
        ) {
            requireNotZR(base, "FP store base register")
            requireNotSP(index, "FP store index register")
            let sBit: UInt32 = scaled ? (1 << 12) : 0
            emitWord(
                0xFC20_0800 | (index.encoding << 16) | (extend.rawValue << 13) | sBit | (base.encoding << 5)
                    | src.encoding
            )
        }

        private mutating func emitRegisterLoadStore(
            baseOp: UInt32,
            rt: ARM64Reg,
            base: ARM64Reg,
            index: ARM64Reg,
            extend: ARM64IndexExtend,
            scaled: Bool
        ) {
            requireNotSP(rt, "register load/store data register")
            requireNotZR(base, "register load/store base register")
            requireNotSP(index, "register load/store index register")
            let sBit: UInt32 = scaled ? (1 << 12) : 0
            emitWord(
                baseOp | (index.encoding << 16) | (extend.rawValue << 13) | sBit | (base.encoding << 5)
                    | rt.encoding
            )
        }

        // MARK: - Loads & Stores: Unscaled Signed 9-Bit Offset (LDUR / STUR)

        /// `ldur dst, [base, #offset]` (signed 9-bit byte offset `-256...255`, 64-bit or 32-bit).
        mutating func ldur(_ dst: ARM64Reg, base: ARM64Reg, offset: Int, width: ARM64Width = .x64) {
            let baseOp: UInt32 = width == .x64 ? 0xF840_0000 : 0xB840_0000
            emitUnscaledLoadStore(baseOp: baseOp, rt: dst, base: base, offset: offset)
        }

        /// `stur src, [base, #offset]` (signed 9-bit byte offset `-256...255`, 64-bit or 32-bit).
        mutating func stur(_ src: ARM64Reg, base: ARM64Reg, offset: Int, width: ARM64Width = .x64) {
            let baseOp: UInt32 = width == .x64 ? 0xF800_0000 : 0xB800_0000
            emitUnscaledLoadStore(baseOp: baseOp, rt: src, base: base, offset: offset)
        }

        /// `ldurb dst, [base, #offset]` (zero-extending byte load, signed 9-bit offset `-256...255`).
        mutating func ldurb(_ dst: ARM64Reg, base: ARM64Reg, offset: Int) {
            emitUnscaledLoadStore(baseOp: 0x3840_0000, rt: dst, base: base, offset: offset)
        }

        /// `sturb src, [base, #offset]` (byte store, signed 9-bit offset `-256...255`).
        mutating func sturb(_ src: ARM64Reg, base: ARM64Reg, offset: Int) {
            emitUnscaledLoadStore(baseOp: 0x3800_0000, rt: src, base: base, offset: offset)
        }

        /// `ldurh dst, [base, #offset]` (zero-extending 16-bit load, signed 9-bit offset `-256...255`).
        mutating func ldurh(_ dst: ARM64Reg, base: ARM64Reg, offset: Int) {
            emitUnscaledLoadStore(baseOp: 0x7840_0000, rt: dst, base: base, offset: offset)
        }

        /// `sturh src, [base, #offset]` (16-bit store, signed 9-bit offset `-256...255`).
        mutating func sturh(_ src: ARM64Reg, base: ARM64Reg, offset: Int) {
            emitUnscaledLoadStore(baseOp: 0x7800_0000, rt: src, base: base, offset: offset)
        }

        /// `ldursb dst, [base, #offset]` (sign-extending byte load, signed 9-bit offset `-256...255`).
        mutating func ldursb(_ dst: ARM64Reg, base: ARM64Reg, offset: Int, width: ARM64Width = .x64) {
            let baseOp: UInt32 = width == .x64 ? 0x3880_0000 : 0x38C0_0000
            emitUnscaledLoadStore(baseOp: baseOp, rt: dst, base: base, offset: offset)
        }

        /// `ldursh dst, [base, #offset]` (sign-extending 16-bit load, signed 9-bit offset `-256...255`).
        mutating func ldursh(_ dst: ARM64Reg, base: ARM64Reg, offset: Int, width: ARM64Width = .x64) {
            let baseOp: UInt32 = width == .x64 ? 0x7880_0000 : 0x78C0_0000
            emitUnscaledLoadStore(baseOp: baseOp, rt: dst, base: base, offset: offset)
        }

        /// `ldursw dst, [base, #offset]` (sign-extending 32-bit load to 64 bits, signed 9-bit offset `-256...255`).
        mutating func ldursw(_ dst: ARM64Reg, base: ARM64Reg, offset: Int) {
            emitUnscaledLoadStore(baseOp: 0xB880_0000, rt: dst, base: base, offset: offset)
        }

        /// `ldur dst, [base, #offset]` (64-bit double, signed 9-bit byte offset `-256...255`).
        mutating func ldur(_ dst: ARM64FPReg, base: ARM64Reg, offset: Int) {
            emitUnscaledFPLoadStore(baseOp: 0xFC40_0000, rt: dst, base: base, offset: offset)
        }

        /// `stur src, [base, #offset]` (64-bit double, signed 9-bit byte offset `-256...255`).
        mutating func stur(_ src: ARM64FPReg, base: ARM64Reg, offset: Int) {
            emitUnscaledFPLoadStore(baseOp: 0xFC00_0000, rt: src, base: base, offset: offset)
        }

        private mutating func emitUnscaledLoadStore(
            baseOp: UInt32,
            rt: ARM64Reg,
            base: ARM64Reg,
            offset: Int
        ) {
            requireNotSP(rt, "ldur/stur data register")
            requireNotZR(base, "ldur/stur base register")
            precondition(
                (-256...255).contains(offset),
                "ldur/stur offset \(offset) out of signed 9-bit range -256...255"
            )
            let imm9 = UInt32(bitPattern: Int32(offset)) & 0x1FF
            emitWord(baseOp | (imm9 << 12) | (base.encoding << 5) | rt.encoding)
        }

        private mutating func emitUnscaledFPLoadStore(
            baseOp: UInt32,
            rt: ARM64FPReg,
            base: ARM64Reg,
            offset: Int
        ) {
            requireNotZR(base, "FP ldur/stur base register")
            precondition(
                (-256...255).contains(offset),
                "FP ldur/stur offset \(offset) out of signed 9-bit range -256...255"
            )
            let imm9 = UInt32(bitPattern: Int32(offset)) & 0x1FF
            emitWord(baseOp | (imm9 << 12) | (base.encoding << 5) | rt.encoding)
        }

        // MARK: - Loads & Stores: Pair (LDP / STP)

        /// `stp first, second, [base, #offset]` (signed offset, pre-index, or post-index; 64-bit or 32-bit).
        mutating func stp(
            _ first: ARM64Reg,
            _ second: ARM64Reg,
            base: ARM64Reg,
            offset: Int = 0,
            mode: ARM64PairMode = .signedOffset,
            width: ARM64Width = .x64
        ) {
            emitPairGPR(
                isLoad: false,
                first: first,
                second: second,
                base: base,
                offset: offset,
                mode: mode,
                width: width
            )
        }

        /// `ldp first, second, [base, #offset]` (signed offset, pre-index, or post-index; 64-bit or 32-bit).
        mutating func ldp(
            _ first: ARM64Reg,
            _ second: ARM64Reg,
            base: ARM64Reg,
            offset: Int = 0,
            mode: ARM64PairMode = .signedOffset,
            width: ARM64Width = .x64
        ) {
            emitPairGPR(
                isLoad: true,
                first: first,
                second: second,
                base: base,
                offset: offset,
                mode: mode,
                width: width
            )
        }

        /// `stp first, second, [base, #offset]` (64-bit double pair).
        mutating func stp(
            _ first: ARM64FPReg,
            _ second: ARM64FPReg,
            base: ARM64Reg,
            offset: Int = 0,
            mode: ARM64PairMode = .signedOffset
        ) {
            emitPairFP(isLoad: false, first: first, second: second, base: base, offset: offset, mode: mode)
        }

        /// `ldp first, second, [base, #offset]` (64-bit double pair).
        mutating func ldp(
            _ first: ARM64FPReg,
            _ second: ARM64FPReg,
            base: ARM64Reg,
            offset: Int = 0,
            mode: ARM64PairMode = .signedOffset
        ) {
            emitPairFP(isLoad: true, first: first, second: second, base: base, offset: offset, mode: mode)
        }

        private mutating func emitPairGPR(
            isLoad: Bool,
            first: ARM64Reg,
            second: ARM64Reg,
            base: ARM64Reg,
            offset: Int,
            mode: ARM64PairMode,
            width: ARM64Width
        ) {
            requireNotSP(first, "ldp/stp first register")
            requireNotSP(second, "ldp/stp second register")
            requireNotZR(base, "ldp/stp base register")
            if isLoad {
                precondition(first != second || first.isZR, "ldp cannot load into the same register twice")
                if mode != .signedOffset && !base.isSP {
                    precondition(
                        first != base && second != base,
                        "ldp writeback target cannot equal base register"
                    )
                }
            }
            let scale = width == .x64 ? 8 : 4
            let imm7 = encodePairImm7(offset: offset, scale: scale)
            let opc: UInt32 = width == .x64 ? 0b10 : 0b00
            let lBit: UInt32 = isLoad ? 1 : 0
            emitWord(
                (opc << 30) | (0b101 << 27) | (mode.rawValue << 23) | (lBit << 22)
                    | (imm7 << 15) | (second.encoding << 10) | (base.encoding << 5) | first.encoding
            )
        }

        private mutating func emitPairFP(
            isLoad: Bool,
            first: ARM64FPReg,
            second: ARM64FPReg,
            base: ARM64Reg,
            offset: Int,
            mode: ARM64PairMode
        ) {
            requireNotZR(base, "FP ldp/stp base register")
            if isLoad {
                precondition(first != second, "FP ldp cannot load into the same register twice")
            }
            let imm7 = encodePairImm7(offset: offset, scale: 8)
            let lBit: UInt32 = isLoad ? 1 : 0
            emitWord(
                (0b01 << 30) | (0b101 << 27) | (1 << 26) | (mode.rawValue << 23) | (lBit << 22)
                    | (imm7 << 15) | (second.encoding << 10) | (base.encoding << 5) | first.encoding
            )
        }

        private func encodePairImm7(offset: Int, scale: Int) -> UInt32 {
            let minOffset = -64 * scale
            let maxOffset = 63 * scale
            precondition(
                offset % scale == 0 && (minOffset...maxOffset).contains(offset),
                "ldp/stp offset \(offset) invalid for scale \(scale) (range \(minOffset)...\(maxOffset))"
            )
            return UInt32(bitPattern: Int32(offset / scale)) & 0x7F
        }

        // MARK: - Branches, Calls & Misc

        /// `b label` (unconditional PC-relative branch, ±128 MiB).
        mutating func b(_ label: Label) {
            emitBranch26(baseOp: 0x1400_0000, label: label)
        }

        /// `bl label` (PC-relative branch with link, ±128 MiB).
        mutating func bl(_ label: Label) {
            emitBranch26(baseOp: 0x9400_0000, label: label)
        }

        /// `b.cond label` (conditional PC-relative branch, ±1 MiB).
        mutating func b(_ cond: ARM64Cond, _ label: Label) {
            emitBranch19(baseWord: 0x5400_0000 | cond.rawValue, label: label)
        }

        /// `b.cond #wordOffset*4` (conditional PC-relative branch by immediate word offset, ±1 MiB).
        mutating func b(_ cond: ARM64Cond, wordOffset: Int) {
            emitWord(patchBranch19(0x5400_0000 | cond.rawValue, wordDelta: wordOffset))
        }

        /// `cbz reg, label` (branch if zero, ±1 MiB).
        mutating func cbz(_ reg: ARM64Reg, _ label: Label, width: ARM64Width = .x64) {
            requireNotSP(reg, "cbz register")
            emitBranch19(baseWord: (width.sfBit << 31) | 0x3400_0000 | reg.encoding, label: label)
        }

        /// `cbz reg, #wordOffset*4` (branch if zero by immediate word offset, ±1 MiB).
        mutating func cbz(_ reg: ARM64Reg, wordOffset: Int, width: ARM64Width = .x64) {
            requireNotSP(reg, "cbz register")
            emitWord(
                patchBranch19((width.sfBit << 31) | 0x3400_0000 | reg.encoding, wordDelta: wordOffset)
            )
        }

        /// `cbnz reg, label` (branch if non-zero, ±1 MiB).
        mutating func cbnz(_ reg: ARM64Reg, _ label: Label, width: ARM64Width = .x64) {
            requireNotSP(reg, "cbnz register")
            emitBranch19(baseWord: (width.sfBit << 31) | 0x3500_0000 | reg.encoding, label: label)
        }

        /// `cbnz reg, #wordOffset*4` (branch if non-zero by immediate word offset, ±1 MiB).
        mutating func cbnz(_ reg: ARM64Reg, wordOffset: Int, width: ARM64Width = .x64) {
            requireNotSP(reg, "cbnz register")
            emitWord(
                patchBranch19((width.sfBit << 31) | 0x3500_0000 | reg.encoding, wordDelta: wordOffset)
            )
        }

        /// `tbz reg, #bit, label` (branch if bit `0...63` is zero, ±32 KiB).
        mutating func tbz(_ reg: ARM64Reg, bit: Int, _ label: Label) {
            emitTestBranch(isNonZero: false, reg: reg, bit: bit, label: label)
        }

        /// `tbnz reg, #bit, label` (branch if bit `0...63` is one, ±32 KiB).
        mutating func tbnz(_ reg: ARM64Reg, bit: Int, _ label: Label) {
            emitTestBranch(isNonZero: true, reg: reg, bit: bit, label: label)
        }

        /// `br reg` (indirect branch to address in `reg`).
        mutating func br(_ reg: ARM64Reg) {
            requireNotSP(reg, "br target")
            emitWord(0xD61F_0000 | (reg.encoding << 5))
        }

        /// `blr reg` (indirect call to address in `reg`).
        mutating func blr(_ reg: ARM64Reg) {
            requireNotSP(reg, "blr target")
            emitWord(0xD63F_0000 | (reg.encoding << 5))
        }

        /// `ret {reg}` (return to address in `reg`, defaulting to `x30` / `lr`).
        mutating func ret(_ reg: ARM64Reg = .lr) {
            requireNotSP(reg, "ret target")
            emitWord(0xD65F_0000 | (reg.encoding << 5))
        }

        /// `nop`
        mutating func nop() {
            emitWord(0xD503_201F)
        }

        /// `brk #imm16` (software breakpoint trap).
        mutating func brk(_ imm16: UInt16 = 0) {
            emitWord(0xD420_0000 | (UInt32(imm16) << 5))
        }

        // MARK: - Label Resolution & Branch Patching

        @inline(__always)
        private func resolveLabel(_ label: Label) -> Int? {
            precondition(
                label.index >= 0 && label.index < labels.count,
                "Label index \(label.index) does not belong to this assembler"
            )
            let resolved = labels[label.index]
            return resolved >= 0 ? Int(resolved) : nil
        }

        private mutating func emitBranch26(baseOp: UInt32, label: Label) {
            if let target = resolveLabel(label) {
                let delta = target - words.count
                emitWord(patchBranch26(baseOp, wordDelta: delta))
            } else {
                let index = words.count
                emitWord(baseOp)
                addFixup(instructionIndex: index, labelIndex: label.index, kind: .branch26)
            }
        }

        private mutating func emitBranch19(baseWord: UInt32, label: Label) {
            if let target = resolveLabel(label) {
                let delta = target - words.count
                emitWord(patchBranch19(baseWord, wordDelta: delta))
            } else {
                let index = words.count
                emitWord(baseWord)
                addFixup(instructionIndex: index, labelIndex: label.index, kind: .branch19)
            }
        }

        private mutating func emitTestBranch(isNonZero: Bool, reg: ARM64Reg, bit: Int, label: Label) {
            requireNotSP(reg, isNonZero ? "tbnz register" : "tbz register")
            precondition((0...63).contains(bit), "tbz/tbnz bit index \(bit) out of range 0...63")
            let b5 = UInt32((bit >> 5) & 1)
            let b40 = UInt32(bit & 0x1F)
            let baseOp: UInt32 = isNonZero ? 0x3700_0000 : 0x3600_0000
            let baseWord = (b5 << 31) | baseOp | (b40 << 19) | reg.encoding
            if let target = resolveLabel(label) {
                let delta = target - words.count
                emitWord(patchBranch14(baseWord, wordDelta: delta))
            } else {
                let index = words.count
                emitWord(baseWord)
                addFixup(instructionIndex: index, labelIndex: label.index, kind: .branch14)
            }
        }

        private mutating func patch(_ fixup: Fixup, targetIndex: Int) {
            let instIndex = Int(fixup.instructionIndex)
            let wordDelta = targetIndex - instIndex
            let existing = words[instIndex]
            switch fixup.kind {
            case .branch26:
                words[instIndex] = patchBranch26(existing, wordDelta: wordDelta)
            case .branch19:
                words[instIndex] = patchBranch19(existing, wordDelta: wordDelta)
            case .branch14:
                words[instIndex] = patchBranch14(existing, wordDelta: wordDelta)
            case .adr21:
                let byteDelta = wordDelta * MemoryLayout<UInt32>.stride
                let dst = ARM64Reg(rawValue: UInt8(existing & 0x1F))
                words[instIndex] = encodeAdr(dst: dst, byteOffset: byteDelta)
            }
        }

        private func patchBranch26(_ word: UInt32, wordDelta: Int) -> UInt32 {
            let minDelta = -(1 << 25)
            let maxDelta = (1 << 25) - 1
            precondition(
                (minDelta...maxDelta).contains(wordDelta),
                "Branch target offset \(wordDelta) words out of ±128 MiB range"
            )
            let imm26 = UInt32(bitPattern: Int32(wordDelta)) & 0x03FF_FFFF
            return (word & 0xFC00_0000) | imm26
        }

        private func patchBranch19(_ word: UInt32, wordDelta: Int) -> UInt32 {
            let minDelta = -(1 << 18)
            let maxDelta = (1 << 18) - 1
            precondition(
                (minDelta...maxDelta).contains(wordDelta),
                "Conditional branch target offset \(wordDelta) words out of ±1 MiB range"
            )
            let imm19 = UInt32(bitPattern: Int32(wordDelta)) & 0x7_FFFF
            return (word & 0xFF00_001F) | (imm19 << 5)
        }

        private func patchBranch14(_ word: UInt32, wordDelta: Int) -> UInt32 {
            let minDelta = -(1 << 13)
            let maxDelta = (1 << 13) - 1
            precondition(
                (minDelta...maxDelta).contains(wordDelta),
                "Test-and-branch target offset \(wordDelta) words out of ±32 KiB range"
            )
            let imm14 = UInt32(bitPattern: Int32(wordDelta)) & 0x3FFF
            return (word & 0xFFF8_001F) | (imm14 << 5)
        }
    }

#endif
