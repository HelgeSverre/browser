/// The blocks of a `text/gemini` document, version 0.24.1. Each line stands alone. Only preformatted
/// lines depend on the ones before them.
enum Gemtext {
    enum Block: Equatable {
        case text(String)
        case link(address: String, name: String)
        case heading(level: Int, String)
        case item(String)
        case quote(String)
        case preformatted([String], description: String)
    }

    static func blocks(_ source: String) -> [Block] {
        var result: [Block] = []
        var preformatted: (lines: [String], description: String)?
        for line in lines(source) {
            if line.hasPrefix("```") {
                if let block = preformatted {
                    result.append(.preformatted(block.lines, description: block.description))
                    preformatted = nil
                } else {
                    preformatted = ([], trim(line.dropFirst(3)))
                }
            } else if preformatted != nil {
                preformatted?.lines.append(line)
            } else {
                result.append(block(line))
            }
        }
        if let block = preformatted {
            result.append(.preformatted(block.lines, description: block.description))
        }
        return result
    }

    private static func block(_ line: String) -> Block {
        if line.hasPrefix("=>") {
            let rest = trim(line.dropFirst(2))
            let address = rest.prefix { !isSpace($0) }
            guard !address.isEmpty else { return .text(line) }
            let name = trim(rest[address.endIndex...])
            return .link(address: String(address), name: name.isEmpty ? String(address) : name)
        }
        if line.hasPrefix("#") {
            let level = line.prefix(3).prefix { $0 == "#" }.count
            return .heading(level: level, trim(line.dropFirst(level)))
        }
        if line.hasPrefix("* ") { return .item(trim(line.dropFirst(2))) }
        if line.hasPrefix(">") { return .quote(trim(line.dropFirst())) }
        return .text(line)
    }

    /// Lines end in CRLF or LF. Compare bytes, because Swift reads CRLF as one character.
    private static func lines(_ source: String) -> [String] {
        var lines = source.utf8.split(separator: 0x0A, omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true { lines.removeLast() }
        return lines.map { String(decoding: $0.last == 0x0D ? $0.dropLast() : $0, as: UTF8.self) }
    }

    private static func isSpace(_ character: Character) -> Bool { character == " " || character == "\t" }

    private static func trim(_ text: Substring) -> String {
        var text = text.drop(while: isSpace)
        while let last = text.last, isSpace(last) { text.removeLast() }
        return String(text)
    }
}
