import AppKit
import Carbon.HIToolbox
import Interface
import Testing

@testable import Browser

/// Window cases share the viewport suite, so every AppKit test in the target runs in one series.
extension ViewportTests {
    private func openPendingAuxiliaryTab(in browser: Browser) async throws
        -> (window: BrowserWindow, source: BrowserTab, child: BrowserTab)
    {
        let (window, source) = try openWindow(browser)
        await load("/launch", in: source)
        #expect(source.title == "blocked")
        let button = try #require(source.viewport.frameData?.focusTargets.first?.rects.first)
        try click(source.viewport, at: button)
        try await waitFor { TabPages.readPending && source.title == "opened" }
        try #require(browser.tabs.count == 2)
        let child = try #require(window.selectedTab)
        try #require(child !== source)
        #expect(source.viewport.isHidden && !child.viewport.isHidden)
        #expect(source.viewport.content.visibility.hidden)
        #expect(child.current?.absoluteString == "about:blank")
        #expect(child.addressText == "https://example.test/slow")
        #expect(!window.toolbar.reload.isEnabled)
        #expect(!child.canGoBack)
        return (window, source, child)
    }

    @Test func auxiliaryTabFollowsItsWindowAndKeepsItsOwnHistoryAndStorage() async throws {
        let browser = makeBrowser()
        defer {
            for tab in browser.tabs { tab.close() }
            TabPages.finishRead()
        }
        let (window, source, child) = try await openPendingAuxiliaryTab(in: browser)
        let console = try #require(await source.viewport.content.console)
        let other = try #require(browser.moveToNewWindow(child))
        #expect(window.selectedTab === source && other.selectedTab === child)

        // A failed replacement leaves the initial document available for another navigation.
        await source.viewport.evaluate("child.location = '/unreachable'", in: console)
        try await waitFor {
            if case .failed = child.load { return !TabPages.readPending }
            return false
        }
        #expect(child.addressText == "about:blank")
        await source.viewport.evaluate("child.location = '/receiver'", in: console)
        try await waitFor { child.current?.path == "/receiver" }
        #expect(child.title == "id=shared first 1 https://example.test/launch")
        #expect(child.addressText == child.current?.absoluteString)
        #expect(other.toolbar.reload.isEnabled)
        #expect(!child.canGoBack)
        try await waitFor { source.title == "received/first" }

        let copy = other.duplicate(child)
        await copy.loading?.value
        #expect(copy.title == "independent/second")
        #expect(!copy.canGoBack)
        await source.viewport.evaluate("child.postMessage('finish', '*')", in: console)
        try await waitFor { child.host == nil }
        #expect(other.selectedTab === copy)
        await source.viewport.evaluate("document.title = String(child.closed)", in: console)
        #expect(source.title == "true")
    }

    @Test func auxiliaryNavigationPreservesAnAddressDraftAndItsFocus() async throws {
        let browser = makeBrowser()
        defer {
            for tab in browser.tabs { tab.close() }
            TabPages.finishRead()
        }
        let (window, source, child) = try await openPendingAuxiliaryTab(in: browser)
        let console = try #require(await source.viewport.content.console)
        let draft = "unfinished"
        let editor = try typeAddress(draft, in: window)
        try #require(child.addressText == draft)
        await source.viewport.evaluate("child.location = '/receiver'", in: console)
        try await waitFor { child.current?.path == "/receiver" }
        #expect(child.addressText == draft)
        #expect(window.address.displayedText == draft)
        #expect(window.window?.firstResponder === editor)
    }

    @Test func auxiliaryNavigationUsesTheCommittedHistoryBeforeTheWindowCatchesUp() async throws {
        let browser = makeBrowser()
        defer {
            for tab in browser.tabs { tab.close() }
            TabPages.finishRead()
        }
        let (_, source, child) = try await openPendingAuxiliaryTab(in: browser)
        let console = try #require(await source.viewport.content.console)
        // The opener can hear from a document after it commits on the document
        // executor and before the window receives that navigation's result.
        let first = try #require(URL(string: "https://example.test/start"))
        _ = try await child.viewport.content.navigate(to: first, context: child.context)
        await source.viewport.evaluate("child.location = '/two'", in: console)
        try await waitFor { child.current?.path == "/two" }
        child.previous()
        await child.loading?.value
        #expect(child.current == first)
    }

    @Test func closingAnAuxiliaryTabCancelsItsPendingRequest() async throws {
        let browser = makeBrowser()
        defer {
            for tab in browser.tabs { tab.close() }
            TabPages.finishRead()
        }
        let (window, source, child) = try await openPendingAuxiliaryTab(in: browser)
        child.close()
        try await waitFor { !TabPages.readPending }
        #expect(window.selectedTab === source)
        let console = try #require(await source.viewport.content.console)
        await source.viewport.evaluate("document.title = String(child.closed)", in: console)
        #expect(source.title == "true")
    }

