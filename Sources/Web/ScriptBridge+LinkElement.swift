import DOM
import JavaScript
import Networking

extension ScriptBridge {
    func installLinkPrototype(_ prototype: JSHostInterface) {
        for name in [
            "href", "rel", "media", "type", "as", "hreflang", "integrity", "crossOrigin", "referrerPolicy",
            "disabled",
        ] {
            let attribute = name.asciiLowercased
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    let node = try linkElement(receiver)
                    let raw = node[attribute]
                    switch name {
                    case "href": return reflectedURL(raw, of: node)
                    case "disabled": return .boolean(raw != nil)
                    case "crossOrigin":
                        guard let raw else { return .null }
                        return .string(
                            raw.asciiLowercased == "use-credentials" ? "use-credentials" : "anonymous"
                        )
                    case "referrerPolicy":
                        return .string(ReferrerPolicy(rawValue: raw?.asciiLowercased ?? "")?.rawValue ?? "")
                    default: return .string(raw ?? "")
                    }
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let node = try linkElement(receiver)
                    switch (name, value) {
                    case ("disabled", _) where value.isTruthy:
                        node.setAttribute(attribute, value: "")
                    case ("disabled", _), ("crossOrigin", .null), ("crossOrigin", .undefined):
                        node.removeAttribute(attribute)
                    default:
                        node.setAttribute(attribute, value: try context.string(value))
                    }
                    attributeDidChange(attribute, on: node)
                }
            )
        }
    }

    private func linkElement(_ receiver: JSValue) throws -> Node {
        let node = try wrappedElement(from: receiver)
        guard node.htmlInterface == .webHTMLLinkElement else {
            throw JSError.type("Expected an HTMLLinkElement")
        }
        return node
    }
}

extension ScriptBridge {
    func reconcileStyleLinks() {
        var base: URLRecord?
        authorSheets.reconcileLinks { id in
            scriptLoader.cancelStyleSheet(id)
            styleSheetObjects[id] = nil
        } request: { node, link in
            if base == nil { base = documentBaseURL }
            let address = URLRecord.parse(link.href, base: base)?.href
            scriptLoader.enqueueStyleSheet(node) { [policy] resources in
                try await resources.styleSheet(address, link: link, policy: policy)
            }
        }
    }
}
