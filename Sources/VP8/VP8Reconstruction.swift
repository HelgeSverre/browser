/// Reconstructs one VP8 macroblock according to RFC 6386 section 14.
enum VP8Reconstruction {
    static func reconstruct(
        _ block: VP8Macroblock,
        residual: [Int],
        column: Int,
        row: Int,
        version: Int,
        reference: VP8Picture?,
        into picture: VP8Picture
    ) throws {
        guard residual.count == 24 * 16, column >= 0, row >= 0, (0...3).contains(version) else {
            throw VP8Error.malformed
        }
        if block.reference != .intra, block.mode == .split, block.splitMotion.count != 16 {
            throw VP8Error.malformed
        }
        let lumaX = column * 16
        let lumaY = row * 16
        guard lumaX + 16 <= picture.y.width, lumaY + 16 <= picture.y.height else {
            throw VP8Error.malformed
        }
        let chromaX = column * 8
        let chromaY = row * 8

        if block.reference == .intra {
            try reconstructIntra(block, residual: residual, x: lumaX, y: lumaY, into: picture)
            let u = try VP8Prediction.intra(
                mode: block.chromaMode,
                plane: picture.u,
                x: chromaX,
                y: chromaY,
                size: 8
            )
            let v = try VP8Prediction.intra(
                mode: block.chromaMode,
                plane: picture.v,
                x: chromaX,
                y: chromaY,
                size: 8
            )
            writeMacroblock(u, to: picture.u, x: chromaX, y: chromaY, residual: residual, offset: 16)
            writeMacroblock(v, to: picture.v, x: chromaX, y: chromaY, residual: residual, offset: 20)
        } else {
            guard let reference else {
                throw VP8Error.missingReference
            }
            // Static regions of a call commonly reuse an entire macroblock.
            // With no motion or residual, prediction is a straight copy.
            if block.skip, block.mode != .split, block.motion == .init() {
                picture.y.copyBlock(from: reference.y, x: lumaX, y: lumaY, size: 16)
                picture.u.copyBlock(from: reference.u, x: chromaX, y: chromaY, size: 8)
                picture.v.copyBlock(from: reference.v, x: chromaX, y: chromaY, size: 8)
                return
            }
            reconstructInter(
                block,
                residual: residual,
                x: lumaX,
                y: lumaY,
                version: version,
                reference: reference,
                into: picture
            )
            reconstructInterChroma(
                block,
                residual: residual,
                x: chromaX,
                y: chromaY,
                version: version,
                reference: reference,
                into: picture
            )
        }
    }

    private static func reconstructIntra(
        _ block: VP8Macroblock,
        residual: [Int],
        x: Int,
        y: Int,
        into picture: VP8Picture
    ) throws {
        if block.mode == .block {
            guard block.blockModes.count == 16 else {
                throw VP8Error.malformed
            }
            for blockRow in 0..<4 {
                for blockColumn in 0..<4 {
                    let index = blockRow * 4 + blockColumn
                    let prediction = VP8Prediction.intra4x4(
                        mode: block.blockModes[index],
                        plane: picture.y,
                        x: x + blockColumn * 4,
                        y: y + blockRow * 4
                    )
                    write4x4(
                        prediction,
                        to: picture.y,
                        x: x + blockColumn * 4,
                        y: y + blockRow * 4,
                        residual: residual,
                        offset: index
                    )
                }
            }
            return
        }

        let prediction = try VP8Prediction.intra(mode: block.mode, plane: picture.y, x: x, y: y, size: 16)
        writeMacroblock(prediction, to: picture.y, x: x, y: y, residual: residual, offset: 0)
    }

    private static func reconstructInter(
        _ block: VP8Macroblock,
        residual: [Int],
        x: Int,
        y: Int,
        version: Int,
        reference: VP8Picture,
        into picture: VP8Picture
    ) {
        for blockRow in 0..<4 {
            for blockColumn in 0..<4 {
                let index = blockRow * 4 + blockColumn
                let motion = motion(for: block, index: index)
                let prediction = VP8Prediction.inter4x4(
                    reference: reference.y,
                    x: x + blockColumn * 4,
                    y: y + blockRow * 4,
                    motion: motion,
                    version: version
                )
                write4x4(
                    prediction,
                    to: picture.y,
                    x: x + blockColumn * 4,
                    y: y + blockRow * 4,
                    residual: residual,
                    offset: index
                )
            }
        }
    }

