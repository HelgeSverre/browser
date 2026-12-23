import Foundation

/// The same origin identity drives messaging and a document's permissions.
/// Each sandboxed document has its own identity, even when the URLs match.
package enum WindowOrigin: Equatable, Sendable {
    case tuple(HTTPOrigin)
    case opaque(UUID)

    package init(_ url: URL, sandboxed: Bool) {
        if !sandboxed, let origin = HTTPOrigin(url) {
            self = .tuple(origin)
        } else {
            self = .opaque(UUID())
        }
    }

    package var httpOrigin: HTTPOrigin? {
        if case .tuple(let origin) = self { return origin }
        return nil
    }

    package var serialized: String { httpOrigin?.serialized ?? "null" }

    /// Names the origin apart from every other one. All opaque origins serialize alike.
    package var identity: String {
        switch self {
        case .tuple(let origin): origin.serialized
        case .opaque(let id): "null \(id.uuidString)"
        }
    }
}
