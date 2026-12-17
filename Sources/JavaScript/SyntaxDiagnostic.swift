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

/// Only named scripts retain token starts. Compute positions for successful
/// parses only when the host requests source tracking.
final class JSParseLocations {
    private let start: JSSourcePosition
    var tokenStarts: [Int] = []

    init(_ start: JSSourcePosition) { self.start = start }

    /// Share the source address until the parser needs a position for a statement or call.
    struct Positions {
        let address: String
        let coordinates: [(line: Int, column: Int)]

        subscript(index: Int) -> JSSourcePosition {
            let (line, column) = coordinates[index]
            return JSSourcePosition(address: address, line: line, column: column)
        }
    }

    func positions(in source: String) -> Positions {
        var cursor = source.unicodeScalars.makeIterator()
        var offset = 0
        var position = start
        var afterCR = false
        let coordinates = tokenStarts.map { target in
            while offset < target, let scalar = cursor.next() {
                position.advance(scalar, afterCR: &afterCR)
                offset += 1
            }
            return (position.line, position.column)
        }
        return Positions(address: start.address, coordinates: coordinates)
    }

    func diagnostic(_ failure: JSSyntaxFailure, source: String) -> JSSyntaxDiagnostic {
        let offset: Int?
        if let index = failure.tokenIndex {
            offset = tokenStarts[index]
        } else {
            offset = failure.scalarOffset ?? (failure.atEndOfInput ? nil : tokenStarts.last)
        }
        var position = start
        var afterCR = false
        for (index, scalar) in source.unicodeScalars.enumerated() {
            if index == offset { break }
            position.advance(scalar, afterCR: &afterCR)
        }
        return JSSyntaxDiagnostic(
            sourceName: start.address,
            line: position.line,
            column: position.column,
            message: failure.reason,
            unsupported: failure.unsupported
        )
    }
}
