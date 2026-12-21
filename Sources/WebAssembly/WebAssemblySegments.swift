public struct WebAssemblyGlobal: Sendable, Equatable {
    public let type: WebAssemblyGlobalType
    public let initializer: WebAssemblyConstantExpression
}

public enum WebAssemblyConstantExpression: Sendable, Equatable {
    case i32(Int32)
    case i64(Int64)
    case f32(UInt32)
    case f64(UInt64)
    case v128(UInt128)
    case globalGet(UInt32)
    case refNull(WebAssemblyHeapType)
    case refFunction(UInt32)
    case arithmetic([WebAssemblyConstantExpression])
    case binary(UInt8)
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
    public let type: WebAssemblyReferenceType
    public let initializers: [WebAssemblyConstantExpression]

    public var functionIndices: [UInt32] {
        initializers.compactMap {
            if case .refFunction(let index) = $0 { return index }
            return nil
        }
    }
}

public struct WebAssemblyDataSegment: Sendable, Equatable {
    public let mode: WebAssemblyDataSegmentMode
    public let byteRange: Range<Int>
    public var byteCount: Int { byteRange.count }
}

public struct WebAssemblySegments: Sendable, Equatable {
    public let tables: [WebAssemblyTableType]
    public let memories: [WebAssemblyMemoryType]
    public let tagTypes: [UInt32]
    public let globals: [WebAssemblyGlobal]
    public let startFunctionIndex: UInt32?
    public let elements: [WebAssemblyElementSegment]
    public let data: [WebAssemblyDataSegment]
}

extension WebAssemblyModule {
    public func decodeSegments(using declarations: WebAssemblyDeclarations) throws -> WebAssemblySegments {
        var decoder = SegmentDecoder()
        for section in sections {
            var reader = BinaryReader(bytes: bytes, range: section.payloadRange)
            try decoder.read(
                section.id,
                from: &reader,
                limits: limits,
                imports: declarations.imports,
                definedFunctionCount: declarations.definedFunctionTypeIndices.count
            )
        }
        try decoder.validatePrefix(using: declarations)
        return try decoder.finish(using: declarations)
    }
}

struct SegmentDecoder: Sendable {
    var tables: [WebAssemblyTableType] = []
    var memories: [WebAssemblyMemoryType] = []
    var tagTypes: [UInt32] = []
    var globals: [WebAssemblyGlobal] = []
    var start: UInt32?
    var elements: [WebAssemblyElementSegment] = []
    var data: [WebAssemblyDataSegment] = []
    var dataCount: UInt32?

    mutating func read(
        _ id: WebAssemblySectionID,
        from reader: inout BinaryReader,
        limits: WebAssemblyDecodingLimits,
        imports: [WebAssemblyImport],
        definedFunctionCount: Int
    ) throws {
        switch id {
        case .tag:
            tagTypes = try reader.readVector(limits: limits) { reader in
                let attribute = try reader.readByte(or: .truncatedSectionContents)
                guard attribute == 0 else { throw WebAssemblyBinaryError.invalidTagAttribute(attribute) }
                return try reader.readUnsignedLEB32()
            }
        case .table:
            tables = try reader.readVector(limits: limits) { try $0.readTableType() }
        case .memory:
            memories = try reader.readVector(limits: limits) { try $0.readMemoryType() }
        case .global:
            var available = imports.globalTypes
            let functionCount = definedFunctionCount + imports.functionCount
            globals = try reader.readVector(limits: limits) {
                let global = try $0.readGlobal(availableGlobals: available, functionCount: functionCount)
                available.append(global.type)
                return global
            }
        case .start:
            start = try reader.readUnsignedLEB32(or: .truncatedSectionContents)
        case .element:
            elements = try reader.readVector(limits: limits) { try $0.readElement(limits: limits) }
        case .dataCount:
            dataCount = try reader.readUnsignedLEB32(or: .truncatedSectionContents)
        case .data:
            data = try reader.readVector(limits: limits) { try $0.readData(limits: limits) }
        default: return
        }
        guard reader.isAtEnd else {
            throw WebAssemblyBinaryError.sectionPayloadHasTrailingBytes(id)
        }
    }

