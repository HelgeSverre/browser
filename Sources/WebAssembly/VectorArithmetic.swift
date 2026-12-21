extension UInt128 {
    // In the four integer opcode groups, bits 5 and 6 identify the lane size.
    static func integerWidth(_ op: UInt8) -> Int { 8 << ((op - 0x60) >> 5) }

    func applying(_ op: UInt8, _ b: UInt128 = 0) throws -> UInt128 {
        switch op {
        case 14:
            return .lanes(8) { i in
                let j = Int(b.lane(8, i))
                return j < 16 ? self.lane(8, j) : 0
            }
        case 0x23...0x40, 0xd6...0xdb: return comparingIntegers(op, b)
        case 0x4d: return ~self
        case 0x4e: return self & b
        case 0x4f: return self & ~b
        case 0x50: return self | b
        case 0x51: return self ^ b
        case 0x41...0x46, 0x67...0x6a, 0xe0...0xeb:
            return try .lanes(32) { i in
                let x = Float(bitPattern: UInt32(self.lane(32, i)))
                let y = Float(bitPattern: UInt32(b.lane(32, i)))
                return try x.vectorOperation(op, y)
            }
        case 0x47...0x4c, 0x74, 0x75, 0x7a, 0x94, 0xec...0xf7:
            return try .lanes(64) { i in
                let x = Double(bitPattern: UInt64(bitPattern: self.lane(64, i)))
                let y = Double(bitPattern: UInt64(bitPattern: b.lane(64, i)))
                return try x.vectorOperation(op, y)
            }
        case 0x5e, 0x5f, 0xf8...0xff: return converted(op)
        case 0x7c...0x7f:
            let width = op < 0x7e ? 8 : 16
            let signed = op & 1 == 0
            return .lanes(width * 2) { i in
                self.lane(width, i * 2, signed: signed) + self.lane(width, i * 2 + 1, signed: signed)
            }
        case 0xba:
            return .lanes(32) { i in
                let j = i * 2
                let low = self.lane(16, j, signed: true) * b.lane(16, j, signed: true)
                return low + self.lane(16, j + 1, signed: true) * b.lane(16, j + 1, signed: true)
            }
        default: return try integerArithmetic(op, b)
        }
    }

    private func comparingIntegers(_ op: UInt8, _ b: UInt128) -> UInt128 {
        let width = op >= 0xd6 ? 64 : 8 << ((op - 0x23) / 10)
        // i64x2 omits the unsigned variants.
        let comparison = width == 64 ? [0, 1, 2, 4, 6, 8][Int(op - 0xd6)] : Int((op - 0x23) % 10)
        return .lanes(width) { i in
            let x = self.lane(width, i, signed: comparison % 2 == 0)
            let y = b.lane(width, i, signed: comparison % 2 == 0)
            let result: Bool =
                switch comparison {
                case 0: x == y
                case 1: x != y
                case 2, 3: x < y
                case 4, 5: x > y
                case 6, 7: x <= y
                default: x >= y
                }
            return result ? -1 : 0
        }
    }

    private func integerArithmetic(_ op: UInt8, _ b: UInt128) throws -> UInt128 {
        let width = Self.integerWidth(op)
        let action = op & 31
        let count = 128 / width
        return try .lanes(width) { i in
            func clamp(_ value: Int64, signed: Bool) -> Int64 {
                let bound: Int64 = 1 << (signed ? width - 1 : width)
                return Swift.min(bound - 1, Swift.max(signed ? -bound : 0, value))
            }
            switch action {
            case 5, 6:  // narrow both inputs, interpreting the source as signed
                let source = i < count / 2 ? self : b
                return clamp(source.lane(width * 2, i % (count / 2), signed: true), signed: action == 5)
            case 7...10, 28...31:
                let mode = action < 11 ? action - 7 : action - 28
                let index = i + (mode & 1 == 0 ? 0 : count)
                let x = self.lane(width / 2, index, signed: mode < 2)
                return action < 11 ? x : x &* b.lane(width / 2, index, signed: mode < 2)
            default: break
            }
            let x = self.lane(width, i, signed: true)
            let y = b.lane(width, i, signed: true)
            let u = self.lane(width, i)
            let v = b.lane(width, i)
            switch action {
            case 0: return x < 0 ? 0 &- x : x
            case 1: return 0 &- x
            case 2:
                if width == 8 { return Int64(u.nonzeroBitCount) }
                return clamp((x * y + 0x4000) >> 15, signed: true)
            case 14: return x &+ y
            case 15: return clamp(x + y, signed: true)
            case 16: return clamp(u + v, signed: false)
            case 17: return x &- y
            case 18: return clamp(x - y, signed: true)
            case 19: return clamp(u - v, signed: false)
            case 21: return x &* y
            case 22: return Swift.min(x, y)
            case 23: return Swift.min(u, v)
            case 24: return Swift.max(x, y)
            case 25: return Swift.max(u, v)
            case 27: return (u + v + 1) >> 1
            default: throw WebAssemblyTrap.typeMismatch
            }
        }
    }

    private func converted(_ op: UInt8) -> UInt128 {
        let wideInput = op == 0x5e || op == 0xfc || op == 0xfd
        let wideOutput = op == 0x5f || op >= 0xfe
        return .lanes(wideOutput ? 64 : 32) { i in
            if wideInput && i >= 2 { return 0 }
            let bits = self.lane(wideInput ? 64 : 32, i)
            if op == 0x5e { return Int64(Float(Double(bitPattern: UInt64(bitPattern: bits))).bitPattern) }
            if op == 0x5f { return Int64(bitPattern: Double(Float(bitPattern: UInt32(bits))).bitPattern) }
            if op & 2 != 0 {
                let value = self.lane(32, i, signed: op & 1 == 0)
                return wideOutput
                    ? Int64(bitPattern: Double(value).bitPattern) : Int64(Float(value).bitPattern)
            }
            let value =
                wideInput
                ? Double(bitPattern: UInt64(bitPattern: bits)) : Double(Float(bitPattern: UInt32(bits)))
            if value.isNaN { return 0 }
            if op & 1 == 0 { return Int64(Swift.max(-2147483648.0, Swift.min(2147483647.0, value))) }
            return Int64(Swift.max(0.0, Swift.min(4294967295.0, value)))
        }
    }
}

extension BinaryFloatingPoint {
    fileprivate func vectorOperation(_ op: UInt8, _ rhs: Self) throws -> Int64 {
        let result: Self
        switch op {
        case 0x41...0x4c: return try compare(0x5b + (op - 0x41) % 6, rhs) ? -1 : 0
        case 0x67...0x6a: result = try unary(0x8d + (op - 0x67))
        case 0x74: result = rounded(.up)
        case 0x75: result = rounded(.down)
        case 0x7a: result = rounded(.towardZero)
        case 0x94: result = rounded(.toNearestOrEven)
        case 0xe0, 0xec: result = magnitude
        case 0xe1, 0xed: result = -self
        case 0xe3, 0xef: result = squareRoot()
        case 0xea, 0xf6: result = rhs < self ? rhs : self
        case 0xeb, 0xf7: result = self < rhs ? rhs : self
        default: result = try binary(0x92 + (op - 0xe4) % 12, rhs)
        }
        if let value = result as? Float { return Int64(value.bitPattern) }
        return Int64(bitPattern: Double(result).bitPattern)
    }
}
