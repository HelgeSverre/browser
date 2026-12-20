// RFC 6386 Sections 10, 11, and 16.

struct VP8ModeDecoder {
    private(set) var skipEnabled = false
    private(set) var skipProbability = 0
    private var intraProbability = 0
    private var lastReferenceProbability = 0
    private var goldenReferenceProbability = 0
    private var yModeProbabilities = VP8ModeTables.defaultYModeProbabilities
    private var uvModeProbabilities = VP8ModeTables.defaultUVModeProbabilities
    var motionVectorProbabilities = VP8ModeTables.defaultMotionVectorProbabilities

    init() {}

    mutating func decode(
        _ reader: inout VP8BooleanDecoder,
        header: VP8FrameHeader,
        segments: inout [Int]
    ) throws -> [VP8Macroblock] {
        let count = header.columns * header.rows
        guard segments.count == count else { throw VP8Error.malformed }
        if header.keyFrame { resetEntropyProbabilities() }
        try decodeEntropyHeader(&reader, keyFrame: header.keyFrame)

        var macroblocks = [VP8Macroblock]()
        macroblocks.reserveCapacity(count)
        var aboveBlockModes = [VP8BlockMode](repeating: .dc, count: header.columns * 4)

        for row in 0..<header.rows {
            var leftBlockModes = [VP8BlockMode](repeating: .dc, count: 4)
            for column in 0..<header.columns {
                let index = row * header.columns + column
                var macroblock = VP8Macroblock()
                macroblock.segment = try decodeSegment(
                    &reader,
                    header: header,
                    previous: segments[index]
                )
                segments[index] = macroblock.segment
                if skipEnabled {
                    macroblock.skip = try reader.read(probability: skipProbability) != 0
                }

                if header.keyFrame {
                    try decodeKeyFrameIntra(
                        &reader,
                        macroblock: &macroblock,
                        column: column,
                        aboveBlockModes: &aboveBlockModes,
                        leftBlockModes: &leftBlockModes
                    )
                } else if try reader.read(probability: intraProbability) != 0 {
                    try decodeInter(
                        &reader,
                        macroblock: &macroblock,
                        macroblocks: macroblocks,
                        column: column,
                        row: row,
                        header: header
                    )
                } else {
                    try decodeInterframeIntra(&reader, macroblock: &macroblock)
                }

                updateBlockModeContexts(
                    macroblock,
                    column: column,
                    aboveBlockModes: &aboveBlockModes,
                    leftBlockModes: &leftBlockModes
                )
                macroblocks.append(macroblock)
            }
        }
        return macroblocks
    }

    mutating func resetEntropyProbabilities() {
        yModeProbabilities = VP8ModeTables.defaultYModeProbabilities
        uvModeProbabilities = VP8ModeTables.defaultUVModeProbabilities
        motionVectorProbabilities = VP8ModeTables.defaultMotionVectorProbabilities
    }

    mutating func decodeEntropyHeader(_ reader: inout VP8BooleanDecoder, keyFrame: Bool) throws {
        skipEnabled = try reader.read() != 0
        if skipEnabled {
            skipProbability = try reader.literal(8)
        }
        guard !keyFrame else { return }

        intraProbability = try reader.literal(8)
        lastReferenceProbability = try reader.literal(8)
        goldenReferenceProbability = try reader.literal(8)
        if try reader.read() != 0 {
            for index in yModeProbabilities.indices {
                yModeProbabilities[index] = try reader.literal(8)
            }
        }
        if try reader.read() != 0 {
            for index in uvModeProbabilities.indices {
                uvModeProbabilities[index] = try reader.literal(8)
            }
        }
        for component in motionVectorProbabilities.indices {
            for index in motionVectorProbabilities[component].indices {
                if try reader.read(
                    probability: VP8ModeTables.motionVectorUpdateProbabilities[component][index]
                ) != 0 {
                    let value = try reader.literal(7)
                    motionVectorProbabilities[component][index] = value == 0 ? 1 : value << 1
                }
            }
        }
    }

