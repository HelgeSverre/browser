import DOM
import Foundation
import JavaScript
import Networking

enum ScriptKind: Sendable {
    case classic(sameOriginOnly: Bool)
    case module(ScriptCredentials)
}

extension Node {
    var scriptKind: ScriptKind? {
        let type = self["type"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if type == "module" {
            return .module(self["crossorigin"]?.lowercased() == "use-credentials" ? .include : .sameOrigin)
        }
        guard self["nomodule"] == nil, type.isEmpty || ScriptPolicy.javaScriptTypes.contains(type) else {
            return nil
        }
        return .classic(sameOriginOnly: self["crossorigin"] != nil || self["integrity"] != nil)
    }
}

/// Snapshot a prepared script before any later parser script modifies its element.
struct DocumentScript {
    enum Source {
        case inline(String)
        case external(String)
    }

    let kind: ScriptKind
    let source: Source
    let deferred: Bool
    let requiresIntegrityCheck: Bool

    init?(_ node: Node) {
        guard let kind = node.scriptKind else { return nil }
        self.kind = kind
        source = node["src"].map(Source.external) ?? .inline(node.textContent)
        switch kind {
        case .classic:
            deferred = node["src"] != nil && node["defer"] != nil && node["async"] == nil
            requiresIntegrityCheck = false
        case .module:
            deferred = node["async"] == nil
            requiresIntegrityCheck = node["integrity"]?.isEmpty == false
        }
    }
}

extension DocumentModuleLoader {
    func moduleMetadata(base: URL) -> JSObject {
        context.moduleMetadata(base: base)
    }
}

extension JSContext {
    func moduleMetadata(base: URL) -> JSObject {
        let metadata = JSObject(prototype: nil)
        metadata["url"] = .string(base.absoluteString)
        metadata.defineHostFunction("resolve") { [weak context = self] arguments in
            guard let context else { throw JSError.host("Module context is closed") }
            let value = try context.string(arguments.first ?? .undefined)
            return .string(try resolveModuleSpecifier(value, relativeTo: base).absoluteString)
        }
        return metadata
    }
}

/// Without an import map a bare specifier is not a URL relative to the referrer.
func resolveModuleSpecifier(_ specifier: String, relativeTo base: URL) throws -> URL {
    if let url = URL(string: specifier), url.scheme != nil { return url }
    guard specifier.hasPrefix("/") || specifier.hasPrefix("./") || specifier.hasPrefix("../"),
        let url = URL(string: specifier, relativeTo: base)?.absoluteURL
    else { throw JSError.type("Unresolved module specifier") }
    return url
}
