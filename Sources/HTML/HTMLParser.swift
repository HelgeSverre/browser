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
        allowDeclarativeShadowRoots: Bool = true,
        isSrcdoc: Bool = false
    ) -> Node {
        var tokenizer = Tokenizer(source, scriptingEnabled: scriptingEnabled, trackLocations: true)
        let builder = Builder(
            scriptingEnabled: scriptingEnabled,
            allowDeclarativeShadowRoots: allowDeclarativeShadowRoots,
            isSrcdoc: isSrcdoc
        )
        tokenizer.tokenize { builder.consume($0) }
        return builder.finish()
    }

    package static func encodingDeclarations(_ source: String) -> [(charset: String?, contentType: String?)] {
        var tokenizer = Tokenizer(source, scriptingEnabled: true)
        var declarations: [(String?, String?)] = []
        tokenizer.tokenize { token in
            guard case .startTag("meta", let attributes, _, _) = token else { return }
            if let charset = attributes["charset"] {
                declarations.append((charset, nil))
            } else if attributes["http-equiv"]?.asciiLowercased == "content-type",
                let content = attributes["content"]
            {
                declarations.append((nil, content))
            }
        }
        return declarations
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
    private enum StepResult {
        case token(Token, stopAfter: Bool)
        case skipped
        case stop
    }

    private var bytes: [UInt8] = []
    private var endsWithCarriageReturn = false
    private let scriptingEnabled: Bool
    private var position = 0
    private var rawTextTag: String?

    private var locationIndex = 0
    private var location = (line: 1, column: 1)
    private let trackLocations: Bool

    private static let commentOpenBytes: [UInt8] = Array("<!--".utf8)
    private static let commentCloseBytes: [UInt8] = Array("-->".utf8)
    private static let commentBangCloseBytes: [UInt8] = Array("--!>".utf8)
    private static let dashCloseBytes: [UInt8] = Array("->".utf8)
    private static let doctypeBytes: [UInt8] = Array("<!doctype".utf8)
    private static let publicBytes: [UInt8] = Array("public".utf8)
    private static let systemBytes: [UInt8] = Array("system".utf8)
    private static let scriptOpenBytes: [UInt8] = Array("<script".utf8)
    private static let scriptCloseBytes: [UInt8] = Array("</script".utf8)

    init(_ source: String, scriptingEnabled: Bool, trackLocations: Bool = false) {
        self.trackLocations = trackLocations
        self.scriptingEnabled = scriptingEnabled
        append(source)
    }

    /// HTML §13.2.3.5. Each CR LF pair, also one split over two inputs, and each other CR becomes a line feed.
    private mutating func append(_ source: String) {
        var input = Array(source.utf8)
        guard let last = input.last else { return }
        if endsWithCarriageReturn, input.first == 0x0A { input.removeFirst() }
        endsWithCarriageReturn = last == 0x0D
        if input.contains(0x0D) {
            var end = 0
            var previous: UInt8 = 0
            for byte in input {
                if byte != 0x0A || previous != 0x0D {
                    input[end] = byte == 0x0D ? 0x0A : byte
                    end += 1
                }
                previous = byte
            }
            input.removeSubrange(end...)
        }
        if bytes.isEmpty { bytes = input } else { bytes.append(contentsOf: input) }
    }

    /// Stop before tokenizing past a script. Its writes may supply part of
    /// the very next token, including the beginning of a tag or reference.
    mutating func feed(_ source: String, final: Bool, emit: ([Token]) -> Tokenizer) {
        append(source)
        while true {
            let batch = tokens(final: final, pauseAtScript: true)
            let nested = emit(batch)
            guard case .endTag("script") = batch.last else { break }
            rawTextTag = nested.rawTextTag
            if !nested.bytes.isEmpty { bytes.insert(contentsOf: nested.bytes, at: position) }
        }
        if position > 0 {
            bytes.removeFirst(position)
            position = 0
        }
    }

    /// Incrementally tokenize a chunk without pausing at scripts (for speculative scanning).
    mutating func scanChunk(_ source: String, final: Bool, _ emit: (Token) -> Void) {
        append(source)
        tokenize(final: final, pauseAtScript: false, emit)
        if position > 0 {
            bytes.removeFirst(position)
            position = 0
        }
    }

    private var incomplete = false

    mutating func tokenize(final: Bool = true, pauseAtScript: Bool = false, _ emit: (Token) -> Void) {
        while position < bytes.count {
            switch stepToken(final: final, pauseAtScript: pauseAtScript) {
            case .token(let token, let stopAfter):
                emit(token)
                if stopAfter { return }
            case .skipped:
                continue
            case .stop:
                return
            }
        }
    }

    mutating func tokens(final: Bool = true, pauseAtScript: Bool = false) -> [Token] {
        var result: [Token] = []
        tokenize(final: final, pauseAtScript: pauseAtScript) { result.append($0) }
        return result
    }

    private mutating func stepToken(final: Bool, pauseAtScript: Bool) -> StepResult {
        let start = position
        incomplete = false
        if let rawTextTag {
            let token = consumeRawText(for: rawTextTag)
            if !final, position == bytes.count {
                self.rawTextTag = rawTextTag
                position = start
                return .stop
            }
            return token.map { .token($0, stopAfter: false) } ?? .skipped
        }

        if bytes[position] == 0x3C {
            if position + 1 == bytes.count {
                if !final { return .stop }
                position += 1
                return .token(.text("<"), stopAfter: false)
            }
            let next = bytes[position + 1]
            if Self.isASCIIAlpha(next) {
                let token = consumeStartTag()
                if !final, incomplete {
                    position = start
                    rawTextTag = nil
                    return .stop
                }
                return token.map { .token($0, stopAfter: false) } ?? .skipped
            }
            if next == 0x2F {
                let token = consumeEndTag()
                if !final, incomplete {
                    position = start
                    rawTextTag = nil
                    return .stop
                }
                if let token {
                    let isScriptEnd: Bool
                    if pauseAtScript, case .endTag("script") = token {
                        isScriptEnd = true
                    } else {
                        isScriptEnd = false
                    }
                    return .token(token, stopAfter: isScriptEnd)
                }
                return .skipped
            }
            if next == 0x21 {
                if hasPrefix(Self.commentOpenBytes) {
                    let comment = consumeComment()
                    if !final, incomplete {
                        position = start
                        rawTextTag = nil
                        return .stop
                    }
                    return .token(.comment(comment), stopAfter: false)
                }
                if hasPrefixCaseInsensitive(Self.doctypeBytes) {
                    let doctype = consumeDoctype()
                    if !final, incomplete {
                        position = start
                        rawTextTag = nil
                        return .stop
                    }
                    return .token(doctype, stopAfter: false)
                }
                skip(upTo: 0x3E)
                if position < bytes.count { position += 1 } else { incomplete = true }
                if !final, incomplete {
                    position = start
                    rawTextTag = nil
                    return .stop
                }
                return .skipped
            }
            if next == 0x3F {
                let comment = consumeBogusComment()
                if !final, incomplete {
                    position = start
                    rawTextTag = nil
                    return .stop
                }
                return .token(.comment(comment), stopAfter: false)
            }
        }

        // A less-than sign that cannot open markup is literal text.
        position += 1
        while position < bytes.count, bytes[position] != 0x3C { position += 1 }
        if !final, position == bytes.count,
            let amp = lastIndex(of: 0x26, in: start..<position),
            allReferenceBytes(in: (amp + 1)..<position)
        {
            position = amp
            incomplete = true
        }
        if position > start {
            return .token(
                .text(decodeCharacterReferences(in: bytes[start..<position])),
                stopAfter: incomplete
            )
        }
        return incomplete ? .stop : .skipped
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
            let rcdata = context.tag == "title" || context.tag == "textarea"
            let value =
                rcdata
                ? decodeCharacterReferences(in: bytes[bytes.startIndex..<bytes.endIndex])
                : String(decoding: bytes, as: UTF8.self)
            builder.consume(.text(value))
            return
        }
        // Let tree construction select the namespace before entering a text
        // mode. For example an SVG title accepts child elements.
        while position < bytes.count {
            switch stepToken(final: true, pauseAtScript: false) {
            case .token(let token, _):
                builder.consume(token)
                if case .startTag(let name, _, _, _) = token, isTextElement(name) {
                    rawTextTag =
                        builder.current.namespace == .html && builder.current.tag == name ? name : nil
                }
            case .skipped:
                continue
            case .stop:
                return
            }
        }
    }

    private mutating func consumeRawText(for tag: String) -> Token? {
        if tag == "plaintext" {
            let start = position
            position = bytes.count
            rawTextTag = nil
            return start < position ? .text(String(decoding: bytes[start..<position], as: UTF8.self)) : nil
        }

        if tag == "script" {
            return consumeScriptData()
        }

        var end = position
        while end < bytes.count {
            if bytes[end] == 0x3C, hasAppropriateRawTextEndTag(tag: tag, at: end) {
                break
            }
            end += 1
        }
        let start = position
        position = end
        rawTextTag = nil
        guard end > start else { return nil }
        // RCDATA decodes references. RAWTEXT and script data preserve them.
        if tag == "title" || tag == "textarea" {
            return .text(decodeCharacterReferences(in: bytes[start..<end]))
        }
        return .text(String(decoding: bytes[start..<end], as: UTF8.self))
    }

    private mutating func consumeScriptData() -> Token? {
        var cursor = position
        var escaped = false
        var doubleEscaped = false

        while cursor < bytes.count {
            let byte = bytes[cursor]
            if byte == 0x3C {
                if !doubleEscaped, hasPrefix(Self.commentOpenBytes, at: cursor) {
                    escaped = true
                    cursor += 4
                    continue
                }
                if escaped, !doubleEscaped, hasAppropriateRawTextEndTag(Self.scriptOpenBytes, at: cursor) {
                    doubleEscaped = true
                    cursor += Self.scriptOpenBytes.count
                    continue
                }
                if doubleEscaped, hasAppropriateRawTextEndTag(Self.scriptCloseBytes, at: cursor) {
                    // In double-escaped script data, this closes the escape rather
                    // than the element. Preserve it as character data.
                    doubleEscaped = false
                    cursor += Self.scriptCloseBytes.count
                    continue
                }
                if !doubleEscaped, hasAppropriateRawTextEndTag(Self.scriptCloseBytes, at: cursor) {
                    let start = position
                    position = cursor
                    rawTextTag = nil
                    return cursor > start
                        ? .text(String(decoding: bytes[start..<cursor], as: UTF8.self)) : nil
                }
            } else if byte == 0x2D, !doubleEscaped, escaped, hasPrefix(Self.commentCloseBytes, at: cursor) {
                escaped = false
                cursor += 3
                continue
            }
            cursor += 1
        }

        let start = position
        position = cursor
        rawTextTag = nil
        return cursor > start ? .text(String(decoding: bytes[start..<cursor], as: UTF8.self)) : nil
    }

    private mutating func consumeDoctype() -> Token {
        position += Self.doctypeBytes.count
        skipWhitespace()
        let start = position
        while position < bytes.count, !Self.isASCIIWhitespace(bytes[position]), bytes[position] != 0x3E {
            position += 1
        }
        let name = asciiLowercasedString(in: start..<position)
        var identifiers: Node.DoctypeIdentifiers?
        var forceQuirks = name.isEmpty
        skipWhitespace()
        let isPublic = hasPrefixCaseInsensitive(Self.publicBytes)
        if isPublic || hasPrefixCaseInsensitive(Self.systemBytes) {
            position += 6
            let first = doctypeIdentifier()
            let second = isPublic ? doctypeIdentifier() : nil
            identifiers = .init(
                publicID: isPublic ? first ?? "" : "",
                systemID: (isPublic ? second : first) ?? ""
            )
            forceQuirks = forceQuirks || first == nil
        }
        if position >= bytes.count || bytes[position] != 0x3E { forceQuirks = true }
        skip(upTo: 0x3E)
        if position < bytes.count { position += 1 } else { incomplete = true }
        return .doctype(name: name, identifiers: identifiers, forceQuirks: forceQuirks)
    }

    private mutating func doctypeIdentifier() -> String? {
        skipWhitespace()
        guard position < bytes.count, bytes[position] == 0x22 || bytes[position] == 0x27 else { return nil }
        let quote = bytes[position]
        position += 1
        let start = position
        while position < bytes.count, bytes[position] != quote, bytes[position] != 0x3E { position += 1 }
        guard position < bytes.count, bytes[position] == quote else { return nil }
        let value = String(decoding: bytes[start..<position], as: UTF8.self)
        position += 1
        skipWhitespace()
        return value
    }

    private mutating func consumeComment() -> String {
        position += 4
        let start = position
        while position < bytes.count {
            let byte = bytes[position]
            if byte == 0x2D {
                if hasPrefix(Self.commentCloseBytes) {
                    let comment = String(decoding: bytes[start..<position], as: UTF8.self)
                    position += 3
                    return comment
                }
                if hasPrefix(Self.commentBangCloseBytes) {
                    let comment = String(decoding: bytes[start..<position], as: UTF8.self)
                    position += 4
                    return comment
                }
                // The HTML tokenizer's abrupt-closing-of-empty-comment recovery.
                if position == start, hasPrefix(Self.dashCloseBytes) {
                    position += 2
                    return ""
                }
            } else if byte == 0x3E, position == start {
                position += 1
                return ""
            }
            position += 1
        }
        incomplete = true
        return String(decoding: bytes[start..<position], as: UTF8.self)
    }

    private mutating func consumeBogusComment() -> String {
        // The `?` is part of the bogus comment's data for a processing
        // instruction in HTML syntax.
        position += 1
        let start = position
        skip(upTo: 0x3E)
        let comment = String(decoding: bytes[start..<position], as: UTF8.self)
        if position < bytes.count { position += 1 } else { incomplete = true }
        return comment
    }

    private mutating func consumeEndTag() -> Token? {
        position += 2
        skipWhitespace()
        let name = consumeLowercasedName()
        consumeMarkupRemainder()
        guard !incomplete, !name.isEmpty else { return nil }
        return .endTag(name: name)
    }

    private mutating func consumeStartTag() -> Token? {
        position += 1
        let name = consumeLowercasedName()
        var attributes = AttributeList()
        var selfClosing = false
        incomplete = true

        while position < bytes.count {
            skipWhitespace()
            guard position < bytes.count else { break }
            let byte = bytes[position]
            if byte == 0x3E {
                incomplete = false
                position += 1
                break
            }
            if byte == 0x2F {
                position += 1
                skipWhitespace()
                if position < bytes.count, bytes[position] == 0x3E {
                    incomplete = false
                    selfClosing = true
                    position += 1
                    break
                }
            }

            guard position < bytes.count else { break }
            let attributeName = consumeLowercasedAttributeName()
            guard !attributeName.isEmpty else {
                position += 1
                continue
            }
            skipWhitespace()
            var value = ""
            if position < bytes.count, bytes[position] == 0x3D {
                position += 1
                skipWhitespace()
                let valueRange = consumeAttributeValueRange()
                value = decodeCharacterReferences(in: bytes[valueRange], inAttribute: true)
            }
            // First attribute wins, as required for duplicate HTML attributes.
            if attributes[attributeName] == nil {
                attributes[attributeName] = value
            } else {
                attributes.hadDuplicateAttribute = true
            }
        }

        guard !incomplete, !name.isEmpty else { return nil }
        var start: (Int, Int)?
        if trackLocations, name == "script" || name == "style" {
            advanceLocation(to: position)
            start = location
        }
        if !selfClosing, isTextElement(name) {
            rawTextTag = name
        }
        return .startTag(name: name, attributes: attributes, selfClosing: selfClosing, start: start)
    }

    private mutating func advanceLocation(to end: Int) {
        var i = locationIndex
        while i < end {
            let byte = bytes[i]
            if byte == 0x0A {
                location = (location.line + 1, 1)
                i += 1
            } else if byte < 0x80 {
                location.column += 1
                i += 1
            } else {
                if (byte & 0xC0) != 0x80 {
                    // 4-byte UTF-8 sequences encode supplementary scalars (2 UTF-16 code units).
                    location.column += byte >= 0xF0 ? 2 : 1
                }
                i += 1
            }
        }
        locationIndex = end
    }

    private mutating func skip(upTo terminator: UInt8) {
        while position < bytes.count, bytes[position] != terminator { position += 1 }
    }

    private mutating func consumeLowercasedName() -> String {
        let start = position
        var hasUpper = false
        while position < bytes.count {
            let byte = bytes[position]
            guard Self.isNameByte(byte) else { break }
            if byte >= 0x41, byte <= 0x5A { hasUpper = true }
            position += 1
        }
        guard position > start else { return "" }
        return hasUpper
            ? asciiLowercasedBytes(in: start..<position)
            : String(decoding: bytes[start..<position], as: UTF8.self)
    }

    private mutating func consumeLowercasedAttributeName() -> String {
        let start = position
        var hasUpper = false
        while position < bytes.count {
            let byte = bytes[position]
            if Self.isASCIIWhitespace(byte) || byte == 0x3D || byte == 0x2F || byte == 0x3E { break }
            if byte >= 0x41, byte <= 0x5A { hasUpper = true }
            position += 1
        }
        guard position > start else { return "" }
        return hasUpper
            ? asciiLowercasedBytes(in: start..<position)
            : String(decoding: bytes[start..<position], as: UTF8.self)
    }

    private func asciiLowercasedString(in range: Range<Int>) -> String {
        guard !range.isEmpty else { return "" }
        for index in range {
            let byte = bytes[index]
            if byte >= 0x41, byte <= 0x5A {
                return asciiLowercasedBytes(in: range)
            }
        }
        return String(decoding: bytes[range], as: UTF8.self)
    }

    private func asciiLowercasedBytes(in range: Range<Int>) -> String {
        var lowered = Array(bytes[range])
        for index in lowered.indices {
            let byte = lowered[index]
            if byte >= 0x41, byte <= 0x5A { lowered[index] = byte | 0x20 }
        }
        return String(decoding: lowered, as: UTF8.self)
    }

    private mutating func consumeAttributeValueRange() -> Range<Int> {
        guard position < bytes.count else { return position..<position }
        let first = bytes[position]
        if first == 0x22 || first == 0x27 {
            position += 1
            let start = position
            while position < bytes.count, bytes[position] != first { position += 1 }
            let end = position
            if position < bytes.count { position += 1 }
            return start..<end
        }
        let start = position
        while position < bytes.count, !Self.isASCIIWhitespace(bytes[position]), bytes[position] != 0x3E {
            position += 1
        }
        return start..<position
    }

    private mutating func consumeMarkupRemainder() {
        var quote: UInt8 = 0
        while position < bytes.count {
            let byte = bytes[position]
            if quote != 0 {
                if byte == quote { quote = 0 }
            } else if byte == 0x22 || byte == 0x27 {
                quote = byte
            } else if byte == 0x3E {
                position += 1
                return
            }
            position += 1
        }
        incomplete = true
    }

    private mutating func skipWhitespace() {
        while position < bytes.count, Self.isASCIIWhitespace(bytes[position]) { position += 1 }
    }

    private func lastIndex(of target: UInt8, in range: Range<Int>) -> Int? {
        var index = range.upperBound
        while index > range.lowerBound {
            index -= 1
            if bytes[index] == target { return index }
        }
        return nil
    }

    private func allReferenceBytes(in range: Range<Int>) -> Bool {
        for index in range {
            let byte = bytes[index]
            if !Self.isASCIIAlphanumeric(byte) && byte != 0x23 { return false }
        }
        return true
    }

    private func hasPrefix(_ prefix: [UInt8], at offset: Int? = nil) -> Bool {
        let start = offset ?? position
        guard start + prefix.count <= bytes.count else { return false }
        for i in prefix.indices where bytes[start + i] != prefix[i] { return false }
        return true
    }

    /// `prefix` must be pre-lowercased ASCII.
    private func hasPrefixCaseInsensitive(_ prefix: [UInt8], at offset: Int? = nil) -> Bool {
        let start = offset ?? position
        guard start + prefix.count <= bytes.count else { return false }
        for i in prefix.indices {
            let actual = bytes[start + i]
            let lowered = (actual >= 0x41 && actual <= 0x5A) ? (actual | 0x20) : actual
            if lowered != prefix[i] { return false }
        }
        return true
    }

    private func hasAppropriateRawTextEndTag(_ prefix: [UInt8], at offset: Int) -> Bool {
        guard hasPrefixCaseInsensitive(prefix, at: offset) else { return false }
        let next = offset + prefix.count
        guard next < bytes.count else { return false }
        let byte = bytes[next]
        return Self.isASCIIWhitespace(byte) || byte == 0x2F || byte == 0x3E
    }

    private func hasAppropriateRawTextEndTag(tag: String, at offset: Int) -> Bool {
        let tagUTF8 = tag.utf8
        let next = offset + 2 + tagUTF8.count
        guard next < bytes.count, bytes[offset] == 0x3C, bytes[offset + 1] == 0x2F else { return false }
        var index = offset + 2
        for expected in tagUTF8 {
            let actual = bytes[index]
            let lowered = (actual >= 0x41 && actual <= 0x5A) ? (actual | 0x20) : actual
            if lowered != expected { return false }
            index += 1
        }
        let delimiter = bytes[next]
        return Self.isASCIIWhitespace(delimiter) || delimiter == 0x2F || delimiter == 0x3E
    }

    @inline(__always) static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x0A || byte == 0x09 || byte == 0x0D || byte == 0x0C
    }

    @inline(__always) private static func isASCIIAlpha(_ byte: UInt8) -> Bool {
        let lower = byte | 0x20
        return lower >= 0x61 && lower <= 0x7A
    }

    @inline(__always) private static func isASCIIDigit(_ byte: UInt8) -> Bool {
        byte >= 0x30 && byte <= 0x39
    }

    @inline(__always) private static func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
        isASCIIAlpha(byte) || isASCIIDigit(byte)
    }

    @inline(__always) private static func isNameByte(_ byte: UInt8) -> Bool {
        isASCIIAlphanumeric(byte) || byte == 0x2D || byte == 0x3A
    }

    @inline(__always) private static func hexDigitValue(_ byte: UInt8) -> UInt64? {
        if byte >= 0x30, byte <= 0x39 { return UInt64(byte - 0x30) }
        let lower = byte | 0x20
        if lower >= 0x61, lower <= 0x66 { return UInt64(lower - 0x61 + 10) }
        return nil
    }

    private static let longestEntity = NamedEntities.values.keys.lazy.map(\.utf8.count).max() ?? 0

    private func decodeCharacterReferences(in slice: ArraySlice<UInt8>, inAttribute: Bool = false) -> String {
        let sliceStart = slice.startIndex
        let sliceEnd = slice.endIndex
        var index = sliceStart
        while index < sliceEnd, bytes[index] != 0x26 { index += 1 }
        guard index < sliceEnd else {
            return String(decoding: slice, as: UTF8.self)
        }

        var output: [UInt8] = []
        var literalStart = sliceStart

        while index < sliceEnd {
            if bytes[index] != 0x26 {
                index += 1
                continue
            }
            let start = index + 1
            if start < sliceEnd, bytes[start] == 0x23 {
                if let decoded = decodeNumericReference(start: start, end: sliceEnd) {
                    if output.isEmpty { output.reserveCapacity(sliceEnd - sliceStart) }
                    if index > literalStart { output.append(contentsOf: bytes[literalStart..<index]) }
                    for unit in decoded.scalar.utf8 { output.append(unit) }
                    index = decoded.nextIndex
                    literalStart = index
                    continue
                }
            }
            var end = start
            while end < sliceEnd, Self.isASCIIAlphanumeric(bytes[end]) { end += 1 }
            if end > start {
                var matched: (String, Int)?
                // The complete name, including a semicolon when present, wins.
                let maxEnd = min(
                    end + (end < sliceEnd && bytes[end] == 0x3B ? 1 : 0),
                    start + Self.longestEntity
                )
                for candidateEnd in stride(from: maxEnd, through: start + 1, by: -1) {
                    let name = String(decoding: bytes[start..<candidateEnd], as: UTF8.self)
                    if let replacement = NamedEntities.values[name] {
                        matched = (replacement, candidateEnd)
                        break
                    }
                }
                if let matched {
                    let hasSemicolon = matched.1 > start && bytes[matched.1 - 1] == 0x3B
                    let nextIsAmbiguous =
                        matched.1 < sliceEnd
                        && (Self.isASCIIAlphanumeric(bytes[matched.1]) || bytes[matched.1] == 0x3D)
                    if hasSemicolon || !inAttribute || !nextIsAmbiguous {
                        if output.isEmpty { output.reserveCapacity(sliceEnd - sliceStart) }
                        if index > literalStart { output.append(contentsOf: bytes[literalStart..<index]) }
                        output.append(contentsOf: matched.0.utf8)
                        index = matched.1
                        literalStart = index
                        continue
                    }
                }
            }
            index += 1
        }

        guard literalStart > sliceStart || !output.isEmpty else {
            return String(decoding: slice, as: UTF8.self)
        }
        if sliceEnd > literalStart { output.append(contentsOf: bytes[literalStart..<sliceEnd]) }
        return String(decoding: output, as: UTF8.self)
    }

    private func decodeNumericReference(start: Int, end: Int) -> (scalar: UnicodeScalar, nextIndex: Int)? {
        var index = start + 1
        var radix: UInt64 = 10
        if index < end, bytes[index] == 0x78 || bytes[index] == 0x58 {
            radix = 16
            index += 1
        }
        let digitsStart = index
        var scalarValue: UInt64 = 0
        var overflowed = false
        while index < end {
            let byte = bytes[index]
            let digit: UInt64
            if radix == 10 {
                guard Self.isASCIIDigit(byte) else { break }
                digit = UInt64(byte - 0x30)
            } else {
                guard let hex = Self.hexDigitValue(byte) else { break }
                digit = hex
            }
            if scalarValue > (UInt64.max - digit) / radix {
                overflowed = true
            } else {
                scalarValue = scalarValue * radix + digit
            }
            index += 1
        }
        guard index > digitsStart else { return nil }
        if index < end, bytes[index] == 0x3B { index += 1 }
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
        return (UnicodeScalar(normalized) ?? UnicodeScalar(0xFFFD)!, index)
    }
}

