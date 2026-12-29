import Foundation
import Testing
import Workspace

@testable import Browser

/// Where a dragged tab or group lands. Tabs are 184 wide here with 2 between neighbours, 8 between
/// runs, and chips of 50 followed by 4, so every expected frame is a short sum.
@Suite("Tab drop targets")
struct TabDropTests {
    private let ids = (0..<5).map { _ in TabID() }

    private func strip(_ count: Int) -> TabStrip {
        var strip = TabStrip()
        for id in ids.prefix(count) { strip.insert(id, after: nil, select: false, placement: .endOfStrip) }
        return strip
    }

    private func arranged(_ strip: TabStrip) -> TabStripLayout {
        TabStripLayout.frames(
            width: 1400,
            height: 38,
            runs: strip.runs,
            selected: strip.selected,
            chipWidths: Dictionary(uniqueKeysWithValues: strip.groups.map { ($0.id, 50) })
        )
    }

    private struct Landing: Equatable {
        var index: Int
        var group: GroupID?
    }

    private func landing(of tab: Int, at center: CGFloat, in strip: TabStrip) -> Landing? {
        TabDrop.target(for: ids[tab], center: center, in: strip, arranged: arranged).map {
            Landing(index: $0.index, group: $0.group)
        }
    }

    private func slots(of tab: Int, in strip: TabStrip) -> [TabDrop.Slot] {
        TabDrop.slots(forTab: ids[tab], in: strip, arranged: arranged)
    }

    @Test func aLooseTabLandsInTheSlotNearestToWhereItIsHeld() {
        let strip = strip(4)
        // The first tab can end at any of four places, each a tab and a gap after the last.
        let slots = slots(of: 0, in: strip)
        #expect(slots.map(\.move) == (0..<4).map { .tab(ids[0], to: $0, joining: nil) })
        #expect(slots.map(\.frame.minX) == [0, 186, 372, 558])
        // Centres are at 92, 278, 464 and 650, so the places change hands at 185, 371 and 557.
        #expect(landing(of: 0, at: 92, in: strip) == Landing(index: 0))
        #expect(landing(of: 0, at: 185, in: strip) == Landing(index: 0))
        #expect(landing(of: 0, at: 186, in: strip) == Landing(index: 1))
        #expect(landing(of: 0, at: 371.5, in: strip) == Landing(index: 2))
        #expect(landing(of: 0, at: 5000, in: strip) == Landing(index: 3))
        #expect(landing(of: 0, at: -50, in: strip) == Landing(index: 0))
        // The last tab has the same four places and rests in the last of them.
        #expect(self.slots(of: 3, in: strip).map(\.frame.minX) == [0, 186, 372, 558])
        #expect(landing(of: 3, at: 650, in: strip) == Landing(index: 3))
        #expect(landing(of: 3, at: 557, in: strip) == Landing(index: 2))
        #expect(landing(of: 3, at: 0, in: strip) == Landing(index: 0))
        // Every landing is what the strip then does with it.
        for slot in slots {
            var moved = strip
            slot.move.apply(to: &moved)
            #expect(arranged(moved).tabs[ids[0]] == slot.frame)
        }
        #expect(landing(of: 0, at: 0, in: TabStrip()) == nil)
    }

    @Test func aTabJoinsAGroupWhenItsCentreIsOnTheGroupsSideOfTheMidpointBetweenTheTwoSlots() throws {
        // One loose tab, a group of two, one loose tab: the last is dragged.
        var strip = strip(4)
        let group = strip.group([ids[1], ids[2]], name: "Group", color: .blue)
        let rest = arranged(strip)
        #expect(rest.groups.first?.chip?.minX == 192)
        #expect(rest.order.map { rest.tabs[$0]?.minX } == [0, 246, 432, 624])

        let slots = slots(of: 3, in: strip)
        #expect(
            slots.map(\.move) == [
                .tab(ids[3], to: 0, joining: nil),
                .tab(ids[3], to: 1, joining: nil),
                .tab(ids[3], to: 1, joining: group),
                .tab(ids[3], to: 2, joining: group),
                .tab(ids[3], to: 3, joining: group),
                .tab(ids[3], to: 3, joining: nil),
            ]
        )
        // Before the group the tab is loose at 186; as its first tab it follows the chip at 246.
        // After the group's last tab it sits 2 away as a member and 8 away as a loose tab.
        #expect(slots.map(\.frame.minX) == [0, 186, 246, 432, 618, 624])

