import DOM
import Foundation
import ImageIO
import Layout
import Networking
import Testing
import UniformTypeIdentifiers

@testable import Web

@Suite struct ClipboardSanitizerTests {
    /// Generates a valid 1x1 RGBA PNG using ImageIO.
    private static func makeMinimalPNG() throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixel: [UInt8] = [0x20, 0x80, 0xE0, 0xFF]
        let context = try #require(
            CGContext(
                data: &pixel,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func clickElement(_ element: Node, on page: Page, session: BrowserSession) async throws {
        let id = ObjectIdentifier(element)
        var mouse = MouseEventDetails()
        mouse.button = 0
        mouse.buttons = 1
        _ = try await page.runDueTask(
            session: session,
            input: DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(.down, target: id, focus: id, mouse: mouse)
            )
        )
        mouse.buttons = 0
        _ = try await page.runDueTask(
            session: session,
            input: DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(.up, target: id, focus: id, mouse: mouse)
            )
        )
    }

    private func drainTasks(on page: Page, session: BrowserSession) async throws {
        while try await page.runDueTask(session: session) != nil {}
    }

    @Test func sanitizeHTMLStripsActiveMarkupWhilePreservingSafeContent() {
        let dirty = """
            <div onclick="run()" ONLOAD="run()">
              <!-- private comment -->
              <script>run()</script>
              <iframe src="https://example.org/frame"></iframe>
              <frame src="https://example.org/f"></frame>
              <frameset></frameset>
              <object data="x"></object>
              <embed src="y">
              <applet code="z"></applet>
              <base href="https://example.org/">
              <link rel="stylesheet" href="https://example.org/x.css">
              <noscript><img src="track.png"></noscript>
              <meta http-equiv="refresh" content="0">
              <p><strong>Hello</strong> world</p>
              <a href="javascript:run()">bad js</a>
              <a href="  java\tscript:run()">tab js</a>
              <a href="VBSCRIPT:msg()">bad vbs</a>
              <a href="data:text/html,<script>x</script>">bad data</a>
              <a href="data:image/svg+xml,<svg onload=run()/>">bad svg data</a>
              <a href="data:application/xhtml+xml,<html></html>">bad xhtml data</a>
              <a href="https://example.org/ok">ok link</a>
              <a href="#local">anchor</a>
              <img src="data:image/png;base64,AA==" srcset="javascript:run() 1x" onerror="run()" alt="pic">
              <div srcdoc="<script>x</script>">framed</div>
              <svg><set attributeName="href" to="javascript:run()"/></svg>
              <img src="javascript:run()" alt="badpic">
              <form action="javascript:run()"><button formaction="data:text/html,hi">Go</button></form>
              <form action="https://example.org/submit"><button formaction="/save">Save</button></form>
              <template><script>run()</script><span>tmpl</span></template>
            </div>
            """
        let clean = String(decoding: ClipboardSanitizer.sanitizeHTML(Data(dirty.utf8)), as: UTF8.self)
        let lower = clean.lowercased()
        for forbidden in [
            "<!--", "<script", "<iframe", "<frame", "<frameset", "<object",
            "<embed", "<applet", "<base", "<link", "<noscript", "<meta", "<set",
            "onclick", "onload", "onerror", "srcdoc", "srcset",
            "javascript:", "vbscript:", "data:text/html", "data:image/svg+xml",
            "data:application/xhtml+xml",
        ] {
            #expect(!lower.contains(forbidden), "Expected '\(forbidden)' to be stripped from: \(clean)")
        }
        #expect(clean.contains("<strong>Hello</strong> world"))
        #expect(clean.contains(#"href="https://example.org/ok""#))
        #expect(clean.contains(##"href="#local""##))
        #expect(clean.contains(#"src="data:image/png;base64,AA==""#))
        #expect(clean.contains(#"action="https://example.org/submit""#))
        #expect(clean.contains(#"formaction="/save""#))
        #expect(clean.contains("<span>tmpl</span>"))
    }

    @Test func sanitizeSVGStripsActiveContentAndRejectsInvalidMarkup() {
        let dirtySVG = """
            <?xml-stylesheet type="text/xsl" href="style.xsl"?>
            <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="10" height="10" onload="run()">
              <!-- secret -->
              <script>run()</script>
              <foreignObject width="5" height="5"><div>bad</div></foreignObject>
              <iframe src="https://example.org/"></iframe>
              <object data="x"></object>
              <embed src="y"/>
              <rect width="10" height="10" fill="blue" onclick="run()"/>
              <a href="javascript:run()"><text>js</text></a>
              <use xlink:href="vbscript:run()"/>
              <use xlink:href="data:text/html,hi"/>
              <use xlink:href="#symbol-1"/>
              <a href="https://example.org/icon.svg"><circle cx="5" cy="5" r="2"/></a>
            </svg>
            """
        let clean = String(decoding: ClipboardSanitizer.sanitizeSVG(Data(dirtySVG.utf8)), as: UTF8.self)
        let lower = clean.lowercased()
        for forbidden in [
            "<?xml-stylesheet", "<!--", "<script", "<foreignobject", "<iframe",
            "<object", "<embed", "onload", "onclick",
            "javascript:", "vbscript:", "data:text/html",
        ] {
            #expect(!lower.contains(forbidden), "Expected '\(forbidden)' to be stripped from: \(clean)")
        }
        #expect(clean.hasPrefix("<svg "))
        #expect(clean.contains(#"fill="blue""#))
        #expect(clean.contains(##"xlink:href="#symbol-1""##))
        #expect(clean.contains(#"href="https://example.org/icon.svg""#))
        #expect(clean.contains("<circle"))

        #expect(ClipboardSanitizer.sanitizeSVG(Data()).isEmpty)
        #expect(ClipboardSanitizer.sanitizeSVG(Data("not svg".utf8)).isEmpty)
        #expect(ClipboardSanitizer.sanitizeSVG(Data("<html><body>hi</body></html>".utf8)).isEmpty)
        #expect(ClipboardSanitizer.sanitizeSVG(Data("<svg><unclosed>".utf8)).isEmpty)
    }

    @Test func reencodePNGValidatesAndReencodes() throws {
        let original = try Self.makeMinimalPNG()
        let reencoded = try #require(ClipboardSanitizer.reencodePNG(original))
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        #expect(Array(reencoded.prefix(8)) == signature)

        let source = try #require(CGImageSourceCreateWithData(reencoded as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 1)
        #expect(image.height == 1)

        #expect(ClipboardSanitizer.reencodePNG(Data()) == nil)
        #expect(ClipboardSanitizer.reencodePNG(Data("corrupt bytes".utf8)) == nil)
        #expect(ClipboardSanitizer.reencodePNG(Data([0xFF, 0xD8, 0xFF, 0xE0])) == nil)
    }

    @Test func readSanitizesHTMLByDefaultAndRespectsUnsanitizedOption() async throws {
        let rawHTML =
            #"<p onclick="bad()">hi</p><!-- note --><script>bad()</script><a href="javascript:bad()">x</a>"#
        let jsRawHTML = String(reflecting: rawHTML).replacingOccurrences(
            of: "</script>",
            with: #"<\/script>"#
        )
        let page = Page(
            html: """
                <button id=run>Run</button>
                <script>
                  document.getElementById("run").addEventListener("click", async () => {
                    try {
                      const raw = \(jsRawHTML);
                      await navigator.clipboard.write([new ClipboardItem({"text/html": raw})]);
                      const safeItems = await navigator.clipboard.read();
                      const safeHTML = await (await safeItems[0].getType("text/html")).text();
                      const rawItems = await navigator.clipboard.read({unsanitized: ["text/html"]});
                      const unsanitizedHTML = await (await rawItems[0].getType("text/html")).text();
                      document.title = safeHTML + "||" + unsanitizedHTML;
                    } catch (e) { document.title = "err:" + e; }
                  });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 300, height: 200)),
            now: { now }
        )
        let button = try #require(page.document.descendants.first { $0["id"] == "run" })
        try await clickElement(button, on: page, session: session)
        let parts = page.title.components(separatedBy: "||")
        #expect(parts.count == 2)
        #expect(parts[0] == "<p>hi</p><a>x</a>")
        #expect(parts[1] == rawHTML)
    }

    @Test func clipboardWriteValidatesPNGAndSanitizesSVG() async throws {
        let pngBase64 = try Self.makeMinimalPNG().base64EncodedString()
        let page = Page(
            html: """
                <button id=run>Run</button>
                <script>
                  document.getElementById("run").addEventListener("click", async () => {
                    try {
                      const svgSupported = ClipboardItem.supports("image/svg+xml");

                      let badPNGErr = "";
                      try {
                        await navigator.clipboard.write([
                          new ClipboardItem({"image/png": new Blob(["not-a-png"], {type: "image/png"})})
                        ]);
                      } catch (e) { badPNGErr = e.name; }

                      let badSVGErr = "";
                      try {
                        await navigator.clipboard.write([
                          new ClipboardItem({"image/svg+xml": new Blob(["<bad"], {type: "image/svg+xml"})})
                        ]);
                      } catch (e) { badSVGErr = e.name; }

                      const bin = atob("\(pngBase64)");
                      const bytes = new Uint8Array(bin.length);
                      for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
                      const validPNG = new Blob([bytes], {type: "image/png"});
                      const dirtySVG = new Blob(
                        ['<svg xmlns="http://www.w3.org/2000/svg"><script>x()<\\/script><rect width="2" height="2" onclick="x()"/></svg>'],
                        {type: "image/svg+xml"}
                      );
                      await navigator.clipboard.write([
                        new ClipboardItem({"image/png": validPNG, "image/svg+xml": dirtySVG})
                      ]);
                      const items = await navigator.clipboard.read();
                      const outPNG = new Uint8Array(await (await items[0].getType("image/png")).arrayBuffer());
                      const outSVG = await (await items[0].getType("image/svg+xml")).text();
                      const pngMagic = outPNG[0] === 0x89 && outPNG[1] === 0x50 && outPNG[2] === 0x4E && outPNG[3] === 0x47;
                      document.title = [
                        svgSupported,
                        badPNGErr,
                        badSVGErr,
                        pngMagic,
                        outSVG.includes("<script"),
                        outSVG.includes("onclick"),
                        outSVG.includes("<rect")
                      ].join("|");
                    } catch (e) { document.title = "err:" + e; }
                  });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 300, height: 200)),
            now: { now }
        )
        let button = try #require(page.document.descendants.first { $0["id"] == "run" })
        try await clickElement(button, on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|DataError|DataError|true|false|false|true")
    }

    @Test func readSanitizesSVGUnlessUnsanitizedRequested() async throws {
        let rawSVG =
            #"<svg xmlns="http://www.w3.org/2000/svg"><script>x()</script><rect width="1" height="1"/></svg>"#
        let page = Page(
            html: """
                <button id=run>Run</button>
                <script>
                  document.getElementById("run").addEventListener("click", async () => {
                    try {
                      const cleanItems = await navigator.clipboard.read();
                      const cleanSVG = await (await cleanItems[0].getType("image/svg+xml")).text();
                      const rawItems = await navigator.clipboard.read({unsanitized: ["image/svg+xml"]});
                      const unsanitizedSVG = await (await rawItems[0].getType("image/svg+xml")).text();
                      document.title = [
                        cleanSVG.includes("<script"),
                        cleanSVG.includes("<rect"),
                        unsanitizedSVG.includes("<script")
                      ].join("|");
                    } catch (e) { document.title = "err:" + e; }
                  });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        page.clipboard.write([
            ClipboardRecord(representations: [
                ClipboardRepresentation(type: "image/svg+xml", data: Data(rawSVG.utf8))
            ])
        ])
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 300, height: 200)),
            now: { now }
        )
        let button = try #require(page.document.descendants.first { $0["id"] == "run" })
        try await clickElement(button, on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "false|true|true")
    }

    @Test func clipboardChangeEventConstructorAndSecureContext() async throws {
        let insecure = Page(
            html: #"<script>document.title = typeof ClipboardChangeEvent;</script>"#,
            url: URL(string: "http://example.org/")!
        )
        defer { insecure.close() }
        try await insecure.prepare(session: BrowserSession())
        #expect(insecure.title == "undefined")

        let secure = Page(
            html: """
                <script>
                  const d = new ClipboardChangeEvent();
                  const e = new ClipboardChangeEvent({
                    types: ["text/plain", "image/svg+xml"],
                    changeId: "id-42",
                    bubbles: true,
                    cancelable: true
                  });
                  let badOptionsErr = "";
                  try { new ClipboardChangeEvent("clipboardchange"); } catch (err) { badOptionsErr = err.name; }
                  let badTypesErr = "";
                  try { new ClipboardChangeEvent({types: 123}); } catch (err) { badTypesErr = err.name; }
                  document.title = [
                    typeof ClipboardChangeEvent,
                    d instanceof Event,
                    d.type,
                    d.types.length,
                    Object.isFrozen(d.types),
                    d.changeId,
                    d.bubbles,
                    d.cancelable,
                    d.isTrusted,
                    e.type,
                    e.types === e.types,
                    Object.isFrozen(e.types),
                    e.types.join(","),
                    e.changeId,
                    e.bubbles,
                    e.cancelable,
                    badOptionsErr,
                    badTypesErr
                  ].join("|");
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { secure.close() }
        try await secure.prepare(session: BrowserSession())
        #expect(secure.diagnostics.isEmpty)
        #expect(
            secure.title
                == "function|true|clipboardchange|0|true||false|false|false|clipboardchange|true|true|text/plain,image/svg+xml|id-42|true|true|TypeError|TypeError"
        )
    }

    @Test func clipboardChangeDeliversToListenersAndHandlerAndSuppressesWhenHidden() async throws {
        let page = Page(
            html: """
                <script>
                  const log = [];
                  const initialNull = navigator.clipboard.onclipboardchange === null;
                  navigator.clipboard.addEventListener("clipboardchange", (e) => {
                    log.push([
                      "listener",
                      e instanceof ClipboardChangeEvent,
                      e.type,
                      e.isTrusted,
                      e.target === navigator.clipboard,
                      Object.isFrozen(e.types),
                      e.types.join(","),
                      e.changeId.length > 0
                    ].join(":"));
                  });
                  navigator.clipboard.onclipboardchange = (e) => {
                    log.push("handler:" + e.types.join(","));
                  };
                  window.readLog = () => initialNull + "|" + log.join(";");
                  document.title = window.readLog();
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 300, height: 200))
        )
        #expect(page.diagnostics.isEmpty)

        page.clipboard.write([
            ClipboardRecord(representations: [
                ClipboardRepresentation(type: "text/plain", data: Data("a".utf8)),
                ClipboardRepresentation(type: "image/svg+xml", data: Data("<svg/>".utf8)),
            ])
        ])
        let console = page.console
        try await drainTasks(on: page, session: session)
        _ = try await page.evaluateConsole(
            "document.title = window.readLog();",
            in: console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "true|listener:true:clipboardchange:true:true:true:text/plain,image/svg+xml:true;handler:text/plain,image/svg+xml"
        )

        page.updateVisibility(hidden: true)
        try await drainTasks(on: page, session: session)
        page.clipboard.writeText("hidden update")
        try await drainTasks(on: page, session: session)
        _ = try await page.evaluateConsole(
            "document.title = window.readLog();",
            in: console,
            session: session
        )
        #expect(
            page.title
                == "true|listener:true:clipboardchange:true:true:true:text/plain,image/svg+xml:true;handler:text/plain,image/svg+xml"
        )

        page.updateVisibility(hidden: false)
        try await drainTasks(on: page, session: session)
        _ = try await page.evaluateConsole(
            "navigator.clipboard.onclipboardchange = null;",
            in: console,
            session: session
        )
        page.clipboard.writeText("visible again")
        try await drainTasks(on: page, session: session)
        _ = try await page.evaluateConsole(
            "document.title = window.readLog();",
            in: console,
            session: session
        )
        #expect(
            page.title
                == "true|listener:true:clipboardchange:true:true:true:text/plain,image/svg+xml:true;handler:text/plain,image/svg+xml;listener:true:clipboardchange:true:true:true:text/plain:true"
        )
    }

    @Test func sanitizeSVGStripsAnimationAndNamespacedMetaAndReadReencodesPNG() async throws {
        let svgDirty = """
            <svg xmlns="http://www.w3.org/2000/svg" xmlns:html="http://www.w3.org/1999/xhtml">
              <html:meta http-equiv="refresh" content="0;url=javascript:alert(1)"/>
              <a href="#"><set attributeName="href" to="javascript:alert(1)"/><animate attributeName="x" to="1"/><rect width="4" height="4"/></a>
            </svg>
            """
        let svgClean = String(
            decoding: ClipboardSanitizer.sanitizeSVG(Data(svgDirty.utf8)),
            as: UTF8.self
        )
        #expect(svgClean.contains("<rect"))
        #expect(!svgClean.lowercased().contains("meta"))
        #expect(!svgClean.lowercased().contains("<set"))
        #expect(!svgClean.lowercased().contains("<animate"))

        let page = Page(
            html: """
                <button id=read>Read</button>
                <script>
                  document.getElementById("read").addEventListener("click", async () => {
                    const sanitized = await navigator.clipboard.read();
                    const raw = await navigator.clipboard.read({ unsanitized: ["image/png"] });
                    const sanitizedBlob = await sanitized[0].getType("image/png");
                    const rawBlob = await raw[0].getType("image/png");
                    const sanitizedBytes = new Uint8Array(await sanitizedBlob.arrayBuffer());
                    const rawBytes = new Uint8Array(await rawBlob.arrayBuffer());
                    const hasTrailer = (bytes) => new TextDecoder().decode(bytes).includes("TRAILER");
                    document.title = [
                      sanitizedBytes[0] === 0x89 && sanitizedBytes[1] === 0x50,
                      hasTrailer(sanitizedBytes),
                      hasTrailer(rawBytes)
                    ].join("|");
                  });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 300, height: 200)),
            now: { now }
        )
        var pngWithTrailer = try Self.makeMinimalPNG()
        pngWithTrailer.append(Data("TRAILER".utf8))
        page.clipboard.write([
            ClipboardRecord(representations: [
                ClipboardRepresentation(type: "image/png", data: pngWithTrailer)
            ])
        ])
        let button = try #require(page.document.descendants.first { $0["id"] == "read" })
        try await clickElement(button, on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|false|true")
    }
}
