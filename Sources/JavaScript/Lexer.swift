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

/// An unprocessed template segment. The parser knows whether a tag permits invalid escapes.
struct JSTemplateSegment: Equatable {
    let raw: String
    let isTail: Bool
}

struct JSToken: Equatable {
    enum Kind: Equatable {
        case eof
        case identifier(String)
        case keyword(String)
        case number(Double)
        case bigInt(JSBigInt)
        case string(JSString)
        case template(JSTemplateSegment)
        case punctuator(String)
        /// `#name`, without the `#`.
        case privateName(String)
    }

    var kind: Kind
    /// A line terminator separates this token from the previous one.
    var newlineBefore = false
    /// The literal uses legacy octal syntax, which strict mode code rejects.
    var legacyOctal = false
    /// The identifier or string literal was spelled using an escape sequence.
    var escaped = false
}

final class JSLexer {
    static let keywords: Set<String> = [
        "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete", "do",
        "else", "enum", "export", "extends", "false", "finally", "for", "function", "if", "import", "in",
        "instanceof", "new", "null", "return", "super", "switch", "this", "throw", "true", "try", "typeof",
        "var", "void", "while", "with",
    ]

    /// Each group keeps longest matches first and shares token spellings across scans.
    private static let punctuators: [[(text: String, scalars: [Unicode.Scalar])]] = {
        var groups = Array(repeating: [(String, [Unicode.Scalar])](), count: 128)
        for text in [
            ">>>=", "...", "===", "!==", "**=", "<<=", ">>=", ">>>", "&&=", "||=", "??=",
            "=>", "==", "!=", "<=", ">=", "&&", "||", "??", "?.", "++", "--",
            "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<", ">>", "**",
            "{", "}", "(", ")", "[", "]", ";", ",", ".", ":", "?", "+", "-",
            "*", "/", "%", "!", "=", "<", ">", "&", "|", "^", "~",
        ] {
            let scalars = Array(text.unicodeScalars)
            groups[Int(scalars[0].value)].append((text, scalars))
        }
        return groups
    }()

    let scalars: [Unicode.Scalar]
    let maximumTokens: Int
    private let isModule: Bool
    private var index = 0
    private var sawNewline = false
    private var tokens: [JSToken] = []
    private(set) var tokenRanges: [Range<Int>] = []
    private var failure: (any Error)?

    init(source: String, maximumTokens: Int, isModule: Bool = false) {
        // Counting a Unicode scalar view traverses the source. UTF-8 length
        // is an upper bound and is exact for ASCII.
        var scalars: [Unicode.Scalar] = []
        scalars.reserveCapacity(source.utf8.count)
        for scalar in source.unicodeScalars { scalars.append(scalar) }
        self.scalars = scalars
        self.maximumTokens = maximumTokens
        self.isModule = isModule
    }

    /// Lookahead uses InputElementDiv. Only the grammar can select the other lexical goals.
    /// Defer a lexical error until the parser reaches it, since lookahead can be discarded.
    subscript(position: Int) -> JSToken {
        while position >= tokens.count {
            if index >= scalars.count || failure != nil, let last = tokens.last, case .eof = last.kind {
                return last
            }
            var start: Int?
            defer { tokenRanges.append((start ?? index)..<index) }
            do {
                guard tokens.count < maximumTokens else {
                    throw JSError.budgetExceeded("token count is larger than maximumTokens")
                }
                try skipTrivia()
                start = index
                var token = try nextToken()
                token.newlineBefore = sawNewline
                sawNewline = false
                tokens.append(token)
            } catch {
                failure = error
                tokens.append(JSToken(kind: .eof))
            }
        }
        return tokens[position]
    }

    func checkFailure(at position: Int) throws {
        if let failure, position >= tokens.count - 1 { throw failure }
    }

    /// Exclude trivia outside the production, including comments before the next token.
    func source(in range: Range<Int>) -> ArraySlice<Unicode.Scalar> {
        scalars[tokenRanges[range.lowerBound].lowerBound..<tokenRanges[range.upperBound - 1].upperBound]
    }

