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

public enum WebAssemblySegmentMode: Sendable, Equatable {
    case active(tableIndex: UInt32?)
    case passive
    case declared
}

public struct WebAssemblyElementSegment: Sendable, Equatable {
    public let mode: WebAssemblySegmentMode
    public let functionIndices: [UInt32]
}

public struct WebAssemblyDataSegment: Sendable, Equatable {
    public let mode: WebAssemblySegmentMode
    public let byteCount: Int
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
                memories = try reader.readVector(limits: limits) { .init(limits: try $0.readLimits()) }
            case .global:
                globals = try reader.readVector(limits: limits) { try $0.readGlobal() }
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

        try Self.validateLimits(tables.map(\.limits) + memories.map(\.limits))
        let tableCount = declarations.indexSpaces.importedTableCount + tables.count
        let memoryCount = declarations.indexSpaces.importedMemoryCount + memories.count
        for element in elements {
            if case .active(let index) = element.mode, (index ?? 0) >= tableCount {
                let index = index ?? 0
                throw WebAssemblyBinaryError.invalidTableIndex(index)
            }
            for function in element.functionIndices
            where function >= declarations.indexSpaces.importedFunctionCount
                + declarations.indexSpaces.definedFunctionCount
            {
                throw WebAssemblyBinaryError.invalidElementFunctionIndex(function)
            }
        }
        for segment in data {
            if case .active(let index) = segment.mode, (index ?? 0) >= memoryCount {
                let index = index ?? 0
                throw WebAssemblyBinaryError.invalidMemoryIndex(index)
            }
        }
        if let dataCount, dataCount != data.count {
            throw WebAssemblyBinaryError.dataCountMismatch(expected: dataCount, actual: data.count)
        }
        if let start {
            let imported = declarations.imports.compactMap {
                if case .function(let type) = $0.descriptor { type } else { nil }
            }
            let types = imported + declarations.definedFunctionTypeIndices
            guard start < types.count else { throw WebAssemblyBinaryError.invalidStartFunctionIndex(start) }
            let signature = declarations.functionTypes[Int(types[Int(start)])]
            guard signature.parameters.isEmpty, signature.results.isEmpty else {
                throw WebAssemblyBinaryError.invalidStartFunctionType(start)
            }
        }
        let functionCount =
            declarations.indexSpaces.importedFunctionCount + declarations.indexSpaces.definedFunctionCount
        for export in declarations.exports {
            if case .function(let index) = export.descriptor, index >= functionCount {
                throw WebAssemblyBinaryError.invalidExportIndex(index)
            }
        }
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
}

extension BinaryReader {
    fileprivate mutating func readTableType() throws -> WebAssemblyTableType {
        guard case .reference(let element) = try readValueType() else {
            throw WebAssemblyBinaryError.invalidTableElementType
        }
        return WebAssemblyTableType(element: element, limits: try readLimits())
    }

    fileprivate mutating func readGlobal() throws -> WebAssemblyGlobal {
        let value = try readValueType()
        let mutability = try readByte(or: .truncatedSectionContents)
        guard mutability == 0 || mutability == 1 else {
            throw WebAssemblyBinaryError.invalidMutability(mutability)
        }
        let type = WebAssemblyGlobalType(value: value, isMutable: mutability == 1)
        let initializer = try readConstantExpression()
        guard initializer.matches(type.value) else { throw WebAssemblyBinaryError.invalidInitializerType }
        return WebAssemblyGlobal(type: type, initializer: initializer)
    }

    fileprivate mutating func readConstantExpression() throws -> WebAssemblyConstantExpression {
        let opcode = try readByte(or: .truncatedSectionContents)
        let value: WebAssemblyConstantExpression
        switch opcode {
        case 0x41: value = .i32(try readSignedLEB32(or: .truncatedSectionContents))
        case 0x23:
            value = .globalGet(try readUnsignedLEB32(or: .truncatedSectionContents))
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
        let mode: WebAssemblySegmentMode
        switch flags {
        case 0:
            _ = try readConstantExpression()
            mode = .active(tableIndex: nil)
        case 1:
            guard try readByte(or: .truncatedSectionContents) == 0 else {
                throw WebAssemblyBinaryError.invalidElementSegmentFlags(flags)
            }
            mode = .passive
        case 2:
            let table = try readUnsignedLEB32(or: .truncatedSectionContents)
            _ = try readConstantExpression()
            guard try readByte(or: .truncatedSectionContents) == 0 else {
                throw WebAssemblyBinaryError.invalidElementSegmentFlags(flags)
            }
            mode = .active(tableIndex: table)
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
        let mode: WebAssemblySegmentMode
        switch flags {
        case 0:
            _ = try readConstantExpression()
            mode = .active(tableIndex: nil)
        case 1: mode = .passive
        case 2:
            let memory = try readUnsignedLEB32(or: .truncatedSectionContents)
            _ = try readConstantExpression()
            mode = .active(tableIndex: memory)
        default: throw WebAssemblyBinaryError.invalidDataSegmentFlags(flags)
        }
        let count = Int(try readUnsignedLEB32(or: .truncatedSectionContents))
        guard count <= remaining else { throw WebAssemblyBinaryError.truncatedSectionContents }
        offset += count
        return WebAssemblyDataSegment(mode: mode, byteCount: count)
    }
}

extension WebAssemblyConstantExpression {
    fileprivate func matches(_ type: WebAssemblyValueType) -> Bool {
        switch (self, type) {
        case (.i32, .i32), (.i64, .i64), (.f32, .f32), (.f64, .f64): true
        case (.refNull, .reference), (.refFunction, .reference), (.globalGet, _): true
        default: false
        }
    }
}
