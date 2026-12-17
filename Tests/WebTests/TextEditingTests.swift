import DOM
import Foundation
import Layout
import Networking
import Testing

@testable import Web

@Suite struct TextEditingTests {
    @Test func fieldScrollSurvivesSelectionAndRevealsUserEdits() async throws {
        let page = Page(
            html: """
                <style>input,textarea { width:44px; height:20px; font:16px/20px monospace }</style>
                <input value="abcdefghijkl"><textarea wrap=off>abcdefghijkl
                m
                n</textarea>
                <script>
                const field = document.querySelector("input"), area = document.querySelector("textarea");
                field.scrollLeft = 20;
                field.select();
                area.scrollLeft = 15;
                area.scrollTop = 100;
                area.select();
                document.title = [field.scrollLeft, area.scrollLeft, area.scrollTop].join(",");
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        let viewport = CGSize(width: 320, height: 160)
        try await page.prepare(session: session, viewport: LayoutViewport(size: viewport))
        #expect(page.title == "20,15,40")
        let field = try #require(page.document.descendants.first { $0.tag == "input" })
        let area = try #require(page.document.descendants.first { $0.tag == "textarea" })
        let layout = page.makeLayout(viewport: viewport)
        _ = layout.paint(scroll: 0)
        let geometry = try #require(page.clientGeometry)
        #expect(geometry.box(for: field)?.scrollOffset.x == 20)
        #expect(geometry.box(for: area)?.scrollOffset == CGPoint(x: 15, y: 40))

        func send(_ action: DocumentInput.Action) async throws {
            let event = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            _ = try await page.runDueTask(session: session, input: event)
        }
        try await send(.focus(ObjectIdentifier(field)))
        try await send(.key(KeyboardEventDetails(key: "End", code: "End"), down: true))
        let end = try #require(geometry.box(for: field))
        #expect(end.scrollOffset.x > 20)
        try await send(.key(KeyboardEventDetails(key: "x", code: "KeyX"), down: true))
        let edited = try #require(geometry.box(for: field))
        #expect(edited.scrollOffset.x > end.scrollOffset.x)
        #expect(edited.scrollOffset.x == edited.scrollSize.width - edited.size.width)
        try await send(.key(KeyboardEventDetails(key: "Home", code: "Home"), down: true))
        #expect(geometry.box(for: field)?.scrollOffset.x == 0)
        // A redundant move must not leave a pending reveal for a later reflow.
        try await send(.key(KeyboardEventDetails(key: "Home", code: "Home"), down: true))
        #expect(geometry.scroll(field, axis: \.x, to: 10))
        let reflow = page.makeLayout(viewport: viewport)
        #expect(reflow.clientBoxes(scroll: 0)[ObjectIdentifier(field)]?.scrollOffset.x == 10)
    }

    @Test func pointerAndVerticalKeysUseThePaintedCaretWithoutScripts() async throws {
        let page = Page(
            html: """
                <style>textarea { font:16px/21px monospace; width:170px; height:80px }</style>
                <textarea>abcde
                f
                ghijk</textarea><input type=email>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        let viewport = CGSize(width: 320, height: 280)
        try await page.prepare(session: session, scripting: false, viewport: LayoutViewport(size: viewport))
        let area = try #require(page.document.descendants.first { $0.tag == "textarea" })
        let id = ObjectIdentifier(area)
        let layout = page.makeLayout(viewport: viewport)
        _ = layout.paint(scroll: 0)
        func send(_ action: DocumentInput.Action) async throws {
            let input = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            _ = try await page.runDueTask(session: session, input: input)
        }
        func point(_ phase: DocumentInput.PointerPhase, at offset: Int) async throws {
            let caret = try #require(
                layout.textControlPosition(in: area, from: offset, movingByLines: 0, scroll: 0)
            )
            var mouse = MouseEventDetails()
            mouse.buttons = phase == .up ? 0 : 1
            mouse.clientX = caret.rect.midX
            mouse.clientY = caret.rect.midY
            try await send(.pointer(phase, target: id, focus: id, mouse: mouse))
        }
        try await point(.down, at: 2)
        try await point(.move, at: 4)
        try await point(.up, at: 4)
        #expect(area.textSelection?.range == 2..<4)
        for expected in [7, 12] {
            try await send(.key(KeyboardEventDetails(key: "ArrowDown", code: "ArrowDown"), down: true))
            #expect(area.textSelection?.range == expected..<expected)
        }
        let address = try #require(page.document.descendants.first { $0.tag == "input" })
        try await send(.focus(ObjectIdentifier(address)))
        try await send(.key(KeyboardEventDetails(key: "q", code: "KeyQ"), down: true))
        #expect(address.controlValue == "q")
    }

