import DOM
import Networking

/// Capture the parser's elements and values before scripts can insert or
/// rewrite metadata. Apply each opt-in only when the parser reaches its node.
enum ClientHintMetadata {
    case accept(Set<ClientHint>)
    case delegate(String)

    static func capture(_ elements: [Node], isTopLevel: Bool, isSecureContext: Bool)
        -> [ObjectIdentifier: ClientHintMetadata]
    {
        guard isTopLevel, isSecureContext else { return [:] }
        var metadata: [ObjectIdentifier: ClientHintMetadata] = [:]
        var canDelegate = true
        for node in elements where node.namespace == .html {
            switch node.tag {
            case "script", "link", "style":
                // Client Hints Infrastructure §3.4 limits Delegate-CH only.
                canDelegate = false
            case "meta":
                guard node.parent?.tag == "head", node.parent?.namespace == .html,
                    let value = node["content"], !value.isEmpty
                else { continue }
                switch node["http-equiv"]?.asciiLowercased {
                case "accept-ch":
                    if let hints = ClientHintStore.parse([value]), !hints.isEmpty {
                        metadata[ObjectIdentifier(node)] = .accept(hints)
                    }
                case "delegate-ch" where canDelegate:
                    metadata[ObjectIdentifier(node)] = .delegate(value)
                default: continue
                }
            default: continue
            }
        }
        return metadata
    }

    func apply(to context: inout ClientHintContext) {
        switch self {
        case .accept(let hints):
            context.requested.formUnion(hints)
        case .delegate(let value):
            if let hints = context.policy?.applyDelegateCH(value) {
                context.requested.formUnion(hints)
            }
        }
    }
}
