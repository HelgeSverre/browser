import DOM
import Foundation
import Layout
import Networking
import Synchronization
import Testing

@testable import Web

@Suite struct NodeInterfaceTests {
    private let url = URL(string: "https://example.org/")!

    @Test func customElementConstructorFailuresAreReportedWithoutRetryingUpgrade() async throws {
        let page = Page(
            html: """
                <x-fail></x-fail><script>
                  let calls = 0;
                  class Failed extends HTMLElement {
                    constructor() { super(); ++calls; throw new Error("failed"); }
                  }
                  customElements.define("x-fail", Failed);
                  const fallback = document.createElement("x-fail");
                  document.body.append(fallback);
                  customElements.upgrade(document);
                  if (calls === 2 && fallback instanceof HTMLUnknownElement &&
                      !document.querySelector("x-fail").matches(":defined") &&
                      !fallback.matches(":defined") &&
                      document.createElement("blink") instanceof HTMLUnknownElement &&
                      document.createElement("unlisted") instanceof HTMLUnknownElement &&
                      Object.getPrototypeOf(document.createElement("x-pending")) === HTMLElement.prototype &&
                      fallback.localName === "x-fail") document.title = "failed once";
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics == [.scriptRuntimeFailure])
        #expect(page.title == "failed once")
    }

    @Test func customRegistrySharesPendingPromisesAndRejectsInvalidNames() async throws {
        let page = Page(
            html: """
                <script>
                  class Field extends HTMLElement {}
                  const pending = customElements.whenDefined("x-field");
                  const same = pending === customElements.whenDefined("x-field");
                  const rejected = customElements.whenDefined("invalid").catch(e =>
                    e instanceof DOMException && e.name === "SyntaxError");
                  customElements.define("x-field", Field);
                  const resolved = customElements.whenDefined("x-field");
                  Promise.all([pending, resolved, rejected]).then(([a, b, valid]) => {
                    if (same && pending !== resolved && a === Field && b === Field && valid)
                      document.title = "resolved";
                  });
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "resolved")
    }

    @Test func definedSelectorsRestyleCustomElementsAfterUpgrade() async throws {
        let page = Page(
            html: """
                <style>
                  body { margin: 0 }
                  #under { position: fixed; left: 0; top: 0; width: 40px; height: 40px }
                  x-panel:not(:defined) { display: none }
                  x-panel:defined {
                    display: block; position: fixed; z-index: 1;
                    left: 0; top: 0; width: 40px; height: 40px
                  }
                </style>
                <button id=under></button><x-panel id=host></x-panel>
                <script>
                  const host = document.getElementById("host");
                  const unresolved = document.createElement("x-pending");
                  const shadowHost = document.createElement("div");
                  const shadow = shadowHost.attachShadow({mode: "open"});
                  const shadowed = document.createElement("x-panel");
                  shadow.append(shadowed);
                  document.body.append(shadowHost);
                  const before = !host.matches(":defined") && !unresolved.matches(":defined") &&
                    !shadowed.matches(":defined") &&
                    document.createElement("div").matches(":defined") &&
                    getComputedStyle(host).display === "none" &&
                    document.elementFromPoint(10, 10)?.id === "under";
                  customElements.define("x-panel", class extends HTMLElement {});
                  const after = host.matches(":defined") &&
                    document.createElement("x-panel").matches(":defined") &&
                    shadowed.matches(":defined") &&
                    getComputedStyle(host).display === "block" &&
                    document.elementFromPoint(10, 10) === host;
                  document.title = before && after ? "defined" : "pending";
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 80, height: 80))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "defined")
    }

    @Test func attributesExposeOrderedLiveNodesWithoutShadowingMapMembers() async throws {
        let page = Page(
            html: """
                <section title=one item=two length=three></section>
                <script>
                  const element = document.querySelector("section"), map = element.attributes;
                  const title = map.title;
                  const initial = map === element.attributes && map instanceof NamedNodeMap &&
                    title instanceof Attr && title instanceof Node && !(title instanceof Element) &&
                    title.ownerElement === element && title.nodeType === 2 &&
                    title === map[0] && map.item(0) === map.getNamedItem("TITLE") &&
                    title === element.getAttributeNode("title") && map.length === 3 &&
                    map.item(1).name === "item" && map.getNamedItem("length").value === "three" &&
                    map[3] === undefined && map.item(3) === null && map.getNamedItem("missing") === null;
                  const iter = map[Symbol.iterator]();
                  const first = iter.next().value;
                  element.removeAttribute("item");
                  element.setAttribute("id", "end");
                  if (initial && first === title && iter.next().value.name === "length" &&
                      iter.next().value === map.id && iter.next().done)
                    document.title = Array.from(map, attr => attr.name + "=" + attr.value).join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "title=one,length=three,id=end")
    }

