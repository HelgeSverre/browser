/// A linear memory shared by reference across imports and exports.
public final class WebAssemblyMemoryInstance {
    public static let pageSize = 65_536
    public let pageSize: Int
    static func maximumPages(wide: Bool, pageSize: Int) -> UInt64 {
        // For byte pages the count itself must fit the memory's address type.
        if pageSize == 1 { return wide ? UInt64.max : UInt64(UInt32.max) }
        return wide ? 1 << 48 : 1 << 16
    }
    package let uses64BitAddresses: Bool
    public let isShared: Bool
    private static let zeroBlock = [UInt8](repeating: 0, count: 4096)
    public let maximum: UInt64?
    public var pages: Int { bytes.count / pageSize }
    var byteCount: Int { bytes.count }
    private let capacity: Int
    private let fuel: Int?
    private var bytes: [UInt8] = []
    private weak var currentView: FixedView?

    /// A fixed view keeps the memory alive until successful growth revokes it.
    /// The reverse reference is weak so dropping all views never pins the memory.
    package final class FixedView {
        fileprivate var memory: WebAssemblyMemoryInstance?
        package var byteLength: Int? { memory?.bytes.count }

        package func withBytes<Result>(_ access: (inout [UInt8]) throws -> Result) rethrows -> Result? {
            guard let memory else { return nil }
            return try access(&memory.bytes)
        }
    }

    package func fixedView() -> FixedView {
        if let currentView { return currentView }
        let view = FixedView()
        view.memory = self
        currentView = view
        return view
    }

    public convenience init(
        minimum: Int,
        maximum: Int? = nil,
        limits: WebAssemblyExecutionLimits = .init(),
        uses64BitAddresses: Bool = false,
        isShared: Bool = false,
        pageSize: Int = WebAssemblyMemoryInstance.pageSize
    ) throws {
        guard maximum.map({ $0 >= 0 }) ?? true else { throw WebAssemblyLinkError.resourceLimit }
        try self.init(
            minimum: minimum,
            declaredMaximum: maximum.map(UInt64.init),
            limits: limits,
            uses64BitAddresses: uses64BitAddresses,
            isShared: isShared,
            pageSize: pageSize
        )
    }

    package convenience init(
        minimum: Int,
        declaredMaximum maximum: UInt64?,
        limits: WebAssemblyExecutionLimits,
        uses64BitAddresses: Bool,
        isShared: Bool = false,
        pageSize: Int
    ) throws {
        let budget = WebAssemblyExecutionBudget(fuel: limits.fuel) { false }
        try self.init(
            minimum: minimum,
            maximum: maximum,
            limits: limits,
            uses64BitAddresses: uses64BitAddresses,
            isShared: isShared,
            pageSize: pageSize,
            budget: budget
        )
    }

    init(
        minimum: Int,
        maximum: UInt64?,
        limits: WebAssemblyExecutionLimits,
        uses64BitAddresses: Bool,
        isShared: Bool = false,
        pageSize: Int,
        budget: WebAssemblyExecutionBudget
    ) throws {
        let byteBudget = limits.memoryByteBudget
        guard byteBudget >= 0, pageSize == 1 || pageSize == Self.pageSize else {
            throw WebAssemblyLinkError.resourceLimit
        }
        self.pageSize = pageSize
        self.maximum = maximum
        self.uses64BitAddresses = uses64BitAddresses
        self.isShared = isShared
        let pageLimit = Self.maximumPages(wide: uses64BitAddresses, pageSize: pageSize)
        fuel = limits.fuel
        // Keep the declared bound for import matching even if the host cannot allocate it.
        capacity = min(byteBudget / pageSize, Int(clamping: maximum ?? pageLimit))
        guard !isShared || maximum != nil, minimum >= 0, (maximum ?? 0) <= pageLimit, minimum <= capacity
        else {
            throw WebAssemblyLinkError.resourceLimit
        }
        _ = try grow(minimum, limit: capacity, budget: budget)
    }

    public func read(at offset: Int, count: Int) throws -> [UInt8] {
        try check(offset, count)
        return Array(bytes[offset..<(offset + count)])
    }

    public func write(_ values: [UInt8], at offset: Int) throws {
        try check(offset, values.count)
        bytes.replaceSubrange(offset..<(offset + values.count), with: values)
    }

