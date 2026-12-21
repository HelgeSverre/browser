// RFC 6386 Sections 16.3, 16.4, and 17.

extension VP8ModeDecoder {
    mutating func readMotionVector(_ reader: inout VP8BooleanDecoder) throws -> VP8MotionVector {
        let y = try readMotionVectorComponent(&reader, probabilities: motionVectorProbabilities[0])
        let x = try readMotionVectorComponent(&reader, probabilities: motionVectorProbabilities[1])
        return VP8MotionVector(x: x, y: y)
    }

    func predictedMotionVectors(
        macroblocks: [VP8Macroblock],
        column: Int,
        row: Int,
        header: VP8FrameHeader,
        reference: VP8Reference
    ) -> (best: VP8MotionVector, nearest: VP8MotionVector, near: VP8MotionVector, counts: [Int]) {
        var vectors = [VP8MotionVector](repeating: .init(), count: 4)
        var counts = [Int](repeating: 0, count: 4)
        var vectorIndex = 0
        var countIndex = 0

        func neighbor(at column: Int, _ row: Int) -> VP8Macroblock? {
            guard column >= 0, row >= 0, column < header.columns, row < header.rows else {
                return nil
            }
            return macroblocks[row * header.columns + column]
        }

        func rebased(_ neighbor: VP8Macroblock) -> VP8MotionVector {
            var vector = neighbor.motion
            if signBias(for: neighbor.reference, header: header) != signBias(for: reference, header: header) {
                vector.x = -vector.x
                vector.y = -vector.y
            }
            return vector
        }

        let above = neighbor(at: column, row - 1)
        if let above, above.reference != .intra {
            let vector = rebased(above)
            if vector != .init() {
                vectorIndex += 1
                countIndex += 1
                vectors[vectorIndex] = vector
            }
            counts[countIndex] += 2
        }

        let left = neighbor(at: column - 1, row)
        if let left, left.reference != .intra {
            let vector = rebased(left)
            if vector != .init() {
                if vector != vectors[vectorIndex] {
                    vectorIndex += 1
                    countIndex += 1
                    vectors[vectorIndex] = vector
                }
                counts[countIndex] += 2
            } else {
                counts[0] += 2
            }
        }

        let aboveLeft = neighbor(at: column - 1, row - 1)
        if let aboveLeft, aboveLeft.reference != .intra {
            let vector = rebased(aboveLeft)
            if vector != .init() {
                if vector != vectors[vectorIndex] {
                    vectorIndex += 1
                    countIndex += 1
                    vectors[vectorIndex] = vector
                }
                counts[countIndex] += 1
            } else {
                counts[0] += 1
            }
        }

        // RFC 6386 §20.11 preserves this third-vector merge before count 3
        // becomes the split-MV context.
        if counts[3] != 0, vectors[3] == vectors[1] {
            counts[1] += 1
        }
        counts[3] =
            ((above?.mode == .split ? 1 : 0) + (left?.mode == .split ? 1 : 0)) * 2
            + (aboveLeft?.mode == .split ? 1 : 0)
        if counts[2] > counts[1] {
            counts.swapAt(1, 2)
            vectors.swapAt(1, 2)
        }
        if counts[1] >= counts[0] {
            vectors[0] = vectors[1]
        }
        return (vectors[0], vectors[1], vectors[2], counts)
    }

