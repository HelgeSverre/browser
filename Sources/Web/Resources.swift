import Foundation
import JavaScript
import Networking
import Synchronization

/// Image aliases share a transfer only when they request the same variant.
struct ImageResource<Address: Hashable & Sendable>: Hashable, Sendable {
    let address: Address
    let width: Int?

    init(_ address: Address, width: Int? = nil) {
        self.address = address
        self.width = width
    }

    func resolved(to url: URL) -> ImageResource<URL> { ImageResource<URL>(url, width: width) }
}

extension ImageResource: Comparable where Address == String {
    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.address != rhs.address { return lhs.address < rhs.address }
        return (lhs.width ?? -1) < (rhs.width ?? -1)
    }
}

struct HTTPStatusError: Error {
    let response: Response
}

struct Resources: Sendable {
    var base: URL
    let session: BrowserSession
    var modulePreloads: ModulePreloads.Transfers?
    private let network: DocumentNetwork?

    var clientHints: ClientHintContext? { network?.clientHints }

    func negotiatedImageWidth(_ width: Int?, for url: URL) -> Int? {
        // Keep distinct variants when a redirect could reach an eligible
        // origin. BrowserSession checks the actual destination on every hop.
        guard let width, let hints = clientHints, hints.isSecureContext,
            url.hasScheme(.http, .https),
            let scheme = url.scheme?.lowercased(),
            hints.requested.contains(where: {
                ($0 == .width || $0 == .legacyWidth) && hints.policy?.allowsAnyOrigin($0) != false
            })
        else { return nil }
        return width
    }

    init(base: URL, session: BrowserSession, network: DocumentNetwork? = nil) {
        self.network = network
        self.base = base
        self.session = session
    }

    static func resolve(_ reference: String, relativeTo base: URL) -> URL? {
        reference.prefix(5).lowercased() == "data:"
            ? dataURL(reference) : URLRecord.resolve(reference, relativeTo: base)
    }

    /// Foundation escapes '%' again if an opaque URL also contains a space.
    /// Preserve existing escapes so data bytes are decoded exactly once.
    static func dataURL(_ reference: String) -> URL? {
        let allowed = CharacterSet.urlQueryAllowed.union(CharacterSet(charactersIn: "%#"))
        guard let encoded = reference.addingPercentEncoding(withAllowedCharacters: allowed) else {
            return nil
        }
        return URL(string: encoded, encodingInvalidCharacters: false)
    }

    func fetch(_ references: Set<String>, using request: @escaping @Sendable (URL) async throws -> Response)
        async throws -> [String: Response]
    {
        try await fetch(references, resolving: { Self.resolve($0, relativeTo: base) }, using: request)
    }

    func fetchImages(
        _ references: Set<ImageResource<String>>,
        policy: ScriptPolicy
    ) async throws -> (
        files: [ImageResource<String>: Response],
        failed: [ImageResource<String>: Response],
        blocked: Set<ImageResource<String>>,
        rejections: [CSPResourceRejection]
    ) {
        func resolve(_ source: ImageResource<String>) -> ImageResource<URL>? {
            Self.resolve(source.address, relativeTo: base).map(source.resolved)
        }
        let blocked = Mutex<Set<ImageResource<URL>>>([])
        let rejections = Mutex<[CSPResourceRejection]>([])
        let failed = Mutex<[ImageResource<URL>: Response]>([:])
        let files = try await fetch(references, resolving: resolve) { [self] (target: ImageResource<URL>) in
            do {
                return try await image(target.address, policy: policy, imageWidth: target.width)
            } catch let rejection as CSPResourceRejection {
                rejections.withLock { $0.append(rejection) }
                throw rejection
            } catch let error as ContentBlocked {
                blocked.withLock { _ = $0.insert(target) }
                throw error
            } catch let error as HTTPStatusError {
                failed.withLock { $0[target] = error.response }
                throw error
            }
        }
        let targets = blocked.withLock { $0 }
        let failures = failed.withLock { $0 }
        var failedBySource: [ImageResource<String>: Response] = [:]
        for reference in references {
            if let target = resolve(reference), let response = failures[target] {
                failedBySource[reference] = response
            }
        }
        return (
            files, failedBySource, references.filter { resolve($0).map(targets.contains) == true },
            rejections.withLock { $0 }
        )
    }

