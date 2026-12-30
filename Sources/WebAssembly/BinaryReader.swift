struct BinaryReader {
    let bytes: [UInt8]
    var offset: Int
    let end: Int

    let isCancelled: @Sendable () -> Bool

    init(bytes: [UInt8], range: Range<Int>, isCancelled: @escaping @Sendable () -> Bool = { false }) {
        self.isCancelled = isCancelled
        self.bytes = bytes
        offset = range.lowerBound
        end = range.upperBound
    }
    var isAtEnd: Bool { offset == end }
    var remaining: Int { end - offset }

    mutating func readByte(or error: WebAssemblyBinaryError) throws -> UInt8 {
        guard offset < end else { throw error }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func readUnsignedLEB32(or truncated: WebAssemblyBinaryError = .truncatedSectionContents) throws
        -> UInt32
    {
        try readUnsignedLEB(
            truncated: truncated,
            overflow: .unsignedLEB32Overflow,
            tooLong: .unsignedLEB32TooLong
        )
    }

    mutating func readUnsignedLEB64(or truncated: WebAssemblyBinaryError) throws -> UInt64 {
        try readUnsignedLEB(
            truncated: truncated,
            overflow: .unsignedLEB64Overflow,
            tooLong: .unsignedLEB64TooLong
        )
    }

    mutating func readSignedLEB32(or truncated: WebAssemblyBinaryError) throws -> Int32 {
        Int32(truncatingIfNeeded: try readSignedLEB(bitWidth: 32, truncated: truncated))
    }

    mutating func readSignedLEB64(or truncated: WebAssemblyBinaryError) throws -> Int64 {
        Int64(bitPattern: try readSignedLEB(bitWidth: 64, truncated: truncated))
    }

    private mutating func readUnsignedLEB<T: FixedWidthInteger & UnsignedInteger>(
        truncated: WebAssemblyBinaryError,
        overflow: WebAssemblyBinaryError,
        tooLong: WebAssemblyBinaryError
    ) throws -> T {
        var value: T = 0
        for shift in stride(from: 0, to: T.bitWidth, by: 7) {
            let byte = try readByte(or: truncated)
            let payload = T(byte & 0x7f)
            guard payload <= T.max >> shift else { throw overflow }
            value |= payload << shift
            if byte & 0x80 == 0 { return value }
        }
        throw tooLong
    }

    private mutating func readSignedLEB(bitWidth: Int, truncated: WebAssemblyBinaryError) throws -> UInt64 {
        let maximumBytes = (bitWidth + 6) / 7
        var value: UInt64 = 0
        for index in 0..<maximumBytes {
            let byte = try readByte(or: truncated)
            let payload = UInt64(byte & 0x7f)
            let shift = index * 7
            let remainingBits = bitWidth - shift
            if index == maximumBytes - 1 {
                let significantBits = UInt64(remainingBits)
                let signBit = UInt64(1) << (significantBits - 1)
                let unusedMask = UInt64(0x7f) & ~((UInt64(1) << significantBits) - 1)
                guard payload & unusedMask == (payload & signBit == 0 ? 0 : unusedMask) else {
                    throw WebAssemblyBinaryError.invalidConstantExpression
                }
            }
            value |= payload << shift
            if byte & 0x80 != 0 {
                guard index != maximumBytes - 1 else {
                    throw WebAssemblyBinaryError.invalidConstantExpression
                }
                continue
            }
            if index == maximumBytes - 1 {
                let signBit = UInt64(1) << UInt64(remainingBits - 1)
                if value & signBit != 0, bitWidth < 64 {
                    value |= ~UInt64(0) << UInt64(bitWidth)
                }
            } else if byte & 0x40 != 0 {
                value |= ~UInt64(0) << UInt64((index + 1) * 7)
            }
            return value
        }
        preconditionFailure("The fixed loop always returns or throws")
    }

    mutating func readVector<Element>(
        limits: WebAssemblyDecodingLimits,
        element: (inout BinaryReader) throws -> Element
    ) throws -> [Element] {
        let count = Int(try readUnsignedLEB32(or: .truncatedSectionContents))
        guard count <= limits.maximumVectorLength else {
            throw WebAssemblyBinaryError.vectorLengthExceedsLimit(
                actual: count,
                limit: limits.maximumVectorLength
            )
        }
        // Each encoded vector item consumes at least one byte. Check the
        // remaining section before reserving storage from the declared count.
        guard count <= remaining else { throw WebAssemblyBinaryError.truncatedSectionContents }
        var elements: [Element] = []
        elements.reserveCapacity(count)
        for index in 0..<count {
            if index.isMultiple(of: 1024), isCancelled() { throw CancellationError() }
            elements.append(try element(&self))
        }
        return elements
    }

    mutating func readName(limits: WebAssemblyDecodingLimits) throws -> String {
        let count = Int(try readUnsignedLEB32(or: .truncatedSectionContents))
        guard count <= limits.maximumNameByteLength else {
            throw WebAssemblyBinaryError.nameByteLengthExceedsLimit(
                actual: count,
                limit: limits.maximumNameByteLength
            )
        }
        guard count <= remaining else { throw WebAssemblyBinaryError.truncatedSectionContents }
        let range = offset..<(offset + count)
        offset = range.upperBound
        guard let name = String(validating: bytes[range], as: UTF8.self) else {
            throw WebAssemblyBinaryError.invalidUTF8Name
        }
        return name
    }

    mutating func readFunctionType(limits: WebAssemblyDecodingLimits) throws -> WebAssemblyFunctionType {
        let parameters = try readVector(limits: limits) { try $0.readValueType() }
        let results = try readVector(limits: limits) { try $0.readValueType() }
        return WebAssemblyFunctionType(parameters: parameters, results: results)
    }

    mutating func readValueType(firstByte: UInt8? = nil) throws -> WebAssemblyValueType {
        let byte = try firstByte ?? readByte(or: .truncatedSectionContents)
        switch byte {
        case 0x7f: return .i32
        case 0x7e: return .i64
        case 0x7d: return .f32
        case 0x7c: return .f64
        case 0x7b: return .v128
        case 0x63: return .reference(.init(isNullable: true, heapType: try readHeapType()))
        case 0x64: return .reference(.init(isNullable: false, heapType: try readHeapType()))
        default:
            guard let heap = Self.abstractHeapType(for: byte) else {
                throw WebAssemblyBinaryError.invalidValueType(byte)
            }
            return .reference(.init(isNullable: true, heapType: heap))
        }
    }

    mutating func readHeapType() throws -> WebAssemblyHeapType {
        let byte = try readByte(or: .truncatedSectionContents)
        if let heap = Self.abstractHeapType(for: byte) {
            return heap
        }
        let index = try readSignedLEB33(firstByte: byte)
        guard index >= 0, let value = UInt32(exactly: index) else {
            throw WebAssemblyBinaryError.invalidHeapType
        }
        return .indexed(value)
    }

    mutating func readSignedLEB33(firstByte: UInt8) throws -> Int64 {
        var value: Int64 = 0
        var byte = firstByte

        for index in 0..<5 {
            if index > 0 {
                byte = try readByte(or: .truncatedSectionContents)
            }
            value |= Int64(byte & 0x7f) << Int64(index * 7)
            guard byte & 0x80 == 0 else {
                if index == 4 {
                    throw WebAssemblyBinaryError.invalidHeapType
                }
                continue
            }

            let bitCount = index == 4 ? 33 : (index + 1) * 7
            let signBit: UInt8 = index == 4 ? 0x10 : 0x40
            if index == 4 {
                let unusedBits = byte & 0x60
                guard unusedBits == (byte & signBit == 0 ? 0 : 0x60) else {
                    throw WebAssemblyBinaryError.invalidHeapType
                }
            }
            if byte & signBit != 0 {
                value |= -1 << Int64(bitCount)
            }
            return value
        }

        preconditionFailure("The fixed loop always returns or throws")
    }

    private mutating func readLimits(flags: UInt8, allowedMask: UInt8) throws -> WebAssemblyLimits {
        let isShared = flags & 0x02 != 0
        guard flags & ~allowedMask == 0, !isShared || (flags & 0x01 != 0) else {
            throw WebAssemblyBinaryError.invalidLimitsFlags(flags)
        }
        let minimum = try readUnsignedLEB64(or: .truncatedSectionContents)
        let maximum = flags & 1 == 1 ? try readUnsignedLEB64(or: .truncatedSectionContents) : nil
        return WebAssemblyLimits(
            minimum: minimum,
            maximum: maximum,
            uses64BitAddresses: flags & 4 != 0,
            isShared: isShared
        )
    }

    mutating func readTableType() throws -> WebAssemblyTableType {
        guard case .reference(let element) = try readValueType() else {
            throw WebAssemblyBinaryError.invalidTableElementType
        }
        let flags = try readByte(or: .truncatedSectionContents)
        return WebAssemblyTableType(element: element, limits: try readLimits(flags: flags, allowedMask: 0x05))
    }

    mutating func readMemoryType() throws -> WebAssemblyMemoryType {
        let flags = try readByte(or: .truncatedSectionContents)
        let limits = try readLimits(flags: flags, allowedMask: 0x0f)
        // The optional exponent follows both bounds. Check before shifting.
        let exponent = flags & 8 == 0 ? 16 : try readUnsignedLEB32(or: .truncatedSectionContents)
        guard exponent == 0 || exponent == 16 else { throw WebAssemblyBinaryError.invalidLimitRange }
        return WebAssemblyMemoryType(limits: limits, pageSize: 1 << exponent)
    }

    mutating func readGlobalType() throws -> WebAssemblyGlobalType {
        let value = try readValueType()
        let mutability = try readByte(or: .truncatedSectionContents)
        guard mutability == 0 || mutability == 1 else {
            throw WebAssemblyBinaryError.invalidMutability(mutability)
        }
        return .init(value: value, isMutable: mutability == 1)
    }

    mutating func readImport(limits: WebAssemblyDecodingLimits) throws -> WebAssemblyImport {
        let module = try readName(limits: limits)
        let name = try readName(limits: limits)
        let kind = try readByte(or: .truncatedSectionContents)
        let descriptor: WebAssemblyImportDescriptor
        switch kind {
        case 0: descriptor = .function(typeIndex: try readUnsignedLEB32(or: .truncatedSectionContents))
        case 1: descriptor = .table(try readTableType())
        case 2: descriptor = .memory(try readMemoryType())
        case 3: descriptor = .global(try readGlobalType())
        case 4:
            let attribute = try readByte(or: .truncatedSectionContents)
            guard attribute == 0 else { throw WebAssemblyBinaryError.invalidTagAttribute(attribute) }
            descriptor = .tag(typeIndex: try readUnsignedLEB32(or: .truncatedSectionContents))
        default: throw WebAssemblyBinaryError.unknownImportKind(kind)
        }
        return WebAssemblyImport(module: module, name: name, descriptor: descriptor)
    }

    mutating func readExport(limits: WebAssemblyDecodingLimits) throws -> WebAssemblyExport {
        let name = try readName(limits: limits)
        let kind = try readByte(or: .truncatedSectionContents)
        let index = try readUnsignedLEB32(or: .truncatedSectionContents)
        let descriptor: WebAssemblyExportDescriptor
        switch kind {
        case 0: descriptor = .function(index: index)
        case 1: descriptor = .table(index: index)
        case 2: descriptor = .memory(index: index)
        case 3: descriptor = .global(index: index)
        case 4: descriptor = .tag(index: index)
        default: throw WebAssemblyBinaryError.unknownExportKind(kind)
        }
        return WebAssemblyExport(name: name, descriptor: descriptor)
    }

    private static func abstractHeapType(for byte: UInt8) -> WebAssemblyHeapType? {
        switch byte {
        case 0x69: .exception
        case 0x6a: .array
        case 0x6b: .structure
        case 0x6c: .i31
        case 0x6d: .equality
        case 0x6e: .any
        case 0x6f: .external
        case 0x70: .function
        case 0x71: WebAssemblyHeapType.none
        case 0x72: .noExternal
        case 0x73: .noFunction
        case 0x74: .noException
        default: nil
        }
    }
}
