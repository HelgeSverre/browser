import DOM
import Foundation
import Networking
import Testing

@testable import Web

@Suite struct TextEditingTests {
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
