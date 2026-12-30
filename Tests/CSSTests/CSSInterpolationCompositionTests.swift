import CSS
import Testing

@Suite("Composition of structured CSS animation values")
struct CSSInterpolationCompositionTests {
    @Test(arguments: [AnimationComposition.add, .accumulate])
    func matchingComponents(_ operation: AnimationComposition) {
        func check(_ property: String, _ base: String, _ effect: String, _ expected: String) {
            let value = CSSInterpolation.composite(
                property: property,
                underlying: base,
                effect: effect,
                operation: operation
            )
            #expect(value == expected, "\(property) with \(base) and \(effect)")
        }

        check(
            "font-variation-settings",
            #""wght" 100, "wdth" 50, "wght" 200"#,
            #""wdth" 5, "wght" 90"#,
            #""wdth" 55, "wght" 290"#
        )
        check("object-position", "20% 30%", "5px 45px", "calc(20% + 5px) calc(30% + 45px)")
        check("transform-origin", "10px 20px 50px", "15px 6px -12px", "25px 26px 38px")
        check(
            "background-position",
            "10px 20px, 50px 30px",
            "15px 6px, 30px 45px, 7px 8px",
            "25px 26px, 80px 75px, 17px 28px, 65px 36px, 40px 65px, 57px 38px"
        )
        check("mask-position", "left top", "right bottom", "100% 100%")
        check("background-size", "30px 45px", "5px 10px, 33% 50px", "35px 55px, calc(33% + 30px) 95px")
        check("mask-size", "10px auto", "calc(-15px) auto", "0px")
        check(
            "grid-template-columns",
            "[a] 10px [b] 30px [c]",
            "[x] 20px [y] 40px [z]",
            "[x] 30px [y] 70px [z]"
        )
        check(
            "grid-template-rows",
            "minmax(10px, 1fr) fit-content(15%)",
            "minmax(5px, 2fr) fit-content(5%)",
            "minmax(15px, 3fr) fit-content(20%)"
        )
        check("grid-template-columns", "1fr 2fr", "2fr auto", "3fr auto")
        check("grid-template-rows", "1fr 2fr", "2fr minmax(3px, 5fr)", "3fr minmax(3px, 5fr)")
        check(
            "clip-path",
            "inset(1px 3px round 2px)",
            "inset(4px 7px round 3px)",
            "inset(5px 10px round 5px)"
        )
        check(
            "clip-path",
            "circle(12px at 10px 20px)",
            "circle(8px at 30px 25px)",
            "circle(20px at 40px 45px)"
        )
        check(
            "clip-path",
            "polygon(1px 1px, 4px 5px, 7px 9px)",
            "polygon(1px 4px, 5px 6px, 2px 30px)",
            "polygon(2px 5px, 9px 11px, 9px 39px)"
        )
        check("offset-path", "ray(15deg at 10px 20px)", "ray(25deg at 4px 5px)", "ray(40deg at 14px 25px)")
        check(
            "clip-path",
            "shape(from 1px 2px, line to 4px 6px, close)",
            "shape(from 2px 4px, line to 8px 12px, close)",
            "shape(from 3px 6px, line to 12px 18px, close)"
        )
        check("object-view-box", "inset(5px)", "inset(3px 20px)", "inset(8px 25px)")
    }

    @Test(arguments: [AnimationComposition.add, .accumulate])
    func discreteComponents(_ operation: AnimationComposition) {
        func check(_ property: String, _ base: String, _ effect: String) {
            let value = CSSInterpolation.composite(
                property: property,
                underlying: base,
                effect: effect,
                operation: operation
            )
            #expect(value == effect, "\(property) with \(base)")
        }

        check("font-variation-settings", #""wght" 300, "wdth" 12"#, #""wght" 100"#)
        check("background-size", "12px 24px, cover", "4px 8px")
        check("mask-size", "10px auto", "10px 20px")
        check("grid-template-columns", "10px 20px", "5px")
        check("clip-path", "circle(at 1px 2px)", "circle(at 3px 4px)")
        check("clip-path", "inset(5px) padding-box", "inset(7px) content-box")
        check("clip-path", "polygon(1px 2px, 3px 4px)", "polygon(5px 6px)")
        check("offset-path", "ray(20deg contain)", "ray(30deg)")
        check("clip-path", "shape(from 1px 2px, line to 4px 6px)", "shape(from 2px 1px, move to 6px 4px)")
        // A path string can interpolate but has no defined addition operation.
        check("clip-path", #"path("M 1 2 L 3 4 Z")"#, #"path("M 4 6 L 9 10 Z")"#)
        check("offset-path", #"path("M 1 2 L 3 4 Z")"#, #"path("M 4 6 L 9 10 Z")"#)
    }
}
