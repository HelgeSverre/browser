import CSS
import CoreGraphics
import DOM
import HTML
import Layout
import Testing

@Suite("CSS Anchor Positioning 1 anchor-center alignment")
struct AnchorCenterTests {
    private func render(_ html: String, width: Double = 400, height: Double = 300) -> (
        doc: Node, result: LayoutResult
    ) {
        let document = HTMLParser.parse(html)
        let styleText = document.descendants.filter { $0.tag == "style" }.map(\.textContent).joined(
            separator: "\n"
        )
        let result = LayoutEngine.render(
            document,
            css: styleText,
            viewport: CGSize(width: width, height: height)
        )
        return (document, result)
    }

    private func frame(of id: String, in rendered: (doc: Node, result: LayoutResult)) throws -> CGRect {
        let node = try #require(rendered.doc.descendants.first { $0["id"] == id })
        return try #require(rendered.result.frames[ObjectIdentifier(node)])
    }

    @Test func parsesAndExpandsAnchorCenterInShorthandsAndLonghands() {
        #expect(StyleSheet.supports("align-self: anchor-center"))
        #expect(StyleSheet.supports("justify-self: safe anchor-center"))
        #expect(StyleSheet.supports("align-self: unsafe anchor-center"))
        #expect(StyleSheet.supports("place-self: anchor-center"))
        #expect(StyleSheet.supports("place-self: safe anchor-center unsafe anchor-center"))
        for property in ["place-items", "align-items", "justify-items"] {
            #expect(!StyleSheet.supports("\(property): anchor-center"))
            #expect(!StyleSheet.supports("\(property): unsafe anchor-center"))
        }
        #expect(!StyleSheet.supports("place-items: start safe anchor-center"))
        #expect(!StyleSheet.supports("place-content: anchor-center"))

        let sheet = StyleSheet(
            """
            .a { place-self: safe anchor-center; }
            .b { place-items: start end; place-items: unsafe anchor-center center; align-items: anchor-center; justify-items: safe anchor-center; }
            """,
            viewportWidth: 400
        )
        let styleA = sheet.style(for: Node(tag: "div", attributes: ["class": "a"]))
        #expect(styleA["align-self"] == "safe anchor-center")
        #expect(styleA["justify-self"] == "safe anchor-center")

        let styleB = sheet.style(for: Node(tag: "div", attributes: ["class": "b"]))
        #expect(styleB["align-items"] == "start")
        #expect(styleB["justify-items"] == "end")
    }

