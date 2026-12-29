import AppKit
import Interface
import Workspace

/// What a split's two tabs share in the strip: the ring of the selected item, a mark for how the
/// pages are placed and one close mark, which closes the page that has the focus. The halves are
/// tab items of their own, drawn over it.
///
/// Among compact tabs a pair that is not selected is drawn here alone, as one mark made of both
/// pages' marks.
@MainActor
final class SplitCapsule: InteractiveView {
    /// One page's part of the composite mark.
    struct Tile: Equatable {
        var image: NSImage?
        var hue: Hue
    }

    var axis = TabSplit.Axis.sideBySide {
        didSet {
            mark.icon = axis == .sideBySide ? .splitSide : .splitStacked
            needsLayout = true
        }
    }
    var isSelected = false {
        didSet { needsDisplay = true }
    }
    /// Both pages' marks while the pair is one mark, or nil while it shows its halves.
    var composite: [Tile]? {
        didSet {
            guard composite != oldValue else { return }
            needsLayout = true
            needsDisplay = true
        }
    }
    /// Where the orientation mark and the close mark go, in the capsule's own coordinates.
    var markFrame = CGRect.zero {
        didSet { needsLayout = true }
    }
    var closeFrame = CGRect.zero {
        didSet { needsLayout = true }
    }

    let close = IconButton(.close, label: "Close", size: .mini)
    private let mark = IconView(.splitSide, side: TabStripLayout.pairMark)
    private let tiles = [CALayer(), CALayer()]

    static let compositeSide: CGFloat = 16
    private static let compositeGap: CGFloat = 2

    init() {
        super.init(frame: .zero)
        addSubview(mark)
        addSubview(close)
        for tile in tiles {
            tile.cornerRadius = 2
            tile.masksToBounds = true
            tile.contentsGravity = .resizeAspectFill
            layer?.addSublayer(tile)
        }
        setAccessibilityElement(false)
    }

    override var isFlipped: Bool { true }

    /// Only the close mark takes presses here. Every other press goes to the strip, which selects
    /// and drags.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point), hit === close || hit.isDescendant(of: close) else { return nil }
        return hit
    }

    private var showsClose: Bool {
        composite == nil && (isSelected || interaction.contains(.hovered))
    }

    override func layout() {
        super.layout()
        mark.frame = markFrame
        close.frame = closeFrame
        mark.isHidden = composite != nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let side = Self.compositeSide
        let part = (side - Self.compositeGap) / 2
        let origin = CGPoint(
            x: ((bounds.width - side) / 2).rounded(),
            y: ((bounds.height - side) / 2).rounded()
        )
        for (index, tile) in tiles.enumerated() {
            tile.isHidden = composite == nil
            let offset = CGFloat(index) * (part + Self.compositeGap)
            tile.frame =
                axis == .sideBySide
                ? CGRect(x: origin.x + offset, y: origin.y, width: part, height: side)
                : CGRect(x: origin.x, y: origin.y + offset, width: side, height: part)
        }
        CATransaction.commit()
    }

    override func refresh() {
        let palette = interfaceTheme.palette
        let hovered = !interaction.isDisjoint(with: [.hovered, .pressed])
        layer?.cornerRadius = TabItemStyle.radius
        layer?.backgroundColor = (hovered && !isSelected ? palette.hover : .clear).cgColor
        layer?.borderWidth = isSelected ? 1 : 0
        layer?.borderColor = palette.border.cgColor
        mark.ink = palette.text3
        close.isHidden = !showsClose
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, tile) in tiles.enumerated() {
            guard let part = composite.flatMap({ $0.indices.contains(index) ? $0[index] : nil }) else {
                continue
            }
            tile.contents = part.image
            tile.backgroundColor = part.image == nil ? interfaceTheme.hue(part.hue).solid.cgColor : nil
        }
        CATransaction.commit()
    }
}
