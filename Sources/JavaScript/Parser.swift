import Foundation

enum JSToken: Equatable {
    case eof
    case identifier(String)
    case number(Double)
    case string(String)
    case template(String)
    case keyword(String)
    case punctuation(String)
    case operatorToken(String)
}

final class JSLexer {
    private let characters: [Character]
    private let maximumTokens: Int
    private var index = 0

    init(source: String, maximumTokens: Int) {
        self.characters = Array(source)
        self.maximumTokens = maximumTokens
    }

    func lex() throws -> [JSToken] {
        var result: [JSToken] = []
        while true {
            skipTrivia()
            let token = try nextToken()
            result.append(token)
            guard result.count <= maximumTokens else {
                throw JSError.budgetExceeded("token count is larger than maximumTokens")
            }
            if token == .eof { return result }
        }
    }

    private func skipTrivia() {
        while index < characters.count {
            if characters[index].isWhitespace {
                index += 1
                continue
            }
            if matches("//") {
                while index < characters.count && characters[index] != "\n" { index += 1 }
                continue
            }
            if matches("/*") {
                index += 2
                while index + 1 < characters.count && !matches("*/") { index += 1 }
                if index + 1 < characters.count { index += 2 }
                continue
            }
            break
        }
    }

    private func nextToken() throws -> JSToken {
        guard index < characters.count else { return .eof }
        let character = characters[index]
        if character == "\"" || character == "'" { return try readString() }
        if character == "`" { return try readTemplate() }
        if character.isNumber || (character == "." && peek().map(\.isNumber) == true) {
            return try readNumber()
        }
        if character == "_" || character == "$" || character.isLetter { return readIdentifier() }
        for candidate in [
            "===", "!==", ">>>", "<<", ">>", "=>", "??", "?.", "<=", ">=", "==", "!=", "&&", "||", "++", "--",
            "+=", "-=", "*=",
            "/=", "%=", "&=", "|=", "^=",
        ] where matches(candidate) {
            index += candidate.count
            return .operatorToken(candidate)
        }
        index += 1
        switch character {
        case "{", "}", "(", ")", "[", "]", ";", ",", ".", ":", "?":
            return .punctuation(String(character))
        case "+", "-", "*", "/", "%", "!", "=", "<", ">", "&", "|", "^", "~":
            return .operatorToken(String(character))
        default: throw JSError.syntax("unexpected character '\(character)' at source offset \(index - 1)")
        }
    }

    private func readString() throws -> JSToken {
        let quote = characters[index]
        index += 1
        var value = ""
        while index < characters.count && characters[index] != quote {
            let character = characters[index]
            index += 1
            if character == "\\" {
                guard index < characters.count else { throw JSError.syntax("unterminated escape sequence") }
                let escaped = characters[index]
                index += 1
                switch escaped {
                case "n": value.append("\n")
                case "r": value.append("\r")
                case "t": value.append("\t")
                case "b": value.append("\u{08}")
                case "f": value.append("\u{0C}")
                case "v": value.append("\u{0B}")
                case "0": value.append("\0")
                // Swift represents CRLF as one extended grapheme cluster. JavaScript
                // treats both code units as one LineTerminatorSequence here.
                case "\n", "\r\n", "\u{2028}", "\u{2029}": break
                case "\r":
                    if index < characters.count, characters[index] == "\n" { index += 1 }
                case "x": value.append(try readEscapedScalar(digits: 2))
                case "u":
                    if index < characters.count, characters[index] == "{" {
                        index += 1
                        let start = index
                        while index < characters.count, characters[index].isHexDigit { index += 1 }
                        guard start < index, index < characters.count, characters[index] == "}",
                            let scalar = UInt32(String(characters[start..<index]), radix: 16),
                            let unicode = UnicodeScalar(scalar)
                        else { throw JSError.syntax("invalid Unicode code point escape") }
                        index += 1
                        value.append(Character(String(unicode)))
                    } else {
                        value += try readUnicodeEscape()
                    }
                case "\\", "\"", "'": value.append(escaped)
                default: value.append(escaped)
                }
            } else {
                value.append(character)
            }
        }
        guard index < characters.count else { throw JSError.syntax("unterminated string literal") }
        index += 1
        return .string(value)
    }

