import Testing

@testable import WebAssembly

@Suite("WebAssembly instruction validation")
struct WebAssemblyInstructionTests {
    @Test("the outer end must consume the entire body with exactly its declared results")
    func resultStack() throws {
        try check([0x41, 1, 0x0b], results: [0x7f])
        let invalid: [([UInt8], Failure)] = [
            ([], .missingEnd), ([0x0b], .stackUnderflow), ([0x42, 1, 0x0b], .typeMismatch),
            ([0x41, 1, 0x0b, 1], .trailingInstructions), ([0x41, 1, 0x41, 2, 0x0b], .extraOperands),
            ([0x41, 1, 0x02, 0x40, 0x0b], .missingEnd), ([0x41, 1, 0x05, 0x0b], .unexpectedElse),
        ]
        for (expression, error) in invalid {
            #expect(throws: error) { try check(expression, results: [0x7f]) }
        }
    }

    @Test("unreachable code supplies missing operands but still checks concrete operands and indices")
    func unreachable() throws {
        try check([0, 0x1b, 0x7c, 0x0b], results: [0x7e])
        #expect(throws: Failure.typeMismatch) { try check([0, 0xd4, 0x45, 0x0b], results: [0x7f]) }
        #expect(throws: Failure.typeMismatch) { try check([0, 0x41, 1, 0x7c, 0x1a, 0x0b]) }
        #expect(throws: Failure.invalidLocal(0)) { try check([0, 0x20, 0, 0x1a, 0x0b]) }
        #expect(throws: Failure.stackUnderflow) { try check([0, 0x02, 0x40, 0x1a, 0x0b, 0x0b]) }
        #expect(throws: Failure.invalidLabel(1)) { try check([0, 0x0c, 1, 0x0b]) }
    }

    private typealias Failure = WebAssemblyValidationError

