public struct WebAssemblyGlobal: Sendable, Equatable {
    public let type: WebAssemblyGlobalType
    public let initializer: WebAssemblyConstantExpression
}

public enum WebAssemblyConstantExpression: Sendable, Equatable {
    case i32(Int32)
    case i64(Int64)
    case f32(UInt32)
    case f64(UInt64)
    case globalGet(UInt32)
    case refNull(WebAssemblyHeapType)
    case refFunction(UInt32)
}

public enum WebAssemblyElementSegmentMode: Sendable, Equatable {
    case active(tableIndex: UInt32, offset: WebAssemblyConstantExpression)
    case passive
    case declared
}

public enum WebAssemblyDataSegmentMode: Sendable, Equatable {
    case active(memoryIndex: UInt32, offset: WebAssemblyConstantExpression)
    case passive
}

public struct WebAssemblyElementSegment: Sendable, Equatable {
    public let mode: WebAssemblyElementSegmentMode
    public let functionIndices: [UInt32]
}

public struct WebAssemblyDataSegment: Sendable, Equatable {
    public let mode: WebAssemblyDataSegmentMode
    public let byteRange: Range<Int>
    public var byteCount: Int { byteRange.count }
}

public struct WebAssemblySegments: Sendable, Equatable {
    public let tables: [WebAssemblyTableType]
    public let memories: [WebAssemblyMemoryType]
    public let globals: [WebAssemblyGlobal]
    public let startFunctionIndex: UInt32?
    public let elements: [WebAssemblyElementSegment]
    public let data: [WebAssemblyDataSegment]
}

extension WebAssemblyModule {
    public func decodeSegments(using declarations: WebAssemblyDeclarations) throws -> WebAssemblySegments {
        let importedTables = declarations.imports.compactMap { descriptor -> WebAssemblyTableType? in
            if case .table(let table) = descriptor.descriptor { return table }
            return nil
        }
        let importedMemories = declarations.imports.compactMap { descriptor -> WebAssemblyMemoryType? in
            if case .memory(let memory) = descriptor.descriptor { return memory }
            return nil
        }
        let importedGlobals = declarations.imports.compactMap { descriptor -> WebAssemblyGlobalType? in
            if case .global(let global) = descriptor.descriptor { return global }
            return nil
        }
        let functionCount =
            declarations.indexSpaces.importedFunctionCount
            + declarations.indexSpaces.definedFunctionCount

        var tables: [WebAssemblyTableType] = []
        var memories: [WebAssemblyMemoryType] = []
        var globals: [WebAssemblyGlobal] = []
        var start: UInt32?
        var elements: [WebAssemblyElementSegment] = []
        var data: [WebAssemblyDataSegment] = []
        var dataCount: UInt32?

        for section in sections {
            var reader = BinaryReader(bytes: bytes, range: section.payloadRange)
            switch section.id {
            case .table:
                tables = try reader.readVector(limits: limits) { try $0.readTableType() }
            case .memory:
                memories = try reader.readVector(limits: limits) { try $0.readMemoryType() }
            case .global:
                globals = try reader.readVector(limits: limits) {
                    try $0.readGlobal(importedGlobals: importedGlobals, functionCount: functionCount)
                }
            case .start:
                start = try reader.readUnsignedLEB32(or: .truncatedSectionContents)
            case .element:
                elements = try reader.readVector(limits: limits) { try $0.readElement(limits: limits) }
            case .dataCount:
                dataCount = try reader.readUnsignedLEB32(or: .truncatedSectionContents)
            case .data:
                data = try reader.readVector(limits: limits) { try $0.readData(limits: limits) }
            default: continue
            }
            guard reader.isAtEnd else {
                throw WebAssemblyBinaryError.sectionPayloadHasTrailingBytes(section.id)
            }
        }

        try Self.validateLimits(importedTables.map(\.limits) + tables.map(\.limits))
        try Self.validateMemoryLimits(importedMemories.map(\.limits) + memories.map(\.limits))

        let tableCount = importedTables.count + tables.count
        let memoryCount = importedMemories.count + memories.count
        for element in elements {
            if case .active(let index, let offset) = element.mode {
                guard index < tableCount else { throw WebAssemblyBinaryError.invalidTableIndex(index) }
                try Self.validateConstantExpression(
                    offset,
                    expected: .i32,
                    importedGlobals: importedGlobals,
                    functionCount: functionCount
                )
            }
            for function in element.functionIndices where function >= functionCount {
                throw WebAssemblyBinaryError.invalidElementFunctionIndex(function)
            }
        }
        for segment in data {
            if case .active(let index, let offset) = segment.mode {
                guard index < memoryCount else { throw WebAssemblyBinaryError.invalidMemoryIndex(index) }
                try Self.validateConstantExpression(
                    offset,
                    expected: .i32,
                    importedGlobals: importedGlobals,
                    functionCount: functionCount
                )
            }
        }
        if let dataCount, dataCount != data.count {
            throw WebAssemblyBinaryError.dataCountMismatch(expected: dataCount, actual: data.count)
        }
        if let start {
            let imported = declarations.imports.compactMap {
                if case .function(let type) = $0.descriptor { return type }
                return nil
            }
            let types = imported + declarations.definedFunctionTypeIndices
            guard start < types.count else { throw WebAssemblyBinaryError.invalidStartFunctionIndex(start) }
            let signature = declarations.functionTypes[Int(types[Int(start)])]
            guard signature.parameters.isEmpty, signature.results.isEmpty else {
                throw WebAssemblyBinaryError.invalidStartFunctionType(start)
            }
        }
        try Self.validateExports(
            declarations.exports,
            functionCount: functionCount,
            tableCount: tableCount,
            memoryCount: memoryCount,
            globalCount: importedGlobals.count + globals.count,
            tagCount: declarations.indexSpaces.importedTagCount
        )

        return WebAssemblySegments(
            tables: tables,
            memories: memories,
            globals: globals,
            startFunctionIndex: start,
            elements: elements,
            data: data
        )
    }

