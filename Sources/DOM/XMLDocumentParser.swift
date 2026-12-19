/// Parses XML 1.0 (Fifth Edition) with Namespaces in XML 1.0 into a DOM document.
///
/// External entities and DTD internal subset declarations are skipped without
/// fetching or expanding entity definitions.
package struct XMLDocumentParser {
    package struct ParseError: Error, Sendable, Equatable {
        package let message: String
        package let line: Int
        package let column: Int

        package init(message: String, line: Int, column: Int) {
            self.message = message
            self.line = line
            self.column = column
        }

        var description: String {
            "XML Parsing Error at line \(line), column \(column): \(message)"
        }
    }

    package static func parse(_ source: String, contentType: Node.ContentType = .xml) -> Node {
        switch parseResult(source, contentType: contentType) {
        case .success(let document):
            return document
        case .failure(let error):
            return makeErrorDocument(error, contentType: contentType)
        }
    }

    package static func parseStrict(_ source: String, contentType: Node.ContentType = .xml) -> Node? {
        switch parseResult(source, contentType: contentType) {
        case .success(let document): document
        case .failure: nil
        }
    }

    package static func parseResult(
        _ source: String,
        contentType: Node.ContentType = .xml
    ) -> Result<Node, ParseError> {
        var parser = Scanner(source: source, contentType: contentType)
        do throws(ParseError) {
            return .success(try parser.parseDocument())
        } catch {
            return .failure(error)
        }
    }

    package static func makeErrorDocument(_ error: ParseError, contentType: Node.ContentType) -> Node {
        let document = Node(tag: "#document")
        document.xmlMetadata = .xmlDocument(contentType)
        let element = Node(
            tag: "parsererror",
            namespace: .other("http://www.mozilla.org/newlayout/xml/parsererror.xml")
        )
        element.ownerDocument = document
        let text = Node(tag: "#text", data: error.description)
        text.ownerDocument = document
        element.append(text)
        document.append(element)
        return document
    }

    private struct NamespaceScope {
        var defaultURI: String?
        var bindings: [String: String] = [:]
    }

    private struct RawAttribute {
        let name: String
        let prefix: String?
        let localName: String
        let value: String
        let line: Int
        let column: Int
    }

    private struct Scanner {
        private let scalars: [Unicode.Scalar]
        private var index = 0
        private var line = 1
        private var column = 1
        private let document: Node
        private var stack: [(node: Node, qualifiedName: String, scope: NamespaceScope)] = []
        private var pendingText = ""

        init(source: String, contentType: Node.ContentType) {
            let raw = Array(source.unicodeScalars)
            var offset = raw.first?.value == 0xFEFF ? 1 : 0
            var normalized: [Unicode.Scalar] = []
            normalized.reserveCapacity(raw.count - offset)
            while offset < raw.count {
                if raw[offset].value == 0x0D {
                    normalized.append("\n")
                    if offset + 1 < raw.count && raw[offset + 1].value == 0x0A { offset += 1 }
                } else {
                    normalized.append(raw[offset])
                }
                offset += 1
            }
            self.scalars = normalized
            self.document = Node(tag: "#document")
            self.document.xmlMetadata = .xmlDocument(contentType)
        }

        private var isAtEnd: Bool { index >= scalars.count }
        private var current: Unicode.Scalar? { index < scalars.count ? scalars[index] : nil }

        private var currentParent: Node { stack.last?.node ?? document }
        private var currentScope: NamespaceScope { stack.last?.scope ?? NamespaceScope() }

        private func fail(_ message: String, line: Int? = nil, column: Int? = nil) -> ParseError {
            ParseError(message: message, line: line ?? self.line, column: column ?? self.column)
        }

        private mutating func advance() -> Unicode.Scalar? {
            guard index < scalars.count else { return nil }
            let scalar = scalars[index]
            index += 1
            if scalar.value == 0x0A {
                line += 1
                column = 1
            } else {
                column += 1
            }
            return scalar
        }

        private func startsWith(_ literal: String) -> Bool {
            let target = literal.unicodeScalars
            guard index + target.count <= scalars.count else { return false }
            var offset = index
            for scalar in target {
                if scalars[offset] != scalar { return false }
                offset += 1
            }
            return true
        }

        private mutating func consume(_ literal: String) -> Bool {
            guard startsWith(literal) else { return false }
            for _ in literal.unicodeScalars { _ = advance() }
            return true
        }

        private mutating func skipWhitespace() -> Bool {
            let start = index
            while let scalar = current, Self.isWhitespace(scalar) {
                _ = advance()
            }
            return index > start
        }

        private mutating func flushText() throws(ParseError) {
            guard !pendingText.isEmpty else { return }
            let text = pendingText
            pendingText = ""
            guard !stack.isEmpty else {
                if text.unicodeScalars.contains(where: { !Self.isWhitespace($0) }) {
                    throw fail("Character data outside root element")
                }
                return
            }
            let node = Node(tag: "#text", data: text)
            node.ownerDocument = document
            currentParent.append(node)
        }

        mutating func parseDocument() throws(ParseError) -> Node {
            if startsWith("<?xml") && isXMLDeclBoundary(at: index + 5) {
                try parseXMLDeclaration()
            }

            var hasDoctype = false
            var hasRoot = false

            while !isAtEnd {
                if consume("<!--") {
                    try flushText()
                    try parseComment()
                } else if consume("<![CDATA[") {
                    guard !stack.isEmpty else {
                        throw fail("CDATA section outside root element")
                    }
                    try flushText()
                    try parseCDATA()
                } else if consume("<?") {
                    try flushText()
                    try parseProcessingInstruction()
                } else if consume("<!DOCTYPE") {
                    guard stack.isEmpty, !hasRoot, !hasDoctype else {
                        throw fail("Unexpected DOCTYPE declaration")
                    }
                    hasDoctype = true
                    try parseDoctype()
                } else if consume("</") {
                    try flushText()
                    try parseEndTag()
                } else if consume("<") {
                    try flushText()
                    if stack.isEmpty {
                        if hasRoot { throw fail("Multiple root elements") }
                        hasRoot = true
                    }
                    try parseStartTag()
                } else if consume("&") {
                    guard !stack.isEmpty else {
                        throw fail("Reference outside root element")
                    }
                    pendingText.append(try parseReference())
                } else {
                    guard let scalar = advance() else { break }
                    guard Self.isXMLChar(scalar) else {
                        throw fail(
                            "Invalid XML character U+\(String(scalar.value, radix: 16, uppercase: true))"
                        )
                    }
                    if scalar.value == 0x5D && startsWith("]>") {
                        throw fail("Unescaped ']]>' in character data")
                    }
                    if stack.isEmpty {
                        guard Self.isWhitespace(scalar) else {
                            throw fail("Unexpected content outside root element")
                        }
                    } else {
                        pendingText.append(Character(scalar))
                    }
                }
            }

            try flushText()
            if let unclosed = stack.last {
                throw fail("Unclosed element <\(unclosed.qualifiedName)>")
            }
            guard hasRoot else {
                throw fail("Empty XML document")
            }
            return document
        }

        private func isXMLDeclBoundary(at offset: Int) -> Bool {
            guard offset < scalars.count else { return false }
            let next = scalars[offset]
            return Self.isWhitespace(next) || next == "?"
        }

        private mutating func parseXMLDeclaration() throws(ParseError) {
            _ = consume("<?xml")
            guard skipWhitespace() else {
                throw fail("Expected whitespace after '<?xml'")
            }
            let versionName = try parseName()
            guard versionName == "version" else {
                throw fail("Expected 'version' in XML declaration")
            }
            try parseDeclarationEquals()
            _ = try parseQuotedLiteral()

            var hadSpace = skipWhitespace()
            if startsWith("encoding") {
                guard hadSpace else { throw fail("Expected whitespace before 'encoding'") }
                _ = consume("encoding")
                try parseDeclarationEquals()
                _ = try parseQuotedLiteral()
                hadSpace = skipWhitespace()
            }
            if startsWith("standalone") {
                guard hadSpace else { throw fail("Expected whitespace before 'standalone'") }
                _ = consume("standalone")
                try parseDeclarationEquals()
                let value = try parseQuotedLiteral()
                guard value == "yes" || value == "no" else {
                    throw fail("Invalid standalone value '\(value)'")
                }
                _ = skipWhitespace()
            }
            guard consume("?>") else {
                throw fail("Unterminated XML declaration")
            }
        }

        private mutating func parseDeclarationEquals() throws(ParseError) {
            _ = skipWhitespace()
            guard consume("=") else { throw fail("Expected '=' in XML declaration") }
            _ = skipWhitespace()
        }

        private mutating func parseQuotedLiteral() throws(ParseError) -> String {
            guard let quote = advance(), quote == "\"" || quote == "'" else {
                throw fail("Expected quoted value")
            }
            var result = ""
            while let scalar = advance() {
                if scalar == quote { return result }
                guard Self.isXMLChar(scalar) else { throw fail("Invalid XML character in literal") }
                result.append(Character(scalar))
            }
            throw fail("Unterminated quoted literal")
        }

        private mutating func parseComment() throws(ParseError) {
            let startLine = line
            let startColumn = column
            var data = ""
            while !isAtEnd {
                if consume("-->") {
                    let node = Node(tag: "#comment", data: data)
                    node.ownerDocument = document
                    currentParent.append(node)
                    return
                }
                if startsWith("--") {
                    throw fail("'--' is not permitted within comments")
                }
                guard let scalar = advance() else { break }
                guard Self.isXMLChar(scalar) else {
                    throw fail("Invalid XML character in comment")
                }
                data.append(Character(scalar))
            }
            throw fail("Unterminated comment", line: startLine, column: startColumn)
        }

        private mutating func parseCDATA() throws(ParseError) {
            let startLine = line
            let startColumn = column
            var data = ""
            while !isAtEnd {
                if consume("]]>") {
                    let node = Node(tag: "#cdata-section", data: data)
                    node.ownerDocument = document
                    currentParent.append(node)
                    return
                }
                guard let scalar = advance() else { break }
                guard Self.isXMLChar(scalar) else {
                    throw fail("Invalid XML character in CDATA section")
                }
                data.append(Character(scalar))
            }
            throw fail("Unterminated CDATA section", line: startLine, column: startColumn)
        }

        private mutating func parseProcessingInstruction() throws(ParseError) {
            let startLine = line
            let startColumn = column
            let target = try parseName()
            if target.lowercased() == "xml" {
                throw fail(
                    "Reserved processing instruction target '\(target)'",
                    line: startLine,
                    column: startColumn
                )
            }
            var data = ""
            if !consume("?>") {
                guard skipWhitespace() else {
                    throw fail("Expected whitespace after processing instruction target")
                }
                var closed = false
                while !isAtEnd {
                    if consume("?>") {
                        closed = true
                        break
                    }
                    guard let scalar = advance() else { break }
                    guard Self.isXMLChar(scalar) else {
                        throw fail("Invalid XML character in processing instruction")
                    }
                    data.append(Character(scalar))
                }
                guard closed else {
                    throw fail("Unterminated processing instruction", line: startLine, column: startColumn)
                }
            }
            let node = Node(tag: "#processing-instruction", data: data)
            node.xmlMetadata = .instruction(target)
            node.ownerDocument = document
            currentParent.append(node)
        }

        private mutating func parseDoctype() throws(ParseError) {
            let startLine = line
            let startColumn = column
            guard skipWhitespace() else {
                throw fail("Expected whitespace after '<!DOCTYPE'")
            }
            let name = try parseName()
            _ = skipWhitespace()
            var publicID = ""
            var systemID = ""
            if consume("PUBLIC") {
                guard skipWhitespace() else { throw fail("Expected whitespace after PUBLIC") }
                publicID = try parseQuotedLiteral()
                guard skipWhitespace() else { throw fail("Expected whitespace after public identifier") }
                systemID = try parseQuotedLiteral()
                _ = skipWhitespace()
            } else if consume("SYSTEM") {
                guard skipWhitespace() else { throw fail("Expected whitespace after SYSTEM") }
                systemID = try parseQuotedLiteral()
                _ = skipWhitespace()
            }
            if consume("[") {
                try skipDoctypeInternalSubset()
                _ = skipWhitespace()
            }
            guard consume(">") else {
                throw fail("Unterminated DOCTYPE declaration", line: startLine, column: startColumn)
            }
            let doctype = Node(tag: "#doctype", data: name)
            doctype.doctypeIdentifiers = Node.DoctypeIdentifiers(publicID: publicID, systemID: systemID)
            doctype.ownerDocument = document
            document.append(doctype)
        }

        private mutating func skipDoctypeInternalSubset() throws(ParseError) {
            let startLine = line
            let startColumn = column
            while !isAtEnd {
                if consume("]") { return }
                if consume("<!--") {
                    while !consume("-->") {
                        guard advance() != nil else {
                            throw fail(
                                "Unterminated comment in DOCTYPE",
                                line: startLine,
                                column: startColumn
                            )
                        }
                    }
                } else if consume("<?") {
                    while !consume("?>") {
                        guard advance() != nil else {
                            throw fail("Unterminated PI in DOCTYPE", line: startLine, column: startColumn)
                        }
                    }
                } else if consume("<!") {
                    while !isAtEnd {
                        guard let scalar = advance() else { break }
                        if scalar == "\"" || scalar == "'" {
                            while let inner = advance(), inner != scalar {}
                        } else if scalar == ">" {
                            break
                        }
                    }
                } else if let scalar = advance() {
                    if scalar == "\"" || scalar == "'" {
                        while let inner = advance(), inner != scalar {}
                    }
                }
            }
            throw fail("Unterminated DOCTYPE internal subset", line: startLine, column: startColumn)
        }

        private mutating func parseStartTag() throws(ParseError) {
            let tagLine = line
            let tagColumn = column
            let (rawName, prefix, localName) = try parseQName()

            var rawAttributes: [RawAttribute] = []
            var seenRawNames = Set<String>()
            var selfClosing = false

            while true {
                let hadSpace = skipWhitespace()
                if consume("/>") {
                    selfClosing = true
                    break
                }
                if consume(">") {
                    break
                }
                guard hadSpace else {
                    throw fail("Expected whitespace or '>' in start tag <\(rawName)>")
                }
                let attrLine = line
                let attrColumn = column
                let (attrName, attrPrefix, attrLocal) = try parseQName()
                guard seenRawNames.insert(attrName).inserted else {
                    throw fail(
                        "Duplicate attribute '\(attrName)' on <\(rawName)>",
                        line: attrLine,
                        column: attrColumn
                    )
                }
                _ = skipWhitespace()
                guard consume("=") else {
                    throw fail(
                        "Expected '=' after attribute '\(attrName)'",
                        line: attrLine,
                        column: attrColumn
                    )
                }
                _ = skipWhitespace()
                let value = try parseAttributeValue()
                rawAttributes.append(
                    RawAttribute(
                        name: attrName,
                        prefix: attrPrefix,
                        localName: attrLocal,
                        value: value,
                        line: attrLine,
                        column: attrColumn
                    )
                )
            }

            var scope = currentScope
            for attr in rawAttributes {
                if attr.prefix == nil && attr.localName == "xmlns" {
                    if attr.value == QualifiedName.xml || attr.value == QualifiedName.xmlns {
                        throw fail(
                            "Invalid default namespace '\(attr.value)'",
                            line: attr.line,
                            column: attr.column
                        )
                    }
                    scope.defaultURI = attr.value.isEmpty ? nil : attr.value
                } else if attr.prefix == "xmlns" {
                    guard !attr.value.isEmpty else {
                        throw fail(
                            "Cannot undeclare namespace prefix '\(attr.localName)'",
                            line: attr.line,
                            column: attr.column
                        )
                    }
                    if attr.localName == "xmlns" {
                        throw fail("Cannot declare 'xmlns' prefix", line: attr.line, column: attr.column)
                    }
                    if attr.localName == "xml" && attr.value != QualifiedName.xml {
                        throw fail("Invalid namespace for 'xml' prefix", line: attr.line, column: attr.column)
                    }
                    if attr.localName != "xml" && attr.value == QualifiedName.xml {
                        throw fail(
                            "Cannot bind '\(attr.localName)' to XML namespace",
                            line: attr.line,
                            column: attr.column
                        )
                    }
                    if attr.value == QualifiedName.xmlns {
                        throw fail(
                            "Cannot bind '\(attr.localName)' to xmlns namespace",
                            line: attr.line,
                            column: attr.column
                        )
                    }
                    scope.bindings[attr.localName] = attr.value
                }
            }

            let elementURI: String?
            if let prefix {
                if prefix == "xmlns" {
                    throw fail("Element prefix cannot be 'xmlns'", line: tagLine, column: tagColumn)
                }
                guard let resolved = resolvePrefix(prefix, in: scope) else {
                    throw fail(
                        "Unbound namespace prefix '\(prefix)' on <\(rawName)>",
                        line: tagLine,
                        column: tagColumn
                    )
                }
                elementURI = resolved
            } else {
                elementURI = scope.defaultURI
            }

            var resolvedAttributes = AttributeList()
            for attr in rawAttributes {
                let qualified: QualifiedName
                if attr.prefix == nil && attr.localName == "xmlns" {
                    qualified = QualifiedName("xmlns", namespace: QualifiedName.xmlns, prefix: nil)
                } else if attr.prefix == "xmlns" {
                    qualified = QualifiedName(attr.localName, namespace: QualifiedName.xmlns, prefix: "xmlns")
                } else if let attrPrefix = attr.prefix {
                    guard let attrURI = resolvePrefix(attrPrefix, in: scope) else {
                        throw fail(
                            "Unbound namespace prefix '\(attrPrefix)' on attribute '\(attr.name)'",
                            line: attr.line,
                            column: attr.column
                        )
                    }
                    qualified = QualifiedName(attr.localName, namespace: attrURI, prefix: attrPrefix)
                } else {
                    qualified = QualifiedName(attr.localName, namespace: nil, prefix: nil)
                }
                if resolvedAttributes.entry(named: qualified) != nil {
                    throw fail(
                        "Duplicate expanded attribute '\(attr.name)' on <\(rawName)>",
                        line: attr.line,
                        column: attr.column
                    )
                }
                resolvedAttributes[qualified] = attr.value
            }

            let element = Node(
                tag: localName,
                namespace: NodeNamespace(uri: elementURI),
                attributes: resolvedAttributes
            )
            element.prefix = prefix
            element.ownerDocument = document
            currentParent.append(element)

            if !selfClosing {
                stack.append((node: element, qualifiedName: rawName, scope: scope))
            }
        }

        private mutating func parseEndTag() throws(ParseError) {
            let tagLine = line
            let tagColumn = column
            guard let open = stack.last else {
                throw fail("Unexpected closing tag", line: tagLine, column: tagColumn)
            }
            let (rawName, _, _) = try parseQName()
            _ = skipWhitespace()
            guard consume(">") else {
                throw fail("Expected '>' in closing tag </\(rawName)>", line: tagLine, column: tagColumn)
            }
            guard rawName == open.qualifiedName else {
                throw fail(
                    "Mismatched closing tag </\(rawName)>, expected </\(open.qualifiedName)>",
                    line: tagLine,
                    column: tagColumn
                )
            }
            stack.removeLast()
        }

        private func resolvePrefix(_ prefix: String, in scope: NamespaceScope) -> String? {
            if prefix == "xml" { return QualifiedName.xml }
            return scope.bindings[prefix]
        }

        private mutating func parseAttributeValue() throws(ParseError) -> String {
            let startLine = line
            let startColumn = column
            guard let quote = advance(), quote == "\"" || quote == "'" else {
                throw fail("Expected quoted attribute value")
            }
            var result = ""
            while let scalar = advance() {
                if scalar == quote { return result }
                if scalar == "<" {
                    throw fail("'<' is not permitted in attribute value")
                }
                if scalar == "&" {
                    result.append(try parseReference())
                } else if Self.isWhitespace(scalar) {
                    result.append(" ")
                } else if Self.isXMLChar(scalar) {
                    result.append(Character(scalar))
                } else {
                    throw fail("Invalid XML character in attribute value")
                }
            }
            throw fail("Unterminated attribute value", line: startLine, column: startColumn)
        }

        private mutating func parseReference() throws(ParseError) -> String {
            let startLine = line
            let startColumn = column
            if consume("#") {
                let hex = consume("x") || consume("X")
                var value: UInt32 = 0
                var digits = 0
                while let scalar = current, scalar != ";" {
                    let digit: UInt32?
                    if hex {
                        switch scalar.value {
                        case 0x30...0x39: digit = scalar.value - 0x30
                        case 0x41...0x46: digit = scalar.value - 0x41 + 10
                        case 0x61...0x66: digit = scalar.value - 0x61 + 10
                        default: digit = nil
                        }
                    } else {
                        digit = (0x30...0x39).contains(scalar.value) ? scalar.value - 0x30 : nil
                    }
                    guard let digit else {
                        throw fail("Invalid character reference", line: startLine, column: startColumn)
                    }
                    digits += 1
                    let (shifted, overflow1) = value.multipliedReportingOverflow(by: hex ? 16 : 10)
                    let (next, overflow2) = shifted.addingReportingOverflow(digit)
                    if overflow1 || overflow2 || next > 0x10FFFF {
                        throw fail("Character reference out of range", line: startLine, column: startColumn)
                    }
                    value = next
                    _ = advance()
                }
                guard digits > 0, consume(";") else {
                    throw fail("Unterminated character reference", line: startLine, column: startColumn)
                }
                guard let scalar = Unicode.Scalar(value), Self.isXMLChar(scalar) else {
                    throw fail("Invalid XML character reference", line: startLine, column: startColumn)
                }
                return String(scalar)
            }

            var name = ""
            while let scalar = current, scalar != ";" {
                guard Self.isNameChar(scalar) else {
                    throw fail("Invalid entity reference", line: startLine, column: startColumn)
                }
                name.append(Character(scalar))
                _ = advance()
            }
            guard consume(";") else {
                throw fail("Unterminated entity reference", line: startLine, column: startColumn)
            }
            switch name {
            case "amp": return "&"
            case "lt": return "<"
            case "gt": return ">"
            case "quot": return "\""
            case "apos": return "'"
            default:
                throw fail("Unknown entity reference '&\(name);'", line: startLine, column: startColumn)
            }
        }

        private mutating func parseName() throws(ParseError) -> String {
            guard let first = current, Self.isNameStartChar(first) else {
                throw fail("Expected XML name")
            }
            var result = String(first)
            _ = advance()
            while let scalar = current, Self.isNameChar(scalar) {
                result.append(Character(scalar))
                _ = advance()
            }
            return result
        }

        private mutating func parseQName() throws(ParseError) -> (
            name: String, prefix: String?, localName: String
        ) {
            let startLine = line
            let startColumn = column
            let name = try parseName()
            guard let colon = name.firstIndex(of: ":") else {
                return (name, nil, name)
            }
            let prefix = String(name[..<colon])
            let local = String(name[name.index(after: colon)...])
            guard !prefix.isEmpty, !local.isEmpty, !local.contains(":") else {
                throw fail("Invalid qualified name '\(name)'", line: startLine, column: startColumn)
            }
            return (name, prefix, local)
        }

        private static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.value {
            case 0x20, 0x09, 0x0A, 0x0D: true
            default: false
            }
        }

        private static func isXMLChar(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.value {
            case 0x09, 0x0A, 0x0D, 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF: true
            default: false
            }
        }

        private static func isNameStartChar(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.value {
            case 0x3A, 0x41...0x5A, 0x5F, 0x61...0x7A, 0xC0...0xD6, 0xD8...0xF6, 0xF8...0x2FF,
                0x370...0x37D, 0x37F...0x1FFF, 0x200C...0x200D, 0x2070...0x218F, 0x2C00...0x2FEF,
                0x3001...0xD7FF, 0xF900...0xFDCF, 0xFDF0...0xFFFD, 0x10000...0xEFFFF:
                true
            default: false
            }
        }

        private static func isNameChar(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.value {
            case 0x2D, 0x2E, 0x30...0x39, 0xB7, 0x300...0x36F, 0x203F...0x2040: true
            default: isNameStartChar(scalar)
            }
        }
    }
}
