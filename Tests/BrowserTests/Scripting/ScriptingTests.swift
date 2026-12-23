import AppKit
import Automation
import Foundation
import Networking
import Profile
import Testing

@testable import Browser

extension ViewportTests {
    private func strings(_ list: NSAppleEventDescriptor) -> [String] {
        (0..<list.numberOfItems).compactMap { list.atIndex($0 + 1)?.stringValue }
    }

    @Test(arguments: [
        (
            PageExtraction.Content.links, nil as String?,
            [
                "https://example.test/start", "https://example.test/next#part",
                "mailto:a@example.test?subject=Hi", "mailto:b%2Bx@example.test,c@example.test",
                "tel:+47%20123;ext=9",
            ]
        ),
        (.webLinks, nil, ["https://example.test/start", "https://example.test/next#part"]),
        (.webLinks, "main", ["https://example.test/start"]),
        (.emailAddresses, nil, ["a@example.test", "b+x@example.test", "c@example.test"]),
        (.phoneNumbers, nil, ["+47 123"]),
        (
            .images, nil,
            ["logo", "back", "poster"].map { "https://example.test/\($0).png" }
        ),
        (.media, nil, ["https://example.test/clip.mp4"]),
    ])
    func extractingListsEachAddressOnceInPageOrder(
        content: PageExtraction.Content,
        selector: String?,
        expected: [String]
    ) async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (_, tab) = try openWindow(browser)
        await load("/addresses", in: tab)
        let extraction = PageExtraction(content: content, selector: selector)
        let value = try await browser.evaluate(extraction.source, in: ScriptTab(tab))
        #expect(strings(extraction.descriptor(for: value)) == expected)
    }

    @Test func extractingWithDetailsNamesEveryLinkAndReportsABadSelector() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (_, tab) = try openWindow(browser)
        await load("/addresses", in: tab)
        // The same address twice, once for the text and once for the image in the link.
        let extraction = PageExtraction(content: .webLinks, hasDetails: true)
        let list = extraction.descriptor(
            for: try await browser.evaluate(extraction.source, in: ScriptTab(tab))
        )
        let names = (1...3).map { list.atIndex($0)?.forKeyword(keyAEName)?.stringValue }
        #expect(names == ["Home", "Next", "Logo"])

        let text = PageExtraction(content: .text, selector: "nav")
        #expect(try await browser.evaluate(text.source, in: ScriptTab(tab)) == .string("Home Next"))

        let invalid = PageExtraction(content: .links, selector: "a[")
        await #expect(throws: ScriptFailure("SyntaxError: Invalid selector")) {
            try await browser.evaluate(invalid.source, in: ScriptTab(tab))
        }
    }

    @Test func aPromiseThatNeverSettlesLeavesThePageUsable() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (_, tab) = try openWindow(browser)
        await load("/addresses", in: tab)
        await #expect(throws: ScriptFailure.self) {
            try await browser.evaluate(
                "new Promise(() => {})",
                in: ScriptTab(tab),
                timeout: .milliseconds(20)
            )
        }
        #expect(try await browser.evaluate("1 + 1", in: ScriptTab(tab)) == .int(2))
    }

    @Test func pageValuesBecomeAppleScriptValues() throws {
        let value = JSONValue.object(["name": .string("x"), "list": .array([.int(1), .bool(true), .null])])
        let fields = try #require(NSAppleEventDescriptor.script(value).forKeyword(0x7573_7266))
        #expect(fields.numberOfItems == 4)
        #expect(fields.atIndex(1)?.stringValue == "list")
        let list = try #require(fields.atIndex(2))
        #expect(list.atIndex(1)?.int32Value == 1)
        #expect(list.atIndex(2)?.booleanValue == true)
        #expect(list.atIndex(3)?.typeCodeValue == 0x6D73_6E67)
        #expect(NSAppleEventDescriptor.script(.int(1 << 40)).doubleValue == 1_099_511_627_776)
    }

    @Test func scriptsRunJavaScriptOnlyWhileTheMenuItemIsChecked() throws {
        let browser = makeBrowser()
        let item = NSMenuItem(
            title: "",
            action: #selector(Browser.toggleJavaScriptFromAppleEvents(_:)),
            keyEquivalent: ""
        )
        #expect(browser.validateMenuItem(item) && item.state == .off)
        #expect(throws: ScriptFailure.self) { try browser.requireJavaScriptPermission() }
        browser.toggleJavaScriptFromAppleEvents(nil)
        #expect(browser.validateMenuItem(item) && item.state == .on)
        try browser.requireJavaScriptPermission()
    }

    @Test func scriptedTabsFollowTheStrip() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, first) = try openWindow(browser)
        let second = window.openTab(beside: first, selected: false)
        let scripted = try #require(window.window as? ChromeWindow)
        #expect(scripted.scriptTabs.map(\.tab.id) == [first.id, second.id])
        #expect(scripted.scriptTabs.map(\.index) == [1, 2])

        scripted.scriptActiveTabIndex = 2
        #expect(window.selectedTab === second)
        // An index without a tab changes nothing.
        scripted.scriptActiveTabIndex = 3
        #expect(scripted.scriptActiveTab?.tab === second)

        ScriptTab(second).isPinned = true
        #expect(scripted.scriptTabs.map(\.tab.id) == [second.id, first.id])
        ScriptTab(second).zoom = 500
        #expect(ScriptTab(second).zoom == 100)
        #expect(throws: ScriptFailure.self) { try ScriptTab(second).open("telnet://example.test") }
    }

    @Test func scriptedBookmarksSeparateLinksFromFolders() throws {
        let browser = makeBrowser()
        let bar = browser.scriptBookmarksBar
        let folder = Bookmark(folder: "Folder")
        let link = Bookmark(title: "Link", url: try #require(URL(string: "https://example.test/start")))
        try browser.profile.bookmarks.update {
            try $0.add(folder, to: bar.id, at: nil)
            try $0.add(link, to: bar.id, at: nil)
        }
        let item = try #require(bar.bookmarkItems.first)
        #expect(bar.bookmarkFolders.map(\.title) == ["Folder"])
        #expect(item.index == 2)
        item.address = "mailto:a@example.test"
        #expect(item.address == "https://example.test/start")
        item.address = "example.test/next"
        #expect(item.address == "https://example.test/next")

        let title = bar.title
        bar.title = "Renamed"
        #expect(bar.title == title)
        #expect(throws: ScriptFailure.self) { try bar.delete() }
        try item.delete()
        #expect(bar.bookmarkItems.isEmpty)
    }

    @Test func stoppingALoadKeepsThePageAndItsAddress() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (_, tab) = try openWindow(browser)
        await load("/start", in: tab)
        let address = tab.addressText
        tab.open(try #require(URL(string: "https://example.test/slow")))
        let loading = tab.loading
        #expect(tab.load == .loading)
        tab.stopLoading()
        await loading?.value
        #expect(tab.load == .idle)
        #expect(tab.addressText == address)
        #expect(tab.current?.path() == "/start")
    }
}
