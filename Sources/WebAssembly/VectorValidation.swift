// The standard fixed-width SIMD instructions use a LEB128 subopcode after 0xfd.
// Decode the operand shape once, so execution never has to infer stack arity.
enum VectorInstruction: Sendable, Equatable {
    case unary(UInt8)
    case binary(UInt8)
    case reduction(UInt8)
    case shift(UInt8)
    case shuffle(UInt128)
    case select
    case multiplyAdd(width: Int, negated: Bool)
    case byteDot(add: Bool)
    case splat(Int, WebAssemblyValueType)
    case extract(Int, Int, WebAssemblyValueType, signed: Bool)
    case replace(Int, Int, WebAssemblyValueType)
}

extension BinaryReader {
    mutating func readVectorBits() throws -> UInt128 {
        var result: UInt128 = 0
        for i in 0..<16 {
            result |= UInt128(try readByte(or: .truncatedSectionContents)) << (8 * i)
        }
        return result
    }
    mutating func readLane(width: Int) throws -> Int {
        let lane = Int(try readByte(or: .truncatedSectionContents))
        guard lane < 128 / width else { throw WebAssemblyValidationError.invalidLane }
        return lane
    }
}

extension InstructionValidator {
    mutating func vectorInstruction() throws -> Instruction {
        let offset = reader.offset - 1
        let code = try reader.readUnsignedLEB32()
        let unsupported = Failure.unsupportedExtendedInstruction(opcode: code, offset: offset)
        // Choose the deterministic, strict SIMD behavior where relaxed SIMD
        // permits several results. The remaining operations have distinct arities.
        let op: UInt8
        switch code {
        case 0...255: op = UInt8(code)
        case 0x100: op = 14
        case 0x101...0x104: op = [0xf8, 0xf9, 0xfc, 0xfd][Int(code - 0x101)]
        case 0x105...0x108:
            try pop(.v128)
            try pop(.v128)
            try unary(.v128, .v128)
            return .vector(.multiplyAdd(width: code <= 0x106 ? 32 : 64, negated: code & 1 == 0))
        case 0x109...0x10c: op = 0x52
        case 0x10d...0x110: op = [0xe8, 0xe9, 0xf4, 0xf5][Int(code - 0x10d)]
        case 0x111: op = 0x82
        case 0x112, 0x113:
            if code == 0x113 { try pop(.v128) }
            try pop(.v128)
            try unary(.v128, .v128)
            return .vector(.byteDot(add: code == 0x113))
        default: throw unsupported
        }
        switch op {
        case 0...11, 0x54...0x5d: return try vectorMemory(op)
        case 12:
            let bits = try reader.readVectorBits()
            try push(.v128)
            return .constant(.v128(bits))
        case 13:
            let indices = try reader.readVectorBits()
            for i in 0..<16 where (indices >> (8 * i)) & 255 >= 32 { throw Failure.invalidLane }
            try pop(.v128)
            try unary(.v128, .v128)
            return .vector(.shuffle(indices))
        case 15...34: return try vectorLane(op)
        case 0x52:
            try pop(.v128)
            try pop(.v128)
            try unary(.v128, .v128)
            return .vector(.select)
        case 0x53, 0x63, 0x64, 0x83, 0x84, 0xa3, 0xa4, 0xc3, 0xc4:
            try unary(.v128, .i32)
            return .vector(.reduction(op))
        case 0x6b...0x6d, 0x8b...0x8d, 0xab...0xad, 0xcb...0xcd:
            try pop(.i32)
            try unary(.v128, .v128)
            return .vector(.shift(op))
        case 0x4d, 0x5e...0x62, 0x67...0x6a, 0x74, 0x75, 0x7a, 0x7c...0x81, 0x87...0x8a, 0x94,
            0xa0, 0xa1, 0xa7...0xaa, 0xc0, 0xc1, 0xc7...0xca, 0xe0, 0xe1, 0xe3, 0xec, 0xed, 0xef, 0xf8...0xff:
            try unary(.v128, .v128)
            return .vector(.unary(op))
        case 14, 0x23...0x4c, 0x4e...0x51, 0x65, 0x66, 0x6e...0x73, 0x76...0x79, 0x7b, 0x82, 0x85, 0x86,
            0x8e...0x93, 0x95...0x99, 0x9b...0x9f, 0xae, 0xb1, 0xb5...0xba, 0xbc...0xbf, 0xce, 0xd1,
            0xd5...0xdf, 0xe4...0xeb, 0xf0...0xf7:
            try pop(.v128)
            try unary(.v128, .v128)
            return .vector(.binary(op))
        default: throw unsupported
        }
    }

    private mutating func vectorLane(_ op: UInt8) throws -> Instruction {
        let width: Int
        let type: Value
        switch op {
        case 15, 21...23: (width, type) = (8, .i32)
        case 16, 24...26: (width, type) = (16, .i32)
        case 17, 27, 28: (width, type) = (32, .i32)
        case 18, 29, 30: (width, type) = (64, .i64)
        case 19, 31, 32: (width, type) = (32, .f32)
        default: (width, type) = (64, .f64)
        }
        if op <= 20 {
            try unary(type, .v128)
            return .vector(.splat(width, type))
        }
        let lane = try reader.readLane(width: width)
        switch op {
        case 23, 26, 28, 30, 32, 34:
            try pop(type)
            try unary(.v128, .v128)
            return .vector(.replace(width, lane, type))
        default:
            try unary(.v128, type)
            return .vector(.extract(width, lane, type, signed: op == 21 || op == 24))
        }
    }

    private mutating func vectorMemory(_ op: UInt8) throws -> Instruction {
        let alignment: UInt32
        switch op {
        case 0, 11: alignment = 4
        case 1...6, 0x5d: alignment = 3
        case 7...10: alignment = UInt32(op - 7)
        case 0x5c: alignment = 2
        default: alignment = UInt32(op & 3)
        }
        let (memory, offset) = try memoryArgument(naturalAlignment: alignment)
        let hasLane = (0x54...0x5b).contains(op)
        let lane = hasLane ? try reader.readLane(width: 8 << alignment) : 0
        if op == 11 || hasLane { try pop(.v128) }
        try pop(context.memoryAddress(memory))
        if op != 11 && !(0x58...0x5b).contains(op) { try push(.v128) }
        return .vectorMemory(opcode: op, offset: offset, lane: lane, memory: memory)
    }
}
