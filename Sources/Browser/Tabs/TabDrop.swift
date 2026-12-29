import AppKit
import Workspace

/// Where a tab or a group dragged along the strip lands, as a pure function of the strip, its
/// layout and the place the dragged piece is held at.
///
/// A drag has a fixed list of slots: every place the piece can end, each with the frame the piece
/// would have there. The piece lands in the slot nearest to where it is held. Slots are listed in
/// strip order, so two neighbours are told apart by the point midway between their centres: a
/// piece held before that point takes the first and one held after it takes the second.
///
/// At an edge of a group two slots share one place in the order, one inside the group and one
/// outside it, and the same rule decides between them. A tab whose centre is on the group's side
/// of the midpoint joins, or stays in, the group.
enum TabDrop {
    /// One change to the strip that a drop commits.
    enum Move: Equatable {
        /// The arguments of `TabStrip.move(_:to:joining:)`.
        case tab(TabID, to: Int, joining: GroupID?)
        /// The arguments of `TabStrip.moveGroup(_:before:)`.
        case group(GroupID, before: TabID?)

        func apply(to strip: inout TabStrip) {
            switch self {
            case .tab(let id, let index, let group): strip.move(id, to: index, joining: group)
            case .group(let id, let anchor): strip.moveGroup(id, before: anchor)
            }
        }
    }

    /// A place the dragged piece can end.
    struct Slot: Equatable {
        let move: Move
        /// Where the piece is drawn after the move: a tab's frame, or the stretch of a group from
        /// its chip to its last shown tab.
        let frame: CGRect
    }

    /// The slots for a tab, in strip order.
    ///
    /// Between two tabs of one group there is one slot, in that group. Anywhere else there are up
    /// to three: at the end of the group before, outside every group, and at the start of the
    /// group after. A collapsed group takes no tab. A tab that is alone in its group keeps the
    /// group wherever it lands outside another, so a short drag does not dissolve it. A pinned tab
    /// has one slot at each place in the pinned run and none elsewhere; any other tab has none in
    /// the pinned run. A tab of a split moves with the other one, so its slots are places for the
    /// pair, and no tab has a slot between the two tabs of a split.
    ///
    /// - Parameter arranged: The layout of a strip. Every slot's frame is read from the layout of
    ///   the strip after that slot's move, so a slot is exactly what a drop there shows.
    static func slots(
        forTab id: TabID,
        in strip: TabStrip,
        arranged: (TabStrip) -> TabStripLayout
    ) -> [Slot] {
        guard let dragged = strip.tabs.first(where: { $0.id == id }) else { return [] }
        let unit = strip.unit(of: id)
        let others = strip.tabs.filter { !unit.contains($0.id) }
        let own = dragged.group.flatMap { group in others.contains { $0.group == group } ? nil : group }
        func takesTabs(_ group: GroupID?) -> GroupID? {
            guard !dragged.isPinned, let group,
                strip.groups.first(where: { $0.id == group })?.isCollapsed == false
            else { return nil }
            return group
        }
        let pinned = others.prefix { $0.isPinned }.count
        var moves: [Move] = []
        for index in dragged.isPinned ? 0...pinned : pinned...others.count {
            let before = index > 0 ? others[index - 1].group : nil
            let after = index < others.count ? others[index].group : nil
            if index > 0, index < others.count,
                strip.split(containing: others[index].id)?.first == others[index - 1].id
            {
                continue
            }
            if let before, before == after {
                if let group = takesTabs(before) { moves.append(.tab(id, to: index, joining: group)) }
                continue
            }
            if let group = takesTabs(before) { moves.append(.tab(id, to: index, joining: group)) }
            moves.append(.tab(id, to: index, joining: own))
            if let group = takesTabs(after) { moves.append(.tab(id, to: index, joining: group)) }
        }
        return moves.compactMap { move in
            var moved = strip
            move.apply(to: &moved)
            return arranged(moved).unitFrame(of: id).map { Slot(move: move, frame: $0) }
        }
    }

    /// The slots for a whole group, in strip order: before each tab outside the group that does not
    /// follow a tab of its own group, and at the end, but never in the pinned run.
    static func slots(
        forGroup id: GroupID,
        in strip: TabStrip,
        arranged: (TabStrip) -> TabStripLayout
    ) -> [Slot] {
        guard strip.groups.contains(where: { $0.id == id }) else { return [] }
        let others = strip.tabs.filter { $0.group != id }
        var moves: [Move] = []
        for index in others.prefix(while: \.isPinned).count...others.count {
            let before = index > 0 ? others[index - 1].group : nil
            let after = index < others.count ? others[index].group : nil
            if let before, before == after { continue }
            if index > 0, index < others.count,
                strip.split(containing: others[index].id)?.first == others[index - 1].id
            {
                continue
            }
            moves.append(.group(id, before: index < others.count ? others[index].id : nil))
        }
        return moves.compactMap { move in
            var moved = strip
            move.apply(to: &moved)
            return arranged(moved).groups.first { $0.id == id }.map { Slot(move: move, frame: $0.line) }
        }
    }

