import Foundation

/// WHATWG URLPattern Standard §1–§3: tokenizer, constructor string parser,
/// pattern parser, canonicalizers, regular expression generator, and serializer.
enum URLPatternCompiler {
    enum Component: String, CaseIterable {
        case `protocol`
        case username
        case password
        case hostname
        case port
        case pathname
        case search
        case hash

        static let specialSchemes: Set<String> = ["ftp", "file", "http", "https", "ws", "wss"]
        static let defaultPorts: [String: Int] = [
            "http": 80,
            "https": 443,
            "ws": 80,
            "wss": 443,
            "ftp": 21,
        ]
    }

    enum InitType {
        case pattern
        case url
    }

    struct Options {
        var delimiterCodePoint: String = ""
        var prefixCodePoint: String = ""
        var ignoreCase: Bool = false

        static let `default` = Options()
        static let hostname = Options(delimiterCodePoint: ".", prefixCodePoint: "")
        static let pathname = Options(delimiterCodePoint: "/", prefixCodePoint: "/")
    }

    struct InitDict {
        var `protocol`: String?
        var username: String?
        var password: String?
        var hostname: String?
        var port: String?
        var pathname: String?
        var search: String?
        var hash: String?
        var baseURL: String?

        subscript(_ component: Component) -> String? {
            get {
                switch component {
                case .protocol: self.protocol
                case .username: self.username
                case .password: self.password
                case .hostname: self.hostname
                case .port: self.port
                case .pathname: self.pathname
                case .search: self.search
                case .hash: self.hash
                }
            }
            set {
                switch component {
                case .protocol: self.protocol = newValue
                case .username: self.username = newValue
                case .password: self.password = newValue
                case .hostname: self.hostname = newValue
                case .port: self.port = newValue
                case .pathname: self.pathname = newValue
                case .search: self.search = newValue
                case .hash: self.hash = newValue
                }
            }
        }
    }

    enum PatternError: Error, Equatable {
        case invalid(String)
    }

    // MARK: - §3.1 Tokenizer

    enum TokenPolicy {
        case strict
        case lenient
    }

    enum TokenType: Equatable {
        case open
        case close
        case regexp
        case name
        case char
        case escapedChar
        case otherModifier
        case asterisk
        case end
        case invalidChar
    }

    struct Token: Equatable {
        let type: TokenType
        let index: Int
        let value: String
    }

    /// Unicode scalar helpers matching WHATWG URLPattern §3.1 identifier rules.
    static func isValidNameCodePoint(_ scalar: Unicode.Scalar, first: Bool) -> Bool {
        if scalar == "$" || scalar == "_" { return true }
        if first {
            return scalar.properties.isIDStart
        }
        return scalar == "\u{200C}" || scalar == "\u{200D}" || scalar.properties.isIDContinue
    }

    static func tokenize(_ input: String, policy: TokenPolicy) throws -> [Token] {
        let scalars = Array(input.unicodeScalars)
        var tokens: [Token] = []
        var index = 0

        func processError(nextPosition: Int, length: Int) throws {
            switch policy {
            case .strict:
                throw PatternError.invalid("Invalid URLPattern syntax at offset \(index)")
            case .lenient:
                let slice = scalars[index..<(index + length)]
                tokens.append(
                    Token(type: .invalidChar, index: index, value: String(String.UnicodeScalarView(slice)))
                )
                index = nextPosition
            }
        }

        while index < scalars.count {
            let scalar = scalars[index]
            switch scalar {
            case "*":
                tokens.append(Token(type: .asterisk, index: index, value: "*"))
                index += 1
            case "+", "?":
                tokens.append(Token(type: .otherModifier, index: index, value: String(scalar)))
                index += 1
            case "\\":
                if index == scalars.count - 1 {
                    try processError(nextPosition: index + 1, length: 1)
                } else {
                    tokens.append(
                        Token(type: .escapedChar, index: index, value: String(scalars[index + 1]))
                    )
                    index += 2
                }
            case "{":
                tokens.append(Token(type: .open, index: index, value: "{"))
                index += 1
            case "}":
                tokens.append(Token(type: .close, index: index, value: "}"))
                index += 1
            case ":":
                var namePosition = index + 1
                var name = ""
                while namePosition < scalars.count {
                    let candidate = scalars[namePosition]
                    let first = namePosition == index + 1
                    if isValidNameCodePoint(candidate, first: first) {
                        name.unicodeScalars.append(candidate)
                        namePosition += 1
                    } else {
                        break
                    }
                }
                if name.isEmpty {
                    try processError(nextPosition: index + 1, length: 1)
                } else {
                    tokens.append(Token(type: .name, index: index, value: name))
                    index = namePosition
                }
            case "(":
                var depth = 1
                var regexpPosition = index + 1
                var error = false
                if regexpPosition >= scalars.count {
                    try processError(nextPosition: index + 1, length: 1)
                    continue
                }
                if scalars[regexpPosition] == "?" {
                    try processError(nextPosition: index + 1, length: 1)
                    continue
                }
                while regexpPosition < scalars.count {
                    let ch = scalars[regexpPosition]
                    if ch.value > 0x7F {
                        try processError(nextPosition: index + 1, length: 1)
                        error = true
                        break
                    }
                    if regexpPosition == index + 1 && ch == "?" {
                        try processError(nextPosition: index + 1, length: 1)
                        error = true
                        break
                    }
                    if ch == "\\" {
                        if regexpPosition == scalars.count - 1 {
                            try processError(nextPosition: index + 1, length: 1)
                            error = true
                            break
                        }
                        regexpPosition += 1
                        if scalars[regexpPosition].value > 0x7F {
                            try processError(nextPosition: index + 1, length: 1)
                            error = true
                            break
                        }
                        regexpPosition += 1
                        continue
                    }
                    if ch == ")" {
                        depth -= 1
                        if depth == 0 {
                            regexpPosition += 1
                            break
                        }
                    } else if ch == "(" {
                        depth += 1
                        if regexpPosition == scalars.count - 1 {
                            try processError(nextPosition: index + 1, length: 1)
                            error = true
                            break
                        }
                        if scalars[regexpPosition + 1] != "?" {
                            try processError(nextPosition: index + 1, length: 1)
                            error = true
                            break
                        }
                    }
                    regexpPosition += 1
                }
                if error { continue }
                if depth != 0 {
                    try processError(nextPosition: index + 1, length: 1)
                    continue
                }
                let valueScalars = scalars[(index + 1)..<(regexpPosition - 1)]
                let value = String(String.UnicodeScalarView(valueScalars))
                if value.isEmpty {
                    try processError(nextPosition: index + 1, length: 1)
                    continue
                }
                tokens.append(Token(type: .regexp, index: index, value: value))
                index = regexpPosition
            default:
                tokens.append(Token(type: .char, index: index, value: String(scalar)))
                index += 1
            }
        }

        tokens.append(Token(type: .end, index: index, value: ""))
        return tokens
    }

