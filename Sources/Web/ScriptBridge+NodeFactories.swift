import DOM
import JavaScript
import Networking

/// A windowless document inherits the creator's origin, independently of its URL.
final class DocumentImplementation {
    let document: Node
    let origin: HTTPOrigin?
    let address: String
    let referrer: String
    /// The page that displays the document, when another realm wraps it.
    private(set) weak var framePage: Page?

    init(
        document: Node,
        origin: HTTPOrigin?,
        address: String,
        referrer: String = "",
        framePage: Page? = nil
    ) {
        self.document = document
        self.origin = origin
        self.address = address
        self.referrer = referrer
        self.framePage = framePage
    }

    static func from(_ value: JSValue) throws -> DocumentImplementation {
        guard case .object(let object) = value, let creator = object.hostState as? Self else {
            throw JSError.type("Expected a DOMImplementation")
        }
        return creator
    }
}

extension ScriptBridge {
    private func namespace(_ value: JSValue) throws -> NodeNamespace {
        switch value {
        case .null, .undefined: .other(nil)
        default: NodeNamespace(uri: try context.string(value))
        }
    }

    func installDOMImplementation(_ interface: JSHostInterface) {
        interface.method("hasFeature", length: 0) { receiver, _ in
            _ = try DocumentImplementation.from(receiver)
            return .boolean(true)
        }
        interface.method("createHTMLDocument", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let creator = try DocumentImplementation.from(receiver)
            let title: String?
            switch arguments.first {
            case nil, .undefined?: title = nil
            case let value?: title = try context.string(value)
            }
            return wrapNewDocument(.htmlDocument(title: title), origin: creator.origin)
        }
        interface.method("createDocumentType", length: 3) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let owner = try DocumentImplementation.from(receiver).document
            guard arguments.count >= 3 else { throw JSError.type("Expected a name and two identifiers") }
            let name = try context.domString(arguments[0])
            let publicID = try context.domString(arguments[1])
            let systemID = try context.domString(arguments[2])
            do {
                return wrapNewNode(
                    try owner.createDocumentType(name: name, publicID: publicID, systemID: systemID)
                )
            } catch let error as Node.CreationError {
                throw JSHostException(error.rawValue, "Invalid doctype name")
            }
        }
        interface.method("createDocument", length: 2) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let creator = try DocumentImplementation.from(receiver)
            guard arguments.count >= 2 else { throw JSError.type("Expected a namespace and qualified name") }
            let ns = try namespace(arguments[0])
            let name: String
            if case .null = arguments[1] { name = "" } else { name = try context.string(arguments[1]) }
            let doctype: Node?
            switch arguments.dropFirst(2).first {
            case nil, .undefined?, .null?: doctype = nil
            case let value?:
                let node = try wrappedNode(from: value)
                guard node.tag == "#doctype" else { throw JSError.type("Expected a DocumentType") }
                doctype = node
            }
            do {
                let document = try Node.xmlDocument(namespace: ns, name: name, doctype: doctype)
                return wrapNewDocument(document, origin: creator.origin)
            } catch let error as Node.CreationError {
                throw JSHostException(error.rawValue, "Invalid element name or namespace")
            }
        }
    }

    func installNodeFactories(on prototype: JSHostInterface) {
        let bridgeRef = selfRef
        var cachedTextPrototype: JSObject?
        prototype.method("createElement", length: 1) { receiver, arguments in
            try bridgeRef.withBridge { bridge in
                let owner = try bridge.wrappedParent(receiver, as: .document)
                guard let first = arguments.first else { throw JSError.type("Missing element name") }
                let name: String
                if case .string(let s) = first, s.isWellFormed {
                    name = s.text
                } else {
                    name = try bridge.context.string(first)
                }
                do {
                    let element = try owner.createElement(named: name, namespace: nil)
                    if bridge.hasCustomElementDefinitions, element.tag.utf8.contains(0x2D) {
                        return bridge.customElements.create(element)
                    }
                    return bridge.wrapNewElement(element)
                } catch let error as Node.CreationError {
                    throw JSHostException(error.rawValue, "Invalid element name or namespace")
                }
            } ?? .undefined
        }
        prototype.method("createElementNS", length: 2) { receiver, arguments in
            try bridgeRef.withBridge { bridge in
                let owner = try bridge.wrappedParent(receiver, as: .document)
                guard arguments.count >= 2 else { throw JSError.type("Missing element name") }
                let ns = try bridge.namespace(arguments[0])
                let name = try bridge.context.string(arguments[1])
                do {
                    let element = try owner.createElement(named: name, namespace: ns)
                    if bridge.hasCustomElementDefinitions, element.tag.utf8.contains(0x2D) {
                        return bridge.customElements.create(element)
                    }
                    return bridge.wrapNewElement(element)
                } catch let error as Node.CreationError {
                    throw JSHostException(error.rawValue, "Invalid element name or namespace")
                }
            } ?? .undefined
        }
        prototype.method("createTextNode", length: 1) { receiver, arguments in
            try bridgeRef.withBridge { bridge in
                let owner = try bridge.wrappedParent(receiver, as: .document)
                guard let value = arguments.first else { throw JSError.type("Missing text") }
                let data: DOMString
                if case .string(let s) = value, s.isWellFormed {
                    data = .unicode(s.text)
                } else {
                    data = try bridge.context.domString(value)
                }
                let node = Node(characterDataTag: "#text", domData: data, ownerDocument: owner)
                let proto: JSObject
                if let cached = cachedTextPrototype {
                    proto = cached
                } else {
                    proto = bridge.nodeInterfaces.text
                    cachedTextPrototype = proto
                }
                return bridge.wrapNewTextNode(node, prototype: proto)
            } ?? .undefined
        }
        prototype.method("createComment", length: 1) { receiver, arguments in
            try bridgeRef.withBridge { bridge in
                let owner = try bridge.wrappedParent(receiver, as: .document)
                guard let value = arguments.first else { throw JSError.type("Missing text") }
                let node = Node(
                    characterDataTag: "#comment",
                    domData: try bridge.context.domString(value),
                    ownerDocument: owner
                )
                return bridge.wrapNewNode(node)
            } ?? .undefined
        }
        prototype.method("createCDATASection", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let owner = try wrappedParent(receiver, as: .document)
            guard let value = arguments.first else { throw JSError.type("Missing CDATA") }
            let data = try context.domString(value)
            do {
                return wrapNewNode(try owner.createCDATASection(data))
            } catch let error as Node.CreationError {
                throw JSHostException(error.rawValue, "Cannot create a CDATA section")
            }
        }
        prototype.method("createProcessingInstruction", length: 2) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let owner = try wrappedParent(receiver, as: .document)
            guard arguments.count >= 2 else { throw JSError.type("Expected a target and data") }
            let target = try context.domString(arguments[0])
            let data = try context.domString(arguments[1])
            do {
                return wrapNewNode(try owner.createProcessingInstruction(target: target, data: data))
            } catch let error as Node.CreationError {
                throw JSHostException(error.rawValue, "Invalid processing instruction")
            }
        }
    }
}
