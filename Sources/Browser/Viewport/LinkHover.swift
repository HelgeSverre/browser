import AppKit
import Web

/// The link under the pointer in a viewport.
struct LinkHover: Equatable {
    let url: URL
    /// Where the pointer is, in the viewport's coordinates.
    let point: CGPoint

    init?(over hit: DocumentHitRegion?, at point: CGPoint) {
        guard let url = hit?.linkDestination else { return nil }
        self.url = url
        self.point = point
    }
}
