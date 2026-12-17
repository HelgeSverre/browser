import DOM
import JavaScript

extension Node {
    var isCharacterData: Bool { tag == "#text" || tag == "#comment" }
}

extension ScriptBridge {
    func installNodeTraversal(on prototype: JSHostInterface) {
        let relations: [(String, KeyPath<Node, Node?>)] = [
            ("parentNode", \Node.parent),
            ("firstChild", \Node.children.first),
            ("lastChild", \Node.children.last),
            ("previousSibling", \Node.previousSibling),
            ("nextSibling", \Node.nextSibling),
        ]
        for (name, path) in relations {
            prototype.getter(name) { [weak self] receiver in
                guard let self else { return .undefined }
                return try wrap(treeNode(from: receiver)?[keyPath: path])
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

    func installNodeValues(on object: JSObject, node: Node) {
        if node.tag == "#document" || node.tag == "#doctype" {
            object.defineAccessor("textContent", getter: { .null }, setter: { _ in })
        }
        guard node.isCharacterData else {
            object.defineAccessor("nodeValue", getter: { .null })
            return
        }
        let setData: (JSValue) -> Void = { [weak self, weak node] value in
            guard let node else { return }
            let data: String
            if case .null = value {
                data = ""
            } else {
                data = value.description
            }
            guard node.data != data else { return }
            node.data = data
            self?.needsLayout = true
        }
        object.defineAccessor("data", getter: { .string(node.data) }, setter: setData)
        object.defineAccessor("nodeValue", getter: { .string(node.data) }, setter: setData)
        object.defineAccessor("length", getter: { .number(Double(node.data.utf16.count)) })
    }

    func nodeName(of node: Node) -> String {
        if node.tag == "#doctype" { return node.data }
        if node.tag.hasPrefix("#") { return node.tag }
        let name = node.qualifiedName
        guard node.namespace == .html else { return name }
        return String(
            decoding: name.utf8.map { (97...122).contains($0) ? $0 - 32 : $0 },
            as: UTF8.self
        )
    }
}
