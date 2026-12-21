/// RFC 6386 coefficient-token writer for the one-token-partition encoder.
///
/// Input coefficients are quantized, signed values in the natural 4×4
/// raster order. The encoder converts them to the VP8 scan order while it
/// emits the entropy tree. It deliberately keeps the default coefficient
/// probabilities, matching the simple encoder's frame header.
struct VP8CoefficientEncoder {
    private enum BlockKind: Int {
        case yAfterY2
        case y2
        case uv

        var firstCoefficient: Int {
            self == .yAfterY2 ? 1 : 0
        }
    }

    private var writer = VP8BooleanEncoder()
    private let columns: Int
    private var aboveY: [Bool]
    private var aboveU: [Bool]
    private var aboveV: [Bool]
    private var aboveY2: [Bool]
    private var leftY = [Bool](repeating: false, count: 4)
    private var leftU = [Bool](repeating: false, count: 2)
    private var leftV = [Bool](repeating: false, count: 2)
    private var leftY2 = false

    init(columns: Int) {
        precondition(columns > 0)
        self.columns = columns
        aboveY = [Bool](repeating: false, count: columns * 4)
        aboveU = [Bool](repeating: false, count: columns * 2)
        aboveV = [Bool](repeating: false, count: columns * 2)
        aboveY2 = [Bool](repeating: false, count: columns)
    }

