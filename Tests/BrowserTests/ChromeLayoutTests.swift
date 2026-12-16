import Foundation
import Profile
import Testing
import Workspace

@testable import Browser

@Suite("Window chrome layout")
struct ChromeLayoutTests {
    private func frames(
        _ position: ChromeLayout.Position,
        stripHeight: CGFloat = 40,
        fullScreen: Bool = false
    ) -> ChromeLayout {
        ChromeLayout.frames(
            size: CGSize(width: 1280, height: 800),
            stripHeight: stripHeight,
            leadingInset: 74,
            position: position,
            fullScreen: fullScreen
        )
    }

    @Test(arguments: [
        (ChromeLayout.Position.top, CGRect(x: 0, y: 117, width: 1280, height: 683)),
        (.side, CGRect(x: 236, y: 85, width: 1044, height: 715)),
        (.bottom, CGRect(x: 0, y: 85, width: 1280, height: 681)),
        (.hidden, CGRect(x: 0, y: 85, width: 1280, height: 715)),
    ])
    func thePageTakesWhatTheBarsLeave(position: ChromeLayout.Position, page: CGRect) {
        let layout = frames(position)
        #expect(layout.page == page)
        #expect(layout.toolbar == CGRect(x: 0, y: 40, width: 1280, height: 44))
        #expect(layout.separator.maxY == page.minY)
        #expect(layout.topBar == (position == .top ? CGRect(x: 0, y: 84, width: 1280, height: 32) : nil))
        #expect(
            layout.bottomBar == (position == .bottom ? CGRect(x: 0, y: 766, width: 1280, height: 34) : nil)
        )
        #expect(layout.sidePanel == (position == .side ? CGRect(x: 0, y: 85, width: 236, height: 715) : nil))
    }

    @Test func theStripFillsTheMeasuredTitleBarPastTheWindowButtons() {
        let measured = frames(.hidden, stripHeight: 38)
        #expect(measured.strip == CGRect(x: 74, y: 0, width: 1196, height: 38))
        #expect(measured.toolbar.minY == 38)
        #expect(measured.page == CGRect(x: 0, y: 83, width: 1280, height: 717))
        // A full-screen window has no buttons to leave room for.
        #expect(frames(.hidden, stripHeight: 38, fullScreen: true).strip.minX == 10)
        #expect(frames(.hidden, stripHeight: 38, fullScreen: true).strip.maxX == 1270)
    }

    @Test func aSidePanelRequestGetsTheTopBarUntilThePanelExists() {
        #expect(ChromeLayout.supported(.side) == .top)
        for position in [ChromeLayout.Position.top, .bottom, .hidden] {
            #expect(ChromeLayout.supported(position) == position)
        }
    }
}

@Suite("Tab strip layout")
struct TabStripLayoutTests {
    private let ids = (0..<30).map { _ in TabID() }

    private func loose(_ count: Int, width: CGFloat, selected: Int = 0) -> TabStripLayout {
        TabStripLayout.frames(
            width: width,
            height: 38,
            runs: [.loose(Array(ids.prefix(count)))],
            selected: ids[selected]
        )
    }

    @Test func tabsShareTheStripEquallyBetweenTheirWidestAndNarrowest() throws {
        // 1000 wide: the search button takes 28 at the end, the new-tab button 28 with 8 either side.
        let few = loose(3, width: 1000)
        #expect(few.tabWidth == 184)
        #expect(few.tabs[ids[0]] == CGRect(x: 0, y: 5, width: 184, height: 28))
        #expect(few.tabs[ids[1]]?.minX == 186)
        #expect(few.newTab == CGRect(x: 564, y: 5, width: 28, height: 28))
        #expect(few.search == CGRect(x: 972, y: 5, width: 28, height: 28))

        // Eight tabs in 928 with seven gaps of 2: (928 - 14) / 8 = 114.25, rounded down.
        let more = loose(8, width: 1000)
        #expect(more.tabWidth == 114)
        #expect(Set(more.tabs.values.map(\.width)) == [114])
        let last = try #require(more.tabs[ids[7]])
        #expect(last.maxX <= 928)
        #expect(more.newTab.minX == last.maxX + 8)

        // A different strip height moves everything, so no vertical position is a constant.
        let taller = TabStripLayout.frames(
            width: 1000,
            height: 40,
            runs: [.loose([ids[0]])],
            selected: ids[0]
        )
        #expect(taller.tabs[ids[0]]?.minY == 6)
    }

    @Test(arguments: [0, 7, 19])
    func theNarrowestTabsSlideToKeepTheSelectedOneWhole(selected: Int) throws {
        let layout = loose(20, width: 1000, selected: selected)
        #expect(layout.tabWidth == 72)
        #expect(layout.tabArea == CGRect(x: 0, y: 0, width: 928, height: 38))
        let frame = try #require(layout.tabs[ids[selected]])
        #expect(frame.minX >= 0 && frame.maxX <= 928)
        #expect(layout.newTab.minX == 936)
        // Order and spacing survive the slide.
        let starts = layout.order.compactMap { layout.tabs[$0]?.minX }
        let steps = Set(zip(starts, starts.dropFirst()).map { $0.1 - $0.0 })
        #expect(steps == [74])
    }

    /// A loose tab, an open group of two and a collapsed group of one.
    private func grouped() -> (strip: TabStrip, open: GroupID, folded: GroupID) {
        var strip = TabStrip()
        for id in ids.prefix(4) { strip.insert(id, after: nil, select: false, placement: .endOfStrip) }
        let open = strip.group([ids[1], ids[2]], name: "Open", color: .green)
        let folded = strip.group([ids[3]], name: "Folded", color: .pink)
        strip.setCollapsed(folded, true)
        return (strip, open, folded)
    }

