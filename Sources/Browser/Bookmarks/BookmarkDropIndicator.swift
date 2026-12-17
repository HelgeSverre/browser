import AppKit
import Interface
import Profile
import Workspace

/// The mark of a drop: a thin line in the space between two items, or a frame around the folder
/// that takes the piece. It is decoration: the pointer passes through it and assistive technology
/// does not meet it.
@MainActor
final class BookmarkDropIndicator: NSView {
    enum Shape: Equatable {
        case line
        case frame(radius: CGFloat)
    }

    static let lineWidth: CGFloat = 2
    private static let frameWidth: CGFloat = 1.5
    private static let frameFillAlpha = 0.12

    private(set) var shape = Shape.line

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        isHidden = true
        setAccessibilityElement(false)
        setAccessibilityIdentifier("bookmark-drop")
    }

    required init?(coder: NSCoder) { nil }

    /// Shows the mark at `frame` of `parent`, above everything else `parent` holds.
    func show(_ shape: Shape, at frame: NSRect, in parent: NSView) {
        if superview !== parent || parent.subviews.last !== self {
            parent.addSubview(self, positioned: .above, relativeTo: nil)
        }
        self.shape = shape
        self.frame = frame
        isHidden = false
        needsDisplay = true
    }

    func hide() { isHidden = true }

    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateLayer() {
        let accent = interfaceTheme.palette.accent
        switch shape {
        case .line:
            layer?.backgroundColor = accent.cgColor
            layer?.cornerRadius = Self.lineWidth / 2
            layer?.borderWidth = 0
        case .frame(let radius):
            layer?.backgroundColor = accent.withAlpha(Self.frameFillAlpha).cgColor
            layer?.cornerRadius = radius
            layer?.borderWidth = Self.frameWidth
            layer?.borderColor = accent.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
