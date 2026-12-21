extension VP8FrameHeader {
    static func parse(
        _ bytes: [UInt8],
        previous: VP8FrameHeader?
    ) throws -> (header: VP8FrameHeader, control: VP8BooleanDecoder, partitions: [VP8BooleanDecoder]) {
        guard bytes.count >= 3 else { throw VP8Error.truncated }

        let frameTag = Int(bytes[0]) | (Int(bytes[1]) << 8) | (Int(bytes[2]) << 16)
        let keyFrame = frameTag & 1 == 0
        let firstPartitionLength = frameTag >> 5
        let uncompressedLength: Int
        var header: VP8FrameHeader

        if keyFrame {
            guard bytes.count >= 10 else { throw VP8Error.truncated }
            guard bytes[3] == 0x9D, bytes[4] == 0x01, bytes[5] == 0x2A else {
                throw VP8Error.malformed
            }
            let widthField = Int(bytes[6]) | (Int(bytes[7]) << 8)
            let heightField = Int(bytes[8]) | (Int(bytes[9]) << 8)
            header = VP8FrameHeader()
            header.width = widthField & 0x3FFF
            header.height = heightField & 0x3FFF
            guard header.width > 0, header.height > 0 else { throw VP8Error.malformed }
            header.horizontalScale = widthField >> 14
            header.verticalScale = heightField >> 14
            uncompressedLength = 10
        } else {
            guard let previous else { throw VP8Error.missingReference }
            header = previous
            uncompressedLength = 3
        }

        guard firstPartitionLength <= bytes.count - uncompressedLength else {
            throw VP8Error.truncated
        }
        let controlEnd = uncompressedLength + firstPartitionLength
        var control = try VP8BooleanDecoder(bytes[uncompressedLength..<controlEnd])

        header.keyFrame = keyFrame
        header.version = (frameTag >> 1) & 0x07
        guard header.version <= 3 else { throw VP8Error.unsupported }
        header.showFrame = frameTag & 0x10 != 0

        if keyFrame {
            let colorSpace = try control.literal(1)
            guard colorSpace == 0 else { throw VP8Error.unsupported }
            _ = try control.literal(1)  // clamping_type
        }

        header.segmentation.enabled = try control.literal(1) == 1
        header.segmentation.updateMap = false
        if header.segmentation.enabled {
            header.segmentation.updateMap = try control.literal(1) == 1
            let updateFeatureData = try control.literal(1) == 1
            if updateFeatureData {
                header.segmentation.absolute = try control.literal(1) == 1
                for index in header.segmentation.quantizers.indices {
                    header.segmentation.quantizers[index] = try readOptionalSignedLiteral(
                        &control,
                        bits: 7
                    )
                }
                for index in header.segmentation.filterLevels.indices {
                    header.segmentation.filterLevels[index] = try readOptionalSignedLiteral(
                        &control,
                        bits: 6
                    )
                }
            }
            if header.segmentation.updateMap {
                for index in header.segmentation.probabilities.indices {
                    header.segmentation.probabilities[index] =
                        try control.literal(1) == 1
                        ? try control.literal(8) : 255
                }
            }
        }

        header.filter.simple = try control.literal(1) == 1
        header.filter.level = try control.literal(6)
        header.filter.sharpness = try control.literal(3)
        header.filter.deltasEnabled = try control.literal(1) == 1
        if header.filter.deltasEnabled, try control.literal(1) == 1 {
            for index in header.filter.referenceDeltas.indices {
                if try control.literal(1) == 1 {
                    header.filter.referenceDeltas[index] = try signedLiteral(&control, bits: 6)
                }
            }
            for index in header.filter.modeDeltas.indices {
                if try control.literal(1) == 1 {
                    header.filter.modeDeltas[index] = try signedLiteral(&control, bits: 6)
                }
            }
        }

        let partitionCount = 1 << (try control.literal(2))
        header.quantization.base = try control.literal(7)
        header.quantization.yDC = try readOptionalSignedLiteral(&control, bits: 4)
        header.quantization.y2DC = try readOptionalSignedLiteral(&control, bits: 4)
        header.quantization.y2AC = try readOptionalSignedLiteral(&control, bits: 4)
        header.quantization.uvDC = try readOptionalSignedLiteral(&control, bits: 4)
        header.quantization.uvAC = try readOptionalSignedLiteral(&control, bits: 4)

        if keyFrame {
            header.refreshGolden = true
            header.refreshAlternate = true
            header.copyToGolden = 0
            header.copyToAlternate = 0
            header.signBiasGolden = false
            header.signBiasAlternate = false
            header.refreshEntropy = try control.literal(1) == 1
            header.refreshLast = true
        } else {
            header.refreshGolden = try control.literal(1) == 1
            header.refreshAlternate = try control.literal(1) == 1
            header.copyToGolden = header.refreshGolden ? 0 : try control.literal(2)
            header.copyToAlternate = header.refreshAlternate ? 0 : try control.literal(2)
            header.signBiasGolden = try control.literal(1) == 1
            header.signBiasAlternate = try control.literal(1) == 1
            header.refreshEntropy = try control.literal(1) == 1
            header.refreshLast = try control.literal(1) == 1
        }

        let partitionOffsetsLength = (partitionCount - 1) * 3
        guard partitionOffsetsLength <= bytes.count - controlEnd else { throw VP8Error.truncated }
        var partitionOffset = controlEnd + partitionOffsetsLength
        var partitions: [VP8BooleanDecoder] = []
        partitions.reserveCapacity(partitionCount)

        for partitionIndex in 0..<partitionCount {
            let length: Int
            if partitionIndex == partitionCount - 1 {
                length = bytes.count - partitionOffset
            } else {
                let offsetIndex = controlEnd + partitionIndex * 3
                length =
                    Int(bytes[offsetIndex]) | (Int(bytes[offsetIndex + 1]) << 8)
                    | (Int(bytes[offsetIndex + 2]) << 16)
                guard length <= bytes.count - partitionOffset else { throw VP8Error.truncated }
            }
            let end = partitionOffset + length
            partitions.append(try VP8BooleanDecoder(bytes[partitionOffset..<end]))
            partitionOffset = end
        }

        return (header, control, partitions)
    }

    private static func readOptionalSignedLiteral(
        _ control: inout VP8BooleanDecoder,
        bits: Int
    ) throws -> Int {
        guard try control.literal(1) == 1 else { return 0 }
        return try signedLiteral(&control, bits: bits)
    }

    private static func signedLiteral(_ control: inout VP8BooleanDecoder, bits: Int) throws -> Int {
        let magnitude = try control.literal(bits)
        return try control.literal(1) == 1 ? -magnitude : magnitude
    }
}
