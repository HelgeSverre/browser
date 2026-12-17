import Foundation
import Testing
import Workspace

@Suite("Tab strip operation sequences")
struct TabStripSequenceTests {
    @Test(
        "every invariant and postcondition holds after each operation of a seeded sequence",
        arguments: 1...16 as ClosedRange<UInt64>
    )
    func seededSequence(seed: UInt64) {
        var walk = Walk(seed: seed)
        for step in 1...300 {
            let (label, failures) = walk.step()
            guard failures.isEmpty else {
                Issue.record("seed \(seed), step \(step): \(label)\n\(failures.joined(separator: "\n"))")
                return
            }
        }
    }
}

/// A fixed-seed generator, so every sequence replays exactly.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

/// A random walk over two strips, so tabs can also move between windows.
private struct Walk {
    var strips = [TabStrip(), TabStrip()]
    var random: SplitMix64
    var nextNumber = 1

    init(seed: UInt64) {
        random = SplitMix64(state: seed)
    }

    /// Applies one drawn operation and returns its description and every broken expectation.
    mutating func step() -> (String, [String]) {
        let side = Int.random(in: 0...1, using: &random)
        var strip = strips[side]
        let before = strip
        var failures: [String] = []
        func check(_ condition: Bool, _ message: String) {
            if !condition { failures.append(message) }
        }
        let label: String

        switch Int.random(in: 0..<110, using: &random) {
        case 0..<22:
            let id = freshTab()
            let after = optionalTab(in: before)
            let select = Bool.random(using: &random)
            let placement: NewTabPlacement = Bool.random(using: &random) ? .sameGroup : .endOfStrip
            label = "insert \(number(id)) after \(after.map(number) ?? 0) select \(select) \(placement)"
            strip.insert(id, after: after, select: select, placement: placement)
            var index = before.tabs.endIndex
            var group: GroupID?
            if let opener = before.tabs.firstIndex(where: { $0.id == after }),
                before.tabs[opener].group == nil || placement == .sameGroup
            {
                index = opener + 1
                group = before.tabs[opener].group
            }
            index = max(index, pinnedCount(before))
            check(strip.tabs.firstIndex { $0.id == id } == index, "the new tab is not at \(index)")
            check(strip.tabs.first { $0.id == id }?.group == group, "the new tab is in the wrong group")
            check(!strip.isPinned(id), "the new tab is pinned")
            check(order(strip, without: [id]) == order(before), "other tabs moved")
            check(strip.selected == (select || before.tabs.isEmpty ? id : before.selected), "wrong selection")
        case 22..<32:
            let id = anyTab(in: before)
            label = "close \(number(id))"
            let selection = strip.close(id)
            check(selection == strip.selected, "close returned \(selection.map(number) ?? 0)")
            check(order(strip) == order(before, without: [id]), "other tabs moved")
            failures += selectionFailures(closing: id, before: before, after: strip)
        case 32..<36:
            let id = anyTab(in: before)
            label = "remove \(number(id))"
            let entry = strip.remove(id)
            check(entry == before.tabs.first { $0.id == id }, "remove returned the wrong entry")
            check(order(strip) == order(before, without: [id]), "other tabs moved")
            failures += selectionFailures(closing: id, before: before, after: strip)
        case 36..<44:
            guard let id = pick(before.tabs)?.id else { return ("transfer from an empty strip", []) }
            var target = strips[1 - side]
            let targetBefore = target
            let after = optionalTab(in: target)
            let placement: NewTabPlacement = Bool.random(using: &random) ? .sameGroup : .endOfStrip
            label = "move \(number(id)) to the other strip \(render(target)) after \(after.map(number) ?? 0)"
            _ = strip.remove(id)
            failures += selectionFailures(closing: id, before: before, after: strip)
            target.insert(id, after: after, select: Bool.random(using: &random), placement: placement)
            check(order(target, without: [id]) == order(targetBefore), "the other strip's tabs moved")
            failures += violations(of: target).map { "other strip: \($0)" }
            failures += roundTripFailures(target)
            strips[1 - side] = target
        case 44..<50:
            let id = anyTab(in: before)
            label = "select \(number(id))"
            strip.select(id)
            let known = before.tabs.contains { $0.id == id }
            check(known ? strip.selected == id : strip == before, "wrong selection")
            check(order(strip) == order(before), "tabs moved")
        case 50..<54:
            let offset = Int.random(in: -3...3, using: &random)
            label = "select adjacent \(offset)"
            strip.selectAdjacent(offset)
            check(
                strip.tabs == before.tabs && strip.groups == before.groups,
                "more than the selection changed"
            )
            if offset == 0 { check(strip == before, "a zero offset changed the selection") }
        case 54..<58:
            let ordinal = Int.random(in: 0...10, using: &random)
            label = "select ordinal \(ordinal)"
            strip.select(ordinal: ordinal)
            let index = ordinal == 9 ? before.tabs.count - 1 : ordinal - 1
            if (1...9).contains(ordinal), before.tabs.indices.contains(index) {
                check(strip.selected == before.tabs[index].id, "wrong tab selected")
            } else {
                check(strip == before, "an absent ordinal changed the strip")
            }
        case 58..<70:
            let id = anyTab(in: before)
            let index = Int.random(in: -1...(before.tabs.count + 1), using: &random)
            let joining = Int.random(in: 0..<10, using: &random) < 4 ? nil : anyGroup(in: before)
            label = "move \(number(id)) to \(index) joining \(name(joining, in: before))"
            strip.move(id, to: index, joining: joining)
            check(order(strip, without: [id]) == order(before, without: [id]), "other tabs moved")
            check(pinned(strip) == pinned(before), "the pinned tabs changed")
            if let entry = before.tabs.first(where: { $0.id == id }) {
                let group = !entry.isPinned && before.groups.contains { $0.id == joining } ? joining : nil
                check(strip.tabs.first { $0.id == id }?.group == group, "the tab is in the wrong group")
            } else {
                check(strip == before, "moving an unknown tab changed the strip")
            }
        case 70..<76:
            let group = anyGroup(in: before)
            let anchor = optionalTab(in: before)
            label = "move group \(name(group, in: before)) before \(anchor.map(number) ?? 0)"
            strip.moveGroup(group, before: anchor)
            let members = before.tabs.filter { $0.group == group }.map(\.id)
            check(
                order(strip, without: Set(members)) == order(before, without: Set(members)),
                "other tabs moved"
            )
            check(strip.tabs.filter { $0.group == group }.map(\.id) == members, "members changed")
            check(strip.selected == before.selected, "selection changed")
        case 76..<86:
            let ids = (0..<Int.random(in: 1...3, using: &random)).map { _ in anyTab(in: before) }
            let name = "G\(freshNumber())"
            label = "group \(ids.map(number)) as \(name)"
            let group = strip.group(ids, name: name, color: GroupColor.allCases[nextNumber % 6])
            let known = order(before).filter { ids.contains($0) && !before.isPinned($0) }
            check(
                strip.tabs.filter { $0.group == group }.map(\.id) == known,
                "members are not the known tabs"
            )
            check(order(strip, without: Set(known)) == order(before, without: Set(known)), "other tabs moved")
            check(strip.groups.contains { $0.id == group } == !known.isEmpty, "group presence is wrong")
            check(strip.selected == before.selected, "selection changed")
        case 86..<90:
            let group = anyGroup(in: before)
            label = "ungroup \(name(group, in: before))"
            strip.ungroup(group)
            check(!strip.groups.contains { $0.id == group }, "the group remains")
            check(strip.tabs.map(\.id) == before.tabs.map(\.id), "tabs moved")
            check(strip.selected == before.selected, "selection changed")
        case 90..<93:
            let group = anyGroup(in: before)
            let name = Bool.random(using: &random) ? "R\(freshNumber())" : nil
            let color = Bool.random(using: &random) ? GroupColor.allCases[nextNumber % 6] : nil
            label = "update \(self.name(group, in: before)) to \(name ?? "-") \(color.map(\.rawValue) ?? "-")"
            strip.update(group, name: name, color: color)
            if let old = before.groups.first(where: { $0.id == group }) {
                let new = TabGroup(
                    id: group,
                    name: name ?? old.name,
                    color: color ?? old.color,
                    isCollapsed: old.isCollapsed
                )
                check(strip.groups.first { $0.id == group } == new, "the group did not update")
                check(
                    strip.tabs == before.tabs && strip.selected == before.selected,
                    "more than the group changed"
                )
            } else {
                check(strip == before, "updating an unknown group changed the strip")
            }
        case 93..<100:
            let group = anyGroup(in: before)
            let value = Int.random(in: 0..<3, using: &random) > 0
            label = "set \(name(group, in: before)) collapsed \(value)"
            let accepted = strip.setCollapsed(group, value)
            let exists = before.groups.contains { $0.id == group }
            let holdsSelection = before.tabs.contains { $0.id == before.selected && $0.group == group }
            let visibleOutside = before.tabs.contains { $0.group != group && !isHidden($0, in: before) }
            check(
                accepted == (exists && (!value || !holdsSelection || visibleOutside)),
                "accepted is \(accepted)"
            )
            if accepted {
                check(strip.groups.first { $0.id == group }?.isCollapsed == value, "the state did not change")
                if value, holdsSelection,
                    let current = before.tabs.firstIndex(where: { $0.id == before.selected }),
                    let chosen = before.tabs.firstIndex(where: { $0.id == strip.selected })
                {
                    let closer = before.tabs.indices.contains {
                        before.tabs[$0].group != group && !isHidden(before.tabs[$0], in: before)
                            && abs($0 - current) < abs(chosen - current)
                    }
                    check(
                        before.tabs[chosen].group != group && !closer,
                        "collapsing did not select the nearest visible tab outside the group"
                    )
                }
            } else {
                check(strip == before, "a refused collapse changed the strip")
            }
            check(strip.tabs == before.tabs, "tabs changed")
        default:
            let id = anyTab(in: before)
            let pinning = Bool.random(using: &random)
            label = "\(pinning ? "pin" : "unpin") \(number(id))"
            let changes = before.tabs.contains { $0.id == id } && before.isPinned(id) != pinning
            if pinning { strip.pin(id) } else { strip.unpin(id) }
            if changes {
                // Pinning ends the pinned run and unpinning starts what follows it.
                let index = pinnedCount(before) - (pinning ? 0 : 1)
                check(strip.tabs.firstIndex { $0.id == id } == index, "the tab is not at \(index)")
                check(strip.isPinned(id) == pinning, "the tab's pinned state did not change")
                check(strip.tabs.first { $0.id == id }?.group == nil, "the tab is in a group")
                check(order(strip, without: [id]) == order(before, without: [id]), "other tabs moved")
                check(
                    pinned(strip).subtracting([id]) == pinned(before).subtracting([id]),
                    "other tabs' pinned state changed"
                )
                check(strip.selected == before.selected, "selection changed")
            } else {
                check(strip == before, "a pin that changes nothing changed the strip")
            }
        }

        failures += violations(of: strip)
        failures += roundTripFailures(strip)
        strips[side] = strip
        return ("strip \(side) \(render(before)): \(label) gives \(render(strip))", failures)
    }