    @Test func pendingModuleCanPaintWithoutCommittingHistoryOrAcceptingInput() async throws {
        let browser = makeBrowser()
        defer {
            TabPages.finishRead()
            for tab in browser.tabs { tab.close() }
        }
        let (_, tab) = try openWindow(browser)
        let start = tab.current
        tab.open(try #require(URL(string: "https://example.test/pending-module")))
        try await waitFor { TabPages.readPending && !tab.viewport.isHidden }
        #expect(tab.viewport.hasLoadingPreview)
        #expect(tab.load == .loading)
        #expect(tab.current == start)
        #expect(tab.viewport.frameData == nil)
        #expect(tab.viewport.pageTasks == nil)
        #expect(tab.console == nil)

        let next = try #require(URL(string: "https://example.test/control"))
        tab.open(next)
        #expect(tab.viewport.isHidden)
        #expect(!tab.viewport.hasLoadingPreview)
        await settle(tab)
        #expect(tab.current == next)
        #expect(tab.title == "Control")
        #expect(tab.viewport.frameData != nil)
        try await waitFor { !TabPages.readPending }
        tab.previous()
        #expect(tab.current == start)
    }

    @Test(arguments: [false, true])
    func muteButtonTracksTheOwningDocumentWithoutSelectingItsTab(pinned: Bool) async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        await load("/control", in: tab)
        let document = try #require(tab.viewport.frameData?.documentID)
        let front = window.openTab(beside: tab)
        let strip = window.tabStrip
        let item = try #require(strip.item(for: tab.id))
        if pinned {
            let pin = try #require(item.accessibilityCustomActions()?.first { $0.name == "Pin" })
            try #require(pin.handler?() == true)
        }
        #expect(item.isPinned == pinned)
        #expect(item.accessibilityChildren()?.isEmpty == true)

        func wait(for state: TabAudio) async throws {
            let end = ContinuousClock.now.advanced(by: .seconds(2))
            while tab.audio != state && ContinuousClock.now < end { await Task.yield() }
            try #require(tab.audio == state)
        }
        // Exercise a real document's mute setting without starting a system audio device.
        await tab.viewport.content.toggleAudioMute(for: document)
        try await wait(for: .muted)
        let button = try #require(item.accessibilityChildren()?.first as? NSView)
        #expect(button.accessibilityLabel() == "Unmute Tab")
        strip.layoutSubtreeIfNeeded()
        let center = CGPoint(x: button.bounds.midX, y: button.bounds.midY)
        #expect(strip.hitTest(button.convert(center, to: strip.superview)) === button)
        button.mouseDown(with: try mouseEvent(.leftMouseDown, in: button, at: center))
        button.mouseUp(with: try mouseEvent(.leftMouseUp, in: button, at: center))
        try await wait(for: .silent)
        #expect(window.selectedTab === front)
        #expect(item.accessibilityChildren()?.isEmpty == true)

        await tab.viewport.content.toggleAudioMute(for: document)
        try await wait(for: .muted)
        await load("/start", in: tab)
        #expect(tab.audio == .silent)
    }

    @Test func loadingTabRevealsItsPageIconOrRestoresItsLetter() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let item = try #require(window.tabStrip.item(for: tab.id))
        tab.open(try #require(URL(string: "https://example.test/marked")))
        #expect(item.isLoading)
        let progress = item.accessibilityChildren()?.first as? NSView
        #expect(progress?.accessibilityValue() as? Double == 0)
        #expect(progress?.accessibilityRole() == .progressIndicator)
        #expect(progress?.accessibilityLabel() == "Loading")
        #expect(progress?.accessibilityIdentifier() == "tab-1.progress")
        await settle(tab)
        #expect(!item.isLoading)
        try await waitFor { tab.icon != nil }
        guard case .image(let image) = item.leading else {
            Issue.record("Expected the declared image after navigation")
            return
        }
        #expect(image.size.width == 2)
        window.bookmarkThisPage(nil)
        window.pinToFavorites(nil)
        await load("/control", in: tab)
        #expect(item.leading == .letter("Control", TabStripView.hue(for: "Control")))
        #expect(window.bookmarks.bar.items.first?.view.button.leading == .image(image))
        #expect(window.bookmarks.panel.tree.nodes.first?.leading == .image(image))
        let start = window.openTab(beside: tab)
        let page = try #require(window.content(of: start) as? StartPage)
        #expect(page.tiles.first?.icon === image)
        let suggestions = window.address.suggestions
        suggestions.update(for: "Marked", under: window.address)
        guard let index = suggestions.rows.firstIndex(where: { $0.kind == .bookmark }),
            case .row(let row) = suggestions.list.items[index]
        else {
            Issue.record("Expected a bookmark suggestion")
            return
        }
        #expect(row.leading == .image(image))
        suggestions.close()
    }

    @Test func aPendingIconDoesNotHoldNavigationAndFollowsLinkChanges() async throws {
        let browser = makeBrowser()
        defer {
            TabPages.finishRead()
            for tab in browser.tabs { tab.close() }
        }
        let tab = browser.openTab()
        let url = try #require(URL(string: "https://icons.test/delayed-mark"))
        tab.open(url)
        try await waitFor { TabPages.readPending && tab.current == url }
        #expect(tab.title == "Ready")
        #expect(tab.icon == nil)

        let content = tab.viewport.content
        let feed = await content.console
        let console = try #require(feed)
        _ = try await content.evaluateConsole("document.querySelector('link').remove()", in: console)
        try await waitFor { tab.icon != nil && !TabPages.readPending }
        let image = try #require(tab.icon)
        #expect(!TabPages.readPending)
        #expect(browser.icons[url] === image)

        func resize(to width: CGFloat) async throws {
            let request = FrameRequest(size: CGSize(width: width, height: 100), scale: 1, scroll: 0)
            _ = try await content.frame(for: request, target: nil)
        }
        try await resize(to: 400)
        _ = try await content.evaluateConsole(
            """
            const link = document.createElement('link')
            link.rel = 'icon'
            link.href = '/slow'
            link.media = '(max-width: 200px)'
            document.head.appendChild(link)
            """,
            in: console
        )
        try await resize(to: 360)
        try await waitFor { tab.icon == nil }
        #expect(!TabPages.readPending)
        try await resize(to: 180)
        try await waitFor { TabPages.readPending }
        await load("/control", in: tab)
        try await waitFor { !TabPages.readPending }
        #expect(tab.icon == nil)
    }

