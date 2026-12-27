import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("SVG <text> CSS unicode-bidi and per-<tspan> direction reordering")
struct SVGTextBidiTests {
    private func textLayout(
        _ svgBody: String,
        css: String = "",
        id: String = "t",
        size: CGSize = CGSize(width: 300, height: 100)
    ) throws -> SVGTextLayout {
        let html = """
            <!doctype html>
            <html><body style='margin:0'>
            <svg width='\(Int(size.width))' height='\(Int(size.height))' viewBox='0 0 \(Int(size.width)) \(Int(size.height))'>
            \(svgBody)
            </svg>
            </body></html>
            """
        let doc = HTMLParser.parse(html)
        let engine = LayoutEngine(doc, css: css, viewport: size, images: [:], fonts: [:])
        let target = try #require(doc.elementByID(.unicode(id)))
        return try #require(engine.svgTextLayout(of: target))
    }

    @Test(
        "unicode-bidi: bidi-override reverses character order on <text> and <tspan> without emitting control glyphs"
    )
    func bidiOverrideOnTextAndTspan() throws {
        // Root <text> with direction: rtl and unicode-bidi: bidi-override reverses "ABC" -> visual C, B, A.
        let rootOverride = try textLayout(
            "<text id='t' x='200' y='40' font-size='20' style='direction: rtl; unicode-bidi: bidi-override'>ABC</text>"
        )
        #expect(rootOverride.characters.count == 3)
        #expect(rootOverride.glyphs.count == 3)
        #expect(rootOverride.characters[2].origin.x < rootOverride.characters[1].origin.x)
        #expect(rootOverride.characters[1].origin.x < rootOverride.characters[0].origin.x)

        // Presentation attribute `unicode-bidi="bidi-override"` also works.
        let attrOverride = try textLayout(
            "<text id='t' x='200' y='40' font-size='20' direction='rtl' unicode-bidi='bidi-override'>ABC</text>"
        )
        #expect(attrOverride.characters.count == 3)
        #expect(attrOverride.glyphs.count == 3)
        #expect(attrOverride.characters[2].origin.x < attrOverride.characters[0].origin.x)

        // Nested <tspan> RTL override inside LTR <text> with strong Latin neighbors:
        // "X" + RLO("AB") + "Y" -> visual X, B, A, Y.
        let nestedOverride = try textLayout(
            "<text id='t' x='10' y='40' font-size='20'>X<tspan style='direction: rtl; unicode-bidi: bidi-override'>AB</tspan>Y</text>"
        )
        #expect(nestedOverride.characters.count == 4)
        #expect(nestedOverride.glyphs.count == 4)
        #expect(nestedOverride.characters[0].origin.x < nestedOverride.characters[2].origin.x)
        #expect(nestedOverride.characters[2].origin.x < nestedOverride.characters[1].origin.x)
        #expect(nestedOverride.characters[1].origin.x < nestedOverride.characters[3].origin.x)

        // With weak digit neighbors ("1" / "2"), `isolate-override` (RLI+RLO...PDF+PDI) isolates
        // trailing '2' so visual order stays 1, B, A, 2 (unlike non-isolated `bidi-override`).
        let isolatedDigits = try textLayout(
            "<text id='t' x='10' y='40' font-size='20'>1<tspan style='direction: rtl; unicode-bidi: isolate-override'>AB</tspan>2</text>"
        )
        #expect(isolatedDigits.characters.count == 4)
        #expect(isolatedDigits.glyphs.count == 4)
        #expect(isolatedDigits.characters[0].origin.x < isolatedDigits.characters[2].origin.x)
        #expect(isolatedDigits.characters[2].origin.x < isolatedDigits.characters[1].origin.x)
        #expect(isolatedDigits.characters[1].origin.x < isolatedDigits.characters[3].origin.x)
    }

