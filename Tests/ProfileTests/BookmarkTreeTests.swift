import Foundation
import Testing

@testable import Profile

@Suite struct BookmarkTreeTests {
    @Test func aNewTreeHasTwoEmptyFixedRoots() {
        let tree = BookmarkTree()
        #expect(tree.bar != tree.other)
        #expect(tree.node(tree.bar)?.title == "Bookmarks bar")
        #expect(tree.node(tree.other)?.title == "Other bookmarks")
        #expect(tree.children(of: tree.bar).isEmpty)
        #expect(tree.parent(of: tree.bar) == nil)
        #expect(tree.nodes.count == 2)
        #expect(BookmarkTree() == BookmarkTree())
    }

    @Test func addAppendsOrInsertsAtAClampedPosition() throws {
        var tree = BookmarkTree()
        let first = link("A")
        try tree.add(first, to: tree.bar, at: nil)
        try tree.add(link("B"), to: tree.bar, at: nil)
        try tree.add(link("C"), to: tree.bar, at: 0)
        try tree.add(link("D"), to: tree.bar, at: 99)
        try tree.add(link("E"), to: tree.bar, at: -3)
        #expect(titles(tree, in: tree.bar) == ["E", "C", "A", "B", "D"])
        #expect(tree.parent(of: first.id) == tree.bar)
        #expect(tree.node(first.id) == first)
    }