        // At rest, loose after the group, its centre is at 716. Three points to the left is the
        // midpoint between the loose slot and the slot at the end of the group.
        #expect(landing(of: 3, at: 716, in: strip) == Landing(index: 3))
        #expect(landing(of: 3, at: 714, in: strip) == Landing(index: 3))
        #expect(landing(of: 3, at: 712, in: strip) == Landing(index: 3, group: group))
        // Inside the group's run there is only the group to land in.
        #expect(landing(of: 3, at: 524, in: strip) == Landing(index: 2, group: group))
        #expect(landing(of: 3, at: 432, in: strip) == Landing(index: 2, group: group))
        // At the leading edge the centres are 278 outside and 338 inside, meeting at 308.
        #expect(landing(of: 3, at: 309, in: strip) == Landing(index: 1, group: group))
        #expect(landing(of: 3, at: 307, in: strip) == Landing(index: 1))
        #expect(landing(of: 3, at: 100, in: strip) == Landing(index: 0))
    }

    @Test func aTabLeavesItsGroupAtEitherEdgeOnceItsCentreIsPastTheMidpoint() throws {
        var strip = strip(4)
        let group = strip.group([ids[1], ids[2]], name: "Group", color: .blue)
        // The group's first tab rests at 246 with its centre at 338; loose before the group it
        // would be at 186, so the two meet at 308.
        #expect(landing(of: 1, at: 338, in: strip) == Landing(index: 1, group: group))
        #expect(landing(of: 1, at: 309, in: strip) == Landing(index: 1, group: group))
        #expect(landing(of: 1, at: 307, in: strip) == Landing(index: 1))
        // The group's last tab rests at 432 with its centre at 524; loose after the group it would
        // be at 438, so the two meet at 527.
        #expect(landing(of: 2, at: 524, in: strip) == Landing(index: 2, group: group))
        #expect(landing(of: 2, at: 526, in: strip) == Landing(index: 2, group: group))
        #expect(landing(of: 2, at: 528, in: strip) == Landing(index: 2))
        // Leaving does not split the group or move the tabs that stay.
        var left = strip
        left.move(ids[2], to: 2, joining: nil)
        #expect(left.runs == [.loose([ids[0]]), .group(left.groups[0], [ids[1]]), .loose([ids[2], ids[3]])])
    }

    @Test func betweenTwoGroupsATabCanEndInEitherOrInNeither() throws {
        var strip = strip(4)
        let first = strip.group([ids[0], ids[1]], name: "First", color: .blue)
        let second = strip.group([ids[2], ids[3]], name: "Second", color: .green)
        let slots = slots(of: 1, in: strip)
        #expect(
            slots.map(\.move) == [
                .tab(ids[1], to: 0, joining: nil),
                .tab(ids[1], to: 0, joining: first),
                .tab(ids[1], to: 1, joining: first),
                .tab(ids[1], to: 1, joining: nil),
                .tab(ids[1], to: 1, joining: second),
                .tab(ids[1], to: 2, joining: second),
                .tab(ids[1], to: 3, joining: second),
                .tab(ids[1], to: 3, joining: nil),
            ]
        )
        // Between the groups: last of the first at 240, loose at 246, first of the second at 300
        // behind that group's chip. Centres 332, 338 and 392 meet at 335 and 365.
        #expect(slots[2...4].map(\.frame.minX) == [240, 246, 300])
        #expect(landing(of: 1, at: 332, in: strip) == Landing(index: 1, group: first))
        #expect(landing(of: 1, at: 336, in: strip) == Landing(index: 1))
        #expect(landing(of: 1, at: 364, in: strip) == Landing(index: 1))
        #expect(landing(of: 1, at: 366, in: strip) == Landing(index: 1, group: second))
        // No slot puts the tab between two members of a group it is not in.
        for slot in slots {
            var moved = strip
            slot.move.apply(to: &moved)
            #expect(
                moved.tabs.filter { $0.group == second }.map(\.id).filter { $0 != ids[1] } == [
                    ids[2], ids[3],
                ]
            )
            #expect(moved.runs.count <= 3)
        }
    }

    @Test func aCollapsedGroupTakesNoTabAndATabAloneInItsGroupKeepsTheGroup() throws {
        var strip = strip(4)
        let folded = strip.group([ids[1], ids[2]], name: "Folded", color: .pink)
        let single = strip.group([ids[3]], name: "Single", color: .teal)
        strip.select(ids[0])
        let collapsed = strip.setCollapsed(folded, true)
        #expect(collapsed)
        // The loose tab can go before or after the folded group and after the single tab, never
        // into the folded group; it may join the single one.
        #expect(
            slots(of: 0, in: strip).map(\.move) == [
                .tab(ids[0], to: 0, joining: nil),
                .tab(ids[0], to: 2, joining: nil),
                .tab(ids[0], to: 2, joining: single),
                .tab(ids[0], to: 3, joining: single),
                .tab(ids[0], to: 3, joining: nil),
            ]
        )
        // The tab that is alone in its group takes the group along.
        strip.select(ids[3])
        let moves = slots(of: 3, in: strip).map(\.move)
        #expect(
            moves == [
                .tab(ids[3], to: 0, joining: single),
                .tab(ids[3], to: 1, joining: single),
                .tab(ids[3], to: 3, joining: single),
            ]
        )
        var moved = strip
        moves[0].apply(to: &moved)
        #expect(moved.tabs.map(\.id) == [ids[3], ids[0], ids[1], ids[2]])
        #expect(moved.groups.map(\.id) == [single, folded])
    }

    @Test func aDraggedTabOrGroupStaysOnItsOwnSideOfTheEndOfThePinnedTabs() throws {
        // Two pinned tabs, a group of one and a loose tab.
        var strip = strip(4)
        for id in ids.prefix(2) { strip.pin(id) }
        let group = strip.group([ids[2]], name: "Group", color: .blue)
        // A pinned tab has a place at either end of the pinned tabs, which are 34 wide and 2
        // apart, and none in a group or past them.
        let pinned = slots(of: 0, in: strip)
        #expect(pinned.map(\.move) == [.tab(ids[0], to: 0, joining: nil), .tab(ids[0], to: 1, joining: nil)])
        #expect(pinned.map(\.frame.minX) == [0, 36])
        #expect(landing(of: 0, at: 5000, in: strip) == Landing(index: 1))
        // The loose tab can go before the group, into it or after it, all past the pinned tabs'
        // 70 and a run gap. Held far before them, it stays right after them.
        let loose = slots(of: 3, in: strip)
        #expect(
            loose.map(\.move) == [
                .tab(ids[3], to: 2, joining: nil),
                .tab(ids[3], to: 2, joining: group),
                .tab(ids[3], to: 3, joining: group),
                .tab(ids[3], to: 3, joining: nil),
            ]
        )
        #expect(loose.map(\.frame.minX) == [78, 132, 318, 324])
        #expect(landing(of: 3, at: -50, in: strip) == Landing(index: 2))
        // A dragged group has no place among the pinned tabs either.
        #expect(
            TabDrop.slots(forGroup: group, in: strip, arranged: arranged).map(\.move) == [
                .group(group, before: ids[3]),
                .group(group, before: nil),
            ]
        )
    }

    @Test func aDraggedChipTakesItsGroupToTheNearestPlaceBetweenRuns() throws {
        // A loose tab, a group of two, a loose tab and a group of one.
        var strip = strip(5)
        let group = strip.group([ids[1], ids[2]], name: "Group", color: .blue)
        let other = strip.group([ids[4]], name: "Other", color: .green)
        let slots = TabDrop.slots(forGroup: group, in: strip, arranged: arranged)
        #expect(
            slots.map(\.move) == [
                .group(group, before: ids[0]),
                .group(group, before: ids[3]),
                .group(group, before: ids[4]),
                .group(group, before: nil),
            ]
        )
        // The group is 50 + 4 + 184 + 2 + 184 = 424 wide. It can start the strip, follow one loose
        // tab, follow both, or follow the other group, whose chip and tab end at 616.
        #expect(slots.map(\.frame.minX) == [0, 192, 378, 624])
        #expect(slots.allSatisfy { $0.frame.width == 424 })
        func move(at center: CGFloat) -> TabDrop.Move? { TabDrop.slot(at: center, among: slots)?.move }
        // Centres 212, 404, 590 and 836 meet at 308, 497 and 713.
        #expect(move(at: 404) == .group(group, before: ids[3]))
        #expect(move(at: 307) == .group(group, before: ids[0]))
        #expect(move(at: 498) == .group(group, before: ids[4]))
        #expect(move(at: 714) == .group(group, before: nil))
        var moved = strip
        slots[3].move.apply(to: &moved)
        #expect(moved.tabs.map(\.id) == [ids[0], ids[3], ids[4], ids[1], ids[2]])
        #expect(moved.groups.map(\.id) == [other, group])
        #expect(TabDrop.slots(forGroup: GroupID(), in: strip, arranged: arranged).isEmpty)
        #expect(TabDrop.slot(at: 0, among: []) == nil)
    }
}

