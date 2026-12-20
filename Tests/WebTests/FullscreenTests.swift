import DOM
import Foundation
import Networking
import Testing

@testable import Web

@Suite struct FullscreenTests {
    private let origin = URL(string: "https://fullscreen.test/")!

    @Test func requestAndEscapeExitFollowATrustedPointer() async throws {
        let page = Page(
            html: """
                <div id=target></div><button id=activate>Start</button>
                <script>
                const target = document.getElementById("target");
                const activate = document.getElementById("activate");
                const events = [];
                document.addEventListener("fullscreenchange", () =>
                    events.push(document.fullscreenElement === target ? "entered" : "exited"));
                document.addEventListener("keydown", () => events.push("key"));
                activate.addEventListener("mousedown", () => target.requestFullscreen().then(() => {
                    document.title = [document.fullscreenEnabled, document.fullscreenElement === target, events].join("/");
                }));
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let button = try #require(page.document.descendants.first { $0["id"] == "activate" })
        let input = DocumentInput(
            documentID: ObjectIdentifier(page.document),
            action: .pointer(
                .down,
                target: ObjectIdentifier(button),
                focus: nil,
                mouse: MouseEventDetails()
            )
        )
        _ = try await page.runDueTask(session: session, input: input)
        #expect(page.title == "true/true/entered")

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
        _ = try await page.evaluateConsole(
            "document.title = [document.fullscreenElement === null, events].join('/')",
            in: page.console,
            session: session
        )
        #expect(page.title == "true/entered,exited")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func requestWithoutActivationRejectsAndReportsAnErrorEvent() async throws {
        let page = Page(
            html: """
                <div id=target></div>
                <script>
                const target = document.getElementById("target");
                let errorEvent = false;
                document.addEventListener("fullscreenerror", () => errorEvent = true);
                target.requestFullscreen().catch(error => {
                    document.title = [error.name, errorEvent, document.fullscreenElement === null].join("/");
                });
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "NotAllowedError/true/true")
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
        try await page.prepare(session: session)
        let frame = try #require(page.inlineFrames.values.first)
        let child = frame.page
        let button = try #require(child.document.descendants.first { $0["id"] == "activate" })

        _ = try await page.runDueTask(
            session: session,
            input: DocumentInput(
                documentID: ObjectIdentifier(child.document),
                action: .pointer(
                    .down,
                    target: ObjectIdentifier(button),
                    focus: nil,
                    mouse: MouseEventDetails()
                )
            )
        )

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
        try await page.prepare(session: session)
        let child = try #require(page.inlineFrames.values.first?.page)
        let button = try #require(child.document.descendants.first { $0["id"] == "activate" })

        _ = try await page.runDueTask(
            session: session,
            input: DocumentInput(
                documentID: ObjectIdentifier(child.document),
                action: .pointer(
                    .down,
                    target: ObjectIdentifier(button),
                    focus: nil,
                    mouse: MouseEventDetails()
                )
            )
        )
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
        try await page.prepare(session: session)
        let target = try #require(page.document.descendants.first { $0["id"] == "target" })
        let button = try #require(page.document.descendants.first { $0["id"] == "activate" })

        _ = try await page.runDueTask(
            session: session,
            input: DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(
                    .down,
                    target: ObjectIdentifier(button),
                    focus: nil,
                    mouse: MouseEventDetails()
                )
            )
        )
        #expect(page.document.fullscreenElement === target)
        #expect(target.parent?.remove(target) == true)
        #expect(page.document.fullscreenElement == nil)
        #expect(page.document.topLayerElements.isEmpty)
    }
}
