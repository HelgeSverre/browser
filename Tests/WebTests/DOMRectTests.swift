import Foundation
import Graphics
import JavaScript
import Layout
import Networking
import Testing

@testable import Web

@Suite("Geometry rectangles")
struct DOMRectTests {
    @Test(arguments: [false, true])
    func positionedDisplayChangesKeepUnrelatedStyles(inline: Bool) async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <!doctype html><style>
                main { color:green; counter-reset:item }
                aside { display:none; position:absolute; top:10px; width:90px; counter-increment:item }
                aside.open { display:block; color:blue }
                aside a { color:inherit }
                aside.closed { display:none }
                main:has(aside.closed) footer { height:45px }
                \(inline ? "main { container-type:inline-size } @container (min-width:160px) { aside a { font-size:21px } }" : "")
                aside::before, footer::after { content:counter(item) }
                aside.large::before { font-size:36px }
                </style>
                <main><p>before</p><aside id=panel><a href='#'>inside</a></aside><footer>after</footer></main>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let size = CGSize(width: 300, height: 200)
        try await page.prepare(session: session, viewport: .init(size: size))
        let initial = page.makeLayout(viewport: size)
        var layout: LayoutEngine? = initial
        _ = initial.paint(scroll: 0)
        func text(_ result: LayoutResult) -> [(String, Color, CGPoint)] {
            result.displayList.commands.compactMap {
                guard case .text(let value, _, let color, let origin, _) = $0 else { return nil }
                return (value, color, origin)
            }
        }
        for shown in [true, false, true] {
            let script =
                inline
                ? "document.querySelector('aside').style.display = '\(shown ? "block" : "none")'"
                : "document.querySelector('aside').classList.toggle('open')"
            let update = try #require(
                try await page.evaluateConsole(script, in: page.console, session: session)
            )
            #expect(update.applyLayout(to: &layout))
            try #require(layout === initial)
            let retained = initial.paint(scroll: 0)
            let fresh = page.makeLayout(viewport: size).paint(scroll: 0)
            #expect(text(retained).elementsEqual(text(fresh), by: ==))
            // Generated text nodes get new identities on a fresh build.
            // Compare their painted runs above and match DOM frames by node.
            for node in page.document.descendants {
                let id = ObjectIdentifier(node)
                #expect(retained.frames[id] == fresh.frames[id])
            }
            #expect(retained.hitRegions.map(\.nodeID) == fresh.hitRegions.map(\.nodeID))
            #expect(retained.hitRegions.map(\.rect) == fresh.hitRegions.map(\.rect))
        }
        if !inline {
            // Only the generated counter changes size.
            let counter = try #require(
                try await page.evaluateConsole(
                    "document.querySelector('aside').classList.add('large')",
                    in: page.console,
                    session: session
                )
            )
            _ = counter.applyLayout(to: &layout)
            let displayed = (layout ?? page.makeLayout(viewport: size)).paint(scroll: 0)
            let fresh = page.makeLayout(viewport: size).paint(scroll: 0)
            #expect(text(displayed).elementsEqual(text(fresh), by: ==))
            layout = page.makeLayout(viewport: size)
            _ = layout?.paint(scroll: 0)

            // This class also changes a sibling through the parent.
            let dependent = try #require(
                try await page.evaluateConsole(
                    "document.querySelector('aside').classList.add('closed')",
                    in: page.console,
                    session: session
                )
            )
            #expect(dependent.applyLayout(to: &layout))
            #expect(layout == nil)
        }
    }

    @Test(arguments: [false, true])
    func isolatedDisplayReadsPreserveOtherClientRects(transformed: Bool) async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <!doctype html><style>
                body { margin:0 } main { position:relative; height:100px; margin:5px;
                    \(transformed ? "transform:translate(12px,6px)" : "") }
                aside { display:none; position:absolute; left:14px; top:10px; width:52px; height:30px }
                div { width:25px; height:12px } footer { height:35px }
                </style><main><footer></footer><aside><div></div></aside></main>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 240, height: 160)))
        let context = try #require(try page.scriptRealm(using: session)).context
        let result = try context.evaluate(
            """
            const panel = document.querySelector('aside'), child = document.querySelector('div');
            const peer = document.querySelector('footer');
            const rows = [panel.getClientRects().length];
            for (const display of ['block', 'none', 'block']) {
                panel.style.display = display;
                const first = panel.getBoundingClientRect();
                panel.style.color = display === 'block' ? 'green' : 'blue';
                rows.push(first.left, first.top, first.width, panel.getBoundingClientRect().width,
                          panel.offsetLeft, peer.getBoundingClientRect().height, child.getBoundingClientRect().width,
                          panel.getClientRects().length);
            }
            rows.join(',');
            """
        )
        let shown = transformed ? "31,21,52,52,14,35,25,1" : "19,15,52,52,14,35,25,1"
        #expect(result.description == "0,\(shown),0,0,0,0,0,35,0,0,\(shown)")
    }

    @Test(arguments: [false, true], [false, true])
    func blockSpacingWritesReflowTheMeasuredSibling(overflowing: Bool, flex: Bool) async throws {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let page = Page(
            html: """
                <!doctype html><style>
                  \(flex ? """
                  #panel {display:flex}
                  #other[style] + div {height:31px}
                  @keyframes fade {from {opacity:1} to {opacity:.5}}
                  #other {animation:fade 8s linear infinite}
                  """ : "")
                  body {margin:0} #panel {height:100px;overflow:auto;background:green}
                  #next {display:block;height:14px;background:blue} footer {height:160px}
                </style>
                <div id=panel>\(overflowing ? "<div style='height:150px'>content</div>" : "text")</div>
                <a id=next href="#end"></a><footer></footer><div id=other></div><div></div>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        page.forcedLayoutTrace = trace
        let size = CGSize(width: 200, height: 120)
        try await page.prepare(session: session, viewport: .init(size: size))
        let context = try #require(try page.scriptRealm(using: session)).context
        let measurements = try context.evaluate(
            """
            const panel = document.getElementById('panel'), after = document.getElementById('next');
            const rows = [after.getBoundingClientRect().top];
            for (let i = 0; i < 3; ++i) {
                panel.style.marginRight = (5 + i) + 'px';
                panel.style.marginBottom = (8 + i) + 'px';
                panel.style.maxHeight = \(flex ? "'calc(' + (80 - 4*i) + 'px - 10px)'" : "(70 - 4*i) + 'px'");
                const top = after.getBoundingClientRect().top;
                rows.push(top, panel.getBoundingClientRect().width, panel.scrollHeight);
                if (document.elementFromPoint(5, top + 1) !== after) throw Error('miss');
            }
            rows.join(',');
            """
        )
        let expected =
            overflowing
            ? "100,78,195,150,75,194,150,72,193,150"
            : "100,78,195,70,75,194,66,72,193,62"
        #expect(measurements.description == expected)
        let retained = try #require(page.clientGeometry?.interactionLayout())
        #expect(trace.entries.filter { $0.kind == .full }.count == 1)
        #expect(trace.entries.filter { $0.kind == .flow }.count == 3)
        let fresh = page.makeLayout(viewport: size).paint(scroll: 0)
        #expect(retained.contentHeight == 246)
        #expect(retained.contentHeight == fresh.contentHeight)
        #expect(retained.frames == fresh.frames)
        #expect(retained.hitRegions.map(\.rect) == fresh.hitRegions.map(\.rect))
        #expect(retained.hitRegions.map(\.nodeID) == fresh.hitRegions.map(\.nodeID))
        func backgrounds(_ result: LayoutResult) -> [CGRect] {
            result.displayList.commands.compactMap {
                guard case .fill(let rect, _, _) = $0 else { return nil }
                return rect
            }
        }
        #expect(backgrounds(retained).contains(CGRect(x: 0, y: 72, width: 200, height: 14)))
        #expect(backgrounds(retained) == backgrounds(fresh))
    }

    @Test(arguments: ["sibling", "generated", "animation"])
    func sizingWritesPreserveStyleDependencies(dependency: String) async throws {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let rule: String
        switch dependency {
        case "sibling": rule = "#panel[style] + div {height:31px}"
        case "generated": rule = "#panel[style] + div::before {content:''; display:block; height:20px}"
        default:
            rule =
                "@keyframes fade {from {opacity:1} to {opacity:.5}} #child {animation:fade 8s linear infinite}"
        }
        let page = Page(
            html: """
                <!doctype html><style>
                body {margin:0} #panel {display:flex;height:100px} #next {min-height:11px}
                \(rule)
                </style><div id=panel><span id=child>text</span></div><div id=next></div>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        page.forcedLayoutTrace = trace
        let size = CGSize(width: 200, height: 120)
        try await page.prepare(session: session, viewport: .init(size: size))
        let context = try #require(try page.scriptRealm(using: session)).context
        let result = try context.evaluate(
            """
            const panel=document.getElementById('panel'), next=document.getElementById('next');
            const before=next.getBoundingClientRect().height;
            panel.style.marginBottom='8px';
            panel.style.maxHeight='calc(80px - 10px)';
            const rect=next.getBoundingClientRect();
            [before,rect.top,rect.height].join(',')
            """
        )
        let height = dependency == "sibling" ? 31 : dependency == "generated" ? 20 : 11
        #expect(result.description == "11,78,\(height)")
        #expect(trace.entries.map(\.kind) == [.full, .full])
        let retained = try #require(page.clientGeometry?.interactionLayout())
        #expect(retained.frames == page.makeLayout(viewport: size).paint(scroll: 0).frames)
    }

    @Test(arguments: [false, true])
    func dependentBlockHeightWritesRebuildGeometry(selector: Bool) async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <!doctype html><style>
                body { margin:0; height:120px } #pad { height:10px }
                \(selector ? "#pad[style] + div { margin-top:7px }" : "")
                </style><div id=pad></div><div id=next>after</div>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let trace = ForcedLayoutTrace()
        page.forcedLayoutTrace = trace
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 200, height: 100)))
        let context = try #require(try page.scriptRealm(using: session)).context
        let offsets = try context.evaluate(
            """
            const next = document.getElementById('next');
            const before = next.offsetTop;
            document.getElementById('pad').style.height = '\(selector ? "20px" : "50%")';
            if (\(selector)) {
                document.getElementById('pad').style.maxHeight = '18px';
                document.getElementById('pad').style.marginBottom = '2px';
            }
            [before, next.offsetTop].join(',');
            """
        )
        #expect(offsets.description == (selector ? "10,25" : "10,60"))
        #expect(trace.entries.map(\.kind) == [.full, .full])
    }

    @Test(arguments: [false, true])
    func blockHeightWritesMoveFollowingHitRegionsWithoutRebuildingStyles(nested: Bool) async throws {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let content = "<div id=pad></div><a id=next href='#end'></a>"
        let page = Page(
            html: """
                <!doctype html>
                <style>
                  body { margin:0 } #pad { height:24px } #next { display:block; height:12px }
                  article { padding-top:5px } footer { height:150px }
                </style>
                \(nested ? "<article>\(content)</article>" : content)<footer></footer>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        page.forcedLayoutTrace = trace
        let size = CGSize(width: 200, height: 100)
        try await page.prepare(session: session, viewport: .init(size: size))
        let context = try #require(try page.scriptRealm(using: session)).context
        let offsets = try context.evaluate(
            """
            const pad = document.getElementById('pad'), next = document.getElementById('next');
            const positions = [];
            for (let height = 25; height <= 36; ++height) {
                pad.style.height = height + 'px';
                positions.push(next.offsetTop);
                if (document.elementFromPoint(5, next.offsetTop + 1) !== next) throw Error('miss');
            }
            positions.join(',');
            """
        )
        let top = nested ? 5 : 0
        #expect(offsets.description == (25...36).map { String($0 + top) }.joined(separator: ","))
        let retained = try #require(page.clientGeometry?.interactionLayout())
        #expect(trace.entries.filter { $0.kind == .full }.count == 1)
        #expect(trace.entries.filter { $0.kind == .flow }.count == 11)
        let fresh = page.makeLayout(viewport: size).paint(scroll: 0)
        #expect(retained.contentHeight == Double(36 + top + 12 + 150))
        #expect(retained.contentHeight == fresh.contentHeight)
        #expect(retained.frames == fresh.frames)
        #expect(retained.hitRegions.map(\.rect) == fresh.hitRegions.map(\.rect))
        #expect(retained.hitRegions.map(\.nodeID) == fresh.hitRegions.map(\.nodeID))
    }

    @Test(arguments: [false, true])
    func classAttributeSelectorsRefreshSiblingGeometry(forced: Bool) async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <!doctype html><style>
                article { width:45px; height:10px }
                aside[class~="changed"] + article { width:85px }
                </style>
                <aside></aside><article></article>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let size = CGSize(width: 240, height: 100)
        try await page.prepare(session: session, viewport: .init(size: size))
        let sibling = try #require(page.document.descendants.first { $0.tag == "article" })
        let id = ObjectIdentifier(sibling)
        var layout: LayoutEngine? = page.makeLayout(viewport: size)
        #expect(layout?.paint(scroll: 0).frames[id]?.width == 45)
        let read =
            forced ? "document.title = document.querySelector('article').getBoundingClientRect().width" : ""
        let update = try #require(
            try await page.evaluateConsole(
                "document.querySelector('aside').classList.add('changed'); " + read,
                in: page.console,
                session: session
            )
        )
        if forced { #expect(page.title == "85") }
        _ = update.applyLayout(to: &layout)
        let displayed = (layout ?? page.makeLayout(viewport: size)).paint(scroll: 0)
        #expect(displayed.frames[id]?.width == 85)
    }

    @Test(arguments: [
        ("<iframe hidden></iframe>", true),
        ("<iframe style='width:0;height:0;border:0'></iframe>", true),
        ("<iframe width=60 height=30></iframe>", false),
        ("<canvas width=40 height=20></canvas>", false),
    ])
    func measuredReflowWithEmbeddedContentCanBePresented(
        content: String,
        reusable: Bool
    ) async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <!doctype html><style>
                body { margin:0 } header { position:sticky; top:0 }
                section { height:50px } .short { height:20px } main { height:500px }
                </style><header><section></section></header><main></main>\(content)
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let viewport = LayoutViewport(size: CGSize(width: 320, height: 180))
        try await page.prepare(session: session, viewport: viewport)
        let context = try #require(try page.scriptRealm(using: session)).context
        let main = try #require(page.document.descendants.first { $0.tag == "main" })
        let initial = try context.evaluate(
            """
            const surface = document.querySelector('canvas') || document.createElement('canvas');
            surface.getContext('2d').fillRect(0, 0, 1, 1);
            const article = document.querySelector('main');
            scrollTo(0, 80);
            article.offsetTop;
            """
        )
        #expect(initial.description == "50")
        let measured = try #require(page.clientGeometry?.reusableMeasurement(for: viewport))
        let first = page.makeLayout(viewport: viewport.size)
        #expect((first === measured) == reusable)
        _ = first.paint(scroll: 80)
        let updated = try context.evaluate(
            """
            document.querySelector('header').classList.add('compact');
            document.querySelector('section').classList.add('short');
            article.offsetTop;
            """
        )
        #expect(updated.description == "20")
        let second = page.makeLayout(viewport: viewport.size)
        #expect((second === first) == reusable)
        let offset = page.takeRequestedScroll(in: second, preserving: 80) ?? 80
        #expect(offset == 50)
        let result = second.paint(scroll: offset)
        #expect(result.frames[ObjectIdentifier(main)]?.minY == -30)
    }

    @Test(arguments: [false, true])
    func classEditsInsideOneBlockReflowFollowingContent(forced: Bool) async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <!doctype html>
                <style>
                  body { margin:0 }
                  header { position:sticky; top:0 }
                  div { padding:15px }
                  .tight { padding:5px }
                  p { margin:0; height:20px }
                  .short { height:12px }
                  [class~="push"] + main { margin-top:30px }
                </style>
                <header><div><p></p></div></header>
                <main style="height:300px"></main>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let viewport = CGSize(width: 300, height: 200)
        try await page.prepare(session: session, viewport: .init(size: viewport))
        let trace = ForcedLayoutTrace()
        page.forcedLayoutTrace = trace
        let main = try #require(page.document.descendants.first { $0.tag == "main" })
        var layout: LayoutEngine? = page.makeLayout(viewport: viewport)
        let initial = try #require(layout)
        #expect(initial.paint(scroll: 0).frames[ObjectIdentifier(main)]?.minY == 50)
        let update = try #require(
            try await page.evaluateConsole(
                """
                const head = document.querySelector('header');
                head.classList.add('condensed');
                document.querySelector('div').className = 'tight';
                document.querySelector('p').classList.add('short');
                \(forced ? "document.title = String(document.querySelector('main').getBoundingClientRect().top)" : "")
                """,
                in: page.console,
                session: session
            )
        )
        if forced {
            #expect(page.title == "22")
            #expect(trace.entries.last?.kind == .flow)
        } else {
            #expect(update.applyLayout(to: &layout))
            #expect(layout === initial)
        }
        #expect(initial.paint(scroll: 0).frames[ObjectIdentifier(main)]?.minY == 22)
        _ = try await page.evaluateConsole(
            """
            head.classList.add('push');
            document.querySelector('div').className = '';
            document.title = String(document.querySelector('main').getBoundingClientRect().top)
            """,
            in: page.console,
            session: session
        )
        #expect(page.title == "72")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func paintOnlyClassMutationRetainsThePresentedLayout() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <!doctype html>
                <style>
                  #card { width: 120px; height: 40px; background-color: rgb(5, 6, 7); }
                  #card.tone { background-color: rgb(20, 40, 60); }
                  #card.ink { color: rgb(70, 80, 90); }
                  #card .label { background-color: currentColor; }
                  #card.badge::before { content: 'badge'; background-color: rgb(50, 60, 70); }
                  #card.descendant .label { background-color: rgb(20, 40, 60); }
                  #card.wide { width: 180px; }
                  #other { width: 60px; height: 20px; }
                  #other.tone { background-color: rgb(20, 40, 60); }
                </style>
                <div id=card><span class=label>sample</span></div>
                <div id=other>other</div>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let viewport = CGSize(width: 300, height: 200)
        try await page.prepare(session: session, viewport: .init(size: viewport))
        var layout: LayoutEngine? = page.makeLayout(viewport: viewport)
        let initial = try #require(layout)
        _ = initial.paint(scroll: 0)

        let isolatedPaint = try #require(
            try await page.evaluateConsole(
                "document.querySelector('#other').classList.add('tone')",
                in: page.console,
                session: session
            )
        )
        #expect(isolatedPaint.needsLayout)
        #expect(isolatedPaint.retainedStyleMutation != nil)
        #expect(isolatedPaint.applyLayout(to: &layout))
        #expect(layout === initial)
        let isolated = try #require(layout?.paint(scroll: 0))
        let isolatedFills = isolated.displayList.commands.compactMap { command -> Color? in
            guard case .fill(_, let color, _) = command else { return nil }
            return color
        }
        #expect(isolatedFills.contains(Color(20.0 / 255, 40.0 / 255, 60.0 / 255, 1)))

        let paintOnly = try #require(
            try await page.evaluateConsole(
                "const card = document.querySelector('#card'); card.classList.add('tone'); card.style.backgroundColor = 'rgb(1, 2, 3)'",
                in: page.console,
                session: session
            )
        )
        #expect(paintOnly.needsLayout)
        #expect(paintOnly.retainedStyleMutation != nil)
        #expect(paintOnly.applyLayout(to: &layout))
        #expect(layout === initial)
        let painted = try #require(layout?.paint(scroll: 0))
        let fills = painted.displayList.commands.compactMap { command -> Color? in
            guard case .fill(_, let color, _) = command else { return nil }
            return color
        }
        #expect(fills.contains(Color(1.0 / 255, 2.0 / 255, 3.0 / 255, 1)))

        let inheritedPaint = try #require(
            try await page.evaluateConsole(
                "card.classList.add('ink')",
                in: page.console,
                session: session
            )
        )
        #expect(inheritedPaint.retainedStyleMutation != nil)
        #expect(inheritedPaint.applyLayout(to: &layout))
        #expect(layout == nil)
        layout = page.makeLayout(viewport: viewport)

        let generated = try #require(
            try await page.evaluateConsole(
                "card.classList.add('badge')",
                in: page.console,
                session: session
            )
        )
        #expect(generated.retainedStyleMutation != nil)
        #expect(generated.applyLayout(to: &layout))
        #expect(layout == nil)
        layout = page.makeLayout(viewport: viewport)

        let descendantSelector = try #require(
            try await page.evaluateConsole(
                "card.classList.add('descendant')",
                in: page.console,
                session: session
            )
        )
        #expect(descendantSelector.retainedStyleMutation != nil)
        #expect(descendantSelector.applyLayout(to: &layout))
        #expect(layout == nil)
        layout = page.makeLayout(viewport: viewport)

        let retainedInlineLayout = layout
        let descendantPaint = try #require(
            try await page.evaluateConsole(
                "card.style.backgroundColor = 'rgb(4, 5, 6)'",
                in: page.console,
                session: session
            )
        )
        #expect(descendantPaint.applyLayout(to: &layout))
        #expect(layout === retainedInlineLayout)
        let repainted = try #require(layout?.paint(scroll: 0))
        let repaintedFills = repainted.displayList.commands.compactMap { command -> Color? in
            guard case .fill(_, let color, _) = command else { return nil }
            return color
        }
        #expect(repaintedFills.contains(Color(4.0 / 255, 5.0 / 255, 6.0 / 255, 1)))
        #expect(repaintedFills.contains(Color(20.0 / 255, 40.0 / 255, 60.0 / 255, 1)))

        let geometry = try #require(
            try await page.evaluateConsole(
                "document.querySelector('#card').classList.add('wide')",
                in: page.console,
                session: session
            )
        )
        #expect(geometry.needsLayout)
        #expect(geometry.applyLayout(to: &layout))
        #expect(layout == nil)
        layout = page.makeLayout(viewport: viewport)
        _ = layout?.paint(scroll: 0)

        let multipleTargets = try #require(
            try await page.evaluateConsole(
                "document.querySelector('#card').classList.remove('tone'); const other = document.querySelector('#other'); other.classList.remove('tone'); other.classList.add('tone')",
                in: page.console,
                session: session
            )
        )
        #expect(multipleTargets.retainedStyleMutation != nil)
        #expect(multipleTargets.applyLayout(to: &layout))
        let retained = try #require(layout)
        let retainedPaint = retained.paint(scroll: 0)
        let freshPaint = page.buildLayout(
            viewport: viewport,
            scale: 1,
            scrollbarStyle: .overlay
        ).paint(scroll: 0)
        func textRuns(_ result: LayoutResult) -> [(String, Color, CGPoint)] {
            result.displayList.commands.compactMap {
                guard case .text(let value, _, let color, let origin, _) = $0 else { return nil }
                return (value, color, origin)
            }
        }
        // A new layout creates new pseudo-element nodes, so compare DOM frames by
        // identity and compare the generated content by its painted output.
        for node in page.document.descendants {
            let id = ObjectIdentifier(node)
            #expect(retainedPaint.frames[id] == freshPaint.frames[id])
        }
        #expect(textRuns(retainedPaint).elementsEqual(textRuns(freshPaint), by: ==))
        #expect(retainedPaint.hitRegions.map(\.rect) == freshPaint.hitRegions.map(\.rect))
        let retainedFills = retainedPaint.displayList.commands.compactMap { command -> Color? in
            guard case .fill(_, let color, _) = command else { return nil }
            return color
        }
        #expect(retainedFills.contains(Color(20.0 / 255, 40.0 / 255, 60.0 / 255, 1)))
    }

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
        // setTextContent preserves the provisional measurement for incremental text reflow.
        ("box.textContent = 'longer text'", true),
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
        #expect(trace.entries[0].kind == .full)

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

        // Alternating layout-affecting style writes and full geometry reads record one forced layout per cycle.
        _ = try context.evaluate(
            """
            for (let i = 1; i <= 5; i++) {
              box.style.width = (10 + i) + 'px';
              box.getBoundingClientRect();
            }
            """
        )
        #expect(trace.count == 6)
        let styleEntries = trace.entries.dropFirst()
        #expect(styleEntries.allSatisfy { $0.triggers == ["style-attribute"] && $0.reader == "box" })
        #expect(styleEntries.allSatisfy { $0.kind == .full })

        // In-place text reflow records a text-reflow entry rather than a full rebuild.
        let boxNode = try #require(page.document.descendants.first { $0["id"] == "box" })
        let previousChildren = boxNode.children
        boxNode.domTextContent = "updated"
        page.clientGeometry?.invalidate(
            changingChildrenOf: boxNode,
            previous: previousChildren,
            reason: "child-list"
        )
        _ = try context.evaluate("box.getBoundingClientRect();")
        #expect(trace.count == 7)
        #expect(trace.entries[6].kind == .text)
        #expect(trace.entries[6].triggers == ["child-list"])
        let summary = trace.summary()
        #expect(summary.contains("Forced layouts: 7 (6 full, 1 text-reflow"))
        #expect(summary.contains("5x"))
        #expect(summary.contains("style-attribute -> box"))
        #expect(summary.contains("child-list -> box [text-reflow]"))
        #expect(ForcedLayoutTrace().summary() == "Forced layouts: 0 (0.00 ms)")
    }

    @Test func paintOnlyStyleWritesSkipForcedLayoutAndFallbackOnSelectorDamage() async throws {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let page = Page(
            html: """
                <style>
                  body { margin: 0; }
                  #card { width: 120px; height: 40px; padding: 5px; border: 2px solid #000; }
                  #card[data-tone="alt"] { color: rgb(10, 20, 30); background-color: rgb(240, 240, 240); }
                  #card[data-wide="1"] + #sibling { width: 90px; }
                  #card[aria-expanded="true"] + #sibling { width: 110px; }
                  #sibling { width: 30px; height: 20px; }
                </style>
                <div id=card>sample text</div>
                <div id=sibling></div>
                <table><tr><td>cell</td></tr></table>
                """,
            url: URL(string: "https://example.org/")!
        )
        page.forcedLayoutTrace = trace
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 300, height: 200)))
        let context = try #require(try page.scriptRealm(using: session)).context

        let initial = try context.evaluate(
            """
            const card = document.querySelector('#card');
            const sibling = document.querySelector('#sibling');
            const r0 = card.getBoundingClientRect();
            [r0.left, r0.top, r0.width, r0.height, card.offsetWidth, card.clientWidth].join(',');
            """
        ).description
        #expect(initial == "0,0,134,54,134,130")
        #expect(trace.count == 1)

        // Interleaving paint-only style/data writes with geometry reads triggers zero forced layouts.
        let afterPaintLoop = try context.evaluate(
            """
            let last = '';
            for (let i = 0; i < 10; i++) {
              card.style.color = i % 2 === 0 ? 'red' : 'blue';
              card.style.backgroundColor = i % 2 === 0 ? '#eee' : '#fff';
              card.style.opacity = i % 2 === 0 ? '0.8' : '1';
              card.style.borderTopColor = i % 2 === 0 ? 'green' : 'black';
              card.dataset.tone = i % 2 === 0 ? 'alt' : '';
              const r = card.getBoundingClientRect();
              last = [r.left, r.top, r.width, r.height, card.offsetWidth, card.clientWidth].join(',');
            }
            last;
            """
        ).description
        #expect(afterPaintLoop == initial)
        #expect(trace.count == 1)

        // A data attribute that changes a sibling's width via selector must rebuild.
        let afterSelectorLayout = try context.evaluate(
            """
            card.dataset.wide = '1';
            sibling.getBoundingClientRect().width;
            """
        ).description
        #expect(afterSelectorLayout == "90")
        #expect(trace.count == 2)

        // An ARIA selector that reaches a sibling cannot reuse the edited
        // element's subtree, even though ARIA itself has no native layout effect.
        let afterAriaSelectorLayout = try context.evaluate(
            """
            card.style.opacity = '0.9';
            card.setAttribute('aria-expanded', 'true');
            sibling.getBoundingClientRect().width;
            """
        ).description
        #expect(afterAriaSelectorLayout == "110")
        #expect(trace.count == 3)
    }

    @Test(arguments: [true, false])
    func classListPaintOnlyChangesReuseGeometryAndLayoutChangesRebuild(quirks: Bool) async throws {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let page = Page(
            html: """
                \(quirks ? "" : "<!doctype html>")
                <style>
                  body { margin: 0; }
                  #card { width: 120px; height: 40px; }
                  #card.tone { color: rgb(10, 20, 30); background-color: rgb(240, 240, 240); }
                  #card.wide { width: 180px; }
                  #card.linked + #sibling { width: 90px; }
                  #outer.\(quirks ? "MARKED" : "marked") #card { width: 210px; }
                  #outer.ACTIVE #sibling { width: 85px; }
                  #outer:has(#card.flagged) #sibling { width: 70px; }
                  #sibling { width: 30px; height: 20px; }
                </style>
                <section id=outer><div id=card>sample text</div><div id=sibling></div></section>
                """,
            url: URL(string: "https://example.org/")!
        )
        page.forcedLayoutTrace = trace
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 300, height: 200)))
        let context = try #require(try page.scriptRealm(using: session)).context

        #expect(try context.evaluate("document.querySelector('#card').offsetWidth").description == "120")
        #expect(trace.count == 1)

        #expect(
            try context.evaluate(
                "const card = document.querySelector('#card'); card.classList.add('tone'); card.getBoundingClientRect().width"
            ).description == "120"
        )
        #expect(trace.count == 1)

        // Multiple direct writes retain matching data for unaffected elements.
        // Geometry still reflects the final class value.
        #expect(
            try context.evaluate(
                "card.classList.remove('tone'); card.classList.add('tone'); card.getBoundingClientRect().width"
            ).description == "120"
        )
        #expect(trace.count == 1)

        #expect(
            try context.evaluate("card.classList.add('wide'); card.getBoundingClientRect().width").description
                == "180"
        )
        #expect(trace.count == 2)

        #expect(
            try context.evaluate(
                "const sibling = document.querySelector('#sibling'); card.classList.add('linked'); sibling.getBoundingClientRect().width"
            ).description == "90"
        )
        #expect(trace.count == 3)

        // In quirks mode, class selectors are ASCII
        // case-insensitive. A class on an ancestor can alter the target's
        // matched selector, so it must clear the regular cache.
        #expect(
            try context.evaluate(
                "document.querySelector('#outer').classList.add('marked'); card.getBoundingClientRect().width"
            ).description == "210"
        )
        #expect(trace.count == 4)

        // Relative selectors also depend on a descendant class, so they must
        // invalidate the related sibling's cached selector match.
        #expect(
            try context.evaluate(
                "card.classList.add('flagged'); sibling.getBoundingClientRect().width"
            ).description == "70"
        )
        #expect(trace.count == 5)

        if quirks {
            // A mixed-case ancestor class participates in the descendant's
            // selector in quirks mode. A second direct class write makes this
            // a batch, which must still rebuild instead of retaining the
            // sibling's stale match.
            #expect(
                try context.evaluate(
                    """
                    (() => {
                      document.querySelector('#outer').classList.add('active');
                      document.querySelector('#card').classList.remove('flagged');
                      return document.querySelector('#sibling').getBoundingClientRect().width;
                    })();
                    """
                ).description == "85"
            )
            #expect(trace.count == 6)
        }
    }

    @Test(arguments: [false, true]) func independentButtonStylesReuseTheRetainedLayout(draw: Bool)
        async throws
    {
        let session = BrowserSession()
        let page = Page(
            html: """
                <!doctype html><style>
                body { margin:0 } main { position:relative; width:220px; height:70px }
                button { position:absolute; width:70px; height:26px; color:navy; border:1px solid black }
                button.active { color:purple; font-weight:bold; transform:translateY(2px) }
                button[aria-pressed=true] { background-color:rgb(170, 220, 255) }
                #marker { position:absolute; top:50px; width:4px; height:5px; background:red }
                \(draw ? "main { container-type:inline-size } @container (width > 180px) { button.active { top:0 } }" : "")
                </style>
                <main><button id=one aria-pressed=false><span>one</span></button>
                <button id=two class=active aria-pressed=true style='left:80px'><span>two</span></button>
                <i id=marker></i></main><canvas width=1 height=1></canvas>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let size = CGSize(width: 240, height: 120)
        try await page.prepare(session: session, viewport: .init(size: size))
        let initial = page.makeLayout(viewport: size)
        var layout: LayoutEngine? = initial
        _ = initial.paint(scroll: 0)

        let update = try #require(
            try await page.evaluateConsole(
                """
                (() => {
                  const one = document.getElementById('one'), two = document.getElementById('two');
                  if (\(draw)) document.querySelector('canvas').getContext('2d').fillRect(0,0,1,1);
                  one.classList.add('active'); two.classList.remove('active');
                  one.setAttribute('aria-pressed', 'true'); two.setAttribute('aria-pressed', 'false');
                  document.getElementById('marker').style.left = '39px';
                  if (\(draw)) document.querySelector('canvas').getContext('2d').fillRect(0,0,1,1);
                  return 'updated';
                })();
                """,
                in: page.console,
                session: session
            )
        )
        #expect(update.retainedStyleMutation != nil)
        #expect(update.applyLayout(to: &layout))
        try #require(layout === initial)
        let retained = initial.paint(scroll: 0)
        if draw {
            #expect(retained.displayList.commands.contains { if case .image = $0 { true } else { false } })
        }
        let context = try #require(try page.scriptRealm(using: session)).context
        #expect(
            try context.evaluate(
                """
                (() => {
                  const one = document.getElementById('one'), two = document.getElementById('two');
                  return [one.getBoundingClientRect().top, two.getBoundingClientRect().top,
                    document.getElementById('marker').getBoundingClientRect().left,
                    getComputedStyle(one.firstElementChild).color,
                    getComputedStyle(one).backgroundColor].join(',');
                })();
                """
            ).description == "2,0,39,rgb(128, 0, 128),rgb(170, 220, 255)"
        )
        let fresh = page.buildLayout(viewport: size, scale: 1, scrollbarStyle: .overlay).paint(scroll: 0)
        #expect(retained.frames == fresh.frames)
        #expect(retained.hitRegions.map(\.nodeID) == fresh.hitRegions.map(\.nodeID))
        #expect(retained.hitRegions.map(\.rect) == fresh.hitRegions.map(\.rect))
    }

    @Test func siblingResizeRechecksContainerQueriesDuringRetainedReflow() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <!doctype html><style>
                main { display:flex; width:240px }
                aside { flex:none; width:60px }
                aside.wide { width:150px }
                section { flex:1; container-type:inline-size }
                span { display:block; width:10px; height:10px }
                @container (min-width:120px) { span { width:30px } }
                i { position:absolute; width:4px; height:4px }
                </style>
                <main><aside></aside><section><span></span></section></main><i></i>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let size = CGSize(width: 300, height: 100)
        try await page.prepare(session: session, viewport: .init(size: size))
        let initial = page.makeLayout(viewport: size)
        var layout: LayoutEngine? = initial
        let span = try #require(page.document.descendants.first { $0.tag == "span" })
        let id = ObjectIdentifier(span)
        #expect(initial.paint(scroll: 0).frames[id]?.width == 30)
        for width in [10, 30] {
            let update = try #require(
                try await page.evaluateConsole(
                    """
                    document.querySelector('aside').classList.toggle('wide');
                    document.querySelector('i').style.left = '\(width)px';
                    """,
                    in: page.console,
                    session: session
                )
            )
            #expect(update.applyLayout(to: &layout))
            try #require(layout === initial)
            let frame = initial.paint(scroll: 0)
            #expect(frame.frames[id]?.width == CGFloat(width))
            let fresh = page.buildLayout(viewport: size, scale: 1, scrollbarStyle: .overlay).paint(scroll: 0)
            #expect(frame.frames == fresh.frames)
            #expect(frame.hitRegions.map(\.rect) == fresh.hitRegions.map(\.rect))
        }
    }

    @Test func fixedTransformChangesRefreshClientRectsWithoutReflow() async throws {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let page = Page(
            html: """
                <style>
                  body { margin: 0; }
                  #panel { position: fixed; left: 20px; top: 30px; width: 80px; height: 40px; }
                  #panel.shifted { transform: translate(120px, 35px); }
                  #panel.individually-shifted { translate: 120px 35px; }
                  #panel > div { width: 10px; height: 10px; }
                  #guarded { position: fixed; left: 30px; top: 100px; width: 80px; height: 40px; }
                  #guarded.shifted { transform: translateX(70px); }
                  #guarded > div { position: absolute; left: 4px; top: 5px; width: 10px; height: 10px; }
                </style>
                <div id=panel><div></div></div>
                <div id=guarded><div></div></div>
                """,
            url: URL(string: "https://example.org/")!
        )
        page.forcedLayoutTrace = trace
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 400, height: 300)))
        let context = try #require(try page.scriptRealm(using: session)).context

        #expect(
            try context.evaluate(
                "const panel = document.querySelector('#panel'); const child = panel.firstElementChild; window.beforePanelScrollWidth = document.documentElement.scrollWidth; [panel.getBoundingClientRect().left, panel.getBoundingClientRect().top, child.getBoundingClientRect().left, child.getBoundingClientRect().top].join(',')"
            ).description == "20,30,20,30"
        )
        #expect(trace.count == 1)

        _ = try context.evaluate(
            """
            const fixedRects = () => [panel.getBoundingClientRect().left, panel.getBoundingClientRect().top, child.getBoundingClientRect().left, child.getBoundingClientRect().top].join(',');
            const shiftedRects = () => [fixedRects(), document.documentElement.scrollWidth === window.beforePanelScrollWidth, document.elementFromPoint(180, 80)?.id].join(',');
            """
        )

        #expect(
            try context.evaluate(
                "panel.classList.add('shifted'); shiftedRects()"
            ).description == "140,65,140,65,true,panel"
        )
        #expect(trace.count == 1)

        #expect(
            try context.evaluate(
                "panel.classList.replace('shifted', 'individually-shifted'); fixedRects()"
            ).description == "140,65,140,65"
        )
        #expect(trace.count == 1)

        #expect(
            try context.evaluate(
                "panel.classList.remove('individually-shifted'); fixedRects()"
            ).description == "20,30,20,30"
        )
        #expect(trace.count == 1)

        // A transformed containing block changes the placement of an abspos
        // descendant, so the fast path must fall back to full layout.
        #expect(
            try context.evaluate(
                "const guarded = document.querySelector('#guarded'); guarded.classList.add('shifted'); guarded.firstElementChild.getBoundingClientRect().left"
            ).description == "104"
        )
        #expect(trace.count == 2)
    }

    @Test func inlineFixedLeafTransformRefreshesRectAndUpdatesHitRegions() async throws {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let page = Page(
            html: """
                <style>
                  body { margin: 0; }
                  #under, #panel { position: fixed; left: 20px; top: 30px; width: 80px; height: 40px; }
                </style>
                <div id=under></div><div id=panel></div>
                """,
            url: URL(string: "https://example.org/")!
        )
        page.forcedLayoutTrace = trace
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 400, height: 300)))
        let context = try #require(try page.scriptRealm(using: session)).context

        #expect(
            try context.evaluate(
                "const panel = document.querySelector('#panel'); [panel.getBoundingClientRect().left, document.elementFromPoint(30, 40)?.id].join(',')"
            ).description == "20,panel"
        )
        #expect(trace.count == 1)

        #expect(
            try context.evaluate(
                "panel.style.transform = 'translateX(120px)'; [panel.getBoundingClientRect().left, document.elementFromPoint(30, 40)?.id, document.elementFromPoint(150, 40)?.id].join(',')"
            ).description == "140,under,panel"
        )
        #expect(trace.count == 1)

        #expect(
            try context.evaluate(
                "panel.style.transform = 'none'; [panel.getBoundingClientRect().left, document.elementFromPoint(30, 40)?.id, document.elementFromPoint(150, 40)?.id ?? ''].join(',')"
            ).description == "20,panel,"
        )
        #expect(trace.count == 1)

        // A cached region that crosses the viewport edge must still exclude
        // its old position and keep the visible portion targetable.
        #expect(
            try context.evaluate(
                "panel.style.transform = 'translateX(-60px)'; [panel.getBoundingClientRect().left, document.elementFromPoint(10, 40)?.id, document.elementFromPoint(70, 40)?.id].join(',')"
            ).description == "-40,panel,under"
        )
        #expect(trace.count == 1)
    }

    @Test func fixedLeafTransformRepaintsHitRegionsWhenAnAncestorClips() async throws {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let page = Page(
            html: """
                <style>
                  body { margin: 0; }
                  #under { position: fixed; inset: 0; }
                  #clipper { clip-path: inset(0); width: 80px; height: 80px; }
                  #panel { position: fixed; left: 10px; top: 10px; width: 30px; height: 30px; }
                </style>
                <div id=under></div><div id=clipper><div id=panel></div></div>
                """,
            url: URL(string: "https://example.org/")!
        )
        page.forcedLayoutTrace = trace
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 200, height: 100)))
        let context = try #require(try page.scriptRealm(using: session)).context

        #expect(
            try context.evaluate(
                "const panel = document.querySelector('#panel'); document.elementFromPoint(20, 20)?.id"
            ).description == "panel"
        )
        #expect(trace.count == 1)

        #expect(
            try context.evaluate(
                "panel.style.transform = 'translateX(60px)'; [document.elementFromPoint(75, 20)?.id, document.elementFromPoint(95, 20)?.id].join(',')"
            ).description == "panel,under"
        )
        #expect(trace.count == 1)
    }

    @Test func fixedLeafTransformHitTestsCorrectlyWithoutARecordedRegion() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  body { margin: 0; }
                  #under, #panel { position: fixed; left: 20px; top: 30px; width: 80px; height: 40px; }
                </style>
                <div id=under></div><div id=panel></div>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 300, height: 200)))
        let context = try #require(try page.scriptRealm(using: session)).context

        // This is the first geometry operation. No previous hit-region cache exists.
        #expect(
            try context.evaluate(
                "const panel = document.querySelector('#panel'); panel.style.transform = 'translateX(120px)'; document.elementFromPoint(150, 40)?.id"
            ).description == "panel"
        )
    }

    @Test func cachedHitNodesRetargetShadowContentAndDiscardRemovedNodes() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>
                  body { margin: 0; }
                  #under, #host { position: fixed; left: 20px; top: 30px; width: 80px; height: 40px; }
                </style>
                <div id=under></div><div id=host></div>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 200, height: 100)))
        let context = try #require(try page.scriptRealm(using: session)).context

        #expect(
            try context.evaluate(
                """
                const host = document.querySelector('#host');
                const shadow = host.attachShadow({mode: 'open'});
                shadow.innerHTML = '<div id=inside style="width:80px;height:40px"></div>';
                [document.elementFromPoint(30, 40)?.id, shadow.elementFromPoint(30, 40)?.id].join(',')
                """
            ).description == "host,inside"
        )

        #expect(
            try context.evaluate(
                "host.remove(); document.elementFromPoint(30, 40)?.id"
            ).description == "under"
        )
    }

    @Test func inlineTransformRespectsStyleAttributeSelectors() async throws {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let page = Page(
            html: """
                <style>
                  body { margin: 0; }
                  #panel { position: fixed; left: 20px; top: 30px; width: 80px; height: 40px; }
                  #panel[style] ~ #follower { height: 31px; }
                  #follower { height: 11px; }
                </style>
                <div id=panel></div><div id=follower></div>
                """,
            url: URL(string: "https://example.org/")!
        )
        page.forcedLayoutTrace = trace
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 400, height: 300)))
        let context = try #require(try page.scriptRealm(using: session)).context

        #expect(
            try context.evaluate(
                "const panel = document.querySelector('#panel'); const follower = document.querySelector('#follower'); follower.getBoundingClientRect().height"
            ).description == "11"
        )
        #expect(trace.count == 1)

        #expect(
            try context.evaluate(
                "panel.style.transform = 'translateX(120px)'; [panel.getBoundingClientRect().left, follower.getBoundingClientRect().height].join(',')"
            ).description == "140,31"
        )
        #expect(trace.count == 2)
    }

    @Test func inlineTransformDoesNotHideAnEarlierStyleMutation() async throws {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let page = Page(
            html: """
                <style>
                  body { margin: 0; }
                  #panel { position: fixed; left: 20px; top: 30px; width: 80px; height: 40px; }
                  #follower { width: 11px; height: 10px; }
                  #follower.wide { width: 37px; }
                </style>
                <div id=panel></div><div id=follower></div>
                """,
            url: URL(string: "https://example.org/")!
        )
        page.forcedLayoutTrace = trace
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 400, height: 300)))
        let context = try #require(try page.scriptRealm(using: session)).context

        #expect(
            try context.evaluate(
                "const panel = document.querySelector('#panel'); const follower = document.querySelector('#follower'); [panel.getBoundingClientRect().left, follower.getBoundingClientRect().width].join(',')"
            ).description == "20,11"
        )
        #expect(trace.count == 1)

        #expect(
            try context.evaluate(
                "follower.classList.add('wide'); panel.style.transform = 'translateX(120px)'; [panel.getBoundingClientRect().left, follower.getBoundingClientRect().width].join(',')"
            ).description == "140,37"
        )
        #expect(trace.count == 2)
    }

    @Test func inlineTransformWithInheritedDescendantRebuilds() async throws {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let page = Page(
            html: """
                <style>
                  body { margin: 0; }
                  #panel { position: fixed; left: 20px; top: 30px; width: 80px; height: 40px; }
                  #child { width: 10px; height: 10px; transform: inherit; }
                </style>
                <div id=panel><div id=child></div></div>
                """,
            url: URL(string: "https://example.org/")!
        )
        page.forcedLayoutTrace = trace
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 400, height: 300)))
        let context = try #require(try page.scriptRealm(using: session)).context

        #expect(
            try context.evaluate(
                "const panel = document.querySelector('#panel'); const child = document.querySelector('#child'); child.getBoundingClientRect().left"
            ).description == "20"
        )
        #expect(trace.count == 1)

        #expect(
            try context.evaluate(
                "panel.style.transform = 'translateX(60px)'; child.getBoundingClientRect().left"
            ).description == "140"
        )
        #expect(trace.count == 2)
    }

    @Test func outOfFlowInsetWritesRepositionInPlaceWhenOverflowInvariant() async throws {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let page = Page(
            html: """
                <style>
                  body { margin: 0; }
                  #stage { position: relative; width: 300px; height: 200px; overflow: auto; }
                  #abs { position: absolute; left: 10px; top: 15px; width: 50px; height: 30px; }
                  #stretch { position: absolute; left: 10px; right: 20px; top: 10px; height: 20px; }
                  #fixed { position: fixed; left: 20px; top: 30px; width: 60px; height: 40px; }
                </style>
                <div id=stage><div id=abs></div><div id=stretch></div></div>
                <div id=fixed></div>
                """,
            url: URL(string: "https://example.org/")!
        )
        page.forcedLayoutTrace = trace
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 400, height: 300)))
        let context = try #require(try page.scriptRealm(using: session)).context

        let initial = try context.evaluate(
            """
            const stage = document.querySelector('#stage');
            const abs = document.querySelector('#abs');
            const stretch = document.querySelector('#stretch');
            const fixed = document.querySelector('#fixed');
            (() => {
              const a = abs.getBoundingClientRect();
              const f = fixed.getBoundingClientRect();
              return [a.left, a.top, a.width, a.height, f.left, f.top, f.width, f.height].join(',');
            })();
            """
        ).description
        #expect(initial == "10,15,50,30,20,30,60,40")
        #expect(trace.count == 1)

        // A single definite-size contained abspos leaf preserves the cached
        // client box while its rect and offset values move together.
        let movedAbsolute = try context.evaluate(
            """
            abs.style.left = '45px';
            abs.style.top = '65px';
            (() => {
              const a = abs.getBoundingClientRect();
              return [a.left, a.top, a.width, a.height, abs.offsetLeft, abs.offsetTop,
                stage.scrollWidth, stage.scrollHeight].join(',');
            })();
            """
        ).description
        #expect(movedAbsolute == "45,65,50,30,45,65,300,200")
        #expect(trace.count == 1)

        // Moving a second leaf starts a separate update and retains its own
        // cached geometry as well.
        let movedFixed = try context.evaluate(
            """
            fixed.style.left = '90px';
            fixed.style.top = '75px';
            (() => {
              const f = fixed.getBoundingClientRect();
              return [f.left, f.top, f.width, f.height, fixed.offsetLeft, fixed.offsetTop].join(',');
            })();
            """
        ).description
        #expect(movedFixed == "90,75,60,40,90,75")
        #expect(trace.count == 1)

        // Crossing out of the containing scroll box changes overflow and must fall back to full layout.
        let overflowed = try context.evaluate(
            """
            abs.style.left = '280px';
            [abs.getBoundingClientRect().left, stage.scrollWidth].join(',');
            """
        ).description
        #expect(overflowed == "280,330")
        #expect(trace.count == 2)

        // Changing insets on an auto-width stretched abspos box alters its size and must fall back.
        let stretched = try context.evaluate(
            """
            stretch.style.right = '50px';
            stretch.getBoundingClientRect().width;
            """
        ).description
        #expect(stretched == "240")
        #expect(trace.count == 3)
    }

    @Test(arguments: [false, true], [90, 260])
    func definiteExtentsUseCurrentStylesAfterStructuralChanges(stylesheet: Bool, containerWidth: Int)
        async throws
    {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let page = Page(
            html: """
                <!doctype html><style>
                  body {margin:0} #panel {width:90px;height:50px;padding:4px;border:2px solid}
                  main {display:flex;width:\(containerWidth)px} article {min-width:0;flex:1}
                  #before:not(:empty) + #panel {width:130px}
                </style>
                <main><article><div id=before></div><div id=panel>text</div></article></main><div id=after></div>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        page.forcedLayoutTrace = trace
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 300, height: 200)))
        let context = try #require(try page.scriptRealm(using: session)).context
        let values = try context.evaluate(
            """
            const panel = document.getElementById('panel'), after = document.getElementById('after');
            const initial = panel.getBoundingClientRect().width;
            function dimensions() {
                return [panel.offsetWidth,panel.clientWidth,panel.offsetHeight,panel.clientHeight].join(',');
            }
            after.appendChild(document.createElement('span'));
            panel.style.overflow = 'scroll';
            const first = dimensions();
            document.getElementById('before').appendChild(document.createElement('span'));
            if (\(stylesheet)) {
                const sheet = document.createElement('style');
                sheet.textContent = '#panel {height:70px}';
                document.head.appendChild(sheet);
            }
            [initial,first,dimensions()].join(';')
            """
        )
        let expected = stylesheet ? "142,138,82,78" : "142,138,62,58"
        #expect(values.description == "102;102,98,62,58;\(expected)")
        #expect(trace.count == 1)
        #expect(try context.evaluate("panel.getBoundingClientRect(); dimensions()").description == expected)
        #expect(trace.count == 2)
        #expect(try context.evaluate("panel.remove(); dimensions()").description == "0,0,0,0")
        #expect(trace.count == 2)
        #expect(
            try context.evaluate("after.appendChild(panel); panel.style.width = '50%'; panel.offsetWidth")
                .description == "162"
        )
        #expect(trace.count == 3)
    }

    @Test func definiteExtentFastPathAvoidsFullLayoutAndMatchesFullLayout() async throws {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let page = Page(
            html: """
                <style>
                  body { margin: 0; }
                  #contentBox { width: 100px; height: 50px; padding: 6px 8px; border: 2px solid #000; }
                  #borderBox { box-sizing: border-box; width: 100px; height: 50px; padding: 6px 8px; border: 2px solid #000; }
                  #fixedInset { position: fixed; left: 20px; right: 30px; top: 10px; bottom: 40px; border: 3px solid #000; }
                  #hiddenParent { display: none; }
                  #insideHidden { width: 80px; height: 40px; }
                  #flexRow { display: flex; width: 200px; height: 60px; }
                  #flexChild { width: 120px; height: 30px; flex-shrink: 1; }
                  #flexPeer { width: 120px; height: 30px; flex-shrink: 1; }
                  #pctBox { width: 50%; height: 40px; }
                </style>
                <div id=contentBox>text</div>
                <div id=borderBox>text</div>
                <div id=fixedInset></div>
                <div id=hiddenParent><div id=insideHidden></div></div>
                <div id=flexRow><div id=flexChild></div><div id=flexPeer></div></div>
                <div id=pctBox></div>
                """,
            url: URL(string: "https://example.org/")!
        )
        page.forcedLayoutTrace = trace
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 300, height: 200)))
        let context = try #require(try page.scriptRealm(using: session)).context

        // Initial layout.
        _ = try context.evaluate("document.querySelector('#contentBox').getBoundingClientRect();")
        #expect(trace.count == 1)

        // Mutate definite boxes and read offset/client extents: zero full forced layouts!
        let fastValues = try context.evaluate(
            """
            const cb = document.querySelector('#contentBox');
            const bb = document.querySelector('#borderBox');
            const fi = document.querySelector('#fixedInset');
            const ih = document.querySelector('#insideHidden');
            cb.style.width = '140px';
            cb.style.height = '70px';
            bb.style.width = '110px';
            bb.style.minWidth = '130px';
            fi.style.right = '50px';
            [
              cb.offsetWidth, cb.offsetHeight, cb.clientWidth, cb.clientHeight,
              bb.offsetWidth, bb.offsetHeight, bb.clientWidth, bb.clientHeight,
              fi.offsetWidth, fi.offsetHeight, fi.clientWidth, fi.clientHeight,
              ih.offsetWidth, ih.clientHeight
            ].join(',');
            """
        ).description
        #expect(trace.count == 1)
        // cb: 140 + 16 + 4 = 160, 70 + 12 + 4 = 86; client: 156, 82
        // bb: clamped by min-width 130, height 50; client: 126, 46
        // fi: 300 - 20 - 50 = 230, 200 - 10 - 40 = 150; client: 224, 144
        // ih: inside display:none -> 0, 0
        #expect(fastValues == "160,86,156,82,130,50,126,46,230,150,224,144,0,0")

        // Force a full layout and verify exact parity with every fast-pathed number.
        let fullValues = try context.evaluate(
            """
            cb.getBoundingClientRect();
            [
              cb.offsetWidth, cb.offsetHeight, cb.clientWidth, cb.clientHeight,
              bb.offsetWidth, bb.offsetHeight, bb.clientWidth, bb.clientHeight,
              fi.offsetWidth, fi.offsetHeight, fi.clientWidth, fi.clientHeight,
              ih.offsetWidth, ih.clientHeight
            ].join(',');
            """
        ).description
        #expect(trace.count == 2)
        #expect(fullValues == fastValues)

        // Unsafe cases (flex-shrunk child, percentage width) must fall back to full layout.
        let flexWidth = try context.evaluate(
            """
            const fc = document.querySelector('#flexChild');
            fc.style.width = '150px';
            fc.offsetWidth;
            """
        ).description
        #expect(trace.count == 3)
        // 200px flex row with 150px + 120px items shrinks 150px to 200 * 150 / 270 ≈ 111px.
        #expect(flexWidth == "111")

        // A boxless wrapper still exposes its child to the flex container.
        let wrapped = try context.evaluate(
            """
            const wrapper = document.createElement('div');
            wrapper.style.display = 'contents';
            fc.before(wrapper);
            wrapper.appendChild(fc);
            fc.style.width = '180px';
            [fc.offsetWidth, fc.offsetHeight].join(',');
            """
        ).description
        #expect(trace.count == 4)
        #expect(wrapped == "120,30")

        let pctWidth = try context.evaluate(
            """
            const pb = document.querySelector('#pctBox');
            pb.style.width = '40%';
            pb.offsetWidth;
            """
        ).description
        #expect(trace.count == 5)
        #expect(pctWidth == "120")
    }

    @Test func scriptTextContentAndChildTextReplacementUseIncrementalTextReflow() async throws {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let page = Page(
            html: """
                <!doctype html>
                <style>
                  body { margin: 0; }
                  #box { width: 120px; font: 16px sans-serif; }
                </style>
                <div id=box>initial</div>
                """,
            url: URL(string: "https://example.org/")!
        )
        page.forcedLayoutTrace = trace
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 300, height: 200)))
        let context = try #require(try page.scriptRealm(using: session)).context

        // Initial layout.
        _ = try context.evaluate(
            "const box = document.querySelector('#box'); box.getBoundingClientRect().height;"
        )
        #expect(trace.count == 1)
        #expect(trace.entries[0].kind == .full)

        // Setting textContent from JS must use incremental text-reflow, not full layout.
        _ = try context.evaluate("box.textContent = 'updated text'; box.getBoundingClientRect().height;")
        #expect(trace.count == 2)
        #expect(trace.entries[1].kind == .text)

        // Updating textNode.nodeValue must also use incremental text-reflow.
        _ = try context.evaluate("box.firstChild.nodeValue = 'edited'; box.getBoundingClientRect().height;")
        #expect(trace.count == 3)
        #expect(trace.entries[2].kind == .text)

        // Replacing a text child via replaceChild must use incremental text-reflow.
        _ = try context.evaluate(
            "box.replaceChild(document.createTextNode('replaced'), box.firstChild); box.getBoundingClientRect().height;"
        )
        #expect(trace.count == 4)
        #expect(trace.entries[3].kind == .text)

        // Removing and appending a text child must use incremental text-reflow.
        _ = try context.evaluate(
            """
            box.removeChild(box.firstChild);
            box.appendChild(document.createTextNode('swapped'));
            box.getBoundingClientRect().height;
            """
        )
        #expect(trace.count == 5)
        #expect(trace.entries[4].kind == .text)

        // Disconnected textContent writes must not invalidate layout.
        _ = try context.evaluate(
            """
            const detached = document.createElement('div');
            detached.textContent = 'offscreen';
            box.getBoundingClientRect().height;
            """
        )
        #expect(trace.count == 5)

        // Replacing a text node with an element must not use text-only reflow.
        _ = try context.evaluate(
            """
            const child = document.createElement('span');
            child.textContent = 'inner';
            box.replaceChild(child, box.firstChild);
            box.getBoundingClientRect().height;
            """
        )
        #expect(trace.count == 6)
        #expect(trace.entries[5].kind == .flow || trace.entries[5].kind == .full)
    }

    @Test func nonStructuralAttributesSkipInvalidationUnlessSelectedAndClassNameReusesGeometry() async throws
    {
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        let page = Page(
            html: """
                <!doctype html>
                <style>
                  body { margin: 0; }
                  #card { width: 100px; height: 40px; }
                  #card.tinted { color: rgb(20, 40, 60); }
                  #card.wider { width: 160px; }
                  #card[aria-expanded="true"] { width: 140px; }
                  #card[data-expanded="1"] { height: 70px; }
                </style>
                <div id=card>label</div>
                """,
            url: URL(string: "https://example.org/")!
        )
        page.forcedLayoutTrace = trace
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 300, height: 200)))
        let context = try #require(try page.scriptRealm(using: session)).context

        let initial = try context.evaluate(
            "const card = document.querySelector('#card'); const r0 = card.getBoundingClientRect(); r0.width + ',' + r0.height;"
        ).description
        #expect(initial == "100,40")
        #expect(trace.count == 1)

        // Unselected non-structural attributes must not trigger forced layouts or wipe inline styles.
        let afterAttrs = try context.evaluate(
            """
            card.setAttribute('role', 'presentation');
            card.setAttribute('aria-label', 'sample');
            card.setAttribute('tabindex', '-1');
            card.setAttribute('spellcheck', 'false');
            card.setAttribute('autocorrect', 'off');
            card.setAttribute('autocapitalize', 'none');
            card.setAttribute('translate', 'no');
            card.setAttribute('data-note', 'info');
            const rAttrs = card.getBoundingClientRect();
            rAttrs.width + ',' + rAttrs.height;
            """
        ).description
        #expect(afterAttrs == "100,40")
        #expect(trace.count == 1)

        // A paint-only className or setAttribute('class', ...) change must skip full layout rebuild.
        let afterPaintClass = try context.evaluate(
            """
            card.className = 'tinted';
            const r1 = card.getBoundingClientRect();
            card.setAttribute('class', '');
            const r2 = card.getBoundingClientRect();
            [r1.width, r1.height, r2.width, r2.height].join(',');
            """
        ).description
        #expect(afterPaintClass == "100,40,100,40")
        #expect(trace.count == 1)

        // A layout-affecting className change must still rebuild accurately.
        let afterWideClass = try context.evaluate(
            "card.className = 'wider'; card.getBoundingClientRect().width;"
        ).description
        #expect(afterWideClass == "160")
        #expect(trace.count == 2)

        // Selector-matching aria-* and data-* attributes must still invalidate and update layout.
        let afterAriaSelector = try context.evaluate(
            "card.setAttribute('aria-expanded', 'true'); card.getBoundingClientRect().width;"
        ).description
        #expect(afterAriaSelector == "140")
        #expect(trace.count == 3)

        let afterDataSelector = try context.evaluate(
            "card.setAttribute('data-expanded', '1'); card.getBoundingClientRect().height;"
        ).description
        #expect(afterDataSelector == "70")
        #expect(trace.count == 4)
    }

    @Test(arguments: [false, true])
    func stylingNewChildrenBeforeMeasurementReusesLayout(presented: Bool) async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <!doctype html><style>
                body { margin:0 } section { height:130px } .hidden { display:none }
                </style><section></section>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let trace = ForcedLayoutTrace()
        page.forcedLayoutTrace = trace
        let size = CGSize(width: 200, height: 100)
        try await page.prepare(session: session, viewport: .init(size: size))
        let context = try #require(try page.scriptRealm(using: session)).context
        let kept = presented ? page.makeLayout(viewport: size) : nil
        defer { _ = kept?.contentHeight }
        _ = kept?.paint(scroll: 0)
        #expect(try context.evaluate("document.documentElement.scrollHeight").description == "130")
        let before = trace.count
        let hidden = try context.evaluate(
            """
            const root = document.documentElement;
            const a = document.createElement('section'), b = document.createElement('section');
            document.body.appendChild(a);
            a.style.display = 'none';
            document.body.appendChild(b);
            b.classList.add('hidden');
            root.scrollHeight;
            """
        )
        #expect(hidden.description == "130")
        #expect(trace.entries.dropFirst(before).isEmpty)
        let visible = try context.evaluate(
            """
            const c = document.createElement('section');
            document.body.appendChild(c);
            c.style.height = '24px';
            c.style.marginTop = '5px';
            root.scrollHeight;
            """
        )
        #expect(visible.description == "159")
        #expect(trace.entries.dropFirst(before).map(\.kind) == [.flow])

        // Reattaching an old child in its original position must not hide a
        // style change made while it was outside the document.
        let reattached = try context.evaluate(
            """
            c.remove();
            c.style.height = '54px';
            document.body.appendChild(c);
            root.scrollHeight;
            """
        )
        #expect(reattached.description == "189")
    }

    @Test func childListHiddenAndVisibleMutationsReuseLayoutSafely() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <!doctype html><style>
                body { margin: 0 }
                #list > div { height: 20px }
                #scratch > div { height: 30px }
                .hidden { display: none }
                </style>
                <div id="list"><div>a</div><div>b</div></div>
                <div id="scratch"></div>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let trace = ForcedLayoutTrace()
        page.forcedLayoutTrace = trace
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 240, height: 120)))
        let context = try #require(try page.scriptRealm(using: session)).context

        // Establish initial presented layout (retain it because ClientGeometry holds a weak ref).
        let kept = page.makeLayout(viewport: CGSize(width: 240, height: 120))
        defer { _ = kept.contentHeight }
        _ = kept.paint(scroll: 0)
        let before = trace.entries.count

        // Appending and removing display:none elements and scripts must not trigger full rebuild or reflow.
        let h0 = try context.evaluate("document.documentElement.scrollHeight;").description
        #expect(h0 == "120")
        #expect(trace.entries.dropFirst(before).isEmpty, "after h0: \(trace.entries.dropFirst(before))")

        let h1 = try context.evaluate(
            """
            const frame = document.createElement('iframe');
            frame.style.display = 'none';
            document.body.appendChild(frame);
            document.documentElement.scrollHeight;
            """
        ).description
        #expect(h1 == "120")
        #expect(trace.entries.dropFirst(before).isEmpty, "after h1 iframe: \(trace.entries.dropFirst(before))")

        let h2 = try context.evaluate(
            """
            const probe = document.createElement('div');
            probe.className = 'hidden';
            document.body.appendChild(probe);
            document.documentElement.scrollHeight;
            """
        ).description
        #expect(h2 == "120")
        #expect(trace.entries.dropFirst(before).isEmpty, "after h2 div.hidden: \(trace.entries.dropFirst(before))")

        let h3 = try context.evaluate(
            """
            const script = document.createElement('script');
            document.head.appendChild(script);
            document.documentElement.scrollHeight;
            """
        ).description
        #expect(h3 == "120")
        #expect(trace.entries.dropFirst(before).isEmpty, "after h3 script: \(trace.entries.dropFirst(before))")

        let h4 = try context.evaluate(
            """
            frame.remove();
            probe.remove();
            script.remove();
            document.documentElement.scrollHeight;
            """
        ).description
        #expect(h4 == "120")
        #expect(trace.entries.dropFirst(before).isEmpty, "after h4 remove: \(trace.entries.dropFirst(before))")

        // Insert-and-remove before reading geometry is also a no-op.
        let probeHeights = try context.evaluate(
            """
            const temp = document.createElement('div');
            document.documentElement.appendChild(temp);
            temp.remove();
            document.documentElement.scrollHeight;
            """
        ).description
        #expect(probeHeights == "120")
        #expect(trace.entries.dropFirst(before).isEmpty)

        // Appending and removing visible elements uses localized block-reflow instead of full rebuild.
        let visibleHeights = try context.evaluate(
            """
            const scratch = document.getElementById('scratch');
            const items = [];
            for (let i = 0; i < 5; i++) {
                const d = document.createElement('div');
                d.textContent = 'row ' + i;
                scratch.appendChild(d);
                items.push(d);
            }
            const hAdded = document.documentElement.scrollHeight;
            for (const d of items) d.remove();
            const hRemoved = document.documentElement.scrollHeight;
            [hAdded, hRemoved].join(',');
            """
        ).description
        #expect(visibleHeights == "190,120")
        let afterVisible = Array(trace.entries.dropFirst(before))
        #expect(!afterVisible.isEmpty)
        #expect(afterVisible.allSatisfy { $0.kind == .flow })
    }

    @Test(arguments: [
        (
            ".marker + .item { height: 65px }",
            "const n = document.createElement('div'); target.before(n); n.className='marker'; n.style.display='none';",
            ".item",
            "20,65"
        ),
        (
            "",
            "const n = document.createElement('div'); target.after(n); target.style.height='42px'; n.style.display='none';",
            ".item",
            "20,42"
        ),
        (
            "",
            "const p = target.parentNode; target.remove(); p.appendChild(target); target.style.height='33px';",
            ".item",
            "20,33"
        ),
        (
            ".flag { height: 30px }",
            "const n = document.createElement('div'); target.after(n); target.setAttribute('style','height:55px'); n.className='flag';",
            ".item",
            "20,55"
        ),
        (
            "div.item:last-child { height: 50px }",
            "const n = document.createElement('div'); n.style.display='none'; document.getElementById('box').appendChild(n);",
            ".item",
            "50,20"
        ),
        (
            "div.item:last-child > span { display: block; height: 60px }",
            "const n = document.createElement('div'); n.style.display='none'; document.getElementById('box').appendChild(n);",
            ".item > span",
            "60,18"
        ),
        (
            "div.item:nth-child(2) { height: 55px }",
            "const n = document.createElement('div'); n.style.display='none'; const box = document.getElementById('box'); box.insertBefore(n, box.firstChild);",
            ".item",
            "20,55"
        ),
        (
            ".marker + .item { height: 70px }",
            "const n = document.createElement('div'); n.className='marker'; n.style.display='none'; const box = document.getElementById('box'); box.insertBefore(n, box.firstChild);",
            ".item",
            "20,70"
        ),
        (
            ".marker ~ .item { height: 75px }",
            "const n = document.createElement('div'); n.className='marker'; n.style.display='none'; const box = document.getElementById('box'); box.insertBefore(n, box.firstChild);",
            ".item",
            "20,75"
        ),
        (
            "#box:empty { height: 80px }",
            "const n = document.createElement('div'); n.style.display='none'; const box = document.getElementById('box'); box.replaceChildren();",
            "#box",
            "20,80"
        ),
        (
            "#wrap:has(.flag) .item { height: 85px }",
            "const n = document.createElement('div'); n.className='flag'; n.style.display='none'; document.getElementById('box').appendChild(n);",
            ".item",
            "20,85"
        ),
    ])
    func childListReuseRespectsStructuralAndRelativeSelectors(
        css: String,
        script: String,
        selector: String,
        expected: String
    ) async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <!doctype html><style>
                body { margin: 0 }
                .item { height: 20px }
                .item > span { display: block; height: 18px }
                \(css)
                </style>
                <div id="wrap"><div id="box"><div class="item"><span>x</span></div></div></div>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 240, height: 160)))
        let context = try #require(try page.scriptRealm(using: session)).context

        let result = try context.evaluate(
            """
            const target = document.querySelector('\(selector)');
            const h0 = target.getBoundingClientRect().height;
            \(script)
            const h1 = target.getBoundingClientRect().height;
            [h0, h1].join(',');
            """
        ).description
        #expect(result == expected)
    }

    @Test func insertingStyleElementInHeadOrBodyRebuildsStyles() async throws {
        for target in ["document.head", "document.body"] {
            let session = BrowserSession()
            let page = Page(
                html: """
                    <!doctype html><style>
                    body { margin: 0 }
                    #box { height: 20px }
                    </style>
                    <div id="box"></div>
                    """,
                url: URL(string: "https://example.test/")!
            )
            defer { page.close() }
            try await page.prepare(session: session, viewport: .init(size: CGSize(width: 240, height: 160)))
            _ = page.makeLayout(viewport: CGSize(width: 240, height: 160)).paint(scroll: 0)
            let context = try #require(try page.scriptRealm(using: session)).context

            let heights = try context.evaluate(
                """
                const box = document.getElementById('box');
                const h0 = box.getBoundingClientRect().height;
                const s = document.createElement('style');
                s.textContent = '#box { height: 64px }';
                \(target).appendChild(s);
                const h1 = box.getBoundingClientRect().height;
                [h0, h1].join(',');
                """
            ).description
            #expect(heights == "20,64")
        }
    }
}
