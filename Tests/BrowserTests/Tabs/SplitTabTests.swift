import AppKit
import Profile
import Testing
import Workspace

@testable import Browser

/// Two tabs in one split: what the window shows, which page the window's controls belong to, and
/// how a split is made, changed, dropped on and restored.
extension ViewportTests {
    /// A window with `count` tabs on the start page, the first selected.
    private func windowForSplits(
        withTabs count: Int,
        in browser: Browser
    ) throws -> (BrowserWindow, [BrowserTab]) {
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        var tabs = [first]
        for _ in 1..<count { tabs.append(window.openTab(beside: tabs.last, selected: false)) }
        try #require(window.window?.contentView).layoutSubtreeIfNeeded()
        return (window, tabs)
    }

    /// Chooses an item as AppKit does: only an enabled item sends its action.
    @discardableResult
    private func chooseSplitItem(_ item: NSMenuItem, in window: BrowserWindow) -> Bool {
        guard window.validateMenuItem(item), let action = item.action else { return false }
        return NSApplication.shared.sendAction(action, to: item.target ?? window, from: item)
    }

    private func isOnScreen(_ tab: BrowserTab, in window: BrowserWindow) -> Bool {
        !window.content(of: tab).isHidden
    }

    @Test func splitRightKeepsThePageAndOpensAStartPageBesideItWithTheAddressFieldReady() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowForSplits(withTabs: 2, in: browser)
        await load("/next", in: tabs[0])
        let item = try #require(window.tabMenu(for: tabs[0].id).item(withTitle: "Split Right"))
        #expect(chooseSplitItem(item, in: window))

