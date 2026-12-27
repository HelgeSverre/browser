import CoreGraphics
import DOM
import Testing

@testable import CSS

@Suite("CSS math functions")
struct MathExpressionTests {
    private func evaluate(_ text: String, _ base: CSSNumericType.Base? = nil) -> Double? {
        let lengths = CSSLength(fontSize: 20, viewport: CGSize(width: 800, height: 600))
        return CSSMathContext(lengths: lengths, percentageBasis: 200).evaluate(text)?.value(as: base)
    }

    @Test(
        arguments: [
            ("calc(1px + 2 * 3px)", 7), ("calc((1px + 2px) * 3)", 9), ("CALC( 1in - 1E1Px )", 86),
            ("calc(1px /* a */ + 2px)", 3), ("calc(50% + 1em)", 120), ("calc(1px * +.5e1)", 5),
            ("calc(1px * e / e)", 1), ("calc(1em / 1px * 1px)", 20), ("calc(1s / 1ms * 1px)", 1000),
            ("min(3px, 1px, 2px)", 1), ("max(3px, 1em)", 20), ("clamp(4px, 9px, 2px)", 4),
            ("clamp(none, 9px, 2px)", 2), ("clamp(4px, 1px, none)", 4), ("clamp(none, 1px, none)", 1),
            ("round(12px, 5px)", 10), ("round(-2.5px, 1px)", -2), ("round(up, 12px, 5px)", 15),
            ("round(down, -12px, 5px)", -15), ("round(to-zero, -12px, 5px)", -10),
            ("calc(round(1.5) * 1px)", 2), ("mod(-18px, 5px)", 2), ("mod(18px, -5px)", -2),
            ("rem(-18px, 5px)", -3), ("abs(-5px)", 5), ("calc(sign(-5px) * 2px)", -2),
            ("hypot(30px, 40px)", 50), ("calc(pow(2, 3) * 1px)", 8), ("calc(sqrt(16) * 1px)", 4),
            ("calc(log(8, 2) * 1px)", 3), ("calc((exp(0) + log(e)) * 1px)", 2),
            ("calc(progress(3px, 1px, 5px) * 1px)", 0.5), ("calc(progress(9, 1, 5) * 1px)", 1),
        ] as [(String, Double)]
    )
    func resolvesLengths(_ text: String, _ pixels: Double) throws {
        #expect(abs(try #require(evaluate(text, .length)) - pixels) < 1e-9)
    }

    /// The common angles are exact, although their radians are not.
    @Test func relatesAnglesAndNumbers() {
        #expect(evaluate("sin(90deg)") == 1)
        #expect(evaluate("sin(180deg)") == 0)
        #expect(evaluate("cos(.25turn)") == 0)
        #expect(evaluate("sin(30deg)") == 0.5)
        #expect(evaluate("tan(45deg)") == 1)
        #expect(evaluate("calc(1 / tan(90deg))") == 0)
        #expect(abs((evaluate("cos(pi / 3)") ?? 0) - 0.5) < 1e-9)
        #expect(evaluate("asin(1)", .angle) == 90)
        #expect(evaluate("atan2(1px, -1px)", .angle) == 135)
        #expect(evaluate("calc(1turn / 4 + 10deg)", .angle) == 100)
        #expect(evaluate("calc(1s / 2 + 100ms)", .time) == 0.6)
    }

    @Test(
        arguments: [
            "calc(1px+2px)", "calc(1px +2px)", "calc(1px -2px)", "calc(1px + 1)", "calc(1px + 0)",
            "calc(1px * 1px)", "calc(1 / 1px)", "calc(1px + 1s)", "calc(-(1px))", "calc(1px * -pi)",
            "calc()", "calc(1px,)", "min()", "min(1px,)", "max(1px, 1)", "clamp(1px, 2px)",
            "clamp(1px, none, 2px)", "round(1px)", "round(1px,)", "round(up)", "pow(1px, 2)",
            "sqrt(4px)", "atan2(1px, 1)", "calc(1.px)", "calc(1px 2px)", "calc(1px)2", "calc(1px",
            "calc(1foo)", "calc(1fr)", "calc(foo)", "foo(1px)", "calc (1px)", "(1px)", "pi", "",
        ]
    )
    func rejectsMalformedAndIllTypedExpressions(_ text: String) {
        #expect(evaluate(text) == nil && evaluate(text, .length) == nil)
    }

    /// CSS Values 4 §10.9: NaN spreads through a calculation and becomes zero outside of it.
    @Test func boundsDegenerateResults() {
        let largest = evaluate("calc(infinity * 1px)", .length) ?? 0
        #expect(largest.isFinite && largest > 1e7)
        #expect(evaluate("calc(1px / 0)", .length) == largest)
        #expect(evaluate("calc(-infinity * 1px)", .length) == -largest)
        #expect(evaluate("min(5px, 1px / 0)", .length) == 5)
        #expect(evaluate("round(up, 1px, infinity * 1px)", .length) == largest)
        #expect(evaluate("round(1px, infinity * 1px)", .length) == 0)
        for text in ["calc(NaN * 1px)", "max(5px, 0px / 0)", "round(5px, 0px)", "calc(1px * sqrt(-1))"] {
            #expect(evaluate(text, .length) == 0)
        }
        #expect(evaluate("1e999px", .length) == nil)
    }

