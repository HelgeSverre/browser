import DOM
import Foundation
import JavaScript
import Networking

enum ScriptKind: Sendable {
    /// supports() matches keywords exactly. Markup also accepts classic MIME types.
    enum Language: String {
        case classic, module
        case importMap = "importmap"

        init?(typeAttribute: String?) {
            let type = typeAttribute?.asciiLowercased ?? ""
            let space = CharacterSet(charactersIn: " \t\n\u{c}\r")
            if type == "module" {
                self = .module
            } else if type == "importmap" {
                self = .importMap
            } else if type.isEmpty
                || ScriptPolicy.javaScriptTypes.contains(type.trimmingCharacters(in: space))
            {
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
    case importMap

    func corsCredentials(for url: URL) -> ScriptCredentials? {
        guard url.isWebAddress else { return nil }
        return switch self {
        case .classic(.cors(let credentials)), .module(let credentials): credentials
        case .classic(.noCORS), .classic(.sameOriginOnly), .importMap: nil
        }
    }
}

extension Node {
    private var scriptLanguage: ScriptKind.Language? {
        let language = self["language"] ?? ""
        return ScriptKind.Language(
            typeAttribute: self["type"] ?? (language.isEmpty ? "" : "text/" + language)
        )
    }

    /// Preparation consumes even a disabled or nomodule script. Empty elements
    /// and data blocks can still become scripts after a subsequent mutation.
    func prepareScript(in document: Node, parser: Bool) -> DocumentScript? {
        guard htmlInterface == .webHTMLScriptElement,
            parser
                ? (scriptState == .parserInserted || scriptState == .parserStarted)
                : scriptState == .unprepared
        else { return nil }
        // HTML preparation releases parser ownership before the empty-source
        // and type checks. A later mutation can retry those scripts as async.
        scriptState = .unprepared
        if parser && self["async"] == nil { forceAsync = true }
        guard self["src"] != nil || !childTextContent.isEmpty, scriptLanguage != nil else { return nil }
        let root = root(composed: true)
        guard root.tag == "#document" else { return nil }
        // Parser scripts stay parser-owned across moves. A fresh Page.prepare
        // can replay them in a new realm without replaying dynamic scripts.
        if parser { forceAsync = false }
        scriptState = parser ? .parserStarted : .started
        guard root === document, nodeDocument === document else { return nil }
        return DocumentScript(self, parserInserted: parser)
    }

    var scriptKind: ScriptKind? {
        guard let type = scriptLanguage else { return nil }
        if type == .importMap { return .importMap }
        // An empty or invalid setting is anonymous. Only a missing attribute
        // selects no-CORS for a classic script.
        let credentials: ScriptCredentials? = self["crossorigin"].map {
            $0.asciiLowercased == "use-credentials" ? .include : .sameOrigin
        }
        if type == .module { return .module(credentials ?? .sameOrigin) }
        guard self["nomodule"] == nil else { return nil }
        if let target = self["for"], let event = self["event"] {
            let space = CharacterSet(charactersIn: " \t\n\u{c}\r")
            guard target.trimmingCharacters(in: space).asciiLowercased == "window",
                ["onload", "onload()"].contains(event.trimmingCharacters(in: space).asciiLowercased)
            else { return nil }
        }
        if let credentials { return .classic(.cors(credentials)) }
        // An opaque response cannot satisfy a nonempty integrity declaration.
        if self["integrity"]?.isEmpty == false { return .classic(.sameOriginOnly) }
        return .classic(.noCORS)
    }
}

/// The HTML §8.1.4.2 script fetch options that Content Security Policy inspects.
struct ScriptFetchOptions: Sendable, Hashable {
    /// Workers, `importScripts()` and imports without an active script use these options.
    static let `default` = Self(nonce: nil, parserInserted: false)

    let nonce: String?
    var integrity = ""
    let parserInserted: Bool

    /// An imported module keeps the nonce and parser metadata, but not the integrity, of its importer.
    func descendant(integrity: String = "") -> Self {
        Self(nonce: nonce, integrity: integrity, parserInserted: parserInserted)
    }
}

/// Snapshot a prepared script before any later parser script modifies its element.
struct DocumentScript {
    enum Source {
        case inline(String)
        case external(String)
    }

    let kind: ScriptKind
    private(set) var source: Source
    let sourceStart: (line: Int, column: Int)?
    let deferred: Bool
    let isAsync: Bool
    let options: ScriptFetchOptions
    let referrerPolicy: ReferrerPolicy?
    var moduleEntry: Result<String, Error>?
    var isExternal: Bool { if case .external = source { true } else { false } }

    init(
        url: URL,
        kind: ScriptKind,
        options: ScriptFetchOptions,
        referrerPolicy: ReferrerPolicy?
    ) {
        self.kind = kind
        source = .external(url.absoluteString)
        sourceStart = nil
        deferred = false
        isAsync = false
        self.options = options
        self.referrerPolicy = referrerPolicy
        moduleEntry = nil
    }

    init?(_ node: Node, parserInserted: Bool) {
        guard let kind = node.scriptKind else { return nil }
        self.kind = kind
        options = ScriptFetchOptions(
            nonce: node.policyNonce,
            integrity: node["integrity"] ?? "",
            parserInserted: parserInserted
        )
        referrerPolicy = ReferrerPolicy(rawValue: node["referrerpolicy"]?.asciiLowercased ?? "")
        sourceStart = node["src"] == nil ? node.sourceStart : nil
        source = node["src"].map(Source.external) ?? .inline(node.childTextContent)
        switch kind {
        case .classic:
            isAsync = node["src"] != nil && node["async"] != nil
            deferred = node["src"] != nil && node["defer"] != nil && !isAsync
        case .module:
            isAsync = node["async"] != nil
            deferred = !isAsync
        case .importMap:
            isAsync = false
            deferred = false
        }
    }

    /// Fix the address before a later script changes the base URL. An external
    /// import map, an empty source and an invalid URL fail without a fetch.
    mutating func resolveAddress(against base: URL) -> Bool {
        guard case .external(let path) = source else { return true }
        if case .importMap = kind { return false }
        guard !path.isEmpty, let url = Resources.resolve(path, relativeTo: base) else { return false }
        source = .external(url.absoluteString)
        return true
    }
}

extension Node {
    /// CSP §6.7.3.1. A dangling start tag or discarded duplicate can
    /// absorb a nonce intended for a different element.
    var policyNonce: String? {
        let nonce = cryptographicNonce.text
        guard !nonce.isEmpty, !attributeList.hadDuplicateAttribute else { return nil }
        func containsMarkup(_ value: String) -> Bool {
            guard value.utf8.contains(60) else { return false }
            let lower = value.asciiLowercased
            return lower.contains("<link") || lower.contains("<script") || lower.contains("<style")
        }
        for entry in attributeList.entries {
            if containsMarkup(entry.name.qualified) || containsMarkup(entry.value) { return nil }
        }
        return nonce
    }
}

extension JSContext {
    func moduleMetadata(base: URL, resolver: ModuleResolver) -> JSObject {
        let metadata = JSObject(prototype: nil)
        metadata["url"] = .string(base.absoluteString)
        metadata.defineHostFunction("resolve", length: 1) { [weak context = self] arguments in
            guard let context else { throw JSError.host("Module context is closed") }
            let value = try context.string(arguments.first ?? .undefined)
            return .string(try resolver.resolve(value, relativeTo: base).absoluteString)
        }
        return metadata
    }
}
