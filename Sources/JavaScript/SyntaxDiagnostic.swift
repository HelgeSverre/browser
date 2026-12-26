/// A failure in the named script itself. Runtime exceptions, including errors thrown by
/// nested eval, have no position in this source.
package struct JSSyntaxDiagnostic: Error, CustomStringConvertible {
    package let sourceName: String
    package let line: Int
    package let column: Int
    package let message: String
    package let unsupported: Bool

    package var description: String {
        "\(sourceName):\(line):\(column): \(JSError.syntax(message))"
    }
}

/// Finds the line and column of any offset of a source, which has to live as long.
final class JSParseLocations {
    /// A place whose line and column are known. The bytes from here to the next mark are ASCII, or few.
    private struct Mark {
        let offset: Int
        let line: Int
        let column: Int
        let isASCII: Bool
    }

    private let bytes: UnsafePointer<UInt8>
    private let count: Int
    private let start: JSSourcePosition
    private lazy var marks = findMarks()
    /// The mark in front of the offset that was looked up last. Most lookups stay near it.
    private var nearest = 0

    init(_ start: JSSourcePosition, source: JSSourceText) {
        self.start = start
        bytes = source.bytes
        count = source.count
    }

    subscript(offset: Int) -> JSSourcePosition {
        if marks[nearest].offset > offset || nearest + 1 < marks.count && marks[nearest + 1].offset <= offset
        {
            var lower = 0
            var upper = marks.count
            while lower + 1 < upper {
                let middle = (lower + upper) / 2
                if marks[middle].offset <= offset { lower = middle } else { upper = middle }
            }
            nearest = lower
        }
        let mark = marks[nearest]
        let distance = mark.isASCII ? offset - mark.offset : width(of: mark.offset..<offset)
        return JSSourcePosition(
            address: start.address,
            line: mark.line,
            column: mark.column + distance,
            redactErrors: start.redactErrors
        )
    }

    /// The length of a range in UTF-16 code units.
    private func width(of range: Range<Int>) -> Int {
        range.reduce(0) { width, offset in
            let byte = bytes[offset]
            return byte & 0xC0 == 0x80 ? width : width + (byte >= 0xF0 ? 2 : 1)
        }
    }

    /// Marks the start of each line. Text outside of ASCII gets a mark in front of it and one behind each
    /// stretch, so that no lookup has far to count.
    private func findMarks() -> [Mark] {
        var mark = Mark(offset: 0, line: start.line, column: start.column, isASCII: true)
        var marks: [Mark] = []
        func begin(at offset: Int, line: Int, column: Int, isASCII: Bool) {
            marks.append(mark)
            mark = Mark(offset: offset, line: line, column: column, isASCII: isASCII)
        }
        var offset = 0
        while offset < count {
            if mark.isASCII, Self.isPlain(bytes + offset) {
                offset += 8
                continue
            }
            let byte = bytes[offset]
            if byte == 0x0A || byte == 0x0D {
                offset += byte == 0x0D && bytes[offset + 1] == 0x0A ? 2 : 1
                begin(at: offset, line: mark.line + 1, column: 1, isASCII: true)
            } else if byte < 0x80 {
                offset += 1
            } else {
                let (scalar, next) = JSSourceText.scalar(bytes, at: offset)
                if JSLexer.isLineTerminator(scalar) {
                    begin(at: next, line: mark.line + 1, column: 1, isASCII: true)
                } else if mark.isASCII {
                    let column = mark.column + offset - mark.offset
                    begin(at: offset, line: mark.line, column: column, isASCII: false)
                }
                offset = next
            }
            if !mark.isASCII, offset - mark.offset >= 64 {
                let column = mark.column + width(of: mark.offset..<offset)
                begin(at: offset, line: mark.line, column: column, isASCII: true)
            }
        }
        marks.append(mark)
        return marks
    }

    /// Whether eight bytes are ASCII without a line terminator. They are if none is below 0x0E, which
    /// takes a tab for a line terminator too.
    @inline(__always)
    private static func isPlain(_ bytes: UnsafePointer<UInt8>) -> Bool {
        let word = UnsafeRawPointer(bytes).loadUnaligned(as: UInt64.self)
        return ((word &- 0x0E0E_0E0E_0E0E_0E0E) | word) & 0x8080_8080_8080_8080 == 0
    }

    func diagnostic(_ failure: JSSyntaxFailure) -> JSSyntaxDiagnostic {
        let position = self[failure.sourceOffset ?? count]
        return JSSyntaxDiagnostic(
            sourceName: position.address,
            line: position.line,
            column: position.column,
            message: failure.reason,
            unsupported: failure.unsupported
        )
    }
}
