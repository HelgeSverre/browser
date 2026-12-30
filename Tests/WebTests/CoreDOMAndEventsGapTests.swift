import CoreGraphics
import DOM
import Foundation
import Networking
import Testing

@testable import JavaScript
@testable import Web

@Suite struct CoreDOMAndEventsGapTests {
    private let origin = URL(string: "https://example.test/")!

    @Test(
        "Interfaces and attributes report their standard values",
        arguments: [
            (
                "",
                """
                [Object.prototype.toString.call(location), location instanceof Location,
                  Object.prototype.toString.call(document), new Document() instanceof HTMLDocument,
                  new DOMParser().parseFromString("<a/>", "text/xml") instanceof HTMLDocument,
                  Object.getPrototypeOf(HTMLDocument) === Document]
                """,
                "[object Location],true,[object HTMLDocument],false,false,true"
            ),
            (
                """
                const copies = [new RangeError('a'), Object.assign(new Error('b'), {name: 'Custom', extra: 1}),
                  Object.defineProperty(new Error(), 'message', {get() { return 'c'; }})].map(e => structuredClone(e));
                """,
                "copies.map(e => [e instanceof Error, Object.getPrototypeOf(e).name, e.name, e.message, e.extra].join(':'))",
                "true:RangeError:RangeError:a:,true:Error:Error:b:,true:Error:Error::"
            ),
            (
                "const names = Object.getPrototypeOf(Window.prototype);",
                """
                [Object.getPrototypeOf(window) === Window.prototype, Object.prototype.toString.call(names),
                  Object.getPrototypeOf(names) === EventTarget.prototype]
                """,
                "true,[object WindowProperties],true"
            ),
            (
                """
                const input = (type, value, extra = {}) =>
                  Object.assign(document.createElement('input'), {type, ...extra, value});
                const read = (type, value) => input(type, value).valueAsNumber;
                const write = (type, number) =>
                  { const node = input(type, ''); node.valueAsNumber = number; return node.value; };
                const day = input('date', '2024-02-28'); day.stepUp(2);
                const clock = input('time', '10:00', {step: '90'}); clock.stepDown();
                const dated = input('week', ''); dated.valueAsDate = new Date(Date.UTC(2021, 0, 3));
                const count = input('number', '5', {min: '0', max: '9', step: '3'}); count.stepUp(); count.stepUp();
                """,
                """
                [read('date', '1970-01-02'), read('month', '1971-02'), read('week', '1970-W01'),
                  read('time', '00:01:00.5'), read('datetime-local', '1970-01-01T01:00'), read('date', ''),
                  write('date', 951782400000), write('month', -1), write('time', 3661000), write('date', NaN),
                  day.value, clock.value, dated.value, count.value, day.valueAsDate.toISOString(),
                  input('datetime-local', '2020-01-01T00:00').valueAsDate].join('|')
                """,
                "86400000|13|-259200000|60500|3600000|NaN|2000-02-29|1969-12|01:01:01||2024-03-01|09:58:30|"
                    + "2020-W53|9|2024-03-01T00:00:00.000Z|"
            ),
            (
                """
                const settings = options => {
                  const got = document.createElement('canvas').getContext('2d', options).getContextAttributes();
                  return [got.alpha, got.colorSpace, got.desynchronized, got.willReadFrequently].join(':');
                };
                """,
                "[settings(), settings({willReadFrequently: true})]",
                "true:srgb:false:false,true:srgb:false:true"
            ),
            (
                """
                const outer = document.createElement('div'), inner = document.createElement('p');
                outer.append(inner); outer.translate = false; outer.setAttribute('spellcheck', 'FALSE');
                const link = document.createElement('a'), before = link.draggable; link.href = '/x';
                const image = document.createElement('img'); image.draggable = false;
                """,
                """
                [inner.translate, outer.getAttribute('translate'), inner.spellcheck, before, link.draggable,
                  image.draggable, image.getAttribute('draggable'), inner.draggable]
                """,
                "false,no,false,false,true,false,false,false"
            ),
        ]
    )
    func standardValues(setup: String, value: String, expected: String) async throws {
        let page = Page(html: "<script></script>", url: origin)
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = try await page.evaluateConsole(
            "{ \(setup)\ndocument.title = String(\(value)); }",
            in: page.console,
            session: session
        )
        #expect(page.title == expected)
    }

