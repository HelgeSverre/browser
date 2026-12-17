import AppKit

/// Draws one `Icon` as a stroked shape layer. It is decorative: it takes no pointer events and is not
/// an accessibility element.
public final class IconView: KitView {
    public var icon: Icon {
        didSet { if icon != oldValue { needsLayout = true } }
    }

    /// Side of the square the icon is drawn in, in points.
    public var side: CGFloat {
        didSet {
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    /// A fixed colour. When nil the icon uses the theme's secondary text colour.
    public var ink: RGBA? {
        didSet { if ink != oldValue { needsDisplay = true } }
    }

    /// A stroke width in box units that replaces the icon's own, for a glyph drawn heavier as a mark.
    public var lineWidth: CGFloat? {
        didSet { if lineWidth != oldValue { needsLayout = true } }
    }

    private let shape = CAShapeLayer()

    public init(_ icon: Icon, side: CGFloat = 17) {
        self.icon = icon
        self.side = side
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        shape.fillColor = nil
        shape.lineCap = .round
        shape.lineJoin = .round
        layer?.addSublayer(shape)
        setAccessibilityElement(false)
    }

    public override var intrinsicContentSize: NSSize { NSSize(width: side, height: side) }
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // The glyph stays `side` points wide and is centred in the view.
        shape.frame = NSRect(
            x: ((bounds.width - side) / 2).rounded(),
            y: ((bounds.height - side) / 2).rounded(),
            width: side,
            height: side
        )
        shape.path = icon.path(side: side)
        shape.lineWidth = (lineWidth ?? icon.lineWidth) * side / Icon.box
        CATransaction.commit()
    }

    public override func refresh() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.strokeColor = (ink ?? interfaceTheme.palette.text2).cgColor
        CATransaction.commit()
    }
}
