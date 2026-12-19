import DOM

/// A streaming-friendly HTML tokenizer and tree builder for document parsing.
///
/// This implementation keeps the lexical state and DOM mutation policy in one
/// small module for the first milestone. Its public output is a DOM document,
/// while the token model stays private so it can be expanded without exposing
/// parser internals to layout or JavaScript.
public enum HTMLParser {
    public static func parse(
        _ source: String,
        scriptingEnabled: Bool = true,
        allowDeclarativeShadowRoots: Bool = true
    ) -> Node {
        var tokenizer = Tokenizer(source, scriptingEnabled: scriptingEnabled, trackLocations: true)
        return Builder(
            scriptingEnabled: scriptingEnabled,
            allowDeclarativeShadowRoots: allowDeclarativeShadowRoots
        ).build(tokenizer.tokens())
    }

    package static func parseInert(
        _ source: String,
        fragmentContext: Node? = nil,
        allowDeclarativeShadowRoots: Bool = false
    ) -> Node {
        let target = fragmentContext?.templateContents ?? fragmentContext
        let scripting = target?.nodeDocument?.documentWindow != nil
        var tokenizer = Tokenizer(source, scriptingEnabled: scripting)
        let builder = Builder(
            scriptingEnabled: scripting,
            fragmentContext: fragmentContext,
            allowDeclarativeShadowRoots: allowDeclarativeShadowRoots
        )
        tokenizer.parseInert(into: builder, context: fragmentContext)
        return builder.finish()
    }
}

enum Token {
    case startTag(name: String, attributes: AttributeList, selfClosing: Bool, start: (Int, Int)?)
    case endTag(name: String)
    case doctype(name: String, identifiers: Node.DoctypeIdentifiers?, forceQuirks: Bool)
    case text(String)
    case comment(String)
}

struct Tokenizer {
    private var input: [Character]
    private let scriptingEnabled: Bool
    private var position = 0
    private var rawTextTag: String?

    private var locationIndex = 0
    private var location = (line: 1, column: 1)
    private let trackLocations: Bool

    init(_ source: String, scriptingEnabled: Bool, trackLocations: Bool = false) {
        self.trackLocations = trackLocations
        input = Array(source)
        self.scriptingEnabled = scriptingEnabled
    }

    /// Stop before tokenizing past a script. Its writes may supply part of
    /// the very next token, including the beginning of a tag or reference.
    mutating func feed(_ source: String, final: Bool, emit: ([Token]) -> Tokenizer) {
        input.append(contentsOf: source)
        while true {
            let batch = tokens(final: final, pauseAtScript: true)
            let nested = emit(batch)
            guard case .endTag("script") = batch.last else { break }
            rawTextTag = nested.rawTextTag
            if !nested.input.isEmpty { input.insert(contentsOf: nested.input, at: position) }
        }
        input.removeFirst(position)
        position = 0
    }

    private var incomplete = false

    mutating func tokens(final: Bool = true, pauseAtScript: Bool = false, limit: Int = .max) -> [Token] {
        var result: [Token] = []
        while position < input.count, result.count < limit {
            let start = position
            let count = result.count
            incomplete = false
            if let rawTextTag {
                consumeRawText(for: rawTextTag, into: &result)
                if !final, position == input.count {
                    self.rawTextTag = rawTextTag
                    result.removeSubrange(count...)
                    position = start
                    break
                }
                continue
            }

            if !final, input[position] == "<", position + 1 == input.count { break }
            if hasPrefix("<!--") {
                result.append(.comment(consumeComment()))
            } else if hasPrefixCaseInsensitive("<!doctype") {
                result.append(consumeDoctype())
            } else if hasPrefix("<?") {
                result.append(.comment(consumeBogusComment()))
            } else if hasPrefix("<!") {
                _ = consume(upTo: ">")
                if position < input.count { position += 1 } else { incomplete = true }
            } else if hasPrefix("</") {
                consumeEndTag(into: &result)
                if pauseAtScript, !incomplete, case .endTag("script") = result.last { break }
            } else if input[position] == "<", position + 1 < input.count, isTagStart(input[position + 1]) {
                consumeStartTag(into: &result)
            } else {
                // A less-than sign that cannot open markup is literal text.
                position += 1
                while position < input.count, input[position] != "<" { position += 1 }
                if !final, position == input.count, let amp = input[start...].lastIndex(of: "&"),
                    input[(amp + 1)...].allSatisfy(Self.isReferenceCharacter)
                {
                    position = amp
                    incomplete = true
                }
                if position > start {
                    result.append(.text(decodeCharacterReferences(in: String(input[start..<position]))))
                }
                if incomplete { break }
            }
            if !final, incomplete {
                result.removeSubrange(count...)
                position = start
                rawTextTag = nil
                break
            }
        }
        return result
    }

    private func isTextElement(_ tag: String) -> Bool {
        switch tag {
        case "title", "textarea", "script", "style", "xmp", "iframe", "noembed", "noframes", "plaintext":
            return true
        case "noscript": return scriptingEnabled
        default: return false
        }
    }

    mutating func parseInert(into builder: Builder, context: Node?) {
        // HTML §13.4. The context's start tag was never emitted, so even a
        // matching end tag is data. Only RCDATA resolves character references.
        if let context, context.namespace == .html, isTextElement(context.tag) {
            let value = String(input)
            let rcdata = context.tag == "title" || context.tag == "textarea"
            builder.consume(.text(rcdata ? decodeCharacterReferences(in: value) : value))
            return
        }
        // Let tree construction select the namespace before entering a text
        // mode. For example an SVG title accepts child elements.
        while let token = tokens(limit: 1).first {
            builder.consume(token)
            if case .startTag(let name, _, _, _) = token, isTextElement(name) {
                rawTextTag = builder.current.namespace == .html && builder.current.tag == name ? name : nil
            }
        }
    }

