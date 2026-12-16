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
}

public enum WebAssemblyHeapType: Sendable, Equatable {
    case exception, array, structure, i31, equality, any, external, function
    case none, noExternal, noFunction, noException
    case indexed(UInt32)
}

public struct WebAssemblyReferenceType: Sendable, Equatable {
    public let isNullable: Bool
    public let heapType: WebAssemblyHeapType
}

public enum WebAssemblyValueType: Sendable, Equatable {
    case i32, i64, f32, f64, v128
    case reference(WebAssemblyReferenceType)
}

public struct WebAssemblyFunctionType: Sendable, Equatable {
    public let parameters: [WebAssemblyValueType]
    public let results: [WebAssemblyValueType]

    public init(parameters: [WebAssemblyValueType], results: [WebAssemblyValueType]) {
        self.parameters = parameters
        self.results = results
    }
}

public struct WebAssemblyLimits: Sendable, Equatable {
    public let minimum: UInt64
    public let maximum: UInt64?
    public let uses64BitAddresses: Bool
}

public struct WebAssemblyTableType: Sendable, Equatable {
    public let element: WebAssemblyReferenceType
    public let limits: WebAssemblyLimits
}

public struct WebAssemblyMemoryType: Sendable, Equatable { public let limits: WebAssemblyLimits }

public struct WebAssemblyGlobalType: Sendable, Equatable {
    public let value: WebAssemblyValueType
    public let isMutable: Bool
}

public enum WebAssemblyImportDescriptor: Sendable, Equatable {
    case function(typeIndex: UInt32)
    case table(WebAssemblyTableType)
    case memory(WebAssemblyMemoryType)
    case global(WebAssemblyGlobalType)
    case tag(typeIndex: UInt32)
}

public struct WebAssemblyImport: Sendable, Equatable {
    public let module: String
    public let name: String
    public let descriptor: WebAssemblyImportDescriptor

    public init(module: String, name: String, descriptor: WebAssemblyImportDescriptor) {
        self.module = module
        self.name = name
        self.descriptor = descriptor
    }
}

public enum WebAssemblyExportDescriptor: Sendable, Equatable {
    case function(index: UInt32)
    case table(index: UInt32)
    case memory(index: UInt32)
    case global(index: UInt32)
    case tag(index: UInt32)
}

public struct WebAssemblyExport: Sendable, Equatable {
    public let name: String
    public let descriptor: WebAssemblyExportDescriptor

    public init(name: String, descriptor: WebAssemblyExportDescriptor) {
        self.name = name
        self.descriptor = descriptor
    }
}

public struct WebAssemblyIndexSpaces: Sendable, Equatable {
    public let importedFunctionCount: Int
    public let definedFunctionCount: Int
    public let importedTableCount: Int
    public let importedMemoryCount: Int
    public let importedGlobalCount: Int
    public let importedTagCount: Int
}

/// Declaration records decoded from a framed binary module.
///
/// This does not perform complete validation of instruction bodies or defined non-function spaces.
public struct WebAssemblyDeclarations: Sendable, Equatable {
    public let functionTypes: [WebAssemblyFunctionType]
    public let imports: [WebAssemblyImport]
    public let definedFunctionTypeIndices: [UInt32]
    public let exports: [WebAssemblyExport]
    public let indexSpaces: WebAssemblyIndexSpaces
}

/// A WebAssembly binary whose preamble and section framing have been validated.
public struct WebAssemblyModule: Sendable, Equatable {
    public let sections: [WebAssemblySection]
    private let bytes: [UInt8]
    private let limits: WebAssemblyDecodingLimits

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

        var reader = Reader(bytes: bytes, range: 8..<bytes.count)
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

    public func decodeDeclarations() throws -> WebAssemblyDeclarations {
        var functionTypes: [WebAssemblyFunctionType] = []
        var imports: [WebAssemblyImport] = []
        var definedFunctionTypeIndices: [UInt32] = []
        var exports: [WebAssemblyExport] = []
        for section in sections {
            var reader = Reader(bytes: bytes, range: section.payloadRange)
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
        var names: Set<String> = []
        for declaration in exports where !names.insert(declaration.name).inserted {
            throw WebAssemblyBinaryError.duplicateExportName(declaration.name)
        }
    }
}

private struct Reader {
    let bytes: [UInt8]
    var offset: Int
    let end: Int

