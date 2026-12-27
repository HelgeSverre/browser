/// Parses XML 1.0 (Fifth Edition) with Namespaces in XML 1.0 into a DOM document.
///
/// Supports internal DTD subset `<!ENTITY>` general entity expansion and `<!ATTLIST>`
/// default/`#FIXED` attributes and attribute-value normalization. External entities and
/// parameter entities are skipped without fetching.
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
        var value: String
        let line: Int
        let column: Int
    }

    private struct AttributeDeclaration {
        let name: String
        let isCDATA: Bool
        let defaultRawValue: String?
        let isFixed: Bool
        let line: Int
        let column: Int
    }

    private struct ElementAttlist {
        var declarations: [AttributeDeclaration] = []
        var byName: [String: AttributeDeclaration] = [:]
    }

    private struct Scanner {
        /// Security guard against exponential/quadratic entity amplification (Billion Laughs).
        /// Limits both nesting depth and total expanded scalars relative to document size,
        /// allowing legitimate documents of any size while aborting disproportionate blowup.
        private static let maxEntityExpansionDepth = 64
        private static let entityExpansionActivationThreshold = 65_536
        private static let maxEntityAmplificationFactor = 64

        private var scalars: [Unicode.Scalar]
        private let documentScalarCount: Int
        private var index = 0
        private var line = 1
        private var column = 1
        private let document: Node
        private var stack: [(node: Node, qualifiedName: String, scope: NamespaceScope)] = []
        private var pendingText = ""

        private var declaredEntities: Set<String> = []
        private var generalEntities: [String: String] = [:]
        private var externalEntities: Set<String> = []
        private var unparsedEntities: Set<String> = []
        private var attlists: [String: ElementAttlist] = [:]

        private var activeEntities: Set<String> = []
        private var entityExpansionDepth = 0
        private var totalEntityExpandedScalars = 0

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
            self.documentScalarCount = normalized.count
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
                    try parseContentReference()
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
                try parseDoctypeInternalSubset()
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

        private mutating func parseDoctypeInternalSubset() throws(ParseError) {
            let startLine = line
            let startColumn = column
            while !isAtEnd {
                _ = skipWhitespace()
                if consume("]") { return }
                if consume("<!--") {
                    try skipDTDComment()
                } else if consume("<?") {
                    try skipDTDProcessingInstruction()
                } else if consume("%") {
                    // Gracefully skip parameter entity references in internal subset.
                    _ = try parseName()
                    guard consume(";") else {
                        throw fail("Unterminated parameter entity reference in DOCTYPE")
                    }
                } else if startsWith("<!ENTITY") && isDTDKeywordBoundary(at: index + 8) {
                    _ = consume("<!ENTITY")
                    try parseEntityDecl()
                } else if startsWith("<!ATTLIST") && isDTDKeywordBoundary(at: index + 9) {
                    _ = consume("<!ATTLIST")
                    try parseAttlistDecl()
                } else if consume("<!") {
                    try skipMarkupDeclaration()
                } else {
                    throw fail(
                        "Unexpected token in DOCTYPE internal subset",
                        line: line,
                        column: column
                    )
                }
            }
            throw fail("Unterminated DOCTYPE internal subset", line: startLine, column: startColumn)
        }

        private func isDTDKeywordBoundary(at offset: Int) -> Bool {
            guard offset < scalars.count else { return false }
            return Self.isWhitespace(scalars[offset])
        }

        private mutating func skipDTDComment() throws(ParseError) {
            let startLine = line
            let startColumn = column
            while !isAtEnd {
                if consume("-->") { return }
                if startsWith("--") {
                    throw fail("'--' is not permitted within comments")
                }
                guard let scalar = advance() else { break }
                guard Self.isXMLChar(scalar) else {
                    throw fail("Invalid XML character in comment")
                }
            }
            throw fail("Unterminated comment in DOCTYPE", line: startLine, column: startColumn)
        }

        private mutating func skipDTDProcessingInstruction() throws(ParseError) {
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
            if consume("?>") { return }
            guard skipWhitespace() else {
                throw fail("Expected whitespace after processing instruction target")
            }
            while !isAtEnd {
                if consume("?>") { return }
                guard let scalar = advance() else { break }
                guard Self.isXMLChar(scalar) else {
                    throw fail("Invalid XML character in processing instruction")
                }
            }
            throw fail("Unterminated PI in DOCTYPE", line: startLine, column: startColumn)
        }

        private mutating func skipMarkupDeclaration() throws(ParseError) {
            let startLine = line
            let startColumn = column
            while !isAtEnd {
                guard let scalar = advance() else { break }
                if scalar == "\"" || scalar == "'" {
                    var closed = false
                    while let inner = advance() {
                        if inner == scalar {
                            closed = true
                            break
                        }
                    }
                    guard closed else {
                        throw fail(
                            "Unterminated literal in DOCTYPE declaration",
                            line: startLine,
                            column: startColumn
                        )
                    }
                } else if scalar == ">" {
                    return
                }
            }
            throw fail("Unterminated DOCTYPE declaration", line: startLine, column: startColumn)
        }

        private mutating func parseEntityDecl() throws(ParseError) {
            let startLine = line
            let startColumn = column
            guard skipWhitespace() else {
                throw fail("Expected whitespace after '<!ENTITY'", line: startLine, column: startColumn)
            }
            if consume("%") {
                // Gracefully skip parameter entity declarations.
                try skipMarkupDeclaration()
                return
            }
            let name = try parseName()
            guard skipWhitespace() else {
                throw fail("Expected whitespace after entity name '\(name)'")
            }
            if current == "\"" || current == "'" {
                let value = try parseEntityValue()
                _ = skipWhitespace()
                guard consume(">") else {
                    throw fail(
                        "Unterminated ENTITY declaration '\(name)'",
                        line: startLine,
                        column: startColumn
                    )
                }
                // XML 1.0 §4.2: first declaration is binding.
                if declaredEntities.insert(name).inserted {
                    generalEntities[name] = value
                }
            } else if consume("SYSTEM") {
                guard skipWhitespace() else {
                    throw fail("Expected whitespace after SYSTEM in ENTITY '\(name)'")
                }
                _ = try parseQuotedLiteral()
                let isUnparsed = try parseOptionalNDataDecl()
                guard consume(">") else {
                    throw fail(
                        "Unterminated ENTITY declaration '\(name)'",
                        line: startLine,
                        column: startColumn
                    )
                }
                if declaredEntities.insert(name).inserted {
                    if isUnparsed {
                        unparsedEntities.insert(name)
                    } else {
                        externalEntities.insert(name)
                    }
                }
            } else if consume("PUBLIC") {
                guard skipWhitespace() else {
                    throw fail("Expected whitespace after PUBLIC in ENTITY '\(name)'")
                }
                _ = try parseQuotedLiteral()
                guard skipWhitespace() else {
                    throw fail("Expected whitespace after public identifier in ENTITY '\(name)'")
                }
                _ = try parseQuotedLiteral()
                let isUnparsed = try parseOptionalNDataDecl()
                guard consume(">") else {
                    throw fail(
                        "Unterminated ENTITY declaration '\(name)'",
                        line: startLine,
                        column: startColumn
                    )
                }
                if declaredEntities.insert(name).inserted {
                    if isUnparsed {
                        unparsedEntities.insert(name)
                    } else {
                        externalEntities.insert(name)
                    }
                }
            } else {
                throw fail("Expected entity value or external ID in ENTITY '\(name)'")
            }
        }

        private mutating func parseOptionalNDataDecl() throws(ParseError) -> Bool {
            let hadSpace = skipWhitespace()
            if startsWith("NDATA") && isDTDKeywordBoundary(at: index + 5) {
                guard hadSpace else {
                    throw fail("Expected whitespace before NDATA")
                }
                _ = consume("NDATA")
                guard skipWhitespace() else {
                    throw fail("Expected whitespace after NDATA")
                }
                _ = try parseName()
                _ = skipWhitespace()
                return true
            }
            return false
        }

        /// XML 1.0 §4.5: Expand character references immediately while bypassing general entity
        /// references so they remain intact in the entity's replacement text.
        private mutating func parseEntityValue() throws(ParseError) -> String {
            let startLine = line
            let startColumn = column
            guard let quote = advance(), quote == "\"" || quote == "'" else {
                throw fail("Expected quoted entity value")
            }
            var result = ""
            while let scalar = advance() {
                if scalar == quote { return result }
                if scalar == "&" {
                    if consume("#") {
                        result.append(try parseCharacterReference(startLine: line, startColumn: column))
                    } else {
                        let refName = try parseEntityReferenceName(startLine: line, startColumn: column)
                        result.append("&\(refName);")
                    }
                } else if Self.isXMLChar(scalar) {
                    result.append(Character(scalar))
                } else {
                    throw fail("Invalid XML character in entity value")
                }
            }
            throw fail("Unterminated entity value", line: startLine, column: startColumn)
        }

        private mutating func parseAttlistDecl() throws(ParseError) {
            let startLine = line
            let startColumn = column
            guard skipWhitespace() else {
                throw fail("Expected whitespace after '<!ATTLIST'", line: startLine, column: startColumn)
            }
            let elementName = try parseName()
            var entry = attlists[elementName] ?? ElementAttlist()

            while true {
                let hadSpace = skipWhitespace()
                if consume(">") {
                    attlists[elementName] = entry
                    return
                }
                guard hadSpace else {
                    throw fail(
                        "Expected whitespace or '>' in ATTLIST for '\(elementName)'",
                        line: line,
                        column: column
                    )
                }
                let attrLine = line
                let attrColumn = column
                let attrName = try parseName()
                guard skipWhitespace() else {
                    throw fail("Expected whitespace after attribute name '\(attrName)' in ATTLIST")
                }
                let isCDATA = try parseAttType()
                guard skipWhitespace() else {
                    throw fail("Expected whitespace after attribute type for '\(attrName)' in ATTLIST")
                }
                let (defaultRaw, isFixed) = try parseDefaultDecl()
                // XML 1.0 §3.3: first declaration for a given (element, attribute) is binding.
                if entry.byName[attrName] == nil {
                    let decl = AttributeDeclaration(
                        name: attrName,
                        isCDATA: isCDATA,
                        defaultRawValue: defaultRaw,
                        isFixed: isFixed,
                        line: attrLine,
                        column: attrColumn
                    )
                    entry.declarations.append(decl)
                    entry.byName[attrName] = decl
                }
            }
        }

        private mutating func parseAttType() throws(ParseError) -> Bool {
            if consume("(") {
                try parseEnumeratedValues(allowNmtoken: true)
                return false
            }
            let typeName = try parseName()
            switch typeName {
            case "CDATA":
                return true
            case "ID", "IDREF", "IDREFS", "ENTITY", "ENTITIES", "NMTOKEN", "NMTOKENS":
                return false
            case "NOTATION":
                guard skipWhitespace() else {
                    throw fail("Expected whitespace after NOTATION in ATTLIST")
                }
                guard consume("(") else {
                    throw fail("Expected '(' after NOTATION in ATTLIST")
                }
                try parseEnumeratedValues(allowNmtoken: false)
                return false
            default:
                throw fail("Unknown attribute type '\(typeName)' in ATTLIST")
            }
        }

        private mutating func parseEnumeratedValues(allowNmtoken: Bool) throws(ParseError) {
            _ = skipWhitespace()
            if allowNmtoken {
                _ = try parseNmtoken()
            } else {
                _ = try parseName()
            }
            while true {
                _ = skipWhitespace()
                if consume(")") { return }
                guard consume("|") else {
                    throw fail("Expected '|' or ')' in attribute enumeration")
                }
                _ = skipWhitespace()
                if allowNmtoken {
                    _ = try parseNmtoken()
                } else {
                    _ = try parseName()
                }
            }
        }

        private mutating func parseDefaultDecl() throws(ParseError) -> (raw: String?, isFixed: Bool) {
            if consume("#REQUIRED") || consume("#IMPLIED") {
                return (nil, false)
            }
            var isFixed = false
            if consume("#FIXED") {
                isFixed = true
                guard skipWhitespace() else {
                    throw fail("Expected whitespace after #FIXED")
                }
            }
            let raw = try parseRawAttributeLiteral()
            return (raw, isFixed)
        }

        private mutating func parseRawAttributeLiteral() throws(ParseError) -> String {
            let startLine = line
            let startColumn = column
            guard let quote = advance(), quote == "\"" || quote == "'" else {
                throw fail("Expected quoted attribute default value")
            }
            var result = ""
            while let scalar = advance() {
                if scalar == quote { return result }
                if scalar == "<" {
                    throw fail("'<' is not permitted in attribute value")
                }
                guard Self.isXMLChar(scalar) else {
                    throw fail("Invalid XML character in attribute default value")
                }
                result.append(Character(scalar))
            }
            throw fail("Unterminated attribute default value", line: startLine, column: startColumn)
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

            if let attlist = attlists[rawName] {
                // XML 1.0 §3.3.3: normalize non-CDATA explicit attribute values.
                for i in rawAttributes.indices {
                    if let decl = attlist.byName[rawAttributes[i].name], !decl.isCDATA {
                        rawAttributes[i].value = Self.normalizeNonCDATAAttributeValue(rawAttributes[i].value)
                    }
                }
                // Apply default / #FIXED attributes before namespace resolution (including xmlns).
                for decl in attlist.declarations {
                    guard let defaultRaw = decl.defaultRawValue, !seenRawNames.contains(decl.name) else {
                        continue
                    }
                    let expanded = try evaluateAttributeValue(
                        defaultRaw,
                        isCDATA: decl.isCDATA,
                        line: decl.line,
                        column: decl.column
                    )
                    let (qName, qPrefix, qLocal) = try splitQName(
                        decl.name,
                        line: decl.line,
                        column: decl.column
                    )
                    seenRawNames.insert(qName)
                    rawAttributes.append(
                        RawAttribute(
                            name: qName,
                            prefix: qPrefix,
                            localName: qLocal,
                            value: expanded,
                            line: decl.line,
                            column: decl.column
                        )
                    )
                }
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
                    try parseAttributeReference(into: &result)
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

        private mutating func evaluateAttributeValue(
            _ raw: String,
            isCDATA: Bool,
            line refLine: Int,
            column refColumn: Int
        ) throws(ParseError) -> String {
            let savedScalars = scalars
            let savedIndex = index
            let savedLine = line
            let savedColumn = column
            scalars = Array(raw.unicodeScalars)
            index = 0
            line = refLine
            column = refColumn
            defer {
                scalars = savedScalars
                index = savedIndex
                line = savedLine
                column = savedColumn
            }

            var result = ""
            while let scalar = advance() {
                if scalar == "<" {
                    throw fail("'<' is not permitted in attribute value", line: refLine, column: refColumn)
                }
                if scalar == "&" {
                    try parseAttributeReference(into: &result)
                } else if Self.isWhitespace(scalar) {
                    result.append(" ")
                } else if Self.isXMLChar(scalar) {
                    result.append(Character(scalar))
                } else {
                    throw fail("Invalid XML character in attribute value", line: refLine, column: refColumn)
                }
            }
            return isCDATA ? result : Self.normalizeNonCDATAAttributeValue(result)
        }

        private mutating func parseAttributeReference(into result: inout String) throws(ParseError) {
            let startLine = line
            let startColumn = column
            if consume("#") {
                result.append(try parseCharacterReference(startLine: startLine, startColumn: startColumn))
                return
            }
            let name = try parseEntityReferenceName(startLine: startLine, startColumn: startColumn)
            if let predefined = Self.predefinedEntity(name) {
                result.append(predefined)
                return
            }
            if let replacement = generalEntities[name] {
                try expandEntityInAttributeValue(
                    name: name,
                    replacement: replacement,
                    into: &result,
                    line: startLine,
                    column: startColumn
                )
                return
            }
            if externalEntities.contains(name) {
                throw fail(
                    "External entity reference '&\(name);' is not permitted in attribute value",
                    line: startLine,
                    column: startColumn
                )
            }
            if unparsedEntities.contains(name) {
                throw fail(
                    "Unparsed entity reference '&\(name);' is not permitted",
                    line: startLine,
                    column: startColumn
                )
            }
            throw fail("Unknown entity reference '&\(name);'", line: startLine, column: startColumn)
        }

        private mutating func parseContentReference() throws(ParseError) {
            let startLine = line
            let startColumn = column
            if consume("#") {
                pendingText.append(
                    try parseCharacterReference(startLine: startLine, startColumn: startColumn)
                )
                return
            }
            let name = try parseEntityReferenceName(startLine: startLine, startColumn: startColumn)
            if let predefined = Self.predefinedEntity(name) {
                pendingText.append(predefined)
                return
            }
            if let replacement = generalEntities[name] {
                try expandEntityInContent(
                    name: name,
                    replacement: replacement,
                    line: startLine,
                    column: startColumn
                )
                return
            }
            if externalEntities.contains(name) {
                // Non-validating parser skips external parsed entities without fetching.
                return
            }
            if unparsedEntities.contains(name) {
                throw fail(
                    "Unparsed entity reference '&\(name);' is not permitted",
                    line: startLine,
                    column: startColumn
                )
            }
            throw fail("Unknown entity reference '&\(name);'", line: startLine, column: startColumn)
        }

        private mutating func beginEntityExpansion(
            name: String,
            replacement: String,
            line refLine: Int,
            column refColumn: Int
        ) throws(ParseError) {
            guard !activeEntities.contains(name) else {
                throw fail(
                    "Recursive entity reference '&\(name);'",
                    line: refLine,
                    column: refColumn
                )
            }
            guard entityExpansionDepth < Self.maxEntityExpansionDepth else {
                throw fail(
                    "Entity expansion depth limit exceeded at '&\(name);'",
                    line: refLine,
                    column: refColumn
                )
            }
            let added = max(1, replacement.unicodeScalars.count)
            let (nextTotal, overflow) = totalEntityExpandedScalars.addingReportingOverflow(added)
            let budget = max(
                Self.entityExpansionActivationThreshold,
                documentScalarCount.multipliedReportingOverflow(by: Self.maxEntityAmplificationFactor)
                    .overflow
                    ? Int.max
                    : documentScalarCount * Self.maxEntityAmplificationFactor
            )
            if overflow || nextTotal > budget {
                throw fail(
                    "Entity expansion limit exceeded at '&\(name);'",
                    line: refLine,
                    column: refColumn
                )
            }
            totalEntityExpandedScalars = nextTotal
            entityExpansionDepth += 1
            activeEntities.insert(name)
        }

        private mutating func endEntityExpansion(name: String) {
            activeEntities.remove(name)
            entityExpansionDepth -= 1
        }

        private mutating func expandEntityInAttributeValue(
            name: String,
            replacement: String,
            into result: inout String,
            line refLine: Int,
            column refColumn: Int
        ) throws(ParseError) {
            try beginEntityExpansion(name: name, replacement: replacement, line: refLine, column: refColumn)
            let savedScalars = scalars
            let savedIndex = index
            let savedLine = line
            let savedColumn = column
            scalars = Array(replacement.unicodeScalars)
            index = 0
            line = refLine
            column = refColumn
            defer {
                scalars = savedScalars
                index = savedIndex
                line = savedLine
                column = savedColumn
                endEntityExpansion(name: name)
            }

            while let scalar = advance() {
                if scalar == "<" {
                    throw fail("'<' is not permitted in attribute value", line: refLine, column: refColumn)
                }
                if scalar == "&" {
                    try parseAttributeReference(into: &result)
                } else if Self.isWhitespace(scalar) {
                    result.append(" ")
                } else if Self.isXMLChar(scalar) {
                    result.append(Character(scalar))
                } else {
                    throw fail("Invalid XML character in attribute value", line: refLine, column: refColumn)
                }
            }
        }

        private mutating func expandEntityInContent(
            name: String,
            replacement: String,
            line refLine: Int,
            column refColumn: Int
        ) throws(ParseError) {
            try beginEntityExpansion(name: name, replacement: replacement, line: refLine, column: refColumn)
            let entryStackDepth = stack.count
            let savedScalars = scalars
            let savedIndex = index
            let savedLine = line
            let savedColumn = column
            scalars = Array(replacement.unicodeScalars)
            index = 0
            line = refLine
            column = refColumn
            defer {
                scalars = savedScalars
                index = savedIndex
                line = savedLine
                column = savedColumn
                endEntityExpansion(name: name)
            }

            while !isAtEnd {
                if consume("<!--") {
                    try flushText()
                    try parseComment()
                } else if consume("<![CDATA[") {
                    try flushText()
                    try parseCDATA()
                } else if consume("<?") {
                    try flushText()
                    try parseProcessingInstruction()
                } else if consume("</") {
                    guard stack.count > entryStackDepth else {
                        throw fail(
                            "Unexpected closing tag in entity '&\(name);'",
                            line: refLine,
                            column: refColumn
                        )
                    }
                    try flushText()
                    try parseEndTag()
                } else if consume("<") {
                    try flushText()
                    try parseStartTag()
                } else if consume("&") {
                    try parseContentReference()
                } else {
                    guard let scalar = advance() else { break }
                    guard Self.isXMLChar(scalar) else {
                        throw fail(
                            "Invalid XML character U+\(String(scalar.value, radix: 16, uppercase: true))",
                            line: refLine,
                            column: refColumn
                        )
                    }
                    if scalar.value == 0x5D && startsWith("]>") {
                        throw fail("Unescaped ']]>' in character data", line: refLine, column: refColumn)
                    }
                    pendingText.append(Character(scalar))
                }
            }

            guard stack.count == entryStackDepth else {
                throw fail(
                    "Unclosed element in entity '&\(name);'",
                    line: refLine,
                    column: refColumn
                )
            }
        }

        private mutating func parseCharacterReference(
            startLine: Int,
            startColumn: Int
        ) throws(ParseError) -> String {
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

        private mutating func parseEntityReferenceName(
            startLine: Int,
            startColumn: Int
        ) throws(ParseError) -> String {
            guard let first = current, Self.isNameStartChar(first) else {
                throw fail("Invalid entity reference", line: startLine, column: startColumn)
            }
            var name = String(first)
            _ = advance()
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
            return name
        }

        private static func predefinedEntity(_ name: String) -> String? {
            switch name {
            case "amp": "&"
            case "lt": "<"
            case "gt": ">"
            case "quot": "\""
            case "apos": "'"
            default: nil
            }
        }

        /// XML 1.0 §3.3.3: For non-CDATA attributes, strip leading/trailing #x20 and collapse
        /// consecutive #x20 sequences to a single #x20. Other whitespace scalars produced by
        /// character references (e.g. `&#x9;`, `&#xA;`, `&#xD;`) remain intact.
        private static func normalizeNonCDATAAttributeValue(_ value: String) -> String {
            var scalars = value.unicodeScalars[...]
            while scalars.first?.value == 0x20 {
                scalars = scalars.dropFirst()
            }
            while scalars.last?.value == 0x20 {
                scalars = scalars.dropLast()
            }
            var result = String.UnicodeScalarView()
            result.reserveCapacity(scalars.count)
            var inSpaceRun = false
            for scalar in scalars {
                if scalar.value == 0x20 {
                    if !inSpaceRun {
                        result.append(scalar)
                        inSpaceRun = true
                    }
                } else {
                    result.append(scalar)
                    inSpaceRun = false
                }
            }
            return String(result)
        }

        private mutating func parseNmtoken() throws(ParseError) -> String {
            guard let first = current, Self.isNameChar(first) else {
                throw fail("Expected XML Nmtoken")
            }
            var result = String(first)
            _ = advance()
            while let scalar = current, Self.isNameChar(scalar) {
                result.append(Character(scalar))
                _ = advance()
            }
            return result
        }

        private func splitQName(
            _ name: String,
            line startLine: Int,
            column startColumn: Int
        ) throws(ParseError) -> (name: String, prefix: String?, localName: String) {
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
