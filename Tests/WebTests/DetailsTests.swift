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

    @Test func detailsContentPseudoElementStylesOnlyOpenNonSummaryContent() async throws {
        let page = Page(
            html: """
                <style>
                  body { margin: 0; }
                  summary, p { display: block; height: 20px; margin: 0; }
                  details::details-content {
                    padding: 12px 16px;
                    border: 2px solid rgb(10, 20, 30);
                    background-color: rgb(220, 230, 240);
                    color: rgb(40, 50, 60);
                  }
                  div::details-content {
                    padding: 40px;
                    background-color: rgb(255, 0, 0);
                  }
                </style>
                <details id="opened" open>
                  <summary id="sum-open">Heading</summary>
                  <p id="body-open">Content</p>
                </details>
                <details id="closed">
                  <summary id="sum-closed">Heading</summary>
                  <p id="body-closed">Hidden</p>
                </details>
                <div id="plain">
                  <p id="plain-child">Regular div child</p>
                </div>
                <script>
                  const opened = document.getElementById("opened");
                  const cs = getComputedStyle(opened, "::details-content");
                  document.title = [cs.display, cs.paddingLeft, cs.backgroundColor, cs.color].join("|");
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let viewport = CGSize(width: 320, height: 300)
        try await page.prepare(session: BrowserSession(), viewport: LayoutViewport(size: viewport))
        #expect(page.diagnostics.isEmpty)

        #expect(page.title == "block|16px|rgb(220, 230, 240)|rgb(40, 50, 60)")

        let layout = page.layout(viewport: viewport)
        func frame(_ id: String) -> CGRect? {
            page.document.descendants.first { $0["id"] == id }.flatMap { layout.frames[ObjectIdentifier($0)] }
        }

        // Open details applies ::details-content padding + border to non-summary content, not to summary.
        let sumOpen = try #require(frame("sum-open"))
        let bodyOpen = try #require(frame("body-open"))
        #expect(sumOpen.minX == 0)
        #expect(bodyOpen.minX == 18)
        #expect(bodyOpen.minY == sumOpen.maxY + 14)

        // Painted output includes the ::details-content background fill around the body slot.
        let hasSlotBackground = layout.displayList.commands.contains { command in
            guard case .fill(let rect, let color, _) = command else { return false }
            let isSlotColor =
                abs(color.x - 220.0 / 255.0) < 0.02
                && abs(color.y - 230.0 / 255.0) < 0.02
                && abs(color.z - 240.0 / 255.0) < 0.02
            return isSlotColor && rect.contains(CGPoint(x: bodyOpen.midX, y: bodyOpen.midY))
        }
        #expect(hasSlotBackground)

        // Closed details continues hiding non-summary content.
        #expect(frame("sum-closed") != nil)
        #expect(frame("body-closed") == nil)

        // Non-<details> elements ignore ::details-content.
        let plainChild = try #require(frame("plain-child"))
        #expect(plainChild.minX == 0)
    }

    @Test func detailsContentDisplayNoneHidesBodyWhileOpenAndGetBoundingClientRectWorks() async throws {
        let page = Page(
            html: """
                <style>
                  body { margin: 0; }
                  summary, p { display: block; height: 20px; margin: 0; }
                  #hidden::details-content { display: none; }
                  #visible::details-content { padding-left: 10px; }
                </style>
                <details id="hidden" open>
                  <summary id="s-hidden">H</summary>
                  <p id="p-hidden">Hidden</p>
                </details>
                <details id="visible" open>
                  <summary id="s-visible">V</summary>
                  <p id="p-visible">Visible</p>
                </details>
                <script>
                  const rect = document.getElementById("p-visible").getBoundingClientRect();
                  document.title = [rect.left, rect.height].join(",");
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let viewport = CGSize(width: 320, height: 200)
        try await page.prepare(session: BrowserSession(), viewport: LayoutViewport(size: viewport))
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "10,20")

        let layout = page.layout(viewport: viewport)
        func frame(_ id: String) -> CGRect? {
            page.document.descendants.first { $0["id"] == id }.flatMap { layout.frames[ObjectIdentifier($0)] }
        }
        #expect(frame("s-hidden") != nil)
        #expect(frame("p-hidden") == nil)
        #expect(frame("p-visible")?.minX == 10)
    }

    @Test func detailsContentSurvivesResizeWithDisplayContentsAndPaintStyleUpdates() async throws {
        let page = Page(
            html: """
                <style>
                  body { margin: 0; color: rgb(0, 0, 0); }
                  summary, p { display: block; height: 20px; margin: 0; }
                  .wrap { display: contents; }
                  details::details-content {
                    padding: 12px;
                    background-color: rgb(210, 220, 230);
                  }
                </style>
                <details id="d" open>
                  <summary id="s">Toggle</summary>
                  <div class="wrap"><p id="inner">Kept across resize</p></div>
                </details>
                <script>
                  setTimeout(() => {
                    document.body.style.color = "rgb(10, 20, 30)";
                  }, 0);
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 320, height: 200))
        )
        #expect(page.diagnostics.isEmpty)

        func innerFrame(on layout: LayoutResult) -> CGRect? {
            page.document.descendants.first { $0["id"] == "inner" }.flatMap {
                layout.frames[ObjectIdentifier($0)]
            }
        }
        func hasSlotFill(on layout: LayoutResult, containing point: CGPoint) -> Bool {
            layout.displayList.commands.contains { command in
                guard case .fill(let rect, let color, _) = command else { return false }
                let matches =
                    abs(color.x - 210.0 / 255.0) < 0.02
                    && abs(color.y - 220.0 / 255.0) < 0.02
                    && abs(color.z - 230.0 / 255.0) < 0.02
                return matches && rect.contains(point)
            }
        }

        let initial = page.layout(viewport: CGSize(width: 320, height: 200))
        let initialInner = try #require(innerFrame(on: initial))
        #expect(initialInner.minX == 12)
        #expect(hasSlotFill(on: initial, containing: CGPoint(x: initialInner.midX, y: initialInner.midY)))

        // Viewport resize triggers reflow on flattened ::details-content wrapper.
        let resized = page.layout(viewport: CGSize(width: 240, height: 200))
        let resizedInner = try #require(innerFrame(on: resized))
        #expect(resizedInner.minX == 12)
        #expect(hasSlotFill(on: resized, containing: CGPoint(x: resizedInner.midX, y: resizedInner.midY)))

        // Paint-only inherited color update must keep ::details-content styles matched against <details>.
        let update = try await page.runDueTask(session: session)
        #expect(update != nil)
        let recolored = page.layout(viewport: CGSize(width: 240, height: 200))
        let recoloredInner = try #require(innerFrame(on: recolored))
        #expect(recoloredInner.minX == 12)
        #expect(
            hasSlotFill(on: recolored, containing: CGPoint(x: recoloredInner.midX, y: recoloredInner.midY))
        )
    }
}
