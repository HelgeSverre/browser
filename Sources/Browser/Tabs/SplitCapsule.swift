import AppKit
import Interface
import Workspace

/// What a split's two tabs share in the strip: the ring of the selected item, a mark for how the
/// pages are placed and one close mark, which closes the page that has the focus. The halves are
/// tab items of their own, drawn over it.
///
/// Among compact tabs a pair that is not selected is drawn here alone, as one mark made of both
/// pages' marks.
///
/// To assistive technology the capsule is the tab: one element named after both pages, which
/// holds the halves and the close mark and offers an action for each page.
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

    /// The titles of the two pages, the left or top one first, and which of them has the focus.
    var titles = ["", ""]
    var activeIndex = 0
    /// The halves shown, which the element holds. Empty while the pair is one mark.
    var halves: [NSView] = []
    var onPress: () -> Void = {}
    var onShowMenu: () -> Void = {}
    /// What the pair offers without a pointer: focusing or closing either page, moving the pair
    /// and the commands of its split.
    var moreActions: [NSAccessibilityCustomAction] = []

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
    }

    // MARK: Accessibility

    override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { .tabButtonSubrole }
    override func accessibilityLabel() -> String? { titles.joined(separator: ", ") }
    override func accessibilityValue() -> Any? { isSelected ? 1 : 0 }
    override func isAccessibilitySelected() -> Bool { isSelected }
    override func accessibilityHelp() -> String? {
        let placing = axis == .sideBySide ? "side by side" : "stacked"
        let side =
            axis == .sideBySide
            ? (activeIndex == 0 ? "left" : "right") : (activeIndex == 0 ? "top" : "bottom")
        return "Two pages \(placing). \(titles[activeIndex]), the \(side) one, has the focus."
    }
    override func accessibilityChildren() -> [Any]? {
        NSAccessibility.unignoredChildren(from: halves + (close.isHidden ? [] : [close]))
    }
    override func accessibilityPerformPress() -> Bool {
        onPress()
        return true
    }
    override func accessibilityPerformShowMenu() -> Bool {
        onShowMenu()
        return true
    }
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        moreActions.isEmpty ? nil : moreActions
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
