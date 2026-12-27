import DOM
import Testing

@testable import HTML

@Suite("HTML preload scanner")
struct HTMLPreloadScannerTests {
    @Test("discovers stylesheets, preloads, classic scripts, module scripts, and images")
    func discoversSubresources() {
        let html = """
            <!doctype html>
            <html>
            <head>
              <base href="https://example.test/assets/">
              <base href="https://ignored.example/">
              <meta http-equiv="Content-Security-Policy" content="script-src 'self'">
              <link rel="stylesheet" href="app.css" media="screen">
              <link rel="alternate stylesheet" href="alt.css">
              <link rel="stylesheet" disabled href="off.css">
              <link rel="stylesheet" type="text/plain" href="bad-type.css">
              <link rel="preload" as="script" href="early.js" crossorigin="anonymous">
              <link rel="preload" as="image" imagesrcset="hero-1x.png 1x, hero-2x.png 2x" imagesizes="100vw">
              <link rel="preload" as="font" href="font.woff2" crossorigin>
              <link rel="preload" as="fetch" href="ignored.json">
              <script src="blocking.js" nonce="n1"></script>
              <script src="legacy.js" nomodule></script>
              <script type="importmap" src="map.json"></script>
              <script type="application/json" src="data.json"></script>
              <script type="module" src="app.js" defer></script>
            </head>
            <body>
              <meta name="referrer" content="no-referrer">
              <meta http-equiv="content-security-policy" content="img-src 'none'">
              <picture>
                <source srcset="card-wide.png" media="(min-width: 600px)" type="image/png">
                <img src="card.png" srcset="card-1x.png 1x, card-2x.png 2x" sizes="50vw">
              </picture>
              <img src="lazy.png" loading="lazy">
            </body>
            </html>
            """
        let entries = HTMLPreloadScanner.scan(html)
        #expect(
            entries == [
                .base(href: "https://example.test/assets/"),
                .meta(
                    name: nil,
                    httpEquiv: "Content-Security-Policy",
                    content: "script-src 'self'",
                    inHead: true
                ),
                .styleSheet(
                    .init(
                        href: "app.css",
                        type: nil,
                        media: "screen",
                        crossorigin: nil,
                        referrerPolicy: nil,
                        integrity: "",
                        nonce: nil,
                        disabled: false,
                        isAlternate: false
                    )
                ),
                .preload(
                    .init(
                        href: "early.js",
                        destination: "script",
                        type: nil,
                        media: nil,
                        crossorigin: "anonymous",
                        referrerPolicy: nil,
                        integrity: "",
                        nonce: nil,
                        imageSrcSet: nil,
                        imageSizes: nil
                    )
                ),
                .preload(
                    .init(
                        href: nil,
                        destination: "image",
                        type: nil,
                        media: nil,
                        crossorigin: nil,
                        referrerPolicy: nil,
                        integrity: "",
                        nonce: nil,
                        imageSrcSet: "hero-1x.png 1x, hero-2x.png 2x",
                        imageSizes: "100vw"
                    )
                ),
                .preload(
                    .init(
                        href: "font.woff2",
                        destination: "font",
                        type: nil,
                        media: nil,
                        crossorigin: "",
                        referrerPolicy: nil,
                        integrity: "",
                        nonce: nil,
                        imageSrcSet: nil,
                        imageSizes: nil
                    )
                ),
                .classicScript(
                    .init(
                        src: "blocking.js",
                        crossorigin: nil,
                        referrerPolicy: nil,
                        integrity: "",
                        nonce: "n1",
                        isAsync: false,
                        isDeferred: false,
                        isNoModule: false
                    )
                ),
                .moduleScript(
                    .init(
                        src: "app.js",
                        crossorigin: nil,
                        referrerPolicy: nil,
                        integrity: "",
                        nonce: nil,
                        isAsync: false,
                        isDeferred: true,
                        isNoModule: false
                    )
                ),
                .meta(name: "referrer", httpEquiv: nil, content: "no-referrer", inHead: false),
                .meta(
                    name: nil,
                    httpEquiv: "content-security-policy",
                    content: "img-src 'none'",
                    inHead: false
                ),
                .image(
                    .init(
                        src: "card.png",
                        srcset: "card-1x.png 1x, card-2x.png 2x",
                        sizes: "50vw",
                        sources: [
                            .init(
                                srcset: "card-wide.png",
                                sizes: nil,
                                type: "image/png",
                                media: "(min-width: 600px)"
                            )
                        ],
                        crossorigin: nil,
                        referrerPolicy: nil,
                        isLazy: false
                    )
                ),
                .image(
                    .init(
                        src: "lazy.png",
                        srcset: nil,
                        sizes: nil,
                        sources: [],
                        crossorigin: nil,
                        referrerPolicy: nil,
                        isLazy: true
                    )
                ),
            ]
        )
    }

    @Test(
        "ignores inert templates, raw-text elements, comments, foreign content, and noscript when scripting"
    )
    func skipsInertAndRawTextRegions() {
        let html = """
            <!-- <img src="comment.png"> <script src="comment.js"></script> -->
            <template><img src="tmpl.png"><base href="https://bad.example/"></template>
            <textarea><img src="textarea.png"><link rel="stylesheet" href="ta.css"></textarea>
            <title><img src="title.png"></title>
            <style>.x::before { content: "<img src='style.png'>"; }</style>
            <script>const s = '<img src="js.png"><!-- <script></script> -->';</script>
            <noscript><img src="noscript.png"></noscript>
            <svg><script href="svg.js"></script><img src="svg.png"></svg>
            <template shadowrootmode="open"><link rel="stylesheet" href="shadow.css"></template>
            <img src="real.png">
            """
        let scripted = HTMLPreloadScanner.scan(html, scriptingEnabled: true)
        #expect(
            scripted == [
                .styleSheet(
                    .init(
                        href: "shadow.css",
                        type: nil,
                        media: nil,
                        crossorigin: nil,
                        referrerPolicy: nil,
                        integrity: "",
                        nonce: nil,
                        disabled: false,
                        isAlternate: false
                    )
                ),
                .image(
                    .init(
                        src: "real.png",
                        srcset: nil,
                        sizes: nil,
                        sources: [],
                        crossorigin: nil,
                        referrerPolicy: nil,
                        isLazy: false
                    )
                ),
            ]
        )

        let noScript = HTMLPreloadScanner.scan(
            "<noscript><img src='fallback.png'></noscript>",
            scriptingEnabled: false
        )
        #expect(
            noScript == [
                .image(
                    .init(
                        src: "fallback.png",
                        srcset: nil,
                        sizes: nil,
                        sources: [],
                        crossorigin: nil,
                        referrerPolicy: nil,
                        isLazy: false
                    )
                )
            ]
        )
    }

    @Test("decodes quoted attributes, entities, and guards dangling-markup nonces")
    func handlesQuotesEntitiesAndNonces() {
        let html = """
            <link rel='stylesheet' href="style.css?a=1&amp;b=2">
            <img src=bare.png srcset='one.png 1x, two.png 2x'>
            <script src="ok.js" nonce="safe"></script>
            <script src="dup.js" nonce="first" nonce="second"></script>
            <script src="dangling.js" nonce="x" data-x="<script src=evil>"></script>
            """
        let entries = HTMLPreloadScanner.scan(html)
        #expect(entries.count == 5)
        if case .styleSheet(let link) = entries[0] {
            #expect(link.href == "style.css?a=1&b=2")
        } else {
            Issue.record("Expected stylesheet entry")
        }
        if case .image(let img) = entries[1] {
            #expect(img.src == "bare.png")
            #expect(img.srcset == "one.png 1x, two.png 2x")
        } else {
            Issue.record("Expected image entry")
        }
        if case .classicScript(let s) = entries[2] {
            #expect(s.nonce == "safe")
        } else {
            Issue.record("Expected classic script entry")
        }
        if case .classicScript(let s) = entries[3] {
            #expect(s.nonce == nil)
        } else {
            Issue.record("Expected duplicate-nonce classic script entry")
        }
        if case .classicScript(let s) = entries[4] {
            #expect(s.nonce == nil)
        } else {
            Issue.record("Expected dangling-markup classic script entry")
        }
    }

    @Test("handles tags and script end tags split across streaming chunks")
    func streamsAcrossChunkBoundaries() {
        var scanner = HTMLPreloadScanner(scriptingEnabled: true)
        let chunks = [
            "<script>var x = '<img src=ignored.png>';</scr",
            "ipt><li",
            "nk rel='stylesheet' href='a.css?x=1&am",
            "p;y=2'><img src='b.p",
            "ng'>",
        ]
        var collected: [HTMLPreloadScanner.Entry] = []
        for (index, chunk) in chunks.enumerated() {
            collected.append(contentsOf: scanner.scan(chunk, final: index == chunks.count - 1))
        }
        #expect(
            collected == [
                .styleSheet(
                    .init(
                        href: "a.css?x=1&y=2",
                        type: nil,
                        media: nil,
                        crossorigin: nil,
                        referrerPolicy: nil,
                        integrity: "",
                        nonce: nil,
                        disabled: false,
                        isAlternate: false
                    )
                ),
                .image(
                    .init(
                        src: "b.png",
                        srcset: nil,
                        sizes: nil,
                        sources: [],
                        crossorigin: nil,
                        referrerPolicy: nil,
                        isLazy: false
                    )
                ),
            ]
        )
    }
}
