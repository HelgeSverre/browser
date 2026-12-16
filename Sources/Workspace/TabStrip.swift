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
///
/// Operations on unknown ids do nothing. An insertion that would land inside another group's run
/// moves to that run's nearest edge, after it on a tie, so no operation can split a group. Only
/// ``pin(_:)`` and ``unpin(_:)`` take a tab across the end of the pinned run: any other insertion
/// or move is clamped to its own side of it.
public struct TabStrip: Codable, Sendable, Equatable {
    /// Every tab in strip order.
    public private(set) var tabs: [TabEntry] = []
    /// Every group, ordered by its first member.
    public private(set) var groups: [TabGroup] = []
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
    /// first visible tab; a group hiding the selected tab expands.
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
        settle()
    }

    private enum CodingKeys: String, CodingKey {
        case tabs, groups, selected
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
        tabs.insert(entry, at: max(index, pinnedCount))
        if select || selected == nil { selected = id }
        settle()
    }

    /// Closes a tab and returns the selection afterwards, nil once the strip is empty.
    ///
    /// Closing the selected tab selects the nearest visible tab to its right, else to its left.
    /// When every remaining tab is in a collapsed group, the neighbour's group expands.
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

    /// Moves the selection `offset` visible tabs along, wrapping at either end.
    /// Tabs in collapsed groups are skipped.
    public mutating func selectAdjacent(_ offset: Int) {
        let visible = tabs.filter { !isHidden($0) }.map(\.id)
        guard let selected, let current = visible.firstIndex(of: selected) else { return }
        let count = visible.count
        self.selected = visible[((current + offset % count) % count + count) % count]
    }

    /// Selects by keyboard ordinal: 1 to 8 pick that position and 9 picks the last tab.
    ///
    /// Positions count every tab, including those in collapsed groups, as the shortcuts did with
    /// native tabs. A position past the end does nothing.
    public mutating func select(ordinal: Int) {
        guard (1...9).contains(ordinal) else { return }
        let index = ordinal == 9 ? tabs.endIndex - 1 : ordinal - 1
        guard tabs.indices.contains(index) else { return }
        select(tabs[index].id)
    }

    /// Moves a tab so it ends at `index`, in the group `joining`, or loose when that is nil or unknown.
    ///
    /// When joining a group with other members, the index is clamped to that group's run. A pinned
    /// tab stays in the pinned run and joins no group, and any other tab stays after the run: the
    /// index is clamped to the tab's own side.
    public mutating func move(_ id: TabID, to index: Int, joining: GroupID?) {
        guard let from = position(of: id) else { return }
        var entry = tabs.remove(at: from)
        let side = entry.isPinned ? 0...pinnedCount : pinnedCount...tabs.endIndex
        let target = min(max(index, side.lowerBound), side.upperBound)
        entry.group = joining.flatMap { group in
            !entry.isPinned && groups.contains { $0.id == group } ? group : nil
        }
        let members = tabs.indices.filter { entry.group != nil && tabs[$0].group == entry.group }
        if let first = members.first, let last = members.last {
            tabs.insert(entry, at: min(max(target, first), last + 1))
        } else {
            tabs.insert(entry, at: boundary(near: target))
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
    /// created.
    @discardableResult
    public mutating func group(_ ids: [TabID], name: String, color: GroupColor) -> GroupID {
        let group = GroupID()
        let chosen = Set(ids).subtracting(tabs[..<pinnedCount].map(\.id))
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
            self.selected = tabs[nearest].id
        }
        groups[index].isCollapsed = value
        return true
    }

    /// Whether a tab is in the pinned run. False for a tab that is not in the strip.
    public func isPinned(_ id: TabID) -> Bool {
        tabs[..<pinnedCount].contains { $0.id == id }
    }

    /// Pins a tab: it leaves its group, which goes when it has no other tab, and becomes the last
    /// tab of the pinned run. A pinned or unknown tab is left alone.
    public mutating func pin(_ id: TabID) {
        guard let index = position(of: id), !tabs[index].isPinned else { return }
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
        if selected == id { selected = successor(at: index) }
        settle()
        return entry
    }

    // MARK: - Invariants

    private func position(of id: TabID) -> Int? {
        tabs.firstIndex { $0.id == id }
    }

    /// How many tabs the pinned run holds, which is also where the first tab after it is.
    private var pinnedCount: Int {
        tabs.prefix { $0.isPinned }.count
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
    /// splits a group. Ties go after the run.
    private func boundary(near index: Int) -> Int {
        guard index > tabs.startIndex, index < tabs.endIndex, let group = tabs[index].group,
            tabs[index - 1].group == group
        else { return index }
        var start = index - 1
        while start > tabs.startIndex, tabs[start - 1].group == group { start -= 1 }
        var end = index + 1
        while end < tabs.endIndex, tabs[end].group == group { end += 1 }
        return index - start < end - index ? start : end
    }

    /// Restores the group and selection invariants after `tabs` changed: drops empty groups, orders
    /// groups by first member and expands the group hiding the selected tab.
    private mutating func settle() {
        var first: [GroupID: Int] = [:]
        for (index, entry) in tabs.enumerated() {
            if let group = entry.group, first[group] == nil { first[group] = index }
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
