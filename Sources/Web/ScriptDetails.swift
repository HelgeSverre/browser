import DOM
import JavaScript

extension ScriptBridge {
    func installDetailsPrototype(_ prototype: JSHostInterface) {
        prototype.accessor(
            "open",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .boolean(try wrappedElement(receiver, as: .webHTMLDetailsElement)["open"] != nil)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let details = try wrappedElement(receiver, as: .webHTMLDetailsElement)
                changeAttribute(QualifiedName("open"), on: details, to: value.isTruthy ? "" : nil)
            }
        )
        prototype.accessor(
            "name",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let details = try wrappedElement(receiver, as: .webHTMLDetailsElement)
                return .domString(details.attributeList[dom: QualifiedName("name")] ?? "")
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let details = try wrappedElement(receiver, as: .webHTMLDetailsElement)
                changeAttribute(QualifiedName("name"), on: details, to: try context.domString(value))
            }
        )
    }
}
