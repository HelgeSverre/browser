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

    func installInputPrototype(_ prototype: JSHostInterface, kind: WebInterface) {
        func input(_ bridge: ScriptBridge, _ receiver: JSValue) throws -> Node {
            let node = try bridge.wrappedElement(from: receiver)
            guard node.htmlInterface == kind else {
                throw JSError.type("Expected a \(kind.rawValue)")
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
        property(
            "value",
            reflectsAttribute: false,
            get: { .string($0.controlValue) },
            set: { context, node, value in
                let text: String
                if case .null = value { text = "" } else { text = try context.string(value) }
                guard node.setControlValue(text) else {
                    throw JSHostException("InvalidStateError", "A file input can only be cleared by script")
                }
            }
        )
        property(
            "defaultValue",
            get: { .string($0.defaultControlValue) },
            set: { context, node, value in node.defaultControlValue = try context.string(value) }
        )
        func boolean(_ name: String, _ attribute: String) {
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
        func string(_ name: String) {
            property(
                name,
                get: { .string($0[name] ?? "") },
                set: { context, node, value in node.setAttribute(name, value: try context.string(value)) }
            )
        }
        boolean("disabled", "disabled")
        boolean("readOnly", "readonly")
        string("name")
        string("placeholder")
        guard kind == .webHTMLInputElement else {
            prototype.getter("type") { [weak self] receiver in
                guard let self else { return .undefined }
                _ = try input(self, receiver)
                return .string("textarea")
            }
            return
        }
        for (name, key) in [("checked", \Node.inputChecked), ("indeterminate", \Node.inputIndeterminate)] {
            property(
                name,
                reflectsAttribute: false,
                get: { .boolean($0[keyPath: key]) },
                set: { _, node, value in node[keyPath: key] = value.isTruthy }
            )
        }
        boolean("defaultChecked", "checked")
        boolean("multiple", "multiple")
        for name in ["min", "max", "step"] { string(name) }
        property(
            "type",
            get: { .string($0.inputType) },
            set: { context, node, value in node.setAttribute("type", value: try context.string(value)) }
        )
    }
}
