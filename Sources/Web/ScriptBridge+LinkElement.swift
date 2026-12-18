import DOM
import JavaScript
import Networking

extension ScriptBridge {
    func installLinkPrototype(_ prototype: JSHostInterface) {
        let kind: WebInterface = .webHTMLLinkElement
        reflectURL("href", on: prototype, kind: kind)
        reflectBoolean("disabled", on: prototype, kind: kind)
        reflectCrossOrigin(on: prototype, kind: kind)
        reflectReferrerPolicy(on: prototype, kind: kind)
        for name in ["rel", "media", "type", "as", "hreflang", "integrity"] {
            reflectString(name, on: prototype, kind: kind)
        }
    }
}

extension ScriptBridge {
    func reconcileStyleLinks() {
        var base: URLRecord?
        authorSheets.reconcileLinks { id in
            scriptLoader.cancelResource(id)
            styleSheetObjects[id] = nil
        } request: { node, link in
            if base == nil { base = documentBaseURL }
            let address = URLRecord.parse(link.href, base: base)?.href
            scriptLoader.enqueueResource(node) { [policy] resources in
                try await resources.styleSheet(address, link: link, policy: policy)
            }
        }
    }
}