    private func readTemplate() throws -> JSToken {
        index += 1
        let start = index
        var interpolationDepth = 0
        while index < characters.count {
            let character = characters[index]
            if character == "\\" {
                index += 1
                guard index < characters.count else { throw JSError.syntax("unterminated template escape") }
                index += 1
                continue
            }
            if character == "$", index + 1 < characters.count, characters[index + 1] == "{" {
                interpolationDepth += 1
                index += 2
                continue
            }
            if character == "}" && interpolationDepth > 0 {
                interpolationDepth -= 1
                index += 1
                continue
            }
            if character == "`" && interpolationDepth == 0 {
                let raw = String(characters[start..<index])
                index += 1
                return .template(raw)
            }
            index += 1
        }
        throw JSError.syntax("unterminated template literal")
    }

    func lexTemplateSegment() throws -> String {
        var value = ""
        while index < characters.count {
            let character = characters[index]
            index += 1
            guard character == "\\" else {
                value.append(character)
                continue
            }
            guard index < characters.count else { throw JSError.syntax("unterminated template escape") }
            let escaped = characters[index]
            index += 1
            switch escaped {
            case "n": value.append("\n")
            case "r": value.append("\r")
            case "t": value.append("\t")
            case "b": value.append("\u{08}")
            case "f": value.append("\u{0C}")
            case "v": value.append("\u{0B}")
            case "0": value.append("\0")
            case "\n", "\r\n", "\u{2028}", "\u{2029}": break
            case "\r":
                if index < characters.count, characters[index] == "\n" { index += 1 }
            case "x": value.append(try readEscapedScalar(digits: 2))
            case "u":
                if index < characters.count, characters[index] == "{" {
                    index += 1
                    let start = index
                    while index < characters.count, characters[index].isHexDigit { index += 1 }
                    guard start < index, index < characters.count, characters[index] == "}",
                        let scalar = UInt32(String(characters[start..<index]), radix: 16),
                        let unicode = UnicodeScalar(scalar)
                    else { throw JSError.syntax("invalid Unicode code point escape") }
                    index += 1
                    value.append(Character(String(unicode)))
                } else {
                    value += try readUnicodeEscape()
                }
            default: value.append(escaped)
            }
        }
        return value
    }

    private func readEscapedScalar(digits: Int) throws -> Character {
        let start = index
        let end = index + digits
        guard end <= characters.count,
            characters[start..<end].allSatisfy(\.isHexDigit),
            let scalar = UInt32(String(characters[start..<end]), radix: 16),
            let unicode = UnicodeScalar(scalar)
        else { throw JSError.syntax("invalid Unicode escape at source offset \(start)") }
        index = end
        return Character(String(unicode))
    }

    private func readUnicodeEscape() throws -> String {
        let start = index
        let end = index + 4
        guard end <= characters.count,
            characters[start..<end].allSatisfy(\.isHexDigit),
            let first = UInt16(String(characters[start..<end]), radix: 16)
        else { throw JSError.syntax("invalid Unicode escape at source offset \(start)") }
        index = end
        guard (0xD800...0xDBFF).contains(first),
            index + 6 <= characters.count,
            characters[index] == "\\", characters[index + 1] == "u",
            let second = UInt16(String(characters[(index + 2)..<(index + 6)]), radix: 16),
            (0xDC00...0xDFFF).contains(second)
        else { return String(decoding: [first], as: UTF16.self) }
        index += 6
        return String(decoding: [first, second], as: UTF16.self)
    }

    private func readNumber() throws -> JSToken {
        let start = index
        if matches("0x") || matches("0X") {
            index += 2
            let digits = index
            while index < characters.count && characters[index].isHexDigit { index += 1 }
            guard digits < index, let value = UInt64(String(characters[digits..<index]), radix: 16) else {
                throw JSError.syntax("invalid hexadecimal number")
            }
            return .number(Double(value))
        }
        if matches("0b") || matches("0B") { return try readRadixNumber(radix: 2, prefixLength: 2) }
        if matches("0o") || matches("0O") { return try readRadixNumber(radix: 8, prefixLength: 2) }
        while index < characters.count && characters[index].isNumber { index += 1 }
        if index < characters.count && characters[index] == "." {
            index += 1
            while index < characters.count && characters[index].isNumber { index += 1 }
        }
        if index < characters.count && (characters[index] == "e" || characters[index] == "E") {
            index += 1
            if index < characters.count && (characters[index] == "+" || characters[index] == "-") {
                index += 1
            }
            while index < characters.count && characters[index].isNumber { index += 1 }
        }
        guard let value = Double(String(characters[start..<index])) else {
            throw JSError.syntax("invalid numeric literal")
        }
        return .number(value)
    }

