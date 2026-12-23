import ConformanceSupport
import Foundation
import Testing

@testable import Networking

@Suite(.timeLimit(.minutes(1)))
struct FileServerSessionTests {
    private static let files = [
        "docs/notes.txt": Data("Hello".utf8),
        "docs/inner/more.txt": Data("More".utf8),
        "a #?%\u{F8}.bin": Data([0, 0x0D, 0x0A, 0xFF]),
    ]

    private func url(_ server: URL, _ path: String) throws -> URL {
        try #require(URL(string: server.absoluteString + path))
    }

    @Test func aServerThatNeedsALoginGetsTheOneTheUserGives() async throws {
        let login = ServerLogin(user: "name", password: "p@ss: w\u{F8}rd/1")
        try await withFTPServer(files: Self.files, login: login) { server in
            let session = BrowserSession()
            func question(at url: URL) async -> LoginRequired? {
                await #expect(throws: LoginRequired.self) { try await session.navigate(to: url) }
            }
            let first = try #require(await question(at: server))
            #expect(first.user == nil && first.message == "Who are you?")
            #expect("\(server)" == first.server + "/" && first.url == server)
            await session.signIn(ServerLogin(user: "name", password: "wrong"), for: first)
            #expect(await question(at: server)?.user == "name")
            await session.signIn(login, for: first)
            #expect(try await session.navigate(to: server).url == server)
            #expect(try await session.navigate(to: url(server, "docs/notes.txt")).data == Data("Hello".utf8))

            let saved = BrowserSession()
            saved.credentials.withLock { $0.save(login, for: first.server) }
            #expect(try await saved.navigate(to: server).url == server)

            let address = try #require(FileServerAddress(server)?.url(with: login))
            #expect(address != server)
            #expect(try await BrowserSession().navigate(to: address).url == server)
        }
    }

    @Test(arguments: [true, false])
    func aDirectoryIsListedWithOrWithoutTheModernCommands(isModern: Bool) async throws {
        try await withFTPServer(files: Self.files, isModern: isModern) { server in
            // The address lacks the slash that relative links need.
            let response = try await BrowserSession().navigate(to: url(server, "docs"))
            #expect(response.url == (try url(server, "docs/")))
            #expect(response.mimeType == FileListing.mediaType)
            let entries = try #require(FileListing(body: response.data)).entries
                .sorted { $0.name.count < $1.name.count }
            #expect(entries.map(\.name) == [Data("inner".utf8), Data("notes.txt".utf8)])
            #expect(entries.map(\.kind) == [.directory, .file])
            #expect(entries.last?.size == 5)
        }
    }

    @Test(arguments: ["ftps", "ftpes"])
    func aFileArrivesOverTLS(scheme: String) async throws {
        try await withFTPServer(scheme, files: Self.files) { server in
            let response = try await BrowserSession().navigate(to: url(server, "docs/notes.txt"))
            #expect(response.mimeType == "text/plain")
            #expect(response.data == Data("Hello".utf8))
        }
    }

    @Test func aFileThatNoTabCanShowIsSaved() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await withFTPServer(files: Self.files) { server in
            let file = try url(server, "a%20%23%3F%25%C3%B8.bin")
            let session = BrowserSession()
            let download = try #require(
                try await session.navigate(to: file, downloadFolder: folder).download
            )
            var last: Download.State?
            for await state in download.updates { last = state }
            guard case .saved(let place) = last else {
                Issue.record("Expected a saved file, not \(String(describing: last))")
                return
            }
            #expect(place.lastPathComponent == "a #?%\u{F8}.bin")
            #expect(try Data(contentsOf: place) == Self.files["a #?%\u{F8}.bin"])
        }
    }

    @Test func onlyANavigationToAnAllowedPortReachesTheServer() async throws {
        try await withFTPServer(files: Self.files) { server in
            let session = BrowserSession()
            await #expect(throws: BrowserSessionError.self) { try await session.fetch(server) }
            await #expect(throws: BrowserSessionError.policyRejected) {
                try await session.navigate(to: #require(URL(string: "ftp://127.0.0.1:25/")))
            }
            // The server's own words explain a missing file.
            let error = await #expect(throws: URLError.self) {
                try await session.navigate(to: url(server, "missing"))
            }
            #expect(error?.localizedDescription == "No such file")
        }
    }
}