    private mutating func consumeRawText(for tag: String, into tokens: inout [Token]) {
        if tag == "plaintext" {
            let value = String(input[position...])
            position = input.count
            if !value.isEmpty { tokens.append(.text(value)) }
            rawTextTag = nil
            return
        }

        if tag == "script" {
            consumeScriptData(into: &tokens)
            return
        }

        let closingPrefix = "</" + tag
        var end = position
        while end < input.count, !hasAppropriateRawTextEndTag(closingPrefix, at: end) {
            end += 1
        }
        let value = String(input[position..<end])
        if !value.isEmpty {
            // RCDATA decodes references. RAWTEXT and script data preserve them.
            tokens.append(
                .text(tag == "title" || tag == "textarea" ? decodeCharacterReferences(in: value) : value)
            )
        }
        position = end
        rawTextTag = nil
    }

    private mutating func consumeScriptData(into tokens: inout [Token]) {
        let closingPrefix = "</script"
        let openingPrefix = "<script"
        var cursor = position
        var escaped = false
        var doubleEscaped = false

        while cursor < input.count {
            if !doubleEscaped, hasPrefix("<!--", at: cursor) {
                escaped = true
                cursor += 4
                continue
            }
            if !doubleEscaped, escaped, hasPrefix("-->", at: cursor) {
                escaped = false
                cursor += 3
                continue
            }
            if escaped, !doubleEscaped, hasAppropriateRawTextEndTag(openingPrefix, at: cursor) {
                doubleEscaped = true
                cursor += openingPrefix.count
                continue
            }
            if doubleEscaped, hasAppropriateRawTextEndTag(closingPrefix, at: cursor) {
                // In double-escaped script data, this closes the escape rather
                // than the element. Preserve it as character data.
                doubleEscaped = false
                cursor += closingPrefix.count
                continue
            }
            if !doubleEscaped, hasAppropriateRawTextEndTag(closingPrefix, at: cursor) {
                let value = String(input[position..<cursor])
                if !value.isEmpty { tokens.append(.text(value)) }
                position = cursor
                rawTextTag = nil
                return
            }
            cursor += 1
        }

        let value = String(input[position..<cursor])
        if !value.isEmpty { tokens.append(.text(value)) }
        position = cursor
        rawTextTag = nil
    }

    private mutating func consumeDoctype() -> Token {
        position += "<!doctype".count
        skipWhitespace()
        let start = position
        while position < input.count, !input[position].isWhitespace, input[position] != ">" { position += 1 }
        let name = String(input[start..<position]).asciiLowercased
        var identifiers: Node.DoctypeIdentifiers?
        var forceQuirks = name.isEmpty
        skipWhitespace()
        if hasPrefixCaseInsensitive("public") || hasPrefixCaseInsensitive("system") {
            let isPublic = hasPrefixCaseInsensitive("public")
            position += 6
            let first = doctypeIdentifier()
            let second = isPublic ? doctypeIdentifier() : nil
            identifiers = .init(
                publicID: isPublic ? first ?? "" : "",
                systemID: (isPublic ? second : first) ?? ""
            )
            forceQuirks = forceQuirks || first == nil
        }
        if !hasPrefix(">") { forceQuirks = true }
        _ = consume(upTo: ">")
        if position < input.count { position += 1 } else { incomplete = true }
        return .doctype(name: name, identifiers: identifiers, forceQuirks: forceQuirks)
    }

    private mutating func doctypeIdentifier() -> String? {
        skipWhitespace()
        guard position < input.count, input[position] == "\"" || input[position] == "'" else { return nil }
        let quote = input[position]
        position += 1
        let start = position
        while position < input.count, input[position] != quote, input[position] != ">" { position += 1 }
        guard position < input.count, input[position] == quote else { return nil }
        let value = String(input[start..<position])
        position += 1
        skipWhitespace()
        return value
    }

    private mutating func consumeComment() -> String {
        position += 4
        let start = position
        while position < input.count {
            if hasPrefix("-->") {
                let comment = String(input[start..<position])
                position += 3
                return comment
            }
            if hasPrefix("--!>") {
                let comment = String(input[start..<position])
                position += 4
                return comment
            }
            // The HTML tokenizer's abrupt-closing-of-empty-comment recovery.
            if hasPrefix("->") || hasPrefix(">"), position == start {
                position += hasPrefix("->") ? 2 : 1
                return ""
            }
            position += 1
        }
        incomplete = true
        return String(input[start..<position])
    }

    private mutating func consumeBogusComment() -> String {
        // The `?` is part of the bogus comment's data for a processing
        // instruction in HTML syntax.
        position += 1
        let comment = consume(upTo: ">")
        if position < input.count { position += 1 } else { incomplete = true }
        return comment
    }

    private mutating func consumeEndTag(into tokens: inout [Token]) {
        position += 2
        skipWhitespace()
        let name = consumeName().lowercased()
        consumeMarkupRemainder()
        if !incomplete, !name.isEmpty { tokens.append(.endTag(name: name)) }
    }

