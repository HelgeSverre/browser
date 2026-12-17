import DOM
import JavaScript

extension ScriptBridge {
    func installFormPrototype(_ prototype: JSHostInterface) {
        prototype.method("reset", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let form = try wrappedElement(from: receiver)
            guard form.htmlInterface == .webHTMLFormElement else {
                throw JSError.type("Expected an HTMLFormElement")
            }
            try form.resetForm()
            return .undefined
        }
    }

    func installButtonPrototype(_ prototype: JSHostInterface) {
        func button(_ bridge: ScriptBridge, _ receiver: JSValue) throws -> Node {
            let node = try bridge.wrappedElement(from: receiver)
            guard node.htmlInterface == .webHTMLButtonElement else {
                throw JSError.type("Expected an HTMLButtonElement")
            }
            return node
        }
        prototype.getter("form") { [weak self] receiver in
            guard let self else { return .undefined }
            return try wrap(button(self, receiver).formOwner)
        }
        prototype.accessor(
            "type",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let type = try button(self, receiver)["type"]?.asciiLowercased
                switch type {
                case "reset": return .string("reset")
                case "button": return .string("button")
                default: return .string("submit")
                }
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                try button(self, receiver).setAttribute("type", value: context.string(value))
                needsLayout = true
            }
        )
        prototype.accessor(
            "disabled",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .boolean(try button(self, receiver)["disabled"] != nil)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try button(self, receiver)
                if value.isTruthy {
                    node.setAttribute("disabled", value: "")
                } else {
                    node.removeAttribute("disabled")
                }
                needsLayout = true
            }
        )
    }
}
