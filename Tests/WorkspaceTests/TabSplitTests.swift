import Foundation
import Testing
import Workspace

/// `layout` with the tabs numbered in `pairs` made into side-by-side splits, the second tab of
/// each pair moving next to the first.
private func strip(_ layout: String, splitting pairs: [(Int, Int)]) -> TabStrip {
    var strip = strip(layout)
    for (first, second) in pairs { strip.split(tab(first), with: tab(second), axis: .sideBySide) }
    return strip
}

@Suite("Split tabs")
struct TabSplitTests {
    @Test(
        "splitting moves the other tab next to the first, into its group, on the asked side",
        arguments: [
            ("1* 2 3", 1, 3, false, "1* 3 2", "1*|3"),
            ("1* 2 3", 1, 3, true, "3 1* 2", "3|1*"),
            ("1 2 3*", 1, 3, false, "1 3* 2", "1|3*"),
            ("1* A[2 3] 4", 2, 4, false, "1* A[2 4 3]", "2*|4"),
            ("1* A[2 3] 4", 4, 2, false, "1* A[3] 4 2", "4*|2"),
            // The last tab of a group takes the group with it.
            ("1* A[2] 3", 3, 2, true, "1* 2 3", "2|3*"),
            ("1 A{2 3} 4*", 4, 3, false, "1 A{2} 4* 3", "4*|3"),
        ] as [(String, Int, Int, Bool, String, String)]
    )
    func split(layout: String, id: Int, other: Int, leading: Bool, expected: String, splits: String) {
        var strip = strip(layout)
        let result1 = strip.split(tab(id), with: tab(other), axis: .sideBySide, leading: leading)
        #expect(result1)
        #expect(render(strip) == expected)
        #expect(renderSplits(strip) == splits)
        #expect(strip.splits.first?.fraction == 0.5)
        #expect(violations(of: strip).isEmpty)
    }

    @Test("a pinned tab, a tab already in a split, the tab itself and an unknown tab are refused")
    func refusals() {
        var strip = strip("(1) 2* 3 4 5", splitting: [(2, 3)])
        let before = strip
        for (id, other) in [(1, 4), (4, 1), (4, 4), (4, 9), (9, 4), (2, 4), (4, 3)] {
            #expect(!strip.canSplit(tab(id), with: tab(other)))
            let result2 = strip.split(tab(id), with: tab(other), axis: .stacked)
            #expect(!result2)
        }
        #expect(strip == before)
        #expect(strip.canSplit(tab(4), with: tab(5)))
    }

    @Test("selecting a member makes it the active one, and a place in the strip selects that member")
    func selection() {
        var strip = strip("1* 2 3 4", splitting: [(2, 3)])
        #expect(renderSplits(strip) == "2*|3")
        strip.select(tab(3))
        #expect(renderSplits(strip) == "2|3*")
        // Stepping visits the split once, at the member that was active.
        strip.selectAdjacent(1)
        #expect(strip.selected == tab(4))
        strip.selectAdjacent(-1)
        #expect(strip.selected == tab(3))
        strip.selectAdjacent(-1)
        #expect(strip.selected == tab(1))
        strip.selectAdjacent(-1)
        #expect(strip.selected == tab(4))
        // The split is the second place, and the tab after it the third and last.
        strip.select(ordinal: 2)
        #expect(strip.selected == tab(3))
        strip.select(ordinal: 3)
        #expect(strip.selected == tab(4))
        strip.select(ordinal: 4)
        #expect(strip.selected == tab(4))
        strip.select(ordinal: 9)
        #expect(strip.selected == tab(4))
        #expect(violations(of: strip).isEmpty)
    }

    @Test(
        "closing a member leaves the other as a single tab in the same place, selected when the closed one was",
        arguments: [
            ("1 2* 3 4", 2, "1 3* 4"),
            ("1 2 3* 4", 3, "1 2* 4"),
            ("1* 2 3 4", 3, "1* 2 4"),
            ("1 2 3 4*", 2, "1 3 4*"),
        ] as [(String, Int, String)]
    )
    func close(layout: String, closing: Int, expected: String) {
        var strip = strip(layout, splitting: [(2, 3)])
        strip.close(tab(closing))
        #expect(render(strip) == expected)
        #expect(strip.splits.isEmpty)
        #expect(violations(of: strip).isEmpty)
    }

