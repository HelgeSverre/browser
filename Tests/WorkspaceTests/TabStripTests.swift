import Testing
import Workspace

@Suite("Tab strip operations")
struct TabStripTests {
    @Test("runs split the strip into loose stretches and one run per group")
    func runs() throws {
        let strip = strip("1* 2 A[3 4] B{5} 6")
        let a = try #require(strip.groups.first)
        let b = try #require(strip.groups.last)
        #expect(
            strip.runs == [
                .loose([tab(1), tab(2)]),
                .group(a, [tab(3), tab(4)]),
                .group(b, [tab(5)]),
                .loose([tab(6)]),
            ]
        )
        #expect(TabStrip().runs.isEmpty)
        #expect(TabStrip().selected == nil)
        // Pinned tabs are a run of their own, ahead of everything else.
        let pinned = WorkspaceTests.strip("(1 2*) 3 A[4]")
        #expect(
            pinned.runs == [
                .pinned([tab(1), tab(2)]),
                .loose([tab(3)]),
                .group(try #require(pinned.groups.first), [tab(4)]),
            ]
        )
    }

    @Test(
        "a new tab follows its opener, joins the opener's group only with same-group placement",
        arguments: [
            ("", nil, false, NewTabPlacement.sameGroup, "9*"),
            ("1*", 1, false, .sameGroup, "1* 9"),
            ("1* 2", nil, true, .sameGroup, "1 2 9*"),
            ("1* 2", 7, false, .sameGroup, "1* 2 9"),
            ("1* A[2] 3", 1, false, .sameGroup, "1* 9 A[2] 3"),
            ("A[1* 2] 3", 1, true, .sameGroup, "A[1 9* 2] 3"),
            ("A[1* 2] 3", 2, false, .sameGroup, "A[1* 2 9] 3"),
            ("A[1* 2] 3", 1, false, .endOfStrip, "A[1* 2] 3 9"),
            ("1* A{2 3}", 3, false, .sameGroup, "1* A{2 3 9}"),
            ("1* A{2 3}", 3, true, .sameGroup, "1 A[2 3 9*]"),
            // A new tab is never pinned: opened from a pinned tab it goes right after the run.
            ("(1* 2) 3", 1, false, .sameGroup, "(1* 2) 9 3"),
            ("(1*) A[2]", 1, true, .sameGroup, "(1) 9* A[2]"),
        ] as [(String, Int?, Bool, NewTabPlacement, String)]
    )
    func insert(layout: String, after: Int?, select: Bool, placement: NewTabPlacement, expected: String) {
        var strip = strip(layout)
        strip.insert(tab(9), after: after.map(tab), select: select, placement: placement)
        #expect(render(strip) == expected)
        #expect(violations(of: strip).isEmpty)
    }

    @Test(
        "closing the selected tab selects the visible right neighbour, else the left one",
        arguments: [
            ("1 2* 3", 2, "1 3*"),
            ("1 2 3*", 3, "1 2*"),
            ("1* 2 3", 2, "1* 3"),
            ("1*", 1, ""),
            ("1* 2", 7, "1* 2"),
            ("1* A{2 3} 4", 1, "A{2 3} 4*"),
            ("1 A{2 3} 4*", 4, "1* A{2 3}"),
            ("1* A{2 3}", 1, "A[2* 3]"),
            ("A{1 2} 3*", 3, "A[1 2*]"),
            ("A[1*] 2", 1, "2*"),
            ("(1 2*) 3", 2, "(1) 3*"),
        ]
    )
    func close(layout: String, closing: Int, expected: String) {
        var strip = strip(layout)
        let selection = strip.close(tab(closing))
        #expect(render(strip) == expected)
        #expect(selection == strip.selected)
        #expect(violations(of: strip).isEmpty)
    }

    @Test("removing a tab hands back its entry and leaves the strip as a close does")
    func remove() throws {
        var strip = strip("A[1 2*] 3")
        let group = try groupID("A", in: strip)
        let removed = strip.remove(tab(2))
        let entry = try #require(removed)
        #expect(entry.id == tab(2))
        #expect(entry.group == group)
        #expect(render(strip) == "A[1] 3*")
        let again = strip.remove(tab(2))
        #expect(again == nil)
        let last = strip.remove(tab(1))
        #expect(last?.group == group)
        #expect(strip.groups.isEmpty)
    }

    @Test("a tab moved to another strip follows that strip's group rules")
    func removeThenInsert() throws {
        var source = strip("1 A[2* 3]")
        var target = strip("4* B[5 6]")
        let removed = source.remove(tab(2))
        let entry = try #require(removed)
        target.insert(entry.id, after: tab(5), select: true, placement: .sameGroup)
        #expect(render(source) == "1 A[3*]")
        #expect(render(target) == "4 B[5 2* 6]")
        let other = source.remove(tab(3))
        #expect(other?.group == entry.group)
        target.insert(tab(3), after: tab(6), select: false, placement: .endOfStrip)
        #expect(render(source) == "1*")
        #expect(source.groups.isEmpty)
        #expect(render(target) == "4 B[5 2* 6] 3")
        #expect(violations(of: source).isEmpty)
        #expect(violations(of: target).isEmpty)
    }

    @Test(
        "selecting a tab in a collapsed group expands it; unknown tabs are ignored",
        arguments: [
            ("1* A{2 3}", 3, "1 A[2 3*]"),
            ("1* 2", 2, "1 2*"),
            ("1* 2", 7, "1* 2"),
        ]
    )
    func select(layout: String, selecting: Int, expected: String) {
        var strip = strip(layout)
        strip.select(tab(selecting))
        #expect(render(strip) == expected)
    }

    @Test(
        "adjacent selection wraps and skips collapsed groups",
        arguments: [
            ("1* 2 3", 1, "1 2* 3"),
            ("1 2 3*", 1, "1* 2 3"),
            ("1* 2 3", -1, "1 2 3*"),
            ("1* 2 3", 4, "1 2* 3"),
            ("1* 2 3", -4, "1 2 3*"),
            ("1* 2 3", Int.max, "1 2* 3"),
            ("1* A{2 3} 4", 1, "1 A{2 3} 4*"),
            ("1 A{2 3} 4*", 1, "1* A{2 3} 4"),
            ("", 1, ""),
        ]
    )
    func selectAdjacent(layout: String, offset: Int, expected: String) {
        var strip = strip(layout)
        strip.selectAdjacent(offset)
        #expect(render(strip) == expected)
    }

    @Test(
        "ordinals 1 to 8 select by position and 9 selects the last tab",
        arguments: [
            (1, "1* 2 3 4 5 6 7 8 9 10"),
            (8, "1 2 3 4 5 6 7 8* 9 10"),
            (9, "1 2 3 4 5 6 7 8 9 10*"),
            (0, "1 2 3 4* 5 6 7 8 9 10"),
            (10, "1 2 3 4* 5 6 7 8 9 10"),
        ]
    )
    func selectOrdinal(ordinal: Int, expected: String) {
        var strip = strip("1 2 3 4* 5 6 7 8 9 10")
        strip.select(ordinal: ordinal)
        #expect(render(strip) == expected)
    }

    @Test("ordinals count every tab and expand a collapsed group; a missing position does nothing")
    func selectOrdinalInShortStrip() {
        var strip = strip("1* A{2 3}")
        strip.select(ordinal: 4)
        #expect(render(strip) == "1* A{2 3}")
        strip.select(ordinal: 2)
        #expect(render(strip) == "1 A[2* 3]")
        strip.select(ordinal: 9)
        #expect(render(strip) == "1 A[2 3*]")
    }

    @Test(
        "a moved tab lands at its index unless that would split a group, then at the nearest edge",
        arguments: [
            ("1* 2 3", 1, 2, nil, "2 3 1*"),
            ("1* 2 3", 3, 0, nil, "3 1* 2"),
            ("1* 2 3", 1, 99, nil, "2 3 1*"),
            ("1* 2 3", 3, -5, nil, "3 1* 2"),
            ("1* A[2 3] 4", 1, 1, nil, "A[2 3] 1* 4"),
            ("1* A[2 3 4] 5", 5, 2, nil, "1* 5 A[2 3 4]"),
            ("1* A[2 3 4] 5", 1, 2, nil, "A[2 3 4] 1* 5"),
            ("A[1 2] 3*", 1, 1, nil, "A[2] 1 3*"),
            ("A[1] 2*", 1, 1, nil, "2* 1"),
            ("1* A[2 3] 4", 4, 2, "A", "1* A[2 4 3]"),
            ("1* A[2 3] 4", 4, 0, "A", "1* A[4 2 3]"),
            ("A[1 2] 3*", 1, 2, "A", "A[2 1] 3*"),
            ("A[1] 2*", 1, 1, "A", "2* A[1]"),
            ("1* B{2 3}", 1, 1, "B", "B[2 1* 3]"),
            ("1* B{2 3} 4", 4, 2, "B", "1* B{2 4 3}"),
            ("1* 2", 1, 1, "Unknown", "2 1*"),
            // A move never crosses the end of the pinned run: the index is clamped to the tab's side,
            // and a pinned tab joins no group.
            ("(1* 2 3) 4", 1, 2, nil, "(2 3 1*) 4"),
            ("(1* 2) 3 4", 1, 3, nil, "(2 1*) 3 4"),
            ("(1*) A[2 3]", 1, 2, "A", "(1*) A[2 3]"),
            ("(1 2) 3* 4", 4, 0, nil, "(1 2) 4 3*"),
            ("(1) A[2 3] 4*", 4, 0, "A", "(1) A[4* 2 3]"),
        ] as [(String, Int, Int, String?, String)]
    )
    func move(layout: String, moving: Int, index: Int, joining: String?, expected: String) {
        var strip = strip(layout)
        let group = joining.map { name in strip.groups.first { $0.name == name }?.id ?? GroupID() }
        strip.move(tab(moving), to: index, joining: group)
        #expect(render(strip) == expected)
        #expect(violations(of: strip).isEmpty)
    }

    @Test(
        "a moved group lands before its anchor, at the end without one, and never inside another group",
        arguments: [
            ("1* A[2 3] 4", 1, "A[2 3] 1* 4"),
            ("1* A[2 3] 4", nil, "1* 4 A[2 3]"),
            ("1* A[2 3] B[4 5 6]", 6, "1* B[4 5 6] A[2 3]"),
            ("A[1 2] B[3 4 5 6*] 7", 4, "A[1 2] B[3 4 5 6*] 7"),
            ("A[1 2] B[3 4 5 6*] 7", 6, "B[3 4 5 6*] A[1 2] 7"),
            ("1* A[2 3] 4", 3, "1* A[2 3] 4"),
            // An anchor in the pinned run puts the group right after it.
            ("(1* 2) 3 A[4]", 1, "(1* 2) A[4] 3"),
        ] as [(String, Int?, String)]
    )
    func moveGroup(layout: String, before: Int?, expected: String) throws {
        var strip = strip(layout)
        strip.moveGroup(try groupID("A", in: strip), before: before.map(tab))
        #expect(render(strip) == expected)
        #expect(
            strip.groups.map(\.name)
                == strip.runs.compactMap { run in
                    if case .group(let group, _) = run { group.name } else { nil }
                }
        )
        #expect(violations(of: strip).isEmpty)
    }

    @Test(
        "grouping gathers the tabs at the first one, in strip order, outside any other group",
        arguments: [
            ("1* 2 3 4", [2, 4], "1* N[2 4] 3"),
            ("1* 2 3", [3, 1], "N[1* 3] 2"),
            ("A[1 2 3] 4*", [2], "A[1 3] N[2] 4*"),
            ("A[1 2] 3*", [2, 1], "N[1 2] 3*"),
            ("1* A{2 3}", [3], "1* A{2} N[3]"),
            // Pinned tabs are left out.
            ("(1*) 2 3", [1, 2], "(1*) N[2] 3"),
        ]
    )
    func group(layout: String, members: [Int], expected: String) {
        var strip = strip(layout)
        let id = strip.group(members.map(tab) + [tab(99)], name: "N", color: .green)
        #expect(render(strip) == expected)
        #expect(strip.groups.first { $0.id == id }?.color == .green)
        #expect(violations(of: strip).isEmpty)
    }

    @Test("grouping no known unpinned tab creates no group")
    func groupNothing() {
        var strip = strip("(1*)")
        let id = strip.group([tab(5), tab(1)], name: "N", color: .blue)
        #expect(!strip.groups.contains { $0.id == id })
        #expect(render(strip) == "(1*)")
    }

    @Test(
        "pinning takes a tab out of its group to the end of the pinned run; unpinning puts it right after",
        arguments: [
            ("1* 2 3", true, 3, "(3) 1* 2"),
            ("(1) 2* 3", true, 3, "(1 3) 2*"),
            ("1 A[2* 3] 4", true, 2, "(2*) 1 A[3] 4"),
            ("1* A[2]", true, 2, "(2) 1*"),
            ("1* A{2 3}", true, 3, "(3) 1* A{2}"),
            ("(1*) 2", true, 1, "(1*) 2"),
            ("(1*) 2", true, 7, "(1*) 2"),
            ("(1 2* 3) 4", false, 1, "(2* 3) 1 4"),
            ("(1*) A[2]", false, 1, "1* A[2]"),
            ("1* 2", false, 2, "1* 2"),
        ] as [(String, Bool, Int, String)]
    )
    func pin(layout: String, pinning: Bool, id: Int, expected: String) {
        var strip = strip(layout)
        if pinning { strip.pin(tab(id)) } else { strip.unpin(tab(id)) }
        #expect(render(strip) == expected)
        #expect(strip.isPinned(tab(id)) == (pinning && id != 7))
        #expect(violations(of: strip).isEmpty)
    }

    @Test("ungrouping keeps positions; updating changes only the given fields")
    func ungroupAndUpdate() throws {
        var strip = strip("1* A[2 3] B[4]")
        strip.update(try groupID("A", in: strip), name: "C", color: .teal)
        strip.update(try groupID("B", in: strip), color: .pink)
        #expect(strip.groups.map(\.name) == ["C", "B"])
        #expect(strip.groups.map(\.color) == [.teal, .pink])
        strip.ungroup(try groupID("C", in: strip))
        #expect(render(strip) == "1* 2 3 B[4]")
        strip.ungroup(GroupID())
        #expect(render(strip) == "1* 2 3 B[4]")
    }

    @Test(
        "collapsing the selected tab's group selects the nearest tab outside it, or is refused",
        arguments: [
            ("1* A[2 3]", true, true, "1* A{2 3}"),
            ("1 A[2* 3] 4", true, true, "1* A{2 3} 4"),
            ("1 A[2 3*] 4", true, true, "1 A{2 3} 4*"),
            ("1 A[2 3* 4] 5", true, true, "1 A{2 3 4} 5*"),
            ("1 B{2} A[3*]", true, true, "1* B{2} A{3}"),
            ("A[1* 2]", true, false, "A[1* 2]"),
            ("A[1* 2] B{3}", true, false, "A[1* 2] B{3}"),
            ("1* A{2 3}", false, true, "1* A[2 3]"),
            ("1* A{2 3}", true, true, "1* A{2 3}"),
        ]
    )
    func setCollapsed(layout: String, value: Bool, accepted: Bool, expected: String) throws {
        var strip = strip(layout)
        let result = strip.setCollapsed(try groupID("A", in: strip), value)
        #expect(result == accepted)
        #expect(render(strip) == expected)
        let unknown = strip.setCollapsed(GroupID(), false)
        #expect(!unknown)
    }
}
