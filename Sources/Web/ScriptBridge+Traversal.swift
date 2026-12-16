import DOM
import JavaScript

extension ScriptBridge {
    func installNodeTraversal(on object: JSObject, node: Node) {
        let children = makeCollection(named: false) { [weak node] in node?.children ?? [] }
        object.defineAccessor("childNodes", getter: { children })
        object.defineAccessor(
            "firstChild",
            getter: { [weak self, weak node] in
                self?.wrap(node?.children.first) ?? .null
            }
        )
        object.defineAccessor(
            "lastChild",
            getter: { [weak self, weak node] in
                self?.wrap(node?.children.last) ?? .null
            }
        )
        object.defineAccessor(
            "previousSibling",
            getter: { [weak self, weak node] in
                guard let self, let node else { return .null }
                return self.wrap(self.previousSibling(of: node))
            }
        )
        object.defineAccessor(
            "nextSibling",
            getter: { [weak self, weak node] in
                guard let self, let node else { return .null }
                return self.wrap(self.nextSibling(of: node))
            }
        )
        object.defineHostFunction("hasChildNodes") { [weak node] _ in
            .boolean(!(node?.children.isEmpty ?? true))
        }

        let type = nodeType(of: node)
        let name = nodeName(of: node)
        object.defineAccessor("nodeType", getter: { .number(Double(type)) })
        object.defineAccessor("nodeName", getter: { .string(name) })
        object.defineAccessor(
            "ownerDocument",
            getter: { [weak self, weak node] in
                guard let self, node?.tag != "#document" else { return .null }
                return self.wrap(self.document)
            }
        )

        guard node.tag == "#text" || node.tag == "#comment" else {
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

    private func previousSibling(of node: Node) -> Node? {
        guard let parent = node.parent,
            let index = parent.children.firstIndex(where: { $0 === node }), index > 0
        else { return nil }
        return parent.children[index - 1]
    }

    private func nextSibling(of node: Node) -> Node? {
        guard let parent = node.parent,
            let index = parent.children.firstIndex(where: { $0 === node }), index + 1 < parent.children.count
        else { return nil }
        return parent.children[index + 1]
    }

    private func nodeType(of node: Node) -> Int {
        switch node.tag {
        case "#document": 9
        case "#text": 3
        case "#comment": 8
        default: 1
        }
    }

    private func nodeName(of node: Node) -> String {
        if node.tag.hasPrefix("#") { return node.tag }
        guard node.namespace == .html else { return node.tag }
        return String(
            decoding: node.tag.utf8.map { (97...122).contains($0) ? $0 - 32 : $0 },
            as: UTF8.self
        )
    }
}