    @Test func keepsPercentagesApartWithoutBasis() {
        var context = CSSMathContext()
        context.keywords = ["r": 7]
        #expect(context.evaluate("calc(10% * 2)")?.value(as: .percent) == 20)
        #expect(context.evaluate("calc(10% + 1px)") == nil)
        #expect(context.evaluate("calc(R * 2)")?.value(as: nil) == 14)
        #expect(context.evaluate("calc(1em / 2)")?.isRelative == true)
        #expect(context.evaluate("calc(1in / 2)")?.isRelative == false)
        context.percentageBasis = .nan
        #expect(context.evaluate("calc(10% + 1px)") == nil)
    }

    @Test func roundsIntegersTowardPositiveInfinity() {
        #expect([1.5, -1.5, 2.4, -0.6].map(CSSMathValue.integer) == [2, -1, 2, -1])
        #expect(CSSMathValue.integer(1e300) == Int(Int32.max))
    }

    /// Script reads the simplified specified calculation, while layout and paint read a plain number.
    @Test(
        arguments: [
            ("opacity", "calc(1 / 4)", "0.25", "calc(0.25)"),
            ("opacity", "calc(25%)", "25%", "calc(25%)"),
            ("opacity", "calc(2)", "1", "calc(2)"),
            ("z-index", "calc(2 * -1)", "-2", "calc(-2)"),
            ("z-index", "calc(1.5)", "2", "calc(1.5)"),
            ("order", "calc(-1.5)", "-1", "calc(-1.5)"),
            ("flex-grow", "calc(-1)", "0", "calc(-1)"),
            ("flex", "calc(1 + 1) 1 calc(1px + 1px)", "2 1 calc(1px + 1px)", "calc(2) 1 calc(2px)"),
            ("font-weight", "calc(2000)", "1000", "calc(2000)"),
            ("aspect-ratio", "calc(4) / calc(3)", "4 / 3", "calc(4) / calc(3)"),
            ("column-count", "calc(0)", "1", "calc(0)"),
            ("grid-column", "calc(1 + 1) / span calc(-1)", "2 / span 1", "calc(2) / span calc(-1)"),
            (
                "grid-template-columns", "repeat(calc(1 + 1), 10px)", "repeat(2, 10px)",
                "repeat(calc(2), 10px)"
            ),
            ("rotate", "calc(10deg * -1)", "-10deg", "calc(-10deg)"),
            ("rotate", "x calc(.5turn)", "x 180deg", "x calc(180deg)"),
            (
                "transform", "skewX(calc(1deg * 2)) scale(calc(1 / 2))", "skewX(2deg) scale(0.5)",
                "skewX(calc(2deg)) scale(calc(0.5))"
            ),
            ("filter", "hue-rotate(calc(1deg + 1deg))", "hue-rotate(2deg)", "hue-rotate(calc(2deg))"),
            ("transition-duration", "calc(1s / 2), calc(-1s)", "0.5s, 0s", "calc(0.5s), calc(-1s)"),
            ("transition-timing-function", "steps(calc(1 + 1))", "steps(2)", "steps(calc(2))"),
            (
                "background-image", "linear-gradient(calc(45deg * 2), red, blue)",
                "linear-gradient(90deg, red, blue)", "linear-gradient(calc(90deg), red, blue)"
            ),
            ("width", "calc(1px + 1%)", "calc(1px + 1%)", "calc(1px + 1%)"),
            ("content", "\"calc(1)\"", "\"calc(1)\"", "\"calc(1)\""),
        ] as [(String, String, String, String)]
    )
    func reducesCalculations(_ property: String, _ value: String, _ plain: String, _ specified: String) {
        #expect(CSSMathReduction.reduce(value, for: property)?.text == plain)
        #expect(StyleSheet.propertyValue(value, for: property) == specified)
    }

    @Test(
        arguments: [
            ("width", "calc(1px+2px)"), ("width", "calc(50)"), ("width", "min(50px,)"),
            ("width", "calc(50px * 2px)"), ("width", "calc(1px + 0)"), ("letter-spacing", "calc(1)"),
            ("border-width", "calc(10%)"), ("opacity", "calc(50% + 0.1)"), ("rotate", "calc(1)"),
            ("grid-column-start", "calc(0)"), ("transition-duration", "calc(1)"),
            ("transform", "translateZ(calc(1%))"), ("filter", "brightness(calc(1px))"),
            ("background-image", "linear-gradient(calc(1), red, blue)"),
        ]
    )
    func rejectsCalculationsOfAnotherType(_ property: String, _ value: String) {
        #expect(!StyleSheet.supports("\(property): \(value)"))
    }

    /// 20px / 40px and 1% of 400px / 1px.
    @Test func numbersFollowRelativeLengths() {
        let sheet = StyleSheet(
            "p { font-size: 20px; opacity: calc(1em / 40px); order: var(--n); --n: calc(1vw / 1px) }",
            viewportWidth: 400
        )
        let style = sheet.style(for: Node(tag: "p"))
        #expect(style["opacity"] == "0.5")
        #expect(style["order"] == "4")
    }
}