    @Test("closing a tab beside a split selects the split's active member")
    func closeNeighbour() {
        var strip = strip("1* 2 3 4", splitting: [(2, 3)])
        strip.select(tab(3))
        strip.select(tab(1))
        strip.close(tab(1))
        #expect(render(strip) == "2 3* 4")
        #expect(violations(of: strip).isEmpty)
    }

    @Test("separating keeps both tabs in place, and swapping exchanges them with their shares")
    func separateAndSwap() {
        var strip = strip("1 2* 3 4", splitting: [(2, 3)])
        strip.setSplitFraction(0.3, containing: tab(3))
        strip.setSplitAxis(.stacked, containing: tab(2))
        strip.swapSplit(containing: tab(2))
        #expect(render(strip) == "1 3 2* 4")
        #expect(renderSplits(strip) == "3/2*")
        #expect(strip.splits.first?.fraction == 0.7)
        #expect(violations(of: strip).isEmpty)
        strip.separate(tab(3))
        #expect(render(strip) == "1 3 2* 4")
        #expect(strip.splits.isEmpty)
        #expect(strip.unit(of: tab(3)) == [tab(3)])
        #expect(strip.unit(of: tab(9)).isEmpty)
    }

    @Test("a share is limited to the usable range and one that is not a number is ignored")
    func fraction() {
        var strip = strip("1* 2", splitting: [(1, 2)])
        strip.setSplitFraction(0.02, containing: tab(1))
        #expect(strip.splits.first?.fraction == TabSplit.fractions.lowerBound)
        strip.setSplitFraction(7, containing: tab(1))
        #expect(strip.splits.first?.fraction == TabSplit.fractions.upperBound)
        strip.setSplitFraction(.nan, containing: tab(1))
        #expect(strip.splits.first?.fraction == TabSplit.fractions.upperBound)
    }

    @Test(
        "replacing a member exchanges places with the incoming tab, which stays open where that was",
        arguments: [
            ("1 2* 3 4 5", 3, 5, "1 2* 5 4 3", "2*|5"),
            ("1 2 3* 4 5", 3, 1, "3* 2 1 4 5", "2|1*"),
            ("1 2* 3 A[4 5]", 2, 5, "1 5 3 A[4 2*]", "5*|3"),
        ] as [(String, Int, Int, String, String)]
    )
    func replace(layout: String, member: Int, incoming: Int, expected: String, splits: String) {
        var strip = strip(layout, splitting: [(2, 3)])
        let result3 = strip.replace(tab(member), with: tab(incoming))
        #expect(result3)
        #expect(render(strip) == expected)
        #expect(renderSplits(strip) == splits)
        #expect(violations(of: strip).isEmpty)
    }

    @Test("a replacement is refused for a pinned tab, a member of a split and a tab outside one")
    func replaceRefusals() {
        var strip = strip("(1) 2* 3 4 5 6", splitting: [(2, 3), (4, 5)])
        let before = strip
        let result4 = strip.replace(tab(2), with: tab(1))
        #expect(!result4)
        let result5 = strip.replace(tab(2), with: tab(4))
        #expect(!result5)
        let result6 = strip.replace(tab(2), with: tab(3))
        #expect(!result6)
        let result7 = strip.replace(tab(6), with: tab(2))
        #expect(!result7)
        let result8 = strip.replace(tab(2), with: tab(9))
        #expect(!result8)
        #expect(strip == before)
    }

