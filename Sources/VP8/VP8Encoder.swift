import Dispatch
import Foundation
import Synchronization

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
                reference: reference?.y.pixels
            ),
            Plane(
                samples: u,
                width: chromaWidth,
                height: chromaHeight,
                size: 8,
                offset: 16,
                reference: reference?.u.pixels
            ),
            Plane(
                samples: v,
                width: chromaWidth,
                height: chromaHeight,
                size: 8,
                offset: 20,
                reference: reference?.v.pixels
            ),
        ]
        let transform = VP8ForwardTransform(quantizer: quantizer)
        var tokens = VP8CoefficientEncoder(columns: columns)
        var skipped = [Bool]()
        skipped.reserveCapacity(columns * rows)

        func write(_ blocks: [[Int]]) {
            for (column, coefficients) in blocks.enumerated() {
                tokens.encode(coefficients, column: column, skipped: coefficients.isEmpty)
                skipped.append(coefficients.isEmpty)
            }
        }

        if reference == nil || rows == 1 {
            // Intra prediction needs the reconstructed pixels from the row above.
            for row in 0..<rows {
                write(
                    try Self.encodeRow(
                        row,
                        planes: planes,
                        transform: transform,
                        into: picture,
                        outputRow: row
                    )
                )
            }
        } else {
            try Self.encodeInterRows(planes: planes, transform: transform, into: picture, write: write)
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

    private struct Row: Sendable {
        let blocks: [[Int]]
        let y: [UInt8]
        let u: [UInt8]
        let v: [UInt8]

        func copyPixels(to picture: VP8Picture, at index: Int) {
            let yStart = index * y.count
            let uvStart = index * u.count
            picture.y.pixels.replaceSubrange(yStart..<(yStart + y.count), with: y)
            picture.u.pixels.replaceSubrange(uvStart..<(uvStart + u.count), with: u)
            picture.v.pixels.replaceSubrange(uvStart..<(uvStart + v.count), with: v)
        }
    }

    private static func encodeInterRows(
        planes: [Plane],
        transform: VP8ForwardTransform,
        into picture: VP8Picture,
        write: ([[Int]]) -> Void
    ) throws {
        let rows = picture.y.height / 16
        let columns = picture.y.width / 16
        // Inter prediction reads only the previous frame. Each worker owns
        // its reconstruction. Commit rows in raster order for the single
        // coefficient partition and its above/left contexts.
        let batch = max(1, ProcessInfo.processInfo.activeProcessorCount)
        for start in stride(from: 0, to: rows, by: batch) {
            let count = min(batch, rows - start)
            let results = Mutex([Result<Row, Error>?](repeating: nil, count: count))
            DispatchQueue.concurrentPerform(iterations: count) { index in
                let result = Result {
                    let output = VP8Picture(columns: columns, rows: 1)
                    let blocks = try encodeRow(
                        start + index,
                        planes: planes,
                        transform: transform,
                        into: output,
                        outputRow: 0
                    )
                    return Row(blocks: blocks, y: output.y.pixels, u: output.u.pixels, v: output.v.pixels)
                }
                results.withLock { $0[index] = result }
            }
            for (index, result) in results.withLock({ $0 }).enumerated() {
                guard let result else { throw VP8Error.malformed }
                let row = try result.get()
                row.copyPixels(to: picture, at: start + index)
                write(row.blocks)
            }
        }
    }

    private static func encodeRow(
        _ row: Int,
        planes: [Plane],
        transform: VP8ForwardTransform,
        into picture: VP8Picture,
        outputRow: Int
    ) throws -> [[Int]] {
        let columns = picture.y.width / 16
        let outputs = [picture.y, picture.u, picture.v]
        var residual = [Int](repeating: 0, count: 24 * 16)
        var blocks = [[Int]]()
        blocks.reserveCapacity(columns)
        for column in 0..<columns {
            let predictions = try planes.enumerated().map { index, plane in
                try plane.predict(column: column, row: row, output: outputs[index], residual: &residual)
            }
            let reconstructed: [Int]
            if residual.allSatisfy({ $0 == 0 }) {
                blocks.append([])
                reconstructed = residual
            } else {
                let block = transform.transform(residual)
                blocks.append(block.skipped ? [] : block.coefficients)
                reconstructed = block.reconstructed
            }
            for (index, plane) in planes.enumerated() {
                VP8Reconstruction.writeMacroblock(
                    predictions[index],
                    to: outputs[index],
                    x: column * plane.size,
                    y: outputRow * plane.size,
                    residual: reconstructed,
                    offset: plane.offset
                )
            }
        }
        return blocks
    }

    private struct Plane: Sendable {
        let samples: [UInt8]
        let width: Int
        let height: Int
        let size: Int
        let offset: Int
        let reference: [UInt8]?

        func predict(column: Int, row: Int, output: VP8Plane, residual: inout [Int]) throws -> [UInt8] {
            let x = column * size
            let y = row * size
            var prediction: [UInt8]
            if let reference {
                prediction = []
                prediction.reserveCapacity(size * size)
                for line in y..<(y + size) {
                    let start = line * output.width + x
                    prediction.append(contentsOf: reference[start..<(start + size)])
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