    private mutating func consumeStartTag(into tokens: inout [Token]) {
        position += 1
        let name = consumeName().lowercased()
        var attributes = AttributeList()
        var selfClosing = false
        incomplete = true

        while position < input.count {
            skipWhitespace()
            guard position < input.count else { break }
            if input[position] == ">" {
                incomplete = false
                position += 1
                break
            }
            if input[position] == "/" {
                position += 1
                skipWhitespace()
                if position < input.count, input[position] == ">" {
                    incomplete = false
                    selfClosing = true
                    position += 1
                    break
                }
            }

            guard position < input.count else { break }
            let attributeName = consumeAttributeName().asciiLowercased
            guard !attributeName.isEmpty else {
                position += 1
                continue
            }
            skipWhitespace()
            var value = ""
            if position < input.count, input[position] == "=" {
                position += 1
                skipWhitespace()
                value = decodeCharacterReferences(in: consumeAttributeValue(), inAttribute: true)
            }
            // First attribute wins, as required for duplicate HTML attributes.
            if attributes[attributeName] == nil {
                attributes[attributeName] = value
            } else {
                attributes.hadDuplicateAttribute = true
            }
        }

        guard !incomplete, !name.isEmpty else { return }
        var start: (Int, Int)?
        if trackLocations, name == "script" || name == "style" {
            for character in input[locationIndex..<position] {
                if character == "\n" || character == "\r" || character == "\r\n" {
                    location = (location.line + 1, 1)
                } else {
                    location.column += character.utf16.count
                }
            }
            locationIndex = position
            start = location
        }
        tokens.append(.startTag(name: name, attributes: attributes, selfClosing: selfClosing, start: start))
        if !selfClosing, isTextElement(name) {
            rawTextTag = name
        }
    }

    private mutating func consume(upTo terminator: String) -> String {
        let start = position
        while position < input.count, !hasPrefix(terminator) { position += 1 }
        return String(input[start..<position])
    }

    private mutating func consumeName() -> String {
        let start = position
        while position < input.count, isNameCharacter(input[position]) { position += 1 }
        return String(input[start..<position])
    }

    private mutating func consumeAttributeName() -> String {
        let start = position
        while position < input.count {
            let character = input[position]
            if character.isWhitespace || character == "=" || character == "/" || character == ">" { break }
            position += 1
        }
        return String(input[start..<position])
    }

    private mutating func consumeAttributeValue() -> String {
        guard position < input.count else { return "" }
        if input[position] == "\"" || input[position] == "'" {
            let quote = input[position]
            position += 1
            let start = position
            while position < input.count, input[position] != quote { position += 1 }
            let value = String(input[start..<position])
            if position < input.count { position += 1 }
            return value
        }
        let start = position
        while position < input.count, !input[position].isWhitespace, input[position] != ">" { position += 1 }
        return String(input[start..<position])
    }

    private mutating func consumeMarkupRemainder() {
        var quote: Character?
        while position < input.count {
            let character = input[position]
            if let activeQuote = quote {
                if character == activeQuote { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == ">" {
                position += 1
                return
            }
            position += 1
        }
        incomplete = true
    }

    private mutating func skipWhitespace() {
        while position < input.count, input[position].isWhitespace { position += 1 }
    }

    private func hasPrefix(_ prefix: String, at offset: Int? = nil) -> Bool {
        var index = offset ?? position
        for expected in prefix {
            guard index < input.count, input[index] == expected else { return false }
            index += 1
        }
        return true
    }

    private func hasPrefixCaseInsensitive(_ prefix: String, at offset: Int? = nil) -> Bool {
        var index = offset ?? position
        for expected in prefix.unicodeScalars {
            guard index < input.count, input[index].unicodeScalars.count == 1,
                let actual = input[index].unicodeScalars.first
            else { return false }
            let lowercased = (65...90).contains(actual.value) ? actual.value + 32 : actual.value
            let expectedLower = (65...90).contains(expected.value) ? expected.value + 32 : expected.value
            guard lowercased == expectedLower else { return false }
            index += 1
        }
        return true
    }

    private func hasAppropriateRawTextEndTag(_ prefix: String, at offset: Int) -> Bool {
        guard hasPrefixCaseInsensitive(prefix, at: offset) else { return false }
        let next = offset + prefix.count
        guard next < input.count else { return false }
        return input[next].isWhitespace || input[next] == "/" || input[next] == ">"
    }

    private static func isReferenceCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "#")
    }

    private func isTagStart(_ character: Character) -> Bool {
        character.isASCII && character.isLetter
    }

    private func isNameCharacter(_ character: Character) -> Bool {
        character.isASCII
            && (character.isLetter || character.isNumber || character == "-" || character == ":")
    }

    private static let longestEntity = NamedEntities.values.keys.lazy.map(\.utf8.count).max() ?? 0

