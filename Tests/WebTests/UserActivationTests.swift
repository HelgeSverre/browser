import DOM
import Foundation
import Networking
import Synchronization
import Testing

@testable import Web

struct UserActivationTests {
    private let url = URL(string: "https://input.test/")!

    @Test func activationReflectsNativeDispatchAndExpiresOnThePageClock() async throws {
        let page = Page(
            html: """
                <button>Go</button>
                <script>
                const state = navigator.userActivation;
                const button = document.querySelector("button");
                const seen = [];
                function record() {
                    seen.push(state.isActive ? "active" : state.hasBeenActive ? "past" : "never");
                    document.title = seen.join(",");
                }
                for (const event of ["mouseover", "mousedown", "click", "keydown", "keyup"])
                    document.addEventListener(event, record);
                button.dispatchEvent(new MouseEvent("mousedown", {bubbles: true}));
                button.click();
                </script>
                """,
            url: url
        )
        defer { page.close() }
        let session = BrowserSession()
        let clock = Mutex(ContinuousClock.now)
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        #expect(page.title == "never,never")
        func send(_ action: DocumentInput.Action) async throws {
            let input = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            _ = try await page.runDueTask(session: session, input: input)
        }
        let escape = KeyboardEventDetails(key: "Escape", code: "Escape")
        try await send(.key(escape, down: true))
        let button = try #require(page.document.descendants.first { $0.tag == "button" })
        let target = ObjectIdentifier(button)
        try await send(.pointer(.down, target: target, focus: nil, mouse: MouseEventDetails()))
        #expect(page.title == "never,never,never,never,active")
        clock.withLock { $0 += .milliseconds(4999) }
        try await send(.key(escape, down: false))
        clock.withLock { $0 += .milliseconds(1) }
        try await send(.pointer(.up, target: target, focus: nil, mouse: MouseEventDetails()))
        try await send(.key(KeyboardEventDetails(key: "a", code: "KeyA"), down: true))
        #expect(page.title == "never,never,never,never,active,active,past,active")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func onlyOneOpenSucceedsPerTrustedClick() async throws {
        let openings = Mutex(0)
        let context = AuxiliaryContext { command in
            if case .open(let child) = command {
                openings.withLock { $0 += 1 }
                child.close()
            }
        }
        defer { context.close() }
        var root = InlineFrameContext.root
        root.window = WindowIdentity(context: context)
        let page = Page(
            html: """
                <button>Open</button>
                <script>
                const button = document.querySelector("button");
                const state = navigator.userActivation;
                button.onclick = () => {
                    const first = open();
                    const second = open();
                    document.title = [!!first, !!second, state.isActive, state.hasBeenActive].join("/");
                };
                setTimeout(() => button.click(), 0);
                </script>
                """,
            url: url,
            scripting: true,
            navigationContext: .sameSite,
            inlineFrameContext: root
        )
        defer { page.close() }
        let session = BrowserSession()
        let now = ContinuousClock.now
        try await page.prepare(session: session, now: { now })
        try context.commit(page.windowDocument, navigation: nil, log: nil, at: now)
        _ = try await page.runDueTask(session: session)
        #expect(page.title == "false/false/false/false")
        let button = try #require(page.document.descendants.first { $0.tag == "button" })
        for phase in [DocumentInput.PointerPhase.down, .up] {
            let input = DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(
                    phase,
                    target: ObjectIdentifier(button),
                    focus: nil,
                    mouse: MouseEventDetails()
                )
            )
            _ = try await page.runDueTask(session: session, input: input)
        }
        #expect(page.title == "true/false/false/true")
        #expect(openings.withLock { $0 } == 1)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func userActivationIsAWindowOnlySameObject() async throws {
        let page = Page(
            html: """
                <script>
                const state = navigator.userActivation;
                const getter = Object.getOwnPropertyDescriptor(UserActivation.prototype, "isActive").get;
                function rejects(call) {
                    try { call() } catch (error) { return error instanceof TypeError }
                    return false;
                }
                if (state instanceof UserActivation && state === navigator.userActivation &&
                    rejects(() => new UserActivation()) && rejects(() => getter.call({})))
                    document.title = "pass";
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "pass")
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        #expect(
            await worker.run("typeof UserActivation + '/' + typeof navigator.userActivation")
                == .value("undefined/undefined")
        )
    }

    @Test func activationReachesAncestorsAndSameOriginDescendantsButConsumptionReachesAllFrames() {
        let time = ContinuousClock.now
        let origin = WindowOrigin(url, sandboxed: false)
        let other = WindowOrigin(URL(string: "https://other.test/")!, sandboxed: false)
        func frame(_ origin: WindowOrigin, in parent: WindowDocument? = nil) -> WindowDocument {
            let window = WindowIdentity(embedder: parent)
            let document = WindowDocument(window: window, origin: origin)
            window.activate(document)
            parent?.frames.append(window)
            return document
        }
        let top = frame(other)
        let source = frame(origin, in: top)
        let sibling = frame(origin, in: top)
        let crossOrigin = frame(other, in: source)
        let nested = frame(origin, in: crossOrigin)
        let key = DocumentInput.Action.key(KeyboardEventDetails(key: "Enter", code: "Enter"), down: true)
        source.notifyActivation(key, at: time)
        #expect(top.activation.isActive(at: time))
        #expect(source.activation.isActive(at: time))
        #expect(nested.activation.isActive(at: time))
        #expect(!crossOrigin.activation.hasBeenActive)
        #expect(!sibling.consumeActivation(at: time))
        sibling.notifyActivation(key, at: time)
        #expect(nested.consumeActivation(at: time))
        for document in [top, source, nested, sibling] {
            #expect(!document.consumeActivation(at: time))
            #expect(document.activation.hasBeenActive)
        }
        #expect(!crossOrigin.activation.hasBeenActive)
        source.notifyActivation(key, at: time)
        let replacement = WindowDocument(window: source.window, origin: origin)
        #expect(replacement.activation.hasBeenActive)
        #expect(!replacement.activation.isActive(at: time))
        #expect(!WindowDocument(window: source.window, origin: other).activation.hasBeenActive)
        source.window.activate(replacement)
        replacement.notifyActivation(key, at: time)
        #expect(!nested.consumeActivation(at: time))
        #expect(replacement.consumeActivation(at: time))
        nested.notifyActivation(key, at: time)
        #expect(!top.activation.isActive(at: time))
    }
}
