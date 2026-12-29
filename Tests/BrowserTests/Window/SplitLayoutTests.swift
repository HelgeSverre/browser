import Foundation
import Testing
import Workspace

@testable import Browser

/// Where the panes of a split go, which edge of a page a held tab asks for, and how a split is
/// placed in the strip. Panes are at least 320 wide or 200 tall and the divider is 1 thick.
@Suite("Split layout")
struct SplitLayoutTests {
    private let ids = (0..<5).map { _ in TabID() }

    private func strip(_ count: Int, splitting pairs: [(Int, Int)] = [], axis: TabSplit.Axis = .sideBySide)
        -> TabStrip
    {
        var strip = TabStrip()
        for id in ids.prefix(count) { strip.insert(id, after: nil, select: false, placement: .endOfStrip) }
        for (first, second) in pairs { strip.split(ids[first], with: ids[second], axis: axis) }
        return strip
    }

    @Test(arguments: [
        // Equal halves of what the divider leaves, the odd point going to the first pane.
        (
            TabSplit.Axis.sideBySide, 0.5, CGRect(x: 0, y: 0, width: 500, height: 600),
            CGRect(x: 501, y: 0, width: 500, height: 600)
        ),
        (
            .stacked, 0.5, CGRect(x: 0, y: 0, width: 1001, height: 300),
            CGRect(x: 0, y: 301, width: 1001, height: 299)
        ),
        (
            .sideBySide, 0.7, CGRect(x: 0, y: 0, width: 680, height: 600),
            CGRect(x: 681, y: 0, width: 320, height: 600)
        ),
        // A share that would leave a pane under its minimum stops at the minimum.
        (
            .sideBySide, 0.1, CGRect(x: 0, y: 0, width: 320, height: 600),
            CGRect(x: 321, y: 0, width: 680, height: 600)
        ),
        (
            .stacked, 0.9, CGRect(x: 0, y: 0, width: 1001, height: 399),
            CGRect(x: 0, y: 400, width: 1001, height: 200)
        ),
    ])
    func panesShareTheAreaAlongTheAxis(axis: TabSplit.Axis, fraction: Double, first: CGRect, second: CGRect)
        throws
    {
        let layout = SplitLayout.frames(
            in: CGSize(width: 1001, height: 600),
            axis: axis,
            fraction: fraction,
            active: .first
        )
        #expect(layout.first == first)
        #expect(layout.second == second)
        let divider = try #require(layout.divider)
        #expect(
            axis == .sideBySide
                ? divider.minX == first.maxX && divider.maxX == second.minX : divider.minY == first.maxY
        )
        #expect(!layout.isCollapsed)
        // The caption is the top of each pane and the page has the rest.
        #expect(
            layout.caption(.second) == CGRect(x: second.minX, y: second.minY, width: second.width, height: 22)
        )
        #expect(layout.content(.second)?.minY == second.minY + 22)
        #expect(layout.content(.second)?.maxY == second.maxY)
    }

    @Test func theDrawnShareIsWhatThePaneMinimumsAllow() {
        let size = CGSize(width: 1001, height: 600)
        #expect(
            SplitLayout.frames(in: size, axis: .sideBySide, fraction: 0.5, active: .first).fraction == 0.5
        )
        #expect(
            SplitLayout.frames(in: size, axis: .sideBySide, fraction: 0.1, active: .first).fraction == 0.32
        )
        // The preferred share comes back with the room.
        let wide = SplitLayout.frames(
            in: CGSize(width: 4001, height: 600),
            axis: .sideBySide,
            fraction: 0.1,
            active: .first
        )
        #expect(wide.first?.width == 400)
    }

    @Test(arguments: [
        (TabSplit.Axis.sideBySide, CGSize(width: 640, height: 600)),
        (.stacked, CGSize(width: 1000, height: 400)),
    ])
    func whenTwoPanesDoNotFitTheActiveOneTakesTheArea(axis: TabSplit.Axis, size: CGSize) {
        let whole = CGRect(origin: .zero, size: size)
        for active in [SplitLayout.Side.first, .second] {
            let layout = SplitLayout.frames(in: size, axis: axis, fraction: 0.5, active: active)
            #expect(layout.isCollapsed)
            #expect(layout.pane(active) == whole)
            #expect(layout.pane(active == .first ? .second : .first) == nil)
            #expect(layout.side(at: CGPoint(x: 10, y: 10)) == active)
        }
        // One more point along the axis and both fit.
        let roomy = CGSize(
            width: size.width + (axis == .sideBySide ? 1 : 0),
            height: size.height + (axis == .stacked ? 1 : 0)
        )
        #expect(!SplitLayout.frames(in: roomy, axis: axis, fraction: 0.5, active: .first).isCollapsed)
    }

    @Test func aDraggedDividerGivesAShareOfWhatItLeaves() {
        let size = CGSize(width: 1001, height: 601)
        #expect(SplitLayout.fraction(forDividerAt: 500.5, in: size, axis: .sideBySide) == 0.5)
        #expect(SplitLayout.fraction(forDividerAt: 150.5, in: size, axis: .stacked) == 0.25)
        #expect(SplitLayout.fraction(forDividerAt: -40, in: size, axis: .sideBySide) == 0)
        #expect(SplitLayout.fraction(forDividerAt: 4000, in: size, axis: .sideBySide) == 1)
        #expect(SplitLayout.fraction(forDividerAt: 3, in: .zero, axis: .sideBySide) == 0.5)
    }

    @Test(arguments: [
        // A wide page and a tall one: the edge is the nearest as a share of each side.
        (CGSize(width: 1600, height: 400), CGPoint(x: 100, y: 200), SplitLayout.Edge.left),
        (CGSize(width: 1600, height: 400), CGPoint(x: 1500, y: 200), .right),
        (CGSize(width: 1600, height: 400), CGPoint(x: 800, y: 20), .top),
        (CGSize(width: 1600, height: 400), CGPoint(x: 800, y: 380), .bottom),
        // 300 points from the left of a wide page is nearer than 90 from the top of a short one.
        (CGSize(width: 1600, height: 400), CGPoint(x: 300, y: 90), .left),
        (CGSize(width: 400, height: 1600), CGPoint(x: 90, y: 300), .top),
        // Exact corners are ties: left, then right, then top, then bottom.
        (CGSize(width: 1000, height: 500), CGPoint(x: 100, y: 50), .left),
        (CGSize(width: 1000, height: 500), CGPoint(x: 900, y: 50), .right),
        (CGSize(width: 1000, height: 500), CGPoint(x: 900, y: 450), .right),
        (CGSize(width: 1000, height: 500), CGPoint(x: 500, y: 450), .bottom),
    ])
    func theNearestEdgeByShareTakesAHeldTab(size: CGSize, point: CGPoint, edge: SplitLayout.Edge) {
        #expect(SplitLayout.edge(at: point, in: size) == edge)
    }

    @Test func theMiddleOfAPageAndPointsOutsideItAskForNoEdge() {
        let size = CGSize(width: 1000, height: 500)
        #expect(SplitLayout.edge(at: CGPoint(x: 500, y: 250), in: size) == nil)
        #expect(SplitLayout.edge(at: CGPoint(x: 250, y: 250), in: size) == nil)
        #expect(SplitLayout.edge(at: CGPoint(x: 249, y: 250), in: size) == .left)
        #expect(SplitLayout.edge(at: CGPoint(x: -1, y: 250), in: size) == nil)
        #expect(SplitLayout.edge(at: CGPoint(x: 10, y: 10), in: .zero) == nil)
        #expect(SplitLayout.half(.bottom, in: size) == CGRect(x: 0, y: 250, width: 1000, height: 250))
        #expect(SplitLayout.half(.left, in: size) == CGRect(x: 0, y: 0, width: 500, height: 500))
    }

    // MARK: - Drops on the page area

    private func target(
        _ tab: Int,
        at point: CGPoint,
        in strip: TabStrip,
        over shown: Int?,
        isSingle: Bool = true
    ) -> TabDrop.PaneTarget? {
        TabDrop.paneTarget(
            for: ids[tab],
            at: point,
            in: CGSize(width: 1001, height: 600),
            strip: strip,
            target: shown.map { ids[$0] },
            isSingle: isSingle
        )
    }

    @Test func aTabHeldNearAnEdgeAsksForASplitOnThatSide() {
        let strip = strip(3)
        let right = target(2, at: CGPoint(x: 950, y: 300), in: strip, over: 0)
        #expect(right?.drop == .split(with: ids[0], axis: .sideBySide, leading: false))
        #expect(right?.frame == CGRect(x: 500.5, y: 0, width: 500.5, height: 600))
        #expect(right?.title == "Split Right")
        let top = target(2, at: CGPoint(x: 500, y: 20), in: strip, over: 0)
        #expect(top?.drop == .split(with: ids[0], axis: .stacked, leading: true))
        #expect(top?.title == "Split Above")
        #expect(target(2, at: CGPoint(x: 500, y: 300), in: strip, over: 0) == nil)
    }

    @Test func aTabHeldOverASplitReplacesThePaneUnderIt() {
        var strip = strip(4, splitting: [(0, 1)])
        strip.setSplitFraction(0.7, containing: ids[0])
        // The whole pane counts, its middle included: a third page never nests.
        let first = target(3, at: CGPoint(x: 350, y: 300), in: strip, over: 0)
        #expect(first?.drop == .replace(ids[0]))
        #expect(first?.frame == CGRect(x: 0, y: 0, width: 680, height: 600))
        #expect(first?.title == "Replace pane")
        #expect(target(3, at: CGPoint(x: 900, y: 300), in: strip, over: 0)?.drop == .replace(ids[1]))
        // The divider itself is neither pane.
        #expect(target(3, at: CGPoint(x: 680.5, y: 300), in: strip, over: 0) == nil)
    }

    @Test func aPageAreaTakesOnlyASingleTabAndNeverTheTabItShows() {
        var strip = strip(4, splitting: [(0, 1)])
        strip.pin(ids[3])
        let edge = CGPoint(x: 950, y: 300)
        // A tab that is pinned or in a split where it is held from.
        #expect(target(2, at: edge, in: strip, over: 0, isSingle: false) == nil)
        // No target, an unknown one, the tab itself and a pinned target.
        #expect(target(2, at: edge, in: strip, over: nil) == nil)
        #expect(target(2, at: edge, in: strip, over: 4) == nil)
        #expect(target(2, at: edge, in: strip, over: 2) == nil)
        #expect(target(2, at: edge, in: strip, over: 3) == nil)
        // A member of the shown split is not dropped on its own pane.
        #expect(target(1, at: edge, in: strip, over: 0) == nil)
    }

    @Test func aTabHeldOverAPageAreaGoesToItsPaneBeforeItIsTornOff() {
        let strip = strip(3)
        let home = TabDrop.Place(
            window: CGRect(x: 100, y: 100, width: 1000, height: 800),
            strip: CGRect(x: 180, y: 862, width: 900, height: 38),
            tabs: strip,
            arranged: { TabStripLayout.frames(width: 900, height: 38, runs: $0.runs, selected: $0.selected) },
            page: CGRect(x: 100, y: 100, width: 1000, height: 700),
            target: ids[0]
        )
        func destination(_ pointer: CGPoint, among places: [TabDrop.Place], pinned: Bool = false)
            -> TabDrop.Destination
        {
            var places = places
            if pinned { places[0].tabs.pin(ids[2]) }
            return TabDrop.destination(
                of: .tab(ids[2]),
                at: pointer,
                grab: 20,
                width: 184,
                from: 0,
                among: places
            )
        }
        // The screen's y axis points up and the page area's down: near the top of the screen
        // rectangle is the top edge.
        guard case .pane(0, let top) = destination(CGPoint(x: 600, y: 780), among: [home]) else {
            Issue.record("the top edge takes the tab")
            return
        }
        #expect(top.drop == .split(with: ids[0], axis: .stacked, leading: true))
        #expect(top.frame == CGRect(x: 0, y: 0, width: 1000, height: 350))
        guard case .pane(0, let right) = destination(CGPoint(x: 1090, y: 450), among: [home]) else {
            Issue.record("the right edge takes the tab")
            return
        }
        #expect(right.drop == .split(with: ids[0], axis: .sideBySide, leading: false))
        // The middle is neutral, so the tab is torn off as before, and a pinned tab always is.
        guard case .newWindow = destination(CGPoint(x: 600, y: 450), among: [home]) else {
            Issue.record("the middle tears the tab off")
            return
        }
        guard case .newWindow = destination(CGPoint(x: 1090, y: 450), among: [home], pinned: true) else {
            Issue.record("a pinned tab is not taken by a pane")
            return
        }
        // A window without a target, as one on another profile is, takes no tab in its page.
        var foreign = home
        foreign.target = nil
        guard case .newWindow = destination(CGPoint(x: 1090, y: 450), among: [foreign]) else {
            Issue.record("a window that takes no page tears the tab off")
            return
        }
    }

    @Test func aHeldPairGoesToAnotherStripOrAWindowOfItsOwnButToNoPageArea() {
        let home = strip(3, splitting: [(0, 1)])
        var away = TabStrip()
        let guests = [TabID(), TabID()]
        for id in guests { away.insert(id, after: nil, select: false, placement: .endOfStrip) }
        let arranged: (TabStrip) -> TabStripLayout = {
            TabStripLayout.frames(
                width: 900,
                height: 38,
                runs: $0.runs,
                selected: $0.selected,
                splits: $0.splits
            )
        }
        func places(_ tabs: TabStrip) -> [TabDrop.Place] {
            [
                TabDrop.Place(
                    window: CGRect(x: 100, y: 100, width: 1000, height: 800),
                    strip: CGRect(x: 180, y: 862, width: 900, height: 38),
                    tabs: tabs,
                    arranged: arranged,
                    page: CGRect(x: 100, y: 100, width: 1000, height: 700),
                    target: ids[2]
                ),
                TabDrop.Place(
                    window: CGRect(x: 1300, y: 100, width: 1000, height: 800),
                    strip: CGRect(x: 1380, y: 862, width: 900, height: 38),
                    tabs: away,
                    arranged: arranged,
                    page: CGRect(x: 1300, y: 100, width: 1000, height: 700),
                    target: guests[0]
                ),
            ]
        }
        func destination(_ pointer: CGPoint, from tabs: TabStrip) -> TabDrop.Destination {
            TabDrop.destination(
                of: .tab(ids[1]),
                at: pointer,
                grab: 20,
                width: 299,
                from: 0,
                among: places(tabs)
            )
        }
        // Over the other strip the pair has a slot as one item of its own width.
        guard case .window(1, let slot) = destination(CGPoint(x: 1400, y: 880), from: home) else {
            Issue.record("the other strip takes the pair")
            return
        }
        #expect(slot.move == .tab(ids[1], to: 0, joining: nil))
        #expect(slot.frame.width == 299)
        // No page area takes it, its own or another's: there it is torn off.
        for pointer in [CGPoint(x: 1090, y: 450), CGPoint(x: 2290, y: 450)] {
            guard case .newWindow = destination(pointer, from: home) else {
                Issue.record("a page area does not take a pair")
                return
            }
        }
        // A window that holds nothing but the pair has no window to leave.
        #expect(destination(CGPoint(x: 600, y: 450), from: strip(2, splitting: [(0, 1)])) == .strip)
    }

    // MARK: - The strip

    private func arranged(_ strip: TabStrip, width: CGFloat = 1400, compact: Bool = false) -> TabStripLayout {
        TabStripLayout.frames(
            width: width,
            height: 38,
            runs: strip.runs,
            selected: strip.selected,
            compact: compact,
            splits: strip.splits
        )
    }

    @Test func aSplitIsOneItemWithAMarkTwoHalvesAndOneCloseMark() throws {
        var strip = strip(3, splitting: [(0, 1)])
        strip.select(ids[1])
        let layout = arranged(strip)
        let pair = try #require(layout.pairs.first)
        // 8, a mark of 14, 3, two halves of 124, 3, a close mark of 18 and 5: 299 in all.
        #expect(pair.frame == CGRect(x: 0, y: 5, width: 299, height: 28))
        #expect(pair.mark == CGRect(x: 8, y: 12, width: 14, height: 14))
        #expect(layout.tabs[ids[0]] == CGRect(x: 25, y: 8, width: 124, height: 22))
        #expect(layout.tabs[ids[1]] == CGRect(x: 149, y: 8, width: 124, height: 22))
        #expect(pair.close == CGRect(x: 276, y: 10, width: 18, height: 18))
        #expect(!pair.isComposite)
        // The next tab follows after the usual gap, and both members keep their place in the order.
        #expect(layout.tabs[ids[2]]?.minX == 301)
        #expect(layout.order == Array(ids.prefix(3)))
        #expect(layout.unitFrame(of: ids[1]) == pair.frame)
        #expect(layout.unitFrame(of: ids[2]) == layout.tabs[ids[2]])
        // Without the splits the same strip is three plain tabs.
        #expect(TabStripLayout.frames(width: 1400, height: 38, runs: strip.runs, selected: nil).pairs.isEmpty)
    }

    @Test func amongCompactTabsASelectedPairKeepsOneTitleAndAnyOtherIsOneMark() throws {
        var strip = TabStrip()
        let many = (0..<24).map { _ in TabID() }
        for id in many { strip.insert(id, after: nil, select: false, placement: .endOfStrip) }
        strip.split(many[0], with: many[1], axis: .sideBySide)
        strip.split(many[4], with: many[5], axis: .stacked)
        strip.select(many[1])
        let layout = arranged(strip, width: 900, compact: true)
        #expect(layout.isCompact)
        let selected = try #require(layout.pairs.first)
        // The focused half keeps the narrowest full width and the other shows its mark.
        #expect(layout.tabs[many[0]]?.width == 28)
        #expect(layout.tabs[many[1]]?.width == 72)
        #expect(selected.frame.width == 151)
        #expect(!selected.isComposite)
        let background = try #require(layout.pairs.last)
        #expect(background.isComposite)
        #expect(background.frame.width == 34)
        #expect(background.mark == nil && background.close == nil)
        // Only the active member has a frame, the item's, so a press there selects the pair.
        #expect(layout.tabs[many[4]] == background.frame)
        #expect(layout.tabs[many[5]] == nil)
        #expect(!layout.order.contains(many[5]))
    }

    @Test func aDraggedHalfMovesThePairAndNoSlotIsBetweenTheTwoTabsOfASplit() {
        let strip = strip(5, splitting: [(1, 2)])
        let arranged: (TabStrip) -> TabStripLayout = { self.arranged($0) }
        // The pair can end before, between and after the three other tabs, wherever it is held.
        let pair = TabDrop.slots(forTab: ids[2], in: strip, arranged: arranged)
        #expect(pair.map(\.move) == (0...3).map { .tab(ids[2], to: $0, joining: nil) })
        #expect(pair.allSatisfy { $0.frame.width == 299 })
        // A single tab has no slot between the pair's tabs: index 1 among the others is before
        // the pair and index 3 after it.
        let single = TabDrop.slots(forTab: ids[0], in: strip, arranged: arranged)
        #expect(single.map(\.move) == [0, 2, 3, 4].map { .tab(ids[0], to: $0, joining: nil) })
        for slot in pair + single {
            var moved = strip
            slot.move.apply(to: &moved)
            #expect(moved.splits.count == 1)
            let first = moved.tabs.firstIndex { $0.id == ids[1] } ?? -2
            #expect(moved.tabs.indices.contains(first + 1) && moved.tabs[first + 1].id == ids[2])
        }
    }
}