    @Test(
        "moving a member moves both, and no tab lands between the members of a split",
        arguments: [
            // Tab 2 to index 2 among the tabs without the pair.
            ("1 2* 3 4 5", 2, 2, false, "1 4 2* 3 5"),
            ("1 2* 3 4 5", 3, 0, false, "2* 3 1 4 5"),
            ("1 2* 3 4 5", 3, 9, false, "1 4 5 2* 3"),
            // A single tab aimed between the members goes after the pair.
            ("1* 2 3 4 5", 1, 1, false, "2 3 1* 4 5"),
            ("1 2 3 4 5*", 5, 2, false, "1 2 3 5* 4"),
            // The pair joins a group as a whole.
            ("1 2* 3 A[4 5]", 2, 2, true, "1 A[4 2* 3 5]"),
        ] as [(String, Int, Int, Bool, String)]
    )
    func move(layout: String, id: Int, index: Int, joins: Bool, expected: String) {
        var strip = strip(layout, splitting: [(2, 3)])
        strip.move(tab(id), to: index, joining: joins ? strip.groups.first?.id : nil)
        #expect(render(strip) == expected)
        #expect(strip.splits.count == 1)
        #expect(violations(of: strip).isEmpty)
    }

    @Test("a new tab opened from the first member goes after the split")
    func insert() {
        var strip = strip("1 2* 3 4", splitting: [(2, 3)])
        strip.insert(tab(9), after: tab(2), select: false, placement: .sameGroup)
        #expect(render(strip) == "1 2* 3 9 4")
        #expect(violations(of: strip).isEmpty)
    }

    @Test(
        "grouping one member groups both, pinning one dissolves the split, and a group moves past a split whole"
    )
    func groupsAndPins() throws {
        var grouped = strip("1 2* 3 4", splitting: [(2, 3)])
        grouped.group([tab(3), tab(4)], name: "A", color: .blue)
        #expect(render(grouped) == "1 A[2* 3 4]")
        #expect(renderSplits(grouped) == "2*|3")
        #expect(violations(of: grouped).isEmpty)
        // Collapsing the group hides both members and selects outside it.
        let result9 = grouped.setCollapsed(try groupID("A", in: grouped), true)
        #expect(result9)
        #expect(render(grouped) == "1* A{2 3 4}")
        #expect(violations(of: grouped).isEmpty)

        var pinned = strip("1 2* 3 4", splitting: [(2, 3)])
        pinned.pin(tab(3))
        #expect(render(pinned) == "(3) 1 2* 4")
        #expect(pinned.splits.isEmpty)

        var moved = strip("1 2* 3 A[4 5]", splitting: [(2, 3)])
        moved.moveGroup(try groupID("A", in: moved), before: tab(3))
        #expect(render(moved) == "1 2* 3 A[4 5]")
        moved.moveGroup(try groupID("A", in: moved), before: tab(2))
        #expect(render(moved) == "1 A[4 5] 2* 3")
        #expect(violations(of: moved).isEmpty)
    }

    @Test("collapsing a group next to a split selects the split's active member")
    func collapseBesideSplit() throws {
        var strip = strip("1 2 A[3* 4]", splitting: [(1, 2)])
        let result10 = strip.setCollapsed(try groupID("A", in: strip), true)
        #expect(result10)
        #expect(strip.selected == tab(1))
        #expect(violations(of: strip).isEmpty)
    }

    @Test("a split strip survives a round trip, and a strip without splits saves as before")
    func coding() throws {
        var original = strip("1 A[2 3*] 4 5", splitting: [(2, 3), (4, 5)])
        original.setSplitAxis(.stacked, containing: tab(4))
        original.setSplitFraction(0.25, containing: tab(4))
        let data = try JSONEncoder().encode(original)
        #expect(try JSONDecoder().decode(TabStrip.self, from: data) == original)
        let plain = String(decoding: try JSONEncoder().encode(strip("1* 2")), as: UTF8.self)
        #expect(!plain.contains("splits"))
    }

