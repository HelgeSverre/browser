import Testing

@testable import WebAssembly

@Suite("WebAssembly declarations")
struct WebAssemblyDeclarationTests {
    private let preamble: [UInt8] = [0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00]

    @Test("function signatures, function index spaces, imports, and exports decode independently")
    func declarations() throws {
        let bytes =
            preamble
            + section(1, [2, 0x60, 1, 0x7f, 2, 0x7e, 0x7d, 0x60, 0, 0])
            + section(2, [1, 1, 0x6d, 1, 0x66, 0, 0])
            + section(3, [1, 1])
            + section(7, [2, 3, 0x69, 0x6d, 0x70, 0, 0, 5, 0x6c, 0x6f, 0x63, 0x61, 0x6c, 0, 1])

        let declarations = try WebAssemblyModule(bytes: bytes).decodeDeclarations()

        #expect(
            declarations.functionTypes == [
                .init(parameters: [.i32], results: [.i64, .f32]),
                .init(parameters: [], results: []),
            ]
        )
        #expect(
            declarations.imports == [
                .init(module: "m", name: "f", descriptor: .function(typeIndex: 0))
            ]
        )
        #expect(declarations.definedFunctionTypeIndices == [1])
        #expect(declarations.indexSpaces.importedFunctionCount == 1)
        #expect(declarations.indexSpaces.definedFunctionCount == 1)
        #expect(
            declarations.exports == [
                .init(name: "imp", descriptor: .function(index: 0)),
                .init(name: "local", descriptor: .function(index: 1)),
            ]
        )

        // Names compare by Unicode scalar sequence, without normalization.
        let exports: [UInt8] = [2, 2, 0xc3, 0xa9, 0, 0, 3, 0x65, 0xcc, 0x81, 0, 0]
        let distinct = try WebAssemblyModule(bytes: preamble + section(7, exports)).decodeDeclarations()
        #expect(distinct.exports.map { Array($0.name.utf8) } == [[0xc3, 0xa9], [0x65, 0xcc, 0x81]])
    }

    @Test(
        "declaration sections reject invalid names, trailing bytes, bad types, duplicate exports, and bounded vectors"
    )
    func declarationFailures() {
        expectError(
            .invalidUTF8Name,
            bytes: preamble + section(2, [1, 1, 0xff, 1, 0x66, 0, 0])
        )
        expectError(
            .sectionPayloadHasTrailingBytes(.type),
            bytes: preamble + section(1, [1, 0x60, 0, 0, 0xff])
        )
        expectError(
            .invalidTypeIndex(1),
            bytes: preamble + section(1, [1, 0x60, 0, 0]) + section(3, [1, 1])
        )
        expectError(
            .duplicateExportName("x"),
            bytes: preamble + section(7, [2, 1, 0x78, 0, 0, 1, 0x78, 0, 0])
        )
        expectError(
            .vectorLengthExceedsLimit(actual: 1, limit: 0),
            bytes: preamble + section(1, [1, 0x60, 0, 0]),
            limits: .init(
                maximumModuleSize: 1024,
                maximumSectionCount: 8,
                maximumSectionSize: 128,
                maximumVectorLength: 0,
                maximumNameByteLength: 32
            )
        )
    }

    @Test("function signatures retain nullable indexed reference types")
    func indexedReferenceType() throws {
        let bytes = preamble + section(1, [1, 0x60, 1, 0x63, 0, 0])
        let declarations = try WebAssemblyModule(bytes: bytes).decodeDeclarations()

        #expect(
            declarations.functionTypes[0].parameters == [
                .reference(.init(isNullable: true, heapType: .indexed(0)))
            ]
        )
    }

    @Test("Descriptor clauses occur once in order and link both ways inside a recursive group")
    func descriptorDeclarations() throws {
        let record: [UInt8] = [0x5f, 1, 0x7e, 0]
        let start: [UInt8] = [1, 0x4e, 3, 0x4d, 1] + record
        let end: [UInt8] = record + [0x4c, 1] + record
        // The middle type describes the first and has a descriptor of its own.
        _ = try wasmTestModule([(1, start + [0x4c, 0, 0x4d, 2] + end)])
        for prefix: [UInt8] in [[0x4c, 0, 0x4c, 0], [0x4d, 2, 0x4c, 0], [0x4d, 2, 0x4d, 2]] {
            expectError(
                .unsupportedCompositeType(prefix[2]),
                bytes: preamble + section(1, start + prefix + end)
            )
        }
        for prefix: [UInt8] in [[0x4d, 2], [0x4c, 0, 0x4d, 3], [0x4c, 0, 0x4d, 1]] {
            #expect(throws: WebAssemblyBinaryError.self) {
                try wasmTestModule([(1, start + prefix + end)])
            }
        }
    }

    @Test("A described struct and its descriptor inherit together and have matching finality")
    func descriptorInheritance() throws {
        let open: [UInt8] = [0x50, 0]
        let pair: [UInt8] = [0x4e, 2] + open + [0x4d, 1, 0x5f, 0] + open + [0x4c, 0, 0x5f, 0]
        let base: [UInt8] = [2] + pair + [0x4e, 2, 0x4f, 1, 0, 0x4d, 3, 0x5f, 1, 0x7f, 0]
        let descriptor: [UInt8] = [0x4c, 2, 0x5f, 0]
        _ = try wasmTestModule([(1, base + [0x4f, 1, 1] + descriptor)])
        for parent: [UInt8] in [[], [0x50, 1, 1], [0x4f, 1, 0]] {
            #expect(throws: WebAssemblyBinaryError.self) {
                try wasmTestModule([(1, base + parent + descriptor)])
            }
        }
        // Ordinary struct.new and struct.new_default have no descriptor operand.
        for opcode: UInt8 in [0, 1] {
            let initializer: [UInt8] = [1, 0x64, 0, 0, 0xfb, opcode, 0, 0x0b]
            #expect(throws: WebAssemblyValidationError.typeMismatch) {
                try wasmTestModule([(1, [1] + pair), (6, initializer)])
            }
        }
    }

    @Test("non-function import descriptors retain their separate index spaces")
    func externalImportDescriptors() throws {
        let bytes =
            preamble
            + section(1, [1, 0x60, 0, 0])
            + section(
                2,
                [
                    5,
                    1, 0x61, 1, 0x66, 0, 0,
                    1, 0x61, 1, 0x74, 1, 0x70, 0, 1,
                    1, 0x61, 1, 0x6d, 2, 0, 1,
                    1, 0x61, 1, 0x67, 3, 0x7f, 1,
                    1, 0x61, 1, 0x78, 4, 0, 0,
                ]
            )

        let declarations = try WebAssemblyModule(bytes: bytes).decodeDeclarations()
        #expect(declarations.indexSpaces.importedFunctionCount == 1)
        #expect(declarations.indexSpaces.importedTableCount == 1)
        #expect(declarations.indexSpaces.importedMemoryCount == 1)
        #expect(declarations.indexSpaces.importedGlobalCount == 1)
        #expect(declarations.indexSpaces.importedTagCount == 1)
    }

    private func section(_ id: UInt8, _ payload: [UInt8]) -> [UInt8] {
        [id, UInt8(payload.count)] + payload
    }

    private func expectError(
        _ expected: WebAssemblyBinaryError,
        bytes: [UInt8],
        limits: WebAssemblyDecodingLimits = .default
    ) {
        do {
            _ = try WebAssemblyModule(bytes: bytes, limits: limits).decodeDeclarations()
            Issue.record("Expected \(expected), but decoding succeeded")
        } catch let error as WebAssemblyBinaryError {
            #expect(error == expected)
        } catch {
            Issue.record("Expected WebAssemblyBinaryError, got \(error)")
        }
    }
}
