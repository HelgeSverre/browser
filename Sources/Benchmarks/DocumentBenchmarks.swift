import CSS
import CoreGraphics
import DOM
import HTML
import Layout

enum DocumentBenchmarks {
    static func make() -> [Benchmark] {
        [
            propertyNames(),
            authorSheet(),
            generatedContent(),
            styledElements(),
            resizeText("layout.resize.text-block", layout: "display:block"),
            resizeText("layout.resize.text-grid", layout: "display:grid;grid-template-columns:1fr 1fr 1fr"),
            parse("html.parse.plain", text: "North and south."),
            parse("html.parse.references", text: "North &#97;nd s&#111;uth."),
            match("css.match.class", selector: "li.marked"),
            match(
                "css.match.class-ancestor",
                selector: ".marked span",
                candidateTag: "span",
                pair: """
                    <li class="entry unmarked compact"><div class="group inner"><span></span></div></li>
                    <li class="entry marked compact"><div class="group inner"><span></span></div></li>
                    """
            ),
            match("css.match.nth-child", selector: "li:nth-child(even)"),
            resize(
                "layout.resize.grid-start",
                layout: "display:grid;grid-template-columns:1fr;align-items:start"
            ),
            resize(
                "layout.resize.grid-stretch",
                layout: "display:grid;grid-template-columns:1fr;align-items:stretch"
            ),
            resize(
                "layout.resize.flex-column",
                layout: "display:flex;flex-direction:column;align-items:flex-start"
            ),
        ]
    }

    private static func authorSheet() -> Benchmark {
        let count = 128
        let rules = (0..<count).map { index in
            """
            .entry-\(index), .alternate-\(index) {
                --gap: \(index)px;
                --label: "row \(index); end";
                margin: 0 var(--gap);
                width: calc(100% - var(--gap, 1px));
                color: blue !important;
                color: red;
            }
            """
        }.joined(separator: "\n")
        let source = "@media (min-width: 600px) {\n\(rules)\n}"
        return Benchmark("css.parse.author-sheet", units: source.utf8.count, unit: "bytes") {
            let probes = [0, count / 2, count - 1].map { index in
                (index, Node(tag: "p", attributes: ["class": "entry-\(index)"]))
            }
            return Trial {
                StyleSheet.parseAuthorSheet(source, viewportWidth: 800)
            } check: { parsed in
                let sheet = StyleSheet(authorSheets: [parsed], userAgent: "", viewportWidth: 800)
                return probes.allSatisfy { index, node in
                    let style = sheet.style(for: node)
                    return style["--label"] == "\"row \(index); end\""
                        && style["margin-right"] == "\(index)px"
                        && style["width"] == "calc(100% - \(index)px)"
                        && style["color"] == "blue"
                }
            }
        }
    }

    private static func parse(_ name: String, text: String) -> Benchmark {
        let rows = 800
        let items = (0..<rows).map { "<p data-number=\"\($0)\"><span>\(text)</span></p>" }.joined()
        let source = "<!doctype html><main>\(items)</main>"
        return Benchmark(name, units: source.utf8.count, unit: "bytes") {
            Trial {
                HTMLParser.parse(source)
            } check: { document in
                let paragraphs = document.descendants.filter { $0.tag == "p" }
                return paragraphs.count == rows
                    && paragraphs.enumerated().allSatisfy { index, paragraph in
                        paragraph["data-number"] == String(index)
                            && paragraph.textContent == "North and south."
                    }
            }
        }
    }

    private static func match(
        _ name: String,
        selector source: String,
        candidateTag: String = "li",
        pair: String = "<li></li><li class=marked></li>"
    ) -> Benchmark {
        let rows = 1_024
        return Benchmark(name, units: rows, unit: "elements") {
            let items = String(repeating: pair, count: rows / 2)
            let document = HTMLParser.parse("<ul>\(items)</ul>")
            guard let list = document.descendants.first(where: { $0.tag == "ul" }),
                let selector = ElementSelector(validating: source)
            else { throw BenchmarkError.invalidResult(name) }
            let candidates = list.descendants.filter { $0.tag == candidateTag }
            guard candidates.count == rows else { throw BenchmarkError.invalidResult(name) }
            let expected = stride(from: 1, to: rows, by: 2).map { candidates[$0] }

            return Trial {
                candidates.filter { selector.matches($0, scope: list) }
            } check: { matches in
                matches.elementsEqual(expected, by: { $0 === $1 })
            }
        }
    }

