import Testing
import simd

@testable import CSS

@Suite("CSS Color 4/5 missing and analogous channel propagation")
struct ColorMixMissingChannelsTests {
    private func expectClose(
        _ lhs: SIMD4<Float>,
        _ rhs: SIMD4<Float>,
        tolerance: Float = 0.01,
        _ comment: String = ""
    ) {
        #expect(abs(lhs.x - rhs.x) <= tolerance, "\(comment): r \(lhs.x) vs \(rhs.x)")
        #expect(abs(lhs.y - rhs.y) <= tolerance, "\(comment): g \(lhs.y) vs \(rhs.y)")
        #expect(abs(lhs.z - rhs.z) <= tolerance, "\(comment): b \(lhs.z) vs \(rhs.z)")
        #expect(abs(lhs.w - rhs.w) <= tolerance, "\(comment): a \(lhs.w) vs \(rhs.w)")
    }

    @Test("Same-space missing channels carry forward in rectangular and polar color-mix()")
    func sameSpaceCarryForward() throws {
        // Missing red carries forward from blue (0) rather than zeroing or blending with 0.
        let srgbMix = try #require(parseColor("color-mix(in srgb, rgb(none 128 0), rgb(200 128 100))"))
        expectClose(srgbMix, SIMD4(200.0 / 255.0, 128.0 / 255.0, 50.0 / 255.0, 1), "srgb missing red")

        // Missing alpha carries forward from the non-missing color.
        let alphaMix = try #require(
            parseColor("color-mix(in srgb, color(srgb 1 0 0 / none), color(srgb 0 0 1 / 0.6))")
        )
        expectClose(alphaMix, SIMD4(0.5, 0, 0.5, 0.6), "missing alpha")

        // Polar hue carry-forward in hsl and oklch.
        let hslMix = try #require(parseColor("color-mix(in hsl, hsl(none 100% 50%), hsl(120 100% 50%))"))
        expectClose(hslMix, SIMD4(0, 1, 0, 1), "hsl missing hue carries green")

