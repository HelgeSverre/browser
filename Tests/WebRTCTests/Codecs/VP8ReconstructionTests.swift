import Testing

@testable import WebRTC

@Suite("VP8 reconstruction")
struct VP8ReconstructionTests {
    @Test func fillsTopLeftIntraMacroblockWithNeutralDCPrediction() throws {
        let picture = VP8Picture(columns: 1, rows: 1)

        try VP8Reconstruction.reconstruct(
            VP8Macroblock(),
            residual: [Int](repeating: 0, count: 384),
            column: 0,
            row: 0,
            version: 0,
            reference: nil,
            into: picture
        )

        #expect(picture.y.pixels == [UInt8](repeating: 128, count: 256))
        #expect(picture.u.pixels == [UInt8](repeating: 128, count: 64))
        #expect(picture.v.pixels == [UInt8](repeating: 128, count: 64))
    }

    @Test func addsResidualToPredictionWithSaturation() throws {
        let picture = VP8Picture(columns: 1, rows: 1)
        var residual = [Int](repeating: 0, count: 384)
        residual[0] = -500
        residual[1] = 500

        try VP8Reconstruction.reconstruct(
            VP8Macroblock(),
            residual: residual,
            column: 0,
            row: 0,
            version: 0,
            reference: nil,
            into: picture
        )

        #expect(picture.y.pixels[0] == 0)
        #expect(picture.y.pixels[1] == 255)
    }

    @Test func usesBilinearInterpolationForVersionOne() {
        let reference = VP8Plane(width: 16, height: 16)
        for row in 0..<16 {
            for column in 0..<16 {
                reference.pixels[row * 16 + column] = UInt8(column * 10)
            }
        }

        let prediction = VP8Prediction.inter4x4(
            reference: reference,
            x: 0,
            y: 0,
            motion: VP8MotionVector(x: 4, y: 0),
            version: 1
        )

        #expect(Array(prediction.prefix(4)) == [5, 15, 25, 35])
    }

    @Test func usesSixTapInterpolationForVersionZero() {
        let reference = VP8Plane(width: 16, height: 16)
        for row in 0..<16 {
            for column in 0..<16 {
                reference.pixels[row * 16 + column] = UInt8(clamping: column * 20)
            }
        }

        let prediction = VP8Prediction.inter4x4(
            reference: reference,
            x: 0,
            y: 0,
            motion: VP8MotionVector(x: 4, y: 0),
            version: 0
        )

        #expect(Array(prediction.prefix(2)) == [8, 30])
    }

    @Test func appliesFourByFourDirectionalIntraPrediction() {
        let plane = VP8Plane(width: 16, height: 16)
        for column in 0..<8 {
            plane.pixels[3 * 16 + 4 + column] = UInt8((column + 1) * 10)
        }
        plane.pixels[3 * 16 + 3] = 20
        plane.pixels[4 * 16 + 3] = 40
        plane.pixels[5 * 16 + 3] = 60
        plane.pixels[6 * 16 + 3] = 80
        plane.pixels[7 * 16 + 3] = 100

        let horizontal = VP8Prediction.intra4x4(mode: .horizontal, plane: plane, x: 4, y: 4)
        let vertical = VP8Prediction.intra4x4(mode: .vertical, plane: plane, x: 4, y: 4)
        let leftDown = VP8Prediction.intra4x4(mode: .leftDown, plane: plane, x: 4, y: 4)

        #expect(Array(horizontal.prefix(8)) == [40, 40, 40, 40, 60, 60, 60, 60])
        #expect(Array(vertical.prefix(4)) == [15, 20, 30, 40])
        #expect(leftDown == [20, 30, 40, 50, 30, 40, 50, 60, 40, 50, 60, 70, 50, 60, 70, 78])
    }

    @Test func averagesFourSplitMotionVectorsForChroma() throws {
        let reference = VP8Picture(columns: 1, rows: 1)
        for row in 0..<8 {
            for column in 0..<8 {
                reference.u.pixels[row * 8 + column] = UInt8(column * 20)
                reference.v.pixels[row * 8 + column] = UInt8(column * 20)
            }
        }
        let picture = VP8Picture(columns: 1, rows: 1)
        var macroblock = VP8Macroblock()
        macroblock.reference = .last
        macroblock.mode = .split
        macroblock.splitMotion = [VP8MotionVector](repeating: VP8MotionVector(x: 4, y: 0), count: 16)

        try VP8Reconstruction.reconstruct(
            macroblock,
            residual: [Int](repeating: 0, count: 384),
            column: 0,
            row: 0,
            version: 1,
            reference: reference,
            into: picture
        )

        #expect(picture.u.pixels[0] == 5)
        #expect(picture.v.pixels[0] == 5)
    }
}