    private static func validateLimits(_ limits: [WebAssemblyLimits]) throws {
        for limits in limits where limits.maximum.map({ $0 < limits.minimum }) == true {
            throw WebAssemblyBinaryError.invalidLimitRange
        }
    }

    private static func validateMemoryLimits(_ limits: [WebAssemblyLimits]) throws {
        try validateLimits(limits)
        for limits in limits where limits.minimum > 65_536 {
            throw WebAssemblyBinaryError.memoryLimitExceedsMaximum(limits.minimum)
        }
        for limits in limits where limits.maximum.map({ $0 > 65_536 }) == true {
            throw WebAssemblyBinaryError.memoryLimitExceedsMaximum(limits.maximum!)
        }
    }

    fileprivate static func validateConstantExpression(
        _ expression: WebAssemblyConstantExpression,
        expected: WebAssemblyValueType,
        importedGlobals: [WebAssemblyGlobalType],
        functionCount: Int
    ) throws {
        switch expression {
        case .globalGet(let index):
            guard index < importedGlobals.count else {
                throw WebAssemblyBinaryError.invalidGlobalIndex(index)
            }
            let global = importedGlobals[Int(index)]
            guard !global.isMutable else { throw WebAssemblyBinaryError.immutableGlobalGet(index) }
            guard global.value == expected else { throw WebAssemblyBinaryError.invalidInitializerType }
        case .refFunction(let index):
            guard index < functionCount else { throw WebAssemblyBinaryError.invalidRefFunctionIndex(index) }
            guard case .reference(let reference) = expected, reference.heapType == .function else {
                throw WebAssemblyBinaryError.invalidInitializerType
            }
        case .refNull(let heap):
            guard case .reference(let reference) = expected,
                heap == reference.heapType || heap == .none
            else { throw WebAssemblyBinaryError.invalidInitializerType }
        case .i32 where expected == .i32,
            .i64 where expected == .i64,
            .f32 where expected == .f32,
            .f64 where expected == .f64:
            break
        default: throw WebAssemblyBinaryError.invalidInitializerType
        }
    }

    private static func validateExports(
        _ exports: [WebAssemblyExport],
        functionCount: Int,
        tableCount: Int,
        memoryCount: Int,
        globalCount: Int,
        tagCount: Int
    ) throws {
        for export in exports {
            switch export.descriptor {
            case .function(let index) where index >= functionCount:
                throw WebAssemblyBinaryError.invalidExportIndex(index)
            case .table(let index) where index >= tableCount:
                throw WebAssemblyBinaryError.invalidExportTableIndex(index)
            case .memory(let index) where index >= memoryCount:
                throw WebAssemblyBinaryError.invalidExportMemoryIndex(index)
            case .global(let index) where index >= globalCount:
                throw WebAssemblyBinaryError.invalidExportGlobalIndex(index)
            case .tag(let index) where index >= tagCount:
                throw WebAssemblyBinaryError.invalidExportTagIndex(index)
            default: break
            }
        }
    }
}

