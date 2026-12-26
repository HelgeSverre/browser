import CoreGraphics
import DOM
import Foundation
import Graphics
import Layout
import Networking
import Testing

@testable import Web

@Suite struct HighlightTests {
    private let origin = URL(string: "https://example.test/")!

    @Test func highlightSetOperationsPropertiesAndIteration() async throws {
        let page = Page(
            html: """
                <p id="a">alpha</p><p id="b">beta</p>
                <script>
                  const a = document.getElementById("a").firstChild;
                  const b = document.getElementById("b").firstChild;
                  const r1 = document.createRange();
                  r1.setStart(a, 0);
                  r1.setEnd(a, 3);
                  const r2 = new StaticRange({
                    startContainer: b,
                    startOffset: 0,
                    endContainer: b,
                    endOffset: 2,
                  });
                  const h = new Highlight(r1, r2, r1);
                  const errors = [];
                  for (const bad of [null, undefined, {}, "text", 42, a]) {
                    try { new Highlight(bad); errors.push("ctor-ok"); }
                    catch (e) { errors.push(e.name); }
                  }
                  try { h.add({}); errors.push("add-ok"); } catch (e) { errors.push(e.name); }
                  try { h.has(1); errors.push("has-ok"); } catch (e) { errors.push(e.name); }
                  try { h.delete(null); errors.push("del-ok"); } catch (e) { errors.push(e.name); }
                  try { h.type = "invalid"; errors.push("type-ok"); } catch (e) { errors.push(e.name); }

                  const init = [h.size, h.priority, h.type, h.has(r1), h.has(r2)];
                  h.priority = 5.9;
                  h.type = "spelling-error";
                  const updated = [h.priority, h.type];
                  h.type = "grammar-error";
                  const grammar = h.type;

                  const iterated = [...h].length;
                  const keysMatch = h.keys === h.values;
                  const entryCount = [...h.entries()].filter(p => p[0] === p[1]).length;
                  const seen = [];
                  const ctx = { tag: "x" };
                  h.forEach(function (v, k, self) {
                    seen.push(v === k && self === h && this === ctx);
                  }, ctx);

                  const r3 = new Range();
                  const chained = h.add(r3) === h;
                  const deleted = [h.delete(r1), h.delete(r1), h.size, h.has(r1)];
                  h.clear();
                  document.title = JSON.stringify({
                    init, updated, grammar, iterated, keysMatch, entryCount,
                    seen, chained, deleted, cleared: h.size,
                    allTypeError: errors.every(n => n === "TypeError"),
                    errorCount: errors.length,
                  });
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        let data = try #require(page.title.data(using: .utf8))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["allTypeError"] as? Bool == true)
        #expect(json["errorCount"] as? Int == 10)
        #expect(json["keysMatch"] as? Bool == true)
        #expect(json["iterated"] as? Int == 2)
        #expect(json["entryCount"] as? Int == 2)
        #expect(json["seen"] as? [Bool] == [true, true])
        #expect(json["chained"] as? Bool == true)
        #expect(json["cleared"] as? Int == 0)
        #expect(json["grammar"] as? String == "grammar-error")
        let initArr = try #require(json["init"] as? [Any])
        #expect(initArr.count == 5)
        #expect(initArr[0] as? Int == 2)
        #expect(initArr[1] as? Int == 0)
        #expect(initArr[2] as? String == "highlight")
        #expect(initArr[3] as? Bool == true)
        #expect(initArr[4] as? Bool == true)
        let updated = try #require(json["updated"] as? [Any])
        #expect(updated[0] as? Int == 5)
        #expect(updated[1] as? String == "spelling-error")
        let deleted = try #require(json["deleted"] as? [Any])
        #expect(deleted[0] as? Bool == true)
        #expect(deleted[1] as? Bool == false)
        #expect(deleted[2] as? Int == 2)
        #expect(deleted[3] as? Bool == false)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func highlightRegistryMapOperationsAndValidation() async throws {
        let page = Page(
            html: """
                <script>
                  const reg = CSS.highlights;
                  const same = reg === CSS.highlights && reg instanceof HighlightRegistry;
                  const errors = [];
                  try { new HighlightRegistry(); errors.push("ctor-ok"); }
                  catch (e) { errors.push(e.name); }
                  try { reg.set("bad", {}); errors.push("set-ok"); }
                  catch (e) { errors.push(e.name); }

                  const h1 = new Highlight();
                  const h2 = new Highlight();
                  const h3 = new Highlight();
                  const chained = reg.set("first", h1).set(2, h2) === reg;
                  const getMissing = reg.get("missing") === undefined;
                  const getFirst = reg.get("first") === h1;
                  const getCoerced = reg.get("2") === h2 && reg.has(2);
                  reg.set("first", h3);
                  const replaced = reg.size === 2 && reg.get("first") === h3;
                  const keys = [...reg.keys()];
                  const vals = [...reg.values()].map(v => v === h3 ? "h3" : v === h2 ? "h2" : "other");
                  const pairs = [...reg].map(([k, v]) => k + ":" + (v === h3 ? "h3" : v === h2 ? "h2" : "other"));
                  const forEachLog = [];
                  const ctx = {};
                  reg.forEach(function (v, k, self) {
                    forEachLog.push(k + ":" + (v === h3 ? "h3" : "h2") + ":" + (self === reg) + ":" + (this === ctx));
                  }, ctx);
                  const deleted = [reg.delete("first"), reg.delete("first"), reg.size];
                  reg.clear();
                  document.title = JSON.stringify({
                    same, chained, getMissing, getFirst, getCoerced, replaced,
                    keys, vals, pairs, forEachLog, deleted, cleared: reg.size,
                    allTypeError: errors.every(n => n === "TypeError"),
                    errorCount: errors.length,
                  });
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        let data = try #require(page.title.data(using: .utf8))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["same"] as? Bool == true)
        #expect(json["chained"] as? Bool == true)
        #expect(json["getMissing"] as? Bool == true)
        #expect(json["getFirst"] as? Bool == true)
        #expect(json["getCoerced"] as? Bool == true)
        #expect(json["replaced"] as? Bool == true)
        #expect(json["keys"] as? [String] == ["first", "2"])
        #expect(json["vals"] as? [String] == ["h3", "h2"])
        #expect(json["pairs"] as? [String] == ["first:h3", "2:h2"])
        #expect(json["forEachLog"] as? [String] == ["first:h3:true:true", "2:h2:true:true"])
        let deleted = try #require(json["deleted"] as? [Any])
        #expect(deleted[0] as? Bool == true)
        #expect(deleted[1] as? Bool == false)
        #expect(deleted[2] as? Int == 1)
        #expect(json["cleared"] as? Int == 0)
        #expect(json["allTypeError"] as? Bool == true)
        #expect(json["errorCount"] as? Int == 2)
        #expect(page.diagnostics.isEmpty)
    }

    private func fillColors(in commands: [DrawCommand]) -> [Color] {
        var colors: [Color] = []
        for command in commands {
            switch command {
            case .fill(_, let color, _):
                colors.append(color)
            case .group(_, _, let children):
                colors.append(contentsOf: fillColors(in: children))
            default:
                break
            }
        }
        return colors
    }

    private func textColors(in commands: [DrawCommand], matching substring: String) -> [Color] {
        var colors: [Color] = []
        for command in commands {
            switch command {
            case .text(let text, _, let color, _, _) where text.contains(substring):
                colors.append(color)
            case .group(_, _, let children):
                colors.append(contentsOf: textColors(in: children, matching: substring))
            default:
                break
            }
        }
        return colors
    }

    private func click(_ id: String, on page: Page, session: BrowserSession) async throws -> Page.TaskUpdate?
    {
        let target = ObjectIdentifier(try #require(page.document.elementByID(.unicode(id))))
        var last: Page.TaskUpdate?
        for phase in [DocumentInput.PointerPhase.down, .up] {
            last = try await page.runDueTask(
                session: session,
                input: DocumentInput(
                    documentID: ObjectIdentifier(page.document),
                    action: .pointer(phase, target: target, focus: nil, mouse: .init())
                )
            )
        }
        return last
    }

    @Test func customHighlightsPaintLiveRangeStaticRangeAndElementEndpoints() async throws {
        let page = Page(
            html: """
                <style>
                  p { margin: 0; color: rgb(0, 0, 0); }
                  ::highlight(mark) { background-color: rgb(255, 255, 0); color: rgb(255, 0, 0); }
                  ::highlight(static) { background-color: rgb(0, 255, 0); }
                  ::highlight(elem) { background-color: rgb(0, 255, 255); }
                  ::selection { background-color: rgb(0, 0, 255); color: rgb(255, 255, 255); }
                </style>
                <p id="a">alpha</p>
                <p id="b">beta</p>
                <p id="c"><span>gamma</span></p>
                <script>
                  const aText = document.getElementById("a").firstChild;
                  const bText = document.getElementById("b").firstChild;
                  const cEl = document.getElementById("c");
                  const r1 = document.createRange();
                  r1.setStart(aText, 0);
                  r1.setEnd(aText, 3);
                  const r2 = new StaticRange({
                    startContainer: bText,
                    startOffset: 1,
                    endContainer: bText,
                    endOffset: 4,
                  });
                  const r3 = document.createRange();
                  r3.setStart(cEl, 0);
                  r3.setEnd(cEl, 1);
                  CSS.highlights.set("mark", new Highlight(r1));
                  CSS.highlights.set("static", new Highlight(r2));
                  CSS.highlights.set("elem", new Highlight(r3));
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())

        let viewport = CGSize(width: 320, height: 240)
        let yellow = Color(1, 1, 0, 1)
        let red = Color(1, 0, 0, 1)
        let green = Color(0, 1, 0, 1)
        let cyan = Color(0, 1, 1, 1)
        let blue = Color(0, 0, 1, 1)

        let commands = page.layout(viewport: viewport).displayList.commands
        let fills = fillColors(in: commands)
        #expect(fills.contains(yellow))
        #expect(fills.contains(green))
        #expect(fills.contains(cyan))
        #expect(textColors(in: commands, matching: "alpha").contains(red))

        // When painting with an active ::selection, provider highlights still paint beneath it.
        let layout = page.makeLayout(viewport: viewport)
        let sel = try #require(layout.selectAllText())
        let palette = SelectionPalette(foreground: Color(1, 1, 1, 1), background: blue)
        let combined = layout.paint(scroll: 0, selection: sel, palette: palette).displayList.commands
        let combinedFills = fillColors(in: combined)
        let yellowIdx = try #require(combinedFills.firstIndex(of: yellow))
        let blueIdx = try #require(combinedFills.firstIndex(of: blue))
        #expect(yellowIdx < blueIdx)
        #expect(combinedFills.contains(green))
        #expect(combinedFills.contains(cyan))
        #expect(page.diagnostics.isEmpty)
    }

    @Test func customHighlightMutationsRepaintWithoutReflowAndRespectPriority() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  p { margin: 0; color: rgb(0, 0, 0); }
                  ::highlight(base) { background-color: rgb(255, 0, 0); }
                  ::highlight(top) { background-color: rgb(0, 255, 255); }
                  ::selection { background-color: rgb(0, 0, 255); color: rgb(255, 255, 255); }
                </style>
                <p id="p">abcdef</p>
                <button id="raise"></button>
                <button id="remove"></button>
                <button id="clear"></button>
                <script>
                  const t = document.getElementById("p").firstChild;
                  const r = document.createRange();
                  r.setStart(t, 0);
                  r.setEnd(t, 6);
                  const base = new Highlight(r);
                  base.priority = 1;
                  const top = new Highlight(r);
                  top.priority = 0;
                  CSS.highlights.set("base", base);
                  CSS.highlights.set("top", top);
                  document.getElementById("raise").addEventListener("click", () => {
                    top.priority = 5;
                  });
                  document.getElementById("remove").addEventListener("click", () => {
                    CSS.highlights.delete("top");
                  });
                  document.getElementById("clear").addEventListener("click", () => {
                    CSS.highlights.clear();
                  });
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session)

        let viewport = CGSize(width: 320, height: 240)
        let layout = page.makeLayout(viewport: viewport)
        let red = Color(1, 0, 0, 1)
        let cyan = Color(0, 1, 1, 1)
        let blue = Color(0, 0, 1, 1)
        let palette = SelectionPalette(foreground: Color(1, 1, 1, 1), background: blue)

        // Initially top (priority 0) paints before base (priority 1).
        let initialFills = fillColors(in: layout.paint(scroll: 0).displayList.commands)
        #expect(try #require(initialFills.firstIndex(of: cyan)) < #require(initialFills.firstIndex(of: red)))

        // Raising top.priority = 5 requests repaint without reflow and reorders layers below ::selection.
        let raiseUpdate = try #require(try await click("raise", on: page, session: session))
        #expect(raiseUpdate.needsPaint)
        #expect(!raiseUpdate.needsLayout)
        let pText = try #require(page.document.elementByID(.unicode("p"))?.children.first)
        let sel = try #require(
            layout.textSelection(startContainer: pText, startOffset: 0, endContainer: pText, endOffset: 6)
        )
        let raisedFills = fillColors(
            in: layout.paint(scroll: 0, selection: sel, palette: palette).displayList.commands
        )
        let redIdx = try #require(raisedFills.firstIndex(of: red))
        let cyanIdx = try #require(raisedFills.firstIndex(of: cyan))
        let blueIdx = try #require(raisedFills.firstIndex(of: blue))
        #expect(redIdx < cyanIdx)
        #expect(cyanIdx < blueIdx)

        // Deleting "top" triggers repaint without reflow and removes cyan.
        let removeUpdate = try #require(try await click("remove", on: page, session: session))
        #expect(removeUpdate.needsPaint)
        #expect(!removeUpdate.needsLayout)
        let removedFills = fillColors(in: layout.paint(scroll: 0).displayList.commands)
        #expect(removedFills.contains(red))
        #expect(!removedFills.contains(cyan))

        // Clearing registry triggers repaint without reflow and removes remaining highlight.
        let clearUpdate = try #require(try await click("clear", on: page, session: session))
        #expect(clearUpdate.needsPaint)
        #expect(!clearUpdate.needsLayout)
        let clearedFills = fillColors(in: layout.paint(scroll: 0).displayList.commands)
        #expect(!clearedFills.contains(red))
        #expect(!clearedFills.contains(cyan))
        #expect(page.diagnostics.isEmpty)
    }

    @Test func invalidAndUnrenderedCustomHighlightRangesAreSkipped() async throws {
        let page = Page(
            html: """
                <style>
                  p { margin: 0; }
                  .hidden { display: none; }
                  ::highlight(valid) { background-color: rgb(255, 255, 0); }
                  ::highlight(bad) { background-color: rgb(255, 0, 0); }
                </style>
                <p id="ok">visible</p>
                <p id="hide" class="hidden">hidden</p>
                <script>
                  const okText = document.getElementById("ok").firstChild;
                  const hideText = document.getElementById("hide").firstChild;

                  const collapsed = document.createRange();
                  collapsed.setStart(okText, 2);
                  collapsed.setEnd(okText, 2);

                  const inverted = new StaticRange({
                    startContainer: okText,
                    startOffset: 5,
                    endContainer: okText,
                    endOffset: 1,
                  });

                  const outOfBounds = new StaticRange({
                    startContainer: okText,
                    startOffset: 0,
                    endContainer: okText,
                    endOffset: 99,
                  });

                  const otherDoc = document.implementation.createHTMLDocument("other");
                  otherDoc.body.textContent = "elsewhere";
                  const crossDoc = document.createRange();
                  crossDoc.setStart(otherDoc.body.firstChild, 0);
                  crossDoc.setEnd(otherDoc.body.firstChild, 4);

                  const detached = document.createElement("div");
                  detached.textContent = "orphan";
                  const disconnected = document.createRange();
                  disconnected.setStart(detached.firstChild, 0);
                  disconnected.setEnd(detached.firstChild, 3);

                  const unrendered = document.createRange();
                  unrendered.setStart(hideText, 0);
                  unrendered.setEnd(hideText, 4);

                  const valid = document.createRange();
                  valid.setStart(okText, 0);
                  valid.setEnd(okText, 4);

                  CSS.highlights.set("bad", new Highlight(
                    collapsed, inverted, outOfBounds, crossDoc, disconnected, unrendered
                  ));
                  CSS.highlights.set("valid", new Highlight(valid));
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())

        let fills = fillColors(
            in: page.layout(viewport: CGSize(width: 320, height: 240)).displayList.commands
        )
        #expect(fills.contains(Color(1, 1, 0, 1)))
        #expect(!fills.contains(Color(1, 0, 0, 1)))
        #expect(page.diagnostics.isEmpty)
    }
}
