import Testing

@testable import VP8

@Suite("VP8 forward transform")
struct VP8ForwardTransformTests {
    @Test func zeroMacroblockUsesSkipAndHasNoCoefficientPayload() {
        let result = VP8ForwardTransform(quantizer: 31).transform([Int](repeating: 0, count: 24 * 16))

        #expect(result.skipped)
        #expect(result.coefficients == [Int](repeating: 0, count: 25 * 16))
        #expect(result.reconstructed == [Int](repeating: 0, count: 24 * 16))
    }

    @Test func lumaDCIsStoredInTheY2Block() {
        let result = VP8ForwardTransform(quantizer: 0).transform([Int](repeating: 8, count: 24 * 16))

        #expect(!result.skipped)
        #expect((0..<16).allSatisfy { result.coefficients[$0 * 16] == 0 })
        #expect(result.coefficients[(24 * 16)..<(25 * 16)].contains { $0 != 0 })
        #expect(result.reconstructed.count == 24 * 16)
    }

    @Test func reconstructsSolidYUVResidualsAndKeepsGradientErrorBounded() {
        let solid =
            [Int](repeating: -47, count: 16 * 16)
            + [Int](repeating: -38, count: 4 * 16)
            + [Int](repeating: 112, count: 4 * 16)
        let exact = VP8ForwardTransform(quantizer: 31).transform(solid)
        #expect(exact.reconstructed == solid)

        let gradient = (0..<(24 * 16)).map { ($0 * 47 % 217) - 108 }
        let transformed = VP8ForwardTransform(quantizer: 0).transform(gradient)
        let error = zip(gradient, transformed.reconstructed).reduce(0) { total, samples in
            total + abs(samples.0 - samples.1)
        }
        #expect(Double(error) / Double(gradient.count) < 3)
    }
}