    @Test("custom names use bounded UTF-8 and tables respect the address width")
    func auxiliarySections() throws {
        let named = try makeModule([0x0b], sections: section(0, [1, 0x78, 0xff]))
        _ = try named.validate()
        let malformed = try makeModule([0x0b], sections: section(0, [1, 0xff]))
        #expect(throws: WebAssemblyBinaryError.invalidUTF8Name) { try malformed.validate() }
        let oversized = section(4, [1, 0x70, 0, 0x80, 0x80, 0x80, 0x80, 0x10])
        #expect(throws: WebAssemblyBinaryError.invalidLimitRange) {
            try makeModule([0x0b], sections: oversized).validate()
        }
    }

    @Test("element expressions declare function references and type table initializers")
    func elementExpressions() throws {
        let references = section(9, [1, 7, 0x70, 2, 0xd0, 0x70, 0x0b, 0xd2, 0, 0x0b])
        let function: [UInt8] = [0xd2, 0, 0xd1, 0x0b]
        _ = try makeModule(function, results: [0x7f], sections: references).validate()
        #expect(throws: Failure.undeclaredFunction(0)) {
            try check(function, results: [0x7f])
        }
        let table = section(4, [1, 0x6f, 0, 1])
        let elements = section(9, [1, 5, 0x6f, 1, 0xd0, 0x6f, 0x0b])
        let initialize: [UInt8] = [0x41, 0, 0x41, 0, 0x41, 1, 0xfc, 12, 0, 0, 0x0b]
        _ = try makeModule(initialize, sections: table + elements).validate()
        #expect(throws: Failure.typeMismatch) {
            try makeModule(initialize, sections: table + references).validate()
        }
    }

    @Test("block signatures carry parameters into both arms and results out")
    func signatures() throws {
        let signature: [UInt8] = [0x60, 1, 0x7f, 2, 0x7f, 0x7e]
        let prefix: [UInt8] = [0x41, 1, 0x41, 0, 4, 1, 0x42, 2]
        let module = try makeModule(
            prefix + [5, 0x42, 3, 0x0b, 0x0b],
            results: [0x7f, 0x7e],
            extraType: signature
        )
        let body = try #require(module.validate().functions.first)
        let instructions = body.instructions
        guard case .ifThen(_, _, let alternate) = instructions[2],
            case .else(let end) = instructions[Int(alternate)]
        else {
            Issue.record("Missing alternate arm")
            return
        }
        #expect(instructions[Int(end)] == .end)
        #expect(throws: Failure.missingElse) {
            try makeModule(prefix + [0x0b, 0x0b], results: [0x7f, 0x7e], extraType: signature).validate()
        }
        #expect(throws: Failure.unexpectedElse) {
            try check([0x41, 0, 4, 0x40, 5, 5, 0x0b, 0x0b])
        }
    }

    @Test("loop labels take parameters, other branches take results, and every table target must match")
    func labels() throws {
        let signature: [UInt8] = [0x60, 1, 0x7e, 1, 0x7f]
        let loop: [UInt8] = [0x42, 0, 3, 1, 0x41, 0, 0x0d, 0, 0xa7, 0x0b, 0x0b]
        _ = try makeModule(loop, results: [0x7f], extraType: signature).validate()
        try check([2, 0x7f, 0x41, 1, 0x41, 0, 0x0e, 1, 0, 1, 0x0b, 0x0b], results: [0x7f])
        #expect(throws: Failure.inconsistentBranchArity) {
            try check([2, 0x7f, 0, 0x0e, 1, 0, 1, 0x0b, 0x1a, 0x0b])
        }
        #expect(throws: Failure.typeMismatch) {
            try check([2, 0x7e, 0x41, 1, 0x41, 0, 0x0e, 1, 0, 1, 0x0b, 0xa7, 0x0b], results: [0x7f])
        }
    }

    @Test("direct and indirect calls resolve imported functions and consume arguments in order")
    func calls() throws {
        let signature: [UInt8] = [0x60, 2, 0x7f, 0x7e, 0]
        let imports = section(2, [1, 0, 0, 0, 1])
        let table = section(4, [1, 0x70, 0, 1])
        let arguments: [UInt8] = [0x41, 2, 0x42, 3]
        let direct = arguments + [0x10, 0]
        let indirect = arguments + [0x41, 0, 0x11, 1, 0]
        _ = try makeModule(
            direct + indirect + [0x0b],
            imports: imports,
            sections: table,
            extraType: signature
        ).validate()
        #expect(throws: Failure.typeMismatch) {
            try makeModule([0x42, 2, 0x41, 3, 0x10, 0, 0x0b], imports: imports, extraType: signature)
                .validate()
        }
        #expect(throws: WebAssemblyBinaryError.invalidTableIndex(0)) {
            try makeModule(indirect + [0x0b], extraType: signature).validate()
        }
        #expect(throws: Failure.invalidFunction(1)) { try check([0x10, 1, 0x0b]) }
    }

    @Test("local runs with empty entries and mutable globals preserve operand types")
    func variables() throws {
        let locals: [UInt8] = [3, 1, 0x7f, 0, 0x7d, 1, 0x7e]
        let global = section(6, [1, 0x7e, 1, 0x42, 0, 0x0b])
        let expression: [UInt8] = [0x23, 0, 0x22, 1, 0x24, 0, 0x20, 1, 0x0b]
        _ = try makeModule(expression, results: [0x7e], sections: global, locals: locals).validate()
        let immutable = section(6, [1, 0x7e, 0, 0x42, 0, 0x0b])
        #expect(throws: Failure.immutableGlobal(0)) {
            try makeModule(expression, results: [0x7e], sections: immutable, locals: locals).validate()
        }
    }

    @Test("select requires a single explicit type for references")
    func referenceSelect() throws {
        let prefix: [UInt8] = [0xd0, 0x6f, 0xd0, 0x6f, 0x41, 1]
        try check(prefix + [0x1c, 1, 0x6f, 0x0b], results: [0x6f])
        #expect(throws: Failure.typeMismatch) { try check(prefix + [0x1b, 0x0b], results: [0x6f]) }
        #expect(throws: Failure.invalidSelectArity) { try check(prefix + [0x1c, 0, 0x0b]) }
    }

    @Test("saturating conversion and sign extension enforce both operand widths")
    func conversions() throws {
        let value: [UInt8] = [0x43, 0, 0, 0x80, 0x3f]
        try check(value + [0xfc, 4, 0xc4, 0x0b], results: [0x7e])
        #expect(throws: Failure.typeMismatch) { try check(value + [0xfc, 6, 0x0b], results: [0x7e]) }
        #expect(throws: Failure.typeMismatch) { try check(value + [0xfc, 4, 0xc1, 0x0b], results: [0x7f]) }
    }

    @Test("memory operations check alignment, address width, and data-count declarations")
    func memory() throws {
        let memory = section(5, [1, 0, 1])
        let data = section(11, [1, 1, 1, 42])
        let initialize: [UInt8] = [0x41, 0, 0x41, 0, 0x41, 1, 0xfc, 8, 0, 0]
        let load: [UInt8] = [0x41, 0, 0x28, 2, 0, 0x0b]
        _ = try makeModule(
            initialize + load,
            results: [0x7f],
            sections: memory + section(12, [1]),
            data: data
        ).validate()
        #expect(throws: Failure.missingDataCount) {
            try makeModule(initialize + [0x0b], sections: memory, data: data).validate()
        }
        #expect(throws: Failure.invalidAlignment) {
            try makeModule([0, 0x2d, 1, 0, 0x0b], sections: memory).validate()
        }
        #expect(throws: Failure.invalidMemoryOffset) {
            try makeModule([0, 0x28, 0, 0x80, 0x80, 0x80, 0x80, 0x10, 0x0b], sections: memory).validate()
        }
        #expect(throws: WebAssemblyBinaryError.invalidMemoryIndex(0)) { try check(load, results: [0x7f]) }
    }

    @Test("immediates cannot escape their body, and unsupported instructions identify the source byte")
    func immediates() throws {
        #expect(throws: WebAssemblyBinaryError.truncatedSectionContents) { try check([0x44, 0, 0x0b]) }
        #expect(throws: WebAssemblyBinaryError.unsignedLEB32Overflow) {
            try check([0x0c, 0x80, 0x80, 0x80, 0x80, 0x10, 0x0b])
        }
        let module = try makeModule([0xfd, 0x9a, 1, 0x0b])
        #expect(throws: Failure.unsupportedExtendedInstruction(opcode: 0x9a, offset: module.bytes.count - 4))
        {
            try module.validate()
        }
        try check([0, 0x0b], results: [0x7b])
        #expect(throws: Failure.invalidLane) { try check([0, 0xfd, 0x1b, 4, 0x0b]) }
        #expect(throws: Failure.typeMismatch) { try check([0x41, 0, 0xfd, 0x4d, 0x0b]) }
    }

    @Test("bounds cover nested control, live operands, repeated signatures and the full instruction stream")
    func limits() throws {
        let module = try makeModule([2, 0x7f, 0x41, 1, 0x0b, 0x0b], results: [0x7f])
        _ = try module.validate(limits: .init(maximumInstructions: 4, maximumNesting: 1, maximumOperands: 1))
        #expect(throws: Failure.instructionLimit) {
            try module.validate(limits: .init(maximumInstructions: 3))
        }
        #expect(throws: Failure.nestingLimit) { try module.validate(limits: .init(maximumNesting: 0)) }
        #expect(throws: Failure.operandLimit) { try module.validate(limits: .init(maximumOperands: 0)) }
        #expect(throws: Failure.signatureLimit) {
            try module.validate(limits: .init(maximumSignatureValues: 1))
        }
    }

    @Test("exception handling validates throw, throw_ref, and try_table clauses against enclosing labels")
    func exceptionHandlingValidation() throws {
        // type 0: () -> i32, type 1: (i32) -> (), tag 0: type 1
        let tagSection = section(13, [1, 0, 1])
        let validCatch: [UInt8] = [
            0x02, 0x7f,  // block (result i32)
            0x1f, 0x40, 1, 0x00, 0, 0,  // try_table () (catch 0 0)
            0x41, 7, 0x08, 0,  // i32.const 7; throw 0
            0x0b,  // end try_table
            0x41, 9,  // i32.const 9
            0x0b,  // end block
            0x0b,  // end func
        ]
        _ = try makeModule(
            validCatch,
            results: [0x7f],
            sections: tagSection,
            extraType: [0x60, 1, 0x7f, 0]
        ).validate()

        // catch_all targeting () block and throw_ref with exnref
        let validCatchAllAndRef: [UInt8] = [
            0x02, 0x40,  // block ()
            0x1f, 0x40, 1, 0x02, 0,  // try_table () (catch_all 0)
            0xd0, 0x69, 0x0a,  // ref.null exn; throw_ref
            0x0b, 0x0b, 0x0b,
        ]
        _ = try makeModule(validCatchAllAndRef, sections: tagSection, extraType: [0x60, 1, 0x7f, 0])
            .validate()

        // Invalid tag index
        #expect(throws: Failure.invalidTag(0)) {
            try check([0x08, 0, 0x0b])
        }
        // Catch label type mismatch (tag carries i32, outer block expects ())
        #expect(throws: Failure.typeMismatch) {
            try makeModule(
                [0x02, 0x40, 0x1f, 0x40, 1, 0x00, 0, 0, 0x0b, 0x0b, 0x0b],
                sections: tagSection,
                extraType: [0x60, 1, 0x7f, 0]
            ).validate()
        }
        // Catch label index resolved outside try_table: depth 1 is invalid when only function frame encloses it
        #expect(throws: Failure.invalidLabel(1)) {
            try makeModule(
                [0x1f, 0x40, 1, 0x02, 1, 0x0b, 0x0b],
                sections: tagSection,
                extraType: [0x60, 1, 0x7f, 0]
            ).validate()
        }
        // throw_ref rejects non-exnref operands
        #expect(throws: Failure.typeMismatch) {
            try check([0x41, 1, 0x0a, 0x0b])
        }
        // Tag type must have empty results (type 0 is () -> i32); rejected during section decoding.
        #expect(throws: WebAssemblyBinaryError.invalidTypeIndex(0)) {
            try makeModule([0x08, 0, 0x0b], results: [0x7f], sections: section(13, [1, 0, 0])).validate()
        }
        // catch_all_ref pushes non-nullable (ref exn) — compatible with exnref label
        _ = try makeModule(
            [0x02, 0x69, 0x1f, 0x40, 1, 0x03, 0, 0x0b, 0xd0, 0x69, 0x0b, 0x0a, 0x0b],
            sections: tagSection,
            extraType: [0x60, 1, 0x7f, 0]
        ).validate()
    }

    private func check(
        _ expression: [UInt8],
        results: [UInt8] = []
    ) throws {
        let module = try makeModule(expression, results: results)
        _ = try module.validate()
    }

    private func makeModule(
        _ expression: [UInt8],
        results: [UInt8] = [],
        imports: [UInt8] = [],
        sections: [UInt8] = [],
        locals: [UInt8] = [0],
        extraType: [UInt8] = [],
        data: [UInt8] = []
    ) throws -> WebAssemblyModule {
        var bytes: [UInt8] = [0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]
        let signature: [UInt8] = [extraType.isEmpty ? 1 : 2, 0x60, 0, UInt8(results.count)]
        bytes += section(1, signature + results + extraType)
        bytes += imports + section(3, [1, 0]) + sections
        let body = locals + expression
        bytes += section(10, [1, UInt8(body.count)] + body)
        return try WebAssemblyModule(bytes: bytes + data)
    }

    private func section(_ id: UInt8, _ payload: [UInt8]) -> [UInt8] {
        [id, UInt8(payload.count)] + payload
    }
}
