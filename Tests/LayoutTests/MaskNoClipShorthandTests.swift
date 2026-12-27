import CSS
import CoreGraphics
import DOM
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("CSS Masking 1 mask shorthand (mode/composite/coord-box/no-clip) and HTML geometry resolution")
struct MaskNoClipShorthandTests {
    private func computedStyle(_ css: String) -> ComputedStyle {
        let node = Node(tag: "div")
        return StyleSheet("div { \(css) }", viewportWidth: 400).style(for: node)
    }

    private func renderDisplayList(
        _ html: String,
        css: String,
        size: CGSize = CGSize(width: 140, height: 100)
    ) -> DisplayList {
        let doc = HTMLParser.parse(html)
        return LayoutEngine.render(doc, css: css, viewport: size).displayList
    }

    private func firstGroup(in commands: [DrawCommand]) -> (bounds: CGRect, effects: GroupEffects)? {
        for command in commands {
            if case .group(let bounds, let effects, let children) = command {
                if effects.mask != nil { return (bounds, effects) }
                if let nested = firstGroup(in: children) { return nested }
            }
        }
        return nil
    }

    @Test("mask shorthand parses and resets mask-mode, mask-composite, coord-box, and no-clip")
    func maskShorthandParsingAndResets() {
        // Full shorthand with mode, composite, single/dual boxes, and no-clip.
        let singleBox = computedStyle("mask: linear-gradient(black, white) fill-box luminance exclude")
        #expect(singleBox["mask-origin"] == "fill-box")
        #expect(singleBox["mask-clip"] == "fill-box")
        #expect(singleBox["mask-mode"] == "luminance")
        #expect(singleBox["mask-composite"] == "exclude")

        let dualBox = computedStyle("mask: linear-gradient(black, white) fill-box view-box alpha subtract")
        #expect(dualBox["mask-origin"] == "fill-box")
        #expect(dualBox["mask-clip"] == "view-box")
        #expect(dualBox["mask-mode"] == "alpha")
        #expect(dualBox["mask-composite"] == "subtract")

        // `no-clip` alone leaves mask-origin at border-box and sets mask-clip to no-clip.
        let noClipOnly = computedStyle("mask: linear-gradient(black, white) no-clip")
        #expect(noClipOnly["mask-origin"] == "border-box")
        #expect(noClipOnly["mask-clip"] == "no-clip")
        #expect(noClipOnly["mask-mode"] == "match-source")
        #expect(noClipOnly["mask-composite"] == "add")

        // One `<geometry-box>` + `no-clip` in either order sets origin to box and clip to no-clip.
        let boxThenNoClip = computedStyle("mask: linear-gradient(black, white) content-box no-clip")
        #expect(boxThenNoClip["mask-origin"] == "content-box")
        #expect(boxThenNoClip["mask-clip"] == "no-clip")

        let noClipThenBox = computedStyle("mask: linear-gradient(black, white) no-clip padding-box")
        #expect(noClipThenBox["mask-origin"] == "padding-box")
        #expect(noClipThenBox["mask-clip"] == "no-clip")

        // Multi-layer mask shorthand sets per-layer mode and composite and defaults omitted layers.
        let multi = computedStyle(
            "mask: linear-gradient(black, black) alpha intersect, linear-gradient(white, black) luminance"
        )
        #expect(multi["mask-mode"] == "alpha, luminance")
        #expect(multi["mask-composite"] == "intersect, add")

        // Subsequent `mask` shorthand resets previously declared `mask-mode` and `mask-composite`.
        let reset = computedStyle(
            "mask-mode: luminance; mask-composite: subtract; mask: linear-gradient(black, black)"
        )
        #expect(reset["mask-mode"] == "match-source")
        #expect(reset["mask-composite"] == "add")

        // CSS-wide keyword `mask: inherit` inherits mask-mode and mask-composite from the parent.
        let parentNode = Node(tag: "section")
        let childNode = Node(tag: "div")
        let sheet = StyleSheet(
            "section { mask-mode: luminance; mask-composite: exclude; } div { mask: inherit; }",
            viewportWidth: 400
        )
        let parentStyle = sheet.style(for: parentNode)
        let inherited = sheet.style(for: childNode, inheriting: parentStyle)
        #expect(inherited["mask-mode"] == "luminance")
        #expect(inherited["mask-composite"] == "exclude")

        // Invalid combinations are rejected.
        #expect(!StyleSheet.supports("mask: none no-clip no-clip"))
        #expect(!StyleSheet.supports("mask: none content-box border-box no-clip"))
        #expect(!StyleSheet.supports("mask: none alpha luminance"))
        #expect(!StyleSheet.supports("mask: none add exclude"))
        #expect(!StyleSheet.supports("background: none no-clip"))
        #expect(!StyleSheet.supports("background: none fill-box"))
        #expect(!StyleSheet.supports("background: none luminance"))
        #expect(!StyleSheet.supports("background: none subtract"))
    }

