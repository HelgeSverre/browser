import Foundation
import Layout
import Networking
import Testing

@testable import Web

@Suite struct RangeTests {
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
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: viewport.map { LayoutViewport(size: $0) }
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "passed")
    }

    @Test func rangeAndStaticRangePrototypeHierarchyAndConstruction() async throws {
        try await check(
            "<p id=a>hello</p>",
            """
            const p = document.getElementById("a");
            const r1 = document.createRange();
            const r2 = new Range();
            check(r1 instanceof Range && r1 instanceof NodeRange && r1 instanceof AbstractRange, "Range hierarchy");
            check(r2 instanceof Range && r2.startContainer === document && r2.startOffset === 0, "Range constructor");
            check(r1.collapsed && r1.commonAncestorContainer === document, "initial collapsed state");
            check(Range.START_TO_START === 0 && Range.START_TO_END === 1 &&
              Range.END_TO_END === 2 && Range.END_TO_START === 3, "Range constants");
            check(r1.START_TO_START === 0 && r1.END_TO_START === 3, "prototype constants");

            const sr = new StaticRange({
              startContainer: p.firstChild, startOffset: 1,
              endContainer: p.firstChild, endOffset: 99
            });
            check(sr instanceof StaticRange && sr instanceof NodeRange && sr instanceof AbstractRange, "StaticRange hierarchy");
            check(!(sr instanceof Range), "StaticRange is not Range");
            check(sr.startContainer === p.firstChild && sr.startOffset === 1 && sr.endOffset === 99 && !sr.collapsed,
              "StaticRange allows out-of-bounds offsets");
            p.firstChild.data = "x";
            check(sr.endOffset === 99, "StaticRange does not track mutations");

            const attr = document.createAttribute("data-x");
            check(rejects("InvalidNodeTypeError", () => new StaticRange({
              startContainer: attr, startOffset: 0, endContainer: p, endOffset: 0
            })), "StaticRange rejects Attr");
            const doctype = document.implementation.createDocumentType("html", "", "");
            check(rejects("InvalidNodeTypeError", () => new StaticRange({
              startContainer: doctype, startOffset: 0, endContainer: p, endOffset: 0
            })), "StaticRange rejects DocumentType");
            check(rejects("TypeError", () => new AbstractRange()), "AbstractRange non-constructible");
            check(rejects("TypeError", () => new NodeRange()), "NodeRange non-constructible");
            check(rejects("TypeError", () => new StaticRange({})), "StaticRange requires dictionary fields");
            """
        )
    }

    @Test func boundarySettersComparisonsAndContainment() async throws {
        try await check(
            "<div id=d><span>alpha</span><b>beta</b><i>gamma</i></div>",
            """
            const d = document.getElementById("d");
            const [s, b, i] = d.children;
            const r = document.createRange();
            r.selectNode(b);
            check(r.startContainer === d && r.startOffset === 1 && r.endContainer === d && r.endOffset === 2, "selectNode");
            check(r.toString() === "beta" && r.commonAncestorContainer === d, "selectNode text");
            check(r.intersectsNode(b) && !r.intersectsNode(s) && !r.intersectsNode(i), "intersectsNode");

            r.setStart(s.firstChild, 2);
            r.setEnd(i.firstChild, 3);
            check(r.toString() === "phabetagam", "cross-element toString");
            check(r.commonAncestorContainer === d, "commonAncestorContainer");
            check(r.comparePoint(s.firstChild, 1) === -1 && r.comparePoint(s.firstChild, 2) === 0 &&
              r.comparePoint(b.firstChild, 2) === 0 && r.comparePoint(i.firstChild, 4) === 1, "comparePoint");
            check(r.isPointInRange(b.firstChild, 0) && !r.isPointInRange(s.firstChild, 0), "isPointInRange");
            check(r.intersectsNode(s) && r.intersectsNode(b) && r.intersectsNode(i), "partial intersection");

            const r2 = r.cloneRange();
            check(r2 !== r && r.compareBoundaryPoints(Range.START_TO_START, r2) === 0, "cloneRange equal");
            r2.collapse(true);
            check(r2.collapsed && r.compareBoundaryPoints(Range.END_TO_START, r2) === 0 &&
              r.compareBoundaryPoints(Range.START_TO_END, r2) === 1, "compareBoundaryPoints");

            // Setting start past end collapses to the new start.
            r2.setStartAfter(i);
            check(r2.collapsed && r2.startContainer === d && r2.startOffset === 3, "setStartAfter collapses");
            r2.setEndBefore(s);
            check(r2.collapsed && r2.startContainer === d && r2.startOffset === 0, "setEndBefore collapses");

            const detached = document.createElement("div");
            check(rejects("InvalidNodeTypeError", () => r.selectNode(detached)), "selectNode requires parent");
            check(rejects("IndexSizeError", () => r.setStart(s.firstChild, 6)), "offset out of range");
            check(rejects("NotSupportedError", () => r.compareBoundaryPoints(99, r2)), "invalid how");
            const other = document.createRange();
            other.selectNodeContents(detached);
            check(rejects("WrongDocumentError", () => r.compareBoundaryPoints(0, other)), "different roots");
            check(!r.isPointInRange(detached, 0) && !r.intersectsNode(detached), "different roots false");
            r.detach();
            check(r.toString() === "phabetagam", "detach is a no-op");
            """
        )
    }

    @Test func liveMutationUpdatesAcrossInsertRemoveReplaceSplitAndNormalize() async throws {
        try await check(
            "<div id=box><em>1</em><p>abcdef</p><span>2</span></div>",
            """
            const box = document.getElementById("box");
            const p = box.children[1];
            const text = p.firstChild;

            // Insertion and removal on parent container.
            const rParent = document.createRange();
            rParent.setStart(box, 1);
            rParent.setEnd(box, 2);
            box.insertBefore(document.createElement("u"), box.firstChild);
            check(rParent.startOffset === 2 && rParent.endOffset === 3, "insert before shifts offsets");
            box.removeChild(box.firstChild);
            check(rParent.startOffset === 1 && rParent.endOffset === 2, "remove before decrements offsets");

            // Removing an ancestor containing a range boundary moves it to the parent.
            const rInner = document.createRange();
            rInner.setStart(text, 2);
            rInner.setEnd(text, 5);
            box.removeChild(p);
            check(rInner.startContainer === box && rInner.startOffset === 1 &&
              rInner.endContainer === box && rInner.endOffset === 1 && rInner.collapsed, "remove ancestor collapses");

            // CharacterData edits: insertData, deleteData, replaceData.
            box.appendChild(p);
            const rText = document.createRange();
            rText.setStart(text, 2);
            rText.setEnd(text, 5);
            text.insertData(1, "XX");
            check(rText.startOffset === 4 && rText.endOffset === 7 && rText.toString() === "cde", "insertData shifts");
            text.deleteData(1, 2);
            check(rText.startOffset === 2 && rText.endOffset === 5 && rText.toString() === "cde", "deleteData shifts");
            text.replaceData(1, 3, "!");
            check(rText.startOffset === 1 && rText.endOffset === 3 && rText.toString() === "!e", "replaceData clamps and shifts");

            // splitText moves offsets beyond split point into the new sibling node.
            text.data = "hello world";
            const rSplit = document.createRange();
            rSplit.setStart(text, 3);
            rSplit.setEnd(text, 9);
            const tail = text.splitText(5);
            check(rSplit.startContainer === text && rSplit.startOffset === 3 &&
              rSplit.endContainer === tail && rSplit.endOffset === 4 && rSplit.toString() === "lo wor", "splitText");

            // normalize merges adjacent text nodes and preserves range text.
            p.normalize();
            check(rSplit.startContainer === text && rSplit.startOffset === 3 &&
              rSplit.endContainer === text && rSplit.endOffset === 9 && rSplit.toString() === "lo wor", "normalize");
            """
        )
    }

    @Test func deleteExtractCloneInsertAndSurroundContents() async throws {
        try await check(
            "<div id=c><p>one <b>two</b> three</p></div>",
            """
            const c = document.getElementById("c");
            const p = c.firstChild;

            // cloneContents leaves DOM untouched.
            const r = document.createRange();
            r.setStart(p.firstChild, 2);
            r.setEnd(p.lastChild, 4);
            const cloned = r.cloneContents();
            check(cloned.textContent === "e two thr" && p.textContent === "one two three", "cloneContents");

            // extractContents removes and returns partial/contained structure.
            const extracted = r.extractContents();
            check(extracted.textContent === "e two thr" && p.textContent === "onee" && r.collapsed, "extractContents");
            check(extracted.querySelector("b").textContent === "two", "extractContents keeps element");

            // insertNode splits a Text node and expands a collapsed range around the inserted node.
            const rIns = document.createRange();
            rIns.setStart(p.firstChild, 1);
            rIns.collapse(true);
            const mark = document.createElement("mark");
            mark.textContent = "!";
            rIns.insertNode(mark);
            check(p.textContent === "o!nee" && rIns.toString() === "!", "insertNode into text");

            // deleteContents removes selected slice across nodes.
            // p currently has ["o", <mark>!</mark>, "n", "ee"].
            const rDel = document.createRange();
            rDel.setStart(p.firstChild, 0);
            rDel.setEnd(p.lastChild, 1);
            rDel.deleteContents();
            check(p.textContent === "e" && rDel.collapsed, "deleteContents");

            // surroundContents wraps a clean selection and rejects partial elements.
            p.innerHTML = "hello <em>world</em>!";
            const rSur = document.createRange();
            rSur.selectNode(p.querySelector("em"));
            const wrapper = document.createElement("strong");
            rSur.surroundContents(wrapper);
            check(p.innerHTML === "hello <strong><em>world</em></strong>!", "surroundContents");

            const rPartial = document.createRange();
            rPartial.setStart(p.firstChild, 2);
            rPartial.setEnd(p.querySelector("em").firstChild, 2);
            check(rejects("InvalidStateError", () => rPartial.surroundContents(document.createElement("span"))),
              "surroundContents rejects partial non-Text");
            """
        )
    }

    @Test func documentLevelBoundariesAcceptCommentsAndRejectInvalidChildren() async throws {
        try await check(
            "",
            """
            const doc = document.implementation.createHTMLDocument("t");
            const c = doc.createComment("c");
            const r = doc.createRange();
            r.setStart(doc, 0);
            r.collapse(true);
            r.insertNode(c);
            check(doc.firstChild === c && r.startContainer === doc && r.endOffset === 1, "comment inserted at document start");
            r.setEnd(doc, 2);
            check(rejects("HierarchyRequestError", () => r.insertNode(doc.createElement("b"))), "second element");
            const cc = doc.createComment("abc");
            doc.body.append(cc, doc.createComment("def"));
            r.setStart(cc, 1);
            r.setEnd(cc.nextSibling, 2);
            check(rejects("InvalidStateError", () => r.surroundContents(doc.createElement("a"))), "partial comments");
            check(r.toString() === "", "comments contribute no text");
            r.selectNodeContents(doc);
            check(r.toString() === "t", "only the title text");
            """
        )
    }

    @Test func trailingWhitespaceAfterRootElementStaysOutOfTheDocumentRange() async throws {
        try await check(
            "",
            """
            const doc = new DOMParser().parseFromString("<!DOCTYPE html><html><body>Hi</body></html>\\n", "text/html");
            check([...doc.childNodes].every(n => n.nodeType !== 3), "no Text child of Document");
            const r = doc.createRange();
            r.selectNodeContents(doc);
            check(r.toString() === "Hi\\n", "whitespace is body text: " + JSON.stringify(r.toString()));
            r.setStart(doc, 0);
            r.collapse(true);
            r.insertNode(doc.createComment("x"));
            check(doc.firstChild.nodeType === 8, "comment inserted before doctype");
            """
        )
    }

    @Test func contextualFragmentAndClientRects() async throws {
        try await check(
            "<style>#box { width: 120px; height: 40px; }</style><div id=box>sample</div>",
            """
            const box = document.getElementById("box");
            const r = document.createRange();
            r.selectNode(box);
            const rect = r.getBoundingClientRect();
            const rects = r.getClientRects();
            check(rect instanceof DOMRect && rect.width === 120 && rect.height === 40, "getBoundingClientRect");
            check(rects instanceof DOMRectList && rects.length >= 1, "getClientRects");

            const frag = r.createContextualFragment("<span class=k>hi</span><!--c-->");
            check(frag instanceof DocumentFragment && frag.firstChild.tagName === "SPAN" &&
              frag.firstChild.textContent === "hi", "createContextualFragment");

            // Detached range returns empty rects.
            const det = document.createRange();
            const orphan = document.createElement("div");
            det.selectNodeContents(orphan);
            check(det.getClientRects().length === 0 && det.getBoundingClientRect().width === 0, "detached rects");
            """,
            viewport: CGSize(width: 400, height: 300)
        )
    }

    @Test func textRangeRectsFollowGlyphFragmentsAndScrolling() async throws {
        try await check(
            """
            <style>
              body { margin: 0; }
              #line { font: 20px monospace; }
              #rtl { direction: rtl; font: 20px monospace; }
              #unselectable { font: 20px monospace; user-select: none; }
              #scroller { width: 70px; height: 30px; overflow: auto; }
              #lines { font: 20px monospace; line-height: 20px; white-space: pre; }
            </style>
            <p id=line>abcdefgh</p>
            <p id=rtl>אבגד</p>
            <p id=unselectable>abcdefgh</p>
            <div id=scroller><div id=lines>aa&#10;bb&#10;cc</div></div>
            """,
            """
            const line = document.getElementById("line");
            const single = document.createRange();
            single.setStart(line.firstChild, 1);
            single.setEnd(line.firstChild, 3);
            const whole = line.getBoundingClientRect();
            const fragment = single.getBoundingClientRect();
            check(fragment.x > whole.x + 1 && fragment.width > 0 && fragment.width < whole.width / 2,
              "single text fragment: " + [whole.x, whole.width, fragment.x, fragment.width]);
            const highlight = new Highlight(single);
            CSS.highlights.set("fragment", highlight);
            const midpoint = CSS.highlights.highlightsFromPoint(
              fragment.x + fragment.width / 2, fragment.y + fragment.height / 2);
            check(midpoint.length === 1 && midpoint[0].highlight === highlight && midpoint[0].ranges[0] === single,
              "highlight midpoint");
            CSS.highlights.clear();

            const rtl = document.getElementById("rtl").firstChild;
            const rtlRange = document.createRange();
            rtlRange.selectNodeContents(rtl);
            const rtlRect = rtlRange.getBoundingClientRect();
            check(rtlRange.getClientRects().length === 1 && rtlRect.width > 0,
              "full right-to-left text fragment: " + rtlRect.width);

            const unselectable = document.getElementById("unselectable");
            const unselectableRange = document.createRange();
            unselectableRange.setStart(unselectable.firstChild, 1);
            unselectableRange.setEnd(unselectable.firstChild, 3);
            const unselectableRect = unselectableRange.getBoundingClientRect();
            const unselectableBox = unselectable.getBoundingClientRect();
            check(unselectableRect.x > unselectableBox.x + 1 && unselectableRect.width < unselectableBox.width / 2,
              "unselectable text fragment: " + [unselectableRect.x, unselectableRect.width]);

            const scroller = document.getElementById("scroller");
            const text = document.getElementById("lines").firstChild;
            const wrapped = document.createRange();
            wrapped.setStart(text, 0);
            wrapped.setEnd(text, text.length);
            const allLines = wrapped.getClientRects();
            check(allLines.length >= 3, "one rect per text line: " + allLines.length);

            const secondLine = document.createRange();
            secondLine.setStart(text, 3);
            secondLine.setEnd(text, 5);
            const before = secondLine.getBoundingClientRect();
            check(secondLine.getClientRects().length === 1 && Math.abs(before.width - fragment.width) < 1, "second line offsets");
            scroller.scrollTop = 18;
            const after = secondLine.getBoundingClientRect();
            check(after.y < before.y && after.width > 0, "scrolled text fragment: " + [before.y, after.y]);
            """,
            viewport: CGSize(width: 320, height: 160)
        )
    }

    @Test func transformsMoveClientRectsOfTheBoxItsChildrenAndRanges() async throws {
        try await check(
            """
            <style>
              body { margin: 0 }
              #box { position: absolute; left: 100px; top: 100px; width: 40px; height: 20px }
              #child { position: absolute; left: 10px; top: 0; width: 10px; height: 10px }
            </style>
            <div id=box><div id=child></div></div>
            """,
            """
            const box = document.getElementById("box"), child = document.getElementById("child");
            const range = document.createRange();
            range.selectNode(child);
            const read = r => [r.x, r.y, r.width, r.height].map(Math.round).join();
            // The transform origin is (120, 110). The child is up to 10 pixels left of and above it.
            const cases = [
              ["transform: rotate(90deg)", "110,90,20,40", "120,100,10,10"],
              ["rotate: 90deg", "110,90,20,40", "120,100,10,10"],
              ["transform: scale(.5)", "110,105,20,10", "115,105,5,5"],
              ["scale: .5", "110,105,20,10", "115,105,5,5"],
              ["transform: matrix(2, 0, 0, 1, 10, 0)", "90,100,80,20", "110,100,20,10"],
              ["rotate: 90deg; scale: .5", "115,100,10,20", "120,105,5,5"],
              ["transform: rotate(90deg); transform-origin: 0 0", "80,100,20,40", "90,110,10,10"],
              ["", "100,100,40,20", "110,100,10,10"],
            ];
            for (const [style, outer, inner] of cases) {
              box.style.cssText = style;
              const found = [
                box.getBoundingClientRect(), box.getClientRects()[0], child.getBoundingClientRect(),
                range.getBoundingClientRect(), range.getClientRects()[0]
              ].map(read).join("|");
              check(found === [outer, outer, inner, inner, inner].join("|"), style + ": " + found);
              check(box.offsetWidth === 40 && child.offsetLeft === 10, "layout size " + style);
            }
            """,
            viewport: CGSize(width: 400, height: 300)
        )
    }

    @Test func measureTextReusesCachedLayoutAndInvalidatesOnMutation() async throws {
        var rebuildCalls = 0
        let nilViewport = ClientGeometry(viewport: nil) { _ in
            rebuildCalls += 1
            return nil
        }
        var measuredInitialViewport = false
        nilViewport.measureInitialViewport = { measuredInitialViewport = true }
        let nilResult: Int? = nilViewport.measureText { _, _ in 1 }
        #expect(nilResult == nil)
        #expect(rebuildCalls == 0)
        #expect(!measuredInitialViewport)

        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let page = Page(
            html: """
                <!doctype html>
                <style>
                  body { margin: 0; font: 16px/20px Helvetica; }
                  p { margin: 0; }
                </style>
                <p id=p>Sample text for range measurement</p>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        page.forcedLayoutTrace = trace
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 400, height: 200)))
        let context = try #require(try page.scriptRealm(using: session)).context

        let initial = try context.evaluate(
            """
            (function() {
              const p = document.getElementById('p');
              window.__p = p;
              const range = document.createRange();
              window.__range = range;
              range.setStart(p.firstChild, 0);
              range.setEnd(p.firstChild, 11);
              const first = range.getClientRects()[0];
              const second = range.getClientRects()[0];
              const firstBounds = range.getBoundingClientRect();
              const secondBounds = range.getBoundingClientRect();
              const width = p.offsetWidth;
              if (!first || first.width <= 0 || first.width !== second.width || firstBounds.width !== secondBounds.width) {
                  throw new Error('inconsistent repeated range rects');
              }
              if (width !== 400) throw new Error('unexpected width ' + width);
              return [firstBounds.width, firstBounds.height].join(',');
            })()
            """
        ).description
        let initialParts = initial.split(separator: ",").compactMap { Double($0) }
        try #require(initialParts.count == 2, Comment(rawValue: initial))
        #expect(trace.entries.map(\.kind) == [.full])
        #expect(trace.entries.map(\.reader) == ["measureText"])

        // Style mutation invalidates the cached measurement and updates measured geometry.
        let resized = try context.evaluate(
            """
            (function() {
              const p = window.__p, range = window.__range;
              p.style.fontSize = '32px';
              p.style.lineHeight = '40px';
              const bigger = range.getBoundingClientRect();
              return [bigger.width, bigger.height].join(',');
            })()
            """
        ).description
        let resizedParts = resized.split(separator: ",").compactMap { Double($0) }
        try #require(resizedParts.count == 2, Comment(rawValue: resized))
        #expect(resizedParts[0] > initialParts[0])
        #expect(resizedParts[1] > initialParts[1])
        #expect(trace.entries.count == 2)

        // DOM text mutation invalidates the cached measurement and reflects the new text.
        let updated = try context.evaluate(
            """
            (function() {
              const p = window.__p, range = window.__range;
              p.textContent = 'Hi';
              range.setStart(p.firstChild, 0);
              range.setEnd(p.firstChild, 2);
              return String(range.getBoundingClientRect().width);
            })()
            """
        ).description
        let updatedWidth = try #require(Double(updated), Comment(rawValue: updated))
        #expect(updatedWidth > 0)
        #expect(updatedWidth < resizedParts[0])
        #expect(trace.entries.count == 3)
    }

    @Test func rangePartitionHandlesDirectSlicesNestedPartialsAndDoctype() async throws {
        try await check(
            "<div id=wide></div>",
            """
            const wide = document.getElementById("wide");
            for (let i = 0; i < 40; i++) {
              const el = document.createElement("span");
              el.setAttribute("data-i", String(i));
              el.textContent = "n" + i;
              wide.appendChild(el);
            }

            // Direct child slice inside a wide container.
            const slice = document.createRange();
            slice.setStart(wide, 10);
            slice.setEnd(wide, 25);
            const cloned = slice.cloneContents();
            check(cloned.childNodes.length === 15, "direct clone count");
            check(cloned.firstChild.getAttribute("data-i") === "10", "direct clone first");
            check(cloned.lastChild.getAttribute("data-i") === "24", "direct clone last");
            check(wide.childNodes.length === 40, "direct clone leaves source intact");

            // Nested partial elements on both boundaries with middle siblings.
            const box = document.createElement("div");
            box.innerHTML = "<p><b>alpha</b></p><span>mid</span><p><i>omega</i></p>";
            document.body.appendChild(box);
            const nested = document.createRange();
            nested.setStart(box.firstChild.firstChild.firstChild, 2);
            nested.setEnd(box.lastChild.firstChild.firstChild, 3);
            const nestedClone = nested.cloneContents();
            check(nestedClone.childNodes.length === 3, "nested clone count");
            check(nestedClone.textContent === "phamidome", "nested clone text: " + nestedClone.textContent);

            const extracted = nested.extractContents();
            check(extracted.textContent === "phamidome", "nested extract text: " + extracted.textContent);
            check(box.textContent === "alga", "source after extract: " + box.textContent);
            check(nested.collapsed, "extract collapses range");

            // deleteContents across direct slice and nested partial elements.
            const delBox = document.createElement("div");
            delBox.innerHTML = "<p>start</p><span>drop1</span><span>drop2</span><p>finish</p>";
            document.body.appendChild(delBox);
            const del = document.createRange();
            del.setStart(delBox.firstChild.firstChild, 2);
            del.setEnd(delBox.lastChild.firstChild, 3);
            del.deleteContents();
            check(delBox.textContent === "stish", "deleteContents text: " + delBox.textContent);
            check(delBox.childNodes.length === 2, "deleteContents removed middle siblings");

            // Doctype inside contained slice throws HierarchyRequestError.
            const xdoc = document.implementation.createDocument(
              null,
              "root",
              document.implementation.createDocumentType("root", "", "")
            );
            const docRange = xdoc.createRange();
            docRange.selectNodeContents(xdoc);
            let cloneErr = null;
            try { docRange.cloneContents(); } catch (e) { cloneErr = e.name; }
            check(cloneErr === "HierarchyRequestError", "clone doctype throws: " + cloneErr);
            let extractErr = null;
            try { docRange.extractContents(); } catch (e) { extractErr = e.name; }
            check(extractErr === "HierarchyRequestError", "extract doctype throws: " + extractErr);
            """
        )
    }
}
