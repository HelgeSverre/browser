public struct WebAssemblyDecodingLimits: Sendable, Equatable {
    public static let `default` = Self(
        maximumModuleSize: 16 * 1024 * 1024,
        maximumSectionCount: 1_000,
        maximumSectionSize: 8 * 1024 * 1024,
        maximumVectorLength: 1_000_000,
        maximumNameByteLength: 64 * 1024
    )

    public let maximumModuleSize: Int
    public let maximumSectionCount: Int
    public let maximumSectionSize: Int
    public let maximumVectorLength: Int
    public let maximumNameByteLength: Int

    public init(
        maximumModuleSize: Int = Self.default.maximumModuleSize,
        maximumSectionCount: Int = Self.default.maximumSectionCount,
        maximumSectionSize: Int = Self.default.maximumSectionSize,
        maximumVectorLength: Int = Self.default.maximumVectorLength,
        maximumNameByteLength: Int = Self.default.maximumNameByteLength
    ) {
        self.maximumModuleSize = maximumModuleSize
        self.maximumSectionCount = maximumSectionCount
        self.maximumSectionSize = maximumSectionSize
        self.maximumVectorLength = maximumVectorLength
        self.maximumNameByteLength = maximumNameByteLength
    }
}

public enum WebAssemblySectionID: UInt8, Sendable, Equatable {
    case custom = 0
    case type = 1
    case importSection = 2
    case function = 3
    case table = 4
    case memory = 5
    case global = 6
    case export = 7
    case start = 8
    case element = 9
    case code = 10
    case data = 11
    case dataCount = 12
    case tag = 13

    fileprivate var order: Int? {
        switch self {
        case .custom: nil
        case .type: 1
        case .importSection: 2
        case .function: 3
        case .table: 4
        case .memory: 5
        case .tag: 6
        case .global: 7
        case .export: 8
        case .start: 9
        case .element: 10
        case .dataCount: 11
        case .code: 12
        case .data: 13
        }
    }
}

public struct WebAssemblySection: Sendable, Equatable {
    public let id: WebAssemblySectionID
    public let payloadRange: Range<Int>
    public var payloadSize: Int { payloadRange.count }
}

public enum WebAssemblyBinaryError: Error, Sendable, Equatable {
    case invalidLimits
    case moduleSizeExceedsLimit(actual: Int, limit: Int)
    case truncatedPreamble, invalidMagic
    case unsupportedVersion([UInt8])
    case sectionCountExceedsLimit(limit: Int)
    case unknownSectionID(UInt8)
    case truncatedUnsignedLEB32, unsignedLEB32TooLong, unsignedLEB32Overflow
    case truncatedSectionContents, unsignedLEB64TooLong, unsignedLEB64Overflow
    case sectionSizeExceedsLimit(actual: Int, limit: Int)
    case truncatedSectionPayload(expected: Int, remaining: Int)
    case duplicateSection(WebAssemblySectionID)
    case outOfOrderSection(WebAssemblySectionID, after: WebAssemblySectionID)
    case vectorLengthExceedsLimit(actual: Int, limit: Int)
    case nameByteLengthExceedsLimit(actual: Int, limit: Int)
    case invalidUTF8Name
    case invalidValueType(UInt8)
    case invalidHeapType
    case unsupportedCompositeType(UInt8)
    case invalidLimitsFlags(UInt8)
    case invalidMutability(UInt8)
    case invalidTagAttribute(UInt8)
    case invalidTableElementType
    case unknownImportKind(UInt8)
    case unknownExportKind(UInt8)
    case sectionPayloadHasTrailingBytes(WebAssemblySectionID)
    case invalidTypeIndex(UInt32)
    case duplicateExportName(String)
    case invalidLimitRange
    case invalidStartFunctionIndex(UInt32)
    case invalidStartFunctionType(UInt32)
    case invalidTableIndex(UInt32)
    case invalidMemoryIndex(UInt32)
    case invalidGlobalIndex(UInt32)
    case invalidElementSegmentFlags(UInt32)
    case invalidDataSegmentFlags(UInt32)
    case invalidConstantExpression
    case dataCountMismatch(expected: UInt32, actual: Int)
    case invalidElementFunctionIndex(UInt32)
    case invalidExportIndex(UInt32)
    case invalidExportTableIndex(UInt32)
    case invalidExportMemoryIndex(UInt32)
    case invalidExportGlobalIndex(UInt32)
    case invalidExportTagIndex(UInt32)
    case invalidInitializerType
    case immutableGlobalGet(UInt32)
    case invalidRefFunctionIndex(UInt32)
    case memoryLimitExceedsMaximum(UInt64)
}

/// A WebAssembly binary whose preamble and section framing have been validated.
public struct WebAssemblyModule: Sendable, Equatable {
    public let sections: [WebAssemblySection]
    let bytes: [UInt8]
    let limits: WebAssemblyDecodingLimits

