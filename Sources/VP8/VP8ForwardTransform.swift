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

        // Reuse fixed-size scratch space across the 24 blocks. This keeps
        // allocation out of the per-block transform and quantization loops.
        var skipped = true
        for block in 0..<24 {
            let offset = block * 16
            let values = Self.forwardDCT(residual, offset: offset)
            let luma = block < 16
            if luma { lumaDC[block] = values[0] }
            let ac = luma ? yAC : uvAC
            for i in (luma ? 1 : 0)..<16 {
                let value = Self.quantize(values[i], step: i == 0 ? uvDC : ac)
                coefficients[offset + i] = value
                if value != 0 { skipped = false }
            }
        }

        // Y2 carries luma DC for the whole macroblock.
        var y2 = Self.forwardWalsh(lumaDC)
        for i in 0..<16 {
            let step = i == 0 ? y2DC : y2AC
            let value = Self.quantize(y2[i], step: step)
            coefficients[24 * 16 + i] = value
            if value != 0 { skipped = false }
            y2[i] = value * step
        }

        var result = [Int](repeating: 0, count: 24 * 16)
        if skipped { return (coefficients, result, true) }
        lumaDC = VP8CoefficientDecoder.inverseWalsh(y2)
        var values = SIMD16<Int>(repeating: 0)
        for block in 0..<24 {
            let offset = block * 16
            let ac = block < 16 ? yAC : uvAC
            values[0] = block < 16 ? lumaDC[block] : coefficients[offset] * uvDC
            var dcOnly = true
            for i in 1..<16 {
                values[i] = coefficients[offset + i] * ac
                if values[i] != 0 { dcOnly = false }
            }
            if dcOnly {
                let sample = (values[0] + 4) >> 3
                for i in 0..<16 { result[offset + i] = sample }
            } else {
                VP8CoefficientDecoder.inverseDCT(values, into: &result, offset: offset)
            }
        }
        return (coefficients, result, false)
    }

    private static func quantize(_ value: Int, step: Int) -> Int {
        guard value != 0 else { return 0 }
        let magnitude = (abs(value) + step / 2) / step
        return value < 0 ? -magnitude : magnitude
    }

    /// RFC 6386 section 14.4, run in the forward direction.
    private static func forwardDCT(_ input: [Int], offset: Int) -> SIMD16<Int> {
        var intermediate = SIMD16<Int>(repeating: 0)
        for column in 0..<4 {
            let a = input[offset + column] + input[offset + 12 + column]
            let b = input[offset + 4 + column] + input[offset + 8 + column]
            let c = input[offset + 4 + column] - input[offset + 8 + column]
            let d = input[offset + column] - input[offset + 12 + column]
            intermediate[column] = (a + b) << 3
            intermediate[8 + column] = (a - b) << 3
            // The cosine constants have 12 fractional bits. Retain the
            // same three bits of precision as the even frequencies above.
            intermediate[4 + column] = (c * 2_217 + d * 5_352 + 256) >> 9
            intermediate[12 + column] = (d * 2_217 - c * 5_352 + 256) >> 9
        }
        var output = SIMD16<Int>(repeating: 0)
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
