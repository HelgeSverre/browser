import Testing

@testable import WebAssembly

@Suite("WebAssembly numeric instructions")
struct WebAssemblyNumericTests {
    private func evaluate(_ opcode: UInt8, _ operands: WebAssemblyValue...) throws -> WebAssemblyValue {
        var stack = operands
        try stack.numeric(opcode)
        return try #require(stack.first)
    }

    @Test("vector saturation, pairwise widening and signed dot products respect lane boundaries")
    func vectorIntegers() throws {
        let a: UInt128 = 0x01ff_807f
        let b: UInt128 = 0x0101_ffff
        #expect(try a.applying(0x70, b) == 0x02ff_ffff)
        #expect(try a.applying(0x6f, b) == 0x0200_807e)
        #expect(try a.applying(0x7c) == 0x0000_ffff)
        var stack: [WebAssemblyValue] = [.v128(a), .v128(b), .v128(5)]
        let dot = try VectorInstruction.byteDot(add: true).evaluate { _ in stack.removeLast() }
        #expect(dot == .v128(6))
    }

    @Test("vector minimum distinguishes signed zero and pseudo-minimum keeps its first unordered operand")
    func vectorFloats() throws {
        let a: UInt128 = 0x7fc01234_00000000
        let b: UInt128 = 0x3f800000_80000000
        let minimum = try a.applying(0xe8, b)
        #expect(UInt32(truncatingIfNeeded: minimum) == 0x8000_0000)
        #expect(Float(bitPattern: UInt32(minimum >> 32)).isNaN)
        #expect(try a.applying(0xea, b) == a)
        #expect(try b.applying(0xea, a) == b)
    }

    @Test("integer arithmetic wraps and shift counts use only the low bits")
    func wrapping() throws {
        #expect(try evaluate(0x6a, .i32(.max), .i32(1)) == .i32(.min))
        #expect(try evaluate(0x7e, .i64(.min), .i64(-1)) == .i64(.min))
        #expect(try evaluate(0x76, .i32(.min), .i32(-1)) == .i32(1))
        #expect(try evaluate(0x89, .i64(.min), .i64(65)) == .i64(1))
        #expect(try evaluate(0x78, .i32(-7), .i32(.min)) == .i32(-7))
        #expect(try evaluate(0xc3, .i64(0x1_8000)) == .i64(-32768))
    }

    @Test("division traps on overflow while signed remainder still yields zero")
    func division() throws {
        #expect(throws: WebAssemblyTrap.integerOverflow) { try evaluate(0x7f, .i64(.min), .i64(-1)) }
        #expect(throws: WebAssemblyTrap.integerDivideByZero) { try evaluate(0x70, .i32(1), .i32(0)) }
        #expect(try evaluate(0x6f, .i32(.min), .i32(-1)) == .i32(0))
        #expect(try evaluate(0x80, .i64(-1), .i64(2)) == .i64(.max))
    }

    @Test("floating-point ordering preserves signed zero and distinguishes unordered operands")
    func ordering() throws {
        let negativeZero = WebAssemblyValue.f32(0x8000_0000)
        #expect(try evaluate(0x96, negativeZero, .f32(0)) == negativeZero)
        #expect(try evaluate(0x97, .f32(0), negativeZero) == .f32(0))
        #expect(try evaluate(0x90, .f32(Float(-0.5).bitPattern)) == negativeZero)
        #expect(try evaluate(0x66, .f64(Double.nan.bitPattern), .f64(0)) == .i32(0))
        #expect(try evaluate(0x98, .f32(0x7f80_1234), negativeZero) == .f32(0xff80_1234))
    }

    @Test("truncation checks representability after discarding the fractional part")
    func truncation() throws {
        #expect(try evaluate(0xaa, .f64((-2147483648.75).bitPattern)) == .i32(.min))
        #expect(try evaluate(0xb1, .f64((-0.75).bitPattern)) == .i64(0))
        #expect(throws: WebAssemblyTrap.integerOverflow) {
            try evaluate(0xb1, .f64(Double(0x1p64).bitPattern))
        }
        #expect(throws: WebAssemblyTrap.invalidConversionToInteger) {
            try evaluate(0xa8, .f32(Float.nan.bitPattern))
        }
    }

    @Test("saturating conversions clamp out-of-range values and map NaN to zero")
    func saturation() throws {
        var stack: [WebAssemblyValue] = [.f32(Float.nan.bitPattern), .f64(Double.infinity.bitPattern)]
        try stack.saturatingConversion(7)
        #expect(try stack.popI64() == -1)
        try stack.saturatingConversion(0)
        #expect(stack == [.i32(0)])
    }
}