    /// A window whose selected tab has a focused button on its page.
    private func windowWithAFocusedControl(
        in browser: Browser
    ) async throws -> (window: BrowserWindow, tab: BrowserTab, control: ObjectIdentifier) {
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        await load("/control", in: tab)
        tab.viewport.moveFocus(.forward)
        await settle(tab)
        let control = try #require(tab.viewport.frameData?.focusTargets.first?.id)
        #expect(tab.viewport.focusedTargetID == control)
        #expect(window.window?.firstResponder === tab.viewport)
        return (window, tab, control)
    }

    @Test func navigationInABackgroundTabLeavesTheSelectedTabAndTheWindowAlone() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, front, control) = try await windowWithAFocusedControl(in: browser)
        front.addressText = "draft"
        #expect(window.address.text == "draft")

        let behind = window.openTab(beside: front, selected: false)
        #expect(window.strip.selected == front.id)
        #expect(behind.viewport.isHidden)
        // A direct load, then the page's own script navigation, then a reload.
        await load("/redirect", in: behind)
        #expect(behind.current?.path == "/next")
        behind.reload()
        await settle(behind)
        #expect(behind.title == "answer=kept")
        #expect(behind.focus == .page)
        #expect(behind.viewport.bounds.width == front.viewport.bounds.width)
        #expect(behind.viewport.frameData?.request.size == front.viewport.frameData?.request.size)
        #expect(try #require(behind.viewport.frameData?.request.size.width) > 0)

        await settle(front)
        #expect(window.window?.firstResponder === front.viewport)
        #expect(window.address.text == "draft")
        #expect(window.window?.title == "Control")
        #expect(front.title == "Control")
        #expect(front.viewport.focusedTargetID == control)
        #expect(window.tabStrip.titles == ["Control", "answer=kept"])
    }

    @Test func onlyTheSelectedTabMayMoveFocusToTheAddressFieldOrRejectInputAloud() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, front, control) = try await windowWithAFocusedControl(in: browser)
        var rejections = 0
        window.onRejectedInput = { rejections += 1 }
        let behind = window.openTab(beside: front, selected: false)
        await load("/next", in: behind)

        // The page has nothing to focus, so keyboard focus leaves it.
        behind.viewport.moveFocus(.forward)
        behind.addressText = "telnet://example.test/"
        behind.go()
        await settle(behind)
        #expect(behind.focus == .address)
        #expect(behind.current?.path == "/next")
        #expect(rejections == 0)
        #expect(window.window?.firstResponder === front.viewport)
        #expect(front.viewport.focusedTargetID == control)

        front.addressText = "telnet://example.test/"
        front.go()
        #expect(rejections == 1)
        front.viewport.moveFocus(.forward)
        #expect(window.window?.firstResponder is NSTextView)
    }

    @Test func localFileURLsOpenFromAddressBarAndLinksAndAreBookmarkable() async throws {
        let file = FileManager.default.temporaryDirectory
            .appending(path: "\(UUID().uuidString).html")
        let linked = FileManager.default.temporaryDirectory
            .appending(path: "\(UUID().uuidString).html")
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: linked)
        }
        try "<title>Local Note</title><p>Hello</p>".write(to: file, atomically: true, encoding: .utf8)
        try "<title>Linked Note</title><p>World</p>".write(to: linked, atomically: true, encoding: .utf8)

        let browser = makeBrowser()
        let window = BrowserWindow(
            browser: browser,
            session: TabPages.session(),
            profile: browser.profile
        )
        defer { window.close() }
        var rejections = 0
        window.onRejectedInput = { rejections += 1 }
        let tab = window.openTab()

        tab.addressText = file.absoluteString
        tab.go()
        await settle(tab)
        #expect(rejections == 0)
        #expect(tab.current?.standardizedFileURL == file.standardizedFileURL)
        #expect(tab.committedTitle == "Local Note")
        #expect(AddressField.site(of: file.absoluteString) == file.absoluteString)
        #expect(window.bookmarks.canBookmarkPage)
        window.bookmarks.bookmarkPage()
        let stored = try #require(browser.profile.bookmarks.value.ids(for: tab.current!).first)
        #expect(
            browser.profile.bookmarks.value.node(stored)?.url?.standardizedFileURL == file.standardizedFileURL
        )

        // Following a link from a local file to another local file succeeds.
        tab.viewport.onLink(linked, .currentTab, file)
        await settle(tab)
        #expect(rejections == 0)
        #expect(tab.current?.standardizedFileURL == linked.standardizedFileURL)
        #expect(tab.committedTitle == "Linked Note")

        // A network page cannot navigate to a local file URL.
        let webTab = window.openTab(beside: tab)
        await load("/next", in: webTab)
        webTab.viewport.onLink(file, .currentTab, URL(string: "https://example.test/next"))
        await settle(webTab)
        #expect(webTab.current?.absoluteString == "https://example.test/next")
        #expect(webTab.committedTitle != "Local Note")
    }

    @Test func documentVisibilityFollowsTabSelectionAndWindowOcclusion() async throws {
        let browser = makeBrowser()
        let controller = BrowserWindow(
            browser: browser,
            session: TabPages.session(),
            profile: browser.profile
        )
        defer { controller.close() }
        // Supply AppKit's occlusion states without ordering a window on screen.
        controller.occlusionState = .visible
        let first = controller.openTab()
        let second = controller.openTab(beside: first, selected: false)
        await load("/visibility", in: first)
        await load("/visibility", in: second)
        #expect(first.title == "visible")
        #expect(second.title == "hidden")

        // A visible window can lose keyboard focus without being occluded.
        let becameKey = Notification(name: NSWindow.didBecomeKeyNotification, object: controller.window)
        controller.windowDidBecomeKey(becameKey)
        #expect(first.viewport.content.visibility.focused)
        controller.windowDidResignKey(
            Notification(name: NSWindow.didResignKeyNotification, object: controller.window)
        )
        #expect(!first.viewport.content.visibility.focused)
        #expect(!first.viewport.content.visibility.hidden)
        controller.windowDidBecomeKey(becameKey)

        controller.select(second)
        #expect(!first.viewport.content.visibility.focused)
        controller.select(first)
        await settle(first)
        await settle(second)
        #expect(first.title == "visible/hidden/visible")
        #expect(second.title == "hidden/visible/hidden")

        controller.windowDidChangeOcclusionState(
            Notification(name: NSWindow.didChangeOcclusionStateNotification, object: controller.window)
        )
        await settle(first)
        #expect(first.title == "visible/hidden/visible/hidden")
        controller.occlusionState = .visible
        await settle(first)
        #expect(first.title == "visible/hidden/visible/hidden/visible")
        #expect(second.title == "hidden/visible/hidden")
    }

    @Test func pageFocusSurvivesSwitchingToAnotherTabAndBack() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, first, control) = try await windowWithAFocusedControl(in: browser)
        let second = window.openTab(beside: first)
        #expect(window.strip.selected == second.id)
        #expect(first.viewport.isHidden && !window.content(of: second).isHidden)
        #expect(first.viewport.focusOverlay.isHidden)
        #expect(window.window?.firstResponder is NSTextView)
        await load("/next", in: second)
        #expect(window.window?.firstResponder === second.viewport)

        window.select(first)
        await settle(first)
        #expect(second.viewport.isHidden && !first.viewport.isHidden)
        #expect(window.window?.firstResponder === first.viewport)
        #expect(first.viewport.focusedTargetID == control)
        #expect(first.title == "Control")
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = try keyEvent(" ", code: kVK_Space, type: type, in: window.window)
            if type == .keyDown {
                first.viewport.keyDown(with: event)
            } else {
                first.viewport.keyUp(with: event)
            }
            await settle(first)
        }
        #expect(first.title == "pressed")
    }

    @Test func eachTabKeepsItsOwnDraftAndFocusInTheSharedWindow() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        func type(_ text: String) throws {
            let editor = try #require(window.window?.firstResponder as? NSTextView)
            editor.insertText(text, replacementRange: editor.selectedRange())
        }
        try type("first draft")
        let second = window.openTab(beside: first)
        #expect(window.address.text == "")
        try type("second draft")
        #expect(first.addressText == "first draft")
        #expect(second.addressText == "second draft")
        window.showPreviousTab(nil)
        #expect(window.strip.selected == first.id)
        #expect(window.address.text == "first draft")
        #expect(window.window?.firstResponder is NSTextView)
        window.showNextTab(nil)
        #expect(window.address.text == "second draft")

        // Option-Command with the left and right arrows runs the same two commands.
        let items = try #require(
            MenuCommands.mainMenu().main.items.first { $0.title == "Window" }?.submenu?.items
        )
        let arrows = items.filter { $0.keyEquivalentModifierMask == [.command, .option] && $0.isHidden }
        #expect(
            arrows.map(\.keyEquivalent) == [
                String(UnicodeScalar(NSLeftArrowFunctionKey)!),
                String(UnicodeScalar(NSRightArrowFunctionKey)!),
            ]
        )
        #expect(
            arrows.map(\.action) == [
                #selector(BrowserWindow.showPreviousTab(_:)),
                #selector(BrowserWindow.showNextTab(_:)),
            ]
        )
        #expect(arrows.allSatisfy { $0.allowsKeyEquivalentWhenHidden && window.validateMenuItem($0) })

        // Focus the user moved by hand, as a click on the page does, returns with the tab.
        await load("/next", in: second)
        window.openLocation(nil)
        #expect(window.window?.firstResponder is NSTextView)
        #expect(window.window?.makeFirstResponder(second.viewport) == true)
        window.showPreviousTab(nil)
        #expect(window.window?.firstResponder is NSTextView)
        window.showNextTab(nil)
        #expect(window.window?.firstResponder === second.viewport)
    }

    enum AddressFocusDuringLoad: CaseIterable {
        case unchanged, editing, editingBeforeSwitch
    }

    @Test(arguments: AddressFocusDuringLoad.allCases)
    func aFinishedLoadRespectsAddressEditingThatStartedAfterCommit(
        _ focus: AddressFocusDuringLoad
    ) async throws {
        let browser = makeBrowser()
        defer {
            for tab in browser.tabs { tab.close() }
            TabPages.finishRead()
        }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let field = try #require(window.address.keyView as? NSTextField)
        let destination = "https://example.test/slow"
        let draft = "https://elsewhere.test/dr"
        #expect(tab.page == .start)

        window.openLocation(nil)
        window.address.text = destination
        window.address.onCommit()
        let timeout = ContinuousClock.now.advanced(by: .seconds(3))
        while !TabPages.readPending, ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(TabPages.readPending)
        #expect(tab.page == .start)
        #expect(tab.load == .loading)

        if focus != .unchanged {
            window.openLocation(nil)
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.insertText(draft, replacementRange: editor.selectedRange())
            #expect(tab.addressText == draft)
        }
        let otherTab = focus == .editingBeforeSwitch ? window.openTab(beside: tab) : nil
        let otherResponder = window.window?.firstResponder
        TabPages.finishRead()
        await settle(tab)
        #expect(tab.current?.absoluteString == destination)
        #expect(tab.page == nil)
        if let otherTab {
            #expect(window.selectedTab === otherTab)
            #expect(window.window?.firstResponder === otherResponder)
            window.select(tab)
        }

        if focus == .unchanged {
            #expect(window.window?.firstResponder === tab.viewport)
            #expect(window.address.text == destination)
        } else {
            #expect(window.address.text == draft)
            #expect(window.address.displayedText == draft)
            let editor = try #require(field.currentEditor() as? NSTextView)
            #expect(window.window?.firstResponder === editor)
            editor.insertText("aft", replacementRange: NSRange(location: draft.utf16.count, length: 0))
            #expect(tab.addressText == draft + "aft")
        }
    }

    @Test func closingATabKeepsTheWindowUntilItsLastTabCloses() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        await load("/start", in: first)
        let second = window.openTab(beside: first)
        await load("/next", in: second)
        window.closeTab(nil)
        #expect(browser.windows.count == 1)
        #expect(browser.tabs == [first])
        #expect(window.strip.selected == first.id)
        #expect(second.host == nil && second.viewport.superview == nil)
        #expect(!first.viewport.isHidden)
        #expect(window.window?.title == "First")
        #expect(window.address.text == "https://example.test/start")
        #expect(window.window?.firstResponder === first.viewport)
        window.closeTab(nil)
        #expect(browser.windows.isEmpty)
        #expect(window.window?.isVisible == false)
        await first.viewport.drawing?.value
        #expect(first.viewport.frameData == nil)
    }

    @Test func aNewWindowHasItsOwnStripAndTab() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let first = browser.openTab()
        browser.newBrowserWindow(nil)
        #expect(browser.windows.count == 2)
        let added = try #require(browser.windows.last)
        #expect(added !== first.host)
        #expect(added.window !== first.viewport.window)
        #expect(added.strip.tabs.count == 1)
        #expect(added.strip.selected != first.id)
        #expect(browser.tabs.count == 2)
        // A link opened from a tab stays in that tab's window.
        #expect(browser.openTab(beside: first, selected: false).host === first.host)
    }

    @Test func movingTheSelectedTabReordersTheStripAndStopsAtItsEnds() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        let second = window.openTab(beside: first, selected: false)
        let third = window.openTab(beside: second, selected: false)
        func enabled(_ action: Selector) -> Bool {
            window.validateMenuItem(NSMenuItem(title: "", action: action, keyEquivalent: ""))
        }
        #expect(!enabled(#selector(BrowserWindow.moveTabLeft(_:))))
        window.moveTabLeft(nil)
        #expect(window.strip.tabs.map(\.id) == [first.id, second.id, third.id])
        window.moveTabRight(nil)
        #expect(window.strip.tabs.map(\.id) == [second.id, first.id, third.id])
        window.moveTabRight(nil)
        #expect(window.strip.tabs.map(\.id) == [second.id, third.id, first.id])
        #expect(!enabled(#selector(BrowserWindow.moveTabRight(_:))))
        #expect(enabled(#selector(BrowserWindow.moveTabLeft(_:))))
        window.moveTabLeft(nil)
        #expect(window.strip.tabs.map(\.id) == [second.id, first.id, third.id])
        #expect(window.strip.selected == first.id)
        #expect(window.tabStrip.tabIDs == [second.id, first.id, third.id])
        #expect(window.tabStrip.selected == first.id)
    }

    @Test func aTabMovedToAnotherWindowKeepsItsPageHistoryAndFocus() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (source, tab, control) = try await windowWithAFocusedControl(in: browser)
        let stays = source.openTab(beside: tab, selected: false)
        let viewport = tab.viewport
        let target = browser.openWindow()

        target.adopt(source.detach(tab), at: 0, select: true)
        await settle(tab)
        #expect(source.strip.tabs.map(\.id) == [stays.id])
        #expect(source.strip.selected == stays.id)
        #expect(!source.content(of: stays).isHidden)
        #expect(target.strip.tabs.first?.id == tab.id)
        #expect(target.strip.selected == tab.id)
        #expect(tab.host === target)
        #expect(tab.viewport === viewport)
        #expect(viewport.window === target.window)
        #expect(!viewport.isHidden)
        #expect(target.window?.firstResponder === viewport)
        #expect(target.window?.title == "Control")
        #expect(target.address.text == "https://example.test/control")
        #expect(tab.title == "Control")
        #expect(tab.current?.path == "/control")
        #expect(viewport.focusedTargetID == control)

        // The Window menu command does the same into a window of its own.
        await load("/next", in: tab)
        #expect(tab.canGoBack)
        target.moveTabToNewBrowserWindow(nil)
        let own = try #require(tab.host as? BrowserWindow)
        #expect(own !== target && own !== source)
        #expect(browser.windows.count == 3)
        #expect(own.strip.tabs.map(\.id) == [tab.id])
        #expect(tab.viewport === viewport)
        #expect(tab.current?.path == "/next")
        #expect(tab.canGoBack)
        #expect(tab.title == "missing")
    }

    @Test func windowCommandsUseActionsThatOnlyTheShellAnswers() {
        _ = NSApplication.shared
        for command in BrowserWindow.commands + BrowserWindow.videoCommands + BrowserWindow.tabGroupCommands
            + BrowserWindow.zoomCommands
        {
            guard let action = command.action else { continue }
            #expect(BrowserWindow.instancesRespond(to: action), "\(action)")
            #expect(!NSWindow.instancesRespond(to: action), "\(action)")
            #expect(!NSTextView.instancesRespond(to: action), "\(action)")
        }
        for command in Browser.commands {
            guard let action = command.action else { continue }
            #expect(Browser.instancesRespond(to: action), "\(action)")
            #expect(!NSWindow.instancesRespond(to: action), "\(action)")
            #expect(!NSApplication.instancesRespond(to: action), "\(action)")
        }
        let menus = MenuCommands.mainMenu()
        #expect(
            menus.main.items.map(\.title) == [
                "Browser", "File", "Edit", "View", "Go", "History", "Bookmarks", "Tab", "Window",
            ]
        )
        let keys = menus.main.items.flatMap { $0.submenu?.items ?? [] }
            .filter { !$0.keyEquivalent.isEmpty }
            .map { "\($0.keyEquivalentModifierMask.rawValue):\($0.keyEquivalent)" }
        #expect(Set(keys).count == keys.count)

        let goItems = menus.main.items.first { $0.title == "Go" }?.submenu?.items ?? []
        let backItems = goItems.filter { $0.action == #selector(BrowserWindow.goBack(_:)) }
        let forwardItems = goItems.filter { $0.action == #selector(BrowserWindow.goForward(_:)) }
        #expect(backItems.count == 1 && forwardItems.count == 1)
        #expect(
            !backItems[0].isHidden
                && backItems[0].keyEquivalent == String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        )
        #expect(backItems[0].keyEquivalentModifierMask == .command)
        #expect(
            !forwardItems[0].isHidden
                && forwardItems[0].keyEquivalent == String(UnicodeScalar(NSRightArrowFunctionKey)!)
        )
        #expect(forwardItems[0].keyEquivalentModifierMask == .command)
    }

    @Test func commandArrowsMoveTheCaretInTextFieldsAndNavigateBackOrForwardOtherwise() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab) = try openWindow(browser)
        let host = try #require(window.window as? ChromeWindow)
        #expect(window.toolbar.back.accessibilityHelp() == "⌘←")
        #expect(window.toolbar.forward.accessibilityHelp() == "⌘→")

        await load("/start", in: tab)
        await load("/text-field", in: tab)
        await load("/next", in: tab)
        tab.previous()
        await settle(tab)
        try #require(tab.current?.path == "/text-field")
        try #require(tab.canGoBack && tab.canGoForward)

        let arrowMods: NSEvent.ModifierFlags = [.command, .numericPad, .function]
        let cmdLeft = try keyEvent(
            String(UnicodeScalar(NSLeftArrowFunctionKey)!),
            code: kVK_LeftArrow,
            modifiers: arrowMods,
            in: host
        )
        let cmdRight = try keyEvent(
            String(UnicodeScalar(NSRightArrowFunctionKey)!),
            code: kVK_RightArrow,
            modifiers: arrowMods,
            in: host
        )

        // Native address bar keeps ⌘← / ⌘→ for line-start / line-end caret movement.
        window.openLocation(nil)
        let editor = try #require(host.firstResponder as? NSTextView)
        let length = (editor.string as NSString).length
        try #require(length > 2)
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        #expect(host.performKeyEquivalent(with: cmdLeft))
        #expect(editor.selectedRange() == NSRange(location: 0, length: 0))
        #expect(tab.current?.path == "/text-field")
        #expect(host.performKeyEquivalent(with: cmdRight))
        #expect(editor.selectedRange() == NSRange(location: length, length: 0))
        #expect(tab.current?.path == "/text-field")

        // A focused HTML text control also keeps ⌘← / ⌘→ for caret movement.
        let fieldRect = try #require(tab.viewport.frameData?.focusTargets.first?.rects.first)
        try click(tab.viewport, at: fieldRect)
        await settle(tab)
        try #require(host.firstResponder === tab.viewport)
        try #require(tab.viewport.focusedTextControl != nil)
        #expect(host.performKeyEquivalent(with: cmdLeft))
        await settle(tab)
        #expect(tab.viewport.selectedRange() == NSRange(location: 0, length: 0))
        #expect(tab.current?.path == "/text-field")
        #expect(host.performKeyEquivalent(with: cmdRight))
        await settle(tab)
        #expect(tab.viewport.selectedRange() == NSRange(location: "alpha beta".utf16.count, length: 0))
        #expect(tab.current?.path == "/text-field")

        // With no text field focused, the window declines ⌘← / ⌘→ and the Go menu runs Back/Forward.
        let goMenu = try #require(MenuCommands.mainMenu().main.item(withTitle: "Go")?.submenu)
        for item in goMenu.items { item.target = window }
        let blur = try #require(await tab.viewport.content.console)
        await tab.viewport.evaluate("document.activeElement.blur()", in: blur)
        await settle(tab)
        try #require(tab.viewport.focusedTextControl == nil)
        #expect(!host.performKeyEquivalent(with: cmdLeft))
        #expect(goMenu.performKeyEquivalent(with: cmdLeft))
        await settle(tab)
        #expect(tab.current?.path == "/start")

        #expect(!host.performKeyEquivalent(with: cmdRight))
        #expect(goMenu.performKeyEquivalent(with: cmdRight))
        await settle(tab)
        #expect(tab.current?.path == "/text-field")
    }
}