    init(bytes: [UInt8], range: Range<Int>) {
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

    mutating func readUnsignedLEB32(or truncated: WebAssemblyBinaryError) throws -> UInt32 {
        var value: UInt32 = 0
        for index in 0..<5 {
            let byte = try readByte(or: truncated)
            let payload = UInt32(byte & 0x7f)
            if index == 4, payload > 0x0f { throw WebAssemblyBinaryError.unsignedLEB32Overflow }
            value |= payload << UInt32(index * 7)
            if byte & 0x80 == 0 { return value }
            if index == 4 { throw WebAssemblyBinaryError.unsignedLEB32TooLong }
        }
        preconditionFailure("The fixed loop always returns or throws")
    }

    mutating func readUnsignedLEB64(or truncated: WebAssemblyBinaryError) throws -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<10 {
            let byte = try readByte(or: truncated)
            let payload = UInt64(byte & 0x7f)
            if index == 9, payload > 0x01 { throw WebAssemblyBinaryError.unsignedLEB64Overflow }
            value |= payload << UInt64(index * 7)
            if byte & 0x80 == 0 { return value }
            if index == 9 { throw WebAssemblyBinaryError.unsignedLEB64TooLong }
        }
        preconditionFailure("The fixed loop always returns or throws")
    }

    mutating func readVector<Element>(
        limits: WebAssemblyDecodingLimits,
        element: (inout Reader) throws -> Element
    ) throws -> [Element] {
        let count = Int(try readUnsignedLEB32(or: .truncatedSectionContents))
        guard count <= limits.maximumVectorLength else {
            throw WebAssemblyBinaryError.vectorLengthExceedsLimit(
                actual: count,
                limit: limits.maximumVectorLength
            )
        }
        var elements: [Element] = []
        elements.reserveCapacity(count)
        for _ in 0..<count { elements.append(try element(&self)) }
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
        let form = try readByte(or: .truncatedSectionContents)
        guard form == 0x60 else { throw WebAssemblyBinaryError.unsupportedCompositeType(form) }
        let parameters = try readVector(limits: limits) { try $0.readValueType() }
        let results = try readVector(limits: limits) { try $0.readValueType() }
        return WebAssemblyFunctionType(parameters: parameters, results: results)
    }

    mutating func readValueType() throws -> WebAssemblyValueType {
        let byte = try readByte(or: .truncatedSectionContents)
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

    mutating func readLimits() throws -> WebAssemblyLimits {
        let flags = try readByte(or: .truncatedSectionContents)
        guard flags == 0 || flags == 1 || flags == 4 || flags == 5 else {
            throw WebAssemblyBinaryError.invalidLimitsFlags(flags)
        }
        let minimum = try readUnsignedLEB64(or: .truncatedSectionContents)
        let maximum = flags & 1 == 1 ? try readUnsignedLEB64(or: .truncatedSectionContents) : nil
        return WebAssemblyLimits(minimum: minimum, maximum: maximum, uses64BitAddresses: flags & 4 == 4)
    }

    mutating func readImport(limits: WebAssemblyDecodingLimits) throws -> WebAssemblyImport {
        let module = try readName(limits: limits)
        let name = try readName(limits: limits)
        let kind = try readByte(or: .truncatedSectionContents)
        let descriptor: WebAssemblyImportDescriptor
        switch kind {
        case 0: descriptor = .function(typeIndex: try readUnsignedLEB32(or: .truncatedSectionContents))
        case 1:
            guard case .reference(let element) = try readValueType() else {
                throw WebAssemblyBinaryError.invalidTableElementType
            }
            descriptor = .table(.init(element: element, limits: try readLimits()))
        case 2: descriptor = .memory(.init(limits: try readLimits()))
        case 3:
            let value = try readValueType()
            let mutability = try readByte(or: .truncatedSectionContents)
            guard mutability == 0 || mutability == 1 else {
                throw WebAssemblyBinaryError.invalidMutability(mutability)
            }
            descriptor = .global(.init(value: value, isMutable: mutability == 1))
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
