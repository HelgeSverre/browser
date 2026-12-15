import CoreGraphics
import DOM

/// One position in sequential keyboard navigation. Rectangles are expressed
/// in viewport CSS pixels, including portions that are currently off screen.
public struct FocusTarget: Sendable, Identifiable, Equatable {
    public let id: ObjectIdentifier
    public let href: String?
    public let rects: [CGRect]
    public let tabIndex: Int?

    public init(id: ObjectIdentifier, href: String?, rects: [CGRect], tabIndex: Int?) {
        self.id = id
        self.href = href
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
        var links: [ObjectIdentifier: (String, [CGRect])] = [:]
        for node in candidates {
            let id = ObjectIdentifier(node)
            guard let frame = rendered[id], !node.excludedFromInteraction else { continue }
            let rects = frame.isEmpty ? fragments[id] ?? [] : [frame]
            guard !rects.isEmpty else { continue }
            let href = node.tag == "a" ? node["href"] : nil
            if let href { links[id] = (href, rects) }
            let tabIndex = node.parsedTabIndex
            guard tabIndex.map({ $0 >= 0 }) ?? node.naturallyFocusable else { continue }
            result.focusTargets.append(
                FocusTarget(id: id, href: href, rects: rects, tabIndex: tabIndex))
        }
        for id in paintOrder {
            if let (href, rects) = links[id] {
                for rect in rects { result.links.append((rect, href)) }
            }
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
