import Foundation
import Profile
import Testing
import Workspace

@testable import Browser

struct SuggestionsTests {
    private typealias Tab = Suggestions.TabCandidate
    private typealias Mark = Suggestions.BookmarkCandidate

    private static func url(_ text: String) -> URL { URL(string: text)! }

    private static let search = AddressInput.Destination.search(url("https://search.example/find?q=grid"))

    @Test func ranksHostPrefixesFirstThenOpenTabsAboveBookmarksAndSearchLast() {
        let tab = Tab(
            id: TabID(),
            title: "Grid layout draft",
            url: Self.url("https://example.org/css/grid-layout")
        )
        let rows = Suggestions.rank(
            "grid",
            destination: Self.search,
            openTabs: [tab],
            bookmarks: [
                Mark(title: "Unrelated", url: Self.url("https://example.net/")),
                Mark(title: "Grid layout", url: Self.url("https://example.org/css/grid")),
                Mark(title: "Layouts", url: Self.url("https://grid.example/")),
            ]
        )
        #expect(rows.map(\.kind) == [.bookmark, .openTab, .bookmark, .search])
        #expect(rows.map(\.title) == ["Layouts", "Grid layout draft", "Grid layout", "grid"])
        #expect(rows[1].target == .tab(tab.id, url: tab.url))
        #expect(rows[3].target == Suggestion.Target.url(Self.url("https://search.example/find?q=grid")))
    }

