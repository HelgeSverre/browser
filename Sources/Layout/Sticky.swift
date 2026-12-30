import CSS
import DOM
import Foundation
import Graphics

/// CSS Position 3 §3.5. Sticky boxes keep their place in the flow. Painting and measuring move them
/// into the view of their nearest scroll container, but not out of their containing block.
/// Coordinates are those of the page before scrolling and transforms.
final class StickyLayout {
    private struct Port {
        /// Nil for the viewport.
        weak var scroller: Box?
        let area: CGRect
        /// Whether the page scrolls under this port.
        var isPage = false
    }

    fileprivate struct Item {
        let box: Box
        let port: Int
        /// The border box in the flow.
        let place: CGRect
        /// The containing block without the margins of the box.
        let limit: CGRect
        let insets: (top: Double?, right: Double?, bottom: Double?, left: Double?)
        let isRightToLeft: Bool
        /// The nearest sticky ancestors in the same port that carry the box and its containing block.
        let carrier: Int?
        let limitCarrier: Int?
    }

    private struct Level {
        let port: Int
        var carrier: Int?
    }

    private struct Surroundings {
        /// The scroll containers around a box, innermost last.
        var levels: [Level]
        var block: CGRect
        var blockCarrier: Int?
    }

    private var ports: [Port] = []
    private var items: [Item] = []
    private(set) var followsPage = false
    /// The offsets of the inline boxes that a container's lines flatten: of the box itself, and
    /// together with those of its inline ancestors.
    private(set) var inlineOffsets: [ObjectIdentifier: (own: CGPoint, total: CGPoint)] = [:]

    init?(in root: Box, viewport: CGSize) {
        let screen = CGRect(origin: .zero, size: viewport)
        ports = [Port(area: screen, isPage: true), Port(area: screen)]
        let page = Surroundings(levels: [Level(port: 0)], block: screen)
        let fixed = Surroundings(levels: [Level(port: 1)], block: screen)
        var pending = [(root, root.frame, page)]
        while let (box, frame, outer) = pending.popLast() {
            let content = box.formattingContent(in: frame)
            var inner = outer
            if box.isScrollContainer {
                ports.append(Port(scroller: box, area: box.contentBox(in: frame)))
                inner.levels.append(Level(port: ports.count - 1))
            }
            if !box.isInlineContainer, !box.isTableTrack {
                inner.block = box.contentBox(in: box.tableGridFrame(in: frame) ?? frame)
                if box.isTable {
                    inner.block = inner.block.union(box.gridArea(at: content.origin))
                } else if box.isScrollContainer || box === root {
                    inner.block.size.width += box.overflowExtent.width
                    inner.block.size.height += box.overflowExtent.height
                }
                inner.blockCarrier = inner.levels.last?.carrier
            }
            for child in box.children {
                var place = child.isTopLayer || child.isViewportFixed ? fixed : inner
                let local =
                    child.isTopLayer || child.isViewportFixed
                    ? child.frame
                    : child.positionedFrame(at: content.origin, containingBlockSize: content.size)
                if child.outOfFlow, !child.bypassedScrollers.isEmpty {
                    place.levels.removeAll { ports[$0.port].scroller.map(child.bypasses) == true }
                }
                if child.positioning == .sticky { include(child, at: local, in: &place, of: box) }
                if !child.children.isEmpty { pending.append((child, local, place)) }
            }
        }
        if items.isEmpty { return nil }
        followsPage = items.contains { ports[$0.port].isPage }
    }

    private func include(_ box: Box, at frame: CGRect, in place: inout Surroundings, of parent: Box) {
        guard let level = place.levels.last else { return }
        let area = ports[level.port].area
        let insets = (
            top: box.value("top", area.height),
            right: box.value("right", area.width),
            bottom: box.value("bottom", area.height),
            left: box.value("left", area.width)
        )
        guard insets.top != nil || insets.right != nil || insets.bottom != nil || insets.left != nil else {
            return
        }
        var border = frame
        if box.isInlineContainer {
            guard let fragments = box.inlineFragments, let first = fragments.first else { return }
            border = fragments.dropFirst().reduce(first) { $0.union($1) }
                .offsetBy(dx: frame.minX, dy: frame.minY)
        }
        items.append(
            Item(
                box: box,
                port: level.port,
                place: border,
                limit: place.block.inset(by: box.margin),
                insets: insets,
                isRightToLeft: parent.directionKind.isRTL,
                carrier: level.carrier,
                limitCarrier: place.blockCarrier
            )
        )
        place.levels[place.levels.count - 1].carrier = items.count - 1
    }

