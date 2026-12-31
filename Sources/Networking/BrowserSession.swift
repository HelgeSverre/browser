import ContentBlocking
import Foundation
import Platform
import Synchronization

/// The SameSite result of the request that committed the active document.
/// It can be carried into a user-interface reload without retaining an
/// initiating URL that no longer describes the request chain.
public enum NavigationContext: Sendable, Equatable {
    case sameSite
    case crossSite
}

/// Why a document navigation is being loaded.
public enum NavigationSource: Sendable, Equatable {
    case direct
    case initiatedBy(URL)
    case userReload(NavigationContext)
    case scriptReload

    fileprivate var cachePolicy: URLRequest.CachePolicy {
        switch self {
        case .direct, .initiatedBy: .useProtocolCachePolicy
        case .userReload, .scriptReload: .reloadRevalidatingCacheData
        }
    }

    /// The document a request to `url` comes from; nil when the user asked for it.
    fileprivate func initiator(of url: URL) -> URL? {
        switch self {
        case .direct, .userReload: nil
        case .initiatedBy(let document): document
        case .scriptReload: url
        }
    }
}

public struct Response: Sendable {
    public static func isNullBodyStatus(_ status: Int) -> Bool {
        [101, 103, 204, 205, 304].contains(status)
    }

    /// For a streamed attachment the body is delivered here and data remains empty.
    public internal(set) var download: Download?
    public let data: Data
    public let url: URL
    public let status: Int
    public let statusText: String
    public let mimeType: String?
    package let charset: String?
    /// Fetch's internal response policy applies even when CORS does not expose the header to script.
    package let referrerPolicy: ReferrerPolicy?
    public let navigationContext: NavigationContext
    package internal(set) var navigationTiming: NavigationFetchTiming?
    /// Resource Timing names the initial request even after a redirect.
    package fileprivate(set) var timingRequestURL: URL?
    package fileprivate(set) var timingAllowOrigin: [String] = []
    package fileprivate(set) var timingAllowPassed: Bool?
    package fileprivate(set) var contentEncoding: String = ""
    /// Unfiltered, since Timing-Allow-Origin decides who sees these values, not CORS.
    package fileprivate(set) var serverTiming: [String] = []
    package fileprivate(set) var contentLength: Int64?
    package var acceptedClientHints: Set<ClientHint> = []
    package fileprivate(set) var redirected = false
    package fileprivate(set) var crossedOrigin = false
    package fileprivate(set) var isCORS = false
    package fileprivate(set) var isOpaque = false
    package fileprivate(set) var isOpaqueRedirect = false
    package internal(set) var gemini: GeminiVisit?
    package fileprivate(set) var referrer: String?
    package fileprivate(set) var headers: [String: [String]]

    public init(
        data: Data,
        url: URL,
        status: Int,
        mimeType: String?,
        headers: [String: [String]] = [:],
        navigationContext: NavigationContext = .sameSite,
        statusText: String = ""
    ) {
        self.data = data
        self.url = url
        self.status = status
        self.statusText = statusText
        self.headers = headers.reduce(into: [:]) { fields, entry in
            fields[entry.key.lowercased(), default: []].append(contentsOf: entry.value)
        }
        referrerPolicy = ReferrerPolicy.last(in: self.headers["referrer-policy"] ?? [])
        if let types = self.headers["content-type"] {
            (self.mimeType, charset) = Self.mediaType(types)
        } else {
            self.mimeType = mimeType
            charset = nil
        }
        self.navigationContext = navigationContext
    }

    /// HTTP field names are case-insensitive.
    public func headerValues(for field: String) -> [String] {
        headers[field.lowercased()] ?? []
    }

    package func withData(_ newData: Data) -> Response {
        var copy = Response(
            data: newData,
            url: url,
            status: status,
            mimeType: mimeType,
            headers: headers,
            navigationContext: navigationContext,
            statusText: statusText
        )
        copy.download = download
        copy.navigationTiming = navigationTiming
        copy.timingRequestURL = timingRequestURL
        copy.timingAllowOrigin = timingAllowOrigin
        copy.timingAllowPassed = timingAllowPassed
        copy.contentEncoding = contentEncoding
        copy.serverTiming = serverTiming
        copy.contentLength = contentLength
        copy.acceptedClientHints = acceptedClientHints
        copy.redirected = redirected
        copy.crossedOrigin = crossedOrigin
        copy.isCORS = isCORS
        copy.isOpaque = isOpaque
        copy.isOpaqueRedirect = isOpaqueRedirect
        copy.gemini = gemini
        copy.referrer = referrer
        return copy
    }

    package var lastModified: Date? { headerValues(for: "Last-Modified").first.flatMap(parseHTTPDate) }

    /// Fetch §5.4: HTTP/1.x preserves the status reason phrase; HTTP/2, HTTP/3, and
    /// unknown protocols report an empty string.
    package static func reasonPhrase(for status: Int, networkProtocol: String?) -> String {
        guard let networkProtocol, networkProtocol.lowercased().hasPrefix("http/1.") else {
            return ""
        }
        if let known = standardReasonPhrases[status] { return known }
        let localized = HTTPURLResponse.localizedString(forStatusCode: status)
        // Foundation returns "no error" for 200 on macOS instead of "OK".
        return localized.lowercased() == "no error" ? "OK" : localized
    }

    private static let standardReasonPhrases: [Int: String] = [
        100: "Continue",
        101: "Switching Protocols",
        102: "Processing",
        103: "Early Hints",
        200: "OK",
        201: "Created",
        202: "Accepted",
        203: "Non-Authoritative Information",
        204: "No Content",
        205: "Reset Content",
        206: "Partial Content",
        207: "Multi-Status",
        208: "Already Reported",
        226: "IM Used",
        300: "Multiple Choices",
        301: "Moved Permanently",
        302: "Found",
        303: "See Other",
        304: "Not Modified",
        305: "Use Proxy",
        307: "Temporary Redirect",
        308: "Permanent Redirect",
        400: "Bad Request",
        401: "Unauthorized",
        402: "Payment Required",
        403: "Forbidden",
        404: "Not Found",
        405: "Method Not Allowed",
        406: "Not Acceptable",
        407: "Proxy Authentication Required",
        408: "Request Timeout",
        409: "Conflict",
        410: "Gone",
        411: "Length Required",
        412: "Precondition Failed",
        413: "Content Too Large",
        414: "URI Too Long",
        415: "Unsupported Media Type",
        416: "Range Not Satisfiable",
        417: "Expectation Failed",
        418: "I'm a Teapot",
        421: "Misdirected Request",
        422: "Unprocessable Content",
        423: "Locked",
        424: "Failed Dependency",
        425: "Too Early",
        426: "Upgrade Required",
        428: "Precondition Required",
        429: "Too Many Requests",
        431: "Request Header Fields Too Large",
        451: "Unavailable For Legal Reasons",
        500: "Internal Server Error",
        501: "Not Implemented",
        502: "Bad Gateway",
        503: "Service Unavailable",
        504: "Gateway Timeout",
        505: "HTTP Version Not Supported",
        506: "Variant Also Negotiates",
        507: "Insufficient Storage",
        508: "Loop Detected",
        510: "Not Extended",
        511: "Network Authentication Required",
    ]
}

/// The embedder decides which requests may leave and which responses may
/// continue through the redirect chain, independently of cookie processing.
public struct ResourceRequestPolicy: Sendable {
    private let allowsURL: @Sendable (URL) -> Bool
    private let allowsResponse: @Sendable (Response) -> Bool
    /// The document context is optional because navigations and embedder
    /// policies do not necessarily have one. Media uses it for session
    /// cookies, mixed-content checks and file-boundary validation.
    package let documentURL: URL?
    /// The page behind the request. Without it, the content blocker leaves the request alone.
    package var filter: FilterContext?

    public init(_ allowsURL: @escaping @Sendable (URL) -> Bool) {
        self.init(checkRequest: allowsURL, checkResponse: { _ in true })
    }

    public init(
        checkRequest: @escaping @Sendable (URL) -> Bool,
        checkResponse: @escaping @Sendable (Response) -> Bool,
        documentURL: URL? = nil
    ) {
        self.init(
            checkRequest: checkRequest,
            checkResponse: checkResponse,
            documentURL: documentURL,
            filter: nil
        )
    }

    package init(
        checkRequest: @escaping @Sendable (URL) -> Bool,
        checkResponse: @escaping @Sendable (Response) -> Bool,
        documentURL: URL? = nil,
        filter: FilterContext?
    ) {
        allowsURL = checkRequest
        allowsResponse = checkResponse
        self.documentURL = documentURL
        self.filter = filter
    }

    public func allows(_ url: URL) -> Bool { allowsURL(url) }
    public func allows(_ response: Response) -> Bool { allowsResponse(response) }
}

public enum BrowserSessionError: Error, Sendable, Equatable {
    case unsupportedScheme(String?)
    case nonHTTPResponse(URL?)
    case tooManyRedirects
    case redirectDisallowed
    case mixedContent
    case policyRejected
    case responseTooLarge
    case corsRejected
    case offline
    case blockedByClient
}

/// Controls how HTTP redirect responses are handled (WHATWG Fetch §4.4).
public enum FetchRedirectMode: String, Sendable, Equatable {
    case follow
    case error
    case manual
}

/// Controls whether a script-initiated read may send and receive cookies.
public enum ScriptCredentials: String, Sendable {
    case omit
    case sameOrigin = "same-origin"
    case include
}

/// Script-visible metadata for a non-`HttpOnly` cookie matching a URL.
public struct StoredCookieInfo: Sendable, Equatable {
    public let name: String
    public let value: String
    /// `nil` for host-only cookies.
    public let domain: String?
    public let path: String
    public let expires: Date?
    public let secure: Bool
    /// One of `"strict"`, `"lax"`, or `"none"`.
    public let sameSite: String
    public let partitioned: Bool

    public init(
        name: String,
        value: String,
        domain: String?,
        path: String,
        expires: Date?,
        secure: Bool,
        sameSite: String,
        partitioned: Bool = false
    ) {
        self.name = name
        self.value = value
        self.domain = domain
        self.path = path
        self.expires = expires
        self.secure = secure
        self.sameSite = sameSite
        self.partitioned = partitioned
    }
}