    private func fetch<Reference: Hashable & Comparable, Target: Hashable & Sendable>(
        _ references: Set<Reference>,
        resolving resolve: (Reference) -> Target?,
        using request: @escaping @Sendable (Target) async throws -> Response
    ) async throws -> [Reference: Response] {
        try Task.checkCancellation()
        var pending: [Target: [Reference]] = [:]
        var urls: [Target] = []
        for reference in references.sorted() {
            guard let target = resolve(reference) else { continue }
            if pending[target] == nil {
                urls.append(target)
            }
            pending[target, default: []].append(reference)
        }

        var result: [Reference: Response] = [:]
        try await withThrowingTaskGroup(of: (Target, Response?).self) { group in
            var next = urls.makeIterator()
            var available = session.requestConcurrency
            while true {
                while available > 0, let url = next.next() {
                    group.addTask { (url, try? await request(url)) }
                    available -= 1
                }
                guard let (url, response) = try await group.next() else { break }
                try Task.checkCancellation()
                available += 1
                guard let response else { continue }
                for reference in pending[url] ?? [] { result[reference] = response }
            }
        }
        try Task.checkCancellation()
        return result
    }

    func font(
        _ target: URL,
        policy: ScriptPolicy,
        credentials: ScriptCredentials?,
        referrer: (source: URL, policy: ReferrerPolicy),
        integrity: String = ""
    ) async throws -> Response {
        try await linkedResource(
            target,
            kind: .font,
            destination: .font,
            boundary: policy.fontRequestPolicy(cors: credentials != nil),
            credentials: credentials,
            referrer: referrer,
            integrity: integrity,
            hints: policy.network?.clientHints
        )
    }

    func styleSheet(
        _ request: StyleSheetRequest,
        policy: ScriptPolicy,
        blob: BlobURLStore.Blob? = nil
    ) async throws -> Response {
        let target = request.url
        if target.hasScheme(.blob) {
            let inspector = network?.source(.styleSheet, from: request.referrer)
            let hop = inspector?.begin(target)
            guard let resolved = blob ?? policy.blobURLs.resolve(target.absoluteString),
                let response = resolved.response(url: target, range: nil),
                policy.allowsResolvedBlobStyleSheet(target, nonce: request.nonce)
            else {
                let error = BrowserSessionError.policyRejected
                hop?.fail(error)
                throw error
            }
            try response.verifyScriptIntegrity(request.integrity, from: base)
            hop?.finish(response)
            return response
        }
        let credentials = target.isWebAddress ? request.credentials : nil
        return try await linkedResource(
            target,
            kind: .styleSheet,
            destination: .style,
            boundary: policy.styleSheetPolicy(cors: credentials != nil, nonce: request.nonce),
            credentials: credentials,
            referrer: (request.referrer, request.referrerPolicy),
            integrity: request.integrity,
            hints: policy.network?.clientHints,
            opaqueOrigin: policy.opaqueOrigin,
            credentialless: policy.isCredentialless
        )
    }

    private func linkedResource(
        _ target: URL,
        kind: NetworkLog.Kind,
        destination: RequestDestination,
        boundary: ResourceRequestPolicy,
        credentials: ScriptCredentials?,
        referrer: (source: URL, policy: ReferrerPolicy),
        integrity: String,
        hints: ClientHintContext?,
        opaqueOrigin: Bool = false,
        credentialless: Bool = false
    ) async throws -> Response {
        try Task.checkCancellation()
        let inspector = network?.source(kind, from: referrer.source)
        guard boundary.allows(target) else {
            inspector?.begin(target).fail(BrowserSessionError.policyRejected)
            throw BrowserSessionError.policyRejected
        }
        let response = try await load(
            target,
            as: destination,
            inspector: inspector,
            policy: boundary,
            credentials: target.isWebAddress ? credentials : nil,
            collectTiming: kind == .styleSheet,
            referrer: referrer,
            hints: hints,
            opaqueOrigin: opaqueOrigin,
            credentialless: credentialless
        )
        try response.verifyScriptIntegrity(integrity, from: base)
        return response
    }

