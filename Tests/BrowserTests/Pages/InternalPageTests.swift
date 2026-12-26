import Foundation
import Testing

@testable import Browser

struct InternalPageTests {
    @Test(arguments: [
        (InternalPage.start, "about:start"),
        (.terminal, "about:terminal"),
        (.settings(.appearance), "about:settings/appearance"),
        (.settings(.tabs), "about:settings/tabs"),
        (.settings(.bookmarks), "about:settings/bookmarks"),
        (.settings(.search), "about:settings/search"),
        (.settings(.privacy), "about:settings/privacy"),
        (.settings(.history), "about:settings/history"),
        (.settings(.downloads), "about:settings/downloads"),
        (.settings(.advanced), "about:settings/advanced"),
    ])
    func eachPageHasOneAddressThatReadsBackAsThePage(page: InternalPage, address: String) throws {
        #expect(page.url.absoluteString == address)
        #expect(InternalPage(url: page.url) == page)
        #expect(InternalPage(url: try #require(URL(string: address))) == page)
    }

    @Test func everyPageIsListedOnce() {
        #expect(InternalPage.allCases.count == 2 + InternalPage.SettingsSection.allCases.count)
        #expect(Set(InternalPage.allCases.map(\.url)).count == InternalPage.allCases.count)
    }

    @Test(arguments: [
        ("about:settings", InternalPage.settings(.appearance)),
        ("ABOUT:Start", .start),
        ("ABOUT:Terminal", .terminal),
        ("About:Settings/Tabs", .settings(.tabs)),
    ])
    func readsTheBareSettingsAddressAndIgnoresCase(address: String, page: InternalPage) throws {
        #expect(InternalPage(url: try #require(URL(string: address))) == page)
    }

    @Test(arguments: [
        "about:blank",
        "about:settings/unknown",
        "about:start/appearance",
        "about:settings/tabs/extra",
        "about:settings#tabs",
        "https://example.org/start",
        "https://example.org/about:start",
        "file:///settings",
    ])
    func rejectsOtherAddresses(address: String) throws {
        #expect(InternalPage(url: try #require(URL(string: address))) == nil)
    }

    @Test func titlesNameThePageAndEachSettingsSection() {
        #expect(InternalPage.start.title == "New Tab")
        #expect(InternalPage.terminal.title == "Terminal")
        for section in InternalPage.SettingsSection.allCases {
            #expect(InternalPage.settings(section).title == "Settings")
        }
        #expect(
            InternalPage.SettingsSection.allCases.map(\.title) == [
                "Appearance", "Tabs", "Bookmarks", "Search", "Privacy", "Adblocker", "History", "Downloads",
                "Advanced",
            ]
        )
    }
}
