import AppKit
import Testing
import Workspace

@testable import Browser

/// Reopen Closed Tab: the tab closed last comes back where it was.
extension ViewportTests {
    /// The File menu's item, validated and sent as AppKit does it. The answer is whether it ran.
    @discardableResult
    private func reopenClosedTab(in window: BrowserWindow) throws -> Bool {
        let menu = try #require(MenuCommands.mainMenu().main.item(withTitle: "File")?.submenu)
        let item = try #require(menu.item(withTitle: "Reopen Closed Tab"))
        #expect(item.keyEquivalent == "t" && item.keyEquivalentModifierMask == [.command, .shift])
        guard window.validateMenuItem(item), let action = item.action else { return false }
        return NSApplication.shared.sendAction(action, to: window, from: item)
    }

    @Test func aClosedTabComesBackInItsPlaceWithItsGroupAndItsAddress() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        // Nothing was closed yet, so the command is disabled.
        #expect(try !reopenClosedTab(in: window))
        let second = window.openTab(beside: first, selected: false)
        let third = window.openTab(beside: second, selected: false)
        await load("/next", in: second)
        let group = try #require(window.groupTabs([second.id, third.id], name: "Reading", color: .teal))
        let ids = [first.id, second.id, third.id]
        window.select(first)

        window.close(second)
        #expect(window.strip.tabs.map(\.id) == [ids[0], ids[2]])
        #expect(try reopenClosedTab(in: window))
        #expect(window.strip.tabs.map(\.id) == ids)
        #expect(window.strip.tabs[1].group == group)
        let reopened = try #require(window.tabs[ids[1]])
        #expect(reopened !== second)
        // It is selected and loads its address again.
        #expect(window.shown === reopened)
        #expect(reopened.addressText == "https://example.test/next")
        await settle(reopened)
        #expect(reopened.current?.path == "/next" && reopened.title == "missing")
        // The list is used up: a second use does nothing.
        #expect(try !reopenClosedTab(in: window))

        // Tabs come back last closed first. A pinned one is pinned again, and one whose group is
        // gone is loose.
        window.update { $0.pin(ids[0]) }
        window.close(try #require(window.tabs[ids[0]]))
        window.close(try #require(window.tabs[ids[2]]))
        window.update { $0.ungroup(group) }
        #expect(try reopenClosedTab(in: window))
        #expect(window.strip.tabs.map(\.id) == [ids[1], ids[2]])
        #expect(window.strip.tabs[1].group == nil)
        #expect(try reopenClosedTab(in: window))
        #expect(window.strip.tabs.map(\.id) == ids)
        #expect(window.strip.isPinned(ids[0]))
        // A tab that showed the start page comes back on the start page.
        #expect(window.tabs[ids[0]]?.page == .start)
    }

    @Test func aClosedPaneComesBackOnItsSideOfTheSplitAndCloseBothIsUndoneInTwoSteps() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        let second = window.openTab(beside: first, selected: false)
        let third = window.openTab(beside: second, selected: false)
        let ids = [first.id, second.id, third.id]
        window.update { strip in
            strip.split(ids[0], with: ids[1], axis: .stacked)
            strip.setSplitFraction(0.3, containing: ids[0])
        }
        func split() -> TabSplit? { window.strip.splits.first }

        // The top page is closed and comes back on top, with the share it had.
        window.close(first)
        #expect(split() == nil && window.strip.tabs.map(\.id) == [ids[1], ids[2]])
        #expect(try reopenClosedTab(in: window))
        #expect(window.strip.tabs.map(\.id) == ids)
        #expect(split()?.members == [ids[0], ids[1]])
        #expect(split()?.axis == .stacked && split()?.fraction == 0.3)
        #expect(window.shown === window.tabs[ids[0]] && window.companion === second)

        // Close Both, then one use for each page.
        #expect(window.run(.closeBoth, on: second))
        #expect(window.strip.tabs.map(\.id) == [ids[2]])
        #expect(try reopenClosedTab(in: window))
        #expect(split() == nil && window.strip.tabs.map(\.id) == [ids[1], ids[2]])
        #expect(try reopenClosedTab(in: window))
        #expect(window.strip.tabs.map(\.id) == ids)
        #expect(split()?.members == [ids[0], ids[1]] && split()?.fraction == 0.3)

        // A page whose partner has joined another split since comes back as a single tab.
        window.close(try #require(window.tabs[ids[0]]))
        window.update { $0.split(ids[1], with: ids[2], axis: .sideBySide) }
        #expect(try reopenClosedTab(in: window))
        #expect(window.strip.tabs.map(\.id) == ids)
        #expect(window.strip.splits.map(\.members) == [[ids[1], ids[2]]])
    }

    @Test func aTabWhoseWindowIsGoneReopensInTheWindowTheCommandWasUsedIn() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let kept = browser.openTab()
        let window = try #require(kept.host as? BrowserWindow)
        let other = browser.openWindow()
        let only = try #require(other.selectedTab)
        await load("/two", in: only)
        // Closing a window's last tab closes the window.
        other.close(only)
        #expect(browser.windows.count == 1)
        #expect(try reopenClosedTab(in: window))
        #expect(window.strip.tabs.map(\.id) == [only.id, kept.id])
        let reopened = try #require(window.tabs[only.id])
        await settle(reopened)
        #expect(reopened.current?.path == "/two")
    }

    @Test func aReopenedTabHasItsBackAndForwardListAgain() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let kept = browser.openTab()
        let window = try #require(kept.host as? BrowserWindow)
        let tab = window.openTab(beside: kept)
        await load("/next", in: tab)
        await load("/two", in: tab)
        await load("/start", in: tab)
        // It is closed one step back, so there is a page either way.
        tab.previous()
        await settle(tab)
        #expect(tab.current?.path == "/two" && tab.canGoBack && tab.canGoForward)

        window.close(tab)
        #expect(try reopenClosedTab(in: window))
        let reopened = try #require(window.tabs[tab.id])
        await settle(reopened)
        #expect(reopened.current?.path == "/two")
        #expect(reopened.canGoBack && reopened.canGoForward)
        #expect(window.toolbar.back.isEnabled && window.toolbar.forward.isEnabled)
        reopened.previous()
        await settle(reopened)
        #expect(reopened.current?.path == "/next" && reopened.canGoForward)
        reopened.next()
        await settle(reopened)
        reopened.next()
        await settle(reopened)
        #expect(reopened.current?.path == "/start" && !reopened.canGoForward)
    }
}