    private func readRadixNumber(radix: Int, prefixLength: Int) throws -> JSToken {
        index += prefixLength
        let start = index
        while index < characters.count,
            Int(String(characters[index]), radix: radix) != nil
        { index += 1 }
        guard start < index, let value = UInt64(String(characters[start..<index]), radix: radix) else {
            throw JSError.syntax("invalid numeric literal")
        }
        return .number(Double(value))
    }

    private func readIdentifier() -> JSToken {
        let start = index
        index += 1
        while index < characters.count
            && (characters[index] == "_" || characters[index] == "$" || characters[index].isLetter
                || characters[index].isNumber)
        { index += 1 }
        let value = String(characters[start..<index])
        let keywords: Set<String> = [
            "var", "let", "const", "function", "return", "if", "else", "while", "for", "break",
            "continue", "true", "false", "null", "undefined", "new", "throw", "typeof", "void",
        ]
        return keywords.contains(value) ? .keyword(value) : .identifier(value)
    }

    private func peek() -> Character? {
        let next = index + 1
        return next < characters.count ? characters[next] : nil
    }

    private func matches(_ text: String) -> Bool {
        let fragment = Array(text)
        guard index + fragment.count <= characters.count else { return false }
        return Array(characters[index..<(index + fragment.count)]) == fragment
    }
}

indirect enum JSExpression {
    case literal(JSValue)
    case identifier(String)
    case array([JSExpression])
    case object([(String, JSExpression)])
    case template([String], [JSExpression])
    case conditional(JSExpression, JSExpression, JSExpression)
    case function(parameters: [String], body: JSStatement)
    case unary(String, JSExpression)
    case binary(JSExpression, String, JSExpression)
    case assignment(JSExpression, String, JSExpression)
    case member(JSExpression, JSExpression)
    case call(JSExpression, [JSExpression])
    case optionalMember(JSExpression, JSExpression)
    case optionalCall(JSExpression, [JSExpression])
    case update(JSExpression, delta: Double, prefix: Bool)
}

indirect enum JSStatement {
    case expression(JSExpression)
    case block([JSStatement])
    case variable(String, JSExpression?)
    case function(String, [String], JSStatement)
    case `return`(JSExpression?)
    case `if`(JSExpression, JSStatement, JSStatement?)
    case `while`(JSExpression, JSStatement)
    case `for`(JSStatement?, JSExpression?, JSExpression?, JSStatement)
    case `break`
    case `continue`
    case `throw`(JSExpression)
    case empty
}

final class JSParser {
    private let tokens: [JSToken]
    private var index = 0
    private var nesting = 0
    // This recursive-descent bootstrap parser deliberately rejects deep nesting
    // before it can exhaust the small stacks used by parallel Swift Testing jobs.
    // Replace it with an explicit parser stack before increasing this limit.
    private let maximumNesting = 16

    init(tokens: [JSToken]) { self.tokens = tokens }

    func parseProgram() throws -> JSStatement {
        var statements: [JSStatement] = []
        while current != .eof { statements.append(try statement()) }
        return .block(statements)
    }

    func parseExpressionOnly() throws -> JSExpression {
        let result = try expression()
        guard current == .eof else { throw JSError.syntax("unexpected token after expression") }
        return result
    }

