import DOM
import Foundation
import Layout
import Networking
import Testing

@testable import Web

@Suite struct SelectionTests {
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

    @Test func selectionRangesDirectionExtendAndSelectionChangeEvent() async throws {
        let page = Page(
            html: """
                <p id=p><span>alpha</span><b>beta</b></p>
                <script>
                  const p = document.getElementById("p");
                  const s = window.getSelection();
                  function check(ok, message) { if (!ok) throw new Error(message); }
                  let changes = 0;
                  document.addEventListener("selectionchange", () => { changes++; });
                  try {
                    check(s instanceof Selection && s === document.getSelection(), "same Selection object");
                    check(new DOMParser().parseFromString("<p>x</p>", "text/html").getSelection() === null,
                      "detached document selection is null");
                    check(s.rangeCount === 0 && s.isCollapsed && s.type === "None" && s.direction === "none" &&
                      s.anchorNode === null && s.focusNode === null && s.toString() === "", "initial empty state");

                    const r = document.createRange();
                    r.selectNodeContents(p.firstChild);
                    s.addRange(r);
                    check(s.rangeCount === 1 && s.getRangeAt(0) === r && !s.isCollapsed &&
                      s.type === "Range" && s.direction === "forward" && s.toString() === "alpha", "addRange");
                    check(s.containsNode(p.firstChild.firstChild, false), "containsNode full");
                    check(s.containsNode(p.firstChild, true) && !s.containsNode(p.firstChild, false), "containsNode partial");

                    // Second addRange is ignored while rangeCount is 1.
                    const r2 = document.createRange();
                    r2.selectNode(p.lastChild);
                    s.addRange(r2);
                    check(s.getRangeAt(0) === r, "second addRange ignored");

                    // Backward selection via setBaseAndExtent.
                    s.setBaseAndExtent(p.lastChild.firstChild, 4, p.firstChild.firstChild, 2);
                    check(s.direction === "backward" && s.anchorNode === p.lastChild.firstChild &&
                      s.anchorOffset === 4 && s.focusNode === p.firstChild.firstChild && s.focusOffset === 2 &&
                      s.toString() === "phabeta", "backward setBaseAndExtent");

                    // collapse and extend.
                    s.collapse(p.firstChild.firstChild, 3);
                    check(s.isCollapsed && s.type === "Caret" && s.direction === "none", "collapse");
                    s.extend(p.firstChild.firstChild, 1);
                    check(s.direction === "backward" && s.toString() === "lp", "extend backward");
                    s.collapseToEnd();
                    check(s.isCollapsed && s.anchorOffset === 3, "collapseToEnd");
                    s.collapseToStart();
                    check(s.isCollapsed && s.anchorOffset === 3, "collapseToStart");

                    s.selectAllChildren(p);
                    check(s.toString() === "alphabeta", "selectAllChildren");
                    s.removeAllRanges();
                    check(s.rangeCount === 0 && s.type === "None", "removeAllRanges");
                    document.title = "ready";
                  } catch (e) { document.title = String(e); }
                  setTimeout(() => {
                    if (document.title === "ready") document.title = "changes:" + changes;
                  }, 0);
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ready")
        // Drain coalesced selectionchange and timeout tasks.
        for _ in 0..<5 {
            _ = try await page.runDueTask(session: session)
        }
        // Multiple synchronous mutations coalesce into a single selectionchange event.
        #expect(page.title == "changes:1")
    }

    @Test func execCommandCopyRangePatternRequiresUserActivationAndWritesClipboard() async throws {
        let page = Page(
            html: """
                <button id=btn>Copy</button>
                <script>
                  function copyViaRange(text) {
                    const pre = document.createElement("pre");
                    pre.textContent = text;
                    document.body.appendChild(pre);
                    const range = document.createRange();
                    range.selectNode(pre);
                    const sel = getSelection();
                    sel.removeAllRanges();
                    sel.addRange(range);
                    let ok = false;
                    try { ok = document.execCommand("copy"); }
                    finally { sel.removeAllRanges(); document.body.removeChild(pre); }
                    return ok;
                  }
                  const withoutGesture = copyViaRange("blocked");
                  const supported = document.queryCommandSupported("copy") &&
                    document.queryCommandSupported("cut") &&
                    document.queryCommandSupported("selectAll") &&
                    !document.queryCommandSupported("nonexistent");
                  document.title = "init:" + withoutGesture + ":" + supported;
                  document.getElementById("btn").addEventListener("click", () => {
                    const ok = copyViaRange("line one\\nline two");
                    document.title = "clicked:" + ok;
                  });
                </script>
                """,
            url: URL(string: "http://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 300, height: 200)),
            now: { now }
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "init:false:true")
        #expect(page.clipboard.readText() == "")

        let button = try #require(page.document.descendants.first { $0.tag == "button" })
        try await clickElement(button, on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "clicked:true")
        #expect(page.clipboard.readText() == "line one\nline two")
    }

    @Test func execCommandCopyEventOverrideAndFocusedTextControlCut() async throws {
        let page = Page(
            html: """
                <input id=field value="abcdef">
                <button id=cut>Cut</button>
                <button id=override>Override</button>
                <script>
                  let overrideCopy = false;
                  document.addEventListener("copy", (e) => {
                    if (!overrideCopy) return;
                    e.preventDefault();
                    e.clipboardData.setData("text/plain", "custom plain");
                    e.clipboardData.setData("text/html", "<b>custom</b>");
                  });
                  document.getElementById("cut").addEventListener("click", () => {
                    const field = document.getElementById("field");
                    field.focus();
                    field.setSelectionRange(1, 4);
                    const ok = document.execCommand("cut");
                    document.title = "cut:" + ok + ":" + field.value;
                  });
                  document.getElementById("override").addEventListener("click", () => {
                    overrideCopy = true;
                    const ok = document.execCommand("copy");
                    overrideCopy = false;
                    document.title = "override:" + ok;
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
        let cutButton = try #require(page.document.descendants.first { $0["id"] == "cut" })
        try await clickElement(cutButton, on: page, session: session)
        #expect(page.title == "cut:true:aef")
        #expect(page.clipboard.readText() == "bcd")

        let overrideButton = try #require(page.document.descendants.first { $0["id"] == "override" })
        try await clickElement(overrideButton, on: page, session: session)
        #expect(page.title == "override:true")
        let records = page.clipboard.read()
        #expect(records.count == 1)
        #expect(records[0].plainText == "custom plain")
        #expect(
            records[0].representations.first(where: { $0.type == "text/html" }).map {
                String(decoding: $0.data, as: UTF8.self)
            } == "<b>custom</b>"
        )
    }

    @Test func modifyMovesAndExtendsTheFocusByGranularity() async throws {
        let page = Page(
            html: """
                <p id=a>Hello brave world. Second sentence.</p>
                <p id=b>Line <b>two</b> here</p>
                <div id=c>x<br>y</div>
                <p id=d>one <span style="display:inline-block">two</span> three</p>
                <script>
                  const s = getSelection();
                  const a = document.getElementById("a").firstChild;
                  const c = document.getElementById("c");
                  const log = [];
                  const at = () => (s.focusNode.parentNode.id || s.focusNode.parentNode.tagName) + ":" + s.focusOffset;
                  function step(alter, direction, granularity) {
                    s.modify(alter, direction, granularity);
                    log.push(`${at()}${s.isCollapsed ? "" : "/" + s.direction + "[" + s.toString() + "]"}`);
                  }
                  s.collapse(a, 0);
                  step("move", "forward", "character");
                  step("move", "right", "character");
                  step("move", "left", "character");
                  step("move", "forward", "word");
                  step("extend", "forward", "word");
                  step("extend", "backward", "character");
                  step("move", "backward", "character");
                  step("move", "forward", "sentence");
                  step("move", "forward", "sentence");
                  step("move", "backward", "sentence");
                  step("move", "backward", "lineboundary");
                  step("move", "forward", "lineboundary");
                  s.collapse(a, 3);
                  step("move", "forward", "line");
                  step("move", "backward", "line");
                  s.collapse(a, 7);
                  step("move", "forward", "line");
                  s.collapse(a, 0);
                  step("move", "forward", "paragraph");
                  step("move", "forward", "documentboundary");
                  step("move", "backward", "documentboundary");
                  s.collapse(c.firstChild, 0);
                  step("move", "forward", "line");
                  s.collapse(a, 30);
                  step("extend", "forward", "line");
                  step("extend", "backward", "documentboundary");
                  step("extend", "forward", "sentenceboundary");
                  const d = document.getElementById("d");
                  s.collapse(d.firstChild, 1);
                  step("move", "forward", "lineboundary");
                  step("move", "backward", "lineboundary");
                  step("extend", "forward", "line");
                  const before = at();
                  s.modify("bogus", "forward", "character");
                  s.modify("move", "sideways", "character");
                  s.modify("move", "forward", "page");
                  s.modify();
                  log.push(at() === before);
                  s.removeAllRanges();
                  s.modify("move", "forward", "character");
                  log.push(s.rangeCount);
                  try { Selection.prototype.modify.call({}, "move", "forward", "character"); }
                  catch (e) { log.push(e instanceof TypeError); }
                  document.title = log.join("|");
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "a:1|a:2|a:1|a:5|a:11/forward[ brave]|a:10/forward[ brav]|a:5|a:18|a:35|a:19|a:0|a:35|b:3|a:3|B:2|a:35|d:6|a:0|c:0|b:5/forward[ence. Line two here]|a:0/backward[Hello brave world. Second sent]|a:18/backward[ Second sent]|d:6|d:0|d:6/forward[one two three]|true|0|true"
        )
    }

    @Test func getComposedRangesAndShadowDOMBoundaryRescoping() async throws {
        let page = Page(
            html: """
                <div id=container><span id=before>before</span><div id=hostA></div><div id=hostB></div><span id=after>after</span></div>
                <script>
                  const container = document.getElementById("container");
                  const beforeText = document.getElementById("before").firstChild;
                  const hostA = document.getElementById("hostA");
                  const hostB = document.getElementById("hostB");
                  const afterText = document.getElementById("after").firstChild;

                  const shadowA = hostA.attachShadow({ mode: "open" });
                  shadowA.innerHTML = "<p id=pA>alpha</p><div id=innerHost></div>";
                  const textA = shadowA.getElementById("pA").firstChild;
                  const innerHost = shadowA.getElementById("innerHost");
                  const innerShadow = innerHost.attachShadow({ mode: "closed" });
                  innerShadow.innerHTML = "<span id=in>inner</span>";
                  const innerText = innerShadow.getElementById("in").firstChild;

                  const shadowB = hostB.attachShadow({ mode: "closed" });
                  shadowB.innerHTML = "<p id=pB>omega</p>";
                  const textB = shadowB.getElementById("pB").firstChild;

                  const s = window.getSelection();
                  function check(ok, msg) { if (!ok) throw new Error(msg); }
                  function expectTypeError(fn, msg) {
                    try { fn(); throw new Error("expected TypeError: " + msg); }
                    catch (e) { if (!(e instanceof TypeError)) throw new Error(msg + ": got " + e); }
                  }

                  try {
                    // Empty selection & API metadata
                    check(Selection.prototype.getComposedRanges.length === 0, "length");
                    check(Array.isArray(s.getComposedRanges()) && s.getComposedRanges().length === 0, "empty");

                    // Light DOM selection
                    s.setBaseAndExtent(beforeText, 1, afterText, 3);
                    const light = s.getComposedRanges();
                    check(light.length === 1 && light[0] instanceof StaticRange && light[0] instanceof AbstractRange, "light StaticRange");
                    check(light[0].startContainer === beforeText && light[0].startOffset === 1 &&
                          light[0].endContainer === afterText && light[0].endOffset === 3 && !light[0].collapsed, "light bounds");

                    // Shadow selection via collapse + extend: rescoped on anchorNode/focusNode/getRangeAt(0)
                    s.collapse(textA, 1);
                    s.extend(textA, 4);
                    check(s.rangeCount === 1, "shadow rangeCount");
                    check(s.anchorNode === container && s.anchorOffset === 1, "rescoped anchor");
                    check(s.focusNode === container && s.focusOffset === 2, "rescoped focus");
                    const liveR = s.getRangeAt(0);
                    check(liveR.startContainer === container && liveR.startOffset === 1 &&
                          liveR.endContainer === container && liveR.endOffset === 2, "rescoped getRangeAt(0)");

                    const rescoped = s.getComposedRanges();
                    check(rescoped.length === 1 && rescoped[0].startContainer === container &&
                          rescoped[0].startOffset === 1 && rescoped[0].endContainer === container &&
                          rescoped[0].endOffset === 2, "unlisted shadow rescoped");

                    const exposed = s.getComposedRanges({ shadowRoots: [shadowA] });
                    check(exposed.length === 1 && exposed[0].startContainer === textA &&
                          exposed[0].startOffset === 1 && exposed[0].endContainer === textA &&
                          exposed[0].endOffset === 4 && !exposed[0].collapsed, "listed shadow exposed");

                    // Nested shadow roots: outerShadow alone rescopes innerHost; innerShadow exposes innerText
                    s.collapse(innerText, 2);
                    const nestNone = s.getComposedRanges()[0];
                    check(nestNone.startContainer === container && nestNone.startOffset === 1 &&
                          nestNone.endContainer === container && nestNone.endOffset === 2, "nested none");
                    const nestOuter = s.getComposedRanges({ shadowRoots: [shadowA] })[0];
                    check(nestOuter.startContainer === shadowA && nestOuter.startOffset === 1 &&
                          nestOuter.endContainer === shadowA && nestOuter.endOffset === 2, "nested outer only");
                    const nestInner = s.getComposedRanges({ shadowRoots: [innerShadow] })[0];
                    check(nestInner.startContainer === innerText && nestInner.startOffset === 2 &&
                          nestInner.endContainer === innerText && nestInner.endOffset === 2 &&
                          nestInner.collapsed, "nested inner exposed");

                    // Cross-shadow backward selection (shadowB -> shadowA) normalizes to shadowA -> shadowB
                    s.setBaseAndExtent(textB, 3, textA, 2);
                    check(s.direction === "backward", "cross-shadow backward direction");
                    const partial = s.getComposedRanges({ shadowRoots: [shadowA] })[0];
                    check(partial.startContainer === textA && partial.startOffset === 2 &&
                          partial.endContainer === container && partial.endOffset === 3, "partial shadowRoots");
                    const both = s.getComposedRanges({ shadowRoots: [shadowA, shadowB] })[0];
                    check(both.startContainer === textA && both.startOffset === 2 &&
                          both.endContainer === textB && both.endOffset === 3, "both shadowRoots");

                    // addRange inside a connected shadow tree
                    s.removeAllRanges();
                    const shadowRange = document.createRange();
                    shadowRange.setStart(textB, 1);
                    shadowRange.setEnd(textB, 4);
                    s.addRange(shadowRange);
                    const fromAdd = s.getComposedRanges({ shadowRoots: [shadowB] })[0];
                    check(fromAdd.startContainer === textB && fromAdd.startOffset === 1 &&
                          fromAdd.endContainer === textB && fromAdd.endOffset === 4, "addRange in shadow");

                    // Disconnected shadow host returns [] from getComposedRanges
                    const detachedHost = document.createElement("div");
                    const detachedShadow = detachedHost.attachShadow({ mode: "open" });
                    detachedShadow.innerHTML = "<span>gone</span>";
                    s.collapse(detachedShadow.firstChild.firstChild, 1);
                    // Selection must remain unchanged (still on textB)
                    check(s.getComposedRanges({ shadowRoots: [shadowB] })[0].startContainer === textB, "detached ignored");
                    hostB.remove();
                    check(s.getComposedRanges({ shadowRoots: [shadowB] }).length === 0, "removed host returns empty");

                    // Argument & brand validation
                    expectTypeError(() => Selection.prototype.getComposedRanges.call({}), "bad receiver");
                    expectTypeError(() => s.getComposedRanges(42), "primitive options");
                    expectTypeError(() => s.getComposedRanges({ shadowRoots: [document.body] }), "non-shadowRoot element");
                    expectTypeError(() => s.getComposedRanges({ shadowRoots: [document.createDocumentFragment()] }), "fragment not shadowRoot");

                    document.title = "ok";
                  } catch (e) {
                    document.title = String(e);
                  }
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }
}
