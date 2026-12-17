import DOM
import JavaScript

extension ScriptBridge {
    func installClick(on prototype: JSHostInterface) {
        prototype.method("click", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let node = try wrappedElement(from: receiver)
            guard node.namespace == .html else { throw JSError.type("Expected an HTMLElement") }
            try node.click()
            return .undefined
        }
    }

    func installInputPrototype(_ prototype: JSHostInterface) {
        func input(_ bridge: ScriptBridge, _ receiver: JSValue) throws -> Node {
            let node = try bridge.wrappedElement(from: receiver)
            guard node.htmlInterface == .webHTMLInputElement else {
                throw JSError.type("Expected an HTMLInputElement")
            }
            return node
        }

        func property(
            _ name: String,
            reflectsAttribute: Bool = true,
            get: @escaping (Node) -> JSValue,
            set: @escaping (JSContext, Node, JSValue) throws -> Void
        ) {
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    return try get(input(self, receiver))
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let node = try input(self, receiver)
                    try set(context, node, value)
                    if reflectsAttribute { needsLayout = true }
                }
            )
        }

        prototype.getter("form") { [weak self] receiver in
            guard let self else { return .undefined }
            return try wrap(input(self, receiver).formOwner)
        }
        for (name, key) in [("checked", \Node.inputChecked), ("indeterminate", \Node.inputIndeterminate)] {
            property(
                name,
                reflectsAttribute: false,
                get: { .boolean($0[keyPath: key]) },
                set: { _, node, value in node[keyPath: key] = value.isTruthy }
            )
        }
        for (name, attribute) in [("defaultChecked", "checked"), ("disabled", "disabled")] {
            property(
                name,
                get: { .boolean($0[attribute] != nil) },
                set: { _, node, value in
                    if value.isTruthy {
                        node.setAttribute(attribute, value: "")
                    } else {
                        node.removeAttribute(attribute)
                    }
                }
            )
        }
        property(
            "name",
            get: { .string($0["name"] ?? "") },
            set: { context, node, value in node.setAttribute("name", value: try context.string(value)) }
        )
        property(
            "type",
            get: { .string($0.inputType) },
            set: { context, node, value in node.setAttribute("type", value: try context.string(value)) }
        )
    }
}
