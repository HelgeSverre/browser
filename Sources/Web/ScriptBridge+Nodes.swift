import DOM
import JavaScript

extension ScriptBridge {
    func installNodeFactory(on documentObject: JSObject) {
        installTreeTraversal(on: documentObject)
        documentObject.defineHostFunction("createElement") { [weak self] arguments in
            guard let self else { return .undefined }
            guard let value = arguments.first else { throw JSError.type("Missing element name") }
            guard let node = Node.htmlElement(named: value.description) else {
                throw JSHostException("InvalidCharacterError", "Invalid element name")
            }
            return try wrapNewNode(node)
        }
        documentObject.defineHostFunction("createTextNode") { [weak self] arguments in
            guard let self else { return .undefined }
            guard let value = arguments.first else { throw JSError.type("Missing text") }
            return try wrapNewNode(Node(tag: "#text", data: value.description))
        }
    }

    private func wrapNewNode(_ node: Node) throws -> JSValue {
        guard nodes.count < 16_384 else { throw JSError.range("Document node limit reached") }
        return wrap(node)
    }

    func installNodeOperations(on object: JSObject, node: Node) {
        installNodeTraversal(on: object, node: node)
        object.defineAccessor(
            "parentNode",
            getter: { [weak self, weak node] in
                self?.wrap(node?.parent) ?? .null
            }
        )
        object.defineHostFunction("appendChild") { [weak self, weak node] arguments in
            guard let self, let node else { return .undefined }
            let child = try wrappedNode(from: arguments.first)
            guard node.appendChild(child) else {
                throw JSHostException("HierarchyRequestError", "Cannot insert this node here")
            }
            needsLayout = true
            return wrap(child)
        }
        object.defineHostFunction("append") { [weak self, weak node] arguments in
            guard let self, let node else { return .undefined }
            let children = try arguments.map { value in
                if case .object(let object) = value, let child = nodes[ObjectIdentifier(object)] {
                    return child
                }
                return try makeTextNode(self.context.string(value))
            }
            guard children.allSatisfy(node.canAppendChild) else {
                throw JSHostException("HierarchyRequestError", "Cannot insert this node here")
            }
            for child in children {
                guard node.appendChild(child) else {
                    throw JSHostException("HierarchyRequestError", "Cannot insert this node here")
                }
            }
            if !children.isEmpty { needsLayout = true }
            return .undefined
        }
        object.defineHostFunction("removeChild") { [weak self, weak node] arguments in
            guard let self, let node else { return .undefined }
            let child = try wrappedNode(from: arguments.first)
            guard node.remove(child) else { throw JSHostException("NotFoundError", "Node is not a child") }
            needsLayout = true
            return wrap(child)
        }
        guard node.tag != "#document" else { return }
        object.defineHostFunction("remove") { [weak self, weak node] _ in
            guard let self, let node else { return .undefined }
            if let parent = node.parent, parent.remove(node) { needsLayout = true }
            return .undefined
        }
        guard !node.tag.hasPrefix("#") else { return }
        let classList = makeClassList(for: node)
        object.defineAccessor("classList", getter: { .object(classList) })
        object.defineHostFunction("getAttribute") { [weak node] arguments in
            guard let node else { return .null }
            guard let name = arguments.first else { throw JSError.type("Missing attribute name") }
            return node[name.description].map(JSValue.string) ?? .null
        }
        object.defineHostFunction("hasAttribute") { [weak node] arguments in
            guard let node else { return .boolean(false) }
            guard let name = arguments.first else { throw JSError.type("Missing attribute name") }
            return .boolean(node[name.description] != nil)
        }
        object.defineHostFunction("setAttribute") { [weak self, weak node] arguments in
            guard let self, let node else { return .undefined }
            guard arguments.count >= 2 else { throw JSError.type("Missing attribute name or value") }
            let name = arguments[0].description
            let value = arguments[1].description
            guard node[name] != value else { return .undefined }
            guard node.setAttribute(name, value: value) else {
                throw JSHostException("InvalidCharacterError", "Invalid attribute name")
            }
            needsLayout = true
            return .undefined
        }
        object.defineHostFunction("removeAttribute") { [weak self, weak node] arguments in
            guard let self, let node else { return .undefined }
            guard let name = arguments.first else { throw JSError.type("Missing attribute name") }
            if node.removeAttribute(name.description) { needsLayout = true }
            return .undefined
        }
    }

    func wrappedNode(from value: JSValue?) throws -> Node {
        guard case .object(let object) = value, let node = nodes[ObjectIdentifier(object)] else {
            throw JSError.type("value is not a Node")
        }
        return node
    }

    private func makeTextNode(_ text: String) throws -> Node {
        guard nodes.count < 16_384 else { throw JSError.range("Document node limit reached") }
        let node = Node(tag: "#text", data: text)
        _ = wrap(node)
        return node
    }

    private func makeClassList(for node: Node) -> JSObject {
        func tokens() -> [String] {
            classTokens(node["class"] ?? "")
        }

        let list = JSObject()
        list.defineAccessor("length", getter: { .number(Double(tokens().count)) })
        context.installArrayLikeIterator(on: list)
        list.defineLiveProperties(
            keys: { tokens().indices.map(String.init) },
            value: { index in
                guard let position = Int(index), position >= 0, String(position) == index else { return nil }
                let values = tokens()
                return values.indices.contains(position) ? .string(values[position]) : nil
            }
        )
        list.defineHostFunction("item") { [weak self] arguments in
            guard let value = arguments.first else { throw JSError.type("Missing token index") }
            guard let self else { return .null }
            let position = Int(try self.context.int32(value))
            let values = tokens()
            return values.indices.contains(position) ? .string(values[position]) : .null
        }
        list.defineHostFunction("contains") { arguments in
            guard let token = arguments.first else { throw JSError.type("Missing token") }
            return .boolean(tokens().contains(token.description))
        }
        return list
    }
}

func classTokens(_ source: String) -> [String] {
    source.split(whereSeparator: isASCIIWhitespace).map(String.init)
}

private func isASCIIWhitespace(_ character: Character) -> Bool {
    character == " " || character == "\t" || character == "\n" || character == "\r" || character == "\u{0C}"
}