    public init(bytes: [UInt8], limits: WebAssemblyDecodingLimits = .default) throws {
        guard limits.maximumModuleSize >= 0, limits.maximumSectionCount >= 0,
            limits.maximumSectionSize >= 0, limits.maximumVectorLength >= 0,
            limits.maximumNameByteLength >= 0
        else { throw WebAssemblyBinaryError.invalidLimits }
        guard bytes.count <= limits.maximumModuleSize else {
            throw WebAssemblyBinaryError.moduleSizeExceedsLimit(
                actual: bytes.count,
                limit: limits.maximumModuleSize
            )
        }
        guard bytes.count >= 8 else { throw WebAssemblyBinaryError.truncatedPreamble }
        guard Array(bytes[0..<4]) == [0x00, 0x61, 0x73, 0x6d] else {
            throw WebAssemblyBinaryError.invalidMagic
        }
        let version = Array(bytes[4..<8])
        guard version == [0x01, 0x00, 0x00, 0x00] else {
            throw WebAssemblyBinaryError.unsupportedVersion(version)
        }

        var reader = BinaryReader(bytes: bytes, range: 8..<bytes.count)
        var sections: [WebAssemblySection] = []
        var previousStandardSection: WebAssemblySectionID?
        while !reader.isAtEnd {
            guard sections.count < limits.maximumSectionCount else {
                throw WebAssemblyBinaryError.sectionCountExceedsLimit(limit: limits.maximumSectionCount)
            }
            let idByte = try reader.readByte(or: .truncatedUnsignedLEB32)
            guard let id = WebAssemblySectionID(rawValue: idByte) else {
                throw WebAssemblyBinaryError.unknownSectionID(idByte)
            }
            let payloadSize = Int(try reader.readUnsignedLEB32(or: .truncatedUnsignedLEB32))
            guard payloadSize <= limits.maximumSectionSize else {
                throw WebAssemblyBinaryError.sectionSizeExceedsLimit(
                    actual: payloadSize,
                    limit: limits.maximumSectionSize
                )
            }
            guard payloadSize <= reader.remaining else {
                throw WebAssemblyBinaryError.truncatedSectionPayload(
                    expected: payloadSize,
                    remaining: reader.remaining
                )
            }
            if let previous = previousStandardSection, let order = id.order,
                let previousOrder = previous.order
            {
                if order == previousOrder { throw WebAssemblyBinaryError.duplicateSection(id) }
                guard order > previousOrder else {
                    throw WebAssemblyBinaryError.outOfOrderSection(id, after: previous)
                }
            }
            if id.order != nil { previousStandardSection = id }
            let payloadRange = reader.offset..<(reader.offset + payloadSize)
            sections.append(WebAssemblySection(id: id, payloadRange: payloadRange))
            reader.offset = payloadRange.upperBound
        }
        self.bytes = bytes
        self.limits = limits
        self.sections = sections
    }

    package func customSections(named name: String) -> [[UInt8]] {
        sections.compactMap { section in
            guard section.id == .custom else { return nil }
            var reader = BinaryReader(bytes: bytes, range: section.payloadRange)
            guard let sectionName = try? reader.readName(limits: limits),
                sectionName.utf8.elementsEqual(name.utf8)
            else { return nil }
            return Array(bytes[reader.offset..<reader.end])
        }
    }

    public func decodeDeclarations() throws -> WebAssemblyDeclarations {
        var functionTypes: [WebAssemblyFunctionType] = []
        var imports: [WebAssemblyImport] = []
        var definedFunctionTypeIndices: [UInt32] = []
        var exports: [WebAssemblyExport] = []
        for section in sections {
            var reader = BinaryReader(bytes: bytes, range: section.payloadRange)
            switch section.id {
            case .type:
                functionTypes = try reader.readVector(limits: limits) {
                    try $0.readFunctionType(limits: limits)
                }
            case .importSection:
                imports = try reader.readVector(limits: limits) { try $0.readImport(limits: limits) }
            case .function:
                definedFunctionTypeIndices = try reader.readVector(limits: limits) {
                    try $0.readUnsignedLEB32(or: .truncatedSectionContents)
                }
            case .export:
                exports = try reader.readVector(limits: limits) { try $0.readExport(limits: limits) }
            default: continue
            }
            guard reader.isAtEnd else {
                throw WebAssemblyBinaryError.sectionPayloadHasTrailingBytes(section.id)
            }
        }
        try Self.validateTypeIndices(
            functionTypes: functionTypes,
            imports: imports,
            definedFunctionTypeIndices: definedFunctionTypeIndices
        )
        try Self.validateExportNames(exports)
        return WebAssemblyDeclarations(
            functionTypes: functionTypes,
            imports: imports,
            definedFunctionTypeIndices: definedFunctionTypeIndices,
            exports: exports,
            indexSpaces: WebAssemblyIndexSpaces(
                importedFunctionCount: imports.count {
                    if case .function = $0.descriptor { true } else { false }
                },
                definedFunctionCount: definedFunctionTypeIndices.count,
                importedTableCount: imports.count { if case .table = $0.descriptor { true } else { false } },
                importedMemoryCount: imports.count {
                    if case .memory = $0.descriptor { true } else { false }
                },
                importedGlobalCount: imports.count {
                    if case .global = $0.descriptor { true } else { false }
                },
                importedTagCount: imports.count { if case .tag = $0.descriptor { true } else { false } }
            )
        )
    }

    private static func validateTypeIndices(
        functionTypes: [WebAssemblyFunctionType],
        imports: [WebAssemblyImport],
        definedFunctionTypeIndices: [UInt32]
    ) throws {
        func validate(_ index: UInt32) throws {
            guard index < functionTypes.count else { throw WebAssemblyBinaryError.invalidTypeIndex(index) }
        }
        for declaration in imports {
            switch declaration.descriptor {
            case .function(let index), .tag(let index): try validate(index)
            default: break
            }
        }
        for index in definedFunctionTypeIndices { try validate(index) }
    }

    private static func validateExportNames(_ exports: [WebAssemblyExport]) throws {
        // Core names compare by scalar sequence. Valid UTF-8 has one encoding per sequence.
        var names: Set<[UInt8]> = []
        for declaration in exports where !names.insert(Array(declaration.name.utf8)).inserted {
            throw WebAssemblyBinaryError.duplicateExportName(declaration.name)
        }
    }
}
