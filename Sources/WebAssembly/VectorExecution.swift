// Lane zero occupies the least significant bits, independent of host endianness.
// Sign extension is explicit. Packing always discards bits beyond the lane.
extension UInt128 {
    @inline(__always) static func lanes(_ width: Int, _ make: (Int) throws -> Int64) rethrows -> UInt128 {
        var result: UInt128 = 0
        let mask = (UInt128(1) << width) - 1
        for i in 0..<(128 / width) {
            result |= (UInt128(truncatingIfNeeded: try make(i)) & mask) << (i * width)
        }
        return result
    }
    @inline(__always) func lane(_ width: Int, _ index: Int, signed: Bool = false) -> Int64 {
        let bits = self << (128 - width * (index + 1))
        if signed { return Int64(truncatingIfNeeded: Int128(bitPattern: bits) >> (128 - width)) }
        return Int64(truncatingIfNeeded: bits >> (128 - width))
    }
    func replacing(_ width: Int, _ index: Int, with value: Int64) -> UInt128 {
        let mask = (UInt128(1) << width) - 1
        let shift = index * width
        return (self & ~(mask << shift)) | ((UInt128(truncatingIfNeeded: value) & mask) << shift)
    }
}

extension Array where Element == WebAssemblyValue {
    mutating func popVector() throws -> UInt128 {
        guard case .v128(let bits) = popLast() else { throw WebAssemblyTrap.typeMismatch }
        return bits
    }
}

extension VectorInstruction {
    /// Read operands directly from the interpreter's typed stack, rightmost first.
    func evaluate(pop: (WebAssemblyValueType) -> WebAssemblyValue) throws -> WebAssemblyValue {
        func popVector() throws -> UInt128 {
            guard case .v128(let bits) = pop(.v128) else { throw WebAssemblyTrap.typeMismatch }
            return bits
        }

        func popLane(_ type: WebAssemblyValueType) throws -> Int64 {
            switch pop(type) {
            case .i32(let value): return Int64(value)
            case .i64(let value): return value
            case .f32(let bits): return Int64(bits)
            case .f64(let bits): return Int64(bitPattern: bits)
            default: throw WebAssemblyTrap.typeMismatch
            }
        }

        let result: UInt128
        switch self {
        case .splat(let width, let type):
            let value = try popLane(type)
            result = .lanes(width) { _ in value }
        case .extract(let width, let index, let type, let signed):
            let value = try popVector().lane(width, index, signed: signed)
            switch type {
            case .i32: return .i32(Int32(truncatingIfNeeded: value))
            case .i64: return .i64(value)
            case .f32: return .f32(UInt32(truncatingIfNeeded: value))
            case .f64: return .f64(UInt64(bitPattern: value))
            default: throw WebAssemblyTrap.typeMismatch
            }
        case .replace(let width, let index, let type):
            let value = try popLane(type)
            result = try popVector().replacing(width, index, with: value)
        case .shuffle(let indices):
            let b = try popVector()
            let a = try popVector()
            result = .lanes(8) { i in
                let j = Int(indices.lane(8, i))
                return j < 16 ? a.lane(8, j) : b.lane(8, j - 16)
            }
        case .multiplyAdd(let width, let negated):
            let c = try popVector()
            let b = try popVector()
            let a = try popVector()
            let product = try a.applying(width == 32 ? 0xe6 : 0xf2, b)
            let sum: UInt8 = width == 32 ? 0xe4 : 0xf0
            result = try c.applying(negated ? sum + 1 : sum, product)
        case .byteDot(let add):
            let c = add ? try popVector() : 0
            let b = try popVector()
            let a = try popVector()
            let width = add ? 32 : 16
            result = .lanes(width) { i in
                var sum = c.lane(width, i)
                let start = i * (width / 8)
                for j in start..<(start + width / 8) {
                    sum += a.lane(8, j, signed: true) * b.lane(8, j, signed: true)
                }
                return sum
            }
        case .select:
            let mask = try popVector()
            let b = try popVector()
            let a = try popVector()
            result = (a & mask) | (b & ~mask)
        case .reduction(let op):
            let bits = try popVector()
            if op == 0x53 { return .i32(bits == 0 ? 0 : 1) }
            let width = UInt128.integerWidth(op)
            var mask: Int32 = 0
            for i in 0..<(128 / width) {
                let x = bits.lane(width, i, signed: true)
                if op & 31 == 3 && x == 0 { return .i32(0) }
                if x < 0 { mask |= 1 << i }
            }
            return .i32(op & 31 == 3 ? 1 : mask)
        case .shift(let op):
            let width = UInt128.integerWidth(op)
            let count = Int(try popLane(.i32)) & (width - 1)
            let a = try popVector()
            result = .lanes(width) { i in
                let x = a.lane(width, i, signed: op & 31 == 12)
                if op & 31 == 11 { return x << count }
                if op & 31 == 12 { return x >> count }
                return Int64(bitPattern: UInt64(bitPattern: x) >> count)
            }
        case .unary(let op): result = try popVector().applying(op)
        case .binary(let op):
            let b = try popVector()
            result = try popVector().applying(op, b)
        }
        return .v128(result)
    }
}
