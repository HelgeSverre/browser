import CSS
import CoreGraphics
import Graphics
import HTML
import Testing
import simd

@testable import Layout

@Suite("CSS color filters") struct ColorFilterTests {
    private func colorMatrices(_ source: String) -> [simd_float4x4]? {
        guard let operations = filterOperations(source) else { return nil }
        var matrices: [simd_float4x4] = []
        matrices.reserveCapacity(operations.count)
        for operation in operations {
            guard case .colorMatrix(let matrix) = operation else { return nil }
            matrices.append(matrix)
        }
        return matrices
    }

    @Test func noneAndDefaultsProduceIdentityTransforms() throws {
        #expect(filterOperations(" none ") == [])
        for value in [
            "brightness()", "contrast()", "grayscale(0)", "hue-rotate()", "invert(0)", "opacity()",
            "saturate()", "sepia(0)",
        ] {
            let transform = try #require(colorMatrices(value)?.first)
            #expect(transform.isApproximatelyEqual(to: matrix_identity_float4x4))
        }
    }

    @Test func percentagesAndOffsetsActOnPremultipliedColors() throws {
        let color = SIMD4<Float>(0.2, 0.1, 0, 0.5)
        let brightness = try #require(colorMatrices("brightness(50%)")?.first)
        #expect((brightness * color).isApproximatelyEqual(to: SIMD4(0.1, 0.05, 0, 0.5)))

        let contrast = try #require(colorMatrices("contrast(200%)")?.first)
        #expect((contrast * color).isApproximatelyEqual(to: SIMD4(0.15, -0.05, -0.25, 0.5)))

        let invert = try #require(colorMatrices("invert(25%)")?.first)
        #expect((invert * color).isApproximatelyEqual(to: SIMD4(0.225, 0.175, 0.125, 0.5)))

        let opacity = try #require(colorMatrices("opacity(.5)")?.first)
        #expect((opacity * color).isApproximatelyEqual(to: SIMD4(0.1, 0.05, 0, 0.25)))
    }

    @Test func colorTransformsPreserveFunctionOrder() throws {
        let prefix = String(repeating: "brightness(1) ", count: 33)
        let transforms = try #require(colorMatrices(prefix + "brightness(50%) contrast(200%)"))
        let result = transforms.reduce(SIMD4<Float>(0.4, 0.2, 0.1, 0.5)) { color, transform in
            transform * color
        }
        #expect(result.isApproximatelyEqual(to: SIMD4(0.15, -0.05, -0.15, 0.5)))
    }

    @Test func matrixFiltersUseSpecifiedCoefficients() throws {
        let red = SIMD4<Float>(1, 0, 0, 1)
        let grayscale = try #require(colorMatrices("grayscale(100%)")?.first)
        #expect((grayscale * red).isApproximatelyEqual(to: SIMD4(0.2126, 0.2126, 0.2126, 1)))

        let sepia = try #require(colorMatrices("sepia(1)")?.first)
        #expect((sepia * red).isApproximatelyEqual(to: SIMD4(0.393, 0.349, 0.272, 1)))

        let unsaturated = try #require(colorMatrices("saturate(0)")?.first)
        #expect((unsaturated * red).isApproximatelyEqual(to: SIMD4(0.213, 0.213, 0.213, 1)))
    }

    @Test func anglesAcceptCSSUnitsAndNormalizeTurns() throws {
        let turn = try #require(colorMatrices("hue-rotate(.5turn)")?.first)
        let grad = try #require(colorMatrices("hue-rotate(200grad)")?.first)
        let degrees = try #require(colorMatrices("hue-rotate(-180deg)")?.first)
        #expect(turn.isApproximatelyEqual(to: grad))
        #expect(turn.isApproximatelyEqual(to: degrees))
        #expect(filterOperations("hue-rotate(90)") == nil)
        #expect(filterOperations("hue-rotate(0)")?.count == 1)
    }

