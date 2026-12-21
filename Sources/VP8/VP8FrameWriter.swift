/// Writes the constrained VP8 frame syntax used by the software encoder.
///
/// This first encoder profile uses one coefficient partition, DC key-frame
/// prediction and zero-motion inter-frame prediction. Coefficient coding is
/// supplied as the already-encoded token partition.
enum VP8FrameWriter {
    static func frame(
        width: Int,
        height: Int,
        keyFrame: Bool,
        quantizer: Int,
        skipped: [Bool],
        tokens: [UInt8]
    ) throws -> [UInt8] {
        guard (1...0x3FFF).contains(width), (1...0x3FFF).contains(height),
            (0...127).contains(quantizer)
        else { throw VP8Error.malformed }

        let columns = (width + 15) / 16
        let rows = (height + 15) / 16
        guard skipped.count == columns * rows else { throw VP8Error.malformed }

        var control = VP8BooleanEncoder()
        writeFrameHeader(&control, keyFrame: keyFrame, quantizer: quantizer)
        writeCoefficientProbabilityUpdates(&control)
        if keyFrame {
            writeKeyFrameModes(&control, skipped: skipped)
        } else {
            writeInterFrameModes(&control, width: width, height: height, skipped: skipped)
        }
        let compressedHeader = control.finish()
        guard compressedHeader.count <= 0x7_FFFF else { throw VP8Error.unsupported }

        var tag = compressedHeader.count << 5
        if !keyFrame { tag |= 1 }
        tag |= 1 << 4  // show_frame

        var bytes: [UInt8] = [
            UInt8(truncatingIfNeeded: tag),
            UInt8(truncatingIfNeeded: tag >> 8),
            UInt8(truncatingIfNeeded: tag >> 16),
        ]
        if keyFrame {
            bytes += [
                0x9D, 0x01, 0x2A,
                UInt8(truncatingIfNeeded: width), UInt8(truncatingIfNeeded: width >> 8),
                UInt8(truncatingIfNeeded: height), UInt8(truncatingIfNeeded: height >> 8),
            ]
        }
        bytes += compressedHeader
        bytes += tokens
        return bytes
    }

    private static func writeFrameHeader(
        _ writer: inout VP8BooleanEncoder,
        keyFrame: Bool,
        quantizer: Int
    ) {
        if keyFrame {
            writer.literal(0, bits: 1)  // color_space
            writer.literal(0, bits: 1)  // clamping_type
        }
        writer.literal(0, bits: 1)  // segmentation_enabled
        writer.literal(0, bits: 1)  // filter_type
        writer.literal(0, bits: 6)  // filter_level
        writer.literal(0, bits: 3)  // sharpness_level
        writer.literal(0, bits: 1)  // mode_ref_lf_delta_enabled
        writer.literal(0, bits: 2)  // log2(number_of_dct_partitions)
        writer.literal(quantizer, bits: 7)
        for _ in 0..<5 { writer.literal(0, bits: 1) }  // quantizer deltas absent

        if keyFrame {
            writer.literal(0, bits: 1)  // refresh_entropy_probs
        } else {
            writer.literal(0, bits: 1)  // refresh_golden_frame
            writer.literal(0, bits: 1)  // refresh_alternate_frame
            writer.literal(0, bits: 2)  // copy_buffer_to_golden
            writer.literal(0, bits: 2)  // copy_buffer_to_alternate
            writer.literal(0, bits: 1)  // golden_sign_bias
            writer.literal(0, bits: 1)  // alternate_sign_bias
            writer.literal(0, bits: 1)  // refresh_entropy_probs
            writer.literal(1, bits: 1)  // refresh_last_frame
        }
    }

    private static func writeSkipHeader(_ writer: inout VP8BooleanEncoder) {
        writer.write(1)  // mb_no_coeff_skip
        writer.literal(128, bits: 8)
    }

    private static func writeCoefficientProbabilityUpdates(_ writer: inout VP8BooleanEncoder) {
        // VP8CoefficientDecoder.update consumes this exact table-shaped
        // sequence ahead of the macroblock-mode entropy header. This profile
        // retains the default probabilities for every frame.
        for probability in VP8CoefficientTables.updateProbabilities {
            writer.write(0, probability: Int(probability))
        }
    }

    private static func writeKeyFrameModes(_ writer: inout VP8BooleanEncoder, skipped: [Bool]) {
        writeSkipHeader(&writer)
        for isSkipped in skipped {
            writer.write(isSkipped ? 1 : 0, probability: 128)
            // keyFrameYModeTree's DC path is 1, 0, 0. uvModeTree's DC
            // path is its first zero branch.
            writer.write(1, probability: VP8ModeTables.keyFrameYModeProbabilities[0])
            writer.write(0, probability: VP8ModeTables.keyFrameYModeProbabilities[1])
            writer.write(0, probability: VP8ModeTables.keyFrameYModeProbabilities[2])
            writer.write(0, probability: VP8ModeTables.keyFrameUVModeProbabilities[0])
        }
    }

    private static func writeInterFrameModes(
        _ writer: inout VP8BooleanEncoder,
        width: Int,
        height: Int,
        skipped: [Bool]
    ) {
        writeSkipHeader(&writer)
        writer.literal(128, bits: 8)  // prob_intra
        writer.literal(128, bits: 8)  // prob_last
        writer.literal(128, bits: 8)  // prob_gf
        writer.literal(0, bits: 1)  // ymode probability updates absent
        writer.literal(0, bits: 1)  // uv mode probability updates absent
        for component in VP8ModeTables.motionVectorUpdateProbabilities {
            for probability in component { writer.write(0, probability: probability) }
        }

        let columns = (width + 15) / 16
        let rows = (height + 15) / 16
        for row in 0..<rows {
            for column in 0..<columns {
                let index = row * columns + column
                writer.write(skipped[index] ? 1 : 0, probability: 128)
                writer.write(1, probability: 128)  // is_inter
                writer.write(0, probability: 128)  // last reference
                // All earlier macroblocks are last-reference zero vectors.
                // VP8's predictor counts their top, left and top-left
                // neighbors with weights 2, 2 and 1 respectively. The zero
                // mode is the first branch of motionVectorReferenceTree.
                let zeroNeighbors =
                    (row > 0 ? 2 : 0) + (column > 0 ? 2 : 0) + (row > 0 && column > 0 ? 1 : 0)
                writer.write(0, probability: VP8ModeTables.motionVectorContextProbabilities[zeroNeighbors][0])
            }
        }
    }
}
