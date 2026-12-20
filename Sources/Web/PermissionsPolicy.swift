import DOM
import Foundation
import JavaScript
import Networking

extension Node {
    /// The first declaration of a feature wins, so an explicit allow directive
    /// takes precedence over the legacy iframe boolean.
    var framePermissions: String? {
        guard self["allowfullscreen"] != nil else { return self["allow"] }
        return (self["allow"] ?? "") + ";fullscreen *"
    }
}

/// Permissions Policy §7.2. The wrapper and its associated node keep each
/// other alive, while queries read the current policy and frame attributes.
struct PermissionsPolicyInterface {
    private let prototype: JSObject
    private let owner = JSHostSlot("associatedNode")
    private let cached = JSHostSlot("permissionsPolicy")

    init(_ bridge: ScriptBridge) {
        prototype = bridge.context.installHostInterface("PermissionsPolicy") { [owner] interface in
            func method(
                _ name: String,
                length: Int = 0,
                _ body: @escaping (ScriptBridge, Node, [JSValue]) throws -> JSValue
            ) {
                interface.method(name, length: length) { [weak bridge] receiver, arguments in
                    guard let bridge, case .object(let object) = receiver, let node = owner[object] else {
                        throw JSError.type("Expected a PermissionsPolicy receiver")
                    }
                    guard arguments.count >= length else { throw JSError.type("Missing feature name") }
                    return try body(bridge, bridge.wrappedNode(from: node), arguments)
                }
            }

            method("allowsFeature", length: 1) { bridge, node, arguments in
                let feature = try bridge.context.string(arguments[0])
                let origin: HTTPOrigin?
                switch arguments.dropFirst().first {
                case nil, .undefined?: origin = nil
                case let value?:
                    let address = try bridge.context.string(value)
                    guard let parsed = URLRecord.parse(address), let url = URL(string: parsed.origin),
                        let target = HTTPOrigin(url), !target.hostname.contains("*")
                    else { return .boolean(false) }
                    origin = target
                }
                let policy = bridge.observablePolicy(for: node)
                return .boolean(policy?.allowsFeature(feature, for: origin) == true)
            }
            method("features") { bridge, _, _ in
                try bridge.context.makeArray(ClientHintPolicy.features.map(JSValue.string))
            }
            method("allowedFeatures") { bridge, node, _ in
                let policy = bridge.observablePolicy(for: node)
                let allowed = ClientHintPolicy.features.filter { policy?.allowsFeature($0) == true }
                return try bridge.context.makeArray(allowed.map(JSValue.string))
            }
            method("getAllowlistForFeature", length: 1) { bridge, node, arguments in
                let feature = try bridge.context.string(arguments[0])
                let list = bridge.observablePolicy(for: node)?.allowlist(for: feature) ?? []
                return try bridge.context.makeArray(list.map(JSValue.string))
            }
        }
    }

    func install(on interface: JSHostInterface, in bridge: ScriptBridge, frame: Bool) {
        for name in ["permissionsPolicy", "featurePolicy"] {
            interface.getter(name) { [weak bridge] receiver in
                guard let bridge, case .object(let object) = receiver else {
                    throw JSError.type("Invalid policy receiver")
                }
                if frame {
                    _ = try bridge.wrappedElement(receiver, as: .webHTMLIFrameElement)
                } else {
                    _ = try bridge.wrappedParent(receiver, as: .document)
                }
                if let value = cached[object] { return value }
                let value = bridge.context.makeHostObject(prototype: prototype)
                owner[value] = receiver
                cached[object] = .object(value)
                return .object(value)
            }
        }
    }
}

extension ScriptBridge {
    fileprivate func observablePolicy(for node: Node) -> ClientHintPolicy? {
        guard node.nodeDocument === document, let parent = policy.network?.clientHints.policy else {
            return nil
        }
        if node === document { return parent }
        let sandboxed = policy.opaqueOrigin || !FrameSandbox.parse(node["sandbox"]).preservesOrigin
        let declared: URL
        if case .external(let source) = InlineFrameSource(node),
            let record = URLRecord.parse(source, base: documentBaseURL)
        {
            let serialized = record.origin
            guard let origin = URL(string: serialized == "null" ? record.href : serialized) else {
                return nil
            }
            declared = origin
        } else {
            declared = location.documentURL
        }
        return parent.container(allow: node.framePermissions, src: declared, sandboxed: sandboxed)
            .declaredPolicy
    }
}