    @Test func constrainedAmountsClampAtOne() throws {
        for name in ["grayscale", "invert", "opacity", "sepia"] {
            let limited = try #require(colorMatrices("\(name)(100%)")?.first)
            let excess = try #require(colorMatrices("\(name)(200%)")?.first)
            #expect(limited.isApproximatelyEqual(to: excess))
        }
    }

    @Test func malformedAndUnsupportedListsAreRejected() {
        let invalid = [
            "", "none brightness(1)", "brightness(-1)", "brightness(infinity)",
            "hue-rotate(nan)", "hue-rotate(1px)", "brightness(1, 2)", "brightness(calc(1px))",
            "brightness(3.5e38)",
            "brightness(0x1)", "brightness(1.)", "hue-rotate(1.deg)",
            "brightness(1", "url(example.svg#filter)",
        ]
        for value in invalid { #expect(filterOperations(value) == nil) }
    }

    @Test func spatialFilterOperationsResolveUnitsCurrentColorAndOrder() throws {
        let lengths = CSSLength(fontSize: 20, viewport: CGSize(width: 200, height: 100))
        let current = Color(0.2, 0.4, 0.6, 1)

        #expect(filterOperations("blur()", lengths: lengths, currentColor: current) == [.blur(0)])
        #expect(filterOperations("blur(0.5em)", lengths: lengths, currentColor: current) == [.blur(10)])

        let shadowDefault = try #require(
            filterOperations("drop-shadow(1em -4px 6px)", lengths: lengths, currentColor: current)
        )
        #expect(
            shadowDefault == [.dropShadow(offset: CGSize(width: 20, height: -4), blur: 6, color: current)]
        )