/// The changed and deleted cookies produced by a `CookieStore` mutation.
public struct ScriptCookieMutation: Sendable, Equatable {
    public let changed: [StoredCookieInfo]
    public let deleted: [StoredCookieInfo]

    public init(changed: [StoredCookieInfo] = [], deleted: [StoredCookieInfo] = []) {
        self.changed = changed
        self.deleted = deleted
    }

    public var isEmpty: Bool { changed.isEmpty && deleted.isEmpty }
}

/// Validation failure thrown by structured `CookieStore` mutations.
public enum ScriptCookieError: Error, Sendable, Equatable {
    case validation(String)
}

/// Ordered script cookie writes recorded during a document task for replay on `BrowserSession`.
public enum ScriptCookieWrite: Sendable, Equatable {
    case documentCookie(String)
    case set(
        name: String,
        value: String,
        domain: String?,
        path: String,
        expires: Date?,
        sameSite: String,
        partitioned: Bool
    )
    case delete(name: String, domain: String?, path: String)
}

/// A value snapshot for a document's synchronous `document.cookie` bridge.
///
/// `set(_:)` applies the exact parser and policy used by `BrowserSession` to
/// the snapshot. The JavaScript host can replay each raw assignment to its
/// session after script execution commits.
public struct CookieView: Sendable {
    public private(set) var value: String
    private let url: URL
    private var store: CookieStore

    fileprivate init(store: inout CookieStore, url: URL) {
        self.url = url
        value = store.documentCookie(for: url)
        self.store = store
    }

    public mutating func set(_ value: String) {
        store.set(value, for: url, from: .script)
        self.value = store.documentCookie(for: url)
    }

    /// Returns all non-expired, non-`HttpOnly` cookies matching `targetURL` (defaults to the document URL).
    public mutating func scriptCookies(for targetURL: URL? = nil) -> [StoredCookieInfo] {
        store.scriptCookies(for: targetURL ?? url)
    }

    /// Sets or expires a cookie using Cookie Store API validation rules and updates `value`.
    public mutating func setScriptCookie(
        name: String,
        value: String,
        domain: String? = nil,
        path: String = "/",
        expires: Date? = nil,
        sameSite: String = "strict",
        partitioned: Bool = false
    ) throws -> ScriptCookieMutation {
        let mutation = try store.setScriptCookie(
            name: name,
            value: value,
            domain: domain,
            path: path,
            expires: expires,
            sameSite: sameSite,
            partitioned: partitioned,
            for: url
        )
        self.value = store.documentCookie(for: url)
        return mutation
    }

    /// Deletes a matching non-`HttpOnly` cookie and updates `value`.
    public mutating func deleteScriptCookie(
        name: String,
        domain: String? = nil,
        path: String = "/"
    ) throws -> StoredCookieInfo? {
        let deleted = try store.deleteScriptCookie(name: name, domain: domain, path: path, for: url)
        self.value = store.documentCookie(for: url)
        return deleted
    }
}

