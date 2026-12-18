import Foundation
import Networking

struct Resources: Sendable {
    var base: URL
    let session: BrowserSession
    private let network: DocumentNetwork?

    init(base: URL, session: BrowserSession, network: DocumentNetwork? = nil) {
        self.network = network
        self.base = base
        self.session = session
    }

    /// Foundation escapes '%' again if an opaque URL also contains a space.
    /// Preserve existing escapes so data bytes are decoded exactly once.
    static func resolve(_ reference: String, relativeTo base: URL) -> URL? {
        if reference.prefix(5).lowercased() == "data:" {
            let allowed = CharacterSet.urlQueryAllowed.union(CharacterSet(charactersIn: "%#"))
            guard let encoded = reference.addingPercentEncoding(withAllowedCharacters: allowed) else {
                return nil
            }
            return URL(string: encoded, encodingInvalidCharacters: false)
        }
        return URL(string: reference, relativeTo: base)?.absoluteURL
    }

    /// Resolve references once so aliases can reuse the same response.
    func fetch(_ references: Set<String>, kind: NetworkLog.Kind) async throws -> [String: Response] {
        try await fetch(references) { [self] url in
            try await load(url, inspector: network?.source(kind, from: base))
        }
    }

    func fetch(_ references: Set<String>, using request: @escaping @Sendable (URL) async throws -> Response)
        async throws -> [String: Response]
    {
        try Task.checkCancellation()
        var pending: [URL: [String]] = [:]
        var urls: [URL] = []
        for reference in references.sorted() {
            guard let target = Self.resolve(reference, relativeTo: base) else { continue }
            if pending[target] == nil {
                urls.append(target)
            }
            pending[target, default: []].append(reference)
        }

        var result: [String: Response] = [:]
        try await withThrowingTaskGroup(of: (URL, Response?).self) { group in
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
            boundary: policy.fontRequestPolicy(cors: credentials != nil),
            credentials: credentials,
            referrer: referrer,
            integrity: integrity
        )
    }

    func styleSheet(_ address: String?, link: DocumentStyleSheets.Link, policy: ScriptPolicy) async throws
        -> Response
    {
        guard let address, let target = URL(string: address) else { throw URLError(.badURL) }
        let credentials = target.isWebAddress ? link.credentials : nil
        return try await linkedResource(
            target,
            kind: .styleSheet,
            boundary: policy.styleSheetPolicy(cors: credentials != nil),
            credentials: credentials,
            referrer: (base, link.referrerPolicy ?? policy.referrerPolicy),
            integrity: link.integrity
        )
    }

    private func linkedResource(
        _ target: URL,
        kind: NetworkLog.Kind,
        boundary: ResourceRequestPolicy,
        credentials: ScriptCredentials?,
        referrer: (source: URL, policy: ReferrerPolicy),
        integrity: String
    ) async throws -> Response {
        try Task.checkCancellation()
        let inspector = network?.source(kind, from: referrer.source)
        guard boundary.allows(target) else {
            inspector?.begin(target).fail(BrowserSessionError.policyRejected)
            throw BrowserSessionError.policyRejected
        }
        let response = try await load(
            target,
            inspector: inspector,
            policy: boundary,
            credentials: target.isWebAddress ? credentials : nil,
            referrer: referrer
        )
        try response.verifyScriptIntegrity(integrity, from: base)
        return response
    }

    func image(_ url: URL, policy: ScriptPolicy) async throws -> Response {
        try Task.checkCancellation()
        let boundary = policy.iconRequestPolicy
        guard boundary.allows(url) else { throw BrowserSessionError.policyRejected }
        return try await load(
            url,
            inspector: network?.source(.image, from: base),
            policy: boundary,
            referrer: (base, policy.referrerPolicy)
        )
    }

    func audio(_ source: String, policy: ResourceRequestPolicy) async throws -> Data {
        guard !source.isEmpty,
            let url = URL(string: source, relativeTo: base)?.absoluteURL, policy.allows(url)
        else { throw BrowserSessionError.policyRejected }
        let inspector = network?.source(.other, from: base)
        return try await load(url, inspector: inspector, policy: policy, audio: true).data
    }

    func script(_ path: String, script: DocumentScript, policy: ScriptPolicy) async throws -> Response {
        guard !path.isEmpty, let url = URL(string: path, relativeTo: base)?.absoluteURL else {
            throw URLError(.badURL)
        }
        let response = try await loadScript(
            url,
            kind: script.kind,
            policy: policy,
            nonce: script.nonce,
            referrer: (base, script.referrerPolicy ?? policy.referrerPolicy)
        )
        try response.verifyScriptIntegrity(script.integrity, from: base)
        return response
    }

