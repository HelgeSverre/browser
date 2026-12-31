import DOM
import Foundation
import HTML
import JavaScript
import Networking

private final class DOMParser {}

extension ScriptBridge {
    func installDOMParser() {
        fetches.parseDocument = { [weak self] bytes, mimeType, url in
            self?.parseResponseDocument(bytes, mimeType: mimeType, address: url.absoluteString) ?? .null
        }
        var installed = false
        context.defineLazyGlobals(schema: LazyWebAPIs.domParser) { [weak self] _ in
            guard let self, !installed else { return }
            installed = true
            self.installDOMParserInterfaces()
        }
    }

    private func installDOMParserInterfaces() {
        installXMLSerializer()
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
            let source = try trustedTypes.enforce(
                .html,
                sink: "DOMParser parseFromString",
                value: arguments[0]
            )
            switch try context.string(arguments[1]) {
            case "text/html": return parseHTMLDocument(source)
            case "text/xml": return parseXMLDocument(source, contentType: .textXML)
            case "application/xml": return parseXMLDocument(source, contentType: .xml)
            case "application/xhtml+xml": return parseXMLDocument(source, contentType: .xhtml)
            case "image/svg+xml": return parseXMLDocument(source, contentType: .svg)
            default: throw JSError.type("Invalid DOMParser content type")
            }
        }
    }

    private func parseXMLDocument(_ source: String, contentType: Node.ContentType) -> JSValue {
        let parsed = XMLDocumentParser.parse(source, contentType: contentType)
        return wrapNewDocument(
            parsed,
            origin: windowDocument.origin.httpOrigin,
            address: location.documentURL.absoluteString
        )
    }

    private func parseResponseDocument(_ bytes: Data, mimeType: String, address: String) -> JSValue {
        let source = ScriptBodyInit.decodeText(bytes)
        if mimeType == "text/html" {
            return parseHTMLDocument(source, address: address)
        }
        let contentType: Node.ContentType
        switch mimeType {
        case "text/xml": contentType = .textXML
        case "application/xhtml+xml": contentType = .xhtml
        case "image/svg+xml": contentType = .svg
        default: contentType = .xml
        }
        guard let parsed = XMLDocumentParser.parseStrict(source, contentType: contentType) else {
            return .null
        }
        return wrapNewDocument(parsed, origin: windowDocument.origin.httpOrigin, address: address)
    }

    func installDocument(
        on object: JSObject,
        for node: Node,
        origin: HTTPOrigin?,
        address: String,
        framePage: Page?
    ) {
        let instance = context.makeHostObject(prototype: nodeInterfaces.implementation)
        instance.hostState = DocumentImplementation(
            document: node,
            origin: origin,
            address: address,
            referrer: node === document ? documentReferrer : (framePage?.documentReferrer ?? ""),
            framePage: framePage
        )
        implementation[object] = .object(instance)
        // A retained implementation can expose the same wrapper via a new doctype's ownerDocument.
        JSHostSlot("associated document")[instance] = .object(object)
        guard node !== document else { return }
        // HTML §3.1.1: `location` is unforgeable, so it stays on each document.
        object.defineThrowingAccessor("location") { [weak self, weak framePage] in
            guard let self, case .object(let window) = try view(of: framePage) else { return .null }
            return try context.property("location", of: .object(window))
        }
    }

    func view(of framePage: Page?) throws -> JSValue {
        guard let framePage, frames?.resolve(framePage.windowDocument) === framePage else { return .null }
        return try proxy(for: framePage.windowDocument.window)
    }

    func documentState(_ receiver: JSValue) throws -> DocumentImplementation {
        guard case .object(let object) = receiver, case .object(let instance) = implementation[object],
            let state = instance.hostState as? DocumentImplementation
        else { throw JSError.type("Expected a Document") }
        return state
    }

    /// The realm that runs a document. A document without a window has none.
    func realm(of state: DocumentImplementation) -> ScriptBridge? {
        state.document === document ? self : state.framePage?.scripts
    }

    private func installDocumentState(on prototype: JSHostInterface) {
        for name in ["URL", "documentURI"] {
            prototype.getter(name) { [weak self] receiver in
                guard let self else { return .undefined }
                let state = try documentState(receiver)
                let active = state.document === document
                return .string(active ? location.documentURL.absoluteString : state.address)
            }
        }
        prototype.getter("domain") { [weak self] receiver in
            .string(try self?.documentState(receiver).origin?.hostname ?? "")
        }
        prototype.getter("compatMode") { [weak self] receiver in
            guard let self else { return .undefined }
            return .string(try documentState(receiver).document.quirksMode ? "BackCompat" : "CSS1Compat")
        }
        prototype.getter("readyState") { [weak self] receiver in
            guard let self else { return .undefined }
            return .string(realm(of: try documentState(receiver))?.readyState.rawValue ?? "complete")
        }
        prototype.getter("defaultView") { [weak self] receiver in
            guard let self else { return .null }
            let state = try documentState(receiver)
            return state.document === document ? .object(window) : try view(of: state.framePage)
        }
        prototype.getter("currentScript") { [weak self] receiver in
            guard let self else { return .null }
            return wrap(realm(of: try documentState(receiver))?.currentScript)
        }
        prototype.getter("activeElement") { [weak self] receiver in
            guard let self else { return .null }
            let state = try documentState(receiver)
            guard let focus = realm(of: state)?.focus else { return .null }
            focus.reconcile()
            return wrap(focus.activeElement(in: state.document))
        }
        prototype.accessor(
            "cookie",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .string(try realm(of: documentState(receiver))?.documentCookie() ?? "")
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let realm = realm(of: try documentState(receiver))
                try realm?.setDocumentCookie(context.string(value))
            }
        )
    }

    /// HTML §3.1.4. A document without a window has no cookies.
    private func documentCookie() throws -> String {
        guard !policy.opaqueOrigin else { throw JSHostException("SecurityError", "Opaque origin") }
        return cookies?.value ?? ""
    }

    private func setDocumentCookie(_ value: String) throws {
        guard !policy.opaqueOrigin else { throw JSHostException("SecurityError", "Opaque origin") }
        writes.append(.documentCookie(value))
        cookies?.set(value)
    }

    /// Live document collections (HTML §3.1.5), each filtering descendants in tree order.
    func installDocumentScripts(_ prototype: JSHostInterface) {
        let collections: [(String, (Node) -> Bool)] = [
            ("scripts", { $0.tag == "script" }),
            ("images", { $0.tag == "img" }),
            ("embeds", { $0.tag == "embed" }),
            ("plugins", { $0.tag == "embed" }),
            ("links", { ($0.tag == "a" || $0.tag == "area") && $0["href"] != nil }),
            // HTML §16.3.3. Applets no longer exist, so this one stays empty.
            ("applets", { _ in false }),
            ("anchors", { $0.tag == "a" && $0["name"] != nil }),
        ]
        for (name, matches) in collections {
            let cache = JSHostSlot(name)
            prototype.getter(name) { [weak self] receiver in
                guard let self, case .object(let object) = receiver else {
                    throw JSError.type("Expected a Document")
                }
                let document = try wrappedParent(receiver, as: .document)
                if let collection = cache[object] { return collection }
                let collection = makeCollection(owner: object) {
                    document.descendants.filter { $0.namespace == .html && matches($0) }
                }
                cache[object] = collection
                return collection
            }
        }
    }

    func scrollingElement(of owner: Node) -> Node? {
        let root = owner.firstElementChild
        guard owner.quirksMode else { return root }
        guard root?.htmlInterface == .webHTMLHtmlElement,
            let body = root?.children.first(where: { $0.namespace == .html && $0.tag == "body" })
        else { return nil }
        // In quirks mode the body refers to the viewport unless it has
        // its own scrollable box inside a scrollable root.
        if owner === document, clientGeometry?.box(for: body)?.scrollsViewport == false {
            return nil
        }
        return body
    }

    func installDocumentPrototype(_ prototype: JSHostInterface) {
        installDocumentReflection(on: prototype)
        installDocumentState(on: prototype)
        installDocumentFullscreen(on: prototype)
        installDocumentMembers(on: prototype)
        prototype.method("hasFocus", length: 0) { [weak self] receiver, _ in
            guard let self else { return .boolean(false) }
            let owner = try wrappedParent(receiver, as: .document)
            return .boolean(hasFocus(owner))
        }
        ScriptSanitizer.install(in: self)
        if case .object(let constructor) = prototype.prototype["constructor"] {
            constructor["parseHTML"] = .object(
                context.makeHostFunction("parseHTML", length: 1) { [weak self] arguments in
                    guard let self else { return .undefined }
                    guard let first = arguments.first else {
                        throw JSError.type("Document.parseHTML requires a markup string")
                    }
                    let source = try context.string(first)
                    let config = try ScriptSanitizer.safeConfiguration(
                        from: arguments.count > 1 ? arguments[1] : nil,
                        in: context
                    )
                    let parsed = parseInertHTML(source, allowDeclarativeShadowRoots: false)
                    ScriptSanitizer.sanitizeSubtree(of: parsed, using: config)
                    return wrapNewDocument(
                        parsed,
                        origin: windowDocument.origin.httpOrigin,
                        address: "about:blank"
                    )
                }
            )
            constructor["parseHTMLUnsafe"] = .object(
                context.makeHostFunction("parseHTMLUnsafe", length: 1) { [weak self] arguments in
                    guard let self else { return .undefined }
                    guard let first = arguments.first else {
                        throw JSError.type("Document.parseHTMLUnsafe requires a markup string")
                    }
                    let source = try trustedTypes.enforce(
                        .html,
                        sink: "Document parseHTMLUnsafe",
                        value: first
                    )
                    return parseHTMLDocument(
                        source,
                        address: "about:blank",
                        allowDeclarativeShadowRoots: true
                    )
                }
            )
        }
        installParentNodeMethods(on: prototype, for: .document)
        installTreeTraversal(on: prototype)
        installDocumentPictureInPicture(on: prototype)
        installDocumentViewTransitions(on: prototype)
        prototype.method("getAnimations", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let owner = try wrappedParent(receiver, as: .document)
            return try context.makeArray(animations.animations(for: .treeRoot(owner)))
        }
        for name in ["hidden", "visibilityState"] {
            prototype.getter(name) { [weak self] receiver in
                guard let self else { return .undefined }
                let owner = try wrappedParent(receiver, as: .document)
                let hidden = owner !== document || documentHidden
                return name == "hidden" ? .boolean(hidden) : .string(hidden ? "hidden" : "visible")
            }
        }
        prototype.getter("wasDiscarded") { [weak self] receiver in
            guard let self else { return .undefined }
            _ = try wrappedParent(receiver, as: .document)
            return .boolean(false)
        }
        for type in ["freeze", "resume"] {
            prototype.accessor(
                "on" + type,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    let owner = try wrappedParent(receiver, as: .document)
                    return eventListeners.handler(type, on: owner)
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let owner = try wrappedParent(receiver, as: .document)
                    eventListeners.setHandler(type, on: owner, to: value)
                }
            )
        }
        prototype.getter("implementation") { [implementation] receiver in
            guard case .object(let object) = receiver, let value = implementation[object] else {
                throw JSError.type("Expected a Document")
            }
            return value
        }
        prototype.getter("referrer") { [weak self] receiver in
            .string(try self?.documentState(receiver).referrer ?? "")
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
        prototype.getter("scrollingElement") { [weak self] receiver in
            guard let self else { return .undefined }
            let owner = try wrappedParent(receiver, as: .document)
            return wrap(scrollingElement(of: owner))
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
        for name in ["characterSet", "charset", "inputEncoding"] {
            prototype.getter(name) { [weak self] receiver in
                guard let self else { return .undefined }
                return .string(try wrappedParent(receiver, as: .document).documentCharset ?? "UTF-8")
            }
        }
        prototype.getter("lastModified") { [weak self] receiver in
            guard let self else { return .undefined }
            let modified = try wrappedParent(receiver, as: .document).documentLastModified
            let date = modified.map(Date.init(timeIntervalSince1970:)) ?? Date()
            let parts = Calendar(identifier: .gregorian).dateComponents(
                [.month, .day, .year, .hour, .minute, .second],
                from: date
            )
            let text = String(
                format: "%02d/%02d/%04d %02d:%02d:%02d",
                parts.month!,
                parts.day!,
                parts.year!,
                parts.hour!,
                parts.minute!,
                parts.second!
            )
            return .string(text)
        }
        // Storage Access API §3.1. Frames keep access to their unpartitioned cookies.
        prototype.method("hasStorageAccess", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let promise = try context.makePromise()
            do {
                guard try wrappedParent(receiver, as: .document) === document else {
                    throw JSHostException("InvalidStateError", "The document is not active")
                }
                try context.resolve(promise, with: .boolean(!policy.opaqueOrigin))
            } catch {
                try context.reject(promise, because: error)
            }
            return promise.value
        }
        prototype.getter("contentType") { [weak self] receiver in
            guard let self else { return .undefined }
            return .string(try wrappedParent(receiver, as: .document).contentType.rawValue)
        }
        installNodeFactories(on: prototype)
        installDocumentStreams(on: prototype)
        prototype.method("importNode", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let owner = try wrappedParent(receiver, as: .document)
            guard let source = arguments.first else { throw JSError.type("Expected a Node") }
            return try cloneNode(source, into: owner, options: arguments.dropFirst().first ?? .undefined)
        }
        prototype.method("adoptNode", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let owner = try wrappedParent(receiver, as: .document)
            guard let source = arguments.first else { throw JSError.type("Expected a Node") }
            guard let node = try treeNode(from: source) else {
                try AttributeInterfaces.adopt(source, into: owner, in: self)
                return source
            }
            if node.tag == "#document" {
                throw JSHostException("NotSupportedError", "Cannot adopt a document")
            }
            if node.shadowOptions != nil {
                throw JSHostException("HierarchyRequestError", "Cannot adopt a shadow root")
            }
            if node.isDocumentFragment && node.documentFragmentHost != nil {
                return source
            }
            try removeNode(node)
            node.ownerDocument = owner
            return source
        }
        prototype.method("createDocumentFragment", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let fragment = Node.documentFragment()
            fragment.ownerDocument = try wrappedParent(receiver, as: .document)
            return wrapNewNode(fragment)
        }
        prototype.method("createRange", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let owner = try wrappedParent(receiver, as: .document)
            return ranges.wrap(DOMRange(document: owner), in: context)
        }
        installDocumentEditing(on: prototype)
        installFontLoadingAPI(on: prototype)
        installHitTesting(on: prototype, shadow: false)
        prototype.method("createEvent", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            _ = try wrappedParent(receiver, as: .document)
            guard let argument = arguments.first else { throw JSError.type("Expected an event interface") }
            return try events.createEvent(context.string(argument))
        }
    }

    /// HTML's has-focus steps. A document must still be the active document
    /// for its navigable and every embedding navigable, and its top-level
    /// browsing context must have system focus.
    private func hasFocus(_ owner: Node) -> Bool {
        if let page = frames?.owner(of: owner) { return page.documentHasFocus() }
        guard owner === document else { return false }
        return !documentHidden && windowDocument.window.active === windowDocument
    }

    func installHitTesting(on prototype: JSHostInterface, shadow: Bool) {
        func scopeRoot(from receiver: JSValue) throws -> Node {
            if shadow {
                let node = try wrappedNode(from: receiver)
                guard node.shadowOptions != nil else { throw JSError.type("Expected a ShadowRoot") }
                return node
            }
            return try wrappedParent(receiver, as: .document)
        }

        prototype.method("elementFromPoint", length: 2) { [weak self] receiver, arguments in
            guard let self else { return .null }
            let scope = try scopeRoot(from: receiver)
            guard arguments.count >= 2 else {
                throw JSError.type("elementFromPoint requires x and y coordinates")
            }
            let x = try context.number(arguments[0])
            let y = try context.number(arguments[1])
            guard scope.root(composed: true) === document, let geometry = clientGeometry else {
                return .null
            }
            return wrap(
                geometry.element(at: CGPoint(x: x, y: y), in: document, retargetTo: scope)
            )
        }

        prototype.method("elementsFromPoint", length: 2) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let scope = try scopeRoot(from: receiver)
            guard arguments.count >= 2 else {
                throw JSError.type("elementsFromPoint requires x and y coordinates")
            }
            let x = try context.number(arguments[0])
            let y = try context.number(arguments[1])
            guard scope.root(composed: true) === document, let geometry = clientGeometry else {
                return try context.makeArray([])
            }
            let nodes = geometry.elements(
                at: CGPoint(x: x, y: y),
                in: document,
                retargetTo: scope
            )
            return try context.makeArray(nodes.map { wrap($0) })
        }

        if !shadow {
            final class ScriptCaretPosition {
                let node: Node
                let offset: Int
                let rect: CGRect?

                init(node: Node, offset: Int, rect: CGRect?) {
                    self.node = node
                    self.offset = offset
                    self.rect = rect
                }
            }

            func requireCaret(_ receiver: JSValue) throws -> ScriptCaretPosition {
                guard case .object(let object) = receiver,
                    let state = object.hostState as? ScriptCaretPosition
                else {
                    throw JSError.type("Expected a CaretPosition")
                }
                return state
            }

            let caretPrototype = context.installHostInterface("CaretPosition") { interface in
                interface.getter("offsetNode") { [weak self] receiver in
                    guard let self else { return .null }
                    return wrap(try requireCaret(receiver).node)
                }
                interface.getter("offset") { receiver in
                    .number(Double(try requireCaret(receiver).offset))
                }
                interface.method("getClientRect", length: 0) { [weak self] receiver, _ in
                    guard let self else { return .null }
                    guard let rect = try requireCaret(receiver).rect else { return .null }
                    return rectangles.rectangle(rect)
                }
            }

            prototype.method("caretPositionFromPoint", length: 2) { [weak self] receiver, arguments in
                guard let self else { return .null }
                let scope = try scopeRoot(from: receiver)
                guard arguments.count >= 2 else {
                    throw JSError.type("caretPositionFromPoint requires x and y coordinates")
                }
                let x = try context.number(arguments[0])
                let y = try context.number(arguments[1])
                guard scope.root(composed: true) === document, let geometry = clientGeometry,
                    let hit = geometry.caretPosition(at: CGPoint(x: x, y: y), in: document)
                else {
                    return .null
                }
                let object = context.makeHostObject(prototype: caretPrototype)
                object.hostState = ScriptCaretPosition(node: hit.node, offset: hit.offset, rect: hit.rect)
                return .object(object)
            }

            prototype.method("caretRangeFromPoint", length: 2) { [weak self] receiver, arguments in
                guard let self else { return .null }
                let scope = try scopeRoot(from: receiver)
                guard arguments.count >= 2 else {
                    throw JSError.type("caretRangeFromPoint requires x and y coordinates")
                }
                let x = try context.number(arguments[0])
                let y = try context.number(arguments[1])
                guard scope.root(composed: true) === document, let geometry = clientGeometry,
                    let hit = geometry.caretPosition(at: CGPoint(x: x, y: y), in: document)
                else {
                    return .null
                }
                let range = DOMRange(document: document)
                do {
                    try range.setStart(hit.node, hit.offset)
                    range.collapse(toStart: true)
                } catch {
                    return .null
                }
                return ranges.wrap(range, in: context)
            }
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
            return URLRecord.parse(
                href,
                base: bridge.baseURL(for: node.ownerDocument),
                encoding: .document(node.ownerDocument)
            )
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
                        guard var url = address(node, in: self),
                            url.set(key, href, encoding: .document(node.ownerDocument))
                        else { return }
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
        let url = URLRecord.parse(
            raw,
            base: baseURL(for: node.ownerDocument),
            encoding: .document(node.ownerDocument)
        )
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

    private func fallbackAddress(for owner: Node?) -> String? {
        if owner === document {
            return (location.inheritedBaseURL ?? location.documentURL).absoluteString
        }
        guard let metadata = documentMetadata(for: owner) else { return nil }
        let inherited = owner.flatMap { frames?.owner(of: $0)?.location.inheritedBaseURL }
        return inherited?.absoluteString ?? metadata.address
    }

    func fallbackBaseURL(for owner: Node?) -> URLRecord? {
        fallbackAddress(for: owner).flatMap { URLRecord.parse($0) }
    }

    struct CachedBaseURL {
        weak var owner: Node?
        let revision: UInt64
        let address: String?
        let url: URLRecord?
    }

    func baseURL(for owner: Node?) -> URLRecord? {
        guard let owner else { return nil }
        // History can change the fallback address without a DOM mutation.
        let address = fallbackAddress(for: owner)
        let revision = owner.selectorRevision
        if let cachedBaseURL, cachedBaseURL.owner === owner,
            cachedBaseURL.revision == revision, cachedBaseURL.address == address
        {
            return cachedBaseURL.url
        }
        let fallback = address.flatMap { URLRecord.parse($0) }
        let href = owner.firstElementDescendant(where: \.hasBaseHref)?["href"]
        let url = href.flatMap { URLRecord.parse($0, base: fallback) } ?? fallback
        cachedBaseURL = CachedBaseURL(owner: owner, revision: revision, address: address, url: url)
        return url
    }
}

extension Node {
    fileprivate var hasBaseHref: Bool {
        namespace == .html && tag == "base" && self["href"] != nil
    }
}

extension Array where Element == Node {
    var firstBaseHref: String? {
        first(where: \.hasBaseHref)?["href"]
    }
}
