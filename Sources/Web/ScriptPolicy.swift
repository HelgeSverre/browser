import ContentBlocking
import CryptoKit
import DOM
import Foundation
import JavaScript
import Networking

extension Response {
    /// MIME Sniffing §4.6. The argument is the MIME type essence without parameters.
    static func isJSONMIMEType(_ essence: String) -> Bool {
        essence == "application/json" || essence == "text/json" || essence.hasSuffix("+json")
    }
}

extension JSModuleType {
    func accepts(_ response: Response) -> Bool {
        guard let essence = response.mimeType else { return false }
        switch self {
        case .javaScript:
            return ScriptPolicy.javaScriptTypes.contains(essence)
        case .json:
            return Response.isJSONMIMEType(essence)
        }
    }
}

/// The network task carries only the requested address and the policies that
/// rejected it. Delivery belongs to the document that issued the request.
struct CSPResourceRejection: Error {
    let url: URL
    let directive: String
    let policies: [String]
}

/// CSP checks for scripts, inline handlers, fonts, images, media and script-initiated connections.
///
/// All policies must allow each request. Each policy can independently
/// authorize a script by its nonce, hash, an applicable URL source or, under
/// 'strict-dynamic', by its insertion from another script.
struct ScriptPolicy: Sendable {
    var network: DocumentNetwork?
    var blobURLs = BlobURLStore.Environment()
    private(set) var isSecureContext: Bool
    private(set) var ancestorURLs: [URL]
    var opaqueOrigin = false
    /// The media loader needs this as the trusted base for local sources and
    /// as the subresource context for cookies, mixed-content checks and
    /// redirects. It remains package-scoped to the web engine.
    private(set) var documentURL: URL
    private var sourceLists: [CSPSourceList] = []
    private var attributeLists: [CSPSourceList] = []
    private(set) var scriptPolicies:
        [(policy: String, elements: CSPSourceList?, attributes: CSPSourceList?)] =
            []
    private var evalPolicies: [(policy: String, tokens: [String])] = []
    private var mediaLists: [CSPSourceList] = []
    private typealias ResourceList = (policy: String, list: CSPSourceList)
    private var connectionPolicies: [ResourceList] = []
    private var styleLists: [ResourceList] = []
    private var fontLists: [ResourceList] = []
    private var imageLists: [ResourceList] = []
    private var workerLists: [(list: CSPSourceList, isScriptDirective: Bool)] = []
    private(set) var objectSources: [CSPSourceList] = []
    private(set) var frameSources: [CSPSourceList] = []
    private(set) var formActions: [CSPSourceList] = []
    private var trustedTypesDirectives: [TrustedTypesDirective] = []
    private(set) var requireTrustedTypesPolicies: [String] = []
    var referrerPolicy: ReferrerPolicy = .strictOriginWhenCrossOrigin
    private let embedderPolicy: String?

