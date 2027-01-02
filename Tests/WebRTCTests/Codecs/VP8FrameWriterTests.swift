import Testing

@testable import VP8

@Suite("VP8 frame writer")
struct VP8FrameWriterTests {
    @Test("Boolean encoder survives output carries and flushes a complete partition")
    func booleanEncoderRoundTripsLongMixedSequence() throws {
        var values = (0..<2_000).map { (($0 * 17 + 3) & 1, ($0 * 37 + 1) & 0xFF) }
        // Exercise long normalization shifts at different byte boundaries.
        for probability in [0, 255, 1, 254] {
            for _ in 0..<17 { values.append((probability > 127 ? 1 : 0, probability)) }
        }
        var encoder = VP8BooleanEncoder()
        for (bit, probability) in values { encoder.write(bit, probability: probability) }

        var decoder = try VP8BooleanDecoder(encoder.finish()[...])
        for (bit, probability) in values {
            #expect(try decoder.read(probability: probability) == bit)
        }
    }

    @Test("Key frame emits skipped DC macroblocks after coefficient updates")
    func keyFrameRoundTripsHeaderAndModes() throws {
        var parsed = try VP8FrameHeader.parse(
            VP8FrameWriter.frame(
                width: 20,
                height: 18,
                keyFrame: true,
                quantizer: 24,
                skipped: [true, true, true, true],
                tokens: []
            ),
            previous: nil
        )
        var coefficients = VP8CoefficientDecoder()
        try coefficients.update(&parsed.control, header: parsed.header)
        var modes = VP8ModeDecoder()
        var segments = [Int](repeating: 0, count: 4)
        let macroblocks = try modes.decode(&parsed.control, header: parsed.header, segments: &segments)

        #expect(parsed.header.width == 20)
        #expect(parsed.header.height == 18)
        for macroblock in macroblocks {
            #expect(macroblock.skip)
            #expect(macroblock.reference == .intra)
            #expect(macroblock.mode == .dc)
            #expect(macroblock.chromaMode == .dc)
        }
    }

    @Test("Inter frame emits skipped last-reference zero-motion macroblocks")
    func interFrameRoundTripsHeaderAndModes() throws {
        let key = try VP8FrameHeader.parse(
            VP8FrameWriter.frame(
                width: 20,
                height: 18,
                keyFrame: true,
                quantizer: 24,
                skipped: [true, true, true, true],
                tokens: []
            ),
            previous: nil
        )
        var parsed = try VP8FrameHeader.parse(
            VP8FrameWriter.frame(
                width: 20,
                height: 18,
                keyFrame: false,
                quantizer: 24,
                skipped: [true, true, true, true],
                tokens: []
            ),
            previous: key.header
        )
        var coefficients = VP8CoefficientDecoder()
        try coefficients.update(&parsed.control, header: parsed.header)
        var modes = VP8ModeDecoder()
        var segments = [Int](repeating: 0, count: 4)
        let macroblocks = try modes.decode(&parsed.control, header: parsed.header, segments: &segments)

        #expect(!parsed.header.keyFrame)
        #expect(parsed.header.refreshLast)
        for macroblock in macroblocks {
            #expect(macroblock.skip)
            #expect(macroblock.reference == .last)
            #expect(macroblock.mode == .zero)
            #expect(macroblock.chromaMode == .zero)
        }
    }
}
