extension Node {
    package enum ContentType: String {
        case html = "text/html"
        case textXML = "text/xml"
        case xml = "application/xml"
        case xhtml = "application/xhtml+xml"
        case svg = "image/svg+xml"
    }

    package struct DoctypeIdentifiers {
        package let publicID: DOMString
        package let systemID: DOMString

        package init(publicID: String, systemID: String) {
            self.publicID = .unicode(publicID)
            self.systemID = .unicode(systemID)
        }

        init(publicID: DOMString, systemID: DOMString) {
            self.publicID = publicID
            self.systemID = systemID
        }
    }

    // Keep uncommon node properties in the same optional slot.
    indirect enum XMLMetadata {
        case document
        case xmlDocument(ContentType)
        case doctype(DoctypeIdentifiers)
        case instruction(String)
    }

    package var doctypeIdentifiers: DoctypeIdentifiers? {
        get {
            guard case .doctype(let ids) = xmlMetadata else { return nil }
            return ids
        }
        set { xmlMetadata = newValue.map(XMLMetadata.doctype) }
    }

    package var processingInstructionTarget: String? {
        guard case .instruction(let target) = xmlMetadata else { return nil }
        return target
    }

    package var contentType: ContentType {
        switch xmlMetadata {
        case .document: .xml
        case .xmlDocument(let type): type
        default: .html
        }
    }

    /// The Document constructor creates an XML document with the Document
    /// interface. Only the XML factory gives it the XMLDocument interface.
    package static func emptyDocument() -> Node {
        let document = Node(tag: "#document")
        document.xmlMetadata = .document
        return document
    }

    package var usesXMLDocumentInterface: Bool {
        if case .xmlDocument = xmlMetadata { return true }
        return false
    }

    package var isHTMLDocument: Bool { tag == "#document" && contentType == .html }
    package var usesHTMLCasing: Bool { namespace == .html && ownerDocument?.isHTMLDocument != false }

    /// DOM §4.6 validates the element before moving a doctype out of its old tree.
    package static func xmlDocument(
        namespace: NodeNamespace,
        name: String,
        doctype: Node?
    ) throws(CreationError) -> Node {
        let document = Node(tag: "#document")
        let type: ContentType =
            switch namespace {
            case .html: .xhtml
            case .svg: .svg
            default: .xml
            }
        document.xmlMetadata = .xmlDocument(type)
        let root = name.isEmpty ? nil : try document.createElement(named: name, namespace: namespace)
        if let doctype { document.append(doctype) }
        if let root { document.append(root) }
        return document
    }

    package func createDocumentType(name: DOMString, publicID: DOMString, systemID: DOMString)
        throws(CreationError) -> Node
    {
        guard !name.text.utf8.contains(where: { isHTMLSpace($0) || $0 == 0 || $0 == 62 })
        else { throw .invalidCharacter }
        let type = Node(tag: "#doctype", domData: name)
        type.doctypeIdentifiers = DoctypeIdentifiers(publicID: publicID, systemID: systemID)
        type.ownerDocument = self
        return type
    }

    package func createCDATASection(_ data: DOMString) throws(CreationError) -> Node {
        guard !isHTMLDocument else { throw .notSupported }
        guard !data.text.utf8.contains("]]>".utf8) else { throw .invalidCharacter }
        let section = Node(tag: "#cdata-section", domData: data)
        section.ownerDocument = self
        return section
    }

    package func createProcessingInstruction(target: DOMString, data: DOMString) throws(CreationError) -> Node
    {
        guard case .unicode(let name) = target, Self.isXMLName(name), !data.text.utf8.contains("?>".utf8)
        else { throw .invalidCharacter }
        let instruction = Node(tag: "#processing-instruction", domData: data)
        instruction.xmlMetadata = .instruction(name)
        instruction.ownerDocument = self
        return instruction
    }

    /// XML 1.0 (Fifth Edition) productions [4], [4a], and [5].
    private static func isXMLName(_ name: String) -> Bool {
        func startsName(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.value {
            case 0x3A, 0x41...0x5A, 0x5F, 0x61...0x7A, 0xC0...0xD6, 0xD8...0xF6, 0xF8...0x2FF,
                0x370...0x37D, 0x37F...0x1FFF, 0x200C...0x200D, 0x2070...0x218F, 0x2C00...0x2FEF,
                0x3001...0xD7FF, 0xF900...0xFDCF, 0xFDF0...0xFFFD, 0x10000...0xEFFFF:
                true
            default: false
            }
        }
        guard let first = name.unicodeScalars.first, startsName(first) else { return false }
        return name.unicodeScalars.dropFirst().allSatisfy {
            switch $0.value {
            case 0x2D, 0x2E, 0x30...0x39, 0xB7, 0x300...0x36F, 0x203F...0x2040: true
            default: startsName($0)
            }
        }
    }
}