    // MARK: - §3.2 Pattern Parser

    enum PartType: Equatable {
        case fixedText
        case regexp
        case segmentWildcard
        case fullWildcard
    }

    enum PartModifier: String, Equatable {
        case none = ""
        case optional = "?"
        case zeroOrMore = "*"
        case oneOrMore = "+"
    }

    struct Part: Equatable {
        var type: PartType
        var value: String
        var modifier: PartModifier
        var name: String
        var prefix: String
        var suffix: String
    }

    static func generateSegmentWildcardRegexp(_ options: Options) -> String {
        "[^\(escapeRegexpString(options.delimiterCodePoint))]+?"
    }

    static let fullWildcardRegexp = ".*"

    /// Escapes a string for literal matching inside an ECMAScript RegExp with `v` flag.
    static func escapeRegexpString(_ input: String) -> String {
        var output = ""
        output.reserveCapacity(input.count)
        for scalar in input.unicodeScalars {
            switch scalar {
            case ".", "+", "*", "?", "^", "$", "{", "}", "(", ")", "|", "[", "]", "/", "\\":
                output.append("\\")
                output.unicodeScalars.append(scalar)
            default:
                output.unicodeScalars.append(scalar)
            }
        }
        return output
    }

    /// Escapes a string for literal matching inside a URLPattern pattern string.
    static func escapePatternString(_ input: String) -> String {
        var output = ""
        output.reserveCapacity(input.count)
        for scalar in input.unicodeScalars {
            switch scalar {
            case "+", "*", "?", ":", "{", "}", "(", ")", "\\":
                output.append("\\")
                output.unicodeScalars.append(scalar)
            default:
                output.unicodeScalars.append(scalar)
            }
        }
        return output
    }