    init(
        documentURL: URL,
        headerValues: [String],
        embedderPolicy: String? = nil,
        ancestorURLs: [URL] = []
    ) {
        isSecureContext = Self.isTrustworthy(documentURL) && ancestorURLs.allSatisfy(Self.isTrustworthy)
        self.ancestorURLs = ancestorURLs
        self.documentURL = documentURL
        self.embedderPolicy = embedderPolicy?.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespaces)
        for policy in headerValues.flatMap(splitCSPPolicies) { enforce(meta: policy) }
    }

    /// Local documents inherit CSP and get a fresh URL store. Unlike srcdoc, a
    /// data URL has its own address and cannot inherit the parent's secure context.
    func inheritedByFrame(ancestors: [URL], at url: URL? = nil) -> Self {
        var copy = self
        if let url {
            copy.documentURL = url
            copy.isSecureContext = Self.isTrustworthy(url) && ancestors.allSatisfy(Self.isTrustworthy)
        }
        copy.ancestorURLs = ancestors
        copy.blobURLs = BlobURLStore.Environment()
        return copy
    }

    /// Secure Contexts §3.1. Trust numeric loopback addresses, never a DNS
    /// suffix. Our transport does not pin localhost names to loopback.
    private static func isTrustworthy(_ url: URL) -> Bool {
        if url.isFileURL {
            return (url.host(percentEncoded: true) ?? "").isEmpty && url.user == nil && url.password == nil
                && url.port == nil && url.path.hasPrefix("/")
        }
        guard HTTPOrigin(url) != nil else { return false }
        return url.hasScheme(.https) || url.isLoopbackAddress
    }

    mutating func enforce(meta value: String) {
        let directives = cspDirectives(in: value)
        // form-action is a navigation directive and has no default-src fallback.
        if let actions = directives["form-action"] {
            formActions.append(CSPSourceList(tokens: actions))
        }
        if let objects = directives["object-src"] ?? directives["default-src"] {
            objectSources.append(CSPSourceList(tokens: objects))
        }
        if let frames = directives["frame-src"] ?? directives["child-src"] ?? directives["default-src"] {
            frameSources.append(CSPSourceList(tokens: frames))
        }
        if let workers = directives["worker-src"] ?? directives["child-src"]
            ?? directives["script-src"] ?? directives["default-src"]
        {
            let isScriptDirective =
                directives["worker-src"] == nil && directives["child-src"] == nil
                && directives["script-src"] != nil
            workerLists.append((CSPSourceList(tokens: workers), isScriptDirective))
        }
        // CSP §4.4.1 checks script-src, even when script-src-elem is present.
        if let tokens = directives["script-src"] ?? directives["default-src"] {
            evalPolicies.append((value, tokens.map(\.asciiLowercased)))
        }
        recordScriptPolicy(value, directives)
        if let scripts = directives["script-src-elem"] ?? directives["script-src"]
            ?? directives["default-src"]
        {
            sourceLists.append(CSPSourceList(tokens: scripts))
        }
        if let attributes = directives["script-src-attr"] ?? directives["script-src"]
            ?? directives["default-src"]
        {
            attributeLists.append(CSPSourceList(tokens: attributes))
        }
        if let media = directives["media-src"] ?? directives["default-src"] {
            mediaLists.append(CSPSourceList(tokens: media))
        }
        if let connections = directives["connect-src"] ?? directives["default-src"] {
            connectionPolicies.append((value, CSPSourceList(tokens: connections)))
        }
        if let styles = directives["style-src-elem"] ?? directives["style-src"] ?? directives["default-src"] {
            styleLists.append((value, CSPSourceList(tokens: styles)))
        }
        if let fonts = directives["font-src"] ?? directives["default-src"] {
            fontLists.append((value, CSPSourceList(tokens: fonts)))
        }
        if let images = directives["img-src"] ?? directives["default-src"] {
            imageLists.append((value, CSPSourceList(tokens: images)))
        }
        if let trustedTypes = directives["trusted-types"] {
            trustedTypesDirectives.append(TrustedTypesDirective(tokens: trustedTypes, originalPolicy: value))
        }
        if let required = directives["require-trusted-types-for"],
            required.contains(where: { $0.caseInsensitiveCompare("'script'") == .orderedSame })
        {
            requireTrustedTypesPolicies.append(value)
        }
    }

    private mutating func recordScriptPolicy(_ value: String, _ directives: [String: [String]]) {
        let fallback = directives["script-src"] ?? directives["default-src"]
        let elements = directives["script-src-elem"] ?? fallback
        let attributes = directives["script-src-attr"] ?? fallback
        guard elements != nil || attributes != nil else { return }
        scriptPolicies.append(
            (value, elements.map(CSPSourceList.init(tokens:)), attributes.map(CSPSourceList.init(tokens:)))
        )
    }

    /// CSP uses script-src (or default-src) for compilation, even with script-src-elem.
    var allowsWebAssemblyCompilation: Bool {
        evalPolicies.allSatisfy { _, tokens in
            tokens.contains("'wasm-unsafe-eval'") || tokens.contains("'unsafe-eval'")
        }
    }

    func allowsEval(report: (_ policy: String, _ includeSample: Bool) -> Void) -> Bool {
        var allowed = true
        for (policy, tokens) in evalPolicies {
            if tokens.contains("'unsafe-eval'") { continue }
            if requiresTrustedTypesForScript && tokens.contains("'trusted-types-eval'") { continue }
            report(policy, tokens.contains("'report-sample'"))
            allowed = false
        }
        return allowed
    }

    var requiresTrustedTypesForScript: Bool {
        !requireTrustedTypesPolicies.isEmpty
    }

    var requiredTrustedTypesPolicy: String? {
        requireTrustedTypesPolicies.first
    }

    func checkTrustedTypesPolicyCreation(
        name: String,
        createdNames: Set<String>
    ) -> (effectiveDirective: String, originalPolicy: String)? {
        for directive in trustedTypesDirectives {
            if !directive.allows(name) {
                return ("trusted-types", directive.originalPolicy)
            }
            if createdNames.contains(name), !directive.allowsDuplicates {
                return ("trusted-types", directive.originalPolicy)
            }
        }
        return nil
    }

    func fontRequestPolicy(cors: Bool) -> ResourceRequestPolicy { resourcePolicy(fontLists, cors: cors) }

    var iconRequestPolicy: ResourceRequestPolicy { resourcePolicy(imageLists, cors: false) }

    /// The stylesheet transport sends an opaque origin and omits credentials itself.
    func styleSheetPolicy(cors: Bool, nonce: String?) -> ResourceRequestPolicy {
        resourcePolicy(styleLists, cors: cors, nonce: nonce, isolatesClient: true)
    }

    /// HTML §7.1.4. Cross-origin requests without CORS carry no credentials.
    var isCredentialless: Bool { embedderPolicy == "credentialless" }

    private func resourcePolicy(
        _ lists: [ResourceList],
        cors: Bool,
        nonce: String? = nil,
        isolatesClient: Bool = false
    ) -> ResourceRequestPolicy {
        ResourceRequestPolicy(
            checkRequest: { url in
                let sameOrigin = matchesCSPOrigin(url, documentURL)
                guard isolatesClient || !opaqueOrigin || !cors,
                    sameOrigin || (url.user == nil && url.password == nil),
                    url.hasScheme(.data) || (url.isFileURL && documentURL.isFileURL)
                        || (url.isWebAddress
                            && (cors || isolatesClient || sameOrigin || !isCredentialless))
                else { return false }
                return lists.allSatisfy {
                    $0.list.allowsResource(url, documentURL: documentURL, nonce: nonce)
                }
            },
            checkResponse: {
                $0.url.hasScheme(.data) || cors || matchesCSPOrigin($0.url, documentURL)
                    || allowsEmbedding($0)
            },
            filter: network?.filter
        )
    }

    var audioPolicy: ResourceRequestPolicy {
        mediaPolicy(isVideo: false)
    }

    var videoPolicy: ResourceRequestPolicy {
        mediaPolicy(isVideo: true)
    }

    var textTrackPolicy: ResourceRequestPolicy {
        ResourceRequestPolicy(
            checkRequest: { url in
                guard url.user == nil, url.password == nil,
                    url.hasScheme(.data) || matchesCSPOrigin(url, documentURL)
                        || (url.isWebAddress && documentURL.isWebAddress
                            && embedderPolicy != "credentialless")
                else { return false }
                return mediaLists.allSatisfy { $0.allowsExternal(url, documentURL: documentURL) }
            },
            checkResponse: { response in
                guard response.url.isWebAddress else { return true }
                guard matchesCSPOrigin(response.url, documentURL) || allowsEmbedding(response) else {
                    return false
                }
                guard (200..<300).contains(response.status) else { return true }
                guard let type = response.mimeType else { return false }
                return type == "text/vtt" || type == "text/plain"
            },
            documentURL: documentURL,
            filter: network?.filter
        )
    }

    func allowsMediaSource(_ url: URL) -> Bool {
        url.scheme == "blob"
            && mediaLists.allSatisfy {
                $0.allowsExternal(url, documentURL: documentURL, resolvedBlob: true)
            }
    }

    private func mediaPolicy(isVideo: Bool) -> ResourceRequestPolicy {
        ResourceRequestPolicy(
            checkRequest: { url in
                guard url.user == nil, url.password == nil,
                    url.hasScheme(.data) || matchesCSPOrigin(url, documentURL)
                        || (url.isWebAddress && documentURL.isWebAddress
                            && embedderPolicy != "credentialless")
                else { return false }
                return mediaLists.allSatisfy { $0.allowsExternal(url, documentURL: documentURL) }
            },
            checkResponse: { response in
                guard response.url.isWebAddress else { return true }
                guard matchesCSPOrigin(response.url, documentURL) || allowsEmbedding(response) else {
                    return false
                }
                guard (200..<300).contains(response.status) else { return true }
                guard let type = response.mimeType else { return false }
                return isVideo ? type.hasPrefix("video/") : type.hasPrefix("audio/")
            },
            documentURL: documentURL,
            filter: network?.filter
        )
    }

    func allowsResolvedBlobScript(
        _ response: Response,
        options: ScriptFetchOptions,
        moduleType: JSModuleType = .javaScript
    ) -> Bool {
        sourceLists.allSatisfy {
            $0.allowsScript(response.url, documentURL: documentURL, options: options, resolvedBlob: true)
        } && moduleType.accepts(response)
    }

    func allowsResolvedBlobWorker(_ response: Response, options: WorkerOptions) -> Bool {
        guard allowsWorker(response.url, resolvedBlob: true) else { return false }
        // HTML's classic worker MIME check is specific to HTTP(S). Fetch
        // still blocks media and CSV. Modules always require JavaScript.
        if !options.module { return Self.allowsScriptType(response, opaque: false) }
        return Self.javaScriptTypes.contains(response.mimeType ?? "")
    }

    /// CSP §6.1.10.1 applies the script checks when script-src governs a worker. The worker-src,
    /// child-src and default-src checks compare the URL alone and give 'strict-dynamic' no effect.
    private func allowsWorker(_ url: URL, resolvedBlob: Bool = false) -> Bool {
        workerLists.allSatisfy { list, isScriptDirective in
            isScriptDirective
                ? list.allowsScript(
                    url,
                    documentURL: documentURL,
                    options: .default,
                    resolvedBlob: resolvedBlob
                )
                : list.allowsExternal(url, documentURL: documentURL, resolvedBlob: resolvedBlob)
        }
    }

    var workerEntryPolicy: ResourceRequestPolicy {
        ResourceRequestPolicy(
            checkRequest: { url in
                !opaqueOrigin && url.isWebAddress && matchesCSPOrigin(url, documentURL)
                    && allowsWorker(url)
            },
            checkResponse: { response in
                guard (200..<300).contains(response.status) else { return true }
                if embedderPolicy == "require-corp" || embedderPolicy == "credentialless" {
                    let workerPolicy = response.headerValues(for: "Cross-Origin-Embedder-Policy").first?
                        .split(separator: ";").first?.trimmingCharacters(in: .whitespaces)
                    guard workerPolicy == "require-corp" || workerPolicy == "credentialless" else {
                        return false
                    }
                }
                return Self.javaScriptTypes.contains(response.mimeType ?? "")
            },
            filter: network?.filter
        )
    }

    /// - Parameter type: How filter lists see the request. A beacon looks like any other fetch.
    func connectionPolicy(
        sameOriginOnly: Bool,
        webSocket: Bool = false,
        noCORS: Bool = false,
        type: FilterTypes = .xmlhttprequest
    ) -> ResourceRequestPolicy {
        if noCORS && !opaqueOrigin {
            return resourcePolicy(connectionPolicies, cors: false)
        }
        return ResourceRequestPolicy(
            checkRequest: { url in
                // Fetch derives the CORS client from a URL. Only the WebSocket
                // transport can supply a separate opaque Origin at present.
                (!opaqueOrigin || webSocket) && (!sameOriginOnly || matchesCSPOrigin(url, documentURL))
                    && connectionPolicies.allSatisfy { $0.list.allowsExternal(url, documentURL: documentURL) }
            },
            checkResponse: { _ in true },
            filter: network?.filter?.requesting(type)
        )
    }

    func violatedConnectionPolicy(for url: URL, resolvedBlob: Bool = false) -> (
        effectiveDirective: String, originalPolicy: String
    )? {
        for entry in connectionPolicies
        where !entry.list.allowsExternal(url, documentURL: documentURL, resolvedBlob: resolvedBlob) {
            return ("connect-src", entry.policy)
        }
        return nil
    }

    /// A resolved blob inherits its creator's origin, including opaque origins.
    /// Only the store can establish this relationship from a URL.
    func allowsResolvedBlobConnection(_ url: URL) -> Bool {
        connectionPolicies.allSatisfy {
            $0.list.allowsExternal(url, documentURL: documentURL, resolvedBlob: true)
        }
    }

    func allowsResolvedBlobImage(_ url: URL) -> Bool {
        imageLists.allSatisfy { $0.list.allowsExternal(url, documentURL: documentURL, resolvedBlob: true) }
    }

    func allowsResolvedBlobStyleSheet(_ url: URL, nonce: String?) -> Bool {
        styleLists.allSatisfy {
            $0.list.allowsResource(url, documentURL: documentURL, nonce: nonce, resolvedBlob: true)
        }
    }

    func imageRejection(_ url: URL) -> CSPResourceRejection? {
        rejection(of: url, directive: "img-src", lists: imageLists, nonce: nil)
    }

    func styleSheetRejection(_ url: URL, nonce: String?) -> CSPResourceRejection? {
        rejection(of: url, directive: "style-src-elem", lists: styleLists, nonce: nonce)
    }

    /// A request can also fail for transport or embedding reasons. Only report
    /// source lists that would reject this URL under the original request policy.
    private func rejection(of url: URL, directive: String, lists: [ResourceList], nonce: String?)
        -> CSPResourceRejection?
    {
        let blocked = lists.compactMap { policy, list -> String? in
            list.allowsResource(
                url,
                documentURL: documentURL,
                nonce: nonce,
                resolvedBlob: url.hasScheme(.blob)
            )
                ? nil : policy
        }
        guard !blocked.isEmpty else { return nil }
        return CSPResourceRejection(url: url, directive: directive, policies: blocked)
    }

    func allowsInlineScript(_ source: String, options: ScriptFetchOptions) -> Bool {
        sourceLists.allSatisfy { $0.allowsInlineScript(source, options: options) }
    }

    var allowsInlineEventHandler: Bool {
        attributeLists.allSatisfy(\.allowsInline)
    }

    /// CORS requests are checked at every hop by the session. Opaque classic
    /// scripts additionally depend on the embedding and MIME restrictions.
    func externalScriptRequestPolicy(
        for kind: ScriptKind,
        options: ScriptFetchOptions,
        moduleType: JSModuleType = .javaScript
    )
        -> ResourceRequestPolicy
    {
        ResourceRequestPolicy(
            checkRequest: { url in
                if case .classic = kind, url.scheme?.caseInsensitiveCompare("data") == .orderedSame {
                    return sourceLists.allSatisfy {
                        $0.allowsScript(url, documentURL: documentURL, options: options)
                    }
                }
                guard !opaqueOrigin else { return false }
                let permitsRemote: Bool =
                    switch kind {
                    case .classic(.noCORS): embedderPolicy != "credentialless"
                    case .classic(.sameOriginOnly), .importMap: false
                    case .classic(.cors), .module: true
                    }
                guard
                    matchesCSPOrigin(url, documentURL)
                        || (permitsRemote
                            && documentURL.isWebAddress && url.isWebAddress
                            && url.user == nil && url.password == nil)
                else { return false }
                return sourceLists.allSatisfy {
                    $0.allowsScript(url, documentURL: documentURL, options: options)
                }
            },
            checkResponse: { response in
                if case .module = kind {
                    return !(200..<300).contains(response.status) || moduleType.accepts(response)
                }
                let opaque =
                    kind.corsCredentials(for: response.url) == nil
                    && !matchesCSPOrigin(response.url, documentURL)
                guard !opaque || allowsEmbedding(response) else { return false }
                guard (200..<300).contains(response.status) else { return true }
                return Self.allowsScriptType(response, opaque: opaque)
            },
            filter: network?.filter
        )
    }

    private func allowsEmbedding(_ response: Response) -> Bool {
        let policy = response.headerValues(for: "Cross-Origin-Resource-Policy")
            .joined(separator: ",").trimmingCharacters(in: .whitespaces)
        switch policy {
        case "same-origin": return false
        case "same-site":
            guard let site = documentURL.siteDomain, site == response.url.siteDomain else { return false }
            return documentURL.hasScheme(.https) || !response.url.hasScheme(.https)
        case "cross-origin": return true
        default: return embedderPolicy != "require-corp"
        }
    }

    private static func allowsScriptType(_ response: Response, opaque: Bool) -> Bool {
        let type = response.mimeType ?? ""
        if javaScriptTypes.contains(type) { return true }
        // Only accept an explicitly recognized script type for opaque bodies
        // until the broader opaque response blocking algorithm is available.
        guard !opaque, !type.hasPrefix("image/"), !type.hasPrefix("audio/"),
            !type.hasPrefix("video/"), type != "text/csv"
        else { return false }
        return !response.requiresNoSniff
    }

    /// Script elements and response checks use the JavaScript MIME type essences from MIME Sniffing.
    static let javaScriptTypes: Set<String> = [
        "application/ecmascript", "application/javascript", "application/x-ecmascript",
        "application/x-javascript",
        "text/ecmascript", "text/javascript", "text/javascript1.0", "text/javascript1.1",
        "text/javascript1.2",
        "text/javascript1.3", "text/javascript1.4", "text/javascript1.5", "text/jscript", "text/livescript",
        "text/x-ecmascript", "text/x-javascript",
    ]
}