    /// The slot a piece lands in when its centre is held at `center`.
    static func slot(at center: CGFloat, among slots: [Slot]) -> Slot? {
        guard !slots.isEmpty else { return nil }
        let boundaries = zip(slots, slots.dropFirst()).map { ($0.frame.midX + $1.frame.midX) / 2 }
        return slots[boundaries.count { $0 < center }]
    }

    /// Where a tab lands when its centre is held at `center`: the index it ends at and the group it
    /// joins, as `TabStrip.move(_:to:joining:)` takes them.
    static func target(
        for id: TabID,
        center: CGFloat,
        in strip: TabStrip,
        arranged: (TabStrip) -> TabStripLayout
    ) -> (index: Int, group: GroupID?)? {
        guard
            case .tab(_, let index, let group)? = slot(
                at: center,
                among: slots(forTab: id, in: strip, arranged: arranged)
            )?.move
        else { return nil }
        return (index, group)
    }
}

/// Where a tab dragged out of its strip goes, as a pure function of where the pointer holds it and
/// of the windows on the screen.
extension TabDrop {
    /// What is dragged: one tab, or a whole group by its chip.
    enum Piece: Equatable {
        case tab(TabID)
        case group(GroupID)
    }

    /// One window as a drag across windows meets it. Rectangles are in screen coordinates.
    struct Place {
        /// The whole window, which hides what is behind it.
        var window: CGRect
        /// The window's tab strip.
        var strip: CGRect
        var tabs: TabStrip
        /// The layout of that window's strip, as `slots(forTab:in:arranged:)` takes it.
        var arranged: (TabStrip) -> TabStripLayout
        /// The window's page area. Null for a window whose page area takes no tab.
        var page = CGRect.null
        /// The tab whose page that area shows while the piece is held over it: in the window the
        /// piece was pressed in, the tab that was selected before the press. Nil when the window
        /// takes no tab from the one the piece is in.
        var target: TabID?
    }

    /// What a tab held over a page area does there, and what shows it.
    struct PaneTarget: Equatable {
        var drop: PaneDrop
        /// The part of the page area the tab would take, with its origin at the top left.
        var frame: CGRect
        /// What the preview says, such as "Split Right".
        var title: String
    }

    /// What takes a dragged piece.
    enum Destination: Equatable {
        /// The strip it was pressed in, where it moves along as any drag does.
        case strip
        /// A place outside the strips that took it, such as the bookmarks bar.
        case outside
        /// Another window's strip. The window is counted from the front among the places asked
        /// about. The slot holds the index and group the tab is adopted at, and its frame there.
        case window(Int, Slot)
        /// A window of its own with this frame, before it is fitted to a screen.
        case newWindow(CGRect)
        /// A pane of a window's page area. The window is counted as for `window`.
        case pane(Int, PaneTarget)
    }

    /// What a tab held at a point of a page area does there, or nil when that takes no tab.
    ///
    /// Over a page that is not split, a point near an edge asks for a split with the tab on that
    /// side, and the middle asks for nothing. Over a split, the pane under the point is replaced:
    /// a split holds two pages, so a third never nests. A pinned tab and a tab of a split are not
    /// taken, a pinned target takes none, and a tab is never dropped on itself.
    ///
    /// - Parameters:
    ///   - point: Measured from the top left of the page area.
    ///   - target: The tab whose page the area shows, in `strip`.
    ///   - isSingle: Whether the held tab is unpinned and in no split where it is.
    static func paneTarget(
        for id: TabID,
        at point: CGPoint,
        in size: CGSize,
        strip: TabStrip,
        target: TabID?,
        isSingle: Bool
    ) -> PaneTarget? {
        guard isSingle, let target, target != id, strip.tabs.contains(where: { $0.id == target }),
            !strip.isPinned(target)
        else { return nil }
        if let split = strip.split(containing: target) {
            let layout = SplitLayout.frames(
                in: size,
                axis: split.axis,
                fraction: split.fraction,
                active: target == split.second ? .second : .first
            )
            guard let side = layout.side(at: point), let frame = layout.pane(side) else { return nil }
            let member = side == .first ? split.first : split.second
            return member == id
                ? nil : PaneTarget(drop: .replace(member), frame: frame, title: "Replace pane")
        }
        guard let edge = SplitLayout.edge(at: point, in: size) else { return nil }
        let title =
            switch edge {
            case .left: "Split Left"
            case .right: "Split Right"
            case .top: "Split Above"
            case .bottom: "Split Below"
            }
        return PaneTarget(
            drop: .split(with: target, axis: edge.axis, leading: edge.isLeading),
            frame: SplitLayout.half(edge, in: size),
            title: title
        )
    }

