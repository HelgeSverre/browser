import Darwin
import Foundation
import Testing

@testable import Networking

struct LocalFileListingTests {
    @Test func listsFilesSubfoldersLinksHiddenAndSpecialNamesAndOpensEach() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "local-listing-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let subdir = root.appending(path: "sub dir", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)
        try Data("inside".utf8).write(to: subdir.appending(path: "child.txt"))

        let specialNames = [
            ".hidden",
            "space name.txt",
            "hash#1.txt",
            "query?2.txt",
            "percent%3.txt",
            "café-日本語.txt",
        ]
        for name in specialNames {
            try Data("content:\(name)".utf8).write(to: root.appending(path: name))
        }

        let targetFile = root.appending(path: "space name.txt")
        let linkURL = root.appending(path: "link-to-file")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: targetFile)

        let hardLinkURL = root.appending(path: "hard-link.txt")
        let linkResult = targetFile.path.withCString { src in
            hardLinkURL.path.withCString { dst in
                link(src, dst)
            }
        }
        #expect(linkResult == 0)

        let withoutSlash = URL(fileURLWithPath: root.path(percentEncoded: false), isDirectory: false)
        let response = try LocalFileListing.loadResponse(at: withoutSlash)
        #expect(response.mimeType == FileListing.mediaType)
        #expect(response.url.absoluteString.hasSuffix("/"))

        let listing = try #require(FileListing(body: response.data))
        #expect(listing.path == Data(response.url.path(percentEncoded: false).utf8))
        #expect(listing.freeSpace != nil)
        #expect(listing.readAt > Date(timeIntervalSince1970: 0))

        let place = try #require(listing.place)
        #expect(place.isEncrypted == false)
        if case .local(let volume, let isReadOnly, _) = place.location {
            #expect(!volume.isEmpty)
            #expect(!isReadOnly)
        } else {
            Issue.record("Expected local FilePlace")
        }
        #expect(place.offers.contains(.list))
        #expect(place.offers.contains(.open))
        #expect(place.offers.contains(.revealInFinder))
        #expect(!place.offers.contains(.download))
        #expect(!place.offers.contains(.resume))

        let byName = Dictionary(
            uniqueKeysWithValues: listing.entries.map { (String(decoding: $0.name, as: UTF8.self), $0) }
        )
        #expect(byName["sub dir"]?.kind == .directory)
        #expect(byName["link-to-file"]?.kind == .link)
        #expect(byName["link-to-file"]?.target != nil)
        #expect(byName[".hidden"]?.kind == .file)
        for name in specialNames {
            let entry = try #require(byName[name], "Missing entry \(name)")
            #expect(entry.kind == .file)
            #expect(entry.owner != nil)
            #expect(entry.group != nil)
            #expect(entry.mode != nil)
            #expect(entry.modified != nil)
            #expect(entry.identity != nil)
            #expect(entry.access.verdict(on: .open) == .allowed)

            let entryURL = LocalFileListing.entryURL(for: entry, in: response.url)
            let opened = try LocalFileListing.loadResponse(at: entryURL)
            #expect(opened.mimeType == "text/plain")
            #expect(String(decoding: opened.data, as: UTF8.self) == "content:\(name)")
        }

        // Hard links share identity; distinct files differ.
        #expect(byName["space name.txt"]?.identity == byName["hard-link.txt"]?.identity)
        #expect(byName["space name.txt"]?.identity != byName[".hidden"]?.identity)

        // Subfolder opens with canonical trailing-slash URL.
        let subEntry = try #require(byName["sub dir"])
        let subResponse = try LocalFileListing.loadResponse(
            at: LocalFileListing.entryURL(for: subEntry, in: response.url)
        )
        #expect(subResponse.mimeType == FileListing.mediaType)
        #expect(subResponse.url.absoluteString.hasSuffix("/sub%20dir/"))

        // Folder access reports allowed for readable/writable temp dir.
        #expect(listing.access.verdict(on: [.open, .list, .addFiles, .addFolders, .removeItems]) == .allowed)

        // Symlink opens target bytes.
        let linkEntry = try #require(byName["link-to-file"])
        let linkOpened = try LocalFileListing.loadResponse(
            at: LocalFileListing.entryURL(for: linkEntry, in: response.url)
        )
        #expect(String(decoding: linkOpened.data, as: UTF8.self) == "content:space name.txt")
    }

    @Test func missingUnreadableAndMacOSProtectedFoldersReportDistinctErrors() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "local-errors-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let missingURL = root.appending(path: "does-not-exist", directoryHint: .isDirectory)
        var missingError: LocalFileError?
        do {
            _ = try LocalFileListing.readDirectory(at: missingURL)
        } catch let error as LocalFileError {
            missingError = error
        }
        let missing = try #require(missingError)
        guard case .notFound = missing else {
            Issue.record("Expected .notFound, got \(missing)")
            return
        }

        let unreadableURL = root.appending(path: "no-access", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: unreadableURL, withIntermediateDirectories: true)
        chmod(unreadableURL.path, 0o000)
        defer { chmod(unreadableURL.path, 0o755) }

        // Root bypasses mode 000 permission checks; skip only when running as uid 0.
        let permissionError: LocalFileError?
        if geteuid() != 0 {
            var caught: LocalFileError?
            do {
                _ = try LocalFileListing.readDirectory(at: unreadableURL)
            } catch let error as LocalFileError {
                caught = error
            }
            permissionError = caught
            guard case .permissionDenied = try #require(permissionError) else {
                Issue.record("Expected .permissionDenied, got \(String(describing: permissionError))")
                return
            }
        } else {
            permissionError = .permissionDenied(path: unreadableURL.path)
        }

        var protectedError: LocalFileError?
        do {
            _ = try LocalFileListing.readDirectory(at: root) { path throws(LocalFileError) in
                throw LocalFileError.fromErrno(EPERM, path: path)
            }
        } catch let error as LocalFileError {
            protectedError = error
        }
        let protected = try #require(protectedError)
        guard case .macOSProtected = protected else {
            Issue.record("Expected .macOSProtected, got \(protected)")
            return
        }

        let messages = Set([
            missing.errorDescription ?? "",
            permissionError?.errorDescription ?? "",
            protected.errorDescription ?? "",
        ])
        #expect(messages.count == 3)
        #expect(!messages.contains(""))
    }

    @Test func filePlaceAndRefusalReasonsRoundTripWithoutCredentials() throws {
        let serverURL = try #require(URL(string: "sftp://alice:secret@example.test:2222/docs/"))
        let address = try #require(FileServerAddress(serverURL))
        let serverPlace = FilePlace.server(
            address,
            account: "alice",
            offers: [.list, .open, .download, .upload, .delete],
            isEncrypted: true
        )
        let encoded = try JSONEncoder().encode(serverPlace)
        let json = String(decoding: encoded, as: UTF8.self)
        #expect(!json.contains("secret"))

        let decoded = try JSONDecoder().decode(FilePlace.self, from: encoded)
        #expect(decoded == serverPlace)
        #expect(decoded.isEncrypted)

        let readOnlyLocal = FilePlace.local(volume: "Archive", isReadOnly: true, hasTrash: false)
        #expect(readOnlyLocal.offers.contains(.list))
        #expect(!readOnlyLocal.offers.contains(.newFolder))
        #expect(!readOnlyLocal.offers.contains(.trash))
        #expect(!readOnlyLocal.offers.contains(.delete))

        let writableNoTrash = FilePlace.local(volume: "Scratch", isReadOnly: false, hasTrash: false)
        #expect(writableNoTrash.offers.contains(.delete))
        #expect(!writableNoTrash.offers.contains(.trash))

        var access = FileAccess()
        access.allow(.open)
        access.refuse(.replace, by: .disk)
        access.refuse(.list, by: .macOS)
        access.refuse(.delete, by: .server("550 Denied"))
        let accessData = try JSONEncoder().encode(access)
        let decodedAccess = try JSONDecoder().decode(FileAccess.self, from: accessData)
        #expect(decodedAccess == access)
        #expect(decodedAccess.verdict(on: .open) == .allowed)
        #expect(decodedAccess.refusal(for: .replace) == .disk)
        #expect(decodedAccess.refusal(for: .list) == .macOS)
        #expect(decodedAccess.refusal(for: .delete) == .server("550 Denied"))
    }

    @Test(
        arguments: [
            ("index.html", Data("<p>hi</p>".utf8), "text/html"),
            ("icon.svg", Data("<svg/>".utf8), "image/svg+xml"),
            ("doc.xml", Data("<root/>".utf8), "application/xml"),
            ("page.xhtml", Data("<html/>".utf8), "application/xhtml+xml"),
            ("style.css", Data("body{}".utf8), "text/css"),
            ("app.js", Data("export {};".utf8), "text/javascript"),
            ("data.json", Data("{}".utf8), "application/json"),
            ("notes.txt", Data("hello".utf8), "text/plain"),
            (
                "pixel.png",
                Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
                "image/png"
            ),
            ("report.pdf", Data("%PDF-1.7\n".utf8), "application/octet-stream"),
            ("blob.bin", Data([0x00, 0x01, 0x02, 0x03]), "application/octet-stream"),
        ] as [(String, Data, String)]
    )
    func fileTypeDetectsTextMarkupImagesAndBinary(name: String, head: Data, expected: String) {
        let fields = FileType.fields(for: Data(("/dir/" + name).utf8), startingWith: head)
        #expect(fields["Content-Type"] == expected)
    }
}