    private func check(_ start: Int, _ count: Int) throws {
        try checkRange(start, count: count, size: bytes.count, trap: .memoryOutOfBounds)
    }

    func checkAligned(_ start: Int, count: Int) throws {
        try check(start, count)
        guard start & (count - 1) == 0 else { throw WebAssemblyTrap.memoryOutOfBounds }
    }

    func loadAligned<T: FixedWidthInteger>(_ type: T.Type, at address: Int) throws -> T {
        try checkAligned(address, count: MemoryLayout<T>.size)
        return bytes.withUnsafeBytes {
            T(littleEndian: $0.loadUnaligned(fromByteOffset: address, as: type))
        }
    }

    func storeAligned<T: FixedWidthInteger>(_ value: T, at address: Int) throws {
        try checkAligned(address, count: MemoryLayout<T>.size)
        bytes.withUnsafeMutableBytes {
            $0.storeBytes(of: value.littleEndian, toByteOffset: address, as: T.self)
        }
    }

    public func grow(_ delta: Int) throws -> Int {
        let budget = WebAssemblyExecutionBudget(fuel: fuel) { Task.isCancelled }
        return try grow(delta, limit: capacity, budget: budget)
    }

    func grow(_ delta: Int, limit: Int, budget: WebAssemblyExecutionBudget) throws -> Int {
        let oldSize = pages
        guard delta >= 0, delta <= min(limit, capacity) - oldSize else { return -1 }
        do {
            try budget.transfer(delta * pageSize, chunkSize: Self.zeroBlock.count) { range in
                bytes.append(contentsOf: Self.zeroBlock.prefix(range.count))
            }
        } catch {
            bytes.removeLast(bytes.count - oldSize * pageSize)
            throw error
        }
        currentView?.memory = nil
        currentView = nil
        return oldSize
    }

    func initialize(
        at destination: Int,
        from data: ArraySlice<UInt8>,
        source: Int,
        count: Int,
        budget: WebAssemblyExecutionBudget
    ) throws {
        try check(destination, count)
        try checkRange(source, count: count, size: data.count, trap: .memoryOutOfBounds)
        let start = data.startIndex + source
        try budget.transfer(count, chunkSize: 4096) { range in
            bytes.replaceSubrange(
                (destination + range.lowerBound)..<(destination + range.upperBound),
                with: data[(start + range.lowerBound)..<(start + range.upperBound)]
            )
        }
    }

    func copy(
        to destination: Int,
        from source: Int,
        sourceMemory: WebAssemblyMemoryInstance,
        count: Int,
        budget: WebAssemblyExecutionBudget
    ) throws {
        try check(destination, count)
        try sourceMemory.check(source, count)
        try budget.transfer(count, chunkSize: 4096, backwards: sourceMemory === self && destination > source)
        { range in
            let chunk = Array(sourceMemory.bytes[(source + range.lowerBound)..<(source + range.upperBound)])
            bytes.replaceSubrange(
                (destination + range.lowerBound)..<(destination + range.upperBound),
                with: chunk
            )
        }
    }

    func fill(
        at destination: Int,
        byte: UInt8,
        count: Int,
        budget: WebAssemblyExecutionBudget
    ) throws {
        try check(destination, count)
        try budget.transfer(count, chunkSize: 4096) { range in
            bytes.replaceSubrange(
                (destination + range.lowerBound)..<(destination + range.upperBound),
                with: repeatElement(byte, count: range.count)
            )
        }
    }

    @inline(__always)
    func withUnsafeMutableRawBytes<Result>(
        _ body: (UnsafeMutableRawPointer?, Int) throws -> Result
    ) rethrows -> Result {
        try bytes.withUnsafeMutableBufferPointer { buffer in
            try body(buffer.baseAddress.map(UnsafeMutableRawPointer.init), buffer.count)
        }
    }

