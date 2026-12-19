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
            loader.cancelResource(id)
            styleSheetObjects[id] = nil
        } request: { node, link in
            if base == nil { base = documentBaseURL }
            let address = URLRecord.parse(link.href, base: base)?.href
            let blob =
                address.flatMap { $0.lowercased().hasPrefix("blob:") ? policy.blobURLs.resolve($0) : nil }
            loader.enqueueResource(node, highPriority: true) { [policy] resources in
                try await resources.styleSheet(address, link: link, policy: policy, blob: blob)
            }
        }
    }
}
