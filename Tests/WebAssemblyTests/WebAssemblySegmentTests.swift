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

    @Test("segment validation rejects mismatched data counts and invalid bounds")
    func failures() {
        expectError(.dataCountMismatch(expected: 1, actual: 0), bytes: preamble + section(12, [1]))
        expectError(.invalidLimitRange, bytes: preamble + section(5, [1, 1, 2, 1]))
        expectError(.invalidConstantExpression, bytes: preamble + section(6, [1, 0x7f, 0, 0]))
    }

    private func section(_ id: UInt8, _ payload: [UInt8]) -> [UInt8] { [id, UInt8(payload.count)] + payload }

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
