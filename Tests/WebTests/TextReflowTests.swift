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

    @Test(arguments: [false, true])
    func textReflowComposesWithIndependentClassAndAttributeWrites(textFirst: Bool) async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <!doctype html><style>
                body { margin:0 } main { position:relative; width:150px; height:100px; container-type:inline-size }
                @container (width > 100px) { #label { color:green } }
                button { position:absolute; top:0; width:60px; height:24px; color:navy }
                #one { left:0 } #two { left:70px } #three { left:0; top:28px }
                button.active { color:purple; transform:translateY(2px) }
                button[aria-pressed=true] { background-color:rgb(170, 220, 255) }
                #label { display:block; overflow-wrap:anywhere; padding-top:28px }
                #marker { position:absolute; top:60px; width:4px; height:4px; background:red }
                #surface { position:absolute; top:68px; left:0; width:4px; height:4px }
                </style><main><button id=one aria-pressed=false>one</button>
                <button id=two class=active aria-pressed=true>two</button>
                <button id=three aria-pressed=false>unchanged</button><span id=label>short</span><i id=marker></i><canvas id=surface width=1 height=1></canvas></main><p id=following>following</p>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let size = CGSize(width: 180, height: 120)
        try await page.prepare(session: session, viewport: .init(size: size))
        let initial = page.makeLayout(viewport: size)
        _ = initial.paint(scroll: 0)
        let context = try #require(try page.scriptRealm(using: session)).context
        _ = try context.evaluate(
            """
            (() => {
              const one = document.querySelector('#one'), two = document.querySelector('#two');
              const text = () => document.querySelector('#label').firstChild.data = 'a label long enough to wrap onto another line';
              const controls = () => {
                one.classList.add('active'); two.classList.remove('active');
                one.setAttribute('aria-pressed', 'true'); two.setAttribute('aria-pressed', 'false');
                document.querySelector('#marker').style.left = '44px';
                document.querySelector('#surface').getContext('2d').fillRect(0, 0, 1, 1);
              };
              if (\(textFirst)) { text(); controls(); } else { controls(); text(); }
            })();
            """
        )
        let retainedLayout = page.makeLayout(viewport: size)
        #expect(retainedLayout === initial)
        let retained = retainedLayout.paint(scroll: 0)
        let fresh = page.buildLayout(viewport: size, scale: 1, scrollbarStyle: .overlay).paint(scroll: 0)
        assertMatchesFreshLayout(retained, fresh, document: page.document)
        let marker = try #require(page.document.descendants.first { $0["id"] == "marker" })
        #expect(retained.frames[ObjectIdentifier(marker)]?.origin.x == 44)
        #expect(retained.displayList.commands.contains { if case .image = $0 { true } else { false } })

        // A second safe batch must reuse the matches retained from the first
        // update. The changed controls and label still need new matches.
        let presented = page.makeLayout(viewport: size)
        _ = presented.paint(scroll: 0)
        _ = try context.evaluate(
            """
            (() => {
              const one = document.querySelector('#one'), two = document.querySelector('#two');
              one.classList.remove('active'); two.classList.add('active');
              one.setAttribute('aria-pressed', 'false'); two.setAttribute('aria-pressed', 'true');
              document.querySelector('#label').firstChild.data = 'short again';
              document.querySelector('#marker').style.left = '88px';
              document.querySelector('#surface').getContext('2d').fillRect(0, 0, 1, 1);
            })();
            """
        )
        let retainedAgain = page.makeLayout(viewport: size)
        #expect(retainedAgain === presented)
        let paintedAgain = retainedAgain.paint(scroll: 0)
        let freshAgain = page.buildLayout(viewport: size, scale: 1, scrollbarStyle: .overlay).paint(scroll: 0)
        assertMatchesFreshLayout(paintedAgain, freshAgain, document: page.document)
        #expect(paintedAgain.frames[ObjectIdentifier(marker)]?.origin.x == 88)
    }

    @Test func mixedRetainedUpdateFallsBackWhenTheContainingBlockGrows() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <!doctype html><style>
                body { margin:0 } main { position:relative; width:150px }
                button { position:absolute; top:0; width:60px; height:24px; color:navy }
                #one { left:0 } #two { left:70px } #three { left:0; top:28px }
                button.active { color:purple; transform:translateY(2px) }
                button[aria-pressed=true] { background-color:rgb(170, 220, 255) }
                #label { display:block; overflow-wrap:anywhere; padding-top:28px }
                #marker { position:absolute; top:60px; left:0; width:4px; height:4px; background:red }
                </style><main><button id=one aria-pressed=false>one</button><button id=two class=active aria-pressed=true>two</button><button id=three aria-pressed=false>unchanged</button><span id=label>short</span><i id=marker></i></main><p id=following>following</p>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let size = CGSize(width: 180, height: 180)
        try await page.prepare(session: session, viewport: .init(size: size))
        let initial = page.makeLayout(viewport: size)
        _ = initial.paint(scroll: 0)
        let context = try #require(try page.scriptRealm(using: session)).context
        _ = try context.evaluate(
            """
            const one = document.querySelector('#one'), two = document.querySelector('#two');
            one.classList.add('active'); two.classList.remove('active');
            one.setAttribute('aria-pressed', 'true'); two.setAttribute('aria-pressed', 'false');
            document.querySelector('#marker').style.left = '44px';
            document.querySelector('#label').firstChild.data = 'a label long enough to wrap onto another line';
            """
        )
        let retainedLayout = page.makeLayout(viewport: size)
        #expect(retainedLayout === initial)
        let retained = retainedLayout.paint(scroll: 0)
        let fresh = page.buildLayout(viewport: size, scale: 1, scrollbarStyle: .overlay).paint(scroll: 0)
        assertMatchesFreshLayout(retained, fresh, document: page.document)
        let following = try #require(page.document.descendants.first { $0["id"] == "following" })
        #expect(
            retained.frames[ObjectIdentifier(following)]?.minY
                == fresh.frames[ObjectIdentifier(following)]?.minY
        )
    }

    @Test(arguments: [true, false])
    func textReflowRebuildsForASelectorThatCanChangeASibling(classMutation: Bool) async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <!doctype html><style>
                main { width:150px }
                button.active + span, button[aria-pressed=true] + span { color:purple; display:block }
                span { display:block; overflow-wrap:anywhere }
                </style><main><button id=control aria-pressed=false>control</button><span id=label>short</span></main>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let size = CGSize(width: 180, height: 120)
        try await page.prepare(session: session, viewport: .init(size: size))
        let initial = page.makeLayout(viewport: size)
        _ = initial.paint(scroll: 0)
        let context = try #require(try page.scriptRealm(using: session)).context
        _ = try context.evaluate(
            """
            document.querySelector('#label').firstChild.data = 'a label long enough to wrap onto another line';
            \(classMutation
                ? "document.querySelector('#control').classList.add('active');"
                : "document.querySelector('#control').setAttribute('aria-pressed', 'true');")
            """
        )
        let rebuilt = page.makeLayout(viewport: size)
        #expect(rebuilt !== initial)
        let retained = rebuilt.paint(scroll: 0)
        let fresh = page.buildLayout(viewport: size, scale: 1, scrollbarStyle: .overlay).paint(scroll: 0)
        assertMatchesFreshLayout(retained, fresh, document: page.document)
        #expect(
            try context.evaluate("getComputedStyle(document.querySelector('#label')).color").description
                == "rgb(128, 0, 128)"
        )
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
