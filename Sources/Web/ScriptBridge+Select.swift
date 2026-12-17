import DOM
import JavaScript

private final class OptionsOwner {
    let select: Node
    init(_ select: Node) { self.select = select }
}

extension ScriptBridge {
    func installSelectionMembers(on prototype: JSHostInterface, kind: WebInterface) {
        func element(_ bridge: ScriptBridge, _ receiver: JSValue) throws -> Node {
            if kind == .webHTMLOptionsCollection, case .object(let list) = receiver,
                let owner = list.hostState as? OptionsOwner
            {
                return owner.select
            }
            let node = try bridge.wrappedElement(from: receiver)
            guard node.htmlInterface == kind else { throw JSError.type("Expected an \(kind.rawValue)") }
            return node
        }

        func property(
            _ name: String,
            get: @escaping (Node) -> JSValue,
            set: @escaping (JSContext, Node, JSValue) throws -> Void
        ) {
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    return try get(element(self, receiver))
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    try set(context, element(self, receiver), value)
                    needsLayout = true
                }
            )
        }

        func boolean(_ name: String, attribute: String) {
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

        if kind != .webHTMLOptionsCollection { boolean("disabled", attribute: "disabled") }
        if kind == .webHTMLOptGroupElement { return }
        if kind == .webHTMLOptionElement {
            installOptionFactory(prototype.prototype)
            boolean("defaultSelected", attribute: "selected")
            property(
                "selected",
                get: { .boolean($0.optionSelected) },
                set: { _, node, value in
                    node.optionSelected = value.isTruthy
                }
            )
            for name in ["value", "label"] {
                property(
                    name,
                    get: { .string($0[name] ?? $0.optionText) },
                    set: { context, node, value in
                        node.setAttribute(name, value: try context.string(value))
                    }
                )
            }
            property(
                "text",
                get: { .string($0.optionText) },
                set: { context, node, value in
                    node.textContent = try context.string(value)
                }
            )
            prototype.getter("index") { [weak self] receiver in
                guard let self else { return .undefined }
                return .number(Double(try element(self, receiver).optionIndex))
            }
            return
        }

        property(
            "selectedIndex",
            get: { .number(Double($0.selectedIndex)) },
            set: { context, node, value in
                node.selectedIndex = Int(try context.int32(value))
            }
        )
        guard kind == .webHTMLSelectElement else { return }
        context.installArrayLikeIterator(on: prototype.prototype)
        boolean("multiple", attribute: "multiple")
        property(
            "value",
            get: { .string($0.selectValue) },
            set: { context, node, value in
                node.selectValue = try context.string(value)
            }
        )
        property(
            "size",
            get: { .number(Double($0.selectSize)) },
            set: { context, node, value in
                node.setAttribute("size", value: String(max(0, try context.int32(value))))
            }
        )
        prototype.getter("length") { [weak self] receiver in
            guard let self else { return .undefined }
            return .number(Double(try element(self, receiver).options.count))
        }
        prototype.method("item", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let select = try element(self, receiver)
            return try collectionItem(arguments) { select.options }
        }
        prototype.method("namedItem", length: 1) { [weak self] receiver, arguments in
            guard let self, let value = arguments.first else { throw JSError.type("Missing name") }
            let select = try element(self, receiver)
            return wrap(Self.namedItem(try context.string(value), nodes: select.options))
        }
        for name in ["options", "selectedOptions"] {
            let cache = JSHostSlot(name)
            prototype.getter(name) { [weak self] receiver in
                guard let self, case .object(let object) = receiver else {
                    throw JSError.type("Expected a select")
                }
                let select = try element(self, receiver)
                if let list = cache[object] { return list }
                let list: JSValue
                if name == "options" {
                    list = makeCollection(prototype: collectionInterfaces.optionsCollection) {
                        select.options
                    }
                    if case .object(let collection) = list { collection.hostState = OptionsOwner(select) }
                } else {
                    list = makeCollection { select.options.filter(\.optionSelected) }
                }
                cache[object] = list
                return list
            }
        }
    }

    private func installOptionFactory(_ prototype: JSObject) {
        context.installHostFactory("Option", prototype: prototype) { [weak self] arguments in
            guard let self else { return .undefined }
            let text: String
            switch arguments.first {
            case .none, .undefined?: text = ""
            case let input?: text = try context.string(input)
            }
            let node = Node(
                optionText: text,
                value: arguments.count > 1 ? try context.string(arguments[1]) : nil,
                defaultSelected: arguments.count > 2 && arguments[2].isTruthy,
                selected: arguments.count > 3 && arguments[3].isTruthy
            )
            return try wrapNewNode(node)
        }
    }
}
