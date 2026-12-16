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

/// A painted element area used for pointer targeting.
package struct HitRegion: Sendable {
    package let nodeID: ObjectIdentifier
    package let rect: CGRect
    package let linkID: ObjectIdentifier?
    package let focusID: ObjectIdentifier?
    package let cursor: String
}

/// Keep inline fragments associated with the element that owns them, even
/// when the line breaks change on resize. Paint order is retained separately
/// for pointer targeting and link activation.
struct InteractionGeometry {
    private struct Rendered {
        let rect: CGRect
        let usesOwnBounds: Bool
    }

    private struct InteractionStyle {
        let cursor: String
        let pointerEvents: String
        let visibility: String
    }

    private struct RecordedHit {
        let node: Node
        let rect: CGRect
        let cursor: String
        let pointerEvents: String
    }

    private var fragments: [ObjectIdentifier: [CGRect]] = [:]
    private var nodes: [ObjectIdentifier: Node] = [:]
    private var rendered: [ObjectIdentifier: Rendered] = [:]
    private var paintOrder: [ObjectIdentifier] = []
    private var painted = Set<ObjectIdentifier>()
    private var styles: [ObjectIdentifier: InteractionStyle] = [:]
    private var hits: [RecordedHit] = []

    mutating func register(_ node: Node, cursor: String, pointerEvents: String, visibility: String) {
        guard let element = element(for: node) else { return }
        let id = ObjectIdentifier(element)
        nodes[id] = element
        styles[id] = InteractionStyle(cursor: cursor, pointerEvents: pointerEvents, visibility: visibility)
    }

    mutating func record(
        _ node: Node, bounds: CGRect, usesOwnBounds: Bool, cursor: String, pointerEvents: String, visibility: String
    ) {
        guard let element = element(for: node) else { return }
        let id = ObjectIdentifier(element)
        register(element, cursor: cursor, pointerEvents: pointerEvents, visibility: visibility)
        guard !bounds.isEmpty else { return }
        if rendered.updateValue(Rendered(rect: bounds, usesOwnBounds: usesOwnBounds), forKey: id) == nil,
           painted.insert(id).inserted
        {
            paintOrder.append(id)
        }
    }

    mutating func record(_ node: Node, fragment: CGRect) {
        guard let element = element(for: node), !fragment.isEmpty else { return }
        // Text is painted by a leaf box. Assign its painted rectangle to each
        // element ancestor now, so collecting a link's geometry is O(depth)
        // at paint time rather than O(elements × fragments) afterwards.
        for owner in element.elementAncestors {
            let id = ObjectIdentifier(owner)
            nodes[id] = owner
            fragments[id, default: []].appendFragment(fragment)
            if painted.insert(id).inserted { paintOrder.append(id) }
        }
    }

    mutating func recordHit(
        _ node: Node, bounds: CGRect, clippingTo clip: CGRect, cursor: String, pointerEvents: String
    ) {
        guard let element = element(for: node), !isInert(element) else { return }
        let rect = bounds.intersection(clip)
        guard !rect.isNull, !rect.isEmpty else { return }
        hits.append(RecordedHit(node: element, rect: rect, cursor: cursor, pointerEvents: pointerEvents))
    }

    func apply(to result: inout LayoutResult, candidates: [Node]) {
        var links: [ObjectIdentifier: [LinkRegion]] = [:]
        for node in candidates where !node.excludedFromInteraction && !isHidden(node) {
            let id = ObjectIdentifier(node)
            let rects = rectangles(for: node)
            guard !rects.isEmpty else { continue }
            let href = node.tag == "a" ? node["href"] : nil
            let target = href == nil ? nil : node["target"]
            if let href {
                links[id] = rects.map { LinkRegion(nodeID: id, rect: $0, href: href, target: target) }
            }
            let focus = FocusTarget(id: id, href: href, target: target, rects: rects, tabIndex: node.parsedTabIndex)
            result.programmaticFocusTargets.append(focus)
            if node.parsedTabIndex.map({ $0 >= 0 }) ?? node.naturallyFocusable {
                result.focusTargets.append(focus)
            }
        }
        for id in paintOrder {
            if let regions = links[id] { result.links.append(contentsOf: regions) }
        }
        result.hitRegions = hits.compactMap { hit in
            let id = ObjectIdentifier(hit.node)
            let style = styles[id]
            guard !isHidden(hit.node), (style?.pointerEvents ?? hit.pointerEvents).lowercased() != "none" else { return nil }
            let action = action(for: hit.node)
            let cursor = style?.cursor ?? hit.cursor
            return HitRegion(
                nodeID: id, rect: hit.rect, linkID: action.linkID, focusID: action.focusID,
                cursor: cursor.isEmpty ? (action.linkID == nil ? "auto" : "pointer") : cursor)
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

    private func rectangles(for target: Node) -> [CGRect] {
        let id = ObjectIdentifier(target)
        let fragments = fragments[id] ?? []
        if let rendered = rendered[id], rendered.usesOwnBounds || fragments.isEmpty {
            return [rendered.rect]
        }
        return fragments
    }

    private func element(for node: Node) -> Node? {
        var current: Node? = node
        while let candidate = current {
            if !candidate.tag.hasPrefix("#") { return candidate }
            current = candidate.parent
        }
        return nil
    }

    private func action(for node: Node) -> (linkID: ObjectIdentifier?, focusID: ObjectIdentifier?) {
        guard !node.excludedFromInteraction else { return (nil, nil) }
        var linkID: ObjectIdentifier?
        var focusID: ObjectIdentifier?
        var current: Node? = node
        while let candidate = current {
            if !candidate.excludedFromInteraction {
                if linkID == nil, candidate.tag == "a", candidate["href"] != nil {
                    linkID = ObjectIdentifier(candidate)
                }
                if focusID == nil, candidate.canReceiveInteraction {
                    focusID = ObjectIdentifier(candidate)
                }
            }
            current = candidate.parent
        }
        return (linkID, focusID)
    }

    private func isInert(_ node: Node) -> Bool {
        var current: Node? = node
        while let candidate = current {
            if candidate["inert"] != nil || candidate["hidden"] != nil { return true }
            current = candidate.parent
        }
        return false
    }

    private func isHidden(_ node: Node) -> Bool {
        ["hidden", "collapse"].contains(styles[ObjectIdentifier(node)]?.visibility)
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
