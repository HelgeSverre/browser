import DOM
import Foundation
import Graphics
import JavaScript
import Layout
import Networking
import Testing

@testable import Web

@Suite("Text reflow retention")
struct TextReflowTests {
    @Test func textThatChangesEmptinessOrAutoDirectionRebuilds() async throws {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let page = Page(
            html: """
                <!doctype html><style>
                span:empty { display:block; width:80px }
                span:dir(rtl) { text-align:right }
                b { display:block; width:110px }
                span:empty + b { width:55px }
                </style><span id=empty>x</span><b>after</b><span id=direction dir=auto>a</span>
                """,
            url: URL(string: "https://example.test/")!
        )
        page.forcedLayoutTrace = trace
        defer { page.close() }
        let size = CGSize(width: 200, height: 100)
        try await page.prepare(session: session, viewport: .init(size: size))
        let initial = page.makeLayout(viewport: size)
        _ = initial.paint(scroll: 0)
        let context = try #require(try page.scriptRealm(using: session)).context

        _ = try context.evaluate(
            """
            document.querySelector('#empty').firstChild.data = '';
            document.querySelector('#empty').getBoundingClientRect().width;
            """
        )
        #expect(trace.entries.last?.kind == .full)
        let retainedEmpty = try #require(page.clientGeometry?.interactionLayout())
        let freshEmpty = page.buildLayout(viewport: size, scale: 1, scrollbarStyle: .overlay).paint(scroll: 0)
        assertMatchesFreshLayout(retainedEmpty, freshEmpty, document: page.document)
        let empty = try #require(page.document.descendants.first { $0["id"] == "empty" })
        #expect(retainedEmpty.frames[ObjectIdentifier(empty)]?.width == 80)
        let widths = try context.evaluate(
            """
            const label = document.querySelector('#empty'), sibling = label.nextElementSibling;
            const read = () => sibling.getBoundingClientRect().width;
            const observed = [read()];
            label.textContent = 'other';
            observed.push(read());
            label.firstChild.data = 'updated';
            label.firstChild.nodeValue = '';
            observed.push(read());
            label.firstChild.nodeValue = 'x';
            observed.push(read());
            observed.join(',');
            """
        )
        #expect(widths.description == "55,110,55,110")

        _ = try context.evaluate(
            """
            document.querySelector('#direction').firstChild.data = 'א';
            document.querySelector('#direction').getBoundingClientRect().width;
            """
        )
        #expect(trace.entries.last?.kind == .full)
        let retainedDirection = try #require(page.clientGeometry?.interactionLayout())
        let freshDirection = page.buildLayout(viewport: size, scale: 1, scrollbarStyle: .overlay).paint(
            scroll: 0
        )
        assertMatchesFreshLayout(retainedDirection, freshDirection, document: page.document)
    }

    @Test func retainedTextReflowComposesWithIndependentStyleWrites() async throws {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let page = Page(
            html: """
                <style>
                  body { margin: 0; font: 16px sans-serif; }
                  #outer { display: flex; width: 220px; }
                  #grid { display: grid; position: relative; width: 130px; }
                  #label { display: block; overflow-wrap: anywhere; }
                  #marker-host { position:absolute; left:0; top:0; width:40px; height:8px; }
                  #marker { position: absolute; left: 0; top: 0; width: 8px; height: 8px; }
                  #surface { position: absolute; left: 0; top: 12px; width: 8px; background: black; }
                  #following { margin: 0; }
                </style>
                <div id=outer><main id=grid><span id=label>one</span><div id=marker-host><i id=marker></i></div><canvas id=surface></canvas></main><p id=following>following</p></div>
                """,
            url: URL(string: "https://example.test/")!
        )
        page.forcedLayoutTrace = trace
        defer { page.close() }
        let size = CGSize(width: 240, height: 200)
        try await page.prepare(session: session, viewport: .init(size: size))
        let initial = page.makeLayout(viewport: size)
        _ = initial.paint(scroll: 0)
        let context = try #require(try page.scriptRealm(using: session)).context

        _ = try context.evaluate(
            """
            const marker = document.querySelector('#marker');
            const surface = document.querySelector('#surface');
            const label = document.querySelector('#label');
            marker.style.left = '36px';
            surface.style.clipPath = 'none';
            label.setAttribute('aria-valuenow', '1');
            label.setAttribute('aria-valuetext', 'one');
            label.firstChild.data = 'a label long enough to wrap onto a second line';
            [label.getBoundingClientRect().height, marker.getBoundingClientRect().left,
             surface.getBoundingClientRect().left, label.getAttribute('aria-valuetext')].join(',');
            """
        )
        #expect(trace.entries.last?.kind == .text)
        let retained = try #require(page.clientGeometry?.interactionLayout())
        let fresh = page.buildLayout(viewport: size, scale: 1, scrollbarStyle: .overlay).paint(scroll: 0)
        assertMatchesFreshLayout(retained, fresh, document: page.document)

        // nodeValue follows the same retained path after the updated tree has
        // been presented, including the independent style batch before it.
        let presented = page.makeLayout(viewport: size)
        _ = presented.paint(scroll: 0)
        _ = try context.evaluate(
            """
            marker.style.left = '72px';
            surface.style.clipPath = 'none';
            label.setAttribute('aria-valuenow', '2');
            label.setAttribute('aria-valuetext', 'two');
            label.firstChild.nodeValue = 'short';
            label.getBoundingClientRect().height;
            """
        )
        #expect(trace.entries.last?.kind == .text)
        let retainedAgain = try #require(page.clientGeometry?.interactionLayout())
        let freshAgain = page.buildLayout(viewport: size, scale: 1, scrollbarStyle: .overlay).paint(scroll: 0)
        assertMatchesFreshLayout(retainedAgain, freshAgain, document: page.document)
    }

