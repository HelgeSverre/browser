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

    @Test func localFolderAndFilesOpenAccordingToType() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "local-page-types-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let specialFile = root.appending(path: "a#b?c%d e.txt")
        try Data("<b>not html</b>".utf8).write(to: specialFile)

        let png = try #require(
            Data(
                base64Encoded:
                    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLq9wAAAABJRU5ErkJggg=="
            )
        )
        let imageURL = root.appending(path: "dot.png")
        try png.write(to: imageURL)

        let svgURL = root.appending(path: "shape.svg")
        try Data("<svg xmlns=\"http://www.w3.org/2000/svg\"><rect width=\"10\" height=\"10\"/></svg>".utf8)
            .write(to: svgURL)

        let binaryURL = root.appending(path: "archive.bin")
        try Data([0x00, 0x01, 0x02, 0x3C, 0x62, 0x3E]).write(to: binaryURL)

        // Opening a folder without a trailing slash commits the trailing-slash URL and lists entries safely.
        let noSlash = URL(fileURLWithPath: root.path(percentEncoded: false), isDirectory: false)
        let folderPage = try await Page.load(noSlash)
        #expect(folderPage.url.absoluteString.hasSuffix("/"))
        let links = folderPage.document.descendants.filter { $0.tag == "a" }
        #expect(links.map(\.textContent).contains("a#b?c%d e.txt"))
        let specialLink = try #require(links.first { $0.textContent == "a#b?c%d e.txt" })
        let resolvedSpecial = try #require(
            URLRecord.resolve(specialLink["href"] ?? "", relativeTo: folderPage.url)
        )
        #expect(resolvedSpecial.path(percentEncoded: false) == specialFile.path(percentEncoded: false))

        // Plain text opens in <pre> without creating HTML elements.
        let textPage = try await Page.load(resolvedSpecial)
        #expect(!textPage.document.descendants.contains { $0.tag == "b" })
        #expect(textPage.document.descendants.first { $0.tag == "pre" }?.textContent == "<b>not html</b>")

        // Image opens from data: URI of the bytes read.
        let imagePage = try await Page.load(imageURL)
        let imgSrc = imagePage.document.descendants.first { $0.tag == "img" }?["src"] ?? ""
        #expect(imgSrc.hasPrefix("data:image/png;base64,"))

        // SVG opens as SVG XML document.
        let svgPage = try await Page.load(svgURL)
        #expect(svgPage.document.descendants.contains { $0.tag == "rect" })

        // Unsupported binary describes what it is and offers opening in another app.
        let binaryPage = try await Page.load(binaryURL)
        #expect(!binaryPage.document.descendants.contains { $0.tag == "b" })
        #expect(binaryPage.document.descendants.first { $0.tag == "h1" }?.textContent == "archive.bin")
        #expect(
            binaryPage.document.descendants.contains {
                $0.tag == "button" && $0["data-action"] == "open-external"
            }
        )
    }

    @Test func localHTMLPageLoadsRelativeStylesheetScriptAndImage() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "local-html-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let png = try #require(
            Data(
                base64Encoded:
                    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLq9wAAAABJRU5ErkJggg=="
            )
        )
        try Data("p { height: 42px; }".utf8).write(to: root.appending(path: "style.css"))
        try Data("document.title = 'script-ran';".utf8).write(to: root.appending(path: "app.js"))
        try png.write(to: root.appending(path: "pic.png"))
        let indexURL = root.appending(path: "index.html")
        try Data(
            """
            <!doctype html>
            <html><head><link rel="stylesheet" href="style.css"><script src="app.js" defer></script></head>
            <body><p>Hello</p><img src="pic.png"></body></html>
            """.utf8
        ).write(to: indexURL)

        let page = try await Page.load(indexURL)
        #expect(page.title == "script-ran")
        let paragraph = try #require(page.document.descendants.first { $0.tag == "p" })
        let frames = page.layout(viewport: CGSize(width: 320, height: 240)).frames
        #expect(frames[ObjectIdentifier(paragraph)]?.height == 42)
        #expect(page.images["pic.png"] != nil)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func webPageCannotOpenEmbedOrFetchLocalFolder() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "web-blocks-local-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("secret".utf8).write(to: root.appending(path: "secret.txt"))
        let folderURL = LocalFileListing.canonicalDirectoryURL(for: root)
        let webOrigin = try #require(URL(string: "https://example.test/page.html"))

        // 1. Web-initiated navigation to a local folder is refused.
        var rejected = false
        do {
            _ = try await Page.load(folderURL, source: .initiatedBy(webOrigin))
        } catch BrowserSessionError.policyRejected {
            rejected = true
        }
        #expect(rejected)

        // 2. Embedding via <iframe> and reading via fetch() are both refused.
        let page = Page(
            html: """
                <title>start</title>
                <iframe src="\(folderURL.absoluteString)"></iframe>
                <script>
                fetch('\(folderURL.absoluteString)')
                  .then(() => { document.title = 'fetched'; })
                  .catch(() => { document.title = 'blocked'; });
                </script>
                """,
            url: webOrigin,
            scripting: true
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.inlineFrames.values.allSatisfy { $0.page.url != folderURL })
        #expect(page.title == "blocked")
    }
}
