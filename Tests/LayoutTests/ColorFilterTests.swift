import Testing
import simd

@testable import Layout

@Suite("CSS color filters") struct ColorFilterTests {
    @Test func noneAndDefaultsProduceIdentityTransforms() throws {
        #expect(colorFilters(" none ") == [])
        for value in [
            "brightness()", "contrast()", "grayscale(0)", "hue-rotate()", "invert(0)", "opacity()",
            "saturate()", "sepia(0)",
        ] {
            let transform = try #require(colorFilters(value)?.first)
            #expect(transform.isApproximatelyEqual(to: matrix_identity_float4x4))
        }
    }

    @Test func percentagesAndOffsetsActOnPremultipliedColors() throws {
        let color = SIMD4<Float>(0.2, 0.1, 0, 0.5)
        let brightness = try #require(colorFilters("brightness(50%)")?.first)
        #expect((brightness * color).isApproximatelyEqual(to: SIMD4(0.1, 0.05, 0, 0.5)))

        let contrast = try #require(colorFilters("contrast(200%)")?.first)
        #expect((contrast * color).isApproximatelyEqual(to: SIMD4(0.15, -0.05, -0.25, 0.5)))

        let invert = try #require(colorFilters("invert(25%)")?.first)
        #expect((invert * color).isApproximatelyEqual(to: SIMD4(0.225, 0.175, 0.125, 0.5)))

        let opacity = try #require(colorFilters("opacity(.5)")?.first)
        #expect((opacity * color).isApproximatelyEqual(to: SIMD4(0.1, 0.05, 0, 0.25)))
    }

    @Test func colorTransformsPreserveFunctionOrder() throws {
        let prefix = String(repeating: "brightness(1) ", count: 33)
        let transforms = try #require(colorFilters(prefix + "brightness(50%) contrast(200%)"))
        let result = transforms.reduce(SIMD4<Float>(0.4, 0.2, 0.1, 0.5)) { color, transform in
            transform * color
        }
        #expect(result.isApproximatelyEqual(to: SIMD4(0.15, -0.05, -0.15, 0.5)))
    }

    @Test func matrixFiltersUseSpecifiedCoefficients() throws {
        let red = SIMD4<Float>(1, 0, 0, 1)
        let grayscale = try #require(colorFilters("grayscale(100%)")?.first)
        #expect((grayscale * red).isApproximatelyEqual(to: SIMD4(0.2126, 0.2126, 0.2126, 1)))

        let sepia = try #require(colorFilters("sepia(1)")?.first)
        #expect((sepia * red).isApproximatelyEqual(to: SIMD4(0.393, 0.349, 0.272, 1)))

        let unsaturated = try #require(colorFilters("saturate(0)")?.first)
        #expect((unsaturated * red).isApproximatelyEqual(to: SIMD4(0.213, 0.213, 0.213, 1)))
    }

    @Test func anglesAcceptCSSUnitsAndNormalizeTurns() throws {
        let turn = try #require(colorFilters("hue-rotate(.5turn)")?.first)
        let grad = try #require(colorFilters("hue-rotate(200grad)")?.first)
        let degrees = try #require(colorFilters("hue-rotate(-180deg)")?.first)
        #expect(turn.isApproximatelyEqual(to: grad))
        #expect(turn.isApproximatelyEqual(to: degrees))
        #expect(colorFilters("hue-rotate(90)") == nil)
        #expect(colorFilters("hue-rotate(0)")?.count == 1)
    }

    @Test func constrainedAmountsClampAtOne() throws {
        for name in ["grayscale", "invert", "opacity", "sepia"] {
            let limited = try #require(colorFilters("\(name)(100%)")?.first)
            let excess = try #require(colorFilters("\(name)(200%)")?.first)
            #expect(limited.isApproximatelyEqual(to: excess))
        }
    }

    @Test func malformedAndUnsupportedListsAreRejected() {
        let invalid = [
            "", "none brightness(1)", "brightness(-1)", "brightness(infinity)",
            "hue-rotate(nan)", "hue-rotate(1px)", "brightness(1, 2)", "brightness(calc(1))",
            "brightness(3.5e38)",
            "brightness(0x1)", "brightness(1.)", "hue-rotate(1.deg)",
            "brightness(1", "blur(1px)", "url(example.svg#filter)",
        ]
        for value in invalid { #expect(colorFilters(value) == nil) }
    }
}

extension SIMD4 where Scalar == Float {
    fileprivate func isApproximatelyEqual(to other: SIMD4<Float>, accuracy: Float = 0.0001) -> Bool {
        zip([x, y, z, w], [other.x, other.y, other.z, other.w]).allSatisfy {
            abs($0 - $1) <= accuracy
        }
    }
}

extension simd_float4x4 {
    fileprivate func isApproximatelyEqual(to other: simd_float4x4, accuracy: Float = 0.0001) -> Bool {
        (0..<4).allSatisfy { self[$0].isApproximatelyEqual(to: other[$0], accuracy: accuracy) }
    }
}