    @Test func centersPositionedBoxOnDefaultAnchorMidpointWithShrinkToFit() throws {
        // Containing block 300x200. Anchor at (100, 60) size 40x20 -> mid = (120, 70).
        // Horizontal target has auto width (shrink-to-fit to inner 60x16) and auto left/right:
        // centered on midX=120 -> x = 90, width = 60 (NOT stretched to 300!).
        // Vertical target has auto top/bottom and explicit 20x40:
        // centered on midY=70 -> y = 50.
        let rendered = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .cb { position: relative; width: 300px; height: 200px; }
            .anchor { position: absolute; left: 100px; top: 60px; width: 40px; height: 20px; anchor-name: --a; }
            #horiz { position: absolute; position-anchor: --a; top: anchor(bottom); justify-self: anchor-center; }
            #vert { position: absolute; position-anchor: --a; left: anchor(right); align-self: anchor-center; width: 20px; height: 40px; }
            #both { position: absolute; position-anchor: --a; place-self: anchor-center; width: 80px; height: 50px; }
            </style>
            <div class="cb">
              <div class="anchor"></div>
              <div id="horiz"><div style="width:60px;height:16px"></div></div>
              <div id="vert"></div>
              <div id="both"></div>
            </div>
            """
        )
        let horiz = try frame(of: "horiz", in: rendered)
        #expect(horiz == CGRect(x: 90, y: 80, width: 60, height: 16))

        let vert = try frame(of: "vert", in: rendered)
        #expect(vert == CGRect(x: 140, y: 50, width: 20, height: 40))

        let both = try frame(of: "both", in: rendered)
        #expect(both == CGRect(x: 80, y: 45, width: 80, height: 50))
    }

    @Test func clampsWithinContainingBlockUnlessUnsafe() throws {
        // Containing block 300x200.
        // Anchor near left edge: (0, 0) size 20x20 -> midX = 10.
        // Box width 80: ideal x = -30.
        // Default `anchor-center` and `safe anchor-center` clamp to x = 0.
        // `unsafe anchor-center` stays at x = -30.
        // Anchor near right edge: (280, 0) size 20x20 -> midX = 290.
        // Box width 80: ideal x = 250 -> default clamps to 220, unsafe stays 250.
        let rendered = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .cb { position: relative; width: 300px; height: 200px; }
            .left-a { position: absolute; left: 0; top: 0; width: 20px; height: 20px; anchor-name: --la; }
            .right-a { position: absolute; left: 280px; top: 0; width: 20px; height: 20px; anchor-name: --ra; }
            .t { position: absolute; top: 30px; width: 80px; height: 20px; }
            #l-clamped { position-anchor: --la; justify-self: anchor-center; }
            #l-safe { position-anchor: --la; justify-self: safe anchor-center; }
            #l-unsafe { position-anchor: --la; justify-self: unsafe anchor-center; }
            #r-clamped { position-anchor: --ra; justify-self: anchor-center; }
            #r-unsafe { position-anchor: --ra; justify-self: unsafe anchor-center; }
            </style>
            <div class="cb">
              <div class="left-a"></div>
              <div class="right-a"></div>
              <div id="l-clamped" class="t"></div>
              <div id="l-safe" class="t"></div>
              <div id="l-unsafe" class="t"></div>
              <div id="r-clamped" class="t"></div>
              <div id="r-unsafe" class="t"></div>
            </div>
            """
        )
        #expect(try frame(of: "l-clamped", in: rendered).minX == 0)
        #expect(try frame(of: "l-safe", in: rendered).minX == 0)
        #expect(try frame(of: "l-unsafe", in: rendered).minX == -30)
        #expect(try frame(of: "r-clamped", in: rendered).minX == 220)
        #expect(try frame(of: "r-unsafe", in: rendered).minX == 250)
    }

    @Test func fallsBackToCenterOnlyWithoutDefaultAnchor() throws {
        // Without a default anchor, `anchor-center` falls back to `center` inside the containing block (300x200).
        let rendered = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .cb { position: relative; width: 300px; height: 200px; }
            .anchor { position: absolute; left: 40px; top: 20px; width: 40px; height: 20px; anchor-name: --a; }
            #no-anchor, #anchored { place-self: anchor-center; }
            #no-anchor { position: absolute; inset: 0; width: 60px; height: 40px; }
            #anchored { position: absolute; position-anchor: --a; width: 20px; height: 10px; }
            </style>
            <div class="cb">
              <div class="anchor"></div>
              <div id="no-anchor"></div>
              <div id="anchored"></div>
            </div>
            """
        )
        // Fallback center in 300x200: x = (300-60)/2 = 120, y = (200-40)/2 = 80
        let noAnchor = try frame(of: "no-anchor", in: rendered)
        #expect(noAnchor == CGRect(x: 120, y: 80, width: 60, height: 40))

        // Anchor (40,20,40,20) has midpoint (60,30).
        // x = 60 - 10 = 50, y = 30 - 5 = 25
        let anchored = try frame(of: "anchored", in: rendered)
        #expect(anchored == CGRect(x: 50, y: 25, width: 20, height: 10))
    }

    @Test func preservesAnchorCenterAcrossPositionTryFlipFallbacks() throws {
        // Containing block 300x100. Anchor at (100, 75) size 40x20 -> midX = 120, top = 75, bottom = 95.
        // Box height 30 placed below (`top: anchor(bottom)` -> y=95..125 overflows 100!) with
        // `justify-self: anchor-center` and `position-try-fallbacks: flip-block`.
        // Flips above (`bottom: anchor(top)` -> y = 75 - 30 = 45) and STILL centers horizontally on midX=120!
        let rendered = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .cb { position: relative; width: 300px; height: 100px; }
            .anchor { position: absolute; left: 100px; top: 75px; width: 40px; height: 20px; anchor-name: --a; }
            #tip {
                position: absolute;
                position-anchor: --a;
                top: anchor(bottom);
                justify-self: anchor-center;
                position-try-fallbacks: flip-block;
                width: 60px;
                height: 30px;
            }
            </style>
            <div class="cb">
              <div class="anchor"></div>
              <div id="tip"></div>
            </div>
            """
        )
        let tip = try frame(of: "tip", in: rendered)
        #expect(tip == CGRect(x: 90, y: 45, width: 60, height: 30))
    }
}