struct TrustedTypesDirective: Sendable {
    let originalPolicy: String
    let allowsAll: Bool
    let allowsDuplicates: Bool
    let allowedNames: Set<String>

    init(tokens: [String], originalPolicy: String) {
        self.originalPolicy = originalPolicy
        var allowsAll = false
        var allowsDuplicates = false
        var names: Set<String> = []
        for token in tokens {
            let lowered = token.lowercased()
            if lowered == "'allow-duplicates'" {
                allowsDuplicates = true
            } else if lowered == "'none'" {
                continue
            } else if token == "*" {
                allowsAll = true
            } else if Self.isValidPolicyName(token) {
                names.insert(token)
            }
        }
        self.allowsAll = allowsAll
        self.allowsDuplicates = allowsDuplicates
        self.allowedNames = names
    }

    func allows(_ name: String) -> Bool {
        allowsAll || allowedNames.contains(name)
    }

    // W3C Trusted Types §3.1: tt-policy-name = 1*( ALPHA / DIGIT / "-" / "#" / "=" / "_" / "/" / "@" / "." / "%" )
    private static func isValidPolicyName(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        return value.utf8.allSatisfy { byte in
            switch byte {
            case 65...90, 97...122, 48...57, 45, 35, 61, 95, 47, 64, 46, 37: true
            default: false
            }
        }
    }
}

