import Foundation
import Workspace

/// Where the two panes of a split and their divider go in the page area, as a pure function of the
/// area's size and the split. Rectangles have their origin at the top left of the page area.
struct SplitLayout: Equatable {
    /// The line between the panes.
    static let divider: CGFloat = 1
    /// What a press may hit to drag the divider, centred on the line.
    static let dividerTarget: CGFloat = 9
    /// The strip at the top of each pane that names its page.
    static let caption: CGFloat = 22
    /// The narrowest a pane may be side by side, and the shortest it may be stacked, caption included.
    static let minimumWidth: CGFloat = 320
    static let minimumHeight: CGFloat = 200
    /// How close to an edge of the page, as a share of that side's length, a held tab asks for a
    /// split there.
    static let edgeZone: CGFloat = 0.25
    /// What one keyboard step moves the divider by.
    static let step = 0.05

    enum Side: Equatable {
        case first, second
    }

    /// An edge of the page a tab can be dropped on, in the order that settles a tie.
    enum Edge: CaseIterable, Equatable {
        case left, right, top, bottom

        var axis: TabSplit.Axis { self == .left || self == .right ? .sideBySide : .stacked }
        /// Whether a tab dropped here becomes the left or top page.
        var isLeading: Bool { self == .left || self == .top }
    }

    /// The left or top pane, caption included. Nil while only the other pane fits.
    var first: CGRect?
    /// The right or bottom pane, caption included. Nil while only the other pane fits.
    var second: CGRect?
    /// The line between the panes. Nil while only one pane fits.
    var divider: CGRect?
    /// The first pane's share as it is drawn, after the pane minimums.
    var fraction: Double

    /// Whether two usable panes do not fit, so only the active one is shown.
    var isCollapsed: Bool { divider == nil }

    func pane(_ side: Side) -> CGRect? { side == .first ? first : second }

    /// The part of a pane below its caption, where the page is.
    func content(_ side: Side) -> CGRect? {
        pane(side).map { pane in
            let caption = min(Self.caption, pane.height)
            return CGRect(
                x: pane.minX,
                y: pane.minY + caption,
                width: pane.width,
                height: pane.height - caption
            )
        }
    }

    func caption(_ side: Side) -> CGRect? {
        pane(side).map {
            CGRect(x: $0.minX, y: $0.minY, width: $0.width, height: min(Self.caption, $0.height))
        }
    }

    /// The pane a point is in. A point on the divider is in neither.
    func side(at point: CGPoint) -> Side? {
        if first?.contains(point) == true { return .first }
        if second?.contains(point) == true { return .second }
        return nil
    }

    /// The panes share the area along the split's axis: the first one gets `fraction` of what the
    /// divider leaves, moved as little as it takes to keep both at their minimum. When two minimum
    /// panes do not fit, the active one takes the whole area.
    static func frames(in size: CGSize, axis: TabSplit.Axis, fraction: Double, active: Side) -> SplitLayout {
        let whole = CGRect(origin: .zero, size: size)
        let length = axis == .sideBySide ? size.width : size.height
        let minimum = axis == .sideBySide ? minimumWidth : minimumHeight
        let room = length - divider
        guard room >= 2 * minimum else {
            return SplitLayout(
                first: active == .first ? whole : nil,
                second: active == .second ? whole : nil,
                divider: nil,
                fraction: fraction
            )
        }
        let lead = min(max((room * fraction).rounded(), minimum), room - minimum)
        func span(_ start: CGFloat, _ extent: CGFloat) -> CGRect {
            axis == .sideBySide
                ? CGRect(x: start, y: 0, width: extent, height: size.height)
                : CGRect(x: 0, y: start, width: size.width, height: extent)
        }
        return SplitLayout(
            first: span(0, lead),
            second: span(lead + divider, room - lead),
            divider: span(lead, divider),
            fraction: Double(lead / room)
        )
    }

    /// The first pane's share when the divider is dragged to `position` along the split's axis,
    /// before the pane minimums.
    static func fraction(forDividerAt position: CGFloat, in size: CGSize, axis: TabSplit.Axis) -> Double {
        let room = (axis == .sideBySide ? size.width : size.height) - divider
        guard room > 0 else { return 0.5 }
        return Double(min(max((position - divider / 2) / room, 0), 1))
    }

    /// The edge of the page a point asks for: the nearest one, measured as a share of the page's
    /// width or height so a wide page and a tall one behave alike, when it is nearer than
    /// `edgeZone`. A tie goes to the earlier edge of `Edge.allCases`. The middle asks for none.
    static func edge(at point: CGPoint, in size: CGSize) -> Edge? {
        guard size.width > 0, size.height > 0, CGRect(origin: .zero, size: size).contains(point) else {
            return nil
        }
        let distances: [(Edge, CGFloat)] = [
            (.left, point.x / size.width),
            (.right, 1 - point.x / size.width),
            (.top, point.y / size.height),
            (.bottom, 1 - point.y / size.height),
        ]
        var nearest = distances[0]
        for candidate in distances.dropFirst() where candidate.1 < nearest.1 { nearest = candidate }
        return nearest.1 < edgeZone ? nearest.0 : nil
    }

    /// The half of the page a tab dropped on an edge would take.
    static func half(_ edge: Edge, in size: CGSize) -> CGRect {
        switch edge {
        case .left: CGRect(x: 0, y: 0, width: size.width / 2, height: size.height)
        case .right: CGRect(x: size.width / 2, y: 0, width: size.width / 2, height: size.height)
        case .top: CGRect(x: 0, y: 0, width: size.width, height: size.height / 2)
        case .bottom: CGRect(x: 0, y: size.height / 2, width: size.width, height: size.height / 2)
        }
    }
}
