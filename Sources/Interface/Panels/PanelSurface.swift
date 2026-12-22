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
            shadow: kind == .tooltip ? Elevation.tooltip(theme) : Elevation.popover(theme)
        )
    }
}

/// The raised sheet a menu, a dropdown list or a tooltip is drawn on. A `PopoverPanel` shows one in
/// a window of its own; a gallery board shows one in place.
public final class PanelSurface: KitView {
    public enum Kind: Sendable, CaseIterable {
        /// A list of commands or options, a tooltip, and a panel of controls such as a prompt.
        case menu, tooltip, popover

        public var radius: CGFloat {
            switch self {
            case .menu: Radius.menu
            case .tooltip: Radius.item
            case .popover: Radius.card
            }
        }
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