        let oklchMix = try #require(
            parseColor("color-mix(in oklch, oklch(0.7 0.15 none), oklch(0.7 0.15 240))")
        )
        let oklchRef = try #require(parseColor("oklch(0.7 0.15 240)"))
        expectClose(oklchMix, oklchRef, "oklch missing hue carries 240deg")
    }

    @Test("Cross-space analogous missing components propagate in color-mix() and nested mixes")
    func analogousCrossSpacePropagation() throws {
        // HSL lightness (ch 2) is analogous to OKLab lightness (ch 0).
        let hslToOklab = try #require(
            parseColor("color-mix(in oklab, hsl(120 100% none), oklab(0.8 0 0))")
        )
        let expectedOklab = try #require(
            ColorParser.standalone.parsedColor("hsl(120 100% 0%)").map {
                let first = $0.converted(to: .oklab)
                let second = ColorParser.standalone.parsedColor("oklab(0.8 0 0)")!
                return ColorMixSpace.oklab.mixParsed([
                    (
                        ParsedColor(
                            space: .oklab,
                            components: SIMD3(0.8, first.components.y, first.components.z),
                            alpha: 1
                        ), 50
                    ),
                    (second, 50),
                ]).toEncodedSRGB()
            }
        )
        expectClose(hslToOklab, expectedOklab, tolerance: 0.02, "hsl none L -> oklab L")

        // Display-P3 missing red (ch 0) is analogous to sRGB red (ch 0).
        let p3ToSRGB = try #require(
            parseColor("color-mix(in srgb, color(display-p3 none 0.5 0), color(srgb 0.8 0.5 0))")
        )
        #expect(abs(p3ToSRGB.x - 0.8) < 0.005, "display-p3 none r -> srgb r got \(p3ToSRGB.x)")

        // Lab missing a/b (ch 1/2) map to OKLab a/b (ch 1/2).
        // L_lab=50 converts to L_oklab≈0.579, averaging with 0.5 -> ~0.539 while a/b carry forward verbatim.
        let labToOklab = try #require(
            parseColor("color-mix(in oklab, lab(50 none none), oklab(0.5 0.1 -0.1))")
        )
        let labL50 = ColorParser.standalone.parsedColor("lab(50 0 0)")!.converted(to: .oklab).components.x
        let expectedLabToOklab = ParsedColor(
            space: .oklab,
            components: SIMD3((labL50 + 0.5) / 2, 0.1, -0.1),
            alpha: 1
        ).toEncodedSRGB()
        expectClose(labToOklab, expectedLabToOklab, tolerance: 0.005, "lab none a/b -> oklab a/b")

        // Both-missing hue nested in an outer polar mix carries forward outer hue.
        // Converting hsl(none 100% 50%) treats missing hue as 0 (red) for L/C while carrying forward 240 for H.
        let nestedHue = try #require(
            parseColor(
                "color-mix(in oklch, color-mix(in hsl, hsl(none 100% 50%), hsl(none 100% 50%)), oklch(0.6 0.15 240))"
            )
        )
        let redInOklch = ColorParser.standalone.parsedColor("hsl(0 100% 50%)")!.converted(to: .oklch)
        let expectedNestedHue = ParsedColor(
            space: .oklch,
            components: SIMD3((redInOklch.components.x + 0.6) / 2, (redInOklch.components.y + 0.15) / 2, 240),
            alpha: 1
        ).toEncodedSRGB()
        expectClose(nestedHue, expectedNestedHue, tolerance: 0.005, "nested both-missing hue")

        // Both-missing alpha nested in an outer mix preserves unpremultiplied channels and carries outer alpha.
        let nestedAlpha = try #require(
            parseColor(
                "color-mix(in srgb, color-mix(in srgb, color(srgb 1 0 0 / none), color(srgb 1 0 0 / none)), color(srgb 0 0 1 / 0.8))"
            )
        )
        expectClose(nestedAlpha, SIMD4(0.5, 0, 0.5, 0.8), "nested both-missing alpha")

        // Non-analogous channels (HWB whiteness/blackness into OKLab) do NOT drop or overwrite OKLab channels.
        let hwbToOklab = try #require(
            parseColor("color-mix(in oklab, hwb(120 none none), oklab(0.5 0.2 0.2))")
        )
        let hwbRef = try #require(
            parseColor("color-mix(in oklab, hwb(120 0% 0%), oklab(0.5 0.2 0.2))")
        )
        expectClose(hwbToOklab, hwbRef, tolerance: 0.01, "hwb w/b non-analogous in oklab")

        // CSS Color 4 §12.2 pairs X with R, Y with G, and Z with B.
        let xyzToSRGB = try #require(
            parseColor("color-mix(in srgb, color(xyz-d65 none 0.5 0.5), color(srgb 0.9 0 0))")
        )
        #expect(abs(xyzToSRGB.x - 0.9) < 0.005)

        // With no individual analogs, the three missing channels form one set.
        let carried = try #require(parseColor("color-mix(in oklab, rgb(none none none), oklab(0.6 0.1 0))"))
        let reference = try #require(parseColor("oklab(0.6 0.1 0)"))
        expectClose(carried, reference, tolerance: 0.005, "missing RGB triplet")

        // Lab and LCH share lightness. Only a fully missing opponent pair carries both C and H.
        let polar = try #require(parseColor("color-mix(in lch, lab(50 none none), lch(50 30 90))"))
        let polarReference = try #require(parseColor("lch(50 30 90)"))
        expectClose(polar, polarReference, tolerance: 0.005, "missing Lab pair")
    }

    @Test("Wide-gamut native-space mixing and light-dark() avoid premature sRGB clamping")
    func wideGamutNativeMixing() throws {
        // An out-of-sRGB Display P3 color (r=1.2, g=-0.2) mixed with (0, 0.6) in display-p3
        // yields (0.6, 0.2, 0) in Display P3, whereas premature sRGB clamping would alter both channels.
        let mixed = try #require(
            parseColor("color-mix(in display-p3, color(display-p3 1.2 -0.2 0), color(display-p3 0 0.6 0))")
        )
        let expected = try #require(parseColor("color(display-p3 0.6 0.2 0)"))
        expectClose(mixed, expected, tolerance: 0.005, "unclamped display-p3 mix")

        // Same color nested through an inner color-mix() and light-dark().
        let nested = try #require(
            parseColor(
                "color-mix(in display-p3, color-mix(in display-p3, color(display-p3 1.2 0 0), color(display-p3 1.2 0 0)), color(display-p3 0 0 0))"
            )
        )
        let nestedExpected = try #require(parseColor("color(display-p3 0.6 0 0)"))
        expectClose(nested, nestedExpected, tolerance: 0.005, "nested wide-gamut mix")

        let lightDarkParser = ColorParser(currentColor: SIMD4(0, 0, 0, 1), isDark: false)
        let lightDarkMixed = try #require(
            lightDarkParser.color(
                "color-mix(in display-p3, light-dark(color(display-p3 1.2 0 0), black), color(display-p3 0 0 0))"
            )
        )
        expectClose(lightDarkMixed, nestedExpected, tolerance: 0.005, "light-dark preserves wide gamut")
    }

    @Test("Multi-color CSS Color 5 color-mix() carries forward missing channels across all items")
    func multiColorMix() throws {
        // 3-color mix where middle color has missing red: red carries forward as average of 0.2 and 0.8 (0.5).
        let mixed = try #require(
            parseColor(
                "color-mix(in srgb, color(srgb 0.2 0 0) 25%, color(srgb none 1 0) 50%, color(srgb 0.8 0 0) 25%)"
            )
        )
        expectClose(mixed, SIMD4(0.5, 0.5, 0, 1), tolerance: 0.005, "3-color missing red")
    }

    @Test(
        "parseColorStop preserves source-space tags and interpolateGradientStop carries forward across all spaces"
    )
    func gradientInterpolationAllSpaces() throws {
        // Backwards-compatible RGB mask without upper-nibble tag.
        let rgbStop = try #require(
            parseColorStop("color(from #336699 srgb r none b / none)", currentColor: .zero)
        )
        #expect(rgbStop.missing == 0b1010)

        // Non-RGB spaces encode a non-zero upper-nibble space tag.
        let hslStop = try #require(parseColorStop("hsl(none 100% none / 1)", currentColor: .zero))
        #expect((hslStop.missing >> 4) != 0)
        #expect((hslStop.missing & 0b1111) == 0b0101)

        // Alpha-only missing retains tag 0 for backwards compatibility.
        let alphaOnly = try #require(parseColorStop("oklch(0.5 0.1 120 / none)", currentColor: .zero))
        #expect(alphaOnly.missing == 0b1000)

        let red = SIMD4<Float>(1, 0, 0, 1)
        let blue = SIMD4<Float>(0, 0, 1, 1)
        let allSpaces: [ColorMixSpace] = [
            .srgb, .srgbLinear, .displayP3, .a98RGB, .prophotoRGB, .rec2020,
            .xyzD50, .xyzD65, .lab, .oklab,
            .hsl(.shorter), .hwb(.shorter), .lch(.shorter), .oklch(.shorter),
        ]
        for space in allSpaces {
            // Missing alpha on first stop carries forward alpha from second stop (0.5).
            let midAlpha = space.interpolateGradientStop(
                SIMD4(red.x, red.y, red.z, 0),
                missingFirst: 0b1000,
                SIMD4(blue.x, blue.y, blue.z, 0.5),
                missingSecond: 0,
                t: 0.5
            )
            #expect(midAlpha.x.isFinite && midAlpha.y.isFinite && midAlpha.z.isFinite, "\(space)")
            #expect(abs(midAlpha.w - 0.5) < 0.01, "\(space) alpha carry-forward")

            // Missing hue from hsl(none ...) carries forward hue in polar spaces without NaN.
            let hslNone = try #require(parseColorStop("hsl(none 100% 50%)", currentColor: .zero))
            let mid = space.interpolateGradientStop(
                hslNone.color,
                missingFirst: hslNone.missing,
                blue,
                missingSecond: 0,
                t: 0.5
            )
            #expect(mid.x.isFinite && mid.y.isFinite && mid.z.isFinite && mid.w.isFinite, "\(space) hsl none")
        }

        // Verify explicit analogous carry-forward in oklch gradient interpolation from hsl(none ...).
        let hslMissingHue = try #require(parseColorStop("hsl(none 100% 50%)", currentColor: .zero))
        let blueStop = try #require(parseColorStop("blue", currentColor: .zero))
        let oklchMid = ColorMixSpace.oklch(.shorter).interpolateGradientStop(
            hslMissingHue.color,
            missingFirst: hslMissingHue.missing,
            blueStop.color,
            missingSecond: blueStop.missing,
            t: 0.5
        )
        // Hue must carry forward blue's OKLCH hue (~264 deg), so blue dominates red.
        #expect(oklchMid.z > oklchMid.x, "expected blue hue carry-forward, got \(oklchMid)")
    }
}