    private static func styledElements() -> Benchmark {
        let cardCount = 600
        // 600 cards × 7 elements each (article, header, h3, span.badge, p, ul, 2×li) = 4,800+ styled elements.
        let cards = (0..<cardCount).map { index in
            let kind = index.isMultiple(of: 3) ? "accent" : (index.isMultiple(of: 2) ? "muted" : "plain")
            return """
                <article class="card \(kind)">
                  <header class="head"><h3 class="title">Item \(index)</h3><span class="badge">tag</span></header>
                  <p class="body">Short neutral summary line for card \(index) with styled text.</p>
                  <ul class="meta"><li>alpha</li><li>beta</li></ul>
                </article>
                """
        }.joined()
        let html = "<!doctype html><html><body><main class=\"grid\">\(cards)</main></body></html>"
        let css = """
            body { margin: 0; font-family: sans-serif; font-size: 14px; line-height: 1.4; color: #222; background-color: #f6f7f9; }
            .grid { display: grid; grid-template-columns: 1fr 1fr 1fr; row-gap: 12px; column-gap: 12px; padding: 16px; }
            .card { display: flex; flex-direction: column; padding: 12px 14px; border: 1px solid #d0d7de; border-radius: 6px; background-color: #ffffff; box-sizing: border-box; }
            .card.accent { border-left-width: 4px; border-left-color: #0969da; }
            .card.muted { background-color: #f0f2f5; color: #57606a; }
            .head { display: flex; justify-content: space-between; align-items: center; margin-bottom: 6px; }
            .title { margin: 0; font-size: 16px; font-weight: 600; color: #1f2328; }
            .badge { display: inline-block; padding: 2px 6px; font-size: 12px; background-color: #ddf4ff; color: #0969da; border-radius: 4px; }
            .body { margin: 0 0 8px 0; overflow: hidden; }
            .meta { display: flex; column-gap: 8px; margin: 0; padding: 0; list-style-type: none; font-size: 12px; color: #6e7781; }
            """
        let viewport = CGSize(width: 1200, height: 900)
        return Benchmark("layout.style.styled-elements", units: cardCount * 8, unit: "elements") {
            let document = HTMLParser.parse(html)
            let sheet = LayoutEngine.styleSheet(css: css, scriptingEnabled: true, viewport: viewport)
            let targets = [0, cardCount / 2, cardCount - 1].compactMap { idx -> ObjectIdentifier? in
                document.descendants.filter { $0.tag == "article" }.dropFirst(idx).first.map(
                    ObjectIdentifier.init
                )
            }
            guard targets.count == 3 else { throw BenchmarkError.invalidResult("missing cards") }
            return Trial {
                let prepared = PreparedLayout(
                    document,
                    sheet: sheet,
                    viewport: viewport,
                    fontSources: [],
                    scale: 1,
                    scrollbarStyle: .overlay,
                    scrollOffsets: ElementScrollOffsets()
                )
                return LayoutEngine(prepared).paint(scroll: 0)
            } check: { result in
                targets.allSatisfy { id in
                    guard let frame = result.frames[id] else { return false }
                    return frame.width > 300 && frame.height > 40
                }
            }
        }
    }

    private static func generatedContent() -> Benchmark {
        let rows = 256
        return Benchmark("layout.prepare.generated-content", units: rows, unit: "elements") {
            let items = String(repeating: "<div></div>", count: rows)
            let document = HTMLParser.parse("<main>\(items)</main>")
            let elements = document.descendants.filter { $0.tag == "div" }.map(ObjectIdentifier.init)
            guard elements.count == rows else { throw BenchmarkError.invalidResult("missing rows") }
            let viewport = CGSize(width: 320, height: 480)
            let sheet = LayoutEngine.styleSheet(
                css: """
                    div { --size: 3px }
                    ::before, ::after { display: block; height: var(--size) }
                    div:first-child::before, div:last-child::after { content: "" }
                    """,
                scriptingEnabled: true,
                viewport: viewport
            )
            return Trial {
                PreparedLayout(
                    document,
                    sheet: sheet,
                    viewport: viewport,
                    fontSources: [],
                    scale: 1,
                    scrollbarStyle: .overlay,
                    scrollOffsets: ElementScrollOffsets()
                )
            } check: { tree in
                let frames = LayoutEngine(tree).paint(scroll: 0).frames
                return elements.enumerated().allSatisfy { index, element in
                    frames[element]?.height == (index == 0 || index == rows - 1 ? 3 : 0)
                }
            }
        }
    }

