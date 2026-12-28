import DOM
import JavaScript

/// Keep the intrinsic prototypes even if script replaces their global bindings.
final class NodeInterfaces {
    let attributes: AttributeInterfaces
    let implementation: JSObject
    private let documentType: JSObject
    private var htmlElements: [WebInterface: JSObject]
    private let htmlParents: [WebInterface: WebInterface]
    private let validityPrototype: JSObject
    private let permissions: PermissionsPolicyInterface
    private unowned let bridge: ScriptBridge
    let documentFragment: JSObject
    private let shadowRoot: JSObject
    private let document: JSObject
    private let xmlDocument: JSObject
    /// Engines keep the older interface for HTML documents. HTML §3.1.1 makes it an alias.
    private let htmlDocument: JSObject
    private let element: JSObject
    let html: JSObject
    private(set) lazy var unknownHTML: JSObject = ensureHTML(.webHTMLUnknownElement)
    private let svg: SVGInterfaces
    private let mathML: JSObject
    let text: JSObject
    private let cdata: JSObject
    private let instruction: JSObject
    private let comment: JSObject

    private enum HTMLLazyEntry {
        case interface(WebInterface)
        case factory(String, WebInterface)
        case canvas(String, isWebGL: Bool)
    }

    /// Resolve shared interfaces and their ancestors once. Each realm installs its own objects in this order.
    private static let htmlHierarchy: [(WebInterface, WebInterface)] = {
        var seen: Set<WebInterface> = [.webHTMLElement]
        var ordered: [(WebInterface, WebInterface)] = []
        func include(_ kind: WebInterface) {
            guard seen.insert(kind).inserted else { return }
            guard let parent = kind.metadata.inherits.flatMap(WebInterface.init(rawValue:)) else {
                preconditionFailure("Missing HTML interface parent for \(kind.rawValue)")
            }
            include(parent)
            ordered.append((kind, parent))
        }
        for tag in HTMLTag.allCases { include(tag.webInterface) }
        return ordered
    }()

    private static let webGLNameSet = Set(LazyWebAPIs.webGLNames)

    private static let htmlLazyEntries: [HTMLLazyEntry] = {
        var entries: [HTMLLazyEntry] = []
        entries.reserveCapacity(htmlHierarchy.count + 3 + LazyWebAPIs.canvasWindowNames.count)
        for (kind, _) in htmlHierarchy {
            if kind == .webHTMLCanvasElement {
                for name in LazyWebAPIs.canvasWindowNames {
                    entries.append(.canvas(name, isWebGL: webGLNameSet.contains(name)))
                }
            }
            entries.append(.interface(kind))
            switch kind {
            case .webHTMLImageElement: entries.append(.factory("Image", kind))
            case .webHTMLAudioElement: entries.append(.factory("Audio", kind))
            case .webHTMLOptionElement: entries.append(.factory("Option", kind))
            default: break
            }
        }
        return entries
    }()

    private static let htmlLazySchema = JSLazyPropertySchema(
        htmlLazyEntries.map { entry in
            switch entry {
            case .interface(let kind): JSString(kind.rawValue)
            case .factory(let name, _): JSString(name)
            case .canvas(let name, _): JSString(name)
            }
        }
    )

    private static let svgValueNames = Set(LazyWebAPIs.svgValues)

    private static let svgLazyNames: [String] =
        LazyWebAPIs.svgValues + SVGElementInterface.all.map(\.name)

    private static let svgLazySchema = JSLazyPropertySchema(svgLazyNames.map { JSString($0) })