    func image(
        _ url: URL,
        policy: ScriptPolicy,
        blob: BlobURLStore.Blob? = nil,
        imageWidth: Int? = nil
    ) async throws -> Response {
        try Task.checkCancellation()
        if url.hasScheme(.blob) {
            let inspector = network?.source(.image, from: base)
            let hop = inspector?.begin(url)
            guard let resolved = blob ?? policy.blobURLs.resolve(url.absoluteString),
                let response = resolved.response(url: url, range: nil),
                policy.allowsResolvedBlobImage(url)
            else {
                hop?.fail(BrowserSessionError.policyRejected)
                if let rejection = policy.imageRejection(url) { throw rejection }
                throw BrowserSessionError.policyRejected
            }
            hop?.finish(response)
            return response
        }
        let boundary = policy.iconRequestPolicy
        guard boundary.allows(url) else {
            if let rejection = policy.imageRejection(url) { throw rejection }
            throw BrowserSessionError.policyRejected
        }
        return try await load(
            url,
            as: .image,
            inspector: network?.source(.image, from: base),
            policy: boundary,
            collectTiming: true,
            referrer: (base, policy.referrerPolicy),
            imageWidth: imageWidth
        )
    }

    func audio(_ source: String, policy: ResourceRequestPolicy) async throws -> Data {
        guard !source.isEmpty,
            let url = URL(string: source, relativeTo: base)?.absoluteURL, policy.allows(url)
        else { throw BrowserSessionError.policyRejected }
        let inspector = network?.source(.other, from: base)
        return try await load(url, as: .audio, inspector: inspector, policy: policy, audio: true).data
    }

    /// Resolves a video source through the document's resource policy. Remote
    /// playback is streamed by `VideoResource`; this path exists for local and
    /// data URLs, where AVFoundation must still not escape the document's
    /// file boundary.
    func video(_ source: String, policy: ResourceRequestPolicy) async throws -> Response {
        guard !source.isEmpty,
            let url = URL(string: source, relativeTo: base)?.absoluteURL, policy.allows(url)
        else { throw BrowserSessionError.policyRejected }
        let inspector = network?.source(.other, from: base)
        return try await load(url, as: .video, inspector: inspector, policy: policy, video: true)
    }

    func textTrack(_ source: String, policy: ResourceRequestPolicy) async throws -> String {
        guard !source.isEmpty,
            let url = URL(string: source, relativeTo: base)?.absoluteURL, policy.allows(url)
        else { throw BrowserSessionError.policyRejected }
        let inspector = network?.source(.other, from: base)
        let response = try await load(
            url,
            as: .empty,
            inspector: inspector,
            policy: policy,
            textTrack: true
        )
        return String(decoding: response.data, as: UTF8.self)
    }

    func script(
        _ path: String,
        script: DocumentScript,
        policy: ScriptPolicy,
        blob: BlobURLStore.Blob? = nil
    ) async throws -> Response {
        guard !path.isEmpty, let url = Self.resolve(path, relativeTo: base) else {
            throw URLError(.badURL)
        }
        let response: Response
        if url.hasScheme(.blob) {
            let inspector = network?.source(.script, from: base, policy: "Script policy")
            let hop = inspector?.begin(url)
            guard let resolved = blob ?? policy.blobURLs.resolve(url.absoluteString),
                let blobResponse = resolved.response(url: url, range: nil),
                policy.allowsResolvedBlobScript(blobResponse, options: script.options)
            else {
                hop?.fail(BrowserSessionError.policyRejected)
                throw ScriptRequestRejection(url: url)
            }
            hop?.finish(blobResponse)
            response = blobResponse
        } else {
            response = try await loadScript(
                url,
                kind: script.kind,
                policy: policy,
                options: script.options,
                referrer: (base, script.referrerPolicy ?? policy.referrerPolicy)
            )
        }
        try response.verifyScriptIntegrity(script.options.integrity, from: base)
        return response
    }

    /// Modules arrive with absolute request URLs, resolved from their referrer.
    /// The document module map performs identity reuse before this request is made.
    func module(_ request: ModuleMap.Request, policy: ScriptPolicy) async throws -> Response {
        if let transfer = modulePreloads?.take(request, policy: policy) {
            return try await withTaskCancellationHandler {
                let response = try await transfer.value
                try Task.checkCancellation()
                return response
            } onCancel: {
                transfer.cancel()
            }
        }
        return try await fetchModule(request, policy: policy)
    }

