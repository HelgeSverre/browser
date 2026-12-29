import Testing

@testable import CSS

@Suite("Motion path CSS parsing")
struct MotionPathTests {
    @Test("offset-path accepts all six basic shapes and rejects invalid forms")
    func offsetPathBasicShapes() {
        for (input, expected) in [
            ("circle(50px at 50% 50%)", "circle(50px at 50% 50%)"),
            ("circle()", "circle()"),
            ("url(#Route)", ##"url("#Route")"##),
            ("ellipse(40px 20px at 50% 50%)", "ellipse(40px 20px at 50% 50%)"),
            ("inset(10px 20px)", "inset(10px 20px)"),
            ("inset(10px round 8px)", "inset(10px round 8px)"),
            ("polygon(0 0, 100px 0, 100px 100px)", "polygon(0px 0px, 100px 0px, 100px 100px)"),
            ("rect(10px 90px 90px 10px)", "rect(10px 90px 90px 10px)"),
            ("xywh(10px 20px 80px 60px)", "xywh(10px 20px 80px 60px)"),
            ("circle(50px) content-box", "circle(50px) content-box"),
        ] {
            #expect(StyleSheet.supports("offset-path: \(input)"), "\(input)")
            #expect(CSSParser.normalizedValue(input, for: "offset-path") == expected, "\(input)")
        }

        for invalid in [
            "circle(-10px)",
            "ellipse(10px)",
            "polygon()",
            "inset()",
            "rect(10px 20px)",
            "xywh(10px 20px -5px 10px)",
            "half-border-box",
            "url(#two words)",
            "circle(50px) bogus",
            "ray(90deg contain contain)",
        ] {
            #expect(!StyleSheet.supports("offset-path: \(invalid)"), "\(invalid)")
        }

        #expect(StyleSheet.supports("offset-path: border-box"))
        #expect(CSSParser.normalizedValue("border-box", for: "offset-path") == "border-box")
        #expect(StyleSheet.supports("offset-path: ray(90deg closest-side contain)"))
        #expect(CSSParser.normalizedValue("ray(90deg contain)", for: "offset-path") == "ray(90deg contain)")
    }
}
