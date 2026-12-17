import AppKit
import Interface
import Layout
import Web

/// The link under the pointer in a viewport.
struct LinkHover: Equatable {
    /// The link's address as the document wrote it.
    let href: String
    /// Where the pointer is, in the viewport's coordinates.
    let point: CGPoint
}

extension Frame {
    /// The link the pointer at `point` is over, when the region it hit belongs to one. A link
    /// inside an embedded document is not reported: its regions stay with that document.
    func linkHover(over hit: DocumentHitRegion?, at point: CGPoint) -> LinkHover? {
        let cssPoint = request.zoom.cssPoint(for: point)
        guard
            hit?.documentID == documentID,
            let id = hitRegions.last(where: { $0.contains(cssPoint) })?.linkID,
            let link = links.first(where: { $0.nodeID == id })
        else { return nil }
        return LinkHover(href: link.href, point: point)
    }
}
