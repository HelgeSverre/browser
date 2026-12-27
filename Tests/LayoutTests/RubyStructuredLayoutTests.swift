import CoreGraphics
import CoreText
import DOM
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("CSS Ruby Layout 1 structured <rb>/<rtc>, spanning annotations, and dual-sided tracks")
struct RubyStructuredLayoutTests {
    private struct DrawnText {
        let text: String
        let origin: CGPoint
        let fontSize: Double
    }

    private func layout(
        _ html: String,
        css: String = "",
        viewport: CGSize = CGSize(width: 400, height: 300)
    ) -> LayoutEngine {
        let doc = HTMLParser.parse(html)
        return LayoutEngine(doc, css: css, viewport: viewport, images: [:], fonts: [:])
    }

    private func drawnTexts(in engine: LayoutEngine) -> [DrawnText] {
        var result: [DrawnText] = []
        for command in engine.paint(scroll: 0).displayList.commands {
            if case .text(let text, let font, _, let origin, _) = command {
                result.append(DrawnText(text: text, origin: origin, fontSize: Double(CTFontGetSize(font))))
            }
        }
        return result
    }

    @Test("explicit <rb> bases pair 1:1 with parallel <rt> annotations and ignore inter-element whitespace")
    func rbPairedWithParallelRTs() throws {
        let engine = layout(
            """
            <!doctype html><body><p style="margin:0"><ruby>
              <rb>First</rb>
              <rb>Second</rb>
              <rt>one</rt>
              <rt>two</rt>
            </ruby></p></body>
            """
        )
        let texts = drawnTexts(in: engine)
        let firstBase = try #require(texts.first { $0.text == "First" })
        let secondBase = try #require(texts.first { $0.text == "Second" })
        let firstRT = try #require(texts.first { $0.text == "one" })
        let secondRT = try #require(texts.first { $0.text == "two" })

        // Bases sit on the same baseline in horizontal order.
        #expect(abs(firstBase.origin.y - secondBase.origin.y) < 0.5)
        #expect(secondBase.origin.x > firstBase.origin.x + 10)
        // Each <rt> sits above its paired <rb> (not stacked on the same base).
        #expect(firstRT.origin.y < firstBase.origin.y)
        #expect(secondRT.origin.y < secondBase.origin.y)
        #expect(abs(firstRT.origin.y - secondRT.origin.y) < 0.5)
        #expect(firstRT.origin.x < secondBase.origin.x)
        #expect(secondRT.origin.x >= secondBase.origin.x - 2)
    }

    @Test("two unspecified <rtc> levels alternate opposite sides (over and under) with accurate baselines")
    func dualSidedAlternatingRTCTracks() throws {
        // Default ruby-position: over -> first <rtc> goes over, second unspecified <rtc> alternates to under.
        let engine = layout(
            """
            <!doctype html><body><p style="margin:0">Pre <ruby>
              <rb>AA</rb>
              <rb>BB</rb>
              <rtc><rt>a1</rt><rt>b1</rt></rtc>
              <rtc><rt>a2</rt><rt>b2</rt></rtc>
            </ruby> Post</p><p style="margin:0">Next</p></body>
            """
        )
        let texts = drawnTexts(in: engine)
        let pre = try #require(texts.first { $0.text.contains("Pre") })
        let aa = try #require(texts.first { $0.text == "AA" })
        let bb = try #require(texts.first { $0.text == "BB" })
        let a1 = try #require(texts.first { $0.text == "a1" })
        let b1 = try #require(texts.first { $0.text == "b1" })
        let a2 = try #require(texts.first { $0.text == "a2" })
        let b2 = try #require(texts.first { $0.text == "b2" })
        let next = try #require(texts.first { $0.text == "Next" })

        // Base aligns on the same baseline as sibling text "Pre".
        #expect(abs(aa.origin.y - pre.origin.y) < 0.5)
        #expect(abs(bb.origin.y - pre.origin.y) < 0.5)
        // First <rtc> is over (above base baseline); second <rtc> alternates to under (below base baseline).
        #expect(a1.origin.y < aa.origin.y - 4)
        #expect(b1.origin.y < bb.origin.y - 4)
        #expect(a2.origin.y > aa.origin.y + 4)
        #expect(b2.origin.y > bb.origin.y + 4)
        // Column pairing: a1/a2 sit over/under AA, b1/b2 sit over/under BB.
        #expect(b1.origin.x > a1.origin.x + 8)
        #expect(b2.origin.x > a2.origin.x + 8)
        // Subsequent paragraph is pushed below the under annotation track.
        #expect(next.origin.y > a2.origin.y + 4)

        // When <ruby> sets ruby-position: under, first <rtc> goes under and second unspecified <rtc> alternates to over!
        let flipped = layout(
            """
            <!doctype html><body><p style="margin:0"><ruby style="ruby-position: under">
              <rb>AA</rb>
              <rtc><rt>first</rt></rtc>
              <rtc><rt>second</rt></rtc>
            </ruby></p></body>
            """
        )
        let fTexts = drawnTexts(in: flipped)
        let fBase = try #require(fTexts.first { $0.text == "AA" })
        let fFirst = try #require(fTexts.first { $0.text == "first" })
        let fSecond = try #require(fTexts.first { $0.text == "second" })
        #expect(fFirst.origin.y > fBase.origin.y + 4)
        #expect(fSecond.origin.y < fBase.origin.y - 4)
    }

