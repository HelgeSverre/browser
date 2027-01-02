import DOM
import HTML
import JavaScript
import Networking

extension Node.InsertionError {
    var exception: JSHostException {
        switch self {
        case .hierarchyRequest: JSHostException("HierarchyRequestError", "Cannot insert this node here")
        case .notFound: JSHostException("NotFoundError", "Reference node is not a child")
        }
    }
}

extension ScriptBridge {
    func removeNode(_ node: Node) throws {
        if let parent = node.parent { try remove(node, from: parent) }
    }

    private func remove(_ child: Node, from parent: Node) throws {
        let reactions = hasCustomElementDefinitions ? customElements.removalReactions(child) : nil
        let isRendered = isInRenderedDocument(parent)
        let affectsSheets =
            isRendered
            && (child.containsStyleSheetAffectingNode || parent.isInsideStyleElement)
        let trackTextChange =
            isRendered && !affectsSheets && parent.isElement && parent.isOwnedBy(document)
        let previous = trackTextChange && clientGeometry?.hasCurrentLayout == true ? parent.children : nil
        guard parent.remove(child) else { throw JSHostException("NotFoundError", "Node is not a child") }
        if child.namespace == .html, child.tag == "track" {
            textTracks.trackDidDisconnect(child, from: parent)
        }
        if !mediaPresentation.isEmpty {
            mediaPresentation.detach(in: child)
        }
        if affectsSheets { authorSheets(for: parent).invalidate() }
        if isRendered {
            if trackTextChange {
                invalidateLayout(changingChildrenOf: parent, previous: previous)
            } else {
                invalidateRenderedLayout(for: parent)
            }
        } else {
            changedOutsideDocument()
        }
        reactions?()
    }

    private func reconnectMediaPresentation(in roots: [Node]) {
        let checkStreams = mediaPresentation.hasBoundStreams
        if !checkStreams {
            var hasTrack = false
            for root in roots {
                if (root.namespace == .html && root.tag == "track") || !root.children.isEmpty {
                    hasTrack = true
                    break
                }
            }
            if !hasTrack { return }
        }
        var pending = roots
        while let node = pending.popLast() {
            if checkStreams, node.namespace == .html, node.tag == "video" || node.tag == "audio",
                let element = cachedWrapper(for: node)
            {
                mediaPresentation.reconnect(node: node, element: element)
            }
            if node.namespace == .html, node.tag == "track", let parent = node.parent {
                textTracks.trackDidConnect(node, to: parent, in: self)
            }
            if !node.children.isEmpty { pending.append(contentsOf: node.children) }
        }
    }

    private func reconnectMediaPresentation(inSingle root: Node) {
        let checkStreams = mediaPresentation.hasBoundStreams
        if root.children.isEmpty {
            if checkStreams, root.namespace == .html, root.tag == "video" || root.tag == "audio",
                let element = cachedWrapper(for: root)
            {
                mediaPresentation.reconnect(node: root, element: element)
            }
            if root.namespace == .html, root.tag == "track", let parent = root.parent {
                textTracks.trackDidConnect(root, to: parent, in: self)
            }
            return
        }
        if root.children.count == 1, !root.children[0].isElement {
            if checkStreams, root.namespace == .html, root.tag == "video" || root.tag == "audio",
                let element = cachedWrapper(for: root)
            {
                mediaPresentation.reconnect(node: root, element: element)
            }
            if root.namespace == .html, root.tag == "track", let parent = root.parent {
                textTracks.trackDidConnect(root, to: parent, in: self)
            }
            return
        }
        reconnectMediaPresentation(in: [root])
    }

