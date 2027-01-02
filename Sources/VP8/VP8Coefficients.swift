/// RFC 6386 coefficient-token decoding and inverse transforms.
///
/// A decoder is retained across frames because coefficient probabilities are entropy
/// state. Block-neighbour contexts, on the other hand, are reset for every frame.
struct VP8CoefficientDecoder {
    private static let zeroResidual = [Int](repeating: 0, count: 24 * 16)
    private enum BlockKind: Int {
        case yAfterY2
        case y2
        case uv
        case yWithoutY2

        var firstCoefficient: Int {
            self == .yAfterY2 ? 1 : 0
        }
    }

    private var probabilities = VP8CoefficientTables.defaultProbabilities
    private var header: VP8FrameHeader?

    private var aboveY = [Bool]()
    private var aboveU = [Bool]()
    private var aboveV = [Bool]()
    private var aboveY2 = [Bool]()
    private var leftY = [Bool](repeating: false, count: 4)
    private var leftU = [Bool](repeating: false, count: 2)
    private var leftV = [Bool](repeating: false, count: 2)
    private var leftY2 = false

    init() {}

    /// Applies the cumulative entropy updates in RFC 6386 §13.4 and starts a
    /// new frame's neighbour contexts.
    mutating func update(_ reader: inout VP8BooleanDecoder, header: VP8FrameHeader) throws {
        for type in 0..<4 {
            for band in 0..<8 {
                for context in 0..<3 {
                    for node in 0..<11 {
                        let index = VP8CoefficientTables.index(
                            type: type,
                            band: band,
                            context: context,
                            node: node
                        )
                        if try reader.read(probability: Int(VP8CoefficientTables.updateProbabilities[index]))
                            != 0
                        {
                            probabilities[index] = UInt8(try reader.literal(8))
                        }
                    }
                }
            }
        }

        self.header = header
        aboveY = [Bool](repeating: false, count: header.columns * 4)
        aboveU = [Bool](repeating: false, count: header.columns * 2)
        aboveV = [Bool](repeating: false, count: header.columns * 2)
        aboveY2 = [Bool](repeating: false, count: header.columns)
        leftY = [Bool](repeating: false, count: 4)
        leftU = [Bool](repeating: false, count: 2)
        leftV = [Bool](repeating: false, count: 2)
        leftY2 = false
    }

    /// Decodes one macroblock into 24 spatial 4×4 residual blocks: 16 Y, then
    /// four U and four V blocks. The transient Y2 block is inverse-Walsh
    /// transformed into the luma DC coefficients and is not exposed in the result.
    mutating func decode(
        _ reader: inout VP8BooleanDecoder,
        block: VP8Macroblock,
        column: Int
    ) throws -> (residual: [Int], empty: Bool) {
        guard let header else { throw VP8Error.malformed }
        guard column >= 0, column < header.columns else { throw VP8Error.malformed }
        beginMacroblock(at: column)

        if block.skip {
            clearContexts(for: block, column: column)
            return (Self.zeroResidual, true)
        }

        var coefficients = [[Int]](repeating: [Int](repeating: 0, count: 16), count: 24)
        var anyNonZero = false
        let factors = quantizationFactors(for: block, header: header)

        var y2 = [Int](repeating: 0, count: 16)
        if block.hasY2 {
            let (decoded, nonEmpty) = try decodeBlock(
                &reader,
                kind: .y2,
                context: (leftY2 ? 1 : 0) + (aboveY2[column] ? 1 : 0)
            )
            y2 = decoded
            anyNonZero = nonEmpty
            leftY2 = nonEmpty
            aboveY2[column] = nonEmpty
        }

        let lumaKind: BlockKind = block.hasY2 ? .yAfterY2 : .yWithoutY2
        for row in 0..<4 {
            for x in 0..<4 {
                let index = row * 4 + x
                let aboveIndex = column * 4 + x
                let (decoded, nonEmpty) = try decodeBlock(
                    &reader,
                    kind: lumaKind,
                    context: (leftY[row] ? 1 : 0) + (aboveY[aboveIndex] ? 1 : 0)
                )
                coefficients[index] = decoded
                anyNonZero = anyNonZero || nonEmpty
                leftY[row] = nonEmpty
                aboveY[aboveIndex] = nonEmpty
            }
        }

        for plane in 0..<2 {
            for row in 0..<2 {
                for x in 0..<2 {
                    let index = row * 2 + x
                    let aboveIndex = column * 2 + x
                    let context =
                        plane == 0
                        ? (leftU[row] ? 1 : 0) + (aboveU[aboveIndex] ? 1 : 0)
                        : (leftV[row] ? 1 : 0) + (aboveV[aboveIndex] ? 1 : 0)
                    let (decoded, nonEmpty) = try decodeBlock(&reader, kind: .uv, context: context)
                    coefficients[(plane == 0 ? 16 : 20) + index] = decoded
                    anyNonZero = anyNonZero || nonEmpty
                    if plane == 0 {
                        leftU[row] = nonEmpty
                        aboveU[aboveIndex] = nonEmpty
                    } else {
                        leftV[row] = nonEmpty
                        aboveV[aboveIndex] = nonEmpty
                    }
                }
            }
        }

        if block.hasY2 {
            let dc = Self.inverseWalsh(Self.dequantize(y2, dc: factors.y2DC, ac: factors.y2AC))
            for index in 0..<16 {
                coefficients[index][0] = dc[index]
            }
        }

        var residual = [Int]()
        residual.reserveCapacity(24 * 16)
        for index in 0..<24 {
            let kind: BlockKind = index < 16 ? lumaKind : .uv
            let dequantized: [Int]
            if kind == .yAfterY2 {
                dequantized = Self.dequantize(coefficients[index], dc: 1, ac: factors.yAC)
            } else if kind == .uv {
                dequantized = Self.dequantize(coefficients[index], dc: factors.uvDC, ac: factors.uvAC)
            } else {
                dequantized = Self.dequantize(coefficients[index], dc: factors.yDC, ac: factors.yAC)
            }
            residual += Self.inverseDCT(dequantized)
        }
        return (residual, !anyNonZero)
    }

