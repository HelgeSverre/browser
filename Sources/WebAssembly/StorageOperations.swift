extension Array where Element == WebAssemblyValue {
    mutating func popAddress() throws -> Int {
        Int(UInt32(bitPattern: try popI32()))
    }

    mutating func popReference() throws -> WebAssemblyValue {
        guard let value = popLast(), case .reference = value.type else { throw WebAssemblyTrap.typeMismatch }
        return value
    }
}

// Addresses and lengths are unsigned i32s. Keep effective addresses and range
// arithmetic in the host's wider integer type, including for empty transfers.
func checkRange(_ start: Int, count: Int, size: Int, trap: WebAssemblyTrap) throws {
    guard start >= 0, count >= 0, count <= size, start <= size - count else { throw trap }
}

extension WebAssemblyLimits {
    func matches(current: Int, maximum: Int?) -> Bool {
        guard current >= minimum else { return false }
        guard let required = self.maximum else { return true }
        return maximum.map { $0 <= required } ?? false
    }
}

extension WebAssemblyExecutionBudget {
    // Charge the whole operation before writing. Poll cancellation between
    // chunks, traversing from the end for a copy to a higher address.
    mutating func transfer(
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