/// One isolated browsing context. System networking provides DNS, HTTP and TLS.
/// Cookie policy remains local to this context, rather than using Foundation's
/// shared cookie store.
public actor BrowserSession {
    /// Shared by HTTP requests and the document and worker navigator bindings.
    package static var platform: String { UserAgentIdentity.current.navigatorPlatform }
    package static var userAgent: String { UserAgentIdentity.current.userAgent }

    // Fetch's HTTP-redirect fetch algorithm rejects the next hop after twenty redirects.
    private static let maximumRedirects = 20
    let session: URLSession
    var cookieStore: CookieStore
    private let writeCookies: (@Sendable ([Cookie]) -> Bool)?
    private var savedCookies: [Cookie]
    var knownServers: KnownServers
    /// What the user saved and chose. The application sets both, and a change applies to the next request.
    package nonisolated let credentials = Mutex(Credentials())
    package nonisolated let contentBlocker = Mutex<ContentBlocker?>(nil)
    package nonisolated let geminiProxy = Mutex<GeminiProxy?>(nil)
    /// The logins that file servers accepted since launch, by server.
    var logins: [String: ServerLogin] = [:]
    let writeKnownServers: (@Sendable (KnownServers) -> Bool)?
    var automation = SessionAutomationControls()
    private var clientHints = ClientHintStore()
    private let networkHints = NetworkHints()
    private var preflights = CORSPreflightCache()
    /// Each loader paces its queue using the session's connection setting.
    /// URLSession still manages connections and multiplexing for each host.
    package nonisolated let requestConcurrency: Int
    package nonisolated let localStorage: LocalStorage
    package nonisolated let blobURLs = BlobURLStore()
    package nonisolated let downloadTransfers = DownloadTransfers()
    /// Connection pool isolated to this session so separate sessions share no file-server connections.
    package nonisolated let fileServerPool: FileServerPool

    public init(storageDirectory: URL? = nil, isReadOnly: Bool = false) {
        self.init(
            configuration: .ephemeral,
            storageDirectory: storageDirectory,
            isReadOnly: isReadOnly
        )
    }

    /// Allows an isolated `URLProtocol` in tests and host applications.
    public init(
        configuration: URLSessionConfiguration,
        storageDirectory: URL? = nil,
        isReadOnly: Bool = false
    ) {
        self.init(
            configuration: configuration,
            storageDirectory: storageDirectory,
            isReadOnly: isReadOnly,
            savedCookies: [],
            writeCookies: nil
        )
    }

    package init(
        configuration: URLSessionConfiguration = .ephemeral,
        storageDirectory: URL? = nil,
        isReadOnly: Bool = false,
        persistsLocalStorage: Bool = true,
        savedCookies: [Cookie],
        writeCookies: (@Sendable ([Cookie]) -> Bool)?,
        knownServers: KnownServers = KnownServers(),
        writeKnownServers: (@Sendable (KnownServers) -> Bool)? = nil,
        fileServerPool: FileServerPool = FileServerPool()
    ) {
        self.fileServerPool = fileServerPool
        let copied = configuration.copy() as! URLSessionConfiguration
        copied.httpShouldSetCookies = false
        copied.httpCookieStorage = nil
        copied.urlCredentialStorage = nil
        if let cache = copied.urlCache { copied.urlCache = SessionCache(cache) }
        // A nonpositive value must not leave queued work unable to start.
        requestConcurrency = max(1, copied.httpMaximumConnectionsPerHost)
        localStorage = LocalStorage(
            storageDirectory: storageDirectory,
            isReadOnly: isReadOnly,
            persists: persistsLocalStorage
        )
        // The system's list has an FTP loader of its own, so ours comes first.
        copied.protocolClasses =
            [StandInProtocol.self, FileServerProtocol.self] + (copied.protocolClasses ?? []) + [
                LineProtocol.self
            ]
        session = URLSession(configuration: copied)
        let restored = CookieStore(restoring: savedCookies)
        cookieStore = restored
        self.writeCookies = writeCookies
        self.knownServers = knownServers
        self.writeKnownServers = writeKnownServers
        // Remove cookies that expired between launches, even if this session makes no writes.
        if savedCookies != restored.entries, writeCookies?(restored.entries) == true {
            self.savedCookies = restored.entries
        } else {
            self.savedCookies = savedCookies
        }
    }

    deinit {
        session.invalidateAndCancel()
        let pool = fileServerPool
        Task { await pool.closeAll() }
    }

    /// WebSockets use the browsing session's HTTP credentials and site for cookies.
    /// The transport URL keeps its WebSocket scheme, while policy sees the HTTP upgrade.
    package func openWebSocket(
        _ url: URL,
        from owner: URL,
        ancestors: [URL] = [],
        opaqueOrigin: Bool = false,
        protocols: [String] = [],
        requestPolicy: ResourceRequestPolicy? = nil
    ) async throws -> WebSocketConnection {
        try Task.checkCancellation()
        guard !automation.offline else { throw BrowserSessionError.offline }
        let destination = try WebSocketHandshake.httpURL(for: url)
        guard !automation.isBlocked(url) && !automation.isBlocked(destination) else {
            throw BrowserSessionError.blockedByClient
        }
        guard let client = HTTPOrigin(owner) else { throw BrowserSessionError.policyRejected }
        if let filter = requestPolicy?.filter, let blocker = contentBlocker.withLock({ $0 }),
            case .block(let rule) = await blocker.verdict(
                for: url,
                filter.requesting(.websocket),
                destination: .empty,
                method: "GET"
            )
        {
            throw ContentBlocked(url: url, rule: rule)
        }
        let secure =
            owner.hasScheme(.https)
            || ancestors.contains { $0.hasScheme(.https) }
        if secure, destination.scheme == "http", !destination.isLoopbackAddress {
            throw BrowserSessionError.mixedContent
        }
        guard protocols.allSatisfy(FetchHeader.isToken), Set(protocols).count == protocols.count,
            requestPolicy?.allows(destination) ?? true
        else { throw BrowserSessionError.policyRejected }
        let site = schemefulSite(destination)
        let sameSite = site == schemefulSite(owner) && ancestors.allSatisfy { schemefulSite($0) == site }
        let context: CookieContext = sameSite ? .sameSite : .crossSiteSubresource
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpShouldHandleCookies = false
        request.setValue(automation.userAgentOverride ?? Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(opaqueOrigin ? "null" : client.serialized, forHTTPHeaderField: "Origin")
        for (name, value) in automation.extraHTTPHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if !protocols.isEmpty {
            request.setValue(protocols.joined(separator: ", "), forHTTPHeaderField: "Sec-WebSocket-Protocol")
        }
        request.setValue(
            cookieStore.requestHeader(for: destination, context: context),
            forHTTPHeaderField: "Cookie"
        )
        let task = session.webSocketTask(with: request)
        do {
            let http = try await WebSocketHandshake(protocols: protocols).open(task)
            try Task.checkCancellation()
            let (fields, cookies) = responseHeaders(http)
            let response = Response(
                data: Data(),
                url: destination,
                status: http.statusCode,
                mimeType: nil,
                headers: fields,
                navigationContext: context.navigationContext
            )
            guard requestPolicy?.allows(response) ?? true else { throw BrowserSessionError.policyRejected }
            receiveCookies(cookies, for: destination, context: context)
            return WebSocketConnection(session: self, task: task, response: http)
        } catch {
            task.cancel()
            throw error
        }
    }

    /// Fetches HTTP(S), applying cookies to each redirect hop.
    ///
    /// An absent `topLevel` represents a top-level navigation. A supplied
    /// top-level URL describes a subresource's site for cookies and prevents
    /// an HTTPS document from loading an HTTP subresource at any hop.
    /// For a form submission, `referrer` is the submitting document URL,
    /// before applying its referrer policy. An opaque initiator still has a
    /// document URL for cookie checks but sends no referrer.
    /// A `credentialless` subresource request omits cookies from every hop that
    /// is not same-origin with the document. An opaque initiator is
    /// cross-origin with every URL, so it omits cookies on every hop.
    public func fetch(
        _ url: URL,
        topLevel: URL? = nil,
        requestPolicy: ResourceRequestPolicy? = nil,
        referrer: URL? = nil,
        referrerPolicy: ReferrerPolicy = .strictOriginWhenCrossOrigin,
        secureContext: URL? = nil,
        maxBytes: Int = .max,
        destination: RequestDestination? = nil,
        inspector: NetworkLog.Source? = nil,
        formPost: FormPost? = nil,
        opaqueInitiator: Bool = false,
        clientHints: ClientHintContext? = nil,
        timingForDocument: Bool = false,
        credentialless: Bool = false,
        downloadFolder: URL? = nil,
        redirectMode: FetchRedirectMode = .follow
    ) async throws -> Response {
        // An off-site child cannot submit with the top-level document's
        // SameSite privileges, even when the action points back to that site.
        // An embedded navigation has an explicit initiating document even
        // when the form uses GET and therefore has no request body.
        let useInitiatorSite = formPost != nil || opaqueInitiator || secureContext != nil
        let site: URL?
        if useInitiatorSite, let topLevel,
            (secureContext ?? referrer).flatMap(schemefulSite) != schemefulSite(topLevel)
        {
            site = nil
        } else {
            site = topLevel ?? (useInitiatorSite ? referrer : url)
        }
        let initiator = opaqueInitiator ? nil : referrer
        return try await request(
            url,
            options: RequestOptions(
                site: site,
                secureContext: secureContext ?? topLevel,
                kind: topLevel == nil ? .navigation : .subresource,
                topLevel: opaqueInitiator ? nil : topLevel,
                requestPolicy: requestPolicy,
                form: formPost.map { FormRequest($0, from: initiator) },
                referrer: initiator.map { RequestReferrer($0, policy: referrerPolicy) },
                destination: destination ?? (topLevel == nil ? .document : .empty),
                initiator: secureContext ?? referrer ?? topLevel,
                opaqueInitiator: opaqueInitiator,
                downloadFolder: downloadFolder,
                maxBytes: maxBytes,
                inspector: inspector,
                clientHints: clientHints,
                timingForDocument: timingForDocument,
                credentialless: credentialless,
                redirectMode: redirectMode
            )
        ).response
    }

    /// Fetches a resource of a document because the user asked to keep it, and saves a successful
    /// response as `file` whatever its media type, in place of a file already there. Nil when the
    /// server answered with nothing to save.
    public func download(
        _ url: URL,
        to file: URL,
        from document: URL? = nil,
        inspector: NetworkLog.Source? = nil
    ) async throws -> Download? {
        try await request(
            url,
            options: RequestOptions(
                site: document ?? url,
                secureContext: nil,
                kind: .navigation,
                referrer: document.map { RequestReferrer($0, policy: .strictOriginWhenCrossOrigin) },
                destination: .document,
                initiator: document,
                downloadFolder: file.deletingLastPathComponent(),
                savedFilename: file.lastPathComponent,
                inspector: inspector
            )
        ).response.download
    }

    /// Loads a top-level document with the request context established by its source.
    /// A download folder opts in to handing off attachments after the headers pass policy.
    /// Use `.initiatedBy` for a form submission to identify the submitting document.
    /// GET navigations opt in to sending a referrer by providing its policy.
    public func navigate(
        to url: URL,
        source: NavigationSource = .direct,
        requestPolicy: ResourceRequestPolicy? = nil,
        downloadFolder: URL? = nil,
        inspector: NetworkLog.Source? = nil,
        referrerPolicy: ReferrerPolicy? = nil,
        formPost: FormPost? = nil,
        opaqueInitiator: Bool = false,
        clientHints: ClientHintContext? = nil
    ) async throws -> Response {
        if url.isGopherAddress, formPost == nil {
            return try await navigateGopher(
                to: url,
                requestPolicy: requestPolicy,
                downloadFolder: downloadFolder,
                inspector: inspector
            )
        }
        if url.isGeminiAddress, formPost == nil {
            return try await navigateGemini(
                to: url,
                requestPolicy: requestPolicy,
                downloadFolder: downloadFolder,
                inspector: inspector
            )
        }
        if url.isFileServerAddress, formPost == nil {
            return try await navigateFileServer(
                to: url,
                requestPolicy: requestPolicy,
                downloadFolder: downloadFolder,
                inspector: inspector
            )
        }
        // RFC 6265bis §5.2.1 uses the sandboxed document's URL for its
        // cookie site. An opaque origin sends Origin: null and no Referer.
        let provenance: (site: URL?, initiator: URL?) =
            switch source {
            case .direct, .scriptReload, .userReload(.sameSite): (formPost == nil ? url : nil, nil)
            case .initiatedBy(let initiator): (initiator, opaqueInitiator ? nil : initiator)
            case .userReload(.crossSite): (nil, nil)
            }
        let referrer = provenance.initiator.flatMap { document -> RequestReferrer? in
            guard formPost != nil || referrerPolicy != nil else { return nil }
            return RequestReferrer(document, policy: referrerPolicy ?? .strictOriginWhenCrossOrigin)
        }
        return try await request(
            url,
            options: RequestOptions(
                site: provenance.site,
                secureContext: nil,
                kind: .navigation,
                cachePolicy: source.cachePolicy,
                requestPolicy: requestPolicy,
                form: formPost.map { FormRequest($0, from: provenance.initiator) },
                referrer: referrer,
                destination: .document,
                initiator: source.initiator(of: url),
                opaqueInitiator: opaqueInitiator,
                downloadFolder: downloadFolder,
                inspector: inspector,
                clientHints: clientHints
            )
        ).response
    }

    /// Loads a GET for a document. This has CORS response checks at every hop
    /// and leaves navigations and parser-owned subresources on their own paths.
    public func fetchForScript(
        _ url: URL,
        from documentURL: URL,
        credentials: ScriptCredentials = .sameOrigin,
        requestPolicy: ResourceRequestPolicy? = nil,
        inspector: NetworkLog.Source? = nil,
        clientHints: ClientHintContext? = nil
    ) async throws -> Response {
        try await fetchScriptResource(
            url,
            from: documentURL,
            credentials: credentials,
            fetchMode: .cors,
            referrer: nil,
            requestPolicy: requestPolicy,
            inspector: inspector,
            clientHints: clientHints
        )
    }

    /// Classic imports are opaque to the caller. They still use Fetch's
    /// same-origin credentials mode and redirect tainting.
    package func fetchScriptResource(
        _ url: URL,
        from owner: URL,
        opaqueOrigin: Bool = false,
        credentials: ScriptCredentials,
        fetchMode: ScriptFetchMode? = nil,
        referrer: RequestReferrer?,
        requestPolicy: ResourceRequestPolicy?,
        opaqueImport: Bool = false,
        method: FetchMethod = .get,
        destination: RequestDestination = .empty,
        inspector: NetworkLog.Source? = nil,
        clientHints: ClientHintContext? = nil
    ) async throws -> Response {
        try await scriptRequest(
            url,
            options: ScriptRequestOptions(
                owner: owner,
                opaqueOrigin: opaqueOrigin,
                credentials: credentials,
                fetchMode: fetchMode,
                referrer: referrer,
                requestPolicy: requestPolicy,
                opaqueImport: opaqueImport,
                method: method,
                destination: destination,
                inspector: inspector,
                clientHints: clientHints
            )
        ).response
    }

    /// A final response head followed by one cancellable body. An opaque
    /// transfer must be drained without exposing the head or bytes to script.
    /// Response policies on this path inspect metadata before bytes arrive.
    ///
    /// - Parameter bodyProgress: Observes the request body on the wire. Like the upload listener of
    ///   XMLHttpRequest §3.5.6, it forces a CORS preflight.
    package func fetchScriptStream(
        _ url: URL,
        from owner: URL,
        topLevel: URL? = nil,
        credentials: ScriptCredentials = .sameOrigin,
        referrer: RequestReferrer? = nil,
        requestPolicy: ResourceRequestPolicy? = nil,
        method: FetchMethod = .get,
        headers: AuthorRequestHeaders = .init(),
        cacheMode: FetchCacheMode = .default,
        fetchMode: ScriptFetchMode? = .cors,
        redirectMode: FetchRedirectMode = .follow,
        inspector: NetworkLog.Source? = nil,
        maxBytes: Int = .max,
        clientHints: ClientHintContext? = nil,
        bodyProgress: (@Sendable (RequestBodyProgress) -> Void)? = nil
    ) async throws -> ResponseStream {
        let transfer = try await scriptRequest(
            url,
            options: ScriptRequestOptions(
                owner: owner,
                topLevel: topLevel,
                credentials: credentials,
                fetchMode: fetchMode,
                referrer: referrer,
                requestPolicy: requestPolicy,
                opaqueImport: false,
                method: method,
                headers: headers,
                cacheMode: cacheMode,
                redirectMode: redirectMode,
                inspector: inspector,
                streaming: true,
                maxBytes: maxBytes,
                clientHints: clientHints,
                bodyProgress: bodyProgress
            )
        )
        return ResponseStream(
            head: transfer.response,
            task: transfer.task,
            collector: transfer.collector,
            session: self
        )
    }

    /// Streams a byte range for a media element. The request uses the
    /// document's cookie and mixed-content context, and checks the supplied
    /// resource policy for every redirect before exposing either headers or
    /// bytes to the media decoder.
    package func fetchMediaRange(
        _ url: URL,
        from documentURL: URL,
        requestPolicy: ResourceRequestPolicy,
        range: Range<Int64>?,
        inspector: NetworkLog.Source? = nil
    ) async throws -> ResponseStream {
        var headers: [String: String] = [:]
        if let range {
            precondition(range.lowerBound >= 0 && range.upperBound > range.lowerBound)
            headers["Range"] = "bytes=\(range.lowerBound)-\(range.upperBound - 1)"
        }
        let transfer = try await request(
            url,
            options: RequestOptions(
                site: documentURL,
                secureContext: documentURL,
                kind: .subresource,
                topLevel: documentURL,
                requestPolicy: requestPolicy,
                referrer: RequestReferrer(documentURL, policy: .strictOriginWhenCrossOrigin),
                requestHeaders: headers,
                destination: .video,
                initiator: documentURL,
                streaming: true,
                inspector: inspector,
                clientHints: nil
            )
        )
        return ResponseStream(
            head: transfer.response,
            task: transfer.task,
            collector: transfer.collector,
            session: self
        )
    }

    private struct Transfer {
        let response: Response
        let task: URLSessionDataTask
        let collector: ResponseCollector
    }

    private struct ScriptRequestOptions {
        var owner: URL
        var topLevel: URL? = nil
        var opaqueOrigin: Bool = false
        var credentials: ScriptCredentials
        var fetchMode: ScriptFetchMode? = nil
        var referrer: RequestReferrer? = nil
        var requestPolicy: ResourceRequestPolicy? = nil
        var opaqueImport: Bool = false
        var method: FetchMethod = .get
        var headers: AuthorRequestHeaders = .init()
        var destination = RequestDestination.empty
        var cacheMode: FetchCacheMode = .default
        var redirectMode: FetchRedirectMode = .follow
        var inspector: NetworkLog.Source? = nil
        var streaming: Bool = false
        var maxBytes: Int = .max
        var clientHints: ClientHintContext? = nil
        var bodyProgress: (@Sendable (RequestBodyProgress) -> Void)? = nil
    }

    private struct RequestOptions {
        var site: URL?
        var secureContext: URL?
        var kind: RequestKind
        var topLevel: URL? = nil
        var cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy
        var requestPolicy: ResourceRequestPolicy? = nil
        var script: ScriptRequest? = nil
        var form: FormRequest? = nil
        var referrer: RequestReferrer? = nil
        var requestHeaders: [String: String] = [:]
        var destination = RequestDestination.empty
        /// The document that made the request; nil when the user did.
        var initiator: URL? = nil
        var opaqueInitiator = false
        var opaqueImport: Bool = false
        var downloadFolder: URL? = nil
        /// The user asked to keep the resource under this name in the download folder, so its
        /// response becomes that file whatever its type.
        var savedFilename: String? = nil
        var streaming: Bool = false
        var maxBytes: Int = .max
        var inspector: NetworkLog.Source? = nil
        var clientHints: ClientHintContext? = nil
        var timingForDocument: Bool = false
        var credentialless: Bool = false
        var redirectMode: FetchRedirectMode = .follow
        var bodyProgress: (@Sendable (RequestBodyProgress) -> Void)? = nil
    }

    private func scriptRequest(
        _ url: URL,
        options: ScriptRequestOptions
    ) async throws -> Transfer {
        let script: ScriptRequest
        do {
            script = try ScriptRequest(
                documentURL: options.owner,
                topLevel: options.topLevel,
                opaqueOrigin: options.opaqueOrigin,
                credentials: options.opaqueImport ? .sameOrigin : options.credentials,
                cacheMode: options.cacheMode,
                fetchMode: options.fetchMode,
                method: options.opaqueImport ? .get : options.method,
                headers: options.opaqueImport ? .init() : options.headers,
                forcesPreflight: options.bodyProgress != nil
            )
        } catch {
            options.inspector?.begin(url, method: options.method.name).fail(error)
            throw error
        }
        return try await request(
            url,
            options: RequestOptions(
                site: options.owner,
                secureContext: options.owner,
                kind: .subresource,
                topLevel: options.topLevel ?? options.owner,
                requestPolicy: options.requestPolicy,
                script: script,
                referrer: options.referrer,
                destination: options.destination,
                initiator: options.owner,
                opaqueInitiator: options.opaqueOrigin,
                opaqueImport: options.opaqueImport,
                streaming: options.streaming,
                maxBytes: options.maxBytes,
                inspector: options.inspector,
                clientHints: options.clientHints,
                timingForDocument: !options.opaqueImport,
                redirectMode: options.redirectMode,
                bodyProgress: options.bodyProgress
            )
        )
    }

    /// Fetch Metadata §2 leaves out requests to URLs that are not potentially trustworthy.
    private static func metadata(for url: URL, site: FetchMetadata.Site, options: RequestOptions)
        -> FetchMetadata?
    {
        guard url.hasScheme(.https) || url.isLoopbackAddress else { return nil }
        let destination = options.destination
        let mode =
            if destination.isNavigation {
                "navigate"
            } else if let script = options.script, !options.opaqueImport {
                (script.fetchMode ?? (destination == .worker ? .sameOrigin : .cors)).rawValue
            } else {
                ScriptFetchMode.noCORS.rawValue
            }
        return FetchMetadata(
            destination: destination,
            mode: mode,
            site: site,
            isUserActivated: destination == .document && options.initiator == nil
        )
    }

    private func request(
        _ url: URL,
        options: RequestOptions
    ) async throws -> Transfer {
        let site = options.site
        let secureContext = options.secureContext
        let kind = options.kind
        let topLevel = options.topLevel
        let cachePolicy = options.cachePolicy
        let requestPolicy = options.requestPolicy
        let filter = requestPolicy?.filter
        let requestHeaders = options.requestHeaders
        let opaqueImport = options.opaqueImport
        let downloadFolder = options.downloadFolder
        let savedFilename = options.savedFilename
        let streaming = options.streaming
        let maxBytes = options.maxBytes
        let inspector = options.inspector
        let context = options.clientHints
        let timingForDocument = options.timingForDocument
        let cookieSite = site.flatMap(schemefulSite)
        let requiresHTTPS = kind == .subresource && secureContext?.hasScheme(.https) == true
        var hints = context ?? (kind == .navigation ? .navigation : nil)
        hints?.network = networkHints
        let collectTiming = kind == .navigation || timingForDocument
        var restartTime: ContinuousClock.Instant?
        var redirectStart: ContinuousClock.Instant?
        var redirectEnd: ContinuousClock.Instant?
        var current = url
        var crossedSite = cookieSite == nil
        var redirects = 0
        var crossedOrigin = false
        // A redirect back to the initiator's site does not make the chain closer again.
        var fetchSite = FetchMetadata.Site.none
        var timingAllowPassed = true
        let clientOrigin = (options.script == nil ? secureContext : site).flatMap(HTTPOrigin.init)
        let checkTimingAccess = (options.script != nil && !opaqueImport) || timingForDocument
        var script = options.script
        var form = options.form
        var currentReferrer = options.referrer
        while true {
            let method = script?.method.name ?? (form?.post == nil ? "GET" : "POST")
            var hop: NetworkLog.Hop?
            var preflight: CORSPreflight?
            var received: Response?
            do {
                try Task.checkCancellation()
                guard current.isHTTP else { throw BrowserSessionError.unsupportedScheme(current.scheme) }
                guard !automation.offline else { throw BrowserSessionError.offline }
                guard !automation.isBlocked(current) else { throw BrowserSessionError.blockedByClient }
                var standIn: StandIn?
                if let filter, let blocker = contentBlocker.withLock({ $0 }) {
                    switch await blocker.verdict(
                        for: current,
                        filter,
                        destination: options.destination,
                        method: method
                    ) {
                    case .load: break
                    case .block(let rule): throw ContentBlocked(url: current, rule: rule)
                    case .closeWindow(let rule):
                        throw ContentBlocked(url: current, rule: rule, closesWindow: true)
                    case .replace(let file): standIn = file
                    case .redirect(let address):
                        current = address
                        continue
                    }
                }
                let check = try script?.prepare(for: current)
                guard !requiresHTTPS || current.hasScheme(.https) else {
                    throw BrowserSessionError.mixedContent
                }
                // Once a hop crosses sites, returning to the original site cannot
                // restore stricter cookies for the remainder of this chain.
                crossedSite = crossedSite || schemefulSite(current) != cookieSite
                if let initiator = options.initiator {
                    fetchSite = max(
                        fetchSite,
                        options.opaqueInitiator ? .crossSite : .init(from: initiator, to: current)
                    )
                }
                let metadata = Self.metadata(for: current, site: fetchSite, options: options)
                let cookieContext: CookieContext =
                    crossedSite ? kind.crossSiteContext(for: method) : .sameSite
                guard requestPolicy?.allows(current) ?? true else { throw BrowserSessionError.policyRejected }
                var request = URLRequest(url: current, cachePolicy: cachePolicy)
                request.setValue(
                    automation.userAgentOverride ?? Self.userAgent,
                    forHTTPHeaderField: "User-Agent"
                )
                request.httpShouldHandleCookies = false
                request.setValue(
                    PreferredLanguages.header(for: PreferredLanguages.current),
                    forHTTPHeaderField: "Accept-Language"
                )
                request.setValue(options.destination.accept, forHTTPHeaderField: "Accept")
                if options.destination.isNavigation {
                    request.setValue("1", forHTTPHeaderField: "Upgrade-Insecure-Requests")
                }
                if !opaqueImport, let script {
                    script.apply(
                        to: &request,
                        referrerPolicy: currentReferrer?.policy ?? .strictOriginWhenCrossOrigin
                    )
                    // Foundation can uppercase additional methods. Never send a different
                    // method from the one the caller requested and the server authorized.
                    guard request.httpMethod == method else { throw BrowserSessionError.policyRejected }
                }
                metadata?.apply(to: &request)
                for (name, value) in requestHeaders { request.setValue(value, forHTTPHeaderField: name) }
                let referer = currentReferrer?.header(for: current)
                if let script, let check {
                    preflight = check
                    if standIn == nil, !preflights.allows(check) {
                        hop = inspector?.begin(current, method: "OPTIONS")
                        let response = try await loadPreflight(
                            check,
                            referrer: referer,
                            metadata: metadata,
                            hop: hop
                        )
                        received = response
                        guard requestPolicy?.allows(response) ?? true else {
                            throw BrowserSessionError.policyRejected
                        }
                        try script.checkCORS(response.headers)
                        try preflights.validate(response, for: check)
                        hop?.finish(response)
                        received = nil
                    }
                }
                hop = inspector?.begin(current, method: method)
                try Task.checkCancellation()
                let sendsCredentials =
                    script?.sendsCredentials
                    ?? (!options.credentialless
                        || (!options.opaqueInitiator && !crossedOrigin
                            && HTTPOrigin(current) == clientOrigin))
                try form?.apply(to: &request, target: current, policy: currentReferrer?.policy ?? .noReferrer)
                if let header = referer {
                    request.setValue(header, forHTTPHeaderField: "Referer")
                }
                if sendsCredentials,
                    let header = cookieStore.requestHeader(for: current, context: cookieContext)
                {
                    request.setValue(header, forHTTPHeaderField: "Cookie")
                }
                // Recompute user-agent fields after preflight for each target. Only
                // navigations consult the session cache. Other requests use the
                // originating document's settings, including delegated permissions.
                if let hints {
                    let persisted = kind == .navigation ? clientHints.hints(for: current) : []
                    for (hint, value) in hints.sent(for: current, persisted: persisted) {
                        request.setValue(value, forHTTPHeaderField: hint.rawValue)
                    }
                }
                for (name, value) in automation.extraHTTPHeaders {
                    request.setValue(value, forHTTPHeaderField: name)
                }
                if restartTime != nil || automation.cacheDisabled {
                    request.cachePolicy = .reloadIgnoringLocalCacheData
                }
                if let standIn { StandInProtocol.answer(&request, with: standIn) }
                hop?.prepare(&request)
                // Disabling the cache makes a cache-only request a miss. It
                // must never turn that request into a network load.
                if script?.cacheMode == .onlyIfCached, request.cachePolicy != .returnCacheDataDontLoad {
                    throw URLError(.resourceUnavailable)
                }
                var bodySent: (@Sendable (Int) -> Void)?
                if let bodyProgress = options.bodyProgress {
                    if let length = script?.method.body?.count {
                        bodySent = { bodyProgress(RequestBodyProgress(sent: $0, finished: $0 >= length)) }
                    } else {
                        bodyProgress(RequestBodyProgress(sent: 0, finished: true))
                    }
                }
                let collector = ResponseCollector(
                    limit: max(0, maxBytes),
                    downloadFolder: downloadFolder,
                    savedFilename: savedFilename,
                    transfers: downloadTransfers,
                    hop: hop,
                    streaming: streaming,
                    allowCaching: !automation.cacheDisabled && script?.cacheMode != .noStore,
                    networkHints: hints?.network,
                    timingForDocument: collectTiming,
                    bodySent: bodySent
                )
                let task = session.dataTask(with: request)
                let fetchStart = ContinuousClock.now
                let result = try await collector.load(task)
                let http = result.response
                let awaitingDecision = streaming || result.pending != nil
                var handedOff = false
                defer {
                    if awaitingDecision && !handedOff { collector.cancel(task) }
                }
                try Task.checkCancellation()
                var (fields, cookies) = responseHeaders(http)
                if let filter, let blocker = contentBlocker.withLock({ $0 }) {
                    for (name, value) in blocker.addedFields(
                        for: current,
                        filter,
                        destination: options.destination
                    ) {
                        fields[name, default: []].append(value)
                    }
                }
                // Streaming headers precede URLSession's transaction metrics. HTTP/2 and
                // HTTP/3 prohibit connection-specific fields (RFC 9113 §8.2.2, RFC 9114 §4.2).
                // Check the received fields before filtering or adding local headers.
                let statusProtocol =
                    result.transaction?.networkProtocolName
                    ?? (http.value(forHTTPHeaderField: "Connection") != nil
                        || http.value(forHTTPHeaderField: "Transfer-Encoding") != nil
                        || http.value(forHTTPHeaderField: "Keep-Alive") != nil ? "http/1.1" : nil)
                var response = Response(
                    data: result.data,
                    url: current,
                    status: http.statusCode,
                    mimeType: nil,
                    headers: fields,
                    navigationContext: cookieContext.navigationContext,
                    statusText: Response.reasonPhrase(
                        for: http.statusCode,
                        networkProtocol: statusProtocol
                    )
                )
                if hop?.isRecording == true { received = response }
                guard requestPolicy?.allows(response) ?? true else {
                    throw BrowserSessionError.policyRejected
                }
                if sendsCredentials { receiveCookies(cookies, for: current, context: cookieContext) }
                let hintNavigation =
                    kind == .navigation && hints?.isSecureContext == true
                    && hints?.isWorkerRequest == false
                if hintNavigation && (http.isDownload || response.status == 401 || response.status == 407) {
                    // Clear-Site-Data §3.2 applies to credentialed network responses
                    // even when the response cannot opt in or restart navigation.
                    if result.transaction?.resourceFetchType != .localCache {
                        clientHints.clearIfRequested(by: response)
                    }
                } else if hintNavigation, let hints {
                    let restart = clientHints.update(
                        from: response,
                        sent: request,
                        available: hints.available(for: current)
                    )
                    // Client Hints Infrastructure §4.2 restarts the entire navigation
                    // once. Never replay a POST, even after it redirected to GET.
                    if restart && restartTime == nil && form == nil,
                        session.configuration.requestCachePolicy != .returnCacheDataDontLoad
                    {
                        hop?.finish(received ?? response)
                        restartTime = .now
                        redirectStart = nil
                        redirectEnd = nil
                        current = url
                        currentReferrer = options.referrer
                        crossedSite = cookieSite == nil
                        crossedOrigin = false
                        redirects = 0
                        continue
                    }
                    response.acceptedClientHints = clientHints.hints(for: current)
                } else if response.headers["clear-site-data"] != nil, sendsCredentials, !crossedOrigin,
                    script?.originHeader == nil, hints?.isSecureContext != false,
                    hints?.policy?.isFirstParty != false,
                    let origin = topLevel.flatMap(HTTPOrigin.init),
                    secureContext.flatMap(HTTPOrigin.init) == origin, HTTPOrigin(current) == origin
                {
                    // An embedded origin cannot change its top-level opt-in.
                    clientHints.clearIfRequested(by: response)
                }
                let taoHeaders = fields["timing-allow-origin"] ?? []
                response.timingAllowOrigin = taoHeaders
                response.contentEncoding = fields["content-encoding"]?.first?.lowercased() ?? ""
                response.serverTiming = fields["server-timing"] ?? []
                response.contentLength = fields["content-length"]?.first.flatMap(Int64.init)
                if checkTimingAccess {
                    let sameOriginHop =
                        !crossedOrigin && clientOrigin != nil && HTTPOrigin(current) == clientOrigin
                    let hopAllowed =
                        sameOriginHop
                        || taoHeaders.contains { header in
                            header.split(separator: ",").contains { raw in
                                let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                                return token == "*"
                                    || (clientOrigin != nil && token == clientOrigin!.serialized)
                            }
                        }
                    timingAllowPassed = timingAllowPassed && hopAllowed
                }
                if let script, !opaqueImport {
                    response.headers = try script.exposedHeaders(fields)
                    response.isOpaque = script.isOpaque
                    response.isCORS = !script.isOpaque && script.originHeader != nil
                }
                let isRedirectStatus = [301, 302, 303, 307, 308].contains(http.statusCode)
                let hasLocationHeader = http.value(forHTTPHeaderField: "Location") != nil
                if isRedirectStatus && hasLocationHeader {
                    switch options.redirectMode {
                    case .error:
                        throw BrowserSessionError.redirectDisallowed
                    case .manual:
                        response = response.withData(Data())
                        response.isOpaqueRedirect = true
                        response.headers = [:]
                        response.redirected = false
                        response.crossedOrigin = crossedOrigin
                        response.referrer = referer
                        if checkTimingAccess {
                            response.timingRequestURL = url
                            response.timingAllowPassed = timingAllowPassed
                        }
                        if (collectTiming && !awaitingDecision) || (script != nil && !opaqueImport) {
                            response.navigationTiming = NavigationFetchTiming(
                                restart: restartTime,
                                redirectStart: crossedOrigin ? nil : redirectStart,
                                redirectEnd: crossedOrigin ? nil : redirectEnd,
                                redirectCount: crossedOrigin ? 0 : redirects,
                                fetchStart: fetchStart,
                                result: result
                            )
                        }
                        if awaitingDecision {
                            try Task.checkCancellation()
                            try collector.accept(
                                received ?? response,
                                pending: result.pending,
                                makeTiming: nil
                            )
                            handedOff = true
                            response.download = result.pending?.download
                        } else {
                            hop?.finish(received ?? response)
                        }
                        return Transfer(response: response, task: task, collector: collector)
                    case .follow:
                        break
                    }
                }
                guard let redirected = redirectURL(from: http, relativeTo: current) else {
                    response.redirected = redirects > 0
                    response.crossedOrigin = crossedOrigin
                    response.referrer = referer
                    if checkTimingAccess {
                        response.timingRequestURL = url
                        response.timingAllowPassed = timingAllowPassed
                    }
                    if (collectTiming && !awaitingDecision) || (script != nil && !opaqueImport) {
                        response.navigationTiming = NavigationFetchTiming(
                            restart: restartTime,
                            redirectStart: crossedOrigin ? nil : redirectStart,
                            redirectEnd: crossedOrigin ? nil : redirectEnd,
                            redirectCount: crossedOrigin ? 0 : redirects,
                            fetchStart: fetchStart,
                            result: result
                        )
                    }
                    if awaitingDecision {
                        // Hand off only after policy and cookie processing. The collector
                        // owns the inspector hop until the body finishes or is cancelled.
                        try Task.checkCancellation()
                        let makeTiming: (@Sendable (ResponseCollector.Received) -> NavigationFetchTiming)? =
                            if collectTiming && script != nil && !opaqueImport {
                                {
                                    [
                                        restartTime,
                                        redirectStart = crossedOrigin ? nil : redirectStart,
                                        redirectEnd = crossedOrigin ? nil : redirectEnd,
                                        redirectCount = crossedOrigin ? 0 : redirects,
                                        fetchStart
                                    ] final in
                                    NavigationFetchTiming(
                                        restart: restartTime,
                                        redirectStart: redirectStart,
                                        redirectEnd: redirectEnd,
                                        redirectCount: redirectCount,
                                        fetchStart: fetchStart,
                                        result: final
                                    )
                                }
                            } else {
                                nil
                            }
                        try collector.accept(
                            received ?? response,
                            pending: result.pending,
                            makeTiming: makeTiming
                        )
                        handedOff = true
                        response.download = result.pending?.download
                    } else {
                        hop?.finish(received ?? response)
                    }
                    return Transfer(response: response, task: task, collector: collector)
                }
                redirects += 1
                if redirectStart == nil { redirectStart = fetchStart }
                redirectEnd = result.responseEnd
                if (method == "POST" && [301, 302].contains(response.status))
                    || (response.status == 303 && method != "GET" && method != "HEAD")
                {
                    script?.convertToGET()
                    form?.post = nil
                }
                form?.redirect(from: current, to: redirected)
                if let policy = response.referrerPolicy { currentReferrer?.policy = policy }
                guard redirects <= Self.maximumRedirects else { throw BrowserSessionError.tooManyRedirects }
                crossedOrigin = crossedOrigin || HTTPOrigin(current) != HTTPOrigin(redirected)
                hop?.finish(received ?? response)
                current = redirected
            } catch {
                if let preflight { preflights.remove(preflight) }
                (hop ?? inspector?.begin(current, method: method))?.fail(error, response: received)
                throw error
            }
        }
    }

    /// Only the OPTIONS response head matters. Never follow redirects or wait
    /// for a preflight body, and keep Set-Cookie out of the session.
    private func loadPreflight(
        _ preflight: CORSPreflight,
        referrer: String?,
        metadata: FetchMetadata?,
        hop: NetworkLog.Hop?
    ) async throws -> Response {
        var request = preflight.request(referrer: referrer)
        metadata?.apply(to: &request)
        if let userAgent = automation.userAgentOverride {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        for (name, value) in automation.extraHTTPHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }
        hop?.prepare(&request)
        let collector = ResponseCollector(
            limit: .max,
            downloadFolder: nil,
            transfers: downloadTransfers,
            hop: hop,
            streaming: true
        )
        let task = session.dataTask(with: request)
        let http = try await collector.load(task).response
        defer { collector.cancel(task) }
        try Task.checkCancellation()
        return Response(
            data: Data(),
            url: preflight.key.url,
            status: http.statusCode,
            mimeType: nil,
            headers: responseHeaders(http).fields
        )
    }

    public func documentCookie(for url: URL) -> String {
        cookieStore.documentCookie(for: url)
    }

    /// Produces a copy suitable for synchronous JavaScript host access.
    public func cookieView(for url: URL) -> CookieView {
        CookieView(store: &cookieStore, url: url)
    }

    /// Applies a `document.cookie` assignment. `HttpOnly` assignments are ignored.
    public func setDocumentCookie(_ value: String, for url: URL) {
        updateCookies { $0.set(value, for: url, from: .script) }
    }

    /// Returns all non-expired, non-`HttpOnly` cookies matching `url`.
    public func scriptCookies(for url: URL) -> [StoredCookieInfo] {
        cookieStore.scriptCookies(for: url)
    }

    /// Sets or expires a cookie using Cookie Store API validation rules.
    @discardableResult
    public func setScriptCookie(
        name: String,
        value: String,
        domain: String? = nil,
        path: String = "/",
        expires: Date? = nil,
        sameSite: String = "strict",
        partitioned: Bool = false,
        for url: URL
    ) throws -> ScriptCookieMutation {
        try updateCookies {
            try $0.setScriptCookie(
                name: name,
                value: value,
                domain: domain,
                path: path,
                expires: expires,
                sameSite: sameSite,
                partitioned: partitioned,
                for: url
            )
        }
    }

    /// Deletes a matching non-`HttpOnly` cookie and returns its info if one was removed.
    @discardableResult
    public func deleteScriptCookie(
        name: String,
        domain: String? = nil,
        path: String = "/",
        for url: URL
    ) throws -> StoredCookieInfo? {
        try updateCookies { try $0.deleteScriptCookie(name: name, domain: domain, path: path, for: url) }
    }

    /// Replays ordered script cookie writes against this session.
    public func applyScriptCookieWrites(_ writes: [ScriptCookieWrite], for url: URL) {
        guard !writes.isEmpty else { return }
        updateCookies { store in
            for write in writes {
                switch write {
                case .documentCookie(let raw):
                    store.set(raw, for: url, from: .script)
                case .set(
                    let name,
                    let value,
                    let domain,
                    let path,
                    let expires,
                    let sameSite,
                    let partitioned
                ):
                    _ = try? store.setScriptCookie(
                        name: name,
                        value: value,
                        domain: domain,
                        path: path,
                        expires: expires,
                        sameSite: sameSite,
                        partitioned: partitioned,
                        for: url
                    )
                case .delete(let name, let domain, let path):
                    _ = try? store.deleteScriptCookie(name: name, domain: domain, path: path, for: url)
                }
            }
        }
    }

    private func receiveCookies(_ fields: [String], for url: URL, context: CookieContext) {
        guard !fields.isEmpty else { return }
        updateCookies { $0.receive(fields, for: url, context: context) }
    }

    func updateCookies<Result>(_ change: (inout CookieStore) throws -> Result) rethrows -> Result {
        defer { persistCookies() }
        return try change(&cookieStore)
    }

    private func persistCookies() {
        guard let writeCookies else { return }
        let snapshot = cookieStore.persistentCookies()
        if snapshot != savedCookies, writeCookies(snapshot) {
            savedCookies = snapshot
        }
    }

    private func redirectURL(from response: HTTPURLResponse, relativeTo url: URL) -> URL? {
        guard [301, 302, 303, 307, 308].contains(response.statusCode),
            let location = response.value(forHTTPHeaderField: "Location")
        else { return nil }
        guard let resolved = URL(string: location, relativeTo: url)?.absoluteURL else { return nil }
        guard !location.contains("#"), let fragment = url.fragment(percentEncoded: false) else {
            return resolved
        }
        var components = URLComponents(url: resolved, resolvingAgainstBaseURL: false)
        components?.fragment = fragment
        return components?.url ?? resolved
    }
}

extension URL {
    fileprivate var isHTTP: Bool { hasScheme(.http, .https) }
}

private enum RequestKind {
    case navigation
    case subresource

    func crossSiteContext(for method: String) -> CookieContext {
        self == .navigation
            ? .crossSiteNavigation(safe: method == "GET" || method == "HEAD") : .crossSiteSubresource
    }
}

enum CookieSource: Hashable {
    case network(CookieContext)
    case script
}
enum SameSite: String, Codable, Sendable {
    case strict, lax, none
}

enum CookieContext: Hashable {
    case sameSite
    case crossSiteNavigation(safe: Bool)
    case crossSiteSubresource

    var navigationContext: NavigationContext {
        self == .sameSite ? .sameSite : .crossSite
    }

    func allows(_ attribute: SameSite) -> Bool {
        switch attribute {
        case .none: true
        case .strict: self == .sameSite
        case .lax: self == .sameSite || self == .crossSiteNavigation(safe: true)
        }
    }
}

package struct Cookie: Codable, Equatable, Sendable {
    let name: String
    let value: String
    let domain: String
    let hostOnly: Bool
    let path: String
    /// Seconds since the Unix epoch, preserving the Cookie Store API's subsecond expiry.
    let expiryTime: TimeInterval?
    let secure: Bool
    let httpOnly: Bool
    let sameSite: SameSite
    let partitioned: Bool
    let creationOrder: UInt64

    var expires: Date? { expiryTime.map(Date.init(timeIntervalSince1970:)) }

    func expired(now: Date = .now) -> Bool { expires.map { $0 <= now } ?? false }

    func matches(_ lookup: CookieLookup) -> Bool {
        guard domainMatches(lookup.host, domain), !hostOnly || lookup.host == domain,
            pathMatches(lookup.path, path), !secure || lookup.secure
        else { return false }
        switch lookup.source {
        case .script: return !httpOnly
        case .network(let context): return context.allows(sameSite)
        }
    }

    func asStoredCookieInfo() -> StoredCookieInfo {
        StoredCookieInfo(
            name: name,
            value: value,
            domain: hostOnly ? nil : domain,
            path: path,
            expires: expires,
            secure: secure,
            sameSite: sameSite.rawValue,
            partitioned: partitioned
        )
    }
}

struct CookieStore: Sendable {
    var entries: [Cookie] = []
    var nextCreationOrder: UInt64 = 0
    // Reuse repeated document reads without retaining the path of every visited resource.
    var lastLookup: CachedCookieValue?

    init(restoring cookies: [Cookie]) {
        entries = cookies
        entries = persistentCookies()
        if let newest = entries.map(\.creationOrder).max() {
            nextCreationOrder = newest &+ 1
        }
    }

    func persistentCookies() -> [Cookie] {
        let now = Date.now
        return entries.filter { $0.expiryTime != nil && !$0.expired(now: now) }
    }

    mutating func receive(_ fields: [String], for url: URL, context: CookieContext) {
        for field in fields {
            for cookie in splitCombinedSetCookie(field) { set(cookie, for: url, from: .network(context)) }
        }
    }

    mutating func set(_ raw: String, for url: URL, from source: CookieSource) {
        if removeExpired() { lastLookup = nil }
        guard url.isHTTP, let parsed = ParsedCookie(raw), let host = url.host?.lowercased()
        else { return }
        let domain: String
        let hostOnly: Bool
        if let requested = parsed.domain?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased(), !requested.isEmpty
        {
            guard domainMatches(host, requested) else { return }
            if PublicSuffixRules.isPublicSuffix(requested) {
                // RFC 6265bis turns a public-suffix domain equal to the host
                // into a host-only cookie, and rejects it for child hosts.
                guard host == requested else { return }
                domain = host
                hostOnly = true
            } else {
                domain = requested
                hostOnly = false
            }
        } else {
            domain = host
            hostOnly = true
        }
        let path = parsed.path.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? defaultPath(for: url)
        let isHTTPS = url.hasScheme(.https)
        guard !parsed.secure || isHTTPS, parsed.sameSite != .none || parsed.secure,
            parsed.acceptsPrefix(hostOnly: hostOnly, resolvedPath: path)
        else { return }

        // RFC 6265bis §5.7 compares paths in one direction. A more specific
        // insecure cookie could otherwise take precedence over a secure one.
        if !isHTTPS
            && entries.contains(where: { existing in
                existing.secure && existing.name == parsed.name
                    && (domainMatches(existing.domain, domain) || domainMatches(domain, existing.domain))
                    && pathMatches(path, existing.path)
            })
        {
            return
        }
        let existing = entries.firstIndex { $0.name == parsed.name && $0.domain == domain && $0.path == path }
        switch source {
        case .script:
            guard !parsed.httpOnly else { return }
            if let existing, entries[existing].httpOnly { return }
        case .network(.crossSiteSubresource):
            guard parsed.sameSite == .none else { return }
        case .network:
            break
        }
        let expiry =
            parsed.maxAge.map { $0 <= 0 ? Date.distantPast : Date.now.addingTimeInterval(TimeInterval($0)) }
            ?? parsed.expires
        lastLookup = nil
        if expiry.map({ $0 <= .now }) == true {
            if let existing { entries.remove(at: existing) }
            return
        }
        let creationOrder: UInt64
        if let existing {
            creationOrder = entries[existing].creationOrder
            entries.remove(at: existing)
        } else {
            creationOrder = nextCreationOrder
            nextCreationOrder &+= 1
        }
        entries.append(
            Cookie(
                name: parsed.name,
                value: parsed.value,
                domain: domain,
                hostOnly: hostOnly,
                path: path,
                expiryTime: expiry?.timeIntervalSince1970,
                secure: parsed.secure,
                httpOnly: parsed.httpOnly,
                sameSite: parsed.sameSite,
                partitioned: false,
                creationOrder: creationOrder
            )
        )
    }

    mutating func scriptCookies(for url: URL) -> [StoredCookieInfo] {
        guard !entries.isEmpty, let key = CookieLookup(url: url, source: .script) else { return [] }
        let now = Date.now
        if removeExpired(now) { lastLookup = nil }
        return entries.filter { $0.matches(key) }
            .sorted {
                if $0.path.count == $1.path.count {
                    return $0.creationOrder < $1.creationOrder
                }
                return $0.path.count > $1.path.count
            }
            .map { $0.asStoredCookieInfo() }
    }

    mutating func setScriptCookie(
        name: String,
        value: String,
        domain: String?,
        path: String,
        expires: Date?,
        sameSite: String,
        partitioned: Bool,
        for url: URL
    ) throws -> ScriptCookieMutation {
        let now = Date.now
        if removeExpired(now) { lastLookup = nil }
        guard url.isHTTP, let host = url.host?.lowercased(), !host.isEmpty else {
            throw ScriptCookieError.validation("CookieStore requires an HTTP(S) URL")
        }
        guard url.hasScheme(.https) else {
            throw ScriptCookieError.validation("CookieStore requires a secure HTTPS URL")
        }
        try Self.validateScriptNameAndValue(name: name, value: value)
        guard let parsedSameSite = SameSite(rawValue: sameSite) else {
            throw ScriptCookieError.validation("Invalid sameSite value '\(sameSite)'")
        }
        let resolvedPath = try Self.validateScriptPath(path)
        let (resolvedDomain, hostOnly) = try Self.resolveScriptDomain(domain, host: host)
        try Self.validateScriptPrefix(name: name, hostOnly: hostOnly, path: resolvedPath)

        let existing = entries.firstIndex {
            $0.name == name && $0.domain == resolvedDomain && $0.path == resolvedPath
        }
        if let existing, entries[existing].httpOnly {
            return ScriptCookieMutation()
        }
        if let expires, expires <= now {
            guard let existing else { return ScriptCookieMutation() }
            let removed = entries.remove(at: existing)
            lastLookup = nil
            return ScriptCookieMutation(deleted: [removed.asStoredCookieInfo()])
        }
        let creationOrder: UInt64
        let previous: Cookie?
        if let existing {
            previous = entries[existing]
            creationOrder = entries[existing].creationOrder
            entries.remove(at: existing)
        } else {
            previous = nil
            creationOrder = nextCreationOrder
            nextCreationOrder &+= 1
        }
        let created = Cookie(
            name: name,
            value: value,
            domain: resolvedDomain,
            hostOnly: hostOnly,
            path: resolvedPath,
            expiryTime: expires?.timeIntervalSince1970,
            secure: true,
            httpOnly: false,
            sameSite: parsedSameSite,
            partitioned: partitioned,
            creationOrder: creationOrder
        )
        entries.append(created)
        lastLookup = nil
        if let previous, Self.sameVisibleCookie(previous, created) {
            return ScriptCookieMutation()
        }
        return ScriptCookieMutation(changed: [created.asStoredCookieInfo()])
    }

    mutating func deleteScriptCookie(
        name: String,
        domain: String?,
        path: String,
        for url: URL
    ) throws -> StoredCookieInfo? {
        let now = Date.now
        if removeExpired(now) { lastLookup = nil }
        guard url.isHTTP, let host = url.host?.lowercased(), !host.isEmpty else {
            throw ScriptCookieError.validation("CookieStore requires an HTTP(S) URL")
        }
        try Self.validateScriptName(name)
        let resolvedPath = try Self.validateScriptPath(path)
        let (resolvedDomain, hostOnly) = try Self.resolveScriptDomain(domain, host: host)
        try Self.validateScriptPrefix(name: name, hostOnly: hostOnly, path: resolvedPath)
        guard
            let existing = entries.firstIndex(where: {
                $0.name == name && $0.domain == resolvedDomain && $0.path == resolvedPath
            }),
            !entries[existing].httpOnly
        else { return nil }
        let removed = entries.remove(at: existing)
        lastLookup = nil
        return removed.asStoredCookieInfo()
    }

    private static func isControlOrSemicolon(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value <= 0x1F || scalar.value == 0x7F || scalar == ";"
    }

    private static func isASCIIWhitespace(_ char: Character) -> Bool {
        char == " " || char == "\t"
    }

    private static func validateScriptName(_ name: String) throws {
        if name.unicodeScalars.contains(where: { isControlOrSemicolon($0) || $0 == "=" }) {
            throw ScriptCookieError.validation("Cookie name contains invalid characters")
        }
        if let first = name.first, isASCIIWhitespace(first) {
            throw ScriptCookieError.validation("Cookie name cannot start with whitespace")
        }
        if let last = name.last, isASCIIWhitespace(last) {
            throw ScriptCookieError.validation("Cookie name cannot end with whitespace")
        }
    }

    private static func validateScriptNameAndValue(name: String, value: String) throws {
        try validateScriptName(name)
        if value.unicodeScalars.contains(where: isControlOrSemicolon) {
            throw ScriptCookieError.validation("Cookie value contains invalid characters")
        }
        if let first = value.first, isASCIIWhitespace(first) {
            throw ScriptCookieError.validation("Cookie value cannot start with whitespace")
        }
        if let last = value.last, isASCIIWhitespace(last) {
            throw ScriptCookieError.validation("Cookie value cannot end with whitespace")
        }
        if name.isEmpty && value.isEmpty {
            throw ScriptCookieError.validation("Cookie name and value cannot both be empty")
        }
        if name.isEmpty && value.contains("=") {
            throw ScriptCookieError.validation("Unnamed cookie value cannot contain '='")
        }
        // RFC 6265bis §5.6 limits the combined name and value octets to 4096 bytes.
        guard name.utf8.count + value.utf8.count <= 4096 else {
            throw ScriptCookieError.validation("Cookie name and value exceed maximum size")
        }
    }

    private static func validateScriptPath(_ path: String) throws -> String {
        let effective = path.isEmpty ? "/" : path
        guard effective.hasPrefix("/") else {
            throw ScriptCookieError.validation("Cookie path must start with '/'")
        }
        if effective.unicodeScalars.contains(where: isControlOrSemicolon) {
            throw ScriptCookieError.validation("Cookie path contains invalid characters")
        }
        return effective
    }

    private static func resolveScriptDomain(_ domain: String?, host: String) throws -> (String, Bool) {
        guard let domain else { return (host, true) }
        let normalized = domain.lowercased()
        guard !normalized.isEmpty else {
            throw ScriptCookieError.validation("Cookie domain cannot be empty")
        }
        guard !normalized.hasPrefix("."), !normalized.hasSuffix(".") else {
            throw ScriptCookieError.validation("Cookie domain cannot start or end with '.'")
        }
        if normalized.unicodeScalars.contains(where: { isControlOrSemicolon($0) || $0 == " " || $0 == "\t" })
        {
            throw ScriptCookieError.validation("Cookie domain contains invalid characters")
        }
        guard !PublicSuffixRules.isIPAddress(normalized) else {
            throw ScriptCookieError.validation("Cookie domain cannot be an IP address")
        }
        guard domainMatches(host, normalized) else {
            throw ScriptCookieError.validation("Cookie domain must domain-match the document host")
        }
        if PublicSuffixRules.isPublicSuffix(normalized) {
            guard host == normalized else {
                throw ScriptCookieError.validation("Cookie domain cannot be a public suffix")
            }
            return (host, true)
        }
        return (normalized, false)
    }

    private static func validateScriptPrefix(name: String, hostOnly: Bool, path: String) throws {
        let lower = name.lowercased()
        if lower.hasPrefix("__http-") || lower.hasPrefix("__host-http-") {
            throw ScriptCookieError.validation("HttpOnly cookie prefixes cannot be set by script")
        }
        if lower.hasPrefix("__host-") {
            guard hostOnly else {
                throw ScriptCookieError.validation("Cookies with '__Host-' prefix must not specify a domain")
            }
            guard path == "/" else {
                throw ScriptCookieError.validation("Cookies with '__Host-' prefix must have path '/'")
            }
        }
    }

    private static func sameVisibleCookie(_ lhs: Cookie, _ rhs: Cookie) -> Bool {
        func roundedMS(_ date: Date?) -> Int64? {
            date.map { Int64(($0.timeIntervalSince1970 * 1000.0).rounded()) }
        }
        return lhs.name == rhs.name && lhs.value == rhs.value && lhs.domain == rhs.domain
            && lhs.hostOnly == rhs.hostOnly && lhs.path == rhs.path && lhs.secure == rhs.secure
            && lhs.sameSite == rhs.sameSite && lhs.partitioned == rhs.partitioned
            && roundedMS(lhs.expires) == roundedMS(rhs.expires)
    }

    mutating func requestHeader(for url: URL, context: CookieContext) -> String? {
        let value = lookup(for: url, source: .network(context))
        return value.isEmpty ? nil : value
    }

    mutating func documentCookie(for url: URL) -> String {
        lookup(for: url, source: .script)
    }

    private mutating func lookup(for url: URL, source: CookieSource) -> String {
        guard !entries.isEmpty, let key = CookieLookup(url: url, source: source) else { return "" }
        let now = Date.now
        if let lastLookup, lastLookup.key == key, lastLookup.isValid(at: now) { return lastLookup.value }
        if removeExpired(now) { lastLookup = nil }
        let applicable = entries.filter { $0.matches(key) }.sorted {
            if source == .script || $0.path.count == $1.path.count {
                return $0.creationOrder < $1.creationOrder
            }
            return $0.path.count > $1.path.count
        }
        let value = applicable.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        lastLookup = CachedCookieValue(
            key: key,
            value: value,
            expires: applicable.lazy.compactMap(\.expires).min()
        )
        return value
    }

    mutating func removeExpired(_ now: Date = .now) -> Bool {
        let oldCount = entries.count
        entries.removeAll { $0.expired(now: now) }
        return entries.count != oldCount
    }
}

struct CookieLookup: Equatable, Sendable {
    let secure: Bool
    let host: String
    let path: String
    let source: CookieSource

    init?(url: URL, source: CookieSource) {
        guard url.isHTTP, let host = url.host else { return nil }
        secure = url.hasScheme(.https)
        self.host = host.lowercased()
        let path = url.path
        self.path = path.isEmpty ? "/" : path
        self.source = source
    }
}

struct CachedCookieValue: Sendable {
    let key: CookieLookup
    let value: String
    let expires: Date?

    func isValid(at now: Date) -> Bool { expires.map { $0 > now } ?? true }
}

private struct ParsedCookie {
    let name: String
    let value: String
    var domain: String?
    var path: String?
    var expires: Date?
    var maxAge: Int64?
    var secure = false
    var httpOnly = false
    var sameSite: SameSite = .lax

    func acceptsPrefix(hostOnly: Bool, resolvedPath: String) -> Bool {
        let prefix = name.lowercased()
        let host = prefix.hasPrefix("__host-")
        let http = prefix.hasPrefix("__http-") || prefix.hasPrefix("__host-http-")
        guard host || http || prefix.hasPrefix("__secure-") else { return true }
        // Script writes may never set HttpOnly, including prefixed cookies.
        return secure && (!http || httpOnly) && (!host || (hostOnly && path != nil && resolvedPath == "/"))
    }

    init?(_ raw: String) {
        let parts = raw.split(separator: ";", omittingEmptySubsequences: false)
        guard let first = parts.first, let equal = first.firstIndex(of: "=") else { return nil }
        let name = first[..<equal].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !name.contains(where: { $0.isWhitespace || $0 == ";" || $0 == "," || $0 == "=" })
        else { return nil }
        self.name = name
        value = String(first[first.index(after: equal)...]).trimmingCharacters(in: .whitespaces)
        // RFC 6265bis §5.6 measures the name and value without the separator or attributes.
        guard name.utf8.count + value.utf8.count <= 4096 else { return nil }
        for part in parts.dropFirst() {
            let text = part.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            let pair = text.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = pair[0].trimmingCharacters(in: .whitespaces).lowercased()
            let attribute = pair.count == 2 ? String(pair[1]).trimmingCharacters(in: .whitespaces) : ""
            switch key {
            case "domain": domain = attribute
            case "path": path = attribute
            case "expires": expires = parseHTTPDate(attribute)
            case "max-age": maxAge = Int64(attribute)
            case "secure": secure = true
            case "httponly": httpOnly = true
            case "samesite":
                sameSite =
                    switch attribute.lowercased() {
                    case "strict": .strict
                    case "none": .none
                    default: .lax
                    }
            default: continue
            }
        }
    }
}

func domainMatches(_ host: String, _ domain: String) -> Bool {
    host == domain || (!PublicSuffixRules.isIPAddress(host) && host.hasSuffix("." + domain))
}

func pathMatches(_ requested: String, _ cookie: String) -> Bool {
    if requested == cookie { return true }
    guard requested.hasPrefix(cookie) else { return false }
    return cookie.hasSuffix("/") || requested.dropFirst(cookie.count).first == "/"
}

func defaultPath(for url: URL) -> String {
    let path = url.path
    guard path.hasPrefix("/"), path.count > 1, let slash = path.lastIndex(of: "/"), slash != path.startIndex
    else { return "/" }
    return String(path[..<slash])
}

func schemefulSite(_ url: URL) -> String? {
    guard let scheme = url.scheme?.lowercased(), let domain = url.siteDomain else { return nil }
    return scheme + "://" + domain
}

extension URL {
    /// The schemeless site used by Fetch's cross-origin resource policy.
    /// Cookie checks additionally require a matching scheme.
    package var siteDomain: String? {
        guard let host = host?.lowercased(), !host.isEmpty else { return nil }
        return PublicSuffixRules.registrableDomain(for: host) ?? host
    }
}

func parseHTTPDate(_ text: String) -> Date? {
    for format in [
        "EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy",
    ] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = format
        if let date = formatter.date(from: text) { return date }
    }
    return nil
}