    func fetchModule(_ request: ModuleMap.Request, policy: ScriptPolicy) async throws -> Response {
        let parent = request.referrer
        let response = try await loadScript(
            request.url,
            kind: .module(parent.credentials),
            moduleType: request.type,
            policy: policy,
            options: parent.options.descendant(integrity: request.integrity),
            initiator: parent.base,
            referrer: (parent.base, parent.policy)
        )
        try response.verifyScriptIntegrity(request.integrity, from: base)
        return response
    }

    private func loadScript(
        _ url: URL,
        kind: ScriptKind,
        moduleType: JSModuleType = .javaScript,
        policy: ScriptPolicy,
        options: ScriptFetchOptions,
        initiator: URL? = nil,
        referrer: (source: URL, policy: ReferrerPolicy)? = nil
    ) async throws -> Response {
        let rules = policy.externalScriptRequestPolicy(for: kind, options: options, moduleType: moduleType)
        let inspector = network?.source(.script, from: initiator ?? base, policy: "Script policy")
        guard rules.allows(url) else {
            inspector?.begin(url).fail(BrowserSessionError.policyRejected)
            throw ScriptRequestRejection(url: url)
        }
        let rejected = RejectedAddress()
        let boundary = ResourceRequestPolicy(
            checkRequest: { address in
                let allowed = rules.allows(address)
                if !allowed { rejected.url.withLock { $0 = address } }
                return allowed
            },
            checkResponse: { rules.allows($0) },
            documentURL: rules.documentURL,
            filter: rules.filter
        )
        do {
            return try await load(
                url,
                as: .script,
                inspector: inspector,
                policy: boundary,
                credentials: kind.corsCredentials(for: url),
                collectTiming: true,
                referrer: referrer,
                hints: policy.network?.clientHints
            )
        } catch BrowserSessionError.policyRejected {
            if let address = rejected.url.withLock({ $0 }) { throw ScriptRequestRejection(url: address) }
            throw BrowserSessionError.policyRejected
        }
    }

    private func load(
        _ url: URL,
        as destination: RequestDestination,
        inspector: NetworkLog.Source?,
        policy: ResourceRequestPolicy? = nil,
        audio: Bool = false,
        video: Bool = false,
        textTrack: Bool = false,
        credentials: ScriptCredentials? = nil,
        collectTiming: Bool = false,
        referrer: (source: URL, policy: ReferrerPolicy)? = nil,
        imageWidth: Int? = nil,
        hints override: ClientHintContext? = nil,
        opaqueOrigin: Bool = false,
        credentialless: Bool = false
    ) async throws -> Response {
        var hints = override ?? clientHints
        hints?.imageWidth = imageWidth
        let response: Response
        if let credentials, !base.isFileURL {
            response = try await session.fetchScriptResource(
                url,
                from: base,
                opaqueOrigin: opaqueOrigin,
                credentials: credentials,
                referrer: referrer.map { RequestReferrer($0.source, policy: $0.policy) },
                requestPolicy: policy,
                destination: destination,
                inspector: inspector,
                clientHints: hints
            )
        } else if base.isFileURL || url.hasScheme(.data) {
            let hop = inspector?.begin(url)
            do {
                response = try localResponse(
                    url,
                    destination: destination,
                    policy: policy,
                    audio: audio,
                    video: video,
                    textTrack: textTrack
                )
                hop?.finish(response)
            } catch {
                hop?.fail(error)
                throw error
            }
        } else {
            response = try await session.fetch(
                url,
                topLevel: base,
                requestPolicy: policy,
                referrer: referrer?.source,
                referrerPolicy: referrer?.policy ?? .strictOriginWhenCrossOrigin,
                destination: destination,
                inspector: inspector,
                opaqueInitiator: opaqueOrigin && credentialless,
                clientHints: hints,
                timingForDocument: collectTiming,
                credentialless: credentialless
            )
        }
        guard (200..<300).contains(response.status) else { throw HTTPStatusError(response: response) }
        return response
    }