    private mutating func beginMacroblock(at column: Int) {
        guard column == 0 else { return }
        leftY = [Bool](repeating: false, count: 4)
        leftU = [Bool](repeating: false, count: 2)
        leftV = [Bool](repeating: false, count: 2)
        leftY2 = false
    }

    private mutating func clearContexts(for block: VP8Macroblock, column: Int) {
        for x in 0..<4 { aboveY[column * 4 + x] = false }
        for x in 0..<2 {
            aboveU[column * 2 + x] = false
            aboveV[column * 2 + x] = false
        }
        leftY = [Bool](repeating: false, count: 4)
        leftU = [Bool](repeating: false, count: 2)
        leftV = [Bool](repeating: false, count: 2)
        if block.hasY2 {
            aboveY2[column] = false
            leftY2 = false
        }
    }

    private func decodeBlock(
        _ reader: inout VP8BooleanDecoder,
        kind: BlockKind,
        context initialContext: Int
    ) throws -> ([Int], Bool) {
        var result = [Int](repeating: 0, count: 16)
        var context = initialContext
        var previousWasZero = false
        var nonEmpty = false

        for position in kind.firstCoefficient..<16 {
            let tableOffset = VP8CoefficientTables.index(
                type: kind.rawValue,
                band: VP8CoefficientTables.coefficientBands[position],
                context: context,
                node: 0
            )
            let value: Int
            if !previousWasZero, try reader.read(probability: Int(probabilities[tableOffset])) == 0 {
                break
            } else if try reader.read(probability: Int(probabilities[tableOffset + 1])) == 0 {
                value = 0
            } else if try reader.read(probability: Int(probabilities[tableOffset + 2])) == 0 {
                value = 1
            } else if try reader.read(probability: Int(probabilities[tableOffset + 3])) == 0 {
                if try reader.read(probability: Int(probabilities[tableOffset + 4])) == 0 {
                    value = 2
                } else {
                    value = try reader.read(probability: Int(probabilities[tableOffset + 5])) == 0 ? 3 : 4
                }
            } else if try reader.read(probability: Int(probabilities[tableOffset + 6])) == 0 {
                value =
                    try reader.read(probability: Int(probabilities[tableOffset + 7])) == 0
                    ? coefficientMagnitude(&reader, base: 5, probabilities: [159])
                    : coefficientMagnitude(&reader, base: 7, probabilities: [165, 145])
            } else if try reader.read(probability: Int(probabilities[tableOffset + 8])) == 0 {
                value =
                    try reader.read(probability: Int(probabilities[tableOffset + 9])) == 0
                    ? coefficientMagnitude(&reader, base: 11, probabilities: [173, 148, 140])
                    : coefficientMagnitude(&reader, base: 19, probabilities: [176, 155, 140, 135])
            } else if try reader.read(probability: Int(probabilities[tableOffset + 10])) == 0 {
                value = try coefficientMagnitude(&reader, base: 35, probabilities: [180, 157, 141, 134, 130])
            } else {
                value = try coefficientMagnitude(
                    &reader,
                    base: 67,
                    probabilities: [254, 254, 243, 230, 196, 177, 153, 140, 133, 130, 129]
                )
            }

            if value != 0 {
                let signed = try reader.read() == 0 ? value : -value
                result[VP8CoefficientTables.zigZag[position]] = signed
                nonEmpty = true
            }
            context = value == 0 ? 0 : (value == 1 ? 1 : 2)
            previousWasZero = value == 0
        }
        return (result, nonEmpty)
    }

