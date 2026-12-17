import Foundation

/// Outcome of a single interactive `LineEditor.readLine(prompt:)` call.
public enum LineEditorResult: Equatable, Sendable {
    case line(String)
    case interrupted
    case eof
}

/// Reusable, pure-Swift interactive terminal line editor with history and cursor editing.
public final class LineEditor {
    private let terminal: any TerminalIO
    private let decoder = KeyDecoder()
    private var pendingLines: [String] = []

    public var history: LineHistory
    public var historyFileURL: URL?

    public init(
        terminal: any TerminalIO = POSIXTerminal(),
        history: LineHistory = LineHistory(),
        historyFileURL: URL? = nil
    ) {
        self.terminal = terminal
        self.history = history
        self.historyFileURL = historyFileURL
        if let historyFileURL {
            try? self.history.load(from: historyFileURL)
        }
    }

    /// Records a line in in-memory history and persists it if `historyFileURL` is set.
    public func recordHistory(_ line: String) {
        guard history.append(line) else { return }
        if let historyFileURL {
            try? history.save(to: historyFileURL)
        }
    }

    /// Reads one line interactively using `prompt`.
    public func readLine(prompt: String) -> LineEditorResult {
        if !pendingLines.isEmpty {
            let next = pendingLines.removeFirst()
            terminal.write(prompt + next + "\r\n")
            return .line(next)
        }

        return terminal.withRawMode {
            var buffer: [Character] = []
            var cursor = 0
            var historyIndex: Int?
            var savedDraft: [Character] = []

            func redraw() {
                refreshLine(prompt: prompt, buffer: buffer, cursor: cursor)
            }

            redraw()

            while true {
                let event = decoder.nextEvent(from: terminal)
                switch event {
                case .enter:
                    terminal.write("\r\n")
                    return .line(String(buffer))

                case .ctrlC:
                    terminal.write("^C\r\n")
                    return .interrupted

                case .eof:
                    terminal.write("\r\n")
                    return .eof

                case .ctrlD:
                    if buffer.isEmpty {
                        terminal.write("\r\n")
                        return .eof
                    }
                    if cursor < buffer.count {
                        buffer.remove(at: cursor)
                        redraw()
                    }

                case .character(let ch):
                    buffer.insert(ch, at: cursor)
                    cursor += 1
                    redraw()

                case .tab:
                    buffer.insert(contentsOf: "  ", at: cursor)
                    cursor += 2
                    redraw()

                case .paste(let text):
                    let normalized =
                        text
                        .replacingOccurrences(of: "\r\n", with: "\n")
                        .replacingOccurrences(of: "\r", with: "\n")
                    let parts = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(
                        String.init
                    )
                    if parts.count <= 1 {
                        let inserted = Array(normalized)
                        buffer.insert(contentsOf: inserted, at: cursor)
                        cursor += inserted.count
                        redraw()
                    } else {
                        let firstPart = Array(parts[0])
                        buffer.insert(contentsOf: firstPart, at: cursor)
                        cursor += firstPart.count
                        let suffix = Array(buffer[cursor...])
                        let lineText = String(buffer[..<cursor])
                        redraw()
                        terminal.write("\r\n")
                        var tail = Array(parts.dropFirst())
                        if !suffix.isEmpty, !tail.isEmpty {
                            tail[tail.count - 1] += String(suffix)
                        }
                        if tail.last == "" {
                            tail.removeLast()
                        }
                        pendingLines.insert(contentsOf: tail, at: 0)
                        return .line(lineText)
                    }

                case .backspace:
                    if cursor > 0 {
                        cursor -= 1
                        buffer.remove(at: cursor)
                        redraw()
                    }

                case .delete:
                    if cursor < buffer.count {
                        buffer.remove(at: cursor)
                        redraw()
                    }

                case .left:
                    if cursor > 0 {
                        cursor -= 1
                        redraw()
                    }

                case .right:
                    if cursor < buffer.count {
                        cursor += 1
                        redraw()
                    }

                case .home, .ctrlA:
                    if cursor != 0 {
                        cursor = 0
                        redraw()
                    }

                case .end, .ctrlE:
                    if cursor != buffer.count {
                        cursor = buffer.count
                        redraw()
                    }

                case .wordLeft:
                    let next = previousWordStart(in: buffer, from: cursor)
                    if next != cursor {
                        cursor = next
                        redraw()
                    }

                case .wordRight:
                    let next = nextWordEnd(in: buffer, from: cursor)
                    if next != cursor {
                        cursor = next
                        redraw()
                    }

                case .ctrlK:
                    if cursor < buffer.count {
                        buffer.removeSubrange(cursor..<buffer.count)
                        redraw()
                    }

                case .ctrlU:
                    if cursor > 0 {
                        buffer.removeSubrange(0..<cursor)
                        cursor = 0
                        redraw()
                    }

                case .ctrlW, .altBackspace:
                    let start = previousWordStart(in: buffer, from: cursor)
                    if start < cursor {
                        buffer.removeSubrange(start..<cursor)
                        cursor = start
                        redraw()
                    }

                case .altD:
                    let end = nextWordEnd(in: buffer, from: cursor)
                    if end > cursor {
                        buffer.removeSubrange(cursor..<end)
                        redraw()
                    }

                case .ctrlL:
                    terminal.write("\u{1B}[2J\u{1B}[H")
                    redraw()

                case .up:
                    guard !history.entries.isEmpty else { continue }
                    if let current = historyIndex {
                        if current > 0 {
                            historyIndex = current - 1
                            buffer = Array(history.entries[current - 1])
                            cursor = buffer.count
                            redraw()
                        }
                    } else {
                        savedDraft = buffer
                        let last = history.entries.count - 1
                        historyIndex = last
                        buffer = Array(history.entries[last])
                        cursor = buffer.count
                        redraw()
                    }

                case .down:
                    guard let current = historyIndex else { continue }
                    if current + 1 < history.entries.count {
                        historyIndex = current + 1
                        buffer = Array(history.entries[current + 1])
                    } else {
                        historyIndex = nil
                        buffer = savedDraft
                    }
                    cursor = buffer.count
                    redraw()

                case .unknown:
                    break
                }
            }
        }
    }

    private func refreshLine(prompt: String, buffer: [Character], cursor: Int) {
        let promptWidth = ANSIStyle.visibleLength(of: prompt)
        let width = max(20, terminal.terminalWidth)
        let available = max(1, width - promptWidth - 1)

        var start = 0
        if cursor >= available {
            start = cursor - available + 1
        }
        let end = min(buffer.count, start + available)
        let visibleSlice = String(buffer[start..<end])
        let cursorColumn = promptWidth + (cursor - start)

        var output = "\r\(prompt)\(visibleSlice)\u{1B}[K\r"
        if cursorColumn > 0 {
            output += "\u{1B}[\(cursorColumn)C"
        }
        terminal.write(output)
    }

    private func previousWordStart(in buffer: [Character], from index: Int) -> Int {
        var i = index
        while i > 0, !isWordCharacter(buffer[i - 1]) { i -= 1 }
        while i > 0, isWordCharacter(buffer[i - 1]) { i -= 1 }
        return i
    }

    private func nextWordEnd(in buffer: [Character], from index: Int) -> Int {
        var i = index
        while i < buffer.count, !isWordCharacter(buffer[i]) { i += 1 }
        while i < buffer.count, isWordCharacter(buffer[i]) { i += 1 }
        return i
    }

    private func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_" || character == "$"
    }
}
