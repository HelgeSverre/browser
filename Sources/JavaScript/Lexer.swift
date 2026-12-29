import Foundation

/// A syntax error found while lexing or parsing source text.
///
/// `unsupported` marks syntax that ECMAScript defines and this engine does not implement yet. Conformance
/// tooling uses it to keep a rejected-but-valid program apart from a program the specification rejects.
struct JSSyntaxFailure: Error, Equatable {
    let reason: String
    /// The place that the message names, in scalars from the start of the source or of a nested literal.
    let scalarOffset: Int?
    let unsupported: Bool
    var atEndOfInput: Bool
    /// The offset of the failure in the source. The parser fills in the token that it was at.
    var sourceOffset: Int?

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

/// Reads the tokens of a source from any offset on.
final class JSLexer {
    let source: JSSourceText
    let names: JSNameTable
    private let isModule: Bool
    private let bytes: UnsafePointer<UInt8>
    private let classes = JSByteClass.table
    private let trivia = JSByteClass.triviaTable
    private let end: Int
    private var index = 0
    private var sawNewline = false
    /// Whether nothing but trivia came before the next token.
    private var isAtStart = true
    /// The values of the BigInts and of the strings with escapes that `next` returned.
    private var values: [JSValue] = []
    /// What stopped the lexer. It counts once the parser reaches the token, since lookahead can be
    /// discarded.
    private(set) var failure: (any Error)?

    init(_ source: JSSourceText, names: JSNameTable = JSNameTable(), isModule: Bool = false) {
        self.source = source
        self.names = names
        self.isModule = isModule
        bytes = source.bytes
        end = source.count
    }

    /// The next token. Lookahead uses InputElementDiv. Only the grammar can select the other lexical goals.
    func next() -> JSToken {
        guard failure == nil else { return failedToken(at: index) }
        var start = index
        do {
            try skipTrivia()
            start = index
            var token = try readToken()
            token.range = start..<index
            if sawNewline {
                token.flags.insert(.newlineBefore)
                sawNewline = false
            }
            isAtStart = false
            return token
        } catch {
            return fail(error, at: start)
        }
    }

    /// Ends the source at a token that cannot be read.
    func fail(_ error: any Error, at offset: Int) -> JSToken {
        var error = error
        if var failure = error as? JSSyntaxFailure, failure.sourceOffset == nil {
            failure.sourceOffset = failure.atEndOfInput ? end : offset
            error = failure
        }
        failure = error
        return failedToken(at: offset)
    }

    private func failedToken(at offset: Int) -> JSToken {
        JSToken(kind: .eof, flags: .failed, range: offset..<offset)
    }

    /// Goes on behind `offset`. A different lexical goal invalidates any lookahead beyond it.
    func seek(to offset: Int) {
        index = offset
        failure = nil
        sawNewline = false
        isAtStart = false
    }

    /// The value of a string token.
    func string(_ token: JSToken) -> JSString {
        if token.escaped, case .string(let value) = values[token.valueIndex] { return value }
        return JSString(source.text(in: (token.range.lowerBound + 1)..<(token.range.upperBound - 1)))
    }

    /// The value of a BigInt token.
    func value(_ token: JSToken) -> JSValue { values[token.valueIndex] }

    /// A failure whose message names an offset of the source.
    private func failure(_ reason: String, at offset: Int) -> JSSyntaxFailure {
        var failure = JSSyntaxFailure(reason, at: source.scalarOffset(of: offset))
        failure.sourceOffset = offset
        return failure
    }

    // MARK: Character classes

    static func isLineTerminator(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "\n" || scalar == "\r" || scalar == "\u{2028}" || scalar == "\u{2029}"
    }