    @Test func theTypedAddressComesFirstAndHidesTheSameBookmark() {
        let tab = Tab(id: TabID(), title: "Draft", url: Self.url("https://example.org/css/grid-layout"))
        let rows = Suggestions.rank(
            "example.org/css",
            destination: .web(Self.url("https://example.org/css")),
            openTabs: [tab],
            bookmarks: [
                Mark(title: "Style sheets", url: Self.url("HTTPS://Example.org/css")),
                Mark(title: "Selectors", url: Self.url("https://example.org/css/selectors")),
            ]
        )
        #expect(rows.map(\.kind) == [.typedAddress, .openTab, .bookmark])
        #expect(
            rows.map(\.target) == [
                .url(Self.url("https://example.org/css")), .tab(tab.id, url: tab.url),
                .url(Self.url("https://example.org/css/selectors")),
            ]
        )
    }

    @Test func typedFileAddressKeepsItsSchemeInSuggestions() {
        let fileURL = Self.url("file:///tmp/sample.html")
        let rows = Suggestions.rank(
            fileURL.absoluteString,
            destination: .web(fileURL),
            openTabs: [],
            bookmarks: []
        )
        #expect(rows.count == 1)
        #expect(rows[0].kind == .typedAddress)
        #expect(rows[0].title == "file:///tmp/sample.html")
        #expect(rows[0].detail == "file:///tmp/sample.html")
        #expect(rows[0].target == .url(fileURL))
    }

    @Test(arguments: [
        ("GUIDE", "User guide", "https://example.net/"),
        ("Docs.Example", "Home", "https://docs.example/"),
        ("/Reference/C", "Home", "https://example.net/reference/css"),
        ("example.org:8080/a", "Home", "https://example.org:8080/app"),
        ("a b", "Home", "https://example.net/a%20b"),
    ])
    func matchesTitleHostAndPathIgnoringCase(text: String, title: String, address: String) {
        let rows = Suggestions.rank(
            text,
            destination: .invalid,
            openTabs: [],
            bookmarks: [Mark(title: title, url: Self.url(address))]
        )
        #expect(rows.map(\.title) == [title])
    }

    @Test(arguments: [
        ("tracking", "https://example.org/page?ref=tracking"),
        ("part", "https://example.org/page#part"),
        ("https", "https://example.org/"),
    ])
    func ignoresTheQueryFragmentAndScheme(text: String, address: String) {
        let rows = Suggestions.rank(
            text,
            destination: .invalid,
            openTabs: [],
            bookmarks: [Mark(title: "Page", url: Self.url(address))]
        )
        #expect(rows.isEmpty)
    }

    /// A host prefix is recognised after a typed scheme and with or without `www.` on either side, so the
    /// bookmark outranks a tab that matches only by title.
    @Test(arguments: ["grid.ex", "https://grid.ex", "www.grid.example/do", "GRID.EXAMPLE/DOCS"])
    func hostPrefixesIgnoreATypedSchemeAndWWW(text: String) {
        let rows = Suggestions.rank(
            text,
            destination: .invalid,
            openTabs: [Tab(id: TabID(), title: text + " notes", url: Self.url("https://example.net/"))],
            bookmarks: [Mark(title: "Docs", url: Self.url("https://www.grid.example/docs"))]
        )
        #expect(rows.map(\.kind) == [.bookmark, .openTab])
    }

    @MainActor @Test func ranksHistoryByMatchThenRecencyWithoutRepeatingTabsBookmarksOrVisits() {
        let history = UserProfile().history
        let tab = Tab(id: TabID(), title: "Note A", url: Self.url("https://example.test/a"))
        let mark = Mark(title: "Note B", url: Self.url("https://example.test/b"))
        history.record(url: tab.url, title: "Note in tab")
        history.record(url: mark.url, title: "Note in bookmarks")
        history.record(url: Self.url("https://note.example/"), title: "Prefix")
        history.record(url: Self.url("https://example.test/c"), title: "Note C")
        history.record(url: Self.url("https://example.test/d"), title: "Note D")
        history.record(url: Self.url("https://example.test/c"), title: "Note C revised")
        let rows = Suggestions.rank(
            "note",
            destination: .invalid,
            openTabs: [tab],
            bookmarks: [mark],
            history: history.value.visits
        )
        #expect(rows.map(\.kind) == [.history, .openTab, .bookmark, .history, .history])
        #expect(rows.map(\.title) == ["Prefix", "Note A", "Note B", "Note C revised", "Note D"])
    }

    @Test func equalMatchesKeepTheirInputOrder() {
        let tabs = ["b", "a"].map {
            Tab(id: TabID(), title: "Note " + $0, url: Self.url("https://example.net/" + $0))
        }
        let marks = ["z", "x", "y"].map {
            Mark(title: "Note " + $0, url: Self.url("https://example.org/" + $0))
        }
        let rows = Suggestions.rank("note", destination: .invalid, openTabs: tabs, bookmarks: marks)
        #expect(rows.map(\.title) == ["Note b", "Note a", "Note z", "Note x", "Note y"])
    }

    @Test func eachPageIsSuggestedOnceAndAnOpenTabWinsOverItsBookmark() {
        let first = Tab(id: TabID(), title: "Notes", url: Self.url("https://example.org"))
        let typed = AddressInput.Destination.web(Self.url("https://example.org/"))
        let rows = Suggestions.rank(
            "example.org",
            destination: typed,
            openTabs: [first, Tab(id: TabID(), title: "Notes again", url: Self.url("https://EXAMPLE.org/"))],
            bookmarks: [
                Mark(title: "Notes", url: Self.url("https://example.org/")),
                Mark(title: "Archive", url: Self.url("https://example.org/archive")),
                Mark(title: "Archive copy", url: Self.url("https://example.org/archive")),
            ]
        )
        #expect(rows.map(\.kind) == [.typedAddress, .openTab, .bookmark])
        #expect(rows.map(\.title) == ["example.org", "Notes", "Archive"])
        #expect(rows[1].target == .tab(first.id, url: first.url))
    }

    @Test(arguments: [
        AddressInput.Destination.web(URL(string: "https://example.org/")!),
        .internal(.settings(.tabs)),
        .invalid,
    ])
    func onlyASearchDestinationAddsASearchRow(destination: AddressInput.Destination) {
        let rows = Suggestions.rank(
            "example",
            destination: destination,
            openTabs: [],
            bookmarks: [Mark(title: "Example", url: Self.url("https://example.net/"))]
        )
        #expect(!rows.contains { $0.kind == .search })
        #expect(rows.last?.title == "Example")
    }

    @Test func theSearchRowFollowsAllMatches() {
        let marks = (1...10).map { Mark(title: "Grid \($0)", url: Self.url("https://example.org/\($0)")) }
        let rows = Suggestions.rank("grid", destination: Self.search, openTabs: [], bookmarks: marks)
        #expect(rows.map(\.title) == marks.map(\.title) + ["grid"])
    }

    @Test(arguments: ["", "   ", "https://"])
    func textWithoutAQueryMatchesNothing(text: String) {
        let rows = Suggestions.rank(
            text,
            destination: .invalid,
            openTabs: [Tab(id: TabID(), title: "Home", url: Self.url("https://example.org/"))],
            bookmarks: [Mark(title: "Home", url: Self.url("https://example.net/"))]
        )
        #expect(rows.isEmpty)
    }

    @Test func rowsShowATitleAndTheAddressWithoutItsScheme() {
        let rows = Suggestions.rank(
            "  example ",
            destination: .search(Self.url("https://search.example/find?q=example")),
            openTabs: [Tab(id: TabID(), title: "", url: Self.url("https://example.org/"))],
            bookmarks: [Mark(title: "Guide", url: Self.url("http://example.net/guide/?page=2"))]
        )
        #expect(rows.map(\.title) == ["example.org", "Guide", "example"])
        #expect(rows.map(\.detail) == ["example.org", "example.net/guide/?page=2", "Search the web"])
        let typed = Suggestions.rank(
            "example.org",
            destination: .web(Self.url("https://example.org")),
            openTabs: [],
            bookmarks: []
        )
        #expect(
            typed == [
                Suggestion(
                    kind: .typedAddress,
                    title: "example.org",
                    detail: "https://example.org",
                    target: .url(Self.url("https://example.org"))
                )
            ]
        )
    }
}
