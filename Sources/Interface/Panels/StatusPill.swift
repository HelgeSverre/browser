import AppKit

extension Elevation {
    /// The shadow of a pill laid over content, lower and tighter than a popover's.
    public static func status(_ theme: Theme) -> Shadow {
        Shadow(
            color: theme.scheme == .dark ? RGBA(0x000000, alpha: 0.35) : RGBA(0x14161C, alpha: 0.12),
            offset: 4,
            blur: 12,
            ring: theme.palette.outline
        )
    }
}

public struct StatusPillAppearance: Hashable, Sendable {
    public let fill: RGBA
    /// The ink of each run, in order: the quiet prefix, the primary text and the quieter tail.
    public let prefix, primary, tail: RGBA
    /// The drop shadow and the one-point ring inside the edge.
    public let shadow: Shadow
}

public enum StatusPillStyle {
    public static let height = Height.barItem
    public static let padding = Space.x10
    public static let radius = Radius.tab
    public static let text = TextStyle.label
    /// Space between the pill and the edges of the area it is laid over.
    public static let inset = Space.x6
    /// How long the pill stays after what it describes has gone, so moving from one thing to the next
    /// does not make it flicker.
    public static let hideDelay: TimeInterval = 0.15
    /// How long the pill takes to fade out once the delay has ended.
    public static let fadeDuration: TimeInterval = 0.15

    public static func resolve(_ theme: Theme) -> StatusPillAppearance {
        let palette = theme.palette
        return StatusPillAppearance(
            fill: palette.surface,
            prefix: palette.text3,
            primary: palette.text,
            tail: palette.text2,
            shadow: Elevation.status(theme)
        )
    }

    /// The width each run is given in a pill `width` wide, for runs that want `natural` widths, in order.
    /// Each run keeps its whole width while there is room, and the last run that does not fit is cut:
    /// the tail first, the primary text only when it does not fit even without the tail.
    public static func runWidths(_ natural: [CGFloat], within width: CGFloat) -> [CGFloat] {
        var room = max(0, width - 2 * padding)
        return natural.map { wanted in
            let given = min(max(0, wanted), room)
            room -= given
            return given
        }
    }
}

public enum StatusPillPlacement {
    /// The frame of a pill that would be `width` wide, laid over `area`, in coordinates whose y axis
    /// points up. It sits `StatusPillStyle.inset` in from the bottom leading corner and is at most half
    /// the area wide. When `pointer` is inside that frame, the pill takes the bottom trailing corner
    /// instead, so it never covers what is under the pointer.
    public static func frame(width: CGFloat, in area: NSRect, avoiding pointer: NSPoint? = nil) -> NSRect {
        let inset = StatusPillStyle.inset
        let fitted = max(0, min(width, (area.width / 2 - inset).rounded(.down)))
        let leading = NSRect(
            x: area.minX + inset,
            y: area.minY + inset,
            width: fitted,
            height: StatusPillStyle.height
        )
        guard let pointer, leading.contains(pointer) else { return leading }
        return NSRect(
            x: area.maxX - inset - fitted,
            y: leading.minY,
            width: fitted,
            height: leading.height
        )
    }
}

/// One line of status laid over content, such as where something under the pointer leads: a quiet
/// prefix, the primary text and a quieter tail. A line too long for the pill is cut at the end of the
/// tail with an ellipsis.
///
/// It is decoration: it takes no pointer events, so what is under it still receives them, and it is
/// not in the accessibility tree, because the thing it describes carries the same information.
public final class StatusPill: KitView {
    public var prefix: String {
        didSet { update() }
    }

    public var primary: String {
        didSet { update() }
    }

    public var tail: String {
        didSet { update() }
    }

    /// The labels of the prefix, the primary text and the tail, in order.
    let runs = [
        Label(style: StatusPillStyle.text), Label(style: StatusPillStyle.text),
        Label(style: StatusPillStyle.text),
    ]

    public init(prefix: String = "", primary: String = "", tail: String = "") {
        self.prefix = prefix
        self.primary = primary
        self.tail = tail
        super.init(frame: .zero)
        setAccessibilityElement(false)
        for label in runs {
            label.takesPointer = false
            label.setAccessibilityElement(false)
            addSubview(label)
        }
        update()
    }

    /// The whole line, as it would read uncut.
    public var text: String { prefix + primary + tail }

    private func update() {
        for (label, text) in zip(runs, [prefix, primary, tail]) { label.text = text }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private var naturalWidths: [CGFloat] { runs.map { $0.text.isEmpty ? 0 : $0.textWidth } }

    /// The size that shows the whole line. A pill given less width cuts its tail.
    public override var intrinsicContentSize: NSSize {
        NSSize(
            width: naturalWidths.reduce(2 * StatusPillStyle.padding, +),
            height: StatusPillStyle.height
        )
    }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override func accessibilityChildren() -> [Any]? { [] }

    public override func layout() {
        super.layout()
        var x = StatusPillStyle.padding
        for (label, width) in zip(runs, StatusPillStyle.runWidths(naturalWidths, within: bounds.width)) {
            // A run with no room, or no text, is not drawn at all.
            label.isHidden = width < 1
            label.place(textX: x, width: width, parentHeight: bounds.height)
            x += width
        }
        layer?.shadowPath = CGPath(
            roundedRect: bounds,
            cornerWidth: min(StatusPillStyle.radius, bounds.width / 2),
            cornerHeight: min(StatusPillStyle.radius, bounds.height / 2),
            transform: nil
        )
    }

    public override func refresh() { apply(StatusPillStyle.resolve(interfaceTheme)) }

    public func apply(_ appearance: StatusPillAppearance) {
        guard let layer else { return }
        let shadow = appearance.shadow
        layer.backgroundColor = appearance.fill.cgColor
        layer.cornerRadius = StatusPillStyle.radius
        layer.borderWidth = 1
        layer.borderColor = shadow.ring.cgColor
        layer.masksToBounds = false
        layer.shadowColor = shadow.color.withAlpha(1).cgColor
        layer.shadowOpacity = Float(shadow.color.alpha)
        // A CSS blur is twice a layer's shadow radius, and the view's y axis points up.
        layer.shadowRadius = shadow.blur / 2
        layer.shadowOffset = CGSize(width: 0, height: -shadow.offset)
        for (label, ink) in zip(runs, [appearance.prefix, appearance.primary, appearance.tail]) {
            label.ink = ink
        }
    }
}
