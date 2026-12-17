import AppKit

/// The side of its anchor a panel opens on.
public enum PopoverEdge: Sendable, CaseIterable {
    case below, above, trailing, leading

    var opposite: PopoverEdge {
        switch self {
        case .below: .above
        case .above: .below
        case .trailing: .leading
        case .leading: .trailing
        }
    }
}

/// How a panel lines up with its anchor along the edge it opens on.
public enum PopoverAlignment: Sendable, CaseIterable {
    case start, center, end
}

public enum PopoverPlacement {
    /// The frame of a panel of `size` opened from `anchor`, in coordinates whose y axis points up.
    /// The panel flips to the opposite edge when it does not fit inside `bounds` and the other side
    /// has room, and it is moved along the edge to stay inside `bounds`, `margin` in from its top
    /// and bottom.
    ///
    /// A `maximumHeight` says the content scrolls, so the panel may be shorter than `size`: never
    /// taller than `maximumHeight` or than `bounds` less the margins, and, when it fits on neither
    /// side of the anchor, as tall as the room on the side with more room. Without one the panel
    /// keeps its height.
    public static func frame(
        size: NSSize,
        anchor: NSRect,
        edge: PopoverEdge,
        alignment: PopoverAlignment = .start,
        gap: CGFloat,
        within bounds: NSRect,
        maximumHeight: CGFloat? = nil,
        margin: CGFloat = 0
    ) -> (frame: NSRect, edge: PopoverEdge) {
        let inner = bounds.insetBy(dx: 0, dy: margin)
        var height = size.height
        if let maximumHeight { height = max(0, min(height, maximumHeight, inner.height)) }
        func origin(_ edge: PopoverEdge) -> NSPoint {
            switch edge {
            case .below, .above:
                let x =
                    switch alignment {
                    case .start: anchor.minX
                    case .center: anchor.midX - size.width / 2
                    case .end: anchor.maxX - size.width
                    }
                return NSPoint(x: x, y: edge == .below ? anchor.minY - gap - height : anchor.maxY + gap)
            case .trailing, .leading:
                let y =
                    switch alignment {
                    case .start: anchor.maxY - height
                    case .center: anchor.midY - height / 2
                    case .end: anchor.minY
                    }
                return NSPoint(
                    x: edge == .trailing ? anchor.maxX + gap : anchor.minX - gap - size.width,
                    y: y
                )
            }
        }
        /// The height there is for the panel between the anchor and the edge of the bounds.
        func room(_ edge: PopoverEdge) -> CGFloat {
            edge == .below ? anchor.minY - gap - inner.minY : inner.maxY - anchor.maxY - gap
        }
        func fits(_ edge: PopoverEdge) -> Bool {
            switch edge {
            case .below, .above: return height <= room(edge)
            case .trailing: return origin(edge).x + size.width <= bounds.maxX
            case .leading: return origin(edge).x >= bounds.minX
            }
        }
        var chosen = !fits(edge) && fits(edge.opposite) ? edge.opposite : edge
        if maximumHeight != nil, edge == .below || edge == .above, !fits(chosen) {
            // Neither side has room for all of it: it takes the side with more and scrolls.
            chosen = room(edge.opposite) > room(edge) ? edge.opposite : edge
            height = max(0, room(chosen).rounded(.down))
        }
        var point = origin(chosen)
        point.x = max(bounds.minX, min(point.x, bounds.maxX - size.width))
        point.y = max(inner.minY, min(point.y, inner.maxY - height))
        return (
            NSRect(
                origin: NSPoint(x: point.x.rounded(), y: point.y.rounded()),
                size: NSSize(width: size.width, height: height)
            ),
            chosen
        )
    }
}
