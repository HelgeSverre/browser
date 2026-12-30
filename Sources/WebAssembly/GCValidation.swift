/// Decoded GC operators. Index is the type immediate and auxiliary denotes a
/// field, segment, fixed length, second type or branch depth as applicable.
public struct GCOperation: Sendable, Equatable {
    let opcode: UInt32
    var index: UInt32 = 0
    var auxiliary: UInt32 = 0
    var target: WebAssemblyValueType = .i32
    var source: WebAssemblyValueType = .i32
}

extension BinaryReader {
    mutating func gcOperation() throws -> GCOperation {
        let offset = self.offset
        let code = try readUnsignedLEB32()
        var op = GCOperation(opcode: code)
        switch code {
        case 0...14, 16...19:
            op.index = try readUnsignedLEB32()
            switch code {
            case 2...5, 8...10, 17...19: op.auxiliary = try readUnsignedLEB32()
            default: break
            }
        case 15, 26...30: break
        case 20...23: op.target = .ref(try readHeapType(), nullable: code & 1 != 0)
        case 24, 25:
            let flags = try readByte(or: .truncatedSectionContents)
            guard flags < 4 else { throw WebAssemblyValidationError.typeMismatch }
            op.auxiliary = try readUnsignedLEB32()
            op.source = .ref(try readHeapType(), nullable: flags & 1 != 0)
            op.target = .ref(try readHeapType(), nullable: flags & 2 != 0)
        default: throw WebAssemblyValidationError.unsupportedExtendedInstruction(opcode: code, offset: offset)
        }
        return op
    }
}

extension GCOperation {
    typealias Value = WebAssemblyValueType
    func definition(in types: [GCType], kind: WebAssemblyHeapType) throws -> GCType {
        guard index < types.count, types[Int(index)].kind == kind else {
            throw WebAssemblyBinaryError.invalidTypeIndex(index)
        }
        return types[Int(index)]
    }
    // The same constructors can appear in initializers and function bodies.
    func constructor(_ types: [GCType], pop: (Value) throws -> Void) throws -> Value {
        switch opcode {
        case 0, 1:
            let type = try definition(in: types, kind: .structure)
            guard type.descriptor == nil else { throw WebAssemblyValidationError.typeMismatch }
            for field in type.fields.reversed() {
                if opcode == 0 {
                    try pop(field.value)
                } else if !field.value.defaultable {
                    throw WebAssemblyValidationError.typeMismatch
                }
            }
        case 6...8:
            let field = try definition(in: types, kind: .array).fields[0]
            if opcode != 8 { try pop(.i32) }
            if opcode == 7 {
                guard field.value.defaultable else { throw WebAssemblyValidationError.typeMismatch }
            } else {
                for _ in 0..<(opcode == 8 ? auxiliary : 1) { try pop(field.value) }
            }
        case 26:
            try pop(.nullable(.external))
            return .nullable(.any)
        case 27:
            try pop(.nullable(.any))
            return .nullable(.external)
        case 28:
            try pop(.i32)
            return .ref(.i31)
        default: throw WebAssemblyBinaryError.invalidConstantExpression
        }
        return .ref(.indexed(index))
    }
}

extension InstructionValidator {
    mutating func referenceOperand() throws -> WebAssemblyReferenceType? {
        guard let type = try pop() else { return nil }
        guard case .reference(let ref) = type else { throw Failure.typeMismatch }
        return ref
    }

    mutating func referenceInstruction(_ opcode: UInt8) throws -> Instruction {
        switch opcode {
        case 0x14, 0x15:
            let index = try reader.readUnsignedLEB32()
            let signature = try context.type(index)
            try pop(.nullable(.indexed(index)))
            try call(signature, tail: opcode == 0x15)
            return .callReference(tail: opcode == 0x15)
        case 0xd3:
            try pop(.nullable(.equality))
            try pop(.nullable(.equality))
            try push(.i32)
            return .referenceEqual
        case 0xd4:
            let ref = try referenceOperand()
            try push(.ref(ref?.heapType ?? .bottomReference))
            return .nonNull
        default:
            let depth = try reader.readUnsignedLEB32()
            let ref = try referenceOperand()
            let nonnull = Value.ref(ref?.heapType ?? .bottomReference)
            var types = try label(depth)
            if opcode == 0xd6 {
                guard let target = types.popLast(), case .reference = target else {
                    throw Failure.typeMismatch
                }
                if !context.definitions.accepts(target, nonnull) { throw Failure.typeMismatch }
            }
            try consume(types)
            try produce(types)
            if opcode == 0xd5 { try push(nonnull) }
            return .branchNull(depth, whenNull: opcode == 0xd5)
        }
    }

