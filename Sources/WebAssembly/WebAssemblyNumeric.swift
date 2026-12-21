extension Array where Element == WebAssemblyValue {
    mutating func wideArithmetic(_ opcode: UInt32) throws {
        let result: UInt128
        switch opcode {
        case 19, 20:
            let rhs = try popWideInteger()
            let lhs = try popWideInteger()
            result = opcode == 19 ? lhs &+ rhs : lhs &- rhs
        case 21:
            let rhs = Int128(try popI64())
            result = UInt128(bitPattern: Int128(try popI64()) * rhs)
        case 22:
            let rhs = UInt128(UInt64(bitPattern: try popI64()))
            result = UInt128(UInt64(bitPattern: try popI64())) * rhs
        default: throw WebAssemblyTrap.typeMismatch
        }
        append(.i64(Int64(truncatingIfNeeded: result)))
        append(.i64(Int64(truncatingIfNeeded: result >> 64)))
    }
    private mutating func popWideInteger() throws -> UInt128 {
        let high = UInt128(UInt64(bitPattern: try popI64()))
        return (high << 64) | UInt128(UInt64(bitPattern: try popI64()))
    }

    mutating func numeric(_ opcode: UInt8) throws {
        let result: WebAssemblyValue
        switch opcode {
        case 0x45: result = .boolean(try popI32() == 0)
        case 0x46...0x4f:
            let rhs = try popI32()
            result = .boolean(try popI32().compare(opcode, rhs))
        case 0x50: result = .boolean(try popI64() == 0)
        case 0x51...0x5a:
            let rhs = try popI64()
            result = .boolean(try popI64().compare(opcode, rhs))
        case 0x5b...0x60:
            let rhs = try popFloat()
            result = .boolean(try popFloat().compare(opcode, rhs))
        case 0x61...0x66:
            let rhs = try popDouble()
            result = .boolean(try popDouble().compare(opcode, rhs))
        case 0x67...0x69: result = .i32(try popI32().bitCount(opcode))
        case 0x6a...0x78:
            let rhs = try popI32()
            result = .i32(try popI32().binary(opcode, rhs))
        case 0x79...0x7b: result = .i64(try popI64().bitCount(opcode))
        case 0x7c...0x8a:
            let rhs = try popI64()
            result = .i64(try popI64().binary(opcode, rhs))
        case 0x8b...0x91: result = .f32(try popFloat().unary(opcode).bitPattern)
        case 0x92...0x98:
            let rhs = try popFloat()
            result = .f32(try popFloat().binary(opcode, rhs).bitPattern)
        case 0x99...0x9f: result = .f64(try popDouble().unary(opcode).bitPattern)
        case 0xa0...0xa6:
            let rhs = try popDouble()
            result = .f64(try popDouble().binary(opcode, rhs).bitPattern)
        case 0xa7: result = .i32(Int32(truncatingIfNeeded: try popI64()))
        case 0xa8...0xab: result = try truncate(UInt32(opcode - 0xa8), saturating: false)
        case 0xac: result = .i64(Int64(try popI32()))
        case 0xad: result = .i64(Int64(UInt32(bitPattern: try popI32())))
        case 0xae...0xb1: result = try truncate(4 + UInt32(opcode - 0xae), saturating: false)
        case 0xb2: result = .f32(Float(try popI32()).bitPattern)
        case 0xb3: result = .f32(Float(UInt32(bitPattern: try popI32())).bitPattern)
        case 0xb4: result = .f32(Float(try popI64()).bitPattern)
        case 0xb5: result = .f32(Float(UInt64(bitPattern: try popI64())).bitPattern)
        case 0xb6: result = .f32(Float(try popDouble()).bitPattern)
        case 0xb7: result = .f64(Double(try popI32()).bitPattern)
        case 0xb8: result = .f64(Double(UInt32(bitPattern: try popI32())).bitPattern)
        case 0xb9: result = .f64(Double(try popI64()).bitPattern)
        case 0xba: result = .f64(Double(UInt64(bitPattern: try popI64())).bitPattern)
        case 0xbb: result = .f64(Double(try popFloat()).bitPattern)
        case 0xbc: result = .i32(Int32(bitPattern: try popF32()))
        case 0xbd: result = .i64(Int64(bitPattern: try popF64()))
        case 0xbe: result = .f32(UInt32(bitPattern: try popI32()))
        case 0xbf: result = .f64(UInt64(bitPattern: try popI64()))
        case 0xc0: result = .i32(Int32(Int8(truncatingIfNeeded: try popI32())))
        case 0xc1: result = .i32(Int32(Int16(truncatingIfNeeded: try popI32())))
        case 0xc2: result = .i64(Int64(Int8(truncatingIfNeeded: try popI64())))
        case 0xc3: result = .i64(Int64(Int16(truncatingIfNeeded: try popI64())))
        case 0xc4: result = .i64(Int64(Int32(truncatingIfNeeded: try popI64())))
        default: throw WebAssemblyTrap.typeMismatch
        }
        append(result)
    }

    mutating func saturatingConversion(_ opcode: UInt32) throws {
        let result = try truncate(opcode, saturating: true)
        append(result)
    }

    private mutating func popFloat() throws -> Float { Float(bitPattern: try popF32()) }
    private mutating func popDouble() throws -> Double { Double(bitPattern: try popF64()) }

    // Use the trunc_sat subopcode layout for both forms. Widening f32 to f64 is exact.
    private mutating func truncate(_ opcode: UInt32, saturating: Bool) throws -> WebAssemblyValue {
        guard opcode <= 7 else { throw WebAssemblyTrap.typeMismatch }
        let value = try opcode & 2 == 0 ? Double(popFloat()) : popDouble()
        switch opcode {
        case 0, 2: return .i32(try value.truncated(saturating: saturating))
        case 1, 3: return .i32(Int32(bitPattern: try value.truncated(saturating: saturating)))
        case 4, 6: return .i64(try value.truncated(saturating: saturating))
        default: return .i64(Int64(bitPattern: try value.truncated(saturating: saturating)))
        }
    }
}

