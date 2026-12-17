import Foundation

/// A syntax error found while lexing or parsing source text.
///
/// `unsupported` marks syntax that ECMAScript defines and this engine does not implement yet. Conformance
/// tooling uses it to keep a rejected-but-valid program apart from a program the specification rejects.
struct JSSyntaxFailure: Error, Equatable {
    let reason: String
    let scalarOffset: Int?
    let unsupported: Bool
    var atEndOfInput: Bool
    /// A parser position takes precedence over offsets local to a nested literal.
    var tokenIndex: Int?

    var message: String {
        guard let scalarOffset else { return reason }
        return "\(reason) at source offset \(scalarOffset)"
    }

    init(_ reason: String, at scalarOffset: Int? = nil, unsupported: Bool = false, atEndOfInput: Bool = false)
    {
        self.reason = reason
        self.scalarOffset = scalarOffset
        self.unsupported = unsupported
        self.atEndOfInput = atEndOfInput
    }

    static func unsupported(_ feature: String) -> JSSyntaxFailure {
        JSSyntaxFailure("\(feature) is not supported", unsupported: true)
    }
}

/// Raw segments stay uncooked until the parser knows whether a tag precedes
/// the template. Substitutions are tokenized once, in the surrounding lexical goal.
struct JSTemplateToken: Equatable {
    var segments: [String] = []
    var substitutions: [[JSToken]] = []
}

struct JSToken: Equatable {
    enum Kind: Equatable {
        case eof
        case identifier(String)
        case keyword(String)
        case number(Double)
        case bigInt(JSBigInt)
        case string(String)
        case template(JSTemplateToken)
        case punctuator(String)
        /// `#name`, without the `#`.
        case privateName(String)
        /// Only a regular expression needs two strings. Keep that pair out of every other token.
        indirect case regularExpression(String, String)
    }

    var kind: Kind
    /// A line terminator separates this token from the previous one.
    var newlineBefore = false
    /// The literal uses legacy octal syntax, which strict mode code rejects.
    var legacyOctal = false
    /// The identifier or string literal was spelled using an escape sequence.
    var escaped = false
    /// ModuleExportName checks Unicode well-formedness before replacement with U+FFFD.
    var hasUnpairedSurrogate = false
}

final class JSLexer {
    static let keywords: Set<String> = [
        "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete", "do",
        "else", "enum", "export", "extends", "false", "finally", "for", "function", "if", "import", "in",
        "instanceof", "new", "null", "return", "super", "switch", "this", "throw", "true", "try", "typeof",
        "var", "void", "while", "with",
    ]

    private static let punctuators: [[Unicode.Scalar]] = [
        ">>>=", "...", "===", "!==", "**=", "<<=", ">>=", ">>>", "&&=", "||=", "??=", "=>", "==", "!=", "<=",
        ">=", "&&", "||", "??", "?.", "++", "--", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<", ">>",
        "**", "{", "}", "(", ")", "[", "]", ";", ",", ".", ":", "?", "+", "-", "*", "/", "%", "!", "=", "<",
        ">", "&", "|", "^", "~",
    ].map { Array($0.unicodeScalars) }

    private static let maximumTemplateNesting = 16

    private let scalars: [Unicode.Scalar]
    private let maximumTokens: Int
    private let isModule: Bool
    private var index = 0
    private var sawNewline = false
    private var templateNesting = 0

    init(source: String, maximumTokens: Int, isModule: Bool = false) {
        self.scalars = Array(source.unicodeScalars)
        self.maximumTokens = maximumTokens
        self.isModule = isModule
    }

    func lex(recording locations: JSParseLocations? = nil) throws -> [JSToken] {
        if matches("#!") {
            // A hashbang comment is only recognised at the start of the source.
            while index < scalars.count, !JSLexer.isLineTerminator(scalars[index]) { index += 1 }
        }
        return try readTokens(recording: locations, interpolation: false)
    }

