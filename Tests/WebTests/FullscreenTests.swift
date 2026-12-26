import DOM
import Foundation
import Networking
import Testing

@testable import Web

@Suite struct FullscreenTests {
    private let origin = URL(string: "https://fullscreen.test/")!

    private func requestFullscreen(
        using button: Node,
        in document: Node,
        page: Page,
        session: BrowserSession
    ) async throws {
        _ = try await page.runDueTask(
            session: session,
            input: DocumentInput(
                documentID: ObjectIdentifier(document),
                action: .pointer(
                    .down,
                    target: ObjectIdentifier(button),
                    focus: nil,
                    mouse: MouseEventDetails()
                )
            )
        )
    }

    private func requestNativeVideoFullscreen(
        _ video: Node,
        in document: Node,
        page: Page,
        session: BrowserSession
    ) async throws {
        _ = try await page.runDueTask(
            session: session,
            input: DocumentInput(
                documentID: ObjectIdentifier(document),
                action: .fullscreenVideo(ObjectIdentifier(video))
            )
        )
    }

    @Test func requestAndEscapeExitFollowATrustedPointer() async throws {
        let page = Page(
            html: """
                <div id=target></div><button id=activate>Start</button>
                <script>
                const target = document.getElementById("target");
                const activate = document.getElementById("activate");
                const events = [];
                document.addEventListener("keydown", () => events.push("key"));
                activate.addEventListener("mousedown", () => {
                    const request = target.requestFullscreen();
                    document.addEventListener("fullscreenchange", event => {
                        events.push(document.fullscreenElement === target ? "entered" : "exited");
                        document.title = [event.bubbles, event.composed, events].join("/");
                    });
                    request.then(() => events.push("resolved"));
                });
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(session: session, now: { now })
        let button = try #require(page.document.descendants.first { $0["id"] == "activate" })
        try await requestFullscreen(using: button, in: page.document, page: page, session: session)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.title == "true/true/resolved,entered")

        let exit = try await page.runDueTask(
            session: session,
            input: DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .key(KeyboardEventDetails(key: "Escape", code: "Escape"), down: true)
            )
        )
        #expect(exit?.canceled == true)
        #expect(exit?.handledKeyboardActivation == true)
        #expect(page.document.fullscreenElement == nil)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.title == "true/true/resolved,entered,exited")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func requestWithoutActivationRejectsAndReportsAnErrorEvent() async throws {
        let page = Page(
            html: """
                <div id=target></div>
                <script>
                const target = document.getElementById("target");
                let rejection;
                target.requestFullscreen().catch(error => {
                    rejection = error.name;
                });
                target.remove();
                document.addEventListener("fullscreenerror", event => {
                    document.title = [rejection, event.target === document, event.composed,
                        document.fullscreenElement === null].join("/");
                });
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.title == "NotAllowedError/true/true/true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func documentFullscreenMembersAreInheritedAndInactiveDocumentsAreDisabled() async throws {
        // A windowed navigation runs the parser before committing the new
        // document to its existing browsing context.
        var root = InlineFrameContext.root
        root.window = WindowIdentity()
        let page = Page(
            html: """
                <script>
                const parsed = document.implementation.createHTMLDocument();
                document.title = [
                    typeof Document.prototype.exitFullscreen,
                    document.exitFullscreen === Document.prototype.exitFullscreen,
                    document.fullscreenEnabled,
                    document.fullscreen,
                    document.fullscreenElement === null,
                    typeof parsed.exitFullscreen,
                    parsed.fullscreenEnabled,
                    parsed.fullscreen,
                    parsed.fullscreenElement === null,
                ].join('/');
                parsed.exitFullscreen().catch(error => document.title += '/' + error.name);
                </script>
                """,
            url: origin,
            scripting: true,
            navigationContext: .sameSite,
            inlineFrameContext: root
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "function/true/true/false/true/function/false/false/true/TypeError")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func sameOriginFramePromotesItsContainerAndEscapeExitsTheTree() async throws {
        let page = Page(
            html: """
                <iframe id=frame srcdoc="<div id=target></div><button id=activate>Start</button><script>
                const target = document.getElementById('target');
                document.getElementById('activate').addEventListener('mousedown', () =>
                    target.requestFullscreen().then(() => document.title = String(document.fullscreenElement === target)));
                </script>"></iframe>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(session: session, now: { now })
        let frame = try #require(page.inlineFrames.values.first)
        let child = frame.page
        let button = try #require(child.document.descendants.first { $0["id"] == "activate" })

        try await requestFullscreen(using: button, in: child.document, page: page, session: session)

        #expect(child.title == "true")
        #expect(page.document.fullscreenElement === frame.element)
        #expect(child.document.fullscreenElement?["id"] == "target")
        #expect(
            page.document.topLayerElements.map(ObjectIdentifier.init) == [ObjectIdentifier(frame.element)]
        )

        let exit = try await page.runDueTask(
            session: session,
            input: DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .key(KeyboardEventDetails(key: "Escape", code: "Escape"), down: true)
            )
        )
        #expect(exit?.canceled == true)
        #expect(page.document.fullscreenElement == nil)
        #expect(child.document.fullscreenElement == nil)
    }

    @Test func explicitNoneContainerPolicyOverridesSameOriginAndLegacyPermission() async throws {
        let page = Page(
            html: """
                <iframe allow="fullscreen 'none'" allowfullscreen srcdoc="<div id=target></div><button id=activate>Start</button><script>
                const target = document.getElementById('target');
                document.getElementById('activate').addEventListener('mousedown', () =>
                    target.requestFullscreen().catch(error => document.title = error.name));
                </script>"></iframe>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(session: session, now: { now })
        let child = try #require(page.inlineFrames.values.first?.page)
        let button = try #require(child.document.descendants.first { $0["id"] == "activate" })

        try await requestFullscreen(using: button, in: child.document, page: page, session: session)
        #expect(child.title == "InvalidStateError")
        #expect(page.document.fullscreenElement == nil)
    }

    @Test func removingFullscreenElementClearsStoredTopLayerState() async throws {
        let page = Page(
            html: """
                <div id=target></div><button id=activate>Start</button>
                <script>
                const target = document.getElementById('target');
                document.getElementById('activate').addEventListener('mousedown', () => target.requestFullscreen());
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(session: session, now: { now })
        let target = try #require(page.document.descendants.first { $0["id"] == "target" })
        let button = try #require(page.document.descendants.first { $0["id"] == "activate" })

        try await requestFullscreen(using: button, in: page.document, page: page, session: session)
        #expect(page.document.fullscreenElement === target)
        #expect(target.parent?.remove(target) == true)
        #expect(page.document.fullscreenElement == nil)
        #expect(page.document.topLayerElements.isEmpty)
    }

    @Test func displayModeFollowsRootFullscreenAcrossFramesAndDetachment() async throws {
        let page = Page(
            html: """
                <style>
                #state { width: 11px }
                @media (display-mode: fullscreen) { #state { width: 22px } }
                </style>
                <div id=target></div><div id=state></div><button id=activate>Start</button>
                <iframe srcdoc="<script>
                const mode = matchMedia('(display-mode: fullscreen)');
                let changes = 0;
                mode.addEventListener('change', () => {
                    changes += 1;
                    document.title = [mode.matches, changes].join('/');
                });
                document.title = [mode.matches, changes].join('/');
                </script>"></iframe>
                <script>
                const target = document.getElementById('target');
                const mode = matchMedia('(display-mode: fullscreen)');
                const browser = matchMedia('(display-mode: browser)');
                const available = matchMedia('(display-mode)');
                const unsupported = ['standalone', 'minimal-ui', 'picture-in-picture']
                    .map(value => matchMedia(`(display-mode: ${value})`));
                const notStandalone = matchMedia('not (display-mode: standalone)');
                let changes = 0;
                mode.addEventListener('change', () => {
                    changes += 1;
                    document.title = [
                        mode.matches, browser.matches, available.matches,
                        ...unsupported.map(query => query.matches),
                        notStandalone.matches, changes,
                    ].join('/');
                });
                document.title = [
                    mode.matches, browser.matches, available.matches,
                    ...unsupported.map(query => query.matches),
                    notStandalone.matches, changes,
                ].join('/');
                document.getElementById('activate').addEventListener('mousedown', () => target.requestFullscreen());
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(session: session, now: { now })
        let target = try #require(page.document.descendants.first { $0["id"] == "target" })
        let state = try #require(page.document.descendants.first { $0["id"] == "state" })
        let button = try #require(page.document.descendants.first { $0["id"] == "activate" })
        let child = try #require(page.inlineFrames.values.first?.page)

        #expect(page.computedStyle(for: state)["width"] == "11px")
        #expect(page.title == "false/true/true/false/false/false/true/0")
        #expect(child.title == "false/0")
        try await requestFullscreen(using: button, in: page.document, page: page, session: session)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.computedStyle(for: state)["width"] == "22px")
        #expect(page.title == "true/false/true/false/false/false/true/1")
        #expect(child.title == "true/1")
        _ = try await page.evaluateConsole(
            "matchMedia('(display-mode: fullscreen)').matches",
            in: page.console,
            session: session
        )
        #expect(page.console.snapshot.last?.text == "true")

        #expect(target.parent?.remove(target) == true)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.computedStyle(for: state)["width"] == "11px")
        #expect(page.title == "false/true/true/false/false/false/true/2")
        #expect(child.title == "false/2")
    }

    @Test(arguments: [false, true])
    func documentElementFullscreenTracksEachViewport(queuesResizeBeforeFullscreen: Bool) async throws {
        let primingResizeListener =
            queuesResizeBeforeFullscreen
            ? "addEventListener('resize', () => {}, { once: true });"
            : ""
        let page = Page(
            html: """
                <style>html,body,video { width:100%; height:100%; margin:0 }</style>
                <video id=video></video><button id=activate>Start</button>
                <script>
                const events = [];
                const updateTitle = () => document.title = events.join('/');
                \(primingResizeListener)
                document.addEventListener('fullscreenchange', () => {
                    events.push(`change:${innerWidth}`);
                    updateTitle();
                });
                document.getElementById('activate').addEventListener('mousedown', () =>
                    document.documentElement.requestFullscreen().then(() => {
                        events.push(`resolved:${innerWidth}`);
                        addEventListener('resize', () => {
                            events.push(`resize:${innerWidth}`);
                            updateTitle();
                        }, { once: true });
                        updateTitle();
                    }));
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(session: session, now: { now })
        let html = try #require(page.document.children.first { $0.tag == "html" })
        let video = try #require(page.document.descendants.first { $0["id"] == "video" })
        let button = try #require(page.document.descendants.first { $0["id"] == "activate" })

        _ = page.layout(viewport: CGSize(width: 240, height: 160))
        if queuesResizeBeforeFullscreen {
            _ = page.layout(viewport: CGSize(width: 260, height: 160))
        }
        page.fullscreenViewportDidSettle(false)
        try await requestFullscreen(using: button, in: page.document, page: page, session: session)
        #expect(page.document.fullscreenElement === html)
        for viewport in [CGSize(width: 320, height: 180), CGSize(width: 640, height: 360)] {
            let result = page.layout(viewport: viewport)
            #expect(result.frames[ObjectIdentifier(html)] == CGRect(origin: .zero, size: viewport))
            let frame = try #require(result.frames[ObjectIdentifier(video)])
            #expect(frame.width > 0 && frame.height > 0)
        }
        page.fullscreenViewportDidSettle(true)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.title == "resolved:640/resize:640/change:640")
    }

    @Test func fullscreenReversalResolvesBeforeItsDeduplicatedChangeEvent() async throws {
        let page = Page(
            html: """
                <title>pending</title>
                <div id=target></div><button id=activate>Start</button>
                <script>
                const target = document.getElementById('target');
                const events = [];
                const updateTitle = () => document.title = events.join('/');
                document.addEventListener('fullscreenchange', event => {
                    events.push(`change:${event.target === target}:${document.fullscreenElement === null}`);
                    updateTitle();
                });
                document.getElementById('activate').addEventListener('mousedown', () => {
                    target.requestFullscreen().then(() => {
                        events.push('entered');
                        updateTitle();
                    });
                    document.exitFullscreen().then(() => {
                        events.push('exited');
                        updateTitle();
                    });
                });
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(session: session, now: { now })
        let button = try #require(page.document.descendants.first { $0["id"] == "activate" })

        page.fullscreenViewportDidSettle(false)
        try await requestFullscreen(using: button, in: page.document, page: page, session: session)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.title == "pending")
        #expect(page.document.fullscreenElement == nil)

        page.fullscreenViewportDidSettle(true)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.title == "pending")
        page.fullscreenViewportDidSettle(false)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.title == "entered/exited/change:true:true")
        #expect(page.document.fullscreenElement == nil)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func nonRootFullscreenOverridesSizingTransformsAndFrameChrome() async throws {
        let page = Page(
            html: """
                <style>
                #target {
                    min-width:500px; max-width:20px; min-height:400px; max-height:10px;
                    transform:translate(40px, 30px); border:9px solid red; padding:7px;
                    border-radius:40px;
                }
                </style>
                <iframe id=target></iframe><button id=activate>Start</button>
                <script>
                const target = document.getElementById('target');
                const zero = value => value === '0' || value === '0px';
                document.getElementById('activate').addEventListener('mousedown', () =>
                    target.requestFullscreen().then(() => {
                        const style = getComputedStyle(target);
                        document.title = String(
                            zero(style.minWidth) && style.maxWidth === 'none' &&
                            zero(style.minHeight) && style.maxHeight === 'none' &&
                            style.transform === 'none' && style.borderTopStyle === 'none' &&
                            zero(style.paddingTop));
                    }));
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(session: session, now: { now })
        let target = try #require(page.document.descendants.first { $0["id"] == "target" })
        let button = try #require(page.document.descendants.first { $0["id"] == "activate" })

        try await requestFullscreen(using: button, in: page.document, page: page, session: session)
        #expect(page.title == "true")
        let result = page.layout(viewport: CGSize(width: 320, height: 180))
        #expect(result.frames[ObjectIdentifier(target)] == CGRect(x: 0, y: 0, width: 320, height: 180))
        // The rounded corner shows the backdrop, which belongs to the same element.
        let corner = result.hitRegions.last { $0.contains(CGPoint(x: 1, y: 1)) }
        #expect(corner?.nodeID == ObjectIdentifier(target))
    }

    @Test func documentElementFullscreenPreservesRootAuthorGeometry() async throws {
        let page = Page(
            html: """
                <style>html { width:70%; height:60%; margin:5px; transform:translate(19px, 13px) }</style>
                <button id=activate>Start</button>
                <script>
                document.getElementById('activate').addEventListener('mousedown', () =>
                    document.documentElement.requestFullscreen().then(() => {
                        const style = getComputedStyle(document.documentElement);
                        document.title = String(
                            style.width === '70%' && style.height === '60%' && style.marginTop === '5px' &&
                            style.transform === 'matrix(1, 0, 0, 1, 19, 13)');
                    }));
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(session: session, now: { now })
        let button = try #require(page.document.descendants.first { $0["id"] == "activate" })

        try await requestFullscreen(using: button, in: page.document, page: page, session: session)
        #expect(page.title == "true")
    }

    @Test func nativeVideoFullscreenUsesTheFullscreenAPIWithoutControls() async throws {
        let page = Page(
            html: """
                <video id=target></video>
                <script>
                const target = document.getElementById('target');
                document.addEventListener('fullscreenchange', () =>
                    document.title = String(document.fullscreenElement === target));
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let video = try #require(page.document.descendants.first { $0["id"] == "target" })

        try await requestNativeVideoFullscreen(video, in: page.document, page: page, session: session)

        #expect(page.document.fullscreenElement === video)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.title == "true")
    }

    @Test func staleOrDisallowedNativeVideoCommandDoesNotEnterFullscreen() async throws {
        let page = Page(
            html: """
                <video id=stale></video>
                <iframe allow="fullscreen 'none'" srcdoc="<video id=denied></video>"></iframe>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let stale = try #require(page.document.descendants.first { $0["id"] == "stale" })
        let child = try #require(page.inlineFrames.values.first?.page)
        let denied = try #require(child.document.descendants.first { $0["id"] == "denied" })
        #expect(stale.parent?.remove(stale) == true)

        try await requestNativeVideoFullscreen(stale, in: page.document, page: page, session: session)
        try await requestNativeVideoFullscreen(denied, in: child.document, page: page, session: session)

        #expect(page.document.fullscreenElement == nil)
        #expect(child.document.fullscreenElement == nil)
    }

    @Test func webkitFullscreenAliasesDelegateToStandardFullscreenAPI() async throws {
        let page = Page(
            html: """
                <div id=target></div><button id=enter>Enter</button><button id=exit>Exit</button>
                <script>
                const target = document.getElementById("target");
                const parsed = document.implementation.createHTMLDocument();
                const report = [];
                report.push([
                    typeof Element.prototype.webkitRequestFullscreen,
                    target.webkitRequestFullscreen === Element.prototype.webkitRequestFullscreen,
                    typeof Document.prototype.webkitExitFullscreen,
                    document.webkitExitFullscreen === Document.prototype.webkitExitFullscreen,
                    document.webkitFullscreenEnabled,
                    document.webkitIsFullScreen,
                    document.webkitCurrentFullScreenElement === null,
                    parsed.webkitFullscreenEnabled,
                    parsed.webkitIsFullScreen,
                    parsed.webkitCurrentFullScreenElement === null,
                ].join(","));
                document.getElementById("enter").addEventListener("mousedown", () => {
                    target.webkitRequestFullscreen().then(() => {
                        report.push([
                            document.fullscreenElement === target,
                            document.webkitCurrentFullScreenElement === target,
                            document.fullscreen,
                            document.webkitIsFullScreen,
                        ].join(","));
                        document.title = report.join("|");
                    });
                });
                document.getElementById("exit").addEventListener("mousedown", () => {
                    document.webkitExitFullscreen().then(() => {
                        report.push([
                            document.fullscreenElement === null,
                            document.webkitCurrentFullScreenElement === null,
                            document.fullscreen,
                            document.webkitIsFullScreen,
                        ].join(","));
                        document.title = report.join("|");
                    });
                });
                parsed.webkitExitFullscreen().catch(error => {
                    report.push(error.name);
                    document.title = report.join("|");
                });
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(session: session, now: { now })
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.title == "function,true,function,true,true,false,true,false,false,true|TypeError")

        let enter = try #require(page.document.descendants.first { $0["id"] == "enter" })
        try await requestFullscreen(using: enter, in: page.document, page: page, session: session)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.document.fullscreenElement?["id"] == "target")
        #expect(
            page.title
                == "function,true,function,true,true,false,true,false,false,true|TypeError|true,true,true,true"
        )

        let exit = try #require(page.document.descendants.first { $0["id"] == "exit" })
        try await requestFullscreen(using: exit, in: page.document, page: page, session: session)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.document.fullscreenElement == nil)
        #expect(
            page.title
                == "function,true,function,true,true,false,true,false,false,true|TypeError|true,true,true,true|true,true,false,false"
        )
        #expect(page.diagnostics.isEmpty)
    }
}