    /// Modules arrive with absolute request URLs, resolved from their referrer.
    /// The document module map performs identity reuse before this request is made.
    func module(_ request: ModuleMap.Request, policy: ScriptPolicy, integrity: String) async throws
        -> Response
    {
        let parent = request.referrer
        let response = try await loadScript(
            request.url,
            kind: .module(parent.credentials),
            policy: policy,
            nonce: parent.nonce,
            initiator: parent.base,
            referrer: (parent.base, parent.policy)
        )
        try response.verifyScriptIntegrity(integrity, from: base)
        return response
    }

    private func loadScript(
        _ url: URL,
        kind: ScriptKind,
        policy: ScriptPolicy,
        nonce: String?,
        initiator: URL? = nil,
        referrer: (source: URL, policy: ReferrerPolicy)? = nil
    ) async throws -> Response {
        let boundary = policy.externalScriptRequestPolicy(for: kind, nonce: nonce)
        let inspector = network?.source(.script, from: initiator ?? base, policy: "Script policy")
        guard boundary.allows(url) else {
            inspector?.begin(url).fail(BrowserSessionError.policyRejected)
            throw BrowserSessionError.policyRejected
        }
        return try await load(
            url,
            inspector: inspector,
            policy: boundary,
            credentials: kind.corsCredentials(for: url),
            referrer: referrer
        )
    }

    private func load(
        _ url: URL,
        inspector: NetworkLog.Source?,
        policy: ResourceRequestPolicy? = nil,
        audio: Bool = false,
        credentials: ScriptCredentials? = nil,
        referrer: (source: URL, policy: ReferrerPolicy)? = nil
    ) async throws -> Response {
        let response: Response
        if let credentials, !base.isFileURL {
            response = try await session.fetchScriptResource(
                url,
                from: base,
                credentials: credentials,
                referrer: referrer.map { RequestReferrer($0.source, policy: $0.policy) },
                requestPolicy: policy,
                inspector: inspector
            )
        } else if base.isFileURL || url.scheme?.lowercased() == "data" {
            let hop = inspector?.begin(url)
            do {
                response = try localResponse(url, policy: policy, audio: audio)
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
                inspector: inspector
            )
        }
        guard (200..<300).contains(response.status) else { throw URLError(.badServerResponse) }
        return response
    }

    private func localResponse(_ url: URL, policy: ResourceRequestPolicy?, audio: Bool) throws
        -> Response
    {
        if url.scheme?.lowercased() == "data" {
            let response = try dataResponse(url, audio: audio)
            guard policy?.allows(response) ?? true else { throw BrowserSessionError.policyRejected }
            return response
        }
        let root = base.deletingLastPathComponent().resolvingSymlinksInPath()
        let file = url.standardizedFileURL.resolvingSymlinksInPath()
        guard url.isFileURL, url.host == base.host, file.path.hasPrefix(root.path + "/"),
            try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { throw URLError(.noPermissionsToReadFile) }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let bytes = try handle.readToEnd() ?? Data()
        return Response(data: bytes, url: file, status: 200, mimeType: nil)
    }

    private func dataResponse(_ url: URL, audio: Bool = false) throws -> Response {
        let input = url.absoluteString.dropFirst(5).prefix { $0 != "#" }
        guard let comma = input.firstIndex(of: ",") else { throw URLError(.badURL) }
        var mimeType = String(input[..<comma]).trimmingCharacters(in: asciiSpaces)
        let base64 = removeBase64Flag(from: &mimeType)
        if mimeType.hasPrefix(";") { mimeType = "text/plain" + mimeType }
        let type =
            mimeType
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first?
            .trimmingCharacters(in: asciiSpaces).lowercased() ?? "text/plain"
        guard
            audio
                ? type.hasPrefix("audio/")
                : type == "text/css" || type.hasPrefix("image/") || type.hasPrefix("font/")
                    || ScriptPolicy.javaScriptTypes.contains(type)
        else { throw URLError(.unsupportedURL) }
        let encoded = input[input.index(after: comma)...]
        let decoded = try URLCoding.percentDecode(Array(encoded.utf8)[...]) {
            throw URLError(.cannotDecodeContentData)
        }
        let data: Data
        if base64 {
            guard let binary = forgivingBase64(decoded) else {
                throw URLError(.cannotDecodeContentData)
            }
            data = binary
        } else {
            data = decoded
        }
        return Response(data: data, url: url, status: 200, mimeType: String(type))
    }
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