struct CSPSourceList: Sendable, Equatable {
    let tokens: [String]

    /// CSP §2.3.1. Only complete nonce and hash expressions suppress
    /// unsafe-inline. Their base64 values are compared without decoding.
    private static func authorization(_ source: String) -> (kind: String, value: Substring)? {
        guard source.first == "'", source.last == "'", let dash = source.firstIndex(of: "-") else {
            return nil
        }
        let kind = source[..<dash].dropFirst().lowercased()
        guard kind == "nonce" || kind == "sha256" || kind == "sha384" || kind == "sha512" else {
            return nil
        }
        let value = source[source.index(after: dash)...].dropLast()
        let payload = value.utf8.prefix { byte in
            switch byte {
            case 65...90, 97...122, 48...57, 43, 47, 45, 95: true
            default: false
            }
        }
        let padding = value.utf8[payload.endIndex...]
        guard !payload.isEmpty, padding.count <= 2, padding.allSatisfy({ $0 == 61 }) else { return nil }
        return (kind, value)
    }

    var strictDynamic: Bool {
        tokens.contains { $0.lowercased() == "'strict-dynamic'" }
    }

    func matchesNonce(_ nonce: String?) -> Bool {
        guard let nonce, !nonce.isEmpty else { return false }
        return tokens.contains { source in
            guard let expression = Self.authorization(source), expression.kind == "nonce" else {
                return false
            }
            return expression.value.utf8.elementsEqual(nonce.utf8)
        }
    }