    func readTree(_ reader: inout VP8BooleanDecoder, tree: [Int], probabilities: [Int]) throws -> Int {
        var node = 0
        while true {
            let probabilityIndex = node >> 1
            guard probabilities.indices.contains(probabilityIndex), tree.indices.contains(node + 1) else {
                throw VP8Error.malformed
            }
            let next = tree[node + (try reader.read(probability: probabilities[probabilityIndex]))]
            if next <= 0 { return -next }
            node = next
        }
    }

    private mutating func decodeSegment(
        _ reader: inout VP8BooleanDecoder,
        header: VP8FrameHeader,
        previous: Int
    ) throws -> Int {
        guard header.segmentation.enabled else { return 0 }
        guard header.segmentation.updateMap else { return header.keyFrame ? 0 : previous }
        let probabilities = header.segmentation.probabilities
        guard probabilities.count == 3 else { throw VP8Error.malformed }
        return try reader.read(probability: probabilities[0]) != 0
            ? 2 + (try reader.read(probability: probabilities[2]))
            : try reader.read(probability: probabilities[1])
    }

    private mutating func decodeKeyFrameIntra(
        _ reader: inout VP8BooleanDecoder,
        macroblock: inout VP8Macroblock,
        column: Int,
        aboveBlockModes: inout [VP8BlockMode],
        leftBlockModes: inout [VP8BlockMode]
    ) throws {
        let mode = try readTree(
            &reader,
            tree: VP8ModeTables.keyFrameYModeTree,
            probabilities: VP8ModeTables.keyFrameYModeProbabilities
        )
        guard let yMode = VP8Mode(rawValue: mode) else { throw VP8Error.malformed }
        macroblock.mode = yMode
        macroblock.reference = .intra
        if yMode == .block {
            macroblock.blockModes = try decodeBlockModes(
                &reader,
                probabilitiesFor: { above, left in
                    VP8ModeTables.keyFrameBlockModeProbabilities[above.rawValue][left.rawValue]
                },
                column: column,
                aboveBlockModes: aboveBlockModes,
                leftBlockModes: leftBlockModes
            )
        }
        let chroma = try readTree(
            &reader,
            tree: VP8ModeTables.uvModeTree,
            probabilities: VP8ModeTables.keyFrameUVModeProbabilities
        )
        guard let chromaMode = VP8Mode(rawValue: chroma) else { throw VP8Error.malformed }
        macroblock.chromaMode = chromaMode
    }

    private mutating func decodeInterframeIntra(
        _ reader: inout VP8BooleanDecoder,
        macroblock: inout VP8Macroblock
    ) throws {
        let mode = try readTree(
            &reader,
            tree: VP8ModeTables.interYModeTree,
            probabilities: yModeProbabilities
        )
        guard let yMode = VP8Mode(rawValue: mode) else { throw VP8Error.malformed }
        macroblock.mode = yMode
        macroblock.reference = .intra
        if yMode == .block {
            macroblock.blockModes = try decodeBlockModes(
                &reader,
                probabilitiesFor: { _, _ in VP8ModeTables.defaultBlockModeProbabilities },
                column: 0,
                aboveBlockModes: Array(repeating: .dc, count: 4),
                leftBlockModes: Array(repeating: .dc, count: 4)
            )
        }
        let chroma = try readTree(&reader, tree: VP8ModeTables.uvModeTree, probabilities: uvModeProbabilities)
        guard let chromaMode = VP8Mode(rawValue: chroma) else { throw VP8Error.malformed }
        macroblock.chromaMode = chromaMode
    }

    private mutating func decodeBlockModes(
        _ reader: inout VP8BooleanDecoder,
        probabilitiesFor: (VP8BlockMode, VP8BlockMode) -> [Int],
        column: Int,
        aboveBlockModes: [VP8BlockMode],
        leftBlockModes: [VP8BlockMode]
    ) throws -> [VP8BlockMode] {
        var modes = [VP8BlockMode]()
        modes.reserveCapacity(16)
        for block in 0..<16 {
            let above = block < 4 ? aboveBlockModes[column * 4 + block] : modes[block - 4]
            let left = block & 3 == 0 ? leftBlockModes[block >> 2] : modes[block - 1]
            let value = try readTree(
                &reader,
                tree: VP8ModeTables.blockModeTree,
                probabilities: probabilitiesFor(above, left)
            )
            guard let mode = VP8BlockMode(rawValue: value) else { throw VP8Error.malformed }
            modes.append(mode)
        }
        return modes
    }