    mutating func gcInstruction() throws -> Instruction {
        let op = try reader.gcOperation()
        let types = context.definitions
        let address = Value.nullable(.indexed(op.index))
        switch op.opcode {
        case 26, 27:
            let input = try referenceOperand()
            let expected: WebAssemblyHeapType = op.opcode == 26 ? .external : .any
            if let input, input.heapType != .bottomReference, !types.subtype(input.heapType, expected) {
                throw Failure.typeMismatch
            }
            try push(.ref(op.opcode == 26 ? .any : .external, nullable: input?.isNullable ?? false))
        case 0, 1, 6...8, 28:
            if op.opcode == 8 {
                try charge(Int(op.auxiliary))
                if controls.last!.unreachable && op.auxiliary > operands.count - controls.last!.height {
                    let field = try op.definition(in: types, kind: .array).fields[0]
                    while operands.count > controls.last!.height { try pop(field.value) }
                    try push(.ref(.indexed(op.index)))
                    return .gc(op)
                }
            }
            let result = try op.constructor(types) { try pop($0) }
            try push(result)
        case 2...5:
            let fields = try op.definition(in: types, kind: .structure).fields
            guard op.auxiliary < fields.count else { throw Failure.typeMismatch }
            let field = fields[Int(op.auxiliary)]
            if op.opcode == 5 {
                guard field.mutable else { throw Failure.typeMismatch }
                try pop(field.value)
            }
            try pop(address)
            if op.opcode != 5 {
                guard (op.opcode == 2) == (field.packed == nil) else { throw Failure.typeMismatch }
                try push(field.value)
            }
        case 15:
            try pop(.nullable(.array))
            try push(.i32)
        case 9...14, 16...19:
            let field = try op.definition(in: types, kind: .array).fields[0]
            if op.opcode >= 14 && !field.mutable { throw Failure.typeMismatch }
            switch op.opcode {
            case 9, 10, 18, 19:
                if op.opcode == 9 || op.opcode == 18 {
                    guard let count = context.dataCount, op.auxiliary < count, field.width != nil else {
                        throw Failure.typeMismatch
                    }
                } else {
                    guard op.auxiliary < context.elements.count,
                        types.accepts(field.value, .reference(context.elements[Int(op.auxiliary)].type))
                    else { throw Failure.typeMismatch }
                }
                try pop(.i32)
                try pop(.i32)
                if op.opcode >= 18 {
                    try pop(.i32)
                    try pop(address)
                } else {
                    try push(.ref(.indexed(op.index)))
                }
            case 11...13:
                guard (op.opcode == 11) == (field.packed == nil) else { throw Failure.typeMismatch }
                try pop(.i32)
                try pop(address)
                try push(field.value)
            case 17:
                guard op.auxiliary < types.count, types[Int(op.auxiliary)].kind == .array else {
                    throw Failure.typeMismatch
                }
                let src = types[Int(op.auxiliary)].fields[0]
                guard field.packed == src.packed, types.accepts(field.value, src.value) else {
                    throw Failure.typeMismatch
                }
                try pop(.i32)
                try pop(.i32)
                try pop(.nullable(.indexed(op.auxiliary)))
                try pop(.i32)
                try pop(address)
            default:
                if op.opcode == 16 { try pop(.i32) }
                try pop(field.value)
                try pop(.i32)
                try pop(address)
            }
        case 20...23:
            try op.target.checkTypeIndex(count: types.count)
            guard case .reference(let target) = op.target else { throw Failure.typeMismatch }
            try pop(.nullable(types.top(target.heapType)))
            try push(op.opcode < 22 ? .i32 : op.target)
        case 24, 25:
            try op.source.checkTypeIndex(count: types.count)
            try op.target.checkTypeIndex(count: types.count)
            guard types.accepts(op.source, op.target), case .reference(let ref) = op.source else {
                throw Failure.typeMismatch
            }
            let difference = op.target.defaultable ? Value.ref(ref.heapType) : op.source
            var args = try label(op.auxiliary)
            guard let last = args.popLast(), types.accepts(last, op.opcode == 24 ? op.target : difference)
            else { throw Failure.typeMismatch }
            try pop(op.source)
            try consume(args)
            try produce(args)
            try push(op.opcode == 24 ? difference : op.target)
        default:
            try pop(.nullable(.i31))
            try push(.i32)
        }
        return .gc(op)
    }
}