    static func parsePatternString(
        _ input: String,
        options: Options,
        encodingCallback: (String) throws -> String
    ) throws -> [Part] {
        let tokens = try tokenize(input, policy: .strict)
        var result: [Part] = []
        var index = 0
        var pendingFixedValue = ""
        var nameSet: Set<String> = []
        var segmentWildcard = generateSegmentWildcardRegexp(options)
        var nextNumericName = 0

        func tryConsumeToken(_ type: TokenType) -> Token? {
            guard index < tokens.count, tokens[index].type == type else { return nil }
            let token = tokens[index]
            index += 1
            return token
        }

        func tryConsumeModifierToken() -> Token? {
            if let token = tryConsumeToken(.otherModifier) { return token }
            return tryConsumeToken(.asterisk)
        }

        func tryConsumeRegexOrWildcardToken(nameToken: Token?) -> Token? {
            if let token = tryConsumeToken(.regexp) { return token }
            if nameToken == nil { return tryConsumeToken(.asterisk) }
            return nil
        }

        func consumeText() -> String {
            var text = ""
            while true {
                if let token = tryConsumeToken(.char) {
                    text += token.value
                } else if let token = tryConsumeToken(.escapedChar) {
                    text += token.value
                } else {
                    break
                }
            }
            return text
        }

        func mustConsumeToken(_ type: TokenType) throws -> Token {
            guard let token = tryConsumeToken(type) else {
                throw PatternError.invalid("Unexpected token while parsing URLPattern")
            }
            return token
        }

        func flushPendingFixedValue() throws {
            guard !pendingFixedValue.isEmpty else { return }
            let encoded = try encodingCallback(pendingFixedValue)
            result.append(
                Part(type: .fixedText, value: encoded, modifier: .none, name: "", prefix: "", suffix: "")
            )
            pendingFixedValue = ""
        }

        func addPart(
            prefix: String,
            nameToken: Token?,
            regexpOrWildcardToken: Token?,
            suffix: String,
            modifierToken: Token?
        ) throws {
            let modifier: PartModifier
            switch modifierToken?.value {
            case "?": modifier = .optional
            case "*": modifier = .zeroOrMore
            case "+": modifier = .oneOrMore
            default: modifier = .none
            }

            if nameToken == nil && regexpOrWildcardToken == nil && modifier == .none {
                pendingFixedValue += prefix
                return
            }

            try flushPendingFixedValue()

            if nameToken == nil && regexpOrWildcardToken == nil {
                if prefix.isEmpty { return }
                let encoded = try encodingCallback(prefix)
                result.append(
                    Part(
                        type: .fixedText,
                        value: encoded,
                        modifier: modifier,
                        name: "",
                        prefix: "",
                        suffix: ""
                    )
                )
                return
            }

            let regexpValue: String
            if let token = regexpOrWildcardToken {
                if token.type == .asterisk {
                    regexpValue = fullWildcardRegexp
                } else {
                    regexpValue = token.value
                }
            } else {
                regexpValue = segmentWildcard
            }

            var type: PartType = .regexp
            var value = regexpValue
            if regexpValue == segmentWildcard {
                type = .segmentWildcard
                value = ""
            } else if regexpValue == fullWildcardRegexp {
                type = .fullWildcard
                value = ""
            }

            var name = ""
            if let nameToken {
                name = nameToken.value
            } else if regexpOrWildcardToken != nil {
                name = String(nextNumericName)
                nextNumericName += 1
            }

            if nameSet.contains(name) {
                throw PatternError.invalid("Duplicate group name '\(name)' in URLPattern")
            }
            nameSet.insert(name)

            let encodedPrefix = try encodingCallback(prefix)
            let encodedSuffix = try encodingCallback(suffix)
            result.append(
                Part(
                    type: type,
                    value: value,
                    modifier: modifier,
                    name: name,
                    prefix: encodedPrefix,
                    suffix: encodedSuffix
                )
            )
        }

        // Prevent unused mutation warning if options never change.
        _ = segmentWildcard
        segmentWildcard = generateSegmentWildcardRegexp(options)

        while index < tokens.count {
            let charToken = tryConsumeToken(.char)
            var nameToken = tryConsumeToken(.name)
            var regexpOrWildcardToken = tryConsumeRegexOrWildcardToken(nameToken: nameToken)

            if nameToken != nil || regexpOrWildcardToken != nil {
                var prefix = charToken?.value ?? ""
                if prefix != options.prefixCodePoint && prefix != options.delimiterCodePoint {
                    pendingFixedValue += prefix
                    prefix = ""
                }
                try flushPendingFixedValue()
                let modifierToken = tryConsumeModifierToken()
                try addPart(
                    prefix: prefix,
                    nameToken: nameToken,
                    regexpOrWildcardToken: regexpOrWildcardToken,
                    suffix: "",
                    modifierToken: modifierToken
                )
                continue
            }

            let fixedToken = charToken ?? tryConsumeToken(.escapedChar)
            if let fixedToken {
                pendingFixedValue += fixedToken.value
                continue
            }

            if tryConsumeToken(.open) != nil {
                let prefix = consumeText()
                nameToken = tryConsumeToken(.name)
                regexpOrWildcardToken = tryConsumeRegexOrWildcardToken(nameToken: nameToken)
                let suffix = consumeText()
                _ = try mustConsumeToken(.close)
                let modifierToken = tryConsumeModifierToken()
                try addPart(
                    prefix: prefix,
                    nameToken: nameToken,
                    regexpOrWildcardToken: regexpOrWildcardToken,
                    suffix: suffix,
                    modifierToken: modifierToken
                )
                continue
            }

            try flushPendingFixedValue()
            _ = try mustConsumeToken(.end)
            break
        }

        return result
    }

    // MARK: - §3.3 RegExp and Name List Generation

    static func generateRegExpAndNameList(
        parts: [Part],
        options: Options
    ) -> (source: String, names: [String]) {
        var result = "^"
        var names: [String] = []

        for part in parts {
            if part.type == .fixedText {
                if part.modifier == .none {
                    result += escapeRegexpString(part.value)
                } else {
                    result += "(?:\(escapeRegexpString(part.value)))\(part.modifier.rawValue)"
                }
                continue
            }

            names.append(part.name)

            let regexpValue: String
            switch part.type {
            case .segmentWildcard:
                regexpValue = generateSegmentWildcardRegexp(options)
            case .fullWildcard:
                regexpValue = fullWildcardRegexp
            case .regexp:
                regexpValue = part.value
            case .fixedText:
                continue
            }

            if part.prefix.isEmpty && part.suffix.isEmpty {
                if part.modifier == .none || part.modifier == .optional {
                    result += "(\(regexpValue))\(part.modifier.rawValue)"
                } else {
                    result += "((?:\(regexpValue))\(part.modifier.rawValue))"
                }
                continue
            }

            let escapedPrefix = escapeRegexpString(part.prefix)
            let escapedSuffix = escapeRegexpString(part.suffix)

            if part.modifier == .none || part.modifier == .optional {
                result += "(?:\(escapedPrefix)(\(regexpValue))\(escapedSuffix))\(part.modifier.rawValue)"
            } else {
                result +=
                    "(?:\(escapedPrefix)((?:\(regexpValue))(?:\(escapedSuffix)\(escapedPrefix)(?:\(regexpValue)))*)\(escapedSuffix))"
                if part.modifier == .zeroOrMore {
                    result += "?"
                }
            }
        }

        result += "$"
        return (result, names)
    }

    // MARK: - §3.4 Pattern String Serialization

