import DOM
import Foundation
import Graphics
import Networking
import Testing
import Web

@Suite struct DeclarativeShadowDOMTests {
    private let url = URL(string: "https://example.org/")!

    private func check(_ markup: String, _ script: String) async throws {
        let html = """
            <!doctype html>
            \(markup)
            <script>
            const failures = [];
            function check(condition, label) {
              if (!condition) failures.push(label);
            }
            function rejects(name, body) {
              try { body(); return false; } catch (error) { return error.name === name; }
            }
            \(script)
            document.title = failures.length ? failures.join(" | ") : "ok";
            </script>
            """
        let page = Page(html: html, url: url)
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func documentParsingAttachesDeclarativeShadowRootsOptionsAndSlots() async throws {
        try await check(
            """
            <div id="open-host">
              <span slot="head" id="slotted-head">Title</span>
              <template shadowrootmode="OPEN" shadowrootdelegatesfocus shadowrootclonable shadowrootserializable>
                <header><slot name="head"></slot></header>
                <section id="nested">
                  <template shadowrootmode="closed" shadowrootslotassignment="MANUAL">
                    <p>inner</p>
                  </template>
                </section>
                <main><slot></slot></main>
              </template>
              <em id="slotted-body">Body</em>
            </div>
            <x-widget id="closed-host">
              <template shadowrootmode="closed"><b>secret</b></template>
            </x-widget>
            """,
            """
            const openHost = document.getElementById("open-host");
            const shadow = openHost.shadowRoot;
            check(shadow instanceof ShadowRoot && shadow.host === openHost, "open shadow root");
            check(shadow.mode === "open" && shadow.delegatesFocus && shadow.clonable &&
              shadow.serializable && shadow.slotAssignment === "named", "open options");
            check(openHost.querySelector("template") === null, "template not in light DOM");
            check(openHost.children.length === 2, "light DOM preserved");

            const headSlot = shadow.querySelector("slot[name=head]");
            const defaultSlot = shadow.querySelector("main slot");
            const slottedHead = document.getElementById("slotted-head");
            const slottedBody = document.getElementById("slotted-body");
            check(headSlot.assignedElements().length === 1 && headSlot.assignedElements()[0] === slottedHead,
              "named slot assignment");
            check(slottedHead.assignedSlot === headSlot, "slotted element assignedSlot");
            check(defaultSlot.assignedElements().length === 1 && defaultSlot.assignedElements()[0] === slottedBody,
              "default slot assignment");

            const nested = shadow.getElementById("nested");
            check(nested !== null && nested.shadowRoot === null && nested.children.length === 0,
              "nested closed host");

            const closedHost = document.getElementById("closed-host");
            check(closedHost.shadowRoot === null && closedHost.children.length === 0,
              "custom element closed host");
            """
        )
    }

    @Test func invalidHostsDuplicateTemplatesAndInvalidModesStayInLightDOM() async throws {
        try await check(
            """
            <div id="dup">
              <template shadowrootmode="open"><p>first</p></template>
              <template shadowrootmode="closed"><p>second</p></template>
            </div>
            <div id="badmode">
              <template shadowrootmode="unknown"><span>ignored</span></template>
              <template shadowrootmode="open"><span>active</span></template>
            </div>
            <button id="btn"><template shadowrootmode="open"><span>btn</span></template></button>
            <a id="anchor"><template shadowrootmode="open"><span>link</span></template></a>
            <form id="frm"><template shadowrootmode="open"><span>form</span></template></form>
            <font-face id="bad-custom"><template shadowrootmode="open"><span>ff</span></template></font-face>
            """,
            """
            const dup = document.getElementById("dup");
            check(dup.shadowRoot !== null && dup.shadowRoot.textContent === "first", "first shadow wins");
            check(dup.children.length === 1 && dup.firstElementChild instanceof HTMLTemplateElement &&
              dup.firstElementChild.content.textContent === "second", "second template stays in light DOM");

            const badmode = document.getElementById("badmode");
            check(badmode.shadowRoot !== null && badmode.shadowRoot.textContent === "active",
              "valid template after invalid mode attaches");
            check(badmode.children.length === 1 && badmode.firstElementChild.content.textContent === "ignored",
              "invalid mode template stays in light DOM");

            for (const id of ["btn", "anchor", "frm", "bad-custom"]) {
              const el = document.getElementById(id);
              check(el.shadowRoot === null && el.children.length === 1 &&
                el.firstElementChild instanceof HTMLTemplateElement, "invalid host " + id);
            }
            """
        )
    }

    @Test func optInBoundaryAcrossParsingAPIs() async throws {
        try await check(
            """
            <div id="box"></div>
            <div id="shadow-host"><template shadowrootmode="open"><p>initial</p></template></div>
            <script>
              document.write('<div id="written"><template shadowrootmode="open"><span>from write</span></template></div>');
            </script>
            """,
            """
            const markup = '<section><template shadowrootmode="open"><b>inside</b></template></section>';
            const box = document.getElementById("box");

            box.innerHTML = markup;
            check(box.firstElementChild.shadowRoot === null &&
              box.firstElementChild.firstElementChild instanceof HTMLTemplateElement, "innerHTML disabled");

            box.insertAdjacentHTML("beforeend", markup);
            check(box.lastElementChild.shadowRoot === null &&
              box.lastElementChild.firstElementChild instanceof HTMLTemplateElement, "insertAdjacentHTML disabled");

            box.firstElementChild.outerHTML = markup;
            check(box.firstElementChild.shadowRoot === null, "outerHTML disabled");

            const range = document.createRange();
            range.selectNodeContents(box);
            const frag = range.createContextualFragment(markup);
            check(frag.firstElementChild.shadowRoot === null &&
              frag.firstElementChild.firstElementChild instanceof HTMLTemplateElement,
              "createContextualFragment disabled");

            const parsed = new DOMParser().parseFromString(markup, "text/html");
            check(parsed.querySelector("section").shadowRoot === null &&
              parsed.querySelector("template") instanceof HTMLTemplateElement, "DOMParser disabled");

            const unsafeDoc = Document.parseHTMLUnsafe(markup);
            check(unsafeDoc.URL === "about:blank" && unsafeDoc.defaultView === null &&
              unsafeDoc.querySelector("section").shadowRoot.textContent === "inside" &&
              unsafeDoc.querySelector("template") === null, "Document.parseHTMLUnsafe enabled");

            box.setHTMLUnsafe('<template shadowrootmode="open"><i>top</i></template>' + markup);
            check(box.shadowRoot === null && box.children.length === 2 &&
              box.children[0] instanceof HTMLTemplateElement &&
              box.children[0].content.textContent === "top" &&
              box.children[1].shadowRoot.textContent === "inside", "Element.setHTMLUnsafe hostIsRoot and nested");

            const hostShadow = document.getElementById("shadow-host").shadowRoot;
            hostShadow.innerHTML = markup;
            check(hostShadow.firstElementChild.shadowRoot === null &&
              hostShadow.innerHTML.includes("<template"), "ShadowRoot.innerHTML disabled");

            hostShadow.setHTMLUnsafe(markup);
            check(hostShadow.firstElementChild.shadowRoot.textContent === "inside",
              "ShadowRoot.setHTMLUnsafe enabled");

            const written = document.getElementById("written");
            check(written.shadowRoot !== null && written.shadowRoot.textContent === "from write",
              "document.write enabled");
            """
        )
    }

    @Test func templateElementReflectsShadowRootAttributes() async throws {
        try await check(
            """
            <template id="t" shadowrootmode="OPEN" shadowrootdelegatesfocus shadowrootslotassignment="MANUAL"></template>
            """,
            """
            const t = document.getElementById("t");
            check(t.shadowRootMode === "open" && t.shadowRootDelegatesFocus === true &&
              t.shadowRootClonable === false && t.shadowRootSerializable === false &&
              t.shadowRootSlotAssignment === "manual", "initial reflection");

            t.shadowRootMode = "closed";
            check(t.getAttribute("shadowrootmode") === "closed" && t.shadowRootMode === "closed", "set mode");
            t.shadowRootMode = "invalid";
            check(t.getAttribute("shadowrootmode") === "invalid" && t.shadowRootMode === "", "invalid mode");

            t.shadowRootSlotAssignment = "bogus";
            check(t.getAttribute("shadowrootslotassignment") === "bogus" &&
              t.shadowRootSlotAssignment === "named", "invalid slotAssignment defaults to named");

            t.shadowRootClonable = true;
            t.shadowRootSerializable = true;
            t.shadowRootDelegatesFocus = false;
            check(t.hasAttribute("shadowrootclonable") && t.hasAttribute("shadowrootserializable") &&
              !t.hasAttribute("shadowrootdelegatesfocus"), "boolean setters");
            """
        )
    }

    @Test func reattachingShadowRootAndCloningDeclarativeHosts() async throws {
        try await check(
            """
            <div id="hydrate"><template shadowrootmode="open" shadowrootdelegatesfocus shadowrootclonable><span>server</span></template></div>
            <div id="mismatch"><template shadowrootmode="open"><span>keep</span></template></div>
            <div id="closed-hydrate"><template shadowrootmode="closed"><span>secret</span></template></div>
            <div id="clone-yes"><template shadowrootmode="open" shadowrootclonable><b>copied</b></template></div>
            <div id="clone-no"><template shadowrootmode="open"><b>not copied</b></template></div>
            """,
            """
            const hydrate = document.getElementById("hydrate");
            const original = hydrate.shadowRoot;
            const reattached = hydrate.attachShadow({ mode: "open" });
            check(reattached === original && reattached.childNodes.length === 0 &&
              reattached.delegatesFocus && reattached.clonable, "reattach clears children and keeps options");
            check(rejects("NotSupportedError", () => hydrate.attachShadow({ mode: "open" })),
              "second attachShadow throws after declarative cleared");

            const mismatch = document.getElementById("mismatch");
            check(rejects("NotSupportedError", () => mismatch.attachShadow({ mode: "closed" })) &&
              mismatch.shadowRoot.textContent === "keep", "mismatched mode throws and keeps children");

            const closedHost = document.getElementById("closed-hydrate");
            const closedRoot = closedHost.attachShadow({ mode: "closed" });
            check(closedRoot instanceof ShadowRoot && closedRoot.mode === "closed" &&
              closedRoot.childNodes.length === 0 &&
              rejects("NotSupportedError", () => closedHost.attachShadow({ mode: "closed" })),
              "closed declarative reattach");

            const cloneYes = document.getElementById("clone-yes").cloneNode(false);
            check(cloneYes.shadowRoot !== null && cloneYes.shadowRoot.textContent === "copied" &&
              rejects("NotSupportedError", () => cloneYes.attachShadow({ mode: "open" })),
              "clonable declarative shadow root clones as non-declarative");

            const cloneNo = document.getElementById("clone-no").cloneNode(true);
            check(cloneNo.shadowRoot === null, "non-clonable declarative shadow root does not clone");
            """
        )
    }

    @Test func scriptsStylesHandlersAndFormsWorkInsideDeclarativeShadowRoots() async throws {
        let html = """
            <!doctype html>
            <div id="host">
              <template shadowrootmode="open">
                <style>
                  .box { display: block; height: 24px; }
                </style>
                <div class="box" id="styled" onclick="window.log.push('click')"></div>
                <form id="f">
                  <input name="q" value="ok">
                </form>
                <script>
                  window.log = window.log || [];
                  window.log.push(document.currentScript === null ? "shadow-script" : "bad-current");
                </script>
              </template>
            </div>
            <div class="box" id="outside"></div>
            <script>
              const shadow = document.getElementById("host").shadowRoot;
              shadow.getElementById("styled").click();
              const form = shadow.getElementById("f");
              form.addEventListener("submit", (e) => {
                e.preventDefault();
                window.log.push("submit:" + form.elements.q.value);
              });
              form.requestSubmit();
              document.title = window.log.join(",");
            </script>
            """
        let page = Page(html: html, url: url)
        defer { page.close() }
        try await page.prepare(session: BrowserSession())

        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "shadow-script,click,submit:ok")

        let host = try #require(page.document.descendants.first { $0["id"] == "host" })
        let shadow = try #require(host.shadowRoot)
        let styled = try #require(shadow.descendants.first { $0["id"] == "styled" })
        let outside = try #require(page.document.descendants.first { $0["id"] == "outside" })
        let layout = page.layout(viewport: CGSize(width: 200, height: 100))
        #expect(layout.frames[ObjectIdentifier(styled)]?.height == 24)
        #expect(layout.frames[ObjectIdentifier(outside)]?.height == 0)
    }

