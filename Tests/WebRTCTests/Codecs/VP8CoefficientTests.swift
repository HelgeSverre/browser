import Testing

@testable import WebRTC

@Suite("VP8 coefficient reconstruction")
struct VP8CoefficientTests {
    @Test func inverseTransformsPreserveDCRoundingAndSignedACComponents() {
        var input = [Int](repeating: 0, count: 16)
        input[0] = 8
        #expect(VP8CoefficientDecoder.inverseDCT(input) == [Int](repeating: 1, count: 16))
        #expect(VP8CoefficientDecoder.inverseWalsh(input) == [Int](repeating: 1, count: 16))
        input[0] = 0
        input[1] = 64
        let row = [10, 4, -4, -10]
        #expect(VP8CoefficientDecoder.inverseDCT(input) == Array(repeating: row, count: 4).flatMap { $0 })
    }

    @Test("coefficient probability tables have the normative shape")
    func probabilityTableShape() {
        #expect(VP8CoefficientTables.defaultProbabilities.count == VP8CoefficientTables.probabilityCount)
        #expect(VP8CoefficientTables.updateProbabilities.count == VP8CoefficientTables.probabilityCount)
        #expect(VP8CoefficientTables.dcQuantizers.count == 128)
        #expect(VP8CoefficientTables.acQuantizers.count == 128)
    }
}