    private func decodeCharacterReferences(in value: String, inAttribute: Bool = false) -> String {
        let characters = Array(value)
        var result = ""
        var index = 0
        while index < characters.count {
            guard characters[index] == "&" else {
                result.append(characters[index])
                index += 1
                continue
            }
            let start = index + 1
            if start < characters.count, characters[start] == "#" {
                let decoded = decodeNumericReference(characters, start: start)
                if let decoded {
                    result.append(decoded.value)
                    index = decoded.nextIndex
                    continue
                }
            }
            var end = start
            while end < characters.count, characters[end].isASCII,
                characters[end].isLetter || characters[end].isNumber
            { end += 1 }
            if end > start {
                var matched: (String, Int)?
                // The complete name, including a semicolon when present, wins.
                for candidateEnd in stride(
                    from: min(
                        end + (end < characters.count && characters[end] == ";" ? 1 : 0),
                        start + Self.longestEntity
                    ),
                    through: start + 1,
                    by: -1
                ) {
                    let name = String(characters[start..<candidateEnd])
                    if let replacement = NamedEntities.values[name] {
                        matched = (replacement, candidateEnd)
                        break
                    }
                }
                if let matched {
                    let hasSemicolon = matched.1 > start && characters[matched.1 - 1] == ";"
                    let nextIsAmbiguous =
                        matched.1 < characters.count
                        && (characters[matched.1].isASCII
                            && (characters[matched.1].isLetter || characters[matched.1].isNumber
                                || characters[matched.1] == "="))
                    if hasSemicolon || !inAttribute || !nextIsAmbiguous {
                        result += matched.0
                        index = matched.1
                        continue
                    }
                }
            }
            result.append("&")
            index += 1
        }
        return result
    }

    private func decodeNumericReference(_ characters: [Character], start: Int) -> (
        value: String, nextIndex: Int
    )? {
        var index = start + 1
        var radix = 10
        if index < characters.count, characters[index] == "x" || characters[index] == "X" {
            radix = 16
            index += 1
        }
        let digitsStart = index
        while index < characters.count, characters[index].isASCII,
            characters[index].isNumber || (radix == 16 && characters[index].isHexDigit)
        {
            index += 1
        }
        guard index > digitsStart else { return nil }
        var scalarValue: UInt64 = 0
        var overflowed = false
        for character in characters[digitsStart..<index] {
            guard let digit = character.hexDigitValue else { return nil }
            if scalarValue > (UInt64.max - UInt64(digit)) / UInt64(radix) {
                overflowed = true
                continue
            }
            scalarValue = scalarValue * UInt64(radix) + UInt64(digit)
        }
        if index < characters.count, characters[index] == ";" { index += 1 }
        let normalized: UInt32
        switch scalarValue {
        case 0, 0xD800...0xDFFF, 0x110000...:
            normalized = 0xFFFD
        case 0x80: normalized = 0x20AC
        case 0x82: normalized = 0x201A
        case 0x83: normalized = 0x0192
        case 0x84: normalized = 0x201E
        case 0x85: normalized = 0x2026
        case 0x86: normalized = 0x2020
        case 0x87: normalized = 0x2021
        case 0x88: normalized = 0x02C6
        case 0x89: normalized = 0x2030
        case 0x8A: normalized = 0x0160
        case 0x8B: normalized = 0x2039
        case 0x8C: normalized = 0x0152
        case 0x8E: normalized = 0x017D
        case 0x91: normalized = 0x2018
        case 0x92: normalized = 0x2019
        case 0x93: normalized = 0x201C
        case 0x94: normalized = 0x201D
        case 0x95: normalized = 0x2022
        case 0x96: normalized = 0x2013
        case 0x97: normalized = 0x2014
        case 0x98: normalized = 0x02DC
        case 0x99: normalized = 0x2122
        case 0x9A: normalized = 0x0161
        case 0x9B: normalized = 0x203A
        case 0x9C: normalized = 0x0153
        case 0x9E: normalized = 0x017E
        case 0x9F: normalized = 0x0178
        default: normalized = overflowed ? 0xFFFD : UInt32(scalarValue)
        }
        guard let scalar = UnicodeScalar(normalized) else { return ("�", index) }
        return (String(Character(scalar)), index)
    }
}

final class Builder {
    private struct TemplateRoot {
        let stackIndex: Int
        let isInert: Bool
    }