    @Test func aGroupKeepsItsChipWidthAndIsUnderlinedAcrossItsShownTabs() throws {
        let (strip, open, folded) = grouped()
        #expect(strip.groups.map(\.isCollapsed) == [false, true])
        let layout = TabStripLayout.frames(
            width: 1000,
            height: 38,
            runs: strip.runs,
            selected: strip.selected,
            chipWidths: [open: 50, folded: 60]
        )
        #expect(layout.order == Array(ids.prefix(3)))
        try #require(layout.groups.map(\.id) == [open, folded])
        let first = try #require(layout.tabs[ids[0]])
        let group = layout.groups[0]
        let chip = try #require(group.chip)
        #expect(chip == CGRect(x: first.maxX + 8, y: 8, width: 50, height: 22))
        let second = try #require(layout.tabs[ids[1]])
        #expect(second.minX == chip.maxX + 4)
        #expect(layout.tabs[ids[2]]?.minX == second.maxX + 2)
        // The line runs under the chip and both tabs, two points below the tabs.
        #expect(group.line.minX == chip.minX)
        #expect(group.line.maxX == layout.tabs[ids[2]]?.maxX)
        #expect(group.line.minY == first.maxY + 2 && group.line.height == 2)
        // A collapsed group is its chip with the line right under it.
        let closed = layout.groups[1]
        #expect(closed.chip == CGRect(x: group.line.maxX + 8, y: 8, width: 60, height: 22))
        #expect(closed.line == CGRect(x: group.line.maxX + 8, y: 30, width: 60, height: 2))
        #expect(layout.newTab.minX == closed.line.maxX + 8)
    }

    @Test func chipsKeepTheirWidthWhileTheTabsOfEveryRunShrinkAlike() throws {
        let (strip, open, folded) = grouped()
        // 500 wide leaves 428 for the row. Gaps of 8, 4, 2 and 8 and chips of 50 and 60 take 132,
        // so three tabs share 296: 98 each, rounded down.
        let layout = TabStripLayout.frames(
            width: 500,
            height: 38,
            runs: strip.runs,
            selected: strip.selected,
            chipWidths: [open: 50, folded: 60]
        )
        #expect(layout.tabWidth == 98)
        #expect(layout.order.compactMap { layout.tabs[$0]?.width } == [98, 98, 98])
        #expect(layout.groups.map { $0.chip?.width } == [50, 60])
        #expect(try #require(layout.groups.last?.chip).maxX == 426)
        #expect(layout.newTab.minX == 434)
    }

    @Test func withoutLabelsAnOpenGroupIsOnlyUnderlinedAndACollapsedOneKeepsItsChip() throws {
        let (strip, open, folded) = grouped()
        let layout = TabStripLayout.frames(
            width: 1000,
            height: 38,
            runs: strip.runs,
            selected: strip.selected,
            chipWidths: [open: 50, folded: 24],
            showsGroupLabels: false
        )
        try #require(layout.groups.map(\.id) == [open, folded])
        let first = try #require(layout.tabs[ids[0]])
        let second = try #require(layout.tabs[ids[1]])
        let third = try #require(layout.tabs[ids[2]])
        // The group starts a run gap after the loose tab, with no room kept for a chip.
        #expect(second.minX == first.maxX + 8)
        #expect(layout.groups[0].chip == nil)
        #expect(
            layout.groups[0].line == CGRect(x: second.minX, y: 35, width: third.maxX - second.minX, height: 2)
        )
        #expect(layout.groups[1].chip == CGRect(x: third.maxX + 8, y: 8, width: 24, height: 22))
        #expect(layout.groups[1].line == CGRect(x: third.maxX + 8, y: 30, width: 24, height: 2))
        #expect(layout.newTab.minX == third.maxX + 8 + 24 + 8)
    }

    @Test func anEmptyStripStillPlacesItsButtons() {
        let layout = TabStripLayout.frames(width: 300, height: 38, runs: [], selected: nil)
        #expect(layout.order.isEmpty)
        #expect(layout.newTab.minX == 0)
        #expect(layout.search.maxX == 300)
    }
}

@Suite("Theme bridge")
struct ThemeBridgeTests {
    @Test func everyGroupColourAndAccentMapsToItsOwnHue() {
        let groups = GroupColor.allCases.map(ThemeBridge.hue)
        #expect(Set(groups).count == GroupColor.allCases.count)
        let accents = Settings.Accent.allCases.map(ThemeBridge.hue)
        #expect(Set(accents).count == Settings.Accent.allCases.count)
        // The names agree across the three libraries, not only the counts.
        for color in GroupColor.allCases {
            #expect("\(ThemeBridge.hue(color))" == color.rawValue)
        }
        for accent in Settings.Accent.allCases {
            #expect("\(ThemeBridge.hue(accent))" == accent.rawValue)
        }
    }

    @Test func aLaunchArgumentChoosesTheColourMode() {
        #expect(ThemeBridge.colorMode(in: ["Browser"]) == nil)
        #expect(
            ThemeBridge.colorMode(in: ["Browser", "--appearance=light", "https://example.test"]) == .light
        )
        #expect(ThemeBridge.colorMode(in: ["Browser", "--appearance=dark"]) == .dark)
        #expect(ThemeBridge.colorMode(in: ["Browser", "--appearance=sepia"]) == nil)
    }
}