    func validatePrefix(using declarations: WebAssemblyDeclarations) throws {
        let imports = declarations.imports.compactMap { item -> UInt32? in
            if case .tag(let index) = item.descriptor { return index }
            return nil
        }
        for index in imports + tagTypes {
            guard index < declarations.functionTypes.count,
                declarations.functionTypes[Int(index)].results.isEmpty
            else { throw WebAssemblyBinaryError.invalidTypeIndex(index) }
        }
        let importedTables = declarations.importedTables
        let importedMemories = declarations.importedMemories
        let available = declarations.importedGlobals + globals.map(\.type)
        let functionCount =
            declarations.indexSpaces.importedFunctionCount
            + declarations.indexSpaces.definedFunctionCount

        let allTables = importedTables + tables
        try Self.validateLimits(allTables.map(\.limits))
        for table in allTables
        where !table.limits.uses64BitAddresses && (table.limits.maximum ?? table.limits.minimum) > UInt32.max
        {
            throw WebAssemblyBinaryError.invalidLimitRange
        }
        try Self.validateMemoryLimits(importedMemories.map(\.limits) + memories.map(\.limits))

        let tableCount = allTables.count
        let memoryCount = importedMemories.count + memories.count
        for element in elements {
            if case .active(let index, let offset) = element.mode {
                guard index < tableCount else { throw WebAssemblyBinaryError.invalidTableIndex(index) }
                guard allTables[Int(index)].element == element.type else {
                    throw WebAssemblyBinaryError.invalidInitializerType
                }
                try Self.validateConstantExpression(
                    offset,
                    expected: allTables[Int(index)].limits.addressType,
                    availableGlobals: available,
                    functionCount: functionCount
                )
            }
            for value in element.initializers {
                if case .refFunction(let function) = value, function >= functionCount {
                    throw WebAssemblyBinaryError.invalidElementFunctionIndex(function)
                }
                try Self.validateConstantExpression(
                    value,
                    expected: .reference(element.type),
                    availableGlobals: available,
                    functionCount: functionCount
                )
            }
        }
        if let start {
            let types = declarations.functionTypeIndices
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
            globalCount: available.count,
            tagCount: declarations.indexSpaces.importedTagCount + tagTypes.count
        )
    }

