public struct WebAssemblyDecodingLimits: Sendable, Equatable {
    public static let `default` = Self(
        maximumModuleSize: 16 * 1024 * 1024,
        maximumSectionCount: 1_000,
        maximumSectionSize: 8 * 1024 * 1024
    )

    public let maximumModuleSize: Int
    public let maximumSectionCount: Int
    public let maximumSectionSize: Int

    public init(maximumModuleSize: Int, maximumSectionCount: Int, maximumSectionSize: Int) {
        self.maximumModuleSize = maximumModuleSize
        self.maximumSectionCount = maximumSectionCount
        self.maximumSectionSize = maximumSectionSize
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

    public var payloadSize: Int {
        payloadRange.count
    }
}

public enum WebAssemblyBinaryError: Error, Sendable, Equatable {
    case invalidLimits
    case moduleSizeExceedsLimit(actual: Int, limit: Int)
    case truncatedPreamble
    case invalidMagic
    case unsupportedVersion([UInt8])
    case sectionCountExceedsLimit(limit: Int)
    case unknownSectionID(UInt8)
    case truncatedUnsignedLEB32
    case unsignedLEB32TooLong
    case unsignedLEB32Overflow
    case sectionSizeExceedsLimit(actual: Int, limit: Int)
    case truncatedSectionPayload(expected: Int, remaining: Int)
    case duplicateSection(WebAssemblySectionID)
    case outOfOrderSection(WebAssemblySectionID, after: WebAssemblySectionID)
}

/// A WebAssembly binary whose preamble and section framing have been validated.
///
/// This type intentionally does not validate the grammar of individual section payloads.
public struct WebAssemblyModule: Sendable, Equatable {
    public let sections: [WebAssemblySection]

    public init(bytes: [UInt8], limits: WebAssemblyDecodingLimits = .default) throws {
        guard limits.maximumModuleSize >= 0,
            limits.maximumSectionCount >= 0,
            limits.maximumSectionSize >= 0
        else {
            throw WebAssemblyBinaryError.invalidLimits
        }
        guard bytes.count <= limits.maximumModuleSize else {
            throw WebAssemblyBinaryError.moduleSizeExceedsLimit(
                actual: bytes.count,
                limit: limits.maximumModuleSize
            )
        }
        guard bytes.count >= 8 else {
            throw WebAssemblyBinaryError.truncatedPreamble
        }
        guard Array(bytes[0..<4]) == [0x00, 0x61, 0x73, 0x6d] else {
            throw WebAssemblyBinaryError.invalidMagic
        }

        let version = Array(bytes[4..<8])
        guard version == [0x01, 0x00, 0x00, 0x00] else {
            throw WebAssemblyBinaryError.unsupportedVersion(version)
        }

        var reader = Reader(bytes: bytes, offset: 8)
        var sections: [WebAssemblySection] = []
        var previousStandardSection: WebAssemblySectionID?

        while reader.offset < bytes.count {
            guard sections.count < limits.maximumSectionCount else {
                throw WebAssemblyBinaryError.sectionCountExceedsLimit(limit: limits.maximumSectionCount)
            }

            let idByte = try reader.readByte()
            guard let id = WebAssemblySectionID(rawValue: idByte) else {
                throw WebAssemblyBinaryError.unknownSectionID(idByte)
            }
            let payloadSize = Int(try reader.readUnsignedLEB32())
            guard payloadSize <= limits.maximumSectionSize else {
                throw WebAssemblyBinaryError.sectionSizeExceedsLimit(
                    actual: payloadSize,
                    limit: limits.maximumSectionSize
                )
            }
            guard payloadSize <= bytes.count - reader.offset else {
                throw WebAssemblyBinaryError.truncatedSectionPayload(
                    expected: payloadSize,
                    remaining: bytes.count - reader.offset
                )
            }

            if let previous = previousStandardSection, let order = id.order,
                let previousOrder = previous.order
            {
                if order == previousOrder {
                    throw WebAssemblyBinaryError.duplicateSection(id)
                }
                guard order > previousOrder else {
                    throw WebAssemblyBinaryError.outOfOrderSection(id, after: previous)
                }
            }
            if id.order != nil {
                previousStandardSection = id
            }

            let payloadRange = reader.offset..<(reader.offset + payloadSize)
            sections.append(WebAssemblySection(id: id, payloadRange: payloadRange))
            reader.offset = payloadRange.upperBound
        }

        self.sections = sections
    }
}

private struct Reader {
    let bytes: [UInt8]
    var offset: Int

    mutating func readByte() throws(WebAssemblyBinaryError) -> UInt8 {
        guard offset < bytes.count else {
            throw .truncatedUnsignedLEB32
        }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func readUnsignedLEB32() throws(WebAssemblyBinaryError) -> UInt32 {
        var value: UInt32 = 0

        for index in 0..<5 {
            let byte = try readByte()
            let payload = UInt32(byte & 0x7f)
            if index == 4, payload > 0x0f {
                throw .unsignedLEB32Overflow
            }
            value |= payload << UInt32(index * 7)

            if byte & 0x80 == 0 {
                return value
            }
            if index == 4 {
                throw .unsignedLEB32TooLong
            }
        }

        preconditionFailure("The fixed loop always returns or throws")
    }
}
