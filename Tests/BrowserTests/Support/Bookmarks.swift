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
