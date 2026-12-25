import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite("Geometry rectangles")
struct DOMRectTests {
    @Test func workersConvertInputsAndRecomputeSignedBounds() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            const log = [];
            const rect = DOMRect.fromRect({
              get width() { log.push("w"); return "-4"; },
              get height() { log.push("h"); return -2; },
              get y() { log.push("y"); },
              get x() { log.push("x"); return 3; }
            });
            const copy = DOMRectReadOnly.fromRect(rect);
            copy.x = 0;
            rect.width = { valueOf() { rect.x = 6; return -5; } };
            const json = rect.toJSON();
            [typeof DOMRectList, typeof SVGRect, log.join(""), json.left, json.right, json.top,
              json.bottom, copy.left, copy.right, rect instanceof DOMRectReadOnly,
              Object.getPrototypeOf(DOMRect) === DOMRectReadOnly, new DOMRect(undefined, "2").y,
              Number.isNaN(new DOMRectReadOnly(Infinity, 0, -Infinity).right)].join("|")
            """
        )
        #expect(result == .value("undefined|undefined|hwxy|1|6|-2|0|-1|3|true|true|2|true"))
    }

    @Test func windowAliasAndClientRectsUseTheOriginalPrototypes() async throws {
        let page = Page(
            html: """
                <div style="width: 20px"></div>
                <script>
                  const constructor = window.DOMRect;
                  const alias = Object.getOwnPropertyDescriptor(window, "SVGRect");
                  window.DOMRect = null;
                  const element = document.querySelector("div");
                  const box = element.getBoundingClientRect();
                  box.width = -3;
                  const other = element.getClientRects()[0];
                  document.title = [alias?.value === constructor, alias?.enumerable,
                    Object.getPrototypeOf(box) === constructor.prototype, other instanceof DOMRectReadOnly,
                    box.right === box.x, other.width].join();
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 80, height: 80))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,false,true,true,true,20")
    }

    @Test func cloningAcrossRealmsSnapshotsInternalCoordinatesAndKeepsAliases() async throws {
        let sender = JSContext()
        let worker = DedicatedWorkerRuntime()
        defer {
            sender.invalidate()
            worker.terminate()
        }
        _ = RectangleInterfaces(sender)
        let input = try sender.evaluate(
            """
            const rect = new DOMRect(-0, 1, -2, NaN);
            Object.defineProperty(rect, "width", {get() { throw 1; }});
            [rect, rect, new DOMRectReadOnly(2)]
            """
        )
        let clone = try sender.serializeStructuredClone(input)
        try sender.evaluate("rect.y = 9")
        _ = await worker.run(
            """
            let result;
            onmessage = ({data: [a, alias, b]}) => {
              const y = a.y;
              a.y = 7;
              b.x = 0;
              result = [a === alias, a instanceof DOMRect, b instanceof DOMRectReadOnly, b instanceof DOMRect,
                Object.is(a.x, -0), y, alias.y, a.width, Number.isNaN(a.top), b.x].join();
            };
            """
        )
        worker.post(clone)
        #expect(await worker.run("result") == .value("true,true,true,false,true,1,7,-2,true,2"))
        #expect(try sender.evaluate("rect.y").description == "9")
    }

    @Test(arguments: [
        ("link.href = '/next'", true),
        ("link.style.width = '9px'", true),
        ("link.classList.add('wide')", true),
        ("link.className = 'wide'", true),
        ("link.dataset.wide = ''", true),
        ("link.firstChild.data = 'longer text'", true),
        ("link.textContent = 'longer text'", true),
        ("link.append(document.createElement('b'), 'more')", true),
        ("link.innerHTML = '<b>more</b>'", true),
        ("link.firstChild.remove()", true),
        ("parsed.body.className = 'wide'", true),
        ("shadow.firstChild.className = 'wide'", false),
        ("box.className = 'wide'", false),
        ("box.textContent = 'longer text'", false),
        ("link.append(box)", false),
        ("box.append(link)", false),
    ])
    func onlyChangesInTheDocumentDiscardItsMeasurements(change: String, keepsLayout: Bool) async throws {
        let session = BrowserSession()
        let page = Page(
            html: "<style>.wide, [data-wide] { width: 23px }</style><div id=box>text</div><p id=host></p>",
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 100, height: 100)))
        let context = try #require(try page.scriptRealm(using: session)).context
        _ = try context.evaluate(
            """
            const box = document.querySelector('#box'), link = document.createElement('a');
            link.textContent = 'text';
            const shadow = document.querySelector('#host').attachShadow({mode: 'open'});
            shadow.innerHTML = '<div></div>';
            const parsed = new DOMParser().parseFromString('<body>', 'text/html');
            box.offsetWidth;
            """
        )
        let geometry = try #require(page.clientGeometry)
        #expect(geometry.hasCurrentLayout)
        _ = try context.evaluate(change)
        #expect(geometry.hasCurrentLayout == keepsLayout)
        #expect(
            try context.evaluate(
                "link.className = 'wide'; link.style = 'display: block'; document.body.append(link); link.offsetWidth"
            ).description == "23"
        )
    }

    @Test func forcedLayoutTraceCountsRebuildsAndSkipsCacheHitsAndDetachedWrites() async throws {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let page = Page(
            html: "<div id=box style='width:10px;height:10px'>hello</div>",
            url: URL(string: "https://example.org/")!
        )
        page.forcedLayoutTrace = trace
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 200, height: 100)))
        let context = try #require(try page.scriptRealm(using: session)).context

        // Consecutive reads without intervening invalidation trigger only the initial rebuild.
        _ = try context.evaluate(
            """
            const box = document.querySelector('#box');
            box.offsetWidth + box.offsetHeight + box.clientWidth;
            """
        )
        #expect(trace.count == 1)
        #expect(trace.entries[0].reader == "box")
        #expect(!trace.entries[0].inPlaceTextReflow)

        // Detached mutations do not invalidate layout or record forced layouts.
        _ = try context.evaluate(
            """
            const detached = document.createElement('div');
            detached.style.width = '50px';
            detached.textContent = 'ignored';
            box.offsetWidth;
            """
        )
        #expect(trace.count == 1)

        // Alternating style writes and offsetWidth reads record one forced layout per cycle.
        _ = try context.evaluate(
            """
            for (let i = 1; i <= 5; i++) {
              box.style.width = (10 + i) + 'px';
              box.offsetWidth;
            }
            """
        )
        #expect(trace.count == 6)
        let styleEntries = trace.entries.dropFirst()
        #expect(styleEntries.allSatisfy { $0.triggers == ["style-attribute"] && $0.reader == "box" })
        #expect(styleEntries.allSatisfy { !$0.inPlaceTextReflow })

        // In-place text reflow records a text-reflow entry rather than a full rebuild.
        let boxNode = try #require(page.document.descendants.first { $0["id"] == "box" })
        let previousChildren = boxNode.children
        boxNode.domTextContent = "updated"
        page.clientGeometry?.invalidate(
            changingChildrenOf: boxNode,
            previous: previousChildren,
            reason: "child-list"
        )
        _ = try context.evaluate("box.offsetWidth;")
        #expect(trace.count == 7)
        #expect(trace.entries[6].inPlaceTextReflow)
        #expect(trace.entries[6].triggers == ["child-list"])
        let summary = trace.summary()
        #expect(summary.contains("Forced layouts: 7 (6 full, 1 text-reflow"))
        #expect(summary.contains("5x"))
        #expect(summary.contains("style-attribute -> box"))
        #expect(summary.contains("child-list -> box [text-reflow]"))
        #expect(ForcedLayoutTrace().summary() == "Forced layouts: 0 (0.00 ms)")
    }
}