    @Test func cancelableEditsCommitOnceBeforeBlur() async throws {
        let page = Page(
            html: """
                <input><button></button>
                <script>
                const field = document.querySelector("input");
                for (const name of ["keydown", "beforeinput", "input", "keyup", "change", "blur"]) {
                    field.addEventListener(name, e => {
                        if (e.data === "x") e.preventDefault();
                        if (e.key === "y") e.preventDefault();
                        if (e instanceof InputEvent) {
                            document.title += [name, e.inputType, e.data, e.cancelable, e.composed, field.value].join("/") + "|";
                        } else document.title += name + "|";
                    });
                }
                field.value = "a";
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let input = try #require(page.document.descendants.first { $0.tag == "input" })
        func send(_ action: DocumentInput.Action) async throws {
            let event = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            _ = try await page.runDueTask(session: session, input: event)
        }
        try await send(.focus(ObjectIdentifier(input)))
        for key in ["x", "y", "b"] {
            let details = KeyboardEventDetails(key: key, code: "Key" + key.uppercased())
            try await send(.key(details, down: true))
            try await send(.key(details, down: false))
        }
        try await send(.focus(nil))
        #expect(page.diagnostics.isEmpty)
        #expect(input.controlValue == "ab")
        #expect(
            page.title.split(separator: "|") == [
                "keydown", "beforeinput/insertText/x/true/true/a", "keyup",
                "keydown", "keyup",
                "keydown", "beforeinput/insertText/b/true/true/a", "input/insertText/b/false/true/ab",
                "keyup", "change", "blur",
            ]
        )
    }

    @Test func clipboardDefaultsRunOnlyAfterUncanceledEventsInTheSameEditor() async throws {
        let page = Page(
            html: """
                <input value=old maxlength=4><textarea></textarea>
                <script>
                const field = document.querySelector("input");
                field.oncut = e => { document.title += "cut|"; };
                field.oncopy = e => {
                    e.clipboardData.setData("text", "custom");
                    e.preventDefault();
                };
                field.onpaste = e => {
                    document.title += "paste|";
                    if (e.clipboardData.getData("text") === "cancel") e.preventDefault();
                };
                field.onbeforeinput = field.oninput = e => {
                    document.title += [e.type, e.inputType, field.value].join("/") + "|";
                    if (e.data === "stop") e.preventDefault();
                };
                field.onchange = () => { document.title += "change|"; };
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let field = try #require(page.document.descendants.first { $0.tag == "input" })
        let area = try #require(page.document.descendants.first { $0.tag == "textarea" })
        @discardableResult func send(_ action: DocumentInput.Action) async throws -> String? {
            let event = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            return try await page.runDueTask(session: session, input: event)?.clipboardText
        }
        let id = ObjectIdentifier(field)
        try await send(.focus(id))
        try await send(.edit(.selectAll, target: id))
        #expect(try await send(.edit(.clipboard(.copy), target: id)) == "custom")
        #expect(try await send(.edit(.clipboard(.cut), target: id)) == "old")
        for text in ["cancel", "stop", "a\r\n😀🐞"] {
            try await send(.edit(.clipboard(.paste(text)), target: id))
        }
        #expect(field.controlValue == "a😀")
        #expect(field.textSelection?.range == 3..<3)
        #expect(
            page.title.split(separator: "|") == [
                "cut", "beforeinput/deleteByCut/old", "input/deleteByCut/", "paste", "paste",
                "beforeinput/insertFromPaste/", "paste", "beforeinput/insertFromPaste/",
                "input/insertFromPaste/a😀",
            ]
        )
        try await send(.focus(ObjectIdentifier(area)))
        try await send(.edit(.clipboard(.paste("stale")), target: id))
        #expect(page.title.hasSuffix("|change|"))
        try await send(.edit(.clipboard(.paste("a\rb\r\nc")), target: ObjectIdentifier(area)))
        #expect(area.controlValue == "a\nb\nc")
        #expect(area.textSelection?.range == 5..<5)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func movementUsesGraphemeBoundariesAndRechecksTheTargetAfterListeners() throws {
        let document = Node(tag: "#document")
        let body = Node(tag: "body")
        let field = Node(tag: "textarea")
        let other = Node(tag: "input")
        _ = document.append(body)
        _ = body.append(field)
        _ = body.append(other)
        let interaction = DocumentInteraction(document: document)
        func key(_ name: String, shift: Bool = false) throws {
            var details = KeyboardEventDetails(key: name, code: name)
            details.modifiers.shiftKey = shift
            _ = try interaction.handle(.key(details, down: true))
        }
        interaction.focus.focus(field, visible: true)
        field.setControlValue("a👩‍💻b")
        try key("ArrowLeft")
        try key("ArrowLeft", shift: true)
        #expect(field.textSelection?.range == 1..<6)
        #expect(field.textSelection?.direction == .backward)
        try key("Enter")
        #expect(field.controlValue == "a\nb")
        try key("Backspace")
        #expect(field.controlValue == "ab")
        field.setAttribute("readonly", value: "")
        try key("Delete")
        #expect(field.controlValue == "ab")
        field.removeAttribute("readonly")
        _ = field.addEventListener("beforeinput") { _ in
            interaction.focus.focus(other, visible: true)
        }
        try key("Delete")
        #expect(interaction.focus.focused === other)
        #expect(field.controlValue == "ab")
        #expect(other.controlValue.isEmpty)
    }
}
