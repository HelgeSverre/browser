import CSS
import DOM
import Testing

@Suite("Viewport media queries")
struct MediaQueryTests {
    @Test("legacy minimum and maximum width conditions include their boundaries")
    func legacyBounds() {
        #expect(MediaQuery("(min-width: 40em)").matches(viewportWidth: 640))
        #expect(MediaQuery("(max-width: 40rem)").matches(viewportWidth: 640))
        #expect(!MediaQuery("(min-width: 641px)").matches(viewportWidth: 640))
        #expect(!MediaQuery("(max-width: 639px)").matches(viewportWidth: 640))
    }

    @Test("range comparisons and chained ranges preserve inclusive and exclusive bounds")
    func rangeComparisons() {
        #expect(MediaQuery("(width >= 700px)").matches(viewportWidth: 700))
        #expect(!MediaQuery("(width > 700px)").matches(viewportWidth: 700))
        #expect(MediaQuery("(400px <= width <= 700px)").matches(viewportWidth: 700))
        #expect(!MediaQuery("(400px <= width < 700px)").matches(viewportWidth: 700))
        #expect(MediaQuery("(900px > width > 600px)").matches(viewportWidth: 700))
    }

    @Test("comma alternatives, media types, only, not, and intersections are evaluated")
    func alternativesAndOperators() {
        #expect(MediaQuery("print, screen and (width >= 50em)").matches(viewportWidth: 800))
        #expect(!MediaQuery("print, screen and (width > 50em)").matches(viewportWidth: 800))
        #expect(MediaQuery("only screen and (min-width: 1px)").matches(viewportWidth: 800))
        #expect(MediaQuery("not print and (width >= 50em)").matches(viewportWidth: 800))
        #expect(!MediaQuery("not screen and (width >= 50em)").matches(viewportWidth: 800))
    }

    @Test("A desktop pointer retains its capabilities in narrow windows")
    func pointerCapabilities() {
        for width in [180.0, 960.0] {
            #expect(MediaQuery("screen and (hover) and (pointer: fine)").matches(viewportWidth: width))
            #expect(MediaQuery("(any-hover: hover) and (any-pointer)").matches(viewportWidth: width))
            #expect(MediaQuery("not (any-pointer: coarse)").matches(viewportWidth: width))
            #expect(!MediaQuery("(hover: none), (pointer: coarse)").matches(viewportWidth: width))
            #expect(!MediaQuery("not (hover: fine)").matches(viewportWidth: width))
            #expect(
                MediaQuery("(hover: hover) and (width > 200px)").matches(viewportWidth: width)
                    == (width > 200)
            )
        }
    }

    @Test("unknown and malformed conditions do not match")
    func invalidConditions() {
        #expect(!MediaQuery("(width 500px)").matches(viewportWidth: 800))
        #expect(!MediaQuery("(height >= 1px)").matches(viewportWidth: 800))
        #expect(!MediaQuery("(width >= 1qu)").matches(viewportWidth: 800))
        #expect(!MediaQuery("(width >= 1px) or (width <= 1000px)").matches(viewportWidth: 800))
        #expect(!MediaQuery("not (height >= 1px)").matches(viewportWidth: 800))
    }

    @Test("stylesheet resize reuses parsed conditions and recalculates matching rules")
    func stylesheetResize() {
        let node = Node(tag: "div", attributes: ["class": "tile"])
        let sheet = StyleSheet(
            ".tile { color: black } @media (30em <= width <= 50rem) { .tile { color: green } }",
            viewportWidth: 400
        )
        let matched = sheet.match(node)

        #expect(sheet.style(for: matched, inheriting: [:])["color"] == "black")
        let resized = sheet.resized(to: 640)
        #expect(resized.mediaChanges(at: 801))
        #expect(resized.style(for: matched, inheriting: [:])["color"] == "green")
        #expect(resized.resized(to: 960).style(for: matched, inheriting: [:])["color"] == "black")
    }
}
