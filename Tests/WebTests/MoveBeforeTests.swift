import Foundation
import Layout
import Networking
import Testing

@testable import Web

@Suite struct MoveBeforeTests {
    private let url = URL(string: "https://example.org/")!

    private func check(_ markup: String, _ script: String, viewport: CGSize? = nil) async throws {
        let page = Page(
            html: """
                <section>\(markup)</section><script>
                  const root = document.querySelector('section');
                  function check(ok, message) { if (!ok) throw new Error(message); }
                  function rejects(name, action) {
                    try { action(); } catch (error) { return error.name === name; }
                    return false;
                  }
                  try {
                    \(script)
                    document.title = "passed";
                  } catch (error) { document.title = String(error); }
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: viewport.map { LayoutViewport(size: $0) }
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "passed")
    }

    @Test func interfaceExposureAndReceiverArgumentValidation() async throws {
        try await check(
            "<div id=a><span id=b>text</span></div><div id=c></div>",
            """
            const a = document.getElementById("a");
            const b = document.getElementById("b");
            const c = document.getElementById("c");
            const frag = document.createDocumentFragment();
            const shadow = c.attachShadow({ mode: "open" });

            for (const proto of [Element.prototype, Document.prototype, DocumentFragment.prototype]) {
              check(typeof proto.moveBefore === "function", "exposed on ParentNode prototypes");
              check(proto.moveBefore.length === 2 && proto.moveBefore.name === "moveBefore", "length and name");
              check(!proto[Symbol.unscopables]?.moveBefore, "not unscopable");
            }
            check(ShadowRoot.prototype.moveBefore === DocumentFragment.prototype.moveBefore, "inherited on ShadowRoot");
            check(Node.prototype.moveBefore === undefined, "not on Node.prototype");
            check(CharacterData.prototype.moveBefore === undefined, "not on CharacterData.prototype");
            check(DocumentType.prototype.moveBefore === undefined, "not on DocumentType.prototype");
            check(Attr.prototype.moveBefore === undefined, "not on Attr.prototype");

            check(rejects("TypeError", () => Element.prototype.moveBefore.call({}, b, null)), "plain receiver");
            check(rejects("TypeError", () => Document.prototype.moveBefore.call(a, b, null)), "wrong ParentNode kind");
            check(rejects("TypeError", () => DocumentFragment.prototype.moveBefore.call(a, b, null)), "fragment on element");
            check(rejects("TypeError", () => Element.prototype.moveBefore.call(b.firstChild, b, null)), "text receiver");
            check(rejects("TypeError", () => a.moveBefore()), "0 args");
            check(rejects("TypeError", () => a.moveBefore(b)), "1 arg");
            check(rejects("TypeError", () => a.moveBefore("text", null)), "non-Node first arg");
            check(rejects("TypeError", () => a.moveBefore(null, null)), "null first arg");
            check(rejects("TypeError", () => a.moveBefore(b, "text")), "non-Node second arg");

            const ret = a.moveBefore(b, undefined);
            check(ret === undefined && a.firstChild === b, "undefined child treated as null and returns undefined");
            check(shadow.moveBefore === frag.moveBefore, "shadow uses fragment method");
            """
        )
    }

    @Test func preMoveValidityRejectsInvalidNodesRootsCyclesAndReferences() async throws {
        try await check(
            "<div id=a><span id=child>one</span></div><div id=b><i id=other>two</i></div><template><p id=t>inside</p></template>",
            """
            const a = document.getElementById("a");
            const b = document.getElementById("b");
            const child = document.getElementById("child");
            const other = document.getElementById("other");
            const template = root.querySelector("template");
            const attr = a.getAttributeNode("id");
            const frag = document.createDocumentFragment();
            const detached = document.createElement("div");
            const detachedChild = document.createElement("span");
            detached.appendChild(detachedChild);
            const otherDoc = document.implementation.createHTMLDocument("other");
            const otherDocEl = otherDoc.createElement("p");
            otherDoc.body.appendChild(otherDocEl);

            // Disallowed node types -> HierarchyRequestError
            check(rejects("HierarchyRequestError", () => a.moveBefore(document, null)), "Document");
            check(rejects("HierarchyRequestError", () => a.moveBefore(frag, null)), "DocumentFragment");
            check(rejects("HierarchyRequestError", () => a.moveBefore(attr, null)), "Attr node");
            check(rejects("HierarchyRequestError", () => a.moveBefore(attr, other)), "Attr precedes NotFoundError");
            if (document.doctype) {
              check(rejects("HierarchyRequestError", () => a.moveBefore(document.doctype, null)), "DocumentType");
            }
            const host = document.createElement("div");
            root.appendChild(host);
            const shadow = host.attachShadow({ mode: "open" });
            check(rejects("HierarchyRequestError", () => a.moveBefore(shadow, null)), "ShadowRoot");

            // Different shadow-including roots -> HierarchyRequestError
            check(rejects("HierarchyRequestError", () => a.moveBefore(detached, null)), "detached into connected");
            check(rejects("HierarchyRequestError", () => a.moveBefore(detachedChild, null)), "detached subtree into connected");
            check(rejects("HierarchyRequestError", () => detached.moveBefore(child, null)), "connected into detached");
            check(rejects("HierarchyRequestError", () => a.moveBefore(otherDocEl, null)), "cross-document");
            check(rejects("HierarchyRequestError", () => a.moveBefore(template.content.firstChild, null)), "template content");
            check(rejects("HierarchyRequestError", () => a.moveBefore(detached, other)), "root mismatch precedes NotFoundError");

            // Host-including inclusive ancestor cycles -> HierarchyRequestError
            check(rejects("HierarchyRequestError", () => a.moveBefore(a, null)), "self");
            check(rejects("HierarchyRequestError", () => child.moveBefore(a, null)), "parent into child");
            check(rejects("HierarchyRequestError", () => shadow.moveBefore(host, null)), "shadow host into its shadowRoot");
            check(rejects("HierarchyRequestError", () => child.moveBefore(a, other)), "cycle precedes NotFoundError");

            // Reference child not a direct child of parent -> NotFoundError
            check(rejects("NotFoundError", () => a.moveBefore(other, other)), "node === child but child not in parent");
            check(rejects("NotFoundError", () => a.moveBefore(child, other)), "sibling in other parent");
            check(rejects("NotFoundError", () => a.moveBefore(child, detached)), "detached reference");
            check(rejects("NotFoundError", () => a.moveBefore(child, attr)), "Attr reference");
            check(rejects("NotFoundError", () => document.moveBefore(child.firstChild, attr)), "NotFoundError precedes Document Text check");

            // Document parent constraints
            check(rejects("HierarchyRequestError", () => document.moveBefore(child.firstChild, null)), "Text into Document");
            check(rejects("HierarchyRequestError", () => document.moveBefore(a, null)), "second Element into Document");
            check(rejects("HierarchyRequestError", () => document.moveBefore(document.documentElement, null)), "documentElement into Document");

            // Tree remained untouched after all rejected calls
            check(a.firstChild === child && b.firstChild === other, "failed moves leave tree intact");
            """
        )
    }

    @Test func orderingAcrossElementsDocumentFragmentShadowRootAndDocument() async throws {
        try await check(
            "<div id=list><span id=a>A</span><span id=b>B</span><span id=c>C</span><!--note--></div><div id=host></div>",
            """
            const list = document.getElementById("list");
            const a = document.getElementById("a");
            const b = document.getElementById("b");
            const c = document.getElementById("c");
            const comment = list.lastChild;
            const ids = () => [...list.children].map(el => el.id).join(",");

            // Move before another child, to end (null), before self, before nextSibling
            list.moveBefore(c, a);
            check(ids() === "c,a,b", "move c before a");
            list.moveBefore(c, null);
            check(ids() === "a,b,c", "move c to end");
            list.moveBefore(b, b);
            check(ids() === "a,b,c", "move b before self");
            list.moveBefore(a, b);
            check(ids() === "a,b,c", "move a before nextSibling");

            // Move Comment into Document (and back)
            document.moveBefore(comment, document.firstChild);
            check(document.firstChild === comment, "comment moved to start of Document");
            list.moveBefore(comment, a);
            check(list.firstChild === comment, "comment moved back into Element");

            // Move between light DOM and ShadowRoot sharing the same shadow-including root
            const host = document.getElementById("host");
            const shadow = host.attachShadow({ mode: "open" });
            shadow.moveBefore(b, null);
            check(b.parentNode === shadow && b.getRootNode() === shadow && b.getRootNode({ composed: true }) === document,
              "moved into shadowRoot");
            list.moveBefore(b, c);
            check(ids() === "a,b,c" && shadow.childNodes.length === 0, "moved back from shadowRoot");

            // Move inside a disconnected DocumentFragment
            const frag = document.createDocumentFragment();
            const f1 = document.createElement("p");
            const f2 = document.createElement("p");
            const f3 = document.createElement("p");
            frag.append(f1, f2, f3);
            frag.moveBefore(f3, f1);
            check(frag.childNodes[0] === f3 && frag.childNodes[1] === f1 && frag.childNodes[2] === f2,
              "reordered inside disconnected DocumentFragment");
            """
        )
    }

    @Test func preservesFocusAndUpdatesFocusWithinWithoutBlurEvents() async throws {
        try await check(
            """
            <style>.hidden { display: none }</style>
            <div id=box1><div id=wrap><input id=field value=hello></div></div>
            <div id=box2></div>
            <div id=host></div>
            <div id=hiddenBox class=hidden></div>
            """,
            """
            const box1 = document.getElementById("box1");
            const wrap = document.getElementById("wrap");
            const field = document.getElementById("field");
            const box2 = document.getElementById("box2");
            const host = document.getElementById("host");
            const hiddenBox = document.getElementById("hiddenBox");

            const events = [];
            for (const type of ["blur", "focusout", "focus", "focusin"]) {
              document.addEventListener(type, e => events.push(type + ":" + e.target.id), true);
            }

            field.focus();
            events.length = 0;
            check(document.activeElement === field, "initially focused");
            check(box1.matches(":focus-within") && !box2.matches(":focus-within"), "initial :focus-within");

            // Move focused element directly
            box2.moveBefore(field, null);
            check(document.activeElement === field, "focus preserved when moving element");
            check(events.length === 0, "no focus/blur events on move: " + events.join(","));
            check(!box1.matches(":focus-within") && box2.matches(":focus-within"), "updated :focus-within immediately");

            // Move ancestor of focused element
            box1.moveBefore(box2, null);
            check(document.activeElement === field, "focus preserved when moving ancestor");
            check(events.length === 0, "no events when moving ancestor");
            check(box1.matches(":focus-within") && box2.matches(":focus-within"), "ancestor :focus-within updated");

            // Move focused element into a ShadowRoot
            const shadow = host.attachShadow({ mode: "open" });
            shadow.moveBefore(field, null);
            check(document.activeElement === host && shadow.activeElement === field, "retargeted shadow focus preserved");
            check(events.length === 0, "no events moving into shadowRoot");
            check(host.matches(":focus-within") && !box1.matches(":focus-within"), "shadow host :focus-within");

            // Moving into display:none makes it ineligible and clears focus
            hiddenBox.moveBefore(field, null);
            check(document.activeElement === document.body, "focus cleared when moved into non-rendered container");
            """,
            viewport: CGSize(width: 300, height: 120)
        )
    }

    @Test func preservesFormControlStateAndDoesNotReRunScripts() async throws {
        try await check(
            """
            <div id=src>
              <input id=txt value=default>
              <input id=cb type=checkbox>
              <textarea id=ta>initial</textarea>
              <script id=sc>window.scriptRuns = (window.scriptRuns || 0) + 1;</script>
            </div>
            <div id=dst></div>
            """,
            """
            const dst = document.getElementById("dst");
            const txt = document.getElementById("txt");
            const cb = document.getElementById("cb");
            const ta = document.getElementById("ta");
            const sc = document.getElementById("sc");

            txt.value = "edited";
            cb.checked = true;
            cb.indeterminate = true;
            ta.value = "changed text";
            ta.setSelectionRange(2, 7);
            check(window.scriptRuns === 1, "initial script run");

            dst.moveBefore(txt, null);
            dst.moveBefore(cb, null);
            dst.moveBefore(ta, null);
            dst.moveBefore(sc, null);

            check(txt.value === "edited" && txt.defaultValue === "default", "input dirty value preserved");
            check(cb.checked === true && cb.indeterminate === true, "checkbox state preserved");
            check(ta.value === "changed text" && ta.selectionStart === 2 && ta.selectionEnd === 7,
              "textarea value and selection preserved");
            check(window.scriptRuns === 1, "script did not re-run on moveBefore");
            """
        )
    }

    @Test func preservesInlineFrameStateUnlikeAppendChild() async throws {
        try await check(
            "<div id=a><div id=wrapper><iframe id=frame></iframe></div></div><div id=b></div><div id=host></div>",
            """
            const a = document.getElementById("a");
            const b = document.getElementById("b");
            const host = document.getElementById("host");
            const wrapper = document.getElementById("wrapper");
            const frame = document.getElementById("frame");

            const win = frame.contentWindow;
            const doc = frame.contentDocument;
            win.marker = "alive";
            doc.body.textContent = "preserved";

            // Move iframe directly
            b.moveBefore(frame, null);
            check(frame.contentWindow === win && frame.contentDocument === doc, "same window and document");
            check(frame.contentWindow.marker === "alive", "frame JS state preserved");
            check(frame.contentDocument.body.textContent === "preserved", "frame DOM preserved");

            // Move ancestor containing iframe
            wrapper.moveBefore(frame, null);
            b.moveBefore(wrapper, null);
            check(frame.contentDocument === doc && frame.contentWindow.marker === "alive", "ancestor move preserves frame");

            // Move iframe into ShadowRoot and still preserve state
            const shadow = host.attachShadow({ mode: "open" });
            shadow.moveBefore(frame, null);
            check(frame.contentDocument === doc && frame.contentWindow.marker === "alive", "shadow move preserves frame");

            // Ordinary appendChild still tears down and resets the frame (even from ShadowRoot)
            a.appendChild(frame);
            check(frame.contentDocument !== doc && frame.contentWindow.marker === undefined,
              "appendChild resets frame browsing context");
            """
        )
    }

    @Test func updatesSelectOptionsNestedSelectsFormOwnershipRadioGroupsAndValidity() async throws {
        try await check(
            """
            <form id=f1>
              <select id=s1 required>
                <option id=o1 value="">Placeholder</option>
                <option id=o2 value="two" selected>Two</option>
                <optgroup id=g1>
                  <option id=o3 value="three">Three</option>
                </optgroup>
                <div id=nestedWrap>
                  <select id=innerSelect><option id=io1 value="in1">In1</option></select>
                </div>
              </select>
              <input id=req name=req required>
              <input id=r1 type=radio name=grp value=1 checked>
            </form>
            <form id=f2>
              <select id=s2><option id=s2o1 value="first">First</option></select>
              <input id=r2 type=radio name=grp value=2 checked>
            </form>
            """,
            """
            const f1 = document.getElementById("f1");
            const f2 = document.getElementById("f2");
            const s1 = document.getElementById("s1");
            const s2 = document.getElementById("s2");
            const innerSelect = document.getElementById("innerSelect");
            const o1 = document.getElementById("o1");
            const o2 = document.getElementById("o2");
            const o3 = document.getElementById("o3");
            const g1 = document.getElementById("g1");
            const req = document.getElementById("req");
            const r1 = document.getElementById("r1");
            const r2 = document.getElementById("r2");

            // Reorder options within the same select without duplicating options
            s1.moveBefore(o2, o1);
            check(s1.options.length === 3 && s1.options[0] === o2 && s1.options[1] === o1 && s1.options[2] === o3,
              "reordered options in s1");
            check(s1.value === "two" && o2.index === 0 && o1.index === 1, "selected preserved on reorder");

            // Move option from optgroup to end of same select (tests no duplicate in tail fast path)
            s1.moveBefore(o3, null);
            check(s1.options.length === 3 && s1.options[2] === o3, "no duplicate when moving out of optgroup to end");

            // Move selected option between outer select and nested select
            innerSelect.moveBefore(o2, null);
            check(s1.options.length === 2 && s1.options[0] === o1 && s1.value === "", "outer select lost o2 and fell back to o1");
            check(s1.validity.valueMissing && s1.matches(":invalid"), "outer required select now invalid with placeholder selected");
            check(innerSelect.options.length === 2 && innerSelect.options[1] === o2 && innerSelect.value === "two",
              "nested select gained selected o2");

            // Move placeholder into optgroup -> no longer a placeholder, so required select becomes valid
            g1.moveBefore(o1, null);
            check(s1.validity.valid && s1.matches(":valid"), "option inside optgroup is not placeholder");

            // Move option between unrelated selects
            s2.moveBefore(o3, s2.firstChild);
            check(s1.options.length === 1 && s2.options.length === 2 && s2.options[0] === o3, "moved between selects");

            // Move nested optgroup containing a selected option out into the same select
            const nestedGroup = document.createElement("optgroup");
            const nestedOpt = document.createElement("option");
            nestedOpt.value = "nested";
            nestedOpt.selected = true;
            nestedGroup.appendChild(nestedOpt);
            g1.appendChild(nestedGroup);
            check(s1.options.length === 1 && s1.value === "", "nested optgroup option not yet admitted");
            s1.moveBefore(nestedGroup, null);
            check(s1.options.length === 2 && s1.options[1] === nestedOpt && s1.value === "nested",
              "newly admitted selected option becomes single-select winner");

            // Form ownership & constraint validity
            check(!f1.checkValidity() && f2.checkValidity(), "initial form validity");
            f2.moveBefore(req, null);
            check(req.form === f2 && f1.checkValidity() && !f2.checkValidity(), "form ownership and validity updated");

            // Radio group mutual exclusion across forms
            check(r1.checked && r2.checked, "radios in separate forms both checked");
            f2.moveBefore(r1, null);
            check(r1.form === f2 && r1.checked && !r2.checked, "moved checked radio unchecked peer in target form");
            """
        )
    }

    @Test func updatesSlotAssignmentsAndFiresSlotchange() async throws {
        let page = Page(
            html: """
                <section><div id=h1><span id=s1 slot=a>1</span><span id=s2 slot=a>2</span></div><div id=h2></div></section>
                <script>
                  function check(ok, message) { if (!ok) throw new Error(message); }
                  const h1 = document.getElementById("h1");
                  const h2 = document.getElementById("h2");
                  const s1 = document.getElementById("s1");
                  const s2 = document.getElementById("s2");
                  const r1 = h1.attachShadow({ mode: "open" });
                  const r2 = h2.attachShadow({ mode: "open" });
                  const slot1 = document.createElement("slot");
                  slot1.name = "a";
                  r1.appendChild(slot1);
                  const slot2 = document.createElement("slot");
                  slot2.name = "a";
                  r2.appendChild(slot2);

                  const log = [];
                  slot1.addEventListener("slotchange", () => log.push("slot1:" + slot1.assignedElements().map(e => e.id).join(",")));
                  slot2.addEventListener("slotchange", () => log.push("slot2:" + slot2.assignedElements().map(e => e.id).join(",")));

                  check(s1.assignedSlot === slot1 && s2.assignedSlot === slot1, "initial slot assignment");
                  h1.moveBefore(s2, s1);
                  check(slot1.assignedElements()[0] === s2 && slot1.assignedElements()[1] === s1, "reordered assigned elements");

                  h2.moveBefore(s1, null);
                  check(s1.assignedSlot === slot2 && slot1.assignedElements().length === 1 && slot2.assignedElements()[0] === s1,
                    "moved across shadow hosts");

                  // Reordering a slot inside a shadow root reassigns slottables to the first matching slot
                  const altSlot = document.createElement("slot");
                  altSlot.name = "a";
                  r1.appendChild(altSlot);
                  check(s2.assignedSlot === slot1, "first slot still wins");
                  r1.moveBefore(altSlot, slot1);
                  check(s2.assignedSlot === altSlot && altSlot.assignedElements()[0] === s2 && slot1.assignedElements().length === 0,
                    "moved slot becomes first matching slot");

                  queueMicrotask(() => {
                    try {
                      check(log.includes("slot1:") && log.includes("slot2:s1"), "slotchange delivered: " + log.join(";"));
                      document.title = "passed";
                    } catch (error) {
                      document.title = String(error);
                    }
                  });
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "passed")
    }

