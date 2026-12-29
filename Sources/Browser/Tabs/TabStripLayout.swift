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

    /// A split's two tabs in one item: an orientation mark, a half for each page and one close mark.
    struct Pair: Equatable {
        let split: TabSplit
        /// The whole item.
        let frame: CGRect
        /// The mark that shows how the pages are placed. Nil in a composite.
        let mark: CGRect?
        /// The close mark at the trailing end. Nil in a composite.
        let close: CGRect?
        /// Whether the pair dropped to one mark made of both pages' marks, as a compact tab that
        /// is not selected does. Only the active member then has a frame in `tabs`: the item's.
        let isComposite: Bool
    }

    static let halfHeight: CGFloat = 22
    /// The widest a half may be, which makes the widest pair 300 points.
    private static let maximumHalfWidth: CGFloat = 124
    /// A half that shows only its mark, beside the selected half of a compact pair.
    private static let markHalfWidth: CGFloat = 28
    static let pairMark: CGFloat = 14
    static let pairClose: CGFloat = 18
    private static let pairLeading: CGFloat = 8
    private static let pairTrailing: CGFloat = 5
    private static let pairGap: CGFloat = 3
    /// What a pair takes besides its halves: the mark, the close mark and the room around them.
    private static let pairChrome = pairLeading + pairMark + pairGap + pairGap + pairClose + pairTrailing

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
    /// Every shown split, in strip order.
    var pairs: [Pair] = []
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

    /// What a tab takes up in the strip as one piece: the item of its split, or its own frame.
    func unitFrame(of id: TabID) -> CGRect? {
        pairs.first { $0.split.contains(id) }?.frame ?? tabs[id]
    }
    /// How far the row is slid towards its start, and the farthest it can be.
    var scroll: CGFloat = 0
    var maximumScroll: CGFloat = 0

    /// Tabs share the room equally, from the widest a tab may be down to the narrowest. Pinned tabs
    /// keep the width of their mark and chips never shrink, so neither takes a share. When the
    /// narrowest tabs do not fit and `compact` is set, every tab but the selected one drops to its
    /// leading mark. When the row still does not fit it slides: by `scroll`, and
    /// then as much further as it takes to keep the selected tab whole.
    ///
    /// The two tabs of a split are one item. Its halves take a share each, up to a width of their
    /// own. Among compact tabs a selected pair keeps the title of its active half and the mark of
    /// the other, and any other pair is one mark.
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
        splits: [TabSplit] = [],
        chipWidths: [GroupID: CGFloat] = [:],
        showsGroupLabels: Bool = true,
        scroll: CGFloat = 0,
        revealsSelected: Bool = true
    ) -> TabStripLayout {
        enum Piece {
            case tab(TabID)
            case pair(TabSplit)
            case pinned(TabID)
            case chip(GroupID, CGFloat)
        }
        /// A run's tabs as pieces: a split's two tabs become one.
        func paired(_ ids: [TabID]) -> [Piece] {
            var result: [Piece] = []
            var index = ids.startIndex
            while index < ids.endIndex {
                if let split = splits.first(where: { $0.first == ids[index] }), index + 1 < ids.endIndex,
                    ids[index + 1] == split.second
                {
                    result.append(.pair(split))
                    index += 2
                } else {
                    result.append(.tab(ids[index]))
                    index += 1
                }
            }
            return result
        }
        var pieces: [(piece: Piece, gap: CGFloat, run: Int)] = []
        var grouped: [(group: TabGroup, run: Int)] = []
        for (index, run) in runs.enumerated() {
            var members: [Piece] = []
            switch run {
            case .pinned(let ids): members = ids.map(Piece.pinned)
            case .loose(let ids): members = paired(ids)
            case .group(let group, let ids):
                grouped.append((group, index))
                if showsGroupLabels || group.isCollapsed {
                    members.append(.chip(group.id, chipWidths[group.id] ?? 0))
                }
                if !group.isCollapsed { members += paired(ids) }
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
            case .pair:
                count += 2
                fixed += pairChrome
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
            case .pair(let split):
                let isSelected = selected.map(split.contains) ?? false
                if layout.isCompact, !isSelected {
                    let frame = CGRect(x: x, y: tabY, width: compactTabWidth, height: tabHeight)
                    layout.order.append(split.active)
                    layout.tabs[split.active] = frame
                    layout.pairs.append(
                        Pair(split: split, frame: frame, mark: nil, close: nil, isComposite: true)
                    )
                    x += compactTabWidth
                    break
                }
                let start = x
                let halfY = tabY + ((tabHeight - halfHeight) / 2).rounded()
                x += pairLeading
                let mark = CGRect(
                    x: x,
                    y: tabY + ((tabHeight - pairMark) / 2).rounded(),
                    width: pairMark,
                    height: pairMark
                )
                x += pairMark + pairGap
                for id in split.members {
                    let width =
                        layout.isCompact
                        ? (id == selected ? minimumTabWidth : markHalfWidth)
                        : min(layout.tabWidth, maximumHalfWidth)
                    layout.order.append(id)
                    layout.tabs[id] = CGRect(x: x, y: halfY, width: width, height: halfHeight)
                    x += width
                }
                x += pairGap
                let close = CGRect(
                    x: x,
                    y: tabY + ((tabHeight - pairClose) / 2).rounded(),
                    width: pairClose,
                    height: pairClose
                )
                x += pairClose + pairTrailing
                layout.pairs.append(
                    Pair(
                        split: split,
                        frame: CGRect(x: start, y: tabY, width: x - start, height: tabHeight),
                        mark: mark,
                        close: close,
                        isComposite: false
                    )
                )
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
            // A tab wider than the room shows its start. The item of a split is brought in whole
            // when it fits, and its selected half first when it does not.
            for target in [layout.unitFrame(of: selected) ?? frame, frame] {
                offset = min(max(offset, target.maxX - limit), target.minX)
            }
            offset = min(max(0, offset), layout.maximumScroll)
        }
        layout.scroll = offset
        for id in layout.order { layout.tabs[id]?.origin.x -= offset }
        layout.pairs = layout.pairs.map { pair in
            Pair(
                split: pair.split,
                frame: pair.frame.offsetBy(dx: -offset, dy: 0),
                mark: pair.mark?.offsetBy(dx: -offset, dy: 0),
                close: pair.close?.offsetBy(dx: -offset, dy: 0),
                isComposite: pair.isComposite
            )
        }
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
