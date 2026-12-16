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
    }

    @Test func resolvesMathFunctionsAndWhitespace() {
        #expect(lengths.resolve("calc(100% - 2 * 8px)", basis: 200) == 184)
        #expect(lengths.resolve("min(40px, 10vw, 100px)", basis: 1) == 40)
        #expect(lengths.resolve("max(2px, 5px)", basis: 1) == 5)
        #expect(lengths.resolve("clamp(10px, 50%, 80px)", basis: 120) == 60)
        #expect(lengths.resolve("auto", basis: 1) == nil)
    }

    @Test func distinguishesNumberMathFromLengthMath() {
        #expect(lengths.number("calc(5 / 4)") == 1.25)
        #expect(lengths.number("calc(2 * .75)") == 1.5)
        #expect(lengths.number("calc(1px / 2)") == nil)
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
            "1e999px", "min(2px,", "max(3px,)", "calc(1px / 0)", String(repeating: "-", count: 4000) + "1px",
        ] {
            #expect(lengths.resolve(value, basis: 20) == nil)
        }
        #expect(lengths.resolve("clamp(80px,30px,10px)", basis: 0) == 80)
    }

    @Test func clampsColors() {
        #expect(parseColor("rgb(300 -2 10)") == Color(1, 0, Float(10) / 255, 1))
        #expect(parseColor("color(srgb 100% 0 0 / .5)") == Color(1, 0, 0, 0.5))
    }
}