final class Builder {
    private struct TemplateRoot {
        let stackIndex: Int
        let isInert: Bool
    }

    private let scriptingEnabled: Bool
    private let allowDeclarativeShadowRoots: Bool
    private let isSrcdoc: Bool
    private let document: Node
    private let fragmentContext: Node?
    private var initial = true
    private let insertion: InsertionPoint?
    private var stack: [Node]
    private var tableDepth = 0
    /// Template fragments and declarative shadow roots are insertion targets and
    /// boundaries for all open-element searches.
    private var templateRoots: [TemplateRoot] = []
    private var inertTemplateDepth = 0
    private var ignoresLineBreak = false
    /// HTML §13.2.6.4.7: tracks whether a `<frameset>` start tag may replace an empty `<body>`.
    private var framesetOk = true
    private enum FramesetMode { case none, inFrameset, afterFrameset, afterAfterFrameset }
    private var framesetMode: FramesetMode = .none
    private var scope: ArraySlice<Node> { stack[(templateRoots.last?.stackIndex ?? 0)...] }
    private var html: Node?
    private var head: Node?
    private var body: Node?
    private static let voidElements: Set<String> = [
        "area", "base", "br", "col", "embed", "frame", "hr", "img", "input", "link", "meta", "param",
        "source", "track", "wbr",
    ]
    private static let headElements: Set<String> = [
        "base", "basefont", "bgsound", "link", "meta", "noframes", "noscript", "script", "style", "title",
    ]
    private static let blockElements: Set<String> = [
        "address", "article", "aside", "blockquote", "center", "details", "dialog", "dir", "div", "dl",
        "fieldset", "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header",
        "hgroup", "hr", "listing", "main", "menu", "nav", "ol", "p", "pre", "section", "summary", "table",
        "ul",
    ]
    private static let formattingElements: Set<String> = [
        "a", "b", "big", "code", "em", "font", "i", "s", "small", "strike", "strong", "tt", "u",
    ]
    private static let fosterParentedElements: Set<String> = [
        "a", "b", "big", "code", "em", "font", "i", "s", "small", "span", "strike", "strong", "tt", "u",
    ]
    private static let foreignExitTags: Set<String> = [
        "b", "big", "blockquote", "body", "br", "center", "code", "dd", "div", "dl", "dt", "em", "embed",
        "h1", "h2", "h3", "h4", "h5", "h6", "head", "hr", "i", "img", "li", "listing", "menu", "meta",
        "nobr", "ol", "p", "pre", "ruby", "s", "small", "span", "strong", "strike", "sub", "sup", "table",
        "td", "th", "tr", "tt", "u", "ul", "var",
    ]
    private static let pTags: Set<String> = ["p"]
    private static let pBoundaries: Set<String> = ["table", "td", "th", "button"]
    private static let liTags: Set<String> = ["li"]
    private static let liBoundaries: Set<String> = ["ul", "ol", "table"]
    private static let dlItemTags: Set<String> = ["dt", "dd"]
    private static let dlBoundaries: Set<String> = ["dl"]
    private static let tableSectionTags: Set<String> = ["thead", "tbody", "tfoot"]
    private static let tableBoundaries: Set<String> = ["table"]
    private static let trTags: Set<String> = ["tr"]
    private static let cellTags: Set<String> = ["td", "th"]
    private static let captionTags: Set<String> = ["caption"]
    private static let captionEndTags: Set<String> = [
        "caption", "col", "colgroup", "tbody", "td", "tfoot", "th", "thead", "tr",
    ]
    private static let cellBoundaries: Set<String> = ["tr", "table"]

