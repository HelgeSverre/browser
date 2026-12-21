import Testing

@testable import VP8

@Suite("VP8 coefficient-token encoder")
struct VP8CoefficientEncoderTests {
    @Test func preservesCoefficientScanOrderContextsAndSkippedMacroblocks() throws {
        let quantizer = 20
        let columns = 3
        var tokenEncoder = VP8CoefficientEncoder(columns: columns)

        let first = coefficients(
            y: [(0, 1, 1), (0, 4, -2), (1, 14, 67), (1, 15, 34)],
            u: [(0, 0, -3), (3, 6, 5)],
            v: [(2, 11, -19)],
            y2: [(0, 0, 3), (0, 1, -5)]
        )
        let third = coefficients(
            y: [(0, 1, -1), (7, 2, 7), (15, 13, -2_114), (15, 15, -66)],
            u: [(1, 3, 18)],
            v: [(3, 9, -2)],
            y2: [(0, 0, 4), (0, 6, -11)]
        )
        tokenEncoder.encode(first, column: 0, skipped: false)
        tokenEncoder.encode([], column: 1, skipped: true)
        tokenEncoder.encode(third, column: 2, skipped: false)

        let frame = try VP8FrameWriter.frame(
            width: 48,
            height: 16,
            keyFrame: true,
            quantizer: quantizer,
            skipped: [false, true, false],
            tokens: tokenEncoder.finish()
        )
        var parsed = try VP8FrameHeader.parse(frame, previous: nil)
        var decoder = VP8CoefficientDecoder()
        try decoder.update(&parsed.control, header: parsed.header)
        var modes = VP8ModeDecoder()
        var segments = [Int](repeating: 0, count: blocksPerFrame(width: 48, height: 16))
        let blocks = try modes.decode(&parsed.control, header: parsed.header, segments: &segments)

        let decodedFirst = try decoder.decode(&parsed.partitions[0], block: blocks[0], column: 0)
        #expect(decodedFirst.empty == false)
        #expect(decodedFirst.0 == expectedResidual(first, quantizer: quantizer))

        let decodedSkipped = try decoder.decode(&parsed.partitions[0], block: blocks[1], column: 1)
        #expect(decodedSkipped.empty)
        #expect(decodedSkipped.0 == [Int](repeating: 0, count: 24 * 16))

        let decodedThird = try decoder.decode(&parsed.partitions[0], block: blocks[2], column: 2)
        #expect(decodedThird.empty == false)
        #expect(decodedThird.0 == expectedResidual(third, quantizer: quantizer))
    }

    private func coefficients(
        y: [(Int, Int, Int)],
        u: [(Int, Int, Int)],
        v: [(Int, Int, Int)],
        y2: [(Int, Int, Int)]
    ) -> [Int] {
        var result = [Int](repeating: 0, count: 25 * 16)
        for (block, coefficient, value) in y { result[block * 16 + coefficient] = value }
        for (block, coefficient, value) in u { result[(16 + block) * 16 + coefficient] = value }
        for (block, coefficient, value) in v { result[(20 + block) * 16 + coefficient] = value }
        for (block, coefficient, value) in y2 { result[(24 + block) * 16 + coefficient] = value }
        return result
    }

    private func expectedResidual(_ coefficients: [Int], quantizer: Int) -> [Int] {
        let dc = VP8CoefficientTables.dcQuantizers[quantizer]
        let ac = VP8CoefficientTables.acQuantizers[quantizer]
        let y2DC = dc * 2
        let y2AC = max(8, ac * 155 / 100)
        let y2 = dequantize(block(24, coefficients), dc: y2DC, ac: y2AC)
        let lumaDC = VP8CoefficientDecoder.inverseWalsh(y2)
        var result = [Int]()
        result.reserveCapacity(24 * 16)
        for index in 0..<16 {
            var values = block(index, coefficients)
            values[0] = lumaDC[index]
            result += VP8CoefficientDecoder.inverseDCT(dequantize(values, dc: 1, ac: ac))
        }
        for index in 16..<24 {
            result += VP8CoefficientDecoder.inverseDCT(dequantize(block(index, coefficients), dc: dc, ac: ac))
        }
        return result
    }

    private func block(_ index: Int, _ coefficients: [Int]) -> [Int] {
        let start = index * 16
        return Array(coefficients[start..<(start + 16)])
    }

    private func dequantize(_ values: [Int], dc: Int, ac: Int) -> [Int] {
        values.enumerated().map { index, value in value * (index == 0 ? dc : ac) }
    }

    private func blocksPerFrame(width: Int, height: Int) -> Int {
        ((width + 15) / 16) * ((height + 15) / 16)
    }
}
