/// A single VP8 stream. Keyframes use DC prediction, and interframes
/// predict from the co-located block of the last reconstructed picture.
/// Both sides therefore use the same references even after quantization.
package struct VP8Encoder {
    private var last: VP8Picture?
    private var lastWidth = 0
    private var lastHeight = 0

    // Fixed-quality operation until the sender supplies a rate controller.
    private let quantizer = 20

    package init() {}

    /// Input is tightly packed video-range YUV 4:2:0 in display order.
    package mutating func encode(
        width: Int,
        height: Int,
        y: [UInt8],
        u: [UInt8],
        v: [UInt8],
        forceKeyFrame: Bool
    ) throws -> [UInt8] {
        // RFC 6386 §9.1 gives each visible dimension 14 bits.
        guard (1..<(1 << 14)).contains(width), (1..<(1 << 14)).contains(height) else {
            throw VP8Error.unsupported
        }
        let chromaWidth = (width + 1) / 2
        let chromaHeight = (height + 1) / 2
        guard y.count == width * height, u.count == chromaWidth * chromaHeight, v.count == u.count else {
            throw VP8Error.malformed
        }
        let reference = forceKeyFrame || width != lastWidth || height != lastHeight ? nil : last
        let columns = (width + 15) / 16
        let rows = (height + 15) / 16
        let picture = VP8Picture(columns: columns, rows: rows)
        let planes = [
            Plane(
                samples: y,
                width: width,
                height: height,
                size: 16,
                offset: 0,
                output: picture.y,
                reference: reference?.y
            ),
            Plane(
                samples: u,
                width: chromaWidth,
                height: chromaHeight,
                size: 8,
                offset: 16,
                output: picture.u,
                reference: reference?.u
            ),
            Plane(
                samples: v,
                width: chromaWidth,
                height: chromaHeight,
                size: 8,
                offset: 20,
                output: picture.v,
                reference: reference?.v
            ),
        ]
        let transform = VP8ForwardTransform(quantizer: quantizer)
        var tokens = VP8CoefficientEncoder(columns: columns)
        var skipped = [Bool]()
        skipped.reserveCapacity(columns * rows)
        var residual = [Int](repeating: 0, count: 24 * 16)
        for row in 0..<rows {
            for column in 0..<columns {
                let predictions = try planes.map { plane in
                    try plane.predict(column: column, row: row, residual: &residual)
                }
                let reconstructed: [Int]
                if residual.allSatisfy({ $0 == 0 }) {
                    tokens.encode([], column: column, skipped: true)
                    skipped.append(true)
                    reconstructed = residual
                } else {
                    let block = transform.transform(residual)
                    tokens.encode(block.coefficients, column: column, skipped: block.skipped)
                    skipped.append(block.skipped)
                    reconstructed = block.reconstructed
                }
                for (plane, prediction) in zip(planes, predictions) {
                    VP8Reconstruction.writeMacroblock(
                        prediction,
                        to: plane.output,
                        x: column * plane.size,
                        y: row * plane.size,
                        residual: reconstructed,
                        offset: plane.offset
                    )
                }
            }
        }
        let bytes = try VP8FrameWriter.frame(
            width: width,
            height: height,
            keyFrame: reference == nil,
            quantizer: quantizer,
            skipped: skipped,
            tokens: tokens.finish()
        )
        last = picture
        lastWidth = width
        lastHeight = height
        return bytes
    }

    private struct Plane {
        let samples: [UInt8]
        let width: Int
        let height: Int
        let size: Int
        let offset: Int
        let output: VP8Plane
        let reference: VP8Plane?

        func predict(column: Int, row: Int, residual: inout [Int]) throws -> [UInt8] {
            let x = column * size
            let y = row * size
            var prediction: [UInt8]
            if let reference {
                prediction = []
                prediction.reserveCapacity(size * size)
                for line in y..<(y + size) {
                    let start = line * reference.width + x
                    prediction.append(contentsOf: reference.pixels[start..<(start + size)])
                }
            } else {
                prediction = try VP8Prediction.intra(mode: .dc, plane: output, x: x, y: y, size: size)
            }
            // Extend the visible edge across any padding. RFC 6386 §13
            // codes 4×4 blocks in raster order within each plane.
            for dy in 0..<size {
                let sourceRow = min(y + dy, height - 1) * width
                let blockRow = offset + (dy / 4) * (size / 4)
                for dx in 0..<size {
                    let pixel = samples[sourceRow + min(x + dx, width - 1)]
                    let index = (blockRow + dx / 4) * 16 + (dy % 4) * 4 + dx % 4
                    residual[index] = Int(pixel) - Int(prediction[dy * size + dx])
                }
            }
            return prediction
        }
    }
}
