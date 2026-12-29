import Testing

@testable import JavaScript

#if arch(arm64)

    @Suite("ARM64 assembler and JIT code pool")
    struct ARM64JITTests {

        // MARK: - Encoding Assertions

        @Test("Moves, wide immediates, and PC-relative adr produce exact A64 encodings")
        func encodingMovesAndImmediates() {
            var asm = ARM64Assembler()
            asm.mov(.x0, .x1)  // orr x0, xzr, x1
            asm.mov(.fp, .sp)  // add x29, sp, #0
            asm.mov(.sp, .fp)  // add sp, x29, #0
            asm.mov(.x2, .x3, width: .w32)  // orr w2, wzr, w3
            asm.movz(.x4, 0x1234, shift: 16)
            asm.movk(.x4, 0x5678, shift: 32)
            asm.movn(.x5, 0x0001, shift: 0)
            asm.adr(.x6, byteOffset: 16)
            asm.adr(.x7, byteOffset: -12)

            #expect(
                asm.finish() == [
                    0xAA01_03E0,
                    0x9100_03FD,
                    0x9100_03BF,
                    0x2A03_03E2,
                    0xD2A2_4684,
                    0xF2CA_CF04,
                    0x9280_0025,
                    0x1000_0086,
                    0x10FF_FFA7,
                ]
            )
        }

        @Test("movImmediate chooses minimal 1-to-4 instruction sequences")
        func encodingMovImmediateMinimality() {
            func count(_ value: UInt64) -> [UInt32] {
                var asm = ARM64Assembler()
                asm.movImmediate(.x0, value)
                return asm.finish()
            }

            // 1 instruction: zero, all-ones, single non-zero chunk, single non-FFFF chunk
            #expect(count(0) == [0xD280_0000])
            #expect(count(~0) == [0x9280_0000])
            #expect(count(UInt64(bitPattern: -2)) == [0x9280_0020])
            #expect(count(0x1234_0000_0000_0000).count == 1)
            #expect(count(0xFFFF_1234_FFFF_FFFF).count == 1)

            // 2 instructions: 2 chunks differ from 0x0000 or 0xFFFF
            #expect(count(0x0000_0000_1234_5678).count == 2)
            #expect(count(0xFFFF_1234_FFFF_5678).count == 2)

            // 3 instructions: 3 chunks differ
            #expect(count(0x0000_1234_5678_9ABC).count == 3)
            #expect(count(0xFFFF_1234_5678_9ABC).count == 3)

            // 4 instructions: all 4 chunks arbitrary
            #expect(count(0x1234_5678_9ABC_DEF0).count == 4)
        }

        @Test("Integer ALU, shifts, extensions, and conditional select encode bit-exact words")
        func encodingIntegerALU() {
            var asm = ARM64Assembler()
            asm.add(.x0, .x1, imm12: 42)
            asm.add(.x0, .x1, imm12: 3, shift12: true)
            asm.sub(.sp, .sp, imm12: 32)
            asm.adds(.x2, .x3, .x4, shift: .lsl, amount: 2)
            asm.subs(.x5, .x6, .x7, width: .w32)
            asm.cmp(.x8, imm12: 10)
            asm.cmn(.x9, .x10)
            asm.mul(.x0, .x1, .x2)
            asm.msub(.x0, .x1, .x2, .x3)
            asm.sdiv(.x4, .x5, .x6)
            asm.udiv(.x7, .x8, .x9, width: .w32)
            asm.and(.x0, .x1, .x2)
            asm.orr(.x0, .x1, .x2)
            asm.eor(.x0, .x1, .x2)
            asm.bic(.x0, .x1, .x2)
            asm.mvn(.x0, .x1)
            asm.neg(.x0, .x1)
            asm.tst(.x0, .x1)
            asm.tst(.x0, bitmask: 0xE0)
            asm.lsl(.x0, .x1, .x2)
            asm.lsr(.x0, .x1, .x2)
            asm.asr(.x0, .x1, .x2)
            asm.lsl(.x0, .x1, shift: 4)
            asm.lsr(.x0, .x1, shift: 4)
            asm.asr(.x0, .x1, shift: 4)
            asm.sxtb(.x0, .x1)
            asm.sxth(.x0, .x1)
            asm.sxtw(.x0, .x1)
            asm.uxtb(.x0, .x1)
            asm.uxth(.x0, .x1)
            asm.csel(.x0, .x1, .x2, .gt)
            asm.cset(.x0, .eq)

            #expect(
                asm.finish() == [
                    0x9100_A820,  // add x0, x1, #42
                    0x9140_0C20,  // add x0, x1, #3, lsl #12
                    0xD100_83FF,  // sub sp, sp, #32
                    0xAB04_0862,  // adds x2, x3, x4, lsl #2
                    0x6B07_00C5,  // subs w5, w6, w7
                    0xF100_291F,  // cmp x8, #10
                    0xAB0A_013F,  // cmn x9, x10
                    0x9B02_7C20,  // mul x0, x1, x2
                    0x9B02_8C20,  // msub x0, x1, x2, x3
                    0x9AC6_0CA4,  // sdiv x4, x5, x6
                    0x1AC9_0907,  // udiv w7, w8, w9
                    0x8A02_0020,  // and x0, x1, x2
                    0xAA02_0020,  // orr x0, x1, x2
                    0xCA02_0020,  // eor x0, x1, x2
                    0x8A22_0020,  // bic x0, x1, x2
                    0xAA21_03E0,  // mvn x0, x1
                    0xCB01_03E0,  // neg x0, x1
                    0xEA01_001F,  // tst x0, x1
                    0xF27B_081F,  // tst x0, #0xe0
                    0x9AC2_2020,  // lsl x0, x1, x2
                    0x9AC2_2420,  // lsr x0, x1, x2
                    0x9AC2_2820,  // asr x0, x1, x2
                    0xD37C_EC20,  // lsl x0, x1, #4
                    0xD344_FC20,  // lsr x0, x1, #4
                    0x9344_FC20,  // asr x0, x1, #4
                    0x9340_1C20,  // sxtb x0, w1
                    0x9340_3C20,  // sxth x0, w1
                    0x9340_7C20,  // sxtw x0, w1
                    0x5300_1C20,  // uxtb w0, w1
                    0x5300_3C20,  // uxth w0, w1
                    0x9A82_C020,  // csel x0, x1, x2, gt
                    0x9A9F_17E0,  // cset x0, eq
                ]
            )
        }

        @Test("Floating-point double instructions encode bit-exact words")
        func encodingDoubleFP() {
            var asm = ARM64Assembler()
            asm.fmov(.d0, .d1)
            asm.fmov(.d2, .x3)
            asm.fmov(.x4, .d5)
            asm.fadd(.d0, .d1, .d2)
            asm.fsub(.d0, .d1, .d2)
            asm.fmul(.d0, .d1, .d2)
            asm.fdiv(.d0, .d1, .d2)
            asm.fabs(.d0, .d1)
            asm.fneg(.d0, .d1)
            asm.fsqrt(.d0, .d1)
            asm.frintz(.d0, .d1)
            asm.fcmp(.d0, .d1)
            asm.fcmpZero(.d2)
            asm.scvtf(.d0, .x1, width: .w32)
            asm.scvtf(.d0, .x1, width: .x64)
            asm.fcvtzs(.x0, .d1, width: .w32)
            asm.fcvtzs(.x0, .d1, width: .x64)
            asm.fcvtzu(.x0, .d1, width: .w32)
            asm.fcvtzu(.x0, .d1, width: .x64)

            #expect(
                asm.finish() == [
                    0x1E60_4020,  // fmov d0, d1
                    0x9E67_0062,  // fmov d2, x3
                    0x9E66_00A4,  // fmov x4, d5
                    0x1E62_2820,  // fadd d0, d1, d2
                    0x1E62_3820,  // fsub d0, d1, d2
                    0x1E62_0820,  // fmul d0, d1, d2
                    0x1E62_1820,  // fdiv d0, d1, d2
                    0x1E60_C020,  // fabs d0, d1
                    0x1E61_4020,  // fneg d0, d1
                    0x1E61_C020,  // fsqrt d0, d1
                    0x1E65_C020,  // frintz d0, d1
                    0x1E61_2000,  // fcmp d0, d1
                    0x1E60_2048,  // fcmp d2, #0.0
                    0x1E62_0020,  // scvtf d0, w1
                    0x9E62_0020,  // scvtf d0, x1
                    0x1E78_0020,  // fcvtzs w0, d1
                    0x9E78_0020,  // fcvtzs x0, d1
                    0x1E79_0020,  // fcvtzu w0, d1
                    0x9E79_0020,  // fcvtzu x0, d1
                ]
            )
        }

        @Test("Loads, stores, unscaled negative offsets, pairs, and branches encode bit-exact words")
        func encodingLoadsStoresAndBranches() {
            var asm = ARM64Assembler()
            asm.stp(.fp, .lr, base: .sp, offset: -16, mode: .preIndex)
            asm.ldr(.x0, base: .x1, offset: 24)
            asm.str(.x0, base: .x1, offset: 8, width: .w32)
            asm.ldrb(.x2, base: .x1, offset: 14)
            asm.strb(.x2, base: .x1, offset: 14)
            asm.ldrh(.x3, base: .x1, offset: 12)
            asm.strh(.x3, base: .x1, offset: 12)
            asm.ldrsb(.x4, base: .x1, offset: 1)
            asm.ldrsh(.x5, base: .x1, offset: 2)
            asm.ldrsw(.x6, base: .x1, offset: 4)
            asm.ldr(.x7, base: .x1, index: .x2, scaled: true)
            asm.ldur(.x8, base: .x19, offset: -32)
            asm.stur(.x8, base: .x19, offset: -16)
            asm.ldur(.d0, base: .x19, offset: -16)
            asm.stur(.d0, base: .x19, offset: -32)
            asm.ldr(.d1, base: .x1, offset: 16)
            asm.str(.d1, base: .x1, offset: 24)
            asm.ldp(.fp, .lr, base: .sp, offset: 16, mode: .postIndex)
            asm.nop()
            asm.brk(1)
            asm.ret()

            #expect(
                asm.finish() == [
                    0xA9BF_7BFD,  // stp x29, x30, [sp, #-16]!
                    0xF940_0C20,  // ldr x0, [x1, #24]
                    0xB900_0820,  // str w0, [x1, #8]
                    0x3940_3822,  // ldrb w2, [x1, #14]
                    0x3900_3822,  // strb w2, [x1, #14]
                    0x7940_1823,  // ldrh w3, [x1, #12]
                    0x7900_1823,  // strh w3, [x1, #12]
                    0x3980_0424,  // ldrsb x4, [x1, #1]
                    0x7980_0425,  // ldrsh x5, [x1, #2]
                    0xB980_0426,  // ldrsw x6, [x1, #4]
                    0xF862_7827,  // ldr x7, [x1, x2, lsl #3]
                    0xF85E_0268,  // ldur x8, [x19, #-32]
                    0xF81F_0268,  // stur x8, [x19, #-16]
                    0xFC5F_0260,  // ldur d0, [x19, #-16]
                    0xFC1E_0260,  // stur d0, [x19, #-32]
                    0xFD40_0821,  // ldr d1, [x1, #16]
                    0xFD00_0C21,  // str d1, [x1, #24]
                    0xA8C1_7BFD,  // ldp x29, x30, [sp], #16
                    0xD503_201F,  // nop
                    0xD420_0020,  // brk #1
                    0xD65F_03C0,  // ret
                ]
            )
        }

        @Test("Forward and backward labels patch b, b.cond, cbz, cbnz, tbz, tbnz, bl, and adr")
        func encodingLabelsAndBranches() {
            var asm = ARM64Assembler()
            let start = asm.makeLabel()
            let end = asm.makeLabel()

            asm.bind(start)  // index 0
            asm.b(.eq, end)  // index 0 -> +7 words
            asm.cbz(.x0, end)  // index 1 -> +6 words
            asm.cbnz(.x1, start)  // index 2 -> -2 words
            asm.tbz(.x2, bit: 5, end)  // index 3 -> +4 words
            asm.tbnz(.x3, bit: 63, start)  // index 4 -> -4 words
            asm.bl(end)  // index 5 -> +2 words
            asm.b(start)  // index 6 -> -6 words
            asm.bind(end)  // index 7
            asm.ret()

            #expect(
                asm.finish() == [
                    0x5400_00E0,  // b.eq +28
                    0xB400_00C0,  // cbz x0, +24
                    0xB5FF_FFC1,  // cbnz x1, -8
                    0x3628_0082,  // tbz w2, #5, +16
                    0xB7FF_FF83,  // tbnz x3, #63, -16
                    0x9400_0002,  // bl +8
                    0x17FF_FFFA,  // b -24
                    0xD65F_03C0,  // ret
                ]
            )
        }

        // MARK: - Live Native Execution Tests

        #if os(macOS)

            @Test("JIT pool executes integer arithmetic, shifts, bitwise, extensions, and csel/cset")
            func liveIntegerALU() throws {
                try #require(JSJITCodePool.isSupported)
                let pool = JSJITCodePool()

                // fn(a: Int64, b: Int64, shift: Int64) -> Int64
                // Computes:
                //   t0 = (a * b) - (a + 17)
                //   t1 = sdiv(t0, 3)
                //   t2 = msub(minuend: t0, lhs: t1, rhs: 3)  // t0 % 3
                //   t3 = ((a & b) | (a ^ b)) & ~0xF          // bic with 0xF
                //   t4 = (t3 << shift) >> 2 (arith)
                //   return (a > b ? t1 + t2 : t4) + sxtb(b) + uxtb(b)
                var asm = ARM64Assembler()
                asm.mul(.x9, .x0, .x1)  // x9 = a * b
                asm.add(.x10, .x0, imm12: 17)  // x10 = a + 17
                asm.sub(.x9, .x9, .x10)  // x9 = t0
                asm.movz(.x11, 3)
                asm.sdiv(.x12, .x9, .x11)  // x12 = t1 = t0 / 3
                asm.msub(.x13, .x12, .x11, .x9)  // x13 = t2 = t0 - t1 * 3
                asm.add(.x12, .x12, .x13)  // x12 = t1 + t2

                asm.and(.x14, .x0, .x1)
                asm.eor(.x15, .x0, .x1)
                asm.orr(.x14, .x14, .x15)
                asm.movz(.x15, 0xF)
                asm.bic(.x14, .x14, .x15)  // x14 = t3
                asm.lsl(.x14, .x14, .x2)  // x14 = t3 << shift
                asm.asr(.x14, .x14, shift: 2)  // x14 = t4

                asm.cmp(.x0, .x1)
                asm.csel(.x9, .x12, .x14, .gt)  // x9 = (a > b) ? (t1 + t2) : t4
                asm.sxtb(.x10, .x1)
                asm.uxtb(.x11, .x1)
                asm.add(.x0, .x9, .x10)
                asm.add(.x0, .x0, .x11)
                asm.ret()

                let entry = try #require(pool.emit(asm.finish()))
                typealias Fn = @convention(c) (Int64, Int64, Int64) -> Int64
                let fn = unsafeBitCast(entry, to: Fn.self)

                func reference(_ a: Int64, _ b: Int64, _ shift: Int64) -> Int64 {
                    let t0 = (a &* b) &- (a &+ 17)
                    let t1 = t0 / 3
                    let t2 = t0 &- t1 &* 3
                    let t3 = ((a & b) | (a ^ b)) & ~0xF
                    let t4 = (t3 &<< shift) &>> 2
                    let chosen = a > b ? (t1 &+ t2) : t4
                    return chosen &+ Int64(Int8(truncatingIfNeeded: b)) &+ Int64(UInt8(truncatingIfNeeded: b))
                }

                for (a, b, s) in [
                    (Int64(100), Int64(-5), Int64(3)), (-20, 42, 4), (0, 200, 1), (999, 999, 5),
                ] {
                    #expect(fn(a, b, s) == reference(a, b, s))
                }

                // Also test 32-bit udiv, sxtw, sxth, uxth, mvn, neg, tst, cset.
                var asm32 = ARM64Assembler()
                // fn32(a: UInt32, b: UInt32) -> Int64:
                // q = udiv32(a, b); return sxtw(q) + sxth(a) + uxth(b) + (tst(a, 1) != 0 ? 1 : 0)
                asm32.udiv(.x9, .x0, .x1, width: .w32)
                asm32.sxtw(.x9, .x9)
                asm32.sxth(.x10, .x0)
                asm32.uxth(.x11, .x1)
                asm32.tst(.x0, bitmask: 1)
                asm32.cset(.x12, .ne)
                asm32.add(.x0, .x9, .x10)
                asm32.add(.x0, .x0, .x11)
                asm32.add(.x0, .x0, .x12)
                asm32.ret()

                let entry32 = try #require(pool.emit(asm32.finish()))
                typealias Fn32 = @convention(c) (UInt32, UInt32) -> Int64
                let fn32 = unsafeBitCast(entry32, to: Fn32.self)
                #expect(fn32(0x8000_0001, 2) == Int64(Int32(bitPattern: 0x4000_0000)) + 1 + 2 + 1)
                #expect(fn32(0x0000_FFFE, 3) == Int64(0xFFFE / 3) + (-2) + 3 + 0)
            }

            @Test("JIT pool executes IEEE-754 double math and signed/unsigned int conversions")
            func liveDoubleMathAndConversions() throws {
                try #require(JSJITCodePool.isSupported)
                let pool = JSJITCodePool()

                // fn(a: Double, b: Double, n: Int64) -> Double
                // Computes: sqrt(fabs((a + b) * (a - b) / scvtf(n))) + frintz(fneg(a))
                var asm = ARM64Assembler()
                asm.fadd(.d2, .d0, .d1)  // a + b
                asm.fsub(.d3, .d0, .d1)  // a - b
                asm.fmul(.d2, .d2, .d3)  // (a + b) * (a - b)
                asm.scvtf(.d4, .x0, width: .x64)  // double(n)
                asm.fdiv(.d2, .d2, .d4)
                asm.fabs(.d2, .d2)
                asm.fsqrt(.d2, .d2)
                asm.fneg(.d5, .d0)
                asm.frintz(.d5, .d5)
                asm.fadd(.d0, .d2, .d5)
                asm.ret()

                let mathEntry = try #require(pool.emit(asm.finish()))
                typealias MathFn = @convention(c) (Double, Double, Int64) -> Double
                let mathFn = unsafeBitCast(mathEntry, to: MathFn.self)

                #expect(
                    mathFn(5.75, 3.25, 2) == (((5.75 + 3.25) * (5.75 - 3.25)) / 2.0).magnitude.squareRoot()
                        + (-5.0)
                )
                #expect(
                    mathFn(-4.9, 1.1, -3) == (((-4.9 + 1.1) * (-4.9 - 1.1)) / -3.0).magnitude.squareRoot()
                        + 4.0
                )

                // Test fmov (GPR<->FPR), fcmp, fcmpZero, fcvtzs (32 & 64), fcvtzu (32), scvtf (32).
                // classify(x: Double) -> Int64:
                //   if NaN (vs) -> -999
                //   if x < 0.0 -> fcvtzs64(x)
                //   else -> fcvtzu32(x) + (bitPattern >> 52)
                var conv = ARM64Assembler()
                let isNaN = conv.makeLabel()
                let isNeg = conv.makeLabel()
                conv.fcmpZero(.d0)
                conv.b(.vs, isNaN)
                conv.b(.lt, isNeg)
                conv.fcvtzu(.x9, .d0, width: .w32)
                conv.fmov(.x10, .d0)
                conv.lsr(.x10, .x10, shift: 52)
                conv.add(.x0, .x9, .x10)
                conv.ret()
                conv.bind(isNeg)
                conv.fcvtzs(.x0, .d0, width: .x64)
                conv.ret()
                conv.bind(isNaN)
                conv.movImmediate(.x0, Int64(-999))
                conv.ret()

                let convEntry = try #require(pool.emit(conv.finish()))
                typealias ConvFn = @convention(c) (Double) -> Int64
                let convFn = unsafeBitCast(convEntry, to: ConvFn.self)

                #expect(convFn(.nan) == -999)
                #expect(convFn(-42.9) == -42)
                let posVal = 12.75
                #expect(convFn(posVal) == 12 + Int64(posVal.bitPattern >> 52))
            }

            @Test(
                "Negative-offset ldur/stur read and write JSValueWords at functionRegister (-2) and thisRegister (-1)"
            )
            func liveNegativeOffsetJSValueWords() throws {
                try #require(JSJITCodePool.isSupported)
                let pool = JSJITCodePool()

                #expect(MemoryLayout<JSValueWords>.stride == 16)
                let tagOffset = try #require(MemoryLayout<JSValueWords>.offset(of: \.tag))
                #expect(tagOffset == 14)

                // Registers layout: [slot -2 (function), slot -1 (this), slot 0 (r0), slot 1 (r1)]
                // Base pointer passed in x0 points to slot 0!
                // JIT code:
                //   reads double payload at register -2 (offset -32) and register -1 (offset -16),
                //   adds them, stores the sum into slot 0 (offset 0) with numberTag (offset 14),
                //   writes tag from register -2 (offset -32 + 14 = -18) into slot -1's tag (offset -16 + 14 = -2),
                //   returns the tag read from register -1 before overwrite.
                var asm = ARM64Assembler()
                asm.ldurb(.x9, base: .x0, offset: -16 + tagOffset)  // old tag of register -1
                asm.ldur(.d0, base: .x0, offset: -32)  // payload of register -2
                asm.ldur(.d1, base: .x0, offset: -16)  // payload of register -1
                asm.fadd(.d2, .d0, .d1)
                asm.str(.d2, base: .x0, offset: 0)  // store sum to slot 0 payload
                asm.movz(.x10, UInt16(JSValueWords.numberTag))
                asm.strb(.x10, base: .x0, offset: tagOffset)  // store numberTag to slot 0 tag
                asm.ldurb(.x11, base: .x0, offset: -32 + tagOffset)  // tag of register -2
                asm.sturb(.x11, base: .x0, offset: -16 + tagOffset)  // copy to register -1 tag
                asm.mov(.x0, .x9)
                asm.ret()

                let entry = try #require(pool.emit(asm.finish()))
                typealias RegFn = @convention(c) (UnsafeMutableRawPointer) -> UInt64
                let fn = unsafeBitCast(entry, to: RegFn.self)

                var storage = [
                    JSValueWords(payload: 12.5, upper: 0, high: 0, tag: JSValueWords.objectTag),  // reg -2
                    JSValueWords(payload: 29.75, upper: 0, high: 0, tag: JSValueWords.numberTag),  // reg -1
                    JSValueWords(payload: 0, upper: 0, high: 0, tag: JSValueWords.undefinedTag),  // reg 0
                ]

                let returnedOldTag = storage.withUnsafeMutableBufferPointer { buffer in
                    fn(UnsafeMutableRawPointer(buffer.baseAddress! + 2))
                }
                #expect(returnedOldTag == UInt64(JSValueWords.numberTag))
                #expect(storage[2].payload == 42.25)
                #expect(storage[2].tag == JSValueWords.numberTag)
                #expect(storage[1].tag == JSValueWords.objectTag)
            }

            @Test("Forward/backward branches, loops, internal bl, and adr execute correctly")
            func liveBranchesAndLoops() throws {
                try #require(JSJITCodePool.isSupported)
                let pool = JSJITCodePool()

                // sumOddSquares(n: Int64) -> Int64
                // Loops i from n down to 1: skips even i via tbz(i, bit: 0), calls internal `square` via bl,
                // accumulates sum. Also exercises cbz, cbnz, b.cond, b, and stp/ldp frame save/restore.
                var asm = ARM64Assembler()
                let loop = asm.makeLabel()
                let next = asm.makeLabel()
                let done = asm.makeLabel()
                let square = asm.makeLabel()

                // Prologue: save fp/lr and callee-saved x19/x20
                asm.stp(.fp, .lr, base: .sp, offset: -32, mode: .preIndex)
                asm.stp(.x19, .x20, base: .sp, offset: 16)
                asm.mov(.fp, .sp)

                asm.mov(.x19, .x0)  // x19 = i
                asm.movz(.x20, 0)  // x20 = sum
                asm.cbz(.x19, done)
                asm.cmp(.x19, imm12: 0)
                asm.b(.lt, done)

                asm.bind(loop)
                asm.tbz(.x19, bit: 0, next)  // skip even numbers
                asm.mov(.x0, .x19)
                asm.bl(square)
                asm.add(.x20, .x20, .x0)

                asm.bind(next)
                asm.sub(.x19, .x19, imm12: 1)
                asm.cbnz(.x19, loop)

                asm.bind(done)
                asm.mov(.x0, .x20)
                asm.ldp(.x19, .x20, base: .sp, offset: 16)
                asm.ldp(.fp, .lr, base: .sp, offset: 32, mode: .postIndex)
                asm.ret()

                // Internal helper: square(x0) -> x0
                asm.bind(square)
                asm.mul(.x0, .x0, .x0)
                asm.ret()

                let entry = try #require(pool.emit(asm.finish()))
                typealias LoopFn = @convention(c) (Int64) -> Int64
                let fn = unsafeBitCast(entry, to: LoopFn.self)

                #expect(fn(0) == 0)
                #expect(fn(-5) == 0)
                #expect(fn(1) == 1)
                #expect(fn(6) == 1 + 9 + 25)
                #expect(fn(10) == 1 + 9 + 25 + 49 + 81)

                // Verify adr + br indirect jump
                var adrAsm = ARM64Assembler()
                let target = adrAsm.makeLabel()
                adrAsm.adr(.x9, target)
                adrAsm.br(.x9)
                adrAsm.movz(.x0, 999)  // skipped
                adrAsm.ret()
                adrAsm.bind(target)
                adrAsm.movz(.x0, 77)
                adrAsm.ret()

                let adrEntry = try #require(pool.emit(adrAsm.finish()))
                typealias AdrFn = @convention(c) () -> Int64
                #expect(unsafeBitCast(adrEntry, to: AdrFn.self)() == 77)
            }

            @Test(
                "JIT code calls back into a @convention(c) Swift helper and preserves callee-saved registers"
            )
            func liveCallbackToSwiftHelper() throws {
                try #require(JSJITCodePool.isSupported)
                let pool = JSJITCodePool()

                let helper: @convention(c) (Int64, Int64, Double) -> Int64 = { a, b, scale in
                    Int64(Double(a * 3 + b) * scale)
                }
                let helperAddress = unsafeBitCast(helper, to: UnsafeRawPointer.self)

                // jitFn(a: Int64, b: Int64, scale: Double) -> Int64
                // Saves x19, d8 across the C call; calls helper(a, b, scale); returns helperResult + a + Int64(scale).
                var asm = ARM64Assembler()
                asm.stp(.fp, .lr, base: .sp, offset: -48, mode: .preIndex)
                asm.stp(.x19, .x20, base: .sp, offset: 16)
                asm.stp(.d8, .d9, base: .sp, offset: 32)
                asm.mov(.fp, .sp)

                asm.mov(.x19, .x0)  // preserve a
                asm.fmov(.d8, .d0)  // preserve scale
                asm.movImmediate(.x16, helperAddress)
                asm.blr(.x16)  // x0 = helper(a, b, scale)

                asm.fcvtzs(.x20, .d8, width: .x64)
                asm.add(.x0, .x0, .x19)
                asm.add(.x0, .x0, .x20)

                asm.ldp(.d8, .d9, base: .sp, offset: 32)
                asm.ldp(.x19, .x20, base: .sp, offset: 16)
                asm.ldp(.fp, .lr, base: .sp, offset: 48, mode: .postIndex)
                asm.ret()

                let entry = try #require(pool.emit(asm.finish()))
                typealias CallbackFn = @convention(c) (Int64, Int64, Double) -> Int64
                let fn = unsafeBitCast(entry, to: CallbackFn.self)

                // helper(10, 5, 2.5) = Int64(35 * 2.5) = 87; + 10 + 2 = 99
                #expect(fn(10, 5, 2.5) == 99)
                // helper(-4, 7, 4.0) = Int64(-5 * 4.0) = -20; + (-4) + 4 = -20
                #expect(fn(-4, 7, 4.0) == -20)
            }

            @Test(
                "JSJITCodePool grows cleanly across multiple slabs (> 256 KiB) and tears down without leaks"
            )
            func multiSlabGrowthAndTeardown() throws {
                try #require(JSJITCodePool.isSupported)

                // Scope pool so deinit exercises munmap on every allocated slab before the test finishes.
                do {
                    let pool = JSJITCodePool()  // default 256 KiB slab
                    #expect(pool.emit([]) == nil)

                    // Emit enough 4 KiB functions (~320 KiB total) to force allocation of at least 2 slabs.
                    let nopCount = 1020  // 1020 + 2 instructions = 4088 bytes (~4 KiB) per emission
                    let emissionCount = 80  // ~327 KiB > 256 KiB default slab
                    var entries: [(UnsafeRawPointer, UInt16)] = []
                    entries.reserveCapacity(emissionCount)

                    for i in 0..<emissionCount {
                        var asm = ARM64Assembler(capacity: nopCount + 2)
                        for _ in 0..<nopCount {
                            asm.nop()
                        }
                        let expected = UInt16(1000 + i)
                        asm.movz(.x0, expected)
                        asm.ret()
                        let ptr = try #require(pool.emit(asm.finish()))
                        #expect(UInt(bitPattern: ptr) % 16 == 0)
                        entries.append((ptr, expected))
                    }

                    #expect(pool.slabCount >= 2)
                    #expect(pool.allocatedBytes > JSJITCodePool.defaultSlabSize)

                    // Also test a single oversized emission larger than the default 256 KiB slab.
                    let hugeNops = (JSJITCodePool.defaultSlabSize / 4) + 64
                    var hugeAsm = ARM64Assembler(capacity: hugeNops + 2)
                    for _ in 0..<hugeNops {
                        hugeAsm.nop()
                    }
                    hugeAsm.movz(.x0, 0xBEEF)
                    hugeAsm.ret()
                    let hugeEntry = try #require(pool.emit(hugeAsm.finish()))
                    #expect(pool.slabCount >= 3)

                    typealias ConstFn = @convention(c) () -> UInt64
                    for (ptr, expected) in entries {
                        #expect(unsafeBitCast(ptr, to: ConstFn.self)() == UInt64(expected))
                    }
                    #expect(unsafeBitCast(hugeEntry, to: ConstFn.self)() == 0xBEEF)
                }
            }

            @Test("Register-offset loads/stores and logical bitmask immediates execute accurately")
            func liveRegisterOffsetMemoryAndBitmaskImmediates() throws {
                try #require(JSJITCodePool.isSupported)
                let pool = JSJITCodePool()

                // Verify non-representable bitmasks return nil cleanly.
                #expect(ARM64Assembler.encodeLogicalImmediate(0) == nil)
                #expect(ARM64Assembler.encodeLogicalImmediate(~0) == nil)
                #expect(ARM64Assembler.encodeLogicalImmediate(0b1010_0011) == nil)

                // fn(base: UnsafeMutableRawPointer, index: Int64) -> Int64
                // Loads signed byte/halfword/word/doubleword via register offset & combines with bitmask ops.
                var asm = ARM64Assembler()
                asm.ldrsb(.x9, base: .x0, index: .x1)  // base[index] as Int8 -> Int64
                asm.ldrsh(.x10, base: .x0, index: .x1, scaled: true)  // Int16 at base + index*2
                asm.ldrsw(.x11, base: .x0, index: .x1, scaled: true)  // Int32 at base + index*4
                asm.ldr(.x12, base: .x0, index: .x1, scaled: true)  // Int64 at base + index*8
                asm.and(.x12, .x12, bitmask: 0x0F0F_0F0F_0F0F_0F0F)  // 8-bit repeating element
                asm.orr(.x12, .x12, bitmask: 0x8000_0000_0000_0001)  // wrapped 64-bit element
                asm.eor(.x12, .x12, bitmask: 0x5555_5555_5555_5555)  // 2-bit repeating element
                asm.add(.x0, .x9, .x10)
                asm.add(.x0, .x0, .x11)
                asm.add(.x0, .x0, .x12)
                asm.ret()

                let entry = try #require(pool.emit(asm.finish()))
                typealias MemFn = @convention(c) (UnsafeMutableRawPointer, Int64) -> Int64
                let fn = unsafeBitCast(entry, to: MemFn.self)

                var words: [UInt64] = [0x0000_0000_0000_0000, 0xFEDC_BA98_7654_3210]
                let result = words.withUnsafeMutableBytes { raw in
                    let base = raw.baseAddress!
                    // Fill bytes at index 1 (byte), index 1*2=2 (Int16), index 1*4=4 (Int32)
                    raw.storeBytes(of: Int8(-5), toByteOffset: 1, as: Int8.self)
                    raw.storeBytes(of: Int16(-300), toByteOffset: 2, as: Int16.self)
                    raw.storeBytes(of: Int32(-70_000), toByteOffset: 4, as: Int32.self)
                    return fn(base, 1)
                }

                let masked =
                    ((UInt64(0xFEDC_BA98_7654_3210) & 0x0F0F_0F0F_0F0F_0F0F) | 0x8000_0000_0000_0001)
                    ^ 0x5555_5555_5555_5555
                let expected = Int64(-5) &+ Int64(-300) &+ Int64(-70_000) &+ Int64(bitPattern: masked)
                #expect(result == expected)
            }

            @Test("Immediate-offset conditional branches match label-based skip-one encodings")
            func immediateWordOffsetBranchesMatchLabels() {
                var viaLabel = ARM64Assembler(capacity: 16, labelCapacity: 8, fixupCapacity: 8)
                let target = viaLabel.makeLabel()
                let s1 = viaLabel.makeLabel()
                viaLabel.b(.ne, s1)
                viaLabel.b(target)
                viaLabel.bind(s1)
                let s2 = viaLabel.makeLabel()
                viaLabel.cbnz(.x0, s2, width: .x64)
                viaLabel.b(target)
                viaLabel.bind(s2)
                let s3 = viaLabel.makeLabel()
                viaLabel.cbz(.x1, s3, width: .w32)
                viaLabel.b(target)
                viaLabel.bind(s3)
                viaLabel.bind(target)
                viaLabel.ret()

                var viaImm = ARM64Assembler(capacity: 16, labelCapacity: 2, fixupCapacity: 4)
                let immTarget = viaImm.makeLabel()
                viaImm.b(.ne, wordOffset: 2)
                viaImm.b(immTarget)
                viaImm.cbnz(.x0, wordOffset: 2, width: .x64)
                viaImm.b(immTarget)
                viaImm.cbz(.x1, wordOffset: 2, width: .w32)
                viaImm.b(immTarget)
                viaImm.bind(immTarget)
                viaImm.ret()

                #expect(viaImm.finish() == viaLabel.finish())
            }

        #endif
    }

#endif
