import DOM
import HTML
import JavaScript
import Networking

/// A windowless HTML document inherits the creator's origin, independently of its URL.
private final class DocumentImplementation {
    let origin: HTTPOrigin?
    let address: String

    init(origin: HTTPOrigin?, address: String) {
        self.address = address
        self.origin = origin
    }
}

private final class DOMParser {}

extension ScriptBridge {
    func installDOMParser() {
        let parser = context.installHostInterface(WebInterface.webDOMParser.rawValue, length: 0) {
            object,
            _ in
            object.hostState = DOMParser()
        }
        parser.method("parseFromString", length: 2) { [weak self] receiver, arguments in
            guard let self, case .object(let object) = receiver, object.hostState is DOMParser else {
                throw JSError.type("Expected a DOMParser")
            }
            guard arguments.count >= 2 else { throw JSError.type("Expected markup and a content type") }
            let source = try context.string(arguments[0])
            switch try context.string(arguments[1]) {
            case "text/html": return parseHTMLDocument(source)
            case "text/xml", "application/xml", "application/xhtml+xml", "image/svg+xml":
                throw JSHostException("NotSupportedError", "XML parsing is unavailable")
            default: throw JSError.type("Invalid DOMParser content type")
            }
        }
    }

    func installDOMImplementation(_ interface: JSHostInterface) {
        interface.method("createHTMLDocument", length: 0) { [weak self] receiver, arguments in
            guard let self, case .object(let object) = receiver,
                let creator = object.hostState as? DocumentImplementation
            else { throw JSError.type("Expected a DOMImplementation") }
            let title: String?
            switch arguments.first {
            case nil, .undefined?: title = nil
            case let value?: title = try context.string(value)
            }
            return createHTMLDocument(title: title, origin: creator.origin)
        }
    }

    func installDocument(on object: JSObject, for node: Node, origin: HTTPOrigin?, address: String) {
        let instance = context.makeHostObject(prototype: nodeInterfaces.implementation)
        instance.hostState = DocumentImplementation(origin: origin, address: address)
        implementation[object] = .object(instance)
        object.defineAccessor("domain") { .string(origin?.hostname ?? "") }
        installElementCollections(on: object, scope: node)
        object.defineAccessor("compatMode") { .string(node.quirksMode ? "BackCompat" : "CSS1Compat") }
        guard node !== document else { return }
        for name in ["defaultView", "location"] {
            object.defineAccessor(name) { .null }
        }
        for (name, value) in [
            ("URL", address), ("documentURI", address), ("contentType", "text/html"),
            ("readyState", "complete"),
            ("characterSet", "UTF-8"), ("charset", "UTF-8"), ("inputEncoding", "UTF-8"),
        ] {
            object.defineAccessor(name) { .string(value) }
        }
    }

    func installDocumentScripts(_ prototype: JSHostInterface) {
        let cache = JSHostSlot("scripts")
        prototype.getter("scripts") { [weak self] receiver in
            guard let self, case .object(let object) = receiver else {
                throw JSError.type("Expected a Document")
            }
            let document = try wrappedParent(receiver, as: .document)
            if let scripts = cache[object] { return scripts }
            let scripts = makeCollection(owner: object) {
                document.descendants.filter { $0.namespace == .html && $0.tag == "script" }
            }
            cache[object] = scripts
            return scripts
        }
    }