    private let scriptingEnabled: Bool
    private let allowDeclarativeShadowRoots: Bool
    private let document: Node
    private let fragmentContext: Node?
    private var initial = true
    private let insertion: InsertionPoint?
    private var stack: [Node]
    /// Template fragments and declarative shadow roots are insertion targets and
    /// boundaries for all open-element searches.
    private var templateRoots: [TemplateRoot] = []
    private var inertTemplateDepth = 0
    private var scope: ArraySlice<Node> { stack[(templateRoots.last?.stackIndex ?? 0)...] }
    private var html: Node?
    private var head: Node?
    private var body: Node?
    private let voidElements: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source",
        "track", "wbr",
    ]
    private let headElements: Set<String> = [
        "base", "basefont", "bgsound", "link", "meta", "noframes", "noscript", "script", "style", "title",
    ]
    private let blockElements: Set<String> = [
        "address", "article", "aside", "blockquote", "center", "details", "dialog", "dir", "div", "dl",
        "fieldset", "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header",
        "hgroup", "hr", "listing", "main", "menu", "nav", "ol", "p", "pre", "section", "summary", "table",
        "ul",
    ]
    private let formattingElements: Set<String> = [
        "a", "b", "big", "code", "em", "font", "i", "s", "small", "strike", "strong", "tt", "u",
    ]
    private let fosterParentedElements: Set<String> = [
        "a", "b", "big", "code", "em", "font", "i", "s", "small", "span", "strike", "strong", "tt", "u",
    ]

    init(
        scriptingEnabled: Bool,
        fragmentContext: Node? = nil,
        allowDeclarativeShadowRoots: Bool = false
    ) {
        self.scriptingEnabled = scriptingEnabled
        self.allowDeclarativeShadowRoots = allowDeclarativeShadowRoots
        self.fragmentContext = fragmentContext
        if let context = fragmentContext {
            // Redirect insertions at the artificial root to a detached fragment.
            // The real context participates in mode selection, never stack pops.
            document = Node.documentFragment()
            document.ownerDocument = (context.templateContents ?? context).nodeDocument
            initial = false
            html = document
            if context.namespace != .html || context.tag != "html" { body = document }
        } else {
            document = Node(tag: "#document")
            document.quirksMode = true
        }
        insertion = nil
        stack = [document]
    }

    init(insertion: InsertionPoint, ancestors: [Node]) {
        fragmentContext = nil
        initial = false
        self.insertion = insertion
        scriptingEnabled = true
        allowDeclarativeShadowRoots = true
        stack = ancestors
        document = ancestors[0]
        html = ancestors.first { $0.tag == "html" }
        head = html?.children.first { $0.tag == "head" }
        body = ancestors.first { $0.tag == "body" }
    }

    func build(_ tokens: [Token]) -> Node {
        for token in tokens { consume(token) }
        return finish()
    }

    func finish() -> Node {
        ensureBody()
        return document
    }

    func consume(_ token: Token) {
        // HTML initial insertion mode. Only comments and HTML spaces can precede a doctype.
        if initial {
            switch token {
            case .comment: break
            case .text(let text) where text.utf8.allSatisfy({ [9, 10, 12, 13, 32].contains($0) }): return
            case .doctype(let name, let identifiers, let forceQuirks):
                initial = false
                document.quirksMode = forceQuirks || name != "html"
                let node = makeNode(tag: "#doctype", data: name)
                node.doctypeIdentifiers = identifiers
                document.append(node)
                return
            default: initial = false
            }
        }
        switch token {
        case .doctype: break
        case .startTag(let name, let attributes, let selfClosing, let sourceStart):
            let closesItself = selfClosing && (fragmentContext == nil || namespaceForStartTag(name) != .html)
            start(name, attributes, closesItself)
            if let sourceStart, current.tag == name { current.sourceStart = sourceStart }
        case .endTag(let name):
            let closed = current
            end(name)
            if inertTemplateDepth == 0, closed.tag == name, name == "script" || name == "style" {
                insertion?.completed(closed)
            }
        case .text(let value): text(value)
        case .comment(let value): append(makeNode(tag: "#comment", data: value), to: current)
        }
    }

    private func makeNode(
        tag: String,
        namespace: NodeNamespace = .html,
        attributes: AttributeList = AttributeList(),
        data: String = ""
    ) -> Node {
        let node = Node(tag: tag, namespace: namespace, attributes: attributes, data: data)
        if tag == "script" && namespace == .html {
            node.scriptState = scriptingEnabled && fragmentContext == nil ? .parserInserted : .started
        }
        return node
    }

    private func copyFormattingElement(_ source: Node) -> Node {
        let copy = makeNode(tag: source.tag, namespace: source.namespace, attributes: source.attributeList)
        copy.prefix = source.prefix
        return copy
    }

    private func append(_ node: Node, to parent: Node) {
        if let index = insertion?.index(in: parent) {
            _ = try? parent.insertChildren([node], at: .before(parent.children[index]))
        } else {
            parent.append(node)
        }
        if inertTemplateDepth == 0, node.tag == "meta" || node.tag == "link" { insertion?.completed(node) }
    }

    var current: Node { stack.last ?? document }
    private var adjustedCurrent: Node {
        if stack.count == 1, let fragmentContext { return fragmentContext }
        return current
    }

    private func start(_ name: String, _ attributes: AttributeList, _ selfClosing: Bool) {
        if fragmentContext != nil, body === document, name == "html" || name == "head" || name == "body" {
            return
        }
        if name == "template", namespaceForStartTag(name) == .html {
            let parent = templateRoots.isEmpty && body == nil ? ensureHead() : current
            if let shadow = attachDeclarativeShadowRoot(to: parent, attributes: attributes) {
                templateRoots.append(TemplateRoot(stackIndex: stack.count, isInert: false))
                stack.append(shadow)
                return
            }
            let node = makeNode(tag: name, attributes: attributes)
            append(node, to: parent)
            guard let contents = node.templateContents else { return }
            templateRoots.append(TemplateRoot(stackIndex: stack.count, isInert: true))
            inertTemplateDepth += 1
            stack.append(contents)
            return
        }
        if !templateRoots.isEmpty, name == "html" || name == "head" || name == "body" { return }
        if name == "html" {
            if let html {
                html.attributeList.mergeMissing(attributes)
            } else {
                let node = makeNode(tag: name, attributes: attributes)
                document.append(node)
                html = node
                stack = [document, node]
            }
            return
        }
        if name == "head" {
            let parent = ensureHTML()
            if let head {
                if !stack.contains(where: { $0 === head }) { stack.append(head) }
            } else {
                let node = makeNode(tag: name, attributes: attributes)
                parent.append(node)
                head = node
                stack.append(node)
            }
            return
        }
        if name == "body" {
            if let body {
                body.attributeList.mergeMissing(attributes)
            } else {
                ensureBody().attributeList = attributes
            }
            return
        }
        if templateRoots.isEmpty, headElements.contains(name), body == nil {
            let node = makeNode(tag: name, attributes: attributes)
            append(node, to: ensureHead())
            if !voidElements.contains(name), !selfClosing {
                stack = [document, ensureHTML(), ensureHead(), node]
            }
            return
        }
        if !scriptingEnabled, body == nil, current.tag == "noscript" {
            let node = makeNode(tag: name, attributes: attributes)
            append(node, to: current)
            if !voidElements.contains(name), !selfClosing {
                stack.append(node)
            }
            return
        }
        if templateRoots.isEmpty { ensureBody() }

        if shouldExitForeignContent(for: name) {
            popForeignContent(for: name)
        }

        if name == "table", shouldCloseTableForNewTable {
            // A table start tag in table context closes the active table before
            // creating its sibling. This also handles a select opened from a
            // table through the parser's foster-parenting path.
            closeActiveTable()
        }
        if name == "select", isInTableContext {
            let node = makeNode(tag: name, attributes: attributes)
            fosterAppend(node)
            if !selfClosing { stack.append(node) }
            return
        }
        if ["math", "svg"].contains(name), isInTableContext {
            let node = makeElement(name, attributes: attributes)
            fosterAppend(node)
            if !selfClosing { stack.append(node) }
            return
        }
        if fosterParentedElements.contains(name), isInTableContext {
            let node = makeElement(name, attributes: attributes)
            fosterAppend(node)
            if !selfClosing { stack.append(node) }
            return
        }
        if (name == "caption" && hasTableAncestorAboveCurrent)
            || (["tr", "td", "th"].contains(name) && hasSelectOrOptionAboveTable)
        {
            popToTable()
        }
        if name == "caption", current.tag == "table" {
            let node = makeNode(tag: name, attributes: attributes)
            append(node, to: current)
            if !selfClosing { stack.append(node) }
            return
        }
        closeForStartTag(name)
        if name == "col", adjustedCurrent.tag == "table" {
            let group = makeNode(tag: "colgroup")
            append(group, to: current)
            stack.append(group)
        }
        if name == "td" || name == "th" {
            ensureTableRow()
        }
        if name == "tr", adjustedCurrent.tag == "table" {
            let section = makeNode(tag: "tbody")
            append(section, to: current)
            stack.append(section)
        }
        let node = makeElement(name, attributes: attributes)
        append(node, to: current)
        if !voidElements.contains(name), !selfClosing {
            stack.append(node)
        }
    }

    /// HTML §13.2.6.4.4. Attach a declarative shadow root directly on the
    /// `<template>` start tag when enabled and the host accepts a shadow tree.
    private func attachDeclarativeShadowRoot(to host: Node, attributes: AttributeList) -> Node? {
        guard allowDeclarativeShadowRoots else { return nil }
        guard let rawMode = attributes["shadowrootmode"]?.asciiLowercased,
            let mode = ShadowRootOptions.Mode(rawValue: rawMode)
        else { return nil }
        // In the fragment case a top-level template never attaches a shadow root
        // to the fragment context element (hostIsRoot).
        if fragmentContext != nil, host === document { return nil }
        if host === document || host === html { return nil }
        var options = ShadowRootOptions(mode: mode)
        options.delegatesFocus = attributes["shadowrootdelegatesfocus"] != nil
        options.serializable = attributes["shadowrootserializable"] != nil
        options.clonable = attributes["shadowrootclonable"] != nil
        if attributes["shadowrootslotassignment"]?.asciiLowercased == "manual" {
            options.slotAssignment = .manual
        }
        options.declarative = true
        return host.attachShadow(options)
    }

    private func end(_ name: String) {
        if name == "template", !scope.contains(where: { $0.tag == "template" }),
            let root = templateRoots.popLast()
        {
            if root.isInert { inertTemplateDepth -= 1 }
            stack.removeSubrange(root.stackIndex...)
            return
        }
        if name == "body" || name == "html", tableIndex != nil {
            return
        }
        if formattingElements.contains(name), let index = scope.lastIndex(where: { $0.tag == name }) {
            adoptFormattingElement(at: index)
            return
        }
        closeThrough(name)
    }

    private func text(_ value: String) {
        guard !value.isEmpty else { return }
        // The tokenizer coalesces character tokens. Only the initial HTML spaces
        // belong to the old insertion mode when text starts an implied body.
        if body == nil, current === document || current === html || current === head {
            let scalars = value.unicodeScalars
            let spaces = scalars.prefix { [9, 10, 12, 13, 32].contains($0.value) }
            if head != nil, !spaces.isEmpty { appendText(String(spaces)) }
            guard spaces.endIndex != scalars.endIndex else { return }
            ensureBody()
            appendText(String(scalars[spaces.endIndex...]))
            return
        }
        if isInTableContext, !value.allSatisfy(\.isWhitespace) {
            fosterText(value)
            return
        }
        appendText(value)
    }

    private func appendText(_ value: String) {
        let index = insertion?.index(in: current) ?? current.children.count
        if index > 0, current.children[index - 1].tag == "#text" {
            current.children[index - 1].data += value
        } else {
            append(makeNode(tag: "#text", data: value), to: current)
        }
    }

    private func closeForStartTag(_ name: String) {
        if blockElements.contains(name) { closeInScope(["p"], before: ["table", "td", "th", "button"]) }
        if name == "li" { closeInScope(["li"], before: ["ul", "ol", "table"]) }
        if name == "dt" || name == "dd" { closeInScope(["dt", "dd"], before: ["dl"]) }
        if ["tbody", "thead", "tfoot"].contains(name) {
            closeInScope(["thead", "tbody", "tfoot"], before: ["table"])
        }
        if name == "tr" { closeInScope(["tr"], before: ["table"]) }
        if name == "td" || name == "th" {
            closeInScope(["td", "th"], before: ["tr", "table"])
        }
        if name == "option" || name == "optgroup" {
            if current.tag == "option" { stack.removeLast() }
            if name == "optgroup", current.tag == "optgroup",
                fragmentContext?.tag == "select" || scope.contains(where: { $0.tag == "select" })
            {
                stack.removeLast()
            }
        }
    }

    private func closeInScope(_ tags: Set<String>, before boundaries: Set<String>) {
        for index in scope.indices.reversed() {
            let name = stack[index].tag
            if boundaries.contains(name) { return }
            if tags.contains(name) {
                stack.removeSubrange(index...)
                return
            }
        }
    }

    private func closeThrough(_ tag: String) {
        guard let index = scope.lastIndex(where: { $0.tag == tag }) else { return }
        stack.removeSubrange(index..<stack.count)
        if stack.isEmpty { stack = [document] }
    }

    /// A focused subset of the adoption-agency behavior. It handles the
    /// common malformed case where an inline formatting element crosses a
    /// paragraph, button, or another formatting element. The implementation
    /// deliberately keeps the tree mutation local to the HTML layer.
    private func adoptFormattingElement(at formattingIndex: Int) {
        let formatting = stack[formattingIndex]
        guard let parent = formatting.parent else {
            closeThrough(formatting.tag)
            return
        }
        let afterFormatting = Array(stack[stack.index(after: formattingIndex)..<stack.endIndex])
        guard !afterFormatting.isEmpty else {
            stack.removeSubrange(formattingIndex..<stack.endIndex)
            return
        }

        if let block = afterFormatting.first(where: { blockElements.contains($0.tag) || $0.tag == "button" })
        {
            move(block, after: formatting, in: parent)
            let clone = copyFormattingElement(formatting)
            let previousChildren = block.children
            block.children.removeAll(keepingCapacity: true)
            block.append(clone)
            for child in previousChildren { clone.append(child) }
            guard let blockIndex = stack.firstIndex(where: { $0 === block }) else { return }
            stack.removeSubrange(formattingIndex..<blockIndex)
            return
        }

        stack.removeSubrange(formattingIndex..<stack.endIndex)
        var insertionParent = parent
        var rebuiltStack: [Node] = []
        for node in afterFormatting where formattingElements.contains(node.tag) {
            let clone = copyFormattingElement(node)
            insertionParent.append(clone)
            insertionParent = clone
            rebuiltStack.append(clone)
        }
        stack.append(contentsOf: rebuiltStack)
    }

    private func move(_ node: Node, after reference: Node, in parent: Node) {
        node.parent?.children.removeAll { $0 === node }
        guard let referenceIndex = parent.children.firstIndex(where: { $0 === reference }) else {
            parent.append(node)
            return
        }
        node.parent = parent
        parent.children.insert(node, at: parent.children.index(after: referenceIndex))
    }

    private var tableIndex: Int? {
        scope.lastIndex(where: { $0.tag == "table" })
    }

    /// The in-table insertion modes do not apply inside a cell or caption.
    private var isInTableContext: Bool {
        guard current.namespace == .html, let tableIndex else { return false }
        let descendants = stack[stack.index(after: tableIndex)..<stack.endIndex]
        return !descendants.contains { ["caption", "select", "td", "th"].contains($0.tag) }
    }

    private var shouldCloseTableForNewTable: Bool {
        guard let tableIndex else { return false }
        let tableAndDescendants = stack[tableIndex..<stack.endIndex]
        return isInTableContext || tableAndDescendants.contains { ["option", "select"].contains($0.tag) }
    }

    private var hasTableAncestorAboveCurrent: Bool {
        guard let tableIndex else { return false }
        return tableIndex < stack.index(before: stack.endIndex)
    }

    private var hasSelectOrOptionAboveTable: Bool {
        guard let tableIndex else { return false }
        return stack[stack.index(after: tableIndex)..<stack.endIndex]
            .contains { ["option", "select"].contains($0.tag) }
    }

    private func popToTable() {
        guard let tableIndex else { return }
        stack.removeSubrange(stack.index(after: tableIndex)..<stack.endIndex)
    }

    private func closeActiveTable() {
        guard let tableIndex else { return }
        stack.removeSubrange(tableIndex..<stack.endIndex)
        if stack.isEmpty { stack = [document] }
    }

    private func fosterAppend(_ node: Node) {
        guard let tableIndex, let parent = stack[tableIndex].parent,
            let insertionIndex = parent.children.firstIndex(where: { $0 === stack[tableIndex] })
        else {
            append(node, to: current)
            return
        }
        node.parent = parent
        parent.children.insert(node, at: insertionIndex)
    }

    private func fosterText(_ value: String) {
        guard let tableIndex, let parent = stack[tableIndex].parent,
            let insertionIndex = parent.children.firstIndex(where: { $0 === stack[tableIndex] })
        else {
            append(makeNode(tag: "#text", data: value), to: current)
            return
        }
        if insertionIndex > 0, parent.children[insertionIndex - 1].tag == "#text" {
            parent.children[insertionIndex - 1].data += value
            return
        }
        let node = makeNode(tag: "#text", data: value)
        node.parent = parent
        parent.children.insert(node, at: insertionIndex)
    }

    private func makeElement(_ tag: String, attributes: AttributeList) -> Node {
        let namespace = namespaceForStartTag(tag)
        let adjusted = namespace == .html ? attributes : attributes.adjustingForeignAttributes(in: namespace)
        return makeNode(tag: tag, namespace: namespace, attributes: adjusted)
    }

    private func namespaceForStartTag(_ tag: String) -> NodeNamespace {
        if tag == "svg" { return .svg }
        if tag == "math" { return .mathML }
        let parent = adjustedCurrent
        if isHTMLIntegrationPoint(parent, for: tag) || shouldExitForeignContent(for: tag) { return .html }
        return parent.namespace
    }

    private func isHTMLIntegrationPoint(_ node: Node, for tag: String) -> Bool {
        switch node.namespace {
        case .svg:
            return ["desc", "foreignObject", "foreignobject", "title"].contains(node.tag)
        case .mathML:
            if node.tag == "annotation-xml", let encoding = node["encoding"]?.asciiLowercased {
                return encoding == "text/html" || encoding == "application/xhtml+xml"
            }
            return ["mi", "mo", "mn", "ms", "mtext"].contains(node.tag) && tag != "mglyph"
                && tag != "malignmark"
        default: return false
        }
    }

    private func shouldExitForeignContent(for tag: String) -> Bool {
        guard adjustedCurrent.namespace != .html, !isHTMLIntegrationPoint(adjustedCurrent, for: tag) else {
            return false
        }
        return [
            "b", "big", "blockquote", "body", "br", "center", "code", "dd", "div", "dl", "dt", "em", "embed",
            "h1", "h2", "h3", "h4", "h5", "h6", "head", "hr", "i", "img", "li", "listing", "menu", "meta",
            "nobr", "ol", "p", "pre", "ruby", "s", "small", "span", "strong", "strike", "sub", "sup", "table",
            "td", "th", "tr", "tt", "u", "ul", "var",
        ].contains(tag)
    }

    private func popForeignContent(for tag: String) {
        while stack.count > 1, current.namespace != .html, !isHTMLIntegrationPoint(current, for: tag) {
            stack.removeLast()
        }
    }

    @discardableResult
    private func ensureHTML() -> Node {
        if let html { return html }
        let node = makeNode(tag: "html")
        document.append(node)
        html = node
        stack = [document, node]
        return node
    }

    @discardableResult
    private func ensureHead() -> Node {
        if let head { return head }
        let node = makeNode(tag: "head")
        ensureHTML().append(node)
        head = node
        return node
    }

    @discardableResult
    private func ensureBody() -> Node {
        if let body { return body }
        let head = ensureHead()
        closeThrough("head")
        let node = insertion?.openBody(after: head) ?? makeNode(tag: "body")
        if node.parent == nil { ensureHTML().append(node) }
        body = node
        stack = [document, ensureHTML(), node]
        return node
    }

    private func ensureTableRow() {
        if adjustedCurrent.tag == "table" {
            let section = makeNode(tag: "tbody")
            append(section, to: current)
            stack.append(section)
        }
        if ["tbody", "thead", "tfoot"].contains(adjustedCurrent.tag) {
            let row = makeNode(tag: "tr")
            append(row, to: current)
            stack.append(row)
        }
    }
}

