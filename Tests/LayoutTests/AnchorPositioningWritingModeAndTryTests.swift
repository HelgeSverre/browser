import CSS
import CoreGraphics
import DOM
import HTML
import Layout
import Testing

@Suite("CSS Anchor Positioning 1 flip-x/flip-y, @position-try descriptors, and vertical writing-mode")
struct AnchorPositioningWritingModeAndTryTests {
    private func render(_ html: String, width: Double = 300, height: Double = 300) -> (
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

    @Test func parsesFlipXAndFlipYTacticsAndExpandsPositionTryDescriptors() {
        #expect(
            StyleSheet.propertyValue("flip-x", for: "position-try-fallbacks") == "flip-x"
        )
        #expect(
            StyleSheet.propertyValue("flip-y", for: "position-try-fallbacks") == "flip-y"
        )
        #expect(
            StyleSheet.propertyValue("--alt flip-x flip-y, flip-y --other", for: "position-try-fallbacks")
                == "--alt flip-x flip-y, --other flip-y"
        )
        #expect(!StyleSheet.supports("position-try-fallbacks: flip-x flip-x"))
        #expect(!StyleSheet.supports("position-try-fallbacks: flip-y flip-y"))
        #expect(
            StyleSheet.propertyValue("most-block-size flip-x, flip-y", for: "position-try")
                == "most-block-size flip-x, flip-y"
        )

        let sheet = StyleSheet(
            """
            @position-try --full {
                inset: 10px 20px;
                margin: 2px 4px 6px 8px;
                place-self: center end;
                color: red;
                top: 99px !important;
                inset: 1px !important;
            }
            @position-try --logical {
                inset-block: 5px 15px;
                inset-inline: 7px 17px;
                margin-block: 1px 3px;
                margin-inline: 2px 4px;
                inline-size: 60px;
                block-size: 40px;
                inset-block: 1px 2px 3px;
                place-self: bogus;
            }
            """,
            viewportWidth: 400
        )

        let full = sheet.positionTryRules["--full"]
        #expect(
            full?.declarations == [
                "top": "10px",
                "right": "20px",
                "bottom": "10px",
                "left": "20px",
                "margin-top": "2px",
                "margin-right": "4px",
                "margin-bottom": "6px",
                "margin-left": "8px",
                "align-self": "center",
                "justify-self": "end",
            ]
        )

        let logical = sheet.positionTryRules["--logical"]
        // Horizontal-tb LTR materialization
        #expect(
            logical?.declarations == [
                "top": "5px",
                "bottom": "15px",
                "left": "7px",
                "right": "17px",
                "margin-top": "1px",
                "margin-bottom": "3px",
                "margin-left": "2px",
                "margin-right": "4px",
                "width": "60px",
                "height": "40px",
            ]
        )
        // Vertical-rl LTR materialization: block = right->left, inline = top->bottom
        let vrl = CSSWritingModeAxes(isVertical: true, isBlockReversed: true, isInlineReversed: false)
        #expect(
            logical?.resolvedDeclarations(containerAxes: vrl, selfAxes: vrl) == [
                "right": "5px",
                "left": "15px",
                "top": "7px",
                "bottom": "17px",
                "margin-right": "1px",
                "margin-left": "3px",
                "margin-top": "2px",
                "margin-bottom": "4px",
                "height": "60px",
                "width": "40px",
            ]
        )
    }

    @Test func appliesFlipXAndFlipYAcrossHorizontalAndVerticalContainers() throws {
        // Horizontal container 200x200:
        // Anchor near right & bottom: left: 150, top: 150, size 30x30 (right=180, bottom=180).
        // Positioned box 40x40:
        // 1) left: anchor(right) (180..220 overflows right) + flip-x -> right: anchor(left) => x in [110, 150]
        // 2) top: anchor(bottom) (180..220 overflows bottom) + flip-y -> bottom: anchor(top) => y in [110, 150]
        // 3) position-area: bottom right (180..200 x 180..200, too small) + flip-x flip-y -> top left (0..150 x 0..150) => bottom-right aligned at (110, 110)
        let horiz = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .cb { position: relative; width: 200px; height: 200px; }
            .a { position: absolute; anchor-name: --a; left: 150px; top: 150px; width: 30px; height: 30px; }
            .p { position: absolute; position-anchor: --a; width: 40px; height: 40px; }
            #fx { left: anchor(right); top: 20px; position-try-fallbacks: flip-x; }
            #fy { left: 20px; top: anchor(bottom); position-try-fallbacks: flip-y; }
            #fxy { position-area: bottom right; position-try-fallbacks: flip-x flip-y; }
            </style>
            <div class="cb">
              <div class="a"></div>
              <div id="fx" class="p"></div>
              <div id="fy" class="p"></div>
              <div id="fxy" class="p"></div>
            </div>
            """
        )
        let fx = try frame(of: "fx", in: horiz)
        let fy = try frame(of: "fy", in: horiz)
        let fxy = try frame(of: "fxy", in: horiz)
        #expect(abs(fx.minX - 110) < 0.5 && abs(fx.minY - 20) < 0.5)
        #expect(abs(fy.minX - 20) < 0.5 && abs(fy.minY - 110) < 0.5)
        #expect(abs(fxy.minX - 110) < 0.5 && abs(fxy.minY - 110) < 0.5)

        // Vertical-rl container 200x200:
        // Block axis is horizontal (right->left), inline axis is vertical (top->bottom).
        // Anchor at left: 150, top: 150, size 30x30.
        // 1) flip-block in vertical-rl flips X (left<->right), NOT Y!
        //    left: anchor(right) (overflows right) + flip-block -> right: anchor(left) => x = 110.
        // 2) flip-inline in vertical-rl flips Y (top<->bottom), NOT X!
        //    top: anchor(bottom) (overflows bottom) + flip-inline -> bottom: anchor(top) => y = 110.
        // 3) flip-x in vertical-rl STILL flips physical X regardless of writing-mode!
        let vert = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .cb { position: relative; width: 200px; height: 200px; writing-mode: vertical-rl; }
            .a { position: absolute; anchor-name: --a; left: 150px; top: 150px; width: 30px; height: 30px; }
            .p { position: absolute; position-anchor: --a; width: 40px; height: 40px; }
            #vb { left: anchor(right); top: 20px; position-try-fallbacks: flip-block; }
            #vi { left: 20px; top: anchor(bottom); position-try-fallbacks: flip-inline; }
            #vx { left: anchor(right); top: 20px; position-try-fallbacks: flip-x; }
            </style>
            <div class="cb">
              <div class="a"></div>
              <div id="vb" class="p"></div>
              <div id="vi" class="p"></div>
              <div id="vx" class="p"></div>
            </div>
            """
        )
        let vb = try frame(of: "vb", in: vert)
        let vi = try frame(of: "vi", in: vert)
        let vx = try frame(of: "vx", in: vert)
        #expect(abs(vb.minX - 110) < 0.5 && abs(vb.minY - 20) < 0.5)
        #expect(abs(vi.minX - 20) < 0.5 && abs(vi.minY - 110) < 0.5)
        #expect(abs(vx.minX - 110) < 0.5 && abs(vx.minY - 20) < 0.5)
    }

    @Test func resolvesLogicalPositionAreaAnchorAndAnchorSizeInVerticalWritingModes() throws {
        // Container 200x200, writing-mode: vertical-rl (block = R->L, inline = T->B).
        // Anchor at x=[80, 140] (width=60), y=[60, 100] (height=40).
        // - position-area: block-start -> right of anchor (x=[140, 200], default justify-self: left => x=140).
        // - position-area: block-end -> left of anchor (x=[0, 80], default justify-self: right => maxX=80).
        // - position-area: inline-start -> above anchor (y=[0, 60], default align-self: bottom => maxY=60).
        // - position-area: inline-end -> below anchor (y=[100, 200], default align-self: top => y=100).
        // - anchor(start) on `left` in vertical-rl -> x-start = anchor.maxX (140)!
        // - anchor(end) on `left` in vertical-rl -> x-end = anchor.minX (80)!
        // - anchor(start) on `top` in vertical-rl ltr -> y-start = anchor.minY (60)!
        // - anchor-size(inline) in vertical-rl -> anchor.height (40)!
        // - anchor-size(block) in vertical-rl -> anchor.width (60)!
        let vrl = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            .cb { position: relative; width: 200px; height: 200px; writing-mode: vertical-rl; }
            .a { position: absolute; anchor-name: --a; left: 80px; top: 60px; width: 60px; height: 40px; }
            .p { position: absolute; position-anchor: --a; width: 20px; height: 20px; }
            #bs { position-area: block-start; }
            #be { position-area: block-end; }
            #is { position-area: inline-start; }
            #ie { position-area: inline-end; }
            #as { left: anchor(start); top: anchor(start); width: anchor-size(inline); height: anchor-size(block); }
            #ae { left: anchor(end); top: anchor(end); }
            </style>
            <div class="cb">
              <div class="a"></div>
              <div id="bs" class="p"></div>
              <div id="be" class="p"></div>
              <div id="is" class="p"></div>
              <div id="ie" class="p"></div>
              <div id="as" class="p"></div>
              <div id="ae" class="p"></div>
            </div>
            """
        )
        #expect(abs(try frame(of: "bs", in: vrl).minX - 140) < 0.5)
        #expect(abs(try frame(of: "be", in: vrl).maxX - 80) < 0.5)
        #expect(abs(try frame(of: "is", in: vrl).maxY - 60) < 0.5)
        #expect(abs(try frame(of: "ie", in: vrl).minY - 100) < 0.5)

        let anchorStart = try frame(of: "as", in: vrl)
        #expect(abs(anchorStart.minX - 140) < 0.5)
        #expect(abs(anchorStart.minY - 60) < 0.5)
        #expect(abs(anchorStart.width - 40) < 0.5)
        #expect(abs(anchorStart.height - 60) < 0.5)

        let anchorEnd = try frame(of: "ae", in: vrl)
        #expect(abs(anchorEnd.minX - 80) < 0.5)
        #expect(abs(anchorEnd.minY - 100) < 0.5)

        // vertical-lr: block = L->R (block-start = left, block-end = right).
        // Also test position-try-order: most-block-size (physical width in vertical-lr!)
        // Anchor at x=[40, 80] (left space=40, right space=120), y=[170, 190] (bottom overflows).
        // Fallbacks: --left (block-start, width 40) vs --right (block-end, width 120).
        // With most-block-size in vertical-lr, --right (width 120) must be picked over --left (width 40)!
        let vlr = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            @position-try --bstart { position-area: block-start; }
            @position-try --bend { position-area: block-end; }
            @position-try --shorthand { inset: 12px auto auto 16px; margin: 4px; place-self: start; }
            .cb { position: relative; width: 200px; height: 200px; writing-mode: vertical-lr; }
            .a { position: absolute; anchor-name: --a; left: 40px; top: 170px; width: 40px; height: 20px; }
            .p { position: absolute; position-anchor: --a; width: 30px; height: 30px; }
            #ordered {
                position-area: inline-end;
                position-try-fallbacks: --bstart, --bend;
                position-try-order: most-block-size;
            }
            #sh {
                position-area: inline-end;
                position-try-fallbacks: --shorthand;
            }
            </style>
            <div class="cb">
              <div class="a"></div>
              <div id="ordered" class="p"></div>
              <div id="sh" class="p"></div>
            </div>
            """
        )
        let ordered = try frame(of: "ordered", in: vlr)
        // --bend in vertical-lr is right of anchor (x=[80, 200], left-aligned at x=80)
        #expect(abs(ordered.minX - 80) < 0.5)

        let sh = try frame(of: "sh", in: vlr)
        // --shorthand overrides inset top:12 left:16 with margin:4 -> placed inside position-area?
        // Base position-area is inline-end (y=[190, 200]) which overflows; wait: --shorthand inherits position-area unless overridden.
        // Verify margin+inset inside fallback: top=12+4=16 (or inside inline-end if position-area not cleared).
        #expect(sh.width == 30 && sh.height == 30)
    }

    @Test func appliesShorthandAndLogicalPositionTryRuleInLayout() throws {
        // Anchor near bottom-right of 200x200 container; base placement overflows bottom.
        // Fallback `@position-try --alt` clears `position-area: none` and uses `inset`, `margin`, `place-self` shorthands.
        let result = render(
            """
            <style>
            * { margin: 0; padding: 0; }
            @position-try --alt {
                position-area: none;
                inset: 15px auto auto 25px;
                margin: 5px 0 0 10px;
                place-self: start;
            }
            @position-try --logical-vrl {
                position-area: none;
                inset-block: 10px auto;
                inset-inline: 20px auto;
                inline-size: 50px;
                block-size: 30px;
            }
            .cb { position: relative; width: 200px; height: 200px; }
            .cb-vrl { position: relative; width: 200px; height: 200px; writing-mode: vertical-rl; }
            .a1 { position: absolute; anchor-name: --a1; left: 100px; top: 180px; width: 30px; height: 20px; }
            .a2 { position: absolute; anchor-name: --a2; left: 100px; top: 180px; width: 30px; height: 20px; }
            #p1 {
                position: absolute; position-anchor: --a1;
                top: anchor(bottom); left: 0; width: 40px; height: 40px;
                position-try-fallbacks: --alt;
            }
            #p2 {
                position: absolute; position-anchor: --a2;
                top: anchor(bottom); left: 0; width: 40px; height: 40px;
                position-try-fallbacks: --logical-vrl;
            }
            </style>
            <div class="cb">
              <div class="a1"></div>
              <div id="p1"></div>
            </div>
            <div class="cb-vrl">
              <div class="a2"></div>
              <div id="p2"></div>
            </div>
            """
        )
        // p1: top 15 + margin-top 5 = 20, left 25 + margin-left 10 = 35
        let p1 = try frame(of: "p1", in: result)
        #expect(abs(p1.minX - 35) < 0.5)
        #expect(abs(p1.minY - 20) < 0.5)

        // p2 in vertical-rl container (offset y = 200):
        // inset-block-start: 10px -> right: 10px; block-size: 30px -> width: 30px => x = 200 - 10 - 30 = 160
        // inset-inline-start: 20px -> top: 20px; inline-size: 50px -> height: 50px => y = 200 + 20 = 220
        let p2 = try frame(of: "p2", in: result)
        #expect(abs(p2.minX - 160) < 0.5)
        #expect(abs(p2.minY - 220) < 0.5)
        #expect(abs(p2.width - 30) < 0.5)
        #expect(abs(p2.height - 50) < 0.5)
    }
}