    static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "\t", "\u{0B}", "\u{0C}", " ", "\u{A0}", "\u{FEFF}": return true
        default: return scalar.value > 0x7F && isSpaceSeparator(scalar)
        }
    }

    /// On its own, because asking for the category costs even the callers that never get here.
    @inline(never)
    private static func isSpaceSeparator(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .spaceSeparator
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
            return isIdentifierStart(scalar) || (scalar >= "0" && scalar <= "9")
        }
        return scalar == "\u{200C}" || scalar == "\u{200D}"
            || UnicodeIdentifierProperties.isIdentifierContinue(scalar.value)
    }

    @inline(__always)
    private func byteClass(at offset: Int) -> JSByteClass { classes[Int(bytes[offset])] }

    private func isDigit(at offset: Int) -> Bool { bytes[offset] &- 0x30 < 10 }

    private func digitValue(at offset: Int) -> UInt32? { Self.digitValue(UInt32(bytes[offset])) }

    private static func digitValue(_ character: UInt32) -> UInt32? {
        switch character {
        case 0x30...0x39: return character - 48
        case 0x61...0x7A: return character - 87
        case 0x41...0x5A: return character - 55
        default: return nil
        }
    }

    /// The end of the line terminator at `offset`, if there is one.
    private func lineTerminator(at offset: Int) -> Int? {
        switch bytes[offset] {
        case 0x0A, 0x0D: offset + 1
        case 0xE2 where bytes[offset + 1] == 0x80 && bytes[offset + 2] & 0xFE == 0xA8: offset + 3
        default: nil
        }
    }

    /// The end of the scalar at `offset` if an identifier can have it at that place.
    private func identifierScalar(at offset: Int, isFirst: Bool) -> Int? {
        let (scalar, next) = source.scalar(at: offset)
        guard offset < end, isFirst ? Self.isIdentifierStart(scalar) : Self.isIdentifierPart(scalar)
        else { return nil }
        return next
    }

    // MARK: Trivia

    private func skipTrivia() throws {
        let bytes = self.bytes
        let trivia = self.trivia
        let end = self.end
        var cursor = index
        while cursor < end {
            let byte = bytes[cursor]
            if byte == 0x20 || byte == 0x09 {
                cursor += 1
                continue
            }
            if !trivia[Int(byte)] {
                index = cursor
                return
            }
            switch byte {
            case 0x0A, 0x0D:
                sawNewline = true
                cursor += 1
            case 0x0B, 0x0C:
                cursor += 1
            case UInt8(ascii: "/"):
                let next = bytes[cursor + 1]
                if next == UInt8(ascii: "/") {
                    index = cursor
                    skipLine()
                    cursor = index
                } else if next == UInt8(ascii: "*") {
                    index = cursor
                    try skipComment()
                    cursor = index
                } else {
                    index = cursor
                    return
                }
            case UInt8(ascii: "#"):
                guard cursor == 0, bytes[1] == UInt8(ascii: "!") else {
                    index = cursor
                    return
                }
                index = cursor
                skipLine()
                cursor = index
            case UInt8(ascii: "<"):
                guard !isModule,
                    bytes[cursor + 1] == UInt8(ascii: "!"),
                    bytes[cursor + 2] == UInt8(ascii: "-"),
                    bytes[cursor + 3] == UInt8(ascii: "-")
                else {
                    index = cursor
                    return
                }
                index = cursor
                skipLine()
                cursor = index
            case UInt8(ascii: "-"):
                // Annex B HTML close comments require the start of a line, including
                // a line break inside preceding block-comment trivia.
                guard !isModule, isAtStart || sawNewline,
                    bytes[cursor + 1] == UInt8(ascii: "-"),
                    bytes[cursor + 2] == UInt8(ascii: ">")
                else {
                    index = cursor
                    return
                }
                index = cursor
                skipLine()
                cursor = index
            case 0x80...:
                let (scalar, next) = source.scalar(at: cursor)
                if Self.isLineTerminator(scalar) {
                    sawNewline = true
                } else if !Self.isWhitespace(scalar) {
                    index = cursor
                    return
                }
                cursor = next
            default:
                index = cursor
                return
            }
        }
        index = cursor
    }

    private func skipLine() {
        let bytes = self.bytes
        let end = self.end
        var cursor = index
        while cursor < end {
            let byte = bytes[cursor]
            if byte == 0x0A || byte == 0x0D { break }
            if byte == 0xE2, bytes[cursor + 1] == 0x80, bytes[cursor + 2] & 0xFE == 0xA8 { break }
            cursor += 1
        }
        index = cursor
    }

    private func skipComment() throws {
        let bytes = self.bytes
        let end = self.end
        var cursor = index + 2
        while cursor < end {
            let byte = bytes[cursor]
            if byte == UInt8(ascii: "*"), bytes[cursor + 1] == UInt8(ascii: "/") {
                index = cursor + 2
                return
            }
            if byte == 0x0A || byte == 0x0D {
                sawNewline = true
                cursor += 1
            } else if byte == 0xE2, bytes[cursor + 1] == 0x80, bytes[cursor + 2] & 0xFE == 0xA8 {
                sawNewline = true
                cursor += 3
            } else {
                cursor += 1
            }
        }
        index = cursor
        throw JSSyntaxFailure("unterminated comment", atEndOfInput: true)
    }

    private func matches(_ text: StaticString, at offset: Int) -> Bool {
        for position in 0..<text.utf8CodeUnitCount
        where bytes[offset + position] != text.utf8Start[position] {
            return false
        }
        return true
    }

    // MARK: Tokens

    private func readToken() throws -> JSToken {
        switch byteClass(at: index) {
        case .letter: return try readIdentifier()
        case .digit: return try readNumber()
        case .quote: return try readString()
        case .punctuator:
            if let kind = readPunctuator() { return JSToken(kind: kind) }
        case .other:
            switch bytes[index] {
            case 0 where index >= end: return JSToken(kind: .eof)
            case UInt8(ascii: "`"): return try readTemplate()
            case UInt8(ascii: "."):
                if isDigit(at: index + 1) { return try readNumber() }
                let isEllipsis = matches("..", at: index + 1)
                index += isEllipsis ? 3 : 1
                return JSToken(kind: isEllipsis ? .ellipsis : .dot)
            case UInt8(ascii: "\\"): return try readIdentifier()
            case UInt8(ascii: "#"):
                index += 1
                guard bytes[index] == UInt8(ascii: "\\") || identifierScalar(at: index, isFirst: true) != nil
                else { throw failure("unexpected character '#'", at: index - 1) }
                var token = try readIdentifier()
                token.kind = .privateName
                return token
            case 0x80...:
                if identifierScalar(at: index, isFirst: true) != nil { return try readIdentifier() }
            default: break
            }
        }
        throw failure("unexpected character '\(source.scalar(at: index).scalar)'", at: index)
    }

    /// Takes the longest punctuator that starts at the current offset.
    private func readPunctuator() -> JSTokenKind? {
        let first = bytes[index]
        let second = bytes[index + 1]
        func take(_ kind: JSTokenKind, _ length: Int = 1) -> JSTokenKind {
            index += length
            return kind
        }
        let isAssignment = second == UInt8(ascii: "=")
        switch first {
        case UInt8(ascii: "("): return take(.leftParenthesis)
        case UInt8(ascii: ")"): return take(.rightParenthesis)
        case UInt8(ascii: "{"): return take(.leftBrace)
        case UInt8(ascii: "}"): return take(.rightBrace)
        case UInt8(ascii: "["): return take(.leftBracket)
        case UInt8(ascii: "]"): return take(.rightBracket)
        case UInt8(ascii: ";"): return take(.semicolon)
        case UInt8(ascii: ","): return take(.comma)
        case UInt8(ascii: ":"): return take(.colon)
        case UInt8(ascii: "~"): return take(.tilde)
        case UInt8(ascii: "="):
            if isAssignment {
                return bytes[index + 2] == UInt8(ascii: "=") ? take(.strictEqual, 3) : take(.equal, 2)
            }
            return second == UInt8(ascii: ">") ? take(.arrow, 2) : take(.assign)
        case UInt8(ascii: "!"):
            guard isAssignment else { return take(.not) }
            return bytes[index + 2] == UInt8(ascii: "=") ? take(.strictNotEqual, 3) : take(.notEqual, 2)
        case UInt8(ascii: "?"):
            if second == UInt8(ascii: "?") {
                return bytes[index + 2] == UInt8(ascii: "=") ? take(.nullishAssign, 3) : take(.nullish, 2)
            }
            return second == UInt8(ascii: ".") && !isDigit(at: index + 2)
                ? take(.optionalChain, 2) : take(.question)
        case UInt8(ascii: "+"):
            if second == first { return take(.increment, 2) }
            return isAssignment ? take(.plusAssign, 2) : take(.plus)
        case UInt8(ascii: "-"):
            if second == first { return take(.decrement, 2) }
            return isAssignment ? take(.minusAssign, 2) : take(.minus)
        case UInt8(ascii: "*"):
            if second == first {
                return bytes[index + 2] == UInt8(ascii: "=") ? take(.starStarAssign, 3) : take(.starStar, 2)
            }
            return isAssignment ? take(.starAssign, 2) : take(.star)
        case UInt8(ascii: "/"): return isAssignment ? take(.slashAssign, 2) : take(.slash)
        case UInt8(ascii: "%"): return isAssignment ? take(.percentAssign, 2) : take(.percent)
        case UInt8(ascii: "^"): return isAssignment ? take(.caretAssign, 2) : take(.caret)
        case UInt8(ascii: "&"):
            if second == first {
                return bytes[index + 2] == UInt8(ascii: "=") ? take(.andAssign, 3) : take(.and, 2)
            }
            return isAssignment ? take(.ampersandAssign, 2) : take(.ampersand)
        case UInt8(ascii: "|"):
            if second == first {
                return bytes[index + 2] == UInt8(ascii: "=") ? take(.orAssign, 3) : take(.or, 2)
            }
            return isAssignment ? take(.barAssign, 2) : take(.bar)
        case UInt8(ascii: "<"):
            if second == first {
                return bytes[index + 2] == UInt8(ascii: "=") ? take(.leftShiftAssign, 3) : take(.leftShift, 2)
            }
            return isAssignment ? take(.lessEqual, 2) : take(.less)
        case UInt8(ascii: ">"):
            guard second == first else { return isAssignment ? take(.greaterEqual, 2) : take(.greater) }
            if bytes[index + 2] == first {
                return bytes[index + 3] == UInt8(ascii: "=")
                    ? take(.unsignedRightShiftAssign, 4) : take(.unsignedRightShift, 3)
            }
            return bytes[index + 2] == UInt8(ascii: "=") ? take(.rightShiftAssign, 3) : take(.rightShift, 2)
        default: return nil
        }
    }

    /// InputElementRegExp starts at the slash, including the slash in a /= token. The lexer goes on
    /// behind the flags.
    func regularExpression(at token: JSToken) throws -> (pattern: String, flags: String) {
        seek(to: token.range.lowerBound + 1)
        let start = index
        var inClass = false
        while true {
            guard index < end, lineTerminator(at: index) == nil else {
                throw JSSyntaxFailure("unterminated regular expression literal")
            }
            let byte = bytes[index]
            index += 1
            if byte == UInt8(ascii: "\\") {
                guard index < end, lineTerminator(at: index) == nil else {
                    throw JSSyntaxFailure("unterminated regular expression literal")
                }
                index += 1
            } else if byte == UInt8(ascii: "[") {
                inClass = true
            } else if byte == UInt8(ascii: "]") {
                inClass = false
            } else if byte == UInt8(ascii: "/"), !inClass {
                break
            }
        }
        let pattern = source.text(in: start..<(index - 1))
        let flags = index
        while let next = identifierScalar(at: index, isFirst: false) { index = next }
        if bytes[index] == UInt8(ascii: "\\") {
            throw JSSyntaxFailure("invalid regular expression flags")
        }
        return (pattern, source.text(in: flags..<index))
    }

    /// The offset behind the last token or literal that was read.
    var offset: Int { index }

    private func readIdentifier() throws -> JSToken {
        let bytes = self.bytes
        let classes = self.classes
        let start = index
        var cursor = start
        while classes[Int(bytes[cursor])].rawValue <= JSByteClass.digit.rawValue { cursor += 1 }
        var stop = bytes[cursor]
        if stop >= 0x80 {
            // Escapes and scalars outside of ASCII are rare.
            index = cursor
            while let next = identifierScalar(at: index, isFirst: index == start) { index = next }
            cursor = index
            stop = bytes[cursor]
        } else {
            index = cursor
        }
        guard stop != UInt8(ascii: "\\") else { return try readEscapedIdentifier(from: start) }
        let name = names.intern(bytes + start, count: cursor - start)
        return JSToken(kind: name.isKeyword ? .keyword(name) : .identifier, name: name)
    }

    private func readEscapedIdentifier(from start: Int) throws -> JSToken {
        var name = source.text(in: start..<index).unicodeScalars
        while true {
            if bytes[index] == UInt8(ascii: "\\") {
                guard bytes[index + 1] == UInt8(ascii: "u") else {
                    throw JSSyntaxFailure("invalid identifier escape")
                }
                index += 2
                let value = try readUnicodeEscapeValue()
                guard let decoded = Unicode.Scalar(value),
                    name.isEmpty ? JSLexer.isIdentifierStart(decoded) : JSLexer.isIdentifierPart(decoded)
                else { throw JSSyntaxFailure("invalid identifier escape") }
                name.append(decoded)
            } else if let next = identifierScalar(at: index, isFirst: name.isEmpty) {
                name.append(source.scalar(at: index).scalar)
                index = next
            } else {
                break
            }
        }
        return JSToken(kind: .identifier, flags: .escaped, name: names.intern(String(name)))
    }

    /// Reads the part of a `\u` escape after the `u` and returns its code point or UTF-16 code unit.
    private func readUnicodeEscapeValue() throws -> UInt32 {
        guard bytes[index] == UInt8(ascii: "{") else { return try readHexDigits(4) }
        index += 1
        var value: UInt32 = 0
        var digits = 0
        while let digit = digitValue(at: index), digit < 16 {
            value = value * 16 + digit
            guard value <= 0x10FFFF else { throw JSSyntaxFailure("invalid Unicode code point escape") }
            digits += 1
            index += 1
        }
        guard digits > 0, bytes[index] == UInt8(ascii: "}") else {
            throw JSSyntaxFailure("invalid Unicode code point escape")
        }
        index += 1
        return value
    }

    private func readHexDigits(_ count: Int) throws -> UInt32 {
        var value: UInt32 = 0
        for offset in 0..<count {
            guard let digit = digitValue(at: index + offset), digit < 16 else {
                throw failure("invalid escape", at: index)
            }
            value = value * 16 + digit
        }
        index += count
        return value
    }

    private enum EscapeKind { case standard, legacyOctal }

    private func readString() throws -> JSToken {
        let quote = bytes[index]
        index += 1
        var start = index
        var value = JSString.Builder()
        var flags: JSToken.Flags = []
        while true {
            let byte = bytes[index]
            if byte == quote {
                index += 1
                guard flags.contains(.escaped) else { return JSToken(kind: .string) }
                append(start..<(index - 1), to: &value)
                values.append(.string(value.string))
                return JSToken(kind: .string, flags: flags, valueIndex: values.count - 1)
            }
            if byte == UInt8(ascii: "\\") {
                append(start..<index, to: &value)
                index += 1
                flags.insert(.escaped)
                if try appendEscape(to: &value, inTemplate: false) == .legacyOctal {
                    flags.insert(.legacyOctal)
                }
                start = index
            } else if byte == 0x0A || byte == 0x0D || index >= end {
                throw JSSyntaxFailure("unterminated string literal")
            } else {
                index += 1
            }
        }
    }

    private func append(_ range: Range<Int>, to value: inout JSString.Builder) {
        guard !range.isEmpty else { return }
        value.append(contentsOf: JSString(source.text(in: range)))
    }

    /// Decodes the escape sequence after a backslash.
    private func appendEscape(to value: inout JSString.Builder, inTemplate: Bool) throws -> EscapeKind {
        guard index < end else { throw JSSyntaxFailure("unterminated escape sequence") }
        let (escaped, next) = source.scalar(at: index)
        index = next
        switch escaped {
        case "n": value.append("\n")
        case "r": value.append("\r")
        case "t": value.append("\t")
        case "b": value.append("\u{08}")
        case "f": value.append("\u{0C}")
        case "v": value.append("\u{0B}")
        case "\r":
            if bytes[index] == 0x0A { index += 1 }
        case "\n", "\u{2028}", "\u{2029}": break
        case "x": value.append(Unicode.Scalar(try readHexDigits(2)) ?? "\u{FFFD}")
        case "u": value.appendCodePoint(try readUnicodeEscapeValue())
        case "0"..."7":
            if escaped == "0", !isDigit(at: index) {
                value.append("\0")
                return .standard
            }
            guard !inTemplate else { throw JSSyntaxFailure("octal escape in a template literal") }
            var code = escaped.value - 48
            var length = 1
            let maximumLength = escaped <= "3" ? 3 : 2
            while length < maximumLength, let digit = digitValue(at: index), digit < 8 {
                code = code * 8 + digit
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
    func templateContinuation(at token: JSToken) throws -> JSToken {
        seek(to: token.range.lowerBound)
        var part = try readTemplate()
        part.range = token.range.lowerBound..<index
        return part
    }

    /// Consumes a backtick or a substitution's closing brace and stops at the next
    /// interpolation or closing backtick. The parser owns the intervening expression.
    private func readTemplate() throws -> JSToken {
        index += 1
        while index < end {
            switch bytes[index] {
            case UInt8(ascii: "\\"): index += 2
            case UInt8(ascii: "`"):
                index += 1
                return JSToken(kind: .template, flags: .endsTemplate)
            case UInt8(ascii: "$") where bytes[index + 1] == UInt8(ascii: "{"):
                index += 2
                return JSToken(kind: .template)
            default: index += 1
            }
        }
        index = end
        throw JSSyntaxFailure("unterminated template literal", atEndOfInput: true)
    }

    /// The value of a template token. A tagged template tolerates invalid escapes: the cooked string of
    /// such a segment is nil.
    func templateSegment(_ token: JSToken, tagged: Bool) throws -> (cooked: JSString?, raw: String) {
        let trailing = token.flags.contains(.endsTemplate) ? 1 : 2
        let raw = source.text(in: (token.range.lowerBound + 1)..<(token.range.upperBound - trailing))
        // Both raw and cooked template values normalize line endings. Do this
        // before decoding escapes so an escaped CRLF is one line continuation.
        let literal =
            raw.utf8.contains(0x0D)
            ? raw.replacingOccurrences(of: "\r\n", with: "\n", options: .literal)
                .replacingOccurrences(of: "\r", with: "\n", options: .literal)
            : raw
        guard literal.utf8.contains(0x5C) else { return (JSString(literal), literal) }
        let lexer = JSLexer(JSSourceText(literal))
        do { return (try lexer.cookedTemplate(), literal) } catch var failure as JSSyntaxFailure {
            guard tagged else {
                // The offset is one of the segment.
                failure.sourceOffset = nil
                throw failure
            }
            return (nil, literal)
        }
    }

    /// The value of a source that is the text of one template segment.
    private func cookedTemplate() throws -> JSString {
        var cooked = JSString.Builder()
        while true {
            let start = index
            while index < end, bytes[index] != UInt8(ascii: "\\") { index += 1 }
            append(start..<index, to: &cooked)
            guard index < end else { return cooked.string }
            index += 1
            _ = try appendEscape(to: &cooked, inTemplate: true)
        }
    }

    // MARK: Numbers

    private func readNumber() throws -> JSToken {
        var token = JSToken(kind: .number)
        let next = bytes[index + 1]
        if bytes[index] != UInt8(ascii: "0") {
            try readDecimal(into: &token)
        } else if let radix = Self.radix(next) {
            index += 2
            let digits = try readDigits(radix: radix)
            if bytes[index] == UInt8(ascii: "n") {
                try readBigInt(digits, radix: radix, into: &token)
            } else {
                token.number = JSLexer.value(ofDigits: digits, radix: radix)
            }
        } else if isDigit(at: index + 1) || next == UInt8(ascii: "_") {
            guard next != UInt8(ascii: "_") else {
                throw JSSyntaxFailure("numeric separator after a leading zero")
            }
            token.flags.insert(.legacyOctal)
            let start = index
            var isOctal = true
            while isDigit(at: index) {
                if bytes[index] >= UInt8(ascii: "8") { isOctal = false }
                index += 1
            }
            if isOctal {
                let digits = (start..<index).map { Unicode.Scalar(bytes[$0]) }
                token.number = JSLexer.value(ofDigits: digits, radix: 8)
            } else {
                index = start
                try readDecimal(legacyInteger: true, into: &token)
            }
        } else {
            try readDecimal(into: &token)
        }
        if isDigit(at: index) || bytes[index] == UInt8(ascii: "\\")
            || identifierScalar(at: index, isFirst: true) != nil
        {
            throw JSSyntaxFailure("identifier starts immediately after a numeric literal")
        }
        return token
    }

    private static func radix(_ prefix: UInt8) -> Int? {
        switch prefix {
        case UInt8(ascii: "x"), UInt8(ascii: "X"): 16
        case UInt8(ascii: "o"), UInt8(ascii: "O"): 8
        case UInt8(ascii: "b"), UInt8(ascii: "B"): 2
        default: nil
        }
    }

    private func readBigInt(_ digits: [Unicode.Scalar], radix: Int, into token: inout JSToken) throws {
        index += 1
        guard let value = JSBigInt.parse(digits: digits, radix: radix) else {
            throw JSSyntaxFailure("invalid BigInt literal")
        }
        token.kind = .bigInt
        token.valueIndex = values.count
        values.append(.bigInt(try value.materialized()))
    }

    private func readDigits(radix: Int, allowSeparators: Bool = true) throws -> [Unicode.Scalar] {
        var digits: [Unicode.Scalar] = []
        var previousWasSeparator = false
        while true {
            if bytes[index] == UInt8(ascii: "_"), allowSeparators {
                guard !digits.isEmpty, !previousWasSeparator else {
                    throw JSSyntaxFailure("misplaced numeric separator")
                }
                previousWasSeparator = true
            } else if let digit = digitValue(at: index), digit < radix {
                digits.append(Unicode.Scalar(bytes[index]))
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

    private static let powersOfTen: [Double] = [
        1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15, 1e16, 1e17,
        1e18, 1e19, 1e20, 1e21, 1e22,
    ]

    /// Reads a decimal literal whose digits and power of ten are both exact as doubles, so that one
    /// operation rounds it correctly. Leaves the others to the full scanner.
    private func readShortDecimal() -> Double? {
        let start = index
        var digits: UInt64 = 0
        var exponent = 0
        func readDigits() {
            while isDigit(at: index), digits < (1 << 53) {
                digits = digits * 10 + UInt64(bytes[index] - 48)
                index += 1
            }
        }
        readDigits()
        if bytes[index] == UInt8(ascii: "."), digits < (1 << 53) {
            index += 1
            let fraction = index
            readDigits()
            exponent = fraction - index
            // A lone point is no number.
            if index == fraction, fraction == start + 1 {
                index = start
                return nil
            }
        }
        if bytes[index] | 0x20 == UInt8(ascii: "e"), isDigit(at: index + 1), !isDigit(at: index + 3) {
            index += 1
            var power = 0
            while isDigit(at: index) {
                power = power * 10 + Int(bytes[index] - 48)
                index += 1
            }
            exponent += power
        }
        switch bytes[index] {
        case UInt8(ascii: "e"), UInt8(ascii: "E"), UInt8(ascii: "_"), UInt8(ascii: "n"): break
        case _ where digits < (1 << 53) && -22...22 ~= exponent:
            return exponent < 0
                ? Double(digits) / Self.powersOfTen[-exponent] : Double(digits) * Self.powersOfTen[exponent]
        default: break
        }
        index = start
        return nil
    }

    private func readDecimal(legacyInteger: Bool = false, into token: inout JSToken) throws {
        if !legacyInteger, let value = readShortDecimal() {
            token.number = value
            return
        }
        var text = String.UnicodeScalarView()
        let integer = try readDigits(radix: 10, allowSeparators: !legacyInteger)
        if !legacyInteger, !integer.isEmpty, bytes[index] == UInt8(ascii: "n") {
            return try readBigInt(integer, radix: 10, into: &token)
        }
        text.append(contentsOf: integer.isEmpty ? ["0"] : integer)
        if bytes[index] == UInt8(ascii: ".") {
            index += 1
            if bytes[index] == UInt8(ascii: "_") { throw JSSyntaxFailure("misplaced numeric separator") }
            let fraction = try readDigits(radix: 10)
            guard !integer.isEmpty || !fraction.isEmpty else {
                throw JSSyntaxFailure("invalid numeric literal")
            }
            text.append(".")
            text.append(contentsOf: fraction.isEmpty ? ["0"] : fraction)
        }
        if bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") {
            index += 1
            text.append("e")
            if bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") {
                text.append(Unicode.Scalar(bytes[index]))
                index += 1
            }
            let exponent = try readDigits(radix: 10)
            guard !exponent.isEmpty else { throw JSSyntaxFailure("missing exponent in a numeric literal") }
            text.append(contentsOf: exponent)
        }
        guard let value = Double(String(text)) else { throw JSSyntaxFailure("invalid numeric literal") }
        token.number = value
    }

    static func value(ofDigits digits: [Unicode.Scalar], radix: Int) -> Double {
        var value = 0.0
        for digit in digits { value = value * Double(radix) + Double(digitValue(digit.value) ?? 0) }
        return value
    }
}

/// What a token that starts with a byte can be.
private enum JSByteClass: UInt8 {
    /// A letter, `$` or `_`.
    case letter
    case digit
    case quote
    /// Any punctuator except for `.`, which can also start a number.
    case punctuator
    case other

    var isIdentifierPart: Bool { rawValue <= JSByteClass.digit.rawValue }

    /// The classes of all bytes, which every lexer uses.
    nonisolated(unsafe) static let table: UnsafePointer<JSByteClass> = {
        let table = UnsafeMutablePointer<JSByteClass>.allocate(capacity: 256)
        for value in UInt8.min...UInt8.max {
            let scalar = Unicode.Scalar(value)
            let kind: JSByteClass =
                switch scalar {
                case "0"..."9": .digit
                case "\"", "'": .quote
                case _ where value < 0x80 && JSLexer.isIdentifierStart(scalar): .letter
                case _ where "{}()[];,:?~=!+-*/%&|^<>".unicodeScalars.contains(scalar): .punctuator
                default: .other
                }
            table[Int(value)] = kind
        }
        return UnsafePointer(table)
    }()

    /// Bytes that can start whitespace, a line terminator, or a comment.
    nonisolated(unsafe) static let triviaTable: UnsafePointer<Bool> = {
        let table = UnsafeMutablePointer<Bool>.allocate(capacity: 256)
        table.initialize(repeating: false, count: 256)
        for value in [0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0x2F, 0x23, 0x3C, 0x2D] {
            table[value] = true
        }
        for value in 0x80...0xFF { table[value] = true }
        return UnsafePointer(table)
    }()
}
