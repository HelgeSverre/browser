extension WebAssemblyValue {
    // Values beyond the host index range exceed every backing store. Preserve that
    // fact for bounds checks and for grow, which must return -1 instead of trapping.
    func address() throws -> Int {
        switch self {
        case .i32(let n): return Int(UInt32(bitPattern: n))
        case .i64(let n): return Int(clamping: UInt64(bitPattern: n))
        default: throw WebAssemblyTrap.typeMismatch
        }
    }
    static func size(_ n: Int, wide: Bool) -> Self {
        wide ? .i64(Int64(n)) : .i32(Int32(truncatingIfNeeded: n))
    }
}

extension Array where Element == WebAssemblyValue {
    mutating func popAddress(offset: UInt64 = 0) throws -> Int {
        guard let value = popLast() else { throw WebAssemblyTrap.typeMismatch }
        let base = try value.address()
        guard offset <= Int.max - base else { throw WebAssemblyTrap.memoryOutOfBounds }
        return base + Int(offset)
    }

    mutating func popReference() throws -> WebAssemblyValue {
        guard let value = popLast(), case .reference = value.type else { throw WebAssemblyTrap.typeMismatch }
        return value
    }
}

// Check by subtraction so even oversized unsigned addresses cannot wrap.
func checkRange(_ start: Int, count: Int, size: Int, trap: WebAssemblyTrap) throws {
    guard start >= 0, count >= 0, count <= size, start <= size - count else { throw trap }
}

extension WebAssemblyLimits {
    func matches(current: Int, maximum: UInt64?) -> Bool {
        guard current >= minimum else { return false }
        guard let required = self.maximum else { return true }
        return maximum.map { $0 <= required } ?? false
    }
}

extension WebAssemblyExecutionBudget {
    // Charge the whole operation before writing. Poll cancellation between
    // chunks, traversing from the end for a copy to a higher address.
    func transfer(
        _ count: Int,
        chunkSize: Int,
        backwards: Bool = false,
        _ apply: (Range<Int>) throws -> Void
    ) throws {
        try consume((count + chunkSize - 1) / chunkSize)
        for start in stride(from: 0, to: count, by: chunkSize) {
            if start > 0 { try consume(0) }
            let end = min(start + chunkSize, count)
            try apply(backwards ? (count - end)..<(count - start) : start..<end)
        }
    }
}
