import DOM

/// A streaming-friendly HTML tokenizer and tree builder for document parsing.
///
/// This implementation keeps the lexical state and DOM mutation policy in one
/// small module for the first milestone. Its public output is a DOM document,
/// while the token model stays private so it can be expanded without exposing
/// parser internals to layout or JavaScript.
public enum HTMLParser {
    public static func parse(_ source: String, scriptingEnabled: Bool = true) -> Node {
        var tokenizer = Tokenizer(source, scriptingEnabled: scriptingEnabled)
        return Builder(tokens: tokenizer.tokens(), scriptingEnabled: scriptingEnabled).build()
    }
}

private enum Token {
    case startTag(name: String, attributes: [String: String], selfClosing: Bool)
    case endTag(name: String)
    case text(String)
    case comment(String)
}

private struct Tokenizer {
    private let input: [Character]
    private let scriptingEnabled: Bool
    private var position = 0
    private var rawTextTag: String?

    init(_ source: String, scriptingEnabled: Bool) {
        input = Array(source)
        self.scriptingEnabled = scriptingEnabled
    }

    mutating func tokens() -> [Token] {
        var result: [Token] = []
        while position < input.count {
            if let rawTextTag {
                consumeRawText(for: rawTextTag, into: &result)
                continue
            }

            if hasPrefix("<!--") {
                result.append(.comment(consumeComment()))
            } else if hasPrefixCaseInsensitive("<!doctype") {
                _ = consume(upTo: ">")
                if position < input.count { position += 1 }
            } else if hasPrefix("<?") {
                result.append(.comment(consumeBogusComment()))
            } else if hasPrefix("<!") {
                _ = consume(upTo: ">")
                if position < input.count { position += 1 }
            } else if hasPrefix("</") {
                consumeEndTag(into: &result)
            } else if input[position] == "<", position + 1 < input.count, isTagStart(input[position + 1]) {
                consumeStartTag(into: &result)
            } else {
                let text = consumeText()
                if !text.isEmpty { result.append(.text(decodeCharacterReferences(in: text))) }
            }
        }
        return result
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
        return String(input[start..<position])
    }

    private mutating func consumeBogusComment() -> String {
        // The `?` is part of the bogus comment's data for a processing
        // instruction in HTML syntax.
        position += 1
        let comment = consume(upTo: ">")
        if position < input.count { position += 1 }
        return comment
    }

    private mutating func consumeEndTag(into tokens: inout [Token]) {
        position += 2
        skipWhitespace()
        let name = consumeName().lowercased()
        consumeMarkupRemainder()
        if !name.isEmpty { tokens.append(.endTag(name: name)) }
    }

    private mutating func consumeStartTag(into tokens: inout [Token]) {
        position += 1
        let name = consumeName().lowercased()
        var attributes: [String: String] = [:]
        var selfClosing = false

        while position < input.count {
            skipWhitespace()
            guard position < input.count else { break }
            if input[position] == ">" {
                position += 1
                break
            }
            if input[position] == "/" {
                position += 1
                skipWhitespace()
                if position < input.count, input[position] == ">" {
                    selfClosing = true
                    position += 1
                    break
                }
            }

            let attributeName = consumeAttributeName().lowercased()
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
            if attributes[attributeName] == nil { attributes[attributeName] = value }
        }

        guard !name.isEmpty else { return }
        tokens.append(.startTag(name: name, attributes: attributes, selfClosing: selfClosing))
        if !selfClosing,
            ["script", "style", "xmp", "iframe", "noembed", "noframes", "plaintext", "title", "textarea"]
                .contains(name) || (name == "noscript" && scriptingEnabled)
        {
            rawTextTag = name
        }
    }

    private mutating func consumeText() -> String {
        let start = position
        while position < input.count, input[position] != "<" { position += 1 }
        return String(input[start..<position])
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
        guard next < input.count else { return true }
        return input[next].isWhitespace || input[next] == "/" || input[next] == ">"
    }

    private func isTagStart(_ character: Character) -> Bool {
        character.isASCII && character.isLetter
    }

