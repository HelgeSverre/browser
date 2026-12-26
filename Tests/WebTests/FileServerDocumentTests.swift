import DOM
import Foundation
import Networking
import Testing

@testable import Web

struct FileServerDocumentTests {
    @Test func aDirectoryLinksEveryNameAsText() throws {
        let listing = FileListing([
            .init(
                name: Data("<b>.txt".utf8),
                kind: .file,
                size: 2,
                modified: .instant(Date(timeIntervalSince1970: 60))
            ),
            .init(name: Data([0x63, 0xE9, 0x3F]), kind: .file),
            .init(name: Data("a:b".utf8), kind: .directory),
        ])
        let url = try #require(URL(string: "ftp://example.test/docs/"))
        let response = Response(
            data: try JSONEncoder().encode(listing),
            url: url,
            status: 200,
            mimeType: FileListing.mediaType
        )
        let document = try #require(NavigatedDocument.nonHTML(for: response))
        #expect(!document.descendants.contains { $0.tag == "b" })
        #expect(
            document.descendants.first { $0.tag == "title" }?.textContent == "Index of example.test/docs/"
        )
        let links = document.descendants.filter { $0.tag == "a" }
        #expect(links.map(\.textContent) == ["Parent directory", "a:b/", "<b>.txt", "c\u{E9}?"])
        #expect(
            document.descendants.filter { $0.tag == "td" }.map(\.textContent).contains("1970-01-01 00:01")
        )
        // The links must survive the URL parser that follows them.
        #expect(
            links.map { URLRecord.resolve($0["href"] ?? "", relativeTo: url)?.absoluteString } == [
                "ftp://example.test/", "ftp://example.test/docs/a:b/", "ftp://example.test/docs/%3Cb%3E.txt",
                "ftp://example.test/docs/c%E9%3F",
            ]
        )
    }

    @Test func anImageIsShownFromTheBytesReceived() throws {
        let response = Response(
            data: Data("GIF89a".utf8),
            url: try #require(URL(string: "sftp://example.test/a.gif")),
            status: 200,
            mimeType: "image/gif"
        )
        let document = try #require(NavigatedDocument.nonHTML(for: response))
        #expect(document.descendants.first { $0.tag == "img" }?["src"] == "data:image/gif;base64,R0lGODlh")
    }
}