    func contains(algorithm: String, value: String) -> Bool {
        tokens.contains { source in
            guard let expression = Self.authorization(source), expression.kind == algorithm else {
                return false
            }
            return expression.value.utf8.elementsEqual(value.utf8)
        }
    }

    func matchesHash(_ source: String) -> Bool {
        var digests: [String: String] = [:]
        var data: Data?
        return tokens.contains { token in
            guard let expression = Self.authorization(token), expression.kind != "nonce" else {
                return false
            }
            let actual: String
            if let cached = digests[expression.kind] {
                actual = cached
            } else {
                let bytes = data ?? Data(source.utf8)
                data = bytes
                let digest: String? =
                    switch expression.kind {
                    case "sha256": Data(SHA256.hash(data: bytes)).base64EncodedString()
                    case "sha384": Data(SHA384.hash(data: bytes)).base64EncodedString()
                    case "sha512": Data(SHA512.hash(data: bytes)).base64EncodedString()
                    default: nil
                    }
                guard let digest else { return false }
                digests[expression.kind] = digest
                actual = digest
            }
            return Self.matchesBase64(expression.value, actual)
        }
    }

    private static func matchesBase64(_ expected: Substring, _ actual: String) -> Bool {
        let expectedBytes = expected.utf8
        let actualBytes = actual.utf8
        guard expectedBytes.count == actualBytes.count else { return false }
        return zip(expectedBytes, actualBytes).allSatisfy { lhs, rhs in
            switch lhs {
            case 45: rhs == 43  // '-' -> '+'
            case 95: rhs == 47  // '_' -> '/'
            default: lhs == rhs
            }
        }
    }

