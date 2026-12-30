import DOM
import Foundation
import Networking
import Testing

@testable import Web

struct NavigatedFileTests {
    @Test func fileServerTextAndImagesRenderSafelyWithoutHTMLInjection() throws {
        let textURL = try #require(URL(string: "ftp://example.test/docs/notes.txt"))
        let textResponse = Response(
            data: Data("<b>hello</b>\r\n\r\nnext\r".utf8) + Data([0xE9]),
            url: textURL,
            status: 200,
            mimeType: "text/plain"
        )
        let textDoc = try #require(NavigatedDocument.nonHTML(for: textResponse))
        #expect(!textDoc.descendants.contains { $0.tag == "b" })
        #expect(textDoc.descendants.first { $0.tag == "pre" }?.textContent == "<b>hello</b>\n\nnext\n\u{E9}")

        let imageResponse = Response(
            data: Data("GIF89a".utf8),
            url: try #require(URL(string: "sftp://example.test/a.gif")),
            status: 200,
            mimeType: "image/gif"
        )
        let imageDoc = try #require(NavigatedDocument.nonHTML(for: imageResponse))
        #expect(imageDoc.descendants.first { $0.tag == "img" }?["src"] == "data:image/gif;base64,R0lGODlh")
    }

    @Test func localFolderThrowsFolderLoadedAndLocalFilesOpenByType() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "local-page-types-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let specialFile = root.appending(path: "a#b?c%d e.txt")
        try Data("first\r\n<b>not html</b>\n".utf8).write(to: specialFile)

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

        // Opening a folder hands the canonical trailing-slash URL and FileListing to the native view.
        let noSlash = URL(fileURLWithPath: root.path(percentEncoded: false), isDirectory: false)
        var loadedFolder: Page.FolderLoaded?
        do {
            _ = try await Page.load(noSlash)
        } catch let folder as Page.FolderLoaded {
            loadedFolder = folder
        }
        let folder = try #require(loadedFolder)
        #expect(folder.url.absoluteString.hasSuffix("/"))
        let entry = try #require(folder.listing.entries.first { $0.name == Data("a#b?c%d e.txt".utf8) })
        let resolvedSpecial = try #require(folder.listing.place?.entryURL(for: entry, in: folder.url))
        #expect(resolvedSpecial.path(percentEncoded: false) == specialFile.path(percentEncoded: false))

        // Plain text opens in <pre> without creating HTML elements.
        let textPage = try await Page.load(resolvedSpecial)
        #expect(!textPage.document.descendants.contains { $0.tag == "b" })
        #expect(
            textPage.document.descendants.first { $0.tag == "pre" }?.textContent == "first\n<b>not html</b>\n"
        )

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
            <body><p>Café</p><img src="pic.png"></body></html>
            """.utf8
        ).write(to: indexURL)

        let page = try await Page.load(indexURL)
        #expect(page.title == "script-ran")
        #expect(page.document.documentCharset == "UTF-8")
        let paragraph = try #require(page.document.descendants.first { $0.tag == "p" })
        #expect(paragraph.textContent == "Café")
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

        var rejected = false
        do {
            _ = try await Page.load(folderURL, source: .initiatedBy(webOrigin))
        } catch BrowserSessionError.policyRejected {
            rejected = true
        }
        #expect(rejected)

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