extension ViewportTests {
    @Test func theAccessibilityTreeNamesEveryShellControlInReadingOrder() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        first.addressText = "https://example.test/start"
        first.go()
        await first.loading?.value
        let second = window.openTab(beside: first)
        second.addressText = "draft"

        let root = try #require(window.window?.contentView)
        let regions = regions(in: root)
        #expect(
            regions.map { seen($0).identifier } == [
                "tab-strip", "toolbar", "page-container",
            ]
        )
        let strip = regions[0]
        let toolbar = regions[1]
        #expect(seen(regions[2]) == Seen(identifier: "page-container", role: .group, label: "Page"))

        let stripItems = children(of: strip)
        #expect(
            stripItems.map(seen) == [
                Seen(identifier: "tab-1", role: .radioButton, label: "First"),
                Seen(identifier: "tab-2", role: .radioButton, label: "New Tab"),
                Seen(identifier: "new-tab", role: .button, label: "New Tab"),
                Seen(identifier: "tab-search", role: .button, label: "Search Tabs"),
            ]
        )
        let tabItems = stripItems.prefix(2).compactMap { $0 as? NSAccessibilityProtocol }
        // A tab speaks for its tile and title, and the field is listed once, as its text field.
        #expect(stripItems.prefix(2).allSatisfy { children(of: $0).isEmpty })
        #expect(window.address.keyView.accessibilityIdentifier().isEmpty)
        #expect(tabItems.map { $0.accessibilitySubrole() } == [.tabButtonSubrole, .tabButtonSubrole])
        #expect(tabItems.map { $0.accessibilityValue() as? Int } == [0, 1])
        #expect(tabItems.map { $0.isAccessibilitySelected() } == [false, true])
        #expect(window.tabStrip.accessibilitySelectedChildren()?.first as? NSObject === stripItems[1])
        #expect((strip as? NSAccessibilityProtocol)?.accessibilityValue() as? String == "New Tab")

        #expect(
            children(of: toolbar).map(seen) == [
                Seen(identifier: "back", role: .button, label: "Back"),
                Seen(identifier: "forward", role: .button, label: "Forward"),
                Seen(identifier: "reload", role: .button, label: "Reload"),
                Seen(identifier: "address-bar", role: .group, label: "Address bar"),
                Seen(identifier: "downloads", role: .button, label: "Downloads"),
                Seen(identifier: "bookmarks-panel-toggle", role: .button, label: "Bookmarks Panel"),
                Seen(identifier: "menu", role: .menuButton, label: "Menu"),
            ]
        )
        let enabled = children(of: toolbar).map { ($0 as? NSAccessibilityProtocol)?.isAccessibilityEnabled() }
        #expect(enabled == [false, false, true, true, true, true, true])
        #expect(window.toolbar.reload.accessibilityHelp() == "⌘R")
        #expect(window.toolbar.more.accessibilityPerformShowMenu())
        #expect(window.toolbar.more.accessibilityShownMenu() != nil)
        KitMenu.dismiss()
        #expect(window.toolbar.more.accessibilityShownMenu() == nil)
        let bar = children(of: toolbar)[3]
        #expect(
            children(of: bar).map(seen) == [
                Seen(identifier: "address-field", role: .textField, label: "Address"),
                Seen(identifier: "bookmark-star", role: .button, label: "Bookmark This Page"),
            ]
        )
        let field = children(of: bar)[0] as? NSAccessibilityProtocol
        #expect(field?.accessibilityValue() as? String == "draft")

        // Pressing a tab selects it, and its Close action closes it, with no pointer involved.
        #expect(tabItems[0].accessibilityPerformPress())
        #expect(window.strip.selected == first.id)
        #expect((strip as? NSAccessibilityProtocol)?.accessibilityValue() as? String == "First")
        #expect(window.tabStrip.accessibilitySelectedChildren()?.first as? NSObject === stripItems[0])
        #expect(field?.accessibilityValue() as? String == "https://example.test/start")

        // Its menu opens without a pointer too, once the request has returned: the commands a
        // right click on that tab offers.
        defer { KitMenu.dismiss() }
        #expect(tabItems[1].accessibilityPerformShowMenu())
        let menu = try await openedMenu()
        #expect(menu.automationIdentifier == "tab-menu")
        let titles = menu.elements.compactMap { element -> String? in
            guard case .item(let item) = element else { return nil }
            return item.title
        }
        #expect(titles == window.tabMenu(for: second.id).items.filter { !$0.isSeparatorItem }.map(\.title))
        #expect(titles.contains("Add to New Group"))
        KitMenu.dismiss()
        let close = try #require(tabItems[1].accessibilityCustomActions()?.first { $0.name == "Close" })
        #expect(close.handler?() == true)
        #expect(browser.tabs == [first])
        #expect(children(of: strip).map { seen($0).identifier } == ["tab-1", "new-tab", "tab-search"])
    }
}