/// What takes a tab dragged out of its strip. Two windows of 800 by 600 stand side by side, each
/// with its strip across the top, 38 high and 80 in from the window's leading edge. Tabs are 184
/// wide with 2 between neighbours, and the dragged tab is held by its middle.
@Suite("Tab drop destinations")
struct TabDestinationTests {
    private static let home = CGRect(x: 0, y: 0, width: 800, height: 600)
    private static let other = CGRect(x: 900, y: 100, width: 1500, height: 600)
    private let ids = (0..<8).map { _ in TabID() }

    private static func strip(of window: CGRect) -> CGRect {
        CGRect(x: window.minX + 80, y: window.maxY - 38, width: window.width - 100, height: 38)
    }

    private func tabs(_ ids: ArraySlice<TabID>) -> TabStrip {
        var strip = TabStrip()
        for id in ids { strip.insert(id, after: nil, select: false, placement: .endOfStrip) }
        return strip
    }

    private func place(_ window: CGRect, _ tabs: TabStrip) -> TabDrop.Place {
        let strip = Self.strip(of: window)
        return TabDrop.Place(window: window, strip: strip, tabs: tabs) { tabs in
            TabStripLayout.frames(
                width: strip.width,
                height: strip.height,
                runs: tabs.runs,
                selected: tabs.selected,
                chipWidths: Dictionary(uniqueKeysWithValues: tabs.groups.map { ($0.id, 50) })
            )
        }
    }

