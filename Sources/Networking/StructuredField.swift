import Foundation

/// RFC 9651 projections for token lists, policy dictionaries and request fields.
package enum StructuredField {
    package enum BareItem: Equatable, Sendable {
        case token(String)
        case string(String)
        case boolean(Bool)
        /// Other valid types are checked but have no policy meaning.
        case other
    }

    package struct Member: Equatable, Sendable {
        package let items: [BareItem]
        package let isInnerList: Bool
        package let parameters: [String: BareItem]
    }

    /// A missing or malformed field is distinct from a present, empty list.
    package static func tokenList(_ lines: [String]) -> [String]? {
        guard var parser = Parser(lines) else { return nil }
        var result: [String] = []
        while !parser.input.isEmpty {
            guard case .token(let token) = try? parser.item(),
                (try? parser.parameters()) != nil, parser.finishMember()
            else { return nil }
            result.append(token)
        }
        return result
    }

    package static func dictionary(_ lines: [String]) -> [String: Member]? {
        guard var parser = Parser(lines) else { return nil }
        var result: [String: Member] = [:]
        while !parser.input.isEmpty {
            guard let key = try? parser.key(), let member = try? parser.member(), parser.finishMember()
            else { return nil }
            result[key] = member
        }
        return result
    }

    package static func boolean(_ value: Bool) -> String { value ? "?1" : "?0" }

    package static func integer(_ value: Int) -> String? {
        guard value.magnitude <= 999_999_999_999_999 else { return nil }
        return String(value)
    }

    /// RFC 9651 §4.1.5 rounds a decimal to thousandths before checking
    /// its integer part. Use the shortest decimal spelling to preserve ties.
    package static func decimal(_ value: Double) -> String? {
        guard value.isFinite, abs(value) < 1e12 else { return nil }
        if abs(value) <= 0.0005 { return "0.0" }
        let locale = Locale(identifier: "en_US_POSIX")
        guard var source = Decimal(string: String(value), locale: locale) else { return nil }
        var rounded = Decimal()
        NSDecimalRound(&rounded, &source, 3, .bankers)
        guard abs(rounded) < 1_000_000_000_000 else { return nil }
        let digits = NSDecimalString(&rounded, locale)
        return digits.contains(".") ? digits : digits + ".0"
    }

    package static func string(_ value: String) -> String? {
        guard value.utf8.allSatisfy({ (0x20...0x7e).contains($0) }) else { return nil }
        var result = "\""
        for character in value {
            if character == "\"" || character == "\\" { result.append("\\") }
            result.append(character)
        }
        result.append("\"")
        return result
    }

    package static func stringList(_ values: [String]) -> String? {
        list(values, encode: string)
    }

    package static func versionedList(_ values: [(String, String)]) -> String? {
        list(values) { name, version in
            guard let name = string(name), let version = string(version) else { return nil }
            return name + ";v=" + version
        }
    }

    private static func list<T>(_ values: [T], encode: (T) -> String?) -> String? {
        var result = ""
        for value in values {
            guard let item = encode(value) else { return nil }
            if !result.isEmpty { result += ", " }
            result += item
        }
        return result
    }

    private struct Parser {
        struct Invalid: Error {}
        var input: Substring

        init?(_ lines: [String]) {
            guard !lines.isEmpty else { return nil }
            let combined = lines.joined(separator: ", ")
            guard combined.utf8.allSatisfy({ $0 < 128 }) else { return nil }
            input = combined[...]
            spaces()
        }

        mutating func consume(_ character: Character) -> Bool {
            guard input.first == character else { return false }
            input.removeFirst()
            return true
        }

        mutating func spaces() {
            while consume(" ") {}
        }

        /// HTAB is allowed around commas, but not within inner lists or parameters.
        mutating func finishMember() -> Bool {
            while consume(" ") || consume("\t") {}
            if input.isEmpty { return true }
            guard consume(",") else { return false }
            while consume(" ") || consume("\t") {}
            return !input.isEmpty
        }

        mutating func key() throws -> String {
            guard let first = input.first, first.isLowercase || first == "*" else { throw Invalid() }
            let key = input.prefix { $0.isLowercase || $0.isNumber || "_-.*".contains($0) }
            input = input[key.endIndex...]
            return String(key)
        }

        mutating func member() throws -> Member {
            let explicit = consume("=")
            let inner = explicit && consume("(")
            var items: [BareItem] = []
            if inner {
                spaces()
                while !consume(")") {
                    items.append(try item())
                    _ = try parameters()
                    guard input.first == ")" || input.first == " " else { throw Invalid() }
                    spaces()
                }
            } else {
                items.append(explicit ? try item() : .boolean(true))
            }
            return try Member(items: items, isInnerList: inner, parameters: parameters())
        }

        mutating func parameters() throws -> [String: BareItem] {
            var result: [String: BareItem] = [:]
            while consume(";") {
                spaces()
                let name = try key()
                result[name] = consume("=") ? try item() : .boolean(true)
            }
            return result
        }

        mutating func item() throws -> BareItem {
            guard let first = input.first else { throw Invalid() }
            if first.isLetter || first == "*" {
                let token = input.prefix { $0.isLetter || $0.isNumber || "!#$%&'*+-.^_`|~:/".contains($0) }
                input = input[token.endIndex...]
                return .token(String(token))
            }
            if consume("?") {
                if consume("1") { return .boolean(true) }
                guard consume("0") else { throw Invalid() }
                return .boolean(false)
            }
            if consume("\"") { return .string(try quoted(display: false)) }
            if consume("%") {
                guard consume("\"") else { throw Invalid() }
                _ = try quoted(display: true)
            } else if consume(":") {
                try binary()
            } else {
                try number(date: consume("@"))
            }
            return .other
        }

        mutating func quoted(display: Bool) throws -> String {
            var bytes: [UInt8] = []
            while let character = input.popFirst(), let byte = character.asciiValue, (32...126).contains(byte)
            {
                if character == "\"" {
                    guard let text = String(validating: bytes, as: UTF8.self) else { throw Invalid() }
                    return text
                }
                if display && character == "%" {
                    let hex = input.prefix(2)
                    guard hex.count == 2, hex.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
                        let value = UInt8(hex, radix: 16)
                    else { throw Invalid() }
                    input = input[hex.endIndex...]
                    bytes.append(value)
                } else if !display && character == "\\" {
                    guard let escaped = input.popFirst(), escaped == "\"" || escaped == "\\",
                        let value = escaped.asciiValue
                    else { throw Invalid() }
                    bytes.append(value)
                } else {
                    bytes.append(byte)
                }
            }
            throw Invalid()
        }

        mutating func number(date: Bool) throws {
            _ = consume("-")
            let digits = input.prefix(while: \.isNumber)
            input = input[digits.endIndex...]
            // RFC 9651 §4.2.4 counts digits, excluding the optional sign.
            guard (1...15).contains(digits.count) else { throw Invalid() }
            if !date && consume(".") {
                let fraction = input.prefix(while: \.isNumber)
                guard digits.count <= 12, (1...3).contains(fraction.count) else { throw Invalid() }
                input = input[fraction.endIndex...]
            }
        }

        mutating func binary() throws {
            let data = input.prefix { $0.isLetter || $0.isNumber || $0 == "+" || $0 == "/" }
            input = input[data.endIndex...]
            let padding = input.prefix { $0 == "=" }
            input = input[padding.endIndex...]
            // Base64 padding can be omitted. One trailing sextet cannot
            // represent a byte, and excess padding is invalid.
            let needed = (4 - data.count % 4) % 4
            guard needed != 3, padding.count <= needed, consume(":") else { throw Invalid() }
        }
    }
}
