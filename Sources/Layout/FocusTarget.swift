import CoreGraphics
import DOM

/// A clickable fragment and its HTML browsing context target.
public struct LinkRegion: Sendable, Equatable {
    public let nodeID: ObjectIdentifier
    public let rect: CGRect
    public let href: String
    public let target: String?
}

/// One position in sequential keyboard navigation. Rectangles are expressed
/// in viewport CSS pixels, including portions that are currently off screen.
public struct FocusTarget: Sendable, Identifiable, Equatable {
    public let id: ObjectIdentifier
    public let href: String?
    public let target: String?
    public let rects: [CGRect]
    public let tabIndex: Int?

    public init(id: ObjectIdentifier, href: String?, target: String? = nil, rects: [CGRect], tabIndex: Int?) {
        self.id = id
        self.href = href
        self.target = target
        self.rects = rects
        self.tabIndex = tabIndex
    }
}

/// Keep inline fragments associated with the element, even when multiple
/// links have the same destination or the line breaks change on resize.
struct InteractionGeometry {
    private var fragments: [ObjectIdentifier: [CGRect]] = [:]
    private var rendered: [ObjectIdentifier: CGRect] = [:]
    private var paintOrder: [ObjectIdentifier] = []

    mutating func record(_ node: Node, bounds: CGRect) {
        guard node.canReceiveInteraction else { return }
        let id = ObjectIdentifier(node)
        if rendered.updateValue(bounds, forKey: id) == nil { paintOrder.append(id) }
    }

    mutating func record(_ node: Node, fragment: CGRect) {
        guard !fragment.isEmpty else { return }
        fragments[ObjectIdentifier(node), default: []].appendFragment(fragment)
    }

    func apply(to result: inout LayoutResult, candidates: [Node]) {
        guard !rendered.isEmpty else { return }
        var links: [ObjectIdentifier: [LinkRegion]] = [:]
        for node in candidates {
            let id = ObjectIdentifier(node)
            guard let frame = rendered[id], !node.excludedFromInteraction else { continue }
            // Text fragments describe inline descendants more precisely than
            // their parent's content box, including generated content.
            let rects = fragments[id].flatMap { $0.isEmpty ? nil : $0 } ?? (frame.isEmpty ? [] : [frame])
            guard !rects.isEmpty else { continue }
            let href = node.tag == "a" ? node["href"] : nil
            let target = href == nil ? nil : node["target"]
            if let href {
                links[id] = rects.map { LinkRegion(nodeID: id, rect: $0, href: href, target: target) }
            }
            let tabIndex = node.parsedTabIndex
            guard tabIndex.map({ $0 >= 0 }) ?? node.naturallyFocusable else { continue }
            result.focusTargets.append(
                FocusTarget(id: id, href: href, target: target, rects: rects, tabIndex: tabIndex))
        }
        for id in paintOrder {
            if let regions = links[id] { result.links.append(contentsOf: regions) }
        }
        // HTML §6.6.3. Positive tabindex groups come before ordinarily
        // focusable elements. Swift's stable sort preserves tree order in ties.
        result.focusTargets.sort {
            let lhs = $0.tabIndex ?? 0
            let rhs = $1.tabIndex ?? 0
            if lhs == 0 || rhs == 0 { return lhs > rhs }
            return lhs < rhs
        }
    }
}

private extension Array where Element == CGRect {
    mutating func appendFragment(_ rect: CGRect) {
        if let previous = last, previous.minY == rect.minY, previous.height == rect.height,
            previous.maxX >= rect.minX, rect.maxX >= previous.minX
        {
            self[endIndex - 1] = previous.union(rect)
        } else {
            append(rect)
        }
    }
}
