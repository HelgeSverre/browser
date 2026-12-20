import Testing

@testable import WebRTC

@Suite("VP8 mode syntax")
struct VP8ModeTablesTests {
    @Test func modeAndVectorProbabilityTablesFollowTheBitstreamOrder() {
        #expect(VP8ModeTables.keyFrameBlockModeProbabilities.count == 10)
        #expect(VP8ModeTables.keyFrameBlockModeProbabilities.allSatisfy { $0.count == 10 })
        #expect(VP8ModeTables.keyFrameBlockModeProbabilities.allSatisfy { $0.allSatisfy { $0.count == 9 } })
        #expect(
            VP8ModeTables.keyFrameBlockModeProbabilities[0][0] == [231, 120, 48, 89, 115, 113, 120, 152, 112]
        )
        #expect(VP8ModeTables.keyFrameBlockModeProbabilities[9][9] == [112, 19, 12, 61, 195, 128, 48, 4, 24])
        // RFC 6386 §17.2 orders the long-vector bits after nine short-vector entries.
        #expect(
            Array(VP8ModeTables.motionVectorUpdateProbabilities[0].suffix(6)) == [
                254, 250, 250, 252, 254, 254,
            ]
        )
        #expect(
            Array(VP8ModeTables.motionVectorUpdateProbabilities[1].suffix(6)) == [
                254, 251, 251, 254, 254, 254,
            ]
        )
    }

    @Test func weightsNearbyVectorsAndAppliesReferenceSignBias() {
        var header = VP8FrameHeader()
        header.width = 32
        header.height = 32
        header.signBiasGolden = true

        var aboveLeft = VP8Macroblock()
        aboveLeft.reference = .last

        var above = VP8Macroblock()
        above.reference = .golden
        above.motion = VP8MotionVector(x: 8, y: -4)

        var left = VP8Macroblock()
        left.reference = .golden
        left.motion = VP8MotionVector(x: 8, y: -4)

        let prediction = VP8ModeDecoder().predictedMotionVectors(
            macroblocks: [aboveLeft, above, left],
            column: 1,
            row: 1,
            header: header,
            reference: .last
        )

        #expect(prediction.best == VP8MotionVector(x: -8, y: 4))
        #expect(prediction.nearest == VP8MotionVector(x: -8, y: 4))
        #expect(prediction.near == VP8MotionVector())
        #expect(prediction.counts == [1, 4, 0, 0])
    }
}
