import Foundation
import Testing

@testable import LineEditor

@Suite("LineEditor")
struct LineEditorTests {
    @Test("Cursor movement, insertion, and deletion edit in place")
    func cursorEditing() {
        let terminal = FakeTerminal(
            bytes: encode(
                "helo",
                "\u{1B}[D",  // Left
                "l",
                "\u{01}",  // Ctrl-A (Home)
                "X",
                "\u{04}",  // Ctrl-D (Delete 'h')
                "\u{05}",  // Ctrl-E (End)
                "!",
                "\u{7F}",  // Backspace ('!')
                "\r"
            )
        )
        let editor = LineEditor(terminal: terminal)
        #expect(editor.readLine(prompt: "> ") == .line("Xello"))
        #expect(terminal.rawModeEntries == 1)
    }

    @Test("Word navigation and kill shortcuts operate on word boundaries")
    func wordEditing() {
        let terminal = FakeTerminal(
            bytes: encode(
                "const alpha = beta + gamma",
                "\u{17}",  // Ctrl-W deletes "gamma"
                "\u{1B}[1;5D",  // Ctrl-Left before "beta"
                "\u{1B}d",  // Alt-D deletes "beta"
                "\u{0B}",  // Ctrl-K deletes " + "
                "delta",
                "\r"
            )
        )
        let editor = LineEditor(terminal: terminal)
        #expect(editor.readLine(prompt: "> ") == .line("const alpha = delta"))
    }

    @Test("Ctrl-U clears to start of line and Ctrl-L clears the screen")
    func killStartAndClearScreen() {
        let terminal = FakeTerminal(
            bytes: encode(
                "prefix value",
                "\u{1B}b",  // Alt-B before "value"
                "\u{15}",  // Ctrl-U removes "prefix "
                "\u{0C}",  // Ctrl-L clears screen
                "\r"
            )
        )
        let editor = LineEditor(terminal: terminal)
        #expect(editor.readLine(prompt: "> ") == .line("value"))
        #expect(terminal.output.contains("\u{1B}[2J\u{1B}[H"))
    }

    @Test("Up and Down navigate history while preserving the current draft")
    func historyNavigation() {
        let terminal = FakeTerminal(
            bytes: encode(
                "draft",
                "\u{1B}[A",  // Up -> "second"
                "\u{1B}[A",  // Up -> "first"
                "\u{1B}[A",  // Up (clamped at "first")
                "\u{1B}[B",  // Down -> "second"
                "\u{1B}[B",  // Down -> restores "draft"
                "!",
                "\r"
            )
        )
        let editor = LineEditor(
            terminal: terminal,
            history: LineHistory(entries: ["first", "second"])
        )
        #expect(editor.readLine(prompt: "> ") == .line("draft!"))
    }

    @Test("Ctrl-C returns interrupted and Ctrl-D on an empty line returns eof")
    func interruptAndEOF() {
        let terminal = FakeTerminal(bytes: encode("abc", "\u{03}", "\u{04}"))
        let editor = LineEditor(terminal: terminal)
        #expect(editor.readLine(prompt: "> ") == .interrupted)
        #expect(editor.readLine(prompt: "> ") == .eof)
    }

    @Test("UTF-8 characters and bracketed paste work across multiple lines")
    func utf8AndBracketedPaste() {
        let terminal = FakeTerminal(
            bytes: encode(
                "let s = ",
                "\u{1B}[200~'æøå 😀'\nlet t = 2\u{1B}[201~"
            )
        )
        let editor = LineEditor(terminal: terminal)
        #expect(editor.readLine(prompt: "> ") == .line("let s = 'æøå 😀'"))
        #expect(editor.readLine(prompt: "> ") == .line("let t = 2"))
    }

    @Test("History deduplicates consecutive entries, caps size, and persists to disk")
    func historyPersistence() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let file = dir.appending(path: "nested/history")
        defer { try? FileManager.default.removeItem(at: dir) }

        let entries = (0...1000).map(String.init)
        #expect(LineHistory(entries: entries).entries == entries)

        var history = LineHistory(maxEntries: 3)
        history.append("one")
        history.append("one")
        history.append("   ")
        history.append("two")
        history.append("three")
        history.append("four")
        #expect(history.entries == ["two", "three", "four"])

        try history.save(to: file)
        var loaded = LineHistory(maxEntries: 10)
        try loaded.load(from: file)
        #expect(loaded.entries == ["two", "three", "four"])
    }

    @Test("ANSIStyle respects NO_COLOR, TERM=dumb, and computes visible length")
    func ansiStyle() {
        let noColor = ANSIStyle.detect(fileDescriptor: -1, environment: ["NO_COLOR": "1"])
        #expect(!noColor.enabled)
        #expect(noColor.red("err") == "err")

        let dumb = ANSIStyle.detect(fileDescriptor: -1, environment: ["TERM": "dumb"])
        #expect(!dumb.enabled)

        let styled = ANSIStyle(enabled: true)
        let prompt = styled.cyan("> ")
        #expect(prompt.contains("\u{1B}[36m"))
        #expect(ANSIStyle.visibleLength(of: prompt) == 2)
    }

    private func encode(_ chunks: String...) -> [UInt8] {
        chunks.flatMap { Array($0.utf8) }
    }

    private final class FakeTerminal: TerminalIO {
        private var bytes: [UInt8]
        private var index = 0
        var output = ""
        var rawModeEntries = 0
        var terminalWidth: Int

        init(bytes: [UInt8], width: Int = 80) {
            self.bytes = bytes
            self.terminalWidth = width
        }

        func readByte() -> UInt8? {
            guard index < bytes.count else { return nil }
            defer { index += 1 }
            return bytes[index]
        }

        func write(_ text: String) {
            output += text
        }

        func withRawMode<T>(_ body: () throws -> T) rethrows -> T {
            rawModeEntries += 1
            return try body()
        }
    }
}
