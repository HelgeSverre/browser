import Foundation
import Networking
import Synchronization

/// All subresources for a document share one request and byte budget.
struct Resources: Sendable {
    var base: URL
    let session: BrowserSession
    private let network: DocumentNetwork?
    static let maximumConcurrentRequests = 6

    /// Copies sent to parallel script tasks must debit the same document.
    private final class Budget: Sendable {
        // Module dependencies share the document's allowance with styles,
        // fonts and images. Keep the transfer and concurrency limits separate.
        let remaining = Mutex((requests: 256, bytes: 64 * 1024 * 1024))

        func reserve() -> Bool {
            remaining.withLock {
                guard $0.requests > 0, $0.bytes > 0 else { return false }
                $0.requests -= 1
                return true
            }
        }

        func charge(_ response: Response) throws {
            try remaining.withLock {
                $0.bytes -= response.data.count
                guard $0.bytes >= 0 else { throw URLError(.dataLengthExceedsMaximum) }
            }
        }
    }
    private let budget = Budget()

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

    /// Resolve and group aliases before charging the per-document request budget.
    mutating func fetch(
        _ references: Set<String>,
        policy: ResourceRequestPolicy? = nil,
        kind: (String) -> NetworkLog.Kind = { _ in .other }
    )
        async throws -> [String: Response]
    {
        try Task.checkCancellation()
        var pending: [URL: [String]] = [:]
        var urls: [URL] = []
        for reference in references.sorted() {
            guard let target = Self.resolve(reference, relativeTo: base) else { continue }
            if pending[target] == nil {
                guard budget.reserve() else { continue }
                urls.append(target)
            }
            pending[target, default: []].append(reference)
        }

        var result: [String: Response] = [:]
        try await withThrowingTaskGroup(of: (URL, Response?).self) { group in
            var next = urls.makeIterator()
            var available = Self.maximumConcurrentRequests
            while true {
                while available > 0, let url = next.next() {
                    let inspector = network?.source(pending[url]?.first.map(kind) ?? .other, from: base)
                    group.addTask { [self] in
                        (url, try? await load(url, inspector: inspector, policy: policy))
                    }
                    available -= 1
                }
                guard let (url, response) = try await group.next() else { break }
                try Task.checkCancellation()
                available += 1
                guard let response else { continue }
                try budget.charge(response)
                for reference in pending[url] ?? [] { result[reference] = response }
            }
        }
        try Task.checkCancellation()
        return result
    }

    func styleSheet(_ address: String?, link: DocumentStyleSheets.Link, policy: ScriptPolicy) async throws
        -> Response
    {
        guard let address, let target = URL(string: address) else { throw URLError(.badURL) }
        let credentials = target.isWebAddress ? link.credentials : nil
        let boundary = policy.styleSheetPolicy(cors: credentials != nil)
        let inspector = network?.source(.styleSheet, from: base)
        guard boundary.allows(target) else {
            inspector?.begin(target).fail(BrowserSessionError.policyRejected)
            throw BrowserSessionError.policyRejected
        }
        guard budget.reserve() else { throw URLError(.dataLengthExceedsMaximum) }
        let response = try await load(
            target,
            inspector: inspector,
            policy: boundary,
            credentials: credentials,
            referrer: (base, link.referrerPolicy ?? policy.referrerPolicy)
        )
        try budget.charge(response)
        try response.verifyScriptIntegrity(link.integrity, from: base)
        return response
    }

    func icon(_ url: URL, policy: ScriptPolicy) async throws -> Response {
        try await image(url, policy: policy, maxBytes: IconDecoder.maximumBytes)
    }

    func image(_ url: URL, policy: ScriptPolicy, maxBytes: Int = 8_388_608) async throws -> Response {
        try Task.checkCancellation()
        let boundary = policy.iconRequestPolicy
        guard boundary.allows(url) else { throw BrowserSessionError.policyRejected }
        guard budget.reserve() else { throw URLError(.dataLengthExceedsMaximum) }
        let response = try await load(
            url,
            inspector: network?.source(.image, from: base),
            policy: boundary,
            referrer: (base, policy.referrerPolicy),
            maxBytes: maxBytes
        )
        try budget.charge(response)
        return response
    }

    func audio(_ source: String, policy: ResourceRequestPolicy) async throws -> Data {
        guard !source.isEmpty, source.utf8.count <= 12_582_912,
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
            referrer: (base, script.referrerPolicy ?? policy.referrerPolicy)
        )
        try response.verifyScriptIntegrity(script.integrity, from: base)
        return response
    }

    /// Modules arrive with absolute request URLs, resolved from their referrer.
    /// The document module map performs identity reuse before this request is made.
    func module(_ request: ModuleMap.Request, policy: ScriptPolicy) async throws -> Response {
        let parent = request.referrer
        return try await loadScript(
            request.url,
            kind: .module(parent.credentials),
            policy: policy,
            initiator: parent.base,
            referrer: (parent.base, parent.policy)
        )
    }

    private func loadScript(
        _ url: URL,
        kind: ScriptKind,
        policy: ScriptPolicy,
        initiator: URL? = nil,
        referrer: (source: URL, policy: ReferrerPolicy)? = nil
    ) async throws -> Response {
        let boundary = policy.externalScriptRequestPolicy(for: kind)
        let inspector = network?.source(.script, from: initiator ?? base, policy: "Script policy")
        guard boundary.allows(url) else {
            inspector?.begin(url).fail(BrowserSessionError.policyRejected)
            throw BrowserSessionError.policyRejected
        }
        guard budget.reserve() else {
            inspector?.begin(url).fail(URLError(.dataLengthExceedsMaximum))
            throw URLError(.dataLengthExceedsMaximum)
        }
        let response = try await load(
            url,
            inspector: inspector,
            policy: boundary,
            credentials: kind.corsCredentials(for: url),
            referrer: referrer
        )
        try budget.charge(response)
        return response
    }

    private func load(
        _ url: URL,
        inspector: NetworkLog.Source?,
        policy: ResourceRequestPolicy? = nil,
        audio: Bool = false,
        credentials: ScriptCredentials? = nil,
        referrer: (source: URL, policy: ReferrerPolicy)? = nil,
        maxBytes: Int = 8_388_608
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
                response = try localResponse(url, policy: policy, audio: audio, maxBytes: maxBytes)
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
                maxBytes: maxBytes,
                inspector: inspector
            )
        }
        guard (200..<300).contains(response.status) else { throw URLError(.badServerResponse) }
        guard response.data.count <= maxBytes else { throw URLError(.dataLengthExceedsMaximum) }
        return response
    }

    private func localResponse(_ url: URL, policy: ResourceRequestPolicy?, audio: Bool, maxBytes: Int) throws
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
        let bytes = try handle.read(upToCount: maxBytes + 1) ?? Data()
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
        guard encoded.utf8.count <= 12_582_912 else { throw URLError(.dataLengthExceedsMaximum) }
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
