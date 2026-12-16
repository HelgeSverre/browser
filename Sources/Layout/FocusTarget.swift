import CoreGraphics
import DOM
import Graphics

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

/// Retain only curved boundaries in addition to the rectangular intersection.
struct HitClip: Sendable {
    var bounds: CGRect
    var curves: [(rect: CGRect, radii: CornerRadii)] = []

    func intersecting(_ rect: CGRect, radii: CornerRadii) -> Self {
        var result = self
        result.bounds = bounds.intersection(rect)
        if radii != .zero, !result.bounds.isEmpty { result.curves.append((rect, radii)) }
        return result
    }
}

/// A painted element area used for pointer targeting.
package struct HitRegion: Sendable {
    package let nodeID: ObjectIdentifier
    let clip: HitClip
    package var rect: CGRect { clip.bounds }

    package func contains(_ point: CGPoint) -> Bool {
        rect.contains(point) && clip.curves.allSatisfy { $0.radii.path(in: $0.rect).contains(point) }
    }

    package let linkID: ObjectIdentifier?
    package let focusID: ObjectIdentifier?
    package let cursor: String
}

/// Keep inline fragments associated with the element that owns them, even
/// when the line breaks change on resize. Paint order is retained separately
/// for pointer targeting and link activation.
struct InteractionGeometry {
    private let inlineOutlines: Set<ObjectIdentifier>

    init(inlineOutlines: Set<ObjectIdentifier>) {
        self.inlineOutlines = inlineOutlines
    }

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
        let clip: HitClip
        let cursor: String
        let pointerEvents: String
    }

    private var fragments: [ObjectIdentifier: [CGRect]] = [:]
    private var rendered: [ObjectIdentifier: Rendered] = [:]
    private var paintOrder: [ObjectIdentifier] = []
    private var painted = Set<ObjectIdentifier>()
    private var styles: [ObjectIdentifier: InteractionStyle] = [:]
    private var hits: [RecordedHit] = []

    mutating func record(
        _ node: Node,
        bounds: CGRect,
        usesOwnBounds: Bool,
        cursor: String,
        pointerEvents: String,
        visibility: String
    ) {
        guard !node.tag.hasPrefix("#") else { return }
        let id = ObjectIdentifier(node)
        styles[id] = InteractionStyle(cursor: cursor, pointerEvents: pointerEvents, visibility: visibility)
        guard node.canReceiveInteraction else { return }
        guard !bounds.isEmpty else { return }
        if rendered.updateValue(Rendered(rect: bounds, usesOwnBounds: usesOwnBounds), forKey: id) == nil,
            painted.insert(id).inserted
        {
            paintOrder.append(id)
        }
    }

    mutating func record(_ node: Node, fragment: CGRect) {
        guard !fragment.isEmpty else { return }
        // The inline formatter supplies the real element, including for
        // generated text. Outlines and keyboard focus use the same line boxes.
        var current: Node? = node
        while let owner = current {
            current = owner.parent
            let id = ObjectIdentifier(owner)
            guard owner.canReceiveInteraction || inlineOutlines.contains(id) else { continue }
            fragments[id, default: []].appendFragment(fragment)
            if painted.insert(id).inserted { paintOrder.append(id) }
        }
    }

    mutating func recordHit(
        _ node: Node,
        bounds: CGRect,
        clippingTo clip: HitClip,
        radii: CornerRadii = .zero,
        cursor: String,
        pointerEvents: String
    ) {
        guard !node.tag.hasPrefix("#") else { return }
        let region = clip.intersecting(bounds, radii: radii)
        guard !region.bounds.isEmpty else { return }
        hits.append(RecordedHit(node: node, clip: region, cursor: cursor, pointerEvents: pointerEvents))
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
            let focus = FocusTarget(
                id: id,
                href: href,
                target: target,
                rects: rects,
                tabIndex: node.parsedTabIndex
            )
            result.programmaticFocusTargets.append(focus)
            if focus.tabIndex.map({ $0 >= 0 }) ?? node.naturallyFocusable {
                result.focusTargets.append(focus)
            }
        }
        for id in paintOrder {
            if let regions = links[id] { result.links.append(contentsOf: regions) }
        }
        result.hitRegions = hits.compactMap { hit in
            let id = ObjectIdentifier(hit.node)
            let style = styles[id]
            guard !isHidden(hit.node), (style?.pointerEvents ?? hit.pointerEvents).lowercased() != "none"
            else { return nil }
            guard let action = action(for: hit.node) else { return nil }
            let cursor = style?.cursor ?? hit.cursor
            return HitRegion(
                nodeID: id,
                clip: hit.clip,
                linkID: action.linkID,
                focusID: action.focusID,
                cursor: cursor.isEmpty ? (action.linkID == nil ? "auto" : "pointer") : cursor
            )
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

    func outlineRects(for box: Box, bounds: CGRect) -> [CGRect] {
        if box.display == "inline", let runs = fragments[ObjectIdentifier(box.node)] { return runs }
        return [bounds]
    }

    private func action(for node: Node) -> (linkID: ObjectIdentifier?, focusID: ObjectIdentifier?)? {
        var linkID: ObjectIdentifier?
        var focusID: ObjectIdentifier?
        var current: Node? = node
        while let candidate = current {
            if candidate["inert"] != nil || candidate["hidden"] != nil { return nil }
            if linkID == nil, candidate.tag == "a", candidate["href"] != nil {
                linkID = ObjectIdentifier(candidate)
            }
            if focusID == nil, candidate.canReceiveInteraction, !candidate.excludedFromInteraction {
                focusID = ObjectIdentifier(candidate)
            }
            current = candidate.parent
        }
        return (linkID, focusID)
    }

    private func isHidden(_ node: Node) -> Bool {
        ["hidden", "collapse"].contains(styles[ObjectIdentifier(node)]?.visibility)
    }
}

extension Array where Element == CGRect {
    fileprivate mutating func appendFragment(_ rect: CGRect) {
        if let previous = last, previous.minY == rect.minY, previous.height == rect.height,
            previous.maxX >= rect.minX, rect.maxX >= previous.minX
        {
            self[endIndex - 1] = previous.union(rect)
        } else {
            append(rect)
        }
    }
}