    private func localResponse(
        _ url: URL,
        destination: RequestDestination,
        policy: ResourceRequestPolicy?,
        audio: Bool,
        video: Bool,
        textTrack: Bool = false
    ) throws -> Response {
        if url.hasScheme(.data) {
            let response = try dataResponse(url, audio: audio, video: video, textTrack: textTrack)
            guard policy?.allows(response) ?? true else { throw BrowserSessionError.policyRejected }
            return response
        }
        let root = base.deletingLastPathComponent().resolvingSymlinksInPath()
        let file = url.standardizedFileURL.resolvingSymlinksInPath()
        guard url.isFileURL, url.host == base.host, file.path.hasPrefix(root.path + "/"),
            try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { throw URLError(.noPermissionsToReadFile) }
        // Modules require a MIME type even when there are no HTTP headers.
        if destination == .script { return try LocalFileListing.loadResponse(at: file) }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let bytes = try handle.readToEnd() ?? Data()
        return Response(data: bytes, url: file, status: 200, mimeType: nil)
    }

    private func dataResponse(
        _ url: URL,
        audio: Bool = false,
        video: Bool = false,
        textTrack: Bool = false
    ) throws -> Response {
        let response = try dataURLResponse(url)
        let type = response.mimeType ?? "text/plain"
        guard
            audio
                ? type.hasPrefix("audio/")
                : video
                    ? type.hasPrefix("video/")
                    : textTrack
                        ? (type == "text/vtt" || type == "text/plain")
                        : type == "text/css" || type.hasPrefix("image/") || type.hasPrefix("font/")
                            || ScriptPolicy.javaScriptTypes.contains(type)
        else { throw URLError(.unsupportedURL) }
        return response
    }
}

/// Fetch's `data:` URL processor shared by element loads and Fetch API requests.
/// The URL Standard parser has already separated the fragment from the payload.
func dataURLResponse(_ url: URL) throws -> Response {
    guard url.scheme?.caseInsensitiveCompare("data") == .orderedSame else {
        throw URLError(.badURL)
    }
    let input = url.absoluteString.dropFirst(5).prefix { $0 != "#" }
    guard let comma = input.firstIndex(of: ",") else { throw URLError(.badURL) }
    var mimeType = String(input[..<comma]).trimmingCharacters(in: asciiSpaces)
    let base64 = removeBase64Flag(from: &mimeType)
    if mimeType.hasPrefix(";") { mimeType = "text/plain" + mimeType }
    let serializedType = Response.serializedMediaType(mimeType)
    let contentType = serializedType.isEmpty ? "text/plain;charset=US-ASCII" : serializedType
    let encoded = input[input.index(after: comma)...]
    let decoded = URLCoding.percentDecode(Array(encoded.utf8)[...])
    let data: Data
    if base64 {
        guard let binary = forgivingBase64(decoded) else {
            throw URLError(.cannotDecodeContentData)
        }
        data = binary
    } else {
        data = decoded
    }
    return Response(
        data: data,
        url: url,
        status: 200,
        mimeType: nil,
        headers: ["content-type": [contentType]]
    )
}

private func removeBase64Flag(from mimeType: inout String) -> Bool {
    guard let separator = mimeType.lastIndex(of: ";"),
        mimeType[mimeType.index(after: separator)...]
            .trimmingCharacters(in: asciiSpaces)
            .caseInsensitiveCompare("base64") == .orderedSame
    else { return false }
    mimeType = String(mimeType[..<separator]).trimmingCharacters(in: asciiSpaces)
    return true
}

private func isASCIIWhitespace(_ byte: UInt8) -> Bool {
    [9, 10, 12, 13, 32].contains(byte)
}

func forgivingBase64(_ encoded: Data) -> Data? {
    var text = encoded.filter { !isASCIIWhitespace($0) }
    if text.count.isMultiple(of: 4) {
        var removed = 0
        while removed < 2, text.last == 61 {
            text.removeLast()
            removed += 1
        }
    }
    guard text.count % 4 != 1,
        text.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 43
                || $0 == 47
        })
    else { return nil }
    while !text.count.isMultiple(of: 4) { text.append(61) }
    return Data(base64Encoded: text)
}

private let asciiSpaces = CharacterSet(charactersIn: " ")

/// The request policy of a script refused `url`, which can be the target of a redirect.
struct ScriptRequestRejection: Error {
    let url: URL
}

private final class RejectedAddress: Sendable {
    let url = Mutex<URL?>(nil)
}
