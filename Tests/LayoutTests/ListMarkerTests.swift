import CoreGraphics
import CoreText
import DOM
import Foundation
import Graphics
import HTML
import Layout
import Testing

@testable import CSS

/// CSS Lists 3. At 16px, Times has an ascent of 14px, which makes a bullet 5px wide and puts it 7px
/// below the top of the line.
@Suite("List markers and counters")
struct ListMarkerTests {
    private let base = "body { margin:0; font:16px Times } ul, ol { margin:0 }"

    private func commands(
        _ html: String,
        css: String = "",
        images: [String: CGImage] = [:]
    ) -> [DrawCommand] {
        LayoutEngine.render(
            HTMLParser.parse("<body>\(html)</body>"),
            css: base + css,
            viewport: CGSize(width: 200, height: 200),
            images: images
        ).displayList.commands
    }

    /// The runs of text in reading order.
    private func texts(_ commands: [DrawCommand]) -> [(text: String, color: Color, origin: CGPoint)] {
        let texts = commands.compactMap { command -> (text: String, color: Color, origin: CGPoint)? in
            guard case .text(let text, _, let color, let origin, _) = command,
                !text.allSatisfy(\.isWhitespace)
            else { return nil }
            return (text, color, origin)
        }
        return texts.sorted { ($0.origin.y, $0.origin.x) < ($1.origin.y, $1.origin.x) }
    }

    /// The text on the page without its white space.
    private func written(_ commands: [DrawCommand]) -> String {
        String(texts(commands).map(\.text).joined().filter { !$0.isWhitespace })
    }

    private func fills(_ commands: [DrawCommand]) -> [CGRect] {
        commands.compactMap {
            if case .fill(let rect, Color(0, 0, 0, 1), _) = $0 { return rect }
            return nil
        }
    }

    @Test(arguments: [
        ("<ol><li>a<li>b</ol>", "1.a2.b"),
        ("<ol start=-1><li>a<li>b</ol>", "-1.a0.b"),
        ("<ol><li>a<li value=7>b<li>c</ol>", "1.a7.b8.c"),
        ("<ol reversed><li>a<li>b<li>c</ol>", "3.a2.b1.c"),
        ("<ol reversed start=9><li>a<li>b</ol>", "9.a8.b"),
        ("<ol reversed><li>a<li value=7>b<li>c</ol>", "8.a7.b6.c"),
        ("<ol><li>a<ol><li>b<li>c</ol><li>d</ol>", "1.a1.b2.c2.d"),
        ("<ol><li>a<li hidden>b<li>c</ol>", "1.a2.c"),
        ("<ol><li>a</ol><ol><li>b</ol>", "1.a1.b"),
        ("<ol><li>a<div><li>b</div><li>c</ol>", "1.a2.b3.c"),
        ("<ol type=A start=27><li>a<li type=i>b</ol>", "AA.axxviii.b"),
        ("<menu style='list-style:decimal'><li>a</menu>", "1.a"),
    ])
    func itemsAreNumbered(html: String, expected: String) {
        #expect(written(commands(html)) == expected)
    }

    @Test(arguments: [
        ("counter-reset:section 4; counter-increment:section", "counter(section)", "5a5b"),
        ("counter-reset:section 4", "counter(section) counter(other, lower-roman)", "40a40b"),
        ("counter-increment:section", "counter(section, upper-alpha)", "AaBb"),
        ("counter-reset:section; counter-set:section 3", "'<' counter(section, none) '>'", "<>a<>b"),
    ])
    func countersShowInGeneratedContent(changes: String, content: String, expected: String) {
        let css = "p { \(changes) } p::before { content:\(content) }"
        #expect(written(commands("<p>a</p><p>b</p>", css: css)) == expected)
    }

    @Test func nestedCountersAreJoined() {
        let html = "<ol><li>a<ol><li>b<li>c<ol><li>d</ol></ol><li>e</ol>"
        let css = "li::marker { content:counters(list-item, '.') ')' }"
        #expect(written(commands(html, css: css)) == "1)a1.1)b1.2)c1.2.1)d2)e")
    }