    private var current: JSToken { tokens[index] }
    private func advance() { if index < tokens.count - 1 { index += 1 } }
    private func consumePunctuation(_ value: String) -> Bool {
        if current == .punctuation(value) {
            advance()
            return true
        }
        return false
    }
    private func consumeOperator(_ value: String) -> Bool {
        if current == .operatorToken(value) {
            advance()
            return true
        }
        return false
    }
    private func consumeKeyword(_ value: String) -> Bool {
        if current == .keyword(value) {
            advance()
            return true
        }
        return false
    }
    private func expectPunctuation(_ value: String) throws {
        guard consumePunctuation(value) else { throw JSError.syntax("expected '\(value)'") }
    }
    private func expectIdentifier() throws -> String {
        guard case .identifier(let value) = current else { throw JSError.syntax("expected identifier") }
        advance()
        return value
    }
    private func nested<T>(_ operation: () throws -> T) throws -> T {
        guard nesting < maximumNesting else { throw JSError.range("parser nesting is too deep") }
        nesting += 1
        defer { nesting -= 1 }
        return try operation()
    }

    private func statement() throws -> JSStatement {
        if consumePunctuation(";") { return .empty }
        if consumePunctuation("{") {
            return try nested {
                var statements: [JSStatement] = []
                while !consumePunctuation("}") {
                    guard current != .eof else { throw JSError.syntax("expected '}'") }
                    statements.append(try statement())
                }
                return .block(statements)
            }
        }
        if consumeKeyword("var") || consumeKeyword("let") || consumeKeyword("const") {
            return try variableDeclaration(consumesSemicolon: true)
        }
        if consumeKeyword("function") {
            let name = try expectIdentifier()
            let (parameters, body) = try functionTail()
            return .function(name, parameters, body)
        }
        if consumeKeyword("return") {
            let value =
                current == .punctuation(";") || current == .punctuation("}") ? nil : try expression()
            _ = consumePunctuation(";")
            return .return(value)
        }
        if consumeKeyword("if") {
            try expectPunctuation("(")
            let condition = try expression()
            try expectPunctuation(")")
            let thenBranch = try statement()
            let elseBranch = consumeKeyword("else") ? try statement() : nil
            return .if(condition, thenBranch, elseBranch)
        }
        if consumeKeyword("while") {
            try expectPunctuation("(")
            let condition = try expression()
            try expectPunctuation(")")
            return .while(condition, try statement())
        }
        if consumeKeyword("for") {
            try expectPunctuation("(")
            let initializer: JSStatement?
            if consumePunctuation(";") {
                initializer = nil
            } else if consumeKeyword("var") || consumeKeyword("let") || consumeKeyword("const") {
                initializer = try variableDeclaration(consumesSemicolon: true)
            } else {
                let value = try expression()
                try expectPunctuation(";")
                initializer = .expression(value)
            }
            let condition = current == .punctuation(";") ? nil : try expression()
            try expectPunctuation(";")
            let increment = current == .punctuation(")") ? nil : try expression()
            try expectPunctuation(")")
            return .for(initializer, condition, increment, try statement())
        }
        if consumeKeyword("break") {
            _ = consumePunctuation(";")
            return .break
        }
        if consumeKeyword("continue") {
            _ = consumePunctuation(";")
            return .continue
        }
        if consumeKeyword("throw") {
            let value = try expression()
            _ = consumePunctuation(";")
            return .throw(value)
        }
        let value = try expression()
        _ = consumePunctuation(";")
        return .expression(value)
    }

    private func variableDeclaration(consumesSemicolon: Bool) throws -> JSStatement {
        var declarations: [JSStatement] = []
        repeat {
            let name = try expectIdentifier()
            let value = consumeOperator("=") ? try expression() : nil
            declarations.append(.variable(name, value))
        } while consumePunctuation(",")
        if consumesSemicolon, !consumePunctuation(";") {
            // ECMAScript automatic semicolon insertion applies before the end of a
            // script or a closing block. The `for` initializer still requires its
            // explicit semicolon because its following token is an expression.
            guard current == .eof || current == .punctuation("}") else {
                throw JSError.syntax("expected ';'")
            }
        }
        return declarations.count == 1 ? declarations[0] : .block(declarations)
    }

    private func functionTail() throws -> ([String], JSStatement) {
        try nested {
            try expectPunctuation("(")
            var parameters: [String] = []
            if !consumePunctuation(")") {
                repeat { parameters.append(try expectIdentifier()) } while consumePunctuation(",")
                try expectPunctuation(")")
            }
            guard consumePunctuation("{") else { throw JSError.syntax("expected function body") }
            var body: [JSStatement] = []
            while !consumePunctuation("}") {
                guard current != .eof else { throw JSError.syntax("expected '}'") }
                body.append(try statement())
            }
            return (parameters, .block(body))
        }
    }

