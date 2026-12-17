import Testing

@testable import WebAssembly

@Suite("WebAssembly function bodies")
struct WebAssemblyFunctionBodyTests {
    private let preamble: [UInt8] = [0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]

    @Test("function bodies retain compressed locals and expression ranges")
    func functionBodies() throws {
        let bytes =
            preamble
            + section(1, [1, 0x60, 2, 0x7f, 0x7e, 2, 0x7f, 0x7e])
            + section(3, [1, 0])
            + section(10, [1, 6, 2, 3, 0x7f, 1, 0x7e, 0x0b])
        let module = try WebAssemblyModule(bytes: bytes)
        let bodies = try module.decodeFunctionBodies(using: module.decodeDeclarations())
        let body = try #require(bodies.functions.first)

        #expect(bodies.functions.count == 1)
        #expect(body.parameterCount == 2)
        #expect(body.localCount == 4)
        #expect(body.expressionRange == bytes.index(before: bytes.endIndex)..<bytes.endIndex)
        #expect(body.parameter(at: 0) == .i32)
        #expect(body.parameter(at: 1) == .i64)
        #expect(body.parameter(at: 2) == nil)
        #expect(body.local(at: 0) == .i32)
        #expect(body.local(at: 3) == .i64)
        #expect(body.local(at: 4) == nil)
        #expect(body.valueType(at: 0) == .i32)
        #expect(body.valueType(at: 5) == .i64)
        #expect(body.valueType(at: 6) == nil)
    }

    @Test("empty and omitted function and code sections agree")
    func emptySections() throws {
        for bytes in [
            preamble,
            preamble + section(3, [0]),
            preamble + section(10, [0]),
            preamble + section(3, [0]) + section(10, [0]),
        ] {
            let module = try WebAssemblyModule(bytes: bytes)
            let bodies = try module.decodeFunctionBodies(using: module.decodeDeclarations())
            #expect(bodies.functions.isEmpty)
        }
    }

    @Test("function and code section counts must match")
    func functionAndCodeCounts() {
        expectBodyError(
            .functionAndCodeCountMismatch(functionCount: 1, codeCount: 0),
            bytes: preamble + definedFunction
        )
        expectBodyError(
            .functionAndCodeCountMismatch(functionCount: 0, codeCount: 1),
            bytes: preamble + section(10, [1, 2, 0, 0x0b])
        )
    }

    @Test("body lengths, local types, and local totals are bounded before expansion")
    func bodyFailures() throws {
        expectBinaryError(
            .vectorLengthExceedsLimit(actual: 1, limit: 0),
            bytes: preamble + section(10, [1]),
            limits: .init(maximumVectorLength: 0)
        )
        expectBodyError(
            .bodySizeExceedsRemaining(expected: 3, remaining: 2),
            bytes: preamble + definedFunction + section(10, [1, 3, 0, 0x0b])
        )
        expectBinaryError(
            .invalidValueType(0),
            bytes: preamble + definedFunction + section(10, [1, 3, 1, 1, 0])
        )
        expectBinaryError(
            .sectionPayloadHasTrailingBytes(.code),
            bytes: preamble + section(10, [0, 0xff])
        )
        let bytes = preamble + definedFunction + section(10, [1, 6, 1, 0x81, 0x80, 0x40, 0x7f, 0x0b])
        let module = try WebAssemblyModule(bytes: bytes)
        let bodies = try module.decodeFunctionBodies(using: module.decodeDeclarations())
        #expect(bodies.functions.first?.local(at: 1_048_576) == .i32)
        expectBodyError(
            .localCountExceedsLimit(actual: 1_048_577, limit: 8),
            bytes: bytes,
            limits: .init(maximumVectorLength: 8)
        )
    }

    @Test("parameter and local totals leave every local index representable")
    func parameterAndLocalCountOverflow() {
        expectBodyError(
            .totalLocalCountOverflow(actual: 4_294_967_296),
            bytes:
                preamble
                + section(1, [1, 0x60, 1, 0x7f, 0])
                + section(3, [1, 0])
                + section(10, [1, 8, 1, 0xff, 0xff, 0xff, 0xff, 0x0f, 0x7f, 0x0b])
        )
    }

    @Test("indexed local reference types resolve against module types")
    func localReferenceTypeIndices() {
        expectBinaryError(
            .invalidTypeIndex(1),
            bytes:
                preamble
                + section(1, [1, 0x60, 0, 0])
                + section(3, [1, 0])
                + section(10, [1, 5, 1, 1, 0x63, 1, 0x0b])
        )
    }

    private func section(_ id: UInt8, _ payload: [UInt8]) -> [UInt8] {
        [id, UInt8(payload.count)] + payload
    }

    private var definedFunction: [UInt8] {
        section(1, [1, 0x60, 0, 0]) + section(3, [1, 0])
    }

    private func expectBodyError(
        _ expected: WebAssemblyFunctionBodyError,
        bytes: [UInt8],
        limits: WebAssemblyDecodingLimits = .default
    ) {
        do {
            let module = try WebAssemblyModule(bytes: bytes, limits: limits)
            _ = try module.decodeFunctionBodies(using: module.decodeDeclarations())
            Issue.record("Expected \(expected), but decoding succeeded")
        } catch let error as WebAssemblyFunctionBodyError {
            #expect(error == expected)
        } catch {
            Issue.record("Expected WebAssemblyFunctionBodyError, got \(error)")
        }
    }

    private func expectBinaryError(
        _ expected: WebAssemblyBinaryError,
        bytes: [UInt8],
        limits: WebAssemblyDecodingLimits = .default
    ) {
        do {
            let module = try WebAssemblyModule(bytes: bytes, limits: limits)
            _ = try module.decodeFunctionBodies(using: module.decodeDeclarations())
            Issue.record("Expected \(expected), but decoding succeeded")
        } catch let error as WebAssemblyBinaryError {
            #expect(error == expected)
        } catch {
            Issue.record("Expected WebAssemblyBinaryError, got \(error)")
        }
    }
}