    func finish(using declarations: WebAssemblyDeclarations) throws -> WebAssemblySegments {
        let available = declarations.importedGlobals + globals.map(\.type)
        let functionCount =
            declarations.indexSpaces.importedFunctionCount + declarations.indexSpaces.definedFunctionCount
        let allMemories = declarations.importedMemories + memories
        for segment in data {
            if case .active(let index, let offset) = segment.mode {
                guard index < allMemories.count else {
                    throw WebAssemblyBinaryError.invalidMemoryIndex(index)
                }
                try Self.validateConstantExpression(
                    offset,
                    expected: allMemories[Int(index)].limits.addressType,
                    availableGlobals: available,
                    functionCount: functionCount
                )
            }
        }
        if let dataCount, dataCount != data.count {
            throw WebAssemblyBinaryError.dataCountMismatch(expected: dataCount, actual: data.count)
        }

        return WebAssemblySegments(
            tables: tables,
            memories: memories,
            tagTypes: tagTypes,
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
        for limit in limits {
            let maxPages = WebAssemblyMemoryInstance.maximumPages(wide: limit.uses64BitAddresses)
            for n in [limit.minimum, limit.maximum].compactMap({ $0 }) where n > maxPages {
                throw WebAssemblyBinaryError.memoryLimitExceedsMaximum(n)
            }
        }
    }

    fileprivate static func validateConstantExpression(
        _ expression: WebAssemblyConstantExpression,
        expected: WebAssemblyValueType,
        availableGlobals: [WebAssemblyGlobalType],
        functionCount: Int
    ) throws {
        switch expression {
        case .arithmetic(let terms):
            guard expected == .i32 || expected == .i64 else {
                throw WebAssemblyBinaryError.invalidInitializerType
            }
            var depth = 0
            for term in terms {
                if case .binary(let op) = term {
                    guard depth >= 2, (op <= 0x6c) == (expected == .i32) else {
                        throw WebAssemblyBinaryError.invalidInitializerType
                    }
                    depth -= 1
                } else {
                    try validateConstantExpression(
                        term,
                        expected: expected,
                        availableGlobals: availableGlobals,
                        functionCount: functionCount
                    )
                    depth += 1
                }
            }
            guard depth == 1 else { throw WebAssemblyBinaryError.invalidConstantExpression }
        case .globalGet(let index):
            guard index < availableGlobals.count else {
                throw WebAssemblyBinaryError.invalidGlobalIndex(index)
            }
            let global = availableGlobals[Int(index)]
            guard !global.isMutable else { throw WebAssemblyBinaryError.immutableGlobalGet(index) }
            guard global.value == expected else { throw WebAssemblyBinaryError.invalidInitializerType }
        case .refFunction(let index):
            guard index < functionCount else { throw WebAssemblyBinaryError.invalidRefFunctionIndex(index) }
            guard case .reference(let reference) = expected, reference.heapType == .function else {
                throw WebAssemblyBinaryError.invalidInitializerType
            }
        case .refNull(let heap):
            guard case .reference(let reference) = expected,
                reference.isNullable, heap == reference.heapType
            else { throw WebAssemblyBinaryError.invalidInitializerType }
        case .i32 where expected == .i32,
            .i64 where expected == .i64,
            .f32 where expected == .f32,
            .f64 where expected == .f64, .v128 where expected == .v128:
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
        availableGlobals: [WebAssemblyGlobalType],
        functionCount: Int
    ) throws -> WebAssemblyGlobal {
        let type = try readGlobalType()
        let initializer = try readConstantExpression()
        try SegmentDecoder.validateConstantExpression(
            initializer,
            expected: type.value,
            availableGlobals: availableGlobals,
            functionCount: functionCount
        )
        return WebAssemblyGlobal(type: type, initializer: initializer)
    }

    fileprivate mutating func readConstantExpression() throws -> WebAssemblyConstantExpression {
        let first = try readConstantOperand(readByte(or: .truncatedSectionContents))
        var opcode = try readByte(or: .truncatedSectionContents)
        if opcode == 0x0b { return first }
        var terms = [first]
        while opcode != 0x0b {
            switch opcode {
            case 0x6a...0x6c, 0x7c...0x7e: terms.append(.binary(opcode))
            default: terms.append(try readConstantOperand(opcode))
            }
            opcode = try readByte(or: .truncatedSectionContents)
        }
        return .arithmetic(terms)
    }

    mutating func readConstantOperand(_ opcode: UInt8) throws -> WebAssemblyConstantExpression {
        switch opcode {
        case 0x41: return .i32(try readSignedLEB32(or: .truncatedSectionContents))
        case 0x42: return .i64(try readSignedLEB64(or: .truncatedSectionContents))
        case 0x43: return .f32(try readFloat32Bits())
        case 0x44: return .f64(try readFloat64Bits())
        case 0xfd:
            guard try readUnsignedLEB32() == 12 else {
                throw WebAssemblyBinaryError.invalidConstantExpression
            }
            return .v128(try readVectorBits())
        case 0x23: return .globalGet(try readUnsignedLEB32(or: .truncatedSectionContents))
        case 0xd0: return .refNull(try readHeapType())
        case 0xd2: return .refFunction(try readUnsignedLEB32(or: .truncatedSectionContents))
        default: throw WebAssemblyBinaryError.invalidConstantExpression
        }
    }

    fileprivate mutating func readElement(limits: WebAssemblyDecodingLimits) throws
        -> WebAssemblyElementSegment
    {
        let flags = try readUnsignedLEB32(or: .truncatedSectionContents)
        guard flags < 8 else { throw WebAssemblyBinaryError.invalidElementSegmentFlags(flags) }
        let mode: WebAssemblyElementSegmentMode
        switch flags & 3 {
        case 0: mode = .active(tableIndex: 0, offset: try readConstantExpression())
        case 1: mode = .passive
        case 2:
            let table = try readUnsignedLEB32(or: .truncatedSectionContents)
            mode = .active(tableIndex: table, offset: try readConstantExpression())
        default: mode = .declared
        }
        let expressions = flags & 4 != 0
        var type = WebAssemblyReferenceType(isNullable: true, heapType: .function)
        if flags & 3 != 0 {
            if expressions {
                guard case .reference(let reference) = try readValueType() else {
                    throw WebAssemblyBinaryError.invalidTableElementType
                }
                type = reference
            } else if try readByte(or: .truncatedSectionContents) != 0 {
                throw WebAssemblyBinaryError.invalidElementSegmentFlags(flags)
            }
        }
        let initializers: [WebAssemblyConstantExpression] = try readVector(limits: limits) { reader in
            if expressions { return try reader.readConstantExpression() }
            return .refFunction(try reader.readUnsignedLEB32(or: .truncatedSectionContents))
        }
        return WebAssemblyElementSegment(mode: mode, type: type, initializers: initializers)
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
