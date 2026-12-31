import CSS
import CoreGraphics
import DOM
import Graphics
import HTML
import Layout
import Testing

@Suite struct SizingTests {
    @Test(arguments: [
        ("display:block; min-height:30px", 10),
        ("display:inline-block; height:40px", 15),
        ("display:block; height:8px", 5),
        ("display:flex; height:30px", 5),
    ])
    func buttonCentersFlowContentInPositiveFreeSpace(style: String, top: Int) throws {
        let document = HTMLParser.parse("<button><span></span></button>")
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0 }
                button { \(style); border:1px solid; padding:4px 0 2px; width:80px }
                span { display:block; height:12px }
                """,
            viewport: CGSize(width: 100, height: 80)
        )
        let button = try #require(document.descendants.first { $0.tag == "button" })
        let span = try #require(document.descendants.first { $0.tag == "span" })
        let frame = try #require(result.frames[ObjectIdentifier(button)])
        #expect(result.frames[ObjectIdentifier(span)]?.minY == frame.minY + CGFloat(top))
    }

    @Test(
        "Preferred aspect ratios transfer the definite size and reserve space in normal flow",
        arguments: [
            ("width:84px; --ratio:7 / 3; aspect-ratio:var(--ratio)", 96, 48),
            ("width:84px; aspect-ratio:7/3; box-sizing:border-box", 84, 36),
            ("height:21px; aspect-ratio:2", 54, 33),
            ("width:80px; aspect-ratio:auto 2; box-sizing:border-box", 80, 46),
            ("width:70px; height:13px; aspect-ratio:4/3", 82, 25),
            ("width:80px; aspect-ratio:2; aspect-ratio:1/-3", 92, 52),
            ("width:80px; aspect-ratio:2; aspect-ratio:1/0", 92, 12),
        ]
    )
    func preferredSize(style: String, width: Int, height: Int) throws {
        let document = HTMLParser.parse("<div></div><div></div>")
        let blocks = document.descendants.filter { $0.tag == "div" }
        let result = LayoutEngine.render(
            document,
            css: "div:first-child { padding:6px; \(style) }",
            viewport: CGSize(width: 240, height: 180)
        )
        let first = try #require(result.frames[ObjectIdentifier(blocks[0])])
        let second = try #require(result.frames[ObjectIdentifier(blocks[1])])
        #expect(first.size == CGSize(width: width, height: height))
        #expect(second.minY == first.maxY)
    }

    @Test(
        "A fit-content maximum caps auto and definite block widths",
        arguments: [
            (44, [34, 46, 85, 34, 42]),
            (68, [58, 58, 85, 56, 42]),
            (116, [70, 70, 85, 56, 42]),
        ]
    )
    func fitContentMaximum(available: Int, expected: [Int]) {
        let document = HTMLParser.parse(
            """
            <div><b></b><i></i></div>
            <div style="width:140px"><b></b><i></i></div>
            <div style="box-sizing:border-box; min-width:85px"><b></b><i></i></div>
            <div style="max-width:46px"><b></b><i></i></div>
            <div style="width:32px"><b></b><i></i></div>
            """
        )
        // The two inline blocks can wrap. Including padding and borders,
        // the minimum content needs 46px and the unbroken line needs 70px.
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0 }
                div { margin:0 5px; padding:4px; border:1px solid; max-width:fit-content }
                b, i { display:inline-block; width:36px; height:4px }
                i { width:24px }
                """,
            viewport: CGSize(width: available, height: 300)
        )
        let widths = document.descendants.filter { $0.tag == "div" }.compactMap {
            result.frames[ObjectIdentifier($0)]?.width
        }
        #expect(widths == expected.map { CGFloat($0) })
    }

    @Test(arguments: ["content-box", "border-box"])
    func imageDimensionHintsRespectBoxSizingAndValidCSS(boxSizing: String) throws {
        let document = HTMLParser.parse(
            """
            <img width="46" height="12" style="width:37">
            <img width="25%" height="12" style="height:18px">
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0 }
                img { display:block; box-sizing:\(boxSizing); padding:2px 4px; border:1px solid }
                """,
            viewport: CGSize(width: 240, height: 120)
        )
        let sizes = document.descendants.filter { $0.tag == "img" }.compactMap {
            result.frames[ObjectIdentifier($0)]?.size
        }
        if boxSizing == "content-box" {
            #expect(sizes == [CGSize(width: 56, height: 18), CGSize(width: 70, height: 24)])
        } else {
            #expect(sizes == [CGSize(width: 46, height: 12), CGSize(width: 60, height: 18)])
        }
    }

    @Test(
        "Inline SVG dimensions use the element's length context and the natural ratio for auto",
        arguments: [
            ("width='1.5em' height='.5em'", 36, 12),
            ("width='2.5em' height='1rem' style='font-size:12px'", 30, 16),
            ("width='2em' viewBox='0 0 3 2'", 48, 32),
            ("height='.75em' viewBox='0 0 3 2'", 27, 18),
            ("width='25%' viewBox='0 0 4 1'", 100, 25),
            ("width='3em' height='16' style='width:54px;height:auto'", 54, 12),
            ("width='auto' height='1.25em' viewBox='0 0 4 3'", 40, 30),
            ("width='2em' style='width:40px'", 40, 150),
            ("height='2em'", 300, 48),
            ("width='30' height='15' style='padding:2px'", 34, 19),
        ]
    )
    func inlineSVGDimensions(attributes: String, width: Int, height: Int) throws {
        let document = HTMLParser.parse("<svg \(attributes)></svg>")
        let svg = try #require(document.descendants.first { $0.tag == "svg" })
        let result = LayoutEngine.render(
            document,
            css: "html { font-size:16px } body { margin:0; font-size:24px }",
            viewport: CGSize(width: 400, height: 200)
        )
        #expect(result.frames[ObjectIdentifier(svg)]?.size == CGSize(width: width, height: height))
    }

    /// The container is 200 wide and the natural ratio is 4.
    @Test(
        "An SVG with only a ratio fills the available width",
        arguments: [
            ("", "", 200, 50),
            ("", "display:block", 200, 50),
            ("", "display:block; padding:10px", 200, 65),
            ("", "width:50%", 100, 25),
            ("", "max-width:100px", 100, 25),
            ("", "height:20px", 80, 20),
            ("", "max-height:20px", 80, 20),
            ("", "min-height:60px", 240, 60),
            ("", "float:left", 200, 50),
            ("position:relative", "position:absolute; left:10px; right:30px", 160, 40),
            ("display:flex; align-items:start", "", 200, 50),
            ("display:grid", "", 200, 50),
            // The width of these containers depends on the image, which contributes nothing.
            ("float:left; width:auto", "", 0, 0),
            // A definite height decides the width through the ratio.
            ("height:20px", "height:100%", 80, 20),
            ("height:20px", "max-height:100%", 80, 20),
            ("height:20px", "display:block; height:50%", 40, 10),
            ("display:inline-block; width:auto; height:20px", "height:100%", 80, 20),
            ("position:relative; height:20px", "position:absolute; height:100%", 80, 20),
            ("position:relative; height:20px", "position:absolute; inset:0", 200, 50),
            ("display:flex; height:20px", "", 80, 20),
            ("display:flex; height:20px", "flex-shrink:0; margin:5px 0", 40, 10),
            ("display:flex; height:20px; align-items:center", "", 200, 50),
            ("display:flex; height:20px; align-items:center", "height:100%", 80, 20),
            ("display:inline-flex; width:auto; height:20px", "", 80, 20),
            ("display:inline-flex; width:auto; height:20px; align-items:center", "height:100%", 80, 20),
            // An item with hidden overflow can shrink below the 320 of its ratio.
            ("display:flex; height:80px", "", 200, 80),
            ("display:flex; height:80px", "overflow:visible", 320, 80),
            ("display:flex; align-items:start", "overflow:visible; flex:0 0 0px; width:24px", 24, 6),
            ("display:flex; align-items:start", "overflow:visible; flex:0 0 0px", 200, 50),
        ]
    )
    func ratioOnlySVG(container: String, style: String, width: Double, height: Double) throws {
        let document = HTMLParser.parse(
            "<div style='width:200px; \(container)'><svg viewBox='0 0 40 10' style='\(style)'></svg></div>"
        )
        let svg = try #require(document.descendants.first { $0.tag == "svg" })
        let result = LayoutEngine.render(
            document,
            css: "body { margin:0 }",
            viewport: CGSize(width: 400, height: 200)
        )
        #expect(result.frames[ObjectIdentifier(svg)]?.size == CGSize(width: width, height: height))
    }

    /// The image is 30 by 60, the ratio of the other box is 2 and the container is 200 wide.
    @Test(
        "Limits of the height transfer through the ratio to an automatic width",
        arguments: [
            ("img", "max-height:20px", 10, 20),
            ("img", "min-height:80px; max-width:35px", 35, 80),
            ("img", "height:50px; max-height:20px", 10, 20),
            ("img", "padding:3px; border:1px solid; max-height:20px", 18, 28),
            ("b", "max-height:20px", 40, 20),
            ("b", "min-height:150px", 300, 150),
            ("b", "min-height:150px; max-width:220px", 220, 150),
            ("b", "max-height:20px; min-width:60px", 60, 20),
            ("b", "width:100px; max-height:20px", 100, 20),
            ("b", "float:left; min-height:20px", 40, 20),
            ("b", "box-sizing:border-box; padding:5px; max-height:20px", 40, 20),
        ]
    )
    func transferredLimits(tag: String, style: String, width: Double, height: Double) throws {
        let document = HTMLParser.parse("<div><\(tag) src='a' style='\(style)'></div>")
        let box = try #require(document.descendants.first { $0.tag == tag })
        let layout = try layout(document, css: "div { width:200px } b { aspect-ratio:2 }", image: (30, 60))
        #expect(
            layout.paint(scroll: 0).frames[ObjectIdentifier(box)]?.size
                == CGSize(width: width, height: height)
        )
    }

    @Test(
        "Content widens a box that takes its width from its height",
        arguments: [("", 70), ("overflow:hidden", 40), ("min-width:0", 40), ("float:left", 70)]
    )
    func ratioWidthFitsContent(style: String, width: Double) throws {
        let document = HTMLParser.parse("<b style='\(style)'><i></i></b>")
        let box = try #require(document.descendants.first { $0.tag == "b" })
        let result = LayoutEngine.render(
            document,
            css: "b { display:block; aspect-ratio:2; height:20px } i { display:inline-block; width:70px }",
            viewport: CGSize(width: 400, height: 200)
        )
        #expect(result.frames[ObjectIdentifier(box)]?.size == CGSize(width: width, height: 20))
    }

    @Test(
        "Dimension attributes give media without data a ratio",
        arguments: [
            ("video", "60", "30", "width:40px; height:auto", 40, 20),
            ("video", "60", "30", "width:auto; height:10px", 20, 10),
            ("video", "60", "30", "width:auto; height:auto", 200, 100),
            ("video", "0", "30", "width:40px; height:auto", 40, 150),
            ("img", "100", "50", "", 100, 50),
            ("img", "100", "50", "width:50px; height:auto", 50, 25),
            ("img", "400", "200", "max-width:100%; height:auto", 200, 100),
            ("img", "100", "50", "aspect-ratio:1; width:40px; height:auto", 40, 40),
            ("img", "100", "50", "width:auto; height:auto", 0, 0),
            ("img", "50%", "50", "width:50px; height:auto", 50, 0),
        ]
    )
    func attributeRatio(
        tag: String,
        attributeWidth: String,
        attributeHeight: String,
        style: String,
        width: Double,
        height: Double
    ) throws {
        let document = HTMLParser.parse(
            "<div><\(tag) width='\(attributeWidth)' height='\(attributeHeight)' style='\(style)'></div>"
        )
        let media = try #require(document.descendants.first { $0.tag == tag })
        let result = LayoutEngine.render(
            document,
            css: "body { margin:0 } div { width:200px } img, video { display:block }",
            viewport: CGSize(width: 400, height: 200)
        )
        #expect(result.frames[ObjectIdentifier(media)]?.size == CGSize(width: width, height: height))
    }

    /// The attributes have a ratio of 2 and the image has a ratio of 4.
    @Test func imageReservesSpaceUntilItLoads() throws {
        let document = HTMLParser.parse("<img src='a' width='100' height='50'><p></p>")
        let image = try #require(document.descendants.first { $0.tag == "img" })
        let layout = try layout(document, css: "img { width:80px; height:auto }", image: nil)
        #expect(layout.paint(scroll: 0).frames[ObjectIdentifier(image)]?.height == 40)
        let loaded = try decodedImage(width: 40, height: 10)
        #expect(layout.refreshImages(["a": loaded]) { _, _ in (nil, nil) })
        #expect(layout.paint(scroll: 0).frames[ObjectIdentifier(image)]?.height == 20)
    }

    /// The column is 80 wide and the replaced item is 40 by 20.
    @Test(
        "A column transfers the width of a stretched item through its ratio",
        arguments: [
            ("", "", 80, 40), ("", "max-width:60px", 60, 30), ("", "max-height:30px", 80, 30),
            ("", "margin:5px", 70, 35), ("", "padding:5px", 80, 45), ("height:20px", "", 80, 40),
            ("align-items:start", "", 40, 20), ("align-items:start", "max-height:10px", 20, 10),
            ("", "margin:0 auto", 40, 20), ("", "width:30px", 30, 15),
        ]
    )
    func stretchedColumnRatio(column: String, item: String, width: Double, height: Double) throws {
        let document = HTMLParser.parse("<div style='\(column)'><img src='a' style='\(item)'></div>")
        let image = try #require(document.descendants.first { $0.tag == "img" })
        let css = "div { display:flex; flex-direction:column; width:80px }"
        let layout = try layout(document, css: css, image: (40, 20))
        #expect(
            layout.paint(scroll: 0).frames[ObjectIdentifier(image)]?.size
                == CGSize(width: width, height: height)
        )
    }

    private func decodedImage(width: Int, height: Int) throws -> DecodedImage {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        return DecodedImage(try #require(context?.makeImage()))
    }

    /// Lays out a document in which every box but the text is a block. `image` is the size of `a`.
    private func layout(_ document: Node, css: String, image: (width: Int, height: Int)?) throws
        -> LayoutEngine
    {
        LayoutEngine(
            document,
            sheet: StyleSheet(
                author: "body { margin:0 } div, p, b, img { display:block; margin:0 } " + css,
                userAgent: "",
                viewportWidth: 400
            ),
            viewport: CGSize(width: 400, height: 200),
            images: try image.map { ["a": try decodedImage(width: $0.width, height: $0.height)] } ?? [:],
            fontSources: [],
            scale: 1,
            scrollbarStyle: .overlay
        )
    }

    @Test func imageWithOnlyARatioFillsTheAvailableWidth() throws {
        let document = HTMLParser.parse("<img src='a'><img src='a' style='width:60px'>")
        let context = try #require(
            CGContext(
                data: nil,
                width: 4,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        var image = DecodedImage(
            bitmap: try #require(context.makeImage()),
            naturalSize: CGSize(width: 300, height: 75)
        )
        image.hasIntrinsicDimensions = false
        let result = LayoutEngine(
            document,
            sheet: StyleSheet(
                author: "body { margin:0 } img { display:block }",
                userAgent: "",
                viewportWidth: 400
            ),
            viewport: CGSize(width: 400, height: 200),
            images: ["a": image],
            fontSources: [],
            scale: 1,
            scrollbarStyle: .overlay
        )
        .paint(scroll: 0)
        let sizes = document.descendants.filter { $0.tag == "img" }.compactMap {
            result.frames[ObjectIdentifier($0)]?.size
        }
        #expect(sizes == [CGSize(width: 400, height: 100), CGSize(width: 60, height: 15)])
    }

    @Test("A replaced element keeps its natural width in a narrower container")
    func replacedElementOverflowsNarrowerContainer() {
        let document = HTMLParser.parse(
            """
            <main><img width=30 height=60><video></video><img width=30 height=60 class=fit></main>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0 } main { width:20px; line-height:0 } main * { display:block }
                .fit { max-width:100%; height:auto }
                """,
            viewport: CGSize(width: 500, height: 500)
        )
        let sizes = document.descendants.filter { $0.tag == "img" || $0.tag == "video" }.compactMap {
            result.frames[ObjectIdentifier($0)]?.size
        }
        #expect(
            sizes == [
                CGSize(width: 30, height: 60), CGSize(width: 300, height: 150), CGSize(width: 20, height: 40),
            ]
        )
    }

    @Test func replacedElementPrefersItsNaturalRatioOnlyWithAuto() throws {
        let document = HTMLParser.parse(
            """
            <svg viewBox="0 0 5 2"></svg>
            <svg viewBox="0 0 5 2"></svg>
            <svg viewBox="0 0 5 2"></svg>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                svg { display:block; width:60px; aspect-ratio:3 / 2 }
                svg + svg { aspect-ratio:3 / 2 auto }
                svg:last-child { width:auto; height:16px }
                """,
            viewport: CGSize(width: 160, height: 160)
        )
        let sizes = document.descendants.filter { $0.tag == "svg" }.compactMap {
            result.frames[ObjectIdentifier($0)]?.size
        }
        #expect(
            sizes == [
                CGSize(width: 60, height: 40), CGSize(width: 60, height: 24), CGSize(width: 40, height: 16),
            ]
        )
    }

    @Test func videoReservesFallbackSurfaceThenUsesFrameDimensions() throws {
        let document = HTMLParser.parse("<video></video>")
        let video = try #require(document.descendants.first { $0.tag == "video" })
        let frame = try #require(
            CGContext(
                data: nil,
                width: 240,
                height: 100,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )?.makeImage()
        )
        let fallback = LayoutEngine.render(
            document,
            css: "body { margin:0 } video { display:block }",
            viewport: CGSize(width: 400, height: 200)
        )
        #expect(fallback.frames[ObjectIdentifier(video)]?.size == CGSize(width: 300, height: 150))

        let decoded = DecodedImage(frame)
        let viewport = CGSize(width: 400, height: 200)
        let rendered = LayoutEngine(
            document,
            sheet: LayoutEngine.styleSheet(
                css: "body { margin:0 } video { display:block }",
                scriptingEnabled: true,
                viewport: viewport
            ),
            viewport: viewport,
            images: [:],
            fontSources: [],
            scale: 1,
            scrollbarStyle: .overlay,
            imageProvider: { node, _ in node === video ? (decoded, nil) : (nil, nil) }
        ).paint(scroll: 0)
        #expect(rendered.frames[ObjectIdentifier(video)]?.size == CGSize(width: 240, height: 100))
    }

    @Test func audioIsABoxOnlyForItsControlBar() throws {
        let document = HTMLParser.parse(
            "<audio controls id=bar></audio><audio id=silent></audio><audio controls id=sized></audio>"
        )
        func node(_ id: String) throws -> Node { try #require(document.descendants.first { $0["id"] == id }) }
        let result = LayoutEngine.render(
            document,
            css: "body { margin:0 } audio { display:block } #sized { width:200px }",
            viewport: CGSize(width: 400, height: 200)
        )
        #expect(result.frames[ObjectIdentifier(try node("bar"))]?.size == CGSize(width: 300, height: 44))
        #expect(result.frames[ObjectIdentifier(try node("sized"))]?.size == CGSize(width: 200, height: 44))
        // Without controls there is nothing to show, whatever display the page asks for.
        let plain = LayoutEngine.render(
            document,
            css: "body { margin:0 }",
            viewport: CGSize(width: 400, height: 200)
        )
        #expect(plain.frames[ObjectIdentifier(try node("silent"))] == nil)
        #expect(plain.frames[ObjectIdentifier(try node("bar"))]?.size == CGSize(width: 300, height: 44))
    }

    @Test func iframeUsesReplacedFallbackAndContentBoxGeometry() throws {
        let document = HTMLParser.parse(
            """
            <iframe></iframe>
            <iframe width="120" height="40"></iframe>
            <iframe width="120" height="40" style="width:50%;height:25px;padding:3px;border:4px solid"></iframe>
            """
        )
        let frames = document.descendants.filter { $0.tag == "iframe" }
        let result = LayoutEngine.render(
            document,
            css: "body { margin:0 } iframe { display:block }",
            viewport: CGSize(width: 500, height: 400)
        )

        #expect(
            frames.compactMap { result.frames[ObjectIdentifier($0)]?.size } == [
                CGSize(width: 304, height: 154), CGSize(width: 124, height: 44),
                CGSize(width: 264, height: 39),
            ]
        )
        #expect(
            result.embeddedViewports[ObjectIdentifier(frames[0])]
                == CGRect(x: 2, y: 2, width: 300, height: 150)
        )
    }

    @Test(arguments: [500, 300])
    func iframePercentageWidthResizesAgainstItsContainingBlock(viewportWidth: Int) throws {
        let document = HTMLParser.parse(
            "<iframe style='display:block;width:50%;height:25px;padding:3px;border:4px solid'></iframe>"
        )
        let iframe = try #require(document.descendants.first { $0.tag == "iframe" })
        let result = LayoutEngine.render(
            document,
            css: "body { margin:0 }",
            viewport: CGSize(width: viewportWidth, height: 100)
        )

        #expect(
            result.frames[ObjectIdentifier(iframe)]?.size == CGSize(width: viewportWidth / 2 + 14, height: 39)
        )
    }

    @Test func iframeKeepsTheOtherFallbackDimensionWhenOneAttributeIsSpecified() throws {
        let document = HTMLParser.parse("<iframe width='120'></iframe><iframe height='40'></iframe>")
        let result = LayoutEngine.render(
            document,
            css: "body { margin:0 } iframe { display:block }",
            viewport: CGSize(width: 500, height: 200)
        )

        #expect(
            document.descendants.filter { $0.tag == "iframe" }.compactMap {
                result.frames[ObjectIdentifier($0)]?.size
            } == [CGSize(width: 124, height: 154), CGSize(width: 304, height: 44)]
        )
    }

    @Test func iframeIsAnAtomicInlineSibling() throws {
        let document = HTMLParser.parse("A<iframe width='40' height='20'>fallback</iframe>B")
        let iframe = try #require(document.descendants.first { $0.tag == "iframe" })
        let result = LayoutEngine.render(
            document,
            css: "body { margin:0 }",
            viewport: CGSize(width: 200, height: 80)
        )
        let texts = result.displayList.commands.compactMap { command -> (String, CGPoint)? in
            guard case .text(let text, _, _, let origin, _) = command else { return nil }
            return (text, origin)
        }
        let frame = try #require(result.frames[ObjectIdentifier(iframe)])

        #expect(frame.size == CGSize(width: 44, height: 24))
        #expect(texts.map(\.0) == ["A", "B"])
        #expect(try #require(texts.last?.1.x) >= frame.maxX)
    }

    @Test(arguments: [(300, 300, 300, 90), (80, 80, 120, 0)])
    func rootPercentageHeightResolvesAgainstInitialContainingBlock(
        viewportHeight: Int,
        expectedRootHeight: Int,
        expectedFlexHeight: Int,
        expectedInnerTop: Int
    ) throws {
        let document = HTMLParser.parse(
            """
            <!DOCTYPE html>
            <html>
              <body>
                <main>
                  <section><div id="inner"></div></section>
                  <aside><div id="fill"></div></aside>
                </main>
              </body>
            </html>
            """
        )
        let engine = LayoutEngine(
            document,
            css: """
                html, body { height:100%; margin:0 }
                main { display:flex; min-height:100% }
                section { display:flex; flex-direction:column; justify-content:center; width:100px }
                #inner { height:120px }
                aside { position:relative; flex:1 }
                #fill { position:absolute; inset:0; height:100% }
                """,
            viewport: CGSize(width: 400, height: viewportHeight),
            images: [:],
            fonts: [:]
        )
        let result = engine.paint(scroll: 0)
        let html = try #require(document.descendants.first { $0.tag == "html" })
        let body = try #require(document.descendants.first { $0.tag == "body" })
        let main = try #require(document.descendants.first { $0.tag == "main" })
        let inner = try #require(document.descendants.first { $0["id"] == "inner" })
        let fill = try #require(document.descendants.first { $0["id"] == "fill" })

        #expect(result.frames[ObjectIdentifier(html)]?.height == CGFloat(expectedRootHeight))
        #expect(result.frames[ObjectIdentifier(body)]?.height == CGFloat(expectedRootHeight))
        #expect(result.frames[ObjectIdentifier(main)]?.height == CGFloat(expectedFlexHeight))
        #expect(result.frames[ObjectIdentifier(inner)]?.minY == CGFloat(expectedInnerTop))
        #expect(result.frames[ObjectIdentifier(fill)]?.height == CGFloat(expectedFlexHeight))
        #expect(engine.contentHeight == Double(expectedFlexHeight))
        #expect(result.contentHeight == Double(expectedFlexHeight))
    }

    @Test func rootMinHeightResolvesAgainstViewportWhileAutoRootKeepsBodyPercentageIndefinite() throws {
        let autoDoc = HTMLParser.parse(
            "<!DOCTYPE html><html><body><div id='a'></div><div id='b'></div></body></html>"
        )
        let autoResult = LayoutEngine.render(
            autoDoc,
            css: """
                body { margin:0; height:100% }
                #a { height:30px }
                #b { min-height:calc(100% + 40px); height:10px }
                """,
            viewport: CGSize(width: 200, height: 300)
        )
        let autoBody = try #require(autoDoc.descendants.first { $0.tag == "body" })
        let b = try #require(autoDoc.descendants.first { $0["id"] == "b" })
        #expect(autoResult.frames[ObjectIdentifier(autoBody)]?.height == 40)
        #expect(autoResult.frames[ObjectIdentifier(b)]?.height == 10)

        let minDoc = HTMLParser.parse("<!DOCTYPE html><html><body><p></p></body></html>")
        let minResult = LayoutEngine.render(
            minDoc,
            css: "html { min-height:100% } body { margin:0 } p { margin:0; height:20px }",
            viewport: CGSize(width: 200, height: 240)
        )
        let minHtml = try #require(minDoc.descendants.first { $0.tag == "html" })
        #expect(minResult.frames[ObjectIdentifier(minHtml)]?.height == 240)
    }

    @Test(arguments: ["hidden", "HIDDEN"])
    func hiddenInputsGenerateNoLayoutBox(_ typeValue: String) throws {
        let document = HTMLParser.parse(
            """
            <form>
              <input type="\(typeValue)" name="csrf" value="abc">
              <div id="first"></div>
            </form>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body { margin:0 }
                form > * { margin-bottom:24px }
                #first { height:40px }
                """,
            viewport: CGSize(width: 200, height: 200)
        )
        let hidden = try #require(document.descendants.first { $0.tag == "input" })
        let first = try #require(document.descendants.first { $0["id"] == "first" })
        #expect(result.frames[ObjectIdentifier(hidden)] == nil)
        #expect(result.frames[ObjectIdentifier(first)] == CGRect(x: 0, y: 0, width: 200, height: 40))
    }

    @Test func mediaHeightAndOrientationRecomputeOnViewportResize() throws {
        let document = HTMLParser.parse("<!DOCTYPE html><html><body><div id='box'></div></body></html>")
        let box = try #require(document.descendants.first { $0["id"] == "box" })
        let css = """
            body { margin: 0; }
            #box { width: 100px; height: 20px; }
            @media (min-height: 500px) and (orientation: landscape) {
                #box { width: 240px; height: 60px; }
            }
            """
        let engine = LayoutEngine(
            document,
            css: css,
            viewport: CGSize(width: 800, height: 600),
            images: [:],
            fonts: [:]
        )
        #expect(engine.paint(scroll: 0).frames[ObjectIdentifier(box)]?.size == CGSize(width: 240, height: 60))

        // Shrinking only height crosses the min-height boundary.
        engine.resize(to: CGSize(width: 800, height: 400))
        #expect(engine.paint(scroll: 0).frames[ObjectIdentifier(box)]?.size == CGSize(width: 100, height: 20))

        // Tall portrait viewport satisfies min-height but fails orientation: landscape.
        engine.resize(to: CGSize(width: 400, height: 700))
        #expect(engine.paint(scroll: 0).frames[ObjectIdentifier(box)]?.size == CGSize(width: 100, height: 20))
    }

    @Test func containerQueriesAndContainerUnitsResolveAgainstNearestSizeContainer() throws {
        let document = HTMLParser.parse(
            """
            <!DOCTYPE html>
            <html><body>
              <div id="fallback"></div>
              <div id="card">
                <div id="child"></div>
              </div>
              <div id="row">
                <div id="flex-container">
                  <div id="flex-child"></div>
                </div>
                <div id="spacer"></div>
              </div>
            </body></html>
            """
        )
        let fallback = try #require(document.descendants.first { $0["id"] == "fallback" })
        let child = try #require(document.descendants.first { $0["id"] == "child" })
        let flexChild = try #require(document.descendants.first { $0["id"] == "flex-child" })

        let css = """
            body { margin: 0; }
            #fallback { width: 50cqw; height: 10px; }
            #card { container: card / size; width: 640px; height: 300px; }
            #child { width: calc(min(100cqw, 100vw) - 24px); height: 50cqh; }
            @container card (min-width: 600px) {
                #child { margin-top: 20px; }
            }
            #row { display: flex; width: 800px; }
            #flex-container { container-type: inline-size; flex: 1; }
            #spacer { width: 500px; height: 10px; }
            #flex-child { width: 50cqw; height: 20px; }
            @container (max-width: 350px) {
                #flex-child { height: 48px; }
            }
            """
        let result = LayoutEngine.render(document, css: css, viewport: CGSize(width: 800, height: 600))

        // No ancestor container falls back to viewport width (50% of 800 = 400).
        #expect(result.frames[ObjectIdentifier(fallback)]?.width == 400)
        // Inside 640x300 container: min(640, 800) - 24 = 616; 50cqh = 150; @container matches margin-top: 20.
        let childFrame = try #require(result.frames[ObjectIdentifier(child)])
        #expect(childFrame.width == 616)
        #expect(childFrame.height == 150)
        #expect(childFrame.minY == 30)  // 10px fallback + 20px margin-top
        // Flex container laid out to 300px (800 - 500): 50cqw = 150, @container (max-width: 350px) sets height 48.
        let flexChildFrame = try #require(result.frames[ObjectIdentifier(flexChild)])
        #expect(flexChildFrame.width == 150)
        #expect(flexChildFrame.height == 48)

        // Name-only @container matches a container-type: normal ancestor without hijacking cqw units.
        let namedDoc = HTMLParser.parse(
            """
            <!DOCTYPE html>
            <html><body>
              <div id="region"><div id="item"></div></div>
            </body></html>
            """
        )
        let item = try #require(namedDoc.descendants.first { $0["id"] == "item" })
        let namedCSS = """
            body { margin: 0; }
            #region { container-name: region; width: 300px; }
            #item { width: 50cqw; height: 10px; }
            @container region { #item { height: 24px; } }
            @container region (min-width: 100px) { #item { margin-top: 9px; } }
            """
        let namedResult = LayoutEngine.render(
            namedDoc,
            css: namedCSS,
            viewport: CGSize(width: 800, height: 600)
        )
        let itemFrame = try #require(namedResult.frames[ObjectIdentifier(item)])
        #expect(itemFrame.width == 400)
        #expect(itemFrame.height == 24)
        #expect(itemFrame.minY == 0)
    }

    @Test func containerStyleQueriesResolveNearestAndNamedAncestorsInLayout() throws {
        let doc = HTMLParser.parse(
            """
            <!DOCTYPE html>
            <html><body>
              <div id="outer">
                <div id="inner">
                  <div id="probe"></div>
                </div>
                <div id="reset"><div id="cleared"></div></div>
                <div id="mixed"><div id="sized"></div></div>
              </div>
            </body></html>
            """
        )
        let probe = try #require(doc.descendants.first { $0["id"] == "probe" })
        let cleared = try #require(doc.descendants.first { $0["id"] == "cleared" })
        let sized = try #require(doc.descendants.first { $0["id"] == "sized" })
        let css = """
            body { margin: 0; }
            #outer { container-name: outer; container-type: inline-size; width: 600px; --mode: light; --flag: 1; }
            #inner { --mode: dark; }
            #reset { --flag: initial; }
            #mixed { --tone: warm; }
            #probe, #cleared, #sized { width: 10px; height: 10px; }
            @container style(--mode: dark) { #probe { height: 22px; } }
            @container outer style(--mode: light) { #probe { width: 33px; } }
            @container (min-width: 500px) { #probe { margin-top: 11px; } }
            @container style(--flag) { #cleared { width: 44px; } }
            @container not style(--flag) { #cleared { height: 55px; } }
            @container style(--tone: warm) and (min-width: 500px) { #sized { width: 66px; } }
            @container outer style(--tone: warm) { #sized { height: 77px; } }
            """
        let result = LayoutEngine.render(doc, css: css, viewport: CGSize(width: 800, height: 600))
        let probeFrame = try #require(result.frames[ObjectIdentifier(probe)])
        let clearedFrame = try #require(result.frames[ObjectIdentifier(cleared)])
        let sizedFrame = try #require(result.frames[ObjectIdentifier(sized)])

        // Nearest unnamed parent satisfies style(--mode: dark); named outer satisfies outer style(--mode: light);
        // unnamed #inner does not block size query (min-width: 500px) from finding #outer.
        #expect(probeFrame.height == 22)
        #expect(probeFrame.width == 33)
        #expect(probeFrame.minY == 11)

        // Resetting --flag to initial removes it from #reset's snapshot so #cleared does not inherit outer's flag.
        #expect(clearedFrame.width == 10)
        #expect(clearedFrame.height == 55)

        // Mixed style + size skips unnamed #mixed; named outer lacks --tone: warm on #outer.
        #expect(sizedFrame.width == 10)
        #expect(sizedFrame.height == 10)
    }

    @Test func slottedAndPartRulesAffectShadowDOMLayoutGeometry() throws {
        let document = HTMLParser.parse("<!DOCTYPE html><html><body><x-box></x-box></body></html>")
        let host = try #require(document.descendants.first { $0.tag == "x-box" })
        let shadow = try #require(host.attachShadow(.init(mode: .open)))
        let partDiv = Node(tag: "div", attributes: ["part": "surface"])
        let slot = Node(tag: "slot")
        shadow.append(partDiv)
        shadow.append(slot)

        let lightChild = Node(tag: "div", attributes: ["class": "entry"])
        host.append(lightChild)

        let docSheet = LayoutEngine.styleSheet(
            css: """
                body { margin: 0; }
                x-box { display: block; }
                x-box::part(surface) { height: 35px; width: 120px; }
                """,
            scriptingEnabled: true,
            viewport: CGSize(width: 400, height: 300)
        )
        let shadowSheet = LayoutEngine.styleSheet(
            css: """
                div { display: block; height: 10px; }
                ::slotted(.entry) { display: block; height: 44px; width: 180px; }
                """,
            scriptingEnabled: true,
            viewport: CGSize(width: 400, height: 300)
        )
        let composed = docSheet.withShadowSheets([ObjectIdentifier(shadow): shadowSheet])
        let engine = LayoutEngine(
            document,
            sheet: composed,
            viewport: CGSize(width: 400, height: 300),
            images: [:],
            fontSources: [],
            scale: 1,
            scrollbarStyle: .overlay
        )
        let result = engine.paint(scroll: 0)
        #expect(result.frames[ObjectIdentifier(partDiv)]?.size == CGSize(width: 120, height: 35))
        #expect(result.frames[ObjectIdentifier(lightChild)]?.size == CGSize(width: 180, height: 44))
    }

    @Test("Positioned boxes resolve max-content, min-content, and fit-content widths beyond narrow anchors")
    func positionedIntrinsicWidthKeywordsIgnoreNarrowContainingBlock() throws {
        let document = HTMLParser.parse(
            """
            <div class="anchor">
              <div id="grid-max" class="menu">
                <div class="row"><span class="label">First column label</span><span class="meta">100 units</span></div>
                <div class="row"><span class="label">Second wider column</span><span class="meta">200 units</span></div>
              </div>
              <div id="block-max" class="note">Alpha beta gamma delta</div>
              <div id="block-min" class="narrow">Alpha beta gamma</div>
              <div id="block-fit" class="fitted">Alpha beta gamma</div>
            </div>
            """
        )
        let css = """
            body { margin: 0; font: 12px Menlo, monospace; }
            .anchor { position: relative; width: 40px; height: 20px; }
            .menu {
              position: absolute; right: 0; bottom: 100%;
              display: grid; gap: 4px; padding: 4px; border: 1px solid #000;
              width: max-content; min-width: 120px; max-width: 340px;
            }
            .row { display: flex; justify-content: space-between; gap: 16px; padding: 4px 8px; }
            .note { position: absolute; width: max-content; max-width: 340px; }
            .narrow { position: absolute; width: min-content; }
            .fitted { position: absolute; width: fit-content; }
            """
        let result = LayoutEngine.render(document, css: css, viewport: CGSize(width: 480, height: 240))
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }

        let gridMax = try frame("grid-max")
        let blockMax = try frame("block-max")
        let blockMin = try frame("block-min")
        let blockFit = try frame("block-fit")

        // max-content on an absolutely positioned grid expands past both the 40px anchor
        // and the 120px min-width so every flex row stays on a single line.
        #expect(gridMax.width > 200 && gridMax.width <= 340)
        // max-content on a positioned block fits all four words on one line.
        #expect(blockMax.width > 140 && blockMax.width <= 340)
        // min-content shrinks to the longest word width, far narrower than max-content.
        #expect(blockMin.width < blockMax.width / 2)
        // fit-content inside the 40px anchor clamps to max(min-content, 40) < max-content.
        #expect(blockFit.width >= 40 && blockFit.width < blockMax.width)
    }

    @Test func intrinsicSizeKeywordsInMinMaxWidthHeightAndPrefixedAliases() throws {
        let document = HTMLParser.parse(
            """
            <div class="cb">
              <div id="w-fit-mid" class="sample">Alpha beta gamma delta</div>
              <div id="w-fit-low" class="sample">Alpha beta gamma delta</div>
              <div id="w-fit-high" class="sample">Alpha beta gamma delta</div>
              <div id="w-fit-bb" class="sample">Alpha beta gamma delta</div>
              <div id="w-min-kw" class="sample">Alpha beta gamma delta</div>
              <div id="w-max-kw" class="sample">Alpha beta gamma delta</div>
              <div id="w-max-fit" class="sample">Alpha beta gamma delta</div>
              <div id="w-min-wins" class="sample">Alpha beta gamma delta</div>
              <div id="w-webkit-fill"></div>
              <div id="w-moz-fit" class="sample">Alpha beta gamma delta</div>
              <div id="w-webkit-min" class="sample">Alpha beta gamma delta</div>
              <div id="w-moz-max" class="sample">Alpha beta gamma delta</div>
              <div id="w-abs-max">Alpha beta gamma delta</div>
              <div id="h-min"><span class="tall"></span></div>
              <div id="h-max"><span class="tall"></span></div>
              <div id="h-fit"><span class="tall"></span><span class="pct"></span></div>
              <div id="h-webkit-fill"></div>
              <div id="h-moz-min"><span class="tall"></span></div>
              <div id="h-webkit-max"><span class="tall"></span></div>
            </div>
            """
        )
        let css = """
            body { margin: 0; font: 12px Menlo, monospace; }
            .cb { position: relative; width: 240px; height: 200px; }
            .tall { display: block; height: 60px; }
            .pct { display: block; height: 50%; }
            #w-fit-mid { width: fit-content(120px); }
            #w-fit-low { width: fit-content(10px); }
            #w-fit-high { width: fit-content(400px); }
            #w-fit-bb { box-sizing: border-box; padding: 10px; width: fit-content(120px); }
            #w-min-kw { width: 10px; min-width: min-content; }
            #w-max-kw { width: 400px; max-width: max-content; }
            #w-max-fit { width: 400px; max-width: fit-content(120px); }
            #w-min-wins { width: 10px; min-width: max-content; max-width: 80px; }
            #w-webkit-fill { margin: 0 20px; width: -webkit-fill-available; }
            #w-moz-fit { width: -moz-fit-content; }
            #w-webkit-min { width: -webkit-min-content; }
            #w-moz-max { width: -moz-max-content; }
            #w-abs-max { position: absolute; width: 400px; max-width: max-content; }
            #h-min { height: 20px; min-height: min-content; }
            #h-max { height: 150px; max-height: max-content; }
            #h-fit { height: fit-content; }
            #h-webkit-fill { margin: 10px 0; height: -webkit-fill-available; }
            #h-moz-min { height: 20px; min-height: -moz-min-content; }
            #h-webkit-max { height: 150px; max-height: -webkit-max-content; }
            """
        let result = LayoutEngine.render(document, css: css, viewport: CGSize(width: 480, height: 300))
        func size(_ id: String) throws -> CGSize {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)]?.size)
        }

        let minW = try size("w-webkit-min").width
        let maxW = try size("w-moz-max").width
        #expect(minW > 0 && maxW > minW * 2)
        #expect(try size("w-fit-mid").width == 120)
        #expect(try size("w-fit-low").width == minW)
        #expect(try size("w-fit-high").width == maxW)
        #expect(try size("w-fit-bb").width == 120)
        #expect(try size("w-min-kw").width == minW)
        #expect(try size("w-max-kw").width == maxW)
        #expect(try size("w-max-fit").width == 120)
        #expect(try size("w-min-wins").width == maxW)
        #expect(try size("w-webkit-fill").width == 200)
        #expect(try size("w-moz-fit").width == min(maxW, max(minW, 240)))
        #expect(try size("w-abs-max").width == maxW)

        #expect(try size("h-min").height == 60)
        #expect(try size("h-max").height == 60)
        // height: fit-content is indefinite, so its 50% child resolves to auto (0).
        #expect(try size("h-fit").height == 60)
        #expect(try size("h-webkit-fill").height == 180)
        #expect(try size("h-moz-min").height == 60)
        #expect(try size("h-webkit-max").height == 60)
    }

    @Test(
        "align-content aligns block container flow vertically and respects safe overflow",
        arguments: [
            ("start", 100, 20, 0),
            ("flex-start", 100, 20, 0),
            ("normal", 100, 20, 0),
            ("baseline", 100, 20, 0),
            ("first baseline", 100, 20, 0),
            ("center", 100, 20, 40),
            ("end", 100, 20, 80),
            ("flex-end", 100, 20, 80),
            ("last baseline", 100, 20, 80),
            ("center", 40, 100, 0),
            ("safe center", 40, 100, 0),
            ("unsafe center", 40, 100, -30),
            ("unsafe end", 40, 100, -60),
        ]
    )
    func blockAlignContent(
        align: String,
        containerHeight: Int,
        childHeight: Int,
        expectedTop: CGFloat
    ) throws {
        let document = HTMLParser.parse("<main><p></p></main>")
        let child = try #require(document.descendants.first { $0.tag == "p" })
        let result = LayoutEngine.render(
            document,
            css: """
                body, p { margin:0 }
                main { width:120px; height:\(containerHeight)px; align-content:\(align) }
                p { height:\(childHeight)px }
                """,
            viewport: CGSize(width: 240, height: 240)
        )
        #expect(result.frames[ObjectIdentifier(child)]?.minY == expectedTop)
    }

    @Test("Block align-content respects padding/border, skips auto height, and leaves abspos anchored")
    func blockAlignContentBoundaries() throws {
        let document = HTMLParser.parse(
            """
            <main><p></p><b id="top"></b><b id="bottom"></b></main>
            <section><span id="auto"></span></section>
            <div id="flex"><div id="item"><span id="stretched"></span></div></div>
            """
        )
        let result = LayoutEngine.render(
            document,
            css: """
                body, p, span { margin:0; display:block }
                main { position:relative; width:100px; height:100px; padding:10px; border:5px solid; align-content:center }
                p { height:20px }
                #top, #bottom { position:absolute; left:0; width:10px; height:10px }
                #top { top:0 }
                #bottom { bottom:0 }
                section { width:100px; align-content:center }
                #auto { height:20px }
                #flex { display:flex; width:100px; height:100px }
                #item { width:100px; align-content:center }
                #stretched { height:20px }
                """,
            viewport: CGSize(width: 240, height: 320)
        )
        func frame(_ id: String) throws -> CGRect {
            let node = try #require(document.descendants.first { $0.tag == id || $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)])
        }

        // Content box spans y=15..115; centered 20px child sits at y=55..75.
        #expect(try frame("p").minY == 55)
        // Abspos children remain anchored to the padding box (y=5..125).
        #expect(try frame("top").minY == 5)
        #expect(try frame("bottom").maxY == 125)
        // Auto-height container has zero free space.
        #expect(try frame("auto").minY == frame("section").minY)
        // Stretched block flex item recomputes flowOffsetY instead of reusing unaligned layout.
        #expect(try frame("stretched").minY - frame("item").minY == 40)
    }

    @Test(arguments: [("16px Menlo", "x"), ("18px Arial", "Window")])
    func contentSizedInputFitsTextAndShowsItsEndCaret(font: String, text: String) throws {
        let document = HTMLParser.parse(
            """
            <input value="\(text)"><input placeholder="\(text)"><span>\(text)</span>
            """
        )
        let fields = document.descendants.filter { $0.tag == "input" }
        let field = try #require(fields.first)
        let reference = try #require(document.descendants.first { $0.tag == "span" })
        let end = text.utf16.count
        field.userActionState = .focus
        field.setTextSelection(start: end, end: end)
        let engine = LayoutEngine(
            document,
            css: """
                body { margin: 0 }
                input, span { appearance: none; font: \(font); padding: 0; border: 0; margin: 0 }
                input { display: block; field-sizing: content; min-width: 0 }
                span { display: inline-block }
                """,
            viewport: CGSize(width: 400, height: 120),
            images: [:],
            fonts: [:]
        )
        let clients = engine.clientBoxes(scroll: 0)
        let measured = try #require(clients[ObjectIdentifier(reference)]?.rects.first)
        for input in fields {
            let frame = try #require(clients[ObjectIdentifier(input)]?.rects.first)
            #expect(abs(frame.width - measured.width) < 0.01)
        }
        let rect = try #require(clients[ObjectIdentifier(field)]?.rects.first)
        let caret = try #require(
            engine.textControlPosition(in: field, from: end, movingByLines: 0, scroll: 0)
        )
        #expect(caret.rect.minX >= rect.minX && caret.rect.maxX <= rect.maxX)
        #expect(engine.textControlPosition(in: field, at: caret.rect.origin, scroll: 0) == end)

        let id = ObjectIdentifier(field)
        #expect(field.setControlValue(""))
        engine.reflowTextControls([id])
        let empty = try #require(engine.clientBoxes(scroll: 0)[id]?.rects.first)
        let start = try #require(engine.textControlPosition(in: field, from: 0, movingByLines: 0, scroll: 0))
        #expect(empty.width == start.rect.width)
        #expect(start.rect.minX == empty.minX)
        #expect(field.setControlValue(text))
        engine.reflowTextControls([id])
        #expect(engine.clientBoxes(scroll: 0)[id]?.rects.first?.width == rect.width)
    }

    @Test func fieldSizingContentAdaptsInputTextareaAndSelectControls() throws {
        let document = HTMLParser.parse(
            """
            <!doctype html>
            <body>
              <input id="in-fixed" type="text" value="hi">
              <input id="in-short" type="text" value="hi">
              <input id="in-long" type="text" value="a much longer sample value">
              <input id="in-ph" type="text" placeholder="hint text">
              <input id="in-empty" type="text">
              <input id="in-zero" type="text" value="&#8203;">
              <textarea id="ta-fixed">one</textarea>
              <textarea id="ta-empty"></textarea>
              <textarea id="ta-single">three</textarea>
              <span id="longest">three</span>
              <textarea id="ta-multi">one\ntwo\nthree</textarea>
              <textarea id="ta-wrap">alpha beta gamma delta epsilon</textarea>
              <select id="sel-fixed"><option selected>hi</option><option>a much wider option label</option></select>
              <select id="sel-short"><option selected>hi</option><option>a much wider option label</option></select>
              <select id="sel-long"><option>hi</option><option selected>a much wider option label</option></select>
            </body>
            """
        )
        let css = """
            body { margin: 0; font: 12px Menlo, monospace; }
            input, textarea, select { display: block; border: 0; padding: 0; font: 12px/16px Menlo, monospace; }
            #in-fixed, #ta-fixed, #sel-fixed { field-sizing: fixed; }
            #in-short, #in-long, #in-ph, #in-empty, #in-zero, #ta-empty, #ta-single, #ta-multi, #ta-wrap, #sel-short, #sel-long {
              field-sizing: content;
            }
            #longest { display: inline-block; font: 12px/16px Menlo, monospace; }
            #ta-wrap { max-width: 80px; }
            """
        let result = LayoutEngine.render(document, css: css, viewport: CGSize(width: 400, height: 400))
        func size(_ id: String) throws -> CGSize {
            let node = try #require(document.descendants.first { $0["id"] == id })
            return try #require(result.frames[ObjectIdentifier(node)]?.size)
        }

        // Input width tracks value/placeholder; empty shrinks below fixed default.
        #expect(try size("in-short").width < size("in-fixed").width)
        #expect(try size("in-long").width > size("in-short").width)
        #expect(try size("in-ph").width > size("in-empty").width)
        #expect(try size("in-empty").width == 1)
        #expect(try size("in-zero").width == size("in-empty").width)
        #expect(try size("ta-empty").width == size("in-empty").width)

        // Textarea tracks explicit newlines and wrapped lines under max-width.
        #expect(try size("ta-single").width == size("longest").width)
        #expect(try size("ta-multi").width == size("longest").width)
        #expect(try size("ta-single").height < size("ta-fixed").height)
        #expect(try size("ta-multi").height == size("ta-single").height * 3)
        #expect(try size("ta-wrap").width == 80)
        #expect(try size("ta-wrap").height > size("ta-single").height)

        // Select dropdown tracks the selected option instead of the widest option.
        #expect(try size("sel-short").width < size("sel-fixed").width)
        #expect(try size("sel-long").width > size("sel-short").width)
    }

    @Test func contentVisibilityHiddenSkipsSubtreeAndAppliesSizeContainment() throws {
        let document = HTMLParser.parse(
            """
            <!doctype html>
            <body>
              <div id="hidden-zero">
                <div id="hidden-child">Hidden text</div>
              </div>
              <div id="hidden-sized">
                <div id="sized-child">Skipped child</div>
              </div>
              <div id="auto-box">
                <div id="auto-child">Visible text</div>
              </div>
            </body>
            """
        )
        let css = """
            body { margin: 0; }
            #hidden-zero {
              content-visibility: hidden;
              width: 200px;
              padding: 4px;
              border: 2px solid rgb(0, 0, 255);
              background-color: rgb(255, 0, 0);
            }
            #hidden-child { height: 50px; background-color: rgb(0, 255, 0); }
            #hidden-sized {
              content-visibility: hidden;
              width: 150px;
              contain-intrinsic-size: 100px 30px;
            }
            #sized-child { height: 80px; }
            #auto-box { content-visibility: auto; width: 200px; }
            #auto-child { height: 40px; background-color: rgb(0, 128, 255); }
            """
        let result = LayoutEngine.render(document, css: css, viewport: CGSize(width: 400, height: 300))

        func node(_ id: String) throws -> Node {
            try #require(document.descendants.first { $0["id"] == id })
        }
        func frame(_ id: String) throws -> CGRect {
            try #require(result.frames[ObjectIdentifier(node(id))])
        }

        // Hidden box collapses content height to 0 while keeping its own padding and border (4+2)*2 = 12.
        #expect(try frame("hidden-zero").size == CGSize(width: 212, height: 12))
        // Hidden box with contain-intrinsic-size uses the intrinsic height (30px).
        #expect(try frame("hidden-sized").size == CGSize(width: 150, height: 30))

        // Descendants inside content-visibility: hidden are skipped from layout/paint/hits.
        let hiddenZeroID = ObjectIdentifier(try node("hidden-zero"))
        let hiddenChildID = ObjectIdentifier(try node("hidden-child"))
        let sizedChildID = ObjectIdentifier(try node("sized-child"))
        let autoChildID = ObjectIdentifier(try node("auto-child"))
        #expect(result.frames[hiddenChildID] == nil)
        #expect(result.frames[sizedChildID] == nil)
        #expect(result.hitRegions.contains { $0.nodeID == hiddenZeroID })
        #expect(!result.hitRegions.contains { $0.nodeID == hiddenChildID })
        #expect(!result.hitRegions.contains { $0.nodeID == sizedChildID })

        // The hidden element's own background and border still paint; skipped child text does not.
        let paintedText = result.displayList.commands.compactMap { command -> String? in
            if case .text(let text, _, _, _, _) = command { return text }
            return nil
        }
        #expect(!paintedText.contains { $0.contains("Hidden") })
        #expect(!paintedText.contains { $0.contains("Skipped") })
        #expect(paintedText.contains { $0.contains("Visible") })

        // Own background (red) of #hidden-zero is painted.
        let hasHiddenBackground = result.displayList.commands.contains { command in
            if case .fill(let rect, let color, _) = command {
                return rect.width == 212 && rect.height == 12 && color.x > 0.9 && color.y < 0.1
            }
            return false
        }
        #expect(hasHiddenBackground)

        // Onscreen content-visibility: auto lays out and renders its children normally.
        #expect(try frame("auto-box").height == 40)
        #expect(try frame("auto-child").height == 40)
        #expect(result.hitRegions.contains { $0.nodeID == autoChildID })
    }

    @Test("margin-trim removes the margins of block children that touch the container edges")
    func marginTrimBlockContainerChildren() throws {
        func frames(
            _ trim: String,
            direction: String = "ltr",
            before: String = ""
        ) throws -> (container: CGRect, first: CGRect, last: CGRect) {
            let document = HTMLParser.parse(
                "<section>\(before)<div id=a></div><div></div><div id=z></div></section>"
            )
            let result = LayoutEngine.render(
                document,
                css: """
                    body { margin:0 }
                    section { width:100px; padding:5px; direction:\(direction); margin-trim:\(trim) }
                    div { height:10px; margin:10px 6px 20px 8px }
                    section > div[style] { float:left; width:4px; height:4px; margin:0 }
                    """,
                viewport: CGSize(width: 200, height: 300)
            )
            func frame(_ id: String?) throws -> CGRect {
                let node = try #require(
                    document.descendants.first { id == nil ? $0.tag == "section" : $0["id"] == id }
                )
                return try #require(result.frames[ObjectIdentifier(node)])
            }
            return try (frame(nil), frame("a"), frame("z"))
        }

        // Without trimming the first margin separates the child from the padding edge.
        let none = try frames("none")
        #expect(none.first.minY == none.container.minY + 5 + 10)
        #expect(abs(none.first.minX - (5 + 8)) < 0.01)
        #expect(abs(none.first.width - (100 - 6 - 8)) < 0.01)
        #expect(none.last.maxY + 20 + 5 == none.container.maxY)

        // `block` trims only the first block-start and last block-end margins.
        let block = try frames("block")
        #expect(block.first.minY == block.container.minY + 5)
        #expect(block.last.maxY + 5 == block.container.maxY)
        #expect(block.first.minX == none.first.minX)
        #expect(block.container.height == none.container.height - 10 - 20)

        // A single side leaves the other edge's margin alone.
        let start = try frames("block-start")
        #expect(start.first.minY == start.container.minY + 5)
        #expect(start.last.maxY + 20 + 5 == start.container.maxY)
        let end = try frames("block-end")
        #expect(end.first.minY == end.container.minY + 5 + 10)
        #expect(end.last.maxY + 5 == end.container.maxY)

        // `inline` trims both side margins of every block child, which widens them.
        let inline = try frames("inline")
        #expect(inline.first.minX == 5)
        #expect(inline.first.width == 100)
        #expect(inline.container.height == none.container.height)
        let inlineStart = try frames("inline-start")
        #expect(inlineStart.first.minX == 5)
        #expect(abs(inlineStart.first.width - (100 - 6)) < 0.01)

        // Inline-start follows the container's direction.
        let rtl = try frames("inline-start", direction: "rtl")
        #expect(abs(rtl.first.width - (100 - 8)) < 0.01)
        #expect(abs(rtl.first.maxX - 105) < 0.01)

        // A float is not an in-flow child, so the next block still counts as the first.
        let floated = try frames("block-start", before: "<div style=x></div>")
        #expect(floated.first.minY == floated.container.minY + 5)
    }

    @Test("content-visibility: auto skips offscreen subtrees and persists last-remembered sizes")
    func contentVisibilityAutoOffscreenSkippingAndLastRememberedSizing() throws {
        let document = HTMLParser.parse(
            """
            <!doctype html>
            <body>
              <div id="spacer"></div>
              <div id="auto-remember">
                <div id="remember-child">Remembered text</div>
              </div>
              <div id="auto-fixed">
                <div id="fixed-child">Fixed text</div>
              </div>
              <div id="auto-zero">
                <div id="zero-child">Zero text</div>
              </div>
            </body>
            """
        )
        let css = """
            body { margin: 0; }
            #spacer { height: 500px; }
            #auto-remember {
              content-visibility: auto;
              width: 200px;
              padding: 6px;
              border: 4px solid rgb(0, 0, 0);
              contain-intrinsic-size: auto 30px;
            }
            #remember-child { height: 110px; }
            #auto-fixed {
              content-visibility: auto;
              width: 200px;
              contain-intrinsic-size: 200px 25px;
            }
            #fixed-child { height: 90px; }
            #auto-zero {
              content-visibility: auto;
              width: 200px;
            }
            #zero-child { height: 60px; }
            """
        let layout = LayoutEngine(
            document,
            css: css,
            viewport: CGSize(width: 400, height: 300),
            images: [:],
            fonts: [:]
        )

        func node(_ id: String) throws -> Node {
            try #require(document.descendants.first { $0["id"] == id })
        }
        func id(_ name: String) throws -> ObjectIdentifier {
            ObjectIdentifier(try node(name))
        }
        func paintedText(in result: LayoutResult) -> [String] {
            result.displayList.commands.compactMap { command -> String? in
                if case .text(let text, _, _, _, _) = command { return text }
                return nil
            }
        }

        let rememberChildID = try id("remember-child")

        // Frame 1 (scroll 0): all three boxes are offscreen (below y=500 > 300) and skipped.
        let initial = layout.paint(scroll: 0)
        #expect(try initial.frames[id("auto-remember")]?.height == 50)  // 30 + (6+4)*2
        #expect(try initial.frames[id("auto-fixed")]?.height == 25)
        #expect(try initial.frames[id("auto-zero")]?.height == 0)
        #expect(initial.frames[rememberChildID] == nil)
        #expect(try initial.frames[id("fixed-child")] == nil)
        #expect(try initial.frames[id("zero-child")] == nil)
        #expect(!initial.hitRegions.contains { $0.nodeID == rememberChildID })
        #expect(!paintedText(in: initial).contains { $0.contains("Remembered") })

        // Frame 2 (scroll 450): all three boxes scroll into view [450, 750], lay out, paint, and hit-test.
        let onscreen = layout.paint(scroll: 450)
        #expect(try onscreen.frames[id("auto-remember")]?.height == 130)  // 110 + (6+4)*2
        #expect(try onscreen.frames[id("auto-fixed")]?.height == 90)
        #expect(try onscreen.frames[id("auto-zero")]?.height == 60)
        #expect(onscreen.frames[rememberChildID]?.height == 110)
        #expect(try onscreen.frames[id("fixed-child")]?.height == 90)
        #expect(try onscreen.frames[id("zero-child")]?.height == 60)
        #expect(onscreen.hitRegions.contains { $0.nodeID == rememberChildID })
        #expect(paintedText(in: onscreen).contains { $0.contains("Remembered") })

        // Frame 3 (scroll 0): boxes scroll offscreen again; auto <length> keeps last-remembered content size.
        let scrolledAway = layout.paint(scroll: 0)
        #expect(try scrolledAway.frames[id("auto-remember")]?.height == 130)  // remembered 110 + 20 extras
        #expect(try scrolledAway.frames[id("auto-fixed")]?.height == 25)  // non-auto reverts to 25
        #expect(try scrolledAway.frames[id("auto-zero")]?.height == 0)  // no contain-intrinsic-size reverts to 0
        #expect(scrolledAway.frames[rememberChildID] == nil)
        #expect(try scrolledAway.frames[id("fixed-child")] == nil)
        #expect(try scrolledAway.frames[id("zero-child")] == nil)
        #expect(!scrolledAway.hitRegions.contains { $0.nodeID == rememberChildID })
        #expect(!paintedText(in: scrolledAway).contains { $0.contains("Remembered") })
    }

    @Test("content-visibility: auto stays relevant for offscreen focus, selection, and top-layer descendants")
    func contentVisibilityAutoRelevanceSignals() throws {
        let document = HTMLParser.parse(
            """
            <!doctype html>
            <body>
              <div id="spacer"></div>
              <div id="focus-host">
                <button id="focus-target">Focus me</button>
              </div>
              <div id="selection-host">
                <p id="selection-target">Selectable text</p>
              </div>
              <div id="dialog-host">
                <dialog id="modal-dialog"><div id="dialog-child">Modal body</div></dialog>
              </div>
            </body>
            """
        )
        let css = """
            body { margin: 0; }
            #spacer { height: 600px; }
            #focus-host, #selection-host, #dialog-host {
              content-visibility: auto;
              width: 200px;
              contain-intrinsic-size: 200px 20px;
            }
            #focus-target { display: block; height: 50px; }
            #selection-target { margin: 0; line-height: 40px; }
            #dialog-child { height: 45px; }
            """
        let layout = LayoutEngine(
            document,
            css: css,
            viewport: CGSize(width: 400, height: 300),
            images: [:],
            fonts: [:]
        )

        func node(_ id: String) throws -> Node {
            try #require(document.descendants.first { $0["id"] == id })
        }
        func id(_ name: String) throws -> ObjectIdentifier {
            ObjectIdentifier(try node(name))
        }

        // Initially offscreen at scroll 0: all three auto hosts skip descendants.
        let initial = layout.paint(scroll: 0)
        #expect(try initial.frames[id("focus-target")] == nil)
        #expect(try initial.frames[id("selection-target")] == nil)
        #expect(try initial.frames[id("dialog-child")] == nil)

        // 1. Focus inside offscreen auto host keeps it relevant; blurring re-skips it.
        let button = try node("focus-target")
        button.userActionState.insert(.focus)
        #expect(layout.updateUserActions(.focus))
        let focused = layout.paint(scroll: 0)
        #expect(try focused.frames[id("focus-host")]?.height == 50)
        #expect(try focused.frames[id("focus-target")] != nil)

        button.userActionState.remove(.focus)
        let blurred = layout.paint(scroll: 0)
        #expect(try blurred.frames[id("focus-host")]?.height == 20)
        #expect(try blurred.frames[id("focus-target")] == nil)

        // 2. Active selection inside offscreen auto host keeps it relevant; clearing re-skips it.
        _ = layout.paint(scroll: 550)
        let selectionParagraph = try node("selection-target")
        let textNode = try #require(selectionParagraph.children.first { $0.tag == "#text" })
        let selection = try #require(
            layout.textSelection(
                startContainer: textNode,
                startOffset: 0,
                endContainer: textNode,
                endOffset: 10,
                scroll: 550
            )
        )
        let selectedOffscreen = layout.paint(scroll: 0, selection: selection, palette: .fallback)
        #expect(try selectedOffscreen.frames[id("selection-target")] != nil)
        #expect(try selectedOffscreen.frames[id("selection-host")]?.height == 40)

        let clearedSelection = layout.paint(scroll: 0, selection: nil, palette: .fallback)
        #expect(try clearedSelection.frames[id("selection-target")] == nil)
        #expect(try clearedSelection.frames[id("selection-host")]?.height == 20)

        // 3. Open modal top-layer dialog inside offscreen auto host keeps it relevant; closing re-skips it.
        let dialog = try node("modal-dialog")
        dialog.setAttribute("open", value: "")
        dialog.setModalDialog(true)
        let modalLayout = LayoutEngine(
            document,
            css: css,
            viewport: CGSize(width: 400, height: 300),
            images: [:],
            fonts: [:]
        )
        let modalOpen = modalLayout.paint(scroll: 0)
        #expect(try modalOpen.frames[id("dialog-child")] != nil)

        dialog.clearModalState()
        dialog.removeAttribute("open")
        let closedLayout = LayoutEngine(
            document,
            css: css,
            viewport: CGSize(width: 400, height: 300),
            images: [:],
            fonts: [:]
        )
        let modalClosed = closedLayout.paint(scroll: 0)
        #expect(try modalClosed.frames[id("dialog-child")] == nil)
    }
}
