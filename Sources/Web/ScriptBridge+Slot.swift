import DOM
import JavaScript

extension ScriptBridge {
    func installAssignedSlot(on prototype: JSHostInterface, text: Bool = false) {
        prototype.getter("assignedSlot") { [weak self] receiver in
            guard let self else { return .undefined }
            let node = try wrappedNode(from: receiver)
            guard text ? node.tag == "#text" : node.isElement else {
                throw JSError.type("Expected a slottable node")
            }
            guard let slot = node.assignedSlot, slot.root(composed: false).shadowOptions?.mode == .open
            else { return .null }
            return wrap(slot)
        }
        if !text { installSlotAttribute("slot", on: prototype) }
    }

    private func slotElement(_ receiver: JSValue) throws -> Node {
        try wrappedElement(receiver, as: .webHTMLSlotElement)
    }

    private func installSlotAttribute(_ name: String, on prototype: JSHostInterface) {
        prototype.accessor(
            name,
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let node = try name == "name" ? slotElement(receiver) : wrappedElement(from: receiver)
                return .domString(node.attributeList[dom: QualifiedName(name)] ?? "")
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try name == "name" ? slotElement(receiver) : wrappedElement(from: receiver)
                changeAttribute(QualifiedName(name), on: node, to: try context.domString(value))
            }
        )
    }

    func installSlotPrototype(_ prototype: JSHostInterface) {
        installSlotAttribute("name", on: prototype)
        for method in ["assignedNodes", "assignedElements"] {
            prototype.method(method, length: 0) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let slot = try slotElement(receiver)
                let flatten: Bool
                switch arguments.first ?? .undefined {
                case .null, .undefined: flatten = false
                case .object(let options):
                    flatten = try context.property("flatten", of: .object(options)).isTruthy
                default: throw JSError.type("Expected AssignedNodesOptions")
                }
                let assigned = slot.assignedNodes(flatten: flatten)
                let nodes = method == "assignedElements" ? assigned.filter(\.isElement) : assigned
                return try context.makeArray(nodes.map { wrap($0) })
            }
        }
    }
}
