import Testing

@testable import WebRTC

@Suite("VP8 frame headers")
struct VP8FrameHeaderTests {
    @Test("Boolean decoder reads a literal from the high end of its interval")
    func booleanDecoderReadsLiteral() throws {
        var decoder = try VP8BooleanDecoder([0xFF, 0xFF][...])
        #expect(try decoder.literal(4) == 0b1111)
    }

    @Test("Key header reads geometry and default compressed fields")
    func keyHeaderReadsGeometry() throws {
        let frame = keyFrame(width: 20, height: 18, firstPartition: [UInt8](repeating: 0, count: 8))
        var previous = VP8FrameHeader()
        previous.segmentation.quantizers = [1, 2, 3, 4]
        previous.filter.referenceDeltas = [1, 2, 3, 4]
        let parsed = try VP8FrameHeader.parse(frame, previous: previous)

        #expect(parsed.header.keyFrame)
        #expect(parsed.header.showFrame)
        #expect(parsed.header.width == 20)
        #expect(parsed.header.height == 18)
        #expect(parsed.header.horizontalScale == 0)
        #expect(parsed.header.verticalScale == 0)
        #expect(parsed.header.quantization.base == 0)
        #expect(parsed.header.segmentation.quantizers == [0, 0, 0, 0])
        #expect(parsed.header.filter.referenceDeltas == [0, 0, 0, 0])
        #expect(parsed.header.refreshGolden)
        #expect(parsed.header.refreshAlternate)
        #expect(parsed.header.refreshLast)
        #expect(!parsed.header.refreshEntropy)
        #expect(parsed.partitions.count == 1)
    }

    @Test("Inter headers retain unmodified segmentation and filter deltas")
    func interHeaderRetainsPersistentFields() throws {
        var previous = VP8FrameHeader()
        previous.width = 32
        previous.height = 16
        previous.segmentation.quantizers = [1, -2, 3, -4]
        previous.segmentation.filterLevels = [5, -6, 7, -8]
        previous.segmentation.probabilities = [9, 10, 11]
        previous.filter.referenceDeltas = [1, 2, 3, 4]
        previous.filter.modeDeltas = [-1, -2, -3, -4]

        let frame = interFrame(firstPartition: [UInt8](repeating: 0, count: 8))
        let parsed = try VP8FrameHeader.parse(frame, previous: previous)

        #expect(!parsed.header.keyFrame)
        #expect(parsed.header.width == previous.width)
        #expect(parsed.header.height == previous.height)
        #expect(parsed.header.segmentation.quantizers == previous.segmentation.quantizers)
        #expect(parsed.header.segmentation.filterLevels == previous.segmentation.filterLevels)
        #expect(parsed.header.segmentation.probabilities == previous.segmentation.probabilities)
        #expect(parsed.header.filter.referenceDeltas == previous.filter.referenceDeltas)
        #expect(parsed.header.filter.modeDeltas == previous.filter.modeDeltas)
    }

    @Test("Token partition lengths split the trailing frame data")
    func tokenPartitionLengthsSplitFrameData() throws {
        // The first 15 fair bits are zero and the 16th is one. This
        // selects two token partitions after the preceding key fields.
        let headerPartition: [UInt8] = [0, 1, 0, 0, 0, 0]
        let firstTokenPartition: [UInt8] = [0xAA, 0xBB]
        let lastTokenPartition: [UInt8] = [0xCC, 0xDD]
        let frame =
            keyFrame(width: 16, height: 16, firstPartition: headerPartition)
            + [2, 0, 0] + firstTokenPartition + lastTokenPartition
        var parsed = try VP8FrameHeader.parse(frame, previous: nil)

        #expect(parsed.partitions.count == 2)
        var expectedFirst = try VP8BooleanDecoder(firstTokenPartition[...])
        var expectedLast = try VP8BooleanDecoder(lastTokenPartition[...])
        let firstValue = try parsed.partitions[0].literal(8)
        let expectedFirstValue = try expectedFirst.literal(8)
        let lastValue = try parsed.partitions[1].literal(8)
        let expectedLastValue = try expectedLast.literal(8)
        #expect(firstValue == expectedFirstValue)
        #expect(lastValue == expectedLastValue)
    }

    @Test("Malformed key sync code and truncated partitions are rejected")
    func malformedInputsAreRejected() {
        #expect(throws: VP8Error.truncated) {
            try VP8FrameHeader.parse(keyFrame(width: 16, height: 16, firstPartition: [0]), previous: nil)
        }
        var invalidSyncCode = keyFrame(width: 16, height: 16, firstPartition: [0, 0])
        invalidSyncCode[3] = 0
        #expect(throws: VP8Error.self) {
            try VP8FrameHeader.parse(invalidSyncCode, previous: nil)
        }

        let tag = 0x10 | (3 << 5)
        let truncated = [UInt8(tag & 0xFF), UInt8(tag >> 8), UInt8(tag >> 16), 0, 0]
        #expect(throws: VP8Error.self) {
            try VP8FrameHeader.parse(truncated, previous: VP8FrameHeader())
        }
    }

    private func keyFrame(width: Int, height: Int, firstPartition: [UInt8]) -> [UInt8] {
        let tag = 0x10 | (firstPartition.count << 5)
        return [
            UInt8(tag & 0xFF), UInt8((tag >> 8) & 0xFF), UInt8((tag >> 16) & 0xFF),
            0x9D, 0x01, 0x2A,
            UInt8(width & 0xFF), UInt8((width >> 8) & 0x3F),
            UInt8(height & 0xFF), UInt8((height >> 8) & 0x3F),
        ] + firstPartition
    }

    private func interFrame(firstPartition: [UInt8]) -> [UInt8] {
        let tag = 0x11 | (firstPartition.count << 5)
        return [
            UInt8(tag & 0xFF), UInt8((tag >> 8) & 0xFF), UInt8((tag >> 16) & 0xFF),
        ] + firstPartition
    }
}