    /// A destination without the ids a case cannot name ahead of the run.
    enum Landing: Equatable, Sendable {
        case strip
        case outside
        /// Which place, the index there, whether the tab joins a group, and where it is drawn.
        case window(Int, index: Int, grouped: Bool, minX: CGFloat)
        case newWindow(CGRect)
        /// Which place, and what the preview says.
        case pane(Int, String)
    }

    private func landing(_ destination: TabDrop.Destination) -> Landing {
        switch destination {
        case .strip: return .strip
        case .outside: return .outside
        case .newWindow(let frame): return .newWindow(frame)
        case .pane(let place, let target): return .pane(place, target.title)
        case .window(let place, let slot):
            guard case .tab(_, let index, let group) = slot.move else { return .strip }
            return .window(place, index: index, grouped: group != nil, minX: slot.frame.minX)
        }
    }

    /// The second of three tabs is held at a point of the screen. The other window has two pinned
    /// tabs, a loose tab and a group of two.
    private func destination(
        at pointer: CGPoint,
        isTakenOutside: Bool = false,
        dragging piece: TabDrop.Piece? = nil,
        homeTabs: Int = 3,
        covered: CGRect? = nil
    ) -> Landing {
        var away = tabs(ids[3...])
        for id in ids[3...4] { away.pin(id) }
        _ = away.group([ids[6], ids[7]], name: "Group", color: .blue)
        var places = [place(Self.home, tabs(ids[..<homeTabs])), place(Self.other, away)]
        if let covered { places.insert(place(covered, TabStrip()), at: 0) }
        return landing(
            TabDrop.destination(
                of: piece ?? .tab(ids[min(1, homeTabs - 1)]),
                at: pointer,
                grab: 92,
                width: 184,
                from: covered == nil ? 0 : 1,
                among: places,
                isTakenOutside: isTakenOutside
            )
        )
    }

    @Test(arguments: [
        // In its own strip, and level with it far past the window's edge.
        (CGPoint(x: 400, y: 581), Landing.strip),
        (CGPoint(x: 5000, y: 581), .strip),
        // Strayed above or below the strip by less than the strip is high.
        (CGPoint(x: 400, y: 525), .strip),
        (CGPoint(x: 400, y: 637), .strip),
        // Further off, over the page, the desktop or another window's page: a window whose strip
        // starts under the tab, as large as the one it leaves.
        (CGPoint(x: 400, y: 523), .newWindow(CGRect(x: 228, y: -58, width: 800, height: 600))),
        (CGPoint(x: 400, y: 639), .newWindow(CGRect(x: 228, y: 58, width: 800, height: 600))),
        (CGPoint(x: -300, y: 90), .newWindow(CGRect(x: -472, y: -491, width: 800, height: 600))),
        (CGPoint(x: 1200, y: 300), .newWindow(CGRect(x: 1028, y: -281, width: 800, height: 600))),
    ])
    func aTabStaysInItsStripUntilItIsAStripsHeightAwayAndThenTearsOff(pointer: CGPoint, expected: Landing) {
        #expect(destination(at: pointer) == expected)
    }

