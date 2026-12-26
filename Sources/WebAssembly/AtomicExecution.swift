extension WebAssemblyMemoryInstance {
    static func atomicOperandTypes(
        for opcode: UInt8,
        addressType: WebAssemblyValueType
    ) -> [WebAssemblyValueType] {
        switch opcode {
        case 0x00:
            [addressType, .i32]
        case 0x01:
            [addressType, .i32, .i64]
        case 0x02:
            [addressType, .i64, .i64]
        case 0x03:
            []
        case 0x10...0x4e:
            atomicMemoryOperandTypes(opcode: opcode, addressType: addressType)
        default:
            []
        }
    }

    private static func atomicMemoryOperandTypes(
        opcode: UInt8,
        addressType: WebAssemblyValueType
    ) -> [WebAssemblyValueType] {
        let group = (opcode - 0x10) / 7
        let variant = (opcode - 0x10) % 7
        let valueType: WebAssemblyValueType = (variant == 1 || variant >= 4) ? .i64 : .i32
        switch group {
        case 0: return [addressType]
        case 1, 2...7: return [addressType, valueType]
        case 8: return [addressType, valueType, valueType]
        default: return []
        }
    }

    func atomicAccess(_ opcode: UInt8, offset: UInt64, stack: inout [WebAssemblyValue]) throws {
        switch opcode {
        case 0x00:
            // memory.atomic.notify
            _ = try stack.popI32()
            let address = try stack.popAddress(offset: offset)
            try checkAligned(address, count: 4)
            // Single-threaded execution has no blocked waiters; unshared memory also returns 0.
            stack.append(.i32(0))
        case 0x01:
            // memory.atomic.wait32
            _ = try stack.popI64()
            let expected = try stack.popI32()
            let address = try stack.popAddress(offset: offset)
            try checkAligned(address, count: 4)
            guard isShared else { throw WebAssemblyTrap.unreachable }
            let current = try loadAligned(Int32.self, at: address)
            stack.append(.i32(current == expected ? 2 : 1))
        case 0x02:
            // memory.atomic.wait64
            _ = try stack.popI64()
            let expected = try stack.popI64()
            let address = try stack.popAddress(offset: offset)
            try checkAligned(address, count: 8)
            guard isShared else { throw WebAssemblyTrap.unreachable }
            let current = try loadAligned(Int64.self, at: address)
            stack.append(.i32(current == expected ? 2 : 1))
        case 0x03:
            // atomic.fence (sequentially consistent barrier; no-op in single-threaded interpreter)
            return
        case 0x10...0x4e:
            try atomicMemoryOp(opcode, offset: offset, stack: &stack)
        default:
            throw WebAssemblyTrap.typeMismatch
        }
    }

    private func atomicMemoryOp(_ opcode: UInt8, offset: UInt64, stack: inout [WebAssemblyValue]) throws {
        let group = (opcode - 0x10) / 7
        let variant = (opcode - 0x10) % 7
        let isI64 = variant == 1 || variant >= 4
        let width: Int
        switch variant {
        case 0, 6: width = 4
        case 1: width = 8
        case 2, 4: width = 1
        default: width = 2
        }

        switch group {
        case 0:
            let address = try stack.popAddress(offset: offset)
            let loaded = try loadAtomicUnsigned(width: width, at: address)
            Self.pushAtomicUnsigned(loaded, isI64: isI64, to: &stack)
        case 1:
            let value = try Self.popAtomicUnsigned(isI64: isI64, from: &stack)
            let address = try stack.popAddress(offset: offset)
            try storeAtomicUnsigned(value, width: width, at: address)
        case 2...7:
            let operand = try Self.popAtomicUnsigned(isI64: isI64, from: &stack)
            let address = try stack.popAddress(offset: offset)
            let old = try loadAtomicUnsigned(width: width, at: address)
            let next: UInt64
            switch group {
            case 2: next = old &+ operand
            case 3: next = old &- operand
            case 4: next = old & operand
            case 5: next = old | operand
            case 6: next = old ^ operand
            default: next = operand
            }
            try storeAtomicUnsigned(next, width: width, at: address)
            Self.pushAtomicUnsigned(old, isI64: isI64, to: &stack)
        case 8:
            let replacement = try Self.popAtomicUnsigned(isI64: isI64, from: &stack)
            let expected = try Self.popAtomicUnsigned(isI64: isI64, from: &stack)
            let address = try stack.popAddress(offset: offset)
            let old = try loadAtomicUnsigned(width: width, at: address)
            let mask: UInt64 = width == 8 ? ~UInt64(0) : (UInt64(1) << (width * 8)) - 1
            if old == (expected & mask) {
                try storeAtomicUnsigned(replacement, width: width, at: address)
            }
            Self.pushAtomicUnsigned(old, isI64: isI64, to: &stack)
        default:
            throw WebAssemblyTrap.typeMismatch
        }
    }

    private func loadAtomicUnsigned(width: Int, at address: Int) throws -> UInt64 {
        switch width {
        case 1: UInt64(try loadAligned(UInt8.self, at: address))
        case 2: UInt64(try loadAligned(UInt16.self, at: address))
        case 4: UInt64(try loadAligned(UInt32.self, at: address))
        default: try loadAligned(UInt64.self, at: address)
        }
    }

    private func storeAtomicUnsigned(_ value: UInt64, width: Int, at address: Int) throws {
        switch width {
        case 1: try storeAligned(UInt8(truncatingIfNeeded: value), at: address)
        case 2: try storeAligned(UInt16(truncatingIfNeeded: value), at: address)
        case 4: try storeAligned(UInt32(truncatingIfNeeded: value), at: address)
        default: try storeAligned(value, at: address)
        }
    }

    private static func popAtomicUnsigned(isI64: Bool, from stack: inout [WebAssemblyValue]) throws -> UInt64
    {
        if isI64 {
            UInt64(bitPattern: try stack.popI64())
        } else {
            UInt64(UInt32(bitPattern: try stack.popI32()))
        }
    }

    private static func pushAtomicUnsigned(
        _ value: UInt64,
        isI64: Bool,
        to stack: inout [WebAssemblyValue]
    ) {
        if isI64 {
            stack.append(.i64(Int64(bitPattern: value)))
        } else {
            stack.append(.i32(Int32(truncatingIfNeeded: value)))
        }
    }
}
