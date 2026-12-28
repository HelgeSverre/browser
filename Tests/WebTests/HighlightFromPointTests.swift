import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite struct HighlightFromPointTests {
    private let origin = URL(string: "https://example.test/")!

    @Test func returnsHitRangesInPriorityAndReverseRegistrationOrder() async throws {
        let page = Page(
            html: """
                <style>body { margin: 0; } p { margin: 0; }</style>
                <p id=text>alpha</p>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session, viewport: .init(size: .init(width: 200, height: 100)))
        let context = try #require(try page.scriptRealm(using: session)).context

        let outcome = try context.evaluate(
            """
            const text = document.getElementById('text').firstChild;
            const live = document.createRange();
            live.setStart(text, 0);
            live.setEnd(text, 1);
            const stat = new StaticRange({
              startContainer: text, startOffset: 0, endContainer: text, endOffset: 1,
            });
            const top = new StaticRange({
              startContainer: text, startOffset: 0, endContainer: text, endOffset: 1,
            });
            const lowLive = new Highlight(live);
            const lowStatic = new Highlight(stat);
            const highStatic = new Highlight(top);
            highStatic.priority = 3;
            CSS.highlights.set('live', lowLive);
            CSS.highlights.set('static', lowStatic);
            CSS.highlights.set('top', highStatic);
            const rect = live.getClientRects()[0];
            const hits = CSS.highlights.highlightsFromPoint(rect.x + 1, rect.y + rect.height / 2);
            hits.map(({highlight, ranges}) => [
              highlight === highStatic ? 'top' : highlight === lowStatic ? 'static' : 'live',
              ranges.map(range => range === top ? 'top' : range === stat ? 'static' : 'live').join(','),
            ].join(':')).join('|');
            """
        ).description

        #expect(outcome == "top:top|static:static|live:live")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func ignoresOutOfViewAndInvalidRangesAndHonorsShadowRoots() async throws {
        let page = Page(
            html: """
                <style>body { margin: 0; } p { margin: 0; }</style>
                <p id=light>alpha</p><div id=host></div>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session, viewport: .init(size: .init(width: 200, height: 100)))
        let context = try #require(try page.scriptRealm(using: session)).context

        let outcome = try context.evaluate(
            """
            const lightText = document.getElementById('light').firstChild;
            const live = document.createRange();
            live.setStart(lightText, 0);
            live.setEnd(lightText, 1);
            const collapsed = document.createRange();
            collapsed.setStart(lightText, 0);
            collapsed.setEnd(lightText, 0);
            const detached = document.createTextNode('z');
            const stale = new StaticRange({
              startContainer: detached, startOffset: 0, endContainer: detached, endOffset: 1,
            });
            const outOfBounds = new StaticRange({
              startContainer: lightText, startOffset: 0, endContainer: lightText, endOffset: 99,
            });
            const host = document.getElementById('host');
            const shadow = host.attachShadow({mode: 'open'});
            shadow.innerHTML = '<span>beta</span>';
            const shadowText = shadow.firstChild.firstChild;
            const shadowRange = document.createRange();
            shadowRange.setStart(shadowText, 0);
            shadowRange.setEnd(shadowText, 1);
            const lightHighlight = new Highlight(live, collapsed, stale, outOfBounds);
            const shadowHighlight = new Highlight(shadowRange);
            CSS.highlights.set('light', lightHighlight);
            CSS.highlights.set('shadow', shadowHighlight);
            const rect = live.getClientRects()[0];
            const x = rect.x + 1;
            const y = rect.y + rect.height / 2;
            const outside = CSS.highlights.highlightsFromPoint(-1, y).length === 0 &&
              CSS.highlights.highlightsFromPoint(200, y).length === 0;
            const light = CSS.highlights.highlightsFromPoint(x, y);
            const lightOnly = light.length === 1 && light[0].highlight === lightHighlight &&
              light[0].ranges.length === 1 && light[0].ranges[0] === live;
            const shadowRect = shadow.firstChild.getBoundingClientRect();
            const sx = shadowRect.x + 1;
            const sy = shadowRect.y + shadowRect.height / 2;
            const hidden = CSS.highlights.highlightsFromPoint(sx, sy).length === 0;
            const exposed = CSS.highlights.highlightsFromPoint(sx, sy, {shadowRoots: [shadow]});
            let invalidOptions = false;
            try { CSS.highlights.highlightsFromPoint(sx, sy, {shadowRoots: [document.body]}); }
            catch (error) { invalidOptions = error.name === 'TypeError'; }
            [outside, lightOnly, hidden, exposed.length === 1 && exposed[0].highlight === shadowHighlight &&
              exposed[0].ranges[0] === shadowRange, invalidOptions].join('|');
            """
        ).description

        #expect(outcome == "true|true|true|true|true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func rejectsNonFiniteCoordinates() async throws {
        let page = Page(html: "<p>alpha</p>", url: origin)
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session, viewport: .init(size: .init(width: 200, height: 100)))
        let context = try #require(try page.scriptRealm(using: session)).context

        let outcome = try context.evaluate(
            """
            try { CSS.highlights.highlightsFromPoint(Infinity, 0); 'no error'; }
            catch (error) { error.name; }
            """
        ).description
        #expect(outcome == "TypeError")
        #expect(page.diagnostics.isEmpty)
    }
}