extension WebAssemblyValue {
    fileprivate static func boolean(_ value: Bool) -> Self { .i32(value ? 1 : 0) }
}

extension Double {
    fileprivate func truncated<I: FixedWidthInteger>(saturating: Bool) throws -> I {
        if isNaN {
            guard saturating else { throw WebAssemblyTrap.invalidConversionToInteger }
            return 0
        }
        // Checking the rounded value avoids both negative-fraction errors and lossy float bounds.
        if let integer = I(exactly: rounded(.towardZero)) { return integer }
        guard saturating else { throw WebAssemblyTrap.integerOverflow }
        return sign == .minus ? .min : .max
    }
}

extension FixedWidthInteger where Self: SignedInteger {
    fileprivate var unsigned: Magnitude { Magnitude(truncatingIfNeeded: self) }

    fileprivate func compare(_ opcode: UInt8, _ rhs: Self) throws -> Bool {
        switch opcode {
        case 0x46, 0x51: self == rhs
        case 0x47, 0x52: self != rhs
        case 0x48, 0x53: self < rhs
        case 0x49, 0x54: unsigned < rhs.unsigned
        case 0x4a, 0x55: self > rhs
        case 0x4b, 0x56: unsigned > rhs.unsigned
        case 0x4c, 0x57: self <= rhs
        case 0x4d, 0x58: unsigned <= rhs.unsigned
        case 0x4e, 0x59: self >= rhs
        case 0x4f, 0x5a: unsigned >= rhs.unsigned
        default: throw WebAssemblyTrap.typeMismatch
        }
    }