    static func generatePatternString(parts: [Part], options: Options) -> String {
        var result = ""
        for (i, part) in parts.enumerated() {
            let previousPart: Part? = i > 0 ? parts[i - 1] : nil
            let nextPart: Part? = i + 1 < parts.count ? parts[i + 1] : nil

            if part.type == .fixedText {
                if part.modifier == .none {
                    result += escapePatternString(part.value)
                } else {
                    result += "{\(escapePatternString(part.value))}\(part.modifier.rawValue)"
                }
                continue
            }

            let customName: Bool
            if let first = part.name.unicodeScalars.first {
                customName = !(first.value >= 0x30 && first.value <= 0x39)
            } else {
                customName = false
            }

            var needsGrouping =
                !part.suffix.isEmpty
                || (!part.prefix.isEmpty && part.prefix != options.prefixCodePoint)

            if !needsGrouping && customName && part.type == .segmentWildcard
                && part.modifier == .none,
                let nextPart, nextPart.type == .fixedText,
                let firstNext = nextPart.value.unicodeScalars.first,
                isValidNameCodePoint(firstNext, first: false)
            {
                needsGrouping = true
            }

            if !needsGrouping && !options.prefixCodePoint.isEmpty && part.prefix.isEmpty,
                let previousPart, previousPart.type == .fixedText,
                previousPart.value.hasSuffix(options.prefixCodePoint)
            {
                needsGrouping = true
            }

            if needsGrouping { result += "{" }
            result += escapePatternString(part.prefix)
            if customName { result += ":\(part.name)" }

            switch part.type {
            case .regexp:
                result += "(\(part.value))"
            case .segmentWildcard:
                if !customName {
                    result += "(\(generateSegmentWildcardRegexp(options)))"
                }
            case .fullWildcard:
                if !customName {
                    if needsGrouping || !part.prefix.isEmpty || previousPart == nil
                        || previousPart?.type == .fixedText || previousPart?.modifier != PartModifier.none
                    {
                        result += "*"
                    } else {
                        result += "(\(fullWildcardRegexp))"
                    }
                } else {
                    result += "(\(fullWildcardRegexp))"
                }
            case .fixedText:
                break
            }

            result += escapePatternString(part.suffix)
            if needsGrouping { result += "}" }
            result += part.modifier.rawValue
        }
        return result
    }

    // MARK: - §2.3 Constructor String Parser

    private enum ConstructorParserState {
        case initial
        case `protocol`
        case authority
        case username
        case password
        case hostname
        case port
        case pathname
        case search
        case hash
        case done
    }

