import DOM
import Foundation
import Platform

/// The parts of CSS Generated Content: text, counters, quotes, and images/gradients.
package enum GeneratedContent {
    package enum Quote: String, Equatable {
        case open = "open-quote"
        case close = "close-quote"
        case noOpen = "no-open-quote"
        case noClose = "no-close-quote"
    }

    package enum CounterStyleRef: Equatable {
        case none
        case named(String)
        case symbols(CSSSymbolsFunction)

        var serialized: String {
            switch self {
            case .none: "none"
            case .named(let name): name
            case .symbols(let fn): fn.serialized
            }
        }
    }

    package enum Item: Equatable {
        case text(String)
        /// CSS Lists 3 §4.7. `counters()` has a separator. The style is a name, `symbols()`, or `none`.
        case counter(name: String, separator: String?, style: CounterStyleRef)
        /// CSS Generated Content 3 §4.2.
        case quote(Quote)
        /// CSS Generated Content 3 §3.1: `url(...)`, `image-set()`, or CSS gradient function.
        case image(String)
    }

    package struct Parsed {
        package let items: [Item]
        package let altText: [Item]?
    }

    package static func parsed(from value: String?, attribute: (String) -> String?) -> Parsed? {
        guard let value else { return nil }
        var parser = Parser(value)
        return parser.parse(attribute: attribute)
    }

    /// Validate the list without substituting attributes or losing its specified spelling.
    static func normalized(_ value: String) -> String? {
        let keyword = value.asciiLowercased
        if keyword == "normal" || keyword == "none" { return keyword }
        var parser = Parser(value, checkingSyntax: true)
        return parser.parse(attribute: { _ in nil }) == nil ? nil : value
    }

    /// CSSOM preserves the separate strings in the computed content list, including
    /// alternative text after `/`.
    package static func serialized(_ value: String, attribute: (String) -> String?) -> String? {
        var parser = Parser(value)
        guard let parsed = parser.parse(attribute: attribute) else { return nil }
        let primary = serialize(parsed.items)
        guard let altText = parsed.altText else { return primary }
        return "\(primary) / \(serialize(altText))"
    }

    private static func serialize(_ items: [Item]) -> String {
        items.map { item in
            switch item {
            case .text(let string): return serializedCSSString(string)
            case .counter(let name, let separator, let style):
                let function = separator == nil ? "counter" : "counters"
                let styleArg = style == .named("decimal") ? [] : [style.serialized]
                let arguments = [name] + (separator.map { [serializedCSSString($0)] } ?? []) + styleArg
                return "\(function)(\(arguments.joined(separator: ", ")))"
            case .quote(let quote):
                return quote.rawValue
            case .image(let source):
                return source
            }
        }.joined(separator: " ")
    }

    /// A stand-alone typed attr() in a length or color declaration. Only
    /// validated numeric and color tokens can come from the element.
    struct AttributeValue: Sendable {
        let name: String
        fileprivate let type: AttrType
        fileprivate let fallback: String?

        static func parse(_ value: String, for property: String) -> Self? {
            guard let first = value.utf8.first, first | 0x20 == UInt8(ascii: "a"),
                isASCIIEqualIgnoringCase(value.utf8.prefix(5), "attr(")
            else { return nil }
            switch property {
            case "width", "height", "min-width", "max-width", "min-height", "max-height",
                "inline-size", "block-size", "min-inline-size", "max-inline-size", "min-block-size",
                "max-block-size", "top", "right", "bottom", "left", "margin-top", "margin-right",
                "margin-bottom", "margin-left", "padding-top", "padding-right", "padding-bottom",
                "padding-left",
                "color", "background-color", "border-top-color", "border-right-color", "border-bottom-color",
                "border-left-color", "outline-color", "column-rule-color", "caret-color", "accent-color",
                "text-emphasis-color":
                var parser = Parser(value)
                return parser.typedAttribute()
            default:
                return nil
            }
        }

        func substituting(_ raw: String?) -> String? {
            raw.flatMap(type.format) ?? fallback
        }
    }

    fileprivate enum AttrType: Sendable {
        case string
        case unit(String)
        case syntax(String)

        private static let lengthUnits: Set<String> = [
            "px", "em", "rem", "ex", "rex", "ch", "rch", "cap", "rcap", "ic", "ric", "lh", "rlh",
            "vw", "vh", "vi", "vb", "vmin", "vmax", "svw", "svh", "svi", "svb", "svmin", "svmax",
            "lvw", "lvh", "lvi", "lvb", "lvmin", "lvmax", "dvw", "dvh", "dvi", "dvb", "dvmin", "dvmax",
            "cqw", "cqh", "cqi", "cqb", "cqmin", "cqmax", "cm", "mm", "q", "in", "pc", "pt",
        ]

        private static let angleTimeUnits: Set<String> = [
            "deg", "grad", "rad", "turn", "s", "ms", "hz", "khz",
        ]

        static let validUnits: Set<String> = lengthUnits.union(angleTimeUnits)

        static let validSyntaxes: Set<String> = [
            "<string>", "<number>", "<integer>", "<length>", "<percentage>", "<length-percentage>", "<color>",
        ]

        func format(_ raw: String) -> String? {
            switch self {
            case .string:
                return raw
            case .unit(let unit):
                // CSS Values 5 §8.7. An unknown unit selects the fallback.
                guard unit == "%" || Self.validUnits.contains(unit) else { return nil }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let number = cssNumber(trimmed) else { return nil }
                return Self.formatNumber(number) + unit
            case .syntax(let syntax):
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                switch syntax {
                case "<string>", "*":
                    return raw
                case "<number>":
                    guard let number = cssNumber(trimmed) else { return nil }
                    return Self.formatNumber(number)
                case "<integer>":
                    guard !trimmed.isEmpty, !trimmed.contains("."), !trimmed.contains("e"),
                        !trimmed.contains("E"), let number = cssNumber(trimmed), number.rounded() == number
                    else { return nil }
                    return Self.formatNumber(number)
                case "<length>":
                    guard let parsed = Self.parseDimension(trimmed),
                        parsed.unit.isEmpty ? parsed.number == 0 : Self.lengthUnits.contains(parsed.unit)
                    else { return nil }
                    return Self.formatNumber(parsed.number) + parsed.unit
                case "<percentage>":
                    guard let parsed = Self.parseDimension(trimmed), parsed.unit == "%" else { return nil }
                    return Self.formatNumber(parsed.number) + "%"
                case "<length-percentage>":
                    guard let parsed = Self.parseDimension(trimmed),
                        parsed.unit.isEmpty
                            ? parsed.number == 0
                            : (parsed.unit == "%" || Self.lengthUnits.contains(parsed.unit))
                    else { return nil }
                    return Self.formatNumber(parsed.number) + parsed.unit
                case "<color>":
                    guard parseColor(trimmed) != nil else { return nil }
                    return trimmed
                default:
                    return nil
                }
            }
        }

        private static func formatNumber(_ number: Double) -> String {
            let value = number == 0 ? 0 : number
            if value.rounded() == value, abs(value) < 1e15 {
                return String(Int64(value))
            }
            return String(value)
        }

        private static func parseDimension(_ text: String) -> (number: Double, unit: String)? {
            guard let number = numberPrefix(text) else { return nil }
            return (number.value, String(text[number.end...]).asciiLowercased)
        }
    }

    private struct Parser {
        private let input: [Character]
        private var position = 0

        private let checkingSyntax: Bool

        init(_ value: String, checkingSyntax: Bool = false) {
            input = Array(value)
            self.checkingSyntax = checkingSyntax
        }

        mutating func parse(attribute: (String) -> String?) -> Parsed? {
            skipWhitespace()
            let remaining = String(input[position...]).lowercased()
            if remaining == "none" || remaining == "normal" { return nil }
            guard let items = parseItems(stoppingAtSlash: true, attribute: attribute) else { return nil }
            guard take("/") else { return Parsed(items: items, altText: nil) }
            guard let altText = parseItems(stoppingAtSlash: false, attribute: attribute) else { return nil }
            return Parsed(items: items, altText: altText)
        }

        private mutating func parseItems(
            stoppingAtSlash: Bool,
            attribute: (String) -> String?
        ) -> [Item]? {
            var result: [Item] = []
            skipWhitespace()
            while position < input.count {
                if stoppingAtSlash, input[position] == "/" { break }
                guard let item = parseItem(attribute: attribute, allowQuotes: stoppingAtSlash) else {
                    return nil
                }
                result.append(item)
                skipWhitespace()
            }
            return result.isEmpty ? nil : result
        }

        private mutating func parseItem(
            attribute: (String) -> String?,
            allowQuotes: Bool = false
        ) -> Item? {
            if input[position] == "\"" || input[position] == "'" {
                return quoted().map(Item.text)
            }
            if take("attr(") {
                return parseAttr(attribute: attribute)
            }
            if take("counter(") {
                return counter(isNested: false)
            }
            if take("counters(") {
                return counter(isNested: true)
            }
            if allowQuotes, let image = parseImageFunction() {
                return .image(image)
            }
            if allowQuotes, let quote = takeQuoteKeyword() {
                return .quote(quote)
            }
            return nil
        }

        private static let imageFunctionPrefixes = [
            "url(",
            "image(",
            "cross-fade(",
            "image-set(", "-webkit-image-set(",
            "linear-gradient(", "repeating-linear-gradient(",
            "radial-gradient(", "repeating-radial-gradient(",
            "conic-gradient(", "repeating-conic-gradient(",
            "-webkit-linear-gradient(", "-webkit-repeating-linear-gradient(",
            "-webkit-radial-gradient(", "-webkit-repeating-radial-gradient(",
            "-webkit-gradient(",
        ]

        private mutating func parseImageFunction() -> String? {
            let start = position
            guard let prefix = Self.imageFunctionPrefixes.first(where: { take($0) }) else {
                return nil
            }
            var depth = 1
            while position < input.count, depth > 0 {
                let ch = input[position]
                position += 1
                if ch == "\"" || ch == "'" {
                    while position < input.count {
                        let inner = input[position]
                        position += 1
                        if inner == "\\" {
                            if position < input.count { position += 1 }
                            continue
                        }
                        if inner == ch { break }
                    }
                } else if ch == "(" {
                    depth += 1
                } else if ch == ")" {
                    depth -= 1
                }
            }
            guard depth == 0 else {
                position = start
                return nil
            }
            let token = String(input[start..<position])
            let valid: Bool
            switch prefix {
            case "url(":
                valid = parseURLFunction(token, from: token.startIndex)?.end == token.endIndex
            case "image(":
                valid = CSSImageFunction.parse(token) != nil
            case "cross-fade(":
                valid = CSSCrossFade.parse(token) != nil
            case "image-set(", "-webkit-image-set(":
                valid = CSSImageSet.parse(token) != nil
            default:
                let body = String(token[token.index(token.startIndex, offsetBy: prefix.count)...].dropLast())
                valid = splitTopLevel(body, separator: ",").count >= 2
            }
            guard valid else {
                position = start
                return nil
            }
            return token
        }

        /// CSS Values 5: `attr(<name> <type-or-unit>?, <fallback>?)`.
        private mutating func parseAttr(attribute: (String) -> String?) -> Item? {
            skipWhitespace()
            guard let name = identifier() else { return nil }
            skipWhitespace()
            var type: AttrType = .string
            if position < input.count, input[position] != ",", input[position] != ")" {
                guard let parsedType = parseAttrType() else { return nil }
                type = parsedType
                skipWhitespace()
            }
            var fallback: Item?
            if take(",") {
                // The fallback is a declaration value until attr() substitution at computed-value time.
                if checkingSyntax {
                    _ = argument(throughCommas: true)
                    return take(")") ? .text("") : nil
                }
                skipWhitespace()
                guard position < input.count, input[position] != ")",
                    let parsedFallback = parseItem(attribute: attribute)
                else { return nil }
                fallback = parsedFallback
                skipWhitespace()
            }
            guard take(")") else { return nil }
            if let raw = attribute(name.lowercased()), let formatted = type.format(raw) {
                return .text(formatted)
            }
            return fallback ?? .text("")
        }

        mutating func typedAttribute() -> AttributeValue? {
            guard take("attr(") else { return nil }
            skipWhitespace()
            guard let raw = identifier(), let name = cssIdentifier(raw) else { return nil }
            skipWhitespace()
            guard let type = parseAttrType(inDeclaration: true) else { return nil }
            switch type {
            case .unit, .syntax("<number>"), .syntax("<integer>"), .syntax("<color>"),
                .syntax("<length>"), .syntax("<percentage>"), .syntax("<length-percentage>"):
                break
            default: return nil
            }
            skipWhitespace()
            let fallback = take(",") ? argument(throughCommas: true) : nil
            guard take(")"), position == input.count else { return nil }
            return AttributeValue(name: name, type: type, fallback: fallback)
        }

        private mutating func parseAttrType(inDeclaration: Bool = false) -> AttrType? {
            if take("type(") {
                skipWhitespace()
                let syntax: String
                if take("*") {
                    syntax = "*"
                } else {
                    guard take("<"), let name = identifier()?.lowercased(), take(">"),
                        AttrType.validSyntaxes.contains("<\(name)>")
                    else { return nil }
                    syntax = "<\(name)>"
                }
                skipWhitespace()
                return take(")") ? .syntax(syntax) : nil
            }
            if take("%") { return .unit("%") }
            guard let token = identifier()?.lowercased() else { return nil }
            if inDeclaration {
                guard token != "raw-string", cssIdentifier(token) != nil else { return nil }
                return token == "number" ? .syntax("<number>") : .unit(token)
            }
            switch token {
            case "string", "raw-string": return .string
            case "number": return .syntax("<number>")
            case "integer": return .syntax("<integer>")
            case "length": return .syntax("<length>")
            case "percentage": return .syntax("<percentage>")
            case "length-percentage": return .syntax("<length-percentage>")
            case "color": return .syntax("<color>")
            default:
                return AttrType.validUnits.contains(token) ? .unit(token) : nil
            }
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
            var style: CounterStyleRef = .named("decimal")
            if take(",") {
                let token = argument()
                if token.asciiLowercased == "none" {
                    style = .none
                } else if let symbols = CSSSymbolsFunction(rawValue: token) {
                    style = .symbols(symbols)
                } else if let name = counterStyleName(token) {
                    style = .named(name)
                } else {
                    return nil
                }
            }
            return take(")") ? .counter(name: name, separator: separator, style: style) : nil
        }

        private mutating func argument(throughCommas: Bool = false) -> String {
            skipWhitespace()
            let start = position
            var depth = 0
            while position < input.count {
                let ch = input[position]
                if ch == "\"" || ch == "'" {
                    let quote = ch
                    position += 1
                    while position < input.count {
                        let inner = input[position]
                        position += 1
                        if inner == "\\" {
                            if position < input.count { position += 1 }
                            continue
                        }
                        if inner == quote { break }
                    }
                    continue
                }
                if ch == "(" {
                    depth += 1
                } else if ch == ")" {
                    if depth == 0 { break }
                    depth -= 1
                } else if ch == ",", depth == 0, !throughCommas {
                    break
                }
                position += 1
            }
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
