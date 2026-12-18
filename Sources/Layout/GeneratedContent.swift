import CSS
import Foundation

/// The textual subset of CSS Generated Content needed to form anonymous
/// pseudo-element boxes. Unsupported images, counters and quotes decline to
/// generate a box instead of fabricating a substitute value.
package enum GeneratedContent {
    static func text(from value: String?, attribute: (String) -> String?) -> String? {
        guard let value else { return nil }
        var parser = Parser(value)
        return parser.parse(attribute: attribute)
    }

    /// CSSOM preserves the separate strings in the computed content list.
    package static func serialized(_ value: String, attribute: (String) -> String?) -> String? {
        var parser = Parser(value)
        return parser.parse(attribute: attribute, serializing: true)
    }

    private struct Parser {
        private let input: [Character]
        private var position = 0

        init(_ value: String) { input = Array(value) }

        mutating func parse(attribute: (String) -> String?, serializing: Bool = false) -> String? {
            skipWhitespace()
            let remaining = String(input[position...]).lowercased()
            if remaining == "none" || remaining == "normal" { return nil }
            var result = ""
            var found = false
            while position < input.count {
                skipWhitespace()
                guard position < input.count else { break }
                let text: String
                if input[position] == "\"" || input[position] == "'" {
                    guard let string = quoted() else { return nil }
                    text = string
                } else if take("attr(") {
                    guard let name = identifier(), take(")") else { return nil }
                    text = attribute(name.lowercased()) ?? ""
                } else {
                    return nil
                }
                if serializing && found { result += " " }
                result += serializing ? serializedCSSString(text) : text
                found = true
                skipWhitespace()
            }
            return found ? result : nil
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