func responseHeaders(_ response: HTTPURLResponse) -> (fields: [String: [String]], cookies: [String]) {
    var fields = response.allHeaderFields.reduce(into: [String: [String]]()) { headers, field in
        let name = String(describing: field.key).lowercased()
        let values = field.value as? [String] ?? [String(describing: field.value)]
        headers[name, default: []].append(contentsOf: values)
    }
    let cookies = fields.removeValue(forKey: "set-cookie") ?? []
    fields.removeValue(forKey: "set-cookie2")
    return (fields, cookies)
}

/// A proxy may combine headers. A comma separates cookies only when it starts
/// another `name=value`; this preserves the comma within an Expires date.
private func splitCombinedSetCookie(_ text: String) -> [String] {
    var result: [String] = []
    var start = text.startIndex
    var index = text.startIndex
    while index < text.endIndex {
        guard text[index] == "," else {
            index = text.index(after: index)
            continue
        }
        var next = text.index(after: index)
        while next < text.endIndex && text[next].isWhitespace { next = text.index(after: next) }
        let end = text[next...].firstIndex(where: { $0 == ";" || $0 == "," }) ?? text.endIndex
        guard text[next..<end].contains("=") else {
            index = text.index(after: index)
            continue
        }
        result.append(String(text[start..<index]).trimmingCharacters(in: .whitespaces))
        start = next
        index = next
    }
    result.append(String(text[start...]).trimmingCharacters(in: .whitespaces))
    return result.filter { !$0.isEmpty }
}

