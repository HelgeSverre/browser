import AppKit
import Carbon.HIToolbox
import Testing

@testable import Browser

/// Window cases share the viewport suite, so every AppKit test in the target runs in one series.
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
        #expect(window.address.stringValue == "draft")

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
        #expect(window.address.stringValue == "draft")
        #expect(window.window?.title == "Control")
        #expect(front.title == "Control")
        #expect(front.viewport.focusedTargetID == control)
        #expect(window.tabStrip.items.map(\.title) == ["Control", "answer=kept"])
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
        behind.addressText = "ftp://example.test/file"
        behind.go()
        await settle(behind)
        #expect(behind.focus == .address)
        #expect(behind.current?.path == "/next")
        #expect(rejections == 0)
        #expect(window.window?.firstResponder === front.viewport)
        #expect(front.viewport.focusedTargetID == control)

        front.addressText = "ftp://example.test/file"
        front.go()
        #expect(rejections == 1)
        front.viewport.moveFocus(.forward)
        #expect(window.window?.firstResponder is NSTextView)
    }

    @Test func pageFocusSurvivesSwitchingToAnotherTabAndBack() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, first, control) = try await windowWithAFocusedControl(in: browser)
        let second = window.openTab(beside: first)
        #expect(window.strip.selected == second.id)
        #expect(first.viewport.isHidden && !second.viewport.isHidden)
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
            let event = try #require(
                NSEvent.keyEvent(
                    with: type,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: window.window?.windowNumber ?? 0,
                    context: nil,
                    characters: " ",
                    charactersIgnoringModifiers: " ",
                    isARepeat: false,
                    keyCode: UInt16(kVK_Space)
                )
            )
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
        #expect(window.address.stringValue == "")
        try type("second draft")
        #expect(first.addressText == "first draft")
        #expect(second.addressText == "second draft")
        window.showPreviousTab(nil)
        #expect(window.strip.selected == first.id)
        #expect(window.address.stringValue == "first draft")
        #expect(window.window?.firstResponder is NSTextView)
        window.showNextTab(nil)
        #expect(window.address.stringValue == "second draft")

        // Focus the user moved by hand, as a click on the page does, returns with the tab.
        #expect(window.window?.makeFirstResponder(second.viewport) == true)
        window.showPreviousTab(nil)
        #expect(window.window?.firstResponder is NSTextView)
        window.showNextTab(nil)
        #expect(window.window?.firstResponder === second.viewport)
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
        #expect(window.address.stringValue == "https://example.test/start")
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
        #expect(window.tabStrip.items.map(\.id) == [second.id, first.id, third.id])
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
        #expect(!stays.viewport.isHidden)
        #expect(target.strip.tabs.first?.id == tab.id)
        #expect(target.strip.selected == tab.id)
        #expect(tab.host === target)
        #expect(tab.viewport === viewport)
        #expect(viewport.window === target.window)
        #expect(!viewport.isHidden)
        #expect(target.window?.firstResponder === viewport)
        #expect(target.window?.title == "Control")
        #expect(target.address.stringValue == "https://example.test/control")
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
        for command in BrowserWindow.commands {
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
        #expect(menus.main.items.map(\.title) == ["Browser", "File", "Edit", "Go", "Window"])
        let keys = menus.main.items.flatMap { $0.submenu?.items ?? [] }
            .filter { !$0.keyEquivalent.isEmpty }
            .map { "\($0.keyEquivalentModifierMask.rawValue):\($0.keyEquivalent)" }
        #expect(Set(keys).count == keys.count)
    }
}
