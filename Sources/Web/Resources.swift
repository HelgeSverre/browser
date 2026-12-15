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

    mutating func fetch(_ paths: Set<String>) async throws -> [String: Response] {
        let ordered = paths.sorted().prefix(remainingRequests)
        remainingRequests -= ordered.count
        var result: [String: Response] = [:]
        for start in stride(from: 0, to: ordered.count, by: 6) {
            try Task.checkCancellation()
            let batch = ordered.dropFirst(start).prefix(6)
            await withTaskGroup(of: (String, Response?).self) { group in
                for path in batch {
                    group.addTask { [self] in (path, try? await load(path)) }
                }
                for await (path, response) in group {
                    guard let response else { continue }
                    remainingBytes -= response.data.count
                    result[path] = response
                }
            }
            guard remainingBytes >= 0 else { throw URLError(.dataLengthExceedsMaximum) }
        }
        return result
    }

    /// Parser-blocking scripts see cookie changes and policies from earlier elements.
    mutating func script(_ path: String, policy: ResourceRequestPolicy) async throws -> String {
        guard remainingRequests > 0, remainingBytes > 0 else { throw URLError(.dataLengthExceedsMaximum) }
        remainingRequests -= 1
        let response = try await load(path, policy: policy)
        remainingBytes -= response.data.count
        guard remainingBytes >= 0 else { throw URLError(.dataLengthExceedsMaximum) }
        return String(decoding: response.data, as: UTF8.self)
    }

    private func load(_ path: String, policy: ResourceRequestPolicy? = nil) async throws -> Response {
        guard let url = URL(string: path, relativeTo: base)?.absoluteURL else { throw URLError(.badURL) }
        guard policy?.allows(url) ?? true else { throw BrowserSessionError.policyRejected }
        let response = try await request(url, policy: policy)
        guard (200..<300).contains(response.status) else { throw URLError(.badServerResponse) }
        guard response.data.count <= 8_388_608 else { throw URLError(.dataLengthExceedsMaximum) }
        return response
    }

    private func request(_ url: URL, policy: ResourceRequestPolicy?) async throws -> Response {
        if url.scheme?.lowercased() == "data" {
            return try dataResponse(url)
        }
        if base.isFileURL {
            let root = base.deletingLastPathComponent().resolvingSymlinksInPath()
            let file = url.standardizedFileURL.resolvingSymlinksInPath()
            guard url.isFileURL, url.host == base.host, file.path.hasPrefix(root.path + "/"),
                try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
            else { throw URLError(.noPermissionsToReadFile) }
            return Response(data: try Data(contentsOf: file), url: file, status: 200, mimeType: nil)
        }
        guard !url.isFileURL, base.scheme != "https" || url.scheme == "https" else {
            throw URLError(.unsupportedURL)
        }
        return try await session.fetch(url, topLevel: base, requestPolicy: policy)
    }

    private func dataResponse(_ url: URL) throws -> Response {
        let input = url.absoluteString.dropFirst(5).prefix { $0 != "#" }
        guard let comma = input.firstIndex(of: ",") else { throw URLError(.badURL) }
        let metadata = input[..<comma].lowercased().split(separator: ";")
        guard let type = metadata.first, type == "text/css" || type.hasPrefix("image/") || type.hasPrefix("font/") else {
            throw URLError(.unsupportedURL)
        }
        let encoded = input[input.index(after: comma)...]
        guard encoded.utf8.count <= 12_582_912 else { throw URLError(.dataLengthExceedsMaximum) }
        let text = String(encoded).removingPercentEncoding ?? String(encoded)
        let data: Data
        if metadata.last == "base64" {
            guard let decoded = Data(base64Encoded: text.filter { !$0.isWhitespace }) else {
                throw URLError(.cannotDecodeContentData)
            }
            data = decoded
        } else {
            data = Data(text.utf8)
        }
        return Response(data: data, url: url, status: 200, mimeType: String(type))
    }
}
