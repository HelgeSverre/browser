extension InstructionValidator {
    mutating func instruction(_ opcode: UInt8) throws -> Instruction {
        switch opcode {
        case 0x00:
            unreachable()
            return .unreachable
        case 0x01: return .nop
        case 0x02: return try open(.block)
        case 0x03: return try open(.loop)
        case 0x04: return try open(.ifThen)
        case 0x05: return try close(isElse: true)
        case 0x08:
            let index = try reader.readUnsignedLEB32()
            let type = try context.tag(index)
            try consume(type.parameters)
            unreachable()
            return .throwTag(index)
        case 0x0a:
            try pop(.nullable(.exception))
            unreachable()
            return .throwRef
        case 0x0b: return try close(isElse: false)
        case 0x0c: return try branch(conditional: false)
        case 0x0d: return try branch(conditional: true)
        case 0x0e: return try branchTable()
        case 0x0f:
            try consume(controls[0].signature.results)
            unreachable()
            return .return
        case 0x1f: return try openTryTable()
        case 0x10, 0x12:
            let function = try reader.readUnsignedLEB32()
            guard function < context.functions.count else { throw Failure.invalidFunction(function) }
            try call(context.type(context.functions[Int(function)]), tail: opcode == 0x12)
            return .call(function, tail: opcode == 0x12)
        case 0x11, 0x13:
            let type = try reader.readUnsignedLEB32()
            let table = try reader.readUnsignedLEB32()
            guard try context.definitions.accepts(.nullable(.function), context.table(table)) else {
                throw Failure.typeMismatch
            }
            try pop(context.tables[Int(table)].limits.addressType)
            try call(context.type(type), tail: opcode == 0x13)
            return .callIndirect(type: type, table: table, tail: opcode == 0x13)
        case 0x1a:
            _ = try pop()
            return .drop
        case 0x1b, 0x1c:
            try select(typed: opcode == 0x1c)
            return .select
        case 0x20...0x22: return try local(opcode)
        case 0x24:
            let index = try reader.readUnsignedLEB32()
            let global = try context.global(index)
            guard global.isMutable else { throw Failure.immutableGlobal(index) }
            try pop(global.value)
            return .globalSet(index)
        case 0x25, 0x26:
            let index = try reader.readUnsignedLEB32()
            let type = try context.table(index)
            if opcode == 0x26 { try pop(type) }
            try pop(context.tables[Int(index)].limits.addressType)
            if opcode == 0x26 { return .tableSet(index) }
            try push(type)
            return .tableGet(index)
        case 0x28...0x3e: return try memoryAccess(opcode)
        case 0x3f, 0x40:
            let index = try reader.readUnsignedLEB32()
            let address = try context.memoryAddress(index)
            if opcode == 0x40 { try pop(address) }
            try push(address)
            return opcode == 0x40 ? .memoryGrow(index) : .memorySize(index)
        case 0x23, 0x41...0x44, 0xd0, 0xd2:
            let value = try reader.readConstantOperand(opcode)
            try pushConstant(value)
            return .constant(value)
        case 0x45...0xc4:
            try numeric(opcode)
            return .numeric(opcode)
        case 0xd1:
            if let type = try pop() {
                guard case .reference = type else { throw Failure.typeMismatch }
            }
            try push(.i32)
            return .refIsNull
        case 0x14, 0x15, 0xd3...0xd6: return try referenceInstruction(opcode)
        case 0xfb: return try gcInstruction()
        case 0xfc: return try extendedInstruction()
        case 0xfd: return try vectorInstruction()
        case 0xfe: return try atomicInstruction()
        default: throw Failure.unsupportedInstruction(opcode: opcode, offset: reader.offset - 1)
        }
    }

    mutating func call(_ type: WebAssemblyFunctionType, tail: Bool) throws {
        try consume(type.parameters)
        if tail {
            guard
                controls[0].signature.results.elementsEqual(
                    type.results,
                    by: { context.definitions.accepts($0, $1) }
                )
            else { throw Failure.typeMismatch }
            unreachable()
        } else {
            try produce(type.results)
        }
    }

    private mutating func pushConstant(_ value: WebAssemblyConstantExpression) throws {
        switch value {
        case .gc, .arithmetic, .binary: throw Failure.typeMismatch
        case .i32: try push(.i32)
        case .i64: try push(.i64)
        case .f32: try push(.f32)
        case .f64: try push(.f64)
        case .v128: try push(.v128)
        case .globalGet(let index): try push(context.global(index).value)
        case .refNull(let heap):
            let type = Value.nullable(heap)
            try type.checkTypeIndex(count: context.types.count)
            try push(type)
        case .refFunction(let index):
            guard index < context.functions.count else {
                throw WebAssemblyBinaryError.invalidRefFunctionIndex(index)
            }
            guard context.declaredFunctions.contains(index) else { throw Failure.undeclaredFunction(index) }
            try push(.ref(.indexed(context.functions[Int(index)])))
        }
    }

    private mutating func local(_ opcode: UInt8) throws -> Instruction {
        let index = try reader.readUnsignedLEB32()
        guard let type = body.valueType(at: index) else { throw Failure.invalidLocal(index) }
        if index >= body.parameterCount && !type.defaultable {
            if opcode == 0x20 {
                guard initialized.contains(index) else { throw Failure.invalidLocal(index) }
            } else if initialized.insert(index).inserted {
                controls[controls.count - 1].initialized.append(index)
            }
        }
        if opcode != 0x20 { try pop(type) }
        if opcode != 0x21 { try push(type) }
        // A compressed declaration can cover billions of locals. Keep parameters in place
        // and assign dense stack slots only to the declared locals used by this function.
        let slot: UInt32
        if index < body.parameterCount {
            slot = index
        } else if let existing = localSlots[index] {
            slot = existing
        } else {
            slot = UInt32(body.parameterCount + referencedLocals.count)
            localSlots[index] = slot
            referencedLocals.append(type)
        }
        switch opcode {
        case 0x20: return .localGet(slot)
        case 0x21: return .localSet(slot)
        default: return .localTee(slot)
        }
    }

    private mutating func select(typed: Bool) throws {
        if typed {
            guard try reader.readUnsignedLEB32() == 1 else { throw Failure.invalidSelectArity }
            let type = try reader.readValueType()
            try type.checkTypeIndex(count: context.types.count)
            try pop(.i32)
            try pop(type)
            try pop(type)
            try push(type)
        } else {
            try pop(.i32)
            let right = try pop()
            let left = try pop()
            if let left, let right, left != right { throw Failure.typeMismatch }
            let type = left ?? right
            if case .reference = type { throw Failure.typeMismatch }
            try push(type)
        }
    }

    private mutating func numeric(_ opcode: UInt8) throws {
        switch opcode {
        case 0x45, 0x67...0x69, 0xc0...0xc1: try unary(.i32, .i32)
        case 0x46...0x4f: try binary(.i32, .i32)
        case 0x50, 0xa7: try unary(.i64, .i32)
        case 0x51...0x5a: try binary(.i64, .i32)
        case 0x5b...0x60: try binary(.f32, .i32)
        case 0x61...0x66: try binary(.f64, .i32)
        case 0x6a...0x78: try binary(.i32, .i32)
        case 0x79...0x7b, 0xc2...0xc4: try unary(.i64, .i64)
        case 0x7c...0x8a: try binary(.i64, .i64)
        case 0x8b...0x91: try unary(.f32, .f32)
        case 0x92...0x98: try binary(.f32, .f32)
        case 0x99...0x9f: try unary(.f64, .f64)
        case 0xa0...0xa6: try binary(.f64, .f64)
        case 0xa8, 0xa9, 0xbc: try unary(.f32, .i32)
        case 0xaa, 0xab: try unary(.f64, .i32)
        case 0xac, 0xad: try unary(.i32, .i64)
        case 0xae, 0xaf: try unary(.f32, .i64)
        case 0xb0, 0xb1, 0xbd: try unary(.f64, .i64)
        case 0xb2, 0xb3, 0xbe: try unary(.i32, .f32)
        case 0xb4, 0xb5: try unary(.i64, .f32)
        case 0xb6: try unary(.f64, .f32)
        case 0xb7, 0xb8: try unary(.i32, .f64)
        case 0xb9, 0xba, 0xbf: try unary(.i64, .f64)
        case 0xbb: try unary(.f32, .f64)
        default: throw Failure.unsupportedInstruction(opcode: opcode, offset: reader.offset - 1)
        }
    }

    mutating func unary(_ input: Value, _ output: Value) throws {
        try pop(input)
        try push(output)
    }

    private mutating func binary(_ input: Value, _ output: Value) throws {
        try pop(input)
        try unary(input, output)
    }
}
