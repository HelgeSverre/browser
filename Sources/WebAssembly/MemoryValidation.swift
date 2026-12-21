extension InstructionValidator {
    mutating func memoryAccess(_ opcode: UInt8) throws -> Instruction {
        let type: Value
        let naturalAlignment: UInt32
        switch opcode {
        case 0x28, 0x36: (type, naturalAlignment) = (.i32, 2)
        case 0x29, 0x37: (type, naturalAlignment) = (.i64, 3)
        case 0x2a, 0x38: (type, naturalAlignment) = (.f32, 2)
        case 0x2b, 0x39: (type, naturalAlignment) = (.f64, 3)
        case 0x2c, 0x2d, 0x3a: (type, naturalAlignment) = (.i32, 0)
        case 0x2e, 0x2f, 0x3b: (type, naturalAlignment) = (.i32, 1)
        case 0x30, 0x31, 0x3c: (type, naturalAlignment) = (.i64, 0)
        case 0x32, 0x33, 0x3d: (type, naturalAlignment) = (.i64, 1)
        case 0x34, 0x35, 0x3e: (type, naturalAlignment) = (.i64, 2)
        default: throw Failure.unsupportedInstruction(opcode: opcode, offset: reader.offset - 1)
        }

        let (memory, offset) = try memoryArgument(naturalAlignment: naturalAlignment)
        let store = opcode >= 0x36
        if store { try pop(type) }
        try pop(.i32)
        if !store { try push(type) }
        return .memoryAccess(opcode: opcode, offset: offset, memory: memory)
    }

    mutating func memoryArgument(naturalAlignment: UInt32) throws -> (UInt32, UInt32) {
        let flags = try reader.readUnsignedLEB32()
        guard flags < 128, flags & 63 <= naturalAlignment else { throw Failure.invalidAlignment }
        let memory: UInt32 = flags & 64 == 0 ? 0 : try reader.readUnsignedLEB32()
        try context.checkMemory(memory)
        let offset = try reader.readUnsignedLEB64(or: .truncatedSectionContents)
        guard let offset = UInt32(exactly: offset) else { throw Failure.invalidMemoryOffset }
        return (memory, offset)
    }

    mutating func extendedInstruction() throws -> Instruction {
        let offset = reader.offset - 1
        let opcode = try reader.readUnsignedLEB32()
        switch opcode {
        case 0...7:
            try unary(opcode & 2 == 0 ? .f32 : .f64, opcode < 4 ? .i32 : .i64)
            return .saturatingConversion(opcode)
        case 8, 9:
            let data = try reader.readUnsignedLEB32()
            guard let count = context.dataCount else { throw Failure.missingDataCount }
            guard data < count else { throw Failure.invalidData(data) }
            if opcode == 9 { return .dataDrop(data) }
            let memory = try reader.readUnsignedLEB32()
            try context.checkMemory(memory)
            try bulkOperands()
            return .memoryInit(data, memory: memory)
        case 10, 11:
            let destination = try reader.readUnsignedLEB32()
            try context.checkMemory(destination)
            let source = opcode == 10 ? try reader.readUnsignedLEB32() : destination
            try context.checkMemory(source)
            try bulkOperands()
            return opcode == 10
                ? .memoryCopy(destination: destination, source: source) : .memoryFill(destination)
        case 12, 13:
            let element = try reader.readUnsignedLEB32()
            guard element < context.elements.count else { throw Failure.invalidElement(element) }
            if opcode == 13 { return .elementDrop(element) }
            let table = try reader.readUnsignedLEB32()
            guard try context.table(table) == .reference(context.elements[Int(element)].type) else {
                throw Failure.typeMismatch
            }
            try bulkOperands()
            return .tableInit(element: element, table: table)
        case 14:
            let destination = try reader.readUnsignedLEB32()
            let source = try reader.readUnsignedLEB32()
            guard try context.table(destination) == context.table(source) else { throw Failure.typeMismatch }
            try bulkOperands()
            return .tableCopy(destination: destination, source: source)
        case 15...17:
            let table = try reader.readUnsignedLEB32()
            let type = try context.table(table)
            if opcode == 17 {
                try bulkOperands(middle: type)
                return .tableFill(table)
            }
            if opcode == 15 {
                try pop(.i32)
                try pop(type)
            }
            try push(.i32)
            return opcode == 15 ? .tableGrow(table) : .tableSize(table)
        default: throw Failure.unsupportedExtendedInstruction(opcode: opcode, offset: offset)
        }
    }

    private mutating func bulkOperands(middle: Value = .i32) throws {
        try pop(.i32)
        try pop(middle)
        try pop(.i32)
    }
}