// HTML §13.2.6. Restore the case lost during HTML tokenization only for
// the SVG attribute names in the adjustment table.
private let svgAttributeNames = Dictionary(
    uniqueKeysWithValues: [
        "attributeName", "attributeType", "baseFrequency", "baseProfile", "calcMode", "clipPathUnits",
        "diffuseConstant", "edgeMode", "filterUnits", "glyphRef", "gradientTransform", "gradientUnits",
        "kernelMatrix", "kernelUnitLength", "keyPoints", "keySplines", "keyTimes", "lengthAdjust",
        "limitingConeAngle", "markerHeight", "markerUnits", "markerWidth", "maskContentUnits", "maskUnits",
        "numOctaves", "pathLength", "patternContentUnits", "patternTransform", "patternUnits", "pointsAtX",
        "pointsAtY", "pointsAtZ", "preserveAlpha", "preserveAspectRatio", "primitiveUnits", "refX", "refY",
        "repeatCount", "repeatDur", "requiredExtensions", "requiredFeatures", "specularConstant",
        "specularExponent", "spreadMethod", "startOffset", "stdDeviation", "stitchTiles", "surfaceScale",
        "systemLanguage", "tableValues", "targetX", "targetY", "textLength", "viewBox", "viewTarget",
        "xChannelSelector", "yChannelSelector", "zoomAndPan",
    ].map { ($0.asciiLowercased, $0) }
)