    @Test(
        "decoding keeps only splits a strip can hold and leaves the other tabs single",
        arguments: [
            // Members that are not adjacent, in the wrong order, the same, unknown or reused.
            (#"{"first":"@1","second":"@3"}"#, ""),
            (#"{"first":"@2","second":"@1"}"#, ""),
            (#"{"first":"@1","second":"@1"}"#, ""),
            (#"{"first":"@1","second":"@9"}"#, ""),
            (#"{"first":"@1","second":"@2"},{"first":"@2","second":"@3"}"#, "1*|2"),
            // A member that is pinned, and a pair across a group's edge.
            (#"{"first":"@5","second":"@1"}"#, ""),
            (#"{"first":"@3","second":"@4"}"#, ""),
            // An entry that is not a split at all is skipped and the next one is kept.
            (#"{"first":7},{"first":"@2","second":"@3","axis":"stacked","active":"@3"}"#, "2/3*"),
            // An odd axis, share and active tab take their defaults.
            (#"{"first":"@1","second":"@2","axis":"diagonal","fraction":"wide","active":"@4"}"#, "1*|2"),
            (#"{"first":"@1","second":"@2","fraction":40}"#, "1*|2"),
        ] as [(String, String)]
    )
    func repair(saved: String, expected: String) throws {
        func id(_ number: Int) -> String { uuid(number).uuidString }
        let group = uuid(1, group: true).uuidString
        var splits = saved
        for number in 1...9 { splits = splits.replacingOccurrences(of: "@\(number)", with: id(number)) }
        let json = """
            {"tabs":[{"id":"\(id(5))","isPinned":true},{"id":"\(id(1))"},{"id":"\(id(2))"},{"id":"\(id(3))"},
            {"id":"\(id(4))","group":"\(group)"}],
            "groups":[{"id":"\(group)","name":"A","color":"teal","isCollapsed":false}],
            "selected":"\(id(1))","splits":[\(splits)]}
            """
        let strip = try JSONDecoder().decode(TabStrip.self, from: Data(json.utf8))
        #expect(render(strip) == "(5) 1* 2 3 A[4]")
        // A selected member is the active one, whatever was saved.
        #expect(renderSplits(strip) == expected)
        #expect(strip.splits.allSatisfy { TabSplit.fractions.contains($0.fraction) })
        #expect(violations(of: strip).isEmpty)
    }

    @Test(
        "every invariant holds after each operation of a seeded sequence with splits",
        arguments: 1...12 as ClosedRange<UInt64>
    )
    func seededSequence(seed: UInt64) {
        var state = seed &* 0x9E37_79B9_7F4A_7C15
        func draw(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
        var strip = TabStrip()
        var next = 1
        for step in 1...400 {
            let ids = strip.tabs.map(\.id)
            func any() -> TabID { ids.isEmpty ? tab(0) : ids[draw(ids.count)] }
            let label: String
            switch draw(15) {
            case 0, 1, 2:
                label = "insert"
                strip.insert(
                    tab(next),
                    after: any(),
                    select: draw(2) == 0,
                    placement: draw(2) == 0 ? .sameGroup : .endOfStrip
                )
                next += 1
            case 3:
                label = "close"
                strip.close(any())
            case 4, 5:
                label = "split"
                strip.split(
                    any(),
                    with: any(),
                    axis: draw(2) == 0 ? .sideBySide : .stacked,
                    leading: draw(2) == 0
                )
            case 6:
                label = "replace"
                strip.replace(any(), with: any())
            case 7:
                label = "separate"
                strip.separate(any())
            case 8:
                label = "swap"
                strip.swapSplit(containing: any())
            case 9:
                label = "move"
                strip.move(
                    any(),
                    to: draw(ids.count + 1),
                    joining: strip.groups.isEmpty || draw(2) == 0
                        ? nil : strip.groups[draw(strip.groups.count)].id
                )
            case 10:
                label = "group"
                strip.group([any(), any()], name: "G\(step)", color: .teal)
            case 11:
                label = "collapse or ungroup"
                if let group = strip.groups.first {
                    if draw(2) == 0 {
                        strip.setCollapsed(group.id, !group.isCollapsed)
                    } else {
                        strip.ungroup(group.id)
                    }
                }
            case 12:
                label = "pin"
                draw(2) == 0 ? strip.pin(any()) : strip.unpin(any())
            case 13:
                label = "select"
                draw(2) == 0 ? strip.select(any()) : strip.selectAdjacent(draw(5) - 2)
            default:
                label = "move group"
                if let group = strip.groups.last {
                    strip.moveGroup(group.id, before: draw(2) == 0 ? nil : any())
                }
            }
            let failures = violations(of: strip)
            guard failures.isEmpty else {
                Issue.record("seed \(seed), step \(step): \(label)\n\(failures.joined(separator: "\n"))")
                return
            }
        }
    }
}
