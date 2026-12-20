/// One VP8 bitstream. Entropy updates and references become visible to
/// subsequent pictures only after all partitions decode successfully.
package struct VP8Decoder {
    private var previous: VP8FrameHeader?
    private var coefficients = VP8CoefficientDecoder()
    private var modes = VP8ModeDecoder()
    private var segments: [Int] = []
    private var last: VP8Picture?
    private var golden: VP8Picture?
    private var alternate: VP8Picture?

    package init() {}

    package mutating func decode(_ bytes: [UInt8]) throws -> (picture: VP8Picture, width: Int, height: Int)? {
        let parsed = try VP8FrameHeader.parse(bytes, previous: previous)
        let header = parsed.header
        guard header.keyFrame || last != nil else { throw VP8Error.missingReference }
        var control = parsed.control
        var partitions = parsed.partitions
        var tokens = header.keyFrame ? VP8CoefficientDecoder() : coefficients
        var predictions = header.keyFrame ? VP8ModeDecoder() : modes
        var map = header.keyFrame ? Array(repeating: 0, count: header.columns * header.rows) : segments
        try tokens.update(&control, header: header)
        let blocks = try predictions.decode(&control, header: header, segments: &map)

        let picture = VP8Picture(columns: header.columns, rows: header.rows)
        var empty = [Bool]()
        empty.reserveCapacity(blocks.count)
        for row in 0..<header.rows {
            let partition = row % partitions.count
            for column in 0..<header.columns {
                let block = blocks[row * header.columns + column]
                let values = try tokens.decode(&partitions[partition], block: block, column: column)
                empty.append(values.empty)
                let reference: VP8Picture? =
                    switch block.reference {
                    case .intra: nil
                    case .last: last
                    case .golden: golden
                    case .alternate: alternate
                    }
                try VP8Reconstruction.reconstruct(
                    block,
                    residual: values.residual,
                    column: column,
                    row: row,
                    version: header.version,
                    reference: reference,
                    into: picture
                )
            }
        }
        VP8LoopFilter.apply(to: picture, header: header, blocks: blocks, empty: empty)
        if header.refreshEntropy {
            coefficients = tokens
            modes = predictions
        } else if header.keyFrame {
            coefficients = VP8CoefficientDecoder()
            modes = VP8ModeDecoder()
        }
        segments = map
        previous = header
        // RFC 6386 §9.7. Copy reference pictures before refreshing them.
        if header.copyToAlternate == 1 { alternate = last }
        if header.copyToAlternate == 2 { alternate = golden }
        if header.copyToGolden == 1 { golden = last }
        if header.copyToGolden == 2 { golden = alternate }
        if header.keyFrame || header.refreshAlternate { alternate = picture }
        if header.keyFrame || header.refreshGolden { golden = picture }
        if header.keyFrame || header.refreshLast { last = picture }
        return header.showFrame ? (picture, header.width, header.height) : nil
    }
}
