import Foundation
import Profile
import Testing

@testable import Browser

struct BookmarkImportTests {
    /// The export format as browsers write it: `DT` and `P` are never closed, and each folder heading is
    /// followed by its list.
    private static let unclosed = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <!-- This is an automatically generated file. -->
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>Bookmarks</TITLE>
        <H1>Bookmarks</H1>
        <DL><p>
            <DT><H3 ADD_DATE="1700000000" PERSONAL_TOOLBAR_FOLDER="true">Bar</H3>
            <DL><p>
                <DT><A HREF="https://example.org/" ADD_DATE="1700000000">Home &amp; away</A>
                <DD>A description that is not a bookmark
                <DT><H3>Reading</H3>
                <DL><p>
                    <DT><A HREF="https://docs.example/guide">Guide &lt;draft&gt; &#8211; &quot;one&quot;</A>
                    <DT><A HREF="javascript:void(0)">Script</A>
                    <DT><H3>Empty</H3>
                    <DL><p>
                    </DL><p>
                </DL><p>
                <DT><A HREF="http://example.net/news">  News
                    today </A>
            </DL><p>
            <DT><A HREF="ftp://example.org/file">File server</A>
            <DT><A HREF="https://example.net/after">After</A>
            <DT><H3>Other</H3>
            <DL><p>
                <DT><A>No address</A>
                <DT><A HREF="HTTPS://Example.org/Upper">Upper</A>
            </DL><p>
        </DL><p>
        """

    /// The same bookmarks with every element closed and each list inside its folder's `DT`.
    private static let nested = """
        <dl>
          <dt><h3 personal_toolbar_folder="true">Bar</h3>
            <dl>
              <dt><a href="https://example.org/">Home &amp; away</a></dt>
              <dt><h3>Reading</h3>
                <dl>
                  <dt><a href="https://docs.example/guide">Guide &lt;draft&gt; &#8211; &quot;one&quot;</a></dt>
                  <dt><a href="javascript:void(0)">Script</a></dt>
                  <dt><h3>Empty</h3><dl></dl></dt>
                </dl>
              </dt>
              <dt><a href="http://example.net/news">News today</a></dt>
            </dl>
          </dt>
          <dt><a href="ftp://example.org/file">File server</a></dt>
          <dt><a href="https://example.net/after">After</a></dt>
          <dt><h3>Other</h3><dl><dt><a>No address</a></dt><dt><a href="HTTPS://Example.org/Upper">Upper</a></dt></dl></dt>
        </dl>
        """

    private static func link(_ title: String, _ address: String) -> ImportedBookmark {
        ImportedBookmark(title: title, url: URL(string: address)!)
    }

    private static let expected = [
        ImportedBookmark(
            title: "Bar",
            children: [
                link("Home & away", "https://example.org/"),
                ImportedBookmark(
                    title: "Reading",
                    children: [
                        link("Guide <draft> \u{2013} \"one\"", "https://docs.example/guide"),
                        ImportedBookmark(title: "Empty"),
                    ]
                ),
                link("News today", "http://example.net/news"),
            ],
            isBar: true
        ),
        link("After", "https://example.net/after"),
        ImportedBookmark(title: "Other", children: [link("Upper", "HTTPS://Example.org/Upper")]),
    ]

    @Test(arguments: [unclosed, nested])
    func readsFoldersLinksAndTheBarWhereverTheParserPutsListItems(markup: String) throws {
        #expect(try BookmarkImport.parse(Data(markup.utf8)) == Self.expected)
    }

    @Test func refusesInputOverTheSizeLimit() throws {
        #expect(BookmarkImport.maximumSize == 20_000_000)
        let markup = Data(#"<DL><DT><A HREF="https://example.org/">Home</A></DL>"#.utf8)
        #expect(
            try BookmarkImport.parse(markup, limit: markup.count) == [
                Self.link("Home", "https://example.org/")
            ]
        )
        #expect(throws: BookmarkImport.Failure.tooLarge(limit: markup.count - 1)) {
            try BookmarkImport.parse(markup, limit: markup.count - 1)
        }
        #expect(throws: BookmarkImport.Failure.tooLarge(limit: BookmarkImport.maximumSize)) {
            try BookmarkImport.parse(Data(count: BookmarkImport.maximumSize + 1))
        }
        #expect(BookmarkImport.Failure.tooLarge(limit: 20_000_000).localizedDescription.contains("20 MB"))
    }

    @Test func readsTextThatIsNotUTF8AsWindows1252AndFoldsLineBreaksInTitles() throws {
        var markup = Data(#"<DL><DT><A HREF="https://example.org/">Caf"#.utf8)
        markup.append(contentsOf: [0xE9, 0x0D, 0x0A, 0x96, 0x20, 0x80])
        markup.append(contentsOf: Data("</A></DL>".utf8))
        #expect(
            try BookmarkImport.parse(markup) == [
                Self.link("Caf\u{E9} \u{2013} \u{20AC}", "https://example.org/")
            ]
        )
    }

    @Test func parsesAwayFromTheMainActor() async throws {
        let data = Data(Self.nested.utf8)
        let imported = try await Task.detached { try BookmarkImport.parse(data) }.value
        #expect(imported == Self.expected)
    }

    @Test func mergingTheImportFillsAnEmptyBarAndNestsTheRest() throws {
        var tree = BookmarkTree()
        let folder = Bookmark(folder: "Imported")
        try tree.add(folder, to: tree.other, at: nil)
        tree.merge(try BookmarkImport.parse(Data(Self.unclosed.utf8)), into: folder.id, now: Date())
        #expect(
            outline(tree, tree.bar) == [
                "Home & away https://example.org/",
                "Reading/",
                "  Guide <draft> \u{2013} \"one\" https://docs.example/guide",
                "  Empty/",
                "News today http://example.net/news",
            ]
        )
        #expect(
            outline(tree, tree.other) == [
                "Imported/",
                "  After https://example.net/after",
                "  Other/",
                "    Upper HTTPS://Example.org/Upper",
            ]
        )
    }

    /// One line per node under `folder`: links as title and address, folders as title and slash.
    private func outline(_ tree: BookmarkTree, _ folder: BookmarkID, depth: Int = 0) -> [String] {
        tree.children(of: folder).flatMap { node -> [String] in
            let indent = String(repeating: "  ", count: depth)
            guard let url = node.url else {
                return [indent + node.title + "/"] + outline(tree, node.id, depth: depth + 1)
            }
            return [indent + node.title + " " + url.absoluteString]
        }
    }
}
