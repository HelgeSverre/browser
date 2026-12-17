import DOM
import JavaScript

/// Keep the intrinsic prototypes even if script replaces their global bindings.
struct NodeInterfaces {
    let attributes: AttributeInterfaces
    let implementation: JSObject
    private let documentType: JSObject
    private let htmlElements: [WebInterface: JSObject]
    let documentFragment: JSObject
    private let shadowRoot: JSObject
    private let document: JSObject
    private let html: JSObject
    private let svg: JSObject
    private let mathML: JSObject
    private let text: JSObject
    private let comment: JSObject

    init(_ bridge: ScriptBridge) {
        let context = bridge.context
        let target = bridge.events.targetPrototype
        let node = context.installHostInterface(
            "Node",
            inheriting: target,
            configure: bridge.installNodePrototype
        )
        Self.installNodeTypes(on: node)
        let fragment = context.installHostInterface("DocumentFragment", length: 0, inheriting: node) {
            [weak bridge] object, _ in
            _ = try bridge?.wrapNewNode(.documentFragment(), using: object)
        }
        documentFragment = fragment.prototype
        bridge.installParentNodeMethods(on: fragment, for: .fragment)
        shadowRoot = context.installHostInterface(
            "ShadowRoot",
            inheriting: fragment.prototype,
            configure: bridge.installShadowRoot
        )
        attributes = AttributeInterfaces(bridge, inheriting: node)
        implementation = context.installHostInterface(
            "DOMImplementation",
            configure: bridge.installDOMImplementation
        )
        documentType = context.installHostInterface("DocumentType", inheriting: node) { interface in
            for key in ["name", "publicId", "systemId"] {
                interface.getter(key) { [weak bridge] receiver in
                    guard let type = try bridge?.wrappedNode(from: receiver), type.tag == "#doctype" else {
                        throw JSError.type("Expected a DocumentType")
                    }
                    switch key {
                    case "publicId": return .string(type.doctypeIdentifiers?.publicID ?? "")
                    case "systemId": return .string(type.doctypeIdentifiers?.systemID ?? "")
                    default: return .string(type.data)
                    }
                }
            }
        }
        document = context.installHostInterface("Document", inheriting: node) { [attributes] interface in
            bridge.installDocumentPrototype(interface)
            attributes.install(onDocument: interface, in: bridge)
        }
        let characterData = context.installHostInterface("CharacterData", inheriting: node)
        text = context.installHostInterface("Text", inheriting: characterData)
        comment = context.installHostInterface("Comment", inheriting: characterData)
        let element = context.installHostInterface(
            "Element",
            inheriting: node,
            configure: { [attributes] interface in
                bridge.installElementPrototype(on: interface)
                attributes.install(onElement: interface, in: bridge)
            }
        )
        html = context.installHostInterface(
            "HTMLElement",
            inheriting: element,
            constructWithTarget: { [weak bridge] target in
                guard let bridge else { throw JSError.type("Inactive document") }
                return try bridge.customElements.construct(target)
            },
            configure: { bridge.installDataset(on: $0, namespace: .html) }
        )
        var elements: [WebInterface: JSObject] = [:]
        for kind in [
            WebInterface.webHTMLHtmlElement, .webHTMLHeadElement, .webHTMLTitleElement, .webHTMLBodyElement,
            .webHTMLParagraphElement,
        ] {
            elements[kind] = context.installHostInterface(kind.rawValue, inheriting: html)
        }
        elements[.webHTMLAnchorElement] = context.installHostInterface(
            "HTMLAnchorElement",
            inheriting: html,
            configure: bridge.installAnchorPrototype
        )
        svg = context.installHostInterface("SVGElement", inheriting: element) {
            bridge.installDataset(on: $0, namespace: .svg)
        }
        mathML = context.installHostInterface("MathMLElement", inheriting: element) {
            bridge.installDataset(on: $0, namespace: .mathML)
        }
        elements[.webHTMLCanvasElement] = bridge.canvases.installElement(inheriting: html)
        elements[.webHTMLMetaElement] = context.installHostInterface(
            "HTMLMetaElement",
            inheriting: html,
            configure: bridge.installMetaPrototype
        )
        elements[.webHTMLScriptElement] = context.installHostInterface(
            WebInterface.webHTMLScriptElement.rawValue,
            inheriting: html,
            configure: bridge.installScriptPrototype
        )
        elements[.webHTMLTemplateElement] = context.installHostInterface(
            "HTMLTemplateElement",
            inheriting: html
        ) { interface in
            interface.getter("content") { [weak bridge] receiver in
                guard let bridge else { return .undefined }
                guard let content = try bridge.wrappedElement(from: receiver).templateContents else {
                    throw JSError.type("Expected an HTMLTemplateElement")
                }
                return bridge.wrap(content)
            }
        }
        htmlElements = elements
    }

    private static func installNodeTypes(on prototype: JSObject) {
        let names = [
            "ELEMENT_NODE", "ATTRIBUTE_NODE", "TEXT_NODE", "CDATA_SECTION_NODE",
            "ENTITY_REFERENCE_NODE", "ENTITY_NODE", "PROCESSING_INSTRUCTION_NODE", "COMMENT_NODE",
            "DOCUMENT_NODE", "DOCUMENT_TYPE_NODE", "DOCUMENT_FRAGMENT_NODE", "NOTATION_NODE",
        ]
        for (index, name) in names.enumerated() {
            let value = JSValue.number(Double(index + 1))
            prototype.defineConstant(name, value: value)
            if case .object(let constructor) = prototype["constructor"] {
                constructor.defineConstant(name, value: value)
            }
        }
    }

    func prototype(for node: Node) -> JSObject {
        switch node.tag {
        case "#document": document
        case "#doctype": documentType
        case "#document-fragment": node.shadowOptions == nil ? documentFragment : shadowRoot
        case "#text": text
        case "#comment": comment
        default:
            switch node.namespace {
            case .html: node.htmlInterface.flatMap { htmlElements[$0] } ?? html
            case .svg: svg
            case .mathML: mathML
            }
        }
    }
}

extension Node {
    var htmlInterface: WebInterface? {
        namespace == .html ? HTMLTag(rawValue: tag)?.webInterface : nil
    }
}

extension ScriptBridge {
    fileprivate func installMetaPrototype(_ prototype: JSHostInterface) {
        for property in ["name", "httpEquiv", "content", "media", "scheme"] {
            let attribute = property == "httpEquiv" ? "http-equiv" : property
            prototype.accessor(
                property,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    let node = try wrappedMetaElement(from: receiver)
                    return .string(node[attribute] ?? "")
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let node = try wrappedMetaElement(from: receiver)
                    node.setAttribute(attribute, value: try context.string(value))
                    needsLayout = true
                }
            )
        }
    }

    fileprivate func wrappedMetaElement(from receiver: JSValue) throws -> Node {
        let node = try wrappedElement(from: receiver)
        guard node.namespace == .html, node.tag == "meta" else {
            throw JSError.type("Expected an HTMLMetaElement")
        }
        return node
    }
}
