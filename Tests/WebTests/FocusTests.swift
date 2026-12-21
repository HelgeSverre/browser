import DOM
import Foundation
import Graphics
import Layout
import Networking
import Synchronization
import Testing

@testable import Web

@Suite struct FocusTests {
    private let origin = URL(string: "https://example.test/")!

    @Test func documentHasFocusTracksTheActiveDocumentAndTopLevelFocus() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <iframe srcdoc='<input id=child>'></iframe>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)

        let bridge = try #require(try page.scriptRealm(using: session))
        #expect(
            try bridge.context.evaluate(
                """
                const frame = document.querySelector('iframe');
                const field = frame.contentDocument.querySelector('#child');
                field.focus();
                const detached = document.implementation.createHTMLDocument('detached');
                let badReceiver;
                try { Document.prototype.hasFocus.call({}); } catch (error) { badReceiver = error.name; }
                [typeof Document.prototype.hasFocus, document.hasFocus(), frame.contentDocument.hasFocus(),
                 document.activeElement === frame, detached.hasFocus(), badReceiver].join('|');
                """
            ).description == "function|true|true|true|false|TypeError"
        )
        #expect(
            try bridge.context.evaluate(
                "document.body.tabIndex = 0; document.body.focus(); document.querySelector('iframe').contentDocument.hasFocus()"
            ).isTruthy == false
        )
        _ = try bridge.context.evaluate("field.focus()")
        #expect(
            try bridge.context.evaluate(
                "[document.hasFocus(), document.querySelector('iframe').contentDocument.hasFocus(), document.activeElement === document.querySelector('iframe')].join('|')"
            ).description == "true|true|true"
        )

        page.visibility.focused = false
        #expect(
            try bridge.context.evaluate(
                "document.hasFocus() || document.querySelector('iframe').contentDocument.hasFocus()"
            ).isTruthy == false
        )
    }

    @Test func documentHasFocusRemainsAvailableAcrossAnimationFrames() async throws {
        let session = BrowserSession()
        let clock = Mutex(ContinuousClock.now)
        let page = Page(
            html: """
                <script>
                  requestAnimationFrame(() => {
                    const first = document.hasFocus();
                    requestAnimationFrame(() => { document.title = first + '|' + document.hasFocus(); });
                  });
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        let first = try #require(page.nextTaskDeadline)
        clock.withLock { $0 = first + .milliseconds(20) }
        _ = try await page.runDueTask(session: session)
        let second = try #require(page.nextTaskDeadline)
        clock.withLock { $0 = second + .milliseconds(20) }
        _ = try await page.runDueTask(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|true")
    }

    @Test func nativeEditingFollowsTheHitControlWhileEachTreeSeesItsOwnFocus() async throws {
        let page = Page(
            html: """
                <section></section><script>
                const host = document.querySelector('section');
                const root = host.attachShadow({mode:'closed'});
                const field = root.appendChild(document.createElement('input'));
                const events = [];
                for (const type of ['mousedown', 'focusin', 'click', 'keydown', 'input']) {
                    document.addEventListener(type, e => {
                        if (e.target === host && e.composed) events.push(type);
                        document.title = events.join(' ');
                    });
                }
                field.addEventListener('input', () => {
                    if (document.activeElement === host && root.activeElement === field) {
                        events.push(field.value);
                    }
                });
                field.onblur = () => { document.title = String(root.activeElement === null) };
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        let viewport = CGSize(width: 300, height: 120)
        try await page.prepare(session: session, viewport: LayoutViewport(size: viewport))
        let field = try #require(page.document.flatTreeDescendants.first { $0.tag == "input" })
        let host = try #require(field.parent?.documentFragmentHost)
        let hit = try #require(
            page.layout(viewport: viewport).hitRegions.first { $0.nodeID == ObjectIdentifier(field) }
        )
        func send(_ action: DocumentInput.Action) async throws {
            let input = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            _ = try await page.runDueTask(session: session, input: input)
        }
        var mouse = MouseEventDetails()
        mouse.clientX = hit.rect.midX
        mouse.clientY = hit.rect.midY
        mouse.buttons = 1
        try await send(.pointer(.down, target: hit.nodeID, focus: hit.focusID, mouse: mouse))
        #expect(host.userActionState.isSuperset(of: [.hover, .active, .focusWithin]))
        mouse.buttons = 0
        try await send(.pointer(.up, target: hit.nodeID, focus: hit.focusID, mouse: mouse))
        try await send(.key(KeyboardEventDetails(key: "a", code: "KeyA"), down: true))
        #expect(page.title == "mousedown focusin click keydown a input")
        try await send(.focus(nil))
        #expect(page.title == "true")
        #expect(!host.userActionState.contains(.focusWithin))
    }

    @Test func scriptCannotFocusNonRenderedElementsBeforeFirstPaint() async throws {
        let page = Page(
            html: """
                <style>section { display:none } input { visibility:hidden }</style>
                <section><button>Hidden</button></section><input>
                <script>
                  document.querySelector("button").focus();
                  document.querySelector("input").focus();
                  document.title = String(document.activeElement === document.body);
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true")
    }

    @Test func scriptFocusTracksTheActiveElementAndDispatchesTransitions() async throws {
        let page = Page(
            html: """
                <style>
                  #second:focus-visible { height: 23px }
                  #container:focus-within { width: 41px }
                </style>
                <div id=container><button id=first></button><div id=second tabindex=-1></div></div>
                <script>
                  let first = document.getElementById('first');
                  let second = document.getElementById('second');
                  let events = '';
                  first.addEventListener('blur', event => { events += event.relatedTarget === second ? 'b' : 'B'; });
                  first.addEventListener('focusout', event => { events += event.relatedTarget === second ? 'o' : 'O'; });
                  second.addEventListener('focus', event => { events += event.relatedTarget === first ? 'f' : 'F'; });
                  second.addEventListener('focusin', event => { events += event.relatedTarget === first ? 'i' : 'I'; });
                  first.focus();
                  if (!first.matches(':focus-visible')) events += 'missing-ring';
                  second.focus({ preventScroll: true, focusVisible: true });
                  document.title = (document.activeElement === second) + ':' + second.tabIndex + ':' + events;
                </script>
                """,
            url: origin
        )

        try await page.prepare(session: BrowserSession())

        #expect(page.title == "true:-1:bofi")
        #expect(page.diagnostics.isEmpty)
        let second = try #require(page.document.descendants.first { $0["id"] == "second" })
        let container = try #require(page.document.descendants.first { $0["id"] == "container" })
        let layout = page.layout(viewport: CGSize(width: 100, height: 100))
        #expect(layout.frames[ObjectIdentifier(second)]?.height == 23)
        #expect(layout.frames[ObjectIdentifier(container)]?.width == 41)
    }

    @Test func focusListenersMeasureTheCurrentStyleInTheSameTurn() async throws {
        let page = Page(
            html: """
                <style>div { width: 20px; height: 10px } div:focus { width: 80px }</style>
                <div tabindex=0></div>
                <script>
                  const box = document.querySelector('div');
                  const width = () => box.getBoundingClientRect().width;
                  const widths = [width()];
                  box.addEventListener('focus', () => widths.push(width()));
                  box.addEventListener('blur', () => widths.push(width()));
                  box.focus();
                  box.blur();
                  document.title = widths.join();
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let viewport = LayoutViewport(size: CGSize(width: 240, height: 100))
        try await page.prepare(session: BrowserSession(), viewport: viewport)
        #expect(page.title == "20,80,20")
    }

    @Test func focusReconcilesTreeChangesAndDoesNotResumeAReentrantTransition() {
        let document = Node(tag: "#document")
        let root = Node(tag: "html")
        let firstParent = Node(tag: "section")
        let secondParent = Node(tag: "section")
        let first = Node(tag: "button")
        let second = Node(tag: "button")
        let third = Node(tag: "button")
        #expect(document.append(root))
        #expect(root.append(firstParent))
        #expect(root.append(secondParent))
        #expect(firstParent.append(first))
        #expect(firstParent.append(second))
        #expect(secondParent.append(third))
        let focus = DocumentFocus(document: document)

        focus.focus(first, visible: true)
        #expect(firstParent.userActionState.contains(.focusWithin))
        #expect(first.userActionState.contains(.focusVisible))
        #expect(secondParent.append(first))
        focus.reconcile()
        #expect(!firstParent.userActionState.contains(.focusWithin))
        #expect(secondParent.userActionState.contains(.focusWithin))

        var secondReceivedFocusIn = false
        _ = second.addEventListener("focus") { _ in focus.focus(third, visible: true) }
        _ = second.addEventListener("focusin") { _ in secondReceivedFocusIn = true }
        focus.focus(second, visible: false)
        #expect(focus.focused === third)
        #expect(!secondReceivedFocusIn)

        #expect(secondParent.remove(third))
        focus.reconcile()
        #expect(focus.focused == nil)
        #expect(!secondParent.userActionState.contains(.focusWithin))
    }

    @Test func keyboardActivationUsesControlSpecificDefaultsAndCleansUpThePressedState() throws {
        let document = Node(tag: "#document")
        let root = Node(tag: "html")
        let body = Node(tag: "body")
        let link = Node(tag: "a", attributes: ["href": "/next"])
        let button = Node(tag: "button")
        let checkbox = Node(tag: "input", attributes: ["type": "checkbox"])
        let plain = Node(tag: "div", attributes: ["tabindex": "0"])
        for (parent, child) in [
            (document, root), (root, body), (body, link), (body, button),
            (body, checkbox), (body, plain),
        ] {
            #expect(parent.append(child))
        }
        let interaction = DocumentInteraction(document: document)
        var clicks: [String] = []
        var cancelKeyDown = false
        var moveFocusDuringKeyDown: (() -> Void)?
        var blurDuringKeyUp: (() -> Void)?
        _ = button.addEventListener("keydown") { event in
            if cancelKeyDown { event.preventDefault() }
            moveFocusDuringKeyDown?()
        }
        _ = button.addEventListener("keyup") { _ in blurDuringKeyUp?() }
        _ = button.addEventListener("click") { _ in clicks.append("button") }
        _ = checkbox.addEventListener("click") { _ in clicks.append("checkbox") }
        _ = plain.addEventListener("click") { _ in clicks.append("plain") }
        let enter = KeyboardEventDetails(key: "Enter", code: "Enter")
        let space = KeyboardEventDetails(key: " ", code: "Space")

        interaction.focus.focus(link, visible: true)
        let linkResult = try interaction.handle(.key(enter, down: true))
        #expect(linkResult.link?.href == "/next")
        #expect(linkResult.link?.opener == false)
        for (rel, expected) in [
            ("external Opener", true), ("opener noopener", false), ("noreferrer opener", false),
        ] {
            link.setAttribute("rel", value: rel)
            #expect(try interaction.handle(.key(enter, down: true)).link?.opener == expected)
        }
        #expect(linkResult.handledKeyboardActivation)

        interaction.focus.focus(button, visible: true)
        let down = try interaction.handle(.key(space, down: true))
        #expect(down.handledKeyboardActivation)
        #expect(button.userActionState.contains(.active))
        let unrelatedKeyUp = try interaction.handle(
            .key(KeyboardEventDetails(key: "ArrowDown", code: "ArrowDown"), down: false)
        )
        #expect(!unrelatedKeyUp.changes.contains(.active))
        #expect(button.userActionState.contains(.active))
        let up = try interaction.handle(.key(space, down: false))
        #expect(!button.userActionState.contains(.active))
        #expect(clicks == ["button"])
        #expect(up.handledKeyboardActivation)

        interaction.focus.focus(checkbox, visible: true)
        _ = try interaction.handle(.key(space, down: true))
        _ = try interaction.handle(.key(space, down: false))
        #expect(clicks == ["button", "checkbox"])

        interaction.focus.focus(button, visible: true)
        cancelKeyDown = true
        let canceled = try interaction.handle(.key(space, down: true))
        #expect(canceled.canceled)
        #expect(!button.userActionState.contains(.active))
        _ = try interaction.handle(.key(space, down: false))
        #expect(clicks == ["button", "checkbox"])

        interaction.focus.focus(plain, visible: true)
        let plainResult = try interaction.handle(.key(enter, down: true))
        #expect(!plainResult.handledKeyboardActivation)
        #expect(clicks == ["button", "checkbox"])

        interaction.focus.focus(button, visible: true)
        cancelKeyDown = false
        let pressed = try interaction.handle(.key(space, down: true))
        #expect(button.userActionState.contains(.active))
        _ = try interaction.handle(.focus(ObjectIdentifier(plain)))
        #expect(!button.userActionState.contains(.active))
        #expect(pressed.changes.contains(.active))
        _ = try interaction.handle(.key(space, down: false))
        #expect(clicks == ["button", "checkbox"])

        interaction.focus.focus(button, visible: true)
        moveFocusDuringKeyDown = { interaction.focus.focus(plain, visible: true) }
        let shiftedDuringKeyDown = try interaction.handle(.key(space, down: true))
        #expect(!shiftedDuringKeyDown.handledKeyboardActivation)
        #expect(interaction.focus.focused === plain)
        #expect(!button.userActionState.contains(.active))
        moveFocusDuringKeyDown = nil

        interaction.focus.focus(button, visible: true)
        _ = try interaction.handle(.key(space, down: true))
        #expect(button.userActionState.contains(.active))
        blurDuringKeyUp = { interaction.focus.focus(nil, visible: false) }
        let blurredDuringKeyUp = try interaction.handle(.key(space, down: false))
        #expect(!button.userActionState.contains(.active))
        #expect(blurredDuringKeyUp.changes.contains(.active))
        #expect(clicks == ["button", "checkbox"])
        blurDuringKeyUp = nil

        interaction.focus.focus(button, visible: true)
        #expect(button.setAttribute("disabled", value: ""))
        _ = try interaction.handle(.key(space, down: true))
        #expect(!button.userActionState.contains(.active))
        #expect(button.removeAttribute("disabled"))
        _ = try interaction.handle(.key(space, down: true))
        #expect(body.userActionState.contains(.active))
        #expect(body.remove(button))
        interaction.reconcile()
        #expect(!button.userActionState.contains(.active))
        #expect(!body.userActionState.contains(.active))
        #expect(body.append(button))
    }
}
