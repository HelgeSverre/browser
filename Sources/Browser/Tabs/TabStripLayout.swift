import Foundation
import Workspace

/// Where the strip's tabs, group chips and buttons go, as a pure function of its size and model.
/// Rectangles have their origin at the top left of the strip.
struct TabStripLayout: Equatable {
    static let tabHeight: CGFloat = 28
    private static let maximumTabWidth: CGFloat = 184
    static let minimumTabWidth: CGFloat = 72
    /// A compact tab shows only its leading mark.
    private static let compactTabWidth: CGFloat = 34
    /// A pinned tab always shows only its leading mark, as a compact one does.
    private static let pinnedTabWidth = compactTabWidth
    static let chipHeight: CGFloat = 22
    static let buttonSide: CGFloat = 28
    /// Between two tabs of one run.
    private static let tabGap: CGFloat = 2
    /// Between a group's chip and its first tab: the gap between two tabs plus the chip's own margin.
    static let chipGap: CGFloat = 4
    /// Between runs, and around the new-tab button.
    private static let runGap: CGFloat = 8
    static let lineGap: CGFloat = 2
    private static let lineThickness: CGFloat = 2

    struct Group: Equatable {
        let id: GroupID
        /// Nil when the group shows its tabs without a label.
        let chip: CGRect?
        /// The line under the chip and the group's visible tabs. A collapsed group keeps the frame,
        /// right below its chip, as the extent of the group, but draws no line.
        let line: CGRect
        /// Whether the line is drawn. A collapsed group is only its chip.
        let isUnderlined: Bool
    }

    /// The shown tabs in strip order. Tabs of a collapsed group are left out.
    var order: [TabID] = []
    var tabs: [TabID: CGRect] = [:]
    var groups: [Group] = []
    /// What tabs and chips are clipped to. Tabs that do not fit slide out of it.
    var tabArea = CGRect.zero
    /// The most width the row of tabs and chips may take before it slides.
    var room: CGFloat = 0
    var newTab = CGRect.zero
    var search = CGRect.zero
    /// The width of every unpinned tab but a selected one among compact tabs, which keeps the
    /// narrowest full width.
    var tabWidth: CGFloat = 0
    /// Whether the tabs dropped to their leading marks because the narrowest full tabs did not fit.
    var isCompact = false
    /// How far the row is slid towards its start, and the farthest it can be.
    var scroll: CGFloat = 0
    var maximumScroll: CGFloat = 0

    /// Tabs share the room equally, from the widest a tab may be down to the narrowest. Pinned tabs
    /// keep the width of their mark and chips never shrink, so neither takes a share. When the
    /// narrowest tabs do not fit and `compact` is set, every tab but the selected one drops to its
    /// leading mark. When the row still does not fit it slides: by `scroll`, and
    /// then as much further as it takes to keep the selected tab whole.
    ///
    /// - Parameters:
    ///   - compact: Whether tabs may drop to their leading marks.
    ///   - chipWidths: The measured width of each group's chip.
    ///   - showsGroupLabels: When false, a group that shows its tabs has no chip, only its line.
    ///     A collapsed group keeps a chip, which is all there is to see of it.
    ///   - scroll: How far the user slid the row. It is limited to what the row allows.
    ///   - revealsSelected: Whether the row slides further to keep the selected tab whole. It is
    ///     off while the user scrolls or drags.
    static func frames(
        width: CGFloat,
        height: CGFloat,
        runs: [TabStrip.Run],
        selected: TabID?,
        compact: Bool = false,
        chipWidths: [GroupID: CGFloat] = [:],
        showsGroupLabels: Bool = true,
        scroll: CGFloat = 0,
        revealsSelected: Bool = true
    ) -> TabStripLayout {
        enum Piece {
            case tab(TabID)
            case pinned(TabID)
            case chip(GroupID, CGFloat)
        }
        var pieces: [(piece: Piece, gap: CGFloat, run: Int)] = []
        var grouped: [(group: TabGroup, run: Int)] = []
        for (index, run) in runs.enumerated() {
            var members: [Piece] = []
            switch run {
            case .pinned(let ids): members = ids.map(Piece.pinned)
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
        layout.room = limit
        var fixed: CGFloat = 0
        var count: CGFloat = 0
        for entry in pieces {
            fixed += entry.gap
            switch entry.piece {
            case .tab: count += 1
            case .pinned: fixed += pinnedTabWidth
            case .chip(_, let width): fixed += width
            }
        }
        if count > 0 {
            let share = ((limit - fixed) / count).rounded(.down)
            layout.isCompact = compact && share < minimumTabWidth
            layout.tabWidth =
                layout.isCompact ? compactTabWidth : min(maximumTabWidth, max(minimumTabWidth, share))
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
                // Among compact tabs the selected one keeps its title and its close mark.
                let width = layout.isCompact && id == selected ? minimumTabWidth : layout.tabWidth
                layout.order.append(id)
                layout.tabs[id] = CGRect(x: x, y: tabY, width: width, height: tabHeight)
                x += width
            case .pinned(let id):
                layout.order.append(id)
                layout.tabs[id] = CGRect(x: x, y: tabY, width: pinnedTabWidth, height: tabHeight)
                x += pinnedTabWidth
            case .chip(let id, let width):
                chips[id] = CGRect(x: x, y: chipY, width: width, height: chipHeight)
                x += width
            }
            runEnd[entry.run] = x
        }

        layout.maximumScroll = max(0, x - limit)
        var offset = min(max(0, scroll.rounded()), layout.maximumScroll)
        if revealsSelected, let selected, let frame = layout.tabs[selected] {
            // A tab wider than the room shows its start.
            offset = min(max(offset, frame.maxX - limit), frame.minX)
            offset = min(max(0, offset), layout.maximumScroll)
        }
        layout.scroll = offset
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
                ),
                isUnderlined: !entry.group.isCollapsed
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
