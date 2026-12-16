import DOM
import JavaScript

extension ScriptBridge {
    func installNodeFactory(on documentObject: JSObject) {
        defineMethod("createElement", on: documentObject) { [weak self] arguments in
            guard let self else { return .undefined }
            guard let value = arguments.first else { throw JSError.type("Missing element name") }
            guard let node = Node.htmlElement(named: value.description) else {
                throw JSHostException("InvalidCharacterError", "Invalid element name")
            }
            return try wrapNewNode(node)
        }
        defineMethod("createTextNode", on: documentObject) { [weak self] arguments in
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
        object.defineAccessor(
            "parentNode",
            getter: { [weak self, weak node] in
                self?.wrap(node?.parent) ?? .null
            }
        )
        defineMethod("appendChild", on: object) { [weak self, weak node] arguments in
            guard let self, let node else { return .undefined }
            let child = try wrappedNode(from: arguments.first)
            guard node.appendChild(child) else {
                throw JSHostException("HierarchyRequestError", "Cannot insert this node here")
            }
            needsLayout = true
            return wrap(child)
        }
        defineMethod("removeChild", on: object) { [weak self, weak node] arguments in
            guard let self, let node else { return .undefined }
            let child = try wrappedNode(from: arguments.first)
            guard node.remove(child) else { throw JSHostException("NotFoundError", "Node is not a child") }
            needsLayout = true
            return wrap(child)
        }
        guard node.tag != "#document" else { return }
        defineMethod("remove", on: object) { [weak self, weak node] _ in
            guard let self, let node else { return .undefined }
            if let parent = node.parent, parent.remove(node) { needsLayout = true }
            return .undefined
        }
        guard !node.tag.hasPrefix("#") else { return }
        defineMethod("getAttribute", on: object) { [weak node] arguments in
            guard let node else { return .null }
            guard let name = arguments.first else { throw JSError.type("Missing attribute name") }
            return node[name.description].map(JSValue.string) ?? .null
        }
        defineMethod("hasAttribute", on: object) { [weak node] arguments in
            guard let node else { return .boolean(false) }
            guard let name = arguments.first else { throw JSError.type("Missing attribute name") }
            return .boolean(node[name.description] != nil)
        }
        defineMethod("setAttribute", on: object) { [weak self, weak node] arguments in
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
        defineMethod("removeAttribute", on: object) { [weak self, weak node] arguments in
            guard let self, let node else { return .undefined }
            guard let name = arguments.first else { throw JSError.type("Missing attribute name") }
            if node.removeAttribute(name.description) { needsLayout = true }
            return .undefined
        }
    }

    private func wrappedNode(from value: JSValue?) throws -> Node {
        guard case .object(let object) = value, let node = nodes[ObjectIdentifier(object)] else {
            throw JSError.type("value is not a Node")
        }
        return node
    }
}
