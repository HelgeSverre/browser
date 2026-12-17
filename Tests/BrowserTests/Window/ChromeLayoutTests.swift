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
        fullScreen: Bool = false,
        showsFindBar: Bool = false
    ) -> ChromeLayout {
        ChromeLayout.frames(
            size: CGSize(width: 1280, height: 800),
            stripHeight: stripHeight,
            leadingInset: 74,
            position: position,
            fullScreen: fullScreen,
            showsFindBar: showsFindBar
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
        #expect(layout.findBar == nil)
        #expect(layout.toolbar == CGRect(x: 0, y: 40, width: 1280, height: 44))
        #expect(layout.separator.maxY == page.minY)
        #expect(layout.topBar == (position == .top ? CGRect(x: 0, y: 84, width: 1280, height: 32) : nil))
        #expect(
            layout.bottomBar == (position == .bottom ? CGRect(x: 0, y: 766, width: 1280, height: 34) : nil)
        )
        #expect(layout.sidePanel == (position == .side ? CGRect(x: 0, y: 85, width: 236, height: 715) : nil))

        let searching = frames(position, showsFindBar: true)
        #expect(searching.findBar?.minY == layout.toolbar.maxY)
        #expect(searching.findBar?.maxY == searching.topBar?.minY ?? searching.separator.minY)
        #expect(searching.page.minY == page.minY + ChromeLayout.toolbarHeight)
        #expect(searching.page.maxY == page.maxY)
        #expect(searching.page.width == page.width)
        #expect(searching.bottomBar == layout.bottomBar)
        if let panel = searching.sidePanel { #expect(panel.minY == searching.page.minY) }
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

    @Test func everyPositionTheProfileCanAskForHasAPlace() {
        for position in [ChromeLayout.Position.top, .side, .bottom, .hidden] {
            #expect(ChromeLayout.supported(position) == position)
        }
    }

    @Test(
        arguments: [
            (236.0, 236.0), (300.5, 300.5), (180, 180), (179, 180), (0, 180), (-40, 180), (480, 480),
            (481, 480), (.infinity, 236), (.nan, 236),
        ] as [(Double, Double)]
    )
    func theStoredPanelWidthIsKeptInsideTheRangeTheWindowAllows(stored: Double, width: Double) {
        #expect(ChromeLayout.panelWidth(for: stored) == CGFloat(width))
    }

    @Test func thePanelTakesItsWidthFromThePageAndNeverMoreThanHalfTheWindow() {
        func frames(width: CGFloat, panel: CGFloat) -> ChromeLayout {
            ChromeLayout.frames(
                size: CGSize(width: width, height: 800),
                stripHeight: 40,
                leadingInset: 74,
                position: .side,
                panelWidth: panel,
                fullScreen: false
            )
        }
        let wide = frames(width: 1280, panel: 300)
        #expect(wide.sidePanel == CGRect(x: 0, y: 85, width: 300, height: 715))
        #expect(wide.page == CGRect(x: 300, y: 85, width: 980, height: 715))
        // The narrowest window is 480 wide; a panel set wider than half of it gives way.
        let narrow = frames(width: 480, panel: 300)
        #expect(narrow.sidePanel?.width == 240)
        #expect(narrow.page == CGRect(x: 240, y: 85, width: 240, height: 715))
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
        // A collapsed group is its chip alone: the extent stays under it, but no line is drawn.
        let closed = layout.groups[1]
        #expect(closed.chip == CGRect(x: group.line.maxX + 8, y: 8, width: 60, height: 22))
        #expect(closed.line == CGRect(x: group.line.maxX + 8, y: 30, width: 60, height: 2))
        #expect(layout.newTab.minX == closed.line.maxX + 8)
        #expect(group.isUnderlined && !closed.isUnderlined)
    }

    @Test func chipsAndPinnedTabsKeepTheirWidthWhileTheTabsOfEveryRunShrinkAlike() throws {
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

        // Two pinned tabs lead the row as marks, 2 apart and a run gap before the loose tab. 520
        // wide leaves 448; the marks and those gaps add 78 to the 132, so the tabs share 238: 79.
        var pinning = strip
        for id in ids[4...5] {
            pinning.insert(id, after: nil, select: false, placement: .endOfStrip)
            pinning.pin(id)
        }
        func pinned(width: CGFloat, compact: Bool = false) -> TabStripLayout {
            TabStripLayout.frames(
                width: width,
                height: 38,
                runs: pinning.runs,
                selected: pinning.selected,
                compact: compact,
                chipWidths: [open: 50, folded: 60]
            )
        }
        let roomy = pinned(width: 520)
        #expect(roomy.order == [ids[4], ids[5]] + ids.prefix(3))
        #expect(roomy.tabs[ids[4]] == CGRect(x: 0, y: 5, width: 34, height: 28))
        #expect(roomy.tabs[ids[5]] == CGRect(x: 36, y: 5, width: 34, height: 28))
        #expect(roomy.tabWidth == 79)
        #expect(roomy.tabs[ids[0]] == CGRect(x: 78, y: 5, width: 79, height: 28))
        // When the other tabs drop to their marks, a selected pinned tab does not widen.
        pinning.select(ids[5])
        let compact = pinned(width: 400, compact: true)
        #expect(compact.isCompact)
        #expect(compact.order.compactMap { compact.tabs[$0]?.width } == [34, 34, 34, 34, 34])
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

    // Forty tabs at their narrowest take 40 * 72 + 39 * 2 = 2958 of the 928 there is room for.
    @Test(arguments: [0, 17, 39])
    func fortyTabsStayAtTheirNarrowestAndTheRowSlidesToTheSelectedOne(selected: Int) throws {
        let many = (0..<40).map { _ in TabID() }
        let layout = TabStripLayout.frames(
            width: 1000,
            height: 38,
            runs: [.loose(many)],
            selected: many[selected]
        )
        #expect(layout.order == many && !layout.isCompact)
        #expect(layout.tabs.values.allSatisfy { $0.width == 72 })
        #expect(layout.room == 928 && layout.maximumScroll == 2030)
        #expect(layout.tabArea.width == 928 && layout.newTab.minX == 936)
        let frame = try #require(layout.tabs[many[selected]])
        #expect(frame.minX >= 0 && frame.maxX <= 928)
        #expect((0...2030).contains(layout.scroll))
        // The row slides as one: every tab is where the offset puts it.
        for (index, id) in many.enumerated() {
            #expect(layout.tabs[id]?.minX == CGFloat(index) * 74 - layout.scroll)
        }
    }

    @Test func theRowSlidesByWhatIsAskedWithinItsLimitsAndFurtherOnlyToShowTheSelectedTab() throws {
        let many = (0..<40).map { _ in TabID() }
        func layout(selected: Int, scroll: CGFloat, reveals: Bool) -> TabStripLayout {
            TabStripLayout.frames(
                width: 1000,
                height: 38,
                runs: [.loose(many)],
                selected: many[selected],
                scroll: scroll,
                revealsSelected: reveals
            )
        }
        // Left alone, the row goes where it is asked and no further than its ends.
        #expect(layout(selected: 0, scroll: 500, reveals: false).scroll == 500)
        #expect(layout(selected: 0, scroll: 500, reveals: false).tabs[many[0]]?.minX == -500)
        #expect(layout(selected: 0, scroll: 99_999, reveals: false).scroll == 2030)
        #expect(layout(selected: 0, scroll: -40, reveals: false).scroll == 0)
        #expect(layout(selected: 0, scroll: 10.4, reveals: false).scroll == 10)
        // A selected tab that can be seen whole leaves the row where it is: the eleventh tab spans
        // 740 to 812, inside 500 to 1428.
        #expect(layout(selected: 10, scroll: 500, reveals: true).scroll == 500)
        // One cut off at either end brings the row just far enough.
        #expect(layout(selected: 0, scroll: 500, reveals: true).scroll == 0)
        #expect(layout(selected: 6, scroll: 500, reveals: true).scroll == 444)
        // The twenty-first tab ends at 20 * 74 + 72 = 1552, which is 624 past the room.
        #expect(layout(selected: 20, scroll: 0, reveals: true).scroll == 624)
        #expect(layout(selected: 20, scroll: 0, reveals: true).tabs[many[20]]?.maxX == 928)
    }

    @Test func compactTabsDropToTheirMarksOnlyWhenTheNarrowestFullTabsDoNotFit() throws {
        func layout(_ count: Int, compact: Bool, selected: Int = 0) -> TabStripLayout {
            TabStripLayout.frames(
                width: 1000,
                height: 38,
                runs: [.loose(Array(ids.prefix(count)))],
                selected: ids[selected],
                compact: compact
            )
        }
        // Twelve tabs share (928 - 22) / 12 = 75.5, so they are still full tabs.
        let roomy = layout(12, compact: true)
        #expect(!roomy.isCompact && roomy.tabWidth == 75)
        // Thirteen would get 69.5. Without the setting they stay at 72 and the row slides.
        let full = layout(13, compact: false)
        #expect(!full.isCompact && full.tabWidth == 72)
        // Thirteen tabs of 72 and twelve gaps make 960, which is 32 more than the room.
        #expect(full.maximumScroll == 32)
        // With it every tab but the selected one shows only its mark, and the row fits again.
        let compact = layout(13, compact: true, selected: 4)
        #expect(compact.isCompact && compact.tabWidth == 34 && compact.maximumScroll == 0)
        let widths: [CGFloat] = compact.order.compactMap { compact.tabs[$0]?.width }
        var expected = [CGFloat](repeating: 34, count: 13)
        expected[4] = 72
        #expect(widths == expected)
        // Four marks and their gaps, then the full tab and its gap: 144 + 74.
        #expect(compact.tabs[ids[5]]?.minX == 218)
        // Twelve marks, the full tab and twelve gaps: 408 + 72 + 24.
        #expect(compact.tabArea.width == 504)
        #expect(compact.newTab.minX == 512)
    }

    @Test(arguments: [0, 22, 39])
    func fortyCompactTabsSlideAndKeepTheSelectedOneWholeAndFull(selected: Int) throws {
        let many = (0..<40).map { _ in TabID() }
        var strip = TabStrip()
        for id in many { strip.insert(id, after: nil, select: false, placement: .endOfStrip) }
        let group = strip.group(Array(many[10..<14]), name: "Group", color: .teal)
        strip.select(many[selected])
        let layout = TabStripLayout.frames(
            width: 1000,
            height: 38,
            runs: strip.runs,
            selected: strip.selected,
            compact: true,
            chipWidths: [group: 60]
        )
        #expect(layout.isCompact && layout.order == many)
        // 39 marks (1326), one full tab (72), 37 gaps of 2 (74), two run gaps of 8, a chip of 60
        // and its gap of 4 make a row of 1552 for a room of 928.
        #expect(layout.maximumScroll == 624)
        #expect(layout.tabs.values.allSatisfy { $0.width >= 34 })
        let frame = try #require(layout.tabs[many[selected]])
        #expect(frame.width == 72 && frame.minX >= 0 && frame.maxX <= 928)
        // The chip keeps its width whatever the tabs do.
        #expect(layout.groups.first?.chip?.width == 60)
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
