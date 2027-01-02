import DOM
import JavaScript

extension ScriptBridge {
    func installNodeTraversal(on prototype: JSHostInterface) {
        let bridgeRef = selfRef
        prototype.getter("parentNode") { receiver in
            try bridgeRef.withBridge { bridge in
                bridge.wrapNode(try bridge.treeNode(from: receiver)?.parent)
            } ?? .undefined
        }
        prototype.getter("firstChild") { receiver in
            try bridgeRef.withBridge { bridge in
                bridge.wrapNode(try bridge.treeNode(from: receiver)?.children.first)
            } ?? .undefined
        }
        prototype.getter("lastChild") { receiver in
            try bridgeRef.withBridge { bridge in
                bridge.wrapNode(try bridge.treeNode(from: receiver)?.children.last)
            } ?? .undefined
        }
        prototype.getter("previousSibling") { receiver in
            try bridgeRef.withBridge { bridge in
                bridge.wrapNode(try bridge.treeNode(from: receiver)?.previousSibling)
            } ?? .undefined
        }
        prototype.getter("nextSibling") { receiver in
            try bridgeRef.withBridge { bridge in
                bridge.wrapNode(try bridge.treeNode(from: receiver)?.nextSibling)
            } ?? .undefined
        }
        prototype.getter("parentElement") { receiver in
            try bridgeRef.withBridge { bridge in
                guard let parent = try bridge.treeNode(from: receiver)?.parent, parent.isElement else {
                    return .null
                }
                return bridge.wrapNode(parent)
            } ?? .undefined
        }
        prototype.getter("ownerDocument") { receiver in
            try bridgeRef.withBridge { bridge in
                if let node = try bridge.treeNode(from: receiver) {
                    return bridge.wrapNode(node.ownerDocument)
                }
                return try bridge.wrapNode(AttributeInterfaces.ownerDocument(of: receiver))
            } ?? .undefined
        }
        prototype.method("hasChildNodes", length: 0) { receiver, _ in
            try bridgeRef.withBridge { bridge in
                .boolean(try bridge.treeNode(from: receiver)?.children.isEmpty == false)
            } ?? .undefined
        }
        installChildCollection(on: prototype, parentKind: nil)
    }

    func installParentTraversal(on prototype: JSHostInterface, for kind: ParentNodeKind) {
        installChildCollection(on: prototype, parentKind: kind)
        prototype.getter("firstElementChild") { [weak self] receiver in
            guard let self else { return .undefined }
            return try wrap(wrappedParent(receiver, as: kind).firstElementChild)
        }
        prototype.getter("lastElementChild") { [weak self] receiver in
            guard let self else { return .undefined }
            return try wrap(wrappedParent(receiver, as: kind).lastElementChild)
        }
        prototype.getter("childElementCount") { [weak self] receiver in
            guard let self else { return .undefined }
            return .number(Double(try wrappedParent(receiver, as: kind).childElementCount))
        }
    }

    // Both collections are live and [SameObject], even when the getter is called directly.
    private func installChildCollection(on prototype: JSHostInterface, parentKind: ParentNodeKind?) {
        let name = parentKind == nil ? "childNodes" : "children"
        let cache = JSHostSlot(name)
        prototype.getter(name) { [weak self] receiver in
            guard let self, case .object(let object) = receiver else { throw JSError.type("Expected a Node") }
            let node: Node?
            if let parentKind {
                node = try wrappedParent(receiver, as: parentKind)
            } else {
                node = try treeNode(from: receiver)
            }
            if let list = cache[object] { return list }
            let list = makeCollection(parentKind != nil ? .html : .nodeList, owner: object) { [weak node] in
                guard let node else { return [] }
                return parentKind == nil ? node.children : node.elementChildren
            }
            cache[object] = list
            return list
        }
    }

    func installElementSiblings(on prototype: JSHostInterface, accepting valid: @escaping (Node) -> Bool) {
        for (name, path) in [
            ("previousElementSibling", \Node.previousElementSibling),
            ("nextElementSibling", \Node.nextElementSibling),
        ] {
            prototype.getter(name) { [weak self] receiver in
                guard let self else { return .undefined }
                let node = try wrappedNode(from: receiver)
                guard valid(node) else { throw JSError.type("Invalid sibling receiver") }
                return wrap(node[keyPath: path])
            }
        }
    }

