import DOM
import JavaScript

extension ScriptBridge {
    func installNodeTraversal(on object: JSObject, node: Node) {
        func relation(_ name: String, _ path: KeyPath<Node, Node?>) {
            object.defineAccessor(name) { [weak self, weak node] in
                self?.wrap(node?[keyPath: path]) ?? .null
            }
        }

        let childNodes = makeCollection(named: false) { [weak node] in node?.children ?? [] }
        object.defineAccessor("childNodes", getter: { childNodes })
        relation("firstChild", \.children.first)
        relation("lastChild", \.children.last)
        relation("previousSibling", \.previousSibling)
        relation("nextSibling", \.nextSibling)
        object.defineHostFunction("hasChildNodes") { [weak node] _ in
            .boolean(!(node?.children.isEmpty ?? true))
        }

        if node.isParentNode {
            let children = makeCollection { [weak node] in node?.elementChildren ?? [] }
            object.defineAccessor("children", getter: { children })
            relation("firstElementChild", \.firstElementChild)
            relation("lastElementChild", \.lastElementChild)
            object.defineAccessor("childElementCount") { [weak node] in
                .number(Double(node?.childElementCount ?? 0))
            }
        }
        let isCharacterData = node.tag == "#text" || node.tag == "#comment"
        if node.isElement || isCharacterData {
            relation("previousElementSibling", \.previousElementSibling)
            relation("nextElementSibling", \.nextElementSibling)
        }

        let type = node.nodeType
        let name = nodeName(of: node)
        object.defineAccessor("nodeType", getter: { .number(Double(type)) })
        object.defineAccessor("nodeName", getter: { .string(name) })
        object.defineAccessor(
            "ownerDocument",
            getter: { [weak self, weak node] in
                guard let self, let node, node.tag != "#document" else { return .null }
                return self.wrap(node.inTemplateDocument ? templateDocument : document)
            }
        )

        guard isCharacterData else {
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
        if node.tag.hasPrefix("#") { return node.tag }
        guard node.namespace == .html else { return node.tag }
        return String(
            decoding: node.tag.utf8.map { (97...122).contains($0) ? $0 - 32 : $0 },
            as: UTF8.self
        )
    }
}
