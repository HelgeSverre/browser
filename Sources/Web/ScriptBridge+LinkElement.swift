import DOM
import Foundation
import JavaScript
import Networking

extension ScriptBridge {
    func installLinkPrototype(_ prototype: JSHostInterface) {
        let kind: WebInterface = .webHTMLLinkElement
        reflectURL("href", on: prototype, kind: kind)
        reflectBoolean("disabled", on: prototype, kind: kind)
        reflectCrossOrigin(on: prototype, kind: kind)
        reflectReferrerPolicy(on: prototype, kind: kind)
        for name in ["rel", "media", "type", "hreflang", "integrity"] {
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
            let nonce = node.policyNonce
            loader.enqueueResource(node, highPriority: true) { [policy] resources in
                guard let address, let url = URL(string: address) else { throw URLError(.badURL) }
                let request = StyleSheetRequest(
                    link,
                    nonce: nonce,
                    url: url,
                    document: resources.base,
                    policy: policy
                )
                return try await resources.styleSheet(request, policy: policy, blob: blob)
            }
        }
    }
}
