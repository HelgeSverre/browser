import AppKit
import Profile
import Testing

@testable import Browser

/// A tree for the drop rules. The bar holds a link, a folder and a link; the folder holds a link and
/// a folder of one link; the other root holds one link.
struct DropTree {
    var tree = BookmarkTree()
    private var ids: [String: BookmarkID] = [:]

    init() throws {
        ids = ["bar": tree.bar, "other": tree.other]
        try add("First", to: "bar")
        try add("Folder", to: "bar", isFolder: true)
        try add("Inner", to: "Folder")
        try add("Nested", to: "Folder", isFolder: true)
        try add("Deep", to: "Nested")
        try add("Last", to: "bar")
        try add("Later", to: "other")
    }

    private mutating func add(_ title: String, to parent: String, isFolder: Bool = false) throws {
        let url = try #require(URL(string: "https://example.com/\(title)"))
        let node = isFolder ? Bookmark(folder: title) : Bookmark(title: title, url: url)
        ids[title] = node.id
        try tree.add(node, to: self[parent], at: nil)
    }

    subscript(name: String) -> BookmarkID { ids[name]! }
}

/// A place a piece is held at, and where the drop rules must put it.
struct Landing: Sendable, CustomTestStringConvertible {
    var x: CGFloat = 200
    var y: CGFloat = 0
    /// The bookmark that is moved; nil for a link that is new to the tree.
    var dragging: String?
    /// The folder that takes the piece; nil where the piece cannot go.
    var folder: String?
    var index = 0
    /// The centre of the line that marks the place; nil when the folder itself is marked.
    var line: CGFloat?
    var depth = 0

    var testDescription: String { "\(dragging ?? "a new link") at \(x), \(y)" }

    func expected(in made: DropTree) -> BookmarkDrop.Target? {
        folder.map {
            BookmarkDrop.Target(
                folder: made[$0],
                index: index,
                mark: line.map { .line(at: $0, depth: depth) } ?? .folder(made[$0])
            )
        }
    }
}

/// The bookmarks a test made, by title.
struct BookmarkIDs {
    let ids: [String: BookmarkID]

    subscript(title: String) -> BookmarkID { ids[title]! }
}

/// Bookmarks in a window.
extension ViewportTests {
    /// A bookmark of a test page.
    func link(_ title: String, _ path: String) throws -> Bookmark {
        Bookmark(title: title, url: try #require(URL(string: "https://example.test\(path)")))
    }

    /// A window whose bar holds two links and then a folder with two links and a folder of one, with
    /// the bookmarks at `position` when one is given.
    func windowWithBookmarks(
        in browser: Browser,
        position: Settings.BookmarksPosition? = .top
    ) throws -> (window: BrowserWindow, tab: BrowserTab, ids: BookmarkIDs) {
        var ids: [String: BookmarkID] = [:]
        try browser.profile.bookmarks.update { tree in
            func add(_ node: Bookmark, to parent: BookmarkID) throws {
                ids[node.title] = node.id
                try tree.add(node, to: parent, at: nil)
            }
            try add(link("Alpha", "/start"), to: tree.bar)
            try add(link("Beta", "/control"), to: tree.bar)
            try add(Bookmark(folder: "Reading"), to: tree.bar)
            let reading = try #require(ids["Reading"])
            try add(link("Gamma", "/next"), to: reading)
            try add(link("Delta", "/links"), to: reading)
            try add(Bookmark(folder: "Work"), to: reading)
            try add(link("Epsilon", "/actions"), to: try #require(ids["Work"]))
        }
        if let position { browser.profile.settings.update { $0.bookmarksPosition = position } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        return (window, tab, BookmarkIDs(ids: ids))
    }

    /// The titles in a folder of the browser's bookmarks.
    func titles(in folder: BookmarkID, of browser: Browser) -> [String] {
        browser.profile.bookmarks.value.children(of: folder).map(\.title)
    }

    /// The titles on the bookmarks bar.
    func barTitles(of browser: Browser) -> [String] {
        titles(in: browser.profile.bookmarks.value.bar, of: browser)
    }
}