    @Test(arguments: [
        ("host.contentEditable + host.isContentEditable", "truetrue"),
        ("child.contentEditable + child.isContentEditable", "inherittrue"),
        (
            "(child.contentEditable = 'FALSE', child.getAttribute('contenteditable') + child.isContentEditable)",
            "falsefalse"
        ),
        ("(host.contentEditable = 'inherit', host.hasAttribute('contenteditable'))", "false"),
        ("(() => { try { host.contentEditable = 'maybe' } catch (e) { return e.name } })()", "SyntaxError"),
        ("[child.autocapitalize, field.autocapitalize].join()", ",words"),
        ("(field.autocapitalize = 'off', field.autocapitalize)", "none"),
        ("(child.outerText = 'b\\nc', host.innerHTML + host.childNodes.length)", "ab<br>cd3"),
        (
            "(() => { try { document.createElement('p').outerText = 'a' } catch (e) { return e.name } })()",
            "NoModificationAllowedError"
        ),
        ("[field.list?.id, (field.type = 'checkbox', field.list)].join()", "choices,"),
        ("[choice.type, (choice.multiple = true, choice.type)].join()", "select-one,select-multiple"),
        ("choice.options[0].form === field.form && new Option().form === null", "true"),
        ("(area.value = 'one\\ntwo', area.textLength)", "7"),
        ("[image.fetchPriority, (image.fetchPriority = 'HIGH', image.fetchPriority)].join()", "auto,high"),
        ("[image.x, image.y, new Image().x].join()", "13,23,0"),
        ("[frame.clientLeft, frame.clientTop].join()", "3,3"),
        ("(link.relList.add('noopener'), link.rel + link.relList.supports('noopener'))", "noopenertrue"),
        ("document.createElement('link').relList.supports('stylesheet')", "true"),
        (
            "[document.designMode, (() => { document.designMode = 'invalid'; return document.designMode; })(), (() => { document.designMode = 'ON'; const v = document.designMode; document.designMode = 'Off'; return v + ',' + document.designMode; })()].join()",
            "off,off,on,off"
        ),
        (
            "(() => { const d = document.implementation.createHTMLDocument('t'); const p = d.createElement('p'); p.setAttribute('contenteditable', 'false'); d.designMode = 'on'; return [Object.prototype.hasOwnProperty.call(Document.prototype, 'designMode'), d.designMode, p.isContentEditable].join(); })()",
            "true,on,true"
        ),
        (
            "[document.createElement('iframe').loading, (() => { const f = document.createElement('iframe'); f.loading = 'LAZY'; return f.loading; })(), (() => { const f = document.createElement('iframe'); f.loading = 'invalid'; return f.loading; })()].join()",
            "eager,lazy,eager"
        ),
        (
            "[typeof HTMLInputElement.prototype.showPicker, typeof HTMLSelectElement.prototype.showPicker, Object.prototype.hasOwnProperty.call(HTMLIFrameElement.prototype, 'loading')].join()",
            "function,function,true"
        ),
    ])
    func elementMembersFollowTheirAttributesAndTree(expression: String, expected: String) async throws {
        let page = Page(
            html: """
                <style>
                  body { margin: 0; height: 900px }
                  #frame { position: absolute; left: 10px; top: 20px; border: 3px solid }
                  img { display: block; width: 4px; height: 4px; transform: translateX(50px) }
                </style>
                <div id=host contenteditable>a<b id=child>x</b>d</div>
                <form autocapitalize=words><input id=field list=choices><select id=choice><option>a</select></form>
                <datalist id=choices></datalist><textarea id=area></textarea><a id=link></a>
                <div id=frame><img id=image></div>
                <script>document.title = "value:" + (\(expression));</script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 200, height: 200))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "value:" + expected)
    }

    @Test func lazyIframeDefersUntilScrolledOrEagerAndSrcdocLoadsImmediately() async throws {
        LazyFrameProtocol.reset()
        defer { LazyFrameProtocol.reset() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LazyFrameProtocol.self]
        let session = BrowserSession(configuration: config)
        let page = Page(
            html: """
                <style>
                  body { margin: 0 }
                  iframe { display: block; width: 100px; height: 60px; border: 0 }
                  .spacer { height: 2000px }
                </style>
                <button id="eager">eager</button>
                <button id="scroll">scroll</button>
                <iframe id="inline" loading="lazy" srcdoc="<p>srcdoc</p>"></iframe>
                <iframe id="near" loading="lazy" src="/near.html"></iframe>
                <div class="spacer"></div>
                <iframe id="far-scroll" loading="lazy" src="/far-scroll.html"></iframe>
                <iframe id="far-eager" loading="lazy" src="/far-eager.html"></iframe>
                <script>
                  window.addEventListener("load", () => {
                    document.title = "inline:" + document.getElementById("inline").contentDocument.body.textContent;
                  });
                  document.getElementById("eager").onclick = () => {
                    document.getElementById("far-eager").loading = "eager";
                  };
                  document.getElementById("scroll").onclick = () => {
                    window.scrollTo(0, 2060);
                  };
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(
            session: session,
            viewport: .init(size: CGSize(width: 400, height: 300))
        )
        // Parent load finishes without waiting for deferred lazy iframes; srcdoc & near load.
        let initialDeadline = ContinuousClock.now + .seconds(2)
        while page.title.isEmpty && ContinuousClock.now < initialDeadline {
            if try await page.runDueTask(session: session) == nil {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        #expect(page.title == "inline:srcdoc")
        let initial = LazyFrameProtocol.paths()
        #expect(initial.contains("/near.html"))
        #expect(!initial.contains("/far-scroll.html"))
        #expect(!initial.contains("/far-eager.html"))

        func click(_ id: String) async throws {
            let button = try #require(page.document.descendants.first { $0["id"] == id })
            let target = ObjectIdentifier(button)
            let mouse = MouseEventDetails()
            for phase in [DocumentInput.PointerPhase.down, .up] {
                let input = DocumentInput(
                    documentID: ObjectIdentifier(page.document),
                    action: .pointer(phase, target: target, focus: nil, mouse: mouse)
                )
                _ = try await page.runDueTask(session: session, input: input)
            }
        }

        // Switching loading to eager triggers the load even while offscreen.
        try await click("eager")
        let afterEagerDeadline = ContinuousClock.now + .seconds(2)
        while !LazyFrameProtocol.paths().contains("/far-eager.html")
            && ContinuousClock.now < afterEagerDeadline
        {
            _ = try await page.runDueTask(session: session)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(LazyFrameProtocol.paths().contains("/far-eager.html"))
        #expect(!LazyFrameProtocol.paths().contains("/far-scroll.html"))

        // Scrolling the remaining lazy iframe into view triggers its load.
        try await click("scroll")
        let afterScrollDeadline = ContinuousClock.now + .seconds(2)
        while !LazyFrameProtocol.paths().contains("/far-scroll.html")
            && ContinuousClock.now < afterScrollDeadline
        {
            _ = try await page.runDueTask(session: session)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(LazyFrameProtocol.paths().contains("/far-scroll.html"))
    }

    @Test func showPickerValidatesStateActivationAndOpensSelectPicker() async throws {
        let page = Page(
            html: """
                <button id="input-btn">input</button>
                <button id="select-btn">select</button>
                <input id="text" type="text">
                <input id="ro" type="date" readonly>
                <input id="dis" type="date" disabled>
                <select id="sel"><option>One</option><option>Two</option></select>
                <select id="sel-dis" disabled><option>One</option></select>
                <script>
                  const err = fn => {
                    try { fn(); return "ok"; }
                    catch (e) { return e.name; }
                  };
                  document.title = [
                    err(() => HTMLInputElement.prototype.showPicker.call({})),
                    err(() => HTMLSelectElement.prototype.showPicker.call({})),
                    err(() => document.getElementById("dis").showPicker()),
                    err(() => document.getElementById("ro").showPicker()),
                    err(() => document.getElementById("sel-dis").showPicker()),
                    err(() => document.getElementById("text").showPicker()),
                    err(() => document.getElementById("sel").showPicker())
                  ].join(",");
                  document.getElementById("input-btn").onclick = () => {
                    document.title = "input:" + (document.getElementById("text").showPicker() === undefined);
                  };
                  document.getElementById("select-btn").onclick = () => {
                    document.getElementById("sel").showPicker();
                  };
                </script>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(
            session: session,
            viewport: .init(size: CGSize(width: 300, height: 200))
        )
        #expect(
            page.title
                == "TypeError,TypeError,InvalidStateError,InvalidStateError,InvalidStateError,NotAllowedError,NotAllowedError"
        )
        func click(_ id: String) async throws -> Page.TaskUpdate? {
            let button = try #require(page.document.descendants.first { $0["id"] == id })
            let target = ObjectIdentifier(button)
            let mouse = MouseEventDetails()
            var last: Page.TaskUpdate?
            for phase in [DocumentInput.PointerPhase.down, .up] {
                let input = DocumentInput(
                    documentID: ObjectIdentifier(page.document),
                    action: .pointer(phase, target: target, focus: nil, mouse: mouse)
                )
                last = try await page.runDueTask(session: session, input: input)
            }
            return last
        }
        _ = try await click("input-btn")
        #expect(page.title == "input:true")
        let update = try #require(try await click("select-btn"))
        #expect(update.selectPicker != nil)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func attributeNamespacesSeparateQualifiedLookupFromReflection() async throws {
        let page = Page(
            html: """
                <script>
                  const e = document.createElement("input");
                  e.setAttributeNS("urn:a", "id", "foreign");
                  e.id = "local";
                  e.setAttribute("ID", "first");
                  const copy = e.cloneNode();
                  const first = copy.getAttributeNodeNS("urn:a", "id");
                  const same = copy.isEqualNode(e) && first === copy.attributes[0] &&
                    first !== e.attributes[0] && copy.getAttributeNames().join() === "id,id";
                  copy.removeAttribute("id");
                  document.title = [same, first.value, first.ownerElement === null,
                    e.getAttribute("id"), e.getAttributeNS("", "id"), copy.id,
                    copy.hasAttributeNS("urn:a", "id"), copy.isEqualNode(e)].join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,first,true,first,local,local,false,false")
    }

    @Test func attributeNamespacesKeepPrefixAndReportLocalMutationNames() async throws {
        let page = Page(
            html: """
                <script>
                  const e = document.createElement("b"), ns = "urn:one";
                  const observer = new MutationObserver(() => {}), filtered = new MutationObserver(() => {});
                  observer.observe(e, {attributeOldValue:true});
                  filtered.observe(e, {attributeFilter:["item"]});
                  e.setAttributeNS(ns, "a:item", "one");
                  const a = e.attributes.getNamedItemNS(ns, "item");
                  e.setAttributeNS(ns, "b:item", "two");
                  const record = observer.takeRecords()[1];
                  const same = a === e.getAttributeNode("a:item") && a.value === "two";
                  const replacement = document.createAttributeNS(ns, "c:item");
                  const prior = e.setAttributeNodeNS(replacement);
                  replacement.value = "three";
                  const clone = replacement.cloneNode();
                  e.removeAttributeNS(ns, "item");
                  document.title = [same, record.attributeNamespace, record.attributeName, record.oldValue,
                    prior === a, a.ownerElement === null, clone.prefix, clone.localName, clone.namespaceURI,
                    clone.value, filtered.takeRecords().length, e.hasAttributes()].join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,urn:one,item,one,true,true,c,item,urn:one,three,0,false")
    }

    @Test func attributeNamespacesValidateBeforeMutatingAndPreserveCase() async throws {
        let page = Page(
            html: """
                <script>
                  const e = document.createElementNS("urn:shape", "shape");
                  const errors = [];
                  for (const [ns, name] of [[null,"p:x"],["a","xml:x"],["a","xmlns"],["a","p:"],["a","x y"]]) {
                    try { e.setAttributeNS(ns, name, "bad") } catch (err) { errors.push(err.name) }
                  }
                  e.setAttributeNS("", "Size", "big");
                  try { e.toggleAttribute("bad name", false); } catch (err) { errors.push(err.name); }
                  try { e.toggleAttribute(); } catch (err) { errors.push(err.name); }
                  const added = e.toggleAttribute({ toString() { return "size"; } }, undefined);
                  const removed = !e.toggleAttribute("size");
                  if (added && removed && e.attributes.length === 1 &&
                      e.hasAttribute("Size") && !e.hasAttribute("size") &&
                      e.getAttributeNS(null, "Size") === "big")
                    document.title = errors.join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "NamespaceError,NamespaceError,NamespaceError,InvalidCharacterError,InvalidCharacterError"
                + ",InvalidCharacterError,TypeError"
        )
    }

    @Test func removedAttributeRetainsItsValueAndLosesItsOwner() async throws {
        let page = Page(
            html: """
                <script>
                  const element = document.createElement("i");
                  element.dataset.count = 1;
                  const attr = element.attributes[0];
                  const observer = new MutationObserver(() => {});
                  observer.observe(element, { attributes: true, attributeOldValue: true });
                  attr.value = 2;
                  const record = observer.takeRecords()[0];
                  const changed = record.attributeName === attr.name && record.oldValue === "1" &&
                    element.dataset.count === "2" && attr.nodeValue === "2";
                  element.setAttribute("data-count", "three");
                  delete element.dataset.count;
                  element.setAttribute("data-count", "four");
                  const detached = attr.ownerElement === null && attr.value === "three" &&
                    attr !== element.attributes[0];
                  attr.textContent = "five";
                  if (changed && detached) document.title = element.getAttribute("data-count") + attr.value;
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "fourfive")
    }

    @Test func attributeReplacementPreservesPositionAndRejectsSharedOwnership() async throws {
        let page = Page(
            html: """
                <div a=one b=two></div>
                <script>
                  const element = document.querySelector("div"), map = element.attributes;
                  const replacement = document.createAttribute("A");
                  replacement.value = "new";
                  const old = map.setNamedItem(replacement);
                  const errors = [];
                  try { map.item.call(element, 0); } catch (e) { errors.push(e.name); }
                  try { document.createAttribute("bad name"); } catch (e) { errors.push(e.name); }
                  try { document.body.attributes.setNamedItem(replacement); } catch (e) { errors.push(e.name); }
                  const ok = old.ownerElement === null && old.value === "one" &&
                    map[0] === replacement && map.a.value === "new" && replacement.ownerElement === element;
                  const removed = map.removeNamedItem("A");
                  try { map.removeNamedItem("a"); } catch (e) { errors.push(e.name); }
                  const detached = removed === replacement && !removed.ownerElement && map[0].name === "b";
                  const reattached = element.setAttributeNode(removed) === null &&
                    element.getAttributeNames().join() === "b,a" && element.removeAttributeNode(removed) === removed;
                  if (ok && detached && reattached)
                    document.title = errors.join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "TypeError,InvalidCharacterError,InUseAttributeError,NotFoundError")
    }

    @Test func datasetReflectsAttributeChangesInOrder() async throws {
        let page = Page(
            html: """
                <section data-z-id=3 title=x data-a--b=first data-Ö=last></section>
                <script>
                  const item = document.querySelector("section"), data = item.dataset;
                  const initial = data === item.dataset && data instanceof DOMStringMap &&
                    data.zId === "3" && data["a-B"] === "first" && data["z-id"] === undefined &&
                    Object.keys(data).join() === "zId,a-B,Ö";
                  item.setAttribute("data-z-id", "4");
                  delete data["z-id"];
                  item.removeAttribute("data-Ö");
                  const live = data.zId === "4" && !("Ö" in data);
                  delete data.zId;
                  const removed = !item.hasAttribute("data-z-id");
                  data.zId = { toString() { return "new" } };
                  data.__proto__ = null;
                  if (initial && live && removed && data.__proto__ === "null" &&
                      item.getAttribute("data-z-id") === "new") document.title = Object.keys(data).join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "a-B,zId,__proto__")
    }

    @Test func datasetWritesAndDeletesInvalidateStyleAndQueueAttributeRecords() async throws {
        let page = Page(
            html: """
                <style>p { height: 8px } p[data-size] { height: 24px }</style><p></p>
                <script>
                  const item = document.querySelector("p");
                  const observer = new MutationObserver(() => {});
                  observer.observe(item, { attributes: true, attributeOldValue: true });
                  setTimeout(() => {
                    item.dataset.size = 2;
                    document.title = observer.takeRecords()[0].attributeName;
                    setTimeout(() => {
                      delete item.dataset.size;
                      document.title += observer.takeRecords()[0].oldValue;
                    }, 0);
                  }, 0);
                </script>
                """,
            url: url
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        let item = try #require(page.document.descendants.first { $0.tag == "p" })
        let viewport = CGSize(width: 120, height: 80)
        var layout: LayoutEngine? = page.makeLayout(viewport: viewport)
        #expect(layout?.paint(scroll: 0).frames[ObjectIdentifier(item)]?.height == 8)
        for height: CGFloat in [24, 8] {
            let update = try #require(try await page.runDueTask(session: session))
            #expect(update.applyLayout(to: &layout))
            #expect(layout == nil)
            layout = page.makeLayout(viewport: viewport)
            #expect(layout?.paint(scroll: 0).frames[ObjectIdentifier(item)]?.height == height)
        }
        #expect(page.title == "data-size2")
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: [("p", "data-note"), ("x-panel", "status")])
    func unusedAttributesKeepLayoutAndStayVisibleToScript(tag: String, attribute: String) async throws {
        let page = Page(
            html: """
                <main><\(tag)>sample</\(tag)></main>
                <script>
                  const item = document.querySelector('\(tag)');
                  setTimeout(() => {
                    item.setAttribute('\(attribute)', 'ready');
                    document.title = document.querySelector('[\(attribute)=ready]') === item ? 'found' : 'missing';
                  }, 0);
                </script>
                """,
            url: url
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        let original = page.makeLayout(viewport: CGSize(width: 120, height: 80))
        _ = original.paint(scroll: 0)
        var layout: LayoutEngine? = original
        let update = try #require(try await page.runDueTask(session: session))
        #expect(!update.applyLayout(to: &layout))
        #expect(layout === original)
        #expect(page.title == "found")
    }

    @Test func focusStillRepaintsWhenASecondMutationLeavesStylesUnchanged() async throws {
        let page = Page(
            html: """
                <input><x-panel></x-panel>
                <script>
                  setTimeout(() => {
                    document.querySelector('input').focus({preventScroll: true});
                    document.querySelector('x-panel').setAttribute('status', 'ok');
                  }, 0);
                </script>
                """,
            url: url
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        var layout: LayoutEngine? = page.makeLayout(viewport: CGSize(width: 240, height: 80))
        _ = layout?.paint(scroll: 0)
        let update = try #require(try await page.runDueTask(session: session))
        #expect(update.applyLayout(to: &layout))
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func tablePresentationHintsAndAttributeSelectors(native: Bool, styled: Bool) async throws {
        let (table, row, cell) = native ? ("table", "tr", "td") : ("x-grid", "section", "x-cell")
        let rules =
            styled
            ? """
            [cellspacing="6"] { border-spacing: 4px }
            [valign="bottom"] { vertical-align: middle }
            """ : ""
        let page = Page(
            html: """
                <style>
                  body { margin: 0 }
                  x-grid { display: table }
                  section { display: table-row }
                  x-cell, td { display: table-cell; padding: 0 }
                  div { height: 8px }
                  .tall { height: 20px }
                  \(rules)
                </style>
                <\(table) cellspacing="6">
                  <\(row)><\(cell) class="tall"></\(cell)></\(row)>
                  <\(row)><\(cell) valign="bottom"><div></div></\(cell)><\(cell) class="tall"></\(cell)></\(row)>
                </\(table)>
                <script>
                  setTimeout(() => {
                    document.querySelector('[cellspacing]').setAttribute('cellspacing', '0');
                    setTimeout(() => document.querySelector('[valign]').setAttribute('valign', 'top'), 0);
                  }, 0);
                </script>
                """,
            url: url
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        let content = try #require(page.document.descendants.first { $0.tag == "div" })
        let viewport = CGSize(width: 120, height: 80)
        var layout: LayoutEngine? = page.makeLayout(viewport: viewport)
        // The second row follows two gutters. Its 8px child has 12px of free space.
        let spacing: CGFloat = styled ? 4 : (native ? 6 : 0)
        let offset: CGFloat = styled ? 6 : (native ? 12 : 0)
        let id = ObjectIdentifier(content)
        #expect(layout?.paint(scroll: 0).frames[id]?.minY == 20 + 2 * spacing + offset)
        for top in [20 + offset, 20] {
            let update = try #require(try await page.runDueTask(session: session))
            #expect(update.applyLayout(to: &layout) == (native || styled))
            if layout == nil { layout = page.makeLayout(viewport: viewport) }
            #expect(layout?.paint(scroll: 0).frames[id]?.minY == top)
        }
        #expect(page.diagnostics.isEmpty)
    }

    @Test func datasetValidatesNamesAndReflectsOnlyStringProperties() async throws {
        let page = Page(
            html: """
                <script>
                  const item = document.createElement("i"), data = item.dataset;
                  const errors = [];
                  for (const name of ["not-valid", "has space"]) {
                    try { data[name] = 1; } catch (error) { errors.push(error.name); }
                  }
                  const key = Symbol();
                  data[key] = 42;
                  Object.defineProperty(data, "itemCount", { value: 3 });
                  const desc = Object.getOwnPropertyDescriptor(data, "itemCount");
                  try { Object.freeze(data); } catch (error) { errors.push(error.name); }
                  if (desc.enumerable && desc.writable && desc.configurable &&
                      data[key] === 42 && item.getAttribute("data-item-count") === "3" &&
                      Object.keys(data).join() === "itemCount") document.title = errors.join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "SyntaxError,InvalidCharacterError,TypeError")
    }

    @Test func nodeInterfacesFollowTheTreeAndNamespace() async throws {
        let page = Page(
            html: """
                <section>one<!--two--></section><svg></svg>
                <script>
                  const parent = document.querySelector("section");
                  const text = parent.firstChild, comment = parent.lastChild;
                  const graphic = document.querySelector("svg");
                  if (document instanceof Document && document instanceof Node &&
                      document instanceof EventTarget && !(document instanceof Element) &&
                      parent instanceof HTMLElement && parent instanceof Element && parent instanceof Node &&
                      parent.localName === "section" && parent.tagName === "SECTION" &&
                      parent.tagName === parent.nodeName && text.tagName === undefined &&
                      graphic.tagName === "svg" && graphic.tagName === graphic.nodeName &&
                      text instanceof Text && comment instanceof Comment &&
                      text instanceof CharacterData && comment instanceof CharacterData &&
                      text instanceof Node && !(text instanceof Element) && !(comment instanceof Element) &&
                      graphic instanceof Element && !(graphic instanceof HTMLElement) &&
                      Object.getPrototypeOf(HTMLElement) === Element &&
                      Object.getPrototypeOf(Element.prototype) === Node.prototype &&
                      Object.prototype.toString.call(comment) === "[object Comment]") {
                    try { new Element(); } catch (error) { document.title = error.name; }
                  }
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "TypeError")
    }

    @Test func htmlElementsShareTheirDeclaredInterfaceAndInheritItsParents() async throws {
        let page = Page(
            html: """
                <h2></h2><video></video><svg><title></title></svg>
                <script>
                  const Frame = HTMLIFrameElement;
                  window.HTMLIFrameElement = null;
                  const video = document.querySelector("video");
                  if (document.createElement("iframe") instanceof Frame &&
                      document.querySelector("h2") instanceof HTMLHeadingElement &&
                      document.createElement("h6") instanceof HTMLHeadingElement &&
                      video instanceof HTMLVideoElement && video instanceof HTMLMediaElement &&
                      video instanceof HTMLElement && document.createElement("audio") instanceof HTMLMediaElement &&
                      Object.getPrototypeOf(HTMLAudioElement) === HTMLMediaElement &&
                      document.querySelector("svg title") instanceof SVGElement) {
                    try { new Frame(); } catch (error) { document.title = error.name; }
                  }
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "TypeError")
    }

    @Test func reflectedPropertiesPreserveRawAttributesAndApplyTypedDefaults() async throws {
        let page = Page(
            html: """
                <script>
                  const heading = document.createElement("h3");
                  const cell = document.createElement("th");
                  heading.dir = "RtL";
                  cell.dir = "other";
                  cell.inert = "false";
                  heading.accessKey = { toString() { return "x"; } };
                  heading.tabIndex = -2147483648;
                  cell.colSpan = 2000;
                  cell.setAttribute("rowspan", "  +7more");
                  cell.bgColor = null;
                  const result = [heading.dir, heading.getAttribute("dir"), cell.dir, cell.hasAttribute("inert"),
                    heading.getAttribute("accesskey"), heading.tabIndex, cell.colSpan, cell.getAttribute("colspan"),
                    cell.rowSpan, cell.getAttribute("bgcolor") === "", heading.colSpan === undefined];
                  cell.inert = false;
                  result.push(cell.hasAttribute("inert"));
                  const source = document.createElement("source");
                  result.push(source.height);
                  source.setAttribute("width", "  +17px");
                  source.height = 25;
                  result.push(source.width, source.getAttribute("height"));
                  source.width = -1;
                  result.push(source.width, source.getAttribute("width"));
                  document.title = result.join("|");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "rtl|RtL||true|x|-2147483648|1000|2000|7|true|true|false|0|17|25|0|0")
    }

    @Test func numericReflectionUsesLiveBoundsAndIgnoresNonpositiveProgressMaxima() async throws {
        let page = Page(
            html: """
                <script>
                  const meter = document.createElement("meter"), progress = document.createElement("progress");
                  meter.min = 2;
                  meter.setAttribute("max", "  1.2e1units");
                  meter.low = 8;
                  meter.high = 4;
                  meter.value = 15;
                  progress.max = 2.5;
                  progress.max = 0;
                  const initial = [meter.value, meter.high, meter.optimum, progress.max];
                  meter.max = 20;
                  document.title = initial.concat(meter.value, meter.getAttribute("value"), meter.optimum).join("|");
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "12|8|7|2.5|15|15|11")
    }

    @Test func frameAllowReflectsTheContainerPolicyAsADOMString() async throws {
        let page = Page(
            html: """
                <script>
                  const frame = document.createElement("iframe");
                  const initial = frame.allow;
                  frame.setAttribute("allow", "ch-dpr 'none'");
                  frame.allow += "; ch-ua-arch";
                  const updated = frame.getAttribute("allow");
                  frame.removeAttribute("allow");
                  const cleared = frame.allow;
                  frame.allow = {toString() { return "ch-ua-model *" }};
                  if (initial === "" && updated === "ch-dpr 'none'; ch-ua-arch" &&
                      cleared === "" && frame.getAttribute("allow") === "ch-ua-model *" &&
                      !frame.hasOwnProperty("allow") && document.createElement("div").allow === undefined) {
                    document.title = "reflected";
                  }
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "reflected")
    }

    @Test func interfaceMembersLiveOnPrototypesAndRejectOtherReceivers() async throws {
        let page = Page(
            html: """
                <style>@media all { p { color: red } } @keyframes k { from { top: 0 } }
                @font-face { font-family: f; src: local(f) }
                @layer a; @layer a { } @supports (top: 0) { } @page { margin: 0 }
                @property --p { syntax: "*"; inherits: false }</style>
                <iframe></iframe><p class="a b"></p><script>
                  const sheet = document.styleSheets[0];
                  const media = sheet.cssRules[0];
                  const worker = new Worker(URL.createObjectURL(new Blob([""])));
                  const observer = new MutationObserver(() => {});
                  const p = document.querySelector("p");
                  observer.observe(p, { attributes: true });
                  p.title = "changed";
                  customElements.define("x-sample", class extends HTMLElement {});
                  const internals = document.createElement("x-sample").attachInternals();
                  const svg = name => document.createElementNS("http://www.w3.org/2000/svg", name);
                  const [root, group] = [svg("svg"), svg("g")];
                  const audio = new OfflineAudioContext(1, 128, 48000);
                  const samples = {
                    setFormValue: internals, clear: internals.states, attachInternals: document.body,
                    popoverTargetAction: document.createElement("input"),
                    commandForElement: document.createElement("button"),
                    readyState: document, parsed: document.implementation.createHTMLDocument(""),
                    srcdoc: document.querySelector("iframe"), sheet: document.querySelector("style"),
                    insertRule: sheet, constructed: new CSSStyleSheet(), length: sheet.cssRules,
                    cssText: media, selectorText: media.cssRules[0], keyText: sheet.cssRules[1].cssRules[0],
                    name: sheet.cssRules[1], style: sheet.cssRules[2], item: document.styleSheets,
                    getPropertyValue: getComputedStyle(p), matches: matchMedia("all"),
                    oldValue: observer.takeRecords()[0], terminate: worker, toggle: p.classList,
                    currentNode: document.createTreeWalker(p), referenceNode: document.createNodeIterator(p),
                    onloading: document.fonts, mapping: navigator.getGamepads()[0],
                    pressed: navigator.getGamepads()[0].buttons[0],
                    gamepad: new GamepadEvent("a", { gamepad: navigator.getGamepads()[0] }),
                    newState: new ToggleEvent("toggle"), command: new CommandEvent("command"),
                    toBlob: document.createElement("canvas"),
                    transferFromImageBitmap: document.createElement("canvas").getContext("bitmaprenderer"),
                    shadowBlur: document.createElement("canvas").getContext("2d"),
                    letterSpacing: new OffscreenCanvas(1, 1).getContext("2d"),
                    ownerSVGElement: svg("desc"), getCTM: group, getTotalLength: svg("path"),
                    getComputedTextLength: svg("text"), createSVGPoint: root, viewBox: root,
                    setOrientToAuto: svg("marker"), gradientUnits: svg("linearGradient"), points: svg("polygon"),
                    getItem: group.transform.baseVal, consolidate: svg("g").transform.baseVal,
                    baseVal: root.width, animVal: group.className, unitType: root.createSVGLength(),
                    value: root.createSVGNumber(), valueAsString: root.createSVGAngle(),
                    setRotate: root.createSVGTransform(), align: root.preserveAspectRatio.baseVal,
                    numberOfItems: svg("polygon").points,
                    reduction: audio.createDynamicsCompressor(), detune: audio.createBiquadFilter(),
                    getFrequencyResponse: audio.createIIRFilter([1], [1]), fftSize: audio.createAnalyser(),
                    curve: audio.createWaveShaper(), delayTime: audio.createDelay(),
                    pan: audio.createStereoPanner(), panningModel: audio.createPanner(),
                    normalize: audio.createConvolver(), forwardX: audio.listener,
                    setPositionState: navigator.mediaSession, artwork: new MediaMetadata(),
                    disabled: document.querySelector("style"),
                    sizeAdjust: sheet.cssRules[2].style, nameList: sheet.cssRules[3], ascentOverride:
                    new FontFace("f", "local(f)"), conditionText: sheet.cssRules[5], inherits: sheet.cssRules[7],
                    getAll: p.computedStyleMap(), append: p.attributeStyleMap, unit: CSS.px(1),
                    values: new CSSMathSum(1), lower: new CSSMathClamp(1, 2, 3), operator: new CSSMathNegate(1),
                    toSum: new CSSMathInvert(1), toString: new CSSKeywordValue("auto"),
                    fallback: new CSSVariableReferenceValue("--a"), toMatrix: new CSSScale(1, 1),
                    is2D: new CSSTransformValue([new CSSScale(1, 1)]), angle: new CSSRotate(CSS.deg(1)),
                    matrix: new CSSMatrixComponent(new DOMMatrix()), ax: new CSSSkewX(CSS.deg(1)),
                    paused: document.createElement("audio"),
                    srcObject: document.createElement("video"), start: document.createElement("video").buffered,
                    onsourceopen: new MediaSource(), onaddsourcebuffer: new MediaSource().sourceBuffers,
                    loaded: new ProgressEvent("x"), state: new PopStateEvent("x"), type: new Event("x"),
                    persisted: new PageTransitionEvent("x"), violatedDirective: new SecurityPolicyViolationEvent("x"),
                    returnValue: document.createEvent("BeforeUnloadEvent"), visible: locationbar,
                    AddSearchProvider: external, currentTime: document.timeline, onpagehide: document.body,
                  };
                  const failures = [];
                  for (const [member, object] of Object.entries(samples)) {
                    const own = Object.getOwnPropertyNames(object).filter(name => !/^\\d+$/.test(name));
                    const unforgeable =
                      object instanceof Document ? "location" : object instanceof Event ? "isTrusted" : "";
                    if (own.join() !== unforgeable)
                      failures.push(member + " owns " + own.slice(0, 5));
                    let holder = object;
                    while (holder && !Object.hasOwn(holder, member)) holder = Object.getPrototypeOf(holder);
                    if (!holder) {
                      if (member !== "parsed" && member !== "constructed") failures.push(member + " is missing");
                      continue;
                    }
                    const { get, value } = Object.getOwnPropertyDescriptor(holder, member);
                    try { (get ?? value).call({}); failures.push(member + " accepts any receiver"); }
                    catch (error) { if (!(error instanceof TypeError)) failures.push(member + " " + error); }
                  }
                  worker.terminate();
                  document.title = failures.join("; ") || "clean";
                </script>
                """,
            url: url
        )
        page.gamepads = GamepadDevices()
        page.gamepads.update(
            GamepadReading(
                device: 1,
                name: "Pad",
                isStandard: false,
                buttons: [.init(isPressed: true)],
                axes: []
            )
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "clean")
    }

    /// Web IDL §3.7 names operations after their identifier, and accessors with a prefix.
    @Test func builtInFunctionsReportTheirNames() async throws {
        let page = Page(
            html: """
                <script>
                  // Aliases that ECMAScript defines as the same function object.
                  const aliases = new Set(["trimLeft", "trimRight", "toGMTString", "keys"]);
                  const seen = new Set([Function.prototype]);
                  const failures = [];
                  function visit(object, label) {
                    if (!object || seen.has(object)) return;
                    seen.add(object);
                    for (const [key, { value, get, set }] of
                         Object.entries(Object.getOwnPropertyDescriptors(object))) {
                      const isInterface = /^[A-Z]|^(constructor|prototype)$|^webkit[A-Z]/.test(key);
                      if (typeof value === "function" && !isInterface && !aliases.has(key) && value.name !== key)
                        failures.push(label + key);
                      if (get && get.name !== "get " + key) failures.push(label + "get " + key);
                      if (set && set.name !== "set " + key) failures.push(label + "set " + key);
                    }
                  }
                  const interfaces = Object.getOwnPropertyNames(window).filter(name => /^[A-Z]/.test(name));
                  visit(document, "document.");
                  for (const name of interfaces) {
                    visit(window[name], name + ".");
                    visit(window[name]?.prototype, name + "#");
                  }
                  visit(window, "window.");
                  let constructed = true;
                  try { new setTimeout(() => {}); } catch (error) { constructed = !(error instanceof TypeError); }
                  document.title = failures.slice(0, 9).join() + "|" + constructed + "|" +
                    [setTimeout.length, matchMedia.length, String(setTimeout)];
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "|false|1,1,function setTimeout() { [native code] }")
    }

    @Test func movedMembersKeepTheirBehavior() async throws {
        let page = Page(
            html: """
                <style>p { color: red }</style><p style="width: 10px"></p><iframe></iframe><script>
                  const results = [];
                  const check = (name, value) => { if (!value) results.push(name) };
                  const errorName = action => { try { action() } catch (error) { return error.name } };
                  const computed = getComputedStyle(document.querySelector("p"));
                  check("computed", computed instanceof CSSStyleDeclaration && computed.width === "10px" &&
                    computed.cssText === "" && computed.getPropertyPriority("width") === "" &&
                    computed[0] === computed.item(0) && computed[computed.length] === undefined);
                  for (const write of [() => computed.width = "1px", () => computed.cssText = "",
                                       () => computed.setProperty("width", "1px"),
                                       () => computed.removeProperty("width")])
                    check("read-only", errorName(write) === "NoModificationAllowedError");
                  const frame = document.querySelector("iframe");
                  const sandbox = frame.sandbox;
                  frame.sandbox = "allow-forms allow-scripts";
                  sandbox.remove("allow-forms");
                  check("sandbox", frame.sandbox === sandbox && sandbox.supports("allow-scripts") &&
                    !sandbox.supports("allow-everything") && frame.getAttribute("sandbox") === "allow-scripts");
                  const tokens = document.querySelector("p").classList;
                  check("tokens", tokens instanceof DOMTokenList && errorName(() => tokens.supports("a")) === "TypeError");
                  const sheet = document.styleSheets[0];
                  const rule = sheet.cssRules[0];
                  const { style } = rule;
                  sheet.deleteRule(0);
                  rule.style = "color: blue";
                  check("removed rule", rule.style === style && style.color === "blue" &&
                    rule.parentStyleSheet === null && sheet.cssRules.length === 0);
                  const other = document.implementation.createHTMLDocument("");
                  other.cookie = "a=b";
                  check("windowless document", other.cookie === "" && other.defaultView === null &&
                    other.activeElement === null && other.readyState === "complete" &&
                    other.URL === "about:blank" && other.currentScript === null);
                  check("document", document.defaultView === window && document.URL === location.href &&
                    document.currentScript !== null && document.activeElement === document.body);
                  document.title = results.join() || "kept";
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "kept")
    }

    @Test func sharedMethodsUseTheActualReceiverAndStayInTheirRealm() async throws {
        let page = Page(
            html: """
                <script>
                  const first = document.body;
                  const proto = window.Element.prototype;
                  const set = first.setAttribute;
                  proto.describe = function () { return this.localName };
                  proto.setAttribute = function (name, value) { set.call(this, name, this.describe() + value); };
                  window.Element = null;
                  const other = document.createElement("aside");
                  const item = document.createElement("b");
                  other.appendChild(item);
                  const matches = first.getElementsByTagName.call(other, "b");
                  const tokens = item.classList;
                  item.className = "tagged";
                  const id = Object.getOwnPropertyDescriptor(proto, "id");
                  if (id) id.set.call(item, "leaf");
                  if (other.setAttribute === proto.setAttribute && !first.hasOwnProperty("getAttribute") &&
                      item.id === "leaf" && other.focus === HTMLElement.prototype.focus &&
                      !other.hasOwnProperty("tabIndex") && other.blur === first.blur &&
                      proto.propertyIsEnumerable("getAttribute") && first.getAttribute === other.getAttribute &&
                      first.getElementsByTagName === proto.getElementsByTagName && matches[0] === item &&
                      first.removeChild === Node.prototype.removeChild && first.removeChild.call(other, item) === item &&
                      !matches.length && item.classList === tokens && tokens.contains("tagged") &&
                      set.length === 2) {
                    first.setAttribute.call(other, "title", "!");
                    set.call(first, "TITLE", { toString() { return "body" } });
                    document.title = other.getAttribute("title") + first.getAttribute("title");
                  }
                </script>
                """,
            url: url
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "aside!body")

        let fresh = Page(
            html: "<script>document.title = typeof document.body.describe + ':' + typeof Element</script>",
            url: url
        )
        try await fresh.prepare(session: session)
        #expect(fresh.diagnostics.isEmpty)
        #expect(fresh.title == "undefined:function")
    }

    @Test func rootAndSelectorMethodsTrackMoves() async throws {
        let page = Page(
            html: """
                <script>
                  const parent = document.createElement("article");
                  const child = document.createElement("span");
                  const getRoot = Node.prototype.getRootNode;
                  const detached = child.getRootNode() === child;
                  parent.appendChild(child);
                  const nested = getRoot.call(child) === parent && Element.prototype.matches.call(child, "span") &&
                    Element.prototype.closest.call(child, "article") === parent;
                  document.body.appendChild(parent);
                  if (detached && nested && child.getRootNode({ composed: true }) === document &&
                      getRoot.call(document) === document) document.title = "ok";
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func elementOperationsRejectNonElementsAndPrototypeImpostors() async throws {
        let page = Page(
            html: """
                <script>
                  const proto = Element.prototype;
                  const fake = Object.create(proto);
                  const getter = Object.getOwnPropertyDescriptor(proto, "localName").get;
                  const checks = [
                    () => Node.prototype.getRootNode.call(fake),
                    () => proto.getAttribute.call(fake, "title"),
                    () => proto.hasAttribute.call(document, "id"),
                    () => proto.setAttribute.call(document.createTextNode(""), "id", "x"),
                    () => proto.removeAttribute.call(null, "title"),
                    () => getter.call(fake),
                    () => Object.getOwnPropertyDescriptor(proto, "tagName").get.call(fake),
                    () => Object.getOwnPropertyDescriptor(SVGAElement.prototype, "href").get.call(document.body),
                    () => Object.create(SVGAnimatedString.prototype).baseVal,
                    () => new SVGAnimatedString()
                  ];
                  document.title = checks.every(check => {
                    try { check(); } catch (error) { return error instanceof TypeError; }
                  }) ? "ok" : "missed";
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func svgAnimatedStringsReflectAttributesAndInvalidateLayout() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <svg viewbox="0 0 8 6" preserveaspectratio="none"><a class="one" xlink:href="old"></a></svg><script>
                  const link = document.querySelector("a"), html = document.createElement("a");
                  const svg = document.querySelector("svg");
                  const adjusted = svg.getAttribute("viewBox") === "0 0 8 6" &&
                    svg.getAttribute("preserveAspectRatio") === "none" && !svg.hasAttribute("viewbox") &&
                    document.querySelector("svg[viewBox]") === svg && !document.querySelector("svg[viewbox]");
                  svg.setAttribute("viewBox", "0 0 4 4");
                  const other = document.createElementNS(link.namespaceURI, "a");
                  const name = link.className, href = link.href;
                  const initial = name instanceof SVGAnimatedString && href instanceof SVGAnimatedString &&
                    link instanceof SVGAElement && link instanceof SVGGraphicsElement &&
                    other instanceof SVGElement && other.href !== href && other.href.baseVal === "" &&
                    !(html instanceof SVGAElement) && typeof html.href === "string" &&
                    typeof html.className === "string" && name.baseVal === "one" && href.animVal === "old";
                  href.baseVal = "next";
                  link.setAttribute("href", "");
                  const empty = href.animVal === "";
                  link.removeAttribute("href");
                  name.animVal = "ignored";
                  other.href.baseVal = "relative";
                  if (initial && adjusted && svg.attributes.length === 2 && empty &&
                      href === link.href && href.baseVal === "next" &&
                      link.getAttributeNS("http://www.w3.org/1999/xlink", "href") === "next" &&
                      !link.hasAttribute("href") && name.animVal === "one" &&
                      other.getAttribute("href") === "relative") document.title = "live";
                  link.classList.add("two");
                  setTimeout(() => {
                    const previous = name.animVal;
                    name.baseVal = {toString() { return "three" }};
                    if (link.className === name && link.getAttribute("class") === "three" &&
                        link.classList.contains("three") && name.animVal === "three")
                      document.title += "/" + previous + "/" + name.animVal;
                  }, 0);
                </script>
                """,
            url: url
        )
        try await page.prepare(session: session)
        #expect(page.title == "live")
        #expect(try await page.runDueTask(session: session)?.needsLayout == true)
        #expect(page.title == "live/one two/three")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func metaStringsReflectLiveAttributesAndQueueMutations() async throws {
        let page = Page(
            html: """
                <meta name="sample" content="first"><script>
                  const item = document.querySelector("meta");
                  const other = document.createElement("META");
                  const initial = item.name === "sample" && item.content === "first" && other.content === "";
                  item.setAttribute("content", "next");
                  const changed = item.content === "next";
                  item.removeAttribute("content");
                  const observer = new MutationObserver(() => {});
                  observer.observe(other, {attributes: true});
                  other.httpEquiv = "sample";
                  other.content = {toString() { return "converted" }};
                  other.media = null;
                  if (initial && changed && item.content === "" && other.getAttribute("http-equiv") === "sample" &&
                      other.getAttribute("content") === "converted" && other.getAttribute("media") === "null")
                    document.title = observer.takeRecords().map(r => r.attributeName).join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "http-equiv,content,media")
    }

    @Test func metaAccessorsRequireGenuineMetaElements() async throws {
        let page = Page(
            html: """
                <script>
                  const proto = HTMLMetaElement.prototype;
                  const descriptor = Object.getOwnPropertyDescriptor(proto, "content");
                  const meta = document.createElement("meta"), other = document.createElement("p");
                  const checks = [
                    () => descriptor.get.call(Object.create(proto)),
                    () => descriptor.set.call(other, "value"),
                    () => { meta.content = Symbol(); }
                  ];
                  if (meta instanceof HTMLMetaElement && Object.getPrototypeOf(proto) === HTMLElement.prototype &&
                      !("content" in other) && checks.every(check => {
                        try { check() } catch (error) { return error instanceof TypeError; }
                      }) && !meta.hasAttribute("content")) document.title = Object.prototype.toString.call(meta);
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "[object HTMLMetaElement]")
    }

    @Test func domImplementationHasFeatureAlwaysReturnsTrueAndChecksReceiver() async throws {
        let page = Page(
            html: """
                <script>
                  const impl = document.implementation;
                  const method = DOMImplementation.prototype.hasFeature;
                  const xmlImpl = impl.createDocument(null, "root").implementation;
                  const htmlImpl = impl.createHTMLDocument("t").implementation;
                  const invalid = [Object.create(DOMImplementation.prototype), {}, null].every(target => {
                    try { method.call(target); return false; } catch (error) { return error instanceof TypeError; }
                  });
                  if (method === impl.hasFeature && method.length === 0 &&
                      impl.hasFeature() === true &&
                      impl.hasFeature("HTML", "2.0") === true &&
                      impl.hasFeature("Nonexistent", "99") === true &&
                      xmlImpl.hasFeature("SVG", "1.1") === true &&
                      htmlImpl.hasFeature() === true &&
                      invalid) {
                    document.title = "ok";
                  }
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func documentReferrerDefaultsToEmptyStringAndTracksNavigationReferrer() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReferrerEchoProtocol.self]
        let session = BrowserSession(configuration: config)
        let parentURL = URL(string: "https://origin.example.test/start?item=1#section")!
        let html = """
            <iframe id="same" src="https://origin.example.test/child"></iframe>
            <iframe id="none" referrerpolicy="no-referrer" src="https://origin.example.test/child"></iframe>
            <iframe id="narrow" src="https://origin.example.test/redirect"></iframe>
            <script>
              const descriptor = Object.getOwnPropertyDescriptor(Document.prototype, "referrer");
              const bad = [Object.create(Document.prototype), {}, null].every(target => {
                try { descriptor.get.call(target); return false; } catch (error) { return error instanceof TypeError; }
              });
              const detached = [
                document.implementation.createHTMLDocument("d").referrer,
                document.implementation.createDocument(null, "root").referrer,
                new DOMParser().parseFromString("<p></p>", "text/html").referrer,
                Document.parseHTMLUnsafe("<p></p>").referrer
              ];
              addEventListener("load", () => {
                const sameDoc = document.getElementById("same").contentDocument;
                const noneDoc = document.getElementById("none").contentDocument;
                const narrowDoc = document.getElementById("narrow").contentDocument;
                const sameSent = sameDoc.body.dataset.sent;
                const noneSent = noneDoc.body.dataset.sent;
                const narrowSent = narrowDoc.body.dataset.sent;
                document.title = [
                  typeof descriptor.get === "function" && descriptor.set === undefined,
                  bad,
                  document.referrer === "",
                  detached.every(value => value === ""),
                  sameDoc.referrer === "https://origin.example.test/start?item=1" &&
                    sameDoc.referrer === sameSent &&
                    sameDoc.body.dataset.own === sameSent,
                  noneDoc.referrer === "" && noneSent === "" && noneDoc.body.dataset.own === "",
                  narrowDoc.referrer === "" && narrowSent === "" && narrowDoc.body.dataset.own === ""
                ].join(",");
              });
            </script>
            """
        let page = Page(html: html, url: parentURL)
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,true,true,true,true,true,true")
    }

    @Test func documentCollectionsTrackLinksImagesAndAnchorsInTreeOrder() async throws {
        let page = Page(
            html: """
                <a name="top">anchor</a><a href="one">one</a><img alt="first">
                <map><area href="two" alt=""><area alt=""></map><svg><a href="three"></a></svg>
                <script>
                  const links = document.links, images = document.images;
                  const before = [links.length, links[1].localName, images.length, document.anchors.length];
                  const added = document.body.appendChild(document.createElement("a"));
                  added.href = "four";
                  const image = document.body.insertBefore(new Image(), document.body.firstChild);
                  const after = [links.length, links[2] === added, images.length, images[0] === image];
                  document.title = [links === document.links, ...before, ...after].join();
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,2,area,1,1,3,true,2,true")
    }

    @Test func svgLengthsAndTextReflectDOMChanges() async throws {
        let page = Page(
            html: """
                <svg><rect width="14" height="6px"/><text>a<tspan>bc</tspan></text></svg>
                <script>
                  const r = document.querySelector("rect"), t = document.querySelector("text");
                  const w = r.width, base = w.baseVal;
                  const values = [r instanceof SVGRectElement, w instanceof SVGAnimatedLength,
                    base instanceof SVGLength, base.value, r.height.baseVal.value, t.getNumberOfChars()];
                  r.setAttribute("width", "18");
                  values.push(w === r.width, base === w.baseVal, base.value, w.animVal.value);
                  base.value = 9;
                  t.textContent = "  a  b ";
                  document.title = [...values, r.getAttribute("width"), t.getNumberOfChars()].join();
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true,true,true,14,6,3,true,true,18,18,9,3")
    }

    @Test func svgBoundingBoxesCoverRenderedFillGeometryInUserSpace() async throws {
        let page = Page(
            html: """
                <svg width="100" height="100" viewBox="0 0 50 50">
                  <g transform="scale(3)">
                    <rect x="2" y="3" width="10" height="4" stroke="navy" stroke-width="8"/>
                    <circle cx="5" cy="5" r="2" transform="translate(20 10)"/>
                    <path display="none" d="M0 0L900 900"/>
                  </g>
                  <line x1="1" y1="2" x2="4" y2="6"/>
                  <text x="30" y="20" font-size="10">ab</text>
                  <text x="30" y="20" font-size="20" text-anchor="end">ab</text>
                </svg>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        _ = page.layout(viewport: CGSize(width: 200, height: 200))
        _ = try await page.evaluateConsole(
            """
            const find = s => document.querySelector(s);
            const list = ({x, y, width, height}) => [x, y, width, height].join();
            const [start, end] = [...document.querySelectorAll("text")].map(t => t.getBBox());
            const near = (a, b) => Math.abs(a - b) < 0.01;
            const detached = find("line").cloneNode();
            document.title = [
              list(find("g").getBBox()), list(find("line").getBBox()), list(detached.getBBox()),
              find("line").getBBox() instanceof DOMRect,
              start.x === 30 && start.y < 20 && start.y + start.height > 20 && start.width > 0,
              near(end.x + end.width, 30), near(end.width, 2 * start.width)
            ].join("|");
            """,
            in: page.console,
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "2,3,25,14|1,2,3,4|0,0,0,0|true|true|true|true")
    }

    @Test func objectDataResolvesAndSVGDocumentRequiresAnSVGRoot() async throws {
        let page = Page(
            html: """
                <base href="https://example.org/dir/"><iframe srcdoc="<p>html</p>"></iframe><script>
                  const object = document.createElement("object");
                  object.setAttribute("data", "item.svg");
                  const relative = document.createElement("object");
                  relative.data = "./item.svg";
                  const frame = document.querySelector("iframe");
                  frame.onload = () => {
                    const before = frame.getSVGDocument();
                    const doc = frame.contentDocument;
                    doc.replaceChild(doc.createElementNS("http://www.w3.org/2000/svg", "svg"), doc.documentElement);
                    document.title = [object.data, object.data === relative.data, object.getSVGDocument(),
                      before, frame.getSVGDocument() === doc].join();
                  };
                </script>
                """,
            url: url
        )
        let session = BrowserSession()
        defer { page.close() }
        try await page.prepare(session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "https://example.org/dir/item.svg,true,,,true")
    }

    @Test func customElementFastPathsPreserveUpgradeInsertionAndAttributeCallbacks() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <body>
                  <x-alpha id="initial" data-k="1"></x-alpha>
                  <div id="host"></div>
                </body>
                <script>
                  const log = [];
                  class Alpha extends HTMLElement {
                    static get observedAttributes() { return ['data-k']; }
                    constructor() { super(); log.push('ctor:' + this.tagName.toLowerCase()); }
                    connectedCallback() { log.push('conn:' + (this.id || 'anon')); }
                    disconnectedCallback() { log.push('disc:' + (this.id || 'anon')); }
                    attributeChangedCallback(name, oldVal, newVal) {
                      log.push('attr:' + name + ':' + oldVal + '->' + newVal);
                    }
                  }
                  class Beta extends HTMLElement {
                    connectedCallback() { log.push('beta-conn'); }
                  }

                  const host = document.getElementById('host');
                  const sr = host.attachShadow({ mode: 'open' });
                  sr.innerHTML = '<x-alpha id="in-shadow"></x-alpha>';

                  customElements.define('x-alpha', Alpha);
                  customElements.define('x-beta', Beta);

                  // Ordinary createElement + single-detached appendChild of text & plain elements
                  const plain = document.createElement('span');
                  plain.setAttribute('data-k', 'ignored');
                  plain.appendChild(document.createTextNode('hi'));
                  document.body.appendChild(plain);

                  // Single-detached appendChild of a leaf custom element
                  const leaf = document.createElement('x-alpha');
                  leaf.id = 'leaf';
                  leaf.setAttribute('data-k', '2');
                  document.body.appendChild(leaf);

                  // Single-detached appendChild of a wrapper subtree containing a custom element
                  const wrapper = document.createElement('div');
                  const nested = document.createElement('x-beta');
                  wrapper.appendChild(nested);
                  document.body.appendChild(wrapper);

                  // Disconnecting fires disconnectedCallback; removing plain text/span does not error
                  document.body.removeChild(leaf);
                  document.body.removeChild(plain);

                  document.title = log.join('|');
                </script>
                """,
            url: URL(string: "https://example.org/custom-fast-paths.html")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "ctor:x-alpha|attr:data-k:null->1|conn:initial|ctor:x-alpha|conn:in-shadow|ctor:x-alpha|attr:data-k:null->2|conn:leaf|beta-conn|disc:leaf"
        )
    }
}

private final class ReferrerEchoProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "origin.example.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let status: Int
        var headers = ["Content-Type": "text/html"]
        let body: Data
        if url.path == "/redirect" {
            status = 302
            headers["Location"] = "https://origin.example.test/child"
            headers["Referrer-Policy"] = "no-referrer"
            body = Data()
        } else {
            status = 200
            let sent = request.value(forHTTPHeaderField: "Referer") ?? ""
            body = Data(
                """
                <!doctype html><html><body data-sent="\(sent)">\
                <script>document.body.dataset.own = document.referrer;</script></body></html>
                """.utf8
            )
        }
        guard
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class LazyFrameProtocol: URLProtocol, @unchecked Sendable {
    private static let recorded = Mutex<[String]>([])
    static func reset() { recorded.withLock { $0.removeAll() } }
    static func paths() -> [String] { recorded.withLock { $0 } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        Self.recorded.withLock { $0.append(url.path) }
        guard
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/html"]
            )
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("<p>loaded</p>".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
