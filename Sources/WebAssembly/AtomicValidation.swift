extension InstructionValidator {
    mutating func atomicInstruction() throws -> Instruction {
        let offset = reader.offset - 1
        let rawOpcode = try reader.readUnsignedLEB32()
        switch rawOpcode {
        case 0x00:
            // memory.atomic.notify
            let (memory, memOffset) = try atomicMemoryArgument(naturalAlignment: 2)
            try pop(.i32)
            try pop(context.memoryAddress(memory))
            try push(.i32)
            return .atomic(opcode: 0x00, offset: memOffset, memory: memory)
        case 0x01:
            // memory.atomic.wait32
            let (memory, memOffset) = try atomicMemoryArgument(naturalAlignment: 2)
            try pop(.i64)
            try pop(.i32)
            try pop(context.memoryAddress(memory))
            try push(.i32)
            return .atomic(opcode: 0x01, offset: memOffset, memory: memory)
        case 0x02:
            // memory.atomic.wait64
            let (memory, memOffset) = try atomicMemoryArgument(naturalAlignment: 3)
            try pop(.i64)
            try pop(.i64)
            try pop(context.memoryAddress(memory))
            try push(.i32)
            return .atomic(opcode: 0x02, offset: memOffset, memory: memory)
        case 0x03:
            // atomic.fence
            let reserved = try reader.readByte(or: .truncatedSectionContents)
            guard reserved == 0 else {
                throw Failure.unsupportedExtendedInstruction(opcode: rawOpcode, offset: offset)
            }
            return .atomic(opcode: 0x03, offset: 0, memory: 0)
        case 0x10...0x4e:
            let opcode = UInt8(rawOpcode)
            let group = (opcode - 0x10) / 7
            let variant = (opcode - 0x10) % 7
            let (valueType, naturalAlignment) = Self.atomicVariant(variant)
            let (memory, memOffset) = try atomicMemoryArgument(naturalAlignment: naturalAlignment)
            let addressType = try context.memoryAddress(memory)
            switch group {
            case 0:
                // atomic.load*
                try pop(addressType)
                try push(valueType)
            case 1:
                // atomic.store*
                try pop(valueType)
                try pop(addressType)
            case 2...7:
                // atomic.rmw.{add,sub,and,or,xor,xchg}
                try pop(valueType)
                try pop(addressType)
                try push(valueType)
            case 8:
                // atomic.rmw.cmpxchg
                try pop(valueType)
                try pop(valueType)
                try pop(addressType)
                try push(valueType)
            default:
                throw Failure.unsupportedExtendedInstruction(opcode: rawOpcode, offset: offset)
            }
            return .atomic(opcode: opcode, offset: memOffset, memory: memory)
        default:
            throw Failure.unsupportedExtendedInstruction(opcode: rawOpcode, offset: offset)
        }
    }

    private mutating func atomicMemoryArgument(naturalAlignment: UInt32) throws -> (UInt32, UInt64) {
        let flags = try reader.readUnsignedLEB32()
        // Per WebAssembly Threads specification, atomic memory instructions require
        // exact natural alignment (2^align == access byte width).
        guard flags < 128, flags & 63 == naturalAlignment else { throw Failure.invalidAlignment }
        let memory: UInt32 = flags & 64 == 0 ? 0 : try reader.readUnsignedLEB32()
        let address = try context.memoryAddress(memory)
        let offset = try reader.readUnsignedLEB64(or: .truncatedSectionContents)
        guard address == .i64 || offset <= UInt32.max else { throw Failure.invalidMemoryOffset }
        return (memory, offset)
    }

    private static func atomicVariant(_ variant: UInt8) -> (Value, UInt32) {
        switch variant {
        case 0: (.i32, 2)
        case 1: (.i64, 3)
        case 2: (.i32, 0)
        case 3: (.i32, 1)
        case 4: (.i64, 0)
        case 5: (.i64, 1)
        default: (.i64, 2)
        }
    }
}