    @Test func updatesLiveRangesNodeIteratorsAndMutationObserverRecords() async throws {
        try await check(
            "<div id=p1><span id=a>alpha</span><span id=b>beta</span><span id=c>gamma</span></div><div id=p2><b id=d>delta</b></div>",
            """
            const p1 = document.getElementById("p1");
            const p2 = document.getElementById("p2");
            const a = document.getElementById("a");
            const b = document.getElementById("b");
            const c = document.getElementById("c");
            const d = document.getElementById("d");

            // Live ranges: spanning moved node, inside moved node, and after insertion point
            const spanning = document.createRange();
            spanning.setStart(p1, 0);
            spanning.setEnd(p1, 2); // [a, b]
            const inside = document.createRange();
            inside.setStart(a.firstChild, 1);
            inside.setEnd(a.firstChild, 4);
            const targetRange = document.createRange();
            targetRange.setStart(p2, 1);
            targetRange.setEnd(p2, 1);

            // NodeIterator referencing `a`
            const iter = document.createNodeIterator(root, NodeFilter.SHOW_ELEMENT);
            while (iter.nextNode() !== a) {}
            check(iter.referenceNode === a && !iter.pointerBeforeReferenceNode, "iterator at a");

            // MutationObservers
            const p1Obs = new MutationObserver(() => {});
            const rootObs = new MutationObserver(() => {});
            p1Obs.observe(p1, { childList: true, attributes: true, subtree: true });
            rootObs.observe(root, { childList: true, subtree: true });

            p2.moveBefore(a, d);
            a.setAttribute("data-after", "1");

            // Live range checks
            check(spanning.startContainer === p1 && spanning.startOffset === 0 && spanning.endOffset === 1,
              "spanning range adjusted on removal");
            check(inside.startContainer === p1 && inside.startOffset === 0 && inside.collapsed,
              "inside range collapsed to old parent position per live range pre-remove steps");
            check(targetRange.startContainer === p2 && targetRange.startOffset === 2 && targetRange.endOffset === 2,
              "target range shifted after insertion before it");

            // NodeIterator check
            check(iter.referenceNode === p1 && !iter.pointerBeforeReferenceNode, "iterator repaired from moved reference");

            // MutationObserver records: removal from p1, addition to p2, plus transient attribute record on p1Obs
            const records = rootObs.takeRecords();
            check(records.length === 2, "two childList records for move");
            check(records[0].target === p1 && records[0].removedNodes[0] === a &&
              records[0].previousSibling === null && records[0].nextSibling === b, "removal record");
            check(records[1].target === p2 && records[1].addedNodes[0] === a &&
              records[1].previousSibling === null && records[1].nextSibling === d, "addition record");

            const p1Records = p1Obs.takeRecords();
            check(p1Records.length === 2 && p1Records[0].type === "childList" &&
              p1Records[1].type === "attributes" && p1Records[1].target === a,
              "transient subtree registration preserved on moved node");

            // Moving before self queues removal and addition records on the same parent
            p2.moveBefore(a, a);
            const selfRecords = rootObs.takeRecords();
            check(selfRecords.length === 2 &&
              selfRecords[0].target === p2 && selfRecords[0].removedNodes[0] === a && selfRecords[0].nextSibling === d &&
              selfRecords[1].target === p2 && selfRecords[1].addedNodes[0] === a && selfRecords[1].nextSibling === d,
              "self move queues remove and add records");
            """
        )
    }

