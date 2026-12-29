/// One tab's place in a strip: its identity, the group it belongs to, if any, and whether it is
/// pinned.
public struct TabEntry: Identifiable, Codable, Sendable, Equatable {
    public let id: TabID
    /// Set only by ``TabStrip``, which keeps every group's members contiguous.
    public internal(set) var group: GroupID?
    /// Set only by ``TabStrip``, which keeps pinned tabs first and outside every group.
    public internal(set) var isPinned = false

    init(id: TabID, group: GroupID? = nil, isPinned: Bool = false) {
        self.id = id
        self.group = group
        self.isPinned = isPinned
    }

    /// Decodes an entry saved before tabs could be pinned as an unpinned tab.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(TabID.self, forKey: .id)
        group = try container.decodeIfPresent(GroupID.self, forKey: .group)
        isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
    }

    /// Writes the pinned state only for a pinned tab, so a strip without pinned tabs saves as it
    /// did before they existed.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(group, forKey: .group)
        if isPinned { try container.encode(true, forKey: .isPinned) }
    }

    private enum CodingKeys: String, CodingKey {
        case id, group, isPinned
    }
}

/// One window's tabs: their order, their groups and which one is selected.
///
/// Every operation keeps these invariants, so the strip view can draw ``runs`` without checks:
/// - Tab and group ids are unique, and every tab's group is in ``groups``.
/// - Pinned tabs come first and are never in a group.
/// - Each group's members are contiguous, and a group without members is removed.
/// - ``groups`` are ordered by their first member.
/// - ``selected`` is nil only when the strip is empty.
/// - The selected tab is never hidden in a collapsed group.
/// - The two members of a split are distinct, adjacent, unpinned and in the same group, and a tab
///   is in at most one split. ``splits`` are ordered by their first member.
/// - A split whose member is selected has that member as its active one.
///
/// Operations on unknown ids do nothing. An insertion that would land inside another group's run
/// moves to that run's nearest edge, after it on a tie, so no operation can split a group. Only
/// ``pin(_:)`` and ``unpin(_:)`` take a tab across the end of the pinned run: any other insertion
/// or move is clamped to its own side of it. An insertion that would land between the members of
/// a split goes after the split, and moving a member moves both.
public struct TabStrip: Codable, Sendable, Equatable {
    /// Every tab in strip order.
    public private(set) var tabs: [TabEntry] = []
    /// Every group, ordered by its first member.
    public private(set) var groups: [TabGroup] = []
    /// Every pair of tabs that shares one place in the strip, ordered by first member.
    public private(set) var splits: [TabSplit] = []
    public private(set) var selected: TabID?

    /// A stretch of the strip as it is drawn: the pinned tabs, loose tabs, or one group with its
    /// members.
    public enum Run: Equatable, Sendable {
        /// Every pinned tab. It is the first run when there is one.
        case pinned([TabID])
        case loose([TabID])
        /// A group and all of its members, including those hidden while it is collapsed.
        case group(TabGroup, [TabID])
    }

    /// An empty strip.
    public init() {}