    private func expression() throws -> JSExpression { try assignment() }
    private func assignment() throws -> JSExpression {
        if let parameters = arrowParameters() {
            guard consumeOperator("=>") else { throw JSError.syntax("expected '=>' after arrow parameters") }
            let body: JSStatement
            if current == .punctuation("{") {
                body = try statement()
            } else {
                body = .return(try assignment())
            }
            return .function(parameters: parameters, body: body)
        }
        let left = try conditional()
        for op in ["=", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^="] where consumeOperator(op) {
            return .assignment(left, op, try assignment())
        }
        return left
    }
    private func conditional() throws -> JSExpression {
        let condition = try logicalOr()
        guard consumePunctuation("?") else { return condition }
        let thenExpression = try assignment()
        try expectPunctuation(":")
        return .conditional(condition, thenExpression, try assignment())
    }
    private func logicalOr() throws -> JSExpression { try leftAssociative(nullish, ["||"]) }
    private func nullish() throws -> JSExpression { try leftAssociative(logicalAnd, ["??"]) }
    private func logicalAnd() throws -> JSExpression { try leftAssociative(bitwiseOr, ["&&"]) }
    private func bitwiseOr() throws -> JSExpression { try leftAssociative(bitwiseXor, ["|"]) }
    private func bitwiseXor() throws -> JSExpression { try leftAssociative(bitwiseAnd, ["^"]) }
    private func bitwiseAnd() throws -> JSExpression { try leftAssociative(equality, ["&"]) }
    private func equality() throws -> JSExpression {
        try leftAssociative(comparison, ["==", "!=", "===", "!=="])
    }
    private func comparison() throws -> JSExpression {
        try leftAssociative(shift, ["<", "<=", ">", ">="])
    }
    private func shift() throws -> JSExpression { try leftAssociative(term, ["<<", ">>", ">>>"]) }
    private func term() throws -> JSExpression { try leftAssociative(factor, ["+", "-"]) }
    private func factor() throws -> JSExpression { try leftAssociative(unary, ["*", "/", "%"]) }
    private func leftAssociative(_ next: () throws -> JSExpression, _ operators: [String]) throws
        -> JSExpression
    {
        var value = try next()
        while case .operatorToken(let op) = current, operators.contains(op) {
            advance()
            value = .binary(value, op, try next())
        }
        return value
    }
    private func unary() throws -> JSExpression {
        if consumeOperator("++") { return .update(try unary(), delta: 1, prefix: true) }
        if consumeOperator("--") { return .update(try unary(), delta: -1, prefix: true) }
        if consumeKeyword("typeof") { return .unary("typeof", try unary()) }
        if consumeKeyword("void") { return .unary("void", try unary()) }
        for op in ["!", "-", "+", "~"] where consumeOperator(op) { return .unary(op, try unary()) }
        return try postfix()
    }
    private func postfix() throws -> JSExpression {
        var value = try primary()
        while true {
            if consumePunctuation(".") {
                value = .member(value, .literal(.string(try expectIdentifier())))
            } else if consumeOperator("?.") {
                if consumePunctuation("(") {
                    var arguments: [JSExpression] = []
                    if !consumePunctuation(")") {
                        repeat { arguments.append(try expression()) } while consumePunctuation(",")
                        try expectPunctuation(")")
                    }
                    value = .optionalCall(value, arguments)
                } else if consumePunctuation("[") {
                    let key = try expression()
                    try expectPunctuation("]")
                    value = .optionalMember(value, key)
                } else {
                    value = .optionalMember(value, .literal(.string(try expectIdentifier())))
                }
            } else if consumePunctuation("[") {
                let key = try expression()
                try expectPunctuation("]")
                value = .member(value, key)
            } else if consumePunctuation("(") {
                var arguments: [JSExpression] = []
                if !consumePunctuation(")") {
                    repeat { arguments.append(try expression()) } while consumePunctuation(",")
                    try expectPunctuation(")")
                }
                value = .call(value, arguments)
            } else if consumeOperator("++") {
                value = .update(value, delta: 1, prefix: false)
                break
            } else if consumeOperator("--") {
                value = .update(value, delta: -1, prefix: false)
                break
            } else {
                break
            }
        }
        return value
    }
    private func primary() throws -> JSExpression {
        switch current {
        case .number(let value):
            advance()
            return .literal(.number(value))
        case .string(let value):
            advance()
            return .literal(.string(value))
        case .template(let raw):
            advance()
            return try templateExpression(raw)
        case .identifier(let value):
            advance()
            return .identifier(value)
        case .keyword("true"):
            advance()
            return .literal(.boolean(true))
        case .keyword("false"):
            advance()
            return .literal(.boolean(false))
        case .keyword("null"):
            advance()
            return .literal(.null)
        case .keyword("undefined"):
            advance()
            return .literal(.undefined)
        case .keyword("function"):
            advance()
            let (parameters, body) = try functionTail()
            return .function(parameters: parameters, body: body)
        case .keyword("new"):
            advance()
            return try postfix()
        case .punctuation("("):
            advance()
            return try nested {
                let value = try expression()
                try expectPunctuation(")")
                return value
            }
        case .punctuation("["):
            advance()
            return try nested {
                var values: [JSExpression] = []
                if !consumePunctuation("]") {
                    repeat { values.append(try expression()) } while consumePunctuation(",")
                    try expectPunctuation("]")
                }
                return .array(values)
            }
        case .punctuation("{"):
            advance()
            return try nested {
                var properties: [(String, JSExpression)] = []
                if !consumePunctuation("}") {
                    repeat {
                        let name: String
                        switch current {
                        case .identifier(let value), .string(let value):
                            name = value
                            advance()
                        default: throw JSError.syntax("expected object key")
                        }
                        try expectPunctuation(":")
                        properties.append((name, try expression()))
                    } while consumePunctuation(",")
                    try expectPunctuation("}")
                }
                return .object(properties)
            }
        default: throw JSError.syntax("expected expression")
        }
    }

