import Foundation
import Graphics
import Networking
import Testing

@testable import Web

@Suite struct StyleSheetCacheTests {
    private let origin = URL(string: "https://example.test/document")!

    @Test func mediaListEditsUpdateGroupedStylesUntilRuleRemoval() async throws {
        let page = Page(
            html: """
                <style>
                  div { height: 7px }
                  @media PRINT { div { height: 19px } }
                </style>
                <div></div>
                <script>
                  const sheet = document.styleSheets[0];
                  const rule = sheet.cssRules[1], list = rule.media;
                  const box = document.querySelector('div');
                  const log = [list[0], box.offsetHeight];
                  rule.media = {toString() { return 'all and (PREFERS-COLOR-SCHEME:light)'; }};
                  log.push(list === rule.media, rule.conditionText, box.offsetHeight);
                  rule.cssRules[0].style.height = '23px';
                  log.push(box.offsetHeight);
                  list.mediaText = 'print, bad$, print';
                  list.deleteMedium('PRINT');
                  list.appendMedium('screen, print');
                  log.push(String(list), box.offsetHeight);
                  list.mediaText = null;
                  log.push(list.length, box.offsetHeight);
                  sheet.deleteRule(1);
                  list.appendMedium('screen');
                  log.push(list.item(0), box.offsetHeight);
                  document.title = log.join('|');
                </script>
                """,
            url: origin
        )
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 240, height: 160))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "print|7|true|(prefers-color-scheme: light)|19|23|not all|7|0|23|screen|7")
    }

    @Test func nestedMediaAssignmentsForwardToTheCurrentSetter() async throws {
        let page = Page(
            html: """
                <style>div { height: 9px; @media print { height: 18px } }</style>
                <div></div>
                <script>
                  const style = document.styleSheets[0].cssRules[0];
                  const rule = style.cssRules[0];
                  const box = document.querySelector('div');
                  const log = [rule instanceof CSSMediaRule, rule.media instanceof MediaList, box.offsetHeight];
                  rule.media = 'screen';
                  log.push(box.offsetHeight, rule.parentRule === style);
                  Object.defineProperty(rule.media, 'mediaText', {set(input) { throw input; }});
                  const token = {};
                  try { rule.media = token; } catch (value) { log.push(value === token); }
                  log.push(rule.conditionText);
                  document.title = log.join('|');
                </script>
                """,
            url: origin
        )
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 240, height: 160))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|true|9|18|true|true|screen")
    }

    @Test func displayPreferencesUpdateStyleAndQueriesWithoutResizing() async throws {
        let page = Page(
            html: """
                <style>
                  div { height: 12px }
                  @media (prefers-color-scheme: dark) and (prefers-reduced-motion) {
                    div { height: 31px }
                  }
                  @media (prefers-contrast: more) and (forced-colors: none) {
                    div { height: 44px }
                  }
                </style>
                <div></div>
                <script>
                  const box = document.querySelector('div');
                  const style = getComputedStyle(box);
                  const dark = matchMedia('(prefers-color-scheme: dark)');
                  const motion = matchMedia('(prefers-reduced-motion: reduce)');
                  const glass = matchMedia('(prefers-reduced-transparency)');
                  const contrast = matchMedia('(prefers-contrast)');
                  const read = () => [dark.matches, motion.matches, glass.matches,
                                      style.height, box.offsetHeight].join(',');
                  document.title = read();
                  dark.onchange = () => {
                    document.cookie = 'mode=light';
                    queueMicrotask(() => document.title += '|' + read());
                  };
                  contrast.onchange = () => document.title += '|' + read();
                  addEventListener('resize', () => document.title += '|resize');
                </script>
                """,
            url: origin
        )
        let size = CGSize(width: 240, height: 160)
        var hints = ClientHintContext.navigation
        hints.preferences = .init(dark: true, reducedMotion: true, reducedTransparency: false)
        let network = DocumentNetwork(navigation: nil, hints: hints)
        let session = BrowserSession()
        try await page.prepare(
            response: Response(data: Data(), url: origin, status: 200, mimeType: "text/html"),
            session: session,
            viewport: .init(size: size),
            screen: nil,
            network: network,
            timeOrigin: .now
        )
        let next = ClientHintPreferences(dark: false, reducedMotion: false, reducedTransparency: true)
        _ = page.viewportDidResize(to: size, preferences: next)
        let update = try await page.runDueTask(session: session)
        #expect(update?.title == "true,true,false,31px,31|false,false,true,12px,12")
        #expect(await session.documentCookie(for: origin) == "mode=light")
        let contrast = ClientHintPreferences(
            dark: false,
            reducedMotion: false,
            reducedTransparency: true,
            increasedContrast: true
        )
        _ = page.viewportDidResize(to: size, preferences: contrast)
        _ = page.viewportDidResize(to: size, preferences: contrast)
        _ = try await page.runDueTask(session: session)
        #expect(try await page.runDueTask(session: session) == nil)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,true,false,31px,31|false,false,true,12px,12|false,false,true,44px,44")
        #expect(network.clientHints.preferences == contrast)
    }

    @Test("A live declaration sees interaction, ancestor attributes and media changes between reads")
    func liveDeclarationTracksSelectorAndViewportChanges() async throws {
        let page = Page(
            html: """
                <style>
                  span { height: 10px }
                  section:focus-within span { height: 20px }
                  section[data-open] span { height: 30px }
                  @media (min-width: 400px) { section[data-open] span { height: 40px } }
                </style>
                <section><button>go</button><span></span></section>
                <script>
                  const style = getComputedStyle(document.querySelector('span'));
                  const values = [style.height, style.getPropertyValue('height')];
                  document.querySelector('button').focus();
                  values.push(style.height);
                  document.querySelector('section').dataset.open = 'yes';
                  values.push(style.height);
                  addEventListener('resize', () => {
                    values.push(style.height);
                    document.title = values.join('|');
                  });
                </script>
                """,
            url: origin
        )

        let session = BrowserSession()
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 300, height: 100)))
        _ = page.viewportDidResize(to: CGSize(width: 500, height: 100))
        _ = try await page.runDueTask(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "10px|10px|20px|30px|40px")
    }

    @Test(
        "Author sheets reuse unchanged parses across CSSOM edits, moves, and media changes",
        arguments: [false, true]
    )
    func reusesIndependentAuthorSheets(layered: Bool) async throws {
        func rule(_ css: String, in layer: String) -> String {
            layered ? "@layer \(layer) { \(css) }" : css
        }

        let page = Page(
            html: """
                <style id=first>\(rule("p { color: red; height: 13px }", in: "first"))</style>
                <style id=second>\(rule("p { color: blue; height: 17px }", in: "second"))</style>
                <p id=target>sample</p>
                <script>
                  const target = document.getElementById('target');
                  const first = document.getElementById('first');
                  const second = document.getElementById('second');
                  const computed = getComputedStyle(target);
                  const before = computed.color;
                  second.sheet.insertRule('\(rule("p { height: 19px }", in: "second"))', second.sheet.cssRules.length);
                  const edited = computed.height;
                  document.head.appendChild(first);
                  const reordered = computed.color;
                  first.setAttribute('media', '(min-width: 400px)');
                  document.title = [before, edited, reordered, computed.color].join('|');
                </script>
                """,
            url: origin
        )

        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "rgb(0, 0, 255)|19px|rgb(255, 0, 0)|rgb(0, 0, 255)")
        #expect(page.authorSheetParseCount == 4)

        let target = try #require(page.document.descendants.first { $0["id"] == "target" })
        let narrow = page.layout(viewport: CGSize(width: 320, height: 100))
        let wide = page.layout(viewport: CGSize(width: 500, height: 100))
        #expect(narrow.frames[ObjectIdentifier(target)]?.height == 19)
        #expect(wide.frames[ObjectIdentifier(target)]?.height == 13)
        #expect(page.authorSheetParseCount == 4)
    }

    @Test("Author sheets reuse their display-mode-independent parse across fullscreen changes")
    func reusesAuthorSheetsAcrossFullscreenChanges() async throws {
        let page = Page(
            html: """
                <style>
                  p { height: 11px }
                  @media (display-mode: fullscreen) { p { height: 29px } }
                </style>
                <style>p { width: 17px }</style>
                <p id=target>sample</p>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)

        let target = try #require(page.document.descendants.first { $0["id"] == "target" })
        let viewport = CGSize(width: 240, height: 100)
        #expect(page.layout(viewport: viewport).frames[ObjectIdentifier(target)]?.height == 11)

        page.updateFullscreenDisplayMode(true)
        #expect(page.layout(viewport: viewport).frames[ObjectIdentifier(target)]?.height == 29)

        page.updateFullscreenDisplayMode(false)
        #expect(page.layout(viewport: viewport).frames[ObjectIdentifier(target)]?.height == 11)

        page.updateFullscreenDisplayMode(true)
        #expect(page.layout(viewport: viewport).frames[ObjectIdentifier(target)]?.height == 29)
        #expect(page.authorSheetParseCount == 3)

        _ = try await page.evaluateConsole(
            "document.querySelector('style').textContent = 'p { height: 13px } @media (display-mode: fullscreen) { p { height: 31px } }'",
            in: page.console,
            session: session
        )
        #expect(page.layout(viewport: viewport).frames[ObjectIdentifier(target)]?.height == 31)

        page.updateFullscreenDisplayMode(false)
        #expect(page.layout(viewport: viewport).frames[ObjectIdentifier(target)]?.height == 13)

        page.updateFullscreenDisplayMode(true)
        #expect(page.layout(viewport: viewport).frames[ObjectIdentifier(target)]?.height == 31)
        #expect(page.authorSheetParseCount == 5)
    }

    @Test("Malformed EOF in one sheet cannot consume the following sheet")
    func isolatesMalformedSheetEOF() async throws {
        let page = Page(
            html: "<style>p { color: red</style><style>p { height: 23px }</style><p id=target>sample</p>",
            url: origin
        )
        try await page.prepare(session: BrowserSession())

        let target = try #require(page.document.descendants.first { $0["id"] == "target" })
        let result = page.layout(viewport: CGSize(width: 320, height: 100))
        #expect(result.frames[ObjectIdentifier(target)]?.height == 23)
    }

    @Test("Layer order and property registrations remain shared across author sheets")
    func preservesLayerOrderAcrossAuthorSheets() async throws {
        let page = Page(
            html: """
                <style>
                  @property --height { syntax: "*"; inherits: false; initial-value: 31px; }
                  @layer base, theme; @layer theme { p { height: var(--height) } }
                </style>
                <style>@layer base { p { height: 11px } }</style><p id=target>sample</p>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())

        let target = try #require(page.document.descendants.first { $0["id"] == "target" })
        let result = page.layout(viewport: CGSize(width: 320, height: 100))
        #expect(result.frames[ObjectIdentifier(target)]?.height == 31)
    }

    @Test("Author sheets are preserved across non-stylesheet DOM edits and invalidated on sheet changes")
    func preservesAuthorSheetsAcrossOrdinaryDOMEdits() async throws {
        let testOrigin = URL(string: "https://cache-test.example.test/document")!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StyleSheetCacheProtocol.self]
        let page = Page(
            html: """
                <!doctype html>
                <html>
                  <head>
                    <base href="https://cache-test.example.test/">
                    <style id="s">
                      *, ::before, ::after { box-sizing: border-box; }
                      p { height: 10px; }
                      .hi { color: rgb(0, 128, 0); }
                    </style>
                    <link id="l" rel="stylesheet" href="extra.css">
                  </head>
                  <body>
                    <div id="host"></div>
                    <p id="target" class="a">hello</p>
                  </body>
                </html>
                """,
            url: testOrigin
        )
        defer { page.close() }
        let session = BrowserSession(configuration: configuration)
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 320, height: 200)))
        try await drainImports(on: page, session: session)

        let beforeRev = page.authorSheets.revision
        let beforeParses = page.authorSheetParseCount

        // Ordinary DOM, class, attribute, inline style, and child edits must not invalidate authorSheets.
        _ = try await page.evaluateConsole(
            """
            const p = document.getElementById('target');
            p.className = 'hi';
            p.classList.add('extra');
            p.id = 'target';
            p.setAttribute('data-state', 'open');
            p.style.marginLeft = '4px';
            p.textContent = 'updated';
            const child = document.createElement('span');
            child.textContent = 'x';
            document.body.appendChild(child);
            document.body.removeChild(child);
            document.title = getComputedStyle(p).color + '|' + getComputedStyle(p, '::before').boxSizing + '|' + getComputedStyle(p).paddingTop;
            """,
            in: page.console,
            session: session
        )
        #expect(page.authorSheets.revision == beforeRev)
        #expect(page.authorSheetParseCount == beforeParses)
        #expect(page.title == "rgb(0, 128, 0)|border-box|6px")

        // <style> text edit invalidates and applies.
        _ = try await page.evaluateConsole(
            "document.getElementById('s').textContent = '*, ::before, ::after { box-sizing: border-box; } p { height: 22px; }';",
            in: page.console,
            session: session
        )
        #expect(page.authorSheets.revision > beforeRev)
        let afterStyleText = page.authorSheets.revision
        let target = try #require(page.document.descendants.first { $0["id"] == "target" })
        #expect(page.computedStyle(for: target)["height"] == "22px")

        // <style> child Text.data edit invalidates and applies.
        _ = try await page.evaluateConsole(
            "document.getElementById('s').firstChild.data = '*, ::before, ::after { box-sizing: border-box; } p { height: 26px; }';",
            in: page.console,
            session: session
        )
        #expect(page.authorSheets.revision > afterStyleText)
        let afterTextData = page.authorSheets.revision
        #expect(page.computedStyle(for: target)["height"] == "26px")

        // CSSOM insertRule / deleteRule update both element and ::before computed styles.
        _ = try await page.evaluateConsole(
            """
            (() => {
              const sheet = document.getElementById('s').sheet;
              sheet.insertRule('p::before { content: "x"; color: rgb(1, 2, 3); }', sheet.cssRules.length);
              document.title = getComputedStyle(document.getElementById('target'), '::before').color;
            })();
            """,
            in: page.console,
            session: session
        )
        #expect(page.authorSheets.revision > afterTextData)
        #expect(page.title == "rgb(1, 2, 3)")
        let afterInsert = page.authorSheets.revision

        _ = try await page.evaluateConsole(
            """
            (() => {
              const sheet = document.getElementById('s').sheet;
              sheet.deleteRule(sheet.cssRules.length - 1);
              document.title = getComputedStyle(document.getElementById('target'), '::before').content;
            })();
            """,
            in: page.console,
            session: session
        )
        #expect(page.authorSheets.revision > afterInsert)
        #expect(page.title == "none")

        // <link> disable, remove, and re-insert invalidate accurately.
        let beforeLinkDisable = page.authorSheets.revision
        _ = try await page.evaluateConsole(
            "document.getElementById('l').disabled = true;",
            in: page.console,
            session: session
        )
        #expect(page.authorSheets.revision > beforeLinkDisable)
        #expect(page.computedStyle(for: target)["padding-top"] == nil)

        let beforeLinkEnable = page.authorSheets.revision
        _ = try await page.evaluateConsole(
            "document.getElementById('l').disabled = false;",
            in: page.console,
            session: session
        )
        try await drainImports(on: page, session: session)
        #expect(page.authorSheets.revision > beforeLinkEnable)
        #expect(page.computedStyle(for: target)["padding-top"] == "6px")

        let beforeLinkRemove = page.authorSheets.revision
        _ = try await page.evaluateConsole(
            "window.__savedLink = document.getElementById('l'); window.__savedLink.remove();",
            in: page.console,
            session: session
        )
        #expect(page.authorSheets.revision > beforeLinkRemove)
        #expect(page.computedStyle(for: target)["padding-top"] == nil)

        let beforeLinkInsert = page.authorSheets.revision
        _ = try await page.evaluateConsole(
            "document.head.appendChild(window.__savedLink);",
            in: page.console,
            session: session
        )
        try await drainImports(on: page, session: session)
        #expect(page.authorSheets.revision > beforeLinkInsert)
        #expect(page.computedStyle(for: target)["padding-top"] == "6px")

        // <base> href change invalidates authorSheets.
        let beforeBase = page.authorSheets.revision
        _ = try await page.evaluateConsole(
            "document.querySelector('base').setAttribute('href', 'https://cache-test.example.test/sub/');",
            in: page.console,
            session: session
        )
        #expect(page.authorSheets.revision > beforeBase)

        // Adopted stylesheet on document and shadow root invalidate and apply.
        let beforeAdopt = page.authorSheets.revision
        _ = try await page.evaluateConsole(
            """
            const adopted = new CSSStyleSheet();
            adopted.replaceSync('p { height: 40px; }');
            document.adoptedStyleSheets = [adopted];
            const host = document.getElementById('host');
            const sr = host.attachShadow({ mode: 'open' });
            const shadowSheet = new CSSStyleSheet();
            shadowSheet.replaceSync('span { width: 33px; }');
            sr.adoptedStyleSheets = [shadowSheet];
            sr.innerHTML = '<span id="in-shadow"></span>';
            document.title = getComputedStyle(document.getElementById('target')).height + '|' + getComputedStyle(sr.getElementById('in-shadow')).width;
            """,
            in: page.console,
            session: session
        )
        #expect(page.authorSheets.revision > beforeAdopt)
        #expect(page.title == "40px|33px")
    }

    @Test func styleElementUpdatesWhenImportsAreAddedAndRemoved() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StyleSheetCacheProtocol.self]
        let session = BrowserSession(configuration: configuration)
        let page = Page(
            html: """
                <head>
                  <style id="s">p { width: 10px; }</style>
                </head>
                <body><p id="target"></p></body>
                """,
            url: URL(string: "https://cache-test.example.test/page.html")!
        )
        defer { page.close() }
        try await page.prepare(
            session: session,
            viewport: .init(size: CGSize(width: 240, height: 160))
        )
        let target = try #require(page.document.descendants.first { $0["id"] == "target" })
        #expect(page.computedStyle(for: target)["width"] == "10px")
        #expect(page.computedStyle(for: target)["padding-top"] == nil)

        // Mutating an unrelated element keeps the reconciled style state intact.
        _ = try await page.evaluateConsole(
            "document.getElementById('target').textContent = 'updated';",
            in: page.console,
            session: session
        )
        #expect(page.computedStyle(for: target)["padding-top"] == nil)

        // Adding @import via textContent fetches and applies the imported sheet.
        _ = try await page.evaluateConsole(
            "document.getElementById('s').textContent = '@import \"imported.css\"; p { width: 20px; }';",
            in: page.console,
            session: session
        )
        try await drainImports(on: page, session: session)
        #expect(page.computedStyle(for: target)["width"] == "20px")
        #expect(page.computedStyle(for: target)["padding-top"] == "6px")

        // Removing @import drops the imported sheet cleanly.
        _ = try await page.evaluateConsole(
            "document.getElementById('s').firstChild.data = 'p { width: 30px; }';",
            in: page.console,
            session: session
        )
        try await drainImports(on: page, session: session)
        #expect(page.computedStyle(for: target)["width"] == "30px")
        #expect(page.computedStyle(for: target)["padding-top"] == nil)

        // Adding @import again via child text mutation re-fetches and applies it.
        _ = try await page.evaluateConsole(
            "document.getElementById('s').firstChild.data = '@import \"imported.css\"; p { width: 40px; }';",
            in: page.console,
            session: session
        )
        try await drainImports(on: page, session: session)
        #expect(page.computedStyle(for: target)["width"] == "40px")
        #expect(page.computedStyle(for: target)["padding-top"] == "6px")
    }

    @Test func constructedStyleSheetDefersRuleWrappingAndInvalidatesOnlyWhenAdopted() async throws {
        let session = BrowserSession()
        let page = Page(
            html: "<body><p id='target'>text</p></body>",
            url: URL(string: "https://cache-test.example.test/constructed.html")!
        )
        defer { page.close() }
        try await page.prepare(
            session: session,
            viewport: .init(size: CGSize(width: 320, height: 200))
        )
        let target = try #require(page.document.descendants.first { $0["id"] == "target" })

        // Unadopted constructed stylesheet mutations do not bump authorSheets.revision.
        let beforeUnadopted = page.authorSheets.revision
        _ = try await page.evaluateConsole(
            """
            window.__sheet = new CSSStyleSheet();
            window.__sheet.replaceSync('p { width: 42px; }');
            window.__sheet.disabled = true;
            window.__sheet.disabled = false;
            """,
            in: page.console,
            session: session
        )
        #expect(page.authorSheets.revision == beforeUnadopted)

        // Adopting applies the deferred source to the cascade; later cssRules access materializes lazily.
        _ = try await page.evaluateConsole(
            """
            document.adoptedStyleSheets = [window.__sheet];
            document.title = getComputedStyle(document.getElementById('target')).width;
            """,
            in: page.console,
            session: session
        )
        #expect(page.authorSheets.revision > beforeUnadopted)
        #expect(page.title == "42px")

        let beforeRuleEdit = page.authorSheets.revision
        _ = try await page.evaluateConsole(
            """
            const countBefore = window.__sheet.cssRules.length;
            window.__sheet.insertRule('p { height: 19px; }', 1);
            const countAfter = window.__sheet.cssRules.length;
            window.__sheet.deleteRule(0);
            document.title = [
              countBefore,
              countAfter,
              window.__sheet.cssRules.length,
              getComputedStyle(document.getElementById('target')).height
            ].join(',');
            """,
            in: page.console,
            session: session
        )
        #expect(page.authorSheets.revision > beforeRuleEdit)
        #expect(page.title == "1,2,1,19px")

        // @import inside replaceSync stays ignored while subsequent rules still apply.
        _ = try await page.evaluateConsole(
            """
            window.__sheet.replaceSync('@import "ignored.css"; p { margin-top: 9px; }');
            document.title = window.__sheet.cssRules.length + ':' + getComputedStyle(document.getElementById('target')).marginTop;
            """,
            in: page.console,
            session: session
        )
        #expect(page.title == "1:9px")
        #expect(page.computedStyle(for: target)["margin-top"] == "9px")

        // Disabling an adopted sheet invalidates and stops applying its rules.
        let beforeDisable = page.authorSheets.revision
        _ = try await page.evaluateConsole(
            "window.__sheet.disabled = true;",
            in: page.console,
            session: session
        )
        #expect(page.authorSheets.revision > beforeDisable)
        #expect(page.computedStyle(for: target)["margin-top"] != "9px")
    }

    @Test func sharedAdoptedShadowSheetsComposeDistinctCombinationsAndTrackViewport() async throws {
        let session = BrowserSession()
        let page = Page(
            html: "<body><div id='a'></div><div id='b'></div></body>",
            url: URL(string: "https://cache-test.example.test/shadow-cache.html")!
        )
        defer { page.close() }
        try await page.prepare(
            session: session,
            viewport: .init(size: CGSize(width: 400, height: 240))
        )
        _ = try await page.evaluateConsole(
            """
            window.__shared = new CSSStyleSheet();
            window.__shared.replaceSync(':host { --pad: 8px; } @media (min-width: 500px) { :host { --pad: 24px; } }');
            const localA = new CSSStyleSheet();
            localA.replaceSync('span { padding-left: var(--pad); width: 30px; display: block; }');
            const localB = new CSSStyleSheet();
            localB.replaceSync('span { padding-left: var(--pad); width: 60px; display: block; }');

            const srA = document.getElementById('a').attachShadow({ mode: 'open' });
            srA.adoptedStyleSheets = [window.__shared, localA];
            srA.innerHTML = '<span id="s">a</span>';

            const srB = document.getElementById('b').attachShadow({ mode: 'open' });
            srB.adoptedStyleSheets = [window.__shared, localB];
            srB.innerHTML = '<span id="s">b</span>';

            const read = () => [
              getComputedStyle(srA.getElementById('s')).paddingLeft,
              getComputedStyle(srA.getElementById('s')).width,
              getComputedStyle(srB.getElementById('s')).paddingLeft,
              getComputedStyle(srB.getElementById('s')).width
            ].join(',');
            window.__read = read;
            document.title = read();
            """,
            in: page.console,
            session: session
        )
        #expect(page.title == "8px,30px,8px,60px")

        // Resizing across the media query breakpoint updates cached shadow sheets.
        _ = page.viewportDidResize(to: CGSize(width: 600, height: 240), scale: 1, scrollbarStyle: .overlay)
        _ = try await page.evaluateConsole(
            "document.title = window.__read();",
            in: page.console,
            session: session
        )
        #expect(page.title == "24px,30px,24px,60px")

        // Mutating the shared sheet invalidates both distinct shadow combinations.
        _ = try await page.evaluateConsole(
            """
            window.__shared.replaceSync(':host { --pad: 14px; }');
            document.title = window.__read();
            """,
            in: page.console,
            session: session
        )
        #expect(page.title == "14px,30px,14px,60px")
    }

    @Test func provisionalMeasurementReusesLayoutAcrossInitialImagesAndAnimations() async throws {
        let session = BrowserSession()
        let svgDataURI =
            "data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' width='20' height='20'><rect width='20' height='20' fill='red'/></svg>"
        let page = Page(
            html: """
                <style>
                  body { margin: 0; }
                  #box { width: 120px; height: 40px; }
                  #dot { width: 10px; height: 10px; animation: fade 1s infinite; }
                  @keyframes fade { from { opacity: 0.2; } to { opacity: 1; } }
                  img { width: 20px; height: 20px; display: block; }
                </style>
                <body>
                  <div id="box"></div>
                  <div id="dot"></div>
                  <img src="\(svgDataURI)">
                  <script>
                    const box = document.getElementById('box');
                    document.title = String(box.clientWidth);
                  </script>
                </body>
                """,
            url: URL(string: "https://cache-test.example.test/reuse.html")!
        )
        defer { page.close() }
        let viewport = CGSize(width: 320, height: 200)
        try await page.prepare(session: session, viewport: .init(size: viewport))
        #expect(page.title == "120")

        // First presentation should paint cleanly using the provisional measurement.
        let first = page.layout(viewport: viewport)
        #expect(first.contentHeight >= 70)

        // Subsequent DOM/style mutation must still invalidate and reflect on the next layout.
        _ = try await page.evaluateConsole(
            "document.getElementById('box').style.height = '160px';",
            in: page.console,
            session: session
        )
        let second = page.layout(viewport: viewport)
        #expect(second.contentHeight >= 190)
    }
}

private final class StyleSheetCacheProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "cache-test.example.test"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let body = Data("p { padding-top: 6px; }".utf8)
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/css"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