    func installNodePrototype(on prototype: JSHostInterface) {
        let bridgeRef = selfRef
        installNodeTraversal(on: prototype)
        installNodeValues(on: prototype)
        prototype.method("removeChild", length: 1) { receiver, arguments in
            try bridgeRef.withBridge { bridge in
                let parent = try bridge.wrappedNode(from: receiver)
                guard let value = arguments.first else { throw JSError.type("value is not a Node") }
                let child = try bridge.wrappedNode(from: value)
                try bridge.remove(child, from: parent)
                return value
            } ?? .undefined
        }
        prototype.method("normalize", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            if let node = try treeNode(from: receiver), try node.normalize(step: context.hostIterationStep) {
                needsLayout = true
            }
            return .undefined
        }
        prototype.getter("baseURI") { [weak self] receiver in
            guard let self else { return .undefined }
            let owner =
                try treeNode(from: receiver)?.nodeDocument ?? AttributeInterfaces.ownerDocument(of: receiver)
            return .string(baseURL(for: owner)?.href ?? "")
        }
        prototype.method("appendChild", length: 1) { receiver, arguments in
            try bridgeRef.withBridge { bridge in
                let parent = try bridge.treeNode(from: receiver)
                guard let childValue = arguments.first else {
                    throw JSError.type("Missing argument to appendChild")
                }
                let child = try bridge.treeNode(from: childValue)
                guard let parent, let child else {
                    throw Node.InsertionError.hierarchyRequest.exception
                }
                if !child.isDocumentFragment, child.parent == nil, !parent.isDocument,
                    parent.isOwnedBy(bridge.document)
                {
                    try bridge.insertSingleDetachedChild(child, into: parent, before: nil)
                    return childValue
                }
                try bridge.insertChildren([child], into: parent, at: .before(nil))
                return childValue
            } ?? .undefined
        }
        prototype.method("insertBefore", length: 2) { receiver, arguments in
            try bridgeRef.withBridge { bridge in
                let parent = try bridge.treeNode(from: receiver)
                guard arguments.count >= 2 else { throw JSError.type("Missing argument to insertBefore") }
                let child = try bridge.treeNode(from: arguments[0])
                let referenceValue: JSValue?
                switch arguments[1] {
                case .null, .undefined: referenceValue = nil
                case let value: referenceValue = value
                }
                let reference = try referenceValue.flatMap(bridge.treeNode(from:))
                guard let parent, let child, referenceValue == nil || reference != nil else {
                    if let parent, parent.isParentNode,
                        child?.isHostIncludingInclusiveAncestor(of: parent) != true,
                        referenceValue != nil, reference?.parent !== parent
                    {
                        throw Node.InsertionError.notFound.exception
                    }
                    throw Node.InsertionError.hierarchyRequest.exception
                }
                if !child.isDocumentFragment, child.parent == nil, !parent.isDocument,
                    parent.isOwnedBy(bridge.document)
                {
                    try bridge.insertSingleDetachedChild(child, into: parent, before: reference)
                    return arguments[0]
                }
                try bridge.insertChildren([child], into: parent, at: .before(reference))
                return arguments[0]
            } ?? .undefined
        }
        prototype.method("replaceChild", length: 2) { receiver, arguments in
            try bridgeRef.withBridge { bridge in
                let parent = try bridge.treeNode(from: receiver)
                guard arguments.count >= 2 else { throw JSError.type("Missing argument to replaceChild") }
                let child = try bridge.treeNode(from: arguments[0])
                let referenceValue = arguments[1]
                let reference = try bridge.treeNode(from: referenceValue)
                guard let parent, let child, let reference else {
                    if let parent, parent.isParentNode,
                        child?.isHostIncludingInclusiveAncestor(of: parent) != true,
                        reference?.parent !== parent
                    {
                        throw Node.InsertionError.notFound.exception
                    }
                    throw Node.InsertionError.hierarchyRequest.exception
                }
                try bridge.insertChildren([child], into: parent, at: .replace(reference))
                return arguments[1]
            } ?? .undefined
        }
        prototype.method("cloneNode", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            return try cloneNode(receiver, options: arguments.first ?? .undefined)
        }
        prototype.getter("nodeName") { [weak self] receiver in
            guard let self else { return .undefined }
            return try nodeName(of: wrappedNode(from: receiver))
        }
        prototype.getter("nodeType") { receiver in
            try bridgeRef.withBridge { bridge in
                .number(Double(try bridge.wrappedNode(from: receiver).nodeType))
            } ?? .undefined
        }
        prototype.getter("isConnected") { receiver in
            try bridgeRef.withBridge { bridge in
                .boolean(try bridge.treeNode(from: receiver)?.isConnected == true)
            } ?? .undefined
        }
        for method in ["contains", "isSameNode", "isEqualNode"] {
            prototype.method(method, length: 1) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let node = try treeNode(from: receiver)
                guard let other = arguments.first else { throw JSError.type("Missing node") }
                switch other {
                case .null, .undefined: return .boolean(false)
                default: break
                }
                switch (node, try treeNode(from: other)) {
                case (let a?, let b?):
                    switch method {
                    case "contains": return .boolean(a.contains(b))
                    case "isSameNode": return .boolean(a === b)
                    default: return .boolean(try a.isEqualNode(b, step: context.hostIterationStep))
                    }
                case (nil, nil):
                    // An attribute is contained only by itself, never by its owner.
                    return .boolean(
                        try AttributeInterfaces.matches(receiver, other, byValue: method == "isEqualNode")
                    )
                default: return .boolean(false)
                }
            }
        }
        prototype.method("compareDocumentPosition", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            func target(_ value: JSValue) throws -> DocumentPosition.Target {
                if let node = try self.treeNode(from: value) { return .init(node) }
                return try AttributeInterfaces.position(of: value)
            }
            let reference = try target(receiver)
            guard let other = arguments.first else { throw JSError.type("Missing node") }
            return .number(Double(try reference.compare(to: target(other)).rawValue))
        }
        prototype.method("getRootNode", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try treeNode(from: receiver)
            // Reading composed can invoke a getter that changes the tree.
            let composed: Bool
            switch arguments.first {
            case nil, .undefined?, .null?: composed = false
            case .object(let options)?:
                composed = try context.property("composed", of: .object(options)).isTruthy
            default: throw JSError.type("Expected GetRootNodeOptions")
            }
            guard let node else { return receiver }
            return wrap(node.root(composed: composed))
        }
        installNamespaceLookups(on: prototype)
    }

    /// WHATWG DOM §4.4 namespace lookup algorithms.
    private func installNamespaceLookups(on prototype: JSHostInterface) {
        func normalized(_ arguments: [JSValue], method: String, in context: JSContext) throws -> String? {
            guard let value = arguments.first else {
                throw JSError.type("Node.\(method) requires 1 argument")
            }
            switch value {
            case .null, .undefined: return nil
            default:
                let string = try context.string(value)
                return string.isEmpty ? nil : string
            }
        }

        func effectiveElement(for node: Node) -> Node? {
            if node.isElement { return node }
            if node.tag == "#document" { return node.firstElementChild }
            if node.tag == "#doctype" || node.isDocumentFragment { return nil }
            return node.parent.flatMap { $0.isElement ? $0 : nil }
        }

        func locateNamespace(on node: Node?, prefix: String?) -> String? {
            var current = node.flatMap(effectiveElement)
            while let element = current {
                if let uri = element.namespace.uri, element.prefix == prefix {
                    return uri
                }
                for entry in element.attributeList.entries where entry.name.namespace == QualifiedName.xmlns {
                    let matches =
                        if let prefix {
                            entry.name.prefix == "xmlns" && entry.name.localName == prefix
                        } else {
                            entry.name.prefix == nil && entry.name.localName == "xmlns"
                        }
                    if matches {
                        return entry.value.isEmpty ? nil : entry.value
                    }
                }
                current = element.parent.flatMap { $0.isElement ? $0 : nil }
            }
            return nil
        }

        func locatePrefix(on node: Node?, namespace: String) -> String? {
            var current = node.flatMap(effectiveElement)
            while let element = current {
                if element.namespace.uri == namespace, let prefix = element.prefix {
                    return prefix
                }
                for entry in element.attributeList.entries
                where entry.name.prefix == "xmlns" && entry.value == namespace {
                    return entry.name.localName
                }
                current = element.parent.flatMap { $0.isElement ? $0 : nil }
            }
            return nil
        }

        func lookupTarget(_ receiver: JSValue, in bridge: ScriptBridge) throws -> Node? {
            if let node = try bridge.treeNode(from: receiver) { return node }
            return try AttributeInterfaces.ownerElement(of: receiver)
        }

        prototype.method("lookupNamespaceURI", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try lookupTarget(receiver, in: self)
            let prefix = try normalized(arguments, method: "lookupNamespaceURI", in: self.context)
            return locateNamespace(on: node, prefix: prefix).map(JSValue.string) ?? .null
        }
        prototype.method("lookupPrefix", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try lookupTarget(receiver, in: self)
            guard let namespace = try normalized(arguments, method: "lookupPrefix", in: self.context) else {
                return .null
            }
            return locatePrefix(on: node, namespace: namespace).map(JSValue.string) ?? .null
        }
        prototype.method("isDefaultNamespace", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try lookupTarget(receiver, in: self)
            let namespace = try normalized(arguments, method: "isDefaultNamespace", in: self.context)
            return .boolean(locateNamespace(on: node, prefix: nil) == namespace)
        }
    }

    enum ParentNodeKind: UInt32 {
        case element = 1
        case document = 9
        case fragment = 11
    }

    func wrappedParent(_ receiver: JSValue, as kind: ParentNodeKind) throws -> Node {
        let node = try wrappedNode(from: receiver)
        guard node.nodeType == kind.rawValue else { throw JSError.type("Invalid ParentNode receiver") }
        return node
    }

    func installParentNodeMethods(on prototype: JSHostInterface, for kind: ParentNodeKind) {
        installParentTraversal(on: prototype, for: kind)
        installParentSelectors(on: prototype, for: kind)
        installMoveBefore(on: prototype, for: kind)
        for (name, position) in [
            ("prepend", Node.ChildInsertion.prepend), ("append", .before(nil)),
            ("replaceChildren", .replaceAll),
        ] {
            prototype.method(name, length: 0, unscopable: true) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let parent = try wrappedParent(receiver, as: kind)
                let children = try insertionNodes(arguments)
                try insertChildren(children, into: parent, at: position)
                return .undefined
            }
        }
    }

    func installChildNodeMethods(on prototype: JSHostInterface, accepting valid: @escaping (Node) -> Bool) {
        for name in ["before", "after", "replaceWith", "remove"] {
            prototype.method(name, length: 0, unscopable: true) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let node = try wrappedNode(from: receiver)
                guard valid(node) else { throw JSError.type("Invalid ChildNode receiver") }
                if name == "remove" {
                    try removeNode(node)
                    return .undefined
                }
                let children = try insertionNodes(arguments, relativeTo: node)
                guard let parent = node.parent else { return .undefined }
                let position: Node.ChildInsertion
                if name == "after" || (children.count > 1 && children.contains { $0 === node }) {
                    // When the temporary fragment takes the receiver, its old
                    // position and the gap after it have the same next sibling.
                    let moved = Set(children.map(ObjectIdentifier.init))
                    let following = parent.children.drop(while: { $0 !== node }).dropFirst()
                    position = .before(following.first { !moved.contains(ObjectIdentifier($0)) })
                } else {
                    position = name == "before" ? .before(node) : .replace(node)
                }
                try insertChildren(children, into: parent, at: position)
                return .undefined
            }
        }
    }

    /// Web IDL string conversion may reparent the receiver. Finish it before
    /// checking for a parent or allocating text wrappers for an insertion.
    private func insertionNodes(_ arguments: [JSValue], relativeTo child: Node? = nil) throws -> [Node] {
        enum Item {
            case node(JSValue)
            case text(DOMString)
        }
        let converted = try arguments.map { value -> Item in
            try context.hostIterationStep()
            if case .object(let object) = value,
                nodeWrapperTarget(object) != nil || AttributeInterfaces.isAttribute(value)
            {
                return .node(value)
            }
            return .text(try context.domString(value))
        }
        if let child, child.parent == nil { return [] }
        return try converted.map { item in
            switch item {
            case .text(let data):
                let text = Node(tag: "#text", domData: data)
                _ = wrapNewNode(text)
                return text
            case .node(let value):
                guard let node = try treeNode(from: value) else {
                    throw JSHostException("HierarchyRequestError", "Cannot insert an attribute")
                }
                return node
            }
        }
    }

    /// Fast path for inserting a single detached non-fragment child into a non-document parent
    /// in this bridge's document. Zero intermediate `[Node]` array allocations.
    private func insertSingleDetachedChild(_ child: Node, into parent: Node, before reference: Node?) throws {
        let isRendered = parent.isConnected
        let affectsSheets =
            isRendered
            && (parent.isInsideStyleElement || child.containsStyleSheetAffectingNode)
        let reactions =
            hasCustomElementDefinitions
            ? customElements.singleDetachedInsertionReactions(child, into: parent) : nil
        do {
            try parent.insertSingleDetachedChild(child, before: reference)
        } catch {
            throw error.exception
        }
        reconnectMediaPresentation(inSingle: child)
        if isRendered {
            prepareSingleConnectedContent(child, in: parent)
            if affectsSheets { authorSheets.invalidate() }
            invalidateLayout(changingChildrenOf: parent)
        } else {
            changedOutsideDocument()
        }
        reactions?()
    }

    func insertChildren(
        _ children: [Node],
        into parent: Node,
        at position: Node.ChildInsertion
    ) throws {
        // A same-origin caller can insert into another document. Run
        // connection steps, including scripts, under the destination policy.
        if parent.nodeDocument !== document, let frames, let page = frames.owner(of: parent),
            let owner = try page.scriptRealm(using: frames.session)
        {
            let removesLocalContent = children.contains { $0.isConnected && $0.nodeDocument === document }
            let removesLocalSheets =
                removesLocalContent
                && children.contains {
                    $0.parent?.isInsideStyleElement == true || $0.containsStyleSheetAffectingNode
                }
            try owner.insertChildren(children, into: parent, at: position)
            if frames.owner(of: parent) === page {
                page.startFrameNavigations(using: frames.session)
                page.updatePendingResources(using: frames.session)
            }
            if removesLocalSheets { authorSheets.invalidate() }
            if removesLocalContent { invalidateLayout() } else { frameContentChanged(page) }
            return
        }
        let removed = position.removedChildren(of: parent)
        let changed =
            !removed.isEmpty
            || children.contains { !$0.isDocumentFragment || !$0.children.isEmpty }
        // Moving a connected child can invalidate a second parent.
        let detached = children.allSatisfy { $0.parent == nil && !$0.isDocumentFragment }
        let isRendered = isInRenderedDocument(parent) || children.contains(where: isInRenderedDocument)
        let affectsSheets =
            changed && isRendered
            && (parent.isInsideStyleElement
                || removed.contains(where: \.containsStyleSheetAffectingNode)
                || children.contains {
                    $0.parent?.isInsideStyleElement == true || $0.containsStyleSheetAffectingNode
                })
        let sourceSheets =
            affectsSheets ? children.first(where: isInRenderedDocument).map(authorSheets(for:)) : nil
        let previous: [Node]?
        if changed && isRendered && detached && !affectsSheets && !removed.isEmpty && parent.isElement
            && clientGeometry?.hasCurrentLayout == true
        {
            if case .replaceAll = position {
                previous = removed
            } else {
                previous = parent.children
            }
        } else {
            previous = nil
        }
        let reactions =
            hasCustomElementDefinitions
            ? customElements.insertionReactions(children, into: parent, removing: removed) : nil
        do {
            let inserted = try parent.insertChildren(children, at: position)
            if !mediaPresentation.isEmpty {
                for node in removed { mediaPresentation.detach(in: node) }
            }
            reconnectMediaPresentation(in: inserted)
            if changed {
                prepareConnectedContent(inserted, in: parent)
            }
        } catch {
            throw error.exception
        }
        if affectsSheets {
            let targetSheets = authorSheets(for: parent)
            targetSheets.invalidate()
            if let sourceSheets, sourceSheets !== targetSheets {
                sourceSheets.invalidate()
            }
        }
        if changed, isRendered {
            invalidateLayout(changingChildrenOf: detached ? parent : nil, previous: previous)
        } else if changed {
            changedOutsideDocument()
        }
        reactions?()
    }

    func installElementPrototype(on prototype: JSHostInterface) {
        for (key, attribute) in [("id", "id"), ("className", "class")] {
            let name = QualifiedName(attribute)
            prototype.accessor(
                key,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    return .domString(try wrappedElement(from: receiver).attributeList[dom: name] ?? "")
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let node = try wrappedElement(from: receiver)
                    let text = try context.domString(value)
                    if attribute == "class" {
                        let (changed, previous) = node.updateAttributeReturningOld(name, value: text)
                        guard changed else { return }
                        invalidateLayout(
                            rendering: node,
                            reason: "style-attribute",
                            selectorMutation: .classes(
                                target: node,
                                names: Set(classTokens(previous?.text ?? "")).symmetricDifference(
                                    Set(classTokens(text.text))
                                )
                            )
                        )
                        if hasCustomElementDefinitions {
                            customElements.attributeChanged(name, on: node, from: previous, to: text)
                            customElements.updateFormOwners(afterChanging: "class")
                        }
                    } else {
                        changeAttribute(name, on: node, to: text)
                    }
                }
            )
        }
        installClassList(on: prototype)
        installChildNodeMethods(on: prototype, accepting: \.isElement)
        installParentNodeMethods(on: prototype, for: .element)
        installElementSiblings(on: prototype, accepting: \.isElement)
        installShadowHost(on: prototype)
        installElementSelectors(on: prototype)
        installClientRects(on: prototype)
        installScrollIntoView(on: prototype)
        installAdjacentInsertion(on: prototype)
        installPointerCapture(on: prototype)
        prototype.method("animate", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let element = try wrappedElement(from: receiver)
            return try animations.animate(element: element, arguments: arguments)
        }
        prototype.method("getAnimations", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let element = try wrappedElement(from: receiver)
            var subtree = false
            if let options = arguments.first {
                switch options {
                case .undefined, .null: break
                case .object:
                    subtree = try context.property("subtree", of: options).isTruthy
                default: throw JSError.type("Expected a GetAnimationsOptions dictionary")
                }
            }
            return try context.makeArray(
                animations.animations(for: .element(element, subtree: subtree))
            )
        }
        for (name, outer) in [("innerHTML", false), ("outerHTML", true)] {
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    try self?.markup(of: receiver, includingElement: outer) ?? .undefined
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let element = try wrappedElement(from: receiver)
                    // DOMString conversion may move the element to another parent.
                    let source = try trustedTypes.enforce(
                        .html,
                        sink: outer ? "Element outerHTML" : "Element innerHTML",
                        value: value,
                        nullToEmpty: true
                    )
                    if outer {
                        try replaceMarkup(of: element, with: source)
                    } else {
                        let fragment = parseInertHTML(source, fragmentContext: element)
                        try insertChildren(
                            [fragment],
                            into: element.templateContents ?? element,
                            at: .replaceAll
                        )
                    }
                }
            )
        }
        prototype.method("getHTML", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let element = try wrappedElement(from: receiver)
            let options = try getHTMLOptions(arguments.first)
            return try serializeMarkup(
                of: element,
                includingElement: false,
                serializableShadowRoots: options.serializableShadowRoots,
                shadowRoots: options.shadowRoots
            )
        }
        prototype.method("setHTML", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let element = try wrappedElement(from: receiver)
            guard let first = arguments.first else {
                throw JSError.type("Element.setHTML requires a markup string")
            }
            let source = try context.string(first)
            let config = try ScriptSanitizer.safeConfiguration(
                from: arguments.count > 1 ? arguments[1] : nil,
                in: context
            )
            if SanitizerConfiguration.isUnsafeElement(element) {
                try insertChildren([], into: element, at: .replaceAll)
                return .undefined
            }
            let fragment = parseInertHTML(
                source,
                fragmentContext: element,
                allowDeclarativeShadowRoots: false
            )
            ScriptSanitizer.sanitizeSubtree(of: fragment, using: config)
            try insertChildren(
                [fragment],
                into: element.templateContents ?? element,
                at: .replaceAll
            )
            return .undefined
        }
        prototype.method("setHTMLUnsafe", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let element = try wrappedElement(from: receiver)
            guard let first = arguments.first else {
                throw JSError.type("Element.setHTMLUnsafe requires a markup string")
            }
            let source = try trustedTypes.enforce(
                .html,
                sink: "Element setHTMLUnsafe",
                value: first
            )
            let fragment = parseInertHTML(
                source,
                fragmentContext: element,
                allowDeclarativeShadowRoots: true
            )
            try insertChildren(
                [fragment],
                into: element.templateContents ?? element,
                at: .replaceAll
            )
            return .undefined
        }
        prototype.getter("tagName") { [weak self] receiver in
            guard let self else { return .undefined }
            return try nodeName(of: wrappedElement(from: receiver))
        }
        prototype.getter("namespaceURI") { [weak self] receiver in
            guard let self else { return .undefined }
            return try wrappedElement(from: receiver).namespace.uri.map(JSValue.string) ?? .null
        }
        prototype.getter("prefix") { [weak self] receiver in
            guard let self else { return .undefined }
            return try wrappedElement(from: receiver).prefix.map(JSValue.string) ?? .null
        }
        prototype.getter("localName") { [weak self] receiver in
            guard let self else { return .undefined }
            return .string(try wrappedElement(from: receiver).tag)
        }
    }

    private func installScrollIntoView(on prototype: JSHostInterface) {
        prototype.method("scrollIntoView", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let element = try wrappedElement(from: receiver)
            var behavior: ClientGeometry.ScrollBehavior = .auto
            var block: ClientGeometry.ScrollLogicalPosition = .start
            var inline: ClientGeometry.ScrollLogicalPosition = .nearest
            if let arg = arguments.first {
                switch arg {
                case .undefined, .null:
                    break
                case .object:
                    // Web IDL dictionary members converted in lexicographic order.
                    let behaviorValue = try context.property("behavior", of: arg)
                    if case .undefined = behaviorValue {
                    } else {
                        guard
                            let parsed = ClientGeometry.ScrollBehavior(
                                rawValue: try context.string(behaviorValue)
                            )
                        else {
                            throw JSError.type("Invalid scroll behavior")
                        }
                        behavior = parsed
                    }
                    let blockValue = try context.property("block", of: arg)
                    if case .undefined = blockValue {
                    } else {
                        guard
                            let parsed = ClientGeometry.ScrollLogicalPosition(
                                rawValue: try context.string(blockValue)
                            )
                        else {
                            throw JSError.type("Invalid scrollIntoView block position")
                        }
                        block = parsed
                    }
                    let inlineValue = try context.property("inline", of: arg)
                    if case .undefined = inlineValue {
                    } else {
                        guard
                            let parsed = ClientGeometry.ScrollLogicalPosition(
                                rawValue: try context.string(inlineValue)
                            )
                        else {
                            throw JSError.type("Invalid scrollIntoView inline position")
                        }
                        inline = parsed
                    }
                default:
                    block = arg.isTruthy ? .start : .end
                }
            }
            guard element.root(composed: true) === document else { return .undefined }
            if clientGeometry?.scrollIntoView(
                element,
                block: block,
                inline: inline,
                behavior: behavior
            ) == true {
                scrollChanged = true
            }
            return .undefined
        }
    }

    private func installAdjacentInsertion(on prototype: JSHostInterface) {
        enum Content {
            case node(Node)
            case html(String)
        }
        for method in ["insertAdjacentHTML", "insertAdjacentElement", "insertAdjacentText"] {
            prototype.method(method, length: 2) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let element = try wrappedElement(from: receiver)
                guard arguments.count >= 2 else { throw JSError.type("Missing argument to \(method)") }
                let position = try context.string(arguments[0]).asciiLowercased
                // Conversion can move the receiver and takes precedence over position errors.
                let content: Content
                switch method {
                case "insertAdjacentHTML":
                    content = .html(
                        try trustedTypes.enforce(
                            .html,
                            sink: "Element insertAdjacentHTML",
                            value: arguments[1]
                        )
                    )
                case "insertAdjacentElement": content = .node(try wrappedElement(from: arguments[1]))
                default: content = .node(Node(tag: "#text", domData: try context.domString(arguments[1])))
                }

                let parent: Node
                let insertion: Node.ChildInsertion
                switch position {
                case "beforebegin", "afterend":
                    if case .html = content, element.parent == nil || element.parent?.tag == "#document" {
                        throw JSHostException("NoModificationAllowedError", "Cannot insert markup here")
                    }
                    guard let owner = element.parent else {
                        return method == "insertAdjacentElement" ? .null : .undefined
                    }
                    parent = owner
                    insertion = .before(position == "beforebegin" ? element : element.nextSibling)
                case "afterbegin", "beforeend":
                    parent = element
                    insertion = position == "afterbegin" ? .prepend : .before(nil)
                default:
                    throw JSHostException("SyntaxError", "Invalid adjacent insertion position")
                }

                let child: Node
                switch content {
                case .node(let node): child = node
                case .html(let source):
                    child = parseInertHTML(
                        source,
                        fragmentContext: markupContext(for: parent, adjacent: true)
                    )
                }
                try insertChildren([child], into: parent, at: insertion)
                return method == "insertAdjacentElement" ? arguments[1] : .undefined
            }
        }
    }

    /// The HTML fragment parser needs an element context. Adjacent insertion
    /// also substitutes a body when inserting into an HTML root element.
    private func markupContext(for parent: Node, adjacent: Bool) -> Node {
        if parent.isDocumentFragment || (adjacent && parent.namespace == .html && parent.tag == "html") {
            let body = Node(tag: "body")
            body.ownerDocument = parent.nodeDocument
            return body
        }
        return parent
    }

    private func replaceMarkup(of element: Node, with source: String) throws {
        guard let parent = element.parent else { return }
        guard parent.tag != "#document" else {
            throw JSHostException("NoModificationAllowedError", "Cannot replace a document element")
        }
        let fragment = parseInertHTML(source, fragmentContext: markupContext(for: parent, adjacent: false))
        try insertChildren([fragment], into: parent, at: .replace(element))
    }

    private func markup(of receiver: JSValue, includingElement: Bool) throws -> JSValue {
        try serializeMarkup(of: wrappedElement(from: receiver), includingElement: includingElement)
    }

    func getHTMLOptions(_ value: JSValue?) throws -> (
        serializableShadowRoots: Bool, shadowRoots: Set<ObjectIdentifier>
    ) {
        guard let value else { return (false, []) }
        switch value {
        case .undefined, .null:
            return (false, [])
        case .object:
            // Web IDL dictionary members are converted in lexicographic order.
            let serializable = try context.property("serializableShadowRoots", of: value).isTruthy
            let rootsValue = try context.property("shadowRoots", of: value)
            var roots = Set<ObjectIdentifier>()
            if case .undefined = rootsValue {
                return (serializable, roots)
            }
            let iterable = try context.forEachIterable(rootsValue) { item in
                let node = try wrappedNode(from: item)
                guard node.shadowOptions != nil else {
                    throw JSError.type("shadowRoots entries must be ShadowRoot instances")
                }
                roots.insert(ObjectIdentifier(node))
            }
            guard iterable else { throw JSError.type("shadowRoots must be iterable") }
            return (serializable, roots)
        default:
            throw JSError.type("Expected a GetHTMLOptions dictionary")
        }
    }

    func serializeMarkup(
        of node: Node,
        includingElement: Bool,
        serializableShadowRoots: Bool = false,
        shadowRoots: Set<ObjectIdentifier> = []
    ) throws -> JSValue {
        do {
            let markup = try HTMLSerializer.serialize(
                node,
                includingElement: includingElement,
                serializableShadowRoots: serializableShadowRoots,
                shadowRoots: shadowRoots,
                step: context.hostIterationStep
            )
            return .string(markup)
        } catch is HTMLSerializer.LimitExceeded {
            throw JSError.range("Cannot serialize a tree deeper than the available stack")
        }
    }

    func wrappedElement(from value: JSValue) throws -> Node {
        let node = try wrappedNode(from: value)
        guard node.isElement else { throw JSError.type("value is not an Element") }
        return node
    }

    func wrappedElement(_ receiver: JSValue, as kind: WebInterface) throws -> Node {
        let node = try wrappedElement(from: receiver)
        if kind == .webHTMLElement && node.namespace == .html { return node }
        if kind == .webHTMLMediaElement
            && (node.htmlInterface == .webHTMLAudioElement || node.htmlInterface == .webHTMLVideoElement)
        {
            return node
        }
        guard node.htmlInterface == kind else { throw JSError.type("Expected a \(kind.rawValue)") }
        return node
    }

    func reflectString(
        _ name: String,
        nullAsEmpty: Bool = false,
        attribute: String? = nil,
        on prototype: JSHostInterface,
        kind: WebInterface
    ) {
        let attribute = attribute ?? name.asciiLowercased
        prototype.accessor(
            name,
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let node = try wrappedElement(receiver, as: kind)
                return .domString(node.attributeList[dom: QualifiedName(attribute)] ?? "")
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: kind)
                let text: DOMString
                if nullAsEmpty, case .null = value { text = "" } else { text = try context.domString(value) }
                node.updateAttribute(QualifiedName(attribute), value: text)
                attributeDidChange(attribute, on: node)
            }
        )
    }

    func reflectBoolean(
        _ name: String,
        attribute: String? = nil,
        on prototype: JSHostInterface,
        kind: WebInterface
    ) {
        let attribute = attribute ?? name.asciiLowercased
        prototype.accessor(
            name,
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .boolean(try wrappedElement(receiver, as: kind)[attribute] != nil)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: kind)
                if value.isTruthy {
                    node.setAttribute(attribute, value: "")
                } else {
                    node.removeAttribute(attribute)
                }
                attributeDidChange(attribute, on: node)
            }
        )
    }

    func reflectURL(
        _ name: String,
        attribute: String? = nil,
        on prototype: JSHostInterface,
        kind: WebInterface
    ) {
        let attribute = attribute ?? name.asciiLowercased
        prototype.accessor(
            name,
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let node = try wrappedElement(receiver, as: kind)
                return reflectedURL(node[attribute], of: node)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: kind)
                node.setAttribute(attribute, value: try context.string(value))
                attributeDidChange(attribute, on: node)
            }
        )
    }

    func reflectCrossOrigin(on prototype: JSHostInterface, kind: WebInterface) {
        prototype.accessor(
            "crossOrigin",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                guard let raw = try wrappedElement(receiver, as: kind)["crossorigin"] else { return .null }
                return .string(raw.asciiLowercased == "use-credentials" ? "use-credentials" : "anonymous")
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: kind)
                switch value {
                case .null, .undefined:
                    node.removeAttribute("crossorigin")
                default:
                    node.setAttribute("crossorigin", value: try context.string(value))
                }
                attributeDidChange("crossorigin", on: node)
            }
        )
    }

    func reflectReferrerPolicy(on prototype: JSHostInterface, kind: WebInterface) {
        prototype.accessor(
            "referrerPolicy",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let raw = try wrappedElement(receiver, as: kind)["referrerpolicy"]?.asciiLowercased ?? ""
                return .string(ReferrerPolicy(rawValue: raw)?.rawValue ?? "")
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: kind)
                node.setAttribute("referrerpolicy", value: try context.string(value))
                attributeDidChange("referrerpolicy", on: node)
            }
        )
    }

    /// Validate a Node receiver or argument. Attr wrappers have no tree node.
    func treeNode(from value: JSValue) throws -> Node? {
        if case .object(let object) = value, let node = nodeWrapperTarget(object) { return node }
        if AttributeInterfaces.isAttribute(value) { return nil }
        throw JSError.type("value is not a Node")
    }

    func wrappedNode(from value: JSValue?) throws -> Node {
        guard case .object(let object) = value, let node = nodeWrapperTarget(object) else {
            throw JSError.type("value is not a Node")
        }
        return node
    }
}