    static func parseConstructorString(
        _ input: String,
        isSpecialProtocol: (String) -> Bool
    ) throws -> InitDict {
        if input.isEmpty { return InitDict() }
        let inputScalars = Array(input.unicodeScalars)
        let tokens = try tokenize(input, policy: .lenient)
        var result = InitDict()
        var state: ConstructorParserState = .initial
        var tokenIndex = 0
        var tokenIncrement = 1
        var groupDepth = 0
        var hostnameIPv6BracketDepth = 0
        var protocolMatchesSpecialScheme = false
        var componentStart = 0
        var bufferEnd = 0

        func safeToken(_ idx: Int) -> Token {
            if idx < tokens.count { return tokens[idx] }
            return tokens[tokens.count - 1]
        }

        func isNonSpecialPatternChar(_ idx: Int, _ value: String) -> Bool {
            let token = safeToken(idx)
            guard token.value == value else { return false }
            return token.type == .char || token.type == .escapedChar || token.type == .invalidChar
        }

        func isProtocolSuffix() -> Bool {
            isNonSpecialPatternChar(tokenIndex, ":")
        }

        func isNextChar(_ idx: Int, _ value: String) -> Bool {
            let token = safeToken(idx)
            guard token.value == value else { return false }
            return token.type == .char || token.type == .escapedChar || token.type == .invalidChar
        }

        func isIdentityTerminator() -> Bool {
            isNonSpecialPatternChar(tokenIndex, "@")
        }

        func isPasswordPrefix() -> Bool {
            isNonSpecialPatternChar(tokenIndex, ":")
        }

        func isPortPrefix() -> Bool {
            isNonSpecialPatternChar(tokenIndex, ":")
        }

        func isPathnameStart() -> Bool {
            isNonSpecialPatternChar(tokenIndex, "/")
        }

        func isSearchPrefix() -> Bool {
            if isNonSpecialPatternChar(tokenIndex, "?") { return true }
            let token = safeToken(tokenIndex)
            guard token.value == "?" else { return false }
            let previousIndex = tokenIndex - 1
            if previousIndex < 0 { return true }
            let previous = safeToken(previousIndex)
            if previous.type == .name || previous.type == .regexp || previous.type == .close
                || previous.type == .asterisk
            {
                return false
            }
            return true
        }

        func isHashPrefix() -> Bool {
            isNonSpecialPatternChar(tokenIndex, "#")
        }

        func isGroupOpen() -> Bool {
            safeToken(tokenIndex).type == .open
        }

        func isGroupClose() -> Bool {
            safeToken(tokenIndex).type == .close
        }

        func isIPv6Open() -> Bool {
            isNonSpecialPatternChar(tokenIndex, "[")
        }

        func isIPv6Close() -> Bool {
            isNonSpecialPatternChar(tokenIndex, "]")
        }

        func makeComponentString() -> String {
            let endToken = safeToken(tokenIndex)
            let startOffset = min(componentStart, inputScalars.count)
            let endOffset = min(endToken.index, inputScalars.count)
            if startOffset >= endOffset { return "" }
            return String(String.UnicodeScalarView(inputScalars[startOffset..<endOffset]))
        }

        func changeState(_ newState: ConstructorParserState, skip: Bool) {
            if state != .initial && state != .authority && state != .done {
                let value = makeComponentString()
                switch state {
                case .protocol: result.protocol = value
                case .username: result.username = value
                case .password: result.password = value
                case .hostname: result.hostname = value
                case .port: result.port = value
                case .pathname: result.pathname = value
                case .search: result.search = value
                case .hash: result.hash = value
                default: break
                }
            }

            if state != .initial && newState != .done {
                if (state == .protocol || state == .authority || state == .username || state == .password)
                    && (newState == .pathname || newState == .search || newState == .hash)
                    && protocolMatchesSpecialScheme
                {
                    if result.port == nil && (state == .authority || state == .username || state == .password)
                    {
                        // Authority was present without explicit port.
                    }
                }
                // Fill missing intermediate components as empty strings per §2.3.
                if state == .protocol
                    && (newState == .authority || newState == .pathname || newState == .search
                        || newState == .hash)
                {
                    // Nothing extra unless jumping past authority for non-protocol init.
                }
                if state == .username && newState == .hostname {
                    if result.password == nil { result.password = "" }
                }
                if (state == .protocol || state == .authority)
                    && (newState == .pathname || newState == .search || newState == .hash)
                {
                    if result.hostname == nil { result.hostname = "" }
                    if result.port == nil { result.port = "" }
                }
                if state == .authority && newState == .hostname {
                    // Normal.
                }
                if (state == .username || state == .password || state == .hostname)
                    && (newState == .pathname || newState == .search || newState == .hash)
                {
                    if result.port == nil { result.port = "" }
                }
                if (state == .protocol || state == .authority || state == .username || state == .password
                    || state == .hostname || state == .port)
                    && (newState == .search || newState == .hash)
                {
                    if result.pathname == nil { result.pathname = "" }
                }
                if (state == .protocol || state == .authority || state == .username || state == .password
                    || state == .hostname || state == .port || state == .pathname)
                    && newState == .hash
                {
                    if result.search == nil { result.search = "" }
                }
            }

            state = newState
            if skip {
                tokenIndex += 1
            }
            componentStart = safeToken(tokenIndex).index
            if skip {
                tokenIndex -= 1
            }
            bufferEnd = componentStart
        }

        func rewind(_ index: Int) {
            tokenIndex = index
            tokenIncrement = 0
        }

        func rewindAndSetState(_ newState: ConstructorParserState) {
            rewind(0)
            state = newState
            componentStart = 0
        }

        func nextIsAuthoritySlashes() -> Bool {
            isNextChar(tokenIndex + 1, "/") && isNextChar(tokenIndex + 2, "/")
        }

        var usernameEndIndex: Int?
        var authorityStartIndex = 0
        _ = bufferEnd

        while tokenIndex < tokens.count {
            tokenIncrement = 1
            let token = safeToken(tokenIndex)

            if token.type == .end {
                if state == .initial {
                    rewind(0)
                    if isHashPrefix() {
                        changeState(.hash, skip: true)
                    } else if isSearchPrefix() {
                        changeState(.search, skip: true)
                    } else {
                        changeState(.pathname, skip: false)
                    }
                    tokenIndex += tokenIncrement
                    continue
                }
                if state == .authority {
                    rewind(authorityStartIndex)
                    changeState(.hostname, skip: false)
                    tokenIndex += tokenIncrement
                    continue
                }
                changeState(.done, skip: false)
                break
            }

            if isGroupOpen() {
                groupDepth += 1
                tokenIndex += tokenIncrement
                continue
            }
            if groupDepth > 0 {
                if isGroupClose() {
                    groupDepth -= 1
                } else {
                    tokenIndex += tokenIncrement
                    continue
                }
                tokenIndex += tokenIncrement
                continue
            }

            switch state {
            case .initial:
                if isProtocolSuffix() {
                    rewindAndSetState(.protocol)
                } else if isPathnameStart() {
                    rewind(0)
                    changeState(.pathname, skip: false)
                } else if isSearchPrefix() {
                    rewind(0)
                    changeState(.search, skip: true)
                } else if isHashPrefix() {
                    rewind(0)
                    changeState(.hash, skip: true)
                }
            case .protocol:
                if isProtocolSuffix() {
                    let protoValue = makeComponentString()
                    result.protocol = protoValue
                    protocolMatchesSpecialScheme = isSpecialProtocol(protoValue)
                    if nextIsAuthoritySlashes() {
                        tokenIndex += 3
                        authorityStartIndex = tokenIndex
                        state = .authority
                        componentStart = safeToken(tokenIndex).index
                        tokenIncrement = 0
                        break
                    } else {
                        tokenIndex += 1
                        state = .pathname
                        componentStart = safeToken(tokenIndex).index
                        tokenIncrement = 0
                        break
                    }
                }
            case .authority:
                if isIdentityTerminator() {
                    usernameEndIndex = tokenIndex
                    rewind(authorityStartIndex)
                    changeState(.username, skip: false)
                } else if isPathnameStart() || isSearchPrefix() || isHashPrefix() {
                    rewind(authorityStartIndex)
                    changeState(.hostname, skip: false)
                }
            case .username:
                if let end = usernameEndIndex, tokenIndex == end {
                    changeState(.hostname, skip: true)
                    usernameEndIndex = nil
                } else if isPasswordPrefix() {
                    changeState(.password, skip: true)
                }
            case .password:
                if let end = usernameEndIndex, tokenIndex == end {
                    changeState(.hostname, skip: true)
                    usernameEndIndex = nil
                }
            case .hostname:
                if isIPv6Open() {
                    hostnameIPv6BracketDepth += 1
                } else if isIPv6Close() && hostnameIPv6BracketDepth > 0 {
                    hostnameIPv6BracketDepth -= 1
                } else if isPortPrefix() && hostnameIPv6BracketDepth == 0 {
                    changeState(.port, skip: true)
                } else if isPathnameStart() {
                    changeState(.pathname, skip: false)
                } else if isSearchPrefix() {
                    changeState(.search, skip: true)
                } else if isHashPrefix() {
                    changeState(.hash, skip: true)
                }
            case .port:
                if isPathnameStart() {
                    changeState(.pathname, skip: false)
                } else if isSearchPrefix() {
                    changeState(.search, skip: true)
                } else if isHashPrefix() {
                    changeState(.hash, skip: true)
                }
            case .pathname:
                if isSearchPrefix() {
                    changeState(.search, skip: true)
                } else if isHashPrefix() {
                    changeState(.hash, skip: true)
                }
            case .search:
                if isHashPrefix() {
                    changeState(.hash, skip: true)
                }
            case .hash, .done:
                break
            }

            tokenIndex += tokenIncrement
        }

        // Handle protocol-only special scheme strings that hit .end in .authority (wait: already handled).
        if state == .protocol, let proto = result.protocol {
            _ = proto
        }
        // Check if `input` was `http://example.com` without pathname -> pathname = "/".
        if result.hostname != nil && result.port == nil {
            result.port = ""
        }
        if result.hostname != nil && result.pathname == nil {
            result.pathname = protocolMatchesSpecialScheme ? "/" : ""
        }
        if protocolMatchesSpecialScheme && result.hostname != nil && result.pathname == "" {
            result.pathname = "/"
        }
        if let port = result.port, port.isEmpty, result.hostname == nil {
            result.port = nil
        }
        return result
    }

