import AppKit
import Profile
import Testing
import Workspace

@testable import Browser

/// The saved session, each case a launch that ends as the user ends it and a second launch on the
/// same profile directory. They share the viewport suite, so every AppKit test runs in one series.
extension ViewportTests {
    /// A browser on the profile in `directory`, or in memory, that has not opened a window yet.
    private func browser(in directory: URL?, scheduler: ManualWriteScheduler? = nil) -> Browser {
        let profile =
            directory.map {
                UserProfile(location: .directory($0), scheduler: scheduler ?? ManualWriteScheduler())
            } ?? UserProfile()
        let browser = makeBrowser(profile: profile, serving: [RequestLog.self, TabPages.self])
        browser.onProfileProblem = { _, _ in }
        return browser
    }

    /// A browser that has opened its first windows, as a launch does.
    private func launch(in directory: URL?, address: String? = nil) -> Browser {
        let browser = browser(in: directory)
        browser.openInitialWindows(address: address)
        return browser
    }

    /// End the launch as Quit does: the application agrees to terminate, its windows close and it
    /// is told that it will terminate.
    private func quit(_ browser: Browser) {
        _ = browser.applicationShouldTerminate(NSApplication.shared)
        for window in browser.windows { window.close() }
        browser.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        #expect(browser.windows.isEmpty)
    }

    /// Wait until an ended launch has let go of its profile, so the next one may save to it. A
    /// window that closed is released only when the main thread finishes the work it was doing.
    private func released(_ directory: URL) async {
        for _ in 0..<1000 {
            let isFree = autoreleasepool {
                UserProfile(location: .directory(directory)).settings.failure != .locked
            }
            if isFree { return }
            await Task.yield()
        }
        Issue.record("The ended launch still holds its profile.")
    }

    private func sessionFile(in directory: URL) -> URL {
        directory.appending(path: "session.json")
    }

    /// The windows in the profile's session file.
    private func savedWindows(in directory: URL) throws -> [WindowSnapshot] {
        struct File: Decodable {
            var value: [WindowSnapshot]
        }
        let data = try Data(contentsOf: sessionFile(in: directory))
        return try JSONDecoder().decode(File.self, from: data).value
    }

