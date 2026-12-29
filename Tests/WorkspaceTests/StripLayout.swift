import Foundation
import Testing
import Workspace

/// A UUID whose last twelve digits are `number`, so strips in tests read as small numbers.
func uuid(_ number: Int, group: Bool = false) -> UUID {
    UUID(uuidString: (group ? "00000000-0000-0000-0001-" : "00000000-0000-0000-0000-") + digits(number))!
}

/// A tab id whose layout label is `number`.
func tab(_ number: Int) -> TabID { TabID(raw: uuid(number)) }

/// The layout label of a tab made by ``tab(_:)``.
func number(_ id: TabID) -> Int { Int(id.raw.uuidString.suffix(12)) ?? -1 }

func digits(_ number: Int) -> String {
    let text = String(number)
    return String(repeating: "0", count: max(0, 12 - text.count)) + text
}

/// Builds a strip from a layout such as `(1 2) 3 A[4 5*] 6 B{7}`.
///
/// Numbers are tabs in strip order, `(…)` is the pinned run, `Name[…]` is an expanded group,
/// `Name{…}` a collapsed one and `*` marks the selected tab. The strip is built through the public
/// operations only.
func strip(_ layout: String, sourceLocation: SourceLocation = #_sourceLocation) -> TabStrip {
    var strip = TabStrip()
    var groups: [(name: String, members: [TabID], collapsed: Bool)] = []
    var pinned: [TabID] = []
    var open = false
    var pinning = false
    var selected: TabID?
    for token in layout.split(separator: " ") {
        var word = Substring(token)
        if word.hasPrefix("(") {
            pinning = true
            word = word.dropFirst()
        }
        if let bracket = word.firstIndex(where: { $0 == "[" || $0 == "{" }) {
            groups.append((String(word[..<bracket]), [], word[bracket] == "{"))
            open = true
            word = word[word.index(after: bracket)...]
        }
        let closes = word.hasSuffix("]") || word.hasSuffix("}") || word.hasSuffix(")")
        if closes { word = word.dropLast() }
        let isSelected = word.hasSuffix("*")
        if isSelected { word = word.dropLast() }
        let id = tab(Int(word) ?? -1)
        strip.insert(id, after: nil, select: false, placement: .endOfStrip)
        if isSelected { selected = id }
        if open { groups[groups.count - 1].members.append(id) }
        if pinning { pinned.append(id) }
        if closes {
            open = false
            pinning = false
        }
    }
    if let selected { strip.select(selected) }
    for id in pinned { strip.pin(id) }
    for group in groups {
        let id = strip.group(group.members, name: group.name, color: .blue)
        if group.collapsed { strip.setCollapsed(id, true) }
    }
    #expect(render(strip) == layout, "the layout is not one a strip can hold", sourceLocation: sourceLocation)
    return strip
}

/// The layout of `strip` in the notation ``strip(_:sourceLocation:)`` reads, drawn from its runs.
func render(_ strip: TabStrip) -> String {
    func labels(_ ids: [TabID]) -> String {
        ids.map { "\(number($0))" + ($0 == strip.selected ? "*" : "") }.joined(separator: " ")
    }
    return strip.runs.map { run in
        switch run {
        case .pinned(let ids): "(" + labels(ids) + ")"
        case .loose(let ids): labels(ids)
        case .group(let group, let ids):
            group.name + (group.isCollapsed ? "{" : "[") + labels(ids) + (group.isCollapsed ? "}" : "]")
        }
    }
    .joined(separator: " ")
}

/// The id of the group named `name`.
func groupID(_ name: String, in strip: TabStrip) throws -> GroupID {
    try #require(strip.groups.first { $0.name == name }).id
}