    private static func reconstructInterChroma(
        _ block: VP8Macroblock,
        residual: [Int],
        x: Int,
        y: Int,
        version: Int,
        reference: VP8Picture,
        into picture: VP8Picture
    ) {
        for blockRow in 0..<2 {
            for blockColumn in 0..<2 {
                let index = blockRow * 2 + blockColumn
                var motion = chromaMotion(for: block, column: blockColumn, row: blockRow)
                if version == 3 {
                    motion.x &= ~7
                    motion.y &= ~7
                }
                let targetX = x + blockColumn * 4
                let targetY = y + blockRow * 4
                let uPrediction = VP8Prediction.inter4x4(
                    reference: reference.u,
                    x: targetX,
                    y: targetY,
                    motion: motion,
                    version: version
                )
                let vPrediction = VP8Prediction.inter4x4(
                    reference: reference.v,
                    x: targetX,
                    y: targetY,
                    motion: motion,
                    version: version
                )
                write4x4(
                    uPrediction,
                    to: picture.u,
                    x: targetX,
                    y: targetY,
                    residual: residual,
                    offset: 16 + index
                )
                write4x4(
                    vPrediction,
                    to: picture.v,
                    x: targetX,
                    y: targetY,
                    residual: residual,
                    offset: 20 + index
                )
            }
        }
    }

    private static func motion(for block: VP8Macroblock, index: Int) -> VP8MotionVector {
        guard block.mode == .split else {
            return block.motion
        }
        return block.splitMotion[index]
    }

    private static func chromaMotion(for block: VP8Macroblock, column: Int, row: Int) -> VP8MotionVector {
        guard block.mode == .split else {
            // Luma vectors use a quarter-pixel grid in eighth-pixel units.
            // Chroma has half the resolution in both directions.
            return VP8MotionVector(x: block.motion.x / 2, y: block.motion.y / 2)
        }
        let base = row * 2 * 4 + column * 2
        let vectors = [
            block.splitMotion[base], block.splitMotion[base + 1],
            block.splitMotion[base + 4], block.splitMotion[base + 5],
        ]
        return VP8MotionVector(
            x: averageChromaMotion(vectors.map(\.x)),
            y: averageChromaMotion(vectors.map(\.y))
        )
    }

    private static func averageChromaMotion(_ values: [Int]) -> Int {
        let sum = values.reduce(0, +)
        return sum >= 0 ? (sum + 4) >> 3 : -((-sum + 4) >> 3)
    }

    static func writeMacroblock(
        _ prediction: [UInt8],
        to plane: VP8Plane,
        x: Int,
        y: Int,
        residual: [Int],
        offset: Int
    ) {
        let width = plane.width
        // Hold a single modifying access to the destination for the whole macroblock.
        merge(into: &plane.pixels)
        func merge(into pixels: inout [UInt8]) {
            let blockWidth = prediction.count == 256 ? 16 : 8
            let blocksAcross = blockWidth / 4
            for blockRow in 0..<blocksAcross {
                for blockColumn in 0..<blocksAcross {
                    let block = blockRow * blocksAcross + blockColumn
                    for row in 0..<4 {
                        for column in 0..<4 {
                            let targetX = x + blockColumn * 4 + column
                            let targetY = y + blockRow * 4 + row
                            let predictionIndex = (blockRow * 4 + row) * blockWidth + blockColumn * 4 + column
                            pixels[targetY * width + targetX] = UInt8(
                                clamp(
                                    Int(prediction[predictionIndex])
                                        + residual[(offset + block) * 16 + row * 4 + column]
                                )
                            )
                        }
                    }
                }
            }
        }
    }

    private static func write4x4(
        _ prediction: [UInt8],
        to plane: VP8Plane,
        x: Int,
        y: Int,
        residual: [Int],
        offset: Int
    ) {
        for row in 0..<4 {
            for column in 0..<4 {
                plane.pixels[(y + row) * plane.width + x + column] = UInt8(
                    clamp(
                        Int(prediction[row * 4 + column]) + residual[offset * 16 + row * 4 + column]
                    )
                )
            }
        }
    }

    private static func clamp(_ value: Int) -> Int {
        min(255, max(0, value))
    }
}

extension VP8Plane {
    fileprivate func copyBlock(from reference: VP8Plane, x: Int, y: Int, size: Int) {
        for row in y..<(y + size) {
            let start = row * width + x
            let range = start..<(start + size)
            pixels[range] = reference.pixels[range]
        }
    }
}
