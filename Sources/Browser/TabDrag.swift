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
    /// the pinned run.
    ///
    /// - Parameter arranged: The layout of a strip. Every slot's frame is read from the layout of
    ///   the strip after that slot's move, so a slot is exactly what a drop there shows.
    static func slots(
        forTab id: TabID,
        in strip: TabStrip,
        arranged: (TabStrip) -> TabStripLayout
    ) -> [Slot] {
        guard let dragged = strip.tabs.first(where: { $0.id == id }) else { return [] }
        let others = strip.tabs.filter { $0.id != id }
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
            return arranged(moved).tabs[id].map { Slot(move: move, frame: $0) }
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

/// Reordering tabs: drops from the strip, and single steps for the menu commands and for
/// assistive technology.
extension BrowserWindow {
    func configureTabReordering() {
        tabStrip.onMove = { [weak self] move in self?.update { move.apply(to: &$0) } }
        tabStrip.onStep = { [weak self] id, offset in self?.moveTab(id, by: offset) ?? false }
    }

    func canMoveTab(_ id: TabID, by offset: Int) -> Bool {
        guard let index = strip.tabs.firstIndex(where: { $0.id == id }) else { return false }
        return strip.tabs.indices.contains(index + offset)
            && strip.tabs[index + offset].isPinned == strip.tabs[index].isPinned
    }

    /// Steps a tab past its neighbour, into that neighbour's group if it has one. Returns whether
    /// there was a neighbour to step past on the tab's side of the end of the pinned run.
    @discardableResult
    func moveTab(_ id: TabID, by offset: Int) -> Bool {
        guard canMoveTab(id, by: offset), let index = strip.tabs.firstIndex(where: { $0.id == id }) else {
            return false
        }
        update { $0.move(id, to: index + offset, joining: $0.tabs[index + offset].group) }
        return true
    }
}