    mutating func decodeSplitMotionVectors(
        _ reader: inout VP8BooleanDecoder,
        macroblocks: [VP8Macroblock],
        column: Int,
        row: Int,
        header: VP8FrameHeader,
        best: VP8MotionVector
    ) throws -> [VP8MotionVector] {
        let partition = try readTree(
            &reader,
            tree: VP8ModeTables.splitMotionVectorTree,
            probabilities: VP8ModeTables.splitMotionVectorProbabilities
        )
        guard VP8ModeTables.motionVectorPartitions.indices.contains(partition) else {
            throw VP8Error.malformed
        }
        let map = VP8ModeTables.motionVectorPartitions[partition]
        var output = [VP8MotionVector](repeating: .init(), count: 16)
        let partitionCount = (map.max() ?? -1) + 1

        for partitionID in 0..<partitionCount {
            guard let first = map.firstIndex(of: partitionID) else { continue }
            let left = splitLeftMotion(
                output,
                macroblocks: macroblocks,
                column: column,
                row: row,
                block: first,
                header: header
            )
            let above = splitAboveMotion(
                output,
                macroblocks: macroblocks,
                column: column,
                row: row,
                block: first,
                header: header
            )
            let context: Int
            if left == above && left == .init() {
                context = 4
            } else if left == above {
                context = 3
            } else if above == .init() {
                context = 2
            } else if left == .init() {
                context = 1
            } else {
                context = 0
            }
            let subMode = try readTree(
                &reader,
                tree: VP8ModeTables.subMotionVectorReferenceTree,
                probabilities: VP8ModeTables.subMotionVectorReferenceProbabilities[context]
            )
            let vector: VP8MotionVector
            switch subMode {
            case 0: vector = left
            case 1: vector = above
            case 2: vector = .init()
            case 3:
                var delta = try readMotionVector(&reader)
                delta.x += best.x
                delta.y += best.y
                vector = delta
            default: throw VP8Error.malformed
            }
            for block in 0..<16 where map[block] == partitionID {
                output[block] = vector
            }
        }
        return output
    }

    private mutating func readMotionVectorComponent(_ reader: inout VP8BooleanDecoder, probabilities: [Int])
        throws -> Int
    {
        guard probabilities.count == 19 else { throw VP8Error.malformed }
        let magnitude: Int
        if try reader.read(probability: probabilities[0]) != 0 {
            var value = 0
            for bit in 0..<3 {
                value |= try reader.read(probability: probabilities[9 + bit]) << bit
            }
            for bit in stride(from: 9, through: 4, by: -1) {
                value |= try reader.read(probability: probabilities[9 + bit]) << bit
            }
            var hasBitThree = value & 0xFFF0 == 0
            if !hasBitThree {
                hasBitThree = try reader.read(probability: probabilities[12]) != 0
            }
            if hasBitThree {
                value += 8
            }
            magnitude = value
        } else {
            magnitude = try readTree(
                &reader,
                tree: VP8ModeTables.smallMotionVectorTree,
                probabilities: Array(probabilities[2...8])
            )
        }
        let eighthPixels = magnitude << 1
        if magnitude != 0, try reader.read(probability: probabilities[1]) != 0 {
            return -eighthPixels
        }
        return eighthPixels
    }

    private func signBias(for reference: VP8Reference, header: VP8FrameHeader) -> Bool {
        switch reference {
        case .golden: header.signBiasGolden
        case .alternate: header.signBiasAlternate
        case .intra, .last: false
        }
    }

    private func splitLeftMotion(
        _ output: [VP8MotionVector],
        macroblocks: [VP8Macroblock],
        column: Int,
        row: Int,
        block: Int,
        header: VP8FrameHeader
    ) -> VP8MotionVector {
        if block & 3 != 0 { return output[block - 1] }
        guard column > 0 else { return .init() }
        let left = macroblocks[row * header.columns + column - 1]
        return left.mode == .split ? left.splitMotion[block + 3] : left.motion
    }

    private func splitAboveMotion(
        _ output: [VP8MotionVector],
        macroblocks: [VP8Macroblock],
        column: Int,
        row: Int,
        block: Int,
        header: VP8FrameHeader
    ) -> VP8MotionVector {
        if block >= 4 { return output[block - 4] }
        guard row > 0 else { return .init() }
        let above = macroblocks[(row - 1) * header.columns + column]
        return above.mode == .split ? above.splitMotion[block + 12] : above.motion
    }
}