    fileprivate func bitCount(_ opcode: UInt8) throws -> Self {
        switch opcode {
        case 0x67, 0x79: Self(leadingZeroBitCount)
        case 0x68, 0x7a: Self(trailingZeroBitCount)
        case 0x69, 0x7b: Self(nonzeroBitCount)
        default: throw WebAssemblyTrap.typeMismatch
        }
    }

    fileprivate func binary(_ opcode: UInt8, _ rhs: Self) throws -> Self {
        switch opcode {
        case 0x6a, 0x7c: return self &+ rhs
        case 0x6b, 0x7d: return self &- rhs
        case 0x6c, 0x7e: return self &* rhs
        case 0x6d, 0x7f:
            guard rhs != 0 else { throw WebAssemblyTrap.integerDivideByZero }
            guard self != .min || rhs != -1 else { throw WebAssemblyTrap.integerOverflow }
            return self / rhs
        case 0x6e, 0x80:
            guard rhs != 0 else { throw WebAssemblyTrap.integerDivideByZero }
            return Self(truncatingIfNeeded: unsigned / rhs.unsigned)
        case 0x6f, 0x81:
            guard rhs != 0 else { throw WebAssemblyTrap.integerDivideByZero }
            return rhs == -1 ? 0 : self % rhs
        case 0x70, 0x82:
            guard rhs != 0 else { throw WebAssemblyTrap.integerDivideByZero }
            return Self(truncatingIfNeeded: unsigned % rhs.unsigned)
        case 0x71, 0x83: return self & rhs
        case 0x72, 0x84: return self | rhs
        case 0x73, 0x85: return self ^ rhs
        case 0x74, 0x86: return self &<< rhs
        case 0x75, 0x87: return self &>> rhs
        case 0x76, 0x88: return Self(truncatingIfNeeded: unsigned &>> rhs)
        case 0x77, 0x89: return (self &<< rhs) | Self(truncatingIfNeeded: unsigned &>> (0 &- rhs))
        case 0x78, 0x8a: return Self(truncatingIfNeeded: unsigned &>> rhs) | (self &<< (0 &- rhs))
        default: throw WebAssemblyTrap.typeMismatch
        }
    }
}

extension BinaryFloatingPoint {
    func compare(_ opcode: UInt8, _ rhs: Self) throws -> Bool {
        switch opcode {
        case 0x5b, 0x61: self == rhs
        case 0x5c, 0x62: self != rhs
        case 0x5d, 0x63: self < rhs
        case 0x5e, 0x64: self > rhs
        case 0x5f, 0x65: self <= rhs
        case 0x60, 0x66: self >= rhs
        default: throw WebAssemblyTrap.typeMismatch
        }
    }

    func unary(_ opcode: UInt8) throws -> Self {
        switch opcode {
        case 0x8b, 0x99: magnitude
        case 0x8c, 0x9a: -self
        case 0x8d, 0x9b: rounded(.up)
        case 0x8e, 0x9c: rounded(.down)
        case 0x8f, 0x9d: rounded(.towardZero)
        case 0x90, 0x9e: rounded(.toNearestOrEven)
        case 0x91, 0x9f: squareRoot()
        default: throw WebAssemblyTrap.typeMismatch
        }
    }

    func binary(_ opcode: UInt8, _ rhs: Self) throws -> Self {
        switch opcode {
        case 0x92, 0xa0: return self + rhs
        case 0x93, 0xa1: return self - rhs
        case 0x94, 0xa2: return self * rhs
        case 0x95, 0xa3: return self / rhs
        case 0x96, 0xa4:
            if isNaN || rhs.isNaN { return .nan }
            if self == rhs { return sign == .minus ? self : rhs }
            return self < rhs ? self : rhs
        case 0x97, 0xa5:
            if isNaN || rhs.isNaN { return .nan }
            if self == rhs { return sign == .plus ? self : rhs }
            return self > rhs ? self : rhs
        case 0x98, 0xa6: return Self(signOf: rhs, magnitudeOf: self)
        default: throw WebAssemblyTrap.typeMismatch
        }
    }
}