extension ViewportTests {
    @Test func aPressSelectsATabAndAPressOnItsCloseMarkClosesItOnRelease() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        let second = window.openTab(beside: first)
        let strip = window.tabStrip
        let frame = try #require(strip.frame(of: first.id))
        #expect(
            strip.hitTest(strip.convert(CGPoint(x: frame.midX, y: frame.midY), to: strip.superview)) === strip
        )

        // The strip follows every press in a loop of its own, so what comes after the press is
        // handed to it here.
        var pending: [NSEvent] = []
        strip.nextPointerEvent = { pending.isEmpty ? nil : pending.removeFirst() }
        strip.mouseDown(
            with: try mouseEvent(.leftMouseDown, in: strip, at: CGPoint(x: frame.midX, y: frame.midY))
        )
        #expect(window.strip.selected == first.id)

        // The close mark sits at the trailing end of the selected tab.
        let mark = CGPoint(x: frame.maxX - 15, y: frame.midY)
        pending = [
            try mouseEvent(.leftMouseDragged, in: strip, at: mark),
            try mouseEvent(.leftMouseUp, in: strip, at: mark),
        ]
        strip.mouseDown(with: try mouseEvent(.leftMouseDown, in: strip, at: mark))
        #expect(pending.isEmpty)
        #expect(browser.tabs == [second])
        #expect(strip.tabIDs == [second.id])

        // A release away from the mark keeps the tab.
        let other = try #require(strip.frame(of: second.id))
        let away = CGPoint(x: other.midX, y: other.midY)
        let remaining = CGPoint(x: other.maxX - 15, y: other.midY)
        pending = [try mouseEvent(.leftMouseUp, in: strip, at: away)]
        strip.mouseDown(with: try mouseEvent(.leftMouseDown, in: strip, at: remaining))
        #expect(browser.tabs == [second])
    }

    @Test func theTabMenuActsOnTheTabItWasOpenedFor() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        let second = window.openTab(beside: first)
        #expect(window.tabMenu(for: nil).items.map(\.title) == ["New Tab"])
        let menu = window.tabMenu(for: first.id)
        #expect(
            menu.items.map(\.title) == [
                "New Tab", "", "Reload Tab", "Duplicate Tab", "Pin Tab", "", "Add to New Group",
                "Move Tab to New Window", "", "Split with Current Tab", "Split Right", "Split Below", "",
                "Close Tab", "Close Other Tabs",
            ]
        )
        #expect(window.strip.selected == second.id)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "Move Tab to New Window"))
        #expect(browser.windows.count == 2)
        #expect(first.host !== window && first.host != nil)
        let other = window.tabMenu(for: second.id)
        other.performActionForItem(at: other.indexOfItem(withTitle: "Close Tab"))
        #expect(browser.tabs == [first])
    }

    @Test func theSelectedTabHasTheQuieterInkWhileItsWindowIsNotMain() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let first = browser.openTab()
        let controller = try #require(first.host as? BrowserWindow)
        let second = controller.openTab(beside: first, selected: false)
        let other = browser.openWindow()
        let strip = controller.tabStrip
        let window = try #require(controller.window)
        let center = NotificationCenter.default
        let palette = strip.interfaceTheme.palette
        func ink(_ tab: BrowserTab) throws -> RGBA {
            var state = try #require(strip.item(for: tab.id)).state
            // The pointer may happen to rest on the strip while the test runs.
            state.interaction = []
            return TabItemStyle.resolve(state, strip.interfaceTheme).ink
        }

        center.post(name: NSWindow.didBecomeMainNotification, object: window)
        #expect(strip.isWindowActive)
        #expect(try ink(first) == palette.text && ink(second) == palette.text2)

        center.post(name: NSWindow.didResignMainNotification, object: window)
        #expect(!strip.isWindowActive)
        #expect(strip.item(for: first.id)?.state.isWindowActive == false)
        #expect(try ink(first) == palette.text2 && ink(second) == palette.text2)
        // A tab opened or selected meanwhile has the same look.
        let third = controller.openTab(beside: first)
        #expect(strip.item(for: third.id)?.state == TabItemState(isSelected: true, isWindowActive: false))
        #expect(try ink(third) == palette.text2)

        // Another window's status says nothing about this one.
        center.post(name: NSWindow.didBecomeMainNotification, object: other.window)
        #expect(!strip.isWindowActive)
        center.post(name: NSWindow.didBecomeMainNotification, object: window)
        #expect(strip.isWindowActive)
        #expect(try ink(third) == palette.text)
        // Losing the keyboard to a panel leaves the strip active: it follows main status only.
        center.post(name: NSWindow.didResignKeyNotification, object: window)
        #expect(strip.isWindowActive)
        #expect(try ink(third) == palette.text)
    }

    @Test func theStripSitsInTheMeasuredTitleBarOfAWindowTheSystemCannotMoveByItself() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let controller = try #require(tab.host as? BrowserWindow)
        let window = try #require(controller.window as? ChromeWindow)
        #expect(window.styleMask.contains(.fullSizeContentView))
        #expect(window.toolbarStyle == .unifiedCompact)
        #expect(!window.isMovable)
        #expect(window.titleVisibility == .hidden)
        #expect(window.tabbingMode == .disallowed)

        let content = try #require(window.contentView)
        content.layoutSubtreeIfNeeded()
        let expected = ChromeLayout.frames(
            size: content.bounds.size,
            stripHeight: window.frame.height - window.contentLayoutRect.height,
            leadingInset: window.leadingInset,
            position: .hidden,
            fullScreen: false
        )
        #expect(expected.strip.height > 0)
        #expect(expected.strip.minX > ChromeLayout.edgeInset)
        #expect(controller.tabStrip.frame == expected.strip)
        #expect(controller.toolbar.frame == expected.toolbar)
        #expect(tab.viewport.superview?.frame == expected.page)
        #expect(tab.viewport.frame.size == expected.page.size)

        // The system may report a taller minimum under the toolbar; it never reports a smaller one.
        #expect(window.minSize.width == 480 && window.minSize.height >= 600)
        let options = controller.window(window, willUseFullScreenPresentationOptions: [.fullScreen])
        #expect(options == [.fullScreen, .autoHideMenuBar, .autoHideToolbar])
    }

    @Test(
        arguments: [
            (nil, WindowChrome.DoubleClickAction.zoom),
            ("Maximize", .zoom),
            ("Minimize", .miniaturize),
            ("None", .none),
        ] as [(String?, WindowChrome.DoubleClickAction)]
    )
    func aDoubleClickOnEmptyChromeFollowsTheSystemSetting(
        preference: String?,
        action: WindowChrome.DoubleClickAction
    ) {
        #expect(WindowChrome.DoubleClickAction(preference: preference) == action)
    }
}
