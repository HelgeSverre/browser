import AppKit

/// A view whose height depends on the width it is given, such as one that wraps text.
@MainActor
public protocol HeightForWidth {
    /// The height the view needs at a width.
    func height(forWidth width: CGFloat) -> CGFloat
}

/// Static text in a kit text style that wraps onto as many lines as its width needs.
public final class WrappedLabel: NSTextField {
    public var text: String {
        get { stringValue }
        set { stringValue = newValue }
    }

    public var ink: RGBA? {
        didSet { textColor = ink?.nsColor }
    }

    public init(style: TextStyle, alignment: NSTextAlignment = .natural) {
        super.init(frame: .zero)
        isEditable = false
        isSelectable = false
        isBezeled = false
        isBordered = false
        drawsBackground = false
        font = style.font
        self.alignment = alignment
        maximumNumberOfLines = 0
        cell?.wraps = true
        cell?.isScrollable = false
        cell?.lineBreakMode = .byWordWrapping
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // The cell is the element assistive technology meets, so it is the one that is named.
    public override func setAccessibilityIdentifier(_ identifier: String?) {
        super.setAccessibilityIdentifier(identifier)
        cell?.setAccessibilityIdentifier(identifier)
    }

    /// The size of the text wrapped to a width that includes the cell's inset on both sides.
    public func size(forWidth width: CGFloat) -> NSSize {
        let size =
            cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: max(0, width), height: 10_000)) ?? .zero
        return NSSize(width: min(max(0, width), ceil(size.width)), height: ceil(size.height))
    }
}