    private mutating func freshNumber() -> Int {
        defer { nextNumber += 1 }
        return nextNumber
    }

    private mutating func freshTab() -> TabID { tab(freshNumber()) }

    private mutating func pick<Element>(_ elements: [Element]) -> Element? {
        elements.isEmpty ? nil : elements[Int.random(in: elements.indices, using: &random)]
    }

    /// Usually a tab of `strip`, sometimes one that is in neither strip.
    private mutating func anyTab(in strip: TabStrip) -> TabID {
        if Int.random(in: 0..<10, using: &random) > 0, let id = pick(strip.tabs)?.id { return id }
        return tab(900_000)
    }

    private mutating func optionalTab(in strip: TabStrip) -> TabID? {
        Int.random(in: 0..<5, using: &random) == 0 ? nil : anyTab(in: strip)
    }

    /// Usually a group of `strip`, sometimes one it does not have.
    private mutating func anyGroup(in strip: TabStrip) -> GroupID {
        if Int.random(in: 0..<10, using: &random) > 0, let id = pick(strip.groups)?.id { return id }
        return GroupID(raw: uuid(900_000, group: true))
    }

    private func name(_ group: GroupID?, in strip: TabStrip) -> String {
        guard let group else { return "nothing" }
        return strip.groups.first { $0.id == group }?.name ?? "an unknown group"
    }
}

