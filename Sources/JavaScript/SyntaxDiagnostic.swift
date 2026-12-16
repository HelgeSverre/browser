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

/// Only named scripts retain token starts. Compute line and UTF-16 column on failure,
/// so successful parses need neither a line table nor a second pass over the source.
final class JSParseLocations {
    private let name: String
    var tokenStarts: [Int] = []

    init(name: String) { self.name = name }

    func diagnostic(_ failure: JSSyntaxFailure, source: String) -> JSSyntaxDiagnostic {
        let offset: Int?
        if let index = failure.tokenIndex {
            offset = tokenStarts[index]
        } else {
            offset = failure.scalarOffset ?? (failure.atEndOfInput ? nil : tokenStarts.last)
        }
        var line = 1
        var column = 1
        var afterCR = false
        for (index, scalar) in source.unicodeScalars.enumerated() {
            if index == offset { break }
            if JSLexer.isLineTerminator(scalar) {
                if !afterCR || scalar != "\n" { line += 1 }
                column = 1
            } else {
                column += scalar.utf16.count
            }
            afterCR = scalar == "\r"
        }
        return JSSyntaxDiagnostic(
            sourceName: name,
            line: line,
            column: column,
            message: failure.reason,
            unsupported: failure.unsupported
        )
    }
}