    init(
        scriptingEnabled: Bool,
        fragmentContext: Node? = nil,
        allowDeclarativeShadowRoots: Bool = false,
        isSrcdoc: Bool = false
    ) {
        self.scriptingEnabled = scriptingEnabled
        self.isSrcdoc = isSrcdoc
        self.allowDeclarativeShadowRoots = allowDeclarativeShadowRoots
        self.fragmentContext = fragmentContext
        if let context = fragmentContext {
            // Redirect insertions at the artificial root to a detached fragment.
            // The real context participates in mode selection, never stack pops.
            document = Node.documentFragment()
            document.ownerDocument = (context.templateContents ?? context).nodeDocument
            initial = false
            html = document
            if context.namespace == .html && context.tag == "frameset" {
                framesetMode = .inFrameset
            } else if context.namespace != .html || context.tag != "html" {
                body = document
            }
        } else {
            document = Node(tag: "#document")
            // HTML §13.2.6.4.1. The author of a srcdoc document is not asked for a doctype.
            document.quirksMode = !isSrcdoc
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
        isSrcdoc = false
        stack = ancestors
        for node in ancestors where node.tag == "table" { tableDepth += 1 }
        document = ancestors[0]
        html = ancestors.first { $0.tag == "html" }
        head = html?.children.first { $0.tag == "head" }
        body = ancestors.first { $0.tag == "body" }
    }

    @inline(__always) private func pushStack(_ node: Node) {
        stack.append(node)
        if node.tag == "table" { tableDepth += 1 }
    }

    @inline(__always) private func popStack() {
        if stack.removeLast().tag == "table" { tableDepth -= 1 }
    }

    @inline(__always) private func removeStackSubrange(_ range: Range<Int>) {
        if tableDepth > 0 {
            for index in range where stack[index].tag == "table" { tableDepth -= 1 }
        }
        stack.removeSubrange(range)
    }

    @inline(__always) private func resetStack(_ nodes: [Node]) {
        stack = nodes
        tableDepth = 0
        for node in nodes where node.tag == "table" { tableDepth += 1 }
    }

    func finish() -> Node {
        if framesetMode == .none { ensureBody() }
        return document
    }

    func consume(_ token: Token) {
        // HTML initial insertion mode. Only comments and HTML spaces can precede a doctype.
        if initial {
            switch token {
            case .comment: break
            case .text(let text) where text.utf8.allSatisfy(Tokenizer.isASCIIWhitespace): return
            case .doctype(let name, let identifiers, let forceQuirks):
                initial = false
                document.quirksMode = !isSrcdoc && (forceQuirks || name != "html")
                let node = makeNode(tag: "#doctype", data: name)
                node.doctypeIdentifiers = identifiers
                document.append(node)
                return
            default: initial = false
            }
        }
        let skipsLineBreak = ignoresLineBreak
        ignoresLineBreak = false
        switch token {
        case .doctype: break
        case .startTag(let name, let attributes, let selfClosing, let sourceStart):
            let closesItself = selfClosing && (fragmentContext == nil || namespaceForStartTag(name) != .html)
            start(name, attributes, closesItself)
            if let sourceStart, current.tag == name { current.sourceStart = sourceStart }
            // HTML §13.2.6.4.7. Authors can start the content of these elements on its own line.
            switch name {
            case "pre", "listing", "textarea":
                ignoresLineBreak = current.tag == name && current.namespace == .html
            default: break
            }
        case .endTag(let name):
            let closed = current
            end(name)
            if inertTemplateDepth == 0, closed.tag == name, name == "script" || name == "style" {
                insertion?.completed(closed)
            }
        case .text(let value):
            text(skipsLineBreak && value.utf8.first == 0x0A ? String(value.dropFirst()) : value)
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
        // HTML §13.2.6.4.20–22: frameset insertion modes.
        if framesetMode != .none, templateRoots.isEmpty {
            switch name {
            case "html":
                if let html, fragmentContext == nil { html.attributeList.mergeMissing(attributes) }
            case "frameset" where framesetMode == .inFrameset:
                let node = makeNode(tag: name, attributes: attributes)
                append(node, to: current)
                pushStack(node)
            case "frame" where framesetMode == .inFrameset:
                append(makeNode(tag: name, attributes: attributes), to: current)
            case "noframes":
                let parent = framesetMode == .inFrameset ? current : (html ?? current)
                let node = makeNode(tag: name, attributes: attributes)
                append(node, to: parent)
                if !selfClosing { pushStack(node) }
            default:
                break
            }
            return
        }
        if fragmentContext != nil, body === document, name == "html" || name == "head" || name == "body" {
            return
        }
        if name == "template", namespaceForStartTag(name) == .html {
            let parent = templateRoots.isEmpty && body == nil ? ensureHead() : current
            if let shadow = attachDeclarativeShadowRoot(to: parent, attributes: attributes) {
                templateRoots.append(TemplateRoot(stackIndex: stack.count, isInert: false))
                pushStack(shadow)
                return
            }
            let node = makeNode(tag: name, attributes: attributes)
            append(node, to: parent)
            guard let contents = node.templateContents else { return }
            templateRoots.append(TemplateRoot(stackIndex: stack.count, isInert: true))
            inertTemplateDepth += 1
            pushStack(contents)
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
                resetStack([document, node])
            }
            return
        }
        if name == "head" {
            let parent = ensureHTML()
            if let head {
                if !stack.contains(where: { $0 === head }) { pushStack(head) }
            } else {
                let node = makeNode(tag: name, attributes: attributes)
                parent.append(node)
                head = node
                pushStack(node)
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
        if templateRoots.isEmpty, Self.headElements.contains(name), body == nil {
            let node = makeNode(tag: name, attributes: attributes)
            append(node, to: ensureHead())
            if !Self.voidElements.contains(name), !selfClosing {
                resetStack([document, ensureHTML(), ensureHead(), node])
            }
            return
        }
        if !scriptingEnabled, body == nil, current.tag == "noscript" {
            let node = makeNode(tag: name, attributes: attributes)
            append(node, to: current)
            if !Self.voidElements.contains(name), !selfClosing {
                pushStack(node)
            }
            return
        }
        if templateRoots.isEmpty, name == "frameset" {
            if body == nil {
                _ = ensureHead()
                closeThrough("head")
                let parent = ensureHTML()
                let node = makeNode(tag: name, attributes: attributes)
                append(node, to: parent)
                resetStack([document, parent, node])
                framesetMode = .inFrameset
            } else if framesetOk, fragmentContext == nil,
                stack.count >= 3, stack[1].tag == "html", stack[2].tag == "body",
                let existingBody = body
            {
                _ = existingBody.parent?.remove(existingBody)
                body = nil
                let parent = stack[1]
                let node = makeNode(tag: name, attributes: attributes)
                append(node, to: parent)
                resetStack([document, parent, node])
                framesetMode = .inFrameset
            }
            return
        }
        if templateRoots.isEmpty, name == "frame" {
            // HTML §13.2.6.4.7: `<frame>` in body is a parse error and ignored.
            return
        }
        if templateRoots.isEmpty { ensureBody() }
        if templateRoots.isEmpty, !Self.headElements.contains(name) {
            framesetOk = false
        }

        if shouldExitForeignContent(for: name) {
            popForeignContent(for: name)
        }

        // HTML §13.2.6.4.12. A template is already handled above. Any other tag ends the group.
        if name != "col", isInColumnGroup { popStack() }
        if name == "table", shouldCloseTableForNewTable {
            // A table start tag in table context closes the active table before
            // creating its sibling. This also handles a select opened from a
            // table through the parser's foster-parenting path.
            closeActiveTable()
        }
        if name == "select", isInTableContext {
            let node = makeNode(tag: name, attributes: attributes)
            fosterAppend(node)
            if !selfClosing { pushStack(node) }
            return
        }
        if name == "math" || name == "svg", isInTableContext {
            let node = makeElement(name, attributes: attributes)
            fosterAppend(node)
            if !selfClosing { pushStack(node) }
            return
        }
        if Self.fosterParentedElements.contains(name), isInTableContext {
            let node = makeElement(name, attributes: attributes)
            fosterAppend(node)
            if !selfClosing { pushStack(node) }
            return
        }
        if (name == "caption" && hasTableAncestorAboveCurrent)
            || ((name == "tr" || name == "td" || name == "th") && hasSelectOrOptionAboveTable)
        {
            popToTable()
        }
        if name == "caption", current.tag == "table" {
            let node = makeNode(tag: name, attributes: attributes)
            append(node, to: current)
            if !selfClosing { pushStack(node) }
            return
        }
        closeForStartTag(name)
        if name == "col", adjustedCurrent.tag == "table" {
            let group = makeNode(tag: "colgroup")
            append(group, to: current)
            pushStack(group)
        }
        if name == "td" || name == "th" {
            ensureTableRow()
        }
        if name == "tr", adjustedCurrent.tag == "table" {
            let section = makeNode(tag: "tbody")
            append(section, to: current)
            pushStack(section)
        }
        let node = makeElement(name, attributes: attributes)
        append(node, to: current)
        if !Self.voidElements.contains(name), !selfClosing {
            pushStack(node)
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
        if framesetMode != .none, templateRoots.isEmpty {
            if name == "noframes", current.tag == "noframes" {
                popStack()
                return
            }
            switch framesetMode {
            case .inFrameset:
                if name == "frameset" {
                    // HTML §13.2.6.4.20: never pop the root html element.
                    guard stack.count > 1, !(fragmentContext == nil && current === html) else { return }
                    if let index = scope.lastIndex(where: { $0.tag == "frameset" }) {
                        removeStackSubrange(index..<stack.endIndex)
                    }
                    if fragmentContext == nil, current.tag != "frameset" {
                        framesetMode = .afterFrameset
                    }
                }
            case .afterFrameset:
                if name == "html" {
                    framesetMode = .afterAfterFrameset
                    if stack.count > 1, current === html { popStack() }
                }
            case .afterAfterFrameset, .none:
                break
            }
            return
        }
        if name == "template", !scope.contains(where: { $0.tag == "template" }),
            let root = templateRoots.popLast()
        {
            if root.isInert { inertTemplateDepth -= 1 }
            removeStackSubrange(root.stackIndex..<stack.endIndex)
            return
        }
        if name == "body" || name == "html", tableIndex != nil {
            return
        }
        if Self.formattingElements.contains(name), let index = scope.lastIndex(where: { $0.tag == name }) {
            adoptFormattingElement(at: index)
            return
        }
        closeThrough(name)
    }

    private func text(_ value: String) {
        guard !value.isEmpty else { return }
        if framesetMode != .none, templateRoots.isEmpty {
            if current.tag == "noframes" {
                appendText(value)
                return
            }
            let whitespace = String(decoding: value.utf8.filter(Tokenizer.isASCIIWhitespace), as: UTF8.self)
            if !whitespace.isEmpty {
                let target = framesetMode == .afterAfterFrameset ? (html ?? current) : current
                appendText(whitespace, to: target)
            }
            return
        }
        // The tokenizer coalesces character tokens. Only the initial HTML spaces
        // belong to the old insertion mode when text starts an implied body.
        if body == nil, current === document || current === html || current === head {
            let utf8 = value.utf8
            var split = utf8.startIndex
            while split < utf8.endIndex, Tokenizer.isASCIIWhitespace(utf8[split]) {
                utf8.formIndex(after: &split)
            }
            if head != nil, split != utf8.startIndex { appendText(String(value[..<split])) }
            guard split != utf8.endIndex else { return }
            ensureBody()
            framesetOk = false
            appendText(split == utf8.startIndex ? value : String(value[split...]))
            return
        }
        if templateRoots.isEmpty, body != nil, current.tag != "noframes",
            !value.utf8.allSatisfy(Tokenizer.isASCIIWhitespace)
        {
            framesetOk = false
        }
        if isInTableContext, fostersContent, !value.allSatisfy(\.isWhitespace) {
            if isInColumnGroup { popStack() }
            fosterText(value)
            return
        }
        // Text after `</body>` or `</html>` is still processed by the "in body"
        // rules, so it belongs to the body rather than the html element or Document.
        if fragmentContext == nil, let body, current === document || current === html {
            appendText(value, to: body)
            return
        }
        appendText(value)
    }

    private func appendText(_ value: String, to parent: Node? = nil) {
        let target = parent ?? current
        let index =
            parent == nil ? (insertion?.index(in: target) ?? target.children.count) : target.children.count
        if index > 0, target.children[index - 1].tag == "#text" {
            target.children[index - 1].data += value
        } else {
            append(makeNode(tag: "#text", data: value), to: target)
        }
    }

    private func closeForStartTag(_ name: String) {
        if Self.blockElements.contains(name) {
            closeInScope(Self.pTags, before: Self.pBoundaries)
            return
        }
        // HTML §13.2.6.4.11. The parts of a table end an open caption.
        if Self.captionEndTags.contains(name) {
            closeInScope(Self.captionTags, before: Self.tableBoundaries)
        }
        switch name {
        case "li":
            closeInScope(Self.liTags, before: Self.liBoundaries)
        case "dt", "dd":
            closeInScope(Self.dlItemTags, before: Self.dlBoundaries)
        case "tbody", "thead", "tfoot":
            closeInScope(Self.tableSectionTags, before: Self.tableBoundaries)
        case "tr":
            closeInScope(Self.trTags, before: Self.tableBoundaries)
        case "td", "th":
            closeInScope(Self.cellTags, before: Self.cellBoundaries)
        case "option", "optgroup":
            if current.tag == "option" { popStack() }
            if name == "optgroup", current.tag == "optgroup",
                fragmentContext?.tag == "select" || scope.contains(where: { $0.tag == "select" })
            {
                popStack()
            }
        default:
            break
        }
    }

    private func closeInScope(_ tags: Set<String>, before boundaries: Set<String>) {
        for index in scope.indices.reversed() {
            let name = stack[index].tag
            if boundaries.contains(name) { return }
            if tags.contains(name) {
                removeStackSubrange(index..<stack.endIndex)
                return
            }
        }
    }

    private func closeThrough(_ tag: String) {
        let matches: (Node) -> Bool = {
            $0.tag == tag || ($0.namespace == .svg && $0.tag.asciiLowercased == tag)
        }
        guard let index = scope.lastIndex(where: matches) else { return }
        removeStackSubrange(index..<stack.count)
        if stack.isEmpty { resetStack([document]) }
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
            removeStackSubrange(formattingIndex..<stack.endIndex)
            return
        }

        if let block = afterFormatting.first(where: {
            Self.blockElements.contains($0.tag) || $0.tag == "button"
        }) {
            move(block, after: formatting, in: parent)
            let clone = copyFormattingElement(formatting)
            let previousChildren = block.children
            block.children.removeAll(keepingCapacity: true)
            block.append(clone)
            for child in previousChildren { clone.append(child) }
            guard let blockIndex = stack.firstIndex(where: { $0 === block }) else { return }
            removeStackSubrange(formattingIndex..<blockIndex)
            return
        }

        removeStackSubrange(formattingIndex..<stack.endIndex)
        var insertionParent = parent
        for node in afterFormatting where Self.formattingElements.contains(node.tag) {
            let clone = copyFormattingElement(node)
            insertionParent.append(clone)
            insertionParent = clone
            pushStack(clone)
        }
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
        guard tableDepth > 0 else { return nil }
        return scope.lastIndex(where: { $0.tag == "table" })
    }

    /// The in-table insertion modes do not apply inside a cell or caption.
    private var isInTableContext: Bool {
        guard tableDepth > 0, current.namespace == .html, let tableIndex else { return false }
        let descendants = stack[stack.index(after: tableIndex)..<stack.endIndex]
        return !descendants.contains {
            switch $0.tag {
            case "caption", "select", "td", "th": true
            default: false
            }
        }
    }

    private var isInColumnGroup: Bool { current.tag == "colgroup" && current.namespace == .html }

    private var shouldCloseTableForNewTable: Bool {
        guard let tableIndex else { return false }
        let tableAndDescendants = stack[tableIndex..<stack.endIndex]
        return isInTableContext || tableAndDescendants.contains { $0.tag == "option" || $0.tag == "select" }
    }

    private var hasTableAncestorAboveCurrent: Bool {
        guard let tableIndex else { return false }
        return tableIndex < stack.index(before: stack.endIndex)
    }

    private var hasSelectOrOptionAboveTable: Bool {
        guard let tableIndex else { return false }
        return stack[stack.index(after: tableIndex)..<stack.endIndex]
            .contains { $0.tag == "option" || $0.tag == "select" }
    }

    private func popToTable() {
        guard let tableIndex else { return }
        removeStackSubrange(stack.index(after: tableIndex)..<stack.endIndex)
    }

    private func closeActiveTable() {
        guard let tableIndex else { return }
        removeStackSubrange(tableIndex..<stack.endIndex)
        if stack.isEmpty { resetStack([document]) }
    }

    /// HTML §13.2.6.1. Content inside an element that already moved out of the table stays in it.
    private var fostersContent: Bool {
        ["table", "colgroup", "tbody", "tfoot", "thead", "tr"].contains(current.tag)
    }

    private func fosterAppend(_ node: Node) {
        guard fostersContent, let tableIndex, let parent = stack[tableIndex].parent,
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
        let name = namespace == .svg ? svgElementNames[tag] ?? tag : tag
        return makeNode(tag: name, namespace: namespace, attributes: adjusted)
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
            switch node.tag {
            case "desc", "foreignObject", "title": return true
            default: return false
            }
        case .mathML:
            if node.tag == "annotation-xml", let encoding = node["encoding"]?.asciiLowercased {
                return encoding == "text/html" || encoding == "application/xhtml+xml"
            }
            switch node.tag {
            case "mi", "mo", "mn", "ms", "mtext": return tag != "mglyph" && tag != "malignmark"
            default: return false
            }
        default: return false
        }
    }

    private func shouldExitForeignContent(for tag: String) -> Bool {
        guard adjustedCurrent.namespace != .html, !isHTMLIntegrationPoint(adjustedCurrent, for: tag) else {
            return false
        }
        return Self.foreignExitTags.contains(tag)
    }

    private func popForeignContent(for tag: String) {
        while stack.count > 1, current.namespace != .html, !isHTMLIntegrationPoint(current, for: tag) {
            popStack()
        }
    }

    @discardableResult
    private func ensureHTML() -> Node {
        if let html { return html }
        let node = makeNode(tag: "html")
        document.append(node)
        html = node
        resetStack([document, node])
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
        resetStack([document, ensureHTML(), node])
        return node
    }

    private func ensureTableRow() {
        if adjustedCurrent.tag == "table" {
            let section = makeNode(tag: "tbody")
            append(section, to: current)
            pushStack(section)
        }
        switch adjustedCurrent.tag {
        case "tbody", "thead", "tfoot":
            let row = makeNode(tag: "tr")
            append(row, to: current)
            pushStack(row)
        default:
            break
        }
    }
}

// HTML §13.2.6. Restore the case lost during HTML tokenization only for
// the SVG attribute names in the adjustment table.
/// HTML §13.2.6.5. The tokenizer lowercases tag names, and these SVG elements have capitals.
private let svgElementNames = Dictionary(
    uniqueKeysWithValues: [
        "altGlyph", "altGlyphDef", "altGlyphItem", "animateColor", "animateMotion", "animateTransform",
        "clipPath", "feBlend", "feColorMatrix", "feComponentTransfer", "feComposite", "feConvolveMatrix",
        "feDiffuseLighting", "feDisplacementMap", "feDistantLight", "feDropShadow", "feFlood", "feFuncA",
        "feFuncB", "feFuncG", "feFuncR", "feGaussianBlur", "feImage", "feMerge", "feMergeNode",
        "feMorphology", "feOffset", "fePointLight", "feSpecularLighting", "feSpotLight", "feTile",
        "feTurbulence", "foreignObject", "glyphRef", "linearGradient", "radialGradient", "textPath",
    ].map { ($0.lowercased(), $0) }
)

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