    @Test func presentedTextCandidateAppliesWithoutAnIntermediateGeometryRead() async throws {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let page = Page(
            html: """
                <!doctype html><style>
                main { display:grid; position:relative; width:120px; container-type:inline-size }
                @container (width > 100px) { span { color:green } }
                span { display:block }
                #marker-host { position:absolute; top:0; left:0; width:44px; height:4px }
                i { position:absolute; top:0; left:0; width:4px; height:4px }
                canvas { position:absolute; top:8px; left:0; width:4px; height:4px }
                </style><main><div id=marker-host><i id=marker></i></div><span id=label>one</span><canvas id=surface></canvas></main>
                """,
            url: URL(string: "https://example.test/")!
        )
        page.forcedLayoutTrace = trace
        defer { page.close() }
        let size = CGSize(width: 180, height: 100)
        try await page.prepare(session: session, viewport: .init(size: size))
        var initial: LayoutEngine? = page.makeLayout(viewport: size)
        weak var retainedInitial = initial
        _ = initial?.paint(scroll: 0)
        let context = try #require(try page.scriptRealm(using: session)).context
        _ = try context.evaluate(
            """
            document.querySelector('#label').firstChild.data = 'two';
            document.querySelector('#label').setAttribute('aria-valuenow', '2');
            document.querySelector('#label').setAttribute('aria-valuetext', 'two');
            document.querySelector('#surface').getContext('2d').fillRect(0, 0, 2, 2);
            document.querySelector('#surface').style.clipPath = 'none';
            document.querySelector('#marker').style.left = '40px';
            """
        )
        #expect(trace.entries.isEmpty)
        initial = nil
        let retainedLayout = page.makeLayout(viewport: size)
        #expect(retainedLayout === retainedInitial)
        let retained = retainedLayout.paint(scroll: 0)
        let fresh = page.buildLayout(viewport: size, scale: 1, scrollbarStyle: .overlay).paint(scroll: 0)
        assertMatchesFreshLayout(retained, fresh, document: page.document)
        #expect(trace.entries.isEmpty)
    }

    private func assertMatchesFreshLayout(_ retained: LayoutResult, _ fresh: LayoutResult, document: Node) {
        let retainedText = retained.displayList.commands.compactMap { command -> (String, Color, CGPoint)? in
            guard case .text(let value, _, let color, let origin, _) = command else { return nil }
            return (value, color, origin)
        }
        let freshText = fresh.displayList.commands.compactMap { command -> (String, Color, CGPoint)? in
            guard case .text(let value, _, let color, let origin, _) = command else { return nil }
            return (value, color, origin)
        }
        #expect(retainedText.elementsEqual(freshText, by: ==))
        for node in document.descendants {
            let id = ObjectIdentifier(node)
            #expect(retained.frames[id] == fresh.frames[id])
        }
        #expect(retained.hitRegions.map(\.nodeID) == fresh.hitRegions.map(\.nodeID))
        #expect(retained.hitRegions.map(\.rect) == fresh.hitRegions.map(\.rect))
    }
}
