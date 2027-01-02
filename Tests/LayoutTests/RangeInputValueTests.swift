import Testing

@testable import DOM

@Suite("HTML floating-point number parsing")
struct RangeInputValueTests {
    @Test func strictAndPrefixParsingKeepTheirDifferentGrammar() {
        let strict: [(String, Double?)] = [
            ("-12", -12), (".5", 0.5), ("1.25e-2", 0.0125),
            ("+1", nil), ("1.", nil), (" 1", nil), ("1e", nil),
        ]
        for (input, expected) in strict {
            #expect(HTMLNumber.parse(input, strict: true) == expected)
        }

        let prefix: [(String, Double?)] = [
            (" \n+12.5e1 remainder", 125), (".5e+2", 50),
            ("1.", 1), ("1e", 1), ("1e+", 1), (".", nil),
            ("Infinity", nil), ("1e9999", nil),
        ]
        for (input, expected) in prefix {
            #expect(HTMLNumber.parse(input) == expected)
        }
    }

    @Test func combiningMarksDoNotBecomeNumericAttributePrefixes() {
        let range = RangeInputValue(
            minimum: "0.5\u{0301}",
            maximum: "10000",
            value: "-9999",
            step: "any"
        )

        #expect(range.minimum == 0)
        #expect(range.value == 0)
    }
}
