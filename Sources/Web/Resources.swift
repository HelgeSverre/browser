import Foundation
import Networking

/// All subresources for a document share one request and byte budget.
struct Resources: Sendable {
    let base: URL
    let session: BrowserSession
    private let network: DocumentNetwork?
    private var remainingRequests = 96
    private var remainingBytes = 64 * 1024 * 1024

    init(base: URL, session: BrowserSession, network: DocumentNetwork? = nil) {
        self.network = network
        self.base = base
        self.session = session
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
            guard let target = URL(string: reference, relativeTo: base)?.absoluteURL else { continue }
            if pending[target] == nil {
                guard urls.count < remainingRequests else { continue }
                urls.append(target)
            }
            pending[target, default: []].append(reference)
        }

        remainingRequests -= urls.count
        var result: [String: Response] = [:]
        let maximumConcurrentRequests = 6
        try await withThrowingTaskGroup(of: (URL, Response?).self) { group in
            var next = urls.makeIterator()
            var available = maximumConcurrentRequests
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
                remainingBytes -= response.data.count
                guard remainingBytes >= 0 else { throw URLError(.dataLengthExceedsMaximum) }
                for reference in pending[url] ?? [] { result[reference] = response }
            }
        }
        try Task.checkCancellation()
        return result
    }

    func audio(_ source: String, policy: ResourceRequestPolicy) async throws -> Data {
        guard !source.isEmpty, source.utf8.count <= 12_582_912,
            let url = URL(string: source, relativeTo: base)?.absoluteURL, policy.allows(url)
        else { throw BrowserSessionError.policyRejected }
        let inspector = network?.source(.other, from: base)
        return try await load(url, inspector: inspector, policy: policy, audio: true).data
    }

    mutating func script(_ path: String, kind: ScriptKind, policy: ScriptPolicy) async throws -> Response {
        guard !path.isEmpty, let url = URL(string: path, relativeTo: base)?.absoluteURL else {
            throw URLError(.badURL)
        }
        return try await loadScript(url, kind: kind, policy: policy)
    }

    /// Modules arrive with absolute request URLs, resolved from their referrer.
    /// The document module map performs identity reuse before this request is made.
    mutating func module(_ request: ModuleMap.Request, policy: ScriptPolicy) async throws -> Response {
        let parent = request.referrer
        return try await loadScript(
            request.url,
            kind: .module(parent.credentials),
            policy: policy,
            initiator: parent.base,
            referrer: RequestReferrer(parent.base, policy: parent.policy)
        )
    }

    private mutating func loadScript(
        _ url: URL,
        kind: ScriptKind,
        policy: ScriptPolicy,
        initiator: URL? = nil,
        referrer: RequestReferrer? = nil
    ) async throws -> Response {
        let boundary = policy.externalScriptRequestPolicy(for: kind)
        let inspector = network?.source(.script, from: initiator ?? base, policy: "Script policy")
        guard boundary.allows(url) else {
            inspector?.begin(url).fail(BrowserSessionError.policyRejected)
            throw BrowserSessionError.policyRejected
        }
        let credentials: ScriptCredentials? = if case .module(let mode) = kind { mode } else { nil }
        guard remainingRequests > 0, remainingBytes > 0 else {
            inspector?.begin(url).fail(URLError(.dataLengthExceedsMaximum))
            throw URLError(.dataLengthExceedsMaximum)
        }
        remainingRequests -= 1
        let response = try await load(
            url,
            inspector: inspector,
            policy: boundary,
            credentials: credentials,
            referrer: referrer
        )
        remainingBytes -= response.data.count
        guard remainingBytes >= 0 else { throw URLError(.dataLengthExceedsMaximum) }
        return response
    }

    private func load(
        _ url: URL,
        inspector: NetworkLog.Source?,
        policy: ResourceRequestPolicy? = nil,
        audio: Bool = false,
        credentials: ScriptCredentials? = nil,
        referrer: RequestReferrer? = nil
    ) async throws -> Response {
        let response: Response
        if let credentials, !base.isFileURL {
            response = try await session.fetchScriptResource(
                url,
                from: base,
                credentials: credentials,
                referrer: referrer,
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
                inspector: inspector
            )
        }
        guard (200..<300).contains(response.status) else { throw URLError(.badServerResponse) }
        guard response.data.count <= 8_388_608 else { throw URLError(.dataLengthExceedsMaximum) }
        return response
    }

    private func localResponse(_ url: URL, policy: ResourceRequestPolicy?, audio: Bool) throws -> Response {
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
        let bytes = try handle.read(upToCount: 8_388_609) ?? Data()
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
        guard let decoded = percentDecodedData(encoded) else { throw URLError(.cannotDecodeContentData) }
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

private func percentDecodedData(_ text: Substring) -> Data? {
    let bytes = Array(text.utf8)
    var decoded = Data()
    decoded.reserveCapacity(bytes.count)
    var index = 0
    while index < bytes.count {
        if bytes[index] == 37 {
            guard index + 2 < bytes.count, let high = hexadecimal(bytes[index + 1]),
                let low = hexadecimal(bytes[index + 2])
            else {
                return nil
            }
            decoded.append(high << 4 | low)
            index += 3
        } else {
            decoded.append(bytes[index])
            index += 1
        }
    }
    return decoded
}

private func hexadecimal(_ byte: UInt8) -> UInt8? {
    switch byte {
    case 48...57: return byte - 48
    case 65...70: return byte - 65 + 10
    case 97...102: return byte - 97 + 10
    default: return nil
    }
}

private func isASCIIWhitespace(_ byte: UInt8) -> Bool {
    [9, 10, 12, 13, 32].contains(byte)
}

private func forgivingBase64(_ encoded: Data) -> Data? {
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