    func access(_ opcode: UInt8, offset: UInt64, stack: inout [WebAssemblyValue]) throws {
        if opcode >= 0x36 {
            guard let value = stack.popLast() else { throw WebAssemblyTrap.typeMismatch }
            let address = try stack.popAddress(offset: offset)
            switch (opcode, value) {
            case (0x36, .i32(let bits)): try store(bits, at: address)
            case (0x37, .i64(let bits)): try store(bits, at: address)
            case (0x38, .f32(let bits)): try store(bits, at: address)
            case (0x39, .f64(let bits)): try store(bits, at: address)
            case (0x3a, .i32(let bits)): try store(UInt8(truncatingIfNeeded: bits), at: address)
            case (0x3b, .i32(let bits)): try store(UInt16(truncatingIfNeeded: bits), at: address)
            case (0x3c, .i64(let bits)): try store(UInt8(truncatingIfNeeded: bits), at: address)
            case (0x3d, .i64(let bits)): try store(UInt16(truncatingIfNeeded: bits), at: address)
            case (0x3e, .i64(let bits)): try store(UInt32(truncatingIfNeeded: bits), at: address)
            default: throw WebAssemblyTrap.typeMismatch
            }
            return
        }
        let address = try stack.popAddress(offset: offset)
        switch opcode {
        case 0x28: stack.append(.i32(try load(Int32.self, at: address)))
        case 0x29: stack.append(.i64(try load(Int64.self, at: address)))
        case 0x2a: stack.append(.f32(try load(UInt32.self, at: address)))
        case 0x2b: stack.append(.f64(try load(UInt64.self, at: address)))
        case 0x2c: stack.append(.i32(Int32(try load(Int8.self, at: address))))
        case 0x2d: stack.append(.i32(Int32(try load(UInt8.self, at: address))))
        case 0x2e: stack.append(.i32(Int32(try load(Int16.self, at: address))))
        case 0x2f: stack.append(.i32(Int32(try load(UInt16.self, at: address))))
        case 0x30: stack.append(.i64(Int64(try load(Int8.self, at: address))))
        case 0x31: stack.append(.i64(Int64(try load(UInt8.self, at: address))))
        case 0x32: stack.append(.i64(Int64(try load(Int16.self, at: address))))
        case 0x33: stack.append(.i64(Int64(try load(UInt16.self, at: address))))
        case 0x34: stack.append(.i64(Int64(try load(Int32.self, at: address))))
        case 0x35: stack.append(.i64(Int64(try load(UInt32.self, at: address))))
        default: throw WebAssemblyTrap.typeMismatch
        }
    }

    private func load<T: FixedWidthInteger>(_ type: T.Type, at address: Int) throws -> T {
        try check(address, MemoryLayout<T>.size)
        return bytes.withUnsafeBytes {
            T(littleEndian: $0.loadUnaligned(fromByteOffset: address, as: type))
        }
    }

    private func store<T: FixedWidthInteger>(_ value: T, at address: Int) throws {
        try check(address, MemoryLayout<T>.size)
        bytes.withUnsafeMutableBytes {
            $0.storeBytes(of: value.littleEndian, toByteOffset: address, as: T.self)
        }
    }
}

extension WebAssemblyMemoryInstance {
    func vectorAccess(_ op: UInt8, offset: UInt64, lane: Int, stack: inout [WebAssemblyValue]) throws {
        let input = op == 11 || (0x54...0x5b).contains(op) ? try stack.popVector() : 0
        let address = try stack.popAddress(offset: offset)
        let result: UInt128
        switch op {
        case 0: result = try load(UInt128.self, at: address)
        case 1...6:
            let bits = UInt128(try load(UInt64.self, at: address))
            let width = 8 << ((op - 1) / 2)
            result = .lanes(width * 2) { bits.lane(width, $0, signed: op & 1 == 1) }
        case 11: return try store(input, at: address)
        case 0x58...0x5b:
            let width = 8 << (op & 3)
            let x = input.lane(width, lane)
            switch width {
            case 8: return try store(UInt8(truncatingIfNeeded: x), at: address)
            case 16: return try store(UInt16(truncatingIfNeeded: x), at: address)
            case 32: return try store(UInt32(truncatingIfNeeded: x), at: address)
            default: return try store(x, at: address)
            }
        case 0x5c: result = UInt128(try load(UInt32.self, at: address))
        case 0x5d: result = UInt128(try load(UInt64.self, at: address))
        default:
            let width = 8 << (op < 11 ? op - 7 : op & 3)
            let x: Int64
            switch width {
            case 8: x = Int64(try load(UInt8.self, at: address))
            case 16: x = Int64(try load(UInt16.self, at: address))
            case 32: x = Int64(try load(UInt32.self, at: address))
            default: x = try load(Int64.self, at: address)
            }
            result = op < 11 ? .lanes(width) { _ in x } : input.replacing(width, lane, with: x)
        }
        stack.append(.v128(result))
    }
}
