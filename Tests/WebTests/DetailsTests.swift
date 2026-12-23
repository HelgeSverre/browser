import DOM
import Foundation
import Graphics
import Layout
import Networking
import Testing

@testable import Web

@Suite struct DetailsTests {
    private let origin = URL(string: "https://example.test/")!

    private func drainDueTasks(on page: Page, session: BrowserSession, limit: Int = 10) async throws {
        for _ in 0..<limit {
            if try await page.runDueTask(session: session) == nil { break }
        }
    }

    @Test func closedDetailsHidesNonSummaryChildrenAndOrdersFirstSummaryFirstWhenOpen() async throws {
        let page = Page(
            html: """
                <style>
                  body { margin: 0; }
                  summary, p { display: block; height: 20px; margin: 0; }
                </style>
                <details id="closed">
                  <p id="before-closed">Hidden before</p>
                  <summary id="sum-closed">Toggle</summary>
                  <p id="after-closed">Hidden after</p>
                </details>
                <details id="opened" open>
                  <p id="before-open">Body before summary</p>
                  <summary id="sum-open">Heading</summary>
                  <p id="after-open">Body after summary</p>
                </details>
                """,
            url: origin
        )
        defer { page.close() }
        let viewport = CGSize(width: 300, height: 200)
        try await page.prepare(session: BrowserSession(), viewport: LayoutViewport(size: viewport))
        #expect(page.diagnostics.isEmpty)

        let layout = page.layout(viewport: viewport)
        func frame(_ id: String) -> CGRect? {
            page.document.descendants.first { $0["id"] == id }.flatMap { layout.frames[ObjectIdentifier($0)] }
        }

        // Closed details renders only its first <summary> child.
        #expect(frame("sum-closed") != nil)
        #expect(frame("before-closed") == nil)
        #expect(frame("after-closed") == nil)

        // Open details places its first <summary> child before other children in DOM order.
        let sumOpen = try #require(frame("sum-open"))
        let beforeOpen = try #require(frame("before-open"))
        let afterOpen = try #require(frame("after-open"))
        #expect(sumOpen.minY < beforeOpen.minY)
        #expect(beforeOpen.minY < afterOpen.minY)
    }

    @Test func summaryActivationTogglesOpenFiresToggleEventAndEnforcesExclusiveNameGroup() async throws {
        let page = Page(
            html: """
                <details id="d1" name="group">
                  <summary id="s1"><span id="inner">First</span> <a id="link" href="#x">Link</a></summary>
                  <div id="body1">One</div>
                </details>
                <details id="d2" name="group" open>
                  <summary id="s2">Second</summary>
                  <div id="body2">Two</div>
                </details>
                <script>
                  const d1 = document.getElementById("d1");
                  const d2 = document.getElementById("d2");
                  const events = [];
                  for (const el of [d1, d2]) {
                    el.addEventListener("toggle", e => {
                      events.push([el.id, el.open, e.bubbles, e.cancelable, e.oldState, e.newState].join(":"));
                      document.title = events.join("|");
                    });
                  }
                  window.checks = [
                    d1 instanceof HTMLDetailsElement,
                    d1.open === false,
                    d2.open === true,
                    d1.name === "group",
                  ];
                  // Clicking an interactive link inside <summary> must not toggle <details>.
                  document.getElementById("link").click();
                  window.checks.push(d1.open === false);
                  // Clicking a non-interactive descendant inside <summary> opens d1 and closes peer d2.
                  document.getElementById("inner").click();
                  window.checks.push(d1.open === true, d2.open === false);
                  // Setting .open programmatically closes d1.
                  d1.open = false;
                  window.checks.push(d1.open === false);
                  d1.setAttribute("data-checks", window.checks.every(Boolean) ? "ok" : window.checks.join(","));
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await drainDueTasks(on: page, session: session)
        #expect(page.diagnostics.isEmpty)

        let d1 = try #require(page.document.descendants.first { $0["id"] == "d1" })
        #expect(d1["data-checks"] == "ok")
        // d1 opened and closed in the same turn (coalesced to one toggle task); d2 closed.
        #expect(page.title.contains("d1:false:false:false:closed:closed"))
        #expect(page.title.contains("d2:false:false:false:open:closed"))

        // Verify clicking <summary> via user pointer input opens d1 and exposes #body1 in layout.
        let viewport = CGSize(width: 300, height: 200)
        let before = page.layout(viewport: viewport)
        let s1 = try #require(page.document.descendants.first { $0["id"] == "s1" })
        let body1 = try #require(page.document.descendants.first { $0["id"] == "body1" })
        #expect(before.frames[ObjectIdentifier(body1)] == nil)

        let s1Frame = try #require(before.frames[ObjectIdentifier(s1)])
        var mouse = MouseEventDetails()
        mouse.clientX = s1Frame.midX
        mouse.clientY = s1Frame.midY
        mouse.buttons = 1
        _ = try await page.runDueTask(
            session: session,
            input: DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(
                    .down,
                    target: ObjectIdentifier(s1),
                    focus: ObjectIdentifier(s1),
                    mouse: mouse
                )
            )
        )
        mouse.buttons = 0
        let update = try await page.runDueTask(
            session: session,
            input: DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(.up, target: ObjectIdentifier(s1), focus: ObjectIdentifier(s1), mouse: mouse)
            )
        )
        #expect(update?.needsLayout == true)
        let after = page.layout(viewport: viewport)
        #expect(after.frames[ObjectIdentifier(body1)] != nil)
    }
}