extension BinaryReader {
    fileprivate mutating func readGlobal(
        importedGlobals: [WebAssemblyGlobalType],
        functionCount: Int
    ) throws -> WebAssemblyGlobal {
        let type = try readGlobalType()
        let initializer = try readConstantExpression()
        try WebAssemblyModule.validateConstantExpression(
            initializer,
            expected: type.value,
            importedGlobals: importedGlobals,
            functionCount: functionCount
        )
        return WebAssemblyGlobal(type: type, initializer: initializer)
    }

    fileprivate mutating func readConstantExpression() throws -> WebAssemblyConstantExpression {
        let opcode = try readByte(or: .truncatedSectionContents)
        let value: WebAssemblyConstantExpression
        switch opcode {
        case 0x41: value = .i32(try readSignedLEB32(or: .truncatedSectionContents))
        case 0x42: value = .i64(try readSignedLEB64(or: .truncatedSectionContents))
        case 0x43: value = .f32(try readFloat32Bits())
        case 0x44: value = .f64(try readFloat64Bits())
        case 0x23: value = .globalGet(try readUnsignedLEB32(or: .truncatedSectionContents))
        case 0xd0: value = .refNull(try readHeapType())
        case 0xd2: value = .refFunction(try readUnsignedLEB32(or: .truncatedSectionContents))
        default: throw WebAssemblyBinaryError.invalidConstantExpression
        }
        guard try readByte(or: .truncatedSectionContents) == 0x0b else {
            throw WebAssemblyBinaryError.invalidConstantExpression
        }
        return value
    }

    fileprivate mutating func readElement(limits: WebAssemblyDecodingLimits) throws
        -> WebAssemblyElementSegment
    {
        let flags = try readUnsignedLEB32(or: .truncatedSectionContents)
        let mode: WebAssemblyElementSegmentMode
        switch flags {
        case 0:
            mode = .active(tableIndex: 0, offset: try readConstantExpression())
        case 1:
            guard try readByte(or: .truncatedSectionContents) == 0 else {
                throw WebAssemblyBinaryError.invalidElementSegmentFlags(flags)
            }
            mode = .passive
        case 2:
            let table = try readUnsignedLEB32(or: .truncatedSectionContents)
            let offset = try readConstantExpression()
            guard try readByte(or: .truncatedSectionContents) == 0 else {
                throw WebAssemblyBinaryError.invalidElementSegmentFlags(flags)
            }
            mode = .active(tableIndex: table, offset: offset)
        case 3:
            guard try readByte(or: .truncatedSectionContents) == 0 else {
                throw WebAssemblyBinaryError.invalidElementSegmentFlags(flags)
            }
            mode = .declared
        default: throw WebAssemblyBinaryError.invalidElementSegmentFlags(flags)
        }
        return WebAssemblyElementSegment(
            mode: mode,
            functionIndices: try readVector(limits: limits) {
                try $0.readUnsignedLEB32(or: .truncatedSectionContents)
            }
        )
    }

    fileprivate mutating func readData(limits: WebAssemblyDecodingLimits) throws -> WebAssemblyDataSegment {
        let flags = try readUnsignedLEB32(or: .truncatedSectionContents)
        let mode: WebAssemblyDataSegmentMode
        switch flags {
        case 0:
            mode = .active(memoryIndex: 0, offset: try readConstantExpression())
        case 1: mode = .passive
        case 2:
            let memory = try readUnsignedLEB32(or: .truncatedSectionContents)
            mode = .active(memoryIndex: memory, offset: try readConstantExpression())
        default: throw WebAssemblyBinaryError.invalidDataSegmentFlags(flags)
        }
        let count = Int(try readUnsignedLEB32(or: .truncatedSectionContents))
        guard count <= remaining else { throw WebAssemblyBinaryError.truncatedSectionContents }
        let byteRange = offset..<(offset + count)
        offset = byteRange.upperBound
        return WebAssemblyDataSegment(mode: mode, byteRange: byteRange)
    }

    private mutating func readFloat32Bits() throws -> UInt32 {
        var bits: UInt32 = 0
        for shift in stride(from: 0, to: 32, by: 8) {
            bits |= UInt32(try readByte(or: .truncatedSectionContents)) << UInt32(shift)
        }
        return bits
    }

    private mutating func readFloat64Bits() throws -> UInt64 {
        var bits: UInt64 = 0
        for shift in stride(from: 0, to: 64, by: 8) {
            bits |= UInt64(try readByte(or: .truncatedSectionContents)) << UInt64(shift)
        }
        return bits
    }
}
