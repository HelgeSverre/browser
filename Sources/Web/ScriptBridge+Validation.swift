import DOM
import JavaScript

extension ScriptBridge {
    func installValidation(_ prototype: JSHostInterface, kind: WebInterface) {
        prototype.method("checkValidity", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            return .boolean(try wrappedElement(receiver, as: kind).checkValidity())
        }
        prototype.method("reportValidity", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let element = try wrappedElement(receiver, as: kind)
            return .boolean(try element.checkValidity { self.focus.focus($0, visible: true) })
        }
        guard kind != .webHTMLFormElement else { return }
        if kind != .webHTMLButtonElement {
            reflectBoolean("required", on: prototype, kind: kind)
        }
        prototype.getter("willValidate") { [weak self] receiver in
            guard let self else { return .undefined }
            return .boolean(try wrappedElement(receiver, as: kind).willValidate)
        }
        prototype.method("setCustomValidity", length: 1) { [weak self] receiver, args in
            guard let self else { return .undefined }
            let element = try wrappedElement(receiver, as: kind)
            guard let message = args.first else { throw JSError.type("Missing message") }
            element.customValidity = try context.string(message)
            return .undefined
        }
    }
}