    @Test(
        "mask-origin and mask-clip resolve SVG geometry boxes on HTML boxes (fill-box->content-box, stroke-box/view-box->border-box)"
    )
    func svgGeometryBoxesOnHTMLBoxes() throws {
        // 80x80 outer border-box: border 5px, padding 10px -> content-box is [15, 15, 50, 50].
        let fillBoxList = renderDisplayList(
            "<div id='t'></div>",
            css: """
                body { margin: 0; }
                #t {
                    box-sizing: border-box;
                    width: 80px; height: 80px;
                    border: 5px solid black;
                    padding: 10px;
                    background: red;
                    mask: linear-gradient(black, black) fill-box no-repeat;
                }
                """
        )
        let fillGroup = try #require(firstGroup(in: fillBoxList.commands))
        let fillMask = try #require(fillGroup.effects.mask)
        #expect(fillMask.clip == CGRect(x: 15, y: 15, width: 50, height: 50))
        #expect(fillMask.bounds == CGRect(x: 15, y: 15, width: 50, height: 50))

        // stroke-box and view-box resolve to border-box [0, 0, 80, 80].
        let strokeViewList = renderDisplayList(
            "<div id='t'></div>",
            css: """
                body { margin: 0; }
                #t {
                    box-sizing: border-box;
                    width: 80px; height: 80px;
                    border: 5px solid black;
                    padding: 10px;
                    background: red;
                    mask: linear-gradient(black, black) stroke-box view-box no-repeat;
                }
                """
        )
        let svGroup = try #require(firstGroup(in: strokeViewList.commands))
        let svMask = try #require(svGroup.effects.mask)
        #expect(svMask.clip == CGRect(x: 0, y: 0, width: 80, height: 80))
        #expect(svMask.bounds == CGRect(x: 0, y: 0, width: 80, height: 80))

        // Mixed: fill-box origin (content-box 50x50 at (15,15)) with view-box clip (border-box 80x80).
        let mixedList = renderDisplayList(
            "<div id='t'></div>",
            css: """
                body { margin: 0; }
                #t {
                    box-sizing: border-box;
                    width: 80px; height: 80px;
                    border: 5px solid black;
                    padding: 10px;
                    background: red;
                    mask: linear-gradient(black, black) fill-box view-box no-repeat;
                }
                """
        )
        let mixedGroup = try #require(firstGroup(in: mixedList.commands))
        let mixedMask = try #require(mixedGroup.effects.mask)
        #expect(mixedMask.clip == CGRect(x: 0, y: 0, width: 80, height: 80))
        #expect(mixedMask.bounds == CGRect(x: 15, y: 15, width: 50, height: 50))
    }

    @Test("mask-clip: no-clip keeps overflowing descendants and outer box-shadows unclipped")
    func maskClipNoClipUnclippedOverflowAndShadow() throws {
        let html = """
            <div id="host">
              <div id="overflow-child"></div>
            </div>
            """
        let baseCSS = """
            body { margin: 0; }
            #host {
                position: relative;
                width: 40px; height: 40px;
                background: red;
                box-shadow: 25px 0 0 0 green;
            }
            #overflow-child {
                position: absolute;
                left: 60px; top: 0;
                width: 20px; height: 20px;
                background: blue;
            }
            """

        // Default `mask-clip: border-box` clips the group to the 40x40 border box.
        let clippedList = renderDisplayList(
            html,
            css: baseCSS + "#host { mask: linear-gradient(black, black) border-box; }"
        )
        let clippedGroup = try #require(firstGroup(in: clippedList.commands))
        #expect(clippedGroup.bounds.maxX == 40)

        // `mask-clip: no-clip` leaves overflowing child (x=60..80) and shadow (x=25..65) unclipped!
        let unclippedList = renderDisplayList(
            html,
            css: baseCSS + "#host { mask: linear-gradient(black, black) no-clip; }"
        )
        let unclippedGroup = try #require(firstGroup(in: unclippedList.commands))
        #expect(unclippedGroup.bounds.maxX >= 80)
        let unclippedMask = try #require(unclippedGroup.effects.mask)
        #expect(unclippedMask.clip.maxX >= 80)

        // With `no-repeat` and oversized `mask-size: 90px 40px`, `no-clip` allows mask bounds past 40px.
        let oversizedList = renderDisplayList(
            html,
            css: baseCSS + "#host { mask: linear-gradient(black, black) 0 0 / 90px 40px no-repeat no-clip; }"
        )
        let oversizedGroup = try #require(firstGroup(in: oversizedList.commands))
        #expect(oversizedGroup.bounds.maxX >= 80)
        #expect(oversizedGroup.effects.mask?.bounds == CGRect(x: 0, y: 0, width: 90, height: 40))
    }

    @Test("mask shorthand mode and composite wire through to GroupMask.Layer compositing")
    func maskShorthandModeAndCompositeInLayout() throws {
        let list = renderDisplayList(
            "<div id='t'></div>",
            css: """
                body { margin: 0; }
                #t {
                    width: 60px; height: 60px; background: red;
                    mask: linear-gradient(white, black) luminance subtract,
                          linear-gradient(black, black) alpha;
                }
                """
        )
        let group = try #require(firstGroup(in: list.commands))
        let mask = try #require(group.effects.mask)
        let layers = try #require(mask.layers)
        #expect(layers.count == 2)
        // Bottom-to-top order: bottom layer (index 1 in CSS) is alpha, top layer (index 0) is luminance + subtract.
        #expect(!layers[0].isLuminance)
        #expect(layers[1].isLuminance)
        #expect(layers[1].composite == .subtract)
    }
}
