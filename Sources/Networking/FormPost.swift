import Foundation

/// The encoded body of a form navigation, reusable across 307 and 308 redirects.
public struct FormPost: Sendable, Equatable {
    public let data: Data
    public let contentType: String

    public init(data: Data, contentType: String) {
        self.data = data
        self.contentType = contentType
    }

    fileprivate var hasFormContentType: Bool {
        if contentType == "application/x-www-form-urlencoded" || contentType == "text/plain" { return true }
        let prefix = "multipart/form-data; boundary="
        return contentType.hasPrefix(prefix) && FetchHeader.isToken(contentType.dropFirst(prefix.count))
    }
}

/// Navigation has no author headers or CORS response filter. Its origin comes
/// from the submitting document, independently of the top-level cookie site.
struct FormRequest {
    var post: FormPost?
    private var origin: HTTPOrigin?

    init(_ post: FormPost, from document: URL?) {
        self.post = post
        origin = document.flatMap(HTTPOrigin.init)
    }

    func apply(to request: inout URLRequest, target: URL, policy: ReferrerPolicy) throws {
        guard target.user == nil, target.password == nil, let destination = HTTPOrigin(target) else {
            throw BrowserSessionError.policyRejected
        }
        guard let post else { return }
        guard post.hasFormContentType else { throw BrowserSessionError.policyRejected }
        request.httpMethod = "POST"
        request.httpBody = post.data
        request.setValue(post.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(originHeader(for: destination, policy: policy), forHTTPHeaderField: "Origin")
    }

    private func originHeader(for target: HTTPOrigin, policy: ReferrerPolicy) -> String {
        guard let origin else { return "null" }
        switch policy {
        case .noReferrer: return "null"
        case .sameOrigin where origin != target: return "null"
        case .noReferrerWhenDowngrade, .strictOrigin, .strictOriginWhenCrossOrigin:
            if origin.scheme == "https", target.scheme != "https" { return "null" }
        default: break
        }
        return origin.serialized
    }

    mutating func redirect(from previous: URL, to target: URL) {
        // Fetch redirect-taint becomes permanent once an off-origin hop
        // redirects to a different origin, even back to the submitter.
        let last = HTTPOrigin(previous)
        if last != origin, last != HTTPOrigin(target) { origin = nil }
    }
}