    @Test func invokesConnectedMoveCallbackOrFallsBackToDisconnectAndConnect() async throws {
        try await check(
            "<div id=a></div><div id=b></div>",
            """
            const log = [];
            class MoveAware extends HTMLElement {
              connectedCallback() { log.push("aware:connect"); }
              disconnectedCallback() { log.push("aware:disconnect"); }
              connectedMoveCallback() { log.push("aware:move"); }
            }
            class Legacy extends HTMLElement {
              connectedCallback() { log.push("legacy:connect"); }
              disconnectedCallback() { log.push("legacy:disconnect"); }
            }
            customElements.define("x-aware", MoveAware);
            customElements.define("x-legacy", Legacy);

            const a = document.getElementById("a");
            const b = document.getElementById("b");
            const aware = document.createElement("x-aware");
            const legacy = document.createElement("x-legacy");
            aware.appendChild(legacy);
            a.appendChild(aware);
            log.length = 0;

            b.moveBefore(aware, null);
            check(log.join(",") === "aware:move,legacy:disconnect,legacy:connect",
              "connectedMoveCallback and legacy fallback order: " + log.join(","));

            // Disconnected fragment moves do not fire connected callbacks
            const frag = document.createDocumentFragment();
            const detachedAware = document.createElement("x-aware");
            const sibling = document.createElement("span");
            frag.append(detachedAware, sibling);
            log.length = 0;
            frag.moveBefore(detachedAware, null);
            check(log.length === 0, "no callbacks in disconnected fragment");
            """
        )
    }
}
