import Testing

@testable import WebAssembly

@Suite("WebAssembly binary framing")
struct WebAssemblyModuleTests {
    private let preamble: [UInt8] = [0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00]

    @Test("empty modules and framed sections preserve payload ranges")
    func sections() throws {
        let empty = try WebAssemblyModule(bytes: preamble)
        #expect(empty.sections.isEmpty)

        let module = try WebAssemblyModule(bytes: preamble + [0, 2, 1, 2, 1, 0])
        #expect(
            module.sections == [
                WebAssemblySection(id: .custom, payloadRange: 10..<12),
                WebAssemblySection(id: .type, payloadRange: 14..<14),
            ]
        )
    }

    @Test("u32 section lengths allow trailing zero LEB bytes within the grammar limit")
    func extendedUnsignedLEB32() throws {
        let module = try WebAssemblyModule(bytes: preamble + [1, 0x80, 0x00])
        #expect(module.sections == [WebAssemblySection(id: .type, payloadRange: 11..<11)])
    }

    @Test("preamble failures identify missing magic and version bytes")
    func preambleFailures() {
        expectError(.truncatedPreamble, bytes: [0x00])
        expectError(.invalidMagic, bytes: [0x01, 0x61, 0x73, 0x6d, 1, 0, 0, 0])
        expectError(.unsupportedVersion([2, 0, 0, 0]), bytes: [0, 0x61, 0x73, 0x6d, 2, 0, 0, 0])
    }

    @Test("section framing rejects unknown IDs, incomplete payloads, and malformed u32 lengths")
    func framingFailures() {
        expectError(.unknownSectionID(14), bytes: preamble + [14, 0])
        expectError(.truncatedSectionPayload(expected: 2, remaining: 1), bytes: preamble + [1, 2, 0])
        expectError(.truncatedUnsignedLEB32, bytes: preamble + [1, 0x80])
        expectError(.unsignedLEB32Overflow, bytes: preamble + [1, 0x80, 0x80, 0x80, 0x80, 0x10])
        expectError(.unsignedLEB32TooLong, bytes: preamble + [1, 0x80, 0x80, 0x80, 0x80, 0x80])
    }

    @Test("standard sections occur once and in grammar order while custom sections remain movable")
    func sectionOrder() {
        expectError(.duplicateSection(.type), bytes: preamble + [1, 0, 1, 0])
        expectError(.outOfOrderSection(.type, after: .importSection), bytes: preamble + [2, 0, 1, 0])
        #expect(throws: Never.self) {
            try WebAssemblyModule(bytes: preamble + [1, 0, 0, 0, 2, 0])
        }
        let custom = Array(repeating: [UInt8(0), 1, 0], count: 1024).joined()
        #expect(throws: Never.self) { try WebAssemblyModule(bytes: preamble + custom).validate() }
    }

    @Test("configured resource limits cap module bytes, sections, and section payloads")
    func resourceLimits() {
        expectError(
            .moduleSizeExceedsLimit(actual: 8, limit: 7),
            bytes: preamble,
            limits: .init(maximumModuleSize: 7, maximumSectionCount: 1, maximumSectionSize: 1)
        )
        expectError(
            .sectionCountExceedsLimit(limit: 0),
            bytes: preamble + [0, 0],
            limits: .init(maximumModuleSize: 16, maximumSectionCount: 0, maximumSectionSize: 1)
        )
        expectError(
            .sectionSizeExceedsLimit(actual: 2, limit: 1),
            bytes: preamble + [0, 2, 1, 2],
            limits: .init(maximumModuleSize: 16, maximumSectionCount: 1, maximumSectionSize: 1)
        )
        expectError(
            .invalidLimits,
            bytes: preamble,
            limits: .init(maximumModuleSize: -1, maximumSectionCount: 1, maximumSectionSize: 1)
        )
    }

    private func expectError(
        _ expected: WebAssemblyBinaryError,
        bytes: [UInt8],
        limits: WebAssemblyDecodingLimits = .default
    ) {
        do {
            _ = try WebAssemblyModule(bytes: bytes, limits: limits)
            Issue.record("Expected \(expected), but decoding succeeded")
        } catch let error as WebAssemblyBinaryError {
            #expect(error == expected)
        } catch {
            Issue.record("Expected WebAssemblyBinaryError, got \(error)")
        }
    }
}
