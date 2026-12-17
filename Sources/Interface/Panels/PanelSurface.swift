import AppKit

public struct PanelSurfaceAppearance: Hashable, Sendable {
    public let fill: RGBA
    /// The drop shadow and the one-point ring inside the edge.
    public let shadow: Shadow
}

public enum PanelSurfaceStyle {
    public static func resolve(_ kind: PanelSurface.Kind, _ theme: Theme) -> PanelSurfaceAppearance {
        PanelSurfaceAppearance(
            fill: theme.palette.raised,
            shadow: kind == .menu ? Elevation.popover(theme) : Elevation.tooltip(theme)
        )
    }
}

/// The raised sheet a menu, a dropdown list or a tooltip is drawn on. A `PopoverPanel` shows one in
/// a window of its own; a gallery board shows one in place.
public final class PanelSurface: KitView {
    public enum Kind: Sendable, CaseIterable {
        case menu, tooltip

        public var radius: CGFloat { self == .menu ? Radius.menu : Radius.item }
    }

    public let kind: Kind

    /// The view shown on the surface. It fills the surface and brings its own padding.
    public var content: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let content { addSubview(content) }
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    public init(_ kind: Kind = .menu, content: NSView? = nil) {
        self.kind = kind
        self.content = content
        super.init(frame: .zero)
        if let content { addSubview(content) }
    }

    /// What the surface holds, read by assistive technology. When nil the content's own label is used.
    public var label: String?

    // The surface is the group that holds the panel's content.
    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .group }
    public override func accessibilityLabel() -> String? { label ?? content?.accessibilityLabel() }
    // Content that is not an element itself gives way to the elements it holds.
    public override func accessibilityChildren() -> [Any]? {
        content.map { NSAccessibility.unignoredChildren(from: [$0]) } ?? []
    }

    public override var intrinsicContentSize: NSSize { content?.fittingSize ?? .zero }

    /// The room the shadow needs around the surface, for the window that hosts it.
    public static func shadowMargins(_ shadow: Shadow) -> NSEdgeInsets {
        NSEdgeInsets(
            top: max(0, shadow.blur - shadow.offset),
            left: shadow.blur,
            bottom: shadow.blur + shadow.offset,
            right: shadow.blur
        )
    }

    public override func layout() {
        super.layout()
        content?.frame = bounds
        layer?.shadowPath = CGPath(
            roundedRect: bounds,
            cornerWidth: min(kind.radius, bounds.width / 2),
            cornerHeight: min(kind.radius, bounds.height / 2),
            transform: nil
        )
    }

    public override func refresh() { apply(PanelSurfaceStyle.resolve(kind, interfaceTheme)) }

    public func apply(_ appearance: PanelSurfaceAppearance) {
        guard let layer else { return }
        let shadow = appearance.shadow
        layer.backgroundColor = appearance.fill.cgColor
        layer.cornerRadius = kind.radius
        layer.borderWidth = 1
        layer.borderColor = shadow.ring.cgColor
        layer.masksToBounds = false
        layer.shadowColor = shadow.color.withAlpha(1).cgColor
        layer.shadowOpacity = Float(shadow.color.alpha)
        // A CSS blur is twice a layer's shadow radius, and the view's y axis points up.
        layer.shadowRadius = shadow.blur / 2
        layer.shadowOffset = CGSize(width: 0, height: -shadow.offset)
    }
}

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
