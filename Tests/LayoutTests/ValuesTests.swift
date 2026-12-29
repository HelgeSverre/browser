import CSS
import CoreGraphics
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("CSS Values") struct ValuesTests {
    private let lengths = CSSLength(fontSize: 16, viewport: CGSize(width: 800, height: 600))

    @Test func resolvesUnitsAndPercentages() {
        #expect(lengths.resolve("2em", basis: 1) == 32)
        #expect(lengths.resolve("1e2px", basis: 1) == 100)
        #expect(lengths.resolve("25%", basis: 320) == 80)
        #expect(lengths.resolve("10vw", basis: 1) == 80)
        #expect(lengths.resolve("10svw", basis: 1) == 80)
        #expect(lengths.resolve("10lvw", basis: 1) == 80)
        #expect(lengths.resolve("10dvw", basis: 1) == 80)
        #expect(lengths.resolve("10vi", basis: 1) == 80)
        #expect(lengths.resolve("10svi", basis: 1) == 80)
        #expect(lengths.resolve("10lvi", basis: 1) == 80)
        #expect(lengths.resolve("10dvi", basis: 1) == 80)
        #expect(lengths.resolve("10vh", basis: 1) == 60)
        #expect(lengths.resolve("10svh", basis: 1) == 60)
        #expect(lengths.resolve("10lvh", basis: 1) == 60)
        #expect(lengths.resolve("10dvh", basis: 1) == 60)
        #expect(lengths.resolve("10vb", basis: 1) == 60)
        #expect(lengths.resolve("10svb", basis: 1) == 60)
        #expect(lengths.resolve("10lvb", basis: 1) == 60)
        #expect(lengths.resolve("10dvb", basis: 1) == 60)
        #expect(lengths.resolve("10svmin", basis: 1) == 60)
        #expect(lengths.resolve("10lvmin", basis: 1) == 60)
        #expect(lengths.resolve("10dvmin", basis: 1) == 60)
        #expect(lengths.resolve("10svmax", basis: 1) == 80)
        #expect(lengths.resolve("10lvmax", basis: 1) == 80)
        #expect(lengths.resolve("10dvmax", basis: 1) == 80)
        #expect(lengths.resolve("calc(50dvh + 10svw)", basis: 1) == 380)
        #expect(lengths.resolve("1in", basis: 1) == 96)
        #expect(lengths.resolve("12pt", basis: 1) == 16)
        #expect(lengths.resolve("-4e7PX", basis: 1) == -40_000_000)
        for value in ["+.5", "-2.5e1%", ".25EM", "1e-1vmin", "2ch"] {
            #expect(lengths.evaluate(value, basis: 320) == lengths.evaluate("calc(\(value))", basis: 320))
        }
    }

    @Test func resolvesMathFunctionsAndWhitespace() {
        #expect(lengths.resolve("calc(100% - 2 * 8px)", basis: 200) == 184)
        #expect(lengths.resolve("min(40px, 10vw, 100px)", basis: 1) == 40)
        #expect(lengths.resolve("max(2px, 5px)", basis: 1) == 5)
        #expect(lengths.resolve("clamp(10px, 50%, 80px)", basis: 120) == 60)
        let custom = CSSLength(fontSize: 20, viewport: .zero, rootFontSize: 12, zeroAdvance: 7)
        let expression = " CaLc(1e1% + 1Em + 2rEm + 3CH)\t"
        #expect(custom.resolve(expression, basis: 200) == 85)
        #expect(custom.resolve(expression, basis: 50) == 70)
        #expect(lengths.resolve("auto", basis: 1) == nil)
    }

    @Test func resolvesEnvironmentVariablesInsideLengthMath() {
        let safe = CSSLength(
            fontSize: 16,
            viewport: CGSize(width: 800, height: 600),
            environment: .init(safeAreaTop: 7, safeAreaRight: 11, safeAreaBottom: 13, safeAreaLeft: 17)
        )
        #expect(safe.resolve("env(safe-area-inset-bottom)", basis: 1) == 13)
        #expect(safe.resolve("max(10%, env(safe-area-inset-bottom))", basis: 100) == 13)
        #expect(safe.resolve("calc(env(safe-area-inset-left) + 3px)", basis: 1) == 20)
        #expect(safe.resolve("env(unknown, 9px)", basis: 1) == 9)
        #expect(safe.resolve("env(unknown, env(safe-area-inset-top))", basis: 1) == 7)
        #expect(safe.resolve("env(safe-area-inset-top 0, 19px)", basis: 1) == 19)
        #expect(safe.resolve("env(safe-area-inset-top 0)", basis: 1) == nil)
        #expect(safe.resolve("env(unknown)", basis: 1) == nil)
    }

    @Test func distinguishesNumberMathFromLengthMath() {
        #expect(lengths.evaluate("calc(5 / 4)", basis: 1) == .number(1.25))
        #expect(lengths.evaluate("calc(2 * .75)", basis: 1) == .number(1.5))
        #expect(lengths.evaluate("calc(1px / 2)", basis: 1) == .length(0.5))
        #expect(lengths.resolve("calc(5 / 4)", basis: 1) == nil)
        #expect(lengths.resolve("calc(0)", basis: 1) == 0)
        #expect(lengths.resolve("calc(4px + 2)", basis: 1) == nil)
    }

    @Test func parsesHexFunctionalAndNamedColors() {
        #expect(parseColor("#f008") == Color(1, 0, 0, Float(136) / 255))
        #expect(parseColor("#102030") == Color(Float(16) / 255, Float(32) / 255, Float(48) / 255, 1))
        #expect(parseColor("rgb(255 128 0 / 25%)") == Color(1, Float(128) / 255, 0, 0.25))
        #expect(parseColor("hsl(120deg 100% 25%)") == Color(0, 0.5, 0, 1))
        #expect(parseColor("darkslategray") == Color(Float(47) / 255, Float(79) / 255, Float(79) / 255, 1))
        #expect(parseColor("DarkSlateGrey") == parseColor("darkslategray"))
        #expect(parseColor("rebeccapurple") == Color(0.4, 0.2, 0.6, 1))
        #expect(parseColor("currentColor") == nil)
    }

    @Test func mixesSRGBWithPremultipliedAlpha() {
        for pair in ["red, blue", "red 80%, 80% blue", "red, blue 50%", "red calc(25% * 2), blue"] {
            #expect(parseColor("color-mix(in srgb, \(pair))") == Color(0.5, 0, 0.5, 1))
        }
        #expect(parseColor("color-mix(IN sRGB, #f00 25%, transparent)") == Color(1, 0, 0, 0.25))
        #expect(parseColor("color-mix(in srgb, #fff 25%)") == Color(1, 1, 1, 0.25))
        #expect(parseColor("color-mix(in srgb, red 0%, blue 0%)") == Color(0.5, 0, 0.5, 0))
        #expect(parseColor("color-mix(in srgb, #fff0, transparent)") == .zero)
        #expect(parseColor("color-mix(in srgb, red, lime 50%, blue)") == Color(0.25, 0.5, 0.25, 1))
        let nested = "color-mix(in srgb, rgb(255,0,0), transparent)"
        // 20% of half-opaque red and 40% of blue contribute 10% and 40% alpha.
        let mixed = parseColor("color-mix(in srgb, \(nested) 20%, blue 40%)")
        #expect(color(mixed, is: Color(0.2, 0, 0.8, 0.5)))
    }

    @Test func mixesOKLabAndLinearSRGB() {
        #expect(
            color(
                parseColor("color-mix(in srgb-linear, white, black)"),
                is: Color(0.7354, 0.7354, 0.7354, 1),
                accuracy: 0.0005
            )
        )
        #expect(
            color(
                parseColor("color-mix(in oklab, white, black)"),
                is: parseColor("oklab(0.5 0 0)") ?? .zero,
                accuracy: 0.0005
            )
        )
        #expect(
            color(
                parseColor("color-mix(in oklab, #336699 40%, transparent)"),
                is: Color(0.2, 0.4, 0.6, 0.4),
                accuracy: 0.0005
            )
        )
        #expect(
            color(
                parseColor("color-mix(in oklab, #336699 100%, white)"),
                is: Color(0.2, 0.4, 0.6, 1),
                accuracy: 0.0005
            )
        )
        #expect(
            color(
                parseColor("color-mix(in oklab, red 50%, blue)"),
                is: parseColor("oklab(0.539985 0.096203 -0.092841)") ?? .zero,
                accuracy: 0.001
            )
        )
    }

    @Test func mixesAllColor4SpacesAndHueMethods() {
        let allSpaces = [
            "srgb", "srgb-linear", "display-p3", "a98-rgb", "prophoto-rgb", "rec2020",
            "xyz", "xyz-d50", "xyz-d65", "lab", "oklab", "hsl", "hwb", "lch", "oklch",
        ]
        let sample = Color(0.2, 0.4, 0.8, 0.75)
        for space in allSpaces {
            let mixed = parseColor(
                "color-mix(in \(space), rgba(51, 102, 204, 0.75), rgba(51, 102, 204, 0.75))"
            )
            #expect(color(mixed, is: sample, accuracy: 0.002), "\(space)")
        }

        // `xyz` aliases `xyz-d65`.
        let xyzMix = parseColor("color-mix(in xyz, red, blue)")
        let xyzD65Mix = parseColor("color-mix(in xyz-d65, red, blue)")
        #expect(color(xyzMix, is: xyzD65Mix ?? .zero, accuracy: 0.0001))

        // Omitted `in <colorspace>` defaults to `in oklab` (CSS Color 5).
        #expect(parseColor("color-mix(red)") == Color(1, 0, 0, 1))
        let omitted = parseColor("color-mix(red, blue)")
        let explicitOKLab = parseColor("color-mix(in oklab, red, blue)")
        #expect(color(omitted, is: explicitOKLab ?? .zero, accuracy: 0.0001))

        // Polar hue interpolation directions in HSL: red (0°) to blue (240°).
        #expect(color(parseColor("color-mix(in hsl, red, blue)"), is: Color(1, 0, 1, 1), accuracy: 0.001))
        #expect(
            color(
                parseColor("color-mix(in hsl shorter hue, red, blue)"),
                is: Color(1, 0, 1, 1),
                accuracy: 0.001
            )
        )
        #expect(
            color(
                parseColor("color-mix(in hsl longer hue, red, blue)"),
                is: Color(0, 1, 0, 1),
                accuracy: 0.001
            )
        )
        #expect(
            color(
                parseColor("color-mix(in hsl increasing hue, red, blue)"),
                is: Color(0, 1, 0, 1),
                accuracy: 0.001
            )
        )
        #expect(
            color(
                parseColor("color-mix(in hsl decreasing hue, red, blue)"),
                is: Color(1, 0, 1, 1),
                accuracy: 0.001
            )
        )
        // `longer hue` on identical hue travels 180° around the wheel.
        #expect(
            color(
                parseColor("color-mix(in hsl longer hue, red, red)"),
                is: Color(0, 1, 1, 1),
                accuracy: 0.001
            )
        )

        // Powerless / achromatic hue carries forward the chromatic color's hue.
        #expect(
            color(
                parseColor("color-mix(in hsl, red, white)"),
                is: parseColor("hsl(0 50% 75%)") ?? .zero,
                accuracy: 0.002
            )
        )
        #expect(
            color(
                parseColor("color-mix(in hsl, red 50%, transparent)"),
                is: Color(1, 0, 0, 0.5),
                accuracy: 0.001
            )
        )
        #expect(
            color(
                parseColor("color-mix(in hwb, red, white)"),
                is: parseColor("hwb(0 50% 0%)") ?? .zero,
                accuracy: 0.002
            )
        )

        // Polar `oklch` distinguishes `shorter` vs `longer` hue.
        let oklchShort = parseColor("color-mix(in oklch shorter hue, red, blue)")
        let oklchLong = parseColor("color-mix(in oklch longer hue, red, blue)")
        #expect(oklchShort != nil && oklchLong != nil)
        #expect(oklchLong!.y > oklchShort!.y)

        // `lab` and `lch` produce valid colors and match `in lab` / `in lch`.
        let labMix = parseColor("color-mix(in lab, white, black)")
        #expect(color(labMix, is: Color(0.4663, 0.4663, 0.4663, 1), accuracy: 0.005))
        #expect(parseColor("color-mix(in lch, red, blue)") != nil)
    }

    @Test func rejectsInvalidAndExcessiveExpressions() {
        for value in [
            "in srgb, red -1%, blue", "in srgb, red, blue 101%", "in srgb, red 2, blue",
            "in srgb, red 50% 30%, blue", "in srgb, red, blue,", "in srgb, red, unknown 0%",
            "in unknown-space, red, blue", "in srgb shorter hue, red, blue",
            "in oklab longer hue, red, blue", "in oklch shorter, red, blue",
            "in oklch sideways hue, red, blue", "in, red, blue", "", "50%",
        ] {
            #expect(parseColor("color-mix(\(value))") == nil, "\(value)")
        }
        let spaces = String(repeating: " ", count: 66_000)
        #expect(parseColor(spaces + "red") == Color(1, 0, 0, 1))
        #expect(lengths.resolve(String(repeating: "0", count: 65_535) + "px", basis: 20) == 0)
        let nested = String(repeating: "calc(", count: 60) + "3px" + String(repeating: ")", count: 60)
        #expect(lengths.resolve(nested, basis: 20) == 3)
        let deep = String(repeating: "color-mix(in srgb, red,", count: 24)
        #expect(parseColor(deep + "red" + String(repeating: ")", count: 24)) == Color(1, 0, 0, 1))
        for value in [
            "1e999px", "1e308in", "2empx", "min(2px,", "max(3px,)", "calc(1px / 1px)",
            "calc(1px)é", "calc(２px)", "calc(2e+px)", "calc(3px 2px)",
            String(repeating: "-", count: 4000) + "1px",
        ] {
            #expect(lengths.resolve(value, basis: 20) == nil)
        }
        #expect(lengths.resolve("clamp(80px,30px,10px)", basis: 0) == 80)
    }

    @Test func resolvesFontMetricUnitsAndRootFallbacks() {
        let custom = CSSLength(
            fontSize: 20,
            viewport: CGSize(width: 400, height: 300),
            rootFontSize: 16,
            zeroAdvance: 11,
            capHeight: 15,
            xHeight: 9,
            icAdvance: 18,
            lineHeight: 28,
            rootZeroAdvance: 8,
            rootCapHeight: 12,
            rootXHeight: 7,
            rootIcAdvance: 15,
            rootLineHeight: 22
        )
        #expect(custom.resolve("2ex", basis: 0) == 18)
        #expect(custom.resolve("2rex", basis: 0) == 14)
        #expect(custom.resolve("2cap", basis: 0) == 30)
        #expect(custom.resolve("2rcap", basis: 0) == 24)
        #expect(custom.resolve("2ch", basis: 0) == 22)
        #expect(custom.resolve("2rch", basis: 0) == 16)
        #expect(custom.resolve("2ic", basis: 0) == 36)
        #expect(custom.resolve("2ric", basis: 0) == 30)
        #expect(custom.resolve("2lh", basis: 0) == 56)
        #expect(custom.resolve("2rlh", basis: 0) == 44)

        let fallback = CSSLength(fontSize: 20, viewport: CGSize(width: 400, height: 300), rootFontSize: 16)
        #expect(fallback.resolve("1ic", basis: 0) == 20)
        #expect(fallback.resolve("1ric", basis: 0) == 16)
        #expect(fallback.resolve("1rlh", basis: 0) == 19.2)
    }

    @Test func clampsColors() {
        #expect(parseColor("rgb(300 -2 10)") == Color(1, 0, Float(10) / 255, 1))
        #expect(parseColor("color(srgb 100% 0 0 / .5)") == Color(1, 0, 0, 0.5))
    }

    @Test func convertsOklabAndOklchToSRGB() throws {
        #expect(color(parseColor("oklab(0 0 0)"), is: Color(0, 0, 0, 1)))
        #expect(color(parseColor("oklab(100% 0 0 / 25%)"), is: Color(1, 1, 1, 0.25)))
        #expect(color(parseColor("oklab(.62795536 .22486306 .1258463)"), is: Color(1, 0, 0, 1)))
        #expect(color(parseColor("oklch(62.795536% 0.2576833 29.2339deg)"), is: Color(1, 0, 0, 1)))
        #expect(parseColor("oklch(.7 .08 90)") == parseColor("oklch(.7 .08 0.25turn)"))
        for value in ["oklab(.7 .5 0)", "oklch(.7 1e200 75deg)"] {
            let clipped = try #require(parseColor(value))
            #expect([clipped.x, clipped.y, clipped.z].allSatisfy { (0...1).contains($0) })
        }
    }

    @Test func normalizesOklabComponentRanges() {
        #expect(parseColor("oklab(120% 0 0)") == parseColor("oklab(100% 0 0)"))
        #expect(parseColor("oklch(50% -1 10deg)") == parseColor("oklch(50% 0 10deg)"))
        #expect(
            parseColor("oklab(50% none none / none)") == parseColor("oklab(50% 0 0 / 0)")
        )
    }

    @Test func rejectsMalformedOklabAndOklchComponents() {
        for source in [
            "oklab(.5 0x1 0)", "oklab(.5 0 0 / 0x1)", "oklab(.5 0)", "oklab(50% 0 0 / .5 .4)",
            "oklab(nan 0 0)",
            "oklch(50% .2 1px)", "oklch(50% .2)", "oklch(50% .2 infinity)",
        ] {
            #expect(parseColor(source) == nil)
        }
    }

    @Test("CSS Color 4 lab(), lch(), and all nine color() spaces convert, validate, and reject bad inputs")
    func convertsLabLchAndPredefinedColorSpaces() throws {
        // lab() and lch() against CSS Color 4 reference values.
        #expect(color(parseColor("lab(0 0 0)"), is: Color(0, 0, 0, 1)))
        #expect(color(parseColor("lab(100% 0 0 / 25%)"), is: Color(1, 1, 1, 0.25)))
        #expect(color(parseColor("lab(54.2917 80.8125 69.8851)"), is: Color(1, 0, 0, 1), accuracy: 0.003))
        #expect(
            color(parseColor("lch(54.2917 106.839 40.8526deg)"), is: Color(1, 0, 0, 1), accuracy: 0.003)
        )
        #expect(parseColor("lch(60% 40 90)") == parseColor("lch(60% 40 0.25turn)"))
        #expect(parseColor("lab(120% 0 0)") == parseColor("lab(100% 0 0)"))
        #expect(parseColor("lch(50% -10 20deg)") == parseColor("lch(50% 0 20deg)"))
        #expect(parseColor("lab(50% none none / none)") == parseColor("lab(50% 0 0 / 0)"))
        #expect(parseColor("lab(50% 100% -100%)") != nil)
        #expect(parseColor("lch(50% 50% 180deg)") != nil)

        // All 9 color() spaces converting sRGB red/white/mid-gray references.
        #expect(color(parseColor("color(srgb 1 0 0)"), is: Color(1, 0, 0, 1)))
        #expect(
            color(
                parseColor("color(srgb-linear 0.21404114 0.21404114 0.21404114)"),
                is: Color(0.5, 0.5, 0.5, 1),
                accuracy: 0.001
            )
        )
        #expect(
            color(
                parseColor("color(display-p3 0.917488 0.200287 0.138561)"),
                is: Color(1, 0, 0, 1),
                accuracy: 0.002
            )
        )
        #expect(
            color(parseColor("color(a98-rgb 0.858594 0 0)"), is: Color(1, 0, 0, 1), accuracy: 0.002)
        )
        #expect(
            color(
                parseColor("color(prophoto-rgb 0.702241 0.275743 0.103563)"),
                is: Color(1, 0, 0, 1),
                accuracy: 0.003
            )
        )
        #expect(
            color(
                parseColor("color(rec2020 0.791977 0.230976 0.073761)"),
                is: Color(1, 0, 0, 1),
                accuracy: 0.003
            )
        )
        #expect(color(parseColor("color(xyz 0.950456 1 1.089058)"), is: Color(1, 1, 1, 1), accuracy: 0.002))
        #expect(
            color(
                parseColor("color(xyz-d65 0.412391 0.212639 0.019331)"),
                is: Color(1, 0, 0, 1),
                accuracy: 0.002
            )
        )
        #expect(
            color(
                parseColor("color(xyz-d50 0.436066 0.222493 0.013924)"),
                is: Color(1, 0, 0, 1),
                accuracy: 0.002
            )
        )
        #expect(parseColor("color(display-p3 1 none 0 / none)") == parseColor("color(display-p3 1 0 0 / 0)"))

        // CSS.supports & invalid rejection.
        for valid in [
            "lab(50% 40 -20)", "lch(50% 40 120deg / 50%)", "color(display-p3 1 0.5 0)",
            "color(xyz-d50 0.5 0.5 0.5)",
        ] {
            #expect(StyleSheet.supports("color: \(valid)"))
        }
        for invalid in [
            "lab(50% 10)", "lab(50%, 10, 20)", "lab(50% 10 20 / 0.5 0.2)", "lab(nan 0 0)",
            "lch(50% 10 20px)", "lch(50% 10)", "color(unknown 1 0 0)", "color(srgb 1 0)",
            "color(srgb, 1, 0, 0)",
        ] {
            #expect(parseColor(invalid) == nil)
            #expect(!StyleSheet.supports("color: \(invalid)"))
        }
    }

    private func color(_ actual: Color?, is expected: Color, accuracy: Float = 0.0001) -> Bool {
        guard let actual else { return false }
        return zip(
            [actual.x, actual.y, actual.z, actual.w],
            [expected.x, expected.y, expected.z, expected.w]
        )
        .allSatisfy { abs($0 - $1) <= accuracy }
    }

    @Test func backgroundAndMaskPositionLonghandsDrivePaintGeometry() throws {
        let context = CGContext(
            data: nil,
            width: 10,
            height: 10,
            bitsPerComponent: 8,
            bytesPerRow: 40,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        let image = try #require(context?.makeImage())
        let document = HTMLParser.parse("<!doctype html><div id='bg'></div><div id='mk'></div>")
        let layout = LayoutEngine(
            document,
            css: """
                body { margin: 0 }
                #bg {
                  width: 100px; height: 80px;
                  background-image: url(a.png), url(b.png);
                  background-repeat: no-repeat;
                  background-size: 20px 10px;
                  background-position: left top, center;
                  background-position-x: 7px, right 10px;
                  background-position-y: 12px;
                }
                #mk {
                  width: 100px; height: 80px;
                  background-color: red;
                  mask-image: url(m.png);
                  mask-repeat: no-repeat;
                  mask-size: 20px 10px;
                  -webkit-mask-position-x: 15px;
                  -webkit-mask-position-y: bottom 5px;
                }
                """,
            viewport: CGSize(width: 200, height: 200),
            images: ["a.png": image, "b.png": image, "m.png": image],
            fonts: [:]
        )
        let commands = layout.paint(scroll: 0).displayList.commands
        // Paint order draws later layers before earlier layers.
        // Remaining space is (80, 70):
        // - layer 1 (b.png): right 10px => x = 80 - 10 = 70, y = 12
        // - layer 0 (a.png): x = 7, y = 12
        let bgBounds = commands.compactMap { command -> CGRect? in
            if case .image(_, let rect, _) = command { return rect }
            return nil
        }
        #expect(
            bgBounds == [
                CGRect(x: 70, y: 12, width: 20, height: 10),
                CGRect(x: 7, y: 12, width: 20, height: 10),
            ]
        )
        // Mask group sits below #bg at y = 80, remaining space is (80, 70):
        // - x = 15, y = 80 + (70 - 5) = 145
        let maskBounds = commands.compactMap { command -> CGRect? in
            guard case .group(_, let effects, _) = command, let mask = effects.mask else { return nil }
            return mask.commands.compactMap { inner -> CGRect? in
                if case .image(_, let rect, _) = inner { return rect }
                return nil
            }.first
        }.first
        #expect(maskBounds == CGRect(x: 15, y: 145, width: 20, height: 10))
    }

    /// A solid picture whose pixels EXIF orientation would turn from `raw` into `shown` dimensions.
    private func orientedPicture(shown: CGSize, raw: CGSize) throws -> DecodedImage {
        func solid(_ size: CGSize) throws -> CGImage {
            let context = try #require(
                CGContext(
                    data: nil,
                    width: Int(size.width),
                    height: Int(size.height),
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            )
            context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(origin: .zero, size: size))
            return try #require(context.makeImage())
        }
        var picture = DecodedImage(try solid(shown))
        picture.unoriented = (bitmap: try solid(raw), naturalSize: raw, cropSource: nil)
        return picture
    }

    private func paintedCommands(_ css: String, body: String, images: [String: DecodedImage]) -> [DrawCommand]
    {
        LayoutEngine(
            HTMLParser.parse("<!DOCTYPE html><body>\(body)</body>"),
            sheet: LayoutEngine.styleSheet(css: css, scriptingEnabled: false, viewportWidth: 200),
            viewport: CGSize(width: 200, height: 200),
            images: images,
            fontSources: [],
            scale: 1,
            scrollbarStyle: .overlay
        ).paint(scroll: 0).displayList.commands
    }

    private func samplingName(_ sampling: BitmapSampling) -> String {
        switch sampling {
        case .auto: "auto"
        case .pixelated: "pixelated"
        case .crispEdges: "crisp-edges"
        default: "other"
        }
    }

    /// CSS Images 3 `image-orientation` and `image-rendering` apply to `mask-image`.
    @Test(
        "mask-image samples and orients its picture like other images",
        arguments: [
            ("", CGSize(width: 20, height: 10), "auto", "no-repeat"),
            ("image-orientation: none;", CGSize(width: 10, height: 20), "auto", "no-repeat"),
            ("image-rendering: pixelated;", CGSize(width: 20, height: 10), "pixelated", "no-repeat"),
            ("image-rendering: crisp-edges;", CGSize(width: 20, height: 10), "crisp-edges", "repeat"),
            (
                "image-rendering: pixelated; image-orientation: none;", CGSize(width: 10, height: 20),
                "pixelated", "repeat"
            ),
        ]
    )
    func maskImageOrientationAndSampling(
        css: String,
        size: CGSize,
        sampling: String,
        repeats: String
    ) throws {
        let picture = try orientedPicture(
            shown: CGSize(width: 20, height: 10),
            raw: CGSize(width: 10, height: 20)
        )
        let commands = paintedCommands(
            """
            body { margin: 0 }
            #box {
              width: 100px; height: 80px; background: red;
              mask-image: url(m.png); mask-repeat: \(repeats); \(css)
            }
            """,
            body: "<div id='box'></div>",
            images: ["m.png": picture]
        )
        let mask = try #require(
            commands.lazy.compactMap { command -> GroupMask? in
                guard case .group(_, let effects, _) = command else { return nil }
                return effects.mask
            }.first
        )
        let drawn = mask.commands.compactMap { command -> (CGImage, BitmapSampling)? in
            switch command {
            case .image(let image, _, let used), .tile(let image, _, _, let used): (image, used)
            default: nil
            }
        }
        let layer = try #require(drawn.first)
        #expect(CGSize(width: layer.0.width, height: layer.0.height) == size)
        #expect(samplingName(layer.1) == sampling)
    }
}