    /// CSP §6.7.1.1 and §6.7.1.2. Under 'strict-dynamic' the parser metadata replaces
    /// every URL source.
    func allowsScript(
        _ url: URL,
        documentURL: URL,
        options: ScriptFetchOptions,
        resolvedBlob: Bool = false
    ) -> Bool {
        if matchesNonce(options.nonce) || matchesIntegrity(options.integrity) { return true }
        if strictDynamic { return !options.parserInserted }
        return allowsExternal(url, documentURL: documentURL, resolvedBlob: resolvedBlob)
    }

    /// CSP §6.7.3.3 for a script element. Event handlers check `allowsInline` alone.
    func allowsInlineScript(_ source: String, options: ScriptFetchOptions) -> Bool {
        allowsInline || matchesNonce(options.nonce) || (strictDynamic && !options.parserInserted)
            || matchesHash(source)
    }

    var allowsInline: Bool {
        guard !strictDynamic, !tokens.contains(where: { Self.authorization($0) != nil }) else { return false }
        return tokens.contains { $0.caseInsensitiveCompare("'unsafe-inline'") == .orderedSame }
    }

    func allowsResource(_ url: URL, documentURL: URL, nonce: String?, resolvedBlob: Bool = false) -> Bool {
        matchesNonce(nonce) || allowsExternal(url, documentURL: documentURL, resolvedBlob: resolvedBlob)
    }

