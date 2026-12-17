import AppKit
import Networking
import Testing
import Workspace

@testable import Browser

/// Tabs dragged between windows and out of them, driven as the pointer drives them. Each test says
/// where its windows and its screen are, so the host's screens play no part.
extension ViewportTests {
    private func settle(_ tab: BrowserTab) async {
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        await tab.viewport.drawing?.value
    }

    private func load(_ path: String, in tab: BrowserTab) async {
        tab.addressText = "https://example.test\(path)"
        tab.go()
        await settle(tab)
    }

    /// Two windows side by side with a gap between them, the first with `counts.0` tabs and the
    /// second with `counts.1`, on one screen that holds both. The first tab of each is selected.
    private func twoWindows(
        _ counts: (Int, Int),
        in browser: Browser
    ) throws -> (source: BrowserWindow, target: BrowserWindow, tabs: [BrowserTab], others: [BrowserTab]) {
        let first = browser.openTab()
        let source = try #require(first.host as? BrowserWindow)
        var tabs = [first]
        for _ in 1..<counts.0 { tabs.append(source.openTab(beside: tabs.last, selected: false)) }
        let target = browser.openWindow()
        var others = [try #require(target.selectedTab)]
        for _ in 1..<counts.1 { others.append(target.openTab(beside: others.last, selected: false)) }
        let size = try #require(source.window).frame.size
        let frames = [
            ObjectIdentifier(source): CGRect(origin: CGPoint(x: 100, y: 400), size: size),
            ObjectIdentifier(target): CGRect(origin: CGPoint(x: 300 + size.width, y: 460), size: size),
        ]
        browser.tabTransfer.frame = { frames[ObjectIdentifier($0)] }
        browser.tabTransfer.screens = { [CGRect(x: 0, y: 0, width: 3 * size.width, height: 3 * size.height)] }
        return (source, target, tabs, others)
    }

    /// An event of the window a tab is dragged from, at a point of another window's strip.
    private func event(
        _ type: NSEvent.EventType,
        from source: BrowserWindow,
        over target: BrowserWindow,
        at point: CGPoint,
        in browser: Browser
    ) throws -> NSEvent {
        let here = try #require(browser.tabTransfer.frame(source))
        let there = try #require(browser.tabTransfer.frame(target))
        let held = target.tabStrip.convert(point, to: nil)
        let inSource = CGPoint(x: held.x + there.minX - here.minX, y: held.y + there.minY - here.minY)
        return try press(type, in: source.tabStrip, at: source.tabStrip.convert(inSource, from: nil))
    }

    /// Presses the middle of a tab, starts a drag with a short move along the strip and then hands
    /// the strip `later`. `observe` is called before each event with the number handed so far, so
    /// 2 is the moment after the first of `later`.
    private func drag(
        _ tab: BrowserTab,
        in window: BrowserWindow,
        then later: [NSEvent],
        observe: @escaping (Int) -> Void = { _ in }
    ) throws {
        let strip = window.tabStrip
        let frame = try #require(strip.frame(of: tab.id))
        let start = CGPoint(x: frame.midX, y: frame.midY)
        strip.nextPointerEvent = handing(
            [try press(.leftMouseDragged, in: strip, at: CGPoint(x: start.x + 8, y: start.y))] + later,
            observe: observe
        )
        strip.mouseDown(with: try press(.leftMouseDown, in: strip, at: start))
        #expect(!strip.isDragging)
    }

    @Test func aTabDroppedOnAnotherWindowsStripMovesThereWithItsPageAndLoadsNothingAgain() async throws {
        _ = NSApplication.shared
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RequestLog.self, TabPages.self]
        let browser = Browser(session: BrowserSession(configuration: configuration))
        defer { for tab in browser.tabs { tab.close() } }
        let (source, target, tabs, others) = try twoWindows((2, 2), in: browser)
        let tab = tabs[0]
        await load("/next", in: tab)
        await load("/start", in: tab)
        tab.viewport.scroll(by: 125)
        await tab.viewport.drawing?.value
        let viewport = tab.viewport
        let preview = browser.tabTransfer.preview
        let frames = try tabs.map { try #require(source.tabStrip.frame(of: $0.id)) }
        let places = try others.map { try #require(target.tabStrip.frame(of: $0.id)) }
        let step = places[1].minX - places[0].minX
        #expect(frames[0].size == places[1].size)

        // The tab is held with its middle over the middle of the other window's second tab.
        let over = CGPoint(x: places[1].midX, y: places[1].midY)
        var room: [CGFloat?] = []
        var closedUp: CGFloat?
        var isOutOfSight: Bool?
        var isPictured = false
        RequestLog.clear()
        try drag(
            tab,
            in: source,
            then: [
                try event(.leftMouseDragged, from: source, over: target, at: over, in: browser),
                try event(.leftMouseUp, from: source, over: target, at: over, in: browser),
            ]
        ) { handed in
            guard handed == 2 else { return }
            // The other strip has made room where the tab would land, its own strip has closed
            // up without it, and its picture is at the pointer.
            room = others.map { target.tabStrip.item(for: $0.id)?.frame.minX }
            closedUp = source.tabStrip.item(for: tabs[1].id)?.frame.minX
            isOutOfSight = source.tabStrip.item(for: tab.id)?.isHidden
            isPictured = preview.isShown
        }
        #expect(room == [places[0].minX, places[1].minX + step])
        #expect(closedUp == frames[0].minX)
        #expect(isOutOfSight == true && isPictured)

        #expect(target.strip.tabs.map(\.id) == [others[0].id, tab.id, others[1].id])
        #expect(target.strip.selected == tab.id)
        #expect(target.tabStrip.frame(of: tab.id) == places[1])
        #expect(target.tabStrip.guest == nil && !preview.isShown)
        #expect(source.strip.tabs.map(\.id) == [tabs[1].id])
        #expect(source.strip.selected == tabs[1].id)
        #expect(browser.windows.count == 2)
        // It is the same tab with the same viewport, now in the other window.
        #expect(tab.host === target && tab.viewport === viewport)
        #expect(viewport.window === target.window && !viewport.isHidden)
        await settle(tab)
        #expect(RequestLog.requested.isEmpty)
        #expect(tab.load == .idle && tab.title == "First")
        #expect(tab.current?.path == "/start" && tab.canGoBack)
        #expect(viewport.frameData?.request.scroll == 125)
    }

    @Test func theOnlyTabOfAWindowStaysOverEmptySpaceAndClosesItsWindowWhenAnotherTakesIt() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (source, target, tabs, others) = try twoWindows((1, 2), in: browser)
        let tab = tabs[0]
        let viewport = tab.viewport
        let strip = source.tabStrip
        let frame = try #require(strip.frame(of: tab.id))

        // Far below the strip there is no window to leave for: the tab stays, and nothing opens.
        let below = CGPoint(x: frame.midX + 40, y: strip.bounds.maxY + 400)
        var isOutOfSight: Bool?
        var isPictured: Bool?
        try drag(
            tab,
            in: source,
            then: [
                try press(.leftMouseDragged, in: strip, at: below),
                try press(.leftMouseUp, in: strip, at: below),
            ]
        ) { handed in
            guard handed == 2 else { return }
            isOutOfSight = strip.item(for: tab.id)?.isHidden
            isPictured = browser.tabTransfer.preview.isShown
        }
        #expect(isOutOfSight == false && isPictured == false)
        #expect(browser.windows.count == 2 && tab.host === source)
        #expect(source.strip.tabs.map(\.id) == [tab.id])
        #expect(strip.frame(of: tab.id) == frame)

        // Held past the other window's last tab, it goes to the end there and its window closes.
        let last = try #require(target.tabStrip.frame(of: others[1].id))
        let over = CGPoint(x: last.maxX + 20, y: last.midY)
        try drag(
            tab,
            in: source,
            then: [
                try event(.leftMouseDragged, from: source, over: target, at: over, in: browser),
                try event(.leftMouseUp, from: source, over: target, at: over, in: browser),
            ]
        )
        #expect(browser.windows.count == 1 && browser.windows.first === target)
        #expect(source.tabs.isEmpty)
        #expect(target.strip.tabs.map(\.id) == others.map(\.id) + [tab.id])
        #expect(target.strip.selected == tab.id)
        #expect(tab.host === target && tab.viewport === viewport && viewport.window === target.window)
        #expect(!browser.tabTransfer.preview.isShown)
    }

    @Test func releaseBackInTheOriginalStripReordersThereAfterHoveringOverAnotherWindow() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (source, target, tabs, others) = try twoWindows((2, 1), in: browser)
        let away = try #require(target.tabStrip.frame(of: others[0].id))
        let last = try #require(source.tabStrip.frame(of: tabs[1].id))
        let over = CGPoint(x: away.midX, y: away.midY)
        let back = CGPoint(x: last.midX, y: last.midY)
        try drag(
            tabs[0],
            in: source,
            then: [
                try event(.leftMouseDragged, from: source, over: target, at: over, in: browser),
                try press(.leftMouseUp, in: source.tabStrip, at: back),
            ]
        )
        #expect(source.strip.tabs.map(\.id) == [tabs[1].id, tabs[0].id])
        #expect(tabs[0].host === source && source.selectedTab === tabs[0])
        #expect(target.strip.tabs.map(\.id) == [others[0].id])
        #expect(target.tabStrip.guest == nil && !browser.tabTransfer.preview.isShown)
    }

