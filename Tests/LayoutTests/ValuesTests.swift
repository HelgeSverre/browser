import CSS
import CoreGraphics
import Graphics
import Testing

@testable import Layout

@Suite("CSS Values") struct ValuesTests {
    private let lengths = CSSLength(fontSize: 16, viewport: CGSize(width: 800, height: 600))

    @Test func resolvesUnitsAndPercentages() {
        #expect(lengths.resolve("2em", basis: 1) == 32)
        #expect(lengths.resolve("1e2px", basis: 1) == 100)
        #expect(lengths.resolve("25%", basis: 320) == 80)
        #expect(lengths.resolve("10vw", basis: 1) == 80)
        #expect(lengths.resolve("1in", basis: 1) == 96)
        #expect(lengths.resolve("12pt", basis: 1) == 16)
        #expect(lengths.resolve("-4e7PX", basis: 1) == -33_554_431)
        for value in ["+.5", "-2.5e1%", ".25EM", "1e-1vmin", "2ch"] {
            #expect(lengths.evaluate(value, basis: 320) == lengths.evaluate("calc(\(value))", basis: 320))
        }
    }

    @Test func resolvesMathFunctionsAndWhitespace() {
        #expect(lengths.resolve("calc(100% - 2 * 8px)", basis: 200) == 184)
        #expect(lengths.resolve("min(40px, 10vw, 100px)", basis: 1) == 40)
        #expect(lengths.resolve("max(2px, 5px)", basis: 1) == 5)
        #expect(lengths.resolve("clamp(10px, 50%, 80px)", basis: 120) == 60)
        #expect(lengths.resolve("auto", basis: 1) == nil)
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

    @Test func rejectsInvalidAndExcessiveExpressions() {
        for value in [
            "1e999px", "1e308in", "2empx", "min(2px,", "max(3px,)", "calc(1px / 0)",
            String(repeating: "-", count: 4000) + "1px", String(repeating: "0", count: 65_535) + "px",
        ] {
            #expect(lengths.resolve(value, basis: 20) == nil)
        }
        #expect(lengths.resolve("clamp(80px,30px,10px)", basis: 0) == 80)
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

    private func color(_ actual: Color?, is expected: Color, accuracy: Float = 0.0001) -> Bool {
        guard let actual else { return false }
        return zip(
            [actual.x, actual.y, actual.z, actual.w],
            [expected.x, expected.y, expected.z, expected.w]
        )
        .allSatisfy { abs($0 - $1) <= accuracy }
    }
}
