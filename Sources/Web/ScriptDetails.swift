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

    func queueDetailsToggleEvent(on details: Node) {
        let id = ObjectIdentifier(details)
        guard pendingDetailsToggles.insert(id).inserted else { return }
        timers.queueTask(for: document) { [weak self, weak details] _ in
            guard let self else { return }
            self.pendingDetailsToggles.remove(id)
            guard let details else { return }
            do {
                _ = try details.dispatchEvent(DOMEvent(type: "toggle", bubbles: false, cancelable: false))
            } catch {
                self.reportException(error)
            }
        }
    }
}
