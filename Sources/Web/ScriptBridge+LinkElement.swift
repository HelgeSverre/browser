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
            let nonce = node.policyNonce
            loader.enqueueStyleSheet(node) { [policy] resources in
                guard let address, let url = URL(string: address) else { throw URLError(.badURL) }
                let request = StyleSheetRequest(
                    link,
                    nonce: nonce,
                    url: url,
                    document: resources.base,
                    policy: policy
                )
                var sheetLoader = StyleSheetLoader(
                    resources: resources,
                    policies: [policy],
                    opaqueOrigin: policy.opaqueOrigin
                )
                guard let loaded = try await sheetLoader.load([.link(request, policy: 0)]).first else {
                    throw URLError(.badServerResponse)
                }
                return .link(loaded)
            }
        }
        authorSheets.reconcileStyles { id in
            loader.cancelResource(id)
        } request: { node, source, css in
            if base == nil { base = documentBaseURL }
            let styleBase = base.flatMap { URL(string: $0.href) }
            loader.enqueueStyleSheet(node) { [policy] resources in
                var sheetLoader = StyleSheetLoader(
                    resources: resources,
                    policies: [policy],
                    opaqueOrigin: policy.opaqueOrigin
                )
                let owner: StyleSheetLoader.Owner = .style(
                    css: css,
                    base: styleBase ?? resources.base,
                    policy: 0
                )
                guard let loaded = try await sheetLoader.load([owner]).first else {
                    throw URLError(.badServerResponse)
                }
                return .style(source: source, loaded: loaded)
            }
        }
    }
}
