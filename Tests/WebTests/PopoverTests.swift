import DOM
import Foundation
import Graphics
import Layout
import Networking
import Testing

@testable import Web

/// HTML §6.12 and §4.10.6.
@Suite struct PopoverTests {
    private let origin = URL(string: "https://example.test/")!
    private let session = BrowserSession()

    private func page(_ html: String, scripting: Bool = true) async throws -> Page {
        let page = Page(html: html, url: origin, scripting: scripting)
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 400, height: 300))
        )
        #expect(page.diagnostics.isEmpty)
        try await drain(page)
        return page
    }

    private func drain(_ page: Page) async throws {
        for _ in 0..<20 where try await page.runDueTask(session: session) == nil { return }
    }

    private func element(_ id: String, in page: Page) throws -> Node {
        try #require(page.document.descendants.first { $0["id"] == id })
    }

    private func press(_ phase: DocumentInput.PointerPhase, _ target: Node?, on page: Page) async throws {
        var mouse = MouseEventDetails()
        mouse.buttons = phase == .down ? 1 : 0
        let id = target.map(ObjectIdentifier.init)
        let input = DocumentInput(
            documentID: ObjectIdentifier(page.document),
            action: .pointer(phase, target: id, focus: nil, mouse: mouse)
        )
        _ = try await page.runDueTask(session: session, input: input)
    }

    private func click(_ target: Node?, on page: Page) async throws {
        try await press(.down, target, on: page)
        try await press(.up, target, on: page)
    }

    private func escape(on page: Page) async throws {
        let details = KeyboardEventDetails(key: "Escape", code: "Escape")
        let input = DocumentInput(
            documentID: ObjectIdentifier(page.document),
            action: .key(details, down: true)
        )
        _ = try await page.runDueTask(session: session, input: input)
    }

    @Test func hiddenPopoversStayHiddenWhenShown() async throws {
        let page = try await page(
            """
            <dialog id=a popover=manual hidden></dialog><div id=b popover=manual hidden></div>
            <dialog id=c popover=manual></dialog>
            <script>
            const all = [a, b, c]
            all.forEach(e => e.showPopover())
            document.title = all.map(e => getComputedStyle(e).display).join()
            </script>
            """
        )
        #expect(page.title == "none,none,block")
    }

    @Test func buttonsControlPopoversWithoutScript() async throws {
        let page = try await page(
            """
            <button id="toggle" popovertarget="p"></button>
            <button id="show" popovertarget="p" popovertargetaction="show"></button>
            <button id="hide" commandfor="p" command="hide-popover"></button>
            <button id="off" popovertarget="p" disabled></button>
            <button id="modal" commandfor="d" command="show-modal"></button>
            <div id="p" popover="manual">Text</div><dialog id="d"><button id="close" commandfor="d" command="close">
            """,
            scripting: false
        )
        defer { page.close() }
        let popover = try element("p", in: page)
        var states: [Bool] = []
        for id in ["off", "toggle", "show", "toggle", "show", "hide"] {
            try await click(element(id, in: page), on: page)
            states.append(popover.isPopoverOpen)
        }
        #expect(states == [false, true, true, false, true, false])
        let dialog = try element("d", in: page)
        try await click(element("modal", in: page), on: page)
        #expect(dialog.isModalDialog)
        try await click(element("close", in: page), on: page)
        #expect(!dialog.isModalDialog && dialog["open"] == nil)
    }

    @Test func methodsReportStateErrorsAndEvents() async throws {
        let page = try await page(
            """
            <div id="p" popover></div><button id="b"></button><script>
              const p = document.getElementById("p");
              const b = document.getElementById("b");
              const log = [];
              const outcome = action => { try { return String(action()); } catch (error) { return error.name; } };
              const report = event => log.push(
                [event.type, event.oldState, event.newState, event.cancelable, event.source?.id].join(":"));
              p.addEventListener("beforetoggle", report);
              p.ontoggle = event => { report(event); document.title = log.join("|"); };
              log.push(outcome(() => b.showPopover()), outcome(() => document.createElement("p").hidePopover()));
              const free = document.createElement("p");
              free.popover = "auto";
              log.push(outcome(() => free.showPopover()));
              log.push(p.matches(":popover-open"), p.togglePopover({ source: b }), p.matches(":popover-open"));
              log.push(outcome(() => p.showPopover()), p.togglePopover(true), p.togglePopover(false));
              p.togglePopover();
            </script>
            """
        )
        defer { page.close() }
        #expect(
            page.title
                == "NotSupportedError|NotSupportedError|InvalidStateError|"
                + "beforetoggle:closed:open:true:b|false|true|true|"
                + "beforetoggle:open:closed:false:|undefined|true|false|"
                + "beforetoggle:closed:open:true:|toggle:closed:open:false:"
        )
    }

    @Test func attributesReflectKnownStatesAndCommands() async throws {
        let page = try await page(
            """
            <div id="p"></div><button id="b"></button><script>
              const p = document.getElementById("p");
              const b = document.getElementById("b");
              const log = [p.popover];
              for (const value of ["", "HINT", "manual", "other"]) { p.popover = value; log.push(p.popover); }
              // A change to another state closes the popover. The same state under another name does not.
              p.popover = "auto";
              p.showPopover();
              p.setAttribute("popover", "");
              log.push(p.matches(":popover-open"));
              p.popover = null;
              log.push(p.matches(":popover-open"), p.hasAttribute("popover"));
              b.popoverTargetElement = p;
              b.commandForElement = p;
              log.push(b.getAttribute("popovertarget") === "", b.popoverTargetElement === p);
              b.setAttribute("commandfor", "b");
              log.push(b.commandForElement === b, b.popoverTargetAction);
              b.popoverTargetAction = "HIDE";
              for (const value of ["Show-Popover", "--Custom", "other"]) { b.command = value; log.push(b.command); }
              document.title = [...log, b.popoverTargetAction].join("|");
            </script>
            """
        )
        defer { page.close() }
        #expect(
            page.title
                == "|auto|hint|manual|manual|true|false|false|true|true|true|toggle|show-popover|--Custom||hide"
        )
    }

    @Test func cancelableEventsKeepPopoversClosedAndCommandsFromActing() async throws {
        let page = try await page(
            """
            <button id="b" commandfor="p" command="show-popover"></button>
            <button id="c" commandfor="p" command="--mine"></button><div id="p" popover></div><script>
              const p = document.getElementById("p");
              const log = [];
              const open = () => p.matches(":popover-open");
              p.addEventListener("beforetoggle", event => event.preventDefault(), { once: true });
              p.showPopover();
              log.push(open());
              p.addEventListener("command", event => {
                log.push(event.command + ":" + event.source.id + ":" + event.bubbles);
                event.preventDefault();
              }, { once: true });
              document.getElementById("b").click();
              log.push(open());
              p.oncommand = event => log.push(event.command);
              document.getElementById("c").click();
              document.getElementById("b").click();
              log.push(open());
              document.title = log.join("|");
            </script>
            """
        )
        defer { page.close() }
        #expect(page.title == "false|show-popover:b:false|false|--mine|show-popover|true")
    }

    private static let stacks = """
        <p id="outside">Outside</p><button id="button" popovertarget="a">Open</button>
        <div id="a" popover><button id="inner" popovertarget="b">Open</button></div>
        <div id="b" popover><i id="deep">Text</i></div><div id="c" popover></div>
        <div id="h" popover="hint"></div><div id="m" popover="manual"></div>
        """

    private func open(in page: Page) -> [String] {
        page.document.topLayerElements.filter(\.isPopoverOpen).compactMap { $0["id"] }
    }

    @Test func nestedPopoversStayOpenAndUnrelatedOnesClose() async throws {
        let page = try await page(Self.stacks)
        defer { page.close() }
        for id in ["m", "a"] { try element(id, in: page).showPopover() }
        // The button inside a makes b a nested popover.
        try await click(element("inner", in: page), on: page)
        #expect(open(in: page) == ["m", "a", "b"])
        try element("h", in: page).showPopover()
        #expect(open(in: page) == ["m", "a", "b", "h"])
        try element("c", in: page).showPopover()
        #expect(open(in: page) == ["m", "c"])
        try element("a", in: page).showPopover()
        try await click(element("inner", in: page), on: page)
        let first = try element("a", in: page)
        first.parent?.remove(first)
        #expect(open(in: page) == ["m"])
        #expect(!first.isPopoverOpen)
    }

    @Test func outsidePressesAndEscapeDismissThePopoversAboveThem() async throws {
        let page = try await page(Self.stacks)
        defer { page.close() }
        let outside = try element("outside", in: page)
        let button = try element("button", in: page)
        func openAll() async throws {
            if !(try element("a", in: page).isPopoverOpen) { try await click(button, on: page) }
            try await click(element("inner", in: page), on: page)
            #expect(open(in: page) == ["m", "a", "b"])
        }
        try element("m", in: page).showPopover()
        try await openAll()
        try await click(element("deep", in: page), on: page)
        #expect(open(in: page) == ["m", "a", "b"])
        // Dragging out of the popover is no click outside.
        try await press(.down, element("deep", in: page), on: page)
        try await press(.up, outside, on: page)
        #expect(open(in: page) == ["m", "a", "b"])
        try await click(element("a", in: page), on: page)
        #expect(open(in: page) == ["m", "a"])
        try await openAll()
        try await click(outside, on: page)
        #expect(open(in: page) == ["m"])
        try await openAll()
        try await click(nil, on: page)
        #expect(open(in: page) == ["m"])
        try await openAll()
        try await escape(on: page)
        #expect(open(in: page) == ["m", "a"])
        try await escape(on: page)
        try await escape(on: page)
        #expect(open(in: page) == ["m"])
        // The button that opened a popover closes it, without a second opening.
        try await click(button, on: page)
        try await click(button, on: page)
        #expect(open(in: page) == ["m"])
    }

    @Test func escapeClosesPopoverBeforeItsDialogAndDialogsClosePopovers() async throws {
        let page = try await page(
            """
            <div id="a" popover></div><dialog id="d"><div id="p" popover></div></dialog><script>
              const [a, p, d] = ["a", "p", "d"].map(id => document.getElementById(id));
              const log = [];
              const report = event => {
                log.push(event.type + ":" + event.newState);
                document.title = log.join("|");
              };
              d.addEventListener("beforetoggle", event => event.target === d && report(event));
              d.ontoggle = report;
              a.showPopover();
              d.showModal();
              p.showPopover();
            </script>
            """
        )
        defer { page.close() }
        let dialog = try element("d", in: page)
        #expect(open(in: page) == ["p"])
        try await escape(on: page)
        #expect(open(in: page).isEmpty && dialog.isModalDialog)
        try await escape(on: page)
        #expect(!dialog.isModalDialog)
        try await drain(page)
        #expect(page.title == "beforetoggle:open|toggle:open|beforetoggle:closed|toggle:closed")
    }

    @Test func openPopoversRenderCenteredAboveThePage() async throws {
        let page = try await page(
            """
            <style>body { margin: 0 } #over { position: fixed; inset: 0; z-index: 9 }
            #p { box-sizing: border-box; width: 200px; height: 100px }
            #p::backdrop { pointer-events: auto !important }</style>
            <div id="over"></div><div id="p" popover></div>
            """
        )
        defer { page.close() }
        let popover = try element("p", in: page)
        let size = CGSize(width: 400, height: 300)
        #expect(page.layout(viewport: size).frames[ObjectIdentifier(popover)] == nil)
        try popover.showPopover()
        let shown = page.layout(viewport: size)
        #expect(shown.frames[ObjectIdentifier(popover)] == CGRect(x: 100, y: 100, width: 200, height: 100))
        // HTML §15.3.3. The important user-agent rule lets input through a popover's backdrop.
        let outside = CGPoint(x: 10, y: 10)
        let over = ObjectIdentifier(try element("over", in: page))
        #expect(shown.hitRegions.last { $0.contains(outside) }?.nodeID == over)
        #expect(page.document.topLayerElements.map(ObjectIdentifier.init) == [ObjectIdentifier(popover)])
    }

    @Test func focusMovesToAutofocusAndReturnsOnClose() async throws {
        let page = try await page(
            """
            <input id="i"><div id="p" popover><input id="j" autofocus></div>
            <div id="q" popover><input></div><script>
              const [i, j, p, q] = ["i", "j", "p", "q"].map(id => document.getElementById(id));
              i.focus();
              q.showPopover();
              const log = [document.activeElement.id];
              q.hidePopover();
              p.showPopover();
              log.push(document.activeElement.id);
              p.hidePopover();
              document.title = [...log, document.activeElement.id].join("|");
            </script>
            """
        )
        defer { page.close() }
        #expect(page.title == "i|j|i")
    }
}
