import DOM
import Foundation
import Layout
import Networking
import Synchronization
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
        #expect(edited.scrollOffset.x == edited.scrollSize.width.rounded() - edited.size.width.rounded())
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

    @Test(arguments: [false, true])
    func delayedPointerUsesDisplayedScrollWithoutRewindingThePage(scripting: Bool) async throws {
        let page = Page(
            html: """
                <style>
                body { margin:0; height:400px }
                textarea { display:block; font:16px/20px monospace; width:170px; height:90px }
                </style>
                <textarea>abc
                def
                ghi</textarea>
                <script>
                const field = document.querySelector('textarea');
                field.addEventListener("mousedown", () => {
                  document.title = [scrollY, field.getBoundingClientRect().top].join();
                });
                field.addEventListener("mouseup", () => scrollTo(0, 15));
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        let viewport = CGSize(width: 320, height: 120)
        try await page.prepare(
            session: session,
            scripting: scripting,
            viewport: LayoutViewport(size: viewport)
        )
        let area = try #require(page.document.descendants.first { $0.tag == "textarea" })
        let id = ObjectIdentifier(area)
        let layout = page.makeLayout(viewport: viewport)
        _ = layout.paint(scroll: 40)
        let geometry = try #require(page.clientGeometry)
        #expect(geometry.box(for: area)?.rects.first?.minY == -40)
        let caret = try #require(layout.textControlPosition(in: area, from: 5, movingByLines: 0, scroll: 20))
        func point(_ phase: DocumentInput.PointerPhase) async throws {
            var mouse = MouseEventDetails()
            mouse.buttons = phase == .up ? 0 : 1
            mouse.clientX = caret.rect.midX
            mouse.clientY = caret.rect.midY
            var input = DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(phase, target: id, focus: id, mouse: mouse)
            )
            input.presentedScroll = 20
            _ = try await page.runDueTask(session: session, input: input)
        }
        try await point(.down)
        #expect(area.textSelection?.range == 5..<5)
        if scripting { #expect(page.title == "20,-20") }
        #expect(geometry.viewport?.scroll == 40)
        #expect(geometry.box(for: area)?.rects.first?.minY == -40)
        try await point(.up)
        #expect(geometry.viewport?.scroll == (scripting ? 15 : 40))
        #expect(page.takeRequestedScroll() == (scripting ? 15 : nil))
    }

    @Test func multipleClicksAndDragsSelectWholeUnitsInBothDirections() async throws {
        let page = Page(
            html: """
                <style>textarea,input { font:16px/22px monospace; width:180px }</style>
                <textarea rows=5 style="width:9ch">one two end
                next row</textarea><input value="go now"><input type=password value="a b">
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        let viewport = CGSize(width: 320, height: 280)
        try await page.prepare(session: session, scripting: false, viewport: LayoutViewport(size: viewport))
        let layout = page.makeLayout(viewport: viewport)
        _ = layout.paint(scroll: 0)
        let area = try #require(page.document.descendants.first { $0.tag == "textarea" })
        let field = try #require(page.document.descendants.first { $0.tag == "input" })
        let password = try #require(page.document.descendants.first { $0.isPasswordField })
        func point(_ node: Node, at offset: Int, clicks: Int = 0, shift: Bool = false) async throws {
            let caret = try #require(
                layout.textControlPosition(in: node, from: offset, movingByLines: 0, scroll: 0)
            )
            var mouse = MouseEventDetails()
            mouse.detail = clicks
            mouse.buttons = 1
            mouse.modifiers.shiftKey = shift
            mouse.clientX = caret.rect.midX
            mouse.clientY = caret.rect.midY
            let id = ObjectIdentifier(node)
            let event = DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(clicks > 0 ? .down : .move, target: id, focus: id, mouse: mouse)
            )
            _ = try await page.runDueTask(session: session, input: event)
        }
        try await point(area, at: 6, clicks: 2)
        #expect(area.textSelection?.range == 4..<7)
        try await point(area, at: 1)
        #expect(area.textSelection?.range == 0..<7)
        #expect(area.textSelection?.direction == .backward)
        try await point(area, at: 9)
        #expect(area.textSelection?.range == 4..<11)
        #expect(area.textSelection?.direction == .forward)
        try await point(area, at: 2, clicks: 1, shift: true)
        #expect(area.textSelection?.range == 0..<11)
        try await point(area, at: 5, clicks: 3)
        #expect(area.textSelection?.range == 0..<12)
        try await point(area, at: 13)
        #expect(area.textSelection?.range == 0..<20)
        // The second painted line starts at "end", inside the first paragraph.
        func command(_ name: String) async throws {
            var key = KeyboardEventDetails(key: name, code: name)
            key.modifiers.metaKey = true
            let event = DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .key(key, down: true)
            )
            _ = try await page.runDueTask(session: session, input: event)
        }
        try await point(area, at: 10, clicks: 1)
        try await command("ArrowLeft")
        #expect(area.textSelection?.range == 8..<8)
        try await point(area, at: 10, clicks: 1)
        try await command("Backspace")
        #expect(area.controlValue == "one two d\nnext row")
        try await point(field, at: 1, clicks: 2)
        #expect(field.textSelection?.range == 0..<2)
        try await point(field, at: 1, clicks: 3)
        #expect(field.textSelection?.range == 0..<6)
        try await point(field, at: 5, clicks: 1)
        try await point(field, at: 1, clicks: 1, shift: true)
        #expect(field.textSelection?.range == 1..<5)
        try await point(field, at: 4, clicks: 1, shift: true)
        #expect(field.textSelection?.range == 1..<4)
        try await point(password, at: 1, clicks: 2)
        #expect(password.textSelection?.range == 0..<3)
    }

    @Test func modifiedArrowsAndDeletionRespectTheCurrentSelectionAndEditEvents() throws {
        let field = Node(tag: "textarea")
        let editor = TextEditing()
        func key(_ name: String, command: Bool = false, shift: Bool = false) throws {
            var key = KeyboardEventDetails(key: name, code: name)
            key.modifiers.metaKey = command
            key.modifiers.altKey = !command
            key.modifiers.shiftKey = shift
            #expect(try editor.handle(key, in: field, focused: { true }))
        }
        field.setControlValue("one two\nélan fin")
        try key("ArrowLeft")
        #expect(field.textSelection?.range == 13..<13)
        try key("ArrowUp", shift: true)
        #expect(field.textSelection?.range == 8..<13)
        #expect(field.textSelection?.direction == .backward)
        try key("ArrowDown", shift: true)
        #expect(field.textSelection?.range == 13..<16)
        try key("ArrowUp", command: true)
        try key("ArrowRight", shift: true)
        #expect(field.textSelection?.range == 0..<3)
        try key("ArrowRight", command: true)
        #expect(field.textSelection?.range == 7..<7)
        var log: [String] = []
        _ = field.addEventListener("beforeinput") { event in
            if log.isEmpty { event.preventDefault() }
            log.append(event.input?.inputType ?? "")
        }
        _ = field.addEventListener("input") { event in log.append(event.input?.inputType ?? "") }
        _ = field.addEventListener("change") { _ in log.append("change") }
        try key("Backspace")
        #expect(field.controlValue == "one two\nélan fin")
        try key("Backspace")
        #expect(field.controlValue == "one \nélan fin")
        try key("Backspace", command: true)
        #expect(field.controlValue == "\nélan fin")
        try key("Delete")
        #expect(field.controlValue == " fin")
        field.setTextSelection(start: 1, end: 2)
        try key("Delete")
        #expect(field.controlValue == " in")
        field.setAttribute("readonly", value: "")
        try key("Backspace", command: true)
        #expect(field.controlValue == " in")
        editor.commit(field)
        #expect(
            log == [
                "deleteWordBackward", "deleteWordBackward", "deleteWordBackward",
                "deleteSoftLineBackward", "deleteSoftLineBackward",
                "deleteWordForward", "deleteWordForward",
                "deleteContentForward", "deleteContentForward", "change",
            ]
        )
    }

    @Test func compositionEventsSurroundEachEditAndEndBeforeBlur() async throws {
        let page = Page(
            html: """
                <input value=abc><script>
                const field = document.querySelector("input");
                field.dispatchEvent(new CompositionEvent("compositionupdate", {data: "z"}));
                field.onkeyup = e => { document.title += "keyup/" + e.isComposing + "|"; };
                for (const type of ["compositionstart","compositionupdate","beforeinput","input","compositionend","change","blur"]) {
                    field.addEventListener(type, e => {
                        if (e instanceof InputEvent) {
                            if (!e.isComposing || e.inputType !== "insertCompositionText" || e.cancelable) throw Error();
                            e.preventDefault();
                        }
                        document.title += [type, e.data, field.value].join("/") + "|";
                    });
                }
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let field = try #require(page.document.descendants.first { $0.tag == "input" })
        let id = ObjectIdentifier(field)
        func send(_ action: DocumentInput.Action) async throws {
            let event = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            _ = try await page.runDueTask(session: session, input: event)
        }
        try await send(.focus(id))
        try await send(.edit(.mark("x", selected: 1..<1, replacing: 1..<2, continuing: false), target: id))
        let release = DocumentInput.Action.key(KeyboardEventDetails(key: "x", code: "KeyX"), down: false)
        try await send(release)
        try await send(.edit(.insert("é", replacing: nil, composing: true), target: id))
        try await send(release)
        try await send(.edit(.mark("y", selected: 1..<1, replacing: nil, continuing: false), target: id))
        try await send(.edit(.mark("", selected: 0..<0, replacing: nil, continuing: true), target: id))
        try await send(.focus(nil))
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title.split(separator: "|") == [
                "compositionstart/b/abc", "compositionupdate/x/abc", "beforeinput/x/abc", "input/x/axc",
                "keyup/true", "compositionupdate/é/axc", "beforeinput/é/axc", "input/é/aéc",
                "compositionend/é/aéc", "keyup/false",
                "compositionstart//aéc", "compositionupdate/y/aéc", "beforeinput/y/aéc", "input/y/aéyc",
                "compositionupdate//aéyc", "beforeinput//aéyc", "input//aéc", "compositionend//aéc",
                "change//aéc", "blur//aéc",
            ]
        )
    }

    @Test func staleCompositionCannotEditAfterListenersCancelOrRedirectFocus() throws {
        let field = Node(tag: "input")
        let editor = TextEditing()
        var focused = true
        var canceled = true
        var endings: [String] = []
        _ = field.addEventListener("compositionstart") { if canceled { $0.preventDefault() } }
        _ = field.addEventListener("compositionend") { endings.append($0.compositionData ?? "?") }
        _ = field.addEventListener("beforeinput") { _ in focused = false }
        for prevent in [true, false] {
            canceled = prevent
            _ = try editor.perform(.mark("x", selected: 1..<1, replacing: nil, continuing: false), in: field)
            { focused }
            focused = true
            _ = try editor.perform(.insert("y", replacing: nil, composing: true), in: field) { focused }
        }
        #expect(endings == ["", ""])
        #expect(field.controlValue.isEmpty)
    }

    @Test func nativeEditDistinguishesAReplacementCharacterFromAnUnpairedSurrogate() throws {
        let field = Node(tag: "input")
        let editor = TextEditing()
        var log: [String] = []
        for name in ["input", "change"] {
            _ = field.addEventListener(name) { log.append($0.type) }
        }
        field.setDOMControlValue(.unpaired([0xDC00, 0xD801]))
        _ = try editor.perform(.insert("\u{FFFD}", replacing: 0..<1, composing: false), in: field) { true }
        editor.commit(field)
        #expect(field.domControlValue == .unpaired([0xFFFD, 0xD801]))
        #expect(log == ["input", "change"])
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

    @Test func numberFieldsCommitNumericInputWithoutExposingSelection() async throws {
        let page = Page(
            html: """
                <input type=number max=10 maxlength=1>
                <input type=number readonly><input type=number disabled>
                <script>
                const field = document.querySelector("input");
                document.addEventListener("beforeinput", e => {
                    if (e.data === "4") e.preventDefault();
                });
                document.addEventListener("input", e => {
                    document.title += e.target.value + (e.target.validity.badInput ? "?" : "") + "|";
                });
                document.addEventListener("change", e => { document.title += "change|"; });
                field.onblur = () => {
                    document.title += [field.selectionStart === null, field.validity.rangeOverflow,
                                       field.validity.tooLong].join("/") + "|";
                };
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let fields = page.document.descendants.filter { $0.tag == "input" }
        func type(_ text: String, in field: Node) async throws {
            _ = try await page.automationFocus(node: field, session: session)
            for key in text {
                _ = try await page.automationDispatchKey(
                    kind: .keyDown,
                    key: String(key),
                    code: "",
                    text: String(key),
                    session: session
                )
                _ = try await page.automationDispatchKey(
                    kind: .keyUp,
                    key: String(key),
                    code: "",
                    text: "",
                    session: session
                )
            }
        }
        try await type("142x", in: fields[0])
        try await type("3", in: fields[1])
        try await type("5", in: fields[2])
        #expect(fields.map(\.controlValue) == ["12", "", ""])
        #expect(page.title == "1|12|change|true/true/false|")
        fields[0].setControlValue("")
        try await type("-1.5", in: fields[0])
        #expect(fields[0].controlValue == "-1.5")
        #expect(page.title.hasSuffix("?|-1|?|-1.5|"))
        fields[0].setControlValue("")
        try await type("2e-1", in: fields[0])
        #expect(page.title.hasSuffix("2|?|?|2e-1|"))
        #expect(page.diagnostics.isEmpty)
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

    @Test(arguments: [false, true])
    func copyUsesTheEmailValueAfterTheListenerChangesMultiple(edited: Bool) throws {
        let field = Node(tag: "input")
        field.setAttribute("type", value: "email")
        field.defaultControlValue = "a,   b"
        if edited { field.setControlValue("c,  d") }
        let editing = TextEditing()
        _ = try editing.perform(.selectAll, in: field) { true }
        _ = field.addEventListener("copy") { [weak field] _ in
            field?.setAttribute("multiple", value: "")
        }
        let text = try editing.perform(.clipboard(.copy), in: field) { true }
        #expect(text == (edited ? "c,d" : "a,b"))
        #expect(field.textSelection?.range == 0..<3)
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

    @Test func editingHostAndDesignModeTypingFireBeforeInputAndInput() async throws {
        let page = Page(
            html: """
                <div id="host" contenteditable>hi</div>
                <div id="blocked" contenteditable="false">x</div>
                <script>
                  window.log = [];
                  window.cancelNext = false;
                  for (const id of ["host", "blocked"]) {
                    const el = document.getElementById(id);
                    el.addEventListener("beforeinput", e => {
                      window.log.push([id, "before", e.inputType, e.data, e.bubbles, e.cancelable, e.composed].join(":"));
                      if (window.cancelNext) e.preventDefault();
                    });
                    el.addEventListener("input", e => {
                      window.log.push([id, "input", e.inputType, e.data, e.bubbles, e.cancelable, e.composed].join(":"));
                    });
                  }
                  const err = (() => {
                    try { void Object.getOwnPropertyDescriptor(Document.prototype, "designMode").get.call({}); return "ok"; }
                    catch (e) { return e.name; }
                  })();
                  document.title = err;
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        let viewport = CGSize(width: 320, height: 160)
        try await page.prepare(session: session, viewport: LayoutViewport(size: viewport))
        #expect(page.title == "TypeError")
        let host = try #require(page.document.descendants.first { $0["id"] == "host" })
        let blocked = try #require(page.document.descendants.first { $0["id"] == "blocked" })
        func send(_ action: DocumentInput.Action) async throws {
            let event = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            _ = try await page.runDueTask(session: session, input: event)
        }
        // Typing in contenteditable host inserts text and fires beforeinput then input.
        try await send(.focus(ObjectIdentifier(host)))
        try await send(.key(KeyboardEventDetails(key: "!", code: "Digit1"), down: true))
        #expect(host.textContent == "hi!")
        // Canceling beforeinput prevents mutation and input event.
        try #require(page.scripts).evaluate("window.cancelNext = true", sourceName: "test")
        try await send(.key(KeyboardEventDetails(key: "?", code: "Slash"), down: true))
        #expect(host.textContent == "hi!")
        // Backspace and Enter.
        try #require(page.scripts).evaluate("window.cancelNext = false", sourceName: "test")
        try await send(.key(KeyboardEventDetails(key: "Backspace", code: "Backspace"), down: true))
        #expect(host.textContent == "hi")
        try await send(.key(KeyboardEventDetails(key: "Enter", code: "Enter"), down: true))
        #expect(host.children.last?.tag == "br")
        // designMode="on" overrides contenteditable="false" and makes it editable and focusable.
        try #require(page.scripts).evaluate(
            "document.designMode = 'ON'; document.title = document.designMode + ':' + document.getElementById('blocked').isContentEditable;",
            sourceName: "test"
        )
        #expect(page.title == "on:true")
        try await send(.focus(ObjectIdentifier(blocked)))
        try await send(.key(KeyboardEventDetails(key: "y", code: "KeyY"), down: true))
        #expect(blocked.textContent == "xy")
        try #require(page.scripts).evaluate("document.title = window.log.join('|')", sourceName: "test")
        #expect(
            page.title
                == [
                    "host:before:insertText:!:true:true:true",
                    "host:input:insertText:!:true:false:true",
                    "host:before:insertText:?:true:true:true",
                    "host:before:deleteContentBackward::true:true:true",
                    "host:input:deleteContentBackward::true:false:true",
                    "host:before:insertLineBreak::true:true:true",
                    "host:input:insertLineBreak::true:false:true",
                    "blocked:before:insertText:y:true:true:true",
                    "blocked:input:insertText:y:true:false:true",
                ].joined(separator: "|")
        )
        #expect(page.diagnostics.isEmpty)
    }

    @Test func editingHostForwardDeleteMutationRecordsAndDesignModeHTMLGuard() async throws {
        let page = Page(
            html: """
                <div id="host" contenteditable>ab</div>
                <svg><rect id="shape" width="10" height="10"/></svg>
                <script>
                  window.events = [];
                  window.mutations = [];
                  window.cancelNext = false;
                  const host = document.getElementById("host");
                  host.addEventListener("beforeinput", e => {
                    window.events.push("before:" + e.inputType + ":" + e.cancelable);
                    if (window.cancelNext) e.preventDefault();
                  });
                  host.addEventListener("input", e => {
                    window.events.push("input:" + e.inputType + ":" + e.cancelable);
                  });
                  const observer = new MutationObserver(records => {
                    for (const r of records) {
                      window.mutations.push(r.type + ":" + (r.oldValue ?? "") + "->" + (r.target.data ?? ""));
                    }
                  });
                  observer.observe(host, {
                    characterData: true,
                    characterDataOldValue: true,
                    childList: true,
                    subtree: true,
                  });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        let viewport = CGSize(width: 320, height: 160)
        try await page.prepare(session: session, viewport: LayoutViewport(size: viewport))
        let host = try #require(page.document.descendants.first { $0["id"] == "host" })
        let shape = try #require(page.document.descendants.first { $0["id"] == "shape" })

        func send(_ action: DocumentInput.Action) async throws {
            let event = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            _ = try await page.runDueTask(session: session, input: event)
        }

        // Focus host and verify canceled forward Delete leaves text untouched.
        try await send(.focus(ObjectIdentifier(host)))
        try #require(page.scripts).evaluate("window.cancelNext = true", sourceName: "test")
        try await send(.key(KeyboardEventDetails(key: "Delete", code: "Delete"), down: true))
        #expect(host.textContent == "ab")

        // Type, then forward Delete twice (removing "a", then "b" and empty text node).
        try #require(page.scripts).evaluate("window.cancelNext = false", sourceName: "test")
        try await send(.key(KeyboardEventDetails(key: "c", code: "KeyC"), down: true))
        #expect(host.textContent == "abc")
        try await send(.key(KeyboardEventDetails(key: "Delete", code: "Delete"), down: true))
        #expect(host.textContent == "bc")
        try await send(.key(KeyboardEventDetails(key: "Backspace", code: "Backspace"), down: true))
        #expect(host.textContent == "b")
        try await send(.key(KeyboardEventDetails(key: "Delete", code: "Delete"), down: true))
        #expect(host.children.isEmpty)

        // Forward Delete on empty host does not emit an input event.
        try await send(.key(KeyboardEventDetails(key: "Delete", code: "Delete"), down: true))
        // Leading <br> is removed by forward Delete.
        try await send(.key(KeyboardEventDetails(key: "Enter", code: "Enter"), down: true))
        #expect(host.children.last?.tag == "br")
        try await send(.key(KeyboardEventDetails(key: "Delete", code: "Delete"), down: true))
        #expect(host.children.isEmpty)

        // Verify characterData mutation records carry accurate oldValue and new data.
        try #require(page.scripts).evaluate("document.title = window.mutations.join('|')", sourceName: "test")
        #expect(
            page.title
                == [
                    "characterData:ab->abc",
                    "characterData:abc->bc",
                    "characterData:bc->b",
                    "characterData:b->",
                    "childList:->",
                    "childList:->",
                    "childList:->",
                ].joined(separator: "|")
        )

        // Verify event sequence (canceled beforeinput does not fire input; empty delete does not fire input).
        try #require(page.scripts).evaluate("document.title = window.events.join('|')", sourceName: "test")
        #expect(
            page.title
                == [
                    "before:deleteContentForward:true",
                    "before:insertText:true",
                    "input:insertText:false",
                    "before:deleteContentForward:true",
                    "input:deleteContentForward:false",
                    "before:deleteContentBackward:true",
                    "input:deleteContentBackward:false",
                    "before:deleteContentForward:true",
                    "input:deleteContentForward:false",
                    "before:deleteContentForward:true",
                    "before:insertLineBreak:true",
                    "input:insertLineBreak:false",
                    "before:deleteContentForward:true",
                    "input:deleteContentForward:false",
                ].joined(separator: "|")
        )

        // designMode="on" only applies to HTML elements, not SVG elements.
        try #require(page.scripts).evaluate(
            "document.designMode = 'on'; document.title = String(document.getElementById('host').isContentEditable) + ':' + String(Boolean(document.getElementById('shape').isContentEditable));",
            sourceName: "test"
        )
        #expect(page.title == "true:false")
        #expect(host.naturallyFocusable)
        #expect(!shape.naturallyFocusable)
        #expect(!shape.isEditable)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func editingHostUndoRedoRespectsCancelableBeforeInputAndClearsRedo() async throws {
        let page = Page(
            html: """
                <div id="a" contenteditable>hi</div>
                <div id="b" contenteditable>other</div>
                <script>
                  window.events = [];
                  window.cancelHistory = false;
                  const a = document.getElementById("a");
                  a.addEventListener("beforeinput", e => {
                    window.events.push("before:" + e.inputType + ":" + e.cancelable);
                    if (window.cancelHistory && (e.inputType === "historyUndo" || e.inputType === "historyRedo")) {
                      e.preventDefault();
                    }
                  });
                  a.addEventListener("input", e => {
                    window.events.push("input:" + e.inputType + ":" + e.cancelable);
                  });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 320, height: 160))
        )
        let hostA = try #require(page.document.descendants.first { $0["id"] == "a" })
        let hostB = try #require(page.document.descendants.first { $0["id"] == "b" })

        func send(_ action: DocumentInput.Action) async throws {
            let event = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            _ = try await page.runDueTask(session: session, input: event)
        }
        func key(_ name: String, meta: Bool = false, ctrl: Bool = false, shift: Bool = false) async throws {
            var details = KeyboardEventDetails(key: name, code: name)
            details.modifiers.metaKey = meta
            details.modifiers.ctrlKey = ctrl
            details.modifiers.shiftKey = shift
            try await send(.key(details, down: true))
        }

        // Perform typing, backspace, forward delete, and Enter in host A.
        try await send(.focus(ObjectIdentifier(hostA)))
        try await key("!")
        #expect(hostA.textContent == "hi!")
        try await key("Backspace")
        #expect(hostA.textContent == "hi")
        try await key("Delete")
        #expect(hostA.textContent == "i")
        try await key("Enter")
        #expect(hostA.children.last?.tag == "br")

        // Edit host B independently to verify stacks are scoped per host.
        try await send(.focus(ObjectIdentifier(hostB)))
        try await key("X")
        #expect(hostB.textContent == "otherX")
        try await key("z", meta: true)
        #expect(hostB.textContent == "other")
        #expect(hostA.children.last?.tag == "br")

        // Canceled historyUndo does not mutate host A.
        try await send(.focus(ObjectIdentifier(hostA)))
        try #require(page.scripts).evaluate("window.cancelHistory = true", sourceName: "test")
        try await key("z", meta: true)
        #expect(hostA.children.last?.tag == "br")

        // Undo through Enter -> Delete -> Backspace -> typing.
        try #require(page.scripts).evaluate("window.cancelHistory = false", sourceName: "test")
        try await key("z", meta: true)
        #expect(hostA.children.last?.tag != "br")
        #expect(hostA.textContent == "i")
        try await key("z", ctrl: true)
        #expect(hostA.textContent == "hi")
        try await key("z", meta: true)
        #expect(hostA.textContent == "hi!")
        try await key("z", meta: true)
        #expect(hostA.textContent == "hi")

        // Canceled historyRedo does not mutate host A.
        try #require(page.scripts).evaluate("window.cancelHistory = true", sourceName: "test")
        try await key("z", meta: true, shift: true)
        #expect(hostA.textContent == "hi")

        // Redo via Shift+Cmd+Z and Ctrl+Y.
        try #require(page.scripts).evaluate("window.cancelHistory = false", sourceName: "test")
        try await key("z", meta: true, shift: true)
        #expect(hostA.textContent == "hi!")
        try await key("y", ctrl: true)
        #expect(hostA.textContent == "hi")
        try await key("y", ctrl: true)
        #expect(hostA.textContent == "i")

        // New edit clears redo stack.
        try await key("?")
        #expect(hostA.textContent == "i?")
        try await key("z", meta: true, shift: true)
        #expect(hostA.textContent == "i?")
        try await key("z", meta: true)
        #expect(hostA.textContent == "i")

        try #require(page.scripts).evaluate(
            "document.title = window.events.slice(-5).join('|')",
            sourceName: "test"
        )
        #expect(
            page.title
                == [
                    "before:insertText:true",
                    "input:insertText:false",
                    "before:historyRedo:true",
                    "before:historyUndo:true",
                    "input:historyUndo:false",
                ].joined(separator: "|")
        )
        #expect(page.diagnostics.isEmpty)
    }

    @Test func spellingChecksFollowCommittedEditsWithoutChangingTheDocument() async throws {
        let page = Page(
            html: """
                <div contenteditable>🪁 </div>
                <section spellcheck=false><div contenteditable>skip</div></section>
                <script>document.oninput = e => document.title += e.inputType + "|";</script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        typealias Reply = @Sendable ([Range<Int>]) -> Void
        let requests = Mutex<[(String, Reply)]>([])
        page.checkSpelling = { text, reply in requests.withLock { $0.append((text, reply)) } }
        let viewport = CGSize(width: 480, height: 160)
        let session = BrowserSession()
        try await page.prepare(session: session, viewport: LayoutViewport(size: viewport))
        let hosts = page.document.descendants.filter { $0.tag == "div" }
        let host = hosts[0]
        let id = ObjectIdentifier(host)
        func send(_ action: DocumentInput.Action) async throws {
            let input = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            _ = try await page.runDueTask(session: session, input: input)
        }
        func flush() async throws {
            while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        }
        func underline() -> CGRect {
            let display = page.makeLayout(viewport: viewport).paint(scroll: 0).displayList
            return display.commands.reduce(CGRect.null) { bounds, command in
                if case .fill(let rect, let ink, _) = command, ink.x > ink.y, ink.x > ink.z {
                    return bounds.union(rect)
                }
                return bounds
            }
        }
        try await send(.focus(id))
        try await send(.edit(.mark("bo", selected: 2..<2, replacing: nil, continuing: false), target: id))
        #expect(requests.withLock { $0.isEmpty })
        try await send(.edit(.insert("bokk", replacing: nil, composing: true), target: id))
        let (text, reply) = try #require(requests.withLock { $0.last })
        #expect(text == "🪁 bokk")
        let events = page.title
        let scripts = try #require(page.scripts)
        try scripts.evaluate(
            "getSelection().collapse(document.querySelector('div').firstChild, 3)",
            sourceName: "test"
        )
        let selection = try #require(page.interaction.focus.textEditing.selectionProvider)
        #expect(selection().range?.startOffset == 3)
        reply([3..<7])
        try await flush()
        #expect(host.textContent == text)
        #expect(page.title == events)
        let caret = try #require(selection().range)
        #expect(caret.startContainer === host.children.first)
        #expect(caret.startOffset == 3 && caret.endOffset == 3)
        let layout = page.makeLayout(viewport: viewport)
        let leaf = try #require(host.children.last)
        let word = try #require(
            layout.textSelection(
                startContainer: leaf,
                startOffset: 3,
                endContainer: leaf,
                endOffset: 7
            )
        )
        let box = try #require(layout.selectionFragments(for: word, scroll: 0).first?.rect)
        let mark = underline()
        #expect(!mark.isNull)
        #expect(abs(mark.minX - box.minX) < 1)
        #expect(mark.maxX <= box.maxX + 1 && mark.maxX > box.midX)

        var undo = KeyboardEventDetails(key: "z", code: "KeyZ")
        undo.modifiers.metaKey = true
        try await send(.key(undo, down: true))
        #expect(host.textContent == "🪁 ")
        let (previous, delayed) = try #require(requests.withLock { $0.last })
        #expect(previous == "🪁 ")
        #expect(underline().isNull)
        try scripts.evaluate(
            "getSelection().collapse(document.querySelector('div').firstChild, 3)",
            sourceName: "test"
        )
        try await send(.edit(.insert("book", replacing: nil, composing: false), target: id))
        let (_, corrected) = try #require(requests.withLock { $0.last })
        corrected([])
        delayed([0..<2])
        try await flush()
        #expect(host.textContent == "🪁 book")
        #expect(underline().isNull)

        try await send(.edit(.insert("!", replacing: nil, composing: false), target: id))
        let (last, detached) = try #require(requests.withLock { $0.last })
        #expect(last == "🪁 book!")
        try scripts.evaluate("document.querySelector('div').remove()", sourceName: "test")
        detached([3..<7])
        try await flush()
        #expect(underline().isNull)
        let count = requests.withLock { $0.count }
        try await send(.focus(ObjectIdentifier(hosts[1])))
        try await send(.key(KeyboardEventDetails(key: "!", code: "Digit1"), down: true))
        #expect(hosts[1].textContent == "skip!")
        #expect(requests.withLock { $0.count } == count)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func editingHostIMECompositionUndoAndMutationRecords() async throws {
        let page = Page(
            html: """
                <div id="host" contenteditable>hi</div>
                <div id="dm" contenteditable="false">ok</div>
                <script>
                  window.log = [];
                  window.mutations = [];
                  window.cancelStart = false;
                  const host = document.getElementById("host");
                  host.addEventListener("keyup", e => {
                    window.log.push("keyup:" + e.isComposing);
                  });
                  for (const type of ["compositionstart", "compositionupdate", "beforeinput", "input", "compositionend"]) {
                    host.addEventListener(type, e => {
                      if (type === "compositionstart" && window.cancelStart) {
                        e.preventDefault();
                      }
                      if (e instanceof InputEvent) {
                        window.log.push([type, e.inputType, e.data ?? "", e.isComposing, e.cancelable].join(":"));
                      } else {
                        window.log.push([type, e.data ?? "", host.textContent].join(":"));
                      }
                    });
                  }
                  const observer = new MutationObserver(records => {
                    for (const r of records) {
                      window.mutations.push(r.type + ":" + (r.oldValue ?? "") + "->" + (r.target.data ?? ""));
                    }
                  });
                  observer.observe(host, {
                    characterData: true,
                    characterDataOldValue: true,
                    childList: true,
                    subtree: true,
                  });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 320, height: 160))
        )
        let host = try #require(page.document.descendants.first { $0["id"] == "host" })
        let dm = try #require(page.document.descendants.first { $0["id"] == "dm" })
        let id = ObjectIdentifier(host)

        func send(_ action: DocumentInput.Action) async throws {
            let event = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            _ = try await page.runDueTask(session: session, input: event)
        }

        // Canceled compositionstart makes no DOM change.
        try await send(.focus(id))
        try #require(page.scripts).evaluate("window.cancelStart = true", sourceName: "test")
        try await send(.edit(.mark("z", selected: 1..<1, replacing: nil, continuing: false), target: id))
        #expect(host.textContent == "hi")

        // Compose "a" -> update to "é" -> commit -> undo reverts entire composition in one step.
        try #require(page.scripts).evaluate(
            "window.cancelStart = false; window.log = []; window.mutations = [];",
            sourceName: "test"
        )
        try await send(.edit(.mark("a", selected: 1..<1, replacing: nil, continuing: false), target: id))
        #expect(host.textContent == "hia")
        try await send(.key(KeyboardEventDetails(key: "a", code: "KeyA"), down: false))
        try await send(.edit(.insert("é", replacing: nil, composing: true), target: id))
        #expect(host.textContent == "hié")
        try await send(.key(KeyboardEventDetails(key: "a", code: "KeyA"), down: false))

        // Verify composition event lifecycle order and flags.
        try #require(page.scripts).evaluate("document.title = window.log.join('|')", sourceName: "test")
        #expect(
            page.title
                == [
                    "compositionstart::hi",
                    "compositionupdate:a:hi",
                    "beforeinput:insertCompositionText:a:true:false",
                    "input:insertCompositionText:a:true:false",
                    "keyup:true",
                    "compositionupdate:é:hia",
                    "beforeinput:insertCompositionText:é:true:false",
                    "input:insertCompositionText:é:true:false",
                    "compositionend:é:hié",
                    "keyup:false",
                ].joined(separator: "|")
        )

        // Single undo reverts entire composed text; redo restores it.
        var undo = KeyboardEventDetails(key: "z", code: "KeyZ")
        undo.modifiers.metaKey = true
        try await send(.key(undo, down: true))
        #expect(host.textContent == "hi")
        var redo = KeyboardEventDetails(key: "z", code: "KeyZ")
        redo.modifiers.metaKey = true
        redo.modifiers.shiftKey = true
        try await send(.key(redo, down: true))
        #expect(host.textContent == "hié")

        // Verify characterData mutation records across composition + undo/redo.
        try #require(page.scripts).evaluate("document.title = window.mutations.join('|')", sourceName: "test")
        #expect(
            page.title
                == [
                    "characterData:hi->hia",
                    "characterData:hia->hié",
                    "characterData:hié->hi",
                    "characterData:hi->hié",
                ].joined(separator: "|")
        )

        // Composition canceled with empty string reverts DOM and pushes no undo entry.
        try await send(.edit(.mark("q", selected: 1..<1, replacing: nil, continuing: false), target: id))
        #expect(host.textContent == "hiéq")
        try await send(.edit(.mark("", selected: 0..<0, replacing: nil, continuing: true), target: id))
        #expect(host.textContent == "hié")
        try await send(.key(undo, down: true))
        #expect(host.textContent == "hi")

        // Typing a key during an active composition commits it first and preserves undo order.
        try #require(page.scripts).evaluate("window.log = [];", sourceName: "test")
        try await send(.edit(.mark("a", selected: 1..<1, replacing: nil, continuing: false), target: id))
        #expect(host.textContent == "hia")
        try await send(.key(KeyboardEventDetails(key: "b", code: "KeyB"), down: true))
        #expect(host.textContent == "hiab")
        try #require(page.scripts).evaluate("document.title = window.log.join('|')", sourceName: "test")
        #expect(
            page.title
                == [
                    "compositionstart::hi",
                    "compositionupdate:a:hi",
                    "beforeinput:insertCompositionText:a:true:false",
                    "input:insertCompositionText:a:true:false",
                    "compositionend:a:hia",
                    "beforeinput:insertText:b:false:true",
                    "input:insertText:b:false:false",
                ].joined(separator: "|")
        )
        try await send(.key(undo, down: true))
        #expect(host.textContent == "hia")
        try await send(.key(undo, down: true))
        #expect(host.textContent == "hi")

        // designMode host also supports IME composition and undo.
        try #require(page.scripts).evaluate("document.designMode = 'on'", sourceName: "test")
        let dmID = ObjectIdentifier(dm)
        try await send(.focus(dmID))
        try await send(.edit(.mark("!", selected: 1..<1, replacing: nil, continuing: false), target: dmID))
        try await send(.edit(.unmark, target: dmID))
        #expect(dm.textContent == "ok!")
        try await send(.key(undo, down: true))
        #expect(dm.textContent == "ok")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func execCommandSupportsEditingUndoRedoFormattingAndQueries() async throws {
        let page = Page(
            html: """
                <div id="host" contenteditable="true"></div>
                <textarea id="area">ab</textarea>
                <script></script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let scripts = try #require(page.scripts)

        // Support/enabled queries with nothing editable focused.
        let initial = try scripts.context.evaluate(
            """
            [
              document.queryCommandSupported('insertText'),
              document.queryCommandSupported('INSERTLINEBREAK'),
              document.queryCommandSupported('delete'),
              document.queryCommandSupported('forwardDelete'),
              document.queryCommandSupported('undo'),
              document.queryCommandSupported('redo'),
              document.queryCommandSupported('bold'),
              document.queryCommandSupported('italic'),
              document.queryCommandSupported('underline'),
              document.queryCommandSupported('strikethrough'),
              document.queryCommandSupported('copy'),
              document.queryCommandSupported('cut'),
              document.queryCommandSupported('selectAll'),
              document.queryCommandSupported('nonExistentCommand'),
              document.queryCommandEnabled('insertText'),
              document.queryCommandEnabled('bold'),
              document.execCommand('insertText', false, 'nope')
            ].join('|')
            """
        ).description
        #expect(
            initial
                == "true|true|true|true|true|true|true|true|true|true|true|true|true|false|false|false|false"
        )

        // Focus contenteditable host and exercise insertText, insertLineBreak, delete, forwardDelete, undo, redo.
        let editing = try scripts.context.evaluate(
            """
            (() => {
              const host = document.getElementById('host');
              host.focus();
              const events = [];
              host.addEventListener('beforeinput', e => events.push('before:' + e.inputType));
              host.addEventListener('input', e => events.push('input:' + e.inputType));

              const enabled = [
                document.queryCommandEnabled('insertText'),
                document.queryCommandEnabled('insertLineBreak'),
                document.queryCommandEnabled('bold'),
                document.queryCommandEnabled('undo'),
              ].join(',');

              const r1 = document.execCommand('insertText', false, 'hi');
              const r2 = document.execCommand('insertLineBreak');
              const afterBreak = host.innerHTML;
              const r3 = document.execCommand('delete');
              const afterBack = host.innerHTML;
              const r4 = document.execCommand('forwardDelete');
              const afterFwd = host.innerHTML;
              const r5 = document.execCommand('undo');
              const afterUndo1 = host.innerHTML;
              const r6 = document.execCommand('undo');
              const afterUndo2 = host.innerHTML;
              const r7 = document.execCommand('redo');
              const afterRedo = host.innerHTML;

              // Cancelable beforeinput prevents mutation and returns false.
              let canceled = false;
              const blocker = e => { if (e.inputType === 'insertText') { e.preventDefault(); canceled = true; } };
              host.addEventListener('beforeinput', blocker);
              const blockedResult = document.execCommand('insertText', false, 'X');
              host.removeEventListener('beforeinput', blocker);
              const afterBlocked = host.innerHTML;

              return [
                enabled, r1, r2, afterBreak, r3, afterBack, r4, afterFwd,
                r5, afterUndo1, r6, afterUndo2, r7, afterRedo,
                canceled, blockedResult, afterBlocked,
              ].join('|');
            })()
            """
        ).description
        #expect(
            editing
                == "true,true,true,true|true|true|hi<br>|true|hi|true|i|true|hi|true|hi<br>|true|hi|true|false|hi"
        )

        // Exercise inline formatting toggles (wrap, queryCommandState, unwrap, partial unwrap) + undo.
        let formatting = try scripts.context.evaluate(
            """
            (() => {
              const host = document.getElementById('host');
              host.innerHTML = 'hello';
              const sel = getSelection();
              const range = document.createRange();
              range.selectNodeContents(host);
              sel.removeAllRanges();
              sel.addRange(range);

              const s0 = document.queryCommandState('bold');
              const b1 = document.execCommand('bold');
              const htmlBold = host.innerHTML;
              const s1 = document.queryCommandState('bold');
              const i1 = document.execCommand('italic');
              const htmlBoldItalic = host.innerHTML;
              const sBoldItalic = document.queryCommandState('bold') + ',' + document.queryCommandState('italic');
              const u1 = document.execCommand('underline');
              const sUnder = document.queryCommandState('underline');
              const st1 = document.execCommand('strikethrough');
              const sStrike = document.queryCommandState('strikethrough');
              const htmlAll = host.innerHTML;

              // Toggle strikethrough back off via unwrap.
              const b2 = document.execCommand('strikethrough');
              const sStrikeAfter = document.queryCommandState('strikethrough');

              // Undo restores wrapped element.
              document.execCommand('undo');
              const htmlStrikeUndone = host.innerHTML;

              // Partial unwrap inside <b>hello</b>.
              host.innerHTML = '<b>hello</b>';
              const text = host.firstChild.firstChild;
              const partial = document.createRange();
              partial.setStart(text, 1);
              partial.setEnd(text, 4);
              sel.removeAllRanges();
              sel.addRange(partial);
              const partialResult = document.execCommand('bold');
              const partialHTML = host.innerHTML;
              const partialState = document.queryCommandState('bold');

              return [
                s0, b1, htmlBold, s1, i1, htmlBoldItalic, sBoldItalic,
                u1, sUnder, st1, sStrike, htmlAll,
                b2, sStrikeAfter, htmlStrikeUndone,
                partialResult, partialHTML, partialState,
              ].join('|');
            })()
            """
        ).description
        #expect(
            formatting
                == [
                    "false", "true", "<b>hello</b>", "true",
                    "true", "<b><i>hello</i></b>", "true,true",
                    "true", "true", "true", "true", "<b><i><u><s>hello</s></u></i></b>",
                    "true", "false", "<b><i><u><s>hello</s></u></i></b>",
                    "true", "<b>h</b>ell<b>o</b>", "false",
                ].joined(separator: "|")
        )

        // Textarea supports insertText, insertLineBreak, delete, forwardDelete; rejects bold.
        let control = try scripts.context.evaluate(
            """
            (() => {
              const area = document.getElementById('area');
              area.focus();
              area.setSelectionRange(2, 2);
              const okInsert = document.execCommand('insertText', false, 'c');
              const okBreak = document.execCommand('insertLineBreak');
              const okBold = document.execCommand('bold');
              const val1 = area.value;
              const okDel = document.execCommand('delete');
              area.setSelectionRange(0, 0);
              const okFwd = document.execCommand('forwardDelete');
              return [okInsert, okBreak, okBold, JSON.stringify(val1), okDel, okFwd, area.value].join('|');
            })()
            """
        ).description
        #expect(control == #"true|true|false|"abc\n"|true|true|bc"#)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func execCommandRichFormattingLinksParagraphsAndHTML() async throws {
        let page = Page(
            html: """
                <div id="host" contenteditable="true"></div>
                <textarea id="area">ab</textarea>
                <a id="anchorHost" contenteditable="true" href="https://example.org/keep">anchor</a>
                <script></script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let scripts = try #require(page.scripts)

        // Support/enabled queries and safe no-ops outside editing hosts and inside textarea.
        let outside = try scripts.context.evaluate(
            """
            (() => {
              const supported = [
                'removeFormat', 'SUBSCRIPT', 'superscript',
                'createLink', 'unlink', 'insertParagraph', 'insertHTML',
              ].map(c => document.queryCommandSupported(c));
              const enabledNone = [
                'removeFormat', 'subscript', 'superscript',
                'createLink', 'unlink', 'insertParagraph', 'insertHTML',
              ].map(c => document.queryCommandEnabled(c));
              const execNone = [
                document.execCommand('removeFormat'),
                document.execCommand('subscript'),
                document.execCommand('superscript'),
                document.execCommand('createLink', false, 'https://example.org/a'),
                document.execCommand('unlink'),
                document.execCommand('insertParagraph'),
                document.execCommand('insertHTML', false, '<b>x</b>'),
              ];
              const area = document.getElementById('area');
              area.focus();
              const enabledArea = [
                document.queryCommandEnabled('removeFormat'),
                document.queryCommandEnabled('subscript'),
                document.queryCommandEnabled('createLink'),
                document.queryCommandEnabled('insertParagraph'),
                document.queryCommandEnabled('insertHTML'),
              ];
              const execArea = [
                document.execCommand('removeFormat'),
                document.execCommand('subscript'),
                document.execCommand('superscript'),
                document.execCommand('createLink', false, 'https://example.org/a'),
                document.execCommand('unlink'),
                document.execCommand('insertParagraph'),
                document.execCommand('insertHTML', false, '<b>x</b>'),
              ];
              return [
                supported.every(Boolean),
                enabledNone.some(Boolean),
                execNone.some(Boolean),
                enabledArea.some(Boolean),
                execArea.some(Boolean),
                area.value,
              ].join('|');
            })()
            """
        ).description
        #expect(outside == "true|false|false|false|false|ab")

        // Subscript & superscript: wrap, queryCommandState, mutual exclusion (incl. partial), inline style, undo/redo.
        let subSup = try scripts.context.evaluate(
            """
            (() => {
              const host = document.getElementById('host');
              host.focus();
              const events = [];
              host.addEventListener('beforeinput', e => events.push('b:' + e.inputType));
              host.addEventListener('input', e => events.push('i:' + e.inputType));
              const sel = getSelection();

              host.innerHTML = 'H2O';
              const r = document.createRange();
              r.setStart(host.firstChild, 1);
              r.setEnd(host.firstChild, 2);
              sel.removeAllRanges();
              sel.addRange(r);

              const subOn = document.execCommand('subscript');
              const htmlSub = host.innerHTML;
              const sSub = document.queryCommandState('subscript') + ',' + document.queryCommandState('superscript');

              // Switching to superscript unwraps subscript cleanly.
              const supSwitch = document.execCommand('superscript');
              const htmlSup = host.innerHTML;
              const sSup = document.queryCommandState('subscript') + ',' + document.queryCommandState('superscript');

              // Toggle superscript off.
              const supOff = document.execCommand('superscript');
              const htmlPlain = host.innerHTML;
              const sPlain = document.queryCommandState('superscript');

              // Undo/redo restores and re-applies.
              document.execCommand('undo');
              const afterUndo = host.innerHTML;
              document.execCommand('redo');
              const afterRedo = host.innerHTML;

              // Inline style detection for vertical-align.
              host.innerHTML = '<span style="vertical-align: sub">a</span><span style="vertical-align: super">b</span>';
              const sr1 = document.createRange();
              sr1.setStart(host.childNodes[0].firstChild, 0);
              sr1.setEnd(host.childNodes[0].firstChild, 1);
              sel.removeAllRanges();
              sel.addRange(sr1);
              const styleSub = document.queryCommandState('subscript') + ',' + document.queryCommandState('superscript');
              const sr2 = document.createRange();
              sr2.setStart(host.childNodes[1].firstChild, 0);
              sr2.setEnd(host.childNodes[1].firstChild, 1);
              sel.removeAllRanges();
              sel.addRange(sr2);
              const styleSup = document.queryCommandState('subscript') + ',' + document.queryCommandState('superscript');

              // Partial mutual exclusion inside <sup>abc</sup>.
              host.innerHTML = '<sup>abc</sup>';
              const pr = document.createRange();
              pr.setStart(host.firstChild.firstChild, 1);
              pr.setEnd(host.firstChild.firstChild, 2);
              sel.removeAllRanges();
              sel.addRange(pr);
              document.execCommand('subscript');
              const partialSub = host.innerHTML;

              return [
                subOn, htmlSub, sSub, supSwitch, htmlSup, sSup,
                supOff, htmlPlain, sPlain, afterUndo, afterRedo,
                styleSub, styleSup, partialSub, events.slice(0, 6).join(','),
              ].join('|');
            })()
            """
        ).description
        #expect(
            subSup
                == [
                    "true", "H<sub>2</sub>O", "true,false",
                    "true", "H<sup>2</sup>O", "false,true",
                    "true", "H2O", "false",
                    "H<sup>2</sup>O", "H2O",
                    "true,false", "false,true",
                    "<sup>a</sup><sub>b</sub><sup>c</sup>",
                    "b:formatSubscript,i:formatSubscript,b:formatSuperscript,i:formatSuperscript,b:formatSuperscript,i:formatSuperscript",
                ].joined(separator: "|")
        )

        // removeFormat: nested tags, partial split, inline styles, keeps <a> and <p>, undo/redo.
        let removeFmt = try scripts.context.evaluate(
            """
            (() => {
              const host = document.getElementById('host');
              host.focus();
              const sel = getSelection();

              host.innerHTML = '<b><i>hello</i></b>';
              const full = document.createRange();
              full.selectNodeContents(host);
              sel.removeAllRanges();
              sel.addRange(full);
              const r1 = document.execCommand('removeFormat');
              const html1 = host.innerHTML;
              document.execCommand('undo');
              const htmlUndo = host.innerHTML;

              // Partial removal splits nested inline formatting.
              host.innerHTML = '<b><i>hello</i></b>';
              const txt = host.firstChild.firstChild.firstChild;
              const part = document.createRange();
              part.setStart(txt, 1);
              part.setEnd(txt, 4);
              sel.removeAllRanges();
              sel.addRange(part);
              const r2 = document.execCommand('removeFormat');
              const html2 = host.innerHTML;
              const selText = sel.toString();

              // Strips inline style on span and keeps <a> intact.
              host.innerHTML = '<span style="color:red">one</span> <a href="https://example.org"><b>two</b></a>';
              const all = document.createRange();
              all.selectNodeContents(host);
              sel.removeAllRanges();
              sel.addRange(all);
              const r3 = document.execCommand('removeFormat');
              const html3 = host.innerHTML;

              // No-op on plain text returns false.
              host.innerHTML = 'plain';
              const pr = document.createRange();
              pr.selectNodeContents(host);
              sel.removeAllRanges();
              sel.addRange(pr);
              const r4 = document.execCommand('removeFormat');

              return [r1, html1, htmlUndo, r2, html2, selText, r3, html3, r4].join('|');
            })()
            """
        ).description
        #expect(
            removeFmt
                == [
                    "true", "hello", "<b><i>hello</i></b>",
                    "true", "<b><i>h</i></b>ell<b><i>o</i></b>", "ell",
                    "true", #"one <a href="https://example.org">two</a>"#,
                    "false",
                ].joined(separator: "|")
        )

        // createLink & unlink: empty URL, collapsed, wrap, update, partial split, multi-link unlink, host-guard, undo/redo.
        let links = try scripts.context.evaluate(
            """
            (() => {
              const host = document.getElementById('host');
              host.focus();
              const sel = getSelection();
              const events = [];
              const listener = e => events.push(e.type + ':' + e.inputType);
              host.addEventListener('beforeinput', listener);
              host.addEventListener('input', listener);

              host.innerHTML = 'click here';
              const emptyUrl = document.execCommand('createLink', false, '');
              const collapsed = document.createRange();
              collapsed.setStart(host.firstChild, 2);
              collapsed.setEnd(host.firstChild, 2);
              sel.removeAllRanges();
              sel.addRange(collapsed);
              const collapsedNoLink = document.execCommand('createLink', false, 'https://example.org/x');

              const r = document.createRange();
              r.setStart(host.firstChild, 6);
              r.setEnd(host.firstChild, 10);
              sel.removeAllRanges();
              sel.addRange(r);
              const created = document.execCommand('createLink', false, 'https://example.org/1');
              const htmlCreated = host.innerHTML;
              const selectedLink = sel.toString();

              // Updating existing link keeps single <a>.
              const updated = document.execCommand('createLink', false, 'https://example.org/2');
              const htmlUpdated = host.innerHTML;

              // Collapsed caret inside link updates href.
              const cr = document.createRange();
              cr.setStart(host.querySelector('a').firstChild, 1);
              cr.setEnd(host.querySelector('a').firstChild, 1);
              sel.removeAllRanges();
              sel.addRange(cr);
              const collapsedUpdate = document.execCommand('createLink', false, 'https://example.org/3');
              const htmlCollapsedUpdate = host.innerHTML;

              // Partial createLink inside existing <a> splits cleanly.
              const pr = document.createRange();
              const aTxt = host.querySelector('a').firstChild;
              pr.setStart(aTxt, 1);
              pr.setEnd(aTxt, 3);
              sel.removeAllRanges();
              sel.addRange(pr);
              const partialLink = document.execCommand('createLink', false, 'https://example.org/mid');
              const htmlPartial = host.innerHTML;

              // Unlink collapsed inside one link unwraps it.
              const ur = document.createRange();
              ur.setStart(host.querySelector('a').firstChild, 0);
              ur.setEnd(host.querySelector('a').firstChild, 0);
              sel.removeAllRanges();
              sel.addRange(ur);
              const unlinkedOne = document.execCommand('unlink');
              const htmlUnlinkedOne = host.innerHTML;

              // Undo restores the unlinked <a>.
              document.execCommand('undo');
              const htmlUndoUnlink = host.innerHTML;

              // Unlink across multiple links removes all intersecting links.
              const all = document.createRange();
              all.selectNodeContents(host);
              sel.removeAllRanges();
              sel.addRange(all);
              const unlinkedAll = document.execCommand('unlink');
              const htmlUnlinkedAll = host.innerHTML;
              const unlinkAgain = document.execCommand('unlink');

              host.removeEventListener('beforeinput', listener);
              host.removeEventListener('input', listener);

              // Guard: host itself being <a> must never be unwrapped.
              const aHost = document.getElementById('anchorHost');
              aHost.focus();
              const hr = document.createRange();
              hr.selectNodeContents(aHost);
              sel.removeAllRanges();
              sel.addRange(hr);
              const hostUnlink = document.execCommand('unlink');

              return [
                emptyUrl, collapsedNoLink, created, htmlCreated, selectedLink,
                updated, htmlUpdated, collapsedUpdate, htmlCollapsedUpdate,
                partialLink, htmlPartial, unlinkedOne, htmlUnlinkedOne,
                htmlUndoUnlink, unlinkedAll, htmlUnlinkedAll, unlinkAgain,
                hostUnlink, aHost.isConnected, events.slice(0, 4).join(','),
              ].join('|');
            })()
            """
        ).description
        #expect(
            links
                == [
                    "false", "false", "true",
                    #"click <a href="https://example.org/1">here</a>"#, "here",
                    "true", #"click <a href="https://example.org/2">here</a>"#,
                    "true", #"click <a href="https://example.org/3">here</a>"#,
                    "true",
                    #"click <a href="https://example.org/3">h</a><a href="https://example.org/mid">er</a><a href="https://example.org/3">e</a>"#,
                    "true",
                    #"click h<a href="https://example.org/mid">er</a><a href="https://example.org/3">e</a>"#,
                    #"click <a href="https://example.org/3">h</a><a href="https://example.org/mid">er</a><a href="https://example.org/3">e</a>"#,
                    "true", "click here", "false",
                    "false", "true",
                    "beforeinput:insertLink,input:insertLink,beforeinput:insertLink,input:insertLink",
                ].joined(separator: "|")
        )

        // insertParagraph: split <p>, heading -> <p> at end, bare inline run, empty host, cancelable, undo/redo.
        let paragraphs = try scripts.context.evaluate(
            """
            (() => {
              const host = document.getElementById('host');
              host.focus();
              const sel = getSelection();

              // Empty host.
              host.innerHTML = '';
              sel.removeAllRanges();
              const r0 = document.execCommand('insertParagraph');
              const htmlEmpty = host.innerHTML;

              // Split <p>.
              host.innerHTML = '<p>hello world</p>';
              const p1 = document.createRange();
              p1.setStart(host.firstChild.firstChild, 5);
              p1.setEnd(host.firstChild.firstChild, 5);
              sel.removeAllRanges();
              sel.addRange(p1);
              const r1 = document.execCommand('insertParagraph');
              const htmlSplit = host.innerHTML;
              document.execCommand('insertText', false, '!');
              const htmlAfterType = host.innerHTML;
              document.execCommand('undo');
              document.execCommand('undo');
              const htmlUndone = host.innerHTML;
              document.execCommand('redo');
              const htmlRedone = host.innerHTML;

              // Heading end produces <p>.
              host.innerHTML = '<h1>Title</h1>';
              const h1 = document.createRange();
              h1.setStart(host.firstChild.firstChild, 5);
              h1.setEnd(host.firstChild.firstChild, 5);
              sel.removeAllRanges();
              sel.addRange(h1);
              document.execCommand('insertParagraph');
              const htmlHeading = host.innerHTML;

              // Bare inline run wrapped into paragraphs.
              host.innerHTML = 'alpha beta';
              const b1 = document.createRange();
              b1.setStart(host.firstChild, 5);
              b1.setEnd(host.firstChild, 5);
              sel.removeAllRanges();
              sel.addRange(b1);
              document.execCommand('insertParagraph');
              const htmlBare = host.innerHTML;

              // Cancelable beforeinput prevents paragraph split.
              const blocker = e => { if (e.inputType === 'insertParagraph') e.preventDefault(); };
              host.addEventListener('beforeinput', blocker);
              const blocked = document.execCommand('insertParagraph');
              host.removeEventListener('beforeinput', blocker);

              return [
                r0, htmlEmpty, r1, htmlSplit, htmlAfterType, htmlUndone, htmlRedone,
                htmlHeading, htmlBare, blocked,
              ].join('|');
            })()
            """
        ).description
        #expect(
            paragraphs
                == [
                    "true", "<p></p>",
                    "true", "<p>hello</p><p> world</p>",
                    "<p>hello</p><p>! world</p>",
                    "<p>hello world</p>",
                    "<p>hello</p><p> world</p>",
                    "<h1>Title</h1><p></p>",
                    "<p>alpha</p><p> beta</p>",
                    "false",
                ].joined(separator: "|")
        )

        // insertHTML: replace selection, insert inert <script>, no-range append, undo/redo, cancelable.
        let htmlInsert = try scripts.context.evaluate(
            """
            (() => {
              window.__ranInert = false;
              const host = document.getElementById('host');
              host.focus();
              const sel = getSelection();

              host.innerHTML = 'start end';
              const r = document.createRange();
              r.setStart(host.firstChild, 6);
              r.setEnd(host.firstChild, 9);
              sel.removeAllRanges();
              sel.addRange(r);
              const ok1 = document.execCommand('insertHTML', false, '<b>bold</b><script>window.__ranInert=true;</' + 'script>');
              const html1 = host.innerHTML;
              const ranScript = window.__ranInert;
              document.execCommand('undo');
              const htmlUndo = host.innerHTML;
              document.execCommand('redo');
              const htmlRedo = host.innerHTML;

              // Without selection range, appends to focused host.
              host.innerHTML = 'a';
              sel.removeAllRanges();
              const ok2 = document.execCommand('insertHTML', false, '<i>b</i>');
              const html2 = host.innerHTML;

              // Empty HTML on collapsed caret returns false.
              const cr = document.createRange();
              cr.setStart(host.firstChild, 0);
              cr.setEnd(host.firstChild, 0);
              sel.removeAllRanges();
              sel.addRange(cr);
              const okEmpty = document.execCommand('insertHTML', false, '');

              // Cancelable beforeinput prevents insertion.
              const blocker = e => { if (e.inputType === 'insertHTML') e.preventDefault(); };
              host.addEventListener('beforeinput', blocker);
              const blocked = document.execCommand('insertHTML', false, '<em>no</em>');
              host.removeEventListener('beforeinput', blocker);

              return [ok1, ranScript, html1.includes('<b>bold</b>'), htmlUndo, htmlRedo.includes('<b>bold</b>'), ok2, html2, okEmpty, blocked].join('|');
            })()
            """
        ).description
        #expect(htmlInsert == "true|false|true|start end|true|true|a<i>b</i>|false|false")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func editingHostHonorsLiveDOMSelectionAcrossNestedNodes() async throws {
        let page = Page(
            html: """
                <div id="host" contenteditable><span>abcd</span></div>
                <script>
                  window.cancelNext = false;
                  document.getElementById("host").addEventListener("beforeinput", e => {
                    if (window.cancelNext) e.preventDefault();
                  });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 320, height: 160))
        )
        let host = try #require(page.document.descendants.first { $0["id"] == "host" })
        let scripts = try #require(page.scripts)
        func send(_ action: DocumentInput.Action) async throws {
            let event = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            _ = try await page.runDueTask(session: session, input: event)
        }
        func key(_ name: String, meta: Bool = false, shift: Bool = false) async throws {
            var details = KeyboardEventDetails(key: name, code: name)
            details.modifiers.metaKey = meta
            details.modifiers.shiftKey = shift
            try await send(.key(details, down: true))
        }
        func eval(_ source: String) throws -> String {
            try scripts.context.evaluate(source).description
        }

        // 1. Collapsed caret inside nested <span>: typing, Backspace, forward Delete, and Enter.
        try await send(.focus(ObjectIdentifier(host)))
        _ = try eval(
            """
            (() => {
              const t = document.getElementById('host').firstChild.firstChild;
              const r = document.createRange();
              r.setStart(t, 2); r.setEnd(t, 2);
              const s = getSelection(); s.removeAllRanges(); s.addRange(r);
            })()
            """
        )
        try await key("X")
        #expect(host.textContent == "abXcd")
        #expect(try eval("getSelection().anchorOffset") == "3")

        try await key("Backspace")
        #expect(host.textContent == "abcd")
        #expect(try eval("getSelection().anchorOffset") == "2")

        try await key("Delete")
        #expect(host.textContent == "abd")
        #expect(try eval("getSelection().anchorOffset") == "2")

        // Backspace across nested boundary when at offset 0 of second sibling span.
        _ = try eval(
            """
            (() => {
              const h = document.getElementById('host');
              h.innerHTML = '<span>ab</span><span>cd</span>';
              const r = document.createRange();
              r.setStart(h.lastChild.firstChild, 0);
              r.setEnd(h.lastChild.firstChild, 0);
              const s = getSelection(); s.removeAllRanges(); s.addRange(r);
            })()
            """
        )
        try await key("Backspace")
        #expect(host.textContent == "acd")

        // 2. Cross-node non-collapsed selection: typing replaces, Backspace deletes, undo/redo restores.
        _ = try eval(
            """
            (() => {
              const h = document.getElementById('host');
              h.innerHTML = '<b>hel</b><i>world</i>';
              const r = document.createRange();
              r.setStart(h.firstChild.firstChild, 2);
              r.setEnd(h.lastChild.firstChild, 2);
              const s = getSelection(); s.removeAllRanges(); s.addRange(r);
            })()
            """
        )
        // Cancel beforeinput prevents cross-node mutation.
        _ = try eval("window.cancelNext = true")
        try await key("Z")
        #expect(host.textContent == "helworld")
        _ = try eval("window.cancelNext = false")

        // Replace cross-node selection with "X", then undo/redo.
        try await key("X")
        #expect(host.textContent == "heXrld")
        let replacedHTML = try eval("document.getElementById('host').innerHTML")
        try await key("z", meta: true)
        #expect(host.textContent == "helworld")
        #expect(try eval("document.getElementById('host').innerHTML") == "<b>hel</b><i>world</i>")
        try await key("z", meta: true, shift: true)
        #expect(try eval("document.getElementById('host').innerHTML") == replacedHTML)

        // Backspace on cross-node selection deletes cleanly without removing host.
        _ = try eval(
            """
            (() => {
              const h = document.getElementById('host');
              h.innerHTML = '<b>hel</b> <i>world</i>';
              const r = document.createRange();
              r.setStart(h.firstChild.firstChild, 1);
              r.setEnd(h.lastChild.firstChild, 3);
              const s = getSelection(); s.removeAllRanges(); s.addRange(r);
            })()
            """
        )
        try await key("Backspace")
        #expect(host.textContent == "hld")
        #expect(host.parent != nil)

        // Direct text insertion (.insert) honors live DOM caret inside nested span.
        _ = try eval(
            """
            (() => {
              const h = document.getElementById('host');
              h.innerHTML = '<span>ac</span>';
              const r = document.createRange();
              r.setStart(h.firstChild.firstChild, 1);
              r.setEnd(h.firstChild.firstChild, 1);
              const s = getSelection(); s.removeAllRanges(); s.addRange(r);
            })()
            """
        )
        try await send(.edit(.insert("b", replacing: nil, composing: false), target: ObjectIdentifier(host)))
        #expect(host.textContent == "abc")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func editingHostSupportsCaretNavigationShiftSelectionAndClipboard() async throws {
        let page = Page(
            html: """
                <div id="host" contenteditable><span>a😀</span><span>bc</span></div>
                <script>
                  window.events = [];
                  window.cancelClip = false;
                  window.cancelBefore = false;
                  const host = document.getElementById("host");
                  for (const type of ["copy", "cut", "paste"]) {
                    host.addEventListener(type, e => {
                      window.events.push(type);
                      if (window.cancelClip) e.preventDefault();
                    });
                  }
                  host.addEventListener("beforeinput", e => {
                    window.events.push("before:" + e.inputType);
                    if (window.cancelBefore) e.preventDefault();
                  });
                  host.addEventListener("input", e => {
                    window.events.push("input:" + e.inputType);
                  });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 320, height: 160))
        )
        let host = try #require(page.document.descendants.first { $0["id"] == "host" })
        let hostID = ObjectIdentifier(host)
        let scripts = try #require(page.scripts)
        @discardableResult func send(_ action: DocumentInput.Action) async throws -> String? {
            let event = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            return try await page.runDueTask(session: session, input: event)?.clipboardText
        }
        func key(_ name: String, meta: Bool = false, shift: Bool = false) async throws {
            var details = KeyboardEventDetails(key: name, code: name)
            details.modifiers.metaKey = meta
            details.modifiers.shiftKey = shift
            _ = try await send(.key(details, down: true))
        }
        func eval(_ source: String) throws -> String {
            try scripts.context.evaluate(source).description
        }

        // 1. ArrowLeft/ArrowRight/Home/End step by grapheme cluster across nested spans.
        try await send(.focus(hostID))
        _ = try eval(
            """
            (() => {
              const first = document.getElementById('host').firstChild.firstChild;
              const r = document.createRange();
              r.setStart(first, 0); r.setEnd(first, 0);
              const s = getSelection(); s.removeAllRanges(); s.addRange(r);
            })()
            """
        )
        try await key("ArrowRight")
        #expect(try eval("getSelection().toString()") == "")
        try await key("ArrowRight")
        // Skips the full surrogate pair 😀 (UTF-16 length 2) to offset 3.
        #expect(try eval("getSelection().anchorOffset") == "3")
        // Crossing boundary from end of first span into second span lands after 'b'.
        try await key("ArrowRight")
        #expect(try eval("getSelection().anchorOffset") == "1")
        try await key("Home")
        #expect(try eval("getSelection().anchorOffset") == "0")
        try await key("End")
        #expect(try eval("getSelection().anchorOffset") == "2")

        // 2. Shift+Home selects entire host across nested spans; ArrowLeft collapses to start.
        try await key("Home", shift: true)
        #expect(try eval("getSelection().toString()") == "a😀bc")
        try await key("ArrowLeft")
        #expect(try eval("getSelection().isCollapsed") == "true")
        #expect(try eval("getSelection().anchorOffset") == "0")

        // 3. Shift+ArrowRight extends across emoji & span boundary; copy/cut/paste + undo/redo.
        try await key("ArrowRight", shift: true)
        try await key("ArrowRight", shift: true)
        try await key("ArrowRight", shift: true)
        #expect(try eval("getSelection().toString()") == "a😀b")

        // Cancelable copy prevents clipboard write.
        _ = try eval("window.events = []; window.cancelClip = true;")
        try await key("c", meta: true)
        #expect(try eval("window.events.join(',')") == "copy")

        // Real copy + cut + paste via keyboard shortcuts.
        _ = try eval("window.events = []; window.cancelClip = false;")
        let copied = try await send(.edit(.clipboard(.copy), target: hostID))
        #expect(copied == "a😀b")

        // Cancelable beforeinput prevents cut mutation.
        _ = try eval("window.events = []; window.cancelBefore = true;")
        try await key("x", meta: true)
        #expect(host.textContent == "a😀bc")
        #expect(try eval("window.events.join(',')") == "cut,before:deleteByCut")

        _ = try eval("window.events = []; window.cancelBefore = false;")
        try await key("x", meta: true)
        #expect(host.textContent == "c")
        #expect(try eval("window.events.join(',')") == "cut,before:deleteByCut,input:deleteByCut")

        // Paste literal HTML tags as sanitized plain text (no <b> element injected).
        _ = try eval("window.events = [];")
        _ = try await send(.edit(.clipboard(.paste("<b>tag</b>")), target: hostID))
        #expect(host.textContent == "<b>tag</b>c")
        #expect(try eval("document.getElementById('host').querySelector('b') === null") == "true")
        #expect(
            try eval("window.events.join(',')") == "paste,before:insertFromPaste,input:insertFromPaste"
        )

        // Keyboard paste replays last copied/cut plain text.
        try await key("v", meta: true)
        #expect(host.textContent == "<b>tag</b>a😀bc")

        // Undo/redo restores pasted and cut state.
        try await key("z", meta: true)
        #expect(host.textContent == "<b>tag</b>c")
        try await key("z", meta: true)
        #expect(host.textContent == "c")
        try await key("z", meta: true)
        #expect(host.textContent == "a😀bc")
        try await key("z", meta: true, shift: true)
        #expect(host.textContent == "c")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func editingHostSupportsWordAndLineNavigationDeletionSelectAllAndUndo() async throws {
        let page = Page(
            html: """
                <div id="host" contenteditable><span>alpha </span><span>beta</span><br>gamma delta</div>
                <script>
                  window.events = [];
                  window.cancelBefore = false;
                  const host = document.getElementById("host");
                  host.addEventListener("beforeinput", e => {
                    window.events.push("before:" + e.inputType);
                    if (window.cancelBefore) e.preventDefault();
                  });
                  host.addEventListener("input", e => {
                    window.events.push("input:" + e.inputType);
                  });
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 320, height: 160))
        )
        let host = try #require(page.document.descendants.first { $0["id"] == "host" })
        let hostID = ObjectIdentifier(host)
        let scripts = try #require(page.scripts)
        @discardableResult func send(_ action: DocumentInput.Action) async throws -> String? {
            let event = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            return try await page.runDueTask(session: session, input: event)?.clipboardText
        }
        func key(_ name: String, meta: Bool = false, alt: Bool = false, shift: Bool = false) async throws {
            var details = KeyboardEventDetails(key: name, code: name)
            details.modifiers.metaKey = meta
            details.modifiers.altKey = alt
            details.modifiers.shiftKey = shift
            _ = try await send(.key(details, down: true))
        }
        func eval(_ source: String) throws -> String {
            try scripts.context.evaluate(source).description
        }

        // 1. Cmd+A selects all text across spans and <br>, even before any range exists.
        try await send(.focus(hostID))
        try await key("a", meta: true)
        #expect(try eval("getSelection().toString()") == "alpha betagamma delta")

        // 2. Option+ArrowLeft/Right and Option+Shift+ArrowLeft/Right navigate/extend by word across spans.
        try await key("ArrowLeft")
        #expect(try eval("getSelection().isCollapsed") == "true")
        try await key("ArrowRight", alt: true, shift: true)
        #expect(try eval("getSelection().toString()") == "alpha")
        try await key("ArrowRight", alt: true, shift: true)
        #expect(try eval("getSelection().toString()") == "alpha beta")
        try await key("ArrowLeft", alt: true, shift: true)
        #expect(try eval("getSelection().toString()") == "alpha ")

        // Move to start of second line via Option+ArrowRight -> then Cmd+ArrowLeft/Right stay on that line.
        try await key("ArrowRight")
        try await key("ArrowRight", alt: true)
        try await key("ArrowRight", alt: true)
        try await key("ArrowLeft", meta: true, shift: true)
        #expect(try eval("getSelection().toString()") == "gamma")
        try await key("ArrowRight", meta: true)
        try await key("ArrowLeft", meta: true, shift: true)
        #expect(try eval("getSelection().toString()") == "gamma delta")

        // 3. Option+Backspace emits deleteWordBackward and deletes one word; undo/redo restores it.
        try await key("ArrowRight")
        _ = try eval("window.events = [];")
        try await key("Backspace", alt: true)
        #expect(
            try eval("document.getElementById('host').innerHTML")
                == "<span>alpha </span><span>beta</span><br>gamma "
        )
        #expect(try eval("window.events.join(',')") == "before:deleteWordBackward,input:deleteWordBackward")

        // Undo restores "delta", redo deletes it again.
        try await key("z", meta: true)
        #expect(
            try eval("document.getElementById('host').innerHTML")
                == "<span>alpha </span><span>beta</span><br>gamma delta"
        )
        try await key("z", meta: true, shift: true)
        #expect(
            try eval("document.getElementById('host').innerHTML")
                == "<span>alpha </span><span>beta</span><br>gamma "
        )

        // 4. Cmd+Backspace emits deleteSoftLineBackward and clears only the current soft line (preserving <br>).
        try await key("ArrowRight", meta: true)
        _ = try eval("window.events = [];")
        try await key("Backspace", meta: true)
        #expect(
            try eval("document.getElementById('host').innerHTML")
                == "<span>alpha </span><span>beta</span><br>"
        )
        #expect(
            try eval("window.events.join(',')")
                == "before:deleteSoftLineBackward,input:deleteSoftLineBackward"
        )

        // Cmd+Backspace at the start of an empty line after <br> is a no-op (does not delete line 1).
        _ = try eval("window.events = [];")
        try await key("Backspace", meta: true)
        #expect(
            try eval("document.getElementById('host').innerHTML")
                == "<span>alpha </span><span>beta</span><br>"
        )
        #expect(try eval("window.events.join(',')") == "before:deleteSoftLineBackward")

        // Undo restores "gamma " and then "delta".
        try await key("z", meta: true)
        try await key("z", meta: true)
        #expect(
            try eval("document.getElementById('host').innerHTML")
                == "<span>alpha </span><span>beta</span><br>gamma delta"
        )

        // 5. Option+Delete emits deleteWordForward; Cmd+Delete emits deleteSoftLineForward; cancelable beforeinput blocks deletion.
        _ = try eval(
            """
            (() => {
              const first = document.getElementById('host').firstChild.firstChild;
              const r = document.createRange();
              r.setStart(first, 0); r.setEnd(first, 0);
              const s = getSelection(); s.removeAllRanges(); s.addRange(r);
              window.events = []; window.cancelBefore = true;
            })()
            """
        )
        try await key("Delete", alt: true)
        #expect(
            try eval("document.getElementById('host').innerHTML")
                == "<span>alpha </span><span>beta</span><br>gamma delta"
        )
        #expect(try eval("window.events.join(',')") == "before:deleteWordForward")

        _ = try eval("window.events = []; window.cancelBefore = false;")
        try await key("Delete", alt: true)
        #expect(
            try eval("document.getElementById('host').innerHTML")
                == "<span> </span><span>beta</span><br>gamma delta"
        )
        #expect(try eval("window.events.join(',')") == "before:deleteWordForward,input:deleteWordForward")

        _ = try eval("window.events = [];")
        try await key("Delete", meta: true)
        #expect(try eval("document.getElementById('host').querySelector('br') !== null") == "true")
        #expect(try eval("document.getElementById('host').textContent") == "gamma delta")
        #expect(
            try eval("window.events.join(',')") == "before:deleteSoftLineForward,input:deleteSoftLineForward"
        )

        // 6. perform(.selectAll) command works on editing hosts as well.
        _ = try await send(.edit(.selectAll, target: hostID))
        #expect(try eval("getSelection().toString()") == "gamma delta")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func execCommandBlocksListsIndentAlignmentColorsFontsHRAndQueryValue() async throws {
        let page = Page(
            html: """
                <div id="host" contenteditable="true"></div>
                <textarea id="area">plain</textarea>
                <script></script>
                """,
            url: URL(string: "https://editing.example.test/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let scripts = try #require(page.scripts)

        // 1. Support/enabled checks outside editing hosts and inside textarea.
        let support = try scripts.context.evaluate(
            """
            (() => {
              const cmds = [
                'formatBlock', 'insertOrderedList', 'insertUnorderedList',
                'indent', 'outdent', 'justifyLeft', 'justifyCenter', 'justifyRight', 'justifyFull',
                'foreColor', 'backColor', 'hiliteColor', 'fontName', 'fontSize', 'insertHorizontalRule',
              ];
              const allSupported = cmds.every(c => document.queryCommandSupported(c));
              const noneEnabledOutside = cmds.every(c => !document.queryCommandEnabled(c));
              const area = document.getElementById('area');
              area.focus();
              const noneEnabledInTextarea = cmds.every(c => !document.queryCommandEnabled(c));
              const noExecInTextarea = !document.execCommand('formatBlock', false, 'h1') &&
                !document.execCommand('insertOrderedList') &&
                !document.execCommand('insertHorizontalRule');
              return [allSupported, noneEnabledOutside, noneEnabledInTextarea, noExecInTextarea].join('|');
            })()
            """
        ).description
        #expect(support == "true|true|true|true")

        // 2. formatBlock, alignment, and queryCommandValue / queryCommandState + cancelable beforeinput + undo/redo.
        let blocksAndAlign = try scripts.context.evaluate(
            """
            (() => {
              const host = document.getElementById('host');
              host.focus();
              const events = [];
              let cancelNext = false;
              host.addEventListener('beforeinput', e => {
                events.push('b:' + e.inputType);
                if (cancelNext) e.preventDefault();
              });
              host.addEventListener('input', e => events.push('i:' + e.inputType));

              const sel = getSelection();
              function selectText(node, start, end) {
                const r = document.createRange();
                r.setStart(node, start);
                r.setEnd(node, end);
                sel.removeAllRanges();
                sel.addRange(r);
              }

              host.innerHTML = '<p>Title</p><p>Body</p>';
              selectText(host.firstChild.firstChild, 0, 5);
              const badBlock = document.execCommand('formatBlock', false, 'script');
              const h1Ok = document.execCommand('formatBlock', false, '<H1>');
              const valH1 = document.queryCommandValue('formatBlock');
              const htmlH1 = host.innerHTML;

              // Cancelable beforeinput prevents formatBlock.
              cancelNext = true;
              const canceled = document.execCommand('formatBlock', false, 'h2');
              cancelNext = false;
              const stillH1 = host.innerHTML;

              // Alignment updates inline text-align and queryCommandState.
              const centerOk = document.execCommand('justifyCenter');
              const alignStates = [
                document.queryCommandState('justifyLeft'),
                document.queryCommandState('justifyCenter'),
                document.queryCommandState('justifyRight'),
                document.queryCommandState('justifyFull'),
              ].join(',');
              const rightOk = document.execCommand('justifyRight');
              const alignRight = document.queryCommandState('justifyRight') + ':' +
                document.queryCommandState('justifyCenter');
              const fullOk = document.execCommand('justifyFull');
              const alignFull = document.queryCommandState('justifyFull');
              const leftOk = document.execCommand('justifyLeft');
              const alignLeft = document.queryCommandState('justifyLeft');

              // Undo restores prior alignment and heading.
              document.execCommand('undo');
              const afterUndo = document.queryCommandState('justifyFull');
              document.execCommand('redo');
              const afterRedo = document.queryCommandState('justifyLeft');

              return [
                badBlock, h1Ok, valH1, htmlH1, canceled, stillH1 === htmlH1,
                centerOk, alignStates, rightOk, alignRight, fullOk, alignFull, leftOk, alignLeft,
                afterUndo, afterRedo, events.slice(0, 5).join(','),
              ].join('|');
            })()
            """
        ).description
        #expect(
            blocksAndAlign
                == [
                    "false", "true", "h1", "<h1>Title</h1><p>Body</p>", "false", "true",
                    "true", "false,true,false,false", "true", "true:false", "true", "true", "true", "true",
                    "true", "true",
                    "b:formatBlock,i:formatBlock,b:formatBlock,b:formatJustifyCenter,i:formatJustifyCenter",
                ].joined(separator: "|")
        )

        // 3. Ordered/unordered lists, conversion, toggle off, and indent/outdent (lists & blockquotes).
        let listsAndIndent = try scripts.context.evaluate(
            """
            (() => {
              const host = document.getElementById('host');
              host.focus();
              const sel = getSelection();
              function selectNodeText(el) {
                const r = document.createRange();
                r.selectNodeContents(el);
                sel.removeAllRanges();
                sel.addRange(r);
              }

              host.innerHTML = '<p>One</p><p>Two</p>';
              const multi = document.createRange();
              multi.setStart(host.childNodes[0].firstChild, 0);
              multi.setEnd(host.childNodes[1].firstChild, 3);
              sel.removeAllRanges();
              sel.addRange(multi);

              const ulOn = document.execCommand('insertUnorderedList');
              const htmlUL = host.innerHTML;
              const stateUL = document.queryCommandState('insertUnorderedList') + ',' +
                document.queryCommandState('insertOrderedList');

              // Convert <ul> to <ol>.
              const olSwitch = document.execCommand('insertOrderedList');
              const htmlOL = host.innerHTML;
              const stateOL = document.queryCommandState('insertUnorderedList') + ',' +
                document.queryCommandState('insertOrderedList');

              // Indent second <li> into nested <ol>, then outdent back.
              selectNodeText(host.querySelectorAll('li')[1]);
              const indentLI = document.execCommand('indent');
              const htmlNested = host.innerHTML;
              const outdentLI = document.execCommand('outdent');
              const htmlUnnested = host.innerHTML;

              // Toggle <ol> off on all items.
              const allLI = document.createRange();
              const items = host.querySelectorAll('li');
              allLI.setStart(items[0].firstChild, 0);
              allLI.setEnd(items[1].firstChild, 3);
              sel.removeAllRanges();
              sel.addRange(allLI);
              const olOff = document.execCommand('insertOrderedList');
              const htmlBack = host.innerHTML;

              // Blockquote indent & outdent + undo.
              selectNodeText(host.firstChild);
              const bqIn = document.execCommand('indent');
              const htmlBQ = host.innerHTML;
              const bqOut = document.execCommand('outdent');
              const htmlAfterBQ = host.innerHTML;
              document.execCommand('undo');
              const htmlUndoBQ = host.innerHTML;

              return [
                ulOn, htmlUL, stateUL, olSwitch, htmlOL, stateOL,
                indentLI, htmlNested, outdentLI, htmlUnnested,
                olOff, htmlBack, bqIn, htmlBQ, bqOut, htmlAfterBQ, htmlUndoBQ,
              ].join('|');
            })()
            """
        ).description
        #expect(
            listsAndIndent
                == [
                    "true", "<ul><li>One</li><li>Two</li></ul>", "true,false",
                    "true", "<ol><li>One</li><li>Two</li></ol>", "false,true",
                    "true", "<ol><li>One<ol><li>Two</li></ol></li></ol>",
                    "true", "<ol><li>One</li><li>Two</li></ol>",
                    "true", "<p>One</p><p>Two</p>",
                    "true", "<blockquote><p>One</p></blockquote><p>Two</p>",
                    "true", "<p>One</p><p>Two</p>",
                    "<blockquote><p>One</p></blockquote><p>Two</p>",
                ].joined(separator: "|")
        )

        // 4. foreColor, backColor/hiliteColor, fontName, fontSize, queryCommandValue, removeFormat, and insertHorizontalRule.
        let stylesAndHR = try scripts.context.evaluate(
            """
            (() => {
              const host = document.getElementById('host');
              host.focus();
              const sel = getSelection();

              host.innerHTML = '<p>hello world</p>';
              const txt = host.firstChild.firstChild;
              const r = document.createRange();
              r.setStart(txt, 0);
              r.setEnd(txt, 5);
              sel.removeAllRanges();
              sel.addRange(r);

              const foreOk = document.execCommand('foreColor', false, 'red');
              const foreVal = document.queryCommandValue('foreColor');
              const backOk = document.execCommand('hiliteColor', false, 'yellow');
              const backVal = document.queryCommandValue('backColor');
              const hiliteVal = document.queryCommandValue('hiliteColor');
              const fontOk = document.execCommand('fontName', false, 'monospace');
              const fontVal = document.queryCommandValue('fontName');
              const sizeOk = document.execCommand('fontSize', false, '5');
              const sizeVal = document.queryCommandValue('fontSize');

              // insertHorizontalRule splits paragraph cleanly and supports undo.
              host.innerHTML = '<p>ab</p>';
              const pTxt = host.firstChild.firstChild;
              const caret = document.createRange();
              caret.setStart(pTxt, 1);
              caret.setEnd(pTxt, 1);
              sel.removeAllRanges();
              sel.addRange(caret);
              const hrOk = document.execCommand('insertHorizontalRule');
              const htmlHR = host.innerHTML;
              document.execCommand('undo');
              const htmlHRUndo = host.innerHTML;

              return [
                foreOk, foreVal, backOk, backVal, hiliteVal,
                fontOk, fontVal, sizeOk, sizeVal,
                hrOk, htmlHR, htmlHRUndo,
              ].join('|');
            })()
            """
        ).description
        #expect(
            stylesAndHR
                == [
                    "true", "red", "true", "yellow", "yellow",
                    "true", "monospace", "true", "5",
                    "true", "<p>a</p><hr><p>b</p>", "<p>ab</p>",
                ].joined(separator: "|")
        )
        #expect(page.diagnostics.isEmpty)
    }
}