    /// Return every box to its place in the flow.
    func reset() {
        for item in items { item.box.stickyOffset = .zero }
    }

    /// Move every box to where it sticks at the current scroll positions.
    func update(scroll: Double) {
        inlineOffsets.removeAll(keepingCapacity: true)
        /// The movement of each box together with the ones that carry it.
        var moves: [CGPoint] = []
        moves.reserveCapacity(items.count)
        for item in items {
            let port = ports[item.port]
            let position = port.scroller?.contentScroll ?? CGPoint(x: 0, y: port.isPage ? scroll : 0)
            let carried = item.carrier.map { moves[$0] } ?? .zero
            let limitMove = item.limitCarrier.map { moves[$0] } ?? .zero
            let offset = item.offset(
                from: item.place.offsetBy(dx: carried.x, dy: carried.y),
                inside: item.limit.offsetBy(dx: limitMove.x, dy: limitMove.y),
                view: port.area.offsetBy(dx: position.x, dy: position.y)
            )
            item.box.stickyOffset = offset
            moves.append(CGPoint(x: carried.x + offset.x, y: carried.y + offset.y))
            if item.box.isInlineContainer { includeLines(of: item.box, movedBy: offset) }
        }
    }

    private func includeLines(of box: Box, movedBy offset: CGPoint) {
        guard offset != .zero else { return }
        inlineOffsets[ObjectIdentifier(box.node), default: (.zero, .zero)].own = offset
        var pending = [box]
        while let box = pending.popLast() {
            let id = ObjectIdentifier(box.node)
            let total = inlineOffsets[id]?.total ?? .zero
            inlineOffsets[id, default: (.zero, .zero)].total =
                CGPoint(x: total.x + offset.x, y: total.y + offset.y)
            pending.append(contentsOf: box.children.filter(\.isInlineContainer))
        }
    }

    /// The offset of the text and the decorations of an inline element in its container's lines.
    func lineOffset(of node: Node?) -> CGPoint {
        guard !inlineOffsets.isEmpty, let node else { return .zero }
        return inlineOffsets[ObjectIdentifier(node)]?.total ?? .zero
    }
}

extension Box {
    /// The area of the tracks and cells of a table, which can be larger than the content box.
    fileprivate func gridArea(at origin: CGPoint) -> CGRect {
        children.reduce(CGRect.null) { area, child in
            guard !child.outOfFlow, !isTable || child.isTableTrack else { return area }
            let place = child.frame.offsetBy(dx: origin.x, dy: origin.y)
            return area.union(child.isTableTrack ? place.union(child.gridArea(at: place.origin)) : place)
        }
    }
}

extension StickyLayout.Item {
    fileprivate func offset(from place: CGRect, inside limit: CGRect, view: CGRect) -> CGPoint {
        /// The start edge wins if the box does not fit between the insets.
        func move(
            _ box: (start: Double, end: Double),
            in limit: (start: Double, end: Double),
            view: (start: Double, end: Double),
            insets: (start: Double?, end: Double?),
            endWins: Bool
        ) -> Double {
            var offset = 0.0
            func holdStart() {
                guard let inset = insets.start else { return }
                let distance = view.start + inset - box.start - offset
                offset += min(max(0, distance), max(0, limit.end - box.end - offset))
            }
            func holdEnd() {
                guard let inset = insets.end else { return }
                let distance = view.end - inset - box.end - offset
                offset += max(min(0, distance), min(0, limit.start - box.start - offset))
            }
            if endWins {
                holdStart()
                holdEnd()
            } else {
                holdEnd()
                holdStart()
            }
            return offset
        }
        return CGPoint(
            x: move(
                (place.minX, place.maxX),
                in: (limit.minX, limit.maxX),
                view: (view.minX, view.maxX),
                insets: (insets.left, insets.right),
                endWins: isRightToLeft
            ),
            y: move(
                (place.minY, place.maxY),
                in: (limit.minY, limit.maxY),
                view: (view.minY, view.maxY),
                insets: (insets.top, insets.bottom),
                endWins: false
            )
        )
    }
}