private func pinnedCount(_ strip: TabStrip) -> Int {
    strip.tabs.prefix { $0.isPinned }.count
}

private func pinned(_ strip: TabStrip) -> Set<TabID> {
    Set(strip.tabs.filter(\.isPinned).map(\.id))
}

private func order(_ strip: TabStrip, without excluded: Set<TabID> = []) -> [TabID] {
    strip.tabs.map(\.id).filter { !excluded.contains($0) }
}

private func isHidden(_ entry: TabEntry, in strip: TabStrip) -> Bool {
    strip.groups.contains { $0.id == entry.group && $0.isCollapsed }
}

/// Checks the selection after `id` left the strip: a background tab leaves it alone, and the
/// selected tab hands it to the first visible tab on its right, else the last visible one on its
/// left. When only hidden tabs remain, any neighbour will do, since its group expands.
private func selectionFailures(closing id: TabID, before: TabStrip, after: TabStrip) -> [String] {
    guard let index = before.tabs.firstIndex(where: { $0.id == id }) else {
        return after == before ? [] : ["closing an unknown tab changed the strip"]
    }
    guard before.selected == id else {
        return after.selected == before.selected ? [] : ["closing a background tab changed the selection"]
    }
    let visible = before.tabs.indices.filter { $0 != index && !isHidden(before.tabs[$0], in: before) }
    guard let chosen = visible.first(where: { $0 > index }) ?? visible.last else { return [] }
    return after.selected == before.tabs[chosen].id
        ? [] : ["closing the selected tab did not select the visible right neighbour, else the left one"]
}

/// A valid strip must decode to itself: the repair only touches what breaks an invariant.
private func roundTripFailures(_ strip: TabStrip) -> [String] {
    do {
        let decoded = try JSONDecoder().decode(TabStrip.self, from: JSONEncoder().encode(strip))
        return decoded == strip
            ? [] : ["decoding changes the valid strip \(render(strip)) to \(render(decoded))"]
    } catch {
        return ["the round trip throws \(error)"]
    }
}