    @Test func escapeOverAnotherWindowPutsBothStripsBackAndTheReleaseDoesNothing() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (source, target, tabs, others) = try twoWindows((2, 2), in: browser)
        let preview = browser.tabTransfer.preview
        let frames = try tabs.map { try #require(source.tabStrip.frame(of: $0.id)) }
        let places = try others.map { try #require(target.tabStrip.frame(of: $0.id)) }
        let over = CGPoint(x: places[0].midX, y: places[0].midY)
        func held() -> [CGFloat?] {
            tabs.map { source.tabStrip.item(for: $0.id) }.map { $0?.isHidden == false ? $0?.frame.minX : nil }
                + others.map { target.tabStrip.item(for: $0.id)?.frame.minX }
        }
        var live: [Int: [CGFloat?]] = [:]
        var pictured: [Int: Bool] = [:]
        try drag(
            tabs[1],
            in: source,
            then: [
                try event(.leftMouseDragged, from: source, over: target, at: over, in: browser),
                try escapeKeyDown(in: source.window),
                try event(.leftMouseDragged, from: source, over: target, at: over, in: browser),
                try event(.leftMouseUp, from: source, over: target, at: over, in: browser),
            ]
        ) { handed in
            live[handed] = held()
            pictured[handed] = preview.isShown
        }
        let rest = (frames + places).map(\.minX)
        let step = places[1].minX - places[0].minX
        // Held over the first place of the other strip, both of its tabs had stepped aside.
        #expect(live[2] == [frames[0].minX, nil, places[0].minX + step, places[1].minX + step])
        #expect(live[3] == rest && live[4] == rest && held() == rest)
        #expect(pictured == [0: false, 1: false, 2: true, 3: false, 4: false])
        #expect(target.tabStrip.guest == nil)
        #expect(source.strip.tabs.map(\.id) == tabs.map(\.id))
        #expect(target.strip.tabs.map(\.id) == others.map(\.id))
        #expect(browser.windows.count == 2 && tabs[1].host === source)
    }

    @Test func aTabDroppedInAnotherWindowFollowsThatStripsPinnedTabsAndGroups() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (source, target, tabs, others) = try twoWindows((3, 3), in: browser)
        #expect(source.run(.pin, on: tabs[0]) && target.run(.pin, on: others[0]))
        let reading = try #require(target.groupTabs([others[2].id], name: "Reading", color: .blue))
        func drop(_ tab: BrowserTab, onto other: BrowserTab) throws {
            let frame = try #require(target.tabStrip.frame(of: other.id))
            let over = CGPoint(x: frame.midX, y: frame.midY)
            try drag(
                tab,
                in: source,
                then: [
                    try event(.leftMouseDragged, from: source, over: target, at: over, in: browser),
                    try event(.leftMouseUp, from: source, over: target, at: over, in: browser),
                ]
            )
        }

        // A pinned tab held over the other window's pinned tab arrives unpinned, right after it.
        try drop(tabs[0], onto: others[0])
        #expect(target.strip.tabs.map(\.id) == [others[0].id, tabs[0].id, others[1].id, others[2].id])
        #expect(target.strip.runs.first == .pinned([others[0].id]))
        #expect(!target.strip.isPinned(tabs[0].id))
        #expect(source.strip.tabs.map(\.id) == [tabs[1].id, tabs[2].id])

        // A tab held where a group's tab is takes that place in the group.
        try drop(tabs[1], onto: others[2])
        #expect(
            target.strip.tabs.map(\.id) == [others[0].id, tabs[0].id, others[1].id, tabs[1].id, others[2].id]
        )
        #expect(target.strip.tabs.map(\.group) == [nil, nil, nil, reading, reading])
        #expect(target.strip.selected == tabs[1].id && tabs[1].host === target)
    }

    @Test func aTabTornOffOpensOneWindowUnderThePointerAndGoesOnLoadingThere() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (source, target, tabs, _) = try twoWindows((2, 1), in: browser)
        let tab = tabs[1]
        let viewport = tab.viewport
        let strip = source.tabStrip
        let preview = browser.tabTransfer.preview
        tab.addressText = "https://example.test/slow"
        tab.go()
        while !TabPages.readPending { await Task.yield() }
        #expect(tab.load == .loading)
        let frame = try #require(strip.frame(of: tab.id))
        let first = try #require(strip.frame(of: tabs[0].id))

        // Where the window is said to be, the pointer is over its page, well below the strip.
        let window = try #require(browser.tabTransfer.frame(source))
        let below = CGPoint(x: frame.midX + 30, y: strip.bounds.maxY + 300)
        let inWindow = strip.convert(below, to: nil)
        let pointer = CGPoint(x: window.minX + inWindow.x, y: window.minY + inWindow.y)
        let bar = strip.convert(strip.bounds, to: nil)

        var dropped: [TabDrop.Destination] = []
        let forward = strip.transfer.drop
        strip.transfer.drop = { id, destination in
            dropped.append(destination)
            forward(id, destination)
        }
        var pictured: CGRect?
        var isLoadingPictured: Bool?
        var isOutOfSight: Bool?
        var tree: [String] = []
        try drag(
            tab,
            in: source,
            then: [
                try press(.leftMouseDragged, in: strip, at: below),
                try press(.leftMouseUp, in: strip, at: below),
            ]
        ) { handed in
            guard handed == 2 else { return }
            pictured = preview.isShown ? preview.frame : nil
            isLoadingPictured = preview.item.isLoading && preview.item.title == tab.title
            #expect(preview.item.progress == tab.progress.fraction)
            isOutOfSight = strip.item(for: tab.id)?.isHidden
            // The picture is decoration: nothing of it reaches assistive technology, and the strip
            // still lists the tab.
            tree =
                (children(of: preview.window) + children(of: preview.window.contentView ?? NSView()))
                .map { seen($0).identifier } + children(of: strip).map { seen($0).identifier }
            #expect(!preview.window.isAccessibilityElement() && !preview.window.canBecomeKey)
        }
        // The picture is the tab where the pointer holds it: by its middle.
        #expect(
            pictured
                == CGRect(x: pointer.x - frame.width / 2, y: pointer.y - 14, width: frame.width, height: 28)
        )
        #expect(isLoadingPictured == true && isOutOfSight == true)
        #expect(tree == ["tab-1", "tab-2", "new-tab", "tab-search"])
        #expect(target.tabStrip.guest == nil && !preview.isShown)

        // The new window is as large as the one the tab left, with its strip under the tab.
        let expected = CGRect(
            x: pointer.x - frame.width / 2 - bar.minX,
            y: pointer.y - bar.midY,
            width: window.width,
            height: window.height
        )
        #expect(dropped == [.newWindow(expected)])
        #expect(browser.windows.count == 3)
        let own = try #require(browser.windows.last)
        #expect(own !== source && own !== target)
        #expect(own.strip.tabs.map(\.id) == [tab.id] && own.strip.selected == tab.id)
        #expect(source.strip.tabs.map(\.id) == [tabs[0].id])
        #expect(strip.frame(of: tabs[0].id) == first)
        #expect(tab.host === own && tab.viewport === viewport && viewport.window === own.window)
        // The load that was under way finishes in the new window.
        #expect(tab.load == .loading)
        TabPages.finishRead()
        await settle(tab)
        #expect(tab.load == .idle && tab.current?.path == "/slow")
        #expect(own.window?.title == tab.title)

        // A frame that hangs off the screen is moved onto it, as a restored window's is.
        let screen = try #require(browser.tabTransfer.screens().first)
        let size = window.size
        #expect(browser.tabTransfer.fitted(expected) == expected)
        #expect(
            browser.tabTransfer.fitted(CGRect(origin: CGPoint(x: -500, y: 90_000), size: size))
                == CGRect(origin: CGPoint(x: 0, y: screen.maxY - size.height), size: size)
        )
    }
}
