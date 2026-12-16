import AppKit
import Carbon.HIToolbox
import Interface
import Testing
import Workspace

@testable import Browser

/// Reordering, closing and scrolling in the strip, driven as the pointer drives them: the strip
/// reads what follows a press from its event source, which each test supplies.
extension ViewportTests {
    /// A window with `count` tabs, the first selected.
    private func windowWithTabs(_ count: Int, in browser: Browser) throws -> (BrowserWindow, [BrowserTab]) {
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        var tabs = [first]
        for _ in 1..<count { tabs.append(window.openTab(beside: tabs.last, selected: false)) }
        #expect(window.strip.selected == first.id)
        return (window, tabs)
    }

    private func escape(in window: NSWindow?) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window?.windowNumber ?? 0,
                context: nil,
                characters: "\u{1B}",
                charactersIgnoringModifiers: "\u{1B}",
                isARepeat: false,
                keyCode: UInt16(kVK_Escape)
            )
        )
    }

    /// Records every drop the strip commits, and still hands each to the window.
    private func recordMoves(of strip: TabStripView) -> () -> [TabDrop.Move] {
        var moves: [TabDrop.Move] = []
        let forward = strip.onMove
        strip.onMove = { move in
            moves.append(move)
            forward(move)
        }
        return { moves }
    }

    /// Presses at `start` and hands the strip `later` one event at a time. Before each event
    /// `observe` is called with the number of events handed over so far.
    private func drag(
        in strip: TabStripView,
        from start: CGPoint,
        then later: [NSEvent],
        observe: @escaping (Int) -> Void = { _ in }
    ) throws {
        var index = 0
        strip.nextPointerEvent = {
            observe(index)
            defer { index += 1 }
            return index < later.count ? later[index] : nil
        }
        strip.mouseDown(with: try press(.leftMouseDown, in: strip, at: start))
        #expect(index >= later.count)
        #expect(!strip.isDragging)
    }

    @Test func aDragPastTheThresholdMovesTheTabWithThePointerAndCommitsOneMoveOnRelease() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowWithTabs(3, in: browser)
        let strip = window.tabStrip
        let moves = recordMoves(of: strip)
        let frames = try tabs.map { try #require(strip.frame(of: $0.id)) }
        let item = try #require(strip.item(for: tabs[1].id))
        let step = frames[1].minX - frames[0].minX
        #expect(step == frames[0].width + 2)
        let start = CGPoint(x: frames[1].midX, y: frames[1].midY)
        let placed = try #require(window.window).frame

        var held: [Int: CGFloat] = [:]
        var live: [Int: [CGFloat?]] = [:]
        var dragging: [Int: Bool] = [:]
        try drag(
            in: strip,
            from: start,
            then: [
                // Three points is not a drag yet.
                try press(.leftMouseDragged, in: strip, at: CGPoint(x: start.x + 3, y: start.y)),
                // Half a tab on, the tab has followed but its centre has not passed the midpoint.
                try press(.leftMouseDragged, in: strip, at: CGPoint(x: start.x + step / 2 - 1, y: start.y)),
                // A whole place on, the third tab has made room. The pointer has strayed below the
                // strip, by less than the strip is high, which is not far enough to leave it.
                try press(
                    .leftMouseDragged,
                    in: strip,
                    at: CGPoint(x: start.x + step, y: strip.bounds.maxY + strip.bounds.height - 1)
                ),
                // Far past the end the tab stops at the last place there is.
                try press(.leftMouseDragged, in: strip, at: CGPoint(x: start.x + 4000, y: start.y)),
                try press(.leftMouseUp, in: strip, at: CGPoint(x: start.x + 4000, y: start.y)),
            ]
        ) { handed in
            held[handed] = item.frame.minX
            live[handed] = tabs.map { strip.frame(of: $0.id)?.minX }
            dragging[handed] = strip.isDragging
        }

        // The press selected the tab before anything moved.
        #expect(dragging == [0: false, 1: false, 2: true, 3: true, 4: true])
        #expect(held[1] == frames[1].minX)
        #expect(held[2] == frames[1].minX + step / 2 - 1)
        #expect(live[2] == frames.map(\.minX))
        // The other tabs are drawn as the drop would leave them, and the tab is under the pointer.
        #expect(held[3] == frames[2].minX)
        #expect(live[3] == [frames[0].minX, frames[2].minX, frames[1].minX])
        #expect(held[4] == frames[2].minX)

        #expect(moves() == [.tab(tabs[1].id, to: 2, joining: nil)])
        #expect(window.strip.tabs.map(\.id) == [tabs[0].id, tabs[2].id, tabs[1].id])
        #expect(window.strip.selected == tabs[1].id)
        #expect(strip.tabIDs == [tabs[0].id, tabs[2].id, tabs[1].id])
        #expect(item.frame == strip.frame(of: tabs[1].id) && item.frame.minX == frames[2].minX)
        #expect(strip.item(for: tabs[2].id)?.frame.minX == frames[1].minX)
        // Dragging a tab never moves the window.
        #expect(window.window?.frame == placed)
    }

    @Test func aPressThatStaysWithinTheThresholdOnlySelects() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowWithTabs(3, in: browser)
        let strip = window.tabStrip
        let moves = recordMoves(of: strip)
        let frame = try #require(strip.frame(of: tabs[2].id))
        let start = CGPoint(x: frame.midX, y: frame.midY)
        var selectedOnPress: TabID?
        try drag(
            in: strip,
            from: start,
            then: [
                try press(.leftMouseDragged, in: strip, at: CGPoint(x: start.x - 3, y: start.y + 2)),
                try press(.leftMouseDragged, in: strip, at: CGPoint(x: start.x + 4, y: start.y)),
                try press(.leftMouseUp, in: strip, at: CGPoint(x: start.x + 4, y: start.y)),
            ]
        ) { handed in
            if handed == 0 { selectedOnPress = window.strip.selected }
            #expect(!strip.isDragging)
        }
        #expect(selectedOnPress == tabs[2].id)
        #expect(moves().isEmpty)
        #expect(window.strip.tabs.map(\.id) == tabs.map(\.id))
        #expect(strip.item(for: tabs[2].id)?.frame == frame)

        // A drag that ends where it began is a drag, and commits nothing either.
        try drag(
            in: strip,
            from: start,
            then: [
                try press(.leftMouseDragged, in: strip, at: CGPoint(x: start.x - 30, y: start.y)),
                try press(.leftMouseDragged, in: strip, at: start),
                try press(.leftMouseUp, in: strip, at: start),
            ]
        )
        #expect(moves().isEmpty)
        #expect(window.strip.tabs.map(\.id) == tabs.map(\.id))
        #expect(strip.item(for: tabs[2].id)?.frame == frame)
    }

    @Test func escapeDuringADragPutsEveryTabBackAndTheReleaseDoesNothing() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowWithTabs(3, in: browser)
        let strip = window.tabStrip
        let moves = recordMoves(of: strip)
        let frames = try tabs.map { try #require(strip.frame(of: $0.id)) }
        let start = CGPoint(x: frames[2].midX, y: frames[2].midY)
        let far = CGPoint(x: frames[0].midX, y: start.y)
        var live: [Int: [CGFloat?]] = [:]
        var dragging: [Int: Bool] = [:]
        try drag(
            in: strip,
            from: start,
            then: [
                try press(.leftMouseDragged, in: strip, at: far),
                try escape(in: window.window),
                try press(.leftMouseDragged, in: strip, at: far),
                try press(.leftMouseUp, in: strip, at: far),
            ]
        ) { handed in
            live[handed] = tabs.map { strip.item(for: $0.id)?.frame.minX }
            dragging[handed] = strip.isDragging
        }
        #expect(dragging == [0: false, 1: true, 2: false, 3: false])
        // Mid-drag the last tab was held over the first place and the others had stepped aside.
        #expect(live[1] == [frames[1].minX, frames[2].minX, frames[0].minX])
        #expect(live[2] == frames.map(\.minX))
        #expect(live[3] == frames.map(\.minX))
        #expect(tabs.map { strip.item(for: $0.id)?.frame.minX } == frames.map(\.minX))
        #expect(moves().isEmpty)
        #expect(window.strip.tabs.map(\.id) == tabs.map(\.id))
        #expect(window.strip.selected == tabs[2].id)
    }

    @Test func aTabDraggedIntoAGroupJoinsItAndOneDraggedPastItsEdgeLeaves() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowWithTabs(3, in: browser)
        let ids = tabs.map(\.id)
        let reading = try #require(window.groupTabs([ids[0], ids[1]], name: "Reading", color: .blue))
        let strip = window.tabStrip
        let moves = recordMoves(of: strip)
        let frames = try tabs.map { try #require(strip.frame(of: $0.id)) }
        let line = try #require(strip.arrangement.groups.first?.line)
        #expect(line.maxX == frames[1].maxX)

        // The loose tab is dropped where the group's second tab is: between the two members.
        let start = CGPoint(x: frames[2].midX, y: frames[2].midY)
        var underlined: CGFloat?
        try drag(
            in: strip,
            from: start,
            then: [
                try press(.leftMouseDragged, in: strip, at: CGPoint(x: frames[1].midX, y: start.y)),
                try press(.leftMouseUp, in: strip, at: CGPoint(x: frames[1].midX, y: start.y)),
            ]
        ) { handed in
            // While it is held there the group's line already runs under three tabs.
            if handed == 1 { underlined = strip.line(for: reading)?.frame.width }
        }
        #expect(moves() == [.tab(ids[2], to: 1, joining: reading)])
        #expect(window.strip.tabs.map(\.id) == [ids[0], ids[2], ids[1]])
        #expect(window.strip.tabs.map(\.group) == [reading, reading, reading])
        let joined = try #require(strip.arrangement.groups.first?.line)
        #expect(underlined == joined.width && joined.width > line.width)

        // Dragged as far right as it goes, the last member ends just past the group, outside it.
        let last = try #require(strip.frame(of: ids[1]))
        let from = CGPoint(x: last.midX, y: last.midY)
        try drag(
            in: strip,
            from: from,
            then: [
                try press(.leftMouseDragged, in: strip, at: CGPoint(x: from.x + 2000, y: from.y)),
                try press(.leftMouseUp, in: strip, at: CGPoint(x: from.x + 2000, y: from.y)),
            ]
        )
        #expect(moves().last == .tab(ids[1], to: 2, joining: nil))
        #expect(moves().count == 2)
        #expect(window.strip.tabs.map(\.group) == [reading, reading, nil])
        #expect(window.strip.tabs.map(\.id) == [ids[0], ids[2], ids[1]])

        // Dragged to the very start, the first member leaves at the other edge, before the chip.
        let first = try #require(strip.frame(of: ids[0]))
        let lead = CGPoint(x: first.midX, y: first.midY)
        try drag(
            in: strip,
            from: lead,
            then: [
                try press(.leftMouseDragged, in: strip, at: CGPoint(x: -500, y: lead.y)),
                try press(.leftMouseUp, in: strip, at: CGPoint(x: -500, y: lead.y)),
            ]
        )
        #expect(moves().last == .tab(ids[0], to: 0, joining: nil))
        #expect(window.strip.tabs.map(\.group) == [nil, reading, nil])
        #expect(strip.frame(of: ids[0])?.minX == 0)
    }

    @Test func aDraggedChipMovesItsWholeGroupAndDoesNotCollapseIt() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowWithTabs(4, in: browser)
        let ids = tabs.map(\.id)
        let reading = try #require(window.groupTabs([ids[0], ids[1]], name: "Reading", color: .blue))
        let strip = window.tabStrip
        let moves = recordMoves(of: strip)
        let chip = try #require(strip.arrangement.groups.first?.chip)
        let span = try #require(strip.arrangement.groups.first?.line)
        let third = try #require(strip.frame(of: ids[2]))
        let start = CGPoint(x: chip.midX, y: chip.midY)
        // The group is held one loose tab further on: its place between the two loose tabs.
        let step = third.width + 2
        var held: [CGFloat?] = []
        var made: CGFloat?
        try drag(
            in: strip,
            from: start,
            then: [
                try press(.leftMouseDragged, in: strip, at: CGPoint(x: start.x + step, y: start.y)),
                try press(.leftMouseUp, in: strip, at: CGPoint(x: start.x + step, y: start.y)),
            ]
        ) { handed in
            guard handed == 1 else { return }
            held = [strip.chip(for: reading), strip.item(for: ids[0]), strip.item(for: ids[1])].map {
                $0?.frame.minX
            }
            made = strip.item(for: ids[2])?.frame.minX
        }
        // The chip and both tabs moved together, and the loose tab took the start of the strip.
        let first = try #require(tabs.first.flatMap { _ in span.minX })
        #expect(held == [first + step, first + step + chip.width + 4, first + 2 * step + chip.width + 4])
        #expect(made == 0)
        #expect(moves() == [.group(reading, before: ids[3])])
        #expect(window.strip.tabs.map(\.id) == [ids[2], ids[0], ids[1], ids[3]])
        #expect(window.strip.tabs.map(\.group) == [nil, reading, reading, nil])
        #expect(window.strip.groups.first?.isCollapsed == false)
        #expect(window.strip.selected == ids[0])

        // Past the last tab it goes to the end.
        let again = try #require(strip.arrangement.groups.first?.chip)
        let from = CGPoint(x: again.midX, y: again.midY)
        try drag(
            in: strip,
            from: from,
            then: [
                try press(.leftMouseDragged, in: strip, at: CGPoint(x: from.x + 3000, y: from.y)),
                try press(.leftMouseUp, in: strip, at: CGPoint(x: from.x + 3000, y: from.y)),
            ]
        )
        #expect(moves().last == .group(reading, before: nil))
        #expect(window.strip.tabs.map(\.id) == [ids[2], ids[3], ids[0], ids[1]])
        #expect(window.strip.groups.first?.isCollapsed == false)
    }

    @Test func aStripThatChangesUnderADragEndsItAndALaterDropIsWorkedOutAfresh() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowWithTabs(4, in: browser)
        let strip = window.tabStrip
        let moves = recordMoves(of: strip)
        let frames = try tabs.map { try #require(strip.frame(of: $0.id)) }
        let start = CGPoint(x: frames[0].midX, y: frames[0].midY)
        let far = CGPoint(x: frames[2].midX, y: start.y)
        // Another tab closes while the first is held over the third place. Released there without
        // moving again, nothing is dropped: the places it was dragged among are gone.
        var dragging: [Int: Bool] = [:]
        try drag(
            in: strip,
            from: start,
            then: [
                try press(.leftMouseDragged, in: strip, at: far),
                try press(.leftMouseUp, in: strip, at: far),
            ]
        ) { handed in
            if handed == 1 {
                dragging[0] = strip.isDragging
                window.close(tabs[1])
                dragging[1] = strip.isDragging
            }
        }
        #expect(dragging == [0: true, 1: false])
        #expect(moves().isEmpty)
        #expect(window.strip.tabs.map(\.id) == [tabs[0].id, tabs[2].id, tabs[3].id])
        #expect(strip.frame(of: tabs[2].id)?.minX == frames[1].minX)

        // When the pointer moves on after the change, the drag starts again among the tabs that
        // are left: over the old third place the tab is now past the middle of the last tab.
        try drag(
            in: strip,
            from: start,
            then: [
                try press(.leftMouseDragged, in: strip, at: far),
                try press(.leftMouseDragged, in: strip, at: far),
                try press(.leftMouseUp, in: strip, at: far),
            ]
        ) { handed in
            if handed == 1 { window.close(tabs[2]) }
        }
        #expect(moves() == [.tab(tabs[0].id, to: 1, joining: nil)])
        #expect(window.strip.tabs.map(\.id) == [tabs[3].id, tabs[0].id])
    }

    /// A press or release of the middle button at a point of the strip. An event made from scratch
    /// has no button number, so the strip is told which button these events are for.
    private func middle(_ type: NSEvent.EventType, in strip: TabStripView, at point: CGPoint) throws
        -> NSEvent
    {
        strip.buttonNumber = { $0.type == .otherMouseDown || $0.type == .otherMouseUp ? 2 : $0.buttonNumber }
        return try press(type, in: strip, at: point)
    }

    @Test func aMiddleClickClosesTheTabUnderThePointerAndNothingElse() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowWithTabs(4, in: browser)
        let ids = tabs.map(\.id)
        let reading = try #require(window.groupTabs([ids[2], ids[3]], name: "Reading", color: .blue))
        let strip = window.tabStrip
        let host = try #require(window.window as? ChromeWindow)
        var pending: [NSEvent] = []
        strip.nextPointerEvent = { pending.isEmpty ? nil : pending.removeFirst() }
        func center(_ id: TabID) throws -> CGPoint {
            let frame = try #require(strip.frame(of: id))
            return CGPoint(x: frame.midX, y: frame.midY)
        }

        // The window hands the press to the strip, whatever view the title bar would give it to.
        // The second tab closes; the selected first tab stays selected.
        let second = try center(ids[1])
        pending = [try middle(.otherMouseUp, in: strip, at: second)]
        host.sendEvent(try middle(.otherMouseDown, in: strip, at: second))
        #expect(pending.isEmpty)
        #expect(window.strip.tabs.map(\.id) == [ids[0], ids[2], ids[3]])
        #expect(window.strip.selected == ids[0])
        #expect(tabs[1].host == nil)

        // Released over another tab, or outside the strip, it closes nothing.
        let third = try center(ids[2])
        pending = [try middle(.otherMouseUp, in: strip, at: try center(ids[3]))]
        strip.otherMouseDown(with: try middle(.otherMouseDown, in: strip, at: third))
        pending = [try middle(.otherMouseUp, in: strip, at: CGPoint(x: third.x, y: third.y + 80))]
        strip.otherMouseDown(with: try middle(.otherMouseDown, in: strip, at: third))
        #expect(window.strip.tabs.count == 3)

        // On a chip and on empty strip it does nothing, and waits for nothing.
        let chip = try #require(strip.arrangement.groups.first?.chip)
        let empty = CGPoint(x: strip.arrangement.tabArea.maxX + 60, y: chip.midY)
        for point in [CGPoint(x: chip.midX, y: chip.midY), empty] {
            pending = [try middle(.otherMouseUp, in: strip, at: point)]
            host.sendEvent(try middle(.otherMouseDown, in: strip, at: point))
            #expect(pending.count == 1)
        }
        #expect(window.strip.tabs.map(\.id) == [ids[0], ids[2], ids[3]])
        #expect(window.strip.groups.map(\.id) == [reading])
        #expect(window.strip.groups.first?.isCollapsed == false)

        // Below the strip the window leaves the press to the view it belongs to.
        pending = [try middle(.otherMouseUp, in: strip, at: second)]
        let below = CGPoint(x: second.x, y: strip.bounds.maxY + 200)
        host.sendEvent(try middle(.otherMouseDown, in: strip, at: below))
        #expect(pending.count == 1 && window.strip.tabs.count == 3)

        // A middle click on a tab of a group closes it like any other.
        pending = [try middle(.otherMouseUp, in: strip, at: third)]
        host.sendEvent(try middle(.otherMouseDown, in: strip, at: third))
        #expect(window.strip.tabs.map(\.id) == [ids[0], ids[3]])

        // A pinned tab has no close mark, but a middle click closes it all the same.
        #expect(window.run(.pin, on: tabs[3]))
        let pinned = try center(ids[3])
        pending = [try middle(.otherMouseUp, in: strip, at: pinned)]
        host.sendEvent(try middle(.otherMouseDown, in: strip, at: pinned))
        #expect(window.strip.tabs.map(\.id) == [ids[0]])
    }

    @Test func dragsAndStepsKeepEveryTabOnItsOwnSideOfTheEndOfThePinnedTabs() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowWithTabs(4, in: browser)
        let ids = tabs.map(\.id)
        for tab in tabs.prefix(2) { #expect(window.run(.pin, on: tab)) }
        let strip = window.tabStrip
        let moves = recordMoves(of: strip)
        func center(_ id: TabID) throws -> CGPoint {
            let frame = try #require(strip.frame(of: id))
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        func drag(_ id: TabID, by distance: CGFloat) throws {
            let start = try center(id)
            let end = CGPoint(x: start.x + distance, y: start.y)
            try self.drag(
                in: strip,
                from: start,
                then: [
                    try press(.leftMouseDragged, in: strip, at: end),
                    try press(.leftMouseUp, in: strip, at: end),
                ]
            )
        }

        // The last tab dragged far towards the start stops right after the pinned tabs.
        try drag(ids[3], by: -4000)
        #expect(moves() == [.tab(ids[3], to: 2, joining: nil)])
        #expect(window.strip.tabs.map(\.id) == [ids[0], ids[1], ids[3], ids[2]])
        // A pinned tab dragged far towards the end stops at the end of the pinned tabs.
        try drag(ids[0], by: 4000)
        #expect(moves().last == .tab(ids[0], to: 1, joining: nil))
        #expect(window.strip.tabs.map(\.id) == [ids[1], ids[0], ids[3], ids[2]])
        #expect(window.strip.runs.first == .pinned([ids[1], ids[0]]))

        // A step stops at the same place from either side, and still moves within a side.
        #expect(!window.canMoveTab(ids[0], by: 1))
        #expect(!window.moveTab(ids[3], by: -1))
        #expect(window.moveTab(ids[0], by: -1))
        #expect(window.strip.tabs.map(\.id) == [ids[0], ids[1], ids[3], ids[2]])
    }

    @Test func fortyTabsStayReachableByScrollingSelectingAndTheAccessibilityTree() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowWithTabs(40, in: browser)
        let strip = window.tabStrip
        let room = strip.arrangement.room
        #expect(strip.arrangement.tabWidth == 72 && !strip.arrangement.isCompact)
        #expect(strip.arrangement.maximumScroll == 40 * 74 - 2 - room)
        #expect(strip.arrangement.scroll == 0)
        #expect(strip.arrangement.tabArea.width == room)
        func frame(_ index: Int) throws -> CGRect { try #require(strip.frame(of: tabs[index].id)) }
        #expect(try frame(39).minX > room)

        // Every tab is an element in strip order, whether or not it can be seen.
        let elements = children(of: strip)
        #expect(elements.count == 42)
        #expect(elements.prefix(40).map { seen($0).identifier } == (1...40).map { "tab-\($0)" })
        #expect(elements.prefix(40).enumerated().allSatisfy { $1 === strip.item(for: tabs[$0].id) })
        #expect(strip.item(for: tabs[39].id)?.isHidden == false)

        // Scrolling slides the row and leaves the selection alone.
        strip.slide(by: 500)
        #expect(strip.arrangement.scroll == 500)
        #expect(try frame(0).minX == -500)
        #expect(strip.item(for: tabs[0].id)?.frame.minX == -500)
        #expect(window.strip.selected == tabs[0].id)
        strip.slide(by: 100_000)
        #expect(strip.arrangement.scroll == strip.arrangement.maximumScroll)
        #expect(try frame(39).maxX == room)
        strip.slide(by: -100_000)
        #expect(strip.arrangement.scroll == 0)

        // A wheel turned either way does the same, through the window.
        let wheel = try #require(
            CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 2,
                wheel1: -120,
                wheel2: 0,
                wheel3: 0
            )
        )
        strip.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))
        #expect(strip.arrangement.scroll == 120)
        let sideways = try #require(
            CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 2,
                wheel1: 0,
                wheel2: 60,
                wheel3: 0
            )
        )
        strip.scrollWheel(with: try #require(NSEvent(cgEvent: sideways)))
        #expect(strip.arrangement.scroll == 60)

        // A press on a tab that is cut off at the end selects it and brings it in whole.
        strip.slide(by: -100_000)
        let cut = try #require((0..<40).first { (try? frame($0).maxX) ?? 0 > room })
        #expect(try frame(cut).minX < room)
        var pending: [NSEvent] = []
        strip.nextPointerEvent = { pending.isEmpty ? nil : pending.removeFirst() }
        strip.mouseDown(
            with: try press(.leftMouseDown, in: strip, at: CGPoint(x: room - 2, y: try frame(cut).midY))
        )
        #expect(window.strip.selected == tabs[cut].id)
        #expect(try frame(cut).maxX == room)

        // Selecting a tab far out of sight, as its element's press does, brings it in too, and
        // the row then follows the selection again.
        let last = try #require(elements[39] as? NSAccessibilityProtocol)
        #expect(last.accessibilityPerformPress())
        #expect(window.strip.selected == tabs[39].id)
        #expect(try frame(39).maxX == room && frame(39).minX >= 0)
        window.select(tabs[0])
        #expect(try frame(0).minX == 0)

        // A tab dragged along the visible part still drops where it is held.
        let moves = recordMoves(of: strip)
        let from = CGPoint(x: try frame(0).midX, y: try frame(0).midY)
        try drag(
            in: strip,
            from: from,
            then: [
                try press(.leftMouseDragged, in: strip, at: CGPoint(x: from.x + 2 * 74, y: from.y)),
                try press(.leftMouseUp, in: strip, at: CGPoint(x: from.x + 2 * 74, y: from.y)),
            ]
        )
        #expect(moves() == [.tab(tabs[0].id, to: 2, joining: nil)])
        #expect(window.strip.tabs.prefix(3).map(\.id) == [tabs[1].id, tabs[2].id, tabs[0].id])
    }

    @Test func compactTabsFollowTheProfileAndShowOnlyTheirMarksButForTheSelectedOne() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowWithTabs(40, in: browser)
        let strip = window.tabStrip
        #expect(!window.tabStripPreferences.compactTabs && !strip.compactTabs)
        #expect(tabs.allSatisfy { strip.item(for: $0.id)?.isPinned == false })

        browser.profile.settings.update { $0.compactTabs = true }
        #expect(window.tabStripPreferences.compactTabs && strip.compactTabs)
        #expect(strip.arrangement.isCompact)
        let widths = try tabs.map { try #require(strip.item(for: $0.id)).frame.width }
        #expect(widths == [72] + [CGFloat](repeating: 34, count: 39))
        #expect(tabs.map { strip.item(for: $0.id)?.isPinned } == [false] + [Bool](repeating: true, count: 39))
        // 39 marks, one full tab and 39 gaps make 1476, more than any strip this window has room for.
        #expect(strip.arrangement.maximumScroll == 1476 - strip.arrangement.room)

        // The full width goes with the selection.
        window.select(tabs[5])
        #expect(strip.item(for: tabs[0].id)?.isPinned == true)
        #expect(strip.item(for: tabs[5].id)?.isPinned == false)
        #expect(strip.frame(of: tabs[5].id)?.width == 72)

        // A tab that shows only its mark has no close mark to press: a press there selects.
        let mark = try #require(strip.frame(of: tabs[2].id))
        var pending: [NSEvent] = []
        strip.nextPointerEvent = { pending.isEmpty ? nil : pending.removeFirst() }
        pending = [try press(.leftMouseUp, in: strip, at: CGPoint(x: mark.maxX - 12, y: mark.midY))]
        strip.mouseDown(
            with: try press(.leftMouseDown, in: strip, at: CGPoint(x: mark.maxX - 12, y: mark.midY))
        )
        #expect(window.strip.tabs.count == 40 && window.strip.selected == tabs[2].id)
        // It still offers Close to assistive technology, once, like a full tab.
        for index in [2, 7] {
            let item = try #require(strip.item(for: tabs[index].id))
            #expect(
                item.accessibilityCustomActions()?.map(\.name) == [
                    "Close", "Move Left", "Move Right", "Reload", "Duplicate", "Pin", "Close Others",
                ]
            )
        }
        let close = try #require(
            strip.item(for: tabs[7].id)?.accessibilityCustomActions()?.first { $0.name == "Close" }
        )
        #expect(close.handler?() == true)
        #expect(window.strip.tabs.count == 39 && tabs[7].host == nil)

        // With room for full tabs the setting changes nothing.
        for tab in tabs.dropFirst(10) where tab.host != nil { window.close(tab) }
        #expect(!strip.arrangement.isCompact && strip.arrangement.tabWidth >= 72)
        #expect(window.strip.tabs.allSatisfy { strip.item(for: $0.id)?.isPinned == false })
        browser.profile.settings.update { $0.compactTabs = false }
        #expect(!strip.compactTabs)
    }

    @Test func aTabsMoveActionsReorderItWithoutAPointer() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowWithTabs(3, in: browser)
        let ids = tabs.map(\.id)
        let reading = try #require(window.groupTabs([ids[1]], name: "Reading", color: .blue))
        let strip = window.tabStrip
        func action(_ name: String, on id: TabID) throws -> NSAccessibilityCustomAction {
            let item = try #require(strip.item(for: id))
            #expect(
                item.accessibilityCustomActions()?.map(\.name) == [
                    "Close", "Move Left", "Move Right", "Reload", "Duplicate", "Pin", "Close Others",
                ]
            )
            return try #require(item.accessibilityCustomActions()?.first { $0.name == name })
        }

        // The third tab steps left into the group its neighbour is in. It need not be selected.
        #expect(try action("Move Left", on: ids[2]).handler?() == true)
        #expect(window.strip.tabs.map(\.id) == [ids[0], ids[2], ids[1]])
        #expect(window.strip.tabs.map(\.group) == [nil, reading, reading])
        #expect(window.strip.selected == ids[0])
        // The tree follows: the tab is now the group's first child and the second tab of the strip.
        let group = children(of: strip)[1]
        #expect(
            children(of: strip).map { seen($0).identifier } == [
                "tab-1", "tab-group-1", "new-tab", "tab-search",
            ]
        )
        #expect(children(of: group).map { seen($0).identifier } == ["tab-2", "tab-3"])
        #expect(children(of: group).first === strip.item(for: ids[2]))

        // It steps on, out of the group and before the first tab, and no further.
        #expect(try action("Move Left", on: ids[2]).handler?() == true)
        #expect(window.strip.tabs.map(\.id) == [ids[2], ids[0], ids[1]])
        #expect(window.strip.tabs.map(\.group) == [nil, nil, reading])
        #expect(try action("Move Left", on: ids[2]).handler?() == false)
        #expect(window.strip.tabs.map(\.id) == [ids[2], ids[0], ids[1]])
        #expect(seen(try #require(strip.item(for: ids[2]))).identifier == "tab-1")

        // Moving right is the same step the other way.
        #expect(try action("Move Right", on: ids[2]).handler?() == true)
        #expect(window.strip.tabs.map(\.id) == [ids[0], ids[2], ids[1]])
        #expect(try action("Move Right", on: ids[1]).handler?() == false)
        // The menu commands still move the selected tab.
        window.moveTabRight(nil)
        #expect(window.strip.tabs.map(\.id) == [ids[2], ids[0], ids[1]])
        #expect(window.canMoveSelectedTab(by: 1) && window.canMoveSelectedTab(by: -1))
    }
}