extension AttributeList {
    /// HTML §13.2.6. Only specific foreign attributes acquire namespaces.
    fileprivate func adjustingForeignAttributes(in namespace: NodeNamespace) -> Self {
        var result = Self()
        for entry in entries {
            let name = entry.name.localName
            let adjusted: QualifiedName
            switch name {
            case "xlink:actuate", "xlink:arcrole", "xlink:href", "xlink:role", "xlink:show", "xlink:title",
                "xlink:type":
                adjusted = QualifiedName(
                    String(name.dropFirst(6)),
                    namespace: QualifiedName.xlink,
                    prefix: "xlink"
                )
            case "xml:lang", "xml:space":
                adjusted = QualifiedName(
                    String(name.dropFirst(4)),
                    namespace: QualifiedName.xml,
                    prefix: "xml"
                )
            case "xmlns": adjusted = QualifiedName(name, namespace: QualifiedName.xmlns)
            case "xmlns:xlink":
                adjusted = QualifiedName("xlink", namespace: QualifiedName.xmlns, prefix: "xmlns")
            case "definitionurl" where namespace == .mathML: adjusted = QualifiedName("definitionURL")
            default:
                if namespace == .svg, let spelling = svgAttributeNames[name] {
                    adjusted = QualifiedName(spelling)
                } else {
                    adjusted = entry.name
                }
            }
            result[adjusted] = entry.value
        }
        return result
    }
}