    /// Decodes a saved strip and repairs it, because a stale or hand-edited file can break the
    /// invariants that the synthesized decoder would accept as they are.
    ///
    /// Repairs, in order: a repeated tab or group keeps its first entry; a pinned tab after an
    /// unpinned one is unpinned, and a pinned tab leaves its group; a tab naming an unknown group,
    /// or a group member after that group's first run, becomes loose; groups without members are
    /// dropped and the rest ordered by first member; a missing or unknown selection falls on the
    /// first visible tab; a group hiding the selected tab expands. A split is kept only when its
    /// members are two different tabs of the strip, next to each other in its order, unpinned, in
    /// the same group and in no earlier split. The tabs of a dropped split stay as single tabs.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var seenTabs = Set<TabID>()
        tabs = try container.decode([TabEntry].self, forKey: .tabs).filter { seenTabs.insert($0.id).inserted }
        var seenGroups = Set<GroupID>()
        groups = try (container.decodeIfPresent([TabGroup].self, forKey: .groups) ?? [])
            .filter { seenGroups.insert($0.id).inserted }
        var leading = true
        for index in tabs.indices {
            leading = leading && tabs[index].isPinned
            tabs[index].isPinned = leading
            if leading { tabs[index].group = nil }
        }
        var finished = Set<GroupID>()
        var previous: GroupID?
        for index in tabs.indices {
            var group = tabs[index].group
            if let id = group, !seenGroups.contains(id) || finished.contains(id) { group = nil }
            if let previous, previous != group { finished.insert(previous) }
            tabs[index].group = group
            previous = group
        }
        let saved = try container.decodeIfPresent(TabID.self, forKey: .selected)
        selected =
            saved.flatMap { seenTabs.contains($0) ? $0 : nil }
            ?? (tabs.first { !isHidden($0) } ?? tabs.first)?.id
        var paired = Set<TabID>()
        for saved in try container.decodeIfPresent([SavedSplit].self, forKey: .splits) ?? [] {
            guard let split = saved.split, let index = position(of: split.first),
                tabs.indices.contains(index + 1), tabs[index + 1].id == split.second,
                !tabs[index].isPinned, tabs[index].group == tabs[index + 1].group,
                paired.isDisjoint(with: split.members)
            else { continue }
            paired.formUnion(split.members)
            splits.append(split)
        }
        settle()
    }

    /// Writes the splits only when there are some, so a strip without one saves as it did before
    /// tabs could be split.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tabs, forKey: .tabs)
        try container.encode(groups, forKey: .groups)
        try container.encodeIfPresent(selected, forKey: .selected)
        if !splits.isEmpty { try container.encode(splits, forKey: .splits) }
    }

    private enum CodingKeys: String, CodingKey {
        case tabs, groups, selected, splits
    }

    /// A saved split that reads as nothing when it cannot be decoded, so one odd entry does not
    /// discard the window.
    private struct SavedSplit: Decodable {
        let split: TabSplit?

        init(from decoder: any Decoder) throws {
            split = try? TabSplit(from: decoder)
        }
    }

    /// The strip split into what it draws: the pinned tabs, consecutive loose tabs, and each group
    /// with its members.
    public var runs: [Run] {
        var runs: [Run] = []
        var loose: [TabID] = []
        var index = pinnedCount
        if index > 0 { runs.append(.pinned(tabs[..<index].map(\.id))) }
        while index < tabs.endIndex {
            guard let id = tabs[index].group, let group = groups.first(where: { $0.id == id }) else {
                loose.append(tabs[index].id)
                index += 1
                continue
            }
            if !loose.isEmpty {
                runs.append(.loose(loose))
                loose = []
            }
            var members: [TabID] = []
            while index < tabs.endIndex, tabs[index].group == id {
                members.append(tabs[index].id)
                index += 1
            }
            runs.append(.group(group, members))
        }
        if !loose.isEmpty { runs.append(.loose(loose)) }
        return runs
    }

    /// Adds a tab after `after`, or at the end when that is nil or not in the strip.
    ///
    /// A tab opened from a grouped tab joins that group with `.sameGroup` and goes to the end of the
    /// strip, ungrouped, with `.endOfStrip`. A new tab is never pinned: one opened from a pinned tab
    /// goes right after the pinned run. The first tab of an empty strip is always selected.
    /// - Precondition: `id` is not in the strip.
    public mutating func insert(_ id: TabID, after: TabID?, select: Bool, placement: NewTabPlacement) {
        precondition(position(of: id) == nil, "The strip already holds tab \(id.raw).")
        var entry = TabEntry(id: id)
        var index = tabs.endIndex
        if let after, let opener = position(of: after) {
            let group = tabs[opener].group
            if group == nil || placement == .sameGroup {
                index = opener + 1
                entry.group = group
            }
        }
        tabs.insert(entry, at: clear(max(index, pinnedCount)))
        if select || selected == nil { selected = id }
        settle()
    }

    /// Closes a tab and returns the selection afterwards, nil once the strip is empty.
    ///
    /// Closing the selected tab selects the nearest visible tab to its right, else to its left.
    /// When every remaining tab is in a collapsed group, the neighbour's group expands. Closing a
    /// member of a split leaves the other one as a single tab in the same place, selected when the
    /// closed one was.
    @discardableResult
    public mutating func close(_ id: TabID) -> TabID? {
        _ = remove(id)
        return selected
    }

    /// Selects a tab, expanding its group when that is collapsed.
    public mutating func select(_ id: TabID) {
        guard position(of: id) != nil else { return }
        selected = id
        settle()
    }

    /// Moves the selection `offset` visible places along, wrapping at either end.
    /// Tabs in collapsed groups are skipped, and a split is one place, entered at its active member.
    public mutating func selectAdjacent(_ offset: Int) {
        let visible = tabs.filter { !isHidden($0) }.map(\.id).filter { place(of: $0) == $0 }
        guard let selected, let current = visible.firstIndex(of: selected) else { return }
        let count = visible.count
        self.selected = visible[((current + offset % count) % count + count) % count]
    }

    /// Selects by keyboard ordinal: 1 to 8 pick that position and 9 picks the last one.
    ///
    /// Positions count every tab, including those in collapsed groups, as the shortcuts did with
    /// native tabs, but a split counts once and selects its active member. A position past the end
    /// does nothing.
    public mutating func select(ordinal: Int) {
        guard (1...9).contains(ordinal) else { return }
        let places = tabs.map(\.id).filter { place(of: $0) == $0 }
        let index = ordinal == 9 ? places.endIndex - 1 : ordinal - 1
        guard places.indices.contains(index) else { return }
        select(places[index])
    }

    /// Moves a tab so it ends at `index`, in the group `joining`, or loose when that is nil or unknown.
    ///
    /// When joining a group with other members, the index is clamped to that group's run. A pinned
    /// tab stays in the pinned run and joins no group, and any other tab stays after the run: the
    /// index is clamped to the tab's own side. A member of a split takes the other member along,
    /// and `index` is then where the first of the two ends among the remaining tabs.
    public mutating func move(_ id: TabID, to index: Int, joining: GroupID?) {
        let unit = unit(of: id)
        guard let from = unit.first.flatMap(position(of:)) else { return }
        var entries = Array(tabs[from..<from + unit.count])
        tabs.removeSubrange(from..<from + unit.count)
        let isPinned = entries[0].isPinned
        let side = isPinned ? 0...pinnedCount : pinnedCount...tabs.endIndex
        let target = min(max(index, side.lowerBound), side.upperBound)
        let group = joining.flatMap { group in
            !isPinned && groups.contains { $0.id == group } ? group : nil
        }
        for index in entries.indices { entries[index].group = group }
        let members = tabs.indices.filter { group != nil && tabs[$0].group == group }
        if let first = members.first, let last = members.last {
            tabs.insert(contentsOf: entries, at: clear(min(max(target, first), last + 1)))
        } else {
            tabs.insert(contentsOf: entries, at: boundary(near: target))
        }
        settle()
    }

    /// Moves a whole group so it starts where `before` is, or to the end when that is nil.
    /// An anchor inside the group itself leaves the strip unchanged, and one in the pinned run puts
    /// the group right after that run.
    public mutating func moveGroup(_ id: GroupID, before: TabID?) {
        let members = tabs.filter { $0.group == id }
        guard !members.isEmpty, !members.contains(where: { $0.id == before }) else { return }
        tabs.removeAll { $0.group == id }
        let target = before.flatMap(position(of:)) ?? tabs.endIndex
        tabs.insert(contentsOf: members, at: boundary(near: max(target, pinnedCount)))
        settle()
    }

    /// Puts the given tabs in a new expanded group and returns its id.
    ///
    /// The tabs keep their strip order and gather where the first of them was. They leave their
    /// previous groups. Unknown ids and pinned tabs are ignored; with no tab left, no group is
    /// created. A member of a split brings the other member, because a split is in one group.
    @discardableResult
    public mutating func group(_ ids: [TabID], name: String, color: GroupColor) -> GroupID {
        let group = GroupID()
        let chosen = Set(ids.flatMap(unit(of:))).subtracting(tabs[..<pinnedCount].map(\.id))
        guard let first = tabs.firstIndex(where: { chosen.contains($0.id) }) else { return group }
        var members = tabs.filter { chosen.contains($0.id) }
        for index in members.indices { members[index].group = group }
        tabs.removeAll { chosen.contains($0.id) }
        tabs.insert(contentsOf: members, at: boundary(near: first))
        groups.append(TabGroup(id: group, name: name, color: color))
        settle()
        return group
    }

    /// Dissolves a group; its tabs stay where they are.
    public mutating func ungroup(_ id: GroupID) {
        for index in tabs.indices where tabs[index].group == id { tabs[index].group = nil }
        settle()
    }

    /// Renames or recolours a group; a nil argument leaves that field unchanged.
    public mutating func update(_ id: GroupID, name: String? = nil, color: GroupColor? = nil) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        if let name { groups[index].name = name }
        if let color { groups[index].color = color }
    }

    /// Collapses or expands a group and returns whether it is now in that state.
    ///
    /// Collapsing the selected tab's group first selects the nearest visible tab outside it, the
    /// right one on a tie. With no such tab the collapse is refused and this returns false.
    @discardableResult
    public mutating func setCollapsed(_ id: GroupID, _ value: Bool) -> Bool {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return false }
        if value, let selected, let current = position(of: selected), tabs[current].group == id {
            let outside = tabs.indices.filter { tabs[$0].group != id && !isHidden(tabs[$0]) }
            let nearest = outside.min { (abs($0 - current), -$0) < (abs($1 - current), -$1) }
            guard let nearest else { return false }
            self.selected = place(of: tabs[nearest].id)
        }
        groups[index].isCollapsed = value
        return true
    }

    /// Whether a tab is in the pinned run. False for a tab that is not in the strip.
    public func isPinned(_ id: TabID) -> Bool {
        tabs[..<pinnedCount].contains { $0.id == id }
    }

    /// Pins a tab: it leaves its group, which goes when it has no other tab, and becomes the last
    /// tab of the pinned run. A pinned or unknown tab is left alone. A member of a split leaves
    /// the split first, and the other member stays where it is as a single tab.
    public mutating func pin(_ id: TabID) {
        guard let index = position(of: id), !tabs[index].isPinned else { return }
        splits.removeAll { $0.contains(id) }
        var entry = tabs.remove(at: index)
        entry.group = nil
        entry.isPinned = true
        tabs.insert(entry, at: pinnedCount)
        settle()
    }

    /// Unpins a tab: it becomes the first tab after the pinned run, outside every group. A tab
    /// that is not pinned is left alone.
    public mutating func unpin(_ id: TabID) {
        guard let index = position(of: id), tabs[index].isPinned else { return }
        var entry = tabs.remove(at: index)
        entry.isPinned = false
        tabs.insert(entry, at: pinnedCount)
    }

    /// Takes a tab out of the strip, as ``close(_:)`` does, and returns its entry so another
    /// window can adopt the tab. Returns nil when the tab is not in the strip.
    public mutating func remove(_ id: TabID) -> TabEntry? {
        guard let index = position(of: id) else { return nil }
        let entry = tabs.remove(at: index)
        let partner = split(containing: id)?.partner(of: id)
        splits.removeAll { $0.contains(id) }
        if selected == id { selected = partner ?? successor(at: index).map(place(of:)) }
        settle()
        return entry
    }

    // MARK: - Splits

    /// The split a tab is a member of.
    public func split(containing id: TabID) -> TabSplit? {
        splits.first { $0.contains(id) }
    }

    /// The tabs that share a tab's place in the strip, in order: both members of its split, or the
    /// tab alone. Empty for a tab that is not in the strip.
    public func unit(of id: TabID) -> [TabID] {
        split(containing: id)?.members ?? (position(of: id) == nil ? [] : [id])
    }

    /// Whether two tabs of the strip can become a split: they are different, neither is pinned and
    /// neither is in a split already.
    public func canSplit(_ id: TabID, with other: TabID) -> Bool {
        guard id != other, let first = position(of: id), let second = position(of: other) else {
            return false
        }
        return !tabs[first].isPinned && !tabs[second].isPinned && split(containing: id) == nil
            && split(containing: other) == nil
    }

    /// Makes a split of two tabs with equal halves and returns whether it did.
    ///
    /// `other` moves next to `id`, into its group: before it when `leading` is set, so it becomes
    /// the left or top page, and after it otherwise. The selection stays where it was. Nothing
    /// changes when ``canSplit(_:with:)`` refuses the two.
    @discardableResult
    public mutating func split(_ id: TabID, with other: TabID, axis: TabSplit.Axis, leading: Bool = false)
        -> Bool
    {
        guard canSplit(id, with: other), let from = position(of: other) else { return false }
        var entry = tabs.remove(at: from)
        guard let anchor = position(of: id) else { return false }
        entry.group = tabs[anchor].group
        tabs.insert(entry, at: leading ? anchor : anchor + 1)
        splits.append(
            TabSplit(
                first: leading ? other : id,
                second: leading ? id : other,
                axis: axis,
                active: selected == other ? other : id
            )
        )
        settle()
        return true
    }

    /// Puts `incoming` in the place of a split's member and returns whether it did.
    ///
    /// The two tabs exchange places in the strip, so the displaced member ends where `incoming`
    /// was, in that place's group, as a single tab. A selected displaced member stays selected.
    /// Nothing changes when `member` is in no split, or `incoming` is pinned, in a split or not in
    /// the strip.
    @discardableResult
    public mutating func replace(_ member: TabID, with incoming: TabID) -> Bool {
        guard let index = splits.firstIndex(where: { $0.contains(member) }),
            split(containing: incoming) == nil, let from = position(of: member),
            let to = position(of: incoming), !tabs[to].isPinned
        else { return false }
        let groups = (tabs[from].group, tabs[to].group)
        tabs.swapAt(from, to)
        tabs[from].group = groups.0
        tabs[to].group = groups.1
        if splits[index].first == member {
            splits[index].first = incoming
        } else {
            splits[index].second = incoming
        }
        if splits[index].active == member { splits[index].active = incoming }
        settle()
        return true
    }

    /// Dissolves the split a tab is in. Both tabs stay where they are as single tabs.
    public mutating func separate(_ id: TabID) {
        splits.removeAll { $0.contains(id) }
    }

    /// Exchanges the two pages of the split a tab is in. Each page keeps its share of the area.
    public mutating func swapSplit(containing id: TabID) {
        guard let index = splits.firstIndex(where: { $0.contains(id) }),
            let from = position(of: splits[index].first)
        else { return }
        tabs.swapAt(from, from + 1)
        var swapped = splits[index]
        swapped.first = splits[index].second
        swapped.second = splits[index].first
        swapped.fraction = TabSplit.fitted(1 - swapped.fraction)
        splits[index] = swapped
    }

    /// Places the pages of the split a tab is in side by side or one above the other.
    public mutating func setSplitAxis(_ axis: TabSplit.Axis, containing id: TabID) {
        guard let index = splits.firstIndex(where: { $0.contains(id) }) else { return }
        splits[index].axis = axis
    }

    /// Sets the first page's preferred share in the split a tab is in, limited to
    /// ``TabSplit/fractions``. A share that is not a number is ignored.
    public mutating func setSplitFraction(_ fraction: Double, containing id: TabID) {
        guard fraction.isFinite, let index = splits.firstIndex(where: { $0.contains(id) }) else { return }
        splits[index].fraction = TabSplit.fitted(fraction)
    }

    // MARK: - Invariants

    private func position(of id: TabID) -> Int? {
        tabs.firstIndex { $0.id == id }
    }

    /// How many tabs the pinned run holds, which is also where the first tab after it is.
    private var pinnedCount: Int {
        tabs.prefix { $0.isPinned }.count
    }

    /// The tab that stands for a tab's place in the strip when places are counted or stepped
    /// through: the active member of its split, or the tab itself.
    private func place(of id: TabID) -> TabID {
        split(containing: id)?.active ?? id
    }

    /// `index`, or the place after the split whose members it falls between.
    private func clear(_ index: Int) -> Int {
        guard index > tabs.startIndex, index < tabs.endIndex,
            split(containing: tabs[index].id)?.second == tabs[index].id
        else { return index }
        return index + 1
    }

    private func isHidden(_ entry: TabEntry) -> Bool {
        guard let group = entry.group else { return false }
        return groups.first { $0.id == group }?.isCollapsed ?? false
    }

    /// The tab to select after the selected one left from `index`: the nearest visible tab to the
    /// right, else to the left, else the hidden neighbour, whose group ``settle()`` then expands.
    private func successor(at index: Int) -> TabID? {
        let visible = tabs.indices.filter { !isHidden(tabs[$0]) }
        if let right = visible.first(where: { $0 >= index }) ?? visible.last { return tabs[right].id }
        return tabs.indices.contains(index) ? tabs[index].id : tabs.last?.id
    }

    /// `index`, or the nearest edge of the group run it falls inside, so an insertion there never
    /// divides a group. Ties go after the run. Outside a group, an index between the members of a
    /// split moves after the split.
    private func boundary(near index: Int) -> Int {
        guard index > tabs.startIndex, index < tabs.endIndex, let group = tabs[index].group,
            tabs[index - 1].group == group
        else { return clear(index) }
        var start = index - 1
        while start > tabs.startIndex, tabs[start - 1].group == group { start -= 1 }
        var end = index + 1
        while end < tabs.endIndex, tabs[end].group == group { end += 1 }
        return index - start < end - index ? start : end
    }

    /// Restores the group, split and selection invariants after `tabs` changed: drops empty groups,
    /// orders groups and splits by first member, makes a selected member its split's active one
    /// and expands the group hiding the selected tab.
    private mutating func settle() {
        var first: [GroupID: Int] = [:]
        var places: [TabID: Int] = [:]
        for (index, entry) in tabs.enumerated() {
            if let group = entry.group, first[group] == nil { first[group] = index }
            places[entry.id] = index
        }
        if !splits.isEmpty {
            splits = splits.filter { places[$0.first] != nil && places[$0.second] != nil }
                .sorted { places[$0.first, default: 0] < places[$1.first, default: 0] }
            for index in splits.indices {
                if let selected, splits[index].contains(selected) { splits[index].active = selected }
            }
        }
        groups = groups.filter { first[$0.id] != nil }
            .sorted { first[$0.id, default: 0] < first[$1.id, default: 0] }
        if let selected, let entry = tabs.first(where: { $0.id == selected }),
            let index = groups.firstIndex(where: { $0.id == entry.group })
        {
            groups[index].isCollapsed = false
        }
    }
}