        let split = try #require(window.strip.splits.first)
        let opened = try #require(window.tabs[split.second])
        #expect(split.first == tabs[0].id && split.axis == .sideBySide && split.fraction == 0.5)
        #expect(window.strip.tabs.map(\.id) == [tabs[0].id, opened.id, tabs[1].id])
        // The new page has the window's controls; the page that was there stays on screen.
        #expect(window.shown === opened && window.companion === tabs[0])
        #expect(opened.page == .start)
        #expect(isOnScreen(tabs[0], in: window) && isOnScreen(opened, in: window))
        #expect(!isOnScreen(tabs[1], in: window))
        #expect(window.address.isEditing)
        #expect(window.address.text == opened.addressText)
        // Each page has its pane below the caption, and the two do not overlap.
        let area = window.pages.bounds
        let left = window.content(of: tabs[0]).frame
        let right = window.content(of: opened).frame
        #expect(left.width + 1 + right.width == area.width)
        #expect(left.height == area.height - 22 && right.height == area.height - 22)
        #expect(left.maxX < right.minX)
        #expect(tabs[0].viewport.frame.size == left.size)
        // A tab that is in a split offers no second one, and a pinned tab offers none.
        #expect(window.tabMenu(for: tabs[0].id).item(withTitle: "Split Right") == nil)
        window.update { $0.pin(tabs[1].id) }
        #expect(window.tabMenu(for: tabs[1].id).item(withTitle: "Split Below") == nil)
    }

    @Test func splitWithCurrentTabRequiresTheSameTwoEligibleTabsWhenChosen() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowForSplits(withTabs: 3, in: browser)
        let title = "Split with Current Tab"
        #expect(window.tabMenu(for: tabs[0].id).item(withTitle: title) == nil)
        let menu = window.tabMenu(for: tabs[2].id)
        let item = try #require(menu.item(withTitle: title))
        #expect(window.validateMenuItem(item))

        // An open menu must not pair the clicked tab with a newly selected page.
        window.select(tabs[1])
        #expect(!window.validateMenuItem(item))
        menu.performActionForItem(at: menu.index(of: item))
        #expect(window.strip.splits.isEmpty)

        window.select(tabs[0])
        window.update { $0.pin(tabs[2].id) }
        #expect(!window.validateMenuItem(item))
        #expect(window.tabMenu(for: tabs[2].id).item(withTitle: title) == nil)
        window.select(tabs[2])
        #expect(window.tabMenu(for: tabs[0].id).item(withTitle: title) == nil)
    }

    @Test func focusMovesBetweenThePagesOfASplitWithoutHidingEitherOrMixingTheirAddresses() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowForSplits(withTabs: 3, in: browser)
        await load("/next", in: tabs[0])
        await load("/start", in: tabs[1])
        window.update { $0.split(tabs[0].id, with: tabs[1].id, axis: .stacked) }
        #expect(window.shown === tabs[0] && window.companion === tabs[1])

        // A draft typed for one page stays with it.
        window.address.text = "draft for the first"
        window.address.onChange("draft for the first")
        #expect(window.run(.focusOther, on: tabs[0]))
        #expect(window.shown === tabs[1] && window.companion === tabs[0])
        #expect(isOnScreen(tabs[0], in: window) && isOnScreen(tabs[1], in: window))
        #expect(!tabs[0].viewport.isHidden && !tabs[1].viewport.isHidden)
        #expect(window.address.text == "https://example.test/start")
        #expect(window.window?.title == tabs[1].title)

        // Only the focused page navigates, and a change in the other never reaches the address.
        await load("/two", in: tabs[1])
        #expect(tabs[0].addressText == "draft for the first")
        tabs[0].viewport.setDocumentHidden(false)
        await load("/next", in: tabs[0])
        #expect(window.address.text == tabs[1].addressText)
        #expect(window.window?.title == tabs[1].title)

        // A press in the other pane makes it the focused one.
        let pane = window.content(of: tabs[0]).frame
        window.pages.activatePane(at: CGPoint(x: pane.midX, y: pane.midY))
        #expect(window.shown === tabs[0])
        #expect(window.address.text == tabs[0].addressText)
        // Leaving the split hides both pages, and coming back shows both, the last focused one first.
        window.select(tabs[2])
        #expect(!isOnScreen(tabs[0], in: window) && !isOnScreen(tabs[1], in: window))
        #expect(window.pages.panes == nil)
        window.update { $0.selectAdjacent(-1) }
        #expect(window.shown === tabs[0] && window.companion === tabs[1])
        #expect(isOnScreen(tabs[0], in: window) && isOnScreen(tabs[1], in: window))
    }

    @Test func swappingStackingResizingAndSeparatingKeepBothPagesAsTheyAre() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowForSplits(withTabs: 2, in: browser)
        await load("/next", in: tabs[0])
        await load("/start", in: tabs[1])
        window.update { $0.split(tabs[0].id, with: tabs[1].id, axis: .sideBySide) }
        let viewports = tabs.map { ObjectIdentifier($0.viewport) }
        let titles = tabs.map(\.title)
        let area = window.pages.bounds

        #expect(window.run(.swap, on: tabs[0]))
        #expect(window.strip.tabs.map(\.id) == [tabs[1].id, tabs[0].id])
        #expect(window.shown === tabs[0])
        #expect(window.content(of: tabs[1]).frame.minX < window.content(of: tabs[0]).frame.minX)

        #expect(window.run(.toggleAxis, on: tabs[0]))
        #expect(window.strip.splits.first?.axis == .stacked)
        #expect(window.content(of: tabs[0]).frame.width == area.width)
        // The bottom page of the container, whose y axis points up, starts at its lower edge.
        #expect(window.content(of: tabs[0]).frame.minY == 0)

        // The divider dropped at a third of the way, then stepped and set back to the middle.
        window.pages.onFraction(1.0 / 3)
        #expect(window.strip.splits.first?.fraction == 1.0 / 3)
        let top = window.content(of: tabs[1]).frame
        #expect(abs(top.height + 22 - (area.height - 1) / 3) <= 1)
        #expect(tabs[1].viewport.frame.size == top.size)
        #expect(window.run(.dividerForward, on: tabs[0]))
        #expect(abs((window.strip.splits.first?.fraction ?? 0) - (1.0 / 3 + 0.05)) < 0.01)
        #expect(window.run(.equalize, on: tabs[1]))
        #expect(window.strip.splits.first?.fraction == 0.5)

        #expect(window.run(.separate, on: tabs[1]))
        #expect(window.strip.splits.isEmpty)
        #expect(window.strip.tabs.map(\.id) == [tabs[1].id, tabs[0].id])
        #expect(window.shown === tabs[0] && window.companion == nil)
        #expect(isOnScreen(tabs[0], in: window) && !isOnScreen(tabs[1], in: window))
        #expect(window.content(of: tabs[0]).frame == area)
        // Neither page was replaced or loaded again on the way.
        #expect(tabs.map { ObjectIdentifier($0.viewport) } == viewports)
        #expect(tabs.map(\.title) == titles)
        #expect(tabs.allSatisfy { $0.load != .loading })
    }

    @Test func closingOnePaneLeavesTheOtherAtFullSizeAndCloseBothClosesThePair() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowForSplits(withTabs: 4, in: browser)
        window.update { $0.split(tabs[0].id, with: tabs[1].id, axis: .sideBySide) }
        window.update { $0.split(tabs[2].id, with: tabs[3].id, axis: .sideBySide) }
        #expect(window.shown === tabs[0])
        // Close Tab closes the focused page; its sibling takes the place and the page area.
        window.closeTab(nil)
        #expect(window.strip.tabs.map(\.id) == [tabs[1].id, tabs[2].id, tabs[3].id])
        #expect(window.shown === tabs[1] && window.companion == nil)
        #expect(window.content(of: tabs[1]).frame == window.pages.bounds)
        #expect(window.pages.captions.allSatisfy(\.isHidden) && window.pages.divider.isHidden)
        // The other split is untouched, and its menu closes both of its pages.
        #expect(window.strip.splits.count == 1)
        let item = try #require(window.paneMenu(for: tabs[2].id).item(withTitle: "Close Both"))
        #expect(chooseSplitItem(item, in: window))
        #expect(window.strip.tabs.map(\.id) == [tabs[1].id])
        #expect(window.strip.splits.isEmpty)
    }

    @Test func aSplitTooNarrowForTwoPanesShowsTheFocusedOneAndOffersTheOther() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowForSplits(withTabs: 2, in: browser)
        window.update { $0.split(tabs[0].id, with: tabs[1].id, axis: .sideBySide) }
        let area = window.pages.frame
        window.pages.setFrameSize(NSSize(width: 600, height: area.height))
        #expect(window.pages.arrangement?.isCollapsed == true)
        #expect(window.content(of: tabs[0]).frame.width == 600)
        // The other page stays live at the same size just outside the area, which clips it.
        #expect(window.content(of: tabs[1]).frame.size == window.content(of: tabs[0]).frame.size)
        #expect(window.content(of: tabs[1]).frame.minX >= 600 && !window.content(of: tabs[1]).isHidden)
        #expect(!window.pages.captions[0].isHidden && window.pages.captions[1].isHidden)
        #expect(window.pages.captions[0].hiddenOrigin != nil)
        #expect(window.pages.divider.isHidden)
        // The caption's button brings the other page forward in the same room.
        window.pages.captions[0].onShowOther()
        #expect(window.shown === tabs[1])
        #expect(window.pages.captions[0].isHidden && !window.pages.captions[1].isHidden)
        // Both come back with the room, at the share the split had.
        window.pages.setFrameSize(area.size)
        #expect(window.pages.arrangement?.isCollapsed == false)
        #expect(window.strip.splits.first?.fraction == 0.5)
        #expect(abs(window.content(of: tabs[0]).frame.width - window.content(of: tabs[1]).frame.width) <= 1)
    }

    @Test func aTabHeldOverThePageAreaShowsItsTargetAndADropSplitsOrReplaces() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowForSplits(withTabs: 4, in: browser)
        // The press that starts a drag selects the pressed tab; the page area then shows the tab
        // that was selected before, so the held tab never covers its own target.
        window.select(tabs[2])
        #expect(
            TabTransfer.target(in: window, holding: tabs[2].id, from: window, origin: tabs[0].id)
                == tabs[0].id
        )
        // A tab that was already selected is held over the tab closing it would select.
        #expect(
            TabTransfer.target(in: window, holding: tabs[2].id, from: window, origin: tabs[2].id)
                == tabs[3].id
        )
        let before = window.strip
        window.paneDropTarget = tabs[0].id
        #expect(window.shown === tabs[0])
        #expect(window.strip == before)
        window.paneDropTarget = nil
        #expect(window.shown === tabs[2])

        #expect(
            TabTransfer.drop(
                tabs[2],
                from: window,
                as: .split(with: tabs[0].id, axis: .sideBySide, leading: false),
                in: window
            )
        )
        #expect(window.strip.tabs.map(\.id) == [tabs[0].id, tabs[2].id, tabs[1].id, tabs[3].id])
        #expect(window.strip.splits.first?.members == [tabs[0].id, tabs[2].id])
        #expect(window.shown === tabs[2] && window.companion === tabs[0])

        // A third tab replaces a pane, and the displaced page stays open where the tab was.
        #expect(TabTransfer.drop(tabs[3], from: window, as: .replace(tabs[0].id), in: window))
        #expect(window.strip.tabs.map(\.id) == [tabs[3].id, tabs[2].id, tabs[1].id, tabs[0].id])
        #expect(window.strip.splits.first?.members == [tabs[3].id, tabs[2].id])
        #expect(window.tabs[tabs[0].id] === tabs[0])
        #expect(window.shown === tabs[3])
        // A tab of a split and a pinned tab are declined, and nothing moves.
        let settled = window.strip
        #expect(
            !TabTransfer.drop(
                tabs[2],
                from: window,
                as: .split(with: tabs[1].id, axis: .stacked, leading: true),
                in: window
            )
        )
        window.update { $0.pin(tabs[0].id) }
        let pinned = window.strip
        #expect(!TabTransfer.drop(tabs[0], from: window, as: .replace(tabs[2].id), in: window))
        #expect(
            !TabTransfer.drop(
                tabs[1],
                from: window,
                as: .split(with: tabs[0].id, axis: .stacked, leading: true),
                in: window
            )
        )
        #expect(window.strip == pinned && settled.splits == pinned.splits)
    }

    /// Presses a tab, drags it to the right edge of the page area and hands the strip what `later`
    /// makes of that point, which is in the strip's coordinates. `observe` is called before each
    /// event with the number handed so far: at 2 the tab is held over the edge.
    private func hold(
        _ tab: BrowserTab,
        overTheRightEdgeOf window: BrowserWindow,
        in browser: Browser,
        then later: (CGPoint) throws -> [NSEvent],
        observe: @escaping (Int) -> Void
    ) throws {
        let size = try #require(window.window).frame.size
        browser.tabTransfer.frame = { _ in CGRect(origin: CGPoint(x: 100, y: 100), size: size) }
        browser.tabTransfer.screens = { [CGRect(x: 0, y: 0, width: 2 * size.width, height: 2 * size.height)] }
        let strip = window.tabStrip
        let pages = window.pages
        let frame = try #require(strip.frame(of: tab.id))
        let start = CGPoint(x: frame.midX, y: frame.midY)
        let edge = strip.convert(
            pages.convert(CGPoint(x: pages.bounds.maxX - 10, y: pages.bounds.midY), to: nil),
            from: nil
        )
        strip.nextPointerEvent = handing(
            [
                try mouseEvent(.leftMouseDragged, in: strip, at: CGPoint(x: start.x + 8, y: start.y)),
                try mouseEvent(.leftMouseDragged, in: strip, at: edge),
            ] + (try later(edge)),
            observe: observe
        )
        strip.mouseDown(with: try mouseEvent(.leftMouseDown, in: strip, at: start))
        #expect(!strip.isDragging)
    }

    @Test func escapeWhileATabIsHeldOverAPageEdgeClearsThePreviewAndNothingMoves() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowForSplits(withTabs: 3, in: browser)
        let strip = window.tabStrip
        var previews: [Int: String] = [:]
        var targets: [Int: TabID?] = [:]
        try hold(
            tabs[2],
            overTheRightEdgeOf: window,
            in: browser,
            then: { edge in
                [
                    try escapeKeyDown(in: window.window),
                    try mouseEvent(.leftMouseDragged, in: strip, at: edge),
                    try mouseEvent(.leftMouseUp, in: strip, at: edge),
                ]
            }
        ) { handed in
            previews[handed] = window.pages.dropPreview?.title ?? ""
            targets[handed] = window.paneDropTarget
        }
        // Held over the edge, the page that was selected before the press shows where the tab
        // would go. Escape ends that, and neither the rest of the drag nor the release brings it back.
        #expect(previews == [0: "", 1: "", 2: "Split Right", 3: "", 4: ""])
        #expect(targets == [0: nil, 1: nil, 2: tabs[0].id, 3: nil, 4: nil])
        #expect(window.pages.dropPreview == nil && window.paneDropTarget == nil)
        #expect(window.strip.tabs.map(\.id) == tabs.map(\.id))
        #expect(window.strip.splits.isEmpty)
        // The press selected the tab, as any press on a tab does.
        #expect(window.shown === tabs[2] && window.companion == nil)
    }

    @Test func aTabThatClosesWhileHeldOverAPageEdgeTakesItsPreviewWithItAndTheRestStay() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowForSplits(withTabs: 3, in: browser)
        let strip = window.tabStrip
        var previews: [Int: String] = [:]
        try hold(
            tabs[2],
            overTheRightEdgeOf: window,
            in: browser,
            then: { edge in
                [
                    try mouseEvent(.leftMouseDragged, in: strip, at: edge),
                    try mouseEvent(.leftMouseUp, in: strip, at: edge),
                ]
            }
        ) { handed in
            previews[handed] = window.pages.dropPreview?.title ?? ""
            if handed == 2 {
                window.close(tabs[2])
                previews[-1] = window.pages.dropPreview?.title ?? ""
            }
        }
        // The preview goes at once, not at the next move of the pointer.
        #expect(previews == [0: "", 1: "", 2: "Split Right", -1: "", 3: ""])
        #expect(window.pages.dropPreview == nil && window.paneDropTarget == nil)
        #expect(window.strip.tabs.map(\.id) == [tabs[0].id, tabs[1].id])
        #expect(window.strip.splits.isEmpty)
        #expect(window.tabs[tabs[2].id] == nil)
        #expect(window.shown != nil && window.companion == nil)
    }

    @Test func aPaneDraggedByItsGripLandsWhereItIsReleasedInTheStripAndEscapeGivesTheDragUp() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowForSplits(withTabs: 4, in: browser)
        let ids = tabs.map(\.id)
        window.update { $0.split(ids[0], with: ids[1], axis: .sideBySide) }
        try #require(window.window?.contentView).layoutSubtreeIfNeeded()
        let strip = window.tabStrip
        let pages = window.pages
        let caption = pages.captions[1]
        let before = window.strip
        let press = try mouseEvent(.leftMouseDown, in: caption, at: CGPoint(x: 10, y: 10))
        let otherPane = window.content(of: tabs[0]).frame
        let overOther = try mouseEvent(
            .leftMouseDragged,
            in: pages,
            at: CGPoint(x: otherPane.midX, y: otherPane.midY)
        )
        // A point at the end of the strip is past the middle of every slot but the last.
        let end = CGPoint(x: strip.bounds.maxX - 1, y: strip.bounds.midY)
        let start = CGPoint(x: strip.bounds.minX + 1, y: strip.bounds.midY)

        // Escape over the other pane: the offer to swap goes and the pages stay on their sides.
        caption.mouseDown(with: press)
        caption.mouseDragged(with: overOther)
        #expect(pages.dropPreview?.title == "Swap Panes")
        caption.giveUpDrag()
        #expect(pages.dropPreview == nil)
        caption.mouseUp(with: try mouseEvent(.leftMouseUp, in: pages, at: CGPoint(x: otherPane.midX, y: 40)))
        #expect(window.strip == before)

        // Held over the strip, the tabs make room where the pane would land. Escape puts them back
        // and the release does nothing.
        caption.mouseDown(with: press)
        caption.mouseDragged(with: try mouseEvent(.leftMouseDragged, in: strip, at: end))
        #expect(strip.guest?.tabs.map(\.id) == [ids[0], ids[2], ids[3], ids[1]])
        #expect(strip.guest?.splits.isEmpty == true)
        #expect(window.strip == before)
        caption.giveUpDrag()
        #expect(strip.guest == nil)
        caption.mouseDragged(with: try mouseEvent(.leftMouseDragged, in: strip, at: end))
        caption.mouseUp(with: try mouseEvent(.leftMouseUp, in: strip, at: end))
        #expect(strip.guest == nil && window.strip == before)

        // Released there, the pane is a tab of its own in that place and has the window.
        caption.mouseDown(with: press)
        caption.mouseDragged(with: try mouseEvent(.leftMouseDragged, in: strip, at: end))
        caption.mouseUp(with: try mouseEvent(.leftMouseUp, in: strip, at: end))
        #expect(window.strip.tabs.map(\.id) == [ids[0], ids[2], ids[3], ids[1]])
        #expect(window.strip.splits.isEmpty && strip.guest == nil)
        #expect(window.shown === tabs[1] && window.companion == nil)

        // The first place of the strip takes a pane as well, from the other side of a split.
        window.update { $0.split(ids[2], with: ids[3], axis: .stacked) }
        try #require(window.window?.contentView).layoutSubtreeIfNeeded()
        window.select(tabs[2])
        pages.captions[0].mouseDown(
            with: try mouseEvent(.leftMouseDown, in: pages.captions[0], at: CGPoint(x: 10, y: 10))
        )
        pages.captions[0].mouseDragged(with: try mouseEvent(.leftMouseDragged, in: strip, at: start))
        pages.captions[0].mouseUp(with: try mouseEvent(.leftMouseUp, in: strip, at: start))
        #expect(window.strip.tabs.map(\.id) == [ids[2], ids[0], ids[3], ids[1]])
        #expect(window.strip.splits.isEmpty)
        #expect(window.shown === tabs[2])
    }

    @Test func aTabFromAnotherWindowJoinsASplitAndAReplacedPageGoesBackInItsPlace() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (source, tabs) = try windowForSplits(withTabs: 2, in: browser)
        let target = browser.openWindow()
        let first = try #require(target.selectedTab)
        let second = target.openTab(beside: first, selected: false)

        #expect(
            TabTransfer.drop(
                tabs[1],
                from: source,
                as: .split(with: first.id, axis: .stacked, leading: true),
                in: target
            )
        )
        #expect(source.strip.tabs.map(\.id) == [tabs[0].id])
        #expect(target.strip.tabs.map(\.id) == [tabs[1].id, first.id, second.id])
        #expect(target.strip.splits.first?.members == [tabs[1].id, first.id])
        #expect(target.shown === tabs[1] && target.companion === first)
        #expect(tabs[1].host === target)

        // The only tab of the other window replaces a pane: the displaced page takes its place,
        // so that window stays open with one tab.
        target.update { $0.setSplitFraction(0.3, containing: first.id) }
        #expect(TabTransfer.drop(tabs[0], from: source, as: .replace(first.id), in: target))
        #expect(source.strip.tabs.map(\.id) == [first.id])
        #expect(first.host === source && tabs[0].host === target)
        let split = try #require(target.strip.splits.first)
        #expect(split.members == [tabs[1].id, tabs[0].id])
        #expect(split.axis == .stacked && split.fraction == 0.3)
        #expect(target.shown === tabs[0] && target.companion === tabs[1])
        #expect(browser.windows.count == 2)
    }

    @Test func aPageNeverMovesToAWindowOnAnotherProfile() throws {
        let browser = makeBrowser()
        let other = makeBrowser()
        defer { for tab in browser.tabs.union(other.tabs) { tab.close() } }
        let (source, tabs) = try windowForSplits(withTabs: 2, in: browser)
        let (target, others) = try windowForSplits(withTabs: 2, in: other)
        #expect(TabTransfer.target(in: target, holding: tabs[1].id, from: source, origin: nil) == nil)
        #expect(
            !TabTransfer.drop(
                tabs[1],
                from: source,
                as: .split(with: others[0].id, axis: .sideBySide, leading: false),
                in: target
            )
        )
        #expect(source.strip.tabs.count == 2 && target.strip.tabs.count == 2)
        #expect(target.strip.splits.isEmpty)
    }

    @Test func aSplitMovesAlongTheStripAsOnePlaceAndIsSteppedPastWhole() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowForSplits(withTabs: 4, in: browser)
        let ids = tabs.map(\.id)
        window.update { $0.split(ids[1], with: ids[2], axis: .sideBySide) }
        // Either half steps the pair, and a single tab steps past both halves.
        #expect(window.moveTab(ids[2], by: -1))
        #expect(window.strip.tabs.map(\.id) == [ids[1], ids[2], ids[0], ids[3]])
        #expect(!window.canMoveTab(ids[1], by: -1))
        #expect(window.moveTab(ids[3], by: -1))
        #expect(window.moveTab(ids[3], by: -1))
        #expect(window.strip.tabs.map(\.id) == [ids[3], ids[1], ids[2], ids[0]])
        #expect(window.moveTab(ids[3], by: 1))
        #expect(window.strip.tabs.map(\.id) == [ids[1], ids[2], ids[3], ids[0]])
        #expect(window.strip.splits.first?.members == [ids[1], ids[2]])
        // The strip draws the pair as one item with one close mark, which closes the focused page.
        window.select(tabs[2])
        let capsule = try #require(window.tabStrip.capsule(for: ids[1]))
        #expect(capsule.isSelected && capsule.close.label == "Close \(tabs[2].title)")
        #expect(window.tabStrip.item(for: ids[1])?.isSegment == true)
        #expect(window.tabStrip.item(for: ids[3])?.isSegment == false)
        capsule.close.onPress?()
        #expect(window.strip.tabs.map(\.id) == [ids[1], ids[3], ids[0]])
        #expect(window.tabStrip.capsule(for: ids[1]) == nil)
    }

    @Test func aSavedWindowComesBackWithItsSplitAndBothPagesOnScreen() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowForSplits(withTabs: 3, in: browser)
        await load("/next", in: tabs[0])
        await load("/start", in: tabs[1])
        await load("/two", in: tabs[2])
        window.update { strip in
            strip.split(tabs[0].id, with: tabs[1].id, axis: .stacked)
            strip.setSplitFraction(0.4, containing: tabs[0].id)
            strip.select(tabs[1].id)
        }
        let saved = window.snapshot(after: nil)
        let data = try JSONEncoder().encode(saved)
        let decoded = try JSONDecoder().decode(WindowSnapshot.self, from: data)
        #expect(decoded == saved)

        let fresh = BrowserWindow(browser: browser, session: window.session, profile: window.profile)
        defer { for tab in fresh.tabs.values { tab.close() } }
        fresh.restore(decoded)
        let split = try #require(fresh.strip.splits.first)
        #expect(split.members == [tabs[0].id, tabs[1].id])
        #expect(split.axis == .stacked && split.fraction == 0.4 && split.active == tabs[1].id)
        // Both pages of the selected split are on screen and load; the third tab stays lazy.
        let first = try #require(fresh.tabs[tabs[0].id])
        let second = try #require(fresh.tabs[tabs[1].id])
        let third = try #require(fresh.tabs[tabs[2].id])
        #expect(fresh.shown === second && fresh.companion === first)
        #expect(!fresh.content(of: first).isHidden && !fresh.content(of: second).isHidden)
        await settle(first)
        await settle(second)
        #expect(first.current?.path == "/next" && second.current?.path == "/start")
        #expect(!first.awaitsRestoredLoad && !second.awaitsRestoredLoad)
        #expect(third.awaitsRestoredLoad)
    }

    @Test func aSplitIsOneTabToAssistiveTechnologyWithAnActionForEachPage() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowForSplits(withTabs: 3, in: browser)
        await load("/next", in: tabs[1])
        await load("/start", in: tabs[2])
        window.update { $0.split(tabs[1].id, with: tabs[2].id, axis: .stacked) }
        window.select(tabs[2])
        let strip = window.tabStrip
        strip.layoutSubtreeIfNeeded()
        // The strip holds one element for the single tab and one for the pair, then its buttons.
        #expect(
            children(of: strip).map { seen($0).identifier } == ["tab-1", "tab-2", "new-tab", "tab-search"]
        )
        let pair = try #require(children(of: strip)[1] as? SplitCapsule)
        #expect(seen(pair) == Seen(identifier: "tab-2", role: .radioButton, label: "missing, First"))
        #expect(pair.accessibilitySubrole() == .tabButtonSubrole)
        #expect(pair.isAccessibilitySelected())
        #expect(
            pair.accessibilityHelp() == "Two pages stacked. First, the bottom one, has the focus."
        )
        #expect(strip.accessibilitySelectedChildren()?.first as? NSView === pair)
        // It holds a half for each page and the close mark, each with a name of its own.
        #expect(
            children(of: pair).map { seen($0) } == [
                Seen(identifier: "tab-2-first", role: .radioButton, label: "missing"),
                Seen(identifier: "tab-2-second", role: .radioButton, label: "First"),
                Seen(identifier: "tab-2-split-close", role: .button, label: "Close First"),
            ]
        )
        let actions = try #require(pair.accessibilityCustomActions())
        #expect(
            actions.map(\.name) == [
                "Focus missing", "Focus First", "Close missing", "Close First", "Move Left",
                "Move Right", "Swap Panes", "Place Side by Side", "Move Divider Up", "Move Divider Down",
                "Equalize Panes", "Separate into Tabs", "Close Both",
            ]
        )
        func run(_ name: String) throws -> Bool {
            let capsule = try #require(window.tabStrip.capsule(for: tabs[1].id))
            let action = try #require(capsule.accessibilityCustomActions()?.first { $0.name == name })
            return action.handler?() ?? false
        }
        // Each page is reached by its title, and the pair moves as one place.
        #expect(try run("Focus missing"))
        #expect(window.shown === tabs[1] && window.companion === tabs[2])
        #expect(try run("Move Left"))
        #expect(window.strip.tabs.map(\.id) == [tabs[1].id, tabs[2].id, tabs[0].id])
        #expect(seen(try #require(window.tabStrip.capsule(for: tabs[1].id))).identifier == "tab-1")
        #expect(window.tabStrip.capsule(for: tabs[1].id)?.accessibilityPerformPress() == true)
        #expect(window.shown === tabs[1])
        #expect(try run("Close First"))
        #expect(window.strip.tabs.map(\.id) == [tabs[1].id, tabs[0].id])
        #expect(children(of: window.tabStrip).map { seen($0).identifier }.prefix(2) == ["tab-1", "tab-2"])
    }

    @Test func aSplitMovesToAnotherWindowAndToAWindowOfItsOwnAsTheSameSplit() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (source, tabs) = try windowForSplits(withTabs: 3, in: browser)
        let target = browser.openWindow()
        let other = try #require(target.selectedTab)
        source.update { strip in
            strip.split(tabs[1].id, with: tabs[2].id, axis: .stacked)
            strip.setSplitFraction(0.3, containing: tabs[1].id)
            strip.select(tabs[2].id)
        }
        let split = try #require(source.strip.split(containing: tabs[1].id))

        // The strip the pair is held over makes room for both tabs as one item.
        let arrived = try #require(TabDrop.arrival(of: tabs[2].id, in: target.strip, from: source.strip))
        #expect(arrived.tabs.map(\.id) == [other.id, tabs[1].id, tabs[2].id])
        #expect(arrived.splits.first?.members == split.members && arrived.splits.first?.fraction == 0.3)
        #expect(TabDrop.arrival(of: tabs[2].id, in: arrived, from: source.strip) == nil)

        #expect(TabTransfer.move(split, from: source, to: target, at: 0, joining: nil))
        #expect(source.strip.tabs.map(\.id) == [tabs[0].id])
        #expect(target.strip.tabs.map(\.id) == [tabs[1].id, tabs[2].id, other.id])
        let moved = try #require(target.strip.splits.first)
        #expect(moved.members == split.members && moved.axis == .stacked && moved.fraction == 0.3)
        #expect(moved.active == tabs[2].id)
        #expect(target.shown === tabs[2] && target.companion === tabs[1])
        #expect(tabs[1].host === target && tabs[2].host === target)
        #expect(source.strip.splits.isEmpty)

        // Torn off, the pair opens one window and is the same split there.
        browser.tabTransfer.screens = { [CGRect(x: 0, y: 0, width: 4000, height: 3000)] }
        _ = browser.tabTransfer.hover(tabs[1].id, from: target, hold: nil)
        let windows = browser.windows.count
        browser.tabTransfer.drop(
            tabs[1].id,
            from: target,
            at: .newWindow(CGRect(x: 200, y: 200, width: 1000, height: 700))
        )
        #expect(browser.windows.count == windows + 1)
        let fresh = try #require(tabs[1].host as? BrowserWindow)
        #expect(fresh !== target && tabs[2].host === fresh)
        #expect(target.strip.tabs.map(\.id) == [other.id])
        #expect(fresh.strip.splits.first?.members == split.members)
        #expect(fresh.strip.splits.first?.fraction == 0.3)
        #expect(fresh.shown === tabs[2] && fresh.companion === tabs[1])
    }

    @Test func theAddressOfALinkHoveredInTheUnfocusedPaneShowsAtTheBottomOfThatPane() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try windowForSplits(withTabs: 2, in: browser)
        window.linkStatus.scheduler = ManualDelays()
        await load("/hover", in: tabs[0])
        window.update { $0.split(tabs[0].id, with: tabs[1].id, axis: .sideBySide, leading: true) }
        // The page with the links is the right one and does not have the focus.
        window.select(tabs[1])
        #expect(window.shown === tabs[1] && window.companion === tabs[0])
        await tabs[0].viewport.drawing?.value
        let viewport = tabs[0].viewport
        let link = try #require(viewport.frameData?.links.first { $0.href.hasPrefix("guide") })
        viewport.mouseMoved(
            with: try mouseEvent(
                .mouseMoved,
                in: viewport,
                at: CGRect(x: link.rect.midX, y: link.rect.midY, width: 0, height: 0)
            )
        )
        #expect(window.linkStatus.phase == .shown)
        #expect(window.shown === tabs[1])
        let pane = window.content(of: tabs[0]).frame
        let pill = window.linkStatus.pill.frame
        #expect(pane.contains(pill))
        #expect(pill.minX >= window.pages.bounds.midX && pill.minY < 40)
    }
}
