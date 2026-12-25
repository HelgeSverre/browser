import CSS
import DOM
import Foundation

/// The parts of CSS Generated Content that form text. Images and quotes decline
/// to generate a box instead of fabricating a substitute value.
package enum GeneratedContent {
    enum Quote: String, Equatable {
        case open = "open-quote"
        case close = "close-quote"
        case noOpen = "no-open-quote"
        case noClose = "no-close-quote"
    }

    enum Item: Equatable {
        case text(String)
        /// CSS Lists 3 §4.7. `counters()` has a separator. The style is a name, or `none` for no text.
        case counter(name: String, separator: String?, style: String)
        /// CSS Generated Content 3 §4.2.
        case quote(Quote)
    }

    static func items(from value: String?, attribute: (String) -> String?) -> [Item]? {
        guard let value else { return nil }
        var parser = Parser(value)
        return parser.parse(attribute: attribute)
    }

    /// CSSOM preserves the separate strings in the computed content list.
    package static func serialized(_ value: String, attribute: (String) -> String?) -> String? {
        items(from: value, attribute: attribute)?.map { item in
            switch item {
            case .text(let string): return serializedCSSString(string)
            case .counter(let name, let separator, let style):
                let function = separator == nil ? "counter" : "counters"
                let arguments =
                    [name] + (separator.map { [serializedCSSString($0)] } ?? [])
                    + (style == "decimal" ? [] : [style])
                return "\(function)(\(arguments.joined(separator: ", ")))"
            case .quote(let quote):
                return quote.rawValue
            }
        }.joined(separator: " ")
    }

    private struct Parser {
        private let input: [Character]
        private var position = 0

        init(_ value: String) { input = Array(value) }

        mutating func parse(attribute: (String) -> String?) -> [Item]? {
            skipWhitespace()
            let remaining = String(input[position...]).lowercased()
            if remaining == "none" || remaining == "normal" { return nil }
            var result: [Item] = []
            while position < input.count {
                if input[position] == "\"" || input[position] == "'" {
                    guard let string = quoted() else { return nil }
                    result.append(.text(string))
                } else if take("attr(") {
                    guard let name = identifier(), take(")") else { return nil }
                    result.append(.text(attribute(name.lowercased()) ?? ""))
                } else if take("counter(") {
                    guard let item = counter(isNested: false) else { return nil }
                    result.append(item)
                } else if take("counters(") {
                    guard let item = counter(isNested: true) else { return nil }
                    result.append(item)
                } else if let quote = takeQuoteKeyword() {
                    result.append(.quote(quote))
                } else {
                    return nil
                }
                skipWhitespace()
            }
            return result.isEmpty ? nil : result
        }

        /// The arguments of `counter()`, or of `counters()` with its separator.
        private mutating func counter(isNested: Bool) -> Item? {
            guard let name = counterIdentifier(argument()) else { return nil }
            var separator: String?
            if isNested {
                guard take(",") else { return nil }
                skipWhitespace()
                guard position < input.count, input[position] == "\"" || input[position] == "'",
                    let string = quoted()
                else { return nil }
                separator = string
                skipWhitespace()
            }
            var style = "decimal"
            if take(",") {
                let token = argument()
                guard let name = token.lowercased() == "none" ? "none" : counterStyleName(token) else {
                    return nil
                }
                style = name
            }
            return take(")") ? .counter(name: name, separator: separator, style: style) : nil
        }

        private mutating func argument() -> String {
            skipWhitespace()
            let start = position
            while position < input.count, input[position] != ",", input[position] != ")" { position += 1 }
            var end = position
            while end > start, input[end - 1].isWhitespace { end -= 1 }
            return String(input[start..<end])
        }

        private mutating func quoted() -> String? {
            let delimiter = input[position]
            position += 1
            var result = ""
            while position < input.count {
                let character = input[position]
                position += 1
                if character == delimiter { return result }
                if character != "\\" {
                    result.append(character)
                    continue
                }
                guard position < input.count else { return nil }
                if input[position].isNewline {
                    position += 1
                    continue
                }
                let start = position
                while position < input.count, input[position].isHexDigit,
                    position - start < 6
                { position += 1 }
                if position > start,
                    let scalar = UInt32(String(input[start..<position]), radix: 16)
                        .flatMap(UnicodeScalar.init)
                {
                    result.unicodeScalars.append(scalar)
                    if position < input.count, input[position].isWhitespace { position += 1 }
                } else {
                    result.append(input[position])
                    position += 1
                }
            }
            return nil
        }

        private mutating func identifier() -> String? {
            let start = position
            while position < input.count,
                input[position].isLetter || input[position].isNumber || input[position] == "-"
                    || input[position] == "_"
            { position += 1 }
            guard position > start else { return nil }
            return String(input[start..<position])
        }

        private mutating func takeQuoteKeyword() -> Quote? {
            let saved = position
            guard let word = identifier()?.lowercased(), let quote = Quote(rawValue: word) else {
                position = saved
                return nil
            }
            return quote
        }

        private mutating func take(_ string: String) -> Bool {
            let characters = Array(string)
            guard position + characters.count <= input.count,
                String(input[position..<(position + characters.count)]).caseInsensitiveCompare(string)
                    == .orderedSame
            else { return false }
            position += characters.count
            return true
        }

        private mutating func skipWhitespace() {
            while position < input.count, input[position].isWhitespace { position += 1 }
        }
    }
}

extension Engine {
    func generatedContent(_ value: String?, on node: Node) -> [GeneratedContent.Item]? {
        GeneratedContent.items(from: value) { name in
            generatedAttributes.insert(name)
            return node[name]
        }
    }

    /// Gives a pseudo-element's box its text. Counters are written once the whole tree exists.
    func addText(_ items: [GeneratedContent.Item], to box: Box) {
        box.generatedContent = items
        let showsCounter = box.showsCounter
        let showsQuote = box.showsQuote
        if showsCounter || showsQuote { usesCounters = true }
        let text = items.map { if case .text(let text) = $0 { text } else { "" } }.joined()
        guard showsCounter || showsQuote || !text.isEmpty else { return }
        let node = Node(tag: "#text", data: text)
        node.parent = box.node
        let child = build(node, parent: box)
        child.isMarkerPart = box.isMarkerPart
        box.children = [child]
    }
}