    @Test func countersContinueAroundAndInsideQueryContainers() {
        let html = "<ol><li>a<li class=c>b<p>x</p><p>y</p><li>d</ol>"
        let css = """
            .c { container-type:inline-size; counter-reset:part }
            p { counter-increment:part }
            @container (min-width:50px) { p::before { content:counter(list-item) '-' counter(part) } }
            """
        #expect(written(commands(html, css: css)) == "1.a2.b2-1x2-2y3.d")
    }

    @Test func aContainerCanShowTheFirstCounterAfterItsSizeIsKnown() {
        let html = "<p></p><p></p><div><b></b><section><i>x</i></section></div>"
        let css = """
            p { margin:0; counter-increment:part }
            div { display:flex }
            b { width:120px }
            section { flex:1; container-type:inline-size }
            @container (max-width:100px) { i::before { content:counter(part) } }
            """
        #expect(written(commands(html, css: css)) == "2x")
    }

    @Test(
        arguments: [
            ("outside", "ltr", CGRect(x: 24, y: 7, width: 5, height: 5), 40),
            ("inside", "ltr", CGRect(x: 40, y: 7, width: 5, height: 5), 62),
            ("outside", "rtl", CGRect(x: 171, y: 7, width: 5, height: 5), nil),
        ] as [(String, String, CGRect, CGFloat?)]
    )
    func bulletsStandBesideTheFirstLine(
        position: String,
        direction: String,
        bullet: CGRect,
        text: CGFloat?
    ) {
        let result = commands(
            "<ul dir=\(direction)><li>a</ul>",
            css: "ul { list-style-position:\(position) }"
        )
        #expect(fills(result) == [bullet])
        if let text { #expect(texts(result).first?.origin.x == text) }
    }

    @Test(arguments: ["outside", "inside"], ["0", "10px", "1", "30px"])
    func bulletsLeaveTheLineHeightAlone(position: String, lineHeight: String) {
        let css = "ul { line-height:\(lineHeight); list-style-position:\(position) }"
        let html = "<ul><li>a<li>b<li>c</ul>"
        let result = commands(html, css: css)
        let baselines = texts(commands(html, css: css + "li { list-style:none }")).map(\.origin.y)
        #expect(baselines.count == 3)
        #expect(texts(result).map(\.origin.y) == baselines)
        #expect(fills(result).map(\.minY) == baselines.map { $0 - 7 })
    }

    /// HTML §15.3.8. The page can replace the default by its logical or its physical name.
    @Test(
        arguments: [
            ("", "", 40, 160), ("dir=rtl", "", 0, 160), ("", "direction:rtl", 0, 160),
            ("dir=rtl", "padding-inline-start:0", 0, 200), ("dir=rtl", "padding-right:10px", 0, 190),
            ("dir=rtl", "padding:0", 0, 200), ("dir=rtl", "all:revert", 0, 160),
        ] as [(String, String, CGFloat, CGFloat)]
    )
    func listsArePaddedAtTheirInlineStart(
        attribute: String,
        style: String,
        x: CGFloat,
        width: CGFloat
    ) throws {
        let document = HTMLParser.parse("<body><ul \(attribute) style='\(style)'><li>a</ul></body>")
        let result = LayoutEngine.render(document, css: base, viewport: CGSize(width: 200, height: 200))
        let item = try #require(document.descendants.first { $0.tag == "li" })
        let frame = try #require(result.frames[ObjectIdentifier(item)])
        #expect(frame.minX == x && frame.width == width)
    }

    @Test func nestedListsUseOtherShapes() {
        let result = commands("<ul><li>a<ul><li>b<ul><li>c</ul></ul></ul>")
        let circles = result.filter { if case .stroke = $0 { return true } else { return false } }
        #expect(circles.count == 1)
        let square = result.contains {
            if case .fill(let rect, _, let radii) = $0 { return rect.width == 5 && radii == .zero }
            return false
        }
        #expect(square)
    }

    @Test(arguments: [
        "", "li::marker { font-size:32px }", "li { line-height:40px } li::marker { line-height:10px }",
        "p { margin-top:30px }", "li { padding-top:9px; border-top:3px solid red }",
    ])
    func outsideMarkersShareTheBaselineOfTheFirstLine(css: String) throws {
        for content in ["a", "<p>a</p>", "<section><p>a</p></section>"] {
            let result = texts(commands("<ol><li>\(content)</ol>", css: "p { margin:0 }" + css))
            let marker = try #require(result.first)
            let text = try #require(result.last)
            #expect(marker.text.hasPrefix("1") && text.text == "a")
            #expect(marker.origin.y == text.origin.y, "\(content)")
            #expect(marker.origin.x < 40 && text.origin.x == 40)
        }
    }

    @Test(arguments: ["outside", "inside"])
    func anEmptyItemHasRoomForItsMarker(position: String) throws {
        let result = texts(
            commands("<ol><li><li>b</ol>", css: "li { line-height:30px; list-style-position:\(position) }")
        )
        #expect(result.count == 3)
        #expect(result[1].origin.y - result[0].origin.y == 30)
        let bare = commands("<ol><li><li>b</ol>", css: "ol { list-style:none } li { line-height:30px }")
        #expect(texts(bare).first?.origin.y == result[0].origin.y)
    }

    @Test func markerRulesSetItsContentColorAndFont() throws {
        let css = """
            li { color:blue; text-decoration:underline }
            li::marker { content:counter(list-item) ') '; color:red; font-size:20px; margin:50px }
            .plain::marker { content:none }
            """
        let result = commands("<ol><li>a<li class=plain>b</ol>", css: css)
        #expect(written(result) == "1)ab")
        let marker = try #require(texts(result).first)
        #expect(marker.color == Color(1, 0, 0, 1) && marker.origin.x < 40)
        let sizes = result.compactMap { command -> CGFloat? in
            if case .text("a", _, _, _, _) = command { return nil }
            if case .text("b", _, _, _, _) = command { return nil }
            if case .text(_, let font, _, _, _) = command { return CTFontGetSize(font) }
            return nil
        }
        #expect(Set(sizes) == [20])

        let generated = commands(
            "<ul><li>main</li></ul><p>plain</p>",
            css: """
                li::marker { content:'N '; color:green }
                li::before, li::after { display:list-item; list-style-position:inside; content:'item' }
                li::before::marker { content:'L '; color:red }
                li::after::marker { content:'R '; color:blue }
                p::before { display:block; content:'block' }
                p::before::marker { content:'X ' }
                """
        )
        let runs = texts(generated)
        #expect(runs.contains { $0.text.hasPrefix("L") && $0.color == Color(1, 0, 0, 1) })
        #expect(runs.contains { $0.text.hasPrefix("R") && $0.color == Color(0, 0, 1, 1) })
        #expect(runs.count { $0.text.hasPrefix("N") } == 1)
        #expect(!written(generated).contains("X"))
    }

    @Test(arguments: [
        ("list-style:none", "a"), ("list-style:'-' inside", "-a"), ("list-style-type:'x '", "xa"),
        ("list-style-type:lower-greek", "\u{3B1}.a"), ("list-style-type:unknown", "1.a"),
        ("list-style:url(missing) lower-roman", "i.a"), ("display:block", "a"),
    ])
    func theTypeSelectsTheMarker(declaration: String, expected: String) {
        let result = commands("<ul><li>a</ul>", css: "li { \(declaration) }")
        #expect(written(result) == expected)
        #expect(fills(result).isEmpty)
    }

    @Test(arguments: [
        ("outside", CGRect(x: 23, y: 8, width: 10, height: 6)),
        ("inside", CGRect(x: 40, y: 8, width: 10, height: 6)),
    ])
    func imagesStandOnTheBaseline(position: String, expected: CGRect) throws {
        let context = try #require(
            CGContext(
                data: nil,
                width: 10,
                height: 6,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        let image = try #require(context.makeImage())
        func expectImage(_ result: [DrawCommand]) {
            let images = result.compactMap { command -> CGRect? in
                if case .image(_, let rect, _) = command { return rect }
                return nil
            }
            #expect(images == [expected])
            #expect(fills(result).isEmpty)
        }
        let html = "<ul><li>a</ul>"
        let css = "ul { list-style:url(sample) \(position) }"
        expectImage(commands(html, css: css, images: ["sample": image]))

        // The type shows until the image arrives.
        let layout = LayoutEngine(
            HTMLParser.parse("<body>\(html)</body>"),
            css: base + css,
            viewport: CGSize(width: 200, height: 200),
            images: [:],
            fonts: [:]
        )
        #expect(fills(layout.paint(scroll: 0).displayList.commands).count == 1)
        #expect(layout.refreshImages(["sample": DecodedImage(image)]) { _, _ in (nil, nil) })
        expectImage(layout.paint(scroll: 0).displayList.commands)
    }

    @Test func aMarkerStaysBesideItsItemNextToAFloat() {
        let result = commands(
            "<div style='float:left;width:50px;height:90px'></div><ul><li>a</ul>"
        )
        #expect(fills(result).map(\.minX) == [34])
        #expect(texts(result).first?.origin.x == 50)
    }

    @Test func quotesAndFiguresAreIndentedOnBothSides() throws {
        let document = HTMLParser.parse("<body><blockquote>a</blockquote><figure>b</figure></body>")
        let result = LayoutEngine.render(document, css: base, viewport: CGSize(width: 200, height: 200))
        for tag in ["blockquote", "figure"] {
            let node = try #require(document.descendants.first { $0.tag == tag })
            let frame = try #require(result.frames[ObjectIdentifier(node)])
            #expect(frame.minX == 40 && frame.width == 120)
        }
    }

    @Test("Two-value display syntax builds matching flex, grid, table, inline-block, and list-item boxes")
    func twoValueDisplayProducesMatchingBoxes() throws {
        let document = HTMLParser.parse(
            """
            <body>
              <div id="fx" class="fx"><b style="width:20px;height:10px"></b><b style="width:30px;height:10px"></b></div>
              <div id="gr" class="gr"><b style="height:10px"></b><b style="height:10px"></b></div>
              <div id="ib" style="display:flow-root inline;width:25px;height:12px"></div>
              <div id="li" style="display:list-item flow-root;margin-left:24px">a</div>
              <div id="tb" class="tb"><span style="display:table-cell;width:15px;height:10px"></span><span style="display:table-cell;width:25px;height:10px"></span></div>
            </body>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: base + """
                .fx { display: flex block }
                .gr { display: block grid; grid-template-columns: 40px 50px }
                .tb { display: table inline; border-spacing: 0 }
                """,
            viewport: CGSize(width: 200, height: 200)
        )
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }
        let fx = try #require(document.descendants.first { $0["id"] == "fx" })
        let fxItems = fx.children.compactMap { result.frames[ObjectIdentifier($0)] }
        #expect(fxItems.count == 2)
        #expect(fxItems[1].minX == fxItems[0].maxX)
        let gr = try #require(document.descendants.first { $0["id"] == "gr" })
        let grItems = gr.children.compactMap { result.frames[ObjectIdentifier($0)] }
        #expect(grItems.map(\.width) == [40, 50])
        #expect((try frame("ib")).size == CGSize(width: 25, height: 12))
        let tb = try frame("tb")
        #expect(tb.width == 40)
        #expect(fills(result.displayList.commands).count == 1)
    }

    @Test func summaryDisclosureMarkerSupportsClosedOpenWebkitHidingAndStyling() throws {
        func triangleImages(in commands: [DrawCommand]) -> [(image: CGImage, bounds: CGRect)] {
            var images: [(CGImage, CGRect)] = []
            for command in commands {
                switch command {
                case .image(let image, let bounds, _): images.append((image, bounds))
                case .group(_, _, let nested): images += triangleImages(in: nested)
                default: break
                }
            }
            return images
        }

        func pixelRGBA(_ image: CGImage, x: Int, y: Int) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 4)
            let context = CGContext(
                data: &bytes,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
            context?.draw(
                image,
                in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height)
            )
            return bytes
        }

        let closedHTML = "<details><summary>Item</summary></details>"
        let openHTML = "<details open><summary>Item</summary></details>"

        let closed = triangleImages(in: commands(closedHTML))
        let open = triangleImages(in: commands(openHTML))
        #expect(closed.count == 1)
        #expect(open.count == 1)
        let closedImage = try #require(closed.first?.image)
        let openImage = try #require(open.first?.image)
        // Closed triangle points right (center-right filled, top-right empty).
        #expect(pixelRGBA(closedImage, x: closedImage.width - 2, y: closedImage.height / 2)[3] > 0)
        #expect(pixelRGBA(closedImage, x: closedImage.width - 2, y: 1)[3] == 0)
        // Open triangle points down (top-center filled, bottom-left empty).
        #expect(pixelRGBA(openImage, x: openImage.width / 2, y: 1)[3] > 0)
        #expect(pixelRGBA(openImage, x: 1, y: openImage.height - 2)[3] == 0)

        // `summary::-webkit-details-marker { display: none; }` and `list-style: none` hide the marker;
        // standard `summary::marker { display: none; }` keeps it visible per CSS Lists 3.
        #expect(
            triangleImages(
                in: commands(closedHTML, css: " summary::-webkit-details-marker { display: none; }")
            ).isEmpty
        )
        #expect(triangleImages(in: commands(closedHTML, css: " summary { list-style: none; }")).isEmpty)
        #expect(
            triangleImages(in: commands(closedHTML, css: " summary::marker { display: none; }")).count == 1
        )

        // `::-webkit-details-marker` preserves `::marker` color when only font-size is overridden.
        let styled = triangleImages(
            in: commands(
                closedHTML,
                css: " summary::marker { color: red; } summary::-webkit-details-marker { font-size: 24px; }"
            )
        )
        let styledEntry = try #require(styled.first)
        let closedWidth = try #require(closed.first?.bounds.width)
        #expect(styledEntry.bounds.width > closedWidth)
        let redSample = pixelRGBA(styledEntry.image, x: 2, y: styledEntry.image.height / 2)
        #expect(redSample[0] > 200 && redSample[1] < 20)

        // `::marker { content: "+ "; }` replaces the triangle with text.
        let replaced = commands(closedHTML, css: " summary::marker { content: '+ '; }")
        #expect(triangleImages(in: replaced).isEmpty)
        #expect(written(replaced).contains("+Item"))
    }

    @Test func customCounterStyleRulesFormatMarkersAndCounters() {
        let css = """
            @counter-style capped {
                system: fixed;
                symbols: "A" "B";
                prefix: "[";
                suffix: "] ";
                fallback: decimal;
            }
            @counter-style stars { system: symbolic; symbols: "*"; suffix: " "; }
            @counter-style binary { system: numeric; symbols: "0" "1"; pad: 3 "0"; }
            @counter-style ext-stars { system: extends stars; prefix: "<"; }
            @counter-style disc { system: cyclic; symbols: "#"; suffix: " "; }
            ol.capped { list-style-type: capped; }
            ol.stars { list-style-type: stars; }
            ol.ext-stars { list-style-type: ext-stars; }
            p { counter-increment: n; }
            p::before { content: counter(n, binary) ":"; }
            """
        let html =
            "<ol class='capped'><li>x<li>y<li>z</ol>"
            + "<ol class='stars'><li>u<li>v</ol>"
            + "<ol class='ext-stars'><li>w</ol>"
            + "<ul><li>m</ul>"
            + "<p>a</p><p>b</p>"
        // Initial rule's prefix/suffix apply even on item 3 falling back to decimal.
        #expect(
            written(commands(html, css: css))
                == "[A]x[B]y[3]z*u**v<*w#m001:a010:b"
        )
        let nested = commands(
            "<ol><li>a<ol><li>b<li>c</ol></ol>",
            css: """
                @counter-style ext-bin { system: numeric; symbols: "0" "1"; }
                li::marker { content: counters(list-item, ".", ext-bin) ") "; }
                """
        )
        #expect(written(nested) == "1)a1.1)b1.10)c")
    }

    @Test("CSS Counter Styles 3 symbols() validates, serializes, and renders list markers")
    func symbolsFunctionValidationAndListMarkers() {
        // Validation and canonical serialization (default `symbolic` omitted).
        for (input, expected) in [
            ("symbols(\"*\" \"†\")", "symbols(\"*\" \"†\")"),
            ("symbols(symbolic '*' '†')", "symbols(\"*\" \"†\")"),
            ("symbols(CYCLIC \"a\" \"b\")", "symbols(cyclic \"a\" \"b\")"),
            ("symbols(numeric \"0\" \"1\")", "symbols(numeric \"0\" \"1\")"),
            ("symbols(alphabetic \"a\" \"b\")", "symbols(alphabetic \"a\" \"b\")"),
            ("symbols(fixed \"I\" \"II\")", "symbols(fixed \"I\" \"II\")"),
            ("symbols(fixed \"only\")", "symbols(fixed \"only\")"),
        ] {
            #expect(StyleSheet.supports("list-style-type: \(input)"), "list-style-type: \(input)")
            #expect(CSSParser.normalizedValue(input, for: "list-style-type") == expected, "\(input)")
        }
        #expect(StyleSheet.supports("list-style: inside symbols(cyclic \"*\" \"†\")"))
        #expect(StyleSheet.supports("list-style: symbols(\"a\" \"b\") none"))

        for invalid in [
            "symbols()",
            "symbols(cyclic)",
            "symbols(symbolic)",
            "symbols(alphabetic \"a\")",
            "symbols(numeric \"0\")",
            "symbols(additive \"a\" \"b\")",
            "symbols(extends decimal \"a\")",
            "symbols(fixed 2 \"a\" \"b\")",
            "symbols(cyclic a b)",
            "symbols(\"a\" cyclic)",
            "symbols(cyclic \"a\", \"b\")",
        ] {
            #expect(!StyleSheet.supports("list-style-type: \(invalid)"), "list-style-type: \(invalid)")
            #expect(!StyleSheet.supports("list-style: inside \(invalid)"), "list-style: \(invalid)")
        }

        // Rendering all 5 systems via list-style-type and list-style shorthand (suffix is " ").
        let css = """
            ol.sym { list-style-type: symbols("*" "†"); }
            ol.cyc { list-style: inside symbols(cyclic "A" "B"); }
            ol.num { list-style-type: symbols(numeric "0" "1"); }
            ol.alp { list-style-type: symbols(alphabetic "a" "b"); }
            ol.fix { list-style-type: symbols(fixed "I" "II"); }
            """
        let htmlA =
            "<ol class='sym'><li>1<li>2<li>3<li>4</ol>"
            + "<ol class='cyc'><li>1<li>2<li>3</ol>"
            + "<ol class='num' start='0'><li>z<li>o<li>t<li>f</ol>"
        #expect(written(commands(htmlA, css: css)) == "*1†2**3††4A1B2A30z1o10t11f")
        let htmlB =
            "<ol class='alp'><li>1<li>2<li>3</ol>"
            + "<ol class='fix'><li>1<li>2<li>3</ol>"
        #expect(written(commands(htmlB, css: css)) == "a1b2aa3I1II233")
    }
}
