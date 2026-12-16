import Foundation
import Networking

/// All subresources for a document share one request and byte budget.
struct Resources: Sendable {
    let base: URL
    let session: BrowserSession
    private var remainingRequests = 96
    private var remainingBytes = 64 * 1024 * 1024

    init(base: URL, session: BrowserSession) {
        self.base = base
        self.session = session
    }

    /// Resolve and group aliases before charging the per-document request budget.
    mutating func fetch(_ references: Set<String>) async throws -> [String: Response] {
        var pending: [URL: [String]] = [:]
        for reference in references.sorted() {
            guard let target = URL(string: reference, relativeTo: base)?.absoluteURL else { continue }
            if pending.count < remainingRequests || pending[target] != nil {
                pending[target, default: []].append(reference)
            }
        }

        let urls = pending.keys.sorted { $0.absoluteString < $1.absoluteString }
        remainingRequests -= urls.count
        var result: [String: Response] = [:]
        var next = urls.makeIterator()
        try await withThrowingTaskGroup(of: (URL, Response?).self) { group in
            for _ in 0..<min(6, urls.count) {
                if let url = next.next() {
                    group.addTask { [self] in (url, try? await load(url)) }
                }
            }
            while let (url, response) = try await group.next() {
                try Task.checkCancellation()
                if let response {
                    remainingBytes -= response.data.count
                    guard remainingBytes >= 0 else {
                        group.cancelAll()
                        throw URLError(.dataLengthExceedsMaximum)
                    }
                    for reference in pending[url] ?? [] { result[reference] = response }
                }
                if let nextURL = next.next() {
                    group.addTask { [self] in (nextURL, try? await load(nextURL)) }
                }
            }
        }
        try Task.checkCancellation()
        return result
    }

    /// Parser-blocking scripts see cookie changes and policies from earlier elements.
    mutating func script(_ path: String, policy: ResourceRequestPolicy) async throws -> String {
        guard remainingRequests > 0, remainingBytes > 0 else { throw URLError(.dataLengthExceedsMaximum) }
        remainingRequests -= 1
        guard let url = URL(string: path, relativeTo: base)?.absoluteURL else { throw URLError(.badURL) }
        let response = try await load(url, policy: policy)
        remainingBytes -= response.data.count
        guard remainingBytes >= 0 else { throw URLError(.dataLengthExceedsMaximum) }
        return String(decoding: response.data, as: UTF8.self)
    }

    private func load(_ url: URL, policy: ResourceRequestPolicy? = nil) async throws -> Response {
        guard policy?.allows(url) ?? true else { throw BrowserSessionError.policyRejected }
        let response = try await request(url, policy: policy)
        guard (200..<300).contains(response.status) else { throw URLError(.badServerResponse) }
        guard response.data.count <= 8_388_608 else { throw URLError(.dataLengthExceedsMaximum) }
        return response
    }

    private func request(_ url: URL, policy: ResourceRequestPolicy?) async throws -> Response {
        if url.scheme?.lowercased() == "data" { return try dataResponse(url) }
        if base.isFileURL {
            let root = base.deletingLastPathComponent().resolvingSymlinksInPath()
            let file = url.standardizedFileURL.resolvingSymlinksInPath()
            guard url.isFileURL, url.host == base.host, file.path.hasPrefix(root.path + "/"),
                try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
            else { throw URLError(.noPermissionsToReadFile) }
            return Response(data: try Data(contentsOf: file), url: file, status: 200, mimeType: nil)
        }
        return try await session.fetch(url, topLevel: base, requestPolicy: policy)
    }

    private func dataResponse(_ url: URL) throws -> Response {
        let input = url.absoluteString.dropFirst(5).prefix { $0 != "#" }
        guard let comma = input.firstIndex(of: ",") else { throw URLError(.badURL) }
        let metadata = input[..<comma].lowercased().split(separator: ";")
        guard let type = metadata.first,
            type == "text/css" || type.hasPrefix("image/") || type.hasPrefix("font/")
        else {
            throw URLError(.unsupportedURL)
        }
        let encoded = input[input.index(after: comma)...]
        guard encoded.utf8.count <= 12_582_912 else { throw URLError(.dataLengthExceedsMaximum) }
        guard let decoded = percentDecodedData(encoded) else { throw URLError(.cannotDecodeContentData) }
        let data: Data
        if metadata.last == "base64" {
            let compact = Data(decoded.filter { !isASCIIWhitespace($0) })
            guard let binary = Data(base64Encoded: compact) else {
                throw URLError(.cannotDecodeContentData)
            }
            data = binary
        } else {
            data = decoded
        }
        return Response(data: data, url: url, status: 200, mimeType: String(type))
    }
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