    /// A different lexical goal invalidates any lookahead beyond that token.
    private func rewind(to position: Int) {
        index = tokenRanges[position].lowerBound
        tokens.removeSubrange((position + 1)...)
        tokenRanges.removeSubrange((position + 1)...)
        failure = nil
        sawNewline = false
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
            } else if (scalar == "/" && peek(1) == "/")
                || (index == 0 && scalar == "#" && peek(1) == "!")
                || (!isModule && scalar == "<" && matches("<!--"))
                || (!isModule && scalar == "-" && (tokens.isEmpty || sawNewline) && matches("-->"))
            {
                // Annex B HTML close comments require the start of a line, including
                // a line break inside preceding block-comment trivia.
                while index < scalars.count, !JSLexer.isLineTerminator(scalars[index]) { index += 1 }
            } else if scalar == "/", peek(1) == "*" {
                index += 2
                var closed = false
                while index < scalars.count {
                    if scalars[index] == "*", peek(1) == "/" {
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

    private func nextToken() throws -> JSToken {
        guard index < scalars.count else { return JSToken(kind: .eof) }
        let scalar = scalars[index]
        if scalar == "\"" || scalar == "'" { return try readString() }
        if scalar == "`" { return JSToken(kind: .template(try readTemplate())) }
        if JSLexer.isDecimalDigit(scalar)
            || (scalar == "." && peek(1).map(JSLexer.isDecimalDigit) == true)
        {
            return try readNumber()
        }
        if scalar == "\\" || JSLexer.isIdentifierStart(scalar) { return try readIdentifier() }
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
        if scalar.isASCII {
            for candidate in JSLexer.punctuators[Int(scalar.value)] {
                guard candidate.scalars.count == 1 || matches(candidate.scalars) else { continue }
                if candidate.text == "?.", peek(2).map(JSLexer.isDecimalDigit) == true { continue }
                index += candidate.scalars.count
                return JSToken(kind: .punctuator(candidate.text))
            }
        }
        throw JSSyntaxFailure("unexpected character '\(scalar)'", at: index)
    }

    /// InputElementRegExp starts at the slash, including the slash in a /= token.
    func regularExpression(at position: Int) throws -> (pattern: String, flags: String) {
        rewind(to: position)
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
        tokenRanges[position] = tokenRanges[position].lowerBound..<index
        return (String(pattern), String(flags))
    }

    /// Most unescaped spans are ASCII. Write those bytes directly into the
    /// result instead of appending one scalar at a time to a growing string.
    private func text(in range: Range<Int>) -> String {
        let span = scalars[range]
        guard span.allSatisfy(\.isASCII) else {
            var result = String.UnicodeScalarView()
            for scalar in span { result.append(scalar) }
            return String(result)
        }
        return String(unsafeUninitializedCapacity: span.count) { bytes in
            for offset in 0..<span.count {
                bytes[offset] = UInt8(span[span.startIndex + offset].value)
            }
            return span.count
        }
    }

    private func readIdentifier() throws -> JSToken {
        // The caller has already checked the first scalar. Most names need
        // neither escape decoding nor a sequence of String appends.
        let start = index
        if scalars[index] != "\\" {
            index += 1
            while index < scalars.count, Self.isIdentifierPart(scalars[index]) { index += 1 }
            if peek(0) != "\\" {
                if index == start + 1 { return JSToken(kind: .identifier(String(scalars[start]))) }
                let text = text(in: start..<index)
                return JSToken(kind: Self.keywords.contains(text) ? .keyword(text) : .identifier(text))
            }
        }
        return try readEscapedIdentifier(from: start)
    }

    private func readEscapedIdentifier(from start: Int) throws -> JSToken {
        var name = text(in: start..<index).unicodeScalars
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
            } else if name.isEmpty ? JSLexer.isIdentifierStart(scalar) : JSLexer.isIdentifierPart(scalar) {
                name.append(scalar)
                index += 1
            } else {
                break
            }
        }
        return JSToken(kind: .identifier(String(name)), escaped: true)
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

    private enum EscapeKind { case standard, legacyOctal }

    private func readString() throws -> JSToken {
        let quote = scalars[index]
        index += 1
        var start = index
        var value = JSString.Builder()
        var legacyOctal = false
        var escaped = false
        while index < scalars.count {
            let scalar = scalars[index]
            index += 1
            if scalar == "\n" || scalar == "\r" { throw JSSyntaxFailure("unterminated string literal") }
            guard scalar == quote || scalar == "\\" else { continue }
            let span = start..<(index - 1)
            if scalar == quote, !escaped {
                return JSToken(kind: .string(JSString(text(in: span))))
            }
            for part in scalars[span] { value.append(part) }
            if scalar == quote {
                return JSToken(kind: .string(value.string), legacyOctal: legacyOctal, escaped: true)
            }
            escaped = true
            if try appendEscape(to: &value, inTemplate: false) == .legacyOctal { legacyOctal = true }
            start = index
        }
        throw JSSyntaxFailure("unterminated string literal")
    }

    /// Decodes the escape sequence after a backslash.
    private func appendEscape(to value: inout JSString.Builder, inTemplate: Bool) throws -> EscapeKind {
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
        case "u": value.appendCodePoint(try readUnicodeEscapeValue())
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

    /// InputElementTemplateTail begins at the closing brace of the substitution.
    func templateContinuation(at position: Int) throws -> JSTemplateSegment {
        rewind(to: position)
        let segment = try readTemplate()
        tokenRanges[position] = tokenRanges[position].lowerBound..<index
        return segment
    }

    /// Consumes a backtick or a substitution's closing brace and stops at the next
    /// interpolation or closing backtick. The parser owns the intervening expression.
    private func readTemplate() throws -> JSTemplateSegment {
        index += 1
        let start = index
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "\\" {
                index += 2
            } else if scalar == "`" || (scalar == "$" && peek(1) == "{") {
                let raw = text(in: start..<index)
                let tail = scalar == "`"
                index += tail ? 1 : 2
                return JSTemplateSegment(raw: raw, isTail: tail)
            } else {
                index += 1
            }
        }
        throw JSSyntaxFailure("unterminated template literal", atEndOfInput: true)
    }

    /// A tagged template tolerates invalid escapes: the cooked string of such a segment is nil.
    static func templateSegment(_ raw: String, tagged: Bool) throws -> (cooked: JSString?, raw: String) {
        // Both raw and cooked template values normalize line endings. Do this
        // before decoding escapes so an escaped CRLF is one line continuation.
        let literal =
            raw.utf8.contains(0x0D)
            ? raw.replacingOccurrences(of: "\r\n", with: "\n", options: .literal)
                .replacingOccurrences(of: "\r", with: "\n", options: .literal)
            : raw
        guard literal.utf8.contains(0x5C) else { return (JSString(literal), literal) }
        let lexer = JSLexer(source: literal, maximumTokens: 0)
        var cooked = JSString.Builder()
        while lexer.index < lexer.scalars.count {
            let start = lexer.index
            while lexer.index < lexer.scalars.count, lexer.scalars[lexer.index] != "\\" {
                lexer.index += 1
            }
            if lexer.index > start {
                cooked.append(contentsOf: JSString(lexer.text(in: start..<lexer.index)))
            }
            guard lexer.index < lexer.scalars.count else { break }
            lexer.index += 1
            do {
                _ = try lexer.appendEscape(to: &cooked, inTemplate: true)
            } catch {
                guard tagged else { throw error }
                return (nil, literal)
            }
        }
        return (cooked.string, literal)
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
                kind = try readDecimal(legacyInteger: true)
            } else {
                kind = .number(JSLexer.value(ofDigits: digits, radix: 8))
            }
        } else {
            kind = try readDecimal()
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

    private func readDecimal(legacyInteger: Bool = false) throws -> JSToken.Kind {
        // Accumulate ordinary integer literals exactly. Leave decimal points,
        // exponents, separators, BigInts and rounding to the full scanner.
        if !legacyInteger, Self.isDecimalDigit(scalars[index]) {
            let start = index
            var integer: UInt64 = 0
            while index < scalars.count, Self.isDecimalDigit(scalars[index]), integer < (1 << 53) {
                integer = integer * 10 + UInt64(scalars[index].value - 48)
                index += 1
            }
            if integer < (1 << 53) {
                switch peek(0) {
                case ".", "e", "E", "_", "n": break
                default: return .number(Double(integer))
                }
            }
            index = start
        }
        var text = String.UnicodeScalarView()
        let integer = try readDigits(radix: 10, allowSeparators: !legacyInteger)
        if !legacyInteger, !integer.isEmpty, peek(0) == "n" {
            return try readBigInt(integer, radix: 10)
        }
        text.append(contentsOf: integer.isEmpty ? ["0"] : integer)
        if index < scalars.count, scalars[index] == "." {
            index += 1
            if index < scalars.count, scalars[index] == "_" {
                throw JSSyntaxFailure("misplaced numeric separator")
            }
            let fraction = try readDigits(radix: 10)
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
            let exponent = try readDigits(radix: 10)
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
