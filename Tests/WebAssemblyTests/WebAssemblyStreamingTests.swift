import Synchronization
import Testing

@testable import WebAssembly

@Suite("Streaming WebAssembly validation")
struct WebAssemblyStreamingTests {
    let preamble: [UInt8] = [0, 97, 115, 109, 1, 0, 0, 0]
    let declarations: [UInt8] = [1, 4, 1, 0x60, 0, 0, 3, 3, 2, 0, 0]

    @Test("complete functions validate before later bodies and data")
    func delayedSuffix() throws {
        let prefix = preamble + declarations + [12, 1, 1, 10, 10, 2, 5, 0, 0xfc, 9, 0, 0x0b]
        var decoder = WebAssemblyStreamingDecoder()
        try decoder.append(prefix)
        #expect(decoder.validatedFunctionCount == 1)
        try decoder.append([2, 0, 0x0b])
        #expect(decoder.validatedFunctionCount == 2)
        var missingData = decoder
        #expect(throws: WebAssemblyBinaryError.dataCountMismatch(expected: 1, actual: 0)) {
            try missingData.finish()
        }
        try decoder.append([11, 4, 1, 1, 1, 27])
        let complete = try decoder.finish()
        let range = try #require(complete.segments.data.first?.byteRange)
        #expect(complete.module.bytes[range] == [27])

        var invalid = WebAssemblyStreamingDecoder()
        #expect(throws: WebAssemblyValidationError.invalidData(1)) {
            try invalid.append(prefix.dropLast(2) + [1, 0x0b])
        }
    }

    @Test("a split size, count or body preserves instruction offsets and source ranges")
    func split() throws {
        let code: [UInt8] = [10, 0x89, 0, 0x82, 0, 0x82, 0, 0, 0x0b, 2, 0, 0x0b]
        let data: [UInt8] = [11, 5, 1, 1, 2, 42, 43]
        let bytes = preamble + declarations + code + data
        let expected = try WebAssemblyModule(bytes: bytes).validate()
        for split in 0...bytes.count {
            var stream = WebAssemblyStreamingDecoder()
            try stream.append(bytes.prefix(split))
            try stream.append(bytes.dropFirst(split))
            let actual = try stream.finish()
            #expect(actual.module == expected.module)
            #expect(actual.functions.map(\.body) == expected.functions.map(\.body))
            #expect(actual.segments == expected.segments)
            #expect(actual.functions.map(\.instructions) == expected.functions.map(\.instructions))
        }
    }

    @Test(
        "incomplete code reports the original section size and rejected instructions report absolute offsets"
    )
    func bodyBoundary() throws {
        let prefix = preamble + declarations + [10, 8, 2, 3, 0]
        var stream = WebAssemblyStreamingDecoder()
        try stream.append(prefix)
        var truncated = stream
        #expect(throws: WebAssemblyBinaryError.truncatedSectionPayload(expected: 8, remaining: 3)) {
            try truncated.finish()
        }
        try stream.append([0xff])
        #expect(throws: WebAssemblyValidationError.unsupportedInstruction(opcode: 0xff, offset: prefix.count))
        {
            try stream.append([0x0b])
        }
    }

    @Test("byte, instruction and nesting limits survive chunk boundaries")
    func bounds() throws {
        let prefix = preamble + declarations + [10, 10, 2, 2, 0, 0x0b]
        let block: [UInt8] = [5, 0, 2, 0x40, 0x0b, 0x0b]
        var size = WebAssemblyStreamingDecoder(limits: .init(maximumModuleSize: prefix.count))
        try size.append(prefix)
        #expect(
            throws: WebAssemblyBinaryError.moduleSizeExceedsLimit(
                actual: prefix.count + block.count,
                limit: prefix.count
            )
        ) {
            try size.append(block)
        }
        var instructions = WebAssemblyStreamingDecoder(validationLimits: .init(maximumInstructions: 3))
        try instructions.append(prefix)
        #expect(throws: WebAssemblyValidationError.instructionLimit) { try instructions.append(block) }
        var nesting = WebAssemblyStreamingDecoder(validationLimits: .init(maximumNesting: 0))
        try nesting.append(prefix)
        #expect(throws: WebAssemblyValidationError.nestingLimit) { try nesting.append(block) }
    }

    @Test("cancellation stops the stream and discards an otherwise valid result")
    func cancellation() throws {
        let cancelled = Mutex(false)
        var stream = WebAssemblyStreamingDecoder(isCancelled: { cancelled.withLock { $0 } })
        try stream.append(preamble + declarations + [10, 7, 2, 2, 0, 0x0b])
        cancelled.withLock { $0 = true }
        #expect(throws: CancellationError.self) { try stream.append([2, 0, 0x0b]) }
        cancelled.withLock { $0 = false }
        #expect(throws: CancellationError.self) { try stream.finish() }
    }
}