    func allowsExternal(_ url: URL, documentURL: URL, resolvedBlob: Bool = false) -> Bool {
        tokens.contains {
            (resolvedBlob && $0.lowercased() == "'self'")
                || cspSourceMatches($0, url: url, documentURL: documentURL)
        }
    }
}

func cspSourceMatches(_ source: String, url: URL, documentURL: URL) -> Bool {
    let normalized = source.lowercased()
    switch normalized {
    case "'self'":
        if matchesCSPOrigin(url, documentURL) { return true }
        // CSP permits a secure upgrade here. Other same-origin checks
        // (including worker loading and response access) remain exact.
        guard documentURL.hasScheme(.http), url.hasScheme(.https),
            let source = HTTPOrigin(documentURL), let target = HTTPOrigin(url)
        else { return false }
        return source.hostname == target.hostname && source.port == target.port
    case "*":
        return url.isWebAddress
            || url.scheme?.caseInsensitiveCompare(documentURL.scheme ?? "") == .orderedSame
    case "'none'", "'unsafe-inline'", "'strict-dynamic'":
        return false
    default:
        break
    }
    if normalized.hasSuffix(":"), !normalized.contains("/") {
        return schemeMatches(String(normalized.dropLast()), url: url)
    }
    return hostSourceMatches(source, url: url, documentURL: documentURL)
}