    /// Change the session file as an editor would, on its own JSON.
    private func editSessionFile(in directory: URL, _ change: (inout [String: Any]) -> Void) throws {
        let file = sessionFile(in: directory)
        var root = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        )
        change(&root)
        try JSONSerialization.data(withJSONObject: root).write(to: file)
    }

    /// Change the saved windows in the session file.
    private func editSession(in directory: URL, _ change: (inout [[String: Any]]) -> Void) throws {
        try editSessionFile(in: directory) { root in
            var windows = root["value"] as? [[String: Any]] ?? []
            change(&windows)
            root["value"] = windows
        }
    }

    /// The tabs of a window in strip order.
    private func orderedTabs(of window: BrowserWindow) -> [BrowserTab] {
        window.strip.tabs.compactMap { window.tabs[$0.id] }
    }

    /// Everything automation sees below an element, as indented lines.
    private func tree(below element: NSObject, depth: Int = 0) -> [String] {
        children(of: element).flatMap { child in
            [String(repeating: "  ", count: depth) + seen(child).description]
                + tree(below: child, depth: depth + 1)
        }
    }

    // MARK: - Addresses the system sends

    @Test func anAddressSentDuringLaunchOpensInPlaceOfTheStartTab() async throws {
        let browser = browser(in: nil)
        defer { quit(browser) }
        browser.application(
            NSApplication.shared,
            open: [
                try #require(URL(string: "https://example.test/start")),
                try #require(URL(string: "mailto:ignored@example.test")),
            ]
        )
        #expect(browser.windows.isEmpty)

        browser.openInitialWindows(address: nil)
        let window = try #require(browser.windows.first)
        let tab = try #require(window.selectedTab)
        await settle(tab)
        #expect(browser.windows.count == 1)
        #expect(window.tabs.count == 1)
        #expect(tab.current?.absoluteString == "https://example.test/start")
    }

    @Test func aGopherAddressSentDuringLaunchIsVisitedAndRestored() async throws {
        let directory = profileDirectory("session")
        defer { try? FileManager.default.removeItem(at: directory) }
        let address = try #require(URL(string: "gopher://example.test/1/next"))
        do {
            let first = browser(in: directory)
            first.application(NSApplication.shared, open: [address])
            first.openInitialWindows(address: nil)
            let tab = try #require(first.windows.first?.selectedTab)
            await settle(tab)
            #expect(tab.current == address)
            #expect(tab.committedWebPage?.url == address)
            quit(first)
        }
        await released(directory)

        let second = launch(in: directory)
        defer { quit(second) }
        let tab = try #require(second.windows.first?.selectedTab)
        await settle(tab)
        #expect(tab.current == address)
        #expect(second.profile.history.value.visits.contains { $0.url == address })
    }

    @Test func anAddressSentDuringLaunchJoinsTheRestoredWindow() async throws {
        let directory = profileDirectory("session")
        defer { try? FileManager.default.removeItem(at: directory) }
        var kept: [TabID] = []
        autoreleasepool {
            let first = launch(in: directory)
            first.windows.first?.openTab()
            kept = first.windows.first?.strip.tabs.map(\.id) ?? []
            quit(first)
        }
        await released(directory)

        let second = browser(in: directory)
        defer { quit(second) }
        second.application(
            NSApplication.shared,
            open: [try #require(URL(string: "https://example.test/next"))]
        )
        second.openInitialWindows(address: nil)
        let window = try #require(second.windows.first)
        let tab = try #require(window.selectedTab)
        await settle(tab)
        #expect(second.windows.count == 1)
        #expect(window.strip.tabs.map(\.id).filter { $0 != tab.id } == kept)
        #expect(!kept.contains(tab.id))
        #expect(tab.current?.absoluteString == "https://example.test/next")
    }

    @Test func addressesSentWhileRunningOpenInNewTabsWithTheFirstSelected() async throws {
        let browser = launch(in: nil)
        defer { quit(browser) }
        let window = try #require(browser.windows.first)
        let start = try #require(window.selectedTab)
        browser.application(NSApplication.shared, open: [try #require(URL(string: "about:settings"))])
        #expect(window.tabs.count == 1)

        browser.application(
            NSApplication.shared,
            open: [
                try #require(URL(string: "https://example.test/start")),
                try #require(URL(string: "https://example.test/next")),
            ]
        )
        #expect(window.tabs.count == 3)
        let selected = try #require(window.selectedTab)
        let other = try #require(window.tabs.values.first { $0 !== start && $0 !== selected })
        await settle(selected)
        await settle(other)
        #expect(selected.current?.path() == "/start")
        #expect(other.current?.path() == "/next")
    }

    // MARK: - Which windows are saved

    @Test func aWindowClosedWhileAnotherStaysOpenIsNotRestored() throws {
        let directory = profileDirectory("session")
        defer { try? FileManager.default.removeItem(at: directory) }
        var kept: [TabID] = []
        try autoreleasepool {
            let first = launch(in: directory)
            let stays = try #require(first.windows.first)
            stays.openTab()
            kept = stays.strip.tabs.map(\.id)
            let closes = first.openWindow()
            #expect(first.windowSession.isTerminating == false)
            closes.closeWindow(nil)
            #expect(first.windows.count == 1)
            quit(first)
        }
        #expect(try savedWindows(in: directory).map { $0.strip.tabs.map(\.id) } == [kept])

        let second = launch(in: directory)
        defer { quit(second) }
        #expect(second.profileProblem == nil)
        #expect(second.windows.map { $0.strip.tabs.map(\.id) } == [kept])
    }

    @Test func theLastWindowClosedByItsCloseButtonIsRestored() throws {
        let directory = profileDirectory("session")
        defer { try? FileManager.default.removeItem(at: directory) }
        var kept: [TabID] = []
        let scheduler = ManualWriteScheduler()
        try autoreleasepool {
            let first = browser(in: directory, scheduler: scheduler)
            first.openInitialWindows(address: nil)
            let window = try #require(first.windows.first)
            window.openTab()
            window.openTab()
            kept = window.strip.tabs.map(\.id)
            // The press on the close button, which also ends the application.
            window.window?.performClose(nil)
            #expect(first.windows.isEmpty)
        }
        // Closing wrote the session without waiting for the scheduled write.
        #expect(try savedWindows(in: directory).map { $0.strip.tabs.map(\.id) } == [kept])
        #expect(kept.count == 3)

        let second = launch(in: directory)
        defer { quit(second) }
        #expect(second.windows.map { $0.strip.tabs.map(\.id) } == [kept])
    }

    @Test func quittingWithTwoWindowsOpenRestoresBoth() throws {
        let directory = profileDirectory("session")
        defer { try? FileManager.default.removeItem(at: directory) }
        var kept: [[TabID]] = []
        autoreleasepool {
            let first = launch(in: directory)
            first.openWindow().openTab()
            kept = first.windows.map { $0.strip.tabs.map(\.id) }
            quit(first)
        }
        #expect(kept.map(\.count) == [1, 2])

        let second = launch(in: directory)
        defer { quit(second) }
        #expect(second.windows.map { $0.strip.tabs.map(\.id) } == kept)
        // Each restored window is saved in its own place again.
        second.windows[0].openTab()
        second.profile.flush()
        #expect(try savedWindows(in: directory).map(\.strip.tabs.count) == [2, 2])
    }

    @Test func aTabMovedBetweenWindowsOrIntoOneOfItsOwnIsSavedWhereItNowIs() throws {
        let directory = profileDirectory("session")
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = launch(in: directory)
        defer { quit(first) }
        let source = try #require(first.windows.first)
        let tabs = [try #require(source.selectedTab), source.openTab(), source.openTab()]
        let target = first.openWindow()
        let other = try #require(target.selectedTab)
        func saved() throws -> [[TabID]] {
            first.profile.flush()
            return try savedWindows(in: directory).map { $0.strip.tabs.map(\.id) }
        }
        #expect(try saved() == [tabs.map(\.id), [other.id]])

        // Both windows are saved as the move leaves them.
        first.move(tabs[1], to: target, at: 0)
        #expect(try saved() == [[tabs[0].id, tabs[2].id], [tabs[1].id, other.id]])

        // A window torn off is saved with the frame it was given.
        let area = NSScreen.screens.first?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = NSRect(x: area.minX + 60, y: area.minY + 40, width: 640, height: 620)
        let own = try #require(first.moveToNewWindow(tabs[2], frame: frame))
        #expect(own.window?.frame == frame)
        #expect(try saved() == [[tabs[0].id], [tabs[1].id, other.id], [tabs[2].id]])
        #expect(
            try savedWindows(in: directory).last?.frame
                == [frame.minX, frame.minY, 640, 620].map(Double.init)
        )

        // A window emptied by a move closes and is forgotten.
        first.move(tabs[0], to: own, at: 1)
        #expect(first.windows.count == 2 && source.tabs.isEmpty)
        #expect(try saved() == [[tabs[1].id, other.id], [tabs[2].id, tabs[0].id]])
    }

    @Test func closingTheLastTabLeavesASessionThatOpensOneStartTab() async throws {
        let directory = profileDirectory("session")
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let first = launch(in: directory)
            let window = try #require(first.windows.first)
            let tab = try #require(window.selectedTab)
            await load("/start", in: tab)
            first.profile.flush()
            #expect(try savedWindows(in: directory).first?.pages.map(\.title) == ["First"])
            // Close Tab on the only tab, which closes the window and ends the application.
            window.closeTab(nil)
            #expect(first.windows.isEmpty)
        }
        await released(directory)
        #expect(try savedWindows(in: directory).map(\.strip.tabs.count) == [0])
        RequestLog.clear()

        let second = launch(in: directory)
        defer { quit(second) }
        let window = try #require(second.windows.first)
        #expect(second.windows.count == 1)
        #expect(orderedTabs(of: window).map(\.page) == [.start])
        #expect(RequestLog.requested.isEmpty)
    }

    // MARK: - What a window keeps

    @Test func tabsPinsGroupsSelectionTitlesAndInternalPagesComeBackAsTheyWere() async throws {
        let directory = profileDirectory("session")
        defer { try? FileManager.default.removeItem(at: directory) }
        var strip = TabStrip()
        var titles: [String] = []
        var live: [String] = []
        do {
            let first = launch(in: directory)
            let window = try #require(first.windows.first)
            let web = try #require(window.selectedTab)
            await load("/start", in: web)
            let settings = window.openTab(beside: web, showing: .settings(.tabs))
            let start = window.openTab(beside: settings)
            let later = window.openTab(beside: start, selected: false)
            await load("/later", in: later)
            let reading = try #require(
                window.groupTabs([web.id, settings.id], name: "Reading", color: .green)
            )
            let waiting = try #require(window.groupTabs([later.id], name: "Later", color: .purple))
            #expect(window.toggleGroup(waiting))
            #expect(window.strip.groups.map(\.id) == [reading, waiting])
            #expect(window.run(.pin, on: start))
            #expect(window.strip.runs.first == .pinned([start.id]))
            strip = window.strip
            titles = orderedTabs(of: window).map(\.title)
            live = tree(below: window.tabStrip)
            quit(first)
        }
        await released(directory)
        #expect(titles.prefix(3) == ["New Tab", "First", "Settings"])
        #expect(strip.groups.map(\.isCollapsed) == [false, true])
        RequestLog.clear()

        let second = launch(in: directory)
        defer { quit(second) }
        let window = try #require(second.windows.first)
        let tabs = orderedTabs(of: window)
        for tab in tabs { await settle(tab) }
        #expect(window.strip == strip)
        #expect(window.strip.groups.map(\.name) == ["Reading", "Later"])
        #expect(window.strip.groups.map(\.color) == [.green, .purple])
        #expect(window.strip.groups.map(\.isCollapsed) == [false, true])
        #expect(window.strip.selected == tabs[0].id)
        #expect(window.strip.runs.first == .pinned([tabs[0].id]))
        #expect(window.tabStrip.frame(of: tabs[0].id)?.width == 34)
        #expect(tabs.map(\.title) == titles)
        #expect(tabs.map(\.page) == [.start, nil, .settings(.tabs), nil])
        #expect(
            tabs.map(\.current?.absoluteString) == [
                "about:start", "https://example.test/start", "about:settings/tabs",
                "https://example.test/later",
            ]
        )
        #expect(window.window?.title == "New Tab")
        // The selected tab shows the start page, so nothing was requested.
        #expect(RequestLog.requested.isEmpty)

        // Automation finds restored tabs and groups under the names live ones have.
        let restored = tree(below: window.tabStrip)
        #expect(restored == live)
        #expect(
            restored == [
                "tab-1 AXRadioButton \"New Tab\"",
                "tab-group-1 AXGroup \"Reading\"",
                "  tab-2 AXRadioButton \"First\"",
                "  tab-3 AXRadioButton \"Settings\"",
                "tab-group-2 AXGroup \"Later\"",
                "new-tab AXButton \"New Tab\"",
                "tab-search AXButton \"Search Tabs\"",
            ]
        )
    }

    @Test func onlyTheSelectedTabLoadsAtRestoreAndAnotherLoadsWhenSelected() async throws {
        let directory = profileDirectory("session")
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let first = launch(in: directory)
            let window = try #require(first.windows.first)
            let front = try #require(window.selectedTab)
            await load("/start", in: front)
            let behind = window.openTab(beside: front, selected: false)
            await load("/timer", in: behind)
            #expect(behind.title == "Updated")
            quit(first)
        }
        await released(directory)
        // A launch that never selects the second tab still saves its address and title.
        for _ in 1...2 {
            do {
                RequestLog.clear()
                let next = launch(in: directory)
                let window = try #require(next.windows.first)
                let tabs = orderedTabs(of: window)
                try #require(tabs.count == 2)
                for tab in tabs { await settle(tab) }
                try await waitFor { RequestLog.requested == ["/start", "/favicon.ico"] }
                #expect(tabs.map(\.title) == ["First", "Updated"])
                #expect(tabs.map(\.awaitsRestoredLoad) == [false, true])
                #expect(tabs[1].load == .idle)
                #expect(tabs[1].viewport.frameData == nil)
                quit(next)
            }
            await released(directory)
        }

        RequestLog.clear()
        let last = launch(in: directory)
        defer { quit(last) }
        let window = try #require(last.windows.first)
        let tabs = orderedTabs(of: window)
        try #require(tabs.count == 2)
        for tab in tabs { await settle(tab) }
        try await waitFor { RequestLog.requested == ["/start", "/favicon.ico"] }
        window.select(tabs[1])
        #expect(tabs[1].load == .loading)
        await settle(tabs[1])
        #expect(RequestLog.requested == ["/start", "/timer", "/favicon.ico"])
        #expect(tabs[1].title == "Updated")
        #expect(tabs[1].current?.path == "/timer")
        #expect(!tabs[1].awaitsRestoredLoad && !tabs[1].canGoBack)
        #expect(window.address.text == "https://example.test/timer")
        // Selecting it again loads nothing.
        RequestLog.clear()
        window.select(tabs[0])
        window.select(tabs[1])
        await settle(tabs[1])
        #expect(RequestLog.requested.isEmpty)
    }

    @Test func aTabThatIsLoadingIsSavedWithItsLastCommittedAddressAndTitle() async throws {
        let directory = profileDirectory("session")
        defer { try? FileManager.default.removeItem(at: directory) }
        let browser = launch(in: directory)
        defer { quit(browser) }
        let window = try #require(browser.windows.first)
        let tab = try #require(window.selectedTab)
        _ = window.openTab(selected: false)
        await load("/start", in: tab)
        defer { TabPages.finishRead() }
        tab.addressText = "https://example.test/slow"
        tab.go()
        try await waitFor { TabPages.readPending }
        #expect(tab.title == "Loading…")
        func savedPage() throws -> SavedTab {
            browser.profile.flush()
            let pages = try savedWindows(in: directory).flatMap(\.pages)
            return try #require(pages.first { $0.id == tab.id })
        }
        var page = try savedPage()
        #expect(page.url?.path == "/start" && page.title == "First")
        window.moveTabToNewBrowserWindow(nil)
        try #require(tab.host !== window)
        page = try savedPage()
        #expect(page.url?.path == "/start" && page.title == "First")

        TabPages.finishRead()
        await settle(tab)
        page = try savedPage()
        #expect(page.url?.path == "/slow" && page.title == tab.title)
        #expect(tab.load == .idle && tab.title != "Loading…")
    }

    @Test func anAddressGivenAtLaunchOpensInANewTabOfTheRestoredWindow() async throws {
        let directory = profileDirectory("session")
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            // Without a saved session the address loads in the window's only tab.
            let first = launch(in: directory, address: "example.test/start")
            let window = try #require(first.windows.first)
            let tab = try #require(window.selectedTab)
            await settle(tab)
            #expect(first.windows.count == 1 && window.tabs.count == 1)
            #expect(tab.title == "First")
            quit(first)
        }
        await released(directory)
        let second = launch(in: directory, address: "example.test/timer")
        defer { quit(second) }
        let window = try #require(second.windows.first)
        let tabs = orderedTabs(of: window)
        for tab in tabs { await settle(tab) }
        #expect(second.windows.count == 1)
        #expect(tabs.map(\.title) == ["First", "Updated"])
        #expect(window.selectedTab === tabs[1])
        // The restored tab was selected first, so it loaded too.
        #expect(tabs.map(\.awaitsRestoredLoad) == [false, false])
    }

    // MARK: - Profiles that save nothing

    @Test func aProfileInMemoryKeepsNoSession() throws {
        let browser = launch(in: nil)
        #expect(browser.windows.count == 1)
        browser.openWindow().openTab()
        let store = browser.profile.store("session", default: [WindowSnapshot]())
        #expect(store.value.isEmpty)
        #expect(browser.windowSession.saved.isEmpty)
        quit(browser)
        #expect(store.value.isEmpty)
    }

    @Test func aSecondInstanceOnTheSameProfileRestoresNothingAndSavesNothing() throws {
        let directory = profileDirectory("session")
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = launch(in: directory)
        defer { quit(first) }
        first.openTab()
        first.openWindow()
        first.profile.flush()
        let saved = try Data(contentsOf: sessionFile(in: directory))
        #expect(try savedWindows(in: directory).map(\.strip.tabs.count) == [2, 1])

        let second = launch(in: directory)
        #expect(second.profileProblem == .locked)
        #expect(second.windows.count == 1)
        let window = try #require(second.windows.first)
        #expect(orderedTabs(of: window).map(\.page) == [.start])
        #expect(Set(first.tabs.map(\.id)).isDisjoint(with: second.tabs.map(\.id)))
        window.openTab()
        second.openWindow()
        quit(second)
        #expect(try Data(contentsOf: sessionFile(in: directory)) == saved)
    }

    // MARK: - Files that were changed or damaged

    @Test func aHandEditedSessionWithABrokenStripRestoresRepaired() async throws {
        let directory = profileDirectory("session")
        defer { try? FileManager.default.removeItem(at: directory) }
        var ids: [String] = []
        var group = ""
        do {
            let first = launch(in: directory)
            let window = try #require(first.windows.first)
            let one = try #require(window.selectedTab)
            let two = window.openTab(beside: one, selected: false, showing: .settings(.bookmarks))
            let three = window.openTab(beside: two, selected: false)
            await load("/timer", in: three)
            ids = [one, two, three].map(\.id.raw.uuidString)
            group = try #require(window.groupTabs([one.id, two.id], name: "Reading", color: .teal)).raw
                .uuidString
            quit(first)
        }
        await released(directory)
        let unknown = UUID().uuidString
        try editSession(in: directory) { windows in
            var strip = windows[0]["strip"] as? [String: Any] ?? [:]
            // The group's run is split by a loose tab, the first tab is listed twice, one tab names a
            // group that does not exist, one group has no tabs and the selection names no tab.
            strip["tabs"] = [
                ["id": ids[0], "group": group], ["id": ids[2], "group": unknown],
                ["id": ids[1], "group": group], ["id": ids[0]],
            ]
            strip["groups"] = [
                ["id": group, "name": "Reading", "color": "no such colour", "isCollapsed": true],
                ["id": UUID().uuidString, "name": "Empty", "color": "pink", "isCollapsed": false],
            ]
            strip["selected"] = unknown
            windows[0]["strip"] = strip
            // The second tab has no saved page, and one saved page has no tab.
            var pages = windows[0]["pages"] as? [[String: Any]] ?? []
            pages.removeAll { $0["id"] as? String == ids[1] }
            pages.append(["id": unknown, "title": "Stray", "url": "https://example.test/stray"])
            windows[0]["pages"] = pages
        }
        RequestLog.clear()

        let second = launch(in: directory)
        defer { quit(second) }
        #expect(second.profileProblem == nil)
        let window = try #require(second.windows.first)
        let tabs = orderedTabs(of: window)
        for tab in tabs { await settle(tab) }
        #expect(tabs.map(\.id.raw.uuidString) == [ids[0], ids[2], ids[1]])
        // Only the first run of the group stays in it. The selection falls on the first tab in
        // sight, which is the loose one while the group is collapsed.
        #expect(window.strip.tabs.map(\.group?.raw.uuidString) == [group, nil, nil])
        #expect(window.strip.groups.map(\.name) == ["Reading"])
        #expect(window.strip.groups.map(\.color) == [.blue])
        #expect(window.strip.groups.map(\.isCollapsed) == [true])
        #expect(window.strip.selected == tabs[1].id)
        #expect(tabs.map(\.page) == [.start, nil, .start])
        #expect(tabs[1].title == "Updated")
        try await waitFor { RequestLog.requested == ["/timer", "/favicon.ico"] }
        // The repaired window is what the profile holds from now on.
        second.profile.flush()
        let saved = try #require(try savedWindows(in: directory).first)
        #expect(saved.strip == window.strip)
        #expect(saved.pages.map(\.id) == tabs.map(\.id))
    }

    @Test(arguments: ["{ not a session", #"{"version":1,"value":[{"strip":{"tabs":7}}]}"#])
    func aSessionFileThatCannotBeReadOpensOneFreshWindow(contents: String) throws {
        let directory = profileDirectory("session")
        defer { try? FileManager.default.removeItem(at: directory) }
        autoreleasepool {
            let first = launch(in: directory)
            first.openTab()
            first.openWindow()
            quit(first)
        }
        try Data(contents.utf8).write(to: sessionFile(in: directory))
        try? FileManager.default.removeItem(at: directory.appending(path: "session.json.bak"))

        let second = browser(in: directory)
        var reported: [StoreFailure] = []
        second.onProfileProblem = { problem, _ in reported.append(problem) }
        second.openInitialWindows(address: nil)
        #expect(second.windows.count == 1)
        #expect(second.windows.first.map(orderedTabs)?.map(\.page) == [.start])
        #expect(reported == [.corrupt])
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
        #expect(files.contains { $0.hasPrefix("session.corrupt-") })
        quit(second)
        // The fresh window replaces the unreadable file.
        #expect(try savedWindows(in: directory).map(\.strip.tabs.count) == [1])
    }

    @Test func aSessionSavedByANewerBuildIsLeftAloneAndOneFreshWindowOpens() throws {
        let directory = profileDirectory("session")
        defer { try? FileManager.default.removeItem(at: directory) }
        autoreleasepool {
            let first = launch(in: directory)
            first.openTab()
            quit(first)
        }
        let file = sessionFile(in: directory)
        try editSessionFile(in: directory) { $0["version"] = 99 }
        let newer = try Data(contentsOf: file)

        let second = launch(in: directory)
        #expect(second.windows.count == 1)
        #expect(second.windows.first.map(orderedTabs)?.map(\.page) == [.start])
        #expect(second.profileProblem == nil)
        second.openTab()
        quit(second)
        #expect(try Data(contentsOf: file) == newer)
    }

    // MARK: - Frames

    @Test func aWindowComesBackWhereItWasAndASavedFrameOffEveryScreenIsMovedOntoOne() throws {
        let directory = profileDirectory("session")
        defer { try? FileManager.default.removeItem(at: directory) }
        let screens = NSScreen.screens.map(\.visibleFrame)
        let area = screens.first ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = NSRect(x: area.minX + 40, y: area.minY + 30, width: 640, height: 620)
        try autoreleasepool {
            let first = launch(in: directory)
            let window = try #require(first.windows.first?.window)
            // A resize that leaves the origin alone, then a move that leaves the size alone.
            window.setFrame(NSRect(origin: window.frame.origin, size: frame.size), display: false)
            first.profile.flush()
            #expect(try savedWindows(in: directory).first?.frame?.suffix(2) == [640, 620])
            window.setFrameOrigin(frame.origin)
            #expect(window.frame == frame)
            quit(first)
        }
        #expect(
            try savedWindows(in: directory).map(\.frame) == [
                [frame.minX, frame.minY, 640, 620].map(Double.init)
            ]
        )

        autoreleasepool {
            let second = launch(in: directory)
            #expect(second.windows.first?.window?.frame == frame)
            quit(second)
        }
        try editSession(in: directory) { $0[0]["frame"] = [90_000, -70_000, 640, 620] }

        let third = launch(in: directory)
        defer { quit(third) }
        let moved = try #require(third.windows.first?.window?.frame)
        #expect(moved.size == frame.size)
        #expect(screens.isEmpty || area.contains(moved))
        // The frame it was moved to replaces the one that was off every screen.
        third.profile.flush()
        #expect(
            try savedWindows(in: directory).map(\.frame) == [
                [moved.minX, moved.minY, moved.width, moved.height].map(Double.init)
            ]
        )
    }

    @Test func aSavedFrameIsPlacedOnTheScreenHoldingMostOfItAndFitsInside() {
        let main = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let side = CGRect(x: 1000, y: 0, width: 1000, height: 800)
        let minimum = CGSize(width: 480, height: 600)
        func place(_ frame: [Double]?, on screens: [CGRect] = [main, side]) -> CGRect? {
            WindowSession.placement(of: frame, on: screens, minimum: minimum)
        }
        // Inside a screen it stays, on either screen.
        #expect(place([100, 50, 600, 650]) == CGRect(x: 100, y: 50, width: 600, height: 650))
        #expect(place([1200, 100, 600, 600]) == CGRect(x: 1200, y: 100, width: 600, height: 600))
        // Across two screens it moves onto the one holding more of it.
        #expect(place([900, 0, 600, 600]) == CGRect(x: 1000, y: 0, width: 600, height: 600))
        #expect(place([700, 0, 600, 600]) == CGRect(x: 400, y: 0, width: 600, height: 600))
        // Off every screen it moves onto the first.
        #expect(place([5000, 900, 600, 600]) == CGRect(x: 400, y: 200, width: 600, height: 600))
        #expect(place([-5000, -900, 600, 600]) == CGRect(x: 0, y: 0, width: 600, height: 600))
        // Too large, it shrinks to the screen. Too small, it grows to the smallest window.
        #expect(place([-50, -50, 3000, 2000], on: [main]) == main)
        #expect(place([10, 10, 100, 100]) == CGRect(x: 10, y: 10, width: 480, height: 600))
        #expect(
            place([0, 0, 100, 100], on: [CGRect(x: 0, y: 0, width: 400, height: 300)])
                == CGRect(x: 0, y: 0, width: 400, height: 300)
        )
        // With no screen there is nothing to fit.
        #expect(place([5000, 900, 600, 600], on: []) == CGRect(x: 5000, y: 900, width: 600, height: 600))
        // A window that was never placed, and frames that are not frames, have no place.
        #expect(place(nil) == nil)
        #expect(place([1, 2, 3]) == nil)
        #expect(place([0, 0, 0, 600]) == nil)
        #expect(place([0, 0, 600, -1]) == nil)
        #expect(place([.nan, 0, 600, 600]) == nil)
        #expect(place([0, .infinity, 600, 600]) == nil)
    }
}