    private mutating func decodeInter(
        _ reader: inout VP8BooleanDecoder,
        macroblock: inout VP8Macroblock,
        macroblocks: [VP8Macroblock],
        column: Int,
        row: Int,
        header: VP8FrameHeader
    ) throws {
        macroblock.reference =
            try reader.read(probability: lastReferenceProbability) != 0
            ? (try reader.read(probability: goldenReferenceProbability) != 0 ? .alternate : .golden)
            : .last
        let prediction = predictedMotionVectors(
            macroblocks: macroblocks,
            column: column,
            row: row,
            header: header,
            reference: macroblock.reference
        )
        let probabilities = VP8ModeTables.motionVectorContextProbabilities
        let mode = try readTree(
            &reader,
            tree: VP8ModeTables.motionVectorReferenceTree,
            probabilities: [
                probabilities[prediction.counts[0]][0],
                probabilities[prediction.counts[1]][1],
                probabilities[prediction.counts[2]][2],
                probabilities[prediction.counts[3]][3],
            ]
        )
        guard let motionMode = VP8Mode(rawValue: mode) else { throw VP8Error.malformed }
        macroblock.mode = motionMode
        macroblock.chromaMode = motionMode
        let bounds = motionBounds(column: column, row: row, header: header)
        switch motionMode {
        case .nearest:
            macroblock.motion = clamp(prediction.nearest, to: bounds)
        case .near:
            macroblock.motion = clamp(prediction.near, to: bounds)
        case .zero:
            macroblock.motion = .init()
        case .new:
            var motion = try readMotionVector(&reader)
            let best = clamp(prediction.best, to: bounds)
            motion.x += best.x
            motion.y += best.y
            macroblock.motion = motion
        case .split:
            let best = clamp(prediction.best, to: bounds)
            macroblock.splitMotion = try decodeSplitMotionVectors(
                &reader,
                macroblocks: macroblocks,
                column: column,
                row: row,
                header: header,
                best: best
            )
            macroblock.motion = macroblock.splitMotion[15]
        case .dc, .vertical, .horizontal, .trueMotion, .block:
            throw VP8Error.malformed
        }
    }

    private func motionBounds(column: Int, row: Int, header: VP8FrameHeader) -> (
        x: ClosedRange<Int>, y: ClosedRange<Int>
    ) {
        (
            -(column + 1) * 128...(header.columns - column) * 128,
            -(row + 1) * 128...(header.rows - row) * 128
        )
    }

    private func clamp(_ motion: VP8MotionVector, to bounds: (x: ClosedRange<Int>, y: ClosedRange<Int>))
        -> VP8MotionVector
    {
        .init(
            x: min(max(motion.x, bounds.x.lowerBound), bounds.x.upperBound),
            y: min(max(motion.y, bounds.y.lowerBound), bounds.y.upperBound)
        )
    }

    private func updateBlockModeContexts(
        _ macroblock: VP8Macroblock,
        column: Int,
        aboveBlockModes: inout [VP8BlockMode],
        leftBlockModes: inout [VP8BlockMode]
    ) {
        let modes =
            macroblock.mode == .block
            ? macroblock.blockModes : Array(repeating: derivedBlockMode(for: macroblock.mode), count: 16)
        guard modes.count == 16 else { return }
        for block in 0..<4 {
            aboveBlockModes[column * 4 + block] = modes[12 + block]
            leftBlockModes[block] = modes[block * 4 + 3]
        }
    }

    private func derivedBlockMode(for mode: VP8Mode) -> VP8BlockMode {
        switch mode {
        case .vertical: .vertical
        case .horizontal: .horizontal
        case .trueMotion: .trueMotion
        case .dc, .block, .nearest, .near, .zero, .new, .split: .dc
        }
    }
}