    @Test("unicode-bidi: embed and isolate honor per-<tspan>/<a> direction and prevent direction bleed")
    func embedAndIsolateOnTspanAndAnchor() throws {
        // Embed: in LTR text, RTL-embedded <tspan> puts trailing neutral "!" to the LEFT of "אב".
        let embed = try textLayout(
            "<text id='t' x='10' y='40' font-size='20'>X <tspan style='direction: rtl; unicode-bidi: embed'>אב!</tspan></text>"
        )
        // Indices: 0='X', 1=' ', 2='א', 3='ב', 4='!'.
        // Inside RTL embedding: visual order is '!', 'ב', 'א'.
        #expect(embed.characters.count == 5)
        #expect(embed.glyphs.count == 5)
        #expect(embed.characters[4].origin.x < embed.characters[3].origin.x)
        #expect(embed.characters[3].origin.x < embed.characters[2].origin.x)

        // Isolate vs normal: two Hebrew spans separated by " - " in an LTR <text>.
        // Without isolate, UAX #9 merges them across " - " so the second span appears LEFT of the first.
        let normal = try textLayout(
            "<text id='t' x='10' y='40' font-size='20' direction='ltr'><tspan>א</tspan> - <tspan>ב</tspan></text>"
        )
        // Indices: 0='א', 1=' ', 2='-', 3=' ', 4='ב'.
        #expect(normal.characters[4].origin.x < normal.characters[0].origin.x)

        // With unicode-bidi: isolate on <tspan>/<a>, each span is isolated so 'א' stays LEFT of '-' and 'ב' stays RIGHT.
        let isolated = try textLayout(
            "<text id='t' x='10' y='40' font-size='20' direction='ltr'><tspan style='unicode-bidi: isolate'>א</tspan> - <a style='unicode-bidi: isolate'>ב</a></text>"
        )
        #expect(isolated.characters.count == 5)
        #expect(isolated.glyphs.count == 5)
        #expect(isolated.characters[0].origin.x < isolated.characters[2].origin.x)
        #expect(isolated.characters[2].origin.x < isolated.characters[4].origin.x)

        // isolate-override on <tspan> both reverses Latin characters AND isolates from outer neutrals.
        let isoOverride = try textLayout(
            "<text id='t' x='10' y='40' font-size='20' direction='ltr'><tspan style='direction: rtl; unicode-bidi: isolate-override'>AB</tspan> - <tspan style='direction: rtl; unicode-bidi: isolate-override'>CD</tspan></text>"
        )
        // Indices: 0='A', 1='B', 2=' ', 3='-', 4=' ', 5='C', 6='D'.
        // Visual: 'B', 'A', ' ', '-', ' ', 'D', 'C'.
        #expect(isoOverride.characters.count == 7)
        #expect(isoOverride.glyphs.count == 7)
        #expect(isoOverride.characters[1].origin.x < isoOverride.characters[0].origin.x)
        #expect(isoOverride.characters[0].origin.x < isoOverride.characters[3].origin.x)
        #expect(isoOverride.characters[3].origin.x < isoOverride.characters[6].origin.x)
        #expect(isoOverride.characters[6].origin.x < isoOverride.characters[5].origin.x)
    }

    @Test("unicode-bidi: plaintext resolves first-strong base direction for shaping and text-anchor")
    func plaintextFirstStrongBaseDirectionAndTextAnchor() throws {
        // First strong character is Hebrew ('ש') -> RTL base direction, so text-anchor="start"
        // anchors the RIGHT edge at x=150 (all glyphs lie at x <= 150).
        let rtlPlain = try textLayout(
            "<text id='t' x='150' y='40' font-size='20' text-anchor='start' style='unicode-bidi: plaintext'>123 שלום</text>"
        )
        let rtlEl = try #require(rtlPlain.content.elements.last?.element)
        let rtlBounds = try #require(rtlPlain.bounds(of: rtlEl))
        #expect(abs(rtlBounds.maxX - 150) <= 1.5)
        #expect(rtlBounds.minX < 140)

        // First strong character is Latin ('H') -> LTR base direction, so text-anchor="start"
        // anchors the LEFT edge at x=150 (all glyphs lie at x >= 150).
        let ltrPlain = try textLayout(
            "<text id='t' x='150' y='40' font-size='20' text-anchor='start' style='unicode-bidi: plaintext'>123 Hello</text>"
        )
        let ltrEl = try #require(ltrPlain.content.elements.last?.element)
        let ltrBounds = try #require(ltrPlain.bounds(of: ltrEl))
        #expect(abs(ltrBounds.minX - 150) <= 1.5)
        #expect(ltrBounds.maxX > 160)

        // With text-anchor="end", RTL plaintext anchors the LEFT edge at x=150 (extending rightward).
        let rtlEnd = try textLayout(
            "<text id='t' x='150' y='40' font-size='20' text-anchor='end' style='unicode-bidi: plaintext'>שלום</text>"
        )
        let rtlEndEl = try #require(rtlEnd.content.elements.last?.element)
        let rtlEndBounds = try #require(rtlEnd.bounds(of: rtlEndEl))
        #expect(abs(rtlEndBounds.minX - 150) <= 1.5)
        #expect(rtlEndBounds.maxX > 160)

        // Isolated leading Hebrew span is skipped by UAX #9 P2, so first strong character is 'A' (LTR).
        let skipIsolate = try textLayout(
            "<text id='t' x='150' y='40' font-size='20' text-anchor='start' style='unicode-bidi: plaintext'><tspan style='unicode-bidi: isolate'>שלום</tspan> A</text>"
        )
        let skipEl = try #require(skipIsolate.content.elements.last?.element)
        let skipBounds = try #require(skipIsolate.bounds(of: skipEl))
        #expect(abs(skipBounds.minX - 150) <= 1.5)
    }

    @Test("bidi controls work cleanly inside <textPath> without corrupting character count or offsets")
    func bidiInsideTextPath() throws {
        let layout = try textLayout(
            """
            <defs><path id="p" d="M 10 50 L 290 50"/></defs>
            <text id="t" font-size="20">
              <textPath href="#p" style="direction: rtl; unicode-bidi: bidi-override">ABC</textPath>
            </text>
            """
        )
        #expect(layout.characters.count == 3)
        #expect(layout.glyphs.count == 3)
        // Reversed on horizontal path: 'C' placed to the left of 'B', which is to the left of 'A'.
        #expect(layout.characters[2].origin.x < layout.characters[1].origin.x)
        #expect(layout.characters[1].origin.x < layout.characters[0].origin.x)
    }
}