    /// Encodes a macroblock. `coefficients` contains 16 Y blocks, four U,
    /// four V and one Y2 block, each in natural 4×4 order.
    mutating func encode(_ coefficients: [Int], column: Int, skipped: Bool) {
        precondition(column >= 0 && column < columns)
        beginMacroblock(at: column)
        guard !skipped else {
            clearContexts(at: column)
            return
        }
        precondition(coefficients.count == 25 * 16)

        let y2NonEmpty = encodeBlock(
            in: coefficients,
            block: 24,
            kind: .y2,
            context: boolContext(leftY2, aboveY2[column])
        )
        leftY2 = y2NonEmpty
        aboveY2[column] = y2NonEmpty

        for row in 0..<4 {
            for x in 0..<4 {
                let index = row * 4 + x
                let aboveIndex = column * 4 + x
                let nonEmpty = encodeBlock(
                    in: coefficients,
                    block: index,
                    kind: .yAfterY2,
                    context: boolContext(leftY[row], aboveY[aboveIndex])
                )
                leftY[row] = nonEmpty
                aboveY[aboveIndex] = nonEmpty
            }
        }

        for plane in 0..<2 {
            for row in 0..<2 {
                for x in 0..<2 {
                    let blockIndex = (plane == 0 ? 16 : 20) + row * 2 + x
                    let aboveIndex = column * 2 + x
                    let context =
                        plane == 0
                        ? boolContext(leftU[row], aboveU[aboveIndex])
                        : boolContext(leftV[row], aboveV[aboveIndex])
                    let nonEmpty = encodeBlock(
                        in: coefficients,
                        block: blockIndex,
                        kind: .uv,
                        context: context
                    )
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
    }

    mutating func finish() -> [UInt8] {
        writer.finish()
    }

    private mutating func beginMacroblock(at column: Int) {
        guard column == 0 else { return }
        leftY = [Bool](repeating: false, count: 4)
        leftU = [Bool](repeating: false, count: 2)
        leftV = [Bool](repeating: false, count: 2)
        leftY2 = false
    }

    private mutating func clearContexts(at column: Int) {
        for x in 0..<4 { aboveY[column * 4 + x] = false }
        for x in 0..<2 {
            aboveU[column * 2 + x] = false
            aboveV[column * 2 + x] = false
        }
        aboveY2[column] = false
        leftY = [Bool](repeating: false, count: 4)
        leftU = [Bool](repeating: false, count: 2)
        leftV = [Bool](repeating: false, count: 2)
        leftY2 = false
    }

    private func boolContext(_ left: Bool, _ above: Bool) -> Int {
        (left ? 1 : 0) + (above ? 1 : 0)
    }

    @discardableResult
    private mutating func encodeBlock(
        in coefficients: [Int],
        block: Int,
        kind: BlockKind,
        context initialContext: Int
    ) -> Bool {
        let start = block * 16
        var context = initialContext
        var previousWasZero = false
        var nonEmpty = false
        for position in kind.firstCoefficient..<16 {
            let value = coefficients[start + VP8CoefficientTables.zigZag[position]]
            let tableOffset = VP8CoefficientTables.index(
                type: kind.rawValue,
                band: VP8CoefficientTables.coefficientBands[position],
                context: context,
                node: 0
            )
            if value == 0 {
                if !previousWasZero, !hasNonzero(after: position, in: coefficients, blockStart: start) {
                    writer.write(0, probability: probability(tableOffset))
                    break
                }
                if !previousWasZero { writer.write(1, probability: probability(tableOffset)) }
                writer.write(0, probability: probability(tableOffset + 1))
                context = 0
                previousWasZero = true
                continue
            }

            if !previousWasZero { writer.write(1, probability: probability(tableOffset)) }
            writer.write(1, probability: probability(tableOffset + 1))
            precondition(value != .min)
            encodeMagnitude(abs(value), tableOffset: tableOffset)
            writer.write(value < 0 ? 1 : 0)
            context = abs(value) == 1 ? 1 : 2
            previousWasZero = false
            nonEmpty = true
        }
        return nonEmpty
    }

    private func hasNonzero(after position: Int, in coefficients: [Int], blockStart: Int) -> Bool {
        for next in (position + 1)..<16
        where coefficients[blockStart + VP8CoefficientTables.zigZag[next]] != 0 {
            return true
        }
        return false
    }

    private func probability(_ index: Int) -> Int {
        Int(VP8CoefficientTables.defaultProbabilities[index])
    }

    private mutating func encodeMagnitude(_ value: Int, tableOffset: Int) {
        // RFC 6386's largest coefficient category is 67 + 11 bits.
        precondition(value <= 2_114)
        if value == 1 {
            writer.write(0, probability: probability(tableOffset + 2))
        } else {
            writer.write(1, probability: probability(tableOffset + 2))
            if value <= 4 {
                writer.write(0, probability: probability(tableOffset + 3))
                if value == 2 {
                    writer.write(0, probability: probability(tableOffset + 4))
                } else {
                    writer.write(1, probability: probability(tableOffset + 4))
                    writer.write(value == 3 ? 0 : 1, probability: probability(tableOffset + 5))
                }
            } else if value <= 10 {
                writer.write(1, probability: probability(tableOffset + 3))
                writer.write(0, probability: probability(tableOffset + 6))
                if value <= 6 {
                    writer.write(0, probability: probability(tableOffset + 7))
                    writeExtra(value - 5, probabilities: [159])
                } else {
                    writer.write(1, probability: probability(tableOffset + 7))
                    writeExtra(value - 7, probabilities: [165, 145])
                }
            } else if value <= 34 {
                writer.write(1, probability: probability(tableOffset + 3))
                writer.write(1, probability: probability(tableOffset + 6))
                writer.write(0, probability: probability(tableOffset + 8))
                if value <= 18 {
                    writer.write(0, probability: probability(tableOffset + 9))
                    writeExtra(value - 11, probabilities: [173, 148, 140])
                } else {
                    writer.write(1, probability: probability(tableOffset + 9))
                    writeExtra(value - 19, probabilities: [176, 155, 140, 135])
                }
            } else {
                writer.write(1, probability: probability(tableOffset + 3))
                writer.write(1, probability: probability(tableOffset + 6))
                writer.write(1, probability: probability(tableOffset + 8))
                if value <= 66 {
                    writer.write(0, probability: probability(tableOffset + 10))
                    writeExtra(value - 35, probabilities: [180, 157, 141, 134, 130])
                } else {
                    writer.write(1, probability: probability(tableOffset + 10))
                    writeExtra(
                        value - 67,
                        probabilities: [254, 254, 243, 230, 196, 177, 153, 140, 133, 130, 129]
                    )
                }
            }
        }
    }

    private mutating func writeExtra(_ value: Int, probabilities: [Int]) {
        for (shift, probability) in probabilities.enumerated() {
            let bit = (value >> (probabilities.count - shift - 1)) & 1
            writer.write(bit, probability: probability)
        }
    }
}