    @Test func addRejectsUnknownParentsLinksDuplicatesAndFilledFolders() throws {
        var tree = BookmarkTree()
        let existing = link("A")
        try tree.add(existing, to: tree.bar, at: nil)
        let stray = BookmarkID()
        let filled = Bookmark(title: "Filled", kind: .folder([existing.id]), added: day)
        #expect(throws: BookmarkTree.EditError.unknown(stray)) {
            try tree.add(link("B"), to: stray, at: nil)
        }
        #expect(throws: BookmarkTree.EditError.notFolder(existing.id)) {
            try tree.add(link("B"), to: existing.id, at: nil)
        }
        #expect(throws: BookmarkTree.EditError.duplicate(existing.id)) {
            try tree.add(existing, to: tree.other, at: nil)
        }
        #expect(throws: BookmarkTree.EditError.nonEmptyFolder(filled.id)) {
            try tree.add(filled, to: tree.other, at: nil)
        }
        #expect(tree.children(of: tree.other).isEmpty)
        #expect(tree.nodes.count == 3)
    }

    @Test func moveTakesTheIndexTheNodeEndsAt() throws {
        var tree = BookmarkTree()
        let work = folder("Work")
        let first = link("A")
        let last = link("C")
        for node in [work, first, link("B"), last] {
            try tree.add(node, to: tree.bar, at: nil)
        }
        try tree.move(last.id, to: work.id, at: 0)
        try tree.move(first.id, to: tree.bar, at: 2)
        #expect(titles(tree, in: tree.bar) == ["Work", "B", "A"])
        #expect(titles(tree, in: work.id) == ["C"])
        #expect(tree.parent(of: last.id) == work.id)
    }

    @Test func moveRejectsRootsAndTheNodesOwnSubtree() throws {
        var tree = BookmarkTree()
        let outer = folder("Outer")
        let inner = folder("Inner")
        let leaf = link("Leaf")
        try tree.add(outer, to: tree.bar, at: nil)
        try tree.add(inner, to: outer.id, at: nil)
        try tree.add(leaf, to: tree.bar, at: nil)
        #expect(throws: BookmarkTree.EditError.root(tree.bar)) {
            try tree.move(tree.bar, to: tree.other, at: 0)
        }
        #expect(throws: BookmarkTree.EditError.cycle) {
            try tree.move(outer.id, to: inner.id, at: 0)
        }
        #expect(throws: BookmarkTree.EditError.cycle) {
            try tree.move(outer.id, to: outer.id, at: 0)
        }
        #expect(throws: BookmarkTree.EditError.notFolder(leaf.id)) {
            try tree.move(inner.id, to: leaf.id, at: 0)
        }
        #expect(tree.parent(of: inner.id) == outer.id)
        #expect(titles(tree, in: tree.bar) == ["Outer", "Leaf"])
    }

    @Test func moveWithinParentStepsAndStopsAtEitherEnd() throws {
        var tree = BookmarkTree()
        let first = link("A")
        let middle = link("B")
        for node in [first, middle, link("C")] {
            try tree.add(node, to: tree.other, at: nil)
        }
        let up = tree.moveWithinParent(middle.id, by: -1)
        #expect(up)
        #expect(titles(tree, in: tree.other) == ["B", "A", "C"])
        let twoDown = tree.moveWithinParent(middle.id, by: 2)
        #expect(twoDown)
        #expect(titles(tree, in: tree.other) == ["A", "C", "B"])
        let refused = [
            tree.moveWithinParent(middle.id, by: 1),
            tree.moveWithinParent(first.id, by: -1),
            tree.moveWithinParent(first.id, by: .max),
            tree.moveWithinParent(first.id, by: 0),
            tree.moveWithinParent(tree.bar, by: 1),
        ]
        #expect(refused == [false, false, false, false, false])
        #expect(titles(tree, in: tree.other) == ["A", "C", "B"])
    }

    @Test func removeDropsTheWholeSubtreeButNeverARoot() throws {
        var tree = BookmarkTree()
        let outer = folder("Outer")
        let inner = folder("Inner")
        let deep = link("Deep")
        try tree.add(outer, to: tree.bar, at: nil)
        try tree.add(link("Kept"), to: tree.bar, at: nil)
        try tree.add(inner, to: outer.id, at: nil)
        try tree.add(deep, to: inner.id, at: nil)
        tree.remove(outer.id)
        tree.remove(tree.other)
        #expect(titles(tree, in: tree.bar) == ["Kept"])
        for id in [outer.id, inner.id, deep.id] {
            #expect(tree.node(id) == nil)
            #expect(tree.parent(of: id) == nil)
        }
        #expect(tree.node(tree.other) != nil)
        #expect(tree.nodes.count == 3)
    }

    @Test func renameAndSetURLEditOneNode() throws {
        var tree = BookmarkTree()
        let docs = link("A")
        let work = folder("Work")
        try tree.add(docs, to: tree.bar, at: nil)
        try tree.add(work, to: tree.bar, at: nil)
        let moved = URL(string: "https://example.net/docs")!
        tree.rename(docs.id, "Docs")
        try tree.setURL(docs.id, moved)
        #expect(tree.node(docs.id)?.title == "Docs")
        #expect(tree.node(docs.id)?.url == moved)
        #expect(throws: BookmarkTree.EditError.notLink(work.id)) {
            try tree.setURL(work.id, moved)
        }
        let stray = BookmarkID()
        #expect(throws: BookmarkTree.EditError.unknown(stray)) {
            try tree.setURL(stray, moved)
        }
    }

    @Test func idsForAURLListEveryMatchingLinkInTreeOrder() throws {
        var tree = BookmarkTree()
        let shared = page("shared")
        let underOther = Bookmark(title: "One", url: shared, added: day)
        let underBar = Bookmark(title: "Two", url: shared, added: day)
        let work = folder("Work")
        try tree.add(underOther, to: tree.other, at: nil)
        try tree.add(work, to: tree.bar, at: nil)
        try tree.add(underBar, to: work.id, at: nil)
        try tree.add(link("B"), to: tree.bar, at: nil)
        #expect(tree.ids(for: shared) == [underBar.id, underOther.id])
        tree.remove(work.id)
        #expect(tree.ids(for: shared) == [underOther.id])
        #expect(tree.ids(for: page("none")).isEmpty)
    }

    @Test func encodingRoundTripsWithNodesSortedByID() throws {
        var tree = BookmarkTree()
        let work = folder("Work")
        try tree.add(work, to: tree.bar, at: nil)
        try tree.add(link("A"), to: work.id, at: nil)
        try tree.add(link("B"), to: tree.other, at: nil)
        let data = try ProfileFiles.encoder().encode(tree)
        #expect(try ProfileFiles.decoder().decode(BookmarkTree.self, from: data) == tree)
        let ids = tree.nodes.map(\.id.raw.uuidString)
        #expect(ids == ids.sorted())
    }

    @Test func equalTreesEncodeToIdenticalBytes() throws {
        let first = link("A")
        let second = link("B")
        var built = BookmarkTree()
        try built.add(first, to: built.bar, at: nil)
        try built.add(second, to: built.bar, at: nil)
        var rearranged = BookmarkTree()
        try rearranged.add(second, to: rearranged.other, at: nil)
        try rearranged.add(first, to: rearranged.bar, at: nil)
        try rearranged.move(second.id, to: rearranged.bar, at: 1)
        #expect(built == rearranged)
        #expect(try ProfileFiles.encode(built, version: 1) == ProfileFiles.encode(rearranged, version: 1))
    }

    @Test func decodingDropsOrphansDanglingChildrenRepeatsAndCycles() throws {
        let bar = UUID().uuidString
        let other = UUID().uuidString
        let outer = UUID().uuidString
        let inner = UUID().uuidString
        let orphan = UUID().uuidString
        let orphanChild = UUID().uuidString
        let missing = UUID().uuidString
        let json = """
            {"bar": "\(bar)", "other": "\(other)", "nodes": [
              {"id": "\(bar)", "title": "Bar", "children": ["\(outer)", "\(missing)", "\(bar)", "\(other)"]},
              {"id": "\(other)", "title": "Other", "children": ["\(inner)"]},
              {"id": "\(outer)", "title": "Outer", "children": ["\(inner)", "\(outer)"]},
              {"id": "\(inner)", "title": "Inner", "children": ["\(outer)", "\(bar)"]},
              {"id": "\(orphan)", "title": "Orphan", "children": ["\(orphanChild)"]},
              {"id": "\(orphanChild)", "title": "Lost", "url": "https://example.org/lost"}
            ]}
            """
        let tree = try decode(BookmarkTree.self, json)
        let outerID = BookmarkID(raw: UUID(uuidString: outer)!)
        let innerID = BookmarkID(raw: UUID(uuidString: inner)!)
        #expect(titles(tree, in: tree.bar) == ["Outer"])
        #expect(titles(tree, in: outerID) == ["Inner"])
        #expect(titles(tree, in: innerID).isEmpty)
        #expect(titles(tree, in: tree.other).isEmpty)
        #expect(tree.parent(of: innerID) == outerID)
        #expect(Set(tree.nodes.map(\.title)) == ["Bar", "Other", "Outer", "Inner"])
    }

    @Test func decodingRestoresMissingRootsAndDefaultsMissingKeys() throws {
        let bar = UUID().uuidString
        let other = UUID().uuidString
        let note = UUID().uuidString
        let json = """
            {"bar": "\(bar)", "other": "\(other)", "nodes": [
              {"id": "\(other)", "children": ["\(note)"]},
              {"id": "\(note)", "url": "https://example.org/note"}
            ]}
            """
        let tree = try decode(BookmarkTree.self, json)
        #expect(tree.node(tree.bar)?.title == "Bookmarks bar")
        #expect(tree.node(tree.bar)?.isFolder == true)
        let kept = try #require(tree.children(of: tree.other).first)
        #expect(kept.title == "")
        #expect(kept.url == page("note"))
        #expect(kept.added == Date(timeIntervalSince1970: 0))
    }

    @Test func mergeFillsAnEmptyBarAndNestsTheRestKeepingOnlyPageLinks() throws {
        var tree = BookmarkTree()
        let imported = folder("Imported")
        try tree.add(imported, to: tree.other, at: nil)
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        tree.merge(
            [
                ImportedBookmark(
                    title: "Toolbar",
                    children: [
                        ImportedBookmark(title: "Docs", url: page("docs")),
                        ImportedBookmark(title: "Script", url: URL(string: "javascript:void(0)")),
                    ],
                    isBar: true
                ),
                ImportedBookmark(
                    title: "Reading",
                    children: [
                        ImportedBookmark(title: "Article", url: URL(string: "http://example.net/article")),
                        ImportedBookmark(title: "Mail", url: URL(string: "mailto:someone@example.org")),
                    ]
                ),
                ImportedBookmark(title: "Loose", url: URL(string: "gopher://example.com/")),
            ],
            into: imported.id,
            now: now
        )
        #expect(titles(tree, in: tree.bar) == ["Docs"])
        #expect(titles(tree, in: imported.id) == ["Reading", "Loose"])
        let reading = try #require(tree.children(of: imported.id).first)
        #expect(titles(tree, in: reading.id) == ["Article"])
        #expect(tree.nodes.filter { $0.added == now }.count == 4)
    }

    @Test func mergeNestsTheBarFolderWhenTheBarHasLinksAndAddsNothingTheSecondTime() throws {
        var tree = BookmarkTree()
        try tree.add(link("Existing"), to: tree.bar, at: nil)
        let items = [
            ImportedBookmark(
                title: "Toolbar",
                children: [ImportedBookmark(title: "Docs", url: page("docs"))],
                isBar: true
            ),
            ImportedBookmark(title: "Docs", url: page("docs")),
        ]
        tree.merge(items, into: tree.other, now: day)
        let once = tree
        tree.merge(items, into: tree.other, now: day)
        #expect(tree == once)
        #expect(titles(tree, in: tree.bar) == ["Existing"])
        #expect(titles(tree, in: tree.other) == ["Toolbar", "Docs"])
        let toolbar = try #require(tree.children(of: tree.other).first)
        #expect(titles(tree, in: toolbar.id) == ["Docs"])
    }
}