    private func coefficientMagnitude(
        _ reader: inout VP8BooleanDecoder,
        base: Int,
        probabilities: [Int]
    ) throws -> Int {
        var extra = 0
        for probability in probabilities {
            extra = extra * 2 + (try reader.read(probability: probability))
        }
        return base + extra
    }

    private func quantizationFactors(for block: VP8Macroblock, header: VP8FrameHeader) -> (
        yDC: Int, yAC: Int, y2DC: Int, y2AC: Int, uvDC: Int, uvAC: Int
    ) {
        var index = header.quantization.base
        if header.segmentation.enabled {
            guard block.segment >= 0, block.segment < header.segmentation.quantizers.count else {
                return (0, 0, 0, 0, 0, 0)
            }
            let segment = header.segmentation.quantizers[block.segment]
            index = header.segmentation.absolute ? segment : index + segment
        }
        func dc(_ delta: Int) -> Int { VP8CoefficientTables.dcQuantizers[Self.clampQuantizer(index + delta)] }
        func ac(_ delta: Int) -> Int { VP8CoefficientTables.acQuantizers[Self.clampQuantizer(index + delta)] }
        return (
            dc(header.quantization.yDC),
            ac(0),
            dc(header.quantization.y2DC) * 2,
            max(8, ac(header.quantization.y2AC) * 155 / 100),
            min(132, dc(header.quantization.uvDC)),
            ac(header.quantization.uvAC)
        )
    }

    private static func clampQuantizer(_ index: Int) -> Int {
        min(max(index, 0), VP8CoefficientTables.dcQuantizers.count - 1)
    }

    private static func dequantize(_ input: [Int], dc: Int, ac: Int) -> [Int] {
        input.enumerated().map { offset, coefficient in coefficient * (offset == 0 ? dc : ac) }
    }

    /// The fixed-point inverse transform from RFC 6386 §14.4.
    static func inverseDCT(_ input: [Int]) -> [Int] {
        precondition(input.count == 16)
        var block = SIMD16<Int>(repeating: 0)
        for i in 0..<16 { block[i] = input[i] }
        var output = [Int](repeating: 0, count: 16)
        inverseDCT(block, into: &output, offset: 0)
        return output
    }

    static func inverseDCT(_ input: SIMD16<Int>, into output: inout [Int], offset start: Int) {
        let cosineMinusOne = 20_091
        let sine = 35_468
        var intermediate = SIMD16<Int>(repeating: 0)
        for column in 0..<4 {
            let a = input[column] + input[8 + column]
            let b = input[column] - input[8 + column]
            let c =
                ((input[4 + column] * sine) >> 16)
                - (input[12 + column] + ((input[12 + column] * cosineMinusOne) >> 16))
            let d =
                input[4 + column] + ((input[4 + column] * cosineMinusOne) >> 16)
                + ((input[12 + column] * sine) >> 16)
            intermediate[column] = a + d
            intermediate[12 + column] = a - d
            intermediate[4 + column] = b + c
            intermediate[8 + column] = b - c
        }
        for row in 0..<4 {
            let offset = row * 4
            let a = intermediate[offset] + intermediate[offset + 2]
            let b = intermediate[offset] - intermediate[offset + 2]
            let c =
                ((intermediate[offset + 1] * sine) >> 16)
                - (intermediate[offset + 3] + ((intermediate[offset + 3] * cosineMinusOne) >> 16))
            let d =
                intermediate[offset + 1] + ((intermediate[offset + 1] * cosineMinusOne) >> 16)
                + ((intermediate[offset + 3] * sine) >> 16)
            output[start + offset] = (a + d + 4) >> 3
            output[start + offset + 3] = (a - d + 4) >> 3
            output[start + offset + 1] = (b + c + 4) >> 3
            output[start + offset + 2] = (b - c + 4) >> 3
        }
    }

    /// The fixed-point inverse Walsh-Hadamard transform from RFC 6386 §14.3.
    static func inverseWalsh(_ input: [Int]) -> [Int] {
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
            output[offset] = (a + b + 3) >> 3
            output[offset + 1] = (c + d + 3) >> 3
            output[offset + 2] = (a - b + 3) >> 3
            output[offset + 3] = (d - c + 3) >> 3
        }
        return output
    }
}
