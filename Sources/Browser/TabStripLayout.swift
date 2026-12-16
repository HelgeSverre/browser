import Foundation
import Workspace

/// Where the strip's tabs, group chips and buttons go, as a pure function of its size and model.
/// Rectangles have their origin at the top left of the strip.
struct TabStripLayout: Equatable {
    static let tabHeight: CGFloat = 28
    static let maximumTabWidth: CGFloat = 184
    static let minimumTabWidth: CGFloat = 72
    static let chipHeight: CGFloat = 22
    static let buttonSide: CGFloat = 28
    /// Between two tabs of one run.
    static let tabGap: CGFloat = 2
    /// Between a group's chip and its first tab: the gap between two tabs plus the chip's own margin.
    static let chipGap: CGFloat = 4
    /// Between runs, and around the new-tab button.
    static let runGap: CGFloat = 8
    static let lineGap: CGFloat = 2
    static let lineThickness: CGFloat = 2

    struct Group: Equatable {
        let id: GroupID
        /// Nil when the group shows its tabs without a label.
        let chip: CGRect?
        /// The line under the chip and the group's visible tabs. Under a collapsed group it sits
        /// right below the chip.
        let line: CGRect
    }

    /// The shown tabs in strip order. Tabs of a collapsed group are left out.
    var order: [TabID] = []
    var tabs: [TabID: CGRect] = [:]
    var groups: [Group] = []
    /// What tabs and chips are clipped to. Tabs that do not fit slide out of it.
    var tabArea = CGRect.zero
    var newTab = CGRect.zero
    var search = CGRect.zero
    var tabWidth: CGFloat = 0

    /// Tabs share the room equally, from the widest a tab may be down to the narrowest. Chips never
    /// shrink. When the narrowest tabs still do not fit, the row slides so the selected tab stays
    /// whole; the rest is clipped until the strip can scroll.
    ///
    /// - Parameters:
    ///   - chipWidths: The measured width of each group's chip.
    ///   - compact: Reserved for icon-only tabs; it changes nothing yet.
    ///   - showsGroupLabels: When false, a group that shows its tabs has no chip, only its line.
    ///     A collapsed group keeps a chip, which is all there is to see of it.
    static func frames(
        width: CGFloat,
        height: CGFloat,
        runs: [TabStrip.Run],
        selected: TabID?,
        compact: Bool = false,
        chipWidths: [GroupID: CGFloat] = [:],
        showsGroupLabels: Bool = true
    ) -> TabStripLayout {
        enum Piece {
            case tab(TabID)
            case chip(GroupID, CGFloat)
        }
        var pieces: [(piece: Piece, gap: CGFloat, run: Int)] = []
        var grouped: [(group: TabGroup, run: Int)] = []
        for (index, run) in runs.enumerated() {
            var members: [Piece] = []
            switch run {
            case .loose(let ids): members = ids.map(Piece.tab)
            case .group(let group, let ids):
                grouped.append((group, index))
                if showsGroupLabels || group.isCollapsed {
                    members.append(.chip(group.id, chipWidths[group.id] ?? 0))
                }
                if !group.isCollapsed { members += ids.map(Piece.tab) }
            }
            for (position, piece) in members.enumerated() {
                let gap: CGFloat
                if position == 0 {
                    gap = pieces.isEmpty ? 0 : runGap
                } else if case .chip = members[position - 1] {
                    gap = chipGap
                } else {
                    gap = tabGap
                }
                pieces.append((piece, gap, index))
            }
        }

        var layout = TabStripLayout()
        layout.search = CGRect(
            x: width - buttonSide,
            y: ((height - buttonSide) / 2).rounded(),
            width: buttonSide,
            height: buttonSide
        )
        let limit = max(0, layout.search.minX - runGap - buttonSide - runGap)
        var fixed: CGFloat = 0
        var count: CGFloat = 0
        for entry in pieces {
            fixed += entry.gap
            switch entry.piece {
            case .tab: count += 1
            case .chip(_, let width): fixed += width
            }
        }
        if count > 0 {
            let share = ((limit - fixed) / count).rounded(.down)
            layout.tabWidth = min(maximumTabWidth, max(minimumTabWidth, share))
        }

        let tabY = ((height - tabHeight) / 2).rounded()
        let chipY = ((height - chipHeight) / 2).rounded()
        var x: CGFloat = 0
        var chips: [GroupID: CGRect] = [:]
        var runStart: [Int: CGFloat] = [:]
        var runEnd: [Int: CGFloat] = [:]
        for entry in pieces {
            x += entry.gap
            if runStart[entry.run] == nil { runStart[entry.run] = x }
            switch entry.piece {
            case .tab(let id):
                layout.order.append(id)
                layout.tabs[id] = CGRect(x: x, y: tabY, width: layout.tabWidth, height: tabHeight)
                x += layout.tabWidth
            case .chip(let id, let width):
                chips[id] = CGRect(x: x, y: chipY, width: width, height: chipHeight)
                x += width
            }
            runEnd[entry.run] = x
        }

        var offset: CGFloat = 0
        if x > limit, let selected, let frame = layout.tabs[selected] {
            offset = min(max(0, frame.maxX - limit), x - limit)
        }
        for id in layout.order { layout.tabs[id]?.origin.x -= offset }
        layout.groups = grouped.compactMap { entry in
            guard let start = runStart[entry.run], let end = runEnd[entry.run] else { return nil }
            return Group(
                id: entry.group.id,
                chip: chips[entry.group.id]?.offsetBy(dx: -offset, dy: 0),
                line: CGRect(
                    x: start - offset,
                    y: entry.group.isCollapsed ? chipY + chipHeight : tabY + tabHeight + lineGap,
                    width: end - start,
                    height: lineThickness
                )
            )
        }
        let end = min(x, limit)
        layout.tabArea = CGRect(x: 0, y: 0, width: end, height: height)
        layout.newTab = CGRect(
            x: end + (pieces.isEmpty ? 0 : runGap),
            y: layout.search.minY,
            width: buttonSide,
            height: buttonSide
        )
        return layout
    }
}
