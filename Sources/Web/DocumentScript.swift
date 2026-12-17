import DOM
import Foundation
import JavaScript
import Networking

enum ScriptKind: Sendable {
    /// supports() matches keywords exactly. Markup also accepts classic MIME types.
    enum Language: String {
        case classic, module

        init?(typeAttribute: String?) {
            let type = typeAttribute?.trimmingCharacters(in: .whitespacesAndNewlines).asciiLowercased ?? ""
            if type == "module" {
                self = .module
            } else if type.isEmpty || ScriptPolicy.javaScriptTypes.contains(type) {
                self = .classic
            } else {
                return nil
            }
        }
    }

    enum ClassicMode: Sendable {
        case noCORS
        case cors(ScriptCredentials)
        case sameOriginOnly
    }

    case classic(ClassicMode)
    case module(ScriptCredentials)

    func corsCredentials(for url: URL) -> ScriptCredentials? {
        guard url.isWebAddress else { return nil }
        return switch self {
        case .classic(.cors(let credentials)), .module(let credentials): credentials
        case .classic(.noCORS), .classic(.sameOriginOnly): nil
        }
    }
}

extension Node {
    /// Child text content excludes text nested in descendant elements.
    var scriptText: String {
        children.lazy.filter { $0.tag == "#text" }.map(\.data).joined()
    }

    var scriptKind: ScriptKind? {
        guard let type = ScriptKind.Language(typeAttribute: self["type"]) else { return nil }
        // An empty or invalid setting is anonymous. Only a missing attribute
        // selects no-CORS for a classic script.
        let credentials: ScriptCredentials? = self["crossorigin"].map {
            $0.asciiLowercased == "use-credentials" ? .include : .sameOrigin
        }
        if type == .module { return .module(credentials ?? .sameOrigin) }
        guard self["nomodule"] == nil else { return nil }
        // Until digests can be verified, keep integrity-bearing scripts confined to the origin.
        if self["integrity"] != nil { return .classic(.sameOriginOnly) }
        if let credentials { return .classic(.cors(credentials)) }
        return .classic(.noCORS)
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
    let sourceStart: (line: Int, column: Int)?
    let deferred: Bool
    let requiresIntegrityCheck: Bool

    init?(_ node: Node) {
        guard let kind = node.scriptKind else { return nil }
        self.kind = kind
        sourceStart = node["src"] == nil ? node.sourceStart : nil
        source = node["src"].map(Source.external) ?? .inline(node.scriptText)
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
