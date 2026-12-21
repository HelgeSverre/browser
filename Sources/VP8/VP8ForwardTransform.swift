/// Forward transforms and scalar quantization for the restricted VP8 encoder.
///
/// The encoder uses the same fixed-point arithmetic as RFC 6386 section 14
/// uses in reverse.  Keeping the reconstruction beside the quantizer makes a
/// macroblock's reconstructed reference pixels explicit to its caller.
struct VP8ForwardTransform {
    private let yDC: Int
    private let yAC: Int
    private let y2DC: Int
    private let y2AC: Int
    private let uvDC: Int
    private let uvAC: Int

    init(quantizer: Int) {
        // VP8 quantizer indices are defined over 0...127.  Clamp instead of
        // allowing a caller supplied value to address a table out of bounds.
        let index = min(max(quantizer, 0), VP8CoefficientTables.dcQuantizers.count - 1)
        yDC = VP8CoefficientTables.dcQuantizers[index]
        yAC = VP8CoefficientTables.acQuantizers[index]
        y2DC = yDC * 2
        y2AC = max(8, yAC * 155 / 100)
        uvDC = min(132, yDC)
        uvAC = yAC
    }

    /// Transforms the 24 residual 4×4 blocks of one macroblock.
    ///
    /// The returned coefficients use natural within-block order.  Blocks
    /// 0...15 are luma, 16...19 are U, 20...23 are V, and block 24 contains
    /// the luma DC Walsh coefficients.  This is the representation consumed
    /// by `VP8CoefficientEncoder` before it writes coefficients in scan order.
    func transform(_ residual: [Int]) -> (coefficients: [Int], reconstructed: [Int], skipped: Bool) {
        precondition(residual.count == 24 * 16)
        guard !residual.allSatisfy({ $0 == 0 }) else {
            return (
                [Int](repeating: 0, count: 25 * 16),
                [Int](repeating: 0, count: 24 * 16),
                true
            )
        }

        var coefficients = [Int](repeating: 0, count: 25 * 16)
        var lumaDC = [Int](repeating: 0, count: 16)

        for block in 0..<16 {
            let source = Array(residual[(block * 16)..<(block + 1) * 16])
            let transformed = Self.forwardDCT(source)
            lumaDC[block] = transformed[0]
            var quantized = Self.quantize(transformed, dc: 1, ac: yAC)
            // Luma DC is represented collectively by Y2.  The individual
            // luma blocks start at coefficient one when Y2 is present.
            quantized[0] = 0
            coefficients.replaceSubrange((block * 16)..<(block + 1) * 16, with: quantized)
        }

        let y2 = Self.quantize(Self.forwardWalsh(lumaDC), dc: y2DC, ac: y2AC)
        coefficients.replaceSubrange((24 * 16)..<(25 * 16), with: y2)

        for block in 16..<24 {
            let source = Array(residual[(block * 16)..<(block + 1) * 16])
            let quantized = Self.quantize(Self.forwardDCT(source), dc: uvDC, ac: uvAC)
            coefficients.replaceSubrange((block * 16)..<(block + 1) * 16, with: quantized)
        }

        let skipped = coefficients.allSatisfy { $0 == 0 }
        return (coefficients, reconstruct(coefficients), skipped)
    }

    private func reconstruct(_ coefficients: [Int]) -> [Int] {
        precondition(coefficients.count == 25 * 16)
        let y2 = Array(coefficients[(24 * 16)..<(25 * 16)])
        let lumaDC = VP8CoefficientDecoder.inverseWalsh(Self.dequantize(y2, dc: y2DC, ac: y2AC))
        var result = [Int]()
        result.reserveCapacity(24 * 16)

        for block in 0..<16 {
            var values = Array(coefficients[(block * 16)..<(block + 1) * 16])
            values[0] = lumaDC[block]
            result += VP8CoefficientDecoder.inverseDCT(Self.dequantize(values, dc: 1, ac: yAC))
        }
        for block in 16..<24 {
            let values = Array(coefficients[(block * 16)..<(block + 1) * 16])
            result += VP8CoefficientDecoder.inverseDCT(Self.dequantize(values, dc: uvDC, ac: uvAC))
        }
        return result
    }

    private static func quantize(_ values: [Int], dc: Int, ac: Int) -> [Int] {
        values.enumerated().map { index, value in
            let step = index == 0 ? dc : ac
            guard value != 0 else { return 0 }
            let magnitude = (abs(value) + step / 2) / step
            return value < 0 ? -magnitude : magnitude
        }
    }

    private static func dequantize(_ values: [Int], dc: Int, ac: Int) -> [Int] {
        values.enumerated().map { index, value in value * (index == 0 ? dc : ac) }
    }

    /// RFC 6386 section 14.4, run in the forward direction.
    private static func forwardDCT(_ input: [Int]) -> [Int] {
        precondition(input.count == 16)
        var intermediate = [Int](repeating: 0, count: 16)
        for column in 0..<4 {
            let a = input[column] + input[12 + column]
            let b = input[4 + column] + input[8 + column]
            let c = input[4 + column] - input[8 + column]
            let d = input[column] - input[12 + column]
            intermediate[column] = (a + b) << 3
            intermediate[8 + column] = (a - b) << 3
            // The cosine constants have 12 fractional bits. Retain the
            // same three bits of precision as the even frequencies above.
            intermediate[4 + column] = (c * 2_217 + d * 5_352 + 256) >> 9
            intermediate[12 + column] = (d * 2_217 - c * 5_352 + 256) >> 9
        }
        var output = [Int](repeating: 0, count: 16)
        for row in 0..<4 {
            let offset = row * 4
            let a = intermediate[offset] + intermediate[offset + 3]
            let b = intermediate[offset + 1] + intermediate[offset + 2]
            let c = intermediate[offset + 1] - intermediate[offset + 2]
            let d = intermediate[offset] - intermediate[offset + 3]
            output[offset] = (a + b + 8) >> 4
            output[offset + 2] = (a - b + 8) >> 4
            output[offset + 1] = (c * 2_217 + d * 5_352 + 32_768) >> 16
            output[offset + 3] = (d * 2_217 - c * 5_352 + 32_768) >> 16
        }
        return output
    }

    /// RFC 6386 section 14.3, run in the forward direction.
    private static func forwardWalsh(_ input: [Int]) -> [Int] {
        precondition(input.count == 16)
        var intermediate = [Int](repeating: 0, count: 16)
        for column in 0..<4 {
            let a = input[column] + input[12 + column]
            let b = input[4 + column] + input[8 + column]
            let c = input[4 + column] - input[8 + column]
            let d = input[column] - input[12 + column]
            intermediate[column] = a + b
            intermediate[4 + column] = c + d
            intermediate[8 + column] = a - b
            intermediate[12 + column] = d - c
        }
        var output = [Int](repeating: 0, count: 16)
        for row in 0..<4 {
            let offset = row * 4
            let a = intermediate[offset] + intermediate[offset + 3]
            let b = intermediate[offset + 1] + intermediate[offset + 2]
            let c = intermediate[offset + 1] - intermediate[offset + 2]
            let d = intermediate[offset] - intermediate[offset + 3]
            // The decoder's inverse Walsh transform divides by eight here.
            // The forward pair retains the matching four-times gain.
            output[offset] = (a + b + 1) >> 1
            output[offset + 1] = (c + d + 1) >> 1
            output[offset + 2] = (a - b + 1) >> 1
            output[offset + 3] = (d - c + 1) >> 1
        }
        return output
    }
}