/// Clear Site Data §3.2 only processes network responses. Filter the cached
/// copy on read, before URLSession can merge it with a 304 or deliver a
/// streaming head. Transaction metrics arrive too late for those responses.
private final class SessionCache: URLCache, @unchecked Sendable {
    private let backing: URLCache

    init(_ backing: URLCache) {
        self.backing = backing
        super.init(memoryCapacity: backing.memoryCapacity, diskCapacity: 0, diskPath: nil)
    }

    override func storeCachedResponse(_ response: CachedURLResponse, for task: URLSessionDataTask) {
        backing.storeCachedResponse(response, for: task)
    }

    override func removeCachedResponse(for task: URLSessionDataTask) {
        backing.removeCachedResponse(for: task)
    }

    override func getCachedResponse(
        for task: URLSessionDataTask,
        completionHandler: @escaping @Sendable (CachedURLResponse?) -> Void
    ) {
        backing.getCachedResponse(for: task) { cached in
            guard let cached, let http = cached.response as? HTTPURLResponse, let url = http.url,
                let clear = http.value(forHTTPHeaderField: "Clear-Site-Data"),
                ClientHintStore.requestsClear([clear]),
                let fields = http.allHeaderFields as? [String: String]
            else { return completionHandler(cached) }
            // The clear also invalidates negotiation from that same response.
            let filtered = fields.filter {
                !["clear-site-data", "accept-ch", "critical-ch"].contains($0.key.lowercased())
            }
            guard
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: http.statusCode,
                    httpVersion: nil,
                    headerFields: filtered
                )
            else { return completionHandler(nil) }
            completionHandler(
                CachedURLResponse(
                    response: response,
                    data: cached.data,
                    userInfo: cached.userInfo,
                    storagePolicy: cached.storagePolicy
                )
            )
        }
    }
}