    @Test func getHTMLSerializesShadowRootsByOptionAndValidatesArguments() async throws {
        try await check(
            """
            <div id="wrap">
              <div id="ser">
                <template shadowrootmode="open" shadowrootserializable shadowrootdelegatesfocus shadowrootclonable>
                  <p>outer</p>
                  <span id="nested-host">
                    <template shadowrootmode="open" shadowrootserializable><i>nested</i></template>
                  </span>
                </template>
                <em>light</em>
              </div>
              <div id="nonser">
                <template shadowrootmode="open"><b>plain</b></template>
              </div>
            </div>
            <div id="dyn"></div>
            """,
            """
            const wrap = document.getElementById("wrap");
            const ser = document.getElementById("ser");
            const nonser = document.getElementById("nonser");

            // Default excludes all shadow roots.
            const def = wrap.getHTML();
            check(!def.includes("shadowrootmode") && def.includes("<em>light</em>"), "default excludes shadows");

            // serializableShadowRoots includes nested serializable roots, excludes non-serializable.
            const withSer = wrap.getHTML({ serializableShadowRoots: true });
            check(withSer.includes('shadowrootmode="open" shadowrootdelegatesfocus="" shadowrootserializable="" shadowrootclonable=""'),
              "serializable attributes emitted");
            check(withSer.includes("<p>outer</p>") && withSer.includes("<i>nested</i>") &&
              withSer.includes("<em>light</em>"), "nested serializable and light DOM");
            check(!withSer.includes("<b>plain</b>"), "non-serializable excluded");

            // ShadowRoot.getHTML() serializes nested shadow roots without wrapping itself.
            const srHTML = ser.shadowRoot.getHTML({ serializableShadowRoots: true });
            check(srHTML.includes("<p>outer</p>") &&
              srHTML.includes('<template shadowrootmode="open" shadowrootserializable=""><i>nested</i></template>'),
              "ShadowRoot.getHTML nested");

            // Calling getHTML on host itself serializes its own serializable shadow root first (HTML §13.3 step 4).
            const hostHTML = ser.getHTML({ serializableShadowRoots: true });
            check(hostHTML.startsWith('<template shadowrootmode="open" shadowrootdelegatesfocus="" shadowrootserializable="" shadowrootclonable="">') &&
              hostHTML.includes("<p>outer</p>") && hostHTML.includes("<em>light</em>"),
              "host getHTML includes own shadow root");

            // Explicit shadowRoots includes closed shadow root and non-serializable open root.
            const dyn = document.getElementById("dyn");
            const host = document.createElement("div");
            const closed = host.attachShadow({ mode: "closed", slotAssignment: "manual" });
            closed.innerHTML = "<span>secret</span>";
            dyn.appendChild(host);
            check(!dyn.getHTML({ serializableShadowRoots: true }).includes("secret"),
              "closed excluded by default");
            const withClosed = dyn.getHTML({ shadowRoots: [closed] });
            check(withClosed === '<div><template shadowrootmode="closed" shadowrootslotassignment="manual"><span>secret</span></template></div>',
              "explicit closed shadow root serialized");
            check(wrap.getHTML({ shadowRoots: [nonser.shadowRoot] }).includes("<b>plain</b>"),
              "explicit non-serializable open shadow root serialized");

            // Validation errors.
            check(rejects("TypeError", () => wrap.getHTML("invalid")), "non-object options throws");
            check(rejects("TypeError", () => wrap.getHTML({ shadowRoots: [wrap] })), "non-ShadowRoot entry throws");
            check(rejects("TypeError", () => wrap.getHTML({ shadowRoots: 123 })), "non-iterable shadowRoots throws");
            """
        )
    }
}