    private func readTokens(recording locations: JSParseLocations?, interpolation: Bool) throws -> [JSToken] {
        var result: [JSToken] = []
        var braceDepth = 0
        while true {
            // EOF counts too. Reject before scanning or growing either token table again.
            guard result.count < maximumTokens else {
                throw JSError.budgetExceeded("token count is larger than maximumTokens")
            }
            try skipTrivia()
            locations?.tokenStarts.append(index)
            var token = try nextToken(after: result)
            if interpolation {
                switch token.kind {
                case .punctuator("{"): braceDepth += 1
                case .punctuator("}") where braceDepth == 0: token.kind = .eof
                case .punctuator("}"): braceDepth -= 1
                case .eof:
                    throw JSSyntaxFailure("unterminated template interpolation", atEndOfInput: true)
                default: break
                }
            }
            token.newlineBefore = sawNewline
            sawNewline = false
            result.append(token)
            if token.kind == .eof { return result }
        }
    }

    // MARK: Character classes

    static func isLineTerminator(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "\n" || scalar == "\r" || scalar == "\u{2028}" || scalar == "\u{2029}"
    }

    static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "\t", "\u{0B}", "\u{0C}", " ", "\u{A0}", "\u{FEFF}": return true
        default: return scalar.value > 0x7F && scalar.properties.generalCategory == .spaceSeparator
        }
    }

    static func isIdentifierStart(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.value < 0x80 {
            return scalar == "$" || scalar == "_" || (scalar >= "a" && scalar <= "z")
                || (scalar >= "A" && scalar <= "Z")
        }
        return UnicodeIdentifierProperties.isIdentifierStart(scalar.value)
    }

    static func isIdentifierPart(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.value < 0x80 {
            return isIdentifierStart(scalar) || isDecimalDigit(scalar)
        }
        return scalar == "\u{200C}" || scalar == "\u{200D}"
            || UnicodeIdentifierProperties.isIdentifierContinue(scalar.value)
    }

    private static func isDecimalDigit(_ scalar: Unicode.Scalar) -> Bool { scalar >= "0" && scalar <= "9" }

    private static func digitValue(_ scalar: Unicode.Scalar) -> Int? {
        switch scalar {
        case "0"..."9": return Int(scalar.value - 48)
        case "a"..."z": return Int(scalar.value - 87)
        case "A"..."Z": return Int(scalar.value - 55)
        default: return nil
        }
    }

    // MARK: Trivia

    private func skipTrivia() throws {
        while index < scalars.count {
            let scalar = scalars[index]
            if JSLexer.isLineTerminator(scalar) {
                sawNewline = true
                index += 1
            } else if JSLexer.isWhitespace(scalar) {
                index += 1
            } else if matches("//") {
                while index < scalars.count, !JSLexer.isLineTerminator(scalars[index]) { index += 1 }
            } else if matches("/*") {
                index += 2
                var closed = false
                while index < scalars.count {
                    if matches("*/") {
                        index += 2
                        closed = true
                        break
                    }
                    if JSLexer.isLineTerminator(scalars[index]) { sawNewline = true }
                    index += 1
                }
                guard closed else { throw JSSyntaxFailure("unterminated comment", atEndOfInput: true) }
            } else {
                break
            }
        }
    }

    // MARK: Tokens

    private func nextToken(after tokens: [JSToken]) throws -> JSToken {
        guard index < scalars.count else { return JSToken(kind: .eof) }
        let scalar = scalars[index]
        if scalar == "\"" || scalar == "'" { return try readString() }
        if scalar == "`" { return try readTemplate() }
        if JSLexer.isDecimalDigit(scalar)
            || (scalar == "." && peek(1).map(JSLexer.isDecimalDigit) == true)
        {
            return try readNumber()
        }
        if scalar == "\\" || JSLexer.isIdentifierStart(scalar) { return try readIdentifier() }
        if scalar == "/", regularExpressionMayFollow(tokens) { return try readRegularExpression() }
        if scalar == "#" {
            index += 1
            guard index < scalars.count, scalars[index] == "\\" || JSLexer.isIdentifierStart(scalars[index])
            else { throw JSSyntaxFailure("unexpected character '#'", at: index - 1) }
            let name = try readIdentifier()
            switch name.kind {
            case .identifier(let text), .keyword(let text): return JSToken(kind: .privateName(text))
            default: throw JSSyntaxFailure("invalid private name")
            }
        }
        for candidate in JSLexer.punctuators where matches(candidate) {
            if candidate.count == 2, candidate[0] == "?", candidate[1] == ".",
                peek(2).map(JSLexer.isDecimalDigit) == true
            {
                continue
            }
            index += candidate.count
            var text = String.UnicodeScalarView()
            text.append(contentsOf: candidate)
            return JSToken(kind: .punctuator(String(text)))
        }
        throw JSSyntaxFailure("unexpected character '\(scalar)'", at: index)
    }

    private func regularExpressionMayFollow(_ tokens: [JSToken]) -> Bool {
        switch tokens.last?.kind {
        case nil: return true
        case .punctuator(let text): return text != ")" && text != "]" && text != "}"
        case .keyword(let text): return !["this", "super", "true", "false", "null"].contains(text)
        case .identifier("await") where isModule && tokens.last?.escaped == false:
            let beforeAwait = tokens.dropLast().last?.kind
            return beforeAwait != .punctuator(".") && beforeAwait != .punctuator("?.")
        default: return false
        }
    }

    private func readRegularExpression() throws -> JSToken {
        index += 1
        var pattern = String.UnicodeScalarView()
        var inClass = false
        while true {
            guard index < scalars.count, !JSLexer.isLineTerminator(scalars[index]) else {
                throw JSSyntaxFailure("unterminated regular expression literal")
            }
            let scalar = scalars[index]
            index += 1
            if scalar == "\\" {
                guard index < scalars.count, !JSLexer.isLineTerminator(scalars[index]) else {
                    throw JSSyntaxFailure("unterminated regular expression literal")
                }
                pattern.append(scalar)
                pattern.append(scalars[index])
                index += 1
                continue
            }
            if scalar == "[" {
                inClass = true
            } else if scalar == "]" {
                inClass = false
            } else if scalar == "/", !inClass {
                break
            }
            pattern.append(scalar)
        }
        var flags = String.UnicodeScalarView()
        while index < scalars.count, JSLexer.isIdentifierPart(scalars[index]) {
            flags.append(scalars[index])
            index += 1
        }
        if index < scalars.count, scalars[index] == "\\" {
            throw JSSyntaxFailure("invalid regular expression flags")
        }
        return JSToken(kind: .regularExpression(String(pattern), String(flags)))
    }

    private func readIdentifier() throws -> JSToken {
        var name = String.UnicodeScalarView()
        var escaped = false
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "\\" {
                guard peek(1) == "u" else { throw JSSyntaxFailure("invalid identifier escape") }
                index += 2
                let value = try readUnicodeEscapeValue()
                guard let decoded = Unicode.Scalar(value),
                    name.isEmpty ? JSLexer.isIdentifierStart(decoded) : JSLexer.isIdentifierPart(decoded)
                else { throw JSSyntaxFailure("invalid identifier escape") }
                name.append(decoded)
                escaped = true
            } else if name.isEmpty ? JSLexer.isIdentifierStart(scalar) : JSLexer.isIdentifierPart(scalar) {
                name.append(scalar)
                index += 1
            } else {
                break
            }
        }
        let text = String(name)
        if !escaped, JSLexer.keywords.contains(text) { return JSToken(kind: .keyword(text)) }
        return JSToken(kind: .identifier(text), escaped: escaped)
    }

    /// Reads the part of a `\u` escape after the `u` and returns its code point or UTF-16 code unit.
    private func readUnicodeEscapeValue() throws -> UInt32 {
        if index < scalars.count, scalars[index] == "{" {
            index += 1
            var value: UInt32 = 0
            var digits = 0
            while index < scalars.count, let digit = JSLexer.digitValue(scalars[index]), digit < 16 {
                value = value * 16 + UInt32(digit)
                guard value <= 0x10FFFF else { throw JSSyntaxFailure("invalid Unicode code point escape") }
                digits += 1
                index += 1
            }
            guard digits > 0, index < scalars.count, scalars[index] == "}" else {
                throw JSSyntaxFailure("invalid Unicode code point escape")
            }
            index += 1
            return value
        }
        return try readHexDigits(4)
    }

    private func readHexDigits(_ count: Int) throws -> UInt32 {
        guard index + count <= scalars.count else {
            throw JSSyntaxFailure("invalid escape", at: index)
        }
        var value: UInt32 = 0
        for offset in 0..<count {
            guard let digit = JSLexer.digitValue(scalars[index + offset]), digit < 16 else {
                throw JSSyntaxFailure("invalid escape", at: index)
            }
            value = value * 16 + UInt32(digit)
        }
        index += count
        return value
    }

    private enum EscapeKind { case standard, legacyOctal, unpairedSurrogate }

    /// Adjacent escaped surrogate halves form one scalar, even across line continuations.
    private func appendUnicodeEscape(to value: inout String.UnicodeScalarView) throws -> EscapeKind {
        let first = try readUnicodeEscapeValue()
        if let scalar = Unicode.Scalar(first) {
            value.append(scalar)
            return .standard
        }
        if (0xD800...0xDBFF).contains(first) {
            let saved = index
            while peek(0) == "\\", let next = peek(1), JSLexer.isLineTerminator(next) {
                index += 2
                if next == "\r", peek(0) == "\n" { index += 1 }
            }
            if peek(0) == "\\", peek(1) == "u" {
                index += 2
                let second = try readUnicodeEscapeValue()
                if (0xDC00...0xDFFF).contains(second) {
                    let combined = 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
                    value.append(Unicode.Scalar(combined) ?? "\u{FFFD}")
                    return .standard
                }
            }
            index = saved
        }
        value.append("\u{FFFD}")
        return .unpairedSurrogate
    }

    private func readString() throws -> JSToken {
        let quote = scalars[index]
        index += 1
        var value = String.UnicodeScalarView()
        var legacyOctal = false
        var escaped = false
        var hasUnpairedSurrogate = false
        while true {
            guard index < scalars.count else { throw JSSyntaxFailure("unterminated string literal") }
            let scalar = scalars[index]
            index += 1
            if scalar == quote { break }
            if scalar == "\n" || scalar == "\r" { throw JSSyntaxFailure("unterminated string literal") }
            guard scalar == "\\" else {
                value.append(scalar)
                continue
            }
            escaped = true
            switch try appendEscape(to: &value, inTemplate: false) {
            case .legacyOctal: legacyOctal = true
            case .unpairedSurrogate: hasUnpairedSurrogate = true
            case .standard: break
            }
        }
        return JSToken(
            kind: .string(String(value)),
            legacyOctal: legacyOctal,
            escaped: escaped,
            hasUnpairedSurrogate: hasUnpairedSurrogate
        )
    }

    /// Decodes the escape sequence after a backslash.
    private func appendEscape(to value: inout String.UnicodeScalarView, inTemplate: Bool) throws -> EscapeKind
    {
        guard index < scalars.count else { throw JSSyntaxFailure("unterminated escape sequence") }
        let escaped = scalars[index]
        index += 1
        switch escaped {
        case "n": value.append("\n")
        case "r": value.append("\r")
        case "t": value.append("\t")
        case "b": value.append("\u{08}")
        case "f": value.append("\u{0C}")
        case "v": value.append("\u{0B}")
        case "\r":
            if index < scalars.count, scalars[index] == "\n" { index += 1 }
        case "\n", "\u{2028}", "\u{2029}": break
        case "x": value.append(Unicode.Scalar(try readHexDigits(2)) ?? "\u{FFFD}")
        case "u": return try appendUnicodeEscape(to: &value)
        case "0"..."7":
            let next = index < scalars.count ? scalars[index] : " "
            if escaped == "0", !JSLexer.isDecimalDigit(next) {
                value.append("\0")
                return .standard
            }
            guard !inTemplate else { throw JSSyntaxFailure("octal escape in a template literal") }
            var code = escaped.value - 48
            var length = 1
            let maximumLength = escaped <= "3" ? 3 : 2
            while length < maximumLength, index < scalars.count, scalars[index] >= "0",
                scalars[index] <= "7"
            {
                code = code * 8 + (scalars[index].value - 48)
                index += 1
                length += 1
            }
            value.append(Unicode.Scalar(code) ?? "\u{FFFD}")
            return .legacyOctal
        case "8", "9":
            guard !inTemplate else { throw JSSyntaxFailure("invalid escape in a template literal") }
            value.append(escaped)
            return .legacyOctal
        default: value.append(escaped)
        }
        return .standard
    }

    // MARK: Templates

    private func readTemplate() throws -> JSToken {
        guard templateNesting < JSLexer.maximumTemplateNesting else {
            throw JSError.range("template literal nesting is too deep")
        }
        templateNesting += 1
        let outerNewline = sawNewline
        defer {
            templateNesting -= 1
            sawNewline = outerNewline
        }

        var template = JSTemplateToken()
        index += 1
        var start = index
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "\\" {
                index += 2
            } else if scalar == "`" || (scalar == "$" && peek(1) == "{") {
                var raw = String.UnicodeScalarView()
                raw.append(contentsOf: scalars[start..<index])
                template.segments.append(String(raw))
                if scalar == "`" {
                    index += 1
                    return JSToken(kind: .template(template))
                }
                index += 2
                sawNewline = false
                template.substitutions.append(try readTokens(recording: nil, interpolation: true))
                start = index
            } else {
                index += 1
            }
        }
        throw JSSyntaxFailure("unterminated template literal", atEndOfInput: true)
    }

    /// A tagged template tolerates invalid escapes: the cooked string of such a segment is nil.
    static func templateSegment(_ raw: String, tagged: Bool) throws -> (cooked: String?, raw: String) {
        guard raw.utf8.contains(0x5C) || raw.utf8.contains(0x0D) else { return (raw, raw) }
        let lexer = JSLexer(source: raw, maximumTokens: 0)
        var cooked: String.UnicodeScalarView? = String.UnicodeScalarView()
        var literal = String.UnicodeScalarView()
        while lexer.index < lexer.scalars.count {
            let scalar = lexer.scalars[lexer.index]
            if scalar == "\\" {
                let start = lexer.index
                lexer.index += 1
                var escaped = String.UnicodeScalarView()
                do {
                    _ = try lexer.appendEscape(to: &escaped, inTemplate: true)
                    cooked?.append(contentsOf: escaped)
                } catch {
                    guard tagged else { throw error }
                    cooked = nil
                    lexer.index = min(start + 2, lexer.scalars.count)
                }
                for position in start..<lexer.index {
                    let scalar = lexer.scalars[position]
                    if scalar != "\r" {
                        literal.append(scalar)
                    } else if position + 1 >= lexer.index || lexer.scalars[position + 1] != "\n" {
                        literal.append("\n")
                    }
                }
            } else if scalar == "\r" {
                // Template values normalise CRLF and CR to LF.
                lexer.index += 1
                if lexer.index < lexer.scalars.count, lexer.scalars[lexer.index] == "\n" { lexer.index += 1 }
                cooked?.append("\n")
                literal.append("\n")
            } else {
                cooked?.append(scalar)
                literal.append(scalar)
                lexer.index += 1
            }
        }
        return (cooked.map { String($0) }, String(literal))
    }

    private func readNumber() throws -> JSToken {
        var legacyOctal = false
        let kind: JSToken.Kind
        if scalars[index] == "0", let next = peek(1), "xXoObB".unicodeScalars.contains(next) {
            index += 2
            let radix = next == "x" || next == "X" ? 16 : (next == "o" || next == "O" ? 8 : 2)
            let digits = try readDigits(radix: radix)
            if peek(0) == "n" {
                kind = try readBigInt(digits, radix: radix)
            } else {
                kind = .number(JSLexer.value(ofDigits: digits, radix: radix))
            }
        } else if scalars[index] == "0", let next = peek(1), JSLexer.isDecimalDigit(next) || next == "_" {
            guard next != "_" else { throw JSSyntaxFailure("numeric separator after a leading zero") }
            legacyOctal = true
            let start = index
            while index < scalars.count, JSLexer.isDecimalDigit(scalars[index]) { index += 1 }
            let digits = Array(scalars[start..<index])
            if digits.contains(where: { $0 >= "8" }) {
                index = start
                kind = try readDecimal(allowSeparators: false)
            } else {
                kind = .number(JSLexer.value(ofDigits: digits, radix: 8))
            }
        } else {
            kind = try readDecimal(allowSeparators: true)
        }
        if index < scalars.count {
            let next = scalars[index]
            if JSLexer.isIdentifierStart(next) || JSLexer.isDecimalDigit(next) || next == "\\" {
                throw JSSyntaxFailure("identifier starts immediately after a numeric literal")
            }
        }
        return JSToken(kind: kind, legacyOctal: legacyOctal)
    }

    private func readBigInt(_ digits: [Unicode.Scalar], radix: Int) throws -> JSToken.Kind {
        index += 1
        guard let value = JSBigInt.parse(digits: digits, radix: radix) else {
            throw JSSyntaxFailure("invalid BigInt literal")
        }
        return .bigInt(try value.materialized())
    }

    private func readDigits(radix: Int, allowSeparators: Bool = true) throws -> [Unicode.Scalar] {
        var digits: [Unicode.Scalar] = []
        var previousWasSeparator = false
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "_", allowSeparators {
                guard !digits.isEmpty, !previousWasSeparator else {
                    throw JSSyntaxFailure("misplaced numeric separator")
                }
                previousWasSeparator = true
            } else if let digit = JSLexer.digitValue(scalar), digit < radix {
                digits.append(scalar)
                previousWasSeparator = false
            } else {
                break
            }
            index += 1
        }
        guard !previousWasSeparator else { throw JSSyntaxFailure("misplaced numeric separator") }
        guard !digits.isEmpty || radix == 10 else { throw JSSyntaxFailure("invalid numeric literal") }
        return digits
    }

    private func readDecimal(allowSeparators: Bool) throws -> JSToken.Kind {
        var text = String.UnicodeScalarView()
        let integer = try readDigits(radix: 10, allowSeparators: allowSeparators)
        if allowSeparators, !integer.isEmpty, peek(0) == "n" {
            return try readBigInt(integer, radix: 10)
        }
        text.append(contentsOf: integer.isEmpty ? ["0"] : integer)
        if index < scalars.count, scalars[index] == "." {
            index += 1
            if index < scalars.count, scalars[index] == "_" {
                throw JSSyntaxFailure("misplaced numeric separator")
            }
            let fraction = try readDigits(radix: 10, allowSeparators: allowSeparators)
            guard !integer.isEmpty || !fraction.isEmpty else {
                throw JSSyntaxFailure("invalid numeric literal")
            }
            text.append(".")
            text.append(contentsOf: fraction.isEmpty ? ["0"] : fraction)
        }
        if index < scalars.count, scalars[index] == "e" || scalars[index] == "E" {
            index += 1
            text.append("e")
            if index < scalars.count, scalars[index] == "+" || scalars[index] == "-" {
                text.append(scalars[index])
                index += 1
            }
            let exponent = try readDigits(radix: 10, allowSeparators: allowSeparators)
            guard !exponent.isEmpty else { throw JSSyntaxFailure("missing exponent in a numeric literal") }
            text.append(contentsOf: exponent)
        }
        guard let value = Double(String(text)) else { throw JSSyntaxFailure("invalid numeric literal") }
        return .number(value)
    }

    static func value(ofDigits digits: [Unicode.Scalar], radix: Int) -> Double {
        var value = 0.0
        for digit in digits { value = value * Double(radix) + Double(digitValue(digit) ?? 0) }
        return value
    }

    // MARK: Cursor

    private func peek(_ offset: Int) -> Unicode.Scalar? {
        let position = index + offset
        return position < scalars.count ? scalars[position] : nil
    }

    private func matches(_ text: String) -> Bool { matches(Array(text.unicodeScalars)) }

    private func matches(_ fragment: [Unicode.Scalar]) -> Bool {
        guard index + fragment.count <= scalars.count else { return false }
        for offset in 0..<fragment.count where scalars[index + offset] != fragment[offset] { return false }
        return true
    }
}