    private func arrowParameters() -> [String]? {
        if case .identifier(let name) = current, index + 1 < tokens.count,
            tokens[index + 1] == .operatorToken("=>")
        {
            advance()
            return [name]
        }
        guard current == .punctuation("(") else { return nil }
        var cursor = index + 1
        var parameters: [String] = []
        if cursor < tokens.count, tokens[cursor] == .punctuation(")") {
            cursor += 1
        } else {
            while cursor < tokens.count {
                guard case .identifier(let name) = tokens[cursor] else { return nil }
                parameters.append(name)
                cursor += 1
                if cursor < tokens.count, tokens[cursor] == .punctuation(")") {
                    cursor += 1
                    break
                }
                guard cursor < tokens.count, tokens[cursor] == .punctuation(",") else { return nil }
                cursor += 1
            }
        }
        guard cursor < tokens.count, tokens[cursor] == .operatorToken("=>") else { return nil }
        index = cursor
        return parameters
    }

    private func templateExpression(_ raw: String) throws -> JSExpression {
        var strings: [String] = []
        var expressions: [JSExpression] = []
        let characters = Array(raw)
        var cursor = 0
        var segmentStart = 0
        while cursor < characters.count {
            guard characters[cursor] == "$", cursor + 1 < characters.count, characters[cursor + 1] == "{"
            else {
                cursor += 1
                continue
            }
            strings.append(
                try JSLexer(source: String(characters[segmentStart..<cursor]), maximumTokens: 10_000)
                    .lexTemplateSegment())
            cursor += 2
            let expressionStart = cursor
            var depth = 1
            while cursor < characters.count, depth > 0 {
                if characters[cursor] == "{" { depth += 1 }
                if characters[cursor] == "}" { depth -= 1 }
                cursor += 1
            }
            guard depth == 0 else { throw JSError.syntax("unterminated template interpolation") }
            let source = String(characters[expressionStart..<(cursor - 1)])
            expressions.append(
                try JSParser(tokens: JSLexer(source: source, maximumTokens: 10_000).lex())
                    .parseExpressionOnly())
            segmentStart = cursor
        }
        strings.append(
            try JSLexer(source: String(characters[segmentStart...]), maximumTokens: 10_000)
                .lexTemplateSegment())
        return .template(strings, expressions)
    }
}