    init(_ bridge: ScriptBridge) {
        self.bridge = bridge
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
            _ = bridge?.wrapNewNode(.documentFragment(), using: object)
        }
        documentFragment = fragment.prototype
        bridge.installParentNodeMethods(on: fragment, for: .fragment)
        shadowRoot = context.installHostInterface(
            "ShadowRoot",
            inheriting: fragment.prototype,
            configure: {
                bridge.installShadowRoot(on: $0)
                bridge.installStyleSheetLists(on: $0, shadow: true)
            }
        )
        attributes = AttributeInterfaces(bridge, inheriting: node)
        implementation = context.installHostInterface(
            "DOMImplementation",
            configure: bridge.installDOMImplementation
        )
        documentType = context.installHostInterface("DocumentType", inheriting: node) { interface in
            bridge.installChildNodeMethods(on: interface) { $0.tag == "#doctype" }
            for key in ["name", "publicId", "systemId"] {
                interface.getter(key) { [weak bridge] receiver in
                    guard let type = try bridge?.wrappedNode(from: receiver), type.tag == "#doctype" else {
                        throw JSError.type("Expected a DocumentType")
                    }
                    switch key {
                    case "publicId": return .domString(type.doctypeIdentifiers?.publicID ?? "")
                    case "systemId": return .domString(type.doctypeIdentifiers?.systemID ?? "")
                    default: return .domString(type.domData)
                    }
                }
            }
        }
        // Collection constructors are visible before the first collection is read.
        _ = bridge.collectionInterfaces
        let permissions = PermissionsPolicyInterface(bridge)
        self.permissions = permissions
        let documentInterface = context.installHostInterface("Document", length: 0, inheriting: node) {
            [weak bridge] object, _ in
            guard let bridge else { return }
            _ = bridge.wrapNewDocument(
                .emptyDocument(),
                origin: bridge.windowDocument.origin.httpOrigin,
                using: object
            )
        }
        document = documentInterface.prototype
        htmlDocument = context.installHostInterface("HTMLDocument", inheriting: document)
        bridge.installDocumentForms(documentInterface)
        bridge.installDocumentScripts(documentInterface)
        bridge.installDocumentPrototype(documentInterface)
        ScriptXPath.install(on: documentInterface, in: bridge)
        permissions.install(on: documentInterface, in: bridge, frame: false)
        bridge.installStyleSheetLists(on: documentInterface, shadow: false)
        bridge.installGlobalEventHandlers(on: documentInterface, document: true)
        attributes.install(onDocument: documentInterface, in: bridge)
        xmlDocument = context.installHostInterface("XMLDocument", inheriting: document)
        let characterData = context.installHostInterface("CharacterData", inheriting: node) { interface in
            bridge.installCharacterData(on: interface)
            bridge.installChildNodeMethods(on: interface, accepting: \.isCharacterData)
            bridge.installElementSiblings(on: interface, accepting: \.isCharacterData)
        }
        func constructor(_ name: String, tag: String) -> JSHostInterface {
            context.installHostInterface(name, length: 0, inheriting: characterData) {
                [weak bridge] object, arguments in
                guard let bridge else { return }
                let data: DOMString
                switch arguments.first {
                case nil, .undefined?: data = ""
                case let value?: data = try bridge.context.domString(value)
                }
                _ = bridge.wrapNewNode(Node(tag: tag, domData: data), using: object)
            }
        }
        let textInterface = constructor("Text", tag: "#text")
        bridge.installAssignedSlot(on: textInterface, text: true)
        bridge.installText(on: textInterface)
        text = textInterface.prototype
        cdata = context.installHostInterface("CDATASection", inheriting: text)
        instruction = context.installHostInterface("ProcessingInstruction", inheriting: characterData) {
            interface in
            interface.getter("target") { [weak bridge] receiver in
                guard let target = try bridge?.wrappedNode(from: receiver).processingInstructionTarget else {
                    throw JSError.type("Expected a ProcessingInstruction")
                }
                return .string(target)
            }
        }
        comment = constructor("Comment", tag: "#comment").prototype
        element = context.installHostInterface(
            "Element",
            inheriting: node,
            configure: { [attributes] interface in
                bridge.installElementPrototype(on: interface)
                bridge.installComputedStyleMap(on: interface)
                bridge.installAssignedSlot(on: interface)
                bridge.installFullscreen(on: interface)
                attributes.install(onElement: interface, in: bridge)
                bridge.installAria(on: interface)
                bridge.installTokenList("part", attribute: "part", on: interface) {
                    [weak bridge] receiver in try bridge?.wrappedElement(from: receiver)
                }
            }
        )
        let validityPrototype = bridge.installValidityState()
        self.validityPrototype = validityPrototype
        let internals = bridge.installElementInternals(validityPrototype: validityPrototype)
        html = context.installHostInterface(
            "HTMLElement",
            inheriting: element,
            constructWithTarget: { [weak bridge] target in
                guard let bridge else { throw JSError.type("Inactive document") }
                return try bridge.customElements.construct(target)
            },
            configure: {
                bridge.installGlobalEventHandlers(on: $0)
                bridge.installDataset(on: $0, namespace: .html)
                bridge.installNonce(on: $0, namespace: .html)
                bridge.installOffsets(on: $0)
                bridge.installClick(on: $0)
                bridge.installHTMLElementReflection(on: $0)
                bridge.installElementPresentation(on: $0, namespace: .html)
                bridge.installAttachInternals(on: $0, prototype: internals)
                bridge.installPopover(on: $0)
            }
        )
        htmlParents = Dictionary(uniqueKeysWithValues: Self.htmlHierarchy)
        htmlElements = [:]
        let svgInterfaces = SVGInterfaces(bridge, inheriting: element)
        svg = svgInterfaces
        context.defineLazyGlobals(schema: Self.svgLazySchema) { [weak svgInterfaces, weak context] index in
            guard let svgInterfaces, let context else { return }
            let name = Self.svgLazyNames[index]
            if Self.svgValueNames.contains(name) {
                if let prototype = svgInterfaces.valuePrototype(named: name) {
                    context.exposeLazyGlobal(name, for: prototype)
                }
            } else {
                let prototype = svgInterfaces.prototype(named: name)
                context.exposeLazyGlobal(name, for: prototype)
            }
        }
        mathML = context.installHostInterface("MathMLElement", inheriting: element) {
            bridge.installGlobalEventHandlers(on: $0, namespace: .mathML)
            bridge.installElementPresentation(on: $0, namespace: .mathML)
            bridge.installDataset(on: $0, namespace: .mathML)
            bridge.installNonce(on: $0, namespace: .mathML)
        }
        htmlElements[.webHTMLElement] = html
        context.defineLazyGlobals(schema: Self.htmlLazySchema) { [weak self] index in
            guard let self else { return }
            switch Self.htmlLazyEntries[index] {
            case .interface(let kind):
                let prototype = self.ensureHTML(kind)
                self.context.exposeLazyGlobal(kind.rawValue, for: prototype)
            case .factory(let name, let kind):
                let prototype = self.ensureHTML(kind)
                switch name {
                case "Image": self.bridge.installImageFactory(for: prototype)
                case "Audio": self.bridge.installAudioFactory(for: prototype)
                case "Option": self.bridge.installOptionFactory(prototype)
                default: break
                }
            case .canvas(_, let isWebGL):
                let realm = self.bridge.canvases.realm
                if isWebGL { _ = realm.webgl }
            }
        }
    }

    private var context: JSContext { bridge.context }

    private func ensureHTML(_ kind: WebInterface) -> JSObject {
        if let existing = htmlElements[kind] { return existing }
        guard let parent = htmlParents[kind] else {
            preconditionFailure("Missing HTML interface parent for \(kind.rawValue)")
        }
        let inherited = ensureHTML(parent)
        let created: JSObject
        if kind == .webHTMLCanvasElement {
            created = bridge.canvases.installElement(inheriting: inherited, staged: true)
        } else {
            let bridge = self.bridge
            let validityPrototype = self.validityPrototype
            let permissions = self.permissions
            created = context.makeLazyHostInterface(kind.rawValue, inheriting: inherited) { interface in
                bridge.installReflectedAttributes(on: interface, kind: kind)
                switch kind {
                case .webHTMLButtonElement, .webHTMLFieldSetElement, .webHTMLFormElement,
                    .webHTMLInputElement,
                    .webHTMLObjectElement, .webHTMLOutputElement, .webHTMLSelectElement,
                    .webHTMLTextAreaElement:
                    bridge.installValidation(interface, kind: kind, validityPrototype: validityPrototype)
                default: break
                }
                switch kind {
                case .webHTMLButtonElement, .webHTMLFieldSetElement, .webHTMLFormElement,
                    .webHTMLObjectElement, .webHTMLOutputElement, .webHTMLSelectElement:
                    bridge.installFormPrototype(interface, kind: kind)
                default: break
                }
                switch kind {
                case .webHTMLButtonElement, .webHTMLInputElement, .webHTMLMeterElement, .webHTMLOutputElement,
                    .webHTMLProgressElement, .webHTMLSelectElement, .webHTMLTextAreaElement:
                    bridge.installLabels(on: interface, kind: kind)
                default: break
                }
                switch kind {
                case .webHTMLAnchorElement: bridge.installAnchorPrototype(interface)
                case .webHTMLBodyElement, .webHTMLFrameSetElement:
                    bridge.installWindowEventHandlers(on: interface, kind: kind)
                case .webHTMLIFrameElement:
                    bridge.installFramePrototype(interface, kind: kind)
                    bridge.installSVGDocumentAccess(on: interface, kind: kind)
                    permissions.install(on: interface, in: bridge, frame: true)
                case .webHTMLObjectElement: bridge.installObjectPrototype(interface)
                case .webHTMLTableElement: bridge.installTablePrototype(interface)
                case .webHTMLTableSectionElement: bridge.installTableSectionPrototype(interface)
                case .webHTMLTableRowElement: bridge.installTableRowPrototype(interface)
                case .webHTMLTableCellElement: bridge.installTableCellPrototype(interface)
                case .webHTMLImageElement: bridge.installImagePrototype(interface, installFactory: false)
                case .webHTMLMediaElement: bridge.installMediaPrototype(interface)
                case .webHTMLAudioElement: bridge.installAudioPrototype(interface, installFactory: false)
                case .webHTMLTrackElement: bridge.textTracks.installTrackElement(on: interface, in: bridge)
                case .webHTMLVideoElement: bridge.installVideoPrototype(interface)
                case .webHTMLButtonElement:
                    bridge.installButtonPrototype(interface)
                    bridge.installPopoverTarget(on: interface, kind: kind)
                    bridge.installCommandButton(interface)
                case .webHTMLDetailsElement: bridge.installDetailsPrototype(interface)
                case .webHTMLDialogElement: bridge.installDialogPrototype(interface)
                case .webHTMLInputElement, .webHTMLTextAreaElement:
                    bridge.installInputPrototype(interface, kind: kind)
                    if kind == .webHTMLInputElement {
                        bridge.installPopoverTarget(on: interface, kind: kind)
                    }
                case .webHTMLLabelElement: bridge.installLabelPrototype(interface)
                case .webHTMLMetaElement: bridge.installMetaPrototype(interface)
                case .webHTMLLinkElement:
                    bridge.installLinkPrototype(interface)
                    bridge.installOwnedStyleSheet(on: interface)
                case .webHTMLStyleElement: bridge.installStyleElement(on: interface)
                case .webHTMLSelectElement, .webHTMLOptionElement, .webHTMLOptGroupElement:
                    bridge.installSelectionMembers(on: interface, kind: kind, installFactory: false)
                case .webHTMLScriptElement: bridge.installScriptPrototype(interface)
                case .webHTMLSlotElement: bridge.installSlotPrototype(interface)
                case .webHTMLTemplateElement: bridge.installTemplatePrototype(interface)
                default: break
                }
            }
        }
        htmlElements[kind] = created
        return created
    }

    private static func installNodeTypes(on prototype: JSObject) {
        let names = [
            "ELEMENT_NODE", "ATTRIBUTE_NODE", "TEXT_NODE", "CDATA_SECTION_NODE",
            "ENTITY_REFERENCE_NODE", "ENTITY_NODE", "PROCESSING_INSTRUCTION_NODE", "COMMENT_NODE",
            "DOCUMENT_NODE", "DOCUMENT_TYPE_NODE", "DOCUMENT_FRAGMENT_NODE", "NOTATION_NODE",
        ]
        let positions: [(String, DocumentPosition)] = [
            ("DOCUMENT_POSITION_DISCONNECTED", .disconnected),
            ("DOCUMENT_POSITION_PRECEDING", .preceding),
            ("DOCUMENT_POSITION_FOLLOWING", .following),
            ("DOCUMENT_POSITION_CONTAINS", .contains),
            ("DOCUMENT_POSITION_CONTAINED_BY", .containedBy),
            ("DOCUMENT_POSITION_IMPLEMENTATION_SPECIFIC", .implementationSpecific),
        ]
        prototype.defineInterfaceConstants(
            names.enumerated().map { ($1, .number(Double($0 + 1))) }
                + positions.map { ($0.0, .number(Double($0.1.rawValue))) }
        )
    }

    func elementPrototype(for node: Node, htmlInterface: WebInterface?) -> JSObject {
        switch node.namespace {
        case .html:
            htmlInterface.map { ensureHTML($0) }
                ?? (Node.isValidCustomElementName(node.tag) ? html : unknownHTML)
        case .svg: svg.prototype(for: node)
        case .mathML: mathML
        case .other: element
        }
    }

    func prototype(for node: Node, htmlInterface: WebInterface?) -> JSObject {
        switch node.tag {
        case "#document":
            node.usesXMLDocumentInterface ? xmlDocument : node.isHTMLDocument ? htmlDocument : document
        case "#doctype": documentType
        case "#document-fragment": node.shadowOptions == nil ? documentFragment : shadowRoot
        case "#text": text
        case "#cdata-section": cdata
        case "#processing-instruction": instruction
        case "#comment": comment
        default:
            elementPrototype(for: node, htmlInterface: htmlInterface)
        }
    }
}

