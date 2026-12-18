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

/// Track line breaks and UTF-16 width changes, not the parser's lookahead.
/// A lexical goal change can replace several tentative tokens with one literal.
final class JSParseLocations {
    private let lexer: JSLexer
    private var cursor = 0
    private var position: JSSourcePosition
    private var afterCR = false
    private var checkpoints: [(offset: Int, line: Int, column: Int)]

    init(_ start: JSSourcePosition, lexer: JSLexer) {
        position = start
        self.lexer = lexer
        checkpoints = [(0, start.line, start.column)]
    }

    subscript(index: Int) -> JSSourcePosition {
        location(at: lexer.tokenRanges[index].lowerBound)
    }

    private func location(at target: Int) -> JSSourcePosition {
        while cursor < target {
            let scalar = lexer.scalars[cursor]
            position.advance(scalar, afterCR: &afterCR)
            cursor += 1
            if JSLexer.isLineTerminator(scalar) || scalar.value > 0xFFFF {
                checkpoints.append((cursor, position.line, position.column))
            }
        }
        if cursor == target { return position }
        var lower = 0
        var upper = checkpoints.count
        while lower + 1 < upper {
            let middle = (lower + upper) / 2
            if checkpoints[middle].offset <= target { lower = middle } else { upper = middle }
        }
        let (base, line, column) = checkpoints[lower]
        return JSSourcePosition(
            address: position.address,
            line: line,
            column: column + target - base,
            redactErrors: position.redactErrors
        )
    }

    func diagnostic(_ failure: JSSyntaxFailure) -> JSSyntaxDiagnostic {
        let offset: Int?
        if let index = failure.tokenIndex {
            offset = lexer.tokenRanges[index].lowerBound
        } else {
            offset = failure.scalarOffset ?? (failure.atEndOfInput ? nil : lexer.tokenRanges.last?.lowerBound)
        }
        let position = location(at: offset ?? lexer.scalars.count)
        return JSSyntaxDiagnostic(
            sourceName: position.address,
            line: position.line,
            column: position.column,
            message: failure.reason,
            unsupported: failure.unsupported
        )
    }
}
