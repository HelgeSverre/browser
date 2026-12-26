import CoreText
import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite("Font loading, hit testing, and scrollIntoView")
struct FontLoadingAndHitTestTests {
    private static func systemFontBytes() throws -> Data {
        let small = URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/NotoSansLycian-Regular.ttf")
        if FileManager.default.fileExists(atPath: small.path) {
            return try Data(contentsOf: small)
        }
        let font = CTFontCreateWithName("Menlo" as CFString, 16, nil)
        let url = try #require(CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL)
        return try Data(contentsOf: url)
    }

    @Test("FontFace binary loading, descriptors, and error handling")
    func fontFaceBinaryLoading() async throws {
        let fontData = try Self.systemFontBytes()
        let base64 = fontData.base64EncodedString()
        let page = Page(
            html: """
                <script>
                  function decodeBase64(value) {
                    const binary = atob(value);
                    const bytes = new Uint8Array(binary.length);
                    for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
                    return bytes;
                  }
                  const bytes = decodeBase64("\(base64)");
                  const face = new FontFace("TestFont", bytes, {
                    style: "italic",
                    weight: "700",
                    stretch: "condensed",
                    unicodeRange: "u+0041-005a",
                    variant: "small-caps",
                    featureSettings: '"liga" 1',
                    variationSettings: '"wght" 800',
                    display: "swap",
                    ascentOverride: "90%",
                    sizeAdjust: "120%"
                  });
                  const invalid = [
                    ["lineGapOverride", "-1%"], ["sizeAdjust", "normal"], ["variationSettings", "bold"]
                  ].map(([name, value]) => {
                    try { face[name] = value } catch (error) { return error.name }
                  });
                  face.descentOverride = "20.0%";
                  const bad = new FontFace("BadFont", new Uint8Array([0, 1, 2, 3]));
                  const dataFace = new FontFace("DataFont", "url(data:font/ttf;base64,\(base64))");
                  const initialStatus = face.status;
                  const samePromise = face.load() === face.loaded;
                  Promise.all([
                    face.loaded,
                    dataFace.load(),
                    bad.load().then(() => "unexpected", (e) => e.name)
                  ]).then(([resolved, dataResolved, badError]) => {
                    document.title = [
                      initialStatus,
                      face.status,
                      samePromise,
                      resolved === face,
                      face.family,
                      face.style,
                      face.weight,
                      face.stretch,
                      face.unicodeRange,
                      face.variant,
                      face.featureSettings,
                      face.variationSettings,
                      face.display,
                      [face.ascentOverride, face.descentOverride, face.lineGapOverride, face.sizeAdjust],
                      invalid,
                      dataFace.status,
                      dataResolved === dataFace,
                      bad.status,
                      badError
                    ].join("|");
                  });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 200, height: 200))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "unloaded|loaded|true|true|TestFont|italic|700|condensed|U+41-5A|small-caps|\"liga\" 1|\"wght\" 800|swap|90%,20%,normal,120%|SyntaxError,SyntaxError,SyntaxError|loaded|true|error|SyntaxError"
        )
    }

    @Test func addedFontFacesChangeLayoutWithTheirDescriptors() async throws {
        let base64 = try Self.systemFontBytes().base64EncodedString()
        let page = Page(
            html: """
                <p style="font: 10px Sample">a</p>
                <script>
                  const face = new FontFace("Sample", "url(data:font/ttf;base64,\(base64))", {
                    ascentOverride: "100%", descentOverride: "50%", lineGapOverride: "0%"
                  });
                  const height = () => document.querySelector("p").offsetHeight;
                  const fallback = height();
                  const heights = [];
                  document.fonts.add(face);
                  heights.push(height() === fallback);
                  face.load().then(() => {
                    heights.push(height());
                    face.sizeAdjust = "200%";
                    heights.push(height());
                    face.ascentOverride = "150%";
                    heights.push(height());
                    face.family = "Other";
                    heights.push(height() === fallback);
                    face.family = "Sample";
                    heights.push(height());
                    document.fonts.delete(face);
                    heights.push(height() === fallback);
                    document.fonts.add(face);
                    heights.push(height());
                    document.fonts.clear();
                    heights.push(height() === fallback);
                    document.title = heights.join();
                  });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 200, height: 200))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,15,30,40,true,40,true,40,true")
    }

    @Test func fontFaceAppliesItsVariationSettings() async throws {
        let page = Page(
            html: """
                <span style="font: 40px Axes">nnnn</span><script>
                  const face = new FontFace("Axes", "local(Skia-Regular)", { variationSettings: "'wght' 0.5" });
                  const width = () => document.querySelector("span").offsetWidth;
                  document.fonts.add(face);
                  face.load().then(() => {
                    const light = width();
                    face.variationSettings = "'wght' 3";
                    document.title = light < width();
                  });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 200, height: 200))
        )
        #expect(page.title == "true")
    }

    @Test func fontFaceUsesItsFirstSourceThatLoads() async throws {
        let page = Page(
            html: """
                <span style="font: 40px First">0000</span><script>
                  const results = [], sources = [
                    "local(No Such Face), url(data:font/ttf,none), local('arial bold')",
                    "local(No Such Face)", "url(a.eot) format('embedded-opentype')", "Arial"
                  ];
                  for (const source of sources) {
                    const face = new FontFace("First", source, { featureSettings: "'tnum'" });
                    face.load().then(
                      () => { document.fonts.add(face); results.push(face.status) },
                      error => results.push(error.name)
                    );
                  }
                  try { new FontFace("First", "local(Arial)", { style: "italic 3deg" }) }
                  catch (error) { results.push(error.name) }
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        let context = try #require(page.scripts?.context)
        #expect(
            try context.evaluate("results.sort().join()").description
                == "NetworkError,SyntaxError,SyntaxError,SyntaxError,loaded"
        )
        let commands = page.makeLayout(viewport: CGSize(width: 300, height: 100))
            .paint(scroll: 0).displayList.commands
        let names = commands.compactMap { command -> String? in
            guard case .text(_, let font, _, _, _) = command else { return nil }
            return CTFontCopyPostScriptName(font) as String
        }
        #expect(names == ["Arial-BoldMT"])
    }

    @Test func fontFaceWrappersSurviveCollectionOnlyWhileReachable() async throws {
        let page = Page(
            html: """
                <script>
                  const face = new FontFace("First", "local(Menlo-Regular)");
                  face.load();
                  document.fonts.add(new FontFace("Second", "local(Helvetica)"));
                  const cursor = document.fonts.values();
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        let context = try #require(page.scripts?.context)
        weak var discarded: JSObject?
        do {
            let value = try context.evaluate("new FontFace('Unused', 'local(Menlo-Regular)').load()")
            guard case .object(let promise) = value else {
                Issue.record("Expected a promise")
                return
            }
            discarded = promise
        }
        #expect(discarded != nil)
        context.collectCycles()
        #expect(discarded == nil)
        #expect(try context.evaluate("face.status").description == "loaded")
        #expect(try context.evaluate("cursor.next().value === [...document.fonts][0]").description == "true")
        #expect(try context.evaluate("[...document.fonts][0].family").description == "Second")
    }

    @Test("document.fonts set operations, iteration, ready, check, load, and events")
    func fontFaceSetOperations() async throws {
        let fontData = try Self.systemFontBytes()
        let base64 = fontData.base64EncodedString()
        let page = Page(
            html: """
                <script>
                  function decodeBase64(value) {
                    const binary = atob(value);
                    const bytes = new Uint8Array(binary.length);
                    for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
                    return bytes;
                  }
                  const bytes = decodeBase64("\(base64)");
                  const f1 = new FontFace("Alpha", bytes);
                  const f2 = new FontFace("Beta", bytes, { weight: "700", unicodeRange: "U+0041-0045" });
                  const events = [];
                  document.fonts.addEventListener("loading", (e) => {
                    if (!(e instanceof FontFaceSetLoadEvent) || !Object.isFrozen(e.fontfaces)) throw new Error("bad loading event");
                    events.push("loading:" + e.fontfaces.length);
                  });
                  document.fonts.addEventListener("loadingdone", (e) => {
                    if (!(e instanceof FontFaceSetLoadEvent) || !Object.isFrozen(e.fontfaces)) throw new Error("bad loadingdone event");
                    events.push("done:" + e.fontfaces.length);
                  });
                  const returnedThis = document.fonts.add(f1) === document.fonts;
                  document.fonts.add(f1);
                  document.fonts.add(f2);
                  const sizeBefore = document.fonts.size;
                  const hasF1 = document.fonts.has(f1);
                  const checkUnloaded = document.fonts.check("16px Alpha");
                  const checkMissing = document.fonts.check("16px sans-serif");
                  const checkOutOfRange = document.fonts.check("bold 16px Beta", "z");
                  const checkInRange = document.fonts.check("bold 16px Beta", "A");
                  let invalidCheck = "";
                  try { document.fonts.check("not-a-font"); } catch (e) { invalidCheck = e.name; }
                  const iterated = [...document.fonts].map((f) => f.family).join(",");
                  const valuesArr = [...document.fonts.values()].map((f) => f.family).join(",");
                  const keysArr = [...document.fonts.keys()].map((f) => f.family).join(",");
                  const entriesArr = [...document.fonts.entries()].map(([k, v]) => (k === v ? k.family : "bad")).join(",");
                  const forEachFamilies = [];
                  document.fonts.forEach((value, key, set) => {
                    forEachFamilies.push(value === key && set === document.fonts ? value.family : "bad");
                  });
                  Promise.all([
                    document.fonts.load("16px Alpha"),
                    document.fonts.load("bold 16px Beta", "A"),
                    document.fonts.load("16px sans-serif"),
                    document.fonts.ready
                  ]).then(([loadedAlpha, loadedBeta, loadedSystem, readySet]) => {
                    const checkAfter = document.fonts.check("16px Alpha");
                    const checkBetaAfter = document.fonts.check("bold 16px Beta", "A");
                    const deleted = document.fonts.delete(f1);
                    const deletedAgain = document.fonts.delete(f1);
                    const sizeAfterDelete = document.fonts.size;
                    document.fonts.clear();
                    document.title = [
                      returnedThis,
                      sizeBefore,
                      hasF1,
                      checkUnloaded,
                      checkMissing,
                      checkOutOfRange,
                      checkInRange,
                      invalidCheck,
                      iterated,
                      valuesArr,
                      keysArr,
                      entriesArr,
                      forEachFamilies.join(","),
                      loadedAlpha.length === 1 && loadedAlpha[0] === f1,
                      loadedBeta.length === 1 && loadedBeta[0] === f2,
                      loadedSystem.length === 0,
                      readySet === document.fonts,
                      document.fonts.status,
                      checkAfter,
                      checkBetaAfter,
                      deleted,
                      deletedAgain,
                      sizeAfterDelete,
                      document.fonts.size,
                      events.join(",")
                    ].join("|");
                  });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 200, height: 200))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "true|2|true|false|true|true|false|SyntaxError|Alpha,Beta|Alpha,Beta|Alpha,Beta|Alpha,Beta|Alpha,Beta|true|true|true|true|loaded|true|true|true|false|1|0|loading:1,done:1,loading:1,done:1"
        )
    }

    @Test("elementFromPoint follows negative levels, visibility and clip shapes, also after a change")
    func hitTestingFollowsPaint() async throws {
        let page = Page(
            html: """
                <!doctype html>
                <style>
                  body { margin:0 } div { position:absolute; width:40px; height:40px }
                  #back { z-index:-1; left:0 } #hidden { left:50px; visibility:hidden }
                  #shown { width:20px; visibility:visible } #clip { left:100px }
                  svg { position:absolute; left:150px }
                </style>
                <div id=parent><div id=back></div></div>
                <div id=hidden><div id=shown></div></div>
                <div id=clip></div>
                <svg id=svg width=40 height=40 visibility=hidden><rect width=20 height=40 visibility=visible /></svg>
                <script>
                  const at = (x, y = 20) => document.elementFromPoint(x, y)?.closest('[id]')?.id || '-';
                  const result = [at(10), at(55), at(85), at(155), at(185)];
                  document.getElementById('parent').style.zIndex = 0;
                  result.push(at(10));
                  for (const shape of ['circle()', 'polygon(0 0, 100% 0, 100% 100%)', "path('M20 0h20v40h-20z')"]) {
                    clip.style.clipPath = shape;
                    result.push(at(105, 35) + at(135, 20));
                  }
                  document.title = result.join(' ');
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 300, height: 200))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "parent shown - svg - back -clip -clip -clip")
    }

    @Test("elementFromPoint and elementsFromPoint respect z-index, pointer-events, bounds, and shadow DOM")
    func hitTestingAndShadowRetargeting() async throws {
        let page = Page(
            html: """
                <!doctype html>
                <html>
                  <body style="margin: 0; height: 200px">
                    <div id="low" style="position: absolute; left: 10px; top: 10px; width: 100px; height: 100px; z-index: 1"></div>
                    <div id="high" style="position: absolute; left: 20px; top: 20px; width: 80px; height: 80px; z-index: 5"></div>
                    <div id="pass" style="position: absolute; left: 20px; top: 20px; width: 80px; height: 80px; z-index: 10; pointer-events: none"></div>
                    <div id="host" style="position: absolute; left: 150px; top: 10px; width: 80px; height: 80px"></div>
                    <script>
                      const host = document.getElementById("host");
                      const shadow = host.attachShadow({ mode: "open" });
                      const inner = document.createElement("div");
                      inner.id = "inner";
                      inner.style.cssText = "width: 60px; height: 60px";
                      shadow.appendChild(inner);

                      const top = document.elementFromPoint(30, 30);
                      const stack = document.elementsFromPoint(30, 30).map((e) => e.id || e.tagName);
                      const lowOnly = document.elementFromPoint(15, 15);
                      const outNeg = document.elementFromPoint(-1, 10);
                      const outX = document.elementFromPoint(300, 10);
                      const outY = document.elementFromPoint(10, 200);
                      const outNaN = document.elementFromPoint(NaN, 10);
                      const outInf = document.elementFromPoint(Infinity, 10);
                      const outList = document.elementsFromPoint(300, 10);

                      const docHitShadow = document.elementFromPoint(160, 20);
                      const docStackShadow = document.elementsFromPoint(160, 20).map((e) => e.id || e.tagName);
                      const shadowHit = shadow.elementFromPoint(160, 20);
                      const shadowStack = shadow.elementsFromPoint(160, 20).map((e) => e.id || e.tagName);

                      document.title = [
                        top?.id,
                        stack.join(","),
                        lowOnly?.id,
                        outNeg === null,
                        outX === null,
                        outY === null,
                        outNaN === null,
                        outInf === null,
                        outList.length === 0,
                        docHitShadow === host,
                        docStackShadow.join(","),
                        shadowHit === inner,
                        shadowStack.join(",")
                      ].join("|");
                    </script>
                  </body>
                </html>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 300, height: 200))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "high|high,low,BODY,HTML|low|true|true|true|true|true|true|true|host,BODY,HTML|true|inner,host,BODY,HTML"
        )
    }

    @Test("the hidden attribute removes an overlay unless author display overrides it")
    func hiddenOverlayHitTesting() async throws {
        let page = Page(
            html: """
                <!doctype html>
                <html>
                  <body style="margin: 0">
                    <button id="under" style="position: fixed; left: 10px; top: 10px; width: 80px; height: 40px">Under</button>
                    <div id="hidden" hidden style="position: fixed; z-index: 2; left: 0; top: 0; width: 100px; height: 60px"></div>
                    <button id="under-override" style="position: fixed; left: 110px; top: 10px; width: 80px; height: 40px">Under override</button>
                    <div id="author-visible" hidden style="display: block; position: fixed; z-index: 2; left: 100px; top: 0; width: 100px; height: 60px"></div>
                    <button id="under-toggle" style="position: fixed; left: 210px; top: 10px; width: 80px; height: 40px">Under toggle</button>
                    <div id="toggle" style="position: fixed; z-index: 2; left: 200px; top: 0; width: 100px; height: 60px"></div>
                    <script>
                      const hidden = document.getElementById("hidden");
                      const reflected = document.createElement("div");
                      document.body.appendChild(reflected);
                      reflected.hidden = "UNTIL-FOUND";
                      const untilFound = reflected.hidden === "until-found" &&
                        reflected.getAttribute("hidden") === "until-found";
                      const clears = [false, 0, null, "", NaN].every(value => {
                        reflected.hidden = true;
                        reflected.hidden = value;
                        return !reflected.hidden && !reflected.hasAttribute("hidden");
                      });
                      document.title = [
                        getComputedStyle(hidden).display,
                        document.elementFromPoint(50, 30)?.id,
                        document.elementFromPoint(150, 30)?.id,
                        untilFound,
                        clears
                      ].join("|");
                      setTimeout(() => {
                        document.getElementById("toggle").hidden = true;
                        document.title += "|" + document.elementFromPoint(250, 30)?.id;
                      }, 0);
                    </script>
                  </body>
                </html>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(
            session: session,
            viewport: .init(size: CGSize(width: 320, height: 100))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "none|under|author-visible|true|true")
        _ = try await page.runDueTask(session: session)
        #expect(page.title == "none|under|author-visible|true|true|under-toggle")
    }

    @Test("Element.scrollIntoView handles start, end, center, nearest, bounds, and scroll containers")
    func scrollIntoViewBehavior() async throws {
        let page = Page(
            html: """
                <!doctype html>
                <html>
                  <body style="margin: 0">
                    <div id="spacer1" style="height: 400px"></div>
                    <div id="target" style="height: 100px"></div>
                    <div id="spacer2" style="height: 500px"></div>
                    <div id="scroller" style="height: 100px; overflow-y: scroll">
                      <div style="height: 200px"></div>
                      <div id="child" style="height: 40px"></div>
                      <div style="height: 200px"></div>
                    </div>
                    <div id="fixed" style="position: fixed; top: 10px; left: 0; width: 20px; height: 20px"></div>
                    <script>
                      const target = document.getElementById("target");
                      const scroller = document.getElementById("scroller");
                      const child = document.getElementById("child");
                      const fixed = document.getElementById("fixed");

                      target.scrollIntoView();
                      const atStart = window.scrollY;

                      target.scrollIntoView(false);
                      const atEnd = window.scrollY;

                      target.scrollIntoView({ block: "center" });
                      const atCenter = window.scrollY;

                      window.scrollTo(0, 0);
                      target.scrollIntoView({ block: "nearest" });
                      const nearestFromTop = window.scrollY;

                      // Already visible in viewport (scrollY=300 shows 300..500, target is 400..500).
                      target.scrollIntoView({ block: "nearest" });
                      const nearestVisible = window.scrollY;

                      window.scrollTo(0, 600);
                      target.scrollIntoView({ block: "nearest" });
                      const nearestFromBelow = window.scrollY;

                      const beforeFixed = window.scrollY;
                      fixed.scrollIntoView({ block: "end" });
                      const afterFixed = window.scrollY;

                      let invalidBlock = "";
                      try { target.scrollIntoView({ block: "middle" }); } catch (e) { invalidBlock = e.name; }

                      child.scrollIntoView({ block: "start" });
                      const innerScrollTop = scroller.scrollTop;

                      document.title = [
                        atStart,
                        atEnd,
                        atCenter,
                        nearestFromTop,
                        nearestVisible,
                        nearestFromBelow,
                        beforeFixed === afterFixed,
                        invalidBlock,
                        innerScrollTop
                      ].join("|");
                    </script>
                  </body>
                </html>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 200, height: 200))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "400|300|350|300|300|400|true|TypeError|200")
    }

    /// Runs a script that sets the title, in a viewport of 200 by 200.
    private func title(_ markup: String, _ script: String) async throws -> String? {
        let page = Page(
            html: "<!doctype html><body style='margin:0'>\(markup)<script>\(script)</script>",
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 200, height: 200))
        )
        #expect(page.diagnostics.isEmpty)
        return page.title
    }

    @Test(
        "Element.scrollIntoView adds the scroll margins of the element to the scroll padding of its container"
    )
    func scrollIntoViewOffsets() async throws {
        // The element with its margins is at (293, 393) to (337, 427), and the port without its
        // padding shows (12, 12) to (188, 88).
        #expect(
            try await title(
                """
                <div id=box style="overflow:auto;position:relative;width:200px;height:100px;scroll-padding:12px">
                  <div style="width:900px;height:900px"></div>
                  <div id=target style="position:absolute;left:300px;top:400px;width:30px;height:20px;
                    scroll-margin:7px"></div>
                </div>
                """,
                """
                const read = (align, from) => {
                  box.scrollLeft = box.scrollTop = from;
                  target.scrollIntoView({ block: align, inline: align });
                  return box.scrollLeft + "," + box.scrollTop;
                };
                document.title = [
                  read("start", 0), read("center", 0), read("end", 0), read("nearest", 0), read("nearest", 800)
                ].join("|");
                """
            ) == "281,381|215,360|149,339|149,339|281,381"
        )
    }

    @Test("Element.scrollIntoView keeps to the scroll padding of the viewport")
    func scrollIntoViewInPaddedViewport() async throws {
        // The element with its margins is from 393 to 429.
        #expect(
            try await title(
                """
                <style>html { scroll-padding: 10% 0 15px }</style><div style="height:400px"></div>
                <div id=target style="height:20px;scroll-margin:7px 0 9px"></div><div style="height:900px"></div>
                """,
                """
                const read = (block, from) => {
                  scrollTo(0, from);
                  target.scrollIntoView({ block });
                  return scrollY;
                };
                document.title = [
                  read("start", 0), read("end", 0), read("nearest", 0), read("nearest", 800), read("nearest", 300)
                ].join("|");
                """
            ) == "373|244|244|373|300"
        )
    }

    @Test("Sticky boxes report the place where they stick to scripts")
    func stickyGeometryInScripts() async throws {
        #expect(
            try await title(
                """
                <div style="height:50px"></div><div id=outer style="height:400px;position:relative">
                  <div id=box style="position:sticky;top:10px;height:20px;width:50px"></div></div>
                <div style="height:900px"></div>
                """,
                """
                const read = y => {
                  scrollTo(0, y);
                  const rect = box.getBoundingClientRect();
                  return rect.top + "," + box.offsetTop + "," +
                    (document.elementFromPoint(10, rect.top + 10) === box);
                };
                const found = [read(0), read(100), read(435)];
                box.style.top = "30px";
                found.push(read(100));
                box.style.position = "static";
                found.push(read(40));
                document.title = found.join("|");
                """
            ) == "50,0,true|10,60,true|-5,380,true|30,80,true|10,0,true"
        )
    }

    @Test(
        "elementFromPoint and elementsFromPoint respect CSS 3D projection, preserve-3d depth, and backface-visibility"
    )
    func hitTestingWithCSS3DTransforms() async throws {
        let page = Page(
            html: """
                <!doctype html>
                <html>
                  <head>
                    <style>
                      body { margin: 0; }
                      #stage {
                        position: relative;
                        width: 240px;
                        height: 200px;
                        perspective: 400px;
                        perspective-origin: 120px 100px;
                        transform-style: preserve-3d;
                      }
                      #near, #far {
                        position: absolute;
                        left: 70px;
                        top: 50px;
                        width: 100px;
                        height: 100px;
                      }
                      #near { transform: translateZ(60px); }
                      #far { transform: translateZ(10px); }
                      #flipped {
                        position: absolute;
                        left: 0;
                        top: 0;
                        width: 50px;
                        height: 50px;
                        transform: rotateY(180deg);
                        backface-visibility: hidden;
                      }
                    </style>
                  </head>
                  <body>
                    <div id="stage">
                      <div id="near"></div>
                      <div id="far"></div>
                      <div id="flipped"></div>
                    </div>
                    <script>
                      const top = document.elementFromPoint(120, 100)?.id;
                      const stack = document.elementsFromPoint(120, 100).map(e => e.id).slice(0, 2).join(",");
                      const backface = document.elementFromPoint(25, 25)?.id;
                      document.title = [top, stack, backface].join("|");
                    </script>
                  </body>
                </html>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 240, height: 200))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "near|near,far|stage")
    }

    @Test("FontFaceSetLoadEvent and CaretPosition expose standard interfaces and runtime behavior")
    func fontFaceSetLoadEventAndCaretPositionInterfaces() async throws {
        let page = Page(
            html: """
                <!doctype html>
                <html>
                  <body style="margin: 0; font: 16px sans-serif">
                    <p id="line" style="margin: 10px">Hello world</p>
                    <script>
                      const errorName = fn => { try { fn(); return "ok"; } catch (e) { return e.name; } };
                      const face = new FontFace("Sample", new ArrayBuffer(0));
                      const manual = new FontFaceSetLoadEvent("loadingdone", { fontfaces: [face] });
                      const emptyEvent = new FontFaceSetLoadEvent("loading");
                      const facesGetter = Object.getOwnPropertyDescriptor(
                        FontFaceSetLoadEvent.prototype, "fontfaces"
                      ).get;

                      const p = document.getElementById("line");
                      const text = p.firstChild;
                      const box = p.getBoundingClientRect();
                      const startCaret = document.caretPositionFromPoint(box.left + 2, box.top + box.height / 2);
                      const laterCaret = document.caretPositionFromPoint(box.left + 40, box.top + box.height / 2);
                      const startRect = startCaret?.getClientRect();
                      const caretNodeGetter = Object.getOwnPropertyDescriptor(
                        CaretPosition.prototype, "offsetNode"
                      ).get;

                      document.title = [
                        manual instanceof Event && manual instanceof FontFaceSetLoadEvent,
                        manual.fontfaces.length === 1 && manual.fontfaces[0] === face && Object.isFrozen(manual.fontfaces),
                        emptyEvent.fontfaces.length === 0 && Object.isFrozen(emptyEvent.fontfaces),
                        errorName(() => new FontFaceSetLoadEvent("loading", { fontfaces: [{}] })) === "TypeError",
                        errorName(() => facesGetter.call({})) === "TypeError",
                        errorName(() => new CaretPosition()) === "TypeError",
                        errorName(() => caretNodeGetter.call({})) === "TypeError",
                        errorName(() => CaretPosition.prototype.getClientRect.call({})) === "TypeError",
                        startCaret instanceof CaretPosition && startCaret.offsetNode === text,
                        laterCaret instanceof CaretPosition && laterCaret.offsetNode === text &&
                          laterCaret.offset > startCaret.offset,
                        startRect instanceof DOMRect && startRect.width === 0 && startRect.height > 0,
                        document.caretPositionFromPoint(-5, 10) === null &&
                          document.caretPositionFromPoint(NaN, 10) === null &&
                          document.caretPositionFromPoint(500, 10) === null,
                        (() => {
                          const startRange = document.caretRangeFromPoint(box.left + 2, box.top + box.height / 2);
                          const laterRange = document.caretRangeFromPoint(box.left + 40, box.top + box.height / 2);
                          const inert = document.implementation.createHTMLDocument();
                          return startRange instanceof Range &&
                            startRange.collapsed &&
                            startRange.startContainer === startCaret.offsetNode &&
                            startRange.startOffset === startCaret.offset &&
                            startRange.endContainer === startCaret.offsetNode &&
                            startRange.endOffset === startCaret.offset &&
                            laterRange instanceof Range &&
                            laterRange.collapsed &&
                            laterRange.startContainer === laterCaret.offsetNode &&
                            laterRange.startOffset === laterCaret.offset &&
                            document.caretRangeFromPoint(-5, 10) === null &&
                            document.caretRangeFromPoint(NaN, 10) === null &&
                            document.caretRangeFromPoint(500, 10) === null &&
                            inert.caretRangeFromPoint(box.left + 2, box.top + box.height / 2) === null &&
                            !("caretRangeFromPoint" in ShadowRoot.prototype) &&
                            errorName(() => document.caretRangeFromPoint(0)) === "TypeError";
                        })(),
                      ].join("|");
                    </script>
                  </body>
                </html>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 240, height: 200))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|true|true|true|true|true|true|true|true|true|true|true|true")
    }
}