/// Every broken strip invariant, read from the public state only.
func violations(of strip: TabStrip) -> [String] {
    var found: [String] = []
    let ids = strip.tabs.map(\.id)
    if Set(ids).count != ids.count { found.append("a tab id appears twice") }
    let groupIDs = strip.groups.map(\.id)
    if Set(groupIDs).count != groupIDs.count { found.append("a group id appears twice") }
    let pinned = strip.tabs.prefix { $0.isPinned }
    if strip.tabs.dropFirst(pinned.count).contains(where: \.isPinned) {
        found.append("a pinned tab follows an unpinned one")
    }
    if pinned.contains(where: { $0.group != nil }) { found.append("a pinned tab is in a group") }
    if strip.tabs.contains(where: { strip.isPinned($0.id) != $0.isPinned }) {
        found.append("isPinned(_:) disagrees with an entry")
    }

    var first: [GroupID: Int] = [:]
    var last: [GroupID: Int] = [:]
    for (index, entry) in strip.tabs.enumerated() {
        guard let group = entry.group else { continue }
        if !groupIDs.contains(group) { found.append("tab \(number(entry.id)) names an unknown group") }
        first[group] = first[group] ?? index
        last[group] = index
    }
    for group in strip.groups {
        guard let start = first[group.id], let end = last[group.id] else {
            found.append("group \(group.name) is empty")
            continue
        }
        if !strip.tabs[start...end].allSatisfy({ $0.group == group.id }) {
            found.append("group \(group.name) is not contiguous")
        }
    }
    let byFirstMember = groupIDs.sorted { first[$0, default: .max] < first[$1, default: .max] }
    if groupIDs != byFirstMember { found.append("groups are not ordered by their first member") }

    if (strip.selected == nil) != ids.isEmpty {
        found.append("selection is nil only when the strip is empty")
    }
    if let selected = strip.selected {
        if let entry = strip.tabs.first(where: { $0.id == selected }) {
            if strip.groups.contains(where: { $0.id == entry.group && $0.isCollapsed }) {
                found.append("the selected tab is hidden in a collapsed group")
            }
        } else {
            found.append("the selected tab is not in the strip")
        }
    }

    var drawn: [TabID] = []
    var previousWasLoose = false
    for run in strip.runs {
        switch run {
        case .pinned(let members):
            if !drawn.isEmpty || members.isEmpty { found.append("the pinned run is empty or not first") }
            if members != pinned.map(\.id) {
                found.append("the pinned run does not hold exactly the pinned tabs")
            }
            drawn += members
        case .loose(let members):
            if members.isEmpty || previousWasLoose { found.append("loose runs are empty or adjacent") }
            if strip.tabs.contains(where: { members.contains($0.id) && ($0.group != nil || $0.isPinned) }) {
                found.append("a loose run holds a grouped or pinned tab")
            }
            drawn += members
            previousWasLoose = true
        case .group(let group, let members):
            if !strip.groups.contains(group) { found.append("run group \(group.name) is stale") }
            if members != strip.tabs.filter({ $0.group == group.id }).map(\.id) {
                found.append("run \(group.name) does not hold exactly its members")
            }
            drawn += members
            previousWasLoose = false
        }
    }
    if drawn != ids { found.append("runs do not reproduce the strip order") }

    var paired = Set<TabID>()
    var previousSplit = -1
    for split in strip.splits {
        let label = "split \(number(split.first))|\(number(split.second))"
        guard let index = ids.firstIndex(of: split.first), ids.indices.contains(index + 1),
            ids[index + 1] == split.second
        else {
            found.append("\(label) is not two adjacent tabs of the strip")
            continue
        }
        if index < previousSplit { found.append("splits are not ordered by their first member") }
        previousSplit = index
        if !paired.isDisjoint(with: split.members) {
            found.append("\(label) shares a tab with another split")
        }
        paired.formUnion(split.members)
        if strip.tabs[index].isPinned || strip.tabs[index + 1].isPinned { found.append("\(label) is pinned") }
        if strip.tabs[index].group != strip.tabs[index + 1].group {
            found.append("\(label) straddles a group")
        }
        if !split.contains(split.active) { found.append("\(label) has an active tab that is not a member") }
        if let selected = strip.selected, split.contains(selected), split.active != selected {
            found.append("\(label) is selected at a member that is not its active one")
        }
        if !TabSplit.fractions.contains(split.fraction) { found.append("\(label) has an unusable share") }
    }
    return found
}

/// The splits of `strip` in strip order, such as `2|3 5/6*`: `|` joins pages side by side, `/`
/// stacked ones, and `*` marks the active member.
func renderSplits(_ strip: TabStrip) -> String {
    strip.splits.map { split in
        split.members.map { "\(number($0))" + ($0 == split.active ? "*" : "") }
            .joined(separator: split.axis == .sideBySide ? "|" : "/")
    }
    .joined(separator: " ")
}