    /// A strip with a tab from another window taken in as a new tab is: last, loose and unpinned.
    /// A tab of a split arrives with the other one, as the same split. Nil when the strip already
    /// holds the tab.
    static func arrival(of id: TabID, in strip: TabStrip, from home: TabStrip? = nil) -> TabStrip? {
        let split = home?.split(containing: id)
        let unit = split?.members ?? [id]
        guard !strip.tabs.contains(where: { unit.contains($0.id) }) else { return nil }
        var arrived = strip
        for member in unit { arrived.insert(member, after: nil, select: false, placement: .endOfStrip) }
        if let split {
            arrived.split(split.first, with: split.second, axis: split.axis)
            arrived.setSplitFraction(split.fraction, containing: id)
        }
        return arrived
    }

    /// What takes a piece held at a point of the screen.
    ///
    /// The window under the pointer is the frontmost one whose frame holds it. In order:
    /// 1. Over its own strip the piece moves along it.
    /// 2. A place outside the strips that took the piece keeps it.
    /// 3. Over another window's strip a tab lands in the slot nearest to where it is held, among
    ///    the slots it would have as a tab of that strip. It arrives unpinned, so it has no slot
    ///    among that window's pinned tabs, and it joins a group by the rule of any drag.
    /// 4. Over a window's page area a tab goes where `paneTarget` says, when that takes it there.
    ///    The point is converted once, to the page area's own top-left coordinates.
    /// 5. Anywhere level with its own strip, up to a strip's height above or below it, the piece
    ///    still moves along that strip, so a drag that strays is not a tear-off.
    /// 6. Anywhere else a tab is torn off into a window as large as the one it leaves, placed so
    ///    the start of its strip is under the tab. The only tab of a window has no window to
    ///    leave, so it stays in its strip.
    ///
    /// A group stays in its own strip. The two tabs of a split go together as one piece, to another
    /// strip or to a window of their own, and no page area takes them.
    ///
    /// - Parameters:
    ///   - grab: From the piece's leading edge to the pointer.
    ///   - width: The width of the piece as it is held.
    ///   - source: Which of `places` the piece was pressed in.
    ///   - places: The windows on the screen, front to back.
    ///   - isTakenOutside: Whether a place outside the strips takes the piece at the pointer.
    static func destination(
        of piece: Piece,
        at pointer: CGPoint,
        grab: CGFloat,
        width: CGFloat,
        from source: Int,
        among places: [Place],
        isTakenOutside: Bool = false
    ) -> Destination {
        guard case .tab(let id) = piece, places.indices.contains(source) else { return .strip }
        let home = places[source]
        let front = places.firstIndex { $0.window.contains(pointer) }
        if front == source, home.strip.contains(pointer) { return .strip }
        if isTakenOutside { return .outside }
        if let front, front != source, places[front].strip.contains(pointer),
            let arrived = arrival(of: id, in: places[front].tabs, from: home.tabs),
            let slot = slot(
                at: pointer.x - places[front].strip.minX - grab + width / 2,
                among: slots(forTab: id, in: arrived, arranged: places[front].arranged)
            )
        {
            return .window(front, slot)
        }
        if let front, places[front].page.contains(pointer) {
            let page = places[front].page
            let entry = home.tabs.tabs.first { $0.id == id }
            let target = paneTarget(
                for: id,
                at: CGPoint(x: pointer.x - page.minX, y: page.maxY - pointer.y),
                in: page.size,
                strip: places[front].tabs,
                target: places[front].target,
                isSingle: entry?.isPinned == false && home.tabs.split(containing: id) == nil
            )
            if let target { return .pane(front, target) }
        }
        let level = (home.strip.minY - home.strip.height)...(home.strip.maxY + home.strip.height)
        guard !level.contains(pointer.y), home.tabs.tabs.count > home.tabs.unit(of: id).count else {
            return .strip
        }
        return .newWindow(
            CGRect(
                x: pointer.x - grab - (home.strip.minX - home.window.minX),
                y: pointer.y - (home.strip.midY - home.window.minY),
                width: home.window.width,
                height: home.window.height
            )
        )
    }
}
