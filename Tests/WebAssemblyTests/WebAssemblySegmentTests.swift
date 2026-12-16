import Testing

@testable import WebAssembly

@Suite("WebAssembly segments")
struct WebAssemblySegmentTests {
    private let preamble: [UInt8] = [0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]

    @Test("declared limits, empty start, and passive segments decode without allocating guest bytes")
    func declarations() throws {
        let bytes =
            preamble
            + section(1, [1, 0x60, 0, 0])
            + section(3, [1, 0])
            + section(4, [1, 0x70, 1, 1, 2])
            + section(5, [1, 0, 1])
            + section(6, [1, 0x7f, 1, 0x41, 7, 0x0b])
            + section(8, [0])
            + section(9, [1, 1, 0, 1, 0])
            + section(12, [1])
            + section(11, [1, 1, 3, 1, 2, 3])
        let module = try WebAssemblyModule(bytes: bytes)
        let segments = try module.decodeSegments(using: module.decodeDeclarations())
        #expect(segments.tables.count == 1)
        #expect(segments.memories.count == 1)
        #expect(segments.globals[0].initializer == .i32(7))
        #expect(segments.data[0].byteCount == 3)
    }

    @Test("active offsets, data byte ranges, and scalar constants are retained")
    func retainedInputs() throws {
        let bytes =
            preamble
            + section(1, [1, 0x60, 0, 0])
            + section(3, [1, 0])
            + section(4, [1, 0x70, 0, 1])
            + section(5, [1, 0, 1])
            + section(
                6,
                [
                    4,
                    0x7e, 0, 0x42, 0x7f, 0x0b,
                    0x7d, 0, 0x43, 0, 0, 0x80, 0x3f, 0x0b,
                    0x7c, 0, 0x44, 0, 0, 0, 0, 0, 0, 0xf0, 0x3f, 0x0b,
                    0x70, 0, 0xd2, 0, 0x0b,
                ]
            )
            + section(9, [1, 0, 0x41, 2, 0x0b, 1, 0])
            + section(11, [1, 0, 0x41, 3, 0x0b, 3, 1, 2, 3])
        let module = try WebAssemblyModule(bytes: bytes)
        let segments = try module.decodeSegments(using: module.decodeDeclarations())

        #expect(
            segments.globals.map(\.initializer) == [
                .i64(-1), .f32(0x3f80_0000), .f64(0x3ff0_0000_0000_0000), .refFunction(0),
            ]
        )
        #expect(segments.elements[0].mode == .active(tableIndex: 0, offset: .i32(2)))
        #expect(segments.data[0].mode == .active(memoryIndex: 0, offset: .i32(3)))
        #expect(Array(bytes[segments.data[0].byteRange]) == [1, 2, 3])

        let minimumI64Module = try WebAssemblyModule(
            bytes: preamble
                + section(6, [1, 0x7e, 0, 0x42] + Array(repeating: 0x80, count: 9) + [0x7f, 0x0b])
        )
        let minimumI64 = try minimumI64Module.decodeSegments(using: minimumI64Module.decodeDeclarations())
        #expect(minimumI64.globals[0].initializer == .i64(.min))
    }

    @Test("globals, exports, and memory limits validate every referenced space")
    func crossSectionValidation() {
        expectError(
            .immutableGlobalGet(0),
            bytes: preamble + section(2, importedGlobal(isMutable: true))
                + section(6, [1, 0x7f, 0, 0x23, 0, 0x0b])
        )
        expectError(.invalidGlobalIndex(0), bytes: preamble + section(6, [1, 0x7f, 0, 0x23, 0, 0x0b]))
        expectError(
            .invalidInitializerType,
            bytes: preamble + section(2, importedGlobal(valueType: 0x7c))
                + section(6, [1, 0x7f, 0, 0x23, 0, 0x0b])
        )
        expectError(.invalidRefFunctionIndex(0), bytes: preamble + section(6, [1, 0x70, 0, 0xd2, 0, 0x0b]))
        expectError(
            .invalidInitializerType,
            bytes: preamble + section(1, [1, 0x60, 0, 0]) + section(3, [1, 0])
                + section(6, [1, 0x6f, 0, 0xd2, 0, 0x0b])
        )
        expectError(
            .memoryLimitExceedsMaximum(65_537),
            bytes: preamble + section(2, importedMemory(minimum: 65_537))
        )
        expectError(
            .memoryLimitExceedsMaximum(65_537),
            bytes: preamble + section(5, [1, 0] + unsignedLEB(65_537))
        )
        expectError(
            .memoryLimitExceedsMaximum(65_537),
            bytes: preamble + section(5, [1, 1, 0] + unsignedLEB(65_537))
        )

        expectError(.invalidExportIndex(0), bytes: preamble + section(7, export(kind: 0)))
        expectError(.invalidExportTableIndex(0), bytes: preamble + section(7, export(kind: 1)))
        expectError(.invalidExportMemoryIndex(0), bytes: preamble + section(7, export(kind: 2)))
        expectError(.invalidExportGlobalIndex(0), bytes: preamble + section(7, export(kind: 3)))
        expectError(.invalidExportTagIndex(0), bytes: preamble + section(7, export(kind: 4)))
    }

    @Test("segment validation rejects mismatched data counts and invalid bounds")
    func failures() {
        expectError(.dataCountMismatch(expected: 1, actual: 0), bytes: preamble + section(12, [1]))
        expectError(.invalidLimitRange, bytes: preamble + section(5, [1, 1, 2, 1]))
        expectError(.invalidConstantExpression, bytes: preamble + section(6, [1, 0x7f, 0, 0]))
        expectError(
            .invalidConstantExpression,
            bytes: preamble + section(6, [1, 0x7e, 0, 0x42] + Array(repeating: 0x80, count: 10) + [0x0b])
        )
        expectError(.invalidLimitsFlags(4), bytes: preamble + section(5, [1, 4, 1]))
    }

    private func section(_ id: UInt8, _ payload: [UInt8]) -> [UInt8] { [id, UInt8(payload.count)] + payload }

    private func importedGlobal(valueType: UInt8 = 0x7f, isMutable: Bool = false) -> [UInt8] {
        [1, 1, 0x6d, 1, 0x67, 3, valueType, isMutable ? 1 : 0]
    }

    private func importedMemory(minimum: UInt64) -> [UInt8] {
        [1, 1, 0x6d, 1, 0x6d, 2, 0] + unsignedLEB(minimum)
    }

    private func export(kind: UInt8) -> [UInt8] { [1, 1, 0x78, kind, 0] }

    private func unsignedLEB(_ value: UInt64) -> [UInt8] {
        var value = value
        var bytes: [UInt8] = []
        repeat {
            var byte = UInt8(value & 0x7f)
            value >>= 7
            if value != 0 { byte |= 0x80 }
            bytes.append(byte)
        } while value != 0
        return bytes
    }

    private func expectError(_ expected: WebAssemblyBinaryError, bytes: [UInt8]) {
        do {
            let module = try WebAssemblyModule(bytes: bytes)
            _ = try module.decodeSegments(using: module.decodeDeclarations())
            Issue.record("Expected \(expected), but decoding succeeded")
        } catch let error as WebAssemblyBinaryError { #expect(error == expected) } catch {
            Issue.record("Unexpected \(error)")
        }
    }
}