    private static func resize(_ name: String, layout declarations: String) -> Benchmark {
        let branches = 8
        let depth = 5
        let rowHeight = 18
        return Benchmark(name, unit: "resizes") {
            let branch =
                String(repeating: "<div class=branch>", count: depth)
                + "<div class=leaf></div>"
                + String(repeating: "</div>", count: depth)
            let document = HTMLParser.parse("<main>\(String(repeating: branch, count: branches))</main>")
            let leaves = document.descendants.filter { $0["class"] == "leaf" }.map(ObjectIdentifier.init)
            guard leaves.count == branches else { throw BenchmarkError.invalidResult(name) }
            let narrow = CGSize(width: 360, height: 180)
            let wide = CGSize(width: 420, height: 180)
            let layout = LayoutEngine(
                document,
                css: """
                    body { margin: 0 }
                    .branch { width: 100%; \(declarations) }
                    .leaf { width: 100%; height: \(rowHeight)px }
                    """,
                viewport: narrow,
                images: [:],
                fonts: [:]
            )
            var nextSize = wide
            return Trial {
                let size = nextSize
                nextSize = size == wide ? narrow : wide
                layout.resize(to: size)
                return size
            } check: { size in
                let frames = layout.paint(scroll: 0).frames
                return leaves.enumerated().allSatisfy { index, leaf in
                    frames[leaf]
                        == CGRect(
                            x: 0,
                            y: CGFloat(index * rowHeight),
                            width: size.width,
                            height: CGFloat(rowHeight)
                        )
                }
            }
        }
    }

    private static func resizeText(_ name: String, layout declarations: String) -> Benchmark {
        Benchmark(name, unit: "resizes") {
            let count = 120
            let article =
                "<article>Alpha beta gamma <b>AV</b> delta epsilon zeta 42 five more words, ice-cream. Zoë 山</article>"
            let document = HTMLParser.parse("<main>\(String(repeating: article, count: count))</main>")
            let rows = document.descendants.filter { $0.tag == "article" }.map(ObjectIdentifier.init)
            let css = """
                main { \(declarations) }
                article { font-size:16px; line-height:20px; padding:3px; letter-spacing:0.15px }
                """
            let narrow = CGSize(width: 376, height: 800)
            let wide = CGSize(width: 712, height: 800)
            func frames(_ result: LayoutResult) -> [CGRect] {
                rows.compactMap { result.frames[$0] }
            }
            // A resize must wrap exactly as a fresh layout at the new width.
            let layout = LayoutEngine(document, css: css, viewport: narrow, images: [:], fonts: [:])
            let compact = frames(layout.paint(scroll: 0))
            let expanded = frames(LayoutEngine.render(document, css: css, viewport: wide))
            guard compact.count == count, expanded.count == count,
                let lastNarrow = compact.last, let lastWide = expanded.last, lastNarrow.maxY > lastWide.maxY
            else { throw BenchmarkError.invalidResult(name) }
            var nextSize = wide
            return Trial {
                let size = nextSize
                nextSize = size == wide ? narrow : wide
                layout.resize(to: size)
                return size
            } check: { size in
                frames(layout.paint(scroll: 0)) == (size == wide ? expanded : compact)
            }
        }
    }

    private static func propertyNames() -> Benchmark {
        // A CSS-wide keyword works across property grammars. Custom values preserve case.
        let cases: [(String, String?)] = [
            ("display", "initial"), ("COLOR", "initial"), ("--Tone", "INITIAL"),
            ("background-color", "initial"), ("width", "initial"), ("unknown-width", nil),
            ("font-stretch", "initial"), ("grid-template-columns", "initial"), ("--", nil),
            ("padding-inline-start", "initial"), ("--gap", "INITIAL"), ("z-index", "initial"),
            ("-webkit-appearance", "initial"), ("position", "initial"), ("color-extra", nil),
            ("transform", "initial"),
        ]
        let repetitions = 128
        return Benchmark("css.validate.property-names", units: cases.count * repetitions, unit: "properties")
        {
            let inputs = Array(repeating: cases, count: repetitions).joined()
            let names = inputs.map(\.0)
            let expected = inputs.map(\.1)
            return Trial {
                names.map { StyleSheet.propertyValue("INITIAL", for: $0) }
            } check: {
                $0 == expected
            }
        }
    }
}