    /// The other strip starts at 980. With the tab taken in, its places are: loose after the pinned
    /// tabs at 78, loose before the group at 264, first, second and last of the group at 324, 510
    /// and 696, and loose after it at 702. Centres 170, 356, 416, 602, 788 and 794 meet at 263,
    /// 386, 509, 695 and 791.
    @Test(arguments: [
        // Held over the pinned tabs, it lands right after them and never among them.
        (CGFloat(10), Landing.window(1, index: 2, grouped: false, minX: 78)),
        (262, .window(1, index: 2, grouped: false, minX: 78)),
        (264, .window(1, index: 3, grouped: false, minX: 264)),
        // A group takes it by the rule of a drag within a strip.
        (387, .window(1, index: 3, grouped: true, minX: 324)),
        (600, .window(1, index: 4, grouped: true, minX: 510)),
        (790, .window(1, index: 5, grouped: true, minX: 696)),
        (1390, .window(1, index: 5, grouped: false, minX: 702)),
    ])
    func overAnotherWindowsStripATabLandsInTheNearestSlotPastThatWindowsPinnedTabs(
        held: CGFloat,
        expected: Landing
    ) {
        let strip = Self.strip(of: Self.other)
        #expect(destination(at: CGPoint(x: strip.minX + held, y: strip.midY)) == expected)
        // The only tab of a window goes there just the same.
        #expect(destination(at: CGPoint(x: strip.minX + held, y: strip.midY), homeTabs: 1) == expected)
    }

    @Test func theOnlyTabOfAWindowIsNotTornOff() {
        for pointer in [CGPoint(x: 400, y: 300), CGPoint(x: 1200, y: 300), CGPoint(x: -300, y: 900)] {
            #expect(destination(at: pointer, homeTabs: 1) == .strip)
            #expect(destination(at: pointer, homeTabs: 2) != .strip)
        }
    }

    @Test func aPlaceOutsideTheStripsKeepsATabItTookExceptOverTheTabsOwnStrip() {
        let away = Self.strip(of: Self.other)
        #expect(destination(at: CGPoint(x: 400, y: 500), isTakenOutside: true) == .outside)
        #expect(destination(at: CGPoint(x: 400, y: 560), isTakenOutside: true) == .outside)
        #expect(destination(at: CGPoint(x: away.midX, y: away.midY), isTakenOutside: true) == .outside)
        #expect(destination(at: CGPoint(x: 400, y: 581), isTakenOutside: true) == .strip)
    }

    @Test func aWindowInFrontHidesTheStripsBehindIt() {
        let away = Self.strip(of: Self.other)
        let over = CGPoint(x: away.minX + 600, y: away.midY)
        // A window covering the other strip: the tab is over that window's page, and tears off.
        let cover = CGRect(x: 1000, y: 0, width: 800, height: 720)
        #expect(
            destination(at: over, covered: cover)
                == .newWindow(CGRect(x: over.x - 172, y: over.y - 581, width: 800, height: 600))
        )
        // A window covering the tab's own strip does not take the strip's place, but the tab is
        // still level with its strip there.
        let top = CGRect(x: 300, y: 500, width: 400, height: 200)
        #expect(destination(at: CGPoint(x: 400, y: 581), isTakenOutside: true, covered: top) == .outside)
        #expect(destination(at: CGPoint(x: 400, y: 581), covered: top) == .strip)
    }

    @Test func aGroupAndATabThatIsAlreadyThereStayInTheirStrip() throws {
        let away = Self.strip(of: Self.other)
        let over = CGPoint(x: away.minX + 600, y: away.midY)
        var grouped = tabs(ids[..<3])
        let group = grouped.group([ids[0], ids[1]], name: "Group", color: .blue)
        #expect(destination(at: over, dragging: .group(group)) == .strip)
        #expect(destination(at: CGPoint(x: 400, y: 300), dragging: .group(group)) == .strip)
        // A strip that already holds the tab has no place for it: the tab tears off instead.
        #expect(TabDrop.arrival(of: ids[5], in: tabs(ids[3...])) == nil)
        #expect(
            destination(at: over, dragging: .tab(ids[5]))
                == .newWindow(CGRect(x: over.x - 172, y: over.y - 581, width: 800, height: 600))
        )
        #expect(
            TabDrop.arrival(of: ids[0], in: tabs(ids[3...]))?.tabs.map(\.id) == Array(ids[3...]) + [ids[0]]
        )
    }
}