        let shadowColorBefore = try #require(
            filterOperations(
                "drop-shadow(rgba(255, 0, 0, 0.5) 4px 8px)",
                lengths: lengths,
                currentColor: current
            )
        )
        #expect(
            shadowColorBefore == [
                .dropShadow(offset: CGSize(width: 4, height: 8), blur: 0, color: Color(1, 0, 0, 0.5))
            ]
        )

        let mixed = try #require(
            filterOperations(
                "brightness(150%) blur(2px) drop-shadow(3px 5px 1px #0000ff) grayscale(100%)",
                lengths: lengths,
                currentColor: current
            )
        )
        #expect(mixed.count == 4)
        if case .colorMatrix = mixed[0] {} else { Issue.record("Expected colorMatrix first") }
        #expect(mixed[1] == .blur(2))
        #expect(
            mixed[2] == .dropShadow(offset: CGSize(width: 3, height: 5), blur: 1, color: Color(0, 0, 1, 1))
        )
        if case .colorMatrix = mixed[3] {} else { Issue.record("Expected colorMatrix last") }

        for bad in [
            "blur(-1px)", "blur(50%)", "drop-shadow(2px)", "drop-shadow(1px 2px 3px 4px)",
            "drop-shadow(inset 1px 2px)", "drop-shadow(1px 2px -1px)", "drop-shadow(1px red 2px)",
            "url(example.svg#filter)",
        ] {
            #expect(filterOperations(bad, lengths: lengths, currentColor: current) == nil)
        }
    }

    @Test func spatialFiltersExpandGroupBoundsAndZeroBlurSkipsIsolation() throws {
        func groups(for filter: String) -> [(CGRect, GroupEffects)] {
            let result = LayoutEngine.render(
                HTMLParser.parse("<div></div>"),
                css: """
                    body { margin: 0; }
                    div { position: absolute; left: 40px; top: 40px; width: 20px; height: 20px;
                          background: red; filter: \(filter); }
                    """,
                viewport: CGSize(width: 120, height: 120)
            )
            return result.displayList.commands.compactMap { command in
                if case .group(let bounds, let effects, _) = command { return (bounds, effects) }
                return nil
            }
        }

        // blur(0px) is a no-op with zero group isolation overhead.
        #expect(groups(for: "blur(0px)").isEmpty)

        // blur(4px) expands 20x20 box at (40, 40) by ceil(3 * 4) = 12px on each side -> (28, 28, 44, 44).
        let blurred = try #require(groups(for: "blur(4px)").first)
        #expect(blurred.0 == CGRect(x: 28, y: 28, width: 44, height: 44))
        #expect(blurred.1.hasSpatialFilters)

        // drop-shadow(10px 6px 2px blue): shadow is (50, 46, 20, 20) expanded by 6px -> (44, 40, 32, 32).
        // Union with original (40, 40, 20, 20) -> (40, 40, 36, 32).
        let shadowed = try #require(groups(for: "drop-shadow(10px 6px 2px blue)").first)
        #expect(shadowed.0 == CGRect(x: 40, y: 40, width: 36, height: 32))
        #expect(shadowed.1.hasSpatialFilters)
    }

    @Test func roundedInsetClipPathResolvesRadiiAndOverlappingScaling() throws {
        func clipCommand(for clipPath: String, width: Int = 100, height: Int = 60) -> (CGRect, CornerRadii)? {
            let result = LayoutEngine.render(
                HTMLParser.parse("<div></div>"),
                css: """
                    body { margin: 0; }
                    div { width: \(width)px; height: \(height)px; background: red; clip-path: \(clipPath); }
                    """,
                viewport: CGSize(width: 200, height: 200)
            )
            return result.displayList.commands.compactMap { command in
                if case .clip(let rect, let radii) = command { return (rect, radii) }
                return nil
            }.first
        }

        // Inset (10, 10, 10, 10) on 100x60 -> 80x40 inset rect.
        // Elliptical radii 25% / 50% resolve against 80x40 -> x=20, y=20.
        let elliptical = try #require(clipCommand(for: "inset(10px round 25% / 50%)"))
        #expect(elliptical.0 == CGRect(x: 10, y: 10, width: 80, height: 40))
        #expect(elliptical.1 == CornerRadii(20))

        // Asymmetric 4-corner elliptical radii.
        let asymmetric = try #require(clipCommand(for: "inset(0 round 4px 8px 12px 16px / 2px 6px)"))
        #expect(asymmetric.0 == CGRect(x: 0, y: 0, width: 100, height: 60))
        #expect(
            asymmetric.1
                == CornerRadii(
                    topLeft: CGSize(width: 4, height: 2),
                    topRight: CGSize(width: 8, height: 6),
                    bottomRight: CGSize(width: 12, height: 2),
                    bottomLeft: CGSize(width: 16, height: 6)
                )
        )

        // CSS Backgrounds 3 §5.5 overlapping corner radius scaling:
        // On a 40x20 box, round 100px -> f = min(40/200, 20/200) = 0.1 -> radii scale to 10px.
        let scaled = try #require(clipCommand(for: "inset(0 round 100px)", width: 40, height: 20))
        #expect(scaled.0 == CGRect(x: 0, y: 0, width: 40, height: 20))
        #expect(scaled.1 == CornerRadii(10))
    }

    @Test func spatialFiltersFlattenPreserve3D() throws {
        func groupEffects(for filter: String) -> GroupEffects? {
            let result = LayoutEngine.render(
                HTMLParser.parse("<div></div>"),
                css: """
                    body { margin: 0; }
                    div { width: 40px; height: 40px; background: red;
                          transform-style: preserve-3d; filter: \(filter); }
                    """,
                viewport: CGSize(width: 100, height: 100)
            )
            return result.displayList.commands.compactMap { command in
                if case .group(_, let effects, _) = command { return effects }
                return nil
            }.first
        }

        // Control: filter: none keeps transform-style: preserve-3d active.
        let preserved = try #require(groupEffects(for: "none"))
        #expect(preserved.preserves3D == true)

        // CSS Transforms 2 §5: spatial and mixed filters flatten transform-style: preserve-3d.
        for filter in [
            "blur(4px)",
            "drop-shadow(2px 2px 4px black)",
            "brightness(120%) blur(2px)",
        ] {
            let flattened = try #require(groupEffects(for: filter))
            #expect(flattened.preserves3D == false)
        }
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