    // MARK: - §1.5 Canonicalizers & Encoding Callbacks

    private static func stripTabAndNewline(_ input: String) -> String {
        String(input.unicodeScalars.filter { $0 != "\t" && $0 != "\n" && $0 != "\r" })
    }

    static func isASCIIAlpha(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value >= 0x41 && scalar.value <= 0x5A)
            || (scalar.value >= 0x61 && scalar.value <= 0x7A)
    }

    static func isASCIIDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= 0x30 && scalar.value <= 0x39
    }

    static func isSchemeChar(_ scalar: Unicode.Scalar) -> Bool {
        isASCIIAlpha(scalar) || isASCIIDigit(scalar) || scalar == "+" || scalar == "-" || scalar == "."
    }

    static func canonicalizeProtocol(_ raw: String, allowEmpty: Bool = true) throws -> String {
        var value = stripTabAndNewline(raw)
        if value.hasSuffix(":") {
            value.removeLast()
        }
        if value.isEmpty {
            if allowEmpty { return "" }
            throw PatternError.invalid("Empty protocol")
        }
        let scalars = Array(value.unicodeScalars)
        guard let first = scalars.first, isASCIIAlpha(first),
            scalars.dropFirst().allSatisfy(isSchemeChar)
        else {
            throw PatternError.invalid("Invalid protocol '\(raw)'")
        }
        return value.lowercased()
    }

    static func encodeProtocolCallback(_ input: String, isFirst: Bool = false) throws -> String {
        if input.isEmpty { return "" }
        let value = stripTabAndNewline(input)
        let scalars = Array(value.unicodeScalars)
        guard let first = scalars.first else { return "" }
        if isFirst && !isASCIIAlpha(first) {
            throw PatternError.invalid("Protocol must start with an ASCII letter: '\(input)'")
        }
        guard scalars.allSatisfy(isSchemeChar) else {
            throw PatternError.invalid("Invalid protocol pattern segment '\(input)'")
        }
        return value.lowercased()
    }

    static func canonicalizeUsername(_ value: String) -> String {
        if value.isEmpty { return "" }
        return URLCoding.userInfo.encode(stripTabAndNewline(value))
    }

    static func canonicalizePassword(_ value: String) -> String {
        if value.isEmpty { return "" }
        return URLCoding.userInfo.encode(stripTabAndNewline(value))
    }

    static func canonicalizeHostname(_ raw: String) throws -> String {
        if raw.isEmpty { return "" }
        let value = stripTabAndNewline(raw)
        if value.hasPrefix("[") || value.hasSuffix("]") {
            return try canonicalizeIPv6Hostname(value)
        }
        if let parsed = URLRecord.parse("http://\(value)/") {
            return parsed.get(.hostname)
        }
        let lowered = value.lowercased()
        let forbidden: Set<Unicode.Scalar> = [
            "\0", "\t", "\n", "\r", " ", "#", "/", ":", "<", ">", "?", "@", "\\", "^", "|",
        ]
        if lowered.unicodeScalars.contains(where: { forbidden.contains($0) }) {
            throw PatternError.invalid("Invalid hostname '\(raw)'")
        }
        return lowered
    }

    static func encodeHostnameCallback(_ input: String) throws -> String {
        if input.isEmpty { return "" }
        let value = stripTabAndNewline(input)
        let forbidden: Set<Unicode.Scalar> = ["\0", " ", "#", "/", "<", ">", "?", "@", "\\", "^", "|"]
        if value.unicodeScalars.contains(where: { forbidden.contains($0) }) {
            throw PatternError.invalid("Invalid hostname pattern segment '\(input)'")
        }
        return value.lowercased()
    }

    static func canonicalizeIPv6Hostname(_ raw: String) throws -> String {
        if raw.isEmpty { return "" }
        let value = stripTabAndNewline(raw)
        if let parsed = URLRecord.parse("http://\(value)/") {
            let host = parsed.get(.hostname)
            if !host.isEmpty { return host }
        }
        let valid: Set<Unicode.Scalar> = Set("0123456789abcdefABCDEF:[].".unicodeScalars)
        guard value.unicodeScalars.allSatisfy({ valid.contains($0) }) else {
            throw PatternError.invalid("Invalid IPv6 hostname '\(raw)'")
        }
        return value.lowercased()
    }

    static func encodeIPv6HostnameCallback(_ input: String) throws -> String {
        if input.isEmpty { return "" }
        let value = stripTabAndNewline(input)
        let valid: Set<Unicode.Scalar> = Set("0123456789abcdefABCDEF:[].".unicodeScalars)
        guard value.unicodeScalars.allSatisfy({ valid.contains($0) }) else {
            throw PatternError.invalid("Invalid IPv6 hostname pattern segment '\(input)'")
        }
        return value.lowercased()
    }

    static func canonicalizePort(_ raw: String, protocolValue: String?) throws -> String {
        let value = stripTabAndNewline(raw)
        if value.isEmpty { return "" }
        guard value.unicodeScalars.allSatisfy(isASCIIDigit), let number = UInt16(value) else {
            throw PatternError.invalid("Invalid port '\(raw)'")
        }
        if let proto = protocolValue?.lowercased(),
            let defaultPort = Component.defaultPorts[proto],
            Int(number) == defaultPort
        {
            return ""
        }
        return String(number)
    }

    static func encodePortCallback(_ input: String) throws -> String {
        let value = stripTabAndNewline(input)
        if value.isEmpty { return "" }
        guard value.unicodeScalars.allSatisfy(isASCIIDigit) else {
            throw PatternError.invalid("Invalid port pattern segment '\(input)'")
        }
        return value
    }

    private static func escapeSpecialPathDelimiters(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "?": result += "%3F"
            case "#": result += "%23"
            case "\\": result += "/"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    static func canonicalizePathname(_ raw: String, isSpecial: Bool) -> String {
        if raw.isEmpty { return "" }
        let cleaned = stripTabAndNewline(raw)
        if isSpecial {
            let escaped = escapeSpecialPathDelimiters(cleaned)
            let leadingSlash = escaped.hasPrefix("/")
            let input = leadingSlash ? "http://dummy.test" + escaped : "http://dummy.test/-" + escaped
            if let parsed = URLRecord.parse(input) {
                let path = parsed.get(.pathname)
                if !leadingSlash, path.hasPrefix("/-") {
                    return String(path.dropFirst(2))
                }
                return path
            }
            return URLCoding.path.encode(escaped)
        }
        return canonicalizeOpaquePathname(cleaned)
    }

    static func encodePathnameCallback(_ input: String, isSpecial: Bool) -> String {
        if input.isEmpty { return "" }
        let cleaned = stripTabAndNewline(input)
        if isSpecial {
            let escaped = escapeSpecialPathDelimiters(cleaned)
            let leadingSlash = escaped.hasPrefix("/")
            let parseInput = leadingSlash ? "http://dummy.test" + escaped : "http://dummy.test/-" + escaped
            if let parsed = URLRecord.parse(parseInput) {
                let path = parsed.get(.pathname)
                if !leadingSlash, path.hasPrefix("/-") {
                    return String(path.dropFirst(2))
                }
                return path
            }
            return URLCoding.path.encode(escaped)
        }
        return URLCoding.path.encode(cleaned)
    }

    static func canonicalizeOpaquePathname(_ raw: String) -> String {
        if raw.isEmpty { return "" }
        return URLCoding.opaque.encode(stripTabAndNewline(raw))
    }

    static func stripLeadingPrefix(_ value: String, prefix: Unicode.Scalar) -> String {
        if let first = value.unicodeScalars.first, first == prefix {
            return String(value.unicodeScalars.dropFirst())
        }
        return value
    }

    static func canonicalizeSearch(_ raw: String, isSpecial: Bool) -> String {
        let stripped = stripLeadingPrefix(stripTabAndNewline(raw), prefix: "?")
        if stripped.isEmpty { return "" }
        return (isSpecial ? URLCoding.specialQuery : URLCoding.query).encode(stripped)
    }

    static func canonicalizeHash(_ raw: String) -> String {
        let stripped = stripLeadingPrefix(stripTabAndNewline(raw), prefix: "#")
        if stripped.isEmpty { return "" }
        return URLCoding.fragment.encode(stripped)
    }

    // MARK: - §1.3 Process a URLPatternInit

    static func processInit(
        _ inputInit: InitDict,
        type: InitType,
        protocolOverride: String? = nil
    ) throws -> InitDict {
        var result = inputInit
        var baseURL: URLRecord?

        if let baseString = result.baseURL {
            guard let parsed = URLRecord.parse(baseString) else {
                throw PatternError.invalid("Invalid baseURL '\(baseString)'")
            }
            baseURL = parsed
        }

        func escapeIfPattern(_ value: String) -> String {
            type == .pattern ? escapePatternString(value) : value
        }

        if let baseURL {
            let baseProtocol = stripTrailingColon(baseURL.get(.protocol))
            if inputInit.protocol == nil {
                result.protocol = escapeIfPattern(baseProtocol)
            }
            if type != .pattern
                && inputInit.protocol == nil
                && inputInit.hostname == nil
                && inputInit.port == nil
                && inputInit.username == nil
            {
                result.username = baseURL.get(.username)
            }
            if type != .pattern
                && inputInit.protocol == nil
                && inputInit.hostname == nil
                && inputInit.port == nil
                && inputInit.username == nil
                && inputInit.password == nil
            {
                result.password = baseURL.get(.password)
            }
            if inputInit.protocol == nil && inputInit.hostname == nil {
                result.hostname = escapeIfPattern(baseURL.get(.hostname))
            }
            if inputInit.protocol == nil && inputInit.hostname == nil && inputInit.port == nil {
                result.port = escapeIfPattern(baseURL.get(.port))
            }
            if inputInit.protocol == nil && inputInit.hostname == nil && inputInit.port == nil
                && inputInit.pathname == nil
            {
                result.pathname = escapeIfPattern(baseURL.get(.pathname))
            } else if inputInit.protocol == nil && inputInit.hostname == nil && inputInit.port == nil,
                let pathname = result.pathname, !pathname.isEmpty, !pathname.hasPrefix("/")
            {
                let basePath = baseURL.get(.pathname)
                if basePath.hasPrefix("/") {
                    if let lastSlash = basePath.lastIndex(of: "/") {
                        let baseDir = String(basePath[...lastSlash])
                        result.pathname = escapeIfPattern(baseDir) + pathname
                    } else {
                        result.pathname = "/" + pathname
                    }
                }
            }
            if inputInit.protocol == nil && inputInit.hostname == nil && inputInit.port == nil
                && inputInit.pathname == nil && inputInit.search == nil
            {
                result.search = escapeIfPattern(stripLeadingPrefix(baseURL.get(.search), prefix: "?"))
            }
            if inputInit.protocol == nil && inputInit.hostname == nil && inputInit.port == nil
                && inputInit.pathname == nil && inputInit.search == nil && inputInit.hash == nil
            {
                result.hash = escapeIfPattern(stripLeadingPrefix(baseURL.get(.hash), prefix: "#"))
            }
        }

        if let proto = result.protocol {
            result.protocol =
                type == .url
                ? try canonicalizeProtocol(proto)
                : stripTrailingColon(proto)
        }
        if let protocolOverride {
            result.protocol = protocolOverride
        }

        let effectiveProtocol = result.protocol
        let isSpecial = effectiveProtocol.map { Component.specialSchemes.contains($0.lowercased()) } ?? false

        if type == .url {
            if let username = result.username {
                result.username = canonicalizeUsername(username)
            }
            if let password = result.password {
                result.password = canonicalizePassword(password)
            }
            if let hostname = result.hostname {
                result.hostname = try canonicalizeHostname(hostname)
            }
            if let port = result.port {
                result.port = try canonicalizePort(port, protocolValue: effectiveProtocol)
            }
            if let pathname = result.pathname {
                result.pathname = canonicalizePathname(pathname, isSpecial: isSpecial)
            }
            if let search = result.search {
                result.search = canonicalizeSearch(search, isSpecial: isSpecial)
            }
            if let hash = result.hash {
                result.hash = canonicalizeHash(hash)
            }
        } else {
            // For patterns, strip optional leading `?` and `#` delimiters.
            if let search = result.search {
                result.search = stripLeadingPrefix(search, prefix: "?")
            }
            if let hash = result.hash {
                result.hash = stripLeadingPrefix(hash, prefix: "#")
            }
            // Strip default port if protocol and port are literal values matching a special scheme.
            if let proto = effectiveProtocol, let port = result.port,
                !port.isEmpty,
                port.unicodeScalars.allSatisfy(isASCIIDigit),
                let portNumber = UInt16(port),
                let defaultPort = Component.defaultPorts[proto.lowercased()],
                Int(portNumber) == defaultPort
            {
                result.port = ""
            }
            // If protocol is literal special scheme and hostname/port are given, canonicalize port if numeric.
            if let port = result.port, !port.isEmpty,
                port.unicodeScalars.allSatisfy(isASCIIDigit),
                let portNumber = UInt16(port)
            {
                result.port = String(portNumber)
            }
        }

        // Wait: preserve username/password when type == .url and baseURL gave them.
        if type == .url {
            if result.protocol == nil { result.protocol = "" }
            if result.username == nil { result.username = "" }
            if result.password == nil { result.password = "" }
            if result.hostname == nil { result.hostname = "" }
            if result.port == nil { result.port = "" }
            if result.pathname == nil { result.pathname = "" }
            if result.search == nil { result.search = "" }
            if result.hash == nil { result.hash = "" }
        }

        return result
    }

    static func stripTrailingColon(_ value: String) -> String {
        value.hasSuffix(":") ? String(value.dropLast()) : value
    }

    /// Checks whether a pathname pattern string looks like a non-empty IPv6 hostname pattern.
    static func hostnameLooksLikeIPv6(_ value: String) -> Bool {
        if value.hasPrefix("[") { return true }
        if value.hasPrefix("{[") || value.hasPrefix("\\[") { return true }
        return false
    }
}