// CSP §6.7.2.9. A WebSocket handshake reaches policy as an HTTP(S) request.
private func schemeMatches(_ source: String, url: URL) -> Bool {
    let scheme = url.scheme?.lowercased()
    switch source {
    case "http": return scheme == "http" || scheme == "https"
    case "ws": return scheme == "ws" || scheme == "http" || scheme == "https" || scheme == "wss"
    case "wss": return scheme == "wss" || scheme == "https"
    default: return source == scheme
    }
}

private func hostSourceMatches(_ source: String, url: URL, documentURL: URL) -> Bool {
    var value = source
    var expectedScheme: String?
    if let separator = value.range(of: "://") {
        expectedScheme = String(value[..<separator.lowerBound]).lowercased()
        value = String(value[separator.upperBound...])
    }
    let pathStart = value.firstIndex(of: "/")
    let authority = String(value[..<(pathStart ?? value.endIndex)])
    let sourcePath = pathStart.map { String(value[$0...]) } ?? ""
    guard !authority.isEmpty, let targetHost = url.host?.lowercased() else { return false }

    let authorityParts = authority.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
    let hostPattern = authorityParts[0].lowercased()
    if authorityParts.count == 2 {
        let port = authorityParts[1]
        if port != "*" {
            guard let expectedPort = UInt16(port), HTTPOrigin(url)?.effectivePort == Int(expectedPort) else {
                return false
            }
        }
    } else if HTTPOrigin(url)?.port != nil {
        return false
    }
    guard let scheme = expectedScheme ?? documentURL.scheme?.lowercased(),
        schemeMatches(scheme, url: url),
        hostMatches(hostPattern, targetHost)
    else { return false }

    guard !sourcePath.isEmpty, sourcePath != "/" else { return true }
    return sourcePath.hasSuffix("/") ? url.path.hasPrefix(sourcePath) : url.path == sourcePath
}

private func hostMatches(_ pattern: String, _ host: String) -> Bool {
    if pattern == "*" { return true }
    if pattern.hasPrefix("*.") {
        let suffix = pattern.dropFirst(2)
        return host != suffix && host.hasSuffix("." + suffix)
    }
    return host == pattern
}

func matchesCSPOrigin(_ url: URL, _ documentURL: URL) -> Bool {
    // The local loader separately confines files to the document's directory.
    if documentURL.isFileURL { return url.isFileURL && url.host == documentURL.host }
    guard let origin = HTTPOrigin(documentURL) else { return false }
    return HTTPOrigin(url) == origin
}

func splitCSPPolicies(_ value: String) -> [String] {
    // CSP fields serialize separate enforced policies with commas. Source
    // expressions do not use commas, so this can happen before token parsing.
    value.split(separator: ",", omittingEmptySubsequences: true).map {
        $0.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

func cspDirectives(in value: String) -> [String: [String]] {
    var directives: [String: [String]] = [:]
    for segment in value.split(separator: ";") {
        let fields = segment.split(whereSeparator: { $0.isWhitespace })
        guard let name = fields.first?.lowercased(), directives[name] == nil else { continue }
        directives[name] = fields.dropFirst().map(String.init)
    }
    return directives
}