    func installDocumentPrototype(_ prototype: JSHostInterface) {
        installParentNodeMethods(on: prototype, for: .document)
        installTreeTraversal(on: prototype)
        for name in ["hidden", "visibilityState"] {
            prototype.getter(name) { [weak self] receiver in
                guard let self else { return .undefined }
                let owner = try wrappedParent(receiver, as: .document)
                let hidden = owner !== document || documentHidden
                return name == "hidden" ? .boolean(hidden) : .string(hidden ? "hidden" : "visible")
            }
        }
        prototype.getter("implementation") { [implementation] receiver in
            guard case .object(let object) = receiver, let value = implementation[object] else {
                throw JSError.type("Expected a Document")
            }
            return value
        }
        prototype.getter("doctype") { [weak self] receiver in
            guard let self else { return .undefined }
            let owner = try wrappedParent(receiver, as: .document)
            return wrap(owner.children.first { $0.tag == "#doctype" })
        }
        prototype.getter("documentElement") { [weak self] receiver in
            guard let self else { return .undefined }
            return wrap(try wrappedParent(receiver, as: .document).firstElementChild)
        }
        for name in ["head", "body"] {
            prototype.getter(name) { [weak self] receiver in
                guard let self else { return .undefined }
                let root = try wrappedParent(receiver, as: .document).firstElementChild
                guard root?.htmlInterface == .webHTMLHtmlElement else { return .null }
                return wrap(root?.children.first { $0.namespace == .html && $0.tag == name })
            }
        }
        prototype.accessor(
            "title",
            get: { [weak self] receiver in
                .string(try self?.wrappedParent(receiver, as: .document).documentTitle ?? "")
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let owner = try wrappedParent(receiver, as: .document)
                owner.setDocumentTitle(try context.string(value))
                if owner === document { titleChanged = true }
            }
        )
        for (method, length) in [("createElement", 1), ("createElementNS", 2)] {
            prototype.method(method, length: length) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let owner = try wrappedParent(receiver, as: .document)
                guard arguments.count >= length else { throw JSError.type("Missing element name") }
                var namespace: NodeNamespace?
                if method == "createElementNS" {
                    switch arguments[0] {
                    case .null, .undefined: namespace = .other(nil)
                    default: namespace = NodeNamespace(uri: try context.string(arguments[0]))
                    }
                }
                let name = try context.string(arguments[length - 1])
                let node: Node
                do {
                    node = try Node.element(named: name, namespace: namespace)
                } catch let error as Node.ElementNameError {
                    throw JSHostException(error.rawValue, "Invalid element name or namespace")
                }
                node.ownerDocument = owner
                return customElements.create(node)
            }
        }
        for (method, tag) in [("createTextNode", "#text"), ("createComment", "#comment")] {
            prototype.method(method, length: 1) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let owner = try wrappedParent(receiver, as: .document)
                guard let value = arguments.first else { throw JSError.type("Missing text") }
                let node = Node(tag: tag, data: try context.string(value))
                node.ownerDocument = owner
                return wrapNewNode(node)
            }
        }
        prototype.method("importNode", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let owner = try wrappedParent(receiver, as: .document)
            guard let source = arguments.first else { throw JSError.type("Expected a Node") }
            return try cloneNode(source, into: owner, options: arguments.dropFirst().first ?? .undefined)
        }
        prototype.method("createDocumentFragment", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let fragment = Node.documentFragment()
            fragment.ownerDocument = try wrappedParent(receiver, as: .document)
            return wrapNewNode(fragment)
        }
        prototype.method("createEvent", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            _ = try wrappedParent(receiver, as: .document)
            guard let argument = arguments.first else { throw JSError.type("Expected an event interface") }
            return try events.createEvent(context.string(argument))
        }
    }

    func importSubtree(_ options: JSValue, into owner: Node) throws -> Bool {
        switch options {
        case .null: return true  // An empty ImportNodeOptions dictionary.
        case .object:
            let registry = try context.property("customElementRegistry", of: options)
            switch registry {
            case .undefined: break
            default: try customElements.checkReceiver(registry)
            }
            let selfOnly = try context.property("selfOnly", of: options).isTruthy
            if case .object = registry, owner !== document {
                throw JSHostException("NotSupportedError", "The registry belongs to another document")
            }
            return !selfOnly
        default: return options.isTruthy
        }
    }

    func installAnchorPrototype(_ prototype: JSHostInterface) {
        func anchor(_ receiver: JSValue, in bridge: ScriptBridge) throws -> Node {
            let node = try bridge.wrappedElement(from: receiver)
            guard node.htmlInterface == .webHTMLAnchorElement else {
                throw JSError.type("Expected an HTMLAnchorElement")
            }
            return node
        }
        func address(_ node: Node, in bridge: ScriptBridge) -> URLRecord? {
            guard let href = node["href"] else { return nil }
            return URLRecord.parse(href, base: bridge.baseURL(for: node.ownerDocument))
        }
        prototype.getter("origin") { [weak self] receiver in
            guard let self else { return .undefined }
            return .string(address(try anchor(receiver, in: self), in: self)?.origin ?? "")
        }
        for key in URLRecord.Component.allCases {
            prototype.accessor(
                key.rawValue,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    let node = try anchor(receiver, in: self)
                    if key == .href { return reflectedURL(node["href"], of: node) }
                    return .string(address(node, in: self)?.get(key) ?? (key == .protocol ? ":" : ""))
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let node = try anchor(receiver, in: self)
                    var href = try context.string(value)
                    if key != .href {
                        guard var url = address(node, in: self), url.set(key, href) else { return }
                        href = url.href
                    }
                    node.setAttribute("href", value: href)
                    attributeDidChange("href", on: node)
                }
            )
        }
    }

    func reflectedURL(_ raw: String?, of node: Node) -> JSValue {
        guard let raw else { return .string("") }
        let url = URLRecord.parse(raw, base: baseURL(for: node.ownerDocument))
        return .string(url?.href ?? raw)
    }

    var documentBaseURL: URLRecord? { baseURL(for: document) }

    func documentMetadata(for owner: Node?) -> (origin: HTTPOrigin?, address: String)? {
        if owner === document {
            return (windowDocument.origin.httpOrigin, location.documentURL.absoluteString)
        }
        guard case .object(let object) = wrap(owner), case .object(let instance) = implementation[object],
            let state = instance.hostState as? DocumentImplementation
        else { return nil }
        return (state.origin, state.address)
    }

    func baseURL(for owner: Node?) -> URLRecord? {
        guard let metadata = documentMetadata(for: owner) else { return nil }
        let inherited = owner === document ? location.inheritedBaseURL : nil
        let fallback = URLRecord.parse(inherited?.absoluteString ?? metadata.address)
        guard let href = owner?.descendants.firstBaseHref else { return fallback }
        return URLRecord.parse(href, base: fallback) ?? fallback
    }
}

extension Array where Element == Node {
    var firstBaseHref: String? {
        first { $0.namespace == .html && $0.tag == "base" && $0["href"] != nil }?["href"]
    }
}
