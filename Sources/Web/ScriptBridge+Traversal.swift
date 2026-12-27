import DOM
import JavaScript

extension ScriptBridge {
    func installNodeTraversal(on prototype: JSHostInterface) {
        let relations: [(String, (Node) -> Node?)] = [
            ("parentNode", { $0.parent }),
            ("firstChild", { $0.children.first }),
            ("lastChild", { $0.children.last }),
            ("previousSibling", { $0.previousSibling }),
            ("nextSibling", { $0.nextSibling }),
        ]
        for (name, related) in relations {
            prototype.getter(name) { [weak self] receiver in
                guard let self else { return .undefined }
                return try wrap(treeNode(from: receiver).flatMap(related))
            }
        }
        prototype.getter("parentElement") { [weak self] receiver in
            guard let self else { return .undefined }
            guard let parent = try treeNode(from: receiver)?.parent, parent.isElement else { return .null }
            return wrap(parent)
        }
        prototype.getter("ownerDocument") { [weak self] receiver in
            guard let self else { return .undefined }
            if let node = try treeNode(from: receiver) { return wrap(node.ownerDocument) }
            return try wrap(AttributeInterfaces.ownerDocument(of: receiver))
        }
        prototype.method("hasChildNodes", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            return .boolean(try treeNode(from: receiver)?.children.isEmpty == false)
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
        for key in ["nodeValue", "textContent"] {
            func applies(to node: Node) -> Bool {
                node.isCharacterData || (key == "textContent" && (node.isElement || node.isDocumentFragment))
            }
            prototype.accessor(
                key,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    guard let node = try treeNode(from: receiver) else {
                        return try AttributeInterfaces.value(of: receiver)
                    }
                    return applies(to: node) ? .domString(node.domTextContent) : .null
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let node = try treeNode(from: receiver)
                    guard let node else {
                        return try AttributeInterfaces.setValue(
                            rawValue: value,
                            sink: "Attr value",
                            nullToEmpty: true,
                            undefinedToEmpty: true,
                            of: receiver,
                            in: self
                        )
                    }
                    let text: DOMString
                    if key == "textContent", node.namespace == .html, node.tag == "script" {
                        text = try trustedTypes.enforceDOMString(
                            .script,
                            sink: "Node textContent",
                            value: value,
                            nullToEmpty: true,
                            undefinedToEmpty: true
                        )
                    } else {
                        switch value {
                        case .null, .undefined: text = ""
                        default: text = try context.domString(value)
                        }
                    }
                    if applies(to: node) { setTextContent(text, on: node) }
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
        let previous = node.children
        let affectsSheets =
            isInRenderedDocument(node)
            && (node.isInsideStyleElement || previous.contains(where: \.containsStyleSheetAffectingNode))
        node.domTextContent = text
        if affectsSheets { authorSheets(for: node).invalidate() }
        if isInRenderedDocument(node) { invalidateLayout(changingChildrenOf: node, previous: previous) }
        invalidateLayout(rendering: node)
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