    func installNodeValues(on prototype: JSHostInterface) {
        let bridgeRef = selfRef
        for key in ["nodeValue", "textContent"] {
            let isTextContent = key == "textContent"
            prototype.accessor(
                key,
                get: { receiver in
                    try bridgeRef.withBridge { bridge in
                        guard let node = try bridge.treeNode(from: receiver) else {
                            return try AttributeInterfaces.value(of: receiver)
                        }
                        if node.isCharacterData
                            || (isTextContent && (node.isElement || node.isDocumentFragment))
                        {
                            return .domString(node.domTextContent)
                        }
                        return .null
                    } ?? .undefined
                },
                set: { receiver, value in
                    try bridgeRef.withBridge { bridge in
                        let node = try bridge.treeNode(from: receiver)
                        guard let node else {
                            return try AttributeInterfaces.setValue(
                                rawValue: value,
                                sink: "Attr value",
                                nullToEmpty: true,
                                undefinedToEmpty: true,
                                of: receiver,
                                in: bridge
                            )
                        }
                        let text: DOMString
                        if isTextContent, node.namespace == .html, node.tag == "script" {
                            text = try bridge.trustedTypes.enforceDOMString(
                                .script,
                                sink: "Node textContent",
                                value: value,
                                nullToEmpty: true,
                                undefinedToEmpty: true
                            )
                        } else {
                            switch value {
                            case .null, .undefined: text = ""
                            case .string(let s) where s.isWellFormed: text = .unicode(s.text)
                            default: text = try bridge.context.domString(value)
                            }
                        }
                        if node.isCharacterData
                            || (isTextContent && (node.isElement || node.isDocumentFragment))
                        {
                            bridge.setTextContent(text, on: node)
                        }
                    }
                }
            )
        }
    }

    func setInnerText(_ value: JSValue, on node: Node) throws {
        let text: DOMString
        if node.tag == "script" {
            text = try trustedTypes.enforceDOMString(
                .script,
                sink: "HTMLScriptElement innerText",
                value: value,
                nullToEmpty: true
            )
        } else if case .null = value {
            text = ""
        } else {
            text = try context.domString(value)
        }
        if node.tag == "style" { resetStyleElementRules(for: node) }
        try insertChildren(Node.renderedTextFragment(text), into: node, at: .replaceAll)
    }

    func setTextContent(_ text: DOMString, on node: Node) {
        if node.tag == "style" {
            resetStyleElementRules(for: node)
        }
        let isRendered = isInRenderedDocument(node)
        let previous = node.children
        let affectsSheets =
            isRendered
            && (node.isInsideStyleElement || previous.contains(where: \.containsStyleSheetAffectingNode))
        let targetParent = isRendered && node.isText ? (node.parent ?? node) : node
        // Both nodeValue and replacing a sole text child can toggle :empty
        // or automatic direction. A sibling or ancestor may then match.
        let editedText = node.isText ? node : (previous.count == 1 ? previous.first : nil)
        let textAffectsSelectors =
            isRendered
            && editedText.map { $0.isText && !canRetainCharacterDataChange(on: $0, replacingWith: text) }
                == true
        let previousChildren: [Node]?
        if isRendered && !affectsSheets {
            if node.isText {
                previousChildren =
                    clientGeometry?.hasRetainedLayout == true ? targetParent.children : nil
            } else {
                previousChildren = previous
            }
        } else {
            previousChildren = nil
        }
        node.domTextContent = text
        if affectsSheets { authorSheets(for: node).invalidate() }
        if isRendered {
            if textAffectsSelectors {
                invalidateLayout(rendering: node)
            } else if !targetParent.isOwnedBy(document), let page = frames?.owner(of: targetParent) {
                if let realm = page.scripts, realm !== self {
                    realm.invalidateLayout(changingChildrenOf: targetParent, previous: previousChildren)
                } else {
                    page.clientGeometry?.invalidate(
                        changingChildrenOf: targetParent,
                        previous: previousChildren
                    )
                }
                frameContentChanged(page)
            } else {
                invalidateLayout(changingChildrenOf: targetParent, previous: previousChildren)
            }
        } else {
            changedOutsideDocument()
        }
        if node.tag == "script" { prepareInsertedScript(node) }
    }

    func nodeName(of node: Node) -> JSValue {
        if node.tag == "#doctype" { return .domString(node.domData) }
        if !node.isElement { return .string(node.processingInstructionTarget ?? node.tag) }
        let name = node.qualifiedName
        guard node.usesHTMLCasing else { return .string(name) }
        return .string(
            String(
                decoding: name.utf8.map { (97...122).contains($0) ? $0 - 32 : $0 },
                as: UTF8.self
            )
        )
    }
}