    private func isNameCharacter(_ character: Character) -> Bool {
        character.isASCII
            && (character.isLetter || character.isNumber || character == "-" || character == ":")
    }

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
                        characters.count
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

private final class Builder {
    /// A hostile document should not make parser state unbounded. Nodes beyond
    /// this nesting depth remain siblings of the deepest accepted element.
    private static let maximumTreeDepth = Node.maximumTreeDepth
    private let tokens: [Token]
    private let scriptingEnabled: Bool
    private let document = Node(tag: "#document")
    private var stack: [Node]
    private var html: Node?
    private var head: Node?
    private var body: Node?
    private let voidElements: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source",
        "track", "wbr",
    ]
    private let headElements: Set<String> = [
        "base", "basefont", "bgsound", "link", "meta", "noframes", "noscript", "script", "style", "template",
        "title",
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

    init(tokens: [Token], scriptingEnabled: Bool) {
        self.tokens = tokens
        self.scriptingEnabled = scriptingEnabled
        stack = [document]
    }

    func build() -> Node {
        for token in tokens {
            switch token {
            case .startTag(let name, let attributes, let selfClosing): start(name, attributes, selfClosing)
            case .endTag(let name): end(name)
            case .text(let value): text(value)
            case .comment(let value): current.append(Node(tag: "#comment", data: value))
            }
        }
        ensureBody()
        return document
    }

    private var current: Node { stack.last ?? document }

    private func start(_ name: String, _ attributes: [String: String], _ selfClosing: Bool) {
        if name == "html" {
            if let html {
                guard !stack.contains(where: { $0.tag == "template" }) else { return }
                html.attributes.merge(attributes) { existing, _ in existing }
            } else {
                let node = Node(tag: name, attributes: attributes)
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
                let node = Node(tag: name, attributes: attributes)
                parent.append(node)
                head = node
                stack.append(node)
            }
            return
        }
        if name == "body" {
            guard !stack.contains(where: { $0.tag == "template" }) else { return }
            if let body {
                body.attributes.merge(attributes) { existing, _ in existing }
            } else {
                ensureBody().attributes = attributes
            }
            return
        }
        if headElements.contains(name), body == nil {
            ensureHead().append(Node(tag: name, attributes: attributes))
            let node = ensureHead().children.last!
            if !voidElements.contains(name), !selfClosing, stack.count < Self.maximumTreeDepth {
                stack = [document, ensureHTML(), ensureHead(), node]
            }
            return
        }
        if !scriptingEnabled, body == nil, current.tag == "noscript" {
            let node = Node(tag: name, attributes: attributes)
            current.append(node)
            if !voidElements.contains(name), !selfClosing, stack.count < Self.maximumTreeDepth {
                stack.append(node)
            }
            return
        }
        ensureBody()

        if shouldExitForeignContent(for: name) {
            popForeignContent()
        }

        if name == "table", shouldCloseTableForNewTable {
            // A table start tag in table context closes the active table before
            // creating its sibling. This also handles a select opened from a
            // table through the parser's foster-parenting path.
            closeActiveTable()
        }
        if name == "select", isInTableContext {
            let node = Node(tag: name, attributes: attributes)
            fosterAppend(node)
            if !selfClosing, stack.count < Self.maximumTreeDepth { stack.append(node) }
            return
        }
        if ["math", "svg"].contains(name), isInTableContext {
            let node = makeElement(name, attributes: attributes)
            fosterAppend(node)
            if !selfClosing, stack.count < Self.maximumTreeDepth { stack.append(node) }
            return
        }
        if fosterParentedElements.contains(name), isInTableContext {
            let node = makeElement(name, attributes: attributes)
            fosterAppend(node)
            if !selfClosing, stack.count < Self.maximumTreeDepth { stack.append(node) }
            return
        }
        if (name == "caption" && hasTableAncestorAboveCurrent)
            || (["tr", "td", "th"].contains(name) && hasSelectOrOptionAboveTable)
        {
            popToTable()
        }
        if name == "caption", current.tag == "table" {
            let node = Node(tag: name, attributes: attributes)
            current.append(node)
            if !selfClosing, stack.count < Self.maximumTreeDepth { stack.append(node) }
            return
        }
        closeForStartTag(name)
        if name == "col", current.tag == "table" {
            let group = Node(tag: "colgroup")
            current.append(group)
            stack.append(group)
        }
        if name == "td" || name == "th" {
            ensureTableRow()
        }
        if name == "tr", current.tag == "table" {
            let section = Node(tag: "tbody")
            current.append(section)
            stack.append(section)
        }
        let node = makeElement(name, attributes: attributes)
        let parent = stack.count < Self.maximumTreeDepth ? current : stack[Self.maximumTreeDepth - 2]
        parent.append(node)
        if !voidElements.contains(name), !selfClosing, stack.count < Self.maximumTreeDepth {
            stack.append(node)
        }
    }

    private func end(_ name: String) {
        if name == "body" || name == "html", stack.contains(where: { $0.tag == "table" }) {
            return
        }
        if formattingElements.contains(name), let index = stack.lastIndex(where: { $0.tag == name }) {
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
        if let prior = current.children.last, prior.tag == "#text" {
            prior.data += value
        } else {
            current.append(Node(tag: "#text", data: value))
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
        if name == "option" { closeThrough("option") }
    }

    private func closeInScope(_ tags: Set<String>, before boundaries: Set<String>) {
        for index in stack.indices.reversed() {
            let name = stack[index].tag
            if boundaries.contains(name) { return }
            if tags.contains(name) {
                stack.removeSubrange(index...)
                return
            }
        }
    }

    private func closeThrough(_ tag: String) {
        guard let index = stack.lastIndex(where: { $0.tag == tag }) else { return }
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
            let clone = Node(tag: formatting.tag, attributes: formatting.attributes)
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
            let clone = Node(tag: node.tag, attributes: node.attributes)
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
        stack.lastIndex(where: { $0.tag == "table" })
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
            current.append(node)
            return
        }
        node.parent = parent
        parent.children.insert(node, at: insertionIndex)
    }

    private func fosterText(_ value: String) {
        guard let tableIndex, let parent = stack[tableIndex].parent,
            let insertionIndex = parent.children.firstIndex(where: { $0 === stack[tableIndex] })
        else {
            current.append(Node(tag: "#text", data: value))
            return
        }
        if insertionIndex > 0, parent.children[insertionIndex - 1].tag == "#text" {
            parent.children[insertionIndex - 1].data += value
            return
        }
        let node = Node(tag: "#text", data: value)
        node.parent = parent
        parent.children.insert(node, at: insertionIndex)
    }

    private func makeElement(_ tag: String, attributes: [String: String]) -> Node {
        Node(tag: tag, namespace: namespaceForStartTag(tag), attributes: attributes)
    }

    private func namespaceForStartTag(_ tag: String) -> NodeNamespace {
        if tag == "svg" { return .svg }
        if tag == "math" { return .mathML }
        switch current.namespace {
        case .html:
            return .html
        case .svg:
            return isHTMLIntegrationPoint(current) ? .html : .svg
        case .mathML:
            return .mathML
        }
    }

    private func isHTMLIntegrationPoint(_ node: Node) -> Bool {
        node.namespace == .svg && ["desc", "foreignobject", "title"].contains(node.tag)
    }

    private func shouldExitForeignContent(for tag: String) -> Bool {
        guard current.namespace != .html else { return false }
        return [
            "b", "big", "blockquote", "body", "br", "center", "code", "dd", "div", "dl", "dt", "em", "embed",
            "h1", "h2", "h3", "h4", "h5", "h6", "head", "hr", "i", "img", "li", "listing", "menu", "meta",
            "nobr", "ol", "p", "pre", "ruby", "s", "small", "span", "strong", "strike", "sub", "sup", "table",
            "td", "th", "tr", "tt", "u", "ul", "var",
        ].contains(tag)
    }

    private func popForeignContent() {
        while stack.count > 1, current.namespace != .html {
            stack.removeLast()
        }
    }

    @discardableResult
    private func ensureHTML() -> Node {
        if let html { return html }
        let node = Node(tag: "html")
        document.append(node)
        html = node
        stack = [document, node]
        return node
    }

    @discardableResult
    private func ensureHead() -> Node {
        if let head { return head }
        let node = Node(tag: "head")
        ensureHTML().append(node)
        head = node
        return node
    }

    @discardableResult
    private func ensureBody() -> Node {
        if let body { return body }
        _ = ensureHead()
        closeThrough("head")
        let node = Node(tag: "body")
        ensureHTML().append(node)
        body = node
        stack = [document, ensureHTML(), node]
        return node
    }

    private func ensureTableRow() {
        if current.tag == "table" {
            let section = Node(tag: "tbody")
            current.append(section)
            stack.append(section)
        }
        if current.tag == "tbody" || current.tag == "thead" || current.tag == "tfoot" {
            let row = Node(tag: "tr")
            current.append(row)
            stack.append(row)
        }
    }
}