    @Test func adoptNodePreservesIdentityDetachesAndUpdatesOwnerDocuments() async throws {
        let page = Page(
            html: """
                <div id="source"><span id="child" data-x="1">hello</span><template id="tpl"><p>inside</p></template></div>
                <div id="shadow-host"></div>
                <script>
                (async () => {
                  const results = {};
                  const other = document.implementation.createHTMLDocument("other");
                  const otherBox = other.createElement("div");
                  const otherChild = other.createElement("b");
                  otherChild.textContent = "nested";
                  otherChild.setAttribute("id", "nested");
                  const attachedAttr = otherChild.getAttributeNode("id");
                  otherBox.appendChild(otherChild);
                  other.body.appendChild(otherBox);

                  const mutations = [];
                  const observer = new MutationObserver(records => {
                    for (const r of records) {
                      mutations.push({ type: r.type, target: r.target, removed: r.removedNodes[0] || null, attr: r.attributeName });
                    }
                  });
                  observer.observe(other.body, { childList: true });
                  observer.observe(otherChild, { attributes: true });

                  const adopted = document.adoptNode(otherBox);
                  await Promise.resolve();

                  results.sameIdentity = adopted === otherBox;
                  results.detached = otherBox.parentNode === null && other.body.childNodes.length === 0;
                  results.ownerUpdated = otherBox.ownerDocument === document;
                  results.childOwnerUpdated = otherChild.ownerDocument === document;
                  results.textOwnerUpdated = otherChild.firstChild.ownerDocument === document;
                  results.attachedAttrFollowsElement = attachedAttr.ownerDocument === document && attachedAttr.ownerElement === otherChild;
                  results.childListMutation = mutations.some(m => m.type === "childList" && m.target === other.body && m.removed === otherBox);

                  const detachedAttr = other.createAttribute("data-a");
                  detachedAttr.value = "v";
                  const adoptedDetachedAttr = document.adoptNode(detachedAttr);
                  results.detachedAttrAdopted = adoptedDetachedAttr === detachedAttr && detachedAttr.ownerDocument === document && detachedAttr.value === "v";

                  const adoptedLiveAttr = document.adoptNode(attachedAttr);
                  await Promise.resolve();
                  results.liveAttrAdopted =
                    adoptedLiveAttr === attachedAttr &&
                    attachedAttr.ownerElement === null &&
                    attachedAttr.ownerDocument === document &&
                    otherChild.getAttribute("id") === null &&
                    mutations.some(m => m.type === "attributes" && m.target === otherChild && m.attr === "id");

                  // Same-document adoptNode still detaches and notifies observers.
                  const source = document.getElementById("source");
                  const child = document.getElementById("child");
                  const sameMutations = [];
                  new MutationObserver(records => sameMutations.push(...records)).observe(source, { childList: true });
                  const sameAdopted = document.adoptNode(child);
                  await Promise.resolve();
                  results.sameDocAdopted = sameAdopted === child && child.parentNode === null && sameMutations.length === 1;

                  // Template contents are adopted to the new document's inert template document.
                  const tpl = document.getElementById("tpl");
                  const oldTplDoc = tpl.content.ownerDocument;
                  other.adoptNode(tpl);
                  results.templateContentOwnerChanged = tpl.content.ownerDocument !== oldTplDoc && tpl.content.ownerDocument !== other;

                  // Adopting a template's content fragment (non-null host) is a no-op returning it.
                  const tpl2 = document.createElement("template");
                  const tpl2Owner = tpl2.content.ownerDocument;
                  const tpl2Result = other.adoptNode(tpl2.content);
                  results.templateFragmentNoOp = tpl2Result === tpl2.content && tpl2.content.ownerDocument === tpl2Owner;

                  // Adopting a shadow host adopts its shadow root recursively.
                  const host = document.getElementById("shadow-host");
                  const shadow = host.attachShadow({ mode: "open" });
                  const shadowChild = document.createElement("em");
                  shadow.appendChild(shadowChild);
                  other.adoptNode(host);
                  results.shadowOwnerUpdated = shadow.ownerDocument === other && shadowChild.ownerDocument === other;

                  function errorName(fn) {
                    try { fn(); return "none"; } catch (e) { return e.name; }
                  }
                  results.documentError = errorName(() => document.adoptNode(other));
                  results.shadowError = errorName(() => document.adoptNode(shadow));
                  results.receiverError = errorName(() => Document.prototype.adoptNode.call({}, otherBox));
                  results.missingArgError = errorName(() => document.adoptNode());
                  results.nonNodeError = errorName(() => document.adoptNode({}));

                  document.title = JSON.stringify(results);
                })();
                </script>
                """,
            url: origin
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        let data = try #require(page.title.data(using: .utf8))
        let results = try JSONDecoder().decode([String: StringOrBool].self, from: data)
        #expect(results["sameIdentity"] == .bool(true))
        #expect(results["detached"] == .bool(true))
        #expect(results["ownerUpdated"] == .bool(true))
        #expect(results["childOwnerUpdated"] == .bool(true))
        #expect(results["textOwnerUpdated"] == .bool(true))
        #expect(results["attachedAttrFollowsElement"] == .bool(true))
        #expect(results["childListMutation"] == .bool(true))
        #expect(results["detachedAttrAdopted"] == .bool(true))
        #expect(results["liveAttrAdopted"] == .bool(true))
        #expect(results["sameDocAdopted"] == .bool(true))
        #expect(results["templateContentOwnerChanged"] == .bool(true))
        #expect(results["templateFragmentNoOp"] == .bool(true))
        #expect(results["shadowOwnerUpdated"] == .bool(true))
        #expect(results["documentError"] == .string("NotSupportedError"))
        #expect(results["shadowError"] == .string("HierarchyRequestError"))
        #expect(results["receiverError"] == .string("TypeError"))
        #expect(results["missingArgError"] == .string("TypeError"))
        #expect(results["nonNodeError"] == .string("TypeError"))
        #expect(page.diagnostics.isEmpty)
    }

    @Test func documentEncodingAndContentTypeLiveOnPrototype() async throws {
        let page = Page(
            html: """
                <script>
                  const parser = new DOMParser();
                  const empty = new Document();
                  const htmlDoc = document.implementation.createHTMLDocument("h");
                  const xmlDoc = document.implementation.createDocument(null, "root", null);
                  const xhtmlDoc = document.implementation.createDocument("http://www.w3.org/1999/xhtml", "html", null);
                  const svgDoc = document.implementation.createDocument("http://www.w3.org/2000/svg", "svg", null);
                  const parsedTextXML = parser.parseFromString("<r/>", "text/xml");
                  const parsedAppXML = parser.parseFromString("<r/>", "application/xml");
                  const parsedXHTML = parser.parseFromString("<html/>", "application/xhtml+xml");
                  const parsedSVG = parser.parseFromString("<svg/>", "image/svg+xml");
                  const parsedHTML = parser.parseFromString("<p>hi</p>", "text/html");

                  function throwsTypeError(prop) {
                    try {
                      Object.getOwnPropertyDescriptor(Document.prototype, prop).get.call({});
                      return false;
                    } catch (e) {
                      return e.name === "TypeError";
                    }
                  }

                  const values = [
                    typeof Object.getOwnPropertyDescriptor(Document.prototype, "characterSet").get,
                    typeof Object.getOwnPropertyDescriptor(Document.prototype, "charset").get,
                    typeof Object.getOwnPropertyDescriptor(Document.prototype, "inputEncoding").get,
                    typeof Object.getOwnPropertyDescriptor(Document.prototype, "contentType").get,
                    document.characterSet,
                    document.charset,
                    document.inputEncoding,
                    document.contentType,
                    empty.contentType,
                    htmlDoc.contentType,
                    xmlDoc.contentType,
                    xhtmlDoc.contentType,
                    svgDoc.contentType,
                    parsedTextXML.contentType,
                    parsedAppXML.contentType,
                    parsedXHTML.contentType,
                    parsedSVG.contentType,
                    parsedHTML.contentType,
                    throwsTypeError("characterSet"),
                    throwsTypeError("charset"),
                    throwsTypeError("inputEncoding"),
                    throwsTypeError("contentType"),
                  ];
                  document.title = values.join("|");
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(
            page.title
                == [
                    "function", "function", "function", "function",
                    "UTF-8", "UTF-8", "UTF-8", "text/html",
                    "application/xml", "text/html", "application/xml",
                    "application/xhtml+xml", "image/svg+xml",
                    "text/xml", "application/xml", "application/xhtml+xml",
                    "image/svg+xml", "text/html",
                    "true", "true", "true", "true",
                ].joined(separator: "|")
        )
        #expect(page.diagnostics.isEmpty)
    }

    @Test func nodeNamespaceLookupAlgorithmsMatchDOMSpec() async throws {
        let page = Page(
            html: """
                <!doctype html>
                <div id="html-el">text<!--comment--></div>
                <script>
                  const XMLNS = "http://www.w3.org/2000/xmlns/";
                  const HTML = "http://www.w3.org/1999/xhtml";
                  const SVG = "http://www.w3.org/2000/svg";
                  const A = "urn:a";
                  const B = "urn:b";

                  const xml = new DOMParser().parseFromString(
                    '<root xmlns="urn:default" xmlns:a="urn:a"><a:child xmlns:b="urn:b">hi<inner xmlns=""/></a:child></root>',
                    "application/xml"
                  );
                  const root = xml.documentElement;
                  const child = root.firstChild;
                  const text = child.firstChild;
                  const inner = child.lastChild;
                  const pi = xml.createProcessingInstruction("t", "d");
                  child.appendChild(pi);
                  child.setAttribute("k", "v");
                  const attr = child.getAttributeNode("k");
                  const detachedAttr = xml.createAttribute("d");
                  const frag = xml.createDocumentFragment();
                  const doctype = document.doctype;

                  const elNoPrefix = document.createElementNS(A, "item");
                  elNoPrefix.setAttributeNS(XMLNS, "xmlns:p", A);
                  const elWithPrefix = document.createElementNS(A, "own:item");
                  elWithPrefix.setAttributeNS(XMLNS, "xmlns:other", A);

                  function errorName(fn) {
                    try { fn(); return "none"; } catch (e) { return e.name; }
                  }

                  const checks = [
                    document.lookupNamespaceURI(null) === HTML,
                    document.lookupNamespaceURI("") === HTML,
                    document.isDefaultNamespace(HTML) === true,
                    document.isDefaultNamespace(SVG) === false,
                    document.lookupPrefix(HTML) === null,
                    root.lookupNamespaceURI(null) === "urn:default",
                    root.lookupNamespaceURI("") === "urn:default",
                    root.lookupNamespaceURI("a") === A,
                    root.lookupNamespaceURI("xml") === null,
                    child.lookupNamespaceURI("a") === A,
                    child.lookupNamespaceURI("b") === B,
                    child.lookupNamespaceURI(null) === "urn:default",
                    text.lookupNamespaceURI("a") === A,
                    pi.lookupNamespaceURI("b") === B,
                    attr.lookupNamespaceURI("a") === A,
                    detachedAttr.lookupNamespaceURI("a") === null,
                    detachedAttr.isDefaultNamespace(null) === true,
                    inner.lookupNamespaceURI(null) === null,
                    inner.isDefaultNamespace(null) === true,
                    inner.isDefaultNamespace("") === true,
                    inner.isDefaultNamespace("urn:default") === false,
                    inner.lookupPrefix(A) === "a",
                    child.lookupPrefix(A) === "a",
                    child.lookupPrefix(B) === "b",
                    child.lookupPrefix(null) === null,
                    child.lookupPrefix("") === null,
                    text.lookupPrefix(B) === "b",
                    xml.lookupPrefix(A) === "a",
                    xml.lookupNamespaceURI("a") === A,
                    elNoPrefix.lookupPrefix(A) === "p",
                    elWithPrefix.lookupPrefix(A) === "own",
                    frag.lookupNamespaceURI(null) === null,
                    frag.lookupPrefix(HTML) === null,
                    frag.isDefaultNamespace(null) === true,
                    doctype.lookupNamespaceURI(null) === null,
                    doctype.lookupPrefix(HTML) === null,
                    doctype.isDefaultNamespace("") === true,
                    Node.prototype.lookupNamespaceURI.length === 1,
                    Node.prototype.lookupPrefix.length === 1,
                    Node.prototype.isDefaultNamespace.length === 1,
                    errorName(() => Node.prototype.lookupNamespaceURI.call({}, null)) === "TypeError",
                    errorName(() => Node.prototype.lookupPrefix.call({}, A)) === "TypeError",
                    errorName(() => Node.prototype.isDefaultNamespace.call({}, HTML)) === "TypeError",
                    errorName(() => document.lookupNamespaceURI()) === "TypeError",
                    errorName(() => document.lookupPrefix()) === "TypeError",
                    errorName(() => document.isDefaultNamespace()) === "TypeError",
                  ];
                  document.title = checks.every(Boolean) ? "ok" : "fail:" + checks.map((c, i) => c ? "" : i).filter(Boolean).join(",");
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "ok")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func focusEventConstructsAndDispatchesWithRelatedTarget() async throws {
        let page = Page(
            html: """
                <button id="a">A</button><button id="b">B</button>
                <script>
                  const a = document.getElementById("a");
                  const b = document.getElementById("b");
                  const custom = new EventTarget();
                  const empty = new FocusEvent("focus");
                  const withTarget = new FocusEvent("blur", { relatedTarget: custom, bubbles: false, cancelable: false });
                  const withNull = new FocusEvent("focusin", { relatedTarget: null });

                  function errorName(fn) {
                    try { fn(); return "none"; } catch (e) { return e.name; }
                  }

                  const dispatched = [];
                  for (const [el, type] of [[a, "blur"], [a, "focusout"], [b, "focus"], [b, "focusin"]]) {
                    el.addEventListener(type, e => {
                      dispatched.push({
                        type,
                        isFocus: e instanceof FocusEvent,
                        isUI: e instanceof UIEvent,
                        related: e.relatedTarget === (type === "blur" || type === "focusout" ? b : a),
                      });
                    });
                  }
                  a.focus();
                  b.focus();

                  const checks = [
                    FocusEvent.length === 1,
                    empty instanceof FocusEvent,
                    empty instanceof UIEvent,
                    empty instanceof Event,
                    empty.relatedTarget === null,
                    withTarget.relatedTarget === custom,
                    withNull.relatedTarget === null,
                    errorName(() => new FocusEvent("focus", { relatedTarget: {} })) === "TypeError",
                    errorName(() => Object.getOwnPropertyDescriptor(FocusEvent.prototype, "relatedTarget").get.call(new Event("focus"))) === "TypeError",
                    errorName(() => Object.getOwnPropertyDescriptor(FocusEvent.prototype, "relatedTarget").get.call(new MouseEvent("click"))) === "TypeError",
                    dispatched.length === 4,
                    dispatched.every(d => d.isFocus && d.isUI && d.related),
                  ];
                  document.title = checks.every(Boolean) ? "ok" : "fail:" + checks.map((c, i) => c ? "" : i).filter(Boolean).join(",");
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "ok")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func mediaQueryListEventConstructsAndDispatchesOnChange() async throws {
        let page = Page(
            html: """
                <script>
                  const defaults = new MediaQueryListEvent("change");
                  const initialized = new MediaQueryListEvent("change", { media: "(min-width: 500px)", matches: true });
                  function errorName(fn) {
                    try { fn(); return "none"; } catch (e) { return e.name; }
                  }
                  window.__initOk = [
                    MediaQueryListEvent.length === 1,
                    defaults instanceof MediaQueryListEvent,
                    defaults instanceof Event,
                    defaults.media === "",
                    defaults.matches === false,
                    defaults.relatedTarget === undefined,
                    initialized.media === "(min-width: 500px)",
                    initialized.matches === true,
                    errorName(() => Object.getOwnPropertyDescriptor(MediaQueryListEvent.prototype, "media").get.call(new Event("change"))) === "TypeError",
                    errorName(() => Object.getOwnPropertyDescriptor(MediaQueryListEvent.prototype, "matches").get.call(new Event("change"))) === "TypeError",
                  ].every(Boolean);

                  matchMedia("(min-width: 500px)").addEventListener("change", e => {
                    document.title = [
                      window.__initOk,
                      e instanceof MediaQueryListEvent,
                      e instanceof Event,
                      e.media,
                      e.matches,
                      e.relatedTarget === undefined,
                    ].join("|");
                  });
                </script>
                """,
            url: origin
        )
        let session = BrowserSession()
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 600, height: 200)))
        _ = page.viewportDidResize(to: CGSize(width: 400, height: 200))
        _ = try await page.runDueTask(session: session)
        #expect(page.title == "true|true|true|(min-width: 500px)|false|true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func historyScrollRestorationPersistsPerEntryAndSkipsAutoRestoreWhenManual() async throws {
        let page = Page(
            html: """
                <script>
                  function errorName(fn) {
                    try { fn(); return "none"; } catch (e) { return e.name; }
                  }

                  const log = [];
                  log.push(history.scrollRestoration);
                  history.scrollRestoration = "invalid";
                  log.push(history.scrollRestoration);
                  history.scrollRestoration = 123;
                  log.push(history.scrollRestoration);
                  log.push(errorName(() => { history.scrollRestoration = Symbol("x"); }));
                  log.push(errorName(() => Object.getOwnPropertyDescriptor(History.prototype, "scrollRestoration").get.call({})));
                  log.push(errorName(() => Object.getOwnPropertyDescriptor(History.prototype, "scrollRestoration").set.call({}, "manual")));

                  history.pushState({ step: 2 }, "", "/step2");
                  history.scrollRestoration = "manual";
                  log.push(history.scrollRestoration);
                  window.__log = log;
                  document.title = log.join("|");
                </script>
                """,
            url: origin
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        #expect(page.title == "auto|auto|auto|TypeError|TypeError|TypeError|manual")

        // Going back to entry 1 restores "auto".
        let bridge = try #require(try page.scriptRealm(using: session))
        try bridge.context.evaluate("history.back();")
        _ = try await page.runDueTask(session: session)
        #expect(try bridge.context.evaluate("history.scrollRestoration").description == "auto")

        // Going forward to entry 2 restores "manual" and skips pendingScroll restoration.
        page.location.history.scroll = 150
        try bridge.context.evaluate("history.forward();")
        _ = try await page.runDueTask(session: session)
        #expect(try bridge.context.evaluate("history.scrollRestoration").description == "manual")
        #expect(page.location.pendingScroll == nil)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func fileListIsExposedOnWindowWorkerInputAndDataTransfer() async throws {
        let page = Page(
            html: """
                <input id="file-input" type="file">
                <input id="text-input" type="text">
                <textarea id="ta"></textarea>
                <script>
                  function errorName(fn) {
                    try { fn(); return "none"; } catch (e) { return e.name; }
                  }
                  const fileInput = document.getElementById("file-input");
                  const textInput = document.getElementById("text-input");
                  const ta = document.getElementById("ta");
                  const files = fileInput.files;
                  const dt = new DataTransfer();
                  const dtFiles = dt.files;

                  const checks = [
                    typeof FileList === "function",
                    errorName(() => new FileList()) === "TypeError",
                    files instanceof FileList,
                    files === fileInput.files,
                    files.length === 0,
                    files.item(0) === null,
                    files.item(-1) === null,
                    files[0] === undefined,
                    [...files].length === 0,
                    Array.from(files).length === 0,
                    typeof files[Symbol.iterator] === "function",
                    errorName(() => files.item()) === "TypeError",
                    errorName(() => Object.getOwnPropertyDescriptor(FileList.prototype, "length").get.call({})) === "TypeError",
                    errorName(() => FileList.prototype.item.call({}, 0)) === "TypeError",
                    textInput.files === null,
                    ta.files === undefined,
                    dtFiles instanceof FileList,
                    dtFiles === dt.files,
                    dtFiles.length === 0,
                  ];
                  fileInput.type = "text";
                  checks.push(fileInput.files === null);
                  fileInput.type = "file";
                  checks.push(fileInput.files === files);

                  document.title = checks.every(Boolean) ? "ok" : "fail:" + checks.map((c, i) => c ? "" : i).filter(Boolean).join(",");
                </script>
                """,
            url: origin
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        #expect(page.title == "ok")
        #expect(page.diagnostics.isEmpty)

        // Verify FileList is exposed in DedicatedWorker and cannot be constructed directly.
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let workerResult = await worker.run(
            """
            let threw = false;
            try { new FileList(); } catch (e) { threw = e.name === "TypeError"; }
            (typeof FileList === "function" && threw).toString();
            """
        )
        #expect(workerResult == .value("true"))

        // Verify FileList indexed access, item(), length, and iteration with non-empty entries.
        let bridge = try #require(try page.scriptRealm(using: session))
        let context = bridge.context
        let f1 = try context.evaluate("new File(['a'], 'a.txt', { type: 'text/plain', lastModified: 1 })")
        let f2 = try context.evaluate("new File(['bb'], 'b.txt', { type: 'text/plain', lastModified: 2 })")
        guard case .object(let obj1) = f1, case .object(let obj2) = f2 else {
            Issue.record("Expected File objects")
            return
        }
        let list = ScriptFileList.make([obj1, obj2], in: context)
        context.globalObject["list"] = .object(list)
        let summary = try context.evaluate(
            """
            [
              list instanceof FileList,
              list.length,
              list[0].name,
              list.item(1).name,
              list.item(2) === null,
              list.item(-1) === null,
              [...list].map(f => f.name).join(","),
            ].join("|")
            """
        )
        #expect(summary.description == "true|2|a.txt|b.txt|true|true|a.txt,b.txt")
    }

    @Test func denseArrayFastPathsStayActiveInWindowRealmWithIndexedFrames() async throws {
        let page = Page(
            html: """
                <iframe srcdoc="<p>child</p>"></iframe>
                <script></script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)

        let bridge = try #require(try page.scriptRealm(using: session))
        let context = bridge.context
        let initial = try context.evaluate(
            """
            const list = [1, 2];
            list.push(3);
            list[list.length] = 4;
            list.splice(1, 0, 9);
            const joined = list.concat([5]).slice(0, 5).join(',');
            [window.length, typeof window[0], joined].join('|');
            """
        )
        #expect(initial.description == "1|object|1,9,2,3,4")

        guard case .object(let array) = try context.evaluate("list") else {
            Issue.record("Expected dense JS array")
            return
        }
        #expect(context.interpreter.appendsPlainly(1, to: array))

        // Installing an indexed setter on Array.prototype must disable appendsPlainly and run the setter.
        let intercepted = try context.evaluate(
            """
            const log = [];
            Object.defineProperty(Array.prototype, 5, {
                set(v) { log.push('set:' + v); },
                configurable: true,
            });
            const beforeDelete = list.length;
            list.push(42);
            list[5] = 99;
            delete Array.prototype[5];
            [beforeDelete, log.join(',')].join('|');
            """
        )
        #expect(intercepted.description == "5|set:42,set:99")
    }

    @Test func windowNamedAccessCacheTracksIDAndNameMutations() async throws {
        let page = Page(
            html: """
                <div id="first"></div>
                <img name="hero">
                <div id="host"></div>
                <script>
                  const sr = document.getElementById('host').attachShadow({ mode: 'open' });
                  sr.innerHTML = '<div id="hiddenInShadow"></div>';
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)

        // Initial lookup populates the cache; Shadow DOM ids are excluded.
        _ = try await page.evaluateConsole(
            """
            document.title = [
              window.first === document.getElementById('first'),
              window.hero === document.querySelector('img[name="hero"]'),
              window.hiddenInShadow === undefined,
            ].join('|');
            """,
            in: page.console,
            session: session
        )
        #expect(page.title == "true|true|true")

        let baseRevision = page.document.namedAccessRevision
        let cachedRevision = page.scripts?.cachedNames?.revision
        #expect(cachedRevision == baseRevision)

        // Unrelated mutations keep the cached revision intact and named access exact.
        _ = try await page.evaluateConsole(
            """
            const first = document.getElementById('first');
            first.textContent = 'changed';
            first.className = 'active';
            first.style.color = 'red';
            first.setAttribute('data-state', 'open');
            first.setAttribute('name', 'ignoredOnDiv');
            first.appendChild(document.createElement('span'));
            window.scratch = 123;
            document.title = [
              window.first === first,
              window.hero === document.querySelector('img[name="hero"]'),
              window.ignoredOnDiv === undefined,
              window.scratch,
            ].join('|');
            """,
            in: page.console,
            session: session
        )
        #expect(page.title == "true|true|true|123")
        #expect(page.document.namedAccessRevision == baseRevision)
        #expect(page.scripts?.cachedNames?.revision == baseRevision)

        // Adding, renaming, duplicating, and removing id/name elements update window[name] immediately.
        _ = try await page.evaluateConsole(
            """
            const out = [];
            const box = document.createElement('div');
            box.id = 'alpha';
            document.body.appendChild(box);
            out.push(window.alpha === box);

            box.id = 'beta';
            out.push(window.alpha === undefined, window.beta === box);

            const dup = document.createElement('div');
            dup.id = 'beta';
            document.body.appendChild(dup);
            out.push(window.beta.length === 2, window.beta[0] === box, window.beta[1] === dup);

            box.remove();
            out.push(window.beta === dup);

            const form = document.createElement('form');
            form.setAttribute('name', 'signup');
            document.body.appendChild(form);
            out.push(window.signup === form);

            form.setAttribute('name', 'login');
            out.push(window.signup === undefined, window.login === form);

            form.removeAttribute('name');
            out.push(window.login === undefined);

            const pic = document.querySelector('img[name="hero"]');
            pic.remove();
            out.push(window.hero === undefined);

            const embed = document.createElement('embed');
            embed.setAttribute('name', 'pluginBox');
            const wrapper = document.createElement('div');
            wrapper.appendChild(document.createTextNode('skip'));
            wrapper.appendChild(embed);
            document.body.appendChild(wrapper);
            out.push(window.pluginBox === embed);

            const nestedFrame = document.createElement('iframe');
            nestedFrame.setAttribute('name', 'subframe');
            wrapper.appendChild(nestedFrame);
            out.push(window.length === 1, window.subframe !== undefined);

            document.title = out.join('|');
            """,
            in: page.console,
            session: session
        )
        #expect(page.title == "true|true|true|true|true|true|true|true|true|true|true|true|true|true|true")
        #expect(page.document.namedAccessRevision > baseRevision)
    }
}

private enum StringOrBool: Decodable, Equatable {
    case string(String)
    case bool(Bool)

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else {
            self = .string(try container.decode(String.self))
        }
    }
}