    @Test("explicit ruby-position on both <rtc> containers stacks both tracks on the declared side")
    func explicitSameSideStackedRTCTracks() throws {
        let engine = layout(
            """
            <!doctype html><body><p style="margin:0"><ruby>
              <rb>Base</rb>
              <rtc style="ruby-position: over"><rt>inner</rt></rtc>
              <rtc style="ruby-position: over"><rt>outer</rt></rtc>
            </ruby></p></body>
            """
        )
        let texts = drawnTexts(in: engine)
        let base = try #require(texts.first { $0.text == "Base" })
        let inner = try #require(texts.first { $0.text == "inner" })
        let outer = try #require(texts.first { $0.text == "outer" })

        // Both tracks sit above the base, with `outer` stacked above `inner`.
        #expect(inner.origin.y < base.origin.y - 4)
        #expect(outer.origin.y < inner.origin.y - 4)
    }

    @Test("text-only <rtc> spans across all bases in the segment alongside a parallel <rtc>")
    func spanningTextOnlyRTCWithParallelRTC() throws {
        let engine = layout(
            """
            <!doctype html><body><p style="margin:0"><ruby style="ruby-align: center">
              <rb>East</rb>
              <rb>West</rb>
              <rtc><rt>e</rt><rt>w</rt></rtc>
              <rtc style="font-size: 50%; line-height: 1">SpanningLabel</rtc>
            </ruby></p></body>
            """
        )
        let texts = drawnTexts(in: engine)
        let east = try #require(texts.first { $0.text == "East" })
        let west = try #require(texts.first { $0.text == "West" })
        let rtE = try #require(texts.first { $0.text == "e" })
        let rtW = try #require(texts.first { $0.text == "w" })
        let span = try #require(texts.first { $0.text == "SpanningLabel" })

        // Parallel <rt>s sit above their respective bases; spanning <rtc> sits below both bases.
        #expect(rtE.origin.y < east.origin.y - 4)
        #expect(rtW.origin.y < west.origin.y - 4)
        #expect(span.origin.y > east.origin.y + 4)
        #expect(west.origin.x > east.origin.x + 15)
        // Spanning label is horizontally centered across the combined East+West segment.
        #expect(span.origin.x > east.origin.x)
        #expect(span.origin.x < west.origin.x + 20)

        // Wide spanning <rtc> expands the atomic ruby box width so following text never overlaps it.
        let wide = layout(
            """
            <!doctype html><body><p style="margin:0"><ruby>
              <rb>A</rb><rb>B</rb>
              <rtc style="font-size: 50%; line-height: 1">VeryLongSpanningAnnotation</rtc>
            </ruby>!</p></body>
            """
        )
        let wideTexts = drawnTexts(in: wide)
        let spanWide = try #require(wideTexts.first { $0.text == "VeryLongSpanningAnnotation" })
        let bang = try #require(wideTexts.first { $0.text == "!" })
        #expect(bang.origin.x > spanWide.origin.x + 80)
    }

    @Test("multiple segments in one <ruby> and <rp> suppression remain intact")
    func multiSegmentAndRPSuppression() throws {
        let engine = layout(
            """
            <!doctype html><body><p style="margin:0"><ruby>
              <rb>One</rb><rp>(</rp><rt>1</rt><rp>)</rp>
              <rb>Two</rb><rp>(</rp><rt>2</rt><rp>)</rp>
            </ruby></p></body>
            """
        )
        let texts = drawnTexts(in: engine)
        #expect(!texts.contains { $0.text == "(" || $0.text == ")" })
        let one = try #require(texts.first { $0.text == "One" })
        let two = try #require(texts.first { $0.text == "Two" })
        let rt1 = try #require(texts.first { $0.text == "1" })
        let rt2 = try #require(texts.first { $0.text == "2" })
        #expect(two.origin.x > one.origin.x + 15)
        #expect(rt1.origin.y < one.origin.y - 4)
        #expect(rt2.origin.y < two.origin.y - 4)
        #expect(rt2.origin.x > rt1.origin.x + 15)
    }
}
