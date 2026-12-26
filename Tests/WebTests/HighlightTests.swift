import Foundation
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
}