extension ScriptBridge {
    func installNonce(on interface: JSHostInterface, namespace: NodeNamespace) {
        func element(_ bridge: ScriptBridge, _ receiver: JSValue) throws -> Node {
            let node = try bridge.wrappedElement(from: receiver)
            guard node.namespace == namespace else { throw JSError.type("Invalid nonce receiver") }
            return node
        }
        interface.accessor(
            "nonce",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .domString(try element(self, receiver).cryptographicNonce)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try element(self, receiver)
                node.cryptographicNonce = try context.domString(value)
            }
        )
    }
}

extension Node {
    var htmlInterface: WebInterface? {
        namespace == .html ? HTMLTag(rawValue: tag)?.webInterface : nil
    }
}

extension ScriptBridge {
    fileprivate func installTemplatePrototype(_ prototype: JSHostInterface) {
        prototype.getter("content") { [weak self] receiver in
            guard let self else { return .undefined }
            guard let content = try wrappedElement(from: receiver).templateContents else {
                throw JSError.type("Expected an HTMLTemplateElement")
            }
            return wrap(content)
        }
        prototype.accessor(
            "shadowRootMode",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let raw =
                    try wrappedElement(receiver, as: .webHTMLTemplateElement)["shadowrootmode"]?
                    .asciiLowercased ?? ""
                return .string(raw == "open" || raw == "closed" ? raw : "")
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: .webHTMLTemplateElement)
                node.updateAttribute(QualifiedName("shadowrootmode"), value: try context.domString(value))
                attributeDidChange("shadowrootmode", on: node)
            }
        )
        prototype.accessor(
            "shadowRootSlotAssignment",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let raw =
                    try wrappedElement(receiver, as: .webHTMLTemplateElement)["shadowrootslotassignment"]?
                    .asciiLowercased ?? ""
                return .string(raw == "manual" ? "manual" : "named")
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: .webHTMLTemplateElement)
                node.updateAttribute(
                    QualifiedName("shadowrootslotassignment"),
                    value: try context.domString(value)
                )
                attributeDidChange("shadowrootslotassignment", on: node)
            }
        )
        reflectBoolean(
            "shadowRootDelegatesFocus",
            attribute: "shadowrootdelegatesfocus",
            on: prototype,
            kind: .webHTMLTemplateElement
        )
        reflectBoolean(
            "shadowRootSerializable",
            attribute: "shadowrootserializable",
            on: prototype,
            kind: .webHTMLTemplateElement
        )
        reflectBoolean(
            "shadowRootClonable",
            attribute: "shadowrootclonable",
            on: prototype,
            kind: .webHTMLTemplateElement
        )
    }

    fileprivate func installObjectPrototype(_ prototype: JSHostInterface) {
        let kind = WebInterface.webHTMLObjectElement
        reflectURL("data", on: prototype, kind: kind)
        for property in ["type", "useMap", "width", "height"] {
            reflectString(property, on: prototype, kind: kind)
        }
        installFramePrototype(prototype, kind: kind)
        installSVGDocumentAccess(on: prototype, kind: kind)
    }

    /// `getSVGDocument()` returns the content document when its document
    /// element is an SVG `svg` element (SVG 1.1 §5.11.5).
    fileprivate func installSVGDocumentAccess(on prototype: JSHostInterface, kind: WebInterface) {
        prototype.method("getSVGDocument", length: 0) { [weak self] receiver, _ in
            guard let self else { return .null }
            _ = try wrappedElement(receiver, as: kind)
            let content = try context.property("contentDocument", of: receiver)
            guard let document = try? wrappedNode(from: content), document.tag == "#document",
                let root = document.firstElementChild, root.namespace == .svg, root.tag == "svg"
            else { return .null }
            return content
        }
    }

    fileprivate func installMetaPrototype(_ prototype: JSHostInterface) {
        for property in ["name", "httpEquiv", "content", "media", "scheme"] {
            let attribute = property == "httpEquiv" ? "http-equiv" : property
            reflectString(property, attribute: attribute, on: prototype, kind: .webHTMLMetaElement)
        }
    }
}
